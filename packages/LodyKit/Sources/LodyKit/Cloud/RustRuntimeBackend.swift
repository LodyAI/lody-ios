import Foundation
import LodyCore

@MainActor
final class RustRuntimeBackend: DataRuntimeBackend {
  typealias ClientFactory = (MobileClientConfig) throws -> any MobileLodyClientProtocol

  let kind: DataRuntimeBackendKind = .rust
  let rustRepoURL: URL

  private let kekCustody: KeychainKekCustody
  let modePins: WorkspaceModePins
  private let clientFactory: ClientFactory
  private let authTokenProvider: @Sendable (String) throws -> String?
  private let onStatePublish: (_ state: String, _ reason: String, _ catalog: String?) -> Void
  private let onE2eeState: (_ event: MobileE2eeState) -> Void
  private let onTodayPageUpdated: (_ payload: RuntimeContract.TodayPageSnapshotPayload) -> Void
  private let onTodayDatesChanged: (_ event: RuntimeContract.TodayDatesChangedEvent) -> Void

  private var client: (any MobileLodyClientProtocol)?
  private var authBridge: HostAuthBridge?
  private var kekBridge: HostKekCustodyBridge?
  private var passkeyBridge: HostPasskeyBridge?
  private var eventListener: HostEventListener?
  private var todayListener: HostTodayEventListener?

  private(set) var workspace: String?
  private(set) var owner = ""
  private(set) var userId = ""
  private(set) var generation = 0
  private(set) var phase = "stopped"
  private(set) var reason = ""
  private(set) var lastLockReason: E2EELockReason?
  private(set) var lockCallCount = 0
  private(set) var suspendCallCount = 0
  private(set) var resumeCallCount = 0
  private(set) var trimMemoryCallCount = 0
  private(set) var lastSuspendDrainTimeoutMs: UInt64?

  init(
    rustRepoURL: URL = StorageProtection.rustRepoDirectory(),
    kekCustody: KeychainKekCustody = .shared,
    modePins: WorkspaceModePins = .shared,
    clientFactory: @escaping ClientFactory = { try MobileLodyClientFactory.makeClient(config: $0) },
    authTokenProvider: @escaping @Sendable (String) throws -> String? = { _ in try AuthKeychain.read() },
    onStatePublish: @escaping (_ state: String, _ reason: String, _ catalog: String?) -> Void = { _, _, _ in },
    onE2eeState: @escaping (_ event: MobileE2eeState) -> Void = { _ in },
    onTodayPageUpdated: @escaping (_ payload: RuntimeContract.TodayPageSnapshotPayload) -> Void = { _ in },
    onTodayDatesChanged: @escaping (_ event: RuntimeContract.TodayDatesChangedEvent) -> Void = { _ in }
  ) {
    self.rustRepoURL = rustRepoURL
    self.kekCustody = kekCustody
    self.modePins = modePins
    self.clientFactory = clientFactory
    self.authTokenProvider = authTokenProvider
    self.onStatePublish = onStatePublish
    self.onE2eeState = onE2eeState
    self.onTodayPageUpdated = onTodayPageUpdated
    self.onTodayDatesChanged = onTodayDatesChanged
  }

  var activeClient: (any MobileLodyClientProtocol)? { client }
  var isStarted: Bool { client != nil }

  nonisolated func runClientBlocking<T: Sendable>(
    _ work: @escaping @Sendable () throws -> T
  ) async throws -> T {
    try await Task.detached(priority: .userInitiated) {
      try work()
    }.value
  }

  func start(workspace: String, owner: String, userId: String, genesisHash: String?) {
    _ = genesisHash
    guard modePins.allowsRuntime(workspace) else {
      stop(owner: nil)
      return
    }
    if client != nil {
      try? client?.stop()
      client = nil
    }
    do {
      try StorageProtection.ensureProtectedDirectory(at: rustRepoURL)
    } catch {
      publish("failed", reason: "rust_storage_unavailable")
      return
    }

    generation &+= 1
    self.workspace = workspace
    self.owner = owner
    self.userId = userId

    let config = MobileClientConfig(
      serverId: "",
      baseDataDir: rustRepoURL.path,
      initialWorkspaceId: workspace,
      readOnlyOffline: WorkspaceMembers.readOnly(userId: userId, workspaceId: workspace) == true
    )
    do {
      let nextClient = try clientFactory(config)
      let auth = HostAuthBridge(tokenProvider: authTokenProvider)
      let kek = HostKekCustodyBridge(accountId: userId, custody: kekCustody)
      let passkey = HostPasskeyBridge()
      let listener = HostEventListener { [weak self] event in
        Task { @MainActor [weak self] in
          self?.handleClientEvent(event)
        }
      }
      let todayEventListener = HostTodayEventListener { [weak self] event in
        Task { @MainActor [weak self] in
          self?.handleTodayEvent(event)
        }
      }
      nextClient.setTodayEventListener(listener: todayEventListener)
      try nextClient.start(
        authBridge: auth,
        kekCustody: kek,
        passkeyBridge: passkey,
        eventListener: listener
      )
      if modePins.allowsPlaintextOnlyFeature(workspace) {
        try? nextClient.verifyPlaintextWorkspace(workspaceId: workspace)
      }
      self.authBridge = auth
      self.kekBridge = kek
      self.passkeyBridge = passkey
      self.eventListener = listener
      self.todayListener = todayEventListener
      self.client = nextClient
      publish("starting", reason: "rust_start")
    } catch {
      publish("failed", reason: "rust_start_failed")
    }
  }

  func stop(owner: String?) {
    if let owner, self.owner != owner { return }
    client?.setTodayEventListener(listener: nil)
    try? client?.stop()
    client = nil
    authBridge = nil
    kekBridge = nil
    passkeyBridge = nil
    eventListener = nil
    todayListener = nil
    workspace = nil
    userId = ""
    publish("stopped", reason: "unsubscribe")
    self.owner = ""
  }

  func setActive(_ active: Bool) {
    try? client?.setActive(active: active)
  }

  /// D3 = 3A: Background/screen-lock only suspends and preserves in-memory E2EE keys.
  func suspend(drainTimeoutMs: UInt64) {
    guard client != nil else { return }
    suspendCallCount += 1
    lastSuspendDrainTimeoutMs = drainTimeoutMs
    try? client?.suspend(drainTimeoutMs: drainTimeoutMs)
    publish("background", reason: "suspended")
  }

  func resume() {
    guard client != nil else { return }
    resumeCallCount += 1
    try? client?.resume()
    publish("live", reason: "rust_resume")
  }

  func trimMemory() {
    guard client != nil else { return }
    trimMemoryCallCount += 1
    try? client?.trimMemory()
  }

  /// D3 = 3A: Only called on logout, account switch, device revocation, member removal, or explicit user lock.
  /// Never calls `KeychainKekCustody.deleteKek`.
  func lockE2EE(reason: E2EELockReason) {
    lastLockReason = reason
    lockCallCount += 1
    if let client {
      _ = try? client.executeE2eeCommand(.lock, workspaceId: workspace, payload: ["reason": reason.rawValue])
    }
    kekCustody.clearMemoryCache()
    DiagnosticsStore.shared.record("e2ee", "runtime_locked", fields: ["reason": reason.rawValue])
  }

  func recoverIfRestartLimitReached() {}

  func reconnectSession(_ id: String, recoverRestartLimit: Bool) {
    _ = recoverRestartLimit
    openSession(id)
  }

  func openSession(_ id: String) {
    guard let client, let workspace, !id.isEmpty else { return }
    let command = """
    {"schemaVersion":1,"command":{"domain":"session","action":"open","workspace_id":"\(escapeJSON(workspace))","session_id":"\(escapeJSON(id))","payload":{}}}
    """
    _ = try? client.executeJson(commandJson: command)
  }

  func loadOlderSession(_ id: String) {
    guard let client, let workspace, !id.isEmpty else { return }
    let command = """
    {"schemaVersion":1,"command":{"domain":"session","action":"load_older","workspace_id":"\(escapeJSON(workspace))","session_id":"\(escapeJSON(id))","payload":{}}}
    """
    _ = try? client.executeJson(commandJson: command)
  }

  func closeSession(_ id: String) {
    guard let client, let workspace, !id.isEmpty else { return }
    let command = """
    {"schemaVersion":1,"command":{"domain":"session","action":"close","workspace_id":"\(escapeJSON(workspace))","session_id":"\(escapeJSON(id))","payload":{}}}
    """
    _ = try? client.executeJson(commandJson: command)
  }

  func ensureSession(_ id: String) async throws {
    guard let client, let workspace, !id.isEmpty, modePins.allowsRuntime(workspace) else {
      throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
    }
    let command = """
    {"schemaVersion":1,"command":{"domain":"session","action":"ensure","workspace_id":"\(escapeJSON(workspace))","session_id":"\(escapeJSON(id))","payload":{}}}
    """
    _ = try await runClientBlocking {
      try client.executeJson(commandJson: command)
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

  private func publish(_ state: String, reason: String, catalog: String? = nil) {
    self.phase = state
    self.reason = reason
    onStatePublish(state, reason, catalog)
  }

  private func handleClientEvent(_ event: MobileClientEvent) {
    switch event.kind {
    case .status(let status):
      switch status {
      case .stopped:
        publish("stopped", reason: "rust_stopped")
      case .starting:
        publish("starting", reason: "rust_starting")
      case .ready:
        publish("live", reason: "rust_ready")
      case .suspended:
        publish("background", reason: "rust_suspended")
      case .degraded(let reason):
        publish("offline", reason: reason)
      }
    case .e2ee(let state):
      onE2eeState(state)
    case .catalog, .session:
      break
    }
  }

  private func handleTodayEvent(_ event: MobileTodayEvent) {
    switch event {
    case .todayPageUpdated(let payload):
      guard let workspace,
            workspace == payload.workspaceId,
            modePins.allowsRuntime(workspace) else { return }
      onTodayPageUpdated(payload.toContract())
    case .todayDatesChanged(let changed):
      guard let workspace,
            workspace == changed.workspaceId,
            modePins.allowsRuntime(workspace) else { return }
      onTodayDatesChanged(changed.toContract())
    }
  }

  private func escapeJSON(_ value: String) -> String {
    guard let data = try? JSONEncoder().encode(value),
          let encoded = String(data: data, encoding: .utf8),
          encoded.count >= 2 else {
      return ""
    }
    return String(encoded.dropFirst().dropLast())
  }
}

// MARK: - UniFFI Host Bridges

private final class HostAuthBridge: MobileAuthBridge, @unchecked Sendable {
  private let tokenProvider: @Sendable (String) throws -> String?

  init(tokenProvider: @escaping @Sendable (String) throws -> String?) {
    self.tokenProvider = tokenProvider
  }

  func currentAuthToken(serverId: String) throws -> String? {
    do {
      return try tokenProvider(serverId)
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
      switch try custody.status(accountId: accountId, namespace: namespace, keyId: keyId) {
      case .missing:
        try custody.ensureKek(accountId: accountId, namespace: namespace, keyId: keyId)
      case .present:
        break
      case .installationMismatch:
        throw KeychainKekCustody.CustodyError.installationMismatch
      case .lockedBeforeFirstUnlock:
        throw KeychainKekCustody.CustodyError.lockedBeforeFirstUnlock
      }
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
  typealias RegisterHandler = @Sendable (Data, String, String) async throws -> Data
  typealias AssertHandler = @Sendable (Data, String, [Data]) async throws -> Data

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

  func createCredential(challenge: Data, rpId: String, userId: String) throws -> Data {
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

  func getAssertion(challenge: Data, rpId: String, allowCredentialIds: [Data]) throws -> Data {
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

  private static func awaitOffMainThread(
    _ operation: @escaping @Sendable () async throws -> Data
  ) throws -> Data {
    guard !Thread.isMainThread else {
      throw MobileClientError.failed(
        code: "conflict",
        message: "passkey_bridge_requires_background_thread"
      )
    }
    let semaphore = DispatchSemaphore(value: 0)
    let box = ResultBox()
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

  private final class ResultBox: @unchecked Sendable {
    var result: Result<Data, any Error>?
  }
}

private final class HostTodayEventListener: MobileTodayEventListener, @unchecked Sendable {
  private let handler: @Sendable (MobileTodayEvent) -> Void

  init(handler: @escaping @Sendable (MobileTodayEvent) -> Void) {
    self.handler = handler
  }

  func onTodayEvent(event: MobileTodayEvent) {
    handler(event)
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
    let accepted = lock.withLock { () -> Bool in
      guard event.seq > lastSeq else { return false }
      lastSeq = event.seq
      return true
    }
    guard accepted else { return }
    handler(event)
  }

  func onExternalDocUpdate(update: MobileExternalDocUpdate) {
    _ = update
  }
}
