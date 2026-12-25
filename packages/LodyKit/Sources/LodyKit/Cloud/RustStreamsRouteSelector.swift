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
  let foreground: Bool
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

/// Native multi-route Loro Streams selector for the Rust engine, aligned with
/// `packages/cloud-runtime/src/runtime/streams-routes.ts` (LodyAI/lody-ios#480)
/// and `LodyAI/Lody/scripts/streams-pilot`.
///
/// Only active on official Lody Cloud production builds; self-hosted builds bypass
/// probing and keep their configured `CF_WORKER_URL` origin. Probes are strictly
/// anonymous (`GET /readyz` + `WSS /ds/ws`, no tokens, no cookies, no redirects).
@MainActor
final class RustStreamsRouteSelector {
  nonisolated static let tokyoOrigin = "https://tokyo-streams.lody.ai"
  nonisolated static let gcpOrigin = "https://streams-api.loro.dev"

  nonisolated static let probeTimeoutSeconds: TimeInterval = 3.5
  nonisolated static let startupBudgetSeconds: TimeInterval = 0.9
  nonisolated static let routineIntervalSeconds: TimeInterval = 10 * 60
  nonisolated static let retryIntervalSeconds: TimeInterval = 60
  nonisolated static let rememberedForSeconds: TimeInterval = 24 * 60 * 60
  nonisolated static let settleDelaySeconds: TimeInterval = 0.4

  typealias RouteProbe = @Sendable (_ baseURL: String, _ timeoutSeconds: TimeInterval) async -> Double
  typealias GrantFetcher = @Sendable (_ workspaceId: String, _ userId: String) async -> RustStreamsGrantInfo?
  typealias Clock = @Sendable () -> TimeInterval
  typealias SleepFn = @Sendable (_ seconds: TimeInterval) async throws -> Void

  struct Sample: Equatable, Sendable {
    let at: TimeInterval
    let scores: RustStreamsRouteScores
  }

  private struct Selection {
    let direct: String
    let offersTokyo: Bool
    let threeRouteMode: Bool
    var expiresAt: TimeInterval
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
  private let now: Clock
  private let wallClock: Clock
  private let sleep: SleepFn
  private let defaults: UserDefaults
  private let storageSuffix: String
  private let startupBudget: TimeInterval
  private let probeTimeout: TimeInterval
  private let settleDelay: TimeInterval
  private let recordDiagnostic: (_ route: RustStreamsRoute, _ transport: RustStreamsTransport, _ event: String, _ ms: Int) -> Void

  private var selection: Selection?
  private var network: RustStreamsNetworkPath?
  private var foreground = true
  private var raceTask: Task<Void, Never>?
  private var settleTask: Task<Void, Never>?
  private var raceGeneration: UInt64 = 0

  var onRouteChanged: (@MainActor (_ url: String) -> Void)?

  init(
    isOfficialCloud: Bool = BackendEnvironment.isOfficialCloud,
    defaultDirectOrigin: String = BackendEnvironment.streamsSync,
    probe: @escaping RouteProbe = RustStreamsRouteSelector.liveProbe,
    grantFetcher: @escaping GrantFetcher = RustStreamsRouteSelector.livePlaintextGrantFetcher,
    now: @escaping Clock = { ProcessInfo.processInfo.systemUptime },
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
    self.now = now
    self.wallClock = wallClock
    self.sleep = sleep
    self.defaults = defaults
    self.storageSuffix = storageSuffix
    self.startupBudget = startupBudget
    self.probeTimeout = probeTimeout
    self.settleDelay = settleDelay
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

  /// Resolves the fastest verified Streams URL for workspace startup within the 900 ms budget,
  /// keeping the full probe race running in the background if the budget elapses early.
  func resolveForStartup(
    workspaceId: String,
    userId: String,
    encrypted: Bool
  ) async -> String {
    guard isOfficialCloud else { return defaultDirectOrigin }

    let currentNow = now()
    let direct: String
    let offersTokyo: Bool
    let offersGcp: Bool
    let expiresAt: TimeInterval

    if encrypted {
      // Plaintext /api/loro-streams/token must never be called for encrypted workspaces.
      // Until UniFFI exposes routeCandidates from e2eeContent:contentStreamsToken,
      // race the managed official cloud routes (matching LodyAI/Lody streams-pilot).
      direct = defaultDirectOrigin
      let isManaged = Self.managedGatewayFor(direct) == direct
      offersTokyo = Self.isSupportedDirectGateway(direct)
      offersGcp = isManaged
      expiresAt = currentNow + 3600
    } else if let grant = await grantFetcher(workspaceId, userId) {
      let rawOrigin = Self.normalizedOrigin(grant.gatewayBaseUrl) ?? defaultDirectOrigin
      direct = Self.managedGatewayFor(rawOrigin) ?? rawOrigin
      let candidates = Set(grant.routeCandidates ?? [])
      let supported = Self.isSupportedDirectGateway(direct)
      offersTokyo = supported && candidates.contains("tokyo")
      offersGcp = supported && candidates.contains("gcp") && Self.managedGatewayFor(direct) == direct
      expiresAt = currentNow + max(1, grant.expiresIn - 30)
    } else {
      // Offline or transient grant failure: do not block local startup.
      return defaultDirectOrigin
    }

    guard offersTokyo || offersGcp else {
      reset()
      return direct
    }

    let previous = selection
    let offerChanged = previous == nil
      || previous?.direct != direct
      || previous?.offersTokyo != offersTokyo
      || previous?.threeRouteMode != offersGcp
      || (previous?.expiresAt ?? 0) <= currentNow

    if offerChanged {
      cancelTasks()
      let warm = recall(direct: direct, offersTokyo: offersTokyo, threeRouteMode: offersGcp)
      selection = Selection(
        direct: direct,
        offersTokyo: offersTokyo,
        threeRouteMode: offersGcp,
        expiresAt: expiresAt,
        selected: .direct,
        warm: warm,
        samples: [],
        latestScores: nil,
        nextRaceAt: 0,
        generation: raceGeneration &+ 1
      )
    } else {
      selection?.expiresAt = expiresAt
    }

    guard canProbe, let current = selection else {
      return currentURL
    }
    // Reuse a fresh in-memory selection on the same network within TTL.
    if current.nextRaceAt > currentNow {
      return Self.url(for: current.selected, direct: current.direct)
    }

    return await runStartupRace()
  }

  func networkChanged(_ path: RustStreamsNetworkPath) {
    let previous = network
    network = path
    foreground = path.foreground

    if let previous,
       previous.transport == path.transport,
       previous.foreground == path.foreground,
       previous.available == path.available,
       previous.constrained == path.constrained,
       previous.expensive == path.expensive,
       (settleTask != nil || raceTask != nil || now() < (selection?.nextRaceAt ?? 0)) {
      return
    }

    if previous == nil && path.foreground && path.available {
      return
    }

    if let previous,
       previous.transport == path.transport,
       previous.available == path.available,
       previous.constrained == path.constrained,
       previous.expensive == path.expensive {
      setForeground(path.foreground)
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
    guard var state = selection, canProbe, now() < state.expiresAt else { return }
    let activeURL = Self.url(for: state.selected, direct: state.direct)
    guard activeURL == failedURL else { return }

    let failedRoute = state.selected
    let currentNow = now()
    let fresh = raceTask == nil && currentNow < state.nextRaceAt
    var scores = fresh ? state.latestScores : nil
    scores?[failedRoute] = .infinity

    var fallback: RustStreamsRoute = .direct
    if !(scores?.direct.isFinite ?? false) {
      let tokyoScore = state.offersTokyo ? (scores?.tokyo ?? .infinity) : .infinity
      let gcpScore = state.threeRouteMode ? (scores?.gcp ?? .infinity) : .infinity
      if min(tokyoScore, gcpScore).isFinite {
        fallback = tokyoScore <= gcpScore ? .tokyo : .gcp
      } else if failedRoute == .direct {
        // Already on direct with no known healthy alternate; schedule a re-race.
        state.nextRaceAt = min(fresh ? state.nextRaceAt : .infinity, currentNow + Self.retryIntervalSeconds)
        selection = state
        if !fresh && raceTask == nil && settleTask == nil {
          startBackgroundRace(notifyOnChange: true)
        }
        return
      }
    }

    cancelTasks()
    raceGeneration &+= 1
    state.generation = raceGeneration
    state.selected = fallback
    state.latestScores = scores
    state.nextRaceAt = min(fresh ? state.nextRaceAt : .infinity, currentNow + Self.retryIntervalSeconds)
    selection = state
    remember(state)
    recordDiagnostic(fallback, currentTransport, "fallback", 0)
    Self.logger.notice("RustStreamsRouteSelector fallback=\(fallback.rawValue, privacy: .public)")

    let nextURL = Self.url(for: fallback, direct: state.direct)
    if nextURL != failedURL {
      onRouteChanged?(nextURL)
    }
    if !fresh {
      startBackgroundRace(notifyOnChange: true)
    }
  }

  func reset() {
    cancelTasks()
    selection = nil
  }

  // MARK: - Private Race Orchestration

  private var canProbe: Bool {
    guard foreground else { return false }
    if let network {
      return network.available && network.foreground
    }
    return true
  }

  private var currentTransport: RustStreamsTransport {
    network?.transport ?? .other
  }

  private func pause() {
    cancelTasks()
    if var state = selection {
      state.warm = nil
      selection = state
    }
  }

  private func resume() {
    guard settleTask == nil, var state = selection, canProbe else { return }
    // Keep the current selection and re-race in the background with switching hysteresis.
    state.nextRaceAt = 1
    selection = state
    scheduleSettledRace()
  }

  private func scheduleNetworkChange() {
    cancelTasks()
    if var state = selection {
      raceGeneration &+= 1
      state.generation = raceGeneration
      state.selected = .direct
      state.warm = nil
      state.samples = []
      state.latestScores = nil
      state.nextRaceAt = 0
      selection = state
    }
    guard selection != nil, canProbe else { return }
    scheduleSettledRace()
  }

  private func scheduleSettledRace() {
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
      self.startBackgroundRace(notifyOnChange: true)
    }
  }

  private func cancelTasks() {
    settleTask?.cancel()
    settleTask = nil
    raceTask?.cancel()
    raceTask = nil
  }

  private func runStartupRace() async -> String {
    guard let state = selection, canProbe, now() < state.expiresAt else {
      return currentURL
    }
    let direct = state.direct
    let offersTokyo = state.offersTokyo
    let threeRouteMode = state.threeRouteMode
    let warm = state.warm
    let budget = startupBudget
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

    // Wait up to startupBudget (900 ms) for either the remembered route's probe or the cold race.
    if let warm, warm != .direct {
      let targetTask = warm == .tokyo ? tokyoTask : gcpTask
      if let targetTask {
        let passed = await Self.raceWithBudget(budget: budget, sleep: sleepFn) {
          let ms = await targetTask.value
          return ms.isFinite
        } ?? false
        if passed, selection?.generation == gen, now() < (selection?.expiresAt ?? 0), (selection?.nextRaceAt ?? 0) == 0 {
          selection?.selected = warm
          startupState.markReturned()
          recordDiagnostic(warm, currentTransport, "selected", 0)
          Self.logger.notice("RustStreamsRouteSelector startup_memory=\(warm.rawValue, privacy: .public)")
          return Self.url(for: warm, direct: direct)
        }
      }
      startupState.markReturned()
      return direct
    }

    // Cold start: wait up to 900 ms for the primary probes (or full race in 2-route mode).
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

    guard selection?.generation == gen, now() < (selection?.expiresAt ?? 0) else {
      startupState.markReturned()
      return currentURL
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
      if (selection?.nextRaceAt ?? 0) == 0 {
        selection?.selected = earlyChoice
      }
    } else if (selection?.nextRaceAt ?? 0) == 0 {
      // Primary finished before fullRace's MainActor hop: compute immediate choice from completed tasks.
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

  private func startBackgroundRace(notifyOnChange: Bool) {
    guard let state = selection, settleTask == nil, canProbe, now() < state.expiresAt else { return }
    guard raceTask == nil, now() >= state.nextRaceAt else { return }

    let direct = state.direct
    let offersTokyo = state.offersTokyo
    let threeRouteMode = state.threeRouteMode
    let coldTrial = threeRouteMode && state.nextRaceAt == 0
    let timeout = probeTimeout
    let probeFn = probe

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
    guard var state = selection, state.generation == generation, now() < state.expiresAt else { return }
    raceTask = nil
    let currentNow = now()
    let retentionCutoff = currentNow - 5 * Self.routineIntervalSeconds
    state.samples = Array(state.samples.filter { $0.at >= retentionCutoff }.suffix(4))
    state.samples.append(Sample(at: currentNow, scores: raw))
    state.latestScores = raw

    let ranked: RustStreamsRouteScores
    if state.threeRouteMode {
      ranked = RustStreamsRouteScores(
        direct: Self.rank(samples: state.samples, route: .direct),
        tokyo: state.offersTokyo ? Self.rank(samples: state.samples, route: .tokyo) : .infinity,
        gcp: Self.rank(samples: state.samples, route: .gcp)
      )
    } else {
      ranked = raw
    }

    let previous = state.selected
    let nextChoice = Self.choose(
      current: coldTrial ? nil : previous,
      scores: ranked,
      threeRouteMode: state.threeRouteMode
    )
    let wait = (network?.constrained == true) ? 3 * Self.routineIntervalSeconds : Self.routineIntervalSeconds
    state.nextRaceAt = currentNow + wait
    state.selected = nextChoice
    state.warm = nil
    selection = state
    remember(state)

    if nextChoice != previous {
      recordDiagnostic(nextChoice, currentTransport, "selected", 0)
      Self.logger.notice("RustStreamsRouteSelector switched=\(nextChoice.rawValue, privacy: .public)")
      if notifyOnChange {
        onRouteChanged?(Self.url(for: nextChoice, direct: state.direct))
      }
    }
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
        delegate.onFinish = {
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
    guard !workspaceId.isEmpty, !userId.isEmpty,
          let authToken = try? AuthKeychain.read(), !authToken.isEmpty else {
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
      guard (response as? HTTPURLResponse)?.statusCode == 200,
            let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let token = value["token"] as? String, !token.isEmpty,
            let address = value["gatewayBaseUrl"] as? String,
            let gatewayURL = URL(string: address),
            gatewayURL.scheme == "https", gatewayURL.user == nil, gatewayURL.password == nil,
            let expiry = value["expiresIn"] as? Double, expiry > 0 else {
        return nil
      }
      let candidates = value["routeCandidates"] as? [String]
      let shardHostSuffix = value["shardHostSuffix"] as? String
      if (try? AuthKeychain.read()) == authToken {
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
      }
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
  var onFinish: (@Sendable () -> Void)?

  func start(continuation: CheckedContinuation<String?, Never>) {
    lock.withLock {
      if completed {
        continuation.resume(returning: nil)
      } else {
        self.continuation = continuation
      }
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
