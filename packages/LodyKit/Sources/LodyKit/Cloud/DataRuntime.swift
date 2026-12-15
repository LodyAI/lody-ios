import LodyRuntime
import os
import LodyCore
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
  func lockE2EE(reason: E2EELockReason)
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

  var callsReady: Bool { runtime.health.ready && runtime.contractReady && runtime.channel != nil }

  func performRuntimeCall<C: RuntimeCall>(_ call: C.Type, _ params: C.Params, timeout: Double?, e2ee: Bool) async throws -> C.Result {
    guard callsReady, let channel = runtime.channel else {
      throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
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
    guard runtime.contractReady, let channel = runtime.channel else { return }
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

  func lockE2EE(reason: E2EELockReason) {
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
    guard let channel = runtime.channel else { throw RuntimeFailure(code: "not_ready", retryable: true) }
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

  private struct PendingSessionWrite {
    let key: SessionCacheKey
    let session: String
    let generation: Int
    let storeGeneration: Int
    var task: Task<Void, Never>?
  }

  private static let activeWorkStates: Set<String> = ["syncing", "sent", "receiving"]
  private static let terminalWorkStates: Set<String> = ["completed", "waiting", "failed"]

  static weak var current: DataRuntime?
  weak var hostWindow: UIWindow?
  var webView: WKWebView?
  var sessionId: String?
  private var sessionHistoryStart: Int?
  private var sessionHistoryAnchorId: String?
  private(set) var sessionSnapshot: (generation: Int, json: String)?
  private var retainedSessions: [String] = []
  private var sessionWatchers = SessionSubscriptions()
  var reservedSessions: [String] = []
  var externalReserveCounts: [String: Int] = [:]
  var previewWatchers: [String: [UUID: @MainActor (String) -> Void]] = [:]
  var previewReserved: Set<String> = []
  private var recentPreviewPayloads: [SessionCacheKey: String] = [:]
  private var recentPreviewOrder: [SessionCacheKey] = []
  private static let maxRecentPreviewPayloads = 16
  var userId = ""
  private let localStore: LocalStore
  private let sessionCacheDebounceNanoseconds: UInt64
  private var pendingSessionWrites: [SessionCacheKey: PendingSessionWrite] = [:]
  private var syncedSessions: Set<SessionCacheKey> = []
  private var activeWorkSessions: Set<SessionCacheKey> = []
  private var lastDispatchedSession: [SessionCacheKey: String] = [:]
  private(set) var sessionWriteDispatchCount = 0
  let billing = WorkspaceBilling()
  private var cacheErrorShown = false
  // One diagnostic per opened session: every later projection of an oversized session repeats the same outcome.
  private var overflowReported: String?
  private var timer: Timer?
  var isTimerArmed: Bool { timer != nil }
  var pendingSessionWriteCount: Int { pendingSessionWrites.count }
  var attachmentTasks: [String: Task<Void, Never>] = [:]
  var attachmentAttempts: [String: UUID] = [:]
  var grantTask: URLSessionDataTask?
  var prefetchedGrant: (value: RuntimeContract.Grant, requestedAt: ContinuousClock.Instant)?
  var grantWaiters: [String] = []
  var channel: RuntimeChannel?
  var contractReady = false
  private var handshakeDeferred = false
  var githubTasks: [String: Task<Void, Never>] = [:]
  var shareTasks: [String: Task<Void, Never>] = [:]
  var e2eeCloudTasks: [String: Task<Void, Never>] = [:]
  var e2eeAttachmentTasks: [String: Task<Void, Never>] = [:]
  var cachedE2EEAttachmentToken: (workspaceId: String, token: String, expiresAt: Date)?
  var cachedE2EEContentTokenCredential: (workspaceId: String, userId: String, credential: String)?
  private var attachmentTokenRefreshTasks: [String: Task<String?, Never>] = [:]
  var health = RuntimeHealth()
  private var pingPending = false
  var workspace: String?
  private var workspaceGenesisHash: String?
  var owner = ""
  var generation = 0
  var backgrounded = false
  private(set) var phase = "stopped"
  private var reason = ""
  private var lastPresenceLiveness: (state: RuntimeContract.MachinePresenceState, online: [String])?
  private var restartLimitReached: Bool { phase == "failed" && reason == "restart_limit" }
  private var lastStartReason = ""
  private var acknowledgements = 0
  var backgroundProbe = false
  var probeUpdates = 0
  var probeBackgroundUpdates = 0
  private let observers = NotificationObservers()
  private let hasCustomBackend: Bool
  private let rustClientFactory: RustRuntimeBackend.ClientFactory
  let modePins: WorkspaceModePins
  nonisolated static let isRustRuntimeLinked: Bool = {
    #if canImport(LodyMobileUniffi)
    return true
    #else
    return false
    #endif
  }()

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
    if LodyPreferences.legacyWebViewFallbackEnabled {
      return .webview
    }
    return LodyPreferences.rustRuntimeEnabled ? .rust : .webview
  }

  private(set) var activeBackend: any DataRuntimeBackend = PlaceholderInitBackend.shared
  var backendKind: DataRuntimeBackendKind { activeBackend.kind }
  private(set) var lifecycleCoordinator: RuntimeLifecycleCoordinator!
  private enum CatalogWait: Equatable {
    case idle, receiving(until: TimeInterval), paused(remaining: TimeInterval)
    case deferred, refreshing(until: TimeInterval)
  }
  private var catalogDecoder = CatalogDecoder()
  private var catalogWait = CatalogWait.idle
  private var catalogFailureEpoch = 0
  var onCatalogUpdate: ((_ owner: String, _ state: String, _ update: CatalogDelta.Update?) -> Void)?
  var onMachinePresence: ((_ owner: String, _ presence: RuntimeContract.MachinePresence?) -> Void)?
  var knownRepos: [String: String] = [:]
  private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

  init(
    localStore: LocalStore,
    sessionCacheDebounceNanoseconds: UInt64 = 15_000_000_000,
    backend: (any DataRuntimeBackend)? = nil,
    preferredBackend: DataRuntimeBackendKind? = nil,
    rustClientFactory: RustRuntimeBackend.ClientFactory? = nil,
    modePins: WorkspaceModePins = .shared,
    backgroundTaskManager: (any BackgroundTaskManaging)? = nil,
    sendDrainTimeoutNanoseconds: UInt64 = RuntimeLifecycleCoordinator.defaultSendDrainTimeoutNanoseconds,
    hasInFlightSends: (@MainActor () -> Bool)? = nil
  ) {
    self.localStore = localStore
    self.sessionCacheDebounceNanoseconds = sessionCacheDebounceNanoseconds
    self.hasCustomBackend = backend != nil || preferredBackend != nil
    self.modePins = modePins
    self.rustClientFactory = rustClientFactory ?? { try MobileLodyClientFactory.makeClient(config: $0) }
    MobileLodyClientFactory.enforceRustLinkedIfRequired()
    super.init()
    if let backend {
      self.activeBackend = backend
    } else {
      let resolvedKind = preferredBackend ?? Self.resolvedDefaultBackendKind()
      let available = MobileLodyClientFactory.isRustLinked || rustClientFactory != nil
      self.activeBackend = makeBackend(for: available ? resolvedKind : .webview)
    }
    self.lifecycleCoordinator = RuntimeLifecycleCoordinator(
      backgroundTaskManager: backgroundTaskManager ?? UIApplicationBackgroundTaskManager.shared,
      sendDrainTimeoutNanoseconds: sendDrainTimeoutNanoseconds,
      hasInFlightSends: hasInFlightSends ?? { [weak self] in
        SessionBackgroundTasks.shared.debugCount > 0 || !(self?.attachmentTasks.isEmpty ?? true)
      },
      onBeforeSuspend: { [weak self] in
        guard let self else { return }
        self.backgrounded = true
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
        let apply: @MainActor () -> Void = {
          guard let self,
                self.workspace != nil,
                self.backgrounded,
                self.lifecycleCoordinator.isSuspendingOrSuspended(owner: self.owner, generation: self.generation) else {
            return
          }
          self.activeBackend.suspend(drainTimeoutMs: drainTimeoutMs)
        }
        if Thread.isMainThread {
          MainActor.assumeIsolated(apply)
        } else {
          DispatchQueue.main.async {
            MainActor.assumeIsolated(apply)
          }
        }
      },
      performResume: { [weak self] in
        guard let self else { return }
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
      return RustRuntimeBackend(
        modePins: modePins,
        clientFactory: rustClientFactory,
        onStatePublish: { [weak self] state, reason in
          guard let self else { return }
          if state == "starting" {
            self.health.started(at: self.now)
            self.contractReady = false
          } else if state == "live" {
            self.health.acknowledged(at: self.now)
            let needsRestore = !self.contractReady &&
              (!self.retainedSessions.isEmpty || self.sessionId != nil || !self.reservedSessions.isEmpty)
            self.contractReady = true
            if needsRestore { self.restoreSessions() }
          } else if state == "stopped" || state == "failed" || state == "offline" {
            self.resetCatalogDecoder()
            self.contractReady = false
          }
          self.publish(state, reason: reason)
        },
        onRuntimeEvent: { [weak self] event in self?.handle(event) },
        onE2eeState: { [weak self] state in
          self?.handle(.e2eeStateChanged(state.toRuntimeEvent()))
        },
        onTodayPageUpdated: { [weak self] payload in
          guard let self,
                self.workspace == payload.workspaceId,
                E2EESessionStore.shared.allowsWorkspaceContent(
                  payload.workspaceId,
                  mode: self.modePins.mode(payload.workspaceId)
                ) else { return }
          NotificationCenter.default.post(name: .lodyTodayPageUpdated, object: payload)
        },
        onTodayDatesChanged: { [weak self] event in
          guard let self,
                self.workspace == event.workspaceId,
                E2EESessionStore.shared.allowsWorkspaceContent(
                  event.workspaceId,
                  mode: self.modePins.mode(event.workspaceId)
                ) else { return }
          NotificationCenter.default.post(name: .lodyTodayDatesChanged, object: event)
        }
      )
    }
  }

  func willResignActive() {
    lifecycleCoordinator.handleWillResignActive()
  }

  func notifySendFinished() {
    lifecycleCoordinator.notifyInFlightSendsChanged()
  }

  func handleMemoryWarning() {
    lifecycleCoordinator.handleDidReceiveMemoryWarning()
  }

  func enterBackground() {
    guard workspace != nil else { return }
    lifecycleCoordinator.handleDidEnterBackground(owner: owner, generation: generation)
  }

  func resumeFromBackground() {
    guard workspace != nil, backgrounded else { return }
    lifecycleCoordinator.handleForegroundSignal(owner: owner, generation: generation)
  }

  func lockE2EE(workspaceId: String, reason: E2EELockReason) {
    guard !workspaceId.isEmpty, workspaceId == workspace else { return }
    dropPendingSessionWrites()
    lockE2EE(reason: reason)
  }

  func lockE2EE(reason: E2EELockReason) {
    resetCatalogDecoder()
    clearE2EECredentialCaches()
    activeBackend.lockE2EE(reason: reason)
    KeychainKekCustody.shared.clearMemoryCache()
  }

  fileprivate func clearE2EECredentialCaches() {
    cachedE2EEAttachmentToken = nil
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
    if handshakeDeferred {
      handshakeDeferred = false
      handshake(view)
    }
    tick()
  }

  func start(workspace: String, owner: String, userId: String, genesisHash: String? = nil) {
    if !hasCustomBackend {
      let targetKind = Self.resolvedDefaultBackendKind()
      if activeBackend.kind != targetKind {
        activeBackend.stop(owner: nil)
        activeBackend = makeBackend(for: targetKind)
      }
    }
    if activeBackend.kind != .webview {
      guard modePins.allowsRuntime(workspace) else { stop(); return }
      if self.workspace != workspace || self.userId != userId {
        dropPendingSessionWrites()
        clearE2EECredentialCaches()
        sessionId = nil; sessionHistoryStart = nil; sessionHistoryAnchorId = nil; sessionSnapshot = nil; retainedSessions = []; reservedSessions = []; externalReserveCounts = [:]; previewWatchers = [:]; previewReserved = []; recentPreviewPayloads = [:]; recentPreviewOrder = []; billing.clear()
      }
      resetCatalogDecoder()
      self.generation += 1
      self.workspace = workspace
      self.workspaceGenesisHash = genesisHash
      self.owner = owner
      self.userId = userId
      self.health = RuntimeHealth()
      E2EESessionStore.shared.attachmentTokenRefresher = { [weak self] wsId in
        await self?.refreshE2EEAttachmentToken(for: wsId, forceRefresh: true)
      }
      E2EESessionStore.shared.workspaceRefresher = { [weak self] wsId in
        await self?.refreshE2EEWorkspace(wsId)
      }
      self.backgrounded = UIApplication.shared.applicationState == .background
      self.lifecycleCoordinator.bindScope(owner: owner, generation: generation, isBackground: backgrounded)
    }
    activeBackend.start(workspace: workspace, owner: owner, userId: userId, genesisHash: genesisHash)
  }

  fileprivate func startWebView(workspace: String, owner: String, userId: String, genesisHash: String? = nil) {
    guard WorkspaceModePins.shared.allowsRuntime(workspace) else { stop(); return }
    if self.workspace != workspace || self.userId != userId {
      dropPendingSessionWrites()
      clearE2EECredentialCaches()
      sessionId = nil; sessionHistoryStart = nil; sessionHistoryAnchorId = nil; sessionSnapshot = nil; retainedSessions = []; reservedSessions = []; externalReserveCounts = [:]; previewWatchers = [:]; previewReserved = []; recentPreviewPayloads = [:]; recentPreviewOrder = []; billing.clear()
    }
    disposeView()
    self.userId = userId; cacheErrorShown = false
    self.workspace = workspace; self.workspaceGenesisHash = genesisHash; self.owner = owner; health = RuntimeHealth()
    E2EESessionStore.shared.attachmentTokenRefresher = { [weak self] wsId in
      await self?.refreshE2EEAttachmentToken(for: wsId, forceRefresh: true)
    }
    E2EESessionStore.shared.workspaceRefresher = { [weak self] wsId in
      await self?.refreshE2EEWorkspace(wsId)
    }
    backgrounded = UIApplication.shared.applicationState == .background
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
    lifecycleCoordinator.resetForStop(owner: owner, generation: generation)
    activeBackend.stop(owner: owner)
    resetCatalogDecoder()
    disarmTimer()
    dropPendingSessionWrites()
    clearE2EECredentialCaches()
    workspace = nil
    workspaceGenesisHash = nil
    self.owner = ""
    sessionId = nil
    sessionHistoryStart = nil
    sessionHistoryAnchorId = nil
    sessionSnapshot = nil
    retainedSessions = []
    reservedSessions = []
    externalReserveCounts = [:]
    previewWatchers = [:]
    previewReserved = []
    recentPreviewPayloads = [:]
    recentPreviewOrder = []
    userId = ""
    backgrounded = false
    billing.clear()
  }

  fileprivate func stopWebView(owner: String? = nil) {
    if let owner, self.owner != owner { return }
    dropPendingSessionWrites()
    clearE2EECredentialCaches()
    workspace = nil; workspaceGenesisHash = nil; sessionId = nil; sessionHistoryStart = nil; sessionHistoryAnchorId = nil; retainedSessions = []; reservedSessions = []; externalReserveCounts = [:]; previewWatchers = [:]; previewReserved = []; recentPreviewPayloads = [:]; recentPreviewOrder = []; userId = ""; billing.clear(); disposeView(); publish("stopped", reason: "unsubscribe")
  }

  /// Asks the runtime to try unlocking again, first rebuilding one that gave up restarting.
  private func refreshE2EEWorkspace(_ wsId: String) async {
    guard workspace == wsId, !backgrounded else { return }
    if let rust = activeBackend as? RustRuntimeBackend {
      if !rust.isStarted, rust.lastLockReason == nil {
        rust.start(workspace: wsId, owner: owner, userId: userId, genesisHash: workspaceGenesisHash)
      }
      _ = try? await performE2EE(RuntimeContract.Calls.E2eeRefresh.self, .init(workspaceId: wsId), timeout: 60)
      return
    }
    if restartLimitReached {
      health = RuntimeHealth()
      build(reason: "manual_retry")
    }
    let deadline = now + 20
    while !(health.ready && contractReady) {
      guard workspace == wsId, !backgrounded, !restartLimitReached, now < deadline else { return }
      try? await Task.sleep(nanoseconds: 100_000_000)
    }
    guard workspace == wsId else { return }
    // The outcome arrives as `e2eeStateChanged`.
    _ = try? await performE2EE(RuntimeContract.Calls.E2eeRefresh.self, .init(workspaceId: wsId), timeout: 60)
  }

  /// On-demand per-workspace singleflight refresh of the scoped E2EE `attachmentToken`
  /// via `e2eeContent:contentStreamsToken`. Fails closed if the workspace is no longer
  /// active/unlocked or the account/workspace changed mid-flight.
  func refreshE2EEAttachmentToken(for wsId: String, forceRefresh: Bool = false) async -> String? {
    guard !wsId.isEmpty,
          self.workspace == wsId,
          !self.userId.isEmpty,
          modePins.mode(wsId) == .e2ee,
          E2EESessionStore.shared.isUnlocked(wsId) else {
      return nil
    }
    if !forceRefresh,
       let cached = self.cachedE2EEAttachmentToken,
       cached.workspaceId == wsId,
       !cached.token.isEmpty,
       cached.expiresAt > Date() {
      E2EESessionStore.shared.setAttachmentToken(workspaceId: wsId, token: cached.token, expiresAt: cached.expiresAt)
      return cached.token
    }
    if forceRefresh {
      if self.cachedE2EEAttachmentToken?.workspaceId == wsId {
        self.cachedE2EEAttachmentToken = nil
      }
      E2EESessionStore.shared.invalidateAttachmentToken(for: wsId)
    }
    if let existing = attachmentTokenRefreshTasks[wsId] {
      return await existing.value
    }
    let expectedUser = self.userId
    if let rustBackend = activeBackend as? RustRuntimeBackend {
      let scope = generation
      let task = Task<String?, Never> { [weak self] in
        defer {
          if !Task.isCancelled { self?.attachmentTokenRefreshTasks.removeValue(forKey: wsId) }
        }
        guard let token = await rustBackend.refreshE2EEAttachmentToken(workspaceId: wsId),
              let self, !Task.isCancelled, self.generation == scope, self.workspace == wsId,
              self.userId == expectedUser, E2EESessionStore.shared.isUnlocked(wsId) else { return nil }
        // Rust owns the grant lifetime. Do not invent a TTL for a bare token.
        return token
      }
      attachmentTokenRefreshTasks[wsId] = task
      return await task.value
    }
    guard let cred = self.cachedE2EEContentTokenCredential,
          cred.workspaceId == wsId,
          cred.userId == expectedUser,
          !cred.credential.isEmpty else {
      return nil
    }
    let task = Task<String?, Never> { [weak self] in
      let params = RuntimeContract.E2eeCloudParams.convex(.init(
        kind: .action,
        path: "e2eeContent:contentStreamsToken",
        workspaceId: wsId,
        args: [
          "workspaceId": .string(wsId),
          "credential": .string(cred.credential),
        ]
      ))
      let result = await E2EECloud.execute(params)
      return await MainActor.run { [weak self] () -> String? in
        guard let self else { return nil }
        self.attachmentTokenRefreshTasks.removeValue(forKey: wsId)
        guard !Task.isCancelled,
              self.workspace == wsId,
              self.userId == expectedUser,
              modePins.mode(wsId) == .e2ee,
              E2EESessionStore.shared.isUnlocked(wsId),
              result.ok,
              case .object(let obj)? = result.value,
              case .string(let token)? = obj["attachmentToken"],
              !token.isEmpty else {
          return nil
        }
        let expiresIn: Double
        if case .number(let seconds)? = obj["expiresIn"] {
          expiresIn = seconds
        } else {
          expiresIn = 300
        }
        let expiresAt = Date().addingTimeInterval(max(10, expiresIn - 15))
        self.cachedE2EEAttachmentToken = (
          workspaceId: wsId,
          token: token,
          expiresAt: expiresAt
        )
        E2EESessionStore.shared.setAttachmentToken(
          workspaceId: wsId,
          token: token,
          expiresAt: expiresAt
        )
        return token
      }
    }
    attachmentTokenRefreshTasks[wsId] = task
    return await task.value
  }
  private static let pendingStorageClearKey = "lody.runtime.pendingIndexedDBClear"

  static func clearPersistentStorage() async {
    StreamsGrantKeychain.clear()
    E2EEKeychain.shared.clearAll()
    KeychainKekCustody.shared.clearMemoryCache()
    E2EESessionStore.shared.clearAll()
    ConvexCloud.clearCachedToken()
    await LodyImagePipeline.clearAuthenticatedCache()
    await withCheckedContinuation { continuation in
      RepoSqliteStore.queue.async {
        RepoSqliteStore.shared.clearAll()
        continuation.resume()
      }
    }
    let rustRepoDir = StorageProtection.rustRepoDirectory()
    if FileManager.default.fileExists(atPath: rustRepoDir.path) {
      try? FileManager.default.removeItem(at: rustRepoDir)
    }
    UserDefaults.standard.set(true, forKey: pendingStorageClearKey)
    let completed = await removeIndexedDBData(timeoutSeconds: 5)
    if !completed {
      DiagnosticsStore.shared.record("runtime", "indexeddb_clear_timeout")
    }
  }

  /// Removes one deleted workspace's rows; sign-out clears everything.
  static func removeWorkspaceStorage(accountId: String, workspaceId: String, localStore: LocalStore = .shared) async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      LocalStore.queue.async {
        do { try localStore.removeWorkspace(userId: accountId, workspaceId: workspaceId) }
        catch { DiagnosticsStore.shared.record("runtime", "workspace_cache_remove_failed") }
        continuation.resume()
      }
    }
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      RepoSqliteStore.queue.async {
        do { try RepoSqliteStore.shared.removeWorkspace(accountId: accountId, workspaceId: workspaceId) }
        catch { DiagnosticsStore.shared.record("runtime", "workspace_repo_remove_failed") }
        continuation.resume()
      }
    }
  }

  private static func removeIndexedDBData(timeoutSeconds: TimeInterval) async -> Bool {
    await withCheckedContinuation { continuation in
      @MainActor final class Gate {
        private var continuation: CheckedContinuation<Bool, Never>?
        var timer: Task<Void, Never>?
        init(_ continuation: CheckedContinuation<Bool, Never>) {
          self.continuation = continuation
        }
        func finish(_ value: Bool) {
          guard let continuation else { return }
          self.continuation = nil
          timer?.cancel()
          timer = nil
          continuation.resume(returning: value)
        }
      }
      let gate = Gate(continuation)
      gate.timer = Task { @MainActor in
        try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
        gate.finish(false)
      }
      WKWebsiteDataStore.default().removeData(
        ofTypes: [WKWebsiteDataTypeIndexedDBDatabases, WKWebsiteDataTypeLocalStorage],
        modifiedSince: .distantPast
      ) {
        Task { @MainActor in
          UserDefaults.standard.removeObject(forKey: pendingStorageClearKey)
          gate.finish(true)
        }
      }
    }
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
    emitStatus()
    onCatalogUpdate?(owner, state, update)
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
    emitStatus()
    onMachinePresence?(owner, nil)
  }
  private func build(reason: String) {
    guard activeBackend.kind == .webview, workspace != nil else { return }
    disposeView(); lastStartReason = reason; generation += 1; lifecycleCoordinator.syncScope(owner: owner, generation: generation); health.started(at: now); acknowledgements = 0
    let view = RuntimeDocument.makeWebView(handler: self, delegate: self)
    // A signature drift silently drops the optional policy witness, and with it the navigation guard.
    assert(responds(to: #selector(webView(_:decidePolicyFor:decisionHandler:) as (WKWebView, WKNavigationAction, @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) -> Void)))
    webView = view
    attachToHostWindow(view)
    publish("starting", reason: reason)
    armTimer()
    if backgroundProbe {
      view.loadHTMLString(Self.backgroundProbeHTML, baseURL: URL(string: "https://lody.ai"))
      return
    }
    do {
      if let workspace, WorkspaceModePins.shared.allowsPlaintextOnlyFeature(workspace) {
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
  private func disposeView() {
    resetCatalogDecoder()
    flushPendingSessionWrites()
    SessionBackgroundTasks.shared.finishAll(owner: owner)
    for task in attachmentTasks.values { task.cancel() }
    attachmentTasks.removeAll()
    attachmentAttempts.removeAll()
    disarmTimer()
    grantTask?.cancel(); grantTask = nil; grantWaiters.removeAll(); prefetchedGrant = nil
    channel?.close("runtime_replaced"); channel = nil; contractReady = false; handshakeDeferred = false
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
    guard activeBackend.kind == .webview, workspace != nil else { return }
    recordRuntime("runtime_recover", phase: phase, reason: reason, extra: ["hasView": String(webView != nil)])
    if backgrounded { disposeView(); publish("background", reason: reason); return }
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
      guard !health.ready, workspace != nil else { return }
      health.acknowledged(at: now)
      publish("syncing", reason: "runtime_ready")
      handshake(view)
    case "envelope":
      guard let envelope = body["envelope"] as? String else { return }
      if health.ready { health.acknowledged(at: now) }
      channel?.receive(envelope)
    case "backgroundProbe":
      guard backgroundProbe else { return }
      probeUpdates += 1
      if UIApplication.shared.applicationState == .background { probeBackgroundUpdates += 1 }
      emitStatus()
    default: break
    }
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
    if fits {
      if let key {
        recordPreviewPayload(session, for: key)
      }
      if let watchers = previewWatchers[id], !watchers.isEmpty {
        for watcher in watchers.values { watcher(session) }
      }
    }
    if fits, synced == true, let key, allowsSessionCache(key.workspace) {
      let isInitialSync = syncedSessions.insert(key).inserted
      enqueueSessionWrite(session, for: key, immediate: isInitialSync || workFinished)
    } else if workFinished, let key {
      flushPendingSessionWrite(for: key)
    }
    guard active, id == sessionId else { return }
    if fits, synced == true || historyStart != nil { sessionHistoryStart = historyStart }
    if fits, synced == true || historyAnchorId != nil { sessionHistoryAnchorId = historyAnchorId }
    if !fits, overflowReported != id {
      overflowReported = id
      DiagnosticsStore.shared.record("session-sync", "session_overflow", fields: [
        "session": DiagnosticsStore.correlation(id), "sessionBytes": String(session.utf8.count),
      ])
    }
    let payload = fits ? session : #"{"v":1,"overflow":true}"#
    emitStatus(["sessionId": id, "session": payload])
  }
  private func allowsSessionCache(_ workspace: String) -> Bool {
    E2EESessionStore.shared.allowsWorkspaceContent(workspace, mode: WorkspaceModePins.shared.mode(workspace))
  }
  private func enqueueSessionWrite(_ session: String, for key: SessionCacheKey, immediate: Bool) {
    if lastDispatchedSession[key] == session {
      pendingSessionWrites.removeValue(forKey: key)?.task?.cancel()
      return
    }
    pendingSessionWrites[key]?.task?.cancel()
    let pending = PendingSessionWrite(
      key: key,
      session: session,
      generation: generation,
      storeGeneration: localStore.generation,
      task: nil
    )
    if immediate {
      pendingSessionWrites.removeValue(forKey: key)
      dispatchSessionWrite(pending)
      return
    }
    var scheduled = pending
    let delay = sessionCacheDebounceNanoseconds
    scheduled.task = Task { @MainActor [weak self] in
      do {
        try await Task.sleep(nanoseconds: delay)
      } catch {
        return
      }
      guard !Task.isCancelled else { return }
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
          pending.generation == generation,
          !pending.key.userId.isEmpty,
          allowsSessionCache(pending.key.workspace) else { return }
    guard lastDispatchedSession[pending.key] != pending.session else { return }
    lastDispatchedSession[pending.key] = pending.session
    sessionWriteDispatchCount += 1
    let generation = pending.generation
    let storeGeneration = pending.storeGeneration
    let key = pending.key
    let session = pending.session
    LocalStore.queue.async { [weak self] in
      guard let self else { return }
      do { try self.localStore.writeSession(session, userId: key.userId, workspace: key.workspace, id: key.id, generation: storeGeneration) }
      catch {
        DispatchQueue.main.async { [weak self] in
          guard let self, self.generation == generation, self.workspace != nil, !self.cacheErrorShown else { return }
          self.cacheErrorShown = true
          self.emitStatus(["reason": "session_cache_failed"])
        }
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
    guard let workspace, !id.isEmpty, modePins.allowsRuntime(workspace), sessionCallsReady else {
      throw RuntimeFailure(code: "not_ready", retryable: true)
    }
    externalReserveCounts[id, default: 0] += 1
    do {
      try await activeBackend.ensureSession(id)
    } catch {
      let next = (externalReserveCounts[id] ?? 1) - 1
      if next > 0 { externalReserveCounts[id] = next } else { externalReserveCounts.removeValue(forKey: id) }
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
    let needsFetch = sessionId != id && !previewReserved.contains(id)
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
    let mode = WorkspaceModePins.shared.mode(workspace)
    guard mode == .plaintext || mode == .e2ee else { stop(); return }
    let startMode: RuntimeContract.StartParamsWorkspaceMode = mode == .e2ee ? .e2ee : .plaintext
    let genesis = mode == .e2ee ? (workspaceGenesisHash ?? WorkspaceModePins.shared.genesisHash(workspace)) : nil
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
      self.restoreSessions()
    }
  }

  private func restoreSessions() {
    let current = sessionId.flatMap { $0.isEmpty ? nil : $0 }
    dispatch(RuntimeContract.Calls.RestoreSessions.self, .init(
      ids: retainedSessions, current: current, reserved: reservedSessions,
      historyStart: sessionHistoryStart, historyAnchorId: sessionHistoryAnchorId))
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
        if self.phase != "live" || update != nil { self.publish("live", reason: "synced", update: update) }
        self.emitStatus(["creationOptionsChanged": true])
      }
    }
  }

  private func handle(_ event: RuntimeContract.Event) {
    switch event {
    case .catalog:
      requestCatalogBaseline()
    case .catalogDelta(let frame):
      receiveCatalog(.frame(frame))
    case .synced(let value):
      receiveCatalog(.synced(value.revision))
    case .syncError(let value):
      catalogFailureEpoch += 1
      if value.reason == .catalogLimit { resetCatalogDecoder() }
      publish("offline", reason: value.reason.rawValue)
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
    case .machinePresence(let value):
      guard !backgrounded, value.onlineMachineIds.reduce(0, { $0 + $1.utf8.count }) <= 1024 * 1024 else { return }
      let nextLiveness = (state: value.state, online: value.onlineMachineIds)
      let livenessChanged = lastPresenceLiveness?.state != nextLiveness.state || lastPresenceLiveness?.online != nextLiveness.online
      lastPresenceLiveness = nextLiveness
      if livenessChanged {
        reason = "machine_presence"
        emitStatus(["creationOptionsChanged": true])
      }
      onMachinePresence?(owner, value)
    case .creationOptionsChanged:
      emitStatus(["creationOptionsChanged": true])
    case .e2eeStateChanged(let value):
      guard !userId.isEmpty else { return }
      if value.state != .unlocked {
        attachmentTokenRefreshTasks.removeValue(forKey: value.workspaceId)?.cancel()
        if cachedE2EEAttachmentToken?.workspaceId == value.workspaceId {
          cachedE2EEAttachmentToken = nil
        }
        if cachedE2EEContentTokenCredential?.workspaceId == value.workspaceId {
          cachedE2EEContentTokenCredential = nil
        }
        E2EESessionStore.shared.invalidateAttachmentToken(for: value.workspaceId)
      }
      if value.state == .revoked, !value.workspaceId.isEmpty {
        let account = userId
        let id = value.workspaceId
        lockE2EE(workspaceId: id, reason: .deviceRevoked)
        if backendKind != .rust { SealedNotificationKeys.remove(workspaceId: id) }
        Task { [localStore] in
          await RuntimeStorageCleanup.removeWorkspaceStorage(accountId: account, workspaceId: id, localStore: localStore)
        }
      }
      E2EESessionStore.shared.apply(value)
      NotificationCenter.default.post(name: .lodyE2EEStateChanged, object: value)
    case .sessionSubscriptions(let value):
      retainedSessions = value.ids
      reservedSessions = value.reserved
    case .session(let value):
      receiveSession(value.sessionId, session: value.session, synced: value.synced,
        work: value.backgroundWork.map { ($0.id, $0.state.rawValue) }, active: true,
        historyStart: value.historyStart, historyAnchorId: value.historyAnchorId)
    case .sessionCache(let value):
      receiveSession(value.sessionId, session: value.session, synced: value.synced,
        work: value.backgroundWork.map { ($0.id, $0.state.rawValue) }, active: false)
    case .sessionTrace(let value):
      recordSessionTrace(value)
    case .todayPageUpdated(let value):
      guard let workspace, workspace == value.workspaceId,
            E2EESessionStore.shared.allowsWorkspaceContent(workspace, mode: WorkspaceModePins.shared.mode(workspace)) else { return }
      NotificationCenter.default.post(name: .lodyTodayPageUpdated, object: value)
    case .todayDatesChanged(let value):
      guard let workspace, workspace == value.workspaceId,
            E2EESessionStore.shared.allowsWorkspaceContent(workspace, mode: WorkspaceModePins.shared.mode(workspace)) else { return }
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
  func lockE2EE(reason: E2EELockReason) {}
  func recoverIfRestartLimitReached() {}
  func openSession(_ params: RuntimeContract.OpenSessionParams) {}
  func loadOlderSession(_ id: String) {}
  func closeSession(_ id: String) {}
  func ensureSession(_ id: String) async throws {}
  func status() -> [String: any Sendable] { [:] }
}
