import Foundation
import Network
import os

enum RustStreamsRoute: String, CaseIterable, Sendable, Codable {
  case direct
  case tokyo
  case gcp
}

enum RustStreamsTransport: String, Sendable {
  case wifi
  case cellular
  case wired
  case other

  init(path: NWPath) {
    if path.usesInterfaceType(.wifi) {
      self = .wifi
    } else if path.usesInterfaceType(.cellular) {
      self = .cellular
    } else if path.usesInterfaceType(.wiredEthernet) {
      self = .wired
    } else {
      self = .other
    }
  }
}

struct RustStreamsNetworkPath: Equatable, Sendable {
  let available: Bool
  let constrained: Bool
  let expensive: Bool
  let transport: RustStreamsTransport
}

struct RustStreamsGrantInfo: Equatable, Sendable {
  let gatewayBaseUrl: String
  let routeCandidates: [String]?
  let expiresIn: TimeInterval
}

struct RustStreamsRouteScores: Equatable, Sendable {
  var direct: Double = .infinity
  var tokyo: Double = .infinity
  var gcp: Double = .infinity

  subscript(_ route: RustStreamsRoute) -> Double {
    get {
      switch route {
      case .direct: return direct
      case .tokyo: return tokyo
      case .gcp: return gcp
      }
    }
    set {
      switch route {
      case .direct: direct = newValue
      case .tokyo: tokyo = newValue
      case .gcp: gcp = newValue
      }
    }
  }
}

/// Native multi-route Loro Streams selector for the Rust engine, aligned with the
/// probing, startup budget, 24 h memory, history ranking, hysteresis, and failure
/// fallback rules in `packages/cloud-runtime/src/runtime/streams-routes.ts`
/// (LodyAI/lody-ios#480) and `LodyAI/Lody/scripts/streams-pilot`.
///
/// Write-ACK `StreamsQuality` penalties remain in the JS SDK layer because the pinned
/// UniFFI binary does not surface per-write ACK latencies. Only active on official
/// Lody Cloud production builds; self-hosted builds bypass probing and keep their
/// configured origin. Probes are strictly anonymous (`GET /readyz` + `WSS /ds/ws`,
/// no tokens, no cookies, no redirects).
@MainActor
final class RustStreamsRouteSelector {
  nonisolated static let tokyoOrigin = "https://tokyo-streams.lody.ai"
  nonisolated static let gcpOrigin = "https://streams-api.loro.dev"

  nonisolated static let probeTimeoutSeconds: TimeInterval = 3.5
  nonisolated static let startupBudgetSeconds: TimeInterval = 0.9
  nonisolated static let routineIntervalSeconds: TimeInterval = 10 * 60
  nonisolated static let retryIntervalSeconds: TimeInterval = 60
  nonisolated static let maxGrantRetryBackoffSeconds: TimeInterval = 10 * 60
  nonisolated static let failurePenaltySeconds: TimeInterval = 120
  nonisolated static let failurePenaltyMs: Double = 5_000
  nonisolated static let rememberedForSeconds: TimeInterval = 24 * 60 * 60
  nonisolated static let settleDelaySeconds: TimeInterval = 0.4
  nonisolated static let initialPathWaitSeconds: TimeInterval = 0.05

  typealias RouteProbe = @Sendable (_ baseURL: String, _ timeoutSeconds: TimeInterval) async -> Double
  typealias GrantFetcher = @Sendable (_ workspaceId: String, _ userId: String) async -> RustStreamsGrantInfo?
  typealias Clock = @Sendable () -> TimeInterval
  typealias SleepFn = @Sendable (_ seconds: TimeInterval) async throws -> Void

  struct Sample: Equatable, Sendable {
    let at: TimeInterval
    let scores: RustStreamsRouteScores
  }

  private struct ActiveWorkspace: Equatable {
    let workspaceId: String
    let userId: String
    let encrypted: Bool
  }

  private struct Selection {
    let direct: String
    let offersTokyo: Bool
    let threeRouteMode: Bool
    /// Wall-clock expiry (`nil` for encrypted workspaces until UniFFI exposes E2EE grant candidates).
    var expiresAt: TimeInterval?
    var selected: RustStreamsRoute
    var warm: RustStreamsRoute?
    var samples: [Sample]
    var latestScores: RustStreamsRouteScores?
    var nextRaceAt: TimeInterval
    var generation: UInt64
  }

  private struct RememberedRoute: Codable {
    let route: RustStreamsRoute
    let at: TimeInterval
  }

  static let shared = RustStreamsRouteSelector()
  private static let logger = Logger(subsystem: "ai.lody.mobile", category: "RustStreamsRouteSelector")

  private let isOfficialCloud: Bool
  private let defaultDirectOrigin: String
  private let probe: RouteProbe
  private let grantFetcher: GrantFetcher
  private let wallClock: Clock
  private let sleep: SleepFn
  private let defaults: UserDefaults
  private let storageSuffix: String
  private let startupBudget: TimeInterval
  private let probeTimeout: TimeInterval
  private let settleDelay: TimeInterval
  private let initialPathWait: TimeInterval
  private let routineInterval: TimeInterval
  private let retryInterval: TimeInterval
  private let recordDiagnostic: (_ route: RustStreamsRoute, _ transport: RustStreamsTransport, _ event: String, _ ms: Int) -> Void

  private var activeWorkspace: ActiveWorkspace?
  private var selection: Selection?
  private var network: RustStreamsNetworkPath?
  private var initialPathWaiters: [CheckedContinuation<Void, Never>] = []
  private var foreground = true
  private var grantDiscoveryPending = false
  private var grantRetryAt: TimeInterval = 0
  private var grantRetryCount = 0
  private var routeFailurePenalties: [RustStreamsRoute: (count: Int, until: TimeInterval)] = [:]
  private var startupRequestId: UInt64 = 0
  private var raceGeneration: UInt64 = 0
  private var raceTask: Task<Void, Never>?
  private var settleTask: Task<Void, Never>?
  private var scheduledRaceTask: Task<Void, Never>?
  private var grantRecoveryTask: Task<Void, Never>?

  var onRouteChanged: (@MainActor (_ url: String) -> Void)?

  init(
    isOfficialCloud: Bool = BackendEnvironment.isOfficialCloud,
    defaultDirectOrigin: String = BackendEnvironment.streamsSync,
    probe: @escaping RouteProbe = RustStreamsRouteSelector.liveProbe,
    grantFetcher: @escaping GrantFetcher = RustStreamsRouteSelector.livePlaintextGrantFetcher,
    wallClock: @escaping Clock = { Date().timeIntervalSince1970 },
    sleep: @escaping SleepFn = { seconds in
      let ns = UInt64(max(0, seconds) * 1_000_000_000)
      try await Task.sleep(nanoseconds: ns)
    },
    defaults: UserDefaults = .standard,
    storageSuffix: String = BackendEnvironment.storageSuffix,
    startupBudget: TimeInterval = RustStreamsRouteSelector.startupBudgetSeconds,
    probeTimeout: TimeInterval = RustStreamsRouteSelector.probeTimeoutSeconds,
    settleDelay: TimeInterval = RustStreamsRouteSelector.settleDelaySeconds,
    initialPathWait: TimeInterval = RustStreamsRouteSelector.initialPathWaitSeconds,
    routineInterval: TimeInterval = RustStreamsRouteSelector.routineIntervalSeconds,
    retryInterval: TimeInterval = RustStreamsRouteSelector.retryIntervalSeconds,
    recordDiagnostic: @escaping (_ route: RustStreamsRoute, _ transport: RustStreamsTransport, _ event: String, _ ms: Int) -> Void = { route, transport, event, ms in
      let bounded = min(600_000, max(0, ms))
      DiagnosticsStore.shared.recordStreamsQuality(
        route: route.rawValue,
        code: "\(transport.rawValue):\(event):1:\(bounded):\(bounded)"
      )
    }
  ) {
    self.isOfficialCloud = isOfficialCloud
    self.defaultDirectOrigin = defaultDirectOrigin
    self.probe = probe
    self.grantFetcher = grantFetcher
    self.wallClock = wallClock
    self.sleep = sleep
    self.defaults = defaults
    self.storageSuffix = storageSuffix
    self.startupBudget = startupBudget
    self.probeTimeout = probeTimeout
    self.settleDelay = settleDelay
    self.initialPathWait = initialPathWait
    self.routineInterval = routineInterval
    self.retryInterval = retryInterval
    self.recordDiagnostic = recordDiagnostic
  }

  var selectedRoute: RustStreamsRoute {
    selection?.selected ?? .direct
  }

  var currentURL: String {
    guard let selection else { return defaultDirectOrigin }
    return Self.url(for: selection.selected, direct: selection.direct)
  }

  // MARK: - Static Helpers (aligned with streams-routes.ts)

  /// Only maps an already-supplied, trusted Lody managed shard origin to its primary gateway.
  static func managedGatewayFor(_ origin: String) -> String? {
    let trimmed = origin.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let url = URL(string: trimmed),
          url.scheme?.lowercased() == "https",
          url.port == nil,
          url.user == nil,
          url.password == nil,
          url.query == nil,
          url.fragment == nil,
          url.path.isEmpty || url.path == "/",
          let host = url.host?.lowercased() else {
      return nil
    }
    let suffix = ".streams-api-x.loro.dev"
    guard host.hasSuffix(suffix) else { return nil }
    let label = String(host.dropLast(suffix.count))
    let allowedStatic: Set<String> = [
      "api", "api-a", "api-b",
      "control-a", "control-b", "control-c",
      "write-a", "write-b", "write-c", "write-d",
      "presence",
    ]
    if allowedStatic.contains(label) {
      return "https://api.streams-api-x.loro.dev"
    }
    if label.hasPrefix("presence-") {
      let digits = label.dropFirst("presence-".count)
      if digits.count == 2, let number = Int(digits), (1...32).contains(number) {
        return "https://api.streams-api-x.loro.dev"
      }
    }
    return nil
  }

  static func normalizedOrigin(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let url = URL(string: trimmed),
          let scheme = url.scheme?.lowercased(),
          scheme == "https",
          url.user == nil,
          url.password == nil,
          url.query == nil,
          url.fragment == nil,
          url.path.isEmpty || url.path == "/",
          let host = url.host?.lowercased(),
          !host.isEmpty else {
      return nil
    }
    if let port = url.port {
      return "https://\(host):\(port)"
    }
    return "https://\(host)"
  }

  static func isSupportedDirectGateway(_ origin: String) -> Bool {
    guard let normalized = normalizedOrigin(origin),
          let url = URL(string: normalized),
          url.port == nil,
          let host = url.host?.lowercased() else {
      return false
    }
    guard host.hasSuffix(".loro.dev"), host.count > ".loro.dev".count else { return false }
    return host.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "." || $0 == "-") }
  }

  static func url(for route: RustStreamsRoute, direct: String) -> String {
    switch route {
    case .direct: return direct
    case .tokyo: return tokyoOrigin
    case .gcp: return gcpOrigin
    }
  }

  static func isFaster(_ candidate: Double, than current: Double) -> Bool {
    guard candidate.isFinite else { return false }
    if !current.isFinite { return true }
    return candidate + 50 < current * 0.8
  }

  static func choose(
    current: RustStreamsRoute?,
    scores: RustStreamsRouteScores,
    threeRouteMode: Bool
  ) -> RustStreamsRoute {
    var best: RustStreamsRoute = .direct
    for route in RustStreamsRoute.allCases {
      if scores[route] < scores[best] {
        best = route
      }
    }
    guard scores[best].isFinite else { return .direct }
    guard let current else {
      if threeRouteMode { return best }
      return isFaster(scores.tokyo, than: scores.direct) ? .tokyo : .direct
    }
    if current == best { return current }
    return isFaster(scores[best], than: scores[current]) ? best : current
  }

  static func rank(samples: [Sample], route: RustStreamsRoute) -> Double {
    guard let latest = samples.last?.scores[route], latest.isFinite else { return .infinity }
    let values = samples.map { $0.scores[route] }
    let ok = values.filter(\.isFinite)
    guard !ok.isEmpty else { return .infinity }
    let failures = values.count - ok.count
    var variation = 0.0
    if ok.count > 1 {
      for index in 1..<ok.count {
        variation += abs(ok[index] - ok[index - 1])
      }
    }
    let sorted = ok.sorted()
    let middle = sorted.count / 2
    let lower = (sorted.count - 1) / 2
    let median = (sorted[middle] + sorted[lower]) / 2.0
    return (latest + median) / 2.0
      + (0.25 * variation) / Double(max(1, ok.count - 1))
      + (3500.0 * Double(failures)) / Double(values.count)
  }

  // MARK: - Startup & Lifecycle

  /// Resolves the fastest verified Streams URL for workspace startup within the 900 ms total
  /// budget (including any uncached plaintext grant lookup), keeping the full probe race
  /// running in the background if the budget elapses early.
  func resolveForStartup(
    workspaceId: String,
    userId: String,
    encrypted: Bool,
    waitForInitialPath: Bool = false
  ) async -> String {
    startupRequestId &+= 1
    let reqId = startupRequestId

    guard isOfficialCloud else {
      reset()
      return defaultDirectOrigin
    }

    let nextWorkspace = ActiveWorkspace(workspaceId: workspaceId, userId: userId, encrypted: encrypted)
    if activeWorkspace != nextWorkspace {
      cancelTasks()
      selection = nil
      grantDiscoveryPending = false
      grantRetryAt = 0
      grantRetryCount = 0
      routeFailurePenalties.removeAll()
    }
    activeWorkspace = nextWorkspace

    let startupStarted = wallClock()

    // Wait briefly for NWPathMonitor's initial snapshot so route memory uses the real transport key.
    if waitForInitialPath, network == nil, initialPathWait > 0 {
      await waitForInitialNetworkPath(timeout: min(initialPathWait, startupBudget))
      guard !Task.isCancelled, startupRequestId == reqId else { return currentURL }
    }

    let resolvedOffer: (direct: String, offersTokyo: Bool, offersGcp: Bool, expiresAt: TimeInterval?)?
    if encrypted {
      // Plaintext /api/loro-streams/token must never be called for encrypted workspaces.
      // Until UniFFI exposes routeCandidates from e2eeContent:contentStreamsToken,
      // race the managed official cloud routes (matching LodyAI/Lody streams-pilot).
      let direct = defaultDirectOrigin
      let isManaged = Self.managedGatewayFor(direct) == direct
      resolvedOffer = (direct, Self.isSupportedDirectGateway(direct), isManaged, nil)
      grantDiscoveryPending = false
    } else {
      let elapsed = max(0, wallClock() - startupStarted)
      let grantBudget = max(0, startupBudget - elapsed)
      let fetcher = grantFetcher
      let grantTask = Task<RustStreamsGrantInfo?, Never> {
        await fetcher(workspaceId, userId)
      }
      let raced = await Self.raceWithBudget(budget: grantBudget, sleep: sleep) {
        await grantTask.value
      }
      guard !Task.isCancelled, startupRequestId == reqId else {
        grantTask.cancel()
        return currentURL
      }
      guard let grantResult = raced else {
        // Grant fetch exceeded the startup budget: open local client on default direct now,
        // and let the grant fetch finish in the background to start probing once ready.
        cancelTasks()
        selection = nil
        grantDiscoveryPending = true
        grantRecoveryTask = Task<Void, Never> { @MainActor [weak self] in
          let grant = await withTaskCancellationHandler {
            await grantTask.value
          } onCancel: {
            grantTask.cancel()
          }
          guard !Task.isCancelled, let self, self.startupRequestId == reqId else { return }
          self.grantRecoveryTask = nil
          self.applyGrantInBackground(grant, notifyOnChange: true)
        }
        return defaultDirectOrigin
      }
      if let grant = grantResult {
        grantDiscoveryPending = false
        grantRetryCount = 0
        grantRetryAt = 0
        resolvedOffer = Self.offer(from: grant, fallbackDirect: defaultDirectOrigin, now: wallClock())
      } else {
        // Offline or transient grant failure: clear any prior workspace's selection and retry later.
        cancelTasks()
        selection = nil
        grantDiscoveryPending = true
        grantRetryCount = 1
        grantRetryAt = wallClock() + retryInterval
        scheduleNextRaceTimer()
        return defaultDirectOrigin
      }
    }

    guard let offer = resolvedOffer, offer.offersTokyo || offer.offersGcp else {
      cancelTasks()
      selection = nil
      grantDiscoveryPending = false
      return resolvedOffer?.direct ?? defaultDirectOrigin
    }

    let currentNow = wallClock()
    configureSelection(
      direct: offer.direct,
      offersTokyo: offer.offersTokyo,
      offersGcp: offer.offersGcp,
      expiresAt: offer.expiresAt,
      now: currentNow
    )

    guard canProbe, var current = selection else {
      return currentURL
    }
    // Preserve cold startup semantics if suspended before any race completed.
    if current.samples.isEmpty {
      current.nextRaceAt = 0
      selection = current
    }
    if current.nextRaceAt > currentNow {
      scheduleNextRaceTimer()
      return Self.url(for: current.selected, direct: current.direct)
    }

    let elapsed = max(0, wallClock() - startupStarted)
    let remainingBudget = max(0, startupBudget - elapsed)
    return await runStartupRace(requestId: reqId, budget: remainingBudget)
  }

  func networkChanged(_ path: RustStreamsNetworkPath) {
    let previous = network
    network = path
    resumeInitialPathWaiters()

    if let previous,
       previous.transport == path.transport,
       previous.available == path.available,
       previous.constrained == path.constrained,
       previous.expensive == path.expensive,
       (settleTask != nil || raceTask != nil || wallClock() < (selection?.nextRaceAt ?? 0)) {
      return
    }

    if previous == nil && path.available {
      return
    }

    scheduleNetworkChange()
  }

  func setForeground(_ active: Bool) {
    guard foreground != active else { return }
    foreground = active
    if active {
      resume()
    } else {
      pause()
    }
  }

  /// Records a transport/sync failure on `failedURL` and falls back to the best healthy alternate.
  func observeFailure(for failedURL: String) {
    guard canProbe else { return }
    let currentNow = wallClock()

    if grantDiscoveryPending && selection == nil {
      if currentNow >= grantRetryAt && grantRecoveryTask == nil {
        refreshGrantAndRace()
      }
      return
    }

    guard var state = selection else { return }
    guard let failedRoute = Self.route(for: failedURL, direct: state.direct) else { return }

    // If the grant has expired, refresh it respecting grantRetryAt backoff instead of looping.
    if let expiresAt = state.expiresAt, currentNow >= expiresAt {
      if currentNow >= grantRetryAt && grantRecoveryTask == nil {
        refreshGrantAndRace()
      } else {
        scheduleNextRaceTimer()
      }
      return
    }

    recordSyncFailurePenalty(for: failedRoute, now: currentNow)

    // If every offered route has failed live sync inside the penalty window (e.g. expired auth
    // or Streams error behind healthy /readyz), stop churning routes and back off without
    // pushing an already-scheduled earlier retry further out.
    if allOfferedRoutesPenalized(state, now: currentNow) {
      let existing = state.nextRaceAt > currentNow ? state.nextRaceAt : .infinity
      state.nextRaceAt = min(existing, currentNow + retryInterval)
      selection = state
      scheduleNextRaceTimer()
      return
    }

    let raceRunning = (raceTask != nil)
    let fresh = !raceRunning && currentNow < state.nextRaceAt && state.latestScores != nil
    var scores = fresh ? state.latestScores : nil
    scores?[failedRoute] = .infinity

    var fallback: RustStreamsRoute = .direct
    let directPenalized = failurePenaltyMs(for: .direct, now: currentNow) > 0
    let directUsable = (scores?.direct.isFinite ?? false) && !directPenalized
    if !directUsable {
      let tokyoScore = (state.offersTokyo && failurePenaltyMs(for: .tokyo, now: currentNow) == 0)
        ? (scores?.tokyo ?? .infinity) : .infinity
      let gcpScore = (state.threeRouteMode && failurePenaltyMs(for: .gcp, now: currentNow) == 0)
        ? (scores?.gcp ?? .infinity) : .infinity
      if min(tokyoScore, gcpScore).isFinite {
        fallback = tokyoScore <= gcpScore ? .tokyo : .gcp
      } else if failedRoute == .direct {
        // Already on direct with no known healthy unpenalized alternate.
        if !raceRunning {
          if !fresh {
            startBackgroundRace(force: true, coldTrial: true, notifyOnChange: true)
          } else {
            state.nextRaceAt = min(state.nextRaceAt, currentNow + retryInterval)
            selection = state
            scheduleNextRaceTimer()
          }
        }
        return
      } else if directPenalized {
        // Direct was also recently penalized; try the remaining unpenalized route if offered.
        if state.offersTokyo && failedRoute != .tokyo && failurePenaltyMs(for: .tokyo, now: currentNow) == 0 {
          fallback = .tokyo
        } else if state.threeRouteMode && failedRoute != .gcp && failurePenaltyMs(for: .gcp, now: currentNow) == 0 {
          fallback = .gcp
        }
      }
    }

    if raceRunning {
      // Do not cancel the in-flight race; immediately switch to fallback and let the running
      // race finish to update scores and pick the verified fastest route.
      state.selected = fallback
      selection = state
      remember(state)
      recordDiagnostic(fallback, currentTransport, "fallback", 0)
      Self.logger.notice("RustStreamsRouteSelector fallback=\(fallback.rawValue, privacy: .public)")
      let nextURL = Self.url(for: fallback, direct: state.direct)
      if nextURL != failedURL {
        onRouteChanged?(nextURL)
      }
      return
    }

    settleTask?.cancel()
    settleTask = nil
    scheduledRaceTask?.cancel()
    scheduledRaceTask = nil
    raceGeneration &+= 1
    state.generation = raceGeneration
    state.selected = fallback
    state.latestScores = scores
    state.nextRaceAt = min(fresh ? state.nextRaceAt : .infinity, currentNow + retryInterval)
    selection = state
    remember(state)
    recordDiagnostic(fallback, currentTransport, "fallback", 0)
    Self.logger.notice("RustStreamsRouteSelector fallback=\(fallback.rawValue, privacy: .public)")

    let nextURL = Self.url(for: fallback, direct: state.direct)
    if nextURL != failedURL {
      onRouteChanged?(nextURL)
    }

    if !fresh {
      startBackgroundRace(force: true, coldTrial: true, notifyOnChange: true)
    } else {
      scheduleNextRaceTimer()
    }
  }

  func reset() {
    startupRequestId &+= 1
    cancelTasks()
    resumeInitialPathWaiters()
    network = nil
    selection = nil
    activeWorkspace = nil
    grantDiscoveryPending = false
    grantRetryAt = 0
    grantRetryCount = 0
    routeFailurePenalties.removeAll()
  }

  // MARK: - Private Race Orchestration

  private var canProbe: Bool {
    guard foreground else { return false }
    return network?.available ?? true
  }

  private var currentTransport: RustStreamsTransport {
    network?.transport ?? .other
  }

  private static func offer(
    from grant: RustStreamsGrantInfo,
    fallbackDirect: String,
    now: TimeInterval
  ) -> (direct: String, offersTokyo: Bool, offersGcp: Bool, expiresAt: TimeInterval?) {
    let rawOrigin = normalizedOrigin(grant.gatewayBaseUrl) ?? fallbackDirect
    let direct = managedGatewayFor(rawOrigin) ?? rawOrigin
    let candidates = Set(grant.routeCandidates ?? [])
    let supported = isSupportedDirectGateway(direct)
    let offersTokyo = supported && candidates.contains("tokyo")
    let offersGcp = supported && candidates.contains("gcp") && managedGatewayFor(direct) == direct
    let expiresAt = now + max(1, grant.expiresIn - 30)
    return (direct, offersTokyo, offersGcp, expiresAt)
  }

  private static func route(for url: String, direct: String) -> RustStreamsRoute? {
    if url == direct { return .direct }
    if url == tokyoOrigin { return .tokyo }
    if url == gcpOrigin { return .gcp }
    return nil
  }

  private func configureSelection(
    direct: String,
    offersTokyo: Bool,
    offersGcp: Bool,
    expiresAt: TimeInterval?,
    now: TimeInterval
  ) {
    let previous = selection
    let offerChanged = previous == nil
      || previous?.direct != direct
      || previous?.offersTokyo != offersTokyo
      || previous?.threeRouteMode != offersGcp

    if offerChanged {
      cancelTasks()
      raceGeneration &+= 1
      let warm = recall(direct: direct, offersTokyo: offersTokyo, threeRouteMode: offersGcp)
      selection = Selection(
        direct: direct,
        offersTokyo: offersTokyo,
        threeRouteMode: offersGcp,
        expiresAt: expiresAt,
        selected: previous?.selected ?? .direct,
        warm: warm,
        samples: [],
        latestScores: nil,
        nextRaceAt: 0,
        generation: raceGeneration
      )
      // If the previously selected route is no longer offered, reset selection to direct.
      if let sel = selection {
        let stillOffered: Bool
        switch sel.selected {
        case .direct: stillOffered = true
        case .tokyo: stillOffered = offersTokyo
        case .gcp: stillOffered = offersGcp
        }
        if !stillOffered {
          selection?.selected = .direct
        }
      }
    } else {
      selection?.expiresAt = expiresAt
    }
  }

  private func waitForInitialNetworkPath(timeout: TimeInterval) async {
    guard network == nil else { return }
    let sleepFn = sleep
    let timerTask = Task<Void, Never> { @MainActor [weak self] in
      try? await sleepFn(timeout)
      self?.resumeInitialPathWaiters()
    }
    defer { timerTask.cancel() }
    await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        if network != nil {
          continuation.resume()
        } else {
          initialPathWaiters.append(continuation)
        }
      }
    } onCancel: {
      Task { @MainActor [weak self] in
        self?.resumeInitialPathWaiters()
      }
    }
  }

  private func resumeInitialPathWaiters() {
    guard !initialPathWaiters.isEmpty else { return }
    let waiters = initialPathWaiters
    initialPathWaiters.removeAll()
    for waiter in waiters {
      waiter.resume()
    }
  }

  private func pause() {
    cancelTasks()
    if var state = selection {
      state.warm = nil
      selection = state
    }
  }

  private func resume() {
    guard settleTask == nil, canProbe else { return }
    // Foregrounding clears stale background/offline grant retry backoff so renewal runs promptly.
    grantRetryAt = 0
    grantRetryCount = 0
    if grantDiscoveryPending && selection == nil {
      scheduleSettledAction { [weak self] in
        self?.refreshGrantAndRace()
      }
      return
    }
    guard var state = selection else { return }
    // Keep the current selection and re-race in the background with switching hysteresis
    // (or fresh cold race if no samples were ever collected before suspending).
    if !state.samples.isEmpty {
      state.nextRaceAt = 1
      selection = state
    }
    scheduleSettledAction { [weak self] in
      self?.runScheduledTick(forceRace: true)
    }
  }

  private func scheduleNetworkChange() {
    cancelTasks()
    grantRetryCount = 0
    grantRetryAt = 0
    routeFailurePenalties.removeAll()
    if var state = selection {
      raceGeneration &+= 1
      state.generation = raceGeneration
      // Keep `state.selected` reflecting the live client's route so `finishRace` notifies
      // if `.direct` wins on the new network; invalidate only samples/scores and force a cold race.
      state.warm = nil
      state.samples = []
      state.latestScores = nil
      state.nextRaceAt = 0
      selection = state
    }
    guard canProbe else { return }
    if grantDiscoveryPending && selection == nil {
      scheduleSettledAction { [weak self] in
        self?.refreshGrantAndRace()
      }
      return
    }
    guard selection != nil else { return }
    scheduleSettledAction { [weak self] in
      self?.runScheduledTick(forceRace: true, forceCold: true)
    }
  }

  private func scheduleSettledAction(_ action: @escaping @MainActor () -> Void) {
    settleTask?.cancel()
    let delay = settleDelay
    let sleepFn = sleep
    settleTask = Task { @MainActor [weak self] in
      if delay > 0 {
        do {
          try await sleepFn(delay)
        } catch {
          return
        }
      }
      guard !Task.isCancelled, let self else { return }
      self.settleTask = nil
      action()
    }
  }

  private func scheduleNextRaceTimer() {
    scheduledRaceTask?.cancel()
    scheduledRaceTask = nil
    guard canProbe else { return }

    let currentNow = wallClock()
    let targetAt: TimeInterval?
    if grantDiscoveryPending && selection == nil {
      targetAt = grantRetryAt > 0 ? grantRetryAt : nil
    } else if let state = selection {
      if let expiresAt = state.expiresAt, expiresAt <= currentNow {
        // While the grant is expired, runScheduledTick only refreshes the grant; ignore
        // nextRaceAt (e.g. nextRaceAt = 1 from resume()) so we never spin with a 0 s delay.
        targetAt = grantRetryAt > currentNow ? grantRetryAt : (currentNow + retryInterval)
      } else {
        let nextRace: TimeInterval? = state.nextRaceAt > 0 ? state.nextRaceAt : nil
        let candidates = [nextRace, state.expiresAt].compactMap { $0 }
        targetAt = candidates.min()
      }
    } else {
      targetAt = nil
    }

    guard let targetAt else { return }
    let delay = max(0, targetAt - currentNow)
    let sleepFn = sleep
    scheduledRaceTask = Task { @MainActor [weak self] in
      do {
        try await sleepFn(delay)
      } catch {
        return
      }
      guard !Task.isCancelled, let self else { return }
      self.scheduledRaceTask = nil
      self.runScheduledTick(forceRace: false)
    }
  }

  private func runScheduledTick(forceRace: Bool, forceCold: Bool = false) {
    guard canProbe else { return }
    let currentNow = wallClock()
    if grantDiscoveryPending && selection == nil {
      if currentNow >= grantRetryAt {
        refreshGrantAndRace()
      } else {
        scheduleNextRaceTimer()
      }
      return
    }
    guard let state = selection else { return }
    if let expiresAt = state.expiresAt, currentNow >= expiresAt {
      if currentNow >= grantRetryAt {
        refreshGrantAndRace()
      } else {
        scheduleNextRaceTimer()
      }
      return
    }
    let cold = forceCold || (state.samples.isEmpty && state.threeRouteMode)
    startBackgroundRace(force: forceRace, coldTrial: cold, notifyOnChange: true)
  }

  private func refreshGrantAndRace() {
    guard canProbe, let active = activeWorkspace, !active.encrypted, grantRecoveryTask == nil else { return }
    let reqId = startupRequestId
    let fetcher = grantFetcher
    grantRecoveryTask = Task<Void, Never> { @MainActor [weak self] in
      let grant = await fetcher(active.workspaceId, active.userId)
      guard !Task.isCancelled, let self, self.startupRequestId == reqId else { return }
      self.grantRecoveryTask = nil
      self.applyGrantInBackground(grant, notifyOnChange: true)
    }
  }

  private func applyGrantInBackground(_ grant: RustStreamsGrantInfo?, notifyOnChange: Bool) {
    guard let active = activeWorkspace, !active.encrypted else { return }
    let currentNow = wallClock()
    guard let grant else {
      grantRetryCount += 1
      let multiplier = pow(2.0, Double(max(0, grantRetryCount - 1)))
      let backoff = min(retryInterval * multiplier, Self.maxGrantRetryBackoffSeconds)
      grantDiscoveryPending = (selection == nil)
      grantRetryAt = currentNow + backoff
      if var state = selection {
        state.nextRaceAt = max(state.nextRaceAt, grantRetryAt)
        selection = state
      }
      scheduleNextRaceTimer()
      return
    }
    grantDiscoveryPending = false
    grantRetryCount = 0
    grantRetryAt = 0
    let offer = Self.offer(from: grant, fallbackDirect: defaultDirectOrigin, now: currentNow)
    guard offer.offersTokyo || offer.offersGcp else {
      let previousURL = currentURL
      cancelTasks()
      selection = nil
      if notifyOnChange && previousURL != offer.direct {
        onRouteChanged?(offer.direct)
      }
      return
    }
    let hadSelection = selection != nil
    let previousURL = currentURL
    configureSelection(
      direct: offer.direct,
      offersTokyo: offer.offersTokyo,
      offersGcp: offer.offersGcp,
      expiresAt: offer.expiresAt,
      now: currentNow
    )
    if notifyOnChange && currentURL != previousURL {
      onRouteChanged?(currentURL)
    }
    let needsCold = selection?.samples.isEmpty == true
    if !hadSelection || needsCold {
      startBackgroundRace(
        force: true,
        coldTrial: needsCold && (selection?.threeRouteMode == true),
        notifyOnChange: notifyOnChange
      )
    } else if currentNow >= (selection?.nextRaceAt ?? 0) {
      startBackgroundRace(force: false, coldTrial: false, notifyOnChange: notifyOnChange)
    } else {
      scheduleNextRaceTimer()
    }
  }

  private func cancelTasks() {
    settleTask?.cancel()
    settleTask = nil
    raceTask?.cancel()
    raceTask = nil
    scheduledRaceTask?.cancel()
    scheduledRaceTask = nil
    grantRecoveryTask?.cancel()
    grantRecoveryTask = nil
  }

  private func runStartupRace(requestId: UInt64, budget: TimeInterval) async -> String {
    guard let state = selection, canProbe else {
      return currentURL
    }
    if let expiresAt = state.expiresAt, wallClock() >= expiresAt {
      return currentURL
    }
    let direct = state.direct
    let offersTokyo = state.offersTokyo
    let threeRouteMode = state.threeRouteMode
    let warm = state.warm
    let timeout = probeTimeout
    let probeFn = probe
    let sleepFn = sleep

    cancelTasks()
    raceGeneration &+= 1
    let gen = raceGeneration
    selection?.generation = gen

    let partial = PartialScoresBox()
    let startupState = StartupReturnBox()
    let directTask = Task<Double, Never> {
      let ms = await probeFn(direct, timeout)
      partial.set(.direct, ms)
      return ms
    }
    let tokyoTask: Task<Double, Never>? = offersTokyo ? Task<Double, Never> {
      let ms = await probeFn(Self.tokyoOrigin, timeout)
      partial.set(.tokyo, ms)
      return ms
    } : nil
    let gcpTask: Task<Double, Never>? = threeRouteMode ? Task<Double, Never> {
      let ms = await probeFn(Self.gcpOrigin, timeout)
      partial.set(.gcp, ms)
      return ms
    } : nil

    // Full race finishes in the background to update history, remember the winner,
    // and switch later if the startup budget cut off before a faster route answered.
    let fullRace = Task<Void, Never> { @MainActor [weak self] in
      let (directMs, tokyoMs, gcpMs): (Double, Double, Double) = await withTaskCancellationHandler {
        let d = await directTask.value
        let t = await (tokyoTask?.value ?? .infinity)
        let g = await (gcpTask?.value ?? .infinity)
        return (d, t, g)
      } onCancel: {
        directTask.cancel()
        tokyoTask?.cancel()
        gcpTask?.cancel()
      }
      guard let self, !Task.isCancelled else { return }
      let raw = RustStreamsRouteScores(direct: directMs, tokyo: tokyoMs, gcp: gcpMs)
      let alreadyReturned = startupState.returned
      let isColdDecision = !alreadyReturned && threeRouteMode && (self.selection?.nextRaceAt ?? 0) == 0
      self.finishRace(generation: gen, raw: raw, coldTrial: isColdDecision, notifyOnChange: alreadyReturned)
    }
    raceTask = fullRace

    // Wait up to remaining startup budget for either the remembered route's probe or the cold race.
    if let warm, warm != .direct {
      let targetTask = warm == .tokyo ? tokyoTask : gcpTask
      if let targetTask {
        let passed = await Self.raceWithBudget(budget: budget, sleep: sleepFn) {
          let ms = await targetTask.value
          return ms.isFinite
        } ?? false
        guard !Task.isCancelled, startupRequestId == requestId, let live = selection, live.generation == gen else {
          startupState.markReturned()
          return currentURL
        }
        // If fullRace already completed before we resumed, return its winning route directly.
        if live.nextRaceAt > 0 {
          startupState.markReturned()
          return Self.url(for: live.selected, direct: live.direct)
        }
        if passed {
          selection?.selected = warm
          startupState.markReturned()
          recordDiagnostic(warm, currentTransport, "selected", 0)
          Self.logger.notice("RustStreamsRouteSelector startup_memory=\(warm.rawValue, privacy: .public)")
          return Self.url(for: warm, direct: direct)
        }
      }
      selection?.selected = .direct
      startupState.markReturned()
      return direct
    }

    // Cold start: wait up to budget for the primary probes (or full race in 2-route mode).
    let finishedEarly = await Self.raceWithBudget(budget: budget, sleep: sleepFn) {
      let d = await directTask.value
      let t = await (tokyoTask?.value ?? .infinity)
      if threeRouteMode {
        let g = partial.snapshot().gcp
        if min(d, min(t, g)).isFinite {
          return true
        }
        _ = await gcpTask?.value
      }
      return true
    } != nil

    guard !Task.isCancelled, startupRequestId == requestId, let live = selection, live.generation == gen else {
      startupState.markReturned()
      return currentURL
    }

    if live.nextRaceAt > 0 {
      startupState.markReturned()
      return Self.url(for: live.selected, direct: live.direct)
    }

    if !finishedEarly {
      let verified = partial.snapshot()
      let earlyChoice: RustStreamsRoute
      if threeRouteMode {
        earlyChoice = Self.choose(current: nil, scores: verified, threeRouteMode: true)
      } else {
        let directFloor = min(budget * 1000.0, verified.direct)
        earlyChoice = Self.isFaster(verified.tokyo, than: directFloor) ? .tokyo : .direct
      }
      selection?.selected = earlyChoice
    } else {
      let verified = partial.snapshot()
      let immediate = Self.choose(current: nil, scores: verified, threeRouteMode: threeRouteMode)
      selection?.selected = immediate
    }

    startupState.markReturned()
    let chosen = selection?.selected ?? .direct
    recordDiagnostic(chosen, currentTransport, "selected", 0)
    Self.logger.notice("RustStreamsRouteSelector startup_cold=\(chosen.rawValue, privacy: .public)")
    return Self.url(for: chosen, direct: direct)
  }

  private func startBackgroundRace(force: Bool, coldTrial: Bool, notifyOnChange: Bool) {
    guard let state = selection, settleTask == nil, canProbe else { return }
    let currentNow = wallClock()
    if let expiresAt = state.expiresAt, currentNow >= expiresAt {
      if currentNow >= grantRetryAt && grantRecoveryTask == nil {
        refreshGrantAndRace()
      } else {
        scheduleNextRaceTimer()
      }
      return
    }
    guard raceTask == nil else { return }
    if !force && currentNow < state.nextRaceAt {
      scheduleNextRaceTimer()
      return
    }

    let direct = state.direct
    let offersTokyo = state.offersTokyo
    let threeRouteMode = state.threeRouteMode
    let timeout = probeTimeout
    let probeFn = probe

    scheduledRaceTask?.cancel()
    scheduledRaceTask = nil
    raceGeneration &+= 1
    let gen = raceGeneration
    selection?.generation = gen

    raceTask = Task<Void, Never> { @MainActor [weak self] in
      async let directMs = probeFn(direct, timeout)
      async let tokyoMs: Double = offersTokyo ? probeFn(Self.tokyoOrigin, timeout) : .infinity
      async let gcpMs: Double = threeRouteMode ? probeFn(Self.gcpOrigin, timeout) : .infinity
      let raw = RustStreamsRouteScores(direct: await directMs, tokyo: await tokyoMs, gcp: await gcpMs)
      guard let self, !Task.isCancelled else { return }
      self.finishRace(generation: gen, raw: raw, coldTrial: coldTrial, notifyOnChange: notifyOnChange)
    }
  }

  private func finishRace(
    generation: UInt64,
    raw: RustStreamsRouteScores,
    coldTrial: Bool,
    notifyOnChange: Bool
  ) {
    guard var state = selection, state.generation == generation else { return }
    raceTask = nil
    let currentNow = wallClock()
    if let expiresAt = state.expiresAt, currentNow >= expiresAt {
      if currentNow >= grantRetryAt && grantRecoveryTask == nil {
        refreshGrantAndRace()
      } else {
        scheduleNextRaceTimer()
      }
      return
    }

    let retentionCutoff = currentNow - 5 * routineInterval
    state.samples = Array(state.samples.filter { $0.at >= retentionCutoff }.suffix(4))
    state.samples.append(Sample(at: currentNow, scores: raw))
    state.latestScores = raw

    var ranked: RustStreamsRouteScores
    if state.threeRouteMode {
      ranked = RustStreamsRouteScores(
        direct: Self.rank(samples: state.samples, route: .direct),
        tokyo: state.offersTokyo ? Self.rank(samples: state.samples, route: .tokyo) : .infinity,
        gcp: Self.rank(samples: state.samples, route: .gcp)
      )
    } else {
      ranked = raw
    }
    for route in RustStreamsRoute.allCases {
      let penalty = failurePenaltyMs(for: route, now: currentNow)
      if penalty > 0 && ranked[route].isFinite {
        ranked[route] += penalty
      }
    }

    let previous = state.selected
    let nextChoice: RustStreamsRoute
    // Hold the current route when all routes are penalized ONLY if the current route's own
    // latest probe succeeded; if the current route is actually unreachable (e.g. blocked direct),
    // still switch to whichever route just probed healthy.
    if allOfferedRoutesPenalized(state, now: currentNow) && raw[previous].isFinite {
      nextChoice = previous
    } else {
      nextChoice = Self.choose(
        current: coldTrial ? nil : previous,
        scores: ranked,
        threeRouteMode: state.threeRouteMode
      )
    }
    let allFailed = !raw.direct.isFinite && !raw.tokyo.isFinite && !raw.gcp.isFinite
    let wait: TimeInterval
    if allFailed || allOfferedRoutesPenalized(state, now: currentNow) {
      wait = retryInterval
    } else if network?.constrained == true {
      wait = 3 * routineInterval
    } else {
      wait = routineInterval
    }
    state.nextRaceAt = currentNow + wait
    state.selected = nextChoice
    state.warm = nil
    selection = state
    remember(state)
    scheduleNextRaceTimer()

    if nextChoice != previous {
      recordDiagnostic(nextChoice, currentTransport, "selected", 0)
      Self.logger.notice("RustStreamsRouteSelector switched=\(nextChoice.rawValue, privacy: .public)")
      if notifyOnChange {
        onRouteChanged?(Self.url(for: nextChoice, direct: state.direct))
      }
    }
  }

  private func recordSyncFailurePenalty(for route: RustStreamsRoute, now: TimeInterval) {
    routeFailurePenalties = routeFailurePenalties.filter { $0.value.until > now }
    let nextCount = min(6, (routeFailurePenalties[route]?.count ?? 0) + 1)
    routeFailurePenalties[route] = (count: nextCount, until: now + Self.failurePenaltySeconds)
  }

  private func failurePenaltyMs(for route: RustStreamsRoute, now: TimeInterval) -> Double {
    guard let entry = routeFailurePenalties[route], entry.until > now else { return 0 }
    return Self.failurePenaltyMs * Double(entry.count)
  }

  private func allOfferedRoutesPenalized(_ state: Selection, now: TimeInterval) -> Bool {
    guard failurePenaltyMs(for: .direct, now: now) > 0 else { return false }
    if state.offersTokyo && failurePenaltyMs(for: .tokyo, now: now) == 0 { return false }
    if state.threeRouteMode && failurePenaltyMs(for: .gcp, now: now) == 0 { return false }
    return true
  }

  private func memoryKey(direct: String, offersTokyo: Bool, threeRouteMode: Bool) -> String {
    let offer = (offersTokyo ? "t" : "") + (threeRouteMode ? "g" : "")
    return "lody.rustStreamsRoute.v1\(storageSuffix):\(direct):\(offer):\(currentTransport.rawValue)"
  }

  private func recall(direct: String, offersTokyo: Bool, threeRouteMode: Bool) -> RustStreamsRoute? {
    let key = memoryKey(direct: direct, offersTokyo: offersTokyo, threeRouteMode: threeRouteMode)
    guard let data = defaults.data(forKey: key),
          let saved = try? JSONDecoder().decode(RememberedRoute.self, from: data) else {
      return nil
    }
    let age = wallClock() - saved.at
    guard age >= 0 && age < Self.rememberedForSeconds else { return nil }
    switch saved.route {
    case .direct: return .direct
    case .tokyo: return offersTokyo ? .tokyo : nil
    case .gcp: return threeRouteMode ? .gcp : nil
    }
  }

  private func remember(_ state: Selection) {
    let key = memoryKey(direct: state.direct, offersTokyo: state.offersTokyo, threeRouteMode: state.threeRouteMode)
    let record = RememberedRoute(route: state.selected, at: wallClock())
    if let data = try? JSONEncoder().encode(record) {
      defaults.set(data, forKey: key)
    }
  }

  private static func raceWithBudget<T: Sendable>(
    budget: TimeInterval,
    sleep: @escaping SleepFn,
    work: @escaping @Sendable () async -> T
  ) async -> T? {
    let gate = OneShotContinuationBox<T?>()
    let workTask = Task<Void, Never> {
      let value = await work()
      gate.resume(returning: value)
    }
    let timerTask = Task<Void, Never> {
      do {
        try await sleep(budget)
        gate.resume(returning: nil)
      } catch {
        gate.resume(returning: nil)
      }
    }
    defer {
      timerTask.cancel()
      workTask.cancel()
    }
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        gate.install(continuation)
      }
    } onCancel: {
      timerTask.cancel()
      workTask.cancel()
      gate.resume(returning: nil)
    }
  }

  // MARK: - Live Anonymous Probes (HTTP /readyz + WSS /ds/ws)

  static func liveProbe(baseURL: String, timeoutSeconds: TimeInterval) async -> Double {
    guard let origin = normalizedOrigin(baseURL) else { return .infinity }
    let budgetMs = timeoutSeconds * 1000.0
    async let httpMs = probeHTTP(origin: origin, timeoutSeconds: timeoutSeconds)
    async let wsMs = probeWebSocket(origin: origin, timeoutSeconds: timeoutSeconds)
    let cost = max(await httpMs, await wsMs)
    return (cost.isFinite && cost < budgetMs) ? cost : .infinity
  }

  private static func probeHTTP(origin: String, timeoutSeconds: TimeInterval) async -> Double {
    guard let url = URL(string: origin + "/readyz") else { return .infinity }
    let config = ephemeralProbeConfiguration(timeoutSeconds: timeoutSeconds)
    let delegate = ProbeSessionDelegate()
    let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    defer { session.invalidateAndCancel() }

    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: timeoutSeconds)
    request.httpMethod = "GET"
    request.httpShouldHandleCookies = false
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")

    let started = ContinuousClock.now
    do {
      let (data, response) = try await session.data(for: request)
      guard let http = response as? HTTPURLResponse,
            http.statusCode == 200,
            data.count <= 32,
            let body = String(data: data, encoding: .utf8),
            body.trimmingCharacters(in: .whitespacesAndNewlines) == "ready" else {
        return .infinity
      }
      return elapsedMilliseconds(since: started)
    } catch {
      return .infinity
    }
  }

  private static func probeWebSocket(origin: String, timeoutSeconds: TimeInterval) async -> Double {
    let wsOrigin = origin.replacingOccurrences(of: "https://", with: "wss://")
    guard let url = URL(string: wsOrigin + "/ds/ws") else { return .infinity }
    let config = ephemeralProbeConfiguration(timeoutSeconds: timeoutSeconds)
    let delegate = WebSocketProbeDelegate()
    let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    defer { session.invalidateAndCancel() }

    let task = session.webSocketTask(with: url, protocols: ["loro-ds-v1.1", "loro-ds-v1"])
    let started = ContinuousClock.now

    let negotiated: String? = await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        delegate.start(continuation: continuation)
        task.resume()
        let timeoutTask = Task.detached {
          let ns = UInt64(max(0, timeoutSeconds) * 1_000_000_000)
          try? await Task.sleep(nanoseconds: ns)
          task.cancel(with: .goingAway, reason: nil)
          delegate.finish(protocolName: nil)
        }
        delegate.setOnFinish {
          timeoutTask.cancel()
        }
      }
    } onCancel: {
      task.cancel(with: .goingAway, reason: nil)
      delegate.finish(protocolName: nil)
    }

    task.cancel(with: .normalClosure, reason: nil)
    guard let negotiated, negotiated == "loro-ds-v1.1" || negotiated == "loro-ds-v1" else {
      return .infinity
    }
    return elapsedMilliseconds(since: started)
  }

  private static func ephemeralProbeConfiguration(timeoutSeconds: TimeInterval) -> URLSessionConfiguration {
    let config = URLSessionConfiguration.ephemeral
    config.httpShouldSetCookies = false
    config.httpCookieAcceptPolicy = .never
    config.httpCookieStorage = nil
    config.urlCache = nil
    config.urlCredentialStorage = nil
    config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
    config.timeoutIntervalForRequest = timeoutSeconds
    config.timeoutIntervalForResource = timeoutSeconds
    return config
  }

  private static func elapsedMilliseconds(since started: ContinuousClock.Instant) -> Double {
    let duration = started.duration(to: .now).components
    return Double(duration.seconds) * 1000.0 + Double(duration.attoseconds) / 1e15
  }

  // MARK: - Live Plaintext Grant Fetcher (reuses StreamsGrantKeychain)

  static func livePlaintextGrantFetcher(workspaceId: String, userId: String) async -> RustStreamsGrantInfo? {
    guard !workspaceId.isEmpty, !userId.isEmpty else { return nil }
    let allowedBefore = await MainActor.run {
      WorkspaceModePins.shared.allowsPlaintextOnlyFeature(workspaceId)
    }
    guard allowedBefore, let authToken = try? AuthKeychain.read(), !authToken.isEmpty else {
      return nil
    }
    if let cached = StreamsGrantKeychain.read(workspaceId: workspaceId, userId: userId, authToken: authToken) {
      return RustStreamsGrantInfo(
        gatewayBaseUrl: cached.gatewayBaseUrl,
        routeCandidates: cached.routeCandidates,
        expiresIn: cached.expiresIn
      )
    }
    guard let url = URL(string: "\(BackendEnvironment.site)/api/loro-streams/token") else { return nil }
    let config = ephemeralProbeConfiguration(timeoutSeconds: 3.0)
    let delegate = ProbeSessionDelegate()
    let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    defer { session.invalidateAndCancel() }

    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 3.0)
    request.httpMethod = "POST"
    request.httpShouldHandleCookies = false
    request.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    guard let body = try? JSONSerialization.data(withJSONObject: ["workspaceId": workspaceId]) else { return nil }
    request.httpBody = body

    do {
      let (data, response) = try await session.data(for: request)
      guard !Task.isCancelled else { return nil }
      guard (response as? HTTPURLResponse)?.statusCode == 200,
            let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let token = value["token"] as? String, !token.isEmpty,
            let address = value["gatewayBaseUrl"] as? String,
            let gatewayURL = URL(string: address),
            gatewayURL.scheme == "https", gatewayURL.user == nil, gatewayURL.password == nil,
            let expiry = value["expiresIn"] as? Double, expiry > 0 else {
        return nil
      }
      // Recheck plaintext pin and active credential after await before writing Keychain.
      let allowedAfter = await MainActor.run {
        WorkspaceModePins.shared.allowsPlaintextOnlyFeature(workspaceId)
      }
      guard !Task.isCancelled, allowedAfter, (try? AuthKeychain.read()) == authToken else {
        return nil
      }
      let candidates = value["routeCandidates"] as? [String]
      let shardHostSuffix = value["shardHostSuffix"] as? String
      StreamsGrantKeychain.save(
        .init(
          token: token,
          gatewayBaseUrl: address,
          expiresIn: expiry,
          shardHostSuffix: shardHostSuffix,
          routeCandidates: candidates
        ),
        workspaceId: workspaceId,
        userId: userId,
        authToken: authToken
      )
      return RustStreamsGrantInfo(
        gatewayBaseUrl: address,
        routeCandidates: candidates,
        expiresIn: expiry
      )
    } catch {
      return nil
    }
  }
}

private final class PartialScoresBox: @unchecked Sendable {
  private let lock = NSLock()
  private var scores = RustStreamsRouteScores()

  func set(_ route: RustStreamsRoute, _ value: Double) {
    lock.withLock { scores[route] = value }
  }

  func snapshot() -> RustStreamsRouteScores {
    lock.withLock { scores }
  }
}

private final class StartupReturnBox: @unchecked Sendable {
  private let lock = NSLock()
  private var hasReturned = false

  var returned: Bool {
    lock.withLock { hasReturned }
  }

  func markReturned() {
    lock.withLock { hasReturned = true }
  }
}

private final class OneShotContinuationBox<T: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var continuation: CheckedContinuation<T, Never>?
  private var pendingValue: T?
  private var hasPendingValue = false
  private var finished = false

  func install(_ continuation: CheckedContinuation<T, Never>) {
    let ready: (Bool, T?) = lock.withLock {
      if hasPendingValue {
        let value = pendingValue
        pendingValue = nil
        hasPendingValue = false
        finished = true
        return (true, value)
      }
      self.continuation = continuation
      return (false, nil)
    }
    if ready.0, let value = ready.1 {
      continuation.resume(returning: value)
    }
  }

  func resume(returning value: T) {
    let cont: CheckedContinuation<T, Never>? = lock.withLock {
      guard !finished else { return nil }
      if let continuation {
        self.continuation = nil
        finished = true
        return continuation
      }
      if !hasPendingValue {
        pendingValue = value
        hasPendingValue = true
      }
      return nil
    }
    cont?.resume(returning: value)
  }
}

private final class ProbeSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
}

private final class WebSocketProbeDelegate: NSObject, URLSessionWebSocketDelegate, URLSessionTaskDelegate, @unchecked Sendable {
  private let lock = NSLock()
  private var continuation: CheckedContinuation<String?, Never>?
  private var completed = false
  private var onFinish: (@Sendable () -> Void)?

  func start(continuation: CheckedContinuation<String?, Never>) {
    lock.withLock {
      if completed {
        continuation.resume(returning: nil)
      } else {
        self.continuation = continuation
      }
    }
  }

  func setOnFinish(_ handler: @escaping @Sendable () -> Void) {
    let alreadyDone: Bool = lock.withLock {
      if completed { return true }
      onFinish = handler
      return false
    }
    if alreadyDone {
      handler()
    }
  }

  func finish(protocolName: String?) {
    let (cont, cleanup): (CheckedContinuation<String?, Never>?, (@Sendable () -> Void)?) = lock.withLock {
      guard !completed else { return (nil, nil) }
      completed = true
      let c = continuation
      continuation = nil
      let fn = onFinish
      onFinish = nil
      return (c, fn)
    }
    cleanup?()
    cont?.resume(returning: protocolName)
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }

  func urlSession(
    _ session: URLSession,
    webSocketTask: URLSessionWebSocketTask,
    didOpenWithProtocol protocol: String?
  ) {
    finish(protocolName: `protocol`)
  }

  func urlSession(
    _ session: URLSession,
    webSocketTask: URLSessionWebSocketTask,
    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
    reason: Data?
  ) {
    finish(protocolName: nil)
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
    finish(protocolName: nil)
  }
}
