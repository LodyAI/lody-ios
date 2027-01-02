import Foundation
import LodyCore
import LodyRuntime
import Network
import os

extension RuntimeError {
  static func isConnectionFailure(_ error: Error) -> Bool {
    if let url = error as? URLError { return isConnectionFailure(url) }
    guard case let MobileClientError.failed(code, message) = error else { return false }
    if code == "upstream_unavailable" && message == "e2ee workspace is locked" { return false }
    return isConnectionFailure(code)
  }

  fileprivate static func canRetryLedgerSync(_ error: Error) -> Bool {
    // The ledger or the follow-up key delivery can be throttled after a verified local unlock.
    if case MobileClientError.failed("rate_limited", _) = error { return true }
    return isConnectionFailure(error)
  }
}

/// Pin the mode, unlock and syncLedger before set_active. Unknown modes cannot
/// attach streams or publish Ready. A rejected ledger locks only this workspace.
/// Polling e2eeMachineOffer is read-only. Approval requires an explicit action.
/// Recheck account, workspace and generation after awaits before publishing
/// exportNotificationKeys results or updating the vault or Keychain.
@MainActor
final class RustRuntimeBackend: DataRuntimeBackend {
  typealias ClientFactory = (MobileClientConfig) throws -> any MobileLodyClientProtocol

  let kind: DataRuntimeBackendKind = .rust
  let rustRepoURL: URL

  private let kekCustody: KeychainKekCustody
  private let legacyKeychain: E2EEKeychain
  let modePins: WorkspaceModePins
  private let clientFactory: ClientFactory
  private let routeSelector: RustStreamsRouteSelector?
  private let hasInFlightUploads: @MainActor () -> Bool
  private let isBackgrounded: @MainActor () -> Bool
  private let finishBackgroundTasks: @MainActor (String) -> Void
  private let authTokenProvider: @Sendable (String) throws -> String?
  private let onStatePublish: (_ state: String, _ reason: String) -> Void
  private let onRuntimeEvent: (RuntimeContract.Event) -> Void
  // Capture the native decoder cycle before crossing the asynchronous SDK boundary.
  var beginCatalogPull: (() -> (Bool) -> Void)?

  private struct PendingRouteSwitch: Equatable {
    let userId: String
    let workspace: String
    let url: String
  }

  private var client: (any MobileLodyClientProtocol)?
  private var routeStartupTask: Task<Void, Never>?
  private var activation: Task<Void, Never>?
  private var keyExport: Task<Void, Never>?
  private var exportedEpoch: Int?
  private var keyExportToken: UInt64 = 0
  nonisolated(unsafe) private var roleObserver: NSObjectProtocol?
  private var pathMonitor: NWPathMonitor?
  private var lastNetworkPath: NWPath?
  private var requestedWipes = Set<String>()
  private let replaceKeys: (String, String, [(epoch: UInt32, key: Data)]) throws -> Void
  private let removeKeys: (String) -> Void
  private var sessionDispatch: Task<Void, Never>?
  private var authBridge: HostAuthBridge?
  private var kekBridge: HostKekCustodyBridge?
  private var passkeyBridge: HostPasskeyBridge?
  private var eventListener: HostEventListener?
  private var inFlightWriteCallsByGeneration: [Int: Int] = [:]

  private(set) var workspace: String?
  private var genesisHash: String?
  private(set) var activeStreamsSyncURL: String?
  private var pendingRouteSwitch: PendingRouteSwitch?
  private(set) var owner = ""
  private(set) var userId = ""
  private(set) var generation = 0
  enum Ledger { case unlocking, checking, retryOffline, current }

  enum RustBackendState {
    case stopped, starting, lockedForPairing, securityBlocked, failed
    case activating(Ledger), offline(Ledger), verified(Ledger), active(Ledger)
    indirect case suspended(RustBackendState)

    var phase: String {
      switch self {
      case .stopped: "stopped"
      case .starting: "starting"
      case .lockedForPairing, .offline: "offline"
      case .activating, .verified: "syncing"
      case .active: "live"
      case .suspended: "background"
      case .securityBlocked, .failed: "failed"
      }
    }

    var ledger: Ledger? {
      switch self {
      case .activating(let ledger), .verified(let ledger), .active(let ledger), .offline(let ledger): ledger
      default: nil
      }
    }

    var ready: Bool {
      if case .active = self { return true }
      return false
    }

    var attached: Bool {
      if case .verified = self { return true }
      return ready
    }
  }

  private(set) var state: RustBackendState = .stopped
  var phase: String { state.phase }
  var needsLedgerSync: Bool { state.ledger == .retryOffline || state.ledger == .checking }
  private(set) var reason = ""
  private(set) var lastLockTarget: E2EELockTarget?
  private(set) var lockCallCount = 0
  private(set) var suspendCallCount = 0
  private(set) var resumeCallCount = 0
  private(set) var trimMemoryCallCount = 0
  private(set) var lastSuspendDrainTimeoutMs: UInt64?
  private(set) var errorCount = 0
  private(set) var lastErrorOperation: String?
  private(set) var lastErrorCode: String?

  private static let logger = Logger(subsystem: "ai.lody.mobile", category: "RustRuntimeBackend")

  #if DEBUG
  func traceMachineOffer(_ params: RuntimeContract.Calls.E2eeMachineOffer.Params, _ reply: RuntimeContract.Calls.E2eeMachineOffer.Result) {
    guard DataRuntimeDiagnostics.webViewForbidden else { return }
    let known = ["pending", "claimed", "approved", "cancelled", "expired", "mac_mismatch"]
    let status = known.contains(reply.status) ? reply.status : "other"
    let token = reply.offer ?? ""
    let commandMatches = !token.isEmpty && reply.cliCommand == "lody machine pair --e2ee-offer " + token
    let remaining = (reply.expiresAt ?? 0) - Date().timeIntervalSince1970 * 1000
    let approval = reply.autoApproved.map { $0 ? "true" : "false" } ?? "missing"
    Self.logger.notice("Rust e2eeMachineOffer op=\(params.operation.rawValue, privacy: .public) status=\(status, privacy: .public) autoApproved=\(approval, privacy: .public) offerString=\(!token.isEmpty) commandMatches=\(commandMatches) remainingMs=\(remaining)")
  }

  // Only report contract discriminators after decoding. Never log prompts, IDs or reply bodies.
  func traceWriteResult(_ method: String, _ result: Any) {
    guard DataRuntimeDiagnostics.webViewForbidden else { return }
    let state: String
    switch result {
    case let create as RuntimeContract.CreateSessionResult:
      guard case .created = create else { return }
      state = "created"
    case let send as RuntimeContract.SendTurnResult:
      switch send {
      case .uploaded: state = "uploaded"
      case .accepted: state = "accepted"
      case .queued: state = "queued"
      default: return
      }
    case let control as RuntimeContract.ControlTurnResult:
      guard case .stopped = control else { return }
      state = "stopped"
    case let permission as RuntimeContract.RespondPermissionResult: state = permission.state.rawValue
    case let queue as RuntimeContract.ManageMessageQueueResult: state = queue.state.rawValue
    default: return
    }
    Self.logger.notice("Rust \(method, privacy: .public) decoded state=\(state, privacy: .public) webViews=\(DataRuntimeDiagnostics.webViewInstantiationCount)")
  }
  #endif

  init(
    rustRepoURL: URL = StorageProtection.rustRepoDirectory(),
    kekCustody: KeychainKekCustody = .shared,
    legacyKeychain: E2EEKeychain = .shared,
    modePins: WorkspaceModePins = .shared,
    clientFactory: ClientFactory? = nil,
    streamsRouteSelector: RustStreamsRouteSelector? = nil,
    hasInFlightUploads: @escaping @MainActor () -> Bool = { false },
    isBackgrounded: @escaping @MainActor () -> Bool = { false },
    finishBackgroundTasks: @escaping @MainActor (String) -> Void = { SessionBackgroundTasks.shared.finishAll(owner: $0) },
    authTokenProvider: @escaping @Sendable (String) throws -> String? = { _ in try AuthKeychain.read() },
    replaceKeys: @escaping (String, String, [(epoch: UInt32, key: Data)]) throws -> Void = SealedNotificationKeys.replace,
    removeKeys: @escaping (String) -> Void = SealedNotificationKeys.remove,
    onStatePublish: @escaping (_ state: String, _ reason: String) -> Void = { _, _ in },
    onRuntimeEvent: @escaping (RuntimeContract.Event) -> Void = { _ in }
  ) {
    MobileLodyClientFactory.enforceRustLinkedIfRequired()
    self.rustRepoURL = rustRepoURL
    self.kekCustody = kekCustody
    self.legacyKeychain = legacyKeychain
    self.modePins = modePins
    let usesDefaultFactory = (clientFactory == nil)
    self.clientFactory = clientFactory ?? { try MobileLodyClientFactory.makeClient(config: $0) }
    if let streamsRouteSelector {
      self.routeSelector = streamsRouteSelector
    } else if usesDefaultFactory && BackendEnvironment.isOfficialCloud {
      self.routeSelector = .shared
    } else {
      self.routeSelector = nil
    }
    self.hasInFlightUploads = hasInFlightUploads
    self.isBackgrounded = isBackgrounded
    self.finishBackgroundTasks = finishBackgroundTasks
    self.authTokenProvider = authTokenProvider
    self.replaceKeys = replaceKeys
    self.removeKeys = removeKeys
    self.onStatePublish = onStatePublish
    self.onRuntimeEvent = onRuntimeEvent
  }

  isolated deinit {
    if let roleObserver { NotificationCenter.default.removeObserver(roleObserver) }
    pathMonitor?.cancel()
  }

  var activeClient: (any MobileLodyClientProtocol)? { client }
  var isStarted: Bool { client != nil }
  var isStartingRoute: Bool { routeStartupTask != nil }

  func awaitRouteStartupIfNeeded() async {
    await routeStartupTask?.value
  }

  func beginInFlightWriteCall(generation scope: Int) {
    inFlightWriteCallsByGeneration[scope, default: 0] += 1
  }

  func endInFlightWriteCall(generation scope: Int) {
    let remaining = max(0, (inFlightWriteCallsByGeneration[scope] ?? 0) - 1)
    if remaining == 0 {
      inFlightWriteCallsByGeneration.removeValue(forKey: scope)
    } else {
      inFlightWriteCallsByGeneration[scope] = remaining
    }
    if scope == generation && remaining == 0 {
      applyPendingRouteSwitchIfIdle()
    }
  }

  private var hasInFlightWriteWork: Bool {
    (inFlightWriteCallsByGeneration[generation] ?? 0) > 0 || hasInFlightUploads()
  }

  nonisolated func runClientBlocking<T: Sendable>(
    _ work: @escaping @Sendable () throws -> T
  ) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
      let thread = Thread {
        do {
          continuation.resume(returning: try work())
        } catch {
          continuation.resume(throwing: error)
        }
      }
      thread.name = "ai.lody.rust-client-call"
      thread.qualityOfService = .userInitiated
      // iOS cooperative pool threads have a 512 KiB stack, which overflows during
      // ML-DSA key derivation inside Tokio `block_on`; give blocking FFI calls 4 MiB.
      thread.stackSize = 4 * 1024 * 1024
      thread.start()
    }
  }

  func start(workspace: String, owner: String, userId: String, genesisHash: String?) {
    lastLockTarget = nil
    pendingRouteSwitch = nil
    startClient(workspace: workspace, owner: owner, userId: userId, genesisHash: genesisHash, activate: true)
  }

  func startInviteAccount(owner: String, userId: String) {
    guard workspace == nil, client == nil else { return }
    lastLockTarget = nil
    pendingRouteSwitch = nil
    startClient(workspace: nil, owner: owner, userId: userId, genesisHash: nil, activate: false)
  }

  /// A revoked phone can still ask to pair. Never restore custody or attach
  /// the old workspace just to send that request.
  func prepareLockedClientIfNeeded() {
    guard client == nil, let workspace, case .workspace(let id, let reason) = lastLockTarget,
          id.rawValue == workspace,
          reason == .deviceRevoked || reason == .userExplicitLock || reason == .ledgerRejected else { return }
    startClient(workspace: workspace, owner: owner, userId: userId, genesisHash: nil, activate: false)
  }

  private func startClient(
    workspace: String?,
    owner: String,
    userId: String,
    genesisHash: String?,
    preferredStreamsSyncURL: String? = nil,
    activate: Bool
  ) {
    releaseClient(entering: activate ? .starting : .lockedForPairing)
    let accountId = userId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !accountId.isEmpty else {
      publish(.failed, reason: "missing_account_id")
      return
    }
    let accountRepoURL = StorageProtection.rustRepoDirectory(accountId: userId, root: rustRepoURL)
    do {
      try StorageProtection.ensureProtectedDirectory(at: rustRepoURL)
      try StorageProtection.ensureProtectedDirectory(at: accountRepoURL)
    } catch {
      recordBackendError(operation: "rust_storage", error: error)
      publish(.failed, reason: "rust_storage_unavailable")
      return
    }

    self.workspace = workspace
    self.genesisHash = genesisHash
    self.owner = owner
    self.userId = userId

    let scope = generation
    guard let workspace else {
      openAndStartClient(workspace: nil, userId: userId, accountRepoURL: accountRepoURL,
        mode: nil, genesis: nil, streamsSyncURL: BackendEnvironment.streamsSync, activate: false, scope: scope)
      return
    }
    let mode = modePins.mode(workspace)
    guard mode != .unknown else {
      stop(owner: nil)
      return
    }
    let genesis: String?
    do {
      let supplied = genesisHash.flatMap { $0.isEmpty ? nil : $0 }
      let pinned = modePins.genesisHash(workspace)
      if let supplied, let pinned, supplied != pinned {
        throw MobileClientError.failed(code: "genesis_mismatch", message: "Workspace genesis changed")
      }
      genesis = supplied ?? pinned
      if mode == .e2ee && genesis == nil {
        throw MobileClientError.failed(code: "genesis_missing", message: "Missing encrypted workspace genesis")
      }
      if let supplied, pinned == nil {
        try modePins.observe(workspace, mode: .e2ee, genesis: supplied)
      }
    } catch {
      releaseClient(entering: .failed)
      recordBackendError(operation: "start", error: error)
      publish(.failed, reason: lastErrorCode ?? "rust_start_failed")
      return
    }

    if activate { publish(.starting, reason: "rust_start") }

    if activate, preferredStreamsSyncURL == nil, let routeSelector {
      let startedMonitorNow = startRouteMonitoring(routeSelector)
      routeStartupTask = Task { @MainActor [weak self] in
        let resolvedURL = await routeSelector.resolveForStartup(
          workspaceId: workspace,
          userId: userId,
          encrypted: genesis != nil,
          waitForInitialPath: startedMonitorNow
        )
        guard !Task.isCancelled, let self, self.generation == scope,
              self.workspace == workspace, self.userId == userId else { return }
        self.routeStartupTask = nil
        self.openAndStartClient(
          workspace: workspace,
          userId: userId,
          accountRepoURL: accountRepoURL,
          mode: mode,
          genesis: genesis,
          streamsSyncURL: resolvedURL,
          activate: true,
          scope: scope
        )
      }
      return
    }

    if activate, let routeSelector {
      _ = startRouteMonitoring(routeSelector)
    }
    let streamsURL = preferredStreamsSyncURL ?? routeSelector?.currentURL ?? BackendEnvironment.streamsSync
    openAndStartClient(
      workspace: workspace,
      userId: userId,
      accountRepoURL: accountRepoURL,
      mode: mode,
      genesis: genesis,
      streamsSyncURL: streamsURL,
      activate: activate,
      scope: scope
    )
  }

  private func openAndStartClient(
    workspace: String?,
    userId: String,
    accountRepoURL: URL,
    mode: WorkspaceContentMode?,
    genesis: String?,
    streamsSyncURL: String,
    activate: Bool,
    scope: Int
  ) {
    let config = MobileClientConfig(
      // UniFFI maps empty to ServerId::official_cloud() ("lody-cloud"). Preserve existing custody and pins.
      serverId: "",
      baseDataDir: accountRepoURL.path,
      // A persisted mode can cause start() to attach immediately. Activate only after pinning.
      initialWorkspaceId: nil,
      readOnlyOffline: false,
      streamsSyncUrl: streamsSyncURL,
      userId: userId
    )
    do {
      let nextClient = try clientFactory(config)
      self.client = nextClient
      self.activeStreamsSyncURL = config.streamsSyncUrl
      let auth = HostAuthBridge(tokenProvider: authTokenProvider)
      let kek = HostKekCustodyBridge(accountId: userId, custody: kekCustody)
      let passkey = HostPasskeyBridge()
      let listener = HostEventListener { [weak self] event in
        let decodedRuntime: Result<RuntimeEventEnvelope, any Error>?
        if case .runtime(let eventJson) = event.kind {
          decodedRuntime = Result {
            try JSONDecoder().decode(RuntimeEventEnvelope.self, from: Data(eventJson.utf8))
          }
        } else {
          decodedRuntime = nil
        }
        DispatchQueue.main.async { [weak self] in
          guard let self, self.generation == scope, self.client != nil else { return }
          self.handleClientEvent(event, decodedRuntime: decodedRuntime)
        }
      }
      nextClient.setTodayEventListener { [weak self] event in
        DispatchQueue.main.async { [weak self] in
          guard let self, self.generation == scope, self.state.attached,
                let workspace = self.workspace, self.modePins.allowsRuntime(workspace) else { return }
          self.onRuntimeEvent(event)
        }
      }
      try nextClient.start(
        authBridge: auth,
        kekCustody: kek,
        passkeyBridge: passkey,
        eventListener: listener
      )
      self.authBridge = auth
      self.kekBridge = kek
      self.passkeyBridge = passkey
      self.eventListener = listener
      // With no initial workspace, UniFFI can submit and claim an invitation without attaching a Repo.
      guard let workspace, let mode else { return }
      try nextClient.setWorkspaceReadOnly(
        WorkspaceMembers.readOnly(userId: userId, workspaceId: workspace) == true
      )
      installRoleObserverIfNeeded()
      let hasLegacyCustody = (try? legacyKeychain.readSlot(
        accountId: userId, workspaceId: workspace, slot: "device.sealed.v2"
      )) != nil
      let rustCustodyStatus = try? kekCustody.status(
        accountId: userId, namespace: workspace, keyId: "e2ee-dek-v1"
      )
      if (mode == .e2ee || genesis != nil), hasLegacyCustody, rustCustodyStatus == .missing {
        try nextClient.markLegacyTsE2eeWorkspace(workspaceId: workspace)
      }
      if let genesis {
        try nextClient.executeWorkspaceCommand("pin_security_mode", workspaceId: workspace, payload: [
          "mode": "encrypted", "genesis_hash": genesis,
        ])
      } else {
        try modePins.requirePlaintext(workspace)
        try nextClient.verifyPlaintextWorkspace(workspaceId: workspace)
      }
      let linked = MobileLodyClientFactory.isRustLinked ? 1 : 0
      let forbidden = DataRuntimeDiagnostics.webViewForbidden ? 1 : 0
      Self.logger.notice("Rust runtime linked=\(linked) forbidWebView=\(forbidden) webViews=\(DataRuntimeDiagnostics.webViewInstantiationCount) issuer=\(config.authIssuerUrl, privacy: .public) encrypted=\(genesis != nil)")
      if activate {
        state = .activating(genesis == nil ? .current : .unlocking)
        activateWorkspace()
      }
    } catch {
      releaseClient(entering: .failed)
      recordBackendError(operation: "start", error: error)
      publish(.failed, reason: lastErrorCode ?? "rust_start_failed")
    }
  }

  @discardableResult
  private func startRouteMonitoring(_ selector: RustStreamsRouteSelector) -> Bool {
    selector.onRouteChanged = { [weak self] url in
      self?.handleRouteChanged(to: url)
    }
    selector.setForeground(true)
    guard pathMonitor == nil else { return false }
    let monitor = NWPathMonitor()
    pathMonitor = monitor
    monitor.pathUpdateHandler = { [weak self, weak selector] path in
      MainActor.assumeIsolated {
        guard let self, let selector, self.pathMonitor === monitor, self.lastNetworkPath != path else { return }
        self.lastNetworkPath = path
        selector.networkChanged(RustStreamsNetworkPath(
          available: path.status == .satisfied,
          constrained: path.isConstrained,
          expensive: path.isExpensive,
          transport: RustStreamsTransport(path: path)
        ))
      }
    }
    monitor.start(queue: .main)
    return true
  }

  private func stopRouteMonitoring() {
    pathMonitor?.cancel()
    pathMonitor = nil
    lastNetworkPath = nil
    pendingRouteSwitch = nil
    routeSelector?.onRouteChanged = nil
    routeSelector?.reset()
  }

  private func handleRouteChanged(to newURL: String) {
    guard let workspace, !userId.isEmpty else { return }
    if newURL == activeStreamsSyncURL {
      pendingRouteSwitch = nil
      return
    }
    switch state {
    case .stopped, .securityBlocked:
      return
    case .suspended, .lockedForPairing:
      pendingRouteSwitch = PendingRouteSwitch(userId: userId, workspace: workspace, url: newURL)
      return
    case .starting, .activating, .verified, .active, .offline, .failed:
      break
    }
    if isBackgrounded() || hasInFlightWriteWork {
      pendingRouteSwitch = PendingRouteSwitch(userId: userId, workspace: workspace, url: newURL)
      return
    }
    pendingRouteSwitch = nil
    let scope = generation
    if !owner.isEmpty {
      finishBackgroundTasks(owner)
    }
    // Recheck after finishBackgroundTasks: ending the last background entry synchronously
    // runs notifySendFinished -> suspend() during background drain. Never reopen SQLite after suspend.
    guard generation == scope, self.workspace == workspace, self.userId == userId else { return }
    if isBackgrounded() {
      pendingRouteSwitch = PendingRouteSwitch(userId: userId, workspace: workspace, url: newURL)
      return
    }
    switch state {
    case .stopped, .securityBlocked:
      return
    case .suspended, .lockedForPairing:
      pendingRouteSwitch = PendingRouteSwitch(userId: userId, workspace: workspace, url: newURL)
      return
    case .starting, .activating, .verified, .active, .offline, .failed:
      break
    }
    Self.logger.notice("RustRuntimeBackend switching route generation=\(self.generation)")
    startClient(
      workspace: workspace,
      owner: owner,
      userId: userId,
      genesisHash: genesisHash,
      preferredStreamsSyncURL: newURL,
      activate: true
    )
  }

  func applyPendingRouteSwitchIfIdle() {
    guard let pending = pendingRouteSwitch else { return }
    guard pending.userId == userId, pending.workspace == workspace else {
      pendingRouteSwitch = nil
      return
    }
    guard pending.url != activeStreamsSyncURL else {
      pendingRouteSwitch = nil
      return
    }
    switch state {
    case .stopped, .securityBlocked:
      pendingRouteSwitch = nil
      return
    case .suspended, .lockedForPairing:
      return
    case .starting, .activating, .verified, .active, .offline, .failed:
      break
    }
    guard !isBackgrounded(), !hasInFlightWriteWork else { return }
    pendingRouteSwitch = nil
    handleRouteChanged(to: pending.url)
  }

  func handleSyncError(_ reason: RuntimeContract.SyncErrorEventReason) {
    guard reason == .networkOrAuth else { return }
    // Avoid churning routes when signed out.
    guard let token = try? authTokenProvider(""), !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return
    }
    reportRouteFailure()
  }

  private func reportRouteFailure() {
    guard let url = activeStreamsSyncURL else { return }
    routeSelector?.observeFailure(for: url)
  }

  func stop(owner: String?) {
    if let owner, self.owner != owner { return }
    stopRouteMonitoring()
    releaseClient(entering: .stopped)
    workspace = nil
    genesisHash = nil
    userId = ""
    publish(.stopped, reason: "unsubscribe")
    self.owner = ""
  }

  private func releaseClient(entering next: RustBackendState) {
    generation &+= 1
    inFlightWriteCallsByGeneration = inFlightWriteCallsByGeneration.filter { $0.key == generation }
    requestedWipes.removeAll()
    state = next
    routeStartupTask?.cancel()
    routeStartupTask = nil
    sessionDispatch?.cancel()
    sessionDispatch = nil
    activation?.cancel()
    activation = nil
    cancelKeyExport()
    authBridge?.retire()
    client?.setTodayEventListener(listener: nil)
    if let client {
      do {
        try client.stop()
      } catch {
        recordBackendError(operation: "stop", error: error)
      }
    }
    client = nil
    activeStreamsSyncURL = nil
    authBridge = nil
    kekBridge = nil
    passkeyBridge = nil
    eventListener = nil
  }

  // set_active attaches the namespace, configures RepoEngine and emits a workspace-scoped Ready.
  // It can block on Streams token exchange, so keep it off the main actor.
  private func activateWorkspace() {
    guard let ledger = state.ledger, activation == nil, let client, let workspace else { return }
    let scope = generation
    if !state.attached { publish(.activating(ledger), reason: "rust_attach") }
    activation = Task { [weak self, weak client] in
      guard let self, let client, !Task.isCancelled else { return }
      defer { if self.generation == scope, !Task.isCancelled { self.activation = nil } }
      do {
        if ledger == .unlocking {
          // A new client starts locked even when the device already has custody.
          // Only startup may restore keys. Resume must respect an explicit lock.
          do {
            try await self.runClientBlocking {
              _ = try client.executeE2eeCommand(.unlock, workspaceId: workspace)
            }
          } catch MobileClientError.failed(let code, let message)
            where code == "not_found" && (message == "e2ee workspace custody is not initialized"
              || message == "e2ee workspace is not initialized") {
            // An unpaired device has no local keys. Keep the pinned client for
            // pairing, without attaching content or treating a refusal as offline.
            guard !Task.isCancelled, self.generation == scope, self.state.ledger == .unlocking else { return }
            self.publish(.lockedForPairing, reason: "rust_locked")
            self.onRuntimeEvent(.e2eeStateChanged(.init(
              workspaceId: workspace, state: .locked, genesisHash: self.modePins.genesisHash(workspace)
            )))
            return
          }
          guard !Task.isCancelled, self.generation == scope else { return }
          self.state = .activating(.checking)
        }
        if self.needsLedgerSync {
          do {
            try await self.runClientBlocking {
              _ = try client.executeE2eeCommand(.syncLedger, workspaceId: workspace)
            }
            guard !Task.isCancelled, self.generation == scope else { return }
            self.state = self.state.ready ? .active(.current) : .activating(.current)
            self.exportKeys(workspace, epoch: nil)
          } catch {
            guard !Task.isCancelled, self.generation == scope else { return }
            self.recordBackendError(operation: "sync_ledger", error: error)
            guard RuntimeError.canRetryLedgerSync(error) else {
              self.lockE2EE(.workspace(WorkspaceId(workspace), .ledgerRejected))
              self.publish(.securityBlocked, reason: "rust_security_blocked")
              return
            }
            self.state = self.state.ready ? .active(.retryOffline) : .activating(.retryOffline)
            self.exportKeys(workspace, epoch: nil)
            // A locally verified unlock remains valid offline. Retry on resume,
            // including when set_active already produced Ready.
          }
        }
        guard !self.state.attached, self.state.ledger != nil else { return }
        try await self.runClientBlocking {
          try client.executeWorkspaceCommand("set_active", workspaceId: workspace)
        }
      } catch {
        guard !Task.isCancelled, self.generation == scope else { return }
        self.recordBackendError(operation: "attach", error: error)
        self.publish(.offline(self.state.ledger ?? ledger), reason: self.lastErrorCode ?? "rust_attach_failed")
        if RuntimeError.isConnectionFailure(error) { self.reportRouteFailure() }
      }
    }
  }

  private func cancelKeyExport() {
    keyExportToken &+= 1
    keyExport?.cancel()
    keyExport = nil
    exportedEpoch = nil
  }

  private func installRoleObserverIfNeeded() {
    guard roleObserver == nil else { return }
    roleObserver = NotificationCenter.default.addObserver(
      forName: .lodyWorkspaceRoleDidChange,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.syncWorkspaceReadOnly()
      }
    }
  }

  private func syncWorkspaceReadOnly() {
    guard let client, let workspace, !userId.isEmpty else { return }
    let readOnly = WorkspaceMembers.readOnly(userId: userId, workspaceId: workspace) == true
    do {
      try client.setWorkspaceReadOnly(readOnly)
    } catch {
      recordBackendError(operation: "set_workspace_read_only", error: error)
    }
  }

  private func exportKeys(_ id: String, epoch: Int?) {
    guard id == workspace,
          let ledger = state.ledger, ledger == .current || ledger == .retryOffline,
          let client, let genesis = modePins.genesisHash(id) else { return }
    if keyExport != nil && (epoch == nil || exportedEpoch == nil || epoch == exportedEpoch) { return }
    cancelKeyExport()
    exportedEpoch = epoch
    keyExportToken &+= 1
    let token = keyExportToken
    let scope = generation, account = userId
    keyExport = Task { [weak self] in
      guard let self else { return }
      defer {
        if self.generation == scope && self.keyExportToken == token {
          self.keyExport = nil
          self.exportedEpoch = nil
        }
      }
      guard !Task.isCancelled else { return }
      do {
        let keys = try await self.runClientBlocking {
          try client.exportNotificationKeys(workspaceId: id, count: 3)
        }
        guard !Task.isCancelled, self.generation == scope, self.keyExportToken == token,
              self.client === client, self.userId == account, self.workspace == id,
              let ledger = self.state.ledger, ledger == .current || ledger == .retryOffline else { return }
        try self.replaceKeys(id, genesis, keys)
      } catch {
        guard !Task.isCancelled, self.generation == scope, self.keyExportToken == token else { return }
        self.recordBackendError(operation: "export_notification_keys", error: error)
      }
    }
  }

  private func updateNotificationKeys(_ state: RuntimeContract.E2eeStateEvent) {
    let id = state.workspaceId
    switch state.state {
    case .revoked, .upgradeRequired:
      if id == workspace {
        cancelKeyExport()
        activation?.cancel()
        self.state = .securityBlocked
      }
      removeKeys(id)
    case .error where !E2EEWorkspaceState(event: state).isConnectionFailure:
      if id == workspace {
        cancelKeyExport()
        activation?.cancel()
        self.state = .securityBlocked
      }
      removeKeys(id)
    case .unlocked where id == workspace:
      guard state.genesisHash == nil || state.genesisHash == modePins.genesisHash(id) else { return }
      if case .lockedForPairing = self.state {
        self.state = .activating(.checking)
        let currentClient = self.client
        applyPendingRouteSwitchIfIdle()
        if self.client !== currentClient { return }
        activateWorkspace()
      }
      exportKeys(id, epoch: state.epoch)
    case .locked where id == workspace:
      cancelKeyExport()
    default: break
    }
  }

  func setActive(_ active: Bool) {
    guard let client else { return }
    do {
      try client.setActive(active: active)
    } catch {
      recordBackendError(operation: "set_active", error: error)
    }
  }

  /// D3 = 3A: Background/screen-lock only suspends and preserves in-memory E2EE keys.
  func suspend(drainTimeoutMs: UInt64) {
    routeSelector?.setForeground(false)
    if let client {
      suspendCallCount += 1
      lastSuspendDrainTimeoutMs = drainTimeoutMs
      do {
        try client.suspend(drainTimeoutMs: drainTimeoutMs)
      } catch {
        recordBackendError(operation: "suspend", error: error)
      }
      enterSuspended(reason: "suspended")
    } else if routeStartupTask != nil {
      routeStartupTask?.cancel()
      routeStartupTask = nil
      enterSuspended(reason: "suspended")
    }
  }

  private func enterSuspended(reason: String) {
    if case .suspended = state { return }
    routeStartupTask?.cancel()
    routeStartupTask = nil
    activation?.cancel()
    activation = nil
    cancelKeyExport()
    publish(.suspended(state), reason: reason)
  }

  func resume() {
    if client == nil {
      if case .suspended(.starting) = state, let workspace, !userId.isEmpty {
        let pendingURL: String?
        if let pending = pendingRouteSwitch, pending.userId == userId, pending.workspace == workspace {
          pendingURL = pending.url
          pendingRouteSwitch = nil
        } else {
          pendingURL = nil
        }
        startClient(
          workspace: workspace,
          owner: owner,
          userId: userId,
          genesisHash: genesisHash,
          preferredStreamsSyncURL: pendingURL,
          activate: true
        )
      }
      return
    }
    guard let client else { return }
    resumeCallCount += 1
    do {
      try client.resume()
      if case .suspended(let previous) = state {
        // A Ready(nil) facade can resume before set_active. Only restore a previously verified attachment.
        if case .active(let ledger) = previous, !client.isActive() {
          publish(.offline(ledger), reason: "rust_inactive")
          routeSelector?.setForeground(true)
          applyPendingRouteSwitchIfIdle()
          return
        }
        publish(previous, reason: "rust_resumed")
      }
      routeSelector?.setForeground(true)
      applyPendingRouteSwitchIfIdle()
      guard self.client === client else { return }
      if !state.ready || needsLedgerSync { activateWorkspace() }
      if let workspace, state.ready { exportKeys(workspace, epoch: nil) }
    } catch {
      recordBackendError(operation: "resume", error: error)
      publish(.failed, reason: "rust_resume_failed")
    }
  }

  func refreshE2EEAttachmentToken(workspaceId: String, forceRefresh: Bool = false) async -> String? {
    guard workspaceId == workspace, state.ledger != nil, modePins.mode(workspaceId) == .e2ee, let client else { return nil }
    let scope = generation
    do {
      let token = try await runClientBlocking {
        try client.refreshE2eeAttachmentToken(workspaceId: workspaceId, forceRefresh: forceRefresh)
      }
      guard generation == scope, state.ledger != nil, self.client === client, !Task.isCancelled, !token.isEmpty else { return nil }
      return token
    } catch {
      if generation == scope { recordBackendError(operation: "attachment_token", error: error) }
      return nil
    }
  }

  func trimMemory() {
    guard let client else { return }
    trimMemoryCallCount += 1
    do {
      _ = try client.trimMemory(maxRooms: 0, maxBytes: 0)
    } catch {
      recordBackendError(operation: "trim_memory", error: error)
    }
  }

  /// Refuse content without deleting device identity. Workspace retirement
  /// separately removes only its own cache key and replicated rows.
  func lockE2EE(_ target: E2EELockTarget) {
    guard target.applies(to: workspace) else { return }
    lastLockTarget = target
    cancelKeyExport()
    if let workspace {
      E2EESessionStore.shared.invalidateAttachmentToken(for: workspace)
      if case .workspace(let id, let reason) = target,
         reason == .ledgerRejected || reason == .deviceRevoked || reason == .memberRemoved {
        removeKeys(id.rawValue)
      }
    }
    lockCallCount += 1
    if let client {
      do {
        _ = try client.executeE2eeCommand(.lock, workspaceId: workspace, payload: ["reason": target.reasonCode])
      } catch {
        recordBackendError(operation: "e2ee_lock", error: error)
      }
    }
    // UniFFI caches grants inside the production client and has no per-token
    // eviction API. Retire that client and fence its outstanding callbacks.
    stopRouteMonitoring()
    releaseClient(entering: .lockedForPairing)
    kekCustody.clearMemoryCache()
    DiagnosticsStore.shared.record("e2ee", "runtime_locked", fields: ["reason": target.reasonCode])
  }

  func recoverIfRestartLimitReached() {}

  func openSession(_ params: RuntimeContract.OpenSessionParams) {
    guard !params.sessionId.isEmpty else { return }
    dispatchRuntimeCall(RuntimeContract.Calls.OpenSession.self, params, operation: "open_session")
  }

  func loadOlderSession(_ id: String) {
    guard !id.isEmpty else { return }
    dispatchRuntimeCall(RuntimeContract.Calls.LoadOlderSession.self, .init(sessionId: id), operation: "load_older_session")
  }

  func closeSession(_ id: String) {
    guard !id.isEmpty else { return }
    dispatchRuntimeCall(RuntimeContract.Calls.CloseSession.self, .init(), operation: "close_session")
  }

  func ensureSession(_ id: String) async throws {
    guard !id.isEmpty else { throw RuntimeFailure(code: "not_ready", retryable: true) }
    do {
      _ = try await performRuntimeCall(RuntimeContract.Calls.EnsureSession.self, .init(sessionId: id))
    } catch {
      recordBackendError(operation: "ensure_session", error: error)
      // Outbox retries only typed, explicitly unwritten ensure failures.
      if let code = (error as NSError).userInfo[DataRuntime.failureCodeKey] as? String {
        throw RuntimeFailure(code: code)
      }
      throw error
    }
  }

  func status() -> [String: any Sendable] {
    [
      "backend": kind.rawValue,
      "owner": owner,
      "generation": generation,
      "state": phase,
      "reason": reason,
      "rustActive": client?.isActive() ?? false,
    ]
  }

  // MARK: - Private

  func recordBackendError(operation: String, error: any Error) {
    let rawCode: String
    if case let MobileClientError.failed(code, _) = error {
      rawCode = code
    } else if error is DecodingError {
      rawCode = "invalid_runtime_event"
    } else if let code = (error as NSError).userInfo[DataRuntime.failureCodeKey] as? String {
      rawCode = code
    } else {
      rawCode = "command_failed"
    }
    let normalizedCode = rawCode.lowercased().replacingOccurrences(of: "-", with: "_")
    let safeCode = DiagnosticsStore.syncCode(normalizedCode) ?? "command_failed"
    let safeStage = DiagnosticsStore.syncCode(operation) ?? "rust_backend"
    errorCount += 1
    lastErrorOperation = safeStage
    lastErrorCode = safeCode
    Self.logger.error("RustRuntimeBackend \(safeStage, privacy: .public) failed [\(safeCode, privacy: .public)]")
    DiagnosticsStore.shared.record(
      "runtime",
      "rust_backend_error",
      fields: ["diagnosticStage": safeStage, "runtimeReason": safeCode]
    )
  }

  private func publish(_ next: RustBackendState, reason: String) {
    state = next
    let phase = next.phase
    Self.logger.notice("RustRuntimeBackend state=\(phase, privacy: .public) reason=\(reason, privacy: .public) generation=\(self.generation) webViews=\(DataRuntimeDiagnostics.webViewInstantiationCount)")
    self.reason = reason
    onStatePublish(phase, reason)
  }

  // Rust owns its wire generation. The scoped listener fences replaced clients.
  private struct RuntimeEventEnvelope: Decodable, Sendable {
    let workspaceId: String?
    let event: RuntimeContract.Event

    init(from decoder: any Decoder) throws {
      let envelope = try RuntimeContract.Envelope(from: decoder)
      guard envelope.v == RuntimeContract.version, case .event(let event) = envelope.message else {
        throw MobileClientError.failed(code: "invalid_runtime_event", message: "Expected a runtime event")
      }
      let fields = try decoder.container(keyedBy: RuntimeContract.Key.self)
      workspaceId = try fields.decodeIfPresent(String.self, forKey: .init("workspaceId"))
      self.event = event
    }
  }

  func dispatchRuntimeCall<C: RuntimeCall>(_ call: C.Type, _ params: C.Params, operation: String? = nil) {
    guard isStarted else { return }
    let scope = generation
    // closeSession has no ID. A late close must never overtake the next open.
    let ordered = [RuntimeContract.Calls.OpenSession.method, RuntimeContract.Calls.CloseSession.method,
      RuntimeContract.Calls.LoadOlderSession.method, RuntimeContract.Calls.RestoreSessions.method].contains(C.method)
    let previous = ordered ? sessionDispatch : nil
    let task = Task { [weak self] in
      await previous?.value
      guard let self, !Task.isCancelled, self.generation == scope, self.isStarted else { return }
      let isCatalog = C.method == RuntimeContract.Calls.RequestCatalog.method
      if isCatalog && !self.state.ready { return }
      do {
        _ = try await self.performRuntimeCall(call, params)
        guard DataRuntimeDiagnostics.webViewForbidden, self.generation == scope else { return }
        if isCatalog || ordered {
          Self.logger.notice("Rust \(C.method, privacy: .public) succeeded")
        }
        #if DEBUG
        // The conversation UI does not normally request the schedule's live status.
        if C.method == RuntimeContract.Calls.OpenSession.method,
           let open = params as? RuntimeContract.OpenSessionParams, let workspace = self.workspace,
           ProcessInfo.processInfo.environment["LODY_E2E_SESSION_STATUS"] == "1" {
          do {
            let status = try await self.performRuntimeCall(RuntimeContract.Calls.SessionLiveStatus.self,
              .init(workspaceId: workspace, sessionId: open.sessionId))
            guard self.generation == scope, status.sessionId == open.sessionId else { return }
            Self.logger.notice("Rust sessionLiveStatus succeeded state=\(status.state.rawValue, privacy: .public)")
          } catch {
            guard self.generation == scope, self.isStarted else { return }
            self.recordBackendError(operation: "session_live_status", error: error)
          }
        }
        #endif
      } catch {
        guard self.generation == scope, self.isStarted else { return }
        self.recordBackendError(operation: operation ?? (isCatalog ? "request_catalog" : C.method.lowercased()), error: error)
        if isCatalog, RuntimeError.isConnectionFailure(error) { self.reportRouteFailure() }
      }
    }
    if ordered { sessionDispatch = task }
  }

  private func completePendingWipe(_ id: String) {
    // The command itself emits a state event. An inactive workspace can keep this
    // client alive, so never recursively request another wipe on the same client.
    guard let client, requestedWipes.insert(id).inserted else { return }
    do {
      let json = try client.executeE2eeCommand(.completePendingWipe, workspaceId: id)
      let envelope = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
      let reply = envelope?["reply"] as? [String: Any]
      let data = reply?["data"] as? [String: Any]
      guard data?["workspaceId"] as? String == id, data?["wipeCompleted"] as? Bool == true else {
        throw MobileClientError.failed(code: "wipe_incomplete", message: "Wipe not confirmed")
      }
    } catch {
      recordBackendError(operation: "complete_pending_wipe", error: error)
    }
  }

  private func handleClientEvent(
    _ event: MobileClientEvent,
    decodedRuntime: Result<RuntimeEventEnvelope, any Error>? = nil
  ) {
    switch event.kind {
    case .runtime(let eventJson):
      do {
        let envelope: RuntimeEventEnvelope
        if let decodedRuntime {
          envelope = try decodedRuntime.get()
        } else {
          envelope = try JSONDecoder().decode(RuntimeEventEnvelope.self, from: Data(eventJson.utf8))
        }
        if case .e2eeStateChanged(let value) = envelope.event {
          guard !value.workspaceId.isEmpty, envelope.workspaceId == nil || envelope.workspaceId == value.workspaceId else {
            throw MobileClientError.failed(code: "runtime_scope_mismatch", message: "Conflicting workspace identities")
          }
          // Creation emits a state before the recovery sheet closes. The new
          // workspace must verify its own ledger on selection before publishing.
          guard value.workspaceId == workspace || value.state == .revoked || value.state == .upgradeRequired else {
            if DataRuntimeDiagnostics.webViewForbidden {
              Self.logger.notice("Rust e2eeStateChanged state=\(value.state.rawValue, privacy: .public) inactive=1")
            }
            return
          }
          updateNotificationKeys(value)
          if DataRuntimeDiagnostics.webViewForbidden {
            Self.logger.notice("Rust e2eeStateChanged state=\(value.state.rawValue, privacy: .public)")
          }
        } else {
          if let id = envelope.workspaceId, id != workspace {
            throw MobileClientError.failed(code: "runtime_scope_mismatch", message: "Different workspace")
          }
          // In-flight projections can arrive after suspend drained the attached client.
          // Ready restores the catalog and open sessions. Security events still run above.
          if case .suspended(let previous) = state, previous.attached { return }
          guard state.attached else {
            throw MobileClientError.failed(code: "runtime_scope_mismatch", message: "Inactive workspace")
          }
        }
        if DataRuntimeDiagnostics.webViewForbidden {
          switch envelope.event {
          case .session(let session):
            Self.logger.notice("Rust session decoded synced=\(session.synced) bytes=\(session.session.utf8.count)")
          case .catalogDelta(let frame):
            Self.logger.notice("Rust catalogDelta table=\(frame.table.rawValue, privacy: .public) revision=\(frame.revision) index=\(frame.index) total=\(frame.total)")
          case .synced(let sync):
            Self.logger.notice("Rust synced revision=\(sync.revision)")
          case .machinePresence(let presence):
            Self.logger.notice("Rust machinePresence state=\(presence.state.rawValue, privacy: .public) online=\(presence.onlineMachineIds.count)")
          default: break
          }
        }
        onRuntimeEvent(envelope.event)
      } catch {
        recordBackendError(operation: "runtime_event", error: error)
      }
    case .status(let status):
      switch status {
      case .stopped:
        publish(.stopped, reason: "rust_stopped")
      case .starting:
        if case .starting = state { publish(.starting, reason: "rust_starting") }
      case .ready(let active):
        // The facade also emits Ready(nil) before any mode pin and on resume.
        guard client?.isActive() == true, state.attached, let ledger = state.ledger,
              active == workspace || (active == nil && state.ready) else { return }
        publish(.active(ledger), reason: "rust_ready")
        dispatchRuntimeCall(RuntimeContract.Calls.RequestCatalog.self, .init())
      case .suspended:
        // A queued acknowledgement can arrive after synchronous resume().
        guard case .suspended = client?.status() else { return }
        enterSuspended(reason: "rust_suspended")
      case .degraded(let reason):
        guard let ledger = state.ledger else { return }
        let code = DiagnosticsStore.syncCode(reason) ?? "rust_degraded"
        recordBackendError(operation: "status", error: MobileClientError.failed(code: code, message: reason))
        publish(.offline(ledger), reason: code)
        if code == "rust_degraded" || RuntimeError.isConnectionFailure(code) {
          reportRouteFailure()
        }
      }
    case .e2ee(let value, let pendingWipe):
      guard !value.workspaceId.isEmpty,
            value.workspaceId == workspace || value.state == .revoked || value.state == .upgradeRequired else { return }
      updateNotificationKeys(value)
      // DataRuntime retires the scoped client synchronously on revocation. Complete the
      // local Rust wipe first, and still deny access and clear host caches if it fails.
      if pendingWipe, value.state == .revoked { completePendingWipe(value.workspaceId) }
      onRuntimeEvent(.e2eeStateChanged(value))
      guard value.workspaceId == workspace else { return }
      switch value.state {
      case .revoked, .upgradeRequired, .error:
        activation?.cancel()
        cancelKeyExport()
        publish(.securityBlocked, reason: "rust_security_blocked")
      case .locked:
        activation?.cancel()
        activation = nil
        publish(.lockedForPairing, reason: "rust_locked")
      case .unlocked where !state.ready:
        activateWorkspace()
      default: break
      }
    case .catalog(.workspaceDetached(let id)) where id == workspace:
      if let ledger = state.ledger { publish(.offline(ledger), reason: "rust_detached") }
    case .catalog(.workspaceAttached(let id, let mode)) where id == workspace:
      guard let ledger = state.ledger, ledger == .current || ledger == .retryOffline else { return }
      let verified: Bool
      switch mode {
      case .plaintext:
        verified = modePins.mode(id) == .plaintext
      case .encrypted(let genesis):
        verified = modePins.mode(id) == .e2ee && modePins.genesisHash(id) == genesis
      case .unknown:
        verified = false
      }
      guard verified else {
        activation?.cancel()
        cancelKeyExport()
        recordBackendError(operation: "attach", error: MobileClientError.failed(
          code: "security_mode_mismatch", message: "Workspace security mode differs from pin"))
        publish(.securityBlocked, reason: "rust_security_blocked")
        return
      }
      if !state.attached { state = .verified(ledger) }
      Self.logger.notice("RustRuntimeBackend event=workspace_attached generation=\(self.generation)")
    case .catalog, .session:
      break
    }
  }
}

// MARK: - UniFFI Host Bridges

private final class HostAuthBridge: MobileAuthBridge, @unchecked Sendable {
  private let tokenProvider: @Sendable (String) throws -> String?
  private let lock = NSLock()
  private var retired = false

  init(tokenProvider: @escaping @Sendable (String) throws -> String?) {
    self.tokenProvider = tokenProvider
  }

  // An outstanding UniFFI call must never pick up the next sign-in's Keychain credential.
  func retire() { lock.withLock { retired = true } }

  func currentAuthToken(serverId: String) throws -> String? {
    do {
      let token = try tokenProvider(serverId)
      return lock.withLock { retired ? nil : token }
    } catch {
      throw MobileClientError.failed(code: "unauthorized", message: error.localizedDescription)
    }
  }
}

final class HostKekCustodyBridge: MobileKekCustodyBridge, @unchecked Sendable {
  private let accountId: String
  private let custody: KeychainKekCustody

  init(accountId: String, custody: KeychainKekCustody = .shared) {
    self.accountId = accountId
    self.custody = custody
  }

  func wrapKek(namespace: String, keyId: String, plaintextKek: Data) throws -> Data {
    let aad = Self.makeAAD(namespace: namespace, keyId: keyId)
    do {
      try custody.ensureKek(accountId: accountId, namespace: namespace, keyId: keyId)
      return try custody.wrap(
        accountId: accountId,
        namespace: namespace,
        keyId: keyId,
        aad: aad,
        plaintext: plaintextKek
      )
    } catch let error as KeychainKekCustody.CustodyError {
      throw Self.mapError(error)
    }
  }

  func unwrapKek(namespace: String, keyId: String, wrappedKek: Data) throws -> Data {
    let aad = Self.makeAAD(namespace: namespace, keyId: keyId)
    do {
      return try custody.unwrap(
        accountId: accountId,
        namespace: namespace,
        keyId: keyId,
        aad: aad,
        wrapped: wrappedKek
      )
    } catch let error as KeychainKekCustody.CustodyError {
      throw Self.mapError(error)
    }
  }

  func deleteKek(namespace: String, keyId: String) throws {
    do {
      try custody.deleteKek(accountId: accountId, namespace: namespace, keyId: keyId)
    } catch let error as KeychainKekCustody.CustodyError {
      throw Self.mapError(error)
    }
  }

  private static func makeAAD(namespace: String, keyId: String) -> Data {
    Data("lody-mobile-custody/v1\0\(namespace)\0\(keyId)".utf8)
  }

  private static func mapError(_ error: KeychainKekCustody.CustodyError) -> MobileClientError {
    MobileClientError.failed(code: error.code, message: error.code)
  }
}

final class HostPasskeyBridge: MobilePasskeyBridge, @unchecked Sendable {
  typealias RegisterHandler = @Sendable (Data, String, String) async throws -> PasskeyRegistration
  typealias AssertHandler = @Sendable (Data, String, [Data]) async throws -> PasskeyAssertion

  private let registerHandler: RegisterHandler
  private let assertHandler: AssertHandler
  private let prfSupported: @Sendable () -> Bool

  init(
    prfSupported: @escaping @Sendable () -> Bool = {
      E2EEPasskey.supportsPRF(osVersion: ProcessInfo.processInfo.operatingSystemVersion)
    },
    registerHandler: @escaping RegisterHandler = { challenge, rpId, userId in
      try await E2EEPasskey.shared.registerCredentialForBridge(
        challenge: challenge,
        rpId: rpId,
        userId: userId
      )
    },
    assertHandler: @escaping AssertHandler = { challenge, rpId, allowCredentialIds in
      try await E2EEPasskey.shared.getAssertionForBridge(
        challenge: challenge,
        rpId: rpId,
        allowCredentialIds: allowCredentialIds
      )
    }
  ) {
    self.prfSupported = prfSupported
    self.registerHandler = registerHandler
    self.assertHandler = assertHandler
  }

  func createCredential(challenge: Data, rpId: String, userId: String) throws -> PasskeyRegistration {
    guard prfSupported() else {
      throw MobileClientError.failed(
        code: "capability_unavailable",
        message: "e2ee_recovery_prf-unavailable"
      )
    }
    guard rpId == E2EEPasskey.allowedRpId else {
      throw MobileClientError.failed(code: "invalid_input", message: "e2ee_passkey_invalid_rp")
    }
    return try Self.awaitOffMainThread { [registerHandler] in
      try await registerHandler(challenge, rpId, userId)
    }
  }

  func getAssertion(challenge: Data, rpId: String, allowCredentialIds: [Data]) throws -> PasskeyAssertion {
    guard prfSupported() else {
      throw MobileClientError.failed(
        code: "capability_unavailable",
        message: "e2ee_recovery_prf-unavailable"
      )
    }
    guard rpId == E2EEPasskey.allowedRpId else {
      throw MobileClientError.failed(code: "invalid_input", message: "e2ee_passkey_invalid_rp")
    }
    return try Self.awaitOffMainThread { [assertHandler] in
      try await assertHandler(challenge, rpId, allowCredentialIds)
    }
  }

  private static func awaitOffMainThread<T: Sendable>(
    _ operation: @escaping @Sendable () async throws -> T
  ) throws -> T {
    guard !Thread.isMainThread else {
      throw MobileClientError.failed(
        code: "conflict",
        message: "passkey_bridge_requires_background_thread"
      )
    }
    let semaphore = DispatchSemaphore(value: 0)
    let box = ResultBox<T>()
    Task.detached(priority: .userInitiated) {
      do {
        box.result = .success(try await operation())
      } catch {
        box.result = .failure(error)
      }
      semaphore.signal()
    }
    semaphore.wait()
    switch box.result {
    case .success(let data):
      return data
    case .failure(let error as MobileClientError):
      throw error
    case .failure(let error):
      throw MobileClientError.failed(code: "command_failed", message: error.localizedDescription)
    case nil:
      throw MobileClientError.failed(code: "command_failed", message: "e2ee_passkey_failed")
    }
  }

  private final class ResultBox<T>: @unchecked Sendable {
    var result: Result<T, any Error>?
  }
}

private final class HostEventListener: MobileEventListener, @unchecked Sendable {
  private let lock = NSLock()
  private var lastSeq: UInt64 = 0
  private let handler: @Sendable (MobileClientEvent) -> Void

  init(handler: @escaping @Sendable (MobileClientEvent) -> Void) {
    self.handler = handler
  }

  func onClientEvent(event: MobileClientEvent) {
    // Enqueue in sequence order, including back-to-back catalogDelta and synced events.
    lock.withLock {
      guard event.seq > lastSeq else { return }
      lastSeq = event.seq
      handler(event)
    }
  }
}
