import LodyRuntime
import os
import LodyCore
import Network
import WebKit
import UIKit

enum DataRuntimeBackendKind: String, Sendable {
  case webview
  case rust
}

@MainActor
protocol DataRuntimeBackend: AnyObject {
  var kind: DataRuntimeBackendKind { get }
  var callsReady: Bool { get }
  func performRuntimeCall<C: RuntimeCall>(_ call: C.Type, _ params: C.Params, timeout: Double?, e2ee: Bool) async throws -> C.Result
  func dispatchRuntimeCall<C: RuntimeCall>(_ call: C.Type, _ params: C.Params, operation: String?)
  func start(workspace: String, owner: String, userId: String, genesisHash: String?)
  func stop(owner: String?)
  func setActive(_ active: Bool)
  func suspend(drainTimeoutMs: UInt64)
  func resume()
  func trimMemory()
  func lockE2EE(_ target: E2EELockTarget)
  func recoverIfRestartLimitReached()
  func openSession(_ params: RuntimeContract.OpenSessionParams)
  func loadOlderSession(_ id: String)
  func closeSession(_ id: String)
  func ensureSession(_ id: String) async throws
  func status() -> [String: any Sendable]
}

@MainActor
final class WebViewRuntimeBackend: DataRuntimeBackend {
  let kind: DataRuntimeBackendKind = .webview
  private unowned let runtime: DataRuntime

  init(runtime: DataRuntime) {
    self.runtime = runtime
  }

  var callsReady: Bool { runtime.workspace != nil && runtime.health.ready && runtime.contractReady && runtime.channel != nil }

  func performRuntimeCall<C: RuntimeCall>(_ call: C.Type, _ params: C.Params, timeout: Double?, e2ee: Bool) async throws -> C.Result {
    guard callsReady, let channel = runtime.channel else {
      throw DataRuntime.notReady
    }
    do {
      return try await channel.call(C.self, params, timeout: timeout)
    } catch let failure as RuntimeFailure {
      if e2ee { throw DataRuntime.failure(failure.code, failure.detail ?? failure.code) }
      switch failure.code {
      case "timeout": throw DataRuntime.failure("send_timeout", String(localized: "native.runtime.sendTimeout", bundle: .lody), runtimeCode: "timeout")
      case "runtime_replaced": throw DataRuntime.failure("runtime_replaced", String(localized: "native.runtime.replaced", bundle: .lody), runtimeCode: "runtime_replaced")
      default: throw DataRuntime.failure("command_failed", failure.detail ?? failure.code, runtimeCode: failure.code)
      }
    } catch {
      throw DataRuntime.failure("command_failed", error.localizedDescription)
    }
  }

  func dispatchRuntimeCall<C: RuntimeCall>(_ call: C.Type, _ params: C.Params, operation: String?) {
    guard runtime.workspace != nil, runtime.contractReady, let channel = runtime.channel else { return }
    Task { @MainActor in _ = try? await channel.call(call, params) }
  }

  func start(workspace: String, owner: String, userId: String, genesisHash: String?) {
    DataRuntimeDiagnostics.requireWebViewAllowed()
    runtime.startWebView(workspace: workspace, owner: owner, userId: userId, genesisHash: genesisHash)
  }

  func stop(owner: String?) {
    runtime.stopWebView(owner: owner)
  }

  func setActive(_ active: Bool) {
    runtime.dispatch(RuntimeContract.Calls.SetActive.self, .init(active: active))
  }

  func suspend(drainTimeoutMs: UInt64) {
    _ = drainTimeoutMs
    runtime.suspendWebView()
  }

  func resume() {
    runtime.resumeWebView(wasSuspended: true)
  }

  func trimMemory() {
    // WebView memory caches are cleared centrally by DataRuntime.handleMemoryWarning().
  }

  func lockE2EE(_ target: E2EELockTarget) {
    guard target.applies(to: runtime.workspace) else { return }
    if let workspace = runtime.workspace { E2EESessionStore.shared.invalidateAttachmentToken(for: workspace) }
    runtime.clearE2EECredentialCaches()
  }

  func recoverIfRestartLimitReached() {
    runtime.recoverWebViewIfRestartLimitReached()
  }

  func openSession(_ params: RuntimeContract.OpenSessionParams) {
    runtime.dispatch(RuntimeContract.Calls.OpenSession.self, params)
  }

  func loadOlderSession(_ id: String) {
    runtime.loadOlderWebViewSession(id)
  }

  func closeSession(_ id: String) {
    runtime.closeWebViewSession(id)
  }

  func ensureSession(_ id: String) async throws {
    guard runtime.workspace != nil, let channel = runtime.channel else { throw RuntimeFailure(code: "not_ready", retryable: true) }
    _ = try await channel.call(RuntimeContract.Calls.EnsureSession.self, .init(sessionId: id))
  }

  func status() -> [String: any Sendable] {
    runtime.webViewStatus()
  }
}

// The owner lives in Swift, so a wedged JS event loop cannot disable its watchdog.
@MainActor
final class DataRuntime: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
  private struct SessionCacheKey: Hashable {
    let userId: String
    let workspace: String
    let id: String
  }

  private struct SessionCachePage: Equatable {
    let generation: Int
    let storeGeneration: Int
    let json: String
  }

  private struct PendingSessionWrite {
    let key: SessionCacheKey
    var page: SessionCachePage
    var task: Task<Void, Never>?
  }

  private static let activeWorkStates: Set<String> = ["syncing", "sent", "receiving"]
  private static let terminalWorkStates: Set<String> = ["completed", "waiting", "failed"]

  static weak var current: DataRuntime?
  weak var hostWindow: UIWindow?
  var webView: WKWebView?
  private var streamsMonitor: NWPathMonitor?
  private var streamsPath: NWPath?
  private var streamsPathRevision = 0
  var sessionId: String?
  private var sessionHistoryStart: Int?
  private var sessionHistoryAnchorId: String?
  private(set) var sessionSnapshot: (generation: Int, json: String)?
  private(set) var retainedSessions: [String] = []
  private var sessionWatchers = SessionSubscriptions()
  var reservedSessions: [String] = []
  private var reserveScope = UUID()
  var externalReserveCounts: [String: Int] = [:]
  private var sessionLiveInGeneration: Set<String> = []
  private var sessionTerminationCounts: [String: Int] = [:]
  private(set) var quarantinedSessions: Set<String> = []
  private static let maxTerminationsBeforeQuarantine = 2
  private static let overflowSessionPayload = #"{"v":1,"overflow":true}"#
  var previewWatchers: [String: [UUID: @MainActor (String) -> Void]] = [:]
  var previewReserved: Set<String> = []
  private var recentPreviewPayloads: [SessionCacheKey: String] = [:]
  private var recentPreviewOrder: [SessionCacheKey] = []
  private static let maxRecentPreviewPayloads = 16
  var userId = ""
  private let localStore: LocalStore
  private let cacheOutbox: @MainActor (DataRuntime, String, String) -> OutboxStore?
  typealias ScheduleSessionWrite = @MainActor (@escaping @MainActor () -> Void) -> Task<Void, Never>
  private let scheduleSessionWrite: ScheduleSessionWrite
  private var pendingSessionWrites: [SessionCacheKey: PendingSessionWrite] = [:]
  private var syncedSessions: Set<SessionCacheKey> = []
  private var activeWorkSessions: Set<SessionCacheKey> = []
  private var lastDispatchedSession: [SessionCacheKey: (page: SessionCachePage, ticket: Int)] = [:]
  private(set) var sessionWriteDispatchCount = 0
  let billing = WorkspaceBilling()
  private var cacheErrorShown = false
  // One diagnostic per opened session: every later projection of an oversized session repeats the same outcome.
  private var overflowReported: String?
  private var timer: Timer?
  private let envelopeDecodeQueue = DispatchQueue(label: "ai.lody.mobile.runtime-envelope-decode", qos: .userInitiated)
  var isTimerArmed: Bool { timer != nil }
  var pendingSessionWriteCount: Int { pendingSessionWrites.count }
  var attachmentTasks: [String: Task<AttachmentBlocks, Error>] = [:]
  var attachmentAttempts: [String: UUID] = [:]
  var grantTask: URLSessionDataTask?
  var prefetchedGrant: (value: RuntimeContract.Grant, requestedAt: ContinuousClock.Instant)?
  var grantWaiters: [String] = []
  var channel: RuntimeChannel?
  var contractReady = false
  private var webViewStarted = false
  private var handshakeDeferred = false
  var githubTasks: [String: Task<Void, Never>] = [:]
  var shareTasks: [String: Task<Void, Never>] = [:]
  var e2eeCloudTasks: [String: Task<Void, Never>] = [:]
  var e2eeAttachmentTasks: [String: Task<Void, Never>] = [:]

  var cachedE2EEContentTokenCredential: (workspaceId: String, userId: String, credential: String)?
  private var attachmentTokenRefreshTasks: [String: Task<String?, Never>] = [:]
  var health = RuntimeHealth()
  private var pingPending = false
  var workspace: String?
  private(set) var invitationIsCurrent: (@MainActor () -> Bool)?
  private var hasScope: Bool { workspace != nil || invitationIsCurrent != nil }
  private var workspaceGenesisHash: String?
  var owner = ""
  var generation = 0
  var chatCloudMachines: ChatCloudMachines?
  var backgrounded = false
  private(set) var phase = "stopped"
  private var reason = ""
  private var lastPresenceLiveness: (state: RuntimeContract.MachinePresenceState, online: [String])?
  private var lastPresenceEvent: RuntimeContract.MachinePresence?
  private var restartLimitReached: Bool { phase == "failed" && reason == "restart_limit" }
  private var lastStartReason = ""
  private var acknowledgements = 0
  var backgroundProbe = false
  var probeUpdates = 0
  var probeBackgroundUpdates = 0
  private let observers = NotificationObservers()
  private let hasCustomBackend: Bool
  private let rustClientFactory: RustRuntimeBackend.ClientFactory?
  private let backendKindResolver: @MainActor () -> DataRuntimeBackendKind
  private let isBackgroundedProvider: @MainActor () -> Bool
  private var pendingEngineSwitchReopen = false
  let modePins: WorkspaceModePins
  static func resolvedDefaultBackendKind(
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) -> DataRuntimeBackendKind {
    MobileLodyClientFactory.enforceRustLinkedIfRequired(environment: environment)
    guard MobileLodyClientFactory.isRustLinked else { return .webview }
    if let raw = environment["LODY_USE_RUST_RUNTIME"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
       !raw.isEmpty {
      if raw == "1" || raw == "true" || raw == "yes" {
        return .rust
      }
      if raw == "0" || raw == "false" || raw == "no" {
        return .webview
      }
    }
    return LodyPreferences.rustRuntimeEnabled ? .rust : .webview
  }

  private(set) var activeBackend: any DataRuntimeBackend = PlaceholderInitBackend.shared
  var onRuntimeStart: (() -> Void)?
  var backendKind: DataRuntimeBackendKind { activeBackend.kind }
  private(set) var lifecycleCoordinator: RuntimeLifecycleCoordinator!
  private enum CatalogWait: Equatable {
    case idle, receiving(until: TimeInterval), paused(remaining: TimeInterval)
    case deferred, refreshing(until: TimeInterval)
  }
  // A committed revision only identifies the local projection. Widget
  // freshness is checked separately against the current remote streams.
  private var catalogCycle = 0
  private var committedCycle: Int?
  private var committedRevision = 0
  private let widgetClock: () -> Date
  private var rustBaselines = 0
  private var rustPull: (after: Int, date: Date)?
  private(set) var pullingCatalog = false
  private var rustBaselineAt: Date? {
    guard let rustPull, rustBaselines > rustPull.after else { return nil }
    return rustPull.date
  }
  private(set) var widgetPresence: HomeWidgetProjection.LiveSessions = [:]
  private var catalogDecoder = CatalogDecoder() {
    didSet { invalidateWidgetCatalog() }
  }
  private func invalidateWidgetCatalog() {
    catalogCycle += 1
    committedCycle = nil
    rustPull = nil
    pullingCatalog = false
    widgetPresence.removeAll()
  }
  private var catalogWait = CatalogWait.idle
  private var catalogFailureEpoch = 0
  var widgetCatalog: HomeWidgetCoordinator.Catalog? {
    guard !backgrounded, phase == "live", committedCycle == catalogCycle else { return nil }
    return .init(cycle: catalogCycle, revision: committedRevision, rustBaselineAt: rustBaselineAt)
  }
  var onWidgetInputsChanged: (() -> Void)?
  var onCatalogUpdate: ((_ owner: String, _ state: String, _ update: CatalogDelta.Update?) -> Void)?
  var onMachinePresence: ((_ owner: String, _ presence: RuntimeContract.MachinePresence?) -> Void)?
  var knownRepos: [String: String] = [:]
  private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

  init(
    localStore: LocalStore,
    cacheOutbox: @escaping @MainActor (DataRuntime, String, String) -> OutboxStore? = {
      OutboxSession.shared.cacheTarget(runtime: $0, user: $1, workspace: $2)
    },
    scheduleSessionWrite: @escaping ScheduleSessionWrite = { flush in
      Task { @MainActor in
        do { try await Task.sleep(for: .seconds(15)) } catch { return }
        guard !Task.isCancelled else { return }
        flush()
      }
    },
    backend: (any DataRuntimeBackend)? = nil,
    preferredBackend: DataRuntimeBackendKind? = nil,
    widgetClock: @escaping () -> Date = Date.init,
    rustClientFactory: RustRuntimeBackend.ClientFactory? = nil,
    backendKindResolver: (@MainActor () -> DataRuntimeBackendKind)? = nil,
    isBackgroundedProvider: (@MainActor () -> Bool)? = nil,
    modePins: WorkspaceModePins = .shared,
    backgroundTaskManager: (any BackgroundTaskManaging)? = nil,
    sendDrainTimeoutNanoseconds: UInt64 = RuntimeLifecycleCoordinator.defaultSendDrainTimeoutNanoseconds,
    hasInFlightSends: (@MainActor () -> Bool)? = nil
  ) {
    self.localStore = localStore
    self.widgetClock = widgetClock
    self.cacheOutbox = cacheOutbox
    self.scheduleSessionWrite = scheduleSessionWrite
    self.hasCustomBackend = backend != nil || preferredBackend != nil
    self.modePins = modePins
    self.rustClientFactory = rustClientFactory
    self.backendKindResolver = backendKindResolver ?? { Self.resolvedDefaultBackendKind() }
    self.isBackgroundedProvider = isBackgroundedProvider ?? { UIApplication.shared.applicationState == .background }
    MobileLodyClientFactory.enforceRustLinkedIfRequired()
    super.init()
    let inFlightSends: @MainActor () -> Bool = hasInFlightSends ?? { [weak self] in
      SessionBackgroundTasks.shared.debugCount > 0 || !(self?.attachmentTasks.isEmpty ?? true)
    }
    if let backend {
      self.activeBackend = backend
    } else {
      let resolvedKind = preferredBackend ?? self.backendKindResolver()
      let available = MobileLodyClientFactory.isRustLinked || rustClientFactory != nil || backendKindResolver != nil
      self.activeBackend = makeBackend(for: available ? resolvedKind : .webview)
    }
    DiagnosticsStore.shared.setBackendKind(self.activeBackend.kind.rawValue)
    self.lifecycleCoordinator = RuntimeLifecycleCoordinator(
      backgroundTaskManager: backgroundTaskManager ?? UIApplicationBackgroundTaskManager.shared,
      sendDrainTimeoutNanoseconds: sendDrainTimeoutNanoseconds,
      hasInFlightSends: inFlightSends,
      onBeforeSuspend: { [weak self] in
        guard let self else { return }
        self.backgrounded = true
        self.sendStreamsPath()
        switch self.catalogWait {
        case .receiving(let deadline): self.catalogWait = .paused(remaining: deadline - self.now)
        case .refreshing:
          // The channel timeout continues in the background. Discard its reply.
          self.catalogDecoder = CatalogDecoder()
          self.catalogWait = .deferred
        default: break
        }
        self.disarmTimer()
        self.flushPendingSessionWrites()
      },
      onRestoreFromDrain: { [weak self] in
        guard let self else { return }
        self.backgrounded = false
        if self.activeBackend.kind == .webview {
          self.resumeWebView(wasSuspended: false)
        } else {
          self.resumeCatalogWait()
          self.emitStatus()
        }
      },
      performSuspend: { [weak self] drainTimeoutMs in
        self?.activeBackend.suspend(drainTimeoutMs: drainTimeoutMs)
      },
      performResume: { [weak self] in
        guard let self else { return }
        // A cancelled drain never suspended the backend and has no new sync to await.
        self.invalidateWidgetCatalog()
        self.backgrounded = false
        self.activeBackend.resume()
        if self.backendKind == .rust { self.resumeCatalogWait() }
      },
      performTrimMemory: { [weak self] in
        self?.activeBackend.trimMemory()
        ContentStore.shared.clearAll()
        MarkdownInlineMediaCache.shared.clearAll()
        SessionPreviewCache.shared.clearAll()
        LodyImagePipeline.clearAllMemoryCaches()
      }
    )
    observers.add(NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.enterBackground() }
    })
    observers.add(NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.handleMemoryWarning() }
    })
    for notification in [UIApplication.willEnterForegroundNotification, UIApplication.didBecomeActiveNotification] {
      observers.add(NotificationCenter.default.addObserver(forName: notification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.resumeFromBackground() }
      })
    }
  }

  private func makeBackend(for kind: DataRuntimeBackendKind) -> any DataRuntimeBackend {
    switch kind {
    case .webview:
      return WebViewRuntimeBackend(runtime: self)
    case .rust:
      let backend = RustRuntimeBackend(
        modePins: modePins,
        clientFactory: rustClientFactory,
        hasInFlightUploads: { [weak self] in !(self?.attachmentTasks.isEmpty ?? true) },
        isBackgrounded: { [weak self] in self?.backgrounded ?? false },
        onStatePublish: { [weak self] state, reason in
          guard let self else { return }
          if state == "starting" {
            self.resetCatalogDecoder()
            self.health.started(at: self.now)
            self.contractReady = false
          } else if state == "live" {
            self.health.acknowledged(at: self.now)
            let reReady = self.contractReady && reason == "rust_ready"
            if reReady { self.resetCatalogDecoder() }
            let needsRestore = (!self.contractReady || reReady) &&
              (!self.retainedSessions.isEmpty || self.sessionId != nil || !self.reservedSessions.isEmpty)
            self.contractReady = true
            if needsRestore { self.restoreSessions() }
          } else if state == "stopped" || state == "failed" || state == "offline" {
            self.resetCatalogDecoder()
            self.contractReady = false
          }
          self.publish(state, reason: reason)
        },
        onRuntimeEvent: { [weak self] event in self?.handle(event) }
      )
      backend.beginCatalogPull = { [weak self] in
        guard let self else { return { _ in } }
        let cycle = self.catalogCycle, baseline = self.rustBaselines, start = self.widgetClock()
        self.pullingCatalog = true
        return { [weak self] success in
          guard let self, self.catalogCycle == cycle else { return }
          self.pullingCatalog = false
          guard success, !self.backgrounded else { return }
          // The reset frames and the RPC result travel on different queues.
          // Either can arrive first. Require both within this foreground cycle.
          self.rustPull = (baseline, start)
          self.onWidgetInputsChanged?()
        }
      }
      return backend
    }
  }

  func willResignActive() {
    lifecycleCoordinator.handleWillResignActive()
  }

  func notifySendFinished() {
    lifecycleCoordinator.notifyInFlightSendsChanged()
    // A send can finish during teardown. Resolve the latest preference after that stack unwinds.
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.applyBackendPreference()
      if let rust = self.activeBackend as? RustRuntimeBackend {
        rust.applyPendingRouteSwitchIfIdle()
      }
    }
  }

  func handleMemoryWarning() {
    lifecycleCoordinator.handleDidReceiveMemoryWarning()
  }

  func enterBackground() {
    guard hasScope else { return }
    lifecycleCoordinator.handleDidEnterBackground(owner: owner, generation: generation)
  }

  func resumeFromBackground() {
    guard hasScope, backgrounded else { return }
    lifecycleCoordinator.handleForegroundSignal(owner: owner, generation: generation)
    applyBackendPreference()
  }

  func lockE2EE(_ target: E2EELockTarget) {
    guard target.applies(to: workspace) else { return }
    dropPendingSessionWrites()
    resetCatalogDecoder()
    clearE2EECredentialCaches()
    activeBackend.lockE2EE(target)
    KeychainKekCustody.shared.clearMemoryCache()
  }

  fileprivate func clearE2EECredentialCaches() {
    if let workspace { E2EESessionStore.shared.invalidateAttachmentToken(for: workspace) }
    cachedE2EEContentTokenCredential = nil
    for task in attachmentTokenRefreshTasks.values { task.cancel() }
    attachmentTokenRefreshTasks.removeAll()
  }

  fileprivate func suspendWebView() {
    health.suspend(at: now)
    publishPresenceUnknown()
    dispatch(RuntimeContract.Calls.SetActive.self, .init(active: false))
  }

  fileprivate func resumeWebView(wasSuspended: Bool) {
    if wasSuspended {
      recordRuntime("runtime_resume", phase: phase, reason: reason, extra: [
        "hasView": String(webView != nil), "contractReady": String(contractReady),
        "handshakeDeferred": String(handshakeDeferred),
      ])
    }
    health.resume(at: now)
    guard let view = webView else {
      guard !restartLimitReached else { return }
      if health.startupExpired(at: now) { publish("failed", reason: "restart_limit"); return }
      build(reason: "foreground")
      return
    }
    attachToHostWindow(view)
    armTimer()
    if wasSuspended { dispatch(RuntimeContract.Calls.SetActive.self, .init(active: true)) }
    // A short background drain may never send SetActive(false).
    sendStreamsPath()
    if handshakeDeferred {
      handshakeDeferred = false
      handshake(view)
    }
    tick()
  }

  func applyBackendPreference() {
    guard !hasCustomBackend, !backgrounded, let workspace, SessionBackgroundTasks.shared.debugCount == 0,
          backendKind != backendKindResolver() else { return }
    start(workspace: workspace, owner: owner, userId: userId, genesisHash: workspaceGenesisHash)
  }

  /// Borrow the catalog's runtime if present. Otherwise the invite page owns only an account;
  /// a membership update can replace it through normal workspace startup at any time.
  func performInvitation<C: RuntimeCall>(
    _ call: C.Type, _ params: C.Params, accountId: String, owner inviteOwner: String,
    manual: Bool, isCurrent: @escaping @MainActor () -> Bool
  ) async throws -> C.Result {
    guard C.method == RuntimeContract.Calls.E2eeInviteJoin.method || C.method == RuntimeContract.Calls.E2eeRefresh.method,
          isCurrent(), !accountId.isEmpty, !backgrounded, !isBackgroundedProvider(), !Task.isCancelled else { throw Self.notReady }
    if !hasScope {
      invitationIsCurrent = isCurrent
      userId = accountId
      owner = inviteOwner
      health = RuntimeHealth()
      if let rust = activeBackend as? RustRuntimeBackend {
        generation += 1
        rust.startInviteAccount(owner: owner, userId: accountId)
        guard rust.isStarted else { stop(); throw Self.notReady }
      } else {
        DataRuntimeDiagnostics.requireWebViewAllowed()
        build(reason: "invitation")
      }
      lifecycleCoordinator.bindScope(owner: owner, generation: generation)
    }
    func current() -> Bool {
      isCurrent() && userId == accountId && (workspace != nil || owner == inviteOwner) && !backgrounded && !Task.isCancelled
    }
    guard current() else { throw Self.notReady }
    if backendKind == .webview {
      if restartLimitReached, manual {
        health = RuntimeHealth()
        build(reason: "manual_retry")
      }
      // Hello alone does not bind the account used by join and the inactive ledger check.
      let deadline = now + 20
      while !webViewStarted {
        guard current(), webView != nil, now < deadline else { throw Self.notReady }
        try await Task.sleep(for: .milliseconds(100))
      }
    }
    guard current() else { throw Self.notReady }
    let scope = generation
    let result: C.Result
    if workspace == nil, let channel {
      result = try await channel.call(call, params)
    } else {
      result = try await activeBackend.performRuntimeCall(call, params, timeout: nil, e2ee: true)
    }
    guard current(), generation == scope else { throw Self.notReady }
    return result
  }

  func start(workspace: String, owner: String, userId: String, genesisHash: String? = nil) {
    if self.workspace == nil, hasScope { stop() }
    if !hasCustomBackend {
      let targetKind = backendKindResolver()
      if activeBackend.kind != targetKind {
        // Retire the engine, keeping the current session and subscriptions for restoreSessions.
        lifecycleCoordinator.resetForStop()
        flushPendingSessionWrites()
        clearE2EECredentialCaches()
        E2EESessionStore.shared.clearAll()
        pendingEngineSwitchReopen = true
        cancelUploads()
        disarmTimer()
        activeBackend.stop(owner: nil)
        activeBackend = makeBackend(for: targetKind)
        DiagnosticsStore.shared.setBackendKind(activeBackend.kind.rawValue)
      }
    }
    onRuntimeStart?()
    guard modePins.allowsRuntime(workspace) else { stop(); return }
    if self.workspace != workspace || self.userId != userId {
      pendingEngineSwitchReopen = false
      resetSessionState()
    }
    if activeBackend.kind == .webview { disposeView() }
    else { resetCatalogDecoder(); generation += 1 }
    self.userId = userId
    self.workspace = workspace
    self.workspaceGenesisHash = genesisHash
    self.owner = owner
    health = RuntimeHealth()
    E2EESessionStore.shared.attachmentTokenRefresher = { [weak self] wsId in
      await self?.refreshE2EEAttachmentToken(for: wsId, forceRefresh: true)
    }
    E2EESessionStore.shared.workspaceRefresher = { [weak self] wsId in
      await self?.refreshE2EEWorkspace(wsId)
    }
    backgrounded = isBackgroundedProvider()
    if activeBackend.kind != .webview && !backgrounded {
      billing.warm(workspace: workspace, user: userId)
    }
    activeBackend.start(workspace: workspace, owner: owner, userId: userId, genesisHash: genesisHash)
    if activeBackend.kind != .webview {
      lifecycleCoordinator.bindScope(owner: owner, generation: generation, isBackground: backgrounded)
    }
  }

  fileprivate func startWebView(workspace: String, owner: String, userId: String, genesisHash: String? = nil) {
    cacheErrorShown = false
    if backgrounded {
      generation += 1
      lifecycleCoordinator.bindScope(owner: owner, generation: generation, isBackground: true)
      publish("background", reason: "paused")
    } else {
      billing.warm(workspace: workspace, user: userId)
      build(reason: "subscribe")
      lifecycleCoordinator.bindScope(owner: owner, generation: generation, isBackground: false)
    }
  }

  func stop(owner: String? = nil) {
    let matchesOwner = owner == nil || self.owner == owner
    guard matchesOwner else { return }
    pendingEngineSwitchReopen = false
    lifecycleCoordinator.resetForStop(owner: owner, generation: generation)
    resetSessionState()
    activeBackend.stop(owner: owner)
    resetCatalogDecoder()
    disarmTimer()
    invitationIsCurrent = nil
    workspace = nil
    workspaceGenesisHash = nil
    self.owner = ""
    userId = ""
    backgrounded = false
  }

  private func resetSessionState() {
    dropPendingSessionWrites()
    clearE2EECredentialCaches()
    cancelUploads()
    sessionId = nil
    sessionHistoryStart = nil
    sessionHistoryAnchorId = nil
    sessionSnapshot = nil
    retainedSessions = []
    reservedSessions = []
    reserveScope = UUID()
    externalReserveCounts = [:]
    sessionLiveInGeneration = []
    sessionTerminationCounts = [:]
    quarantinedSessions = []
    previewWatchers = [:]
    previewReserved = []
    recentPreviewPayloads = [:]
    recentPreviewOrder = []
    billing.clear()
    PromptSuggestionsStore.shared.clearLatest()
  }

  private func cancelUploads() {
    for task in attachmentTasks.values { task.cancel() }
    attachmentTasks.removeAll()
    attachmentAttempts.removeAll()
  }

  fileprivate func stopWebView(owner: String? = nil) {
    if let owner, self.owner != owner { return }
    disposeView()
    publish("stopped", reason: "unsubscribe")
  }

  /// Waits for a runtime that is starting on this workspace, for at most 20 seconds.
  func becomesReady(_ wsId: String) async -> Bool {
    let deadline = now + 20
    while !activeBackend.callsReady {
      guard workspace == wsId, !backgrounded, !restartLimitReached, now < deadline else { return false }
      try? await Task.sleep(nanoseconds: 100_000_000)
    }
    return workspace == wsId
  }

  /// Asks the runtime to try unlocking again, first rebuilding one that gave up restarting.
  private func refreshE2EEWorkspace(_ wsId: String) async {
    guard workspace == wsId, !backgrounded else { return }
    if let rust = activeBackend as? RustRuntimeBackend {
      if !rust.isStarted, !rust.isStartingRoute, rust.lastLockTarget == nil {
        rust.start(workspace: wsId, owner: owner, userId: userId, genesisHash: workspaceGenesisHash)
      }
      _ = try? await performE2EE(RuntimeContract.Calls.E2eeRefresh.self, .init(workspaceId: wsId), timeout: 60)
      return
    }
    if restartLimitReached {
      health = RuntimeHealth()
      build(reason: "manual_retry")
    }
    guard await becomesReady(wsId) else { return }
    // The outcome arrives as `e2eeStateChanged`.
    _ = try? await performE2EE(RuntimeContract.Calls.E2eeRefresh.self, .init(workspaceId: wsId), timeout: 60)
  }

  /// On-demand per-workspace singleflight refresh of the scoped E2EE `attachmentToken`
  /// via `e2eeContent:contentStreamsToken`. Fails closed if the workspace is no longer
  /// active/unlocked or the account/workspace changed mid-flight.
  func refreshE2EEAttachmentToken(for wsId: String, forceRefresh: Bool = false) async -> String? {
    let store = E2EESessionStore.shared
    let account = userId, scope = generation
    func current() -> Bool {
      !Task.isCancelled && generation == scope && workspace == wsId && userId == account
        && modePins.mode(wsId) == .e2ee && store.isUnlocked(wsId)
    }
    guard !wsId.isEmpty, !account.isEmpty, current() else { return nil }
    if forceRefresh { store.invalidateAttachmentToken(for: wsId) }
    else if let cached = store.attachmentToken(for: wsId) { return cached }

    if attachmentTokenRefreshTasks[wsId] == nil {
      attachmentTokenRefreshTasks[wsId] = Task {
        defer { if !Task.isCancelled { attachmentTokenRefreshTasks[wsId] = nil } }
        guard current() else { return nil }
        if let rust = activeBackend as? RustRuntimeBackend {
          // Rust owns the grant lifetime. Do not invent a TTL for a bare token.
          return await rust.refreshE2EEAttachmentToken(workspaceId: wsId, forceRefresh: forceRefresh)
        }
        guard let cred = cachedE2EEContentTokenCredential,
              cred.workspaceId == wsId, cred.userId == account, !cred.credential.isEmpty else { return nil }
        let result = await E2EECloud.execute(.convex(.init(
          kind: .action, path: "e2eeContent:contentStreamsToken", workspaceId: wsId,
          args: ["workspaceId": .string(wsId), "credential": .string(cred.credential)]
        )))
        guard current() else { return nil }
        return store.cacheAttachmentGrant(result, for: wsId)
      }
    }
    let token = await attachmentTokenRefreshTasks[wsId]?.value
    return current() ? token : nil
  }

  func status() -> [String: any Sendable] {
    var value = activeBackend.status()
    if backendKind == .rust {
      value["state"] = phase
      value["reason"] = reason
    }
    return value
  }

  fileprivate func webViewStatus() -> [String: any Sendable] {
    var value: [String: any Sendable] = [
      "backend": DataRuntimeBackendKind.webview.rawValue,
      "owner": owner,
      "generation": generation,
      "state": phase,
      "reason": reason,
      "acknowledgements": acknowledgements,
      "lastStartReason": lastStartReason,
    ]
    if backgroundProbe {
      value["probeBackgroundUpdates"] = probeBackgroundUpdates
      value["probeUpdates"] = probeUpdates
      value["backgroundTaskState"] = SessionBackgroundTasks.shared.debugState
      value["backgroundTaskCount"] = SessionBackgroundTasks.shared.debugCount
    }
    return value
  }
  private func publish(_ state: String, reason: String, update: CatalogDelta.Update? = nil) {
    if state != phase { recordRuntime("runtime_phase", phase: state, reason: reason) }
    self.phase = state; self.reason = reason
    // CatalogSession clears its visible list here. Forward the next live sample
    // even if the same machines are online before and after suspension.
    if CatalogPresence.resets(on: state) {
      lastPresenceLiveness = nil
      lastPresenceEvent = nil
    }
    emitStatus()
    onCatalogUpdate?(owner, state, update)
    if state == "live", pendingEngineSwitchReopen {
      pendingEngineSwitchReopen = false
      let userInfo: [AnyHashable: Any]? = workspace.map { ["workspaceId": $0] }
      NotificationCenter.default.post(
        name: .lodyDataRuntimeDidSwitchBackendLive,
        object: self,
        userInfo: userInfo
      )
    }
  }
  func cloudChatOptionsChanged() {
    emitStatus(["creationOptionsChanged": true])
  }

  private func emitStatus(_ extra: [String: Any] = [:]) {
    let event = (status() as [String: Any]).merging(extra, uniquingKeysWith: { _, new in new })
    if sessionSnapshot?.generation != generation || ["starting", "background", "failed", "stopped"].contains(phase) {
      sessionSnapshot = nil
    }
    if let json = extra["session"] as? String { sessionSnapshot = (generation, json) }
    NotificationCenter.default.post(name: .lodyDataRuntimeEvent, object: self, userInfo: event)
  }
  private func publishPresenceUnknown() {
    lastPresenceLiveness = nil
    lastPresenceEvent = nil
    PromptSuggestionsStore.shared.clearLatest()
    emitStatus()
    onMachinePresence?(owner, nil)
  }
  private func build(reason: String) {
    guard activeBackend.kind == .webview, hasScope else { return }
    disposeView(); lastStartReason = reason; generation += 1; sessionLiveInGeneration = []; lifecycleCoordinator.syncScope(owner: owner, generation: generation); health.started(at: now); acknowledgements = 0
    let view = RuntimeDocument.makeWebView(handler: self, delegate: self)
    // A signature drift silently drops the optional policy witness, and with it the navigation guard.
    assert(responds(to: #selector(webView(_:decidePolicyFor:decisionHandler:) as (WKWebView, WKNavigationAction, @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) -> Void)))
    webView = view
    if workspace != nil { observeStreamsPath(view) }
    attachToHostWindow(view)
    publish("starting", reason: reason)
    armTimer()
    if backgroundProbe {
      view.loadHTMLString(Self.backgroundProbeHTML, baseURL: URL(string: "https://lody.ai"))
      return
    }
    do {
      if let workspace, modePins.allowsPlaintextOnlyFeature(workspace) {
        fetchGrant(allowCached: true)
      }
      try RuntimeDocument.load(in: view, bundle: Bundle.main)
    } catch { disposeView(); publish("failed", reason: "missing_resource") }
  }
  private func armTimer() {
    guard timer == nil, !backgrounded, webView != nil || backendKind == .rust else { return }
    let timer = Timer(timeInterval: 2, repeats: true) { [weak self] timer in
      guard self != nil else { timer.invalidate(); return }
      MainActor.assumeIsolated { self?.tick() }
    }
    timer.tolerance = 0.5
    self.timer = timer
    RunLoop.main.add(timer, forMode: .common)
  }
  private func disarmTimer() {
    timer?.invalidate()
    timer = nil
  }
  // One path observer per live runtime. Never retain or send SSIDs or addresses.
  private func observeStreamsPath(_ view: WKWebView) {
    let monitor = NWPathMonitor()
    streamsMonitor = monitor
    monitor.pathUpdateHandler = { [weak self, weak view] path in
      MainActor.assumeIsolated {
        guard let self, let view, self.webView === view, self.streamsPath != path else { return }
        self.streamsPath = path
        if !self.backgrounded { self.sendStreamsPath() }
      }
    }
    monitor.start(queue: .main)
  }

  private func sendStreamsPath() {
    guard contractReady, activeBackend.kind == .webview, let path = streamsPath else { return }
    let transport: RuntimeContract.StreamsPathParamsTransport
    if path.usesInterfaceType(.wifi) { transport = .wifi }
    else if path.usesInterfaceType(.cellular) { transport = .cellular }
    else if path.usesInterfaceType(.wiredEthernet) { transport = .wired }
    else { transport = .other }
    streamsPathRevision += 1
    dispatch(RuntimeContract.Calls.StreamsPath.self, .init(
      revision: streamsPathRevision, foreground: !backgrounded, available: path.status == .satisfied,
      constrained: path.isConstrained, expensive: path.isExpensive, transport: transport))
  }

  private func disposeView() {
    streamsMonitor?.cancel()
    streamsMonitor = nil
    streamsPath = nil
    streamsPathRevision = 0
    resetCatalogDecoder()
    flushPendingSessionWrites()
    SessionBackgroundTasks.shared.finishAll(owner: owner)
    cancelUploads()
    disarmTimer()
    grantTask?.cancel(); grantTask = nil; grantWaiters.removeAll(); prefetchedGrant = nil
    channel?.close("runtime_replaced"); channel = nil; contractReady = false; handshakeDeferred = false
    webViewStarted = false
    githubTasks.values.forEach { $0.cancel() }; githubTasks.removeAll()
    shareTasks.values.forEach { $0.cancel() }; shareTasks.removeAll()
    e2eeCloudTasks.values.forEach { $0.cancel() }; e2eeCloudTasks.removeAll()
    e2eeAttachmentTasks.values.forEach { $0.cancel() }; e2eeAttachmentTasks.removeAll()
    pingPending = false
    let old = webView; webView = nil
    old?.configuration.userContentController.removeScriptMessageHandler(forName: "dataRuntime")
    old?.navigationDelegate = nil
    old?.stopLoading()
    old?.removeFromSuperview()
  }
  /// Keeps the runtime WebView attached to the foreground window hierarchy so iOS WebKit
  /// does not aggressively suspend WebContent / NetworkStorageManager (which aborts active
  /// IndexedDB transactions and stalls pooled Streams WebSockets).
  private func attachToHostWindow(_ view: WKWebView) {
    guard view.superview == nil else { return }
    let window = hostWindow ?? activeForegroundWindow()
    guard let window else { return }
    view.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
    view.alpha = 0.01
    view.isUserInteractionEnabled = false
    view.isAccessibilityElement = false
    view.accessibilityElementsHidden = true
    window.insertSubview(view, at: 0)
  }
  private func activeForegroundWindow() -> UIWindow? {
    let windows = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .flatMap(\.windows)
    return windows.first(where: \.isKeyWindow) ?? windows.first
  }
  func recover(_ reason: String) {
    guard activeBackend.kind == .webview, hasScope else { return }
    recordRuntime("runtime_recover", phase: phase, reason: reason, extra: ["hasView": String(webView != nil)])
    if backgrounded { disposeView(); publish("background", reason: reason); return }
    var newlyQuarantinedSessionId: String?
    if reason == "process_terminated" {
      // Drop background retained sessions after a WebContent crash so they do not re-trigger OOM on rebuild.
      retainedSessions.removeAll()
      if let id = sessionId, !id.isEmpty, !quarantinedSessions.contains(id), !sessionLiveInGeneration.contains(id) {
        let count = (sessionTerminationCounts[id] ?? 0) + 1
        sessionTerminationCounts[id] = count
        if count >= Self.maxTerminationsBeforeQuarantine {
          quarantinedSessions.insert(id)
          sessionTerminationCounts.removeValue(forKey: id)
          reservedSessions.removeAll { $0 == id }
          newlyQuarantinedSessionId = id
          DiagnosticsStore.shared.record("session-sync", "session_quarantined", fields: [
            "session": DiagnosticsStore.correlation(id), "generation": String(generation),
          ])
        }
      }
    }
    if let quarantinedId = newlyQuarantinedSessionId {
      // Isolating the crashing session lets the remaining workspace recover immediately
      // without being trapped behind restart_limit.
      health = RuntimeHealth()
      build(reason: reason)
      emitStatus(["sessionId": quarantinedId, "session": Self.overflowSessionPayload])
      return
    }
    if health.allowRestart(at: now) { build(reason: reason) }
    else { disposeView(); publish("failed", reason: "restart_limit") }
  }
  private func resumeCatalogWait() {
    guard catalogWait != .idle else { return }
    armTimer()
    tick()
  }

  private func tick() {
    guard !backgrounded else { return }
    switch catalogWait {
    case .paused(let remaining): catalogWait = .receiving(until: now + remaining)
    case .deferred: requestCatalogBaseline()
    case .receiving(let deadline) where now >= deadline: requestCatalogBaseline()
    case .refreshing(let deadline) where now >= deadline:
      resetCatalogDecoder()
      publish("offline", reason: "catalog_refresh_timeout")
    default: break
    }
    guard webView != nil else {
      if catalogWait == .idle { disarmTimer() }
      return
    }
    if health.timedOut(at: now) { recover(health.ready ? "heartbeat_timeout" : "startup_timeout"); return }
    guard health.ready, contractReady, !pingPending, let channel else { return }
    // Skip redundant cross-WebView Ping IPC when recent JS traffic already proved liveness.
    guard now - health.lastAck >= 4 else { return }
    pingPending = true
    Task { @MainActor [weak self] in
      let alive = (try? await channel.call(RuntimeContract.Calls.Ping.self, .init())) != nil
      guard let self, self.channel === channel else { return }
      self.pingPending = false
      if alive { self.health.acknowledged(at: self.now); self.acknowledgements += 1 }
    }
  }
  func dispatch<C: RuntimeCall>(_ call: C.Type, _ params: C.Params) {
    activeBackend.dispatchRuntimeCall(call, params, operation: nil)
  }
  func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
    guard let view = webView, message.webView === view, message.frameInfo.isMainFrame,
          let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
    switch type {
    case "ready":
      guard !health.ready, hasScope else { return }
      health.acknowledged(at: now)
      publish("syncing", reason: "runtime_ready")
      handshake(view)
    case "envelope":
      guard let envelope = body["envelope"] as? String else { return }
      if health.ready { health.acknowledged(at: now) }
      guard let channel else { return }
      envelopeDecodeQueue.async {
        let decoded = RuntimeChannel.decode(envelope)
        DispatchQueue.main.async {
          MainActor.assumeIsolated { [weak channel] in
            channel?.receive(decoded)
          }
        }
      }
    case "backgroundProbe":
      guard backgroundProbe else { return }
      probeUpdates += 1
      if UIApplication.shared.applicationState == .background { probeBackgroundUpdates += 1 }
      emitStatus()
    default: break
    }
  }
  private var currentCacheOutbox: OutboxStore? {
    guard let workspace, !userId.isEmpty, allowsSessionCache(workspace),
          let outbox = cacheOutbox(self, userId, workspace),
          outbox.key == OutboxStores.key(user: userId, workspace: workspace),
          outbox.generation == localStore.generation else { return nil }
    return outbox
  }

  // Rust reports completed queue moves synchronously, without the WebView's
  // receipt event. Bind success to the exact staged move before suspending.
  func rustQueueConfirmation(sessionId: String, cid: String?, revision: String?,
                             sourceId: String? = nil, target: String? = nil) -> (@MainActor () -> Void)? {
    guard backendKind == .rust, let cid, let outbox = currentCacheOutbox,
          let staged = outbox.snapshot.turns(sessionId).first(where: {
            $0.needsQueueRecovery && outbox.isMoving($0.key) && $0.steerTarget == target &&
            $0.send["queueSourceCid"] == .string(cid) && $0.send["queueSourceRevision"]?.string == revision &&
            (target == nil || $0.send["queueSourceId"]?.string == sourceId)
          }) else { return nil }
    // A foreground projection can advance delivery while the reply is in
    // flight. Compare the identity of the move, then merge into its latest state.
    let scope = generation, key = staged.key, identity = staged.recoveryRequest(readOnly: false)
    return { [weak self, weak outbox] in
      guard let self, let outbox, self.generation == scope, self.currentCacheOutbox === outbox,
            outbox.isMoving(key), let current = outbox.snapshot.record(key),
            current.recoveryRequest(readOnly: false) == identity,
            case .update(let next) = current.applyingReconcileResult(target == nil ? .accepted : .steerApplied)
      else { return }
      outbox.put(next, replacing: current)
    }
  }

  func receiveSessionCache(_ value: RuntimeContract.SessionCacheEvent) {
    if let receipt = value.steerReceipt {
      currentCacheOutbox?.receiveSteer(receipt, sessionId: value.sessionId)
      // A receipt by itself does not finish background work on this session.
      if value.session == nil && value.backgroundWork == nil { return }
    }
    receiveSession(value.sessionId, session: value.session, synced: value.synced,
      work: value.backgroundWork.map { ($0.id, $0.state.rawValue) }, active: false)
  }

  func receiveSession(_ id: String, session: String?, synced: Bool?, work: (id: String, state: String)?, active: Bool, historyStart: Int? = nil, historyAnchorId: String? = nil) {
    if let work { SessionBackgroundTasks.shared.update(id: work.id, state: work.state, owner: owner) }
    let key: SessionCacheKey? = if let workspace, !userId.isEmpty {
      SessionCacheKey(userId: userId, workspace: workspace, id: id)
    } else {
      nil
    }
    let workFinished: Bool
    if let key {
      let isActiveWork = work.map { Self.activeWorkStates.contains($0.state) } ?? false
      let isTerminalWork = work.map { Self.terminalWorkStates.contains($0.state) } ?? false
      let wasActiveWork = activeWorkSessions.contains(key)
      if isActiveWork {
        activeWorkSessions.insert(key)
        workFinished = false
      } else {
        activeWorkSessions.remove(key)
        workFinished = isTerminalWork || wasActiveWork
      }
    } else {
      workFinished = false
    }
    guard let session else {
      if workFinished, let key { flushPendingSessionWrite(for: key) }
      return
    }
    let fits = session.utf8.count <= 12 * 1024 * 1024
    let isOverflowPayload = session == Self.overflowSessionPayload
    if synced == true {
      sessionLiveInGeneration.insert(id)
      sessionTerminationCounts.removeValue(forKey: id)
      quarantinedSessions.remove(id)
    }
    if fits && !isOverflowPayload {
      if let key {
        recordPreviewPayload(session, for: key)
      }
      if let watchers = previewWatchers[id], !watchers.isEmpty {
        for watcher in watchers.values { watcher(session) }
      }
    }
    if fits, !isOverflowPayload, synced == true, let key, allowsSessionCache(key.workspace) {
      let isInitialSync = syncedSessions.insert(key).inserted
      enqueueSessionWrite(session, for: key, immediate: isInitialSync || workFinished)
    } else if workFinished, let key {
      flushPendingSessionWrite(for: key)
    }
    guard active, id == sessionId else { return }
    if fits, !isOverflowPayload, synced == true || historyStart != nil { sessionHistoryStart = historyStart }
    if fits, !isOverflowPayload, synced == true || historyAnchorId != nil { sessionHistoryAnchorId = historyAnchorId }
    if !fits, overflowReported != id {
      overflowReported = id
      DiagnosticsStore.shared.record("session-sync", "session_overflow", fields: [
        "session": DiagnosticsStore.correlation(id), "sessionBytes": String(session.utf8.count),
      ])
    }
    let payload = fits ? session : Self.overflowSessionPayload
    emitStatus(["sessionId": id, "session": payload])
  }
  private func allowsSessionCache(_ workspace: String) -> Bool {
    E2EESessionStore.shared.allowsWorkspaceContent(workspace, mode: modePins.mode(workspace))
  }
  private func enqueueSessionWrite(_ session: String, for key: SessionCacheKey, immediate: Bool) {
    // An identical page from a new runtime or after a store clear still
    // needs its own commit before it can cover any pending inputs.
    let page = SessionCachePage(generation: generation, storeGeneration: localStore.generation, json: session)
    if lastDispatchedSession[key]?.page == page {
      pendingSessionWrites.removeValue(forKey: key)?.task?.cancel()
      return
    }
    // A live Rust subscription can repeat a synced page indefinitely.
    // Update the payload without moving the first pending write's deadline.
    if !immediate, let pending = pendingSessionWrites[key],
       pending.page.generation == page.generation, pending.page.storeGeneration == page.storeGeneration {
      pendingSessionWrites[key]?.page = page
      return
    }
    pendingSessionWrites[key]?.task?.cancel()
    let pending = PendingSessionWrite(key: key, page: page)
    if immediate {
      pendingSessionWrites.removeValue(forKey: key)
      dispatchSessionWrite(pending)
      return
    }
    var scheduled = pending
    scheduled.task = scheduleSessionWrite { [weak self] in
      self?.flushPendingSessionWrite(for: key)
    }
    pendingSessionWrites[key] = scheduled
  }
  private func flushPendingSessionWrite(for key: SessionCacheKey) {
    guard var pending = pendingSessionWrites.removeValue(forKey: key) else { return }
    pending.task?.cancel()
    pending.task = nil
    dispatchSessionWrite(pending)
  }
  func flushPendingSessionWrites() {
    let keys = Array(pendingSessionWrites.keys)
    for key in keys {
      flushPendingSessionWrite(for: key)
    }
  }
  private func dropPendingSessionWrites() {
    for pending in pendingSessionWrites.values {
      pending.task?.cancel()
    }
    pendingSessionWrites.removeAll()
    syncedSessions.removeAll()
    activeWorkSessions.removeAll()
    lastDispatchedSession.removeAll()
  }
  private func dispatchSessionWrite(_ pending: PendingSessionWrite) {
    guard pending.key.workspace == workspace,
          pending.key.userId == userId,
          pending.page.generation == generation,
          pending.page.storeGeneration == localStore.generation,
          !pending.key.userId.isEmpty,
          allowsSessionCache(pending.key.workspace) else { return }
    guard lastDispatchedSession[pending.key]?.page != pending.page else { return }
    // A → B → A can produce identical JSON with different Outbox inputs.
    // Only the last write may publish or invalidate its coverage.
    sessionWriteDispatchCount += 1
    let ticket = sessionWriteDispatchCount
    lastDispatchedSession[pending.key] = (pending.page, ticket)
    let generation = pending.page.generation
    let storeGeneration = pending.page.storeGeneration
    let key = pending.key
    let session = pending.page.json
    let outbox = cacheOutbox(self, key.userId, key.workspace)
    let turns = outbox?.snapshot.turns(key.id) ?? []
    if !turns.isEmpty { outbox?.cacheWillChange(sessionId: key.id) }
    LocalStore.queue.async { [weak self, weak outbox] in
      guard let self else { return }
      let result = Result {
        try self.localStore.writeSession(session, userId: key.userId, workspace: key.workspace, id: key.id, generation: storeGeneration)
      }
      let committed = (try? result.get()) == true
      let coverage = committed ? OutboxCacheCoverage(session, turns: turns) : nil
      DispatchQueue.main.async { [weak self, weak outbox] in
        guard let self, self.generation == generation, self.workspace == key.workspace, self.userId == key.userId,
              self.lastDispatchedSession[key]?.ticket == ticket else { return }
        guard let coverage else {
          // A skipped or failed write cannot suppress a retry of the identical snapshot.
          self.lastDispatchedSession[key] = nil
          guard case .failure = result, !self.cacheErrorShown else { return }
          self.cacheErrorShown = true
          self.emitStatus(["reason": "session_cache_failed"])
          return
        }
        guard !turns.isEmpty, let outbox, outbox.generation == storeGeneration,
              self.localStore.generation == storeGeneration, self.allowsSessionCache(key.workspace),
              self.cacheOutbox(self, key.userId, key.workspace) === outbox else { return }
        outbox.cacheCommitted(sessionId: key.id, copies: coverage.copies)
      }
    }
  }
  func recoverIfRestartLimitReached() {
    activeBackend.recoverIfRestartLimitReached()
  }
  fileprivate func recoverWebViewIfRestartLimitReached() {
    guard restartLimitReached, !backgrounded, workspace != nil else { return }
    health = RuntimeHealth()
    build(reason: "create_retry")
  }
  func reconnectSession(_ id: String, recoverRestartLimit: Bool = false) {
    if backendKind == .rust { openSession(id); return }
    guard workspace != nil, phase != "stopped", reason != "protocol_mismatch" else { return }
    if restartLimitReached {
      guard recoverRestartLimit, !backgrounded, sessionId == id else { return }
      health = RuntimeHealth()
      build(reason: "manual_retry")
      return
    }
    openSession(id)
  }
  func openSession(_ id: String) {
    if sessionId != id { sessionHistoryStart = nil; sessionHistoryAnchorId = nil; sessionSnapshot = nil; overflowReported = nil }
    sessionId = id
    if quarantinedSessions.contains(id) {
      emitStatus(["sessionId": id, "session": Self.overflowSessionPayload])
      return
    }
    activeBackend.openSession(.init(sessionId: id, historyStart: sessionHistoryStart, historyAnchorId: sessionHistoryAnchorId))
  }
  func loadOlderSession(_ id: String) {
    activeBackend.loadOlderSession(id)
  }
  fileprivate func loadOlderWebViewSession(_ id: String) {
    dispatch(RuntimeContract.Calls.LoadOlderSession.self, .init(sessionId: id))
  }
  func watchSession(_ id: String) {
    sessionWatchers.retain(id)
    openSession(id)
    if restartLimitReached { emitStatus() }
  }
  // A replaced chat page can deinit after its successor opened the same session.
  func unwatchSession(_ id: String) {
    if sessionWatchers.release(id) { closeSession(id) }
  }
  func closeSession(_ id: String) {
    ContentStore.shared.clear(session: id)
    MarkdownInlineMediaCache.shared.clear(session: id)
    retainedSessions.removeAll { $0 == id }
    if let workspace, !userId.isEmpty {
      flushPendingSessionWrite(for: SessionCacheKey(userId: userId, workspace: workspace, id: id))
    }
    guard sessionId == id else { return }
    sessionId = nil
    sessionHistoryStart = nil
    sessionHistoryAnchorId = nil
    sessionSnapshot = nil
    activeBackend.closeSession(id)
    emitStatus()
  }
  fileprivate func closeWebViewSession(_ id: String) {
    dispatch(RuntimeContract.Calls.CloseSession.self, .init())
  }
  func ensureSession(_ id: String) async throws {
    guard !quarantinedSessions.contains(id) else {
      throw RuntimeFailure(code: "session_limit", retryable: false)
    }
    guard let workspace, !id.isEmpty, modePins.allowsRuntime(workspace), sessionCallsReady else {
      throw RuntimeFailure(code: "not_ready", retryable: true)
    }
    try Task.checkCancellation()
    let scope = reserveScope, backend = activeBackend, started = generation
    externalReserveCounts[id, default: 0] += 1
    do {
      try await backend.ensureSession(id)
      try Task.checkCancellation()
      guard reserveScope == scope, generation == started, activeBackend === backend else {
        throw RuntimeFailure(code: "runtime_replaced", retryable: true)
      }
    } catch {
      // A WebView rebuild retains reservations. A scope reset invalidates them all.
      if reserveScope == scope { releaseReserve(id) }
      throw error
    }
  }

  /// Latest in-memory session envelope JSON for a quick context-menu tail preview.
  func cachedPreviewJSON(userId: String, workspaceId: String, sessionId: String) -> String? {
    guard !userId.isEmpty, !workspaceId.isEmpty, !sessionId.isEmpty else { return nil }
    return recentPreviewPayloads[SessionCacheKey(userId: userId, workspace: workspaceId, id: sessionId)]
  }

  /// Non-disruptively loads a session's latest window for context-menu preview without replacing
  /// the foreground session or sending read receipts. Returns a cancel closure to release the peek.
  func peekSession(_ id: String, onUpdate: @escaping @MainActor (String) -> Void) -> @MainActor () -> Void {
    guard let workspace, !userId.isEmpty, !id.isEmpty, modePins.allowsRuntime(workspace) else {
      return {}
    }
    let token = UUID()
    previewWatchers[id, default: [:]][token] = onUpdate
    let key = SessionCacheKey(userId: userId, workspace: workspace, id: id)
    if let cached = recentPreviewPayloads[key] {
      onUpdate(cached)
    }
    let needsFetch = sessionId != id && !previewReserved.contains(id) && !quarantinedSessions.contains(id)
    var fetchTask: Task<Void, Never>?
    if needsFetch, sessionCallsReady {
      previewReserved.insert(id)
      let scopeWorkspace = workspace
      let scopeGeneration = generation
      fetchTask = Task { @MainActor [weak self] in
        guard let self, !Task.isCancelled, self.workspace == scopeWorkspace, self.generation == scopeGeneration else { return }
        do {
          try await self.activeBackend.ensureSession(id)
        } catch {
          // Preview falls back gracefully to cached or empty state on failure.
        }
        guard self.workspace == scopeWorkspace, self.generation == scopeGeneration else { return }
        if self.previewWatchers[id]?.isEmpty ?? true {
          self.releasePreviewReserve(id)
        }
      }
    }
    return { [weak self] in
      fetchTask?.cancel()
      guard let self else { return }
      self.previewWatchers[id]?.removeValue(forKey: token)
      if self.previewWatchers[id]?.isEmpty == true {
        self.previewWatchers.removeValue(forKey: id)
        self.releasePreviewReserve(id)
      }
    }
  }

  private func releasePreviewReserve(_ id: String) {
    guard previewReserved.remove(id) != nil else { return }
    guard (externalReserveCounts[id] ?? 0) == 0 else { return }
    reservedSessions.removeAll { $0 == id }
    dispatch(RuntimeContract.Calls.ReleaseReserve.self, .init(sessionId: id))
  }

  private func recordPreviewPayload(_ session: String, for key: SessionCacheKey) {
    recentPreviewPayloads[key] = session
    recentPreviewOrder.removeAll { $0 == key }
    recentPreviewOrder.append(key)
    while recentPreviewOrder.count > Self.maxRecentPreviewPayloads {
      let evicted = recentPreviewOrder.removeFirst()
      recentPreviewPayloads.removeValue(forKey: evicted)
    }
  }
  private func handshake(_ view: WKWebView) {
    self.channel?.close("runtime_replaced")
    let channel = RuntimeChannel(generation: generation, post: { [weak view] envelope in
      guard let view else { return }
      RuntimeDocument.deliver(envelope, to: view)
    })
    channel.onEvent = { [weak self] event in self?.handle(event) }
    channel.onRequest = { [weak self] id, request in self?.handle(id, request) }
    self.channel = channel
    let generation = self.generation
    Task { @MainActor [weak self, weak view] in
      let outcome: Result<RuntimeContract.HelloResult, RuntimeFailure>
      do { outcome = .success(try await channel.call(RuntimeContract.Calls.Hello.self, .init(protocol: RuntimeContract.version, gen: generation, catalogDeltas: true))) }
      catch { outcome = .failure(error as? RuntimeFailure ?? RuntimeFailure(code: "handshake_failed")) }
      guard let self, let view, self.webView === view, self.channel === channel else { return }
      if case .success(let hello) = outcome, hello.protocol == RuntimeContract.version,
         Set(RuntimeContract.runtimeMethods).isSubset(of: hello.methods) {
        self.contractReady = true
        if self.workspace == nil {
          let started = try? await channel.call(RuntimeContract.Calls.StartInviteAccount.self, .init(accountId: self.userId))
          guard self.webView === view, self.channel === channel else { return }
          guard started != nil else { self.recover("start_failed"); return }
          self.health.startupCompleted()
          self.webViewStarted = true
          return
        }
        self.sendStreamsPath()
        self.startRuntime(view)
        return
      }
      if case .failure(let failure) = outcome, failure.code != "protocol_mismatch" {
        if self.backgrounded { self.handshakeDeferred = true }
        else { self.recover("handshake_failed") }
        return
      }
      self.disposeView()
      self.publish("failed", reason: "protocol_mismatch")
    }
  }
  private func startRuntime(_ view: WKWebView) {
    DataRuntimeDiagnostics.requireWebViewAllowed()
    guard let workspace, let channel else { return }
    let mode = modePins.mode(workspace)
    guard mode == .plaintext || mode == .e2ee else { stop(); return }
    let startMode: RuntimeContract.StartParamsWorkspaceMode = mode == .e2ee ? .e2ee : .plaintext
    let genesis = mode == .e2ee ? (workspaceGenesisHash ?? modePins.genesisHash(workspace)) : nil
    let device = UIDevice.current
    let deviceName = device.name.trimmingCharacters(in: .whitespacesAndNewlines)
    let deviceModel = DeviceModelName.current.trimmingCharacters(in: .whitespacesAndNewlines)
    let osVersion = device.systemVersion.trimmingCharacters(in: .whitespacesAndNewlines)
    let appVersion = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let deviceProfile = RuntimeContract.E2eeDeviceProfile(
      client: .mobile,
      name: deviceName.isEmpty ? nil : deviceName,
      model: deviceModel.isEmpty ? nil : deviceModel,
      os: "iOS",
      osVersion: osVersion.isEmpty ? nil : osVersion,
      appVersion: appVersion.isEmpty ? nil : appVersion
    )
    // The runtime cannot see the member's role; Home also withdraws actions once the role is read later.
    let params = RuntimeContract.StartParams(
      workspaceId: workspace, userId: userId, active: !backgrounded, knownRepos: knownRepos,
      workspaceReadOnly: WorkspaceMembers.readOnly(userId: userId, workspaceId: workspace),
      nativeRepoStorage: true,
      workspaceMode: startMode,
      genesisHash: genesis,
      deviceProfile: deviceProfile,
      serviceLocator: BackendEnvironment.site
    )
    Task { @MainActor [weak self, weak view] in
      let started = (try? await channel.call(RuntimeContract.Calls.Start.self, params)) != nil
      guard let self, let view, self.webView === view, self.channel === channel else { return }
      guard started else { self.recover("start_failed"); return }
      self.health.startupCompleted()
      self.webViewStarted = true
      self.restoreSessions()
    }
  }

  private func restoreSessions() {
    let activeId = sessionId.flatMap { $0.isEmpty ? nil : $0 }
    let current = activeId.flatMap { quarantinedSessions.contains($0) ? nil : $0 }
    let ids = retainedSessions.filter { !quarantinedSessions.contains($0) }
    let reserved = reservedSessions.filter { !quarantinedSessions.contains($0) }
    if !ids.isEmpty || current != nil || !reserved.isEmpty {
      dispatch(RuntimeContract.Calls.RestoreSessions.self, .init(
        ids: ids, current: current, reserved: reserved,
        historyStart: sessionHistoryStart, historyAnchorId: sessionHistoryAnchorId))
    }
    if let activeId, quarantinedSessions.contains(activeId) {
      emitStatus(["sessionId": activeId, "session": Self.overflowSessionPayload])
    }
  }

  func resetCatalogDecoder() {
    catalogDecoder = CatalogDecoder()
    catalogWait = .idle
  }

  private func requestCatalogBaseline() {
    if case .refreshing = catalogWait { return }
    guard activeBackend.callsReady else { return }
    guard !backgrounded else {
      catalogWait = .deferred
      return
    }
    // Replacing the decoder fences queued work and any earlier refresh reply.
    let decoder = CatalogDecoder()
    catalogDecoder = decoder
    catalogWait = .refreshing(until: now + 30)
    armTimer()
    publish("syncing", reason: "catalog_revision_gap")
    Task { @MainActor [weak self] in
      guard let self, self.catalogDecoder === decoder else { return }
      do { _ = try await self.perform(RuntimeContract.Calls.RequestCatalog.self, .init()) }
      catch {
        guard self.catalogDecoder === decoder,
              case .refreshing = self.catalogWait else { return }
        self.resetCatalogDecoder()
        if let rust = self.activeBackend as? RustRuntimeBackend {
          rust.recordBackendError(operation: "request_catalog", error: error)
        }
        self.publish("offline", reason: "catalog_refresh_failed")
      }
    }
  }

  private func receiveCatalog(_ input: CatalogDelta.Input) {
    let decoder = catalogDecoder
    let epoch = catalogFailureEpoch
    let cycle = catalogCycle
    decoder.submit(input) { [weak self, weak decoder] output in
      guard let self, self.catalogDecoder === decoder else { return }
      switch output {
      case .started:
        if self.catalogWait == .idle {
          self.catalogWait = self.backgrounded ? .paused(remaining: 30) : .receiving(until: self.now + 30)
          self.armTimer()
        }
      case .gap:
        if DataRuntimeDiagnostics.webViewForbidden {
          Logger(subsystem: "ai.lody.mobile", category: "DataRuntime").error("CatalogDelta.gap")
        }
        if epoch == self.catalogFailureEpoch { self.requestCatalogBaseline() }
      case .limit:
        self.catalogWait = .idle
        self.publish("failed", reason: "catalog_limit")
      case .committed(let update):
        if DataRuntimeDiagnostics.webViewForbidden, let catalog = update?.catalog {
          Logger(subsystem: "ai.lody.mobile", category: "DataRuntime").notice("Catalog committed machines=\(catalog.machineIds.count) projects=\(catalog.projects.count) sessions=\(catalog.sessions.count)")
        }
        // An old revision's heartbeat cannot satisfy a pending baseline request.
        guard update != nil || self.catalogWait == .idle else { return }
        self.catalogWait = .idle
        // A sync failure may have reached the UI while this revision was decoding.
        guard epoch == self.catalogFailureEpoch else {
          if let update { self.onCatalogUpdate?(self.owner, self.phase, update) }
          return
        }
        let becameLive = self.phase != "live"
        let wasAvailable = self.widgetCatalog != nil
        if cycle == self.catalogCycle, case .synced(let revision) = input {
          // Ready asks the Rust SDK for a remote pull followed by a reset
          // baseline. A heartbeat or an incremental replay cannot replace it.
          if self.backendKind == .rust, update?.isBaseline == true { self.rustBaselines += 1 }
          self.committedCycle = cycle
          self.committedRevision = revision
        }
        if becameLive || update != nil {
          self.publish("live", reason: "synced", update: update)
          let options: CatalogDelta.OptionsChange = becameLive ? .configuration : (update?.optionsChange ?? .unchanged)
          if options != .unchanged {
            // Quota-only revisions still refresh in-app usage. The offline
            // picker does not display usage and needs no new capability payload.
            self.emitStatus(["creationOptionsChanged": true,
                             "shareOptionsChanged": options == .configuration])
          }
        } else if !wasAvailable && self.widgetCatalog != nil {
          // Reusing unchanged rows can start a tail check, never renew by itself.
          self.onWidgetInputsChanged?()
        }
      }
    }
  }

  private func handle(_ event: RuntimeContract.Event) {
    // An invitation's unverified offer must not publish a mode pin or unlock native content.
    guard workspace != nil else { return }
    switch event {
    case .catalog:
      requestCatalogBaseline()
    case .catalogDelta(let frame):
      receiveCatalog(.frame(frame))
    case .synced(let value):
      receiveCatalog(.synced(value.revision))
    case .syncError(let value):
      catalogFailureEpoch += 1
      invalidateWidgetCatalog()
      if value.reason == .catalogLimit { resetCatalogDecoder() }
      publish("offline", reason: value.reason.rawValue)
      if let rust = activeBackend as? RustRuntimeBackend {
        rust.handleSyncError(value.reason)
      }
    case .agentProvidersChanged(let value):
      NotificationCenter.default.post(name: .lodyProvidersChanged, object: value, userInfo: ["scopeKey": "\(userId):\(workspace ?? "")"])
    case .agentRolesChanged:
      NotificationCenter.default.post(name: .lodyRolesChanged, object: nil, userInfo: ["scopeKey": "\(userId):\(workspace ?? "")"])
    case .mcpCatalogChanged:
      NotificationCenter.default.post(name: .lodyMcpCatalogChanged, object: nil, userInfo: ["scopeKey": "\(userId):\(workspace ?? "")"])
    case .agentProviderAuthChanged(let value):
      NotificationCenter.default.post(name: .lodyProviderAuthChanged, object: value, userInfo: ["scopeKey": "\(userId):\(workspace ?? "")"])
    case .agentProviderOperationProgress(let value):
      NotificationCenter.default.post(name: .lodyProviderOperationProgress, object: value, userInfo: ["scopeKey": "\(userId):\(workspace ?? "")"])
    case .agentProviderRefreshProgress(let value):
      NotificationCenter.default.post(name: .lodyProviderRefreshProgress, object: value, userInfo: ["scopeKey": "\(userId):\(workspace ?? "")"])
    case .shareProgress(let value):
      NotificationCenter.default.post(name: .lodyShareProgress, object: value)
    case .widgetPresence(let value):
      guard !backgrounded, backendKind == .webview, let workspace,
            modePins.allowsPlaintextOnlyFeature(workspace) else { return }
      let entries = Dictionary(value.sessions.map { ($0.sessionId, $0) }, uniquingKeysWith: { _, last in last })
      guard widgetPresence != entries else { return }
      widgetPresence = entries
      onWidgetInputsChanged?()
    case .machinePresence(let value):
      guard !backgrounded, value.onlineMachineIds.reduce(0, { $0 + $1.utf8.count }) <= 1024 * 1024 else { return }
      if lastPresenceEvent == value { return }
      lastPresenceEvent = value
      let nextLiveness = (state: value.state, online: value.onlineMachineIds)
      let livenessChanged = lastPresenceLiveness?.state != nextLiveness.state || lastPresenceLiveness?.online != nextLiveness.online
      lastPresenceLiveness = nextLiveness
      if livenessChanged {
        reason = "machine_presence"
        emitStatus(["creationOptionsChanged": true])
      }
      onMachinePresence?(owner, value)
    case .promptSuggestions(let value):
      guard !backgrounded, let workspace, !workspace.isEmpty,
            modePins.allowsPlaintextOnlyFeature(workspace) else { return }
      PromptSuggestionsStore.shared.apply(workspaceId: workspace, entries: value.suggestions)
    case .creationOptionsChanged:
      emitStatus(["creationOptionsChanged": true])
    case .e2eeStateChanged(let value):
      guard !userId.isEmpty else { return }
      if value.state != .plaintext, !value.workspaceId.isEmpty {
        let slug = AuthSession.shared.snapshot.account?.workspaces.first(where: { $0.id == value.workspaceId })?.slug
        SealedNotificationWorkspaces.markEncrypted(workspaceId: value.workspaceId, slug: slug)
      }
      if value.state != .unlocked {
        attachmentTokenRefreshTasks.removeValue(forKey: value.workspaceId)?.cancel()
        E2EESessionStore.shared.invalidateAttachmentToken(for: value.workspaceId)
        // Keep a verified local unlock on a transient read, never its remote credentials.
        if value.workspaceId == workspace, E2EEWorkspaceState(event: value).isConnectionFailure,
           let current = E2EESessionStore.shared.state(for: value.workspaceId), current.isUnlocked,
           value.genesisHash == nil || value.genesisHash == current.genesisHash { return }
      }
      if value.state == .revoked, !value.workspaceId.isEmpty {
        let account = userId
        let id = value.workspaceId
        StreamsGrantKeychain.clear(workspaceId: id, userId: account)
        lockE2EE(.workspace(WorkspaceId(id), .deviceRevoked))
        if workspace == id {
          if let sessionId {
            ContentStore.shared.clear(session: sessionId)
            MarkdownInlineMediaCache.shared.clear(session: sessionId)
          }
          resetSessionState()
        }
        if backendKind != .rust { SealedNotificationKeys.remove(workspaceId: id) }
        PushNotifications.shared.removeDelivered(workspaceId: id)
        Task { [localStore] in
          await RuntimeStorageCleanup.removeWorkspaceStorage(accountId: account, workspaceId: id, localStore: localStore)
        }
      } else if !value.workspaceId.isEmpty, E2EEWorkspaceState(event: value).clearsNotifications {
        if backendKind != .rust {
          SealedNotificationKeys.remove(workspaceId: value.workspaceId)
        }
        PushNotifications.shared.removeDelivered(workspaceId: value.workspaceId)
      }
      E2EESessionStore.shared.apply(value)
      NotificationCenter.default.post(name: .lodyE2EEStateChanged, object: value)
    case .sessionSubscriptions(let value):
      retainedSessions = value.ids.filter { !quarantinedSessions.contains($0) }
      reservedSessions = value.reserved.filter { !quarantinedSessions.contains($0) }
    case .session(let value):
      receiveSession(value.sessionId, session: value.session, synced: value.synced,
        work: value.backgroundWork.map { ($0.id, $0.state.rawValue) }, active: true,
        historyStart: value.historyStart, historyAnchorId: value.historyAnchorId)
    case .sessionCache(let value):
      receiveSessionCache(value)
    case .sessionTrace(let value):
      recordSessionTrace(value)
    case .todayPageUpdated(let value):
      guard let workspace, workspace == value.workspaceId,
            E2EESessionStore.shared.allowsWorkspaceContent(workspace, mode: modePins.mode(workspace)) else { return }
      NotificationCenter.default.post(name: .lodyTodayPageUpdated, object: value)
    case .todayDatesChanged(let value):
      guard let workspace, workspace == value.workspaceId,
            E2EESessionStore.shared.allowsWorkspaceContent(workspace, mode: modePins.mode(workspace)) else { return }
      NotificationCenter.default.post(name: .lodyTodayDatesChanged, object: value)
    case .diagnostic(let value):
      #if DEBUG
      NSLog("LodyRuntime stage=%@ stream=%@ code=%@", value.stage, value.stream, value.code ?? "")
      #endif
      recordRuntimeDiagnostic(value)
    }
  }
  func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
    decisionHandler(RuntimeDocument.allows(navigationAction) ? .allow : .cancel)
  }
  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { if self.webView === webView { recover("process_terminated") } }
  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { if self.webView === webView { recover("navigation_failed") } }
  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { if self.webView === webView { recover("navigation_failed") } }
}

extension Notification.Name {
  static let lodyE2EEStateChanged = Notification.Name("LodyE2EEStateChanged")
  static let lodyDataRuntimeDidSwitchBackendLive = Notification.Name("LodyDataRuntimeDidSwitchBackendLive")
}

@MainActor
private final class PlaceholderInitBackend: DataRuntimeBackend {
  static let shared = PlaceholderInitBackend()
  let kind: DataRuntimeBackendKind = .webview
  let callsReady = false
  func performRuntimeCall<C: RuntimeCall>(_ call: C.Type, _ params: C.Params, timeout: Double?, e2ee: Bool) async throws -> C.Result {
    throw RuntimeFailure(code: "not_ready", retryable: true)
  }
  func dispatchRuntimeCall<C: RuntimeCall>(_ call: C.Type, _ params: C.Params, operation: String?) {}
  func start(workspace: String, owner: String, userId: String, genesisHash: String?) {}
  func stop(owner: String?) {}
  func setActive(_ active: Bool) {}
  func suspend(drainTimeoutMs: UInt64) {}
  func resume() {}
  func trimMemory() {}
  func lockE2EE(_ target: E2EELockTarget) {}
  func recoverIfRestartLimitReached() {}
  func openSession(_ params: RuntimeContract.OpenSessionParams) {}
  func loadOlderSession(_ id: String) {}
  func closeSession(_ id: String) {}
  func ensureSession(_ id: String) async throws {}
  func status() -> [String: any Sendable] { [:] }
}
