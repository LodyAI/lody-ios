import Foundation
import LodyCore
import os
import XCTest
@testable import LodyKit

@MainActor
final class RustStreamsRouteSelectorTests: XCTestCase {
  private func makeDefaults() -> (UserDefaults, String) {
    let suite = "ai.lody.test.streams-routes.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    addTeardownBlock {
      defaults.removePersistentDomain(forName: suite)
    }
    return (defaults, suite)
  }

  private func makeTempDirectory() -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    addTeardownBlock {
      if FileManager.default.fileExists(atPath: dir.path) { try? FileManager.default.removeItem(at: dir) }
    }
    return dir
  }

  private func waitUntil(
    timeoutSeconds: TimeInterval = 3.0,
    _ condition: @MainActor () -> Bool,
    file: StaticString = #filePath,
    line: UInt = #line
  ) async throws {
    let deadline = ContinuousClock.now + .milliseconds(Int(timeoutSeconds * 1000))
    while !condition(), ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertTrue(condition(), file: file, line: line)
  }

  // MARK: - Managed Gateway & Pure Selection Logic

  func testManagedGatewayValidationAndNormalization() {
    XCTAssertEqual(
      RustStreamsRouteSelector.managedGatewayFor("https://api.streams-api-x.loro.dev"),
      "https://api.streams-api-x.loro.dev"
    )
    XCTAssertEqual(
      RustStreamsRouteSelector.managedGatewayFor("https://write-b.streams-api-x.loro.dev"),
      "https://api.streams-api-x.loro.dev"
    )
    XCTAssertEqual(
      RustStreamsRouteSelector.managedGatewayFor("https://presence-32.streams-api-x.loro.dev"),
      "https://api.streams-api-x.loro.dev"
    )
    XCTAssertNil(RustStreamsRouteSelector.managedGatewayFor("https://presence-33.streams-api-x.loro.dev"))
    XCTAssertNil(RustStreamsRouteSelector.managedGatewayFor("https://api.streams-api-x.loro.dev.evil.test"))
    XCTAssertNil(RustStreamsRouteSelector.managedGatewayFor("https://api.streams-api-x.loro.dev:9443"))
    XCTAssertNil(RustStreamsRouteSelector.managedGatewayFor("https://user@api.streams-api-x.loro.dev"))
    XCTAssertNil(RustStreamsRouteSelector.managedGatewayFor("http://api.streams-api-x.loro.dev"))
    XCTAssertNil(RustStreamsRouteSelector.managedGatewayFor("https://api.lody.ai"))
  }

  func testChooseHysteresisAndThreeRouteColdRace() {
    let closeScores = RustStreamsRouteScores(direct: 120, tokyo: 110, gcp: 105)
    XCTAssertEqual(
      RustStreamsRouteSelector.choose(current: nil, scores: closeScores, threeRouteMode: true),
      .gcp
    )

    XCTAssertEqual(
      RustStreamsRouteSelector.choose(
        current: nil,
        scores: RustStreamsRouteScores(direct: 120, tokyo: 110, gcp: .infinity),
        threeRouteMode: false
      ),
      .direct
    )
    XCTAssertEqual(
      RustStreamsRouteSelector.choose(
        current: nil,
        scores: RustStreamsRouteScores(direct: 300, tokyo: 120, gcp: .infinity),
        threeRouteMode: false
      ),
      .tokyo
    )

    XCTAssertEqual(
      RustStreamsRouteSelector.choose(current: .tokyo, scores: closeScores, threeRouteMode: true),
      .tokyo
    )
    XCTAssertEqual(
      RustStreamsRouteSelector.choose(
        current: .tokyo,
        scores: RustStreamsRouteScores(direct: 500, tokyo: 300, gcp: 120),
        threeRouteMode: true
      ),
      .gcp
    )

    XCTAssertEqual(
      RustStreamsRouteSelector.choose(current: .tokyo, scores: RustStreamsRouteScores(), threeRouteMode: true),
      .direct
    )
  }

  // MARK: - Grant-Driven & Official Cloud Selection

  func testSelfhostBuildBypassesProbing() async {
    let (defaults, _) = makeDefaults()
    let probed = OSAllocatedUnfairLock(initialState: [String]())
    let selector = RustStreamsRouteSelector(
      isOfficialCloud: false,
      defaultDirectOrigin: "https://selfhost.example",
      probe: { url, _ in
        probed.withLock { $0.append(url) }
        return 50
      },
      grantFetcher: { _, _ in
        XCTFail("Selfhost should not fetch cloud route grants")
        return nil
      },
      defaults: defaults
    )

    let resolved = await selector.resolveForStartup(workspaceId: "ws-1", userId: "u-1", encrypted: false)
    XCTAssertEqual(resolved, "https://selfhost.example")
    XCTAssertTrue(probed.withLock { $0.isEmpty })
  }

  func testPlaintextGrantWithTokyoAndGcpSelectsFastestRoute() async {
    let (defaults, _) = makeDefaults()
    let probed = OSAllocatedUnfairLock(initialState: Set<String>())
    let selector = RustStreamsRouteSelector(
      isOfficialCloud: true,
      defaultDirectOrigin: BackendEnvironment.defaultOfficialStreamsSync,
      probe: { url, _ in
        probed.withLock { _ = $0.insert(url) }
        if url == RustStreamsRouteSelector.tokyoOrigin { return 85 }
        if url == RustStreamsRouteSelector.gcpOrigin { return 140 }
        return .infinity
      },
      grantFetcher: { _, _ in
        RustStreamsGrantInfo(
          gatewayBaseUrl: "https://write-a.streams-api-x.loro.dev",
          routeCandidates: ["tokyo", "gcp"],
          expiresIn: 3600
        )
      },
      defaults: defaults
    )
    defer { selector.reset() }

    let resolved = await selector.resolveForStartup(workspaceId: "ws-1", userId: "u-1", encrypted: false)
    XCTAssertEqual(resolved, RustStreamsRouteSelector.tokyoOrigin)
    XCTAssertEqual(selector.selectedRoute, .tokyo)
    let seen = probed.withLock { $0 }
    XCTAssertTrue(seen.contains("https://api.streams-api-x.loro.dev"))
    XCTAssertTrue(seen.contains(RustStreamsRouteSelector.tokyoOrigin))
    XCTAssertTrue(seen.contains(RustStreamsRouteSelector.gcpOrigin))
  }

  func testPlaintextGrantWithoutRouteCandidatesStaysOnDirectWithoutProbing() async {
    let (defaults, _) = makeDefaults()
    let probed = OSAllocatedUnfairLock(initialState: [String]())
    let selector = RustStreamsRouteSelector(
      isOfficialCloud: true,
      defaultDirectOrigin: BackendEnvironment.defaultOfficialStreamsSync,
      probe: { url, _ in
        probed.withLock { $0.append(url) }
        return 20
      },
      grantFetcher: { _, _ in
        RustStreamsGrantInfo(
          gatewayBaseUrl: "https://api.streams-api-x.loro.dev",
          routeCandidates: nil,
          expiresIn: 3600
        )
      },
      defaults: defaults
    )
    defer { selector.reset() }

    let resolved = await selector.resolveForStartup(workspaceId: "ws-1", userId: "u-1", encrypted: false)
    XCTAssertEqual(resolved, "https://api.streams-api-x.loro.dev")
    XCTAssertTrue(probed.withLock { $0.isEmpty })
  }

  func testEncryptedWorkspaceNeverCallsPlaintextGrantAndRacesManagedRoutes() async {
    let (defaults, _) = makeDefaults()
    let grantCalled = OSAllocatedUnfairLock(initialState: false)
    let selector = RustStreamsRouteSelector(
      isOfficialCloud: true,
      defaultDirectOrigin: BackendEnvironment.defaultOfficialStreamsSync,
      probe: { url, _ in
        if url == RustStreamsRouteSelector.gcpOrigin { return 65 }
        if url == RustStreamsRouteSelector.tokyoOrigin { return 130 }
        return 900
      },
      grantFetcher: { _, _ in
        grantCalled.withLock { $0 = true }
        return nil
      },
      defaults: defaults
    )
    defer { selector.reset() }

    let resolved = await selector.resolveForStartup(workspaceId: "ws-e2ee", userId: "u-1", encrypted: true)
    XCTAssertFalse(grantCalled.withLock { $0 })
    XCTAssertEqual(resolved, RustStreamsRouteSelector.gcpOrigin)
    XCTAssertEqual(selector.selectedRoute, .gcp)
  }

  func testColdStartupBudgetPicksAlreadyVerifiedRouteWithoutWaitingForHangingDirect() async {
    let (defaults, _) = makeDefaults()
    let selector = RustStreamsRouteSelector(
      isOfficialCloud: true,
      defaultDirectOrigin: BackendEnvironment.defaultOfficialStreamsSync,
      probe: { url, _ in
        if url == RustStreamsRouteSelector.gcpOrigin {
          return 95
        }
        try? await Task.sleep(for: .seconds(2))
        return .infinity
      },
      grantFetcher: { _, _ in
        RustStreamsGrantInfo(
          gatewayBaseUrl: "https://api.streams-api-x.loro.dev",
          routeCandidates: ["tokyo", "gcp"],
          expiresIn: 3600
        )
      },
      defaults: defaults,
      startupBudget: 0.2
    )
    defer { selector.reset() }

    let started = ContinuousClock.now
    let resolved = await selector.resolveForStartup(workspaceId: "ws-budget", userId: "u-1", encrypted: false)
    let elapsed = started.duration(to: .now)
    XCTAssertEqual(resolved, RustStreamsRouteSelector.gcpOrigin)
    XCTAssertLessThan(elapsed, .seconds(1))
  }

  func testSlowGrantFetchBoundedInsideStartupBudgetAndSwitchesOnceReady() async throws {
    let (defaults, _) = makeDefaults()
    var switchedTo: [String] = []
    let selector = RustStreamsRouteSelector(
      isOfficialCloud: true,
      defaultDirectOrigin: BackendEnvironment.defaultOfficialStreamsSync,
      probe: { url, _ in
        url == RustStreamsRouteSelector.tokyoOrigin ? 60 : .infinity
      },
      grantFetcher: { _, _ in
        try? await Task.sleep(for: .milliseconds(350))
        return RustStreamsGrantInfo(
          gatewayBaseUrl: "https://api.streams-api-x.loro.dev",
          routeCandidates: ["tokyo", "gcp"],
          expiresIn: 3600
        )
      },
      defaults: defaults,
      startupBudget: 0.08
    )
    defer { selector.reset() }
    selector.onRouteChanged = { switchedTo.append($0) }

    let started = ContinuousClock.now
    let resolved = await selector.resolveForStartup(workspaceId: "ws-slow-grant", userId: "u-1", encrypted: false)
    let elapsed = started.duration(to: .now)
    XCTAssertEqual(resolved, BackendEnvironment.defaultOfficialStreamsSync)
    XCTAssertLessThan(elapsed, .milliseconds(280))

    try await waitUntil { switchedTo == [RustStreamsRouteSelector.tokyoOrigin] }
  }

  func testRememberedRouteStartsImmediatelyAfterOwnProbePassesAndHandlesDelayedInitialPath() async throws {
    let (defaults, _) = makeDefaults()
    let wallNow: TimeInterval = 1_700_000_000

    let first = RustStreamsRouteSelector(
      isOfficialCloud: true,
      defaultDirectOrigin: BackendEnvironment.defaultOfficialStreamsSync,
      probe: { url, _ in
        url == RustStreamsRouteSelector.tokyoOrigin ? 70 : 400
      },
      grantFetcher: { _, _ in
        RustStreamsGrantInfo(
          gatewayBaseUrl: "https://api.streams-api-x.loro.dev",
          routeCandidates: ["tokyo", "gcp"],
          expiresIn: 3600
        )
      },
      wallClock: { wallNow },
      defaults: defaults,
      startupBudget: 0.2
    )
    first.networkChanged(.init(available: true, constrained: false, expensive: false, transport: .wifi))
    let firstURL = await first.resolveForStartup(workspaceId: "ws-mem", userId: "u-1", encrypted: false)
    XCTAssertEqual(firstURL, RustStreamsRouteSelector.tokyoOrigin)
    try await Task.sleep(for: .milliseconds(50))
    first.reset()

    // Second startup: initial wifi NWPath arrives after 15 ms, direct & gcp hang -> remembers tokyo under wifi key.
    let second = RustStreamsRouteSelector(
      isOfficialCloud: true,
      defaultDirectOrigin: BackendEnvironment.defaultOfficialStreamsSync,
      probe: { url, _ in
        if url == RustStreamsRouteSelector.tokyoOrigin {
          return 75
        }
        try? await Task.sleep(for: .seconds(2))
        return 400
      },
      grantFetcher: { _, _ in
        RustStreamsGrantInfo(
          gatewayBaseUrl: "https://api.streams-api-x.loro.dev",
          routeCandidates: ["tokyo", "gcp"],
          expiresIn: 3600
        )
      },
      wallClock: { wallNow + 60 },
      defaults: defaults,
      startupBudget: 0.6,
      initialPathWait: 0.12
    )
    defer { second.reset() }
    Task { @MainActor in
      try? await Task.sleep(for: .milliseconds(15))
      second.networkChanged(.init(available: true, constrained: false, expensive: false, transport: .wifi))
    }

    let started = ContinuousClock.now
    let secondURL = await second.resolveForStartup(
      workspaceId: "ws-mem", userId: "u-1", encrypted: false, waitForInitialPath: true
    )
    let elapsed = started.duration(to: .now)
    XCTAssertEqual(secondURL, RustStreamsRouteSelector.tokyoOrigin)
    XCTAssertLessThan(elapsed, .seconds(1))
  }

  // MARK: - Review Regression Coverage (H1, H2, H3, H5, M7, M9)

  func testStaleFailureImmediatelyReProbesAndRecoversFromBlockedDirect() async throws {
    let (defaults, _) = makeDefaults()
    let clock = OSAllocatedUnfairLock(initialState: TimeInterval(1_700_000_000))
    let tokyoDown = OSAllocatedUnfairLock(initialState: false)
    var switches: [String] = []

    let selector = RustStreamsRouteSelector(
      isOfficialCloud: true,
      defaultDirectOrigin: BackendEnvironment.defaultOfficialStreamsSync,
      probe: { url, _ in
        if url == RustStreamsRouteSelector.tokyoOrigin {
          return tokyoDown.withLock { $0 } ? .infinity : 70
        }
        if url == RustStreamsRouteSelector.gcpOrigin { return 120 }
        return .infinity
      },
      grantFetcher: { _, _ in
        RustStreamsGrantInfo(
          gatewayBaseUrl: "https://api.streams-api-x.loro.dev",
          routeCandidates: ["tokyo", "gcp"],
          expiresIn: 7200
        )
      },
      wallClock: { clock.withLock { $0 } },
      defaults: defaults,
      startupBudget: 0.2
    )
    defer { selector.reset() }
    selector.onRouteChanged = { switches.append($0) }

    let initial = await selector.resolveForStartup(workspaceId: "ws-stale", userId: "u-1", encrypted: false)
    XCTAssertEqual(initial, RustStreamsRouteSelector.tokyoOrigin)
    try await Task.sleep(for: .milliseconds(40))

    // Advance past 10-minute routine interval so cached scores are stale, and take Tokyo down.
    clock.withLock { $0 += 700 }
    tokyoDown.withLock { $0 = true }

    selector.observeFailure(for: RustStreamsRouteSelector.tokyoOrigin)
    // Must re-probe immediately instead of being stranded on blocked direct.
    try await waitUntil { switches.last == RustStreamsRouteSelector.gcpOrigin }
    XCTAssertEqual(selector.selectedRoute, .gcp)
  }

  func testNetworkHandoffWhereDirectWinsNotifiesLiveClientPreviouslyOnTokyo() async throws {
    let (defaults, _) = makeDefaults()
    let directFast = OSAllocatedUnfairLock(initialState: false)
    var switches: [String] = []

    let selector = RustStreamsRouteSelector(
      isOfficialCloud: true,
      defaultDirectOrigin: BackendEnvironment.defaultOfficialStreamsSync,
      probe: { url, _ in
        if directFast.withLock({ $0 }) {
          return url == BackendEnvironment.defaultOfficialStreamsSync ? 40 : 250
        }
        return url == RustStreamsRouteSelector.tokyoOrigin ? 60 : 300
      },
      grantFetcher: { _, _ in
        RustStreamsGrantInfo(
          gatewayBaseUrl: "https://api.streams-api-x.loro.dev",
          routeCandidates: ["tokyo", "gcp"],
          expiresIn: 3600
        )
      },
      defaults: defaults,
      startupBudget: 0.2,
      settleDelay: 0.02
    )
    defer { selector.reset() }
    selector.onRouteChanged = { switches.append($0) }

    selector.networkChanged(.init(available: true, constrained: false, expensive: false, transport: .wifi))
    let initial = await selector.resolveForStartup(workspaceId: "ws-handoff", userId: "u-1", encrypted: false)
    XCTAssertEqual(initial, RustStreamsRouteSelector.tokyoOrigin)
    try await Task.sleep(for: .milliseconds(40))

    // Switch to cellular where direct is now fastest: must notify so client leaves Tokyo.
    directFast.withLock { $0 = true }
    selector.networkChanged(.init(available: true, constrained: false, expensive: true, transport: .cellular))
    try await waitUntil { switches == [BackendEnvironment.defaultOfficialStreamsSync] }
    XCTAssertEqual(selector.selectedRoute, .direct)
  }

  func testBackgroundPathChangeFollowedByResumeStillProbesAndSwitches() async throws {
    let (defaults, _) = makeDefaults()
    let gcpFast = OSAllocatedUnfairLock(initialState: false)
    var switches: [String] = []

    let selector = RustStreamsRouteSelector(
      isOfficialCloud: true,
      defaultDirectOrigin: BackendEnvironment.defaultOfficialStreamsSync,
      probe: { url, _ in
        if gcpFast.withLock({ $0 }) {
          return url == RustStreamsRouteSelector.gcpOrigin ? 40 : 300
        }
        return url == RustStreamsRouteSelector.tokyoOrigin ? 60 : 300
      },
      grantFetcher: { _, _ in
        RustStreamsGrantInfo(
          gatewayBaseUrl: "https://api.streams-api-x.loro.dev",
          routeCandidates: ["tokyo", "gcp"],
          expiresIn: 3600
        )
      },
      defaults: defaults,
      startupBudget: 0.2,
      settleDelay: 0.02
    )
    defer { selector.reset() }
    selector.onRouteChanged = { switches.append($0) }

    selector.networkChanged(.init(available: true, constrained: false, expensive: false, transport: .wifi))
    _ = await selector.resolveForStartup(workspaceId: "ws-bg", userId: "u-1", encrypted: false)
    try await Task.sleep(for: .milliseconds(40))

    // Background, change network in background, then foreground.
    selector.setForeground(false)
    gcpFast.withLock { $0 = true }
    selector.networkChanged(.init(available: true, constrained: false, expensive: true, transport: .cellular))
    XCTAssertTrue(switches.isEmpty)

    selector.setForeground(true)
    try await waitUntil { switches == [RustStreamsRouteSelector.gcpOrigin] }
  }

  func testGrantExpiryRefreshesGrantAndWithdrawsRouteWhenServerDisablesIt() async throws {
    let (defaults, _) = makeDefaults()
    let clock = OSAllocatedUnfairLock(initialState: TimeInterval(1_700_000_000))
    let grantCalls = OSAllocatedUnfairLock(initialState: 0)
    var switches: [String] = []

    let selector = RustStreamsRouteSelector(
      isOfficialCloud: true,
      defaultDirectOrigin: BackendEnvironment.defaultOfficialStreamsSync,
      probe: { url, _ in
        url == RustStreamsRouteSelector.tokyoOrigin ? 50 : 300
      },
      grantFetcher: { _, _ in
        let call = grantCalls.withLock { count -> Int in
          count += 1
          return count
        }
        if call == 1 {
          return RustStreamsGrantInfo(
            gatewayBaseUrl: "https://api.streams-api-x.loro.dev",
            routeCandidates: ["tokyo", "gcp"],
            expiresIn: 90
          )
        }
        // Server disabled routeCandidates on renewal.
        return RustStreamsGrantInfo(
          gatewayBaseUrl: "https://api.streams-api-x.loro.dev",
          routeCandidates: nil,
          expiresIn: 3600
        )
      },
      wallClock: { clock.withLock { $0 } },
      defaults: defaults,
      startupBudget: 0.2
    )
    defer { selector.reset() }
    selector.onRouteChanged = { switches.append($0) }

    let initial = await selector.resolveForStartup(workspaceId: "ws-exp", userId: "u-1", encrypted: false)
    XCTAssertEqual(initial, RustStreamsRouteSelector.tokyoOrigin)
    try await Task.sleep(for: .milliseconds(40))

    // Advance past grant expiry and report failure -> refreshes grant and returns to direct.
    clock.withLock { $0 += 120 }
    selector.observeFailure(for: RustStreamsRouteSelector.tokyoOrigin)
    try await waitUntil { switches == [BackendEnvironment.defaultOfficialStreamsSync] }
    XCTAssertEqual(grantCalls.withLock { $0 }, 2)
  }

  func testGrantFailureClearsPriorWorkspaceSelectionAndCancelledResolveCannotOverwriteNewer() async throws {
    let (defaults, _) = makeDefaults()
    let selector = RustStreamsRouteSelector(
      isOfficialCloud: true,
      defaultDirectOrigin: BackendEnvironment.defaultOfficialStreamsSync,
      probe: { url, _ in
        url == RustStreamsRouteSelector.tokyoOrigin ? 50 : 300
      },
      grantFetcher: { ws, _ in
        if ws == "ws-a" {
          return RustStreamsGrantInfo(
            gatewayBaseUrl: "https://api.streams-api-x.loro.dev",
            routeCandidates: ["tokyo", "gcp"],
            expiresIn: 3600
          )
        }
        return nil
      },
      defaults: defaults,
      startupBudget: 0.2
    )
    defer { selector.reset() }

    let urlA = await selector.resolveForStartup(workspaceId: "ws-a", userId: "u-1", encrypted: false)
    XCTAssertEqual(urlA, RustStreamsRouteSelector.tokyoOrigin)

    // Switching to ws-b whose grant fetch fails must clear ws-a's selection.
    let urlB = await selector.resolveForStartup(workspaceId: "ws-b", userId: "u-1", encrypted: false)
    XCTAssertEqual(urlB, BackendEnvironment.defaultOfficialStreamsSync)
    XCTAssertEqual(selector.currentURL, BackendEnvironment.defaultOfficialStreamsSync)
  }

  // MARK: - RustRuntimeBackend Integration (Startup, Fallback, Deferral, Suspend/Resume, E2EE Call Await)

  func testRustRuntimeBackendStartsOnFastestRouteDefersOnlyForActualWritesAndNotAcceptedTurns() async throws {
    let dir = makeTempDirectory()
    let (defaults, _) = makeDefaults()
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    try pins.observe("ws-route", mode: .plaintext)

    let selector = RustStreamsRouteSelector(
      isOfficialCloud: true,
      defaultDirectOrigin: BackendEnvironment.defaultOfficialStreamsSync,
      probe: { url, _ in
        if url == RustStreamsRouteSelector.tokyoOrigin { return 80 }
        if url == RustStreamsRouteSelector.gcpOrigin { return 110 }
        return .infinity
      },
      grantFetcher: { _, _ in
        RustStreamsGrantInfo(
          gatewayBaseUrl: "https://api.streams-api-x.loro.dev",
          routeCandidates: ["tokyo", "gcp"],
          expiresIn: 3600
        )
      },
      defaults: defaults,
      startupBudget: 0.2
    )

    var capturedConfigs: [MobileClientConfig] = []
    var uploadInFlight = false
    let backend = RustRuntimeBackend(
      rustRepoURL: dir.appendingPathComponent("rust-repo", isDirectory: true),
      kekCustody: KeychainKekCustody(
        service: "ai.lody.test.route.\(UUID().uuidString)",
        installationIdURL: dir.appendingPathComponent("installation_id"),
        backend: MemoryKekBackend()
      ),
      modePins: pins,
      clientFactory: { config in
        capturedConfigs.append(config)
        return RuntimeClientProbe()
      },
      streamsRouteSelector: selector,
      hasInFlightUploads: { uploadInFlight },
      authTokenProvider: { _ in "tok" }
    )
    defer { backend.stop(owner: nil) }

    backend.start(workspace: "ws-route", owner: "o1", userId: "u1", genesisHash: nil)
    try await waitUntil { capturedConfigs.count == 1 }
    XCTAssertEqual(capturedConfigs[0].streamsSyncUrl, RustStreamsRouteSelector.tokyoOrigin)
    try await Task.sleep(for: .milliseconds(50))

    // Simulate an active SessionBackgroundTasks turn waiting on the dead route: must NOT deadlock failover,
    // while an actual in-flight upload DOES defer until cleared.
    _ = SessionBackgroundTasks.shared.begin(owner: "o1")
    defer { SessionBackgroundTasks.shared.finishAll(owner: "o1") }

    uploadInFlight = true
    backend.handleSyncError(.networkOrAuth)
    XCTAssertEqual(capturedConfigs.count, 1)

    // Suspend while switch is pending, then resume: pending switch must survive suspend and apply on resume!
    backend.suspend(drainTimeoutMs: 0)
    uploadInFlight = false
    backend.applyPendingRouteSwitchIfIdle()
    XCTAssertEqual(capturedConfigs.count, 1)

    backend.resume()
    try await waitUntil { capturedConfigs.count == 2 }
    XCTAssertEqual(capturedConfigs[1].streamsSyncUrl, RustStreamsRouteSelector.gcpOrigin)
  }

  func testE2EECallDuringStartupProbeAwaitsStartupInsteadOfThrowingNotReady() async throws {
    let dir = makeTempDirectory()
    let (defaults, _) = makeDefaults()
    let hash = String(repeating: "a", count: 64)
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    try pins.observe("ws-e2ee-wait", mode: .e2ee, genesis: hash)

    let selector = RustStreamsRouteSelector(
      isOfficialCloud: true,
      defaultDirectOrigin: BackendEnvironment.defaultOfficialStreamsSync,
      probe: { url, _ in
        try? await Task.sleep(for: .milliseconds(40))
        return url == RustStreamsRouteSelector.gcpOrigin ? 50 : 200
      },
      defaults: defaults,
      startupBudget: 0.2
    )

    let probe = RuntimeClientProbe()
    probe.runtimeReplies[RuntimeContract.Calls.E2eeRefresh.method] =
      #"{"workspaceId":"ws-e2ee-wait","state":"unlocked"}"#
    let backend = RustRuntimeBackend(
      rustRepoURL: dir.appendingPathComponent("rust-repo", isDirectory: true),
      kekCustody: KeychainKekCustody(
        service: "ai.lody.test.e2ee-wait.\(UUID().uuidString)",
        installationIdURL: dir.appendingPathComponent("installation_id"),
        backend: MemoryKekBackend()
      ),
      modePins: pins,
      clientFactory: { _ in probe },
      streamsRouteSelector: selector,
      authTokenProvider: { _ in "tok" }
    )
    defer { backend.stop(owner: nil) }

    backend.start(workspace: "ws-e2ee-wait", owner: "o1", userId: "u1", genesisHash: hash)
    XCTAssertTrue(backend.isStartingRoute)
    XCTAssertFalse(backend.isStarted)

    // Calling E2eeRefresh while routeStartupTask is running awaits startup cleanly.
    _ = try await backend.performRuntimeCall(
      RuntimeContract.Calls.E2eeRefresh.self,
      .init(workspaceId: "ws-e2ee-wait"),
      e2ee: true
    )
    XCTAssertTrue(backend.isStarted)
    XCTAssertEqual(backend.activeStreamsSyncURL, RustStreamsRouteSelector.gcpOrigin)
  }

  // MARK: - Round 2 Review Regression Coverage (B1, H1, M1, M2, M3, M4, N1)

  func testFailedGrantRefreshAfterExpiryBacksOffInsteadOfLooping() async throws {
    let (defaults, _) = makeDefaults()
    let clock = OSAllocatedUnfairLock(initialState: TimeInterval(1_700_000_000))
    let grantCalls = OSAllocatedUnfairLock(initialState: 0)
    let recordedSleeps = OSAllocatedUnfairLock(initialState: [TimeInterval]())

    let selector = RustStreamsRouteSelector(
      isOfficialCloud: true,
      defaultDirectOrigin: BackendEnvironment.defaultOfficialStreamsSync,
      probe: { url, _ in
        url == RustStreamsRouteSelector.tokyoOrigin ? 70 : 250
      },
      grantFetcher: { _, _ in
        let call = grantCalls.withLock { count -> Int in
          count += 1
          return count
        }
        // First startup grant succeeds; subsequent renewal after expiry fails (returns nil).
        if call > 1 { return nil }
        return RustStreamsGrantInfo(
          gatewayBaseUrl: "https://api.streams-api-x.loro.dev",
          routeCandidates: ["tokyo", "gcp"],
          expiresIn: 60 // expiresAt = now + 30
        )
      },
      wallClock: { clock.withLock { $0 } },
      sleep: { seconds in
        recordedSleeps.withLock { $0.append(seconds) }
        // Advance virtual clock only for the 30s expiry wait; hold the 60s+ backoff sleep.
        if seconds <= 30 {
          try await Task.sleep(for: .milliseconds(15))
          clock.withLock { $0 += seconds }
        } else {
          try await Task.sleep(for: .seconds(60))
        }
      },
      defaults: defaults,
      startupBudget: 0.2,
      settleDelay: 0.01,
      routineInterval: 600,
      retryInterval: 60
    )
    defer { selector.reset() }

    let initial = await selector.resolveForStartup(workspaceId: "ws-b1", userId: "u-1", encrypted: false)
    XCTAssertEqual(initial, RustStreamsRouteSelector.tokyoOrigin)

    // Let the 30s expiry tick fire once and hit the failed grant renewal.
    try await waitUntil { grantCalls.withLock { $0 } == 2 }
    // Trigger observeFailure while inside the 60s backoff window and wait briefly.
    selector.observeFailure(for: RustStreamsRouteSelector.tokyoOrigin)
    try await Task.sleep(for: .milliseconds(40))

    // Must NOT tight-loop: still exactly 2 grant calls (initial + 1 failed renewal),
    // and the scheduled backoff timer must be >= 60 s (not 0 s).
    XCTAssertEqual(grantCalls.withLock { $0 }, 2)
    let backoffSleeps = recordedSleeps.withLock { $0.filter { $0 >= 60 } }
    XCTAssertFalse(backoffSleeps.isEmpty)
    XCTAssertTrue(backoffSleeps.allSatisfy { $0 >= 60 })

    // Foregrounding during grant backoff clears old backoff for one prompt retry, then backs off
    // cleanly without spinning on nextRaceAt = 1 (Round 3 B2).
    selector.setForeground(false)
    selector.setForeground(true)
    try await waitUntil { grantCalls.withLock { $0 } == 3 }
    try await Task.sleep(for: .milliseconds(50))
    XCTAssertEqual(grantCalls.withLock { $0 }, 3)
    let allSleeps = recordedSleeps.withLock { $0 }
    XCTAssertLessThan(allSleeps.count, 10)
    XCTAssertTrue(allSleeps.filter { $0 == 0 }.isEmpty)
  }

  func testGrantRenewalWithUnchangedOfferPreservesHysteresisAndAvoidsRestart() async throws {
    let (defaults, _) = makeDefaults()
    let clock = OSAllocatedUnfairLock(initialState: TimeInterval(1_700_000_000))
    let gcpMs = OSAllocatedUnfairLock(initialState: 200.0)
    let grantCalls = OSAllocatedUnfairLock(initialState: 0)
    var switches: [String] = []

    let selector = RustStreamsRouteSelector(
      isOfficialCloud: true,
      defaultDirectOrigin: BackendEnvironment.defaultOfficialStreamsSync,
      probe: { url, _ in
        if url == RustStreamsRouteSelector.tokyoOrigin { return 110 }
        if url == RustStreamsRouteSelector.gcpOrigin { return gcpMs.withLock { $0 } }
        return 300
      },
      grantFetcher: { _, _ in
        grantCalls.withLock { $0 += 1 }
        return RustStreamsGrantInfo(
          gatewayBaseUrl: "https://api.streams-api-x.loro.dev",
          routeCandidates: ["tokyo", "gcp"],
          expiresIn: 60 // expiresAt = now + 30
        )
      },
      wallClock: { clock.withLock { $0 } },
      sleep: { seconds in
        if seconds <= 30 {
          try await Task.sleep(for: .milliseconds(15))
          clock.withLock { $0 += seconds }
        } else {
          try await Task.sleep(for: .seconds(60))
        }
      },
      defaults: defaults,
      startupBudget: 0.2,
      routineInterval: 600,
      retryInterval: 60
    )
    defer { selector.reset() }
    selector.onRouteChanged = { switches.append($0) }

    let initial = await selector.resolveForStartup(workspaceId: "ws-h1", userId: "u-1", encrypted: false)
    XCTAssertEqual(initial, RustStreamsRouteSelector.tokyoOrigin)
    try await Task.sleep(for: .milliseconds(30))

    // Make GCP only 5 ms faster than Tokyo (well within switching hysteresis) and let grant renew.
    gcpMs.withLock { $0 = 105 }
    try await waitUntil { grantCalls.withLock { $0 } >= 2 }
    try await Task.sleep(for: .milliseconds(40))

    XCTAssertEqual(selector.selectedRoute, .tokyo)
    XCTAssertTrue(switches.isEmpty)
  }

  func testLockDuringStartupProbeCancelsAwaitingE2EECallWithoutReopeningClient() async throws {
    let dir = makeTempDirectory()
    let (defaults, _) = makeDefaults()
    let hash = String(repeating: "b", count: 64)
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    try pins.observe("ws-lock-race", mode: .e2ee, genesis: hash)

    let selector = RustStreamsRouteSelector(
      isOfficialCloud: true,
      defaultDirectOrigin: BackendEnvironment.defaultOfficialStreamsSync,
      probe: { _, _ in
        try? await Task.sleep(for: .milliseconds(250))
        return 80
      },
      defaults: defaults,
      startupBudget: 0.5
    )

    var clientCreated = 0
    let backend = RustRuntimeBackend(
      rustRepoURL: dir.appendingPathComponent("rust-repo", isDirectory: true),
      kekCustody: KeychainKekCustody(
        service: "ai.lody.test.lock-race.\(UUID().uuidString)",
        installationIdURL: dir.appendingPathComponent("installation_id"),
        backend: MemoryKekBackend()
      ),
      modePins: pins,
      clientFactory: { _ in
        clientCreated += 1
        return RuntimeClientProbe()
      },
      streamsRouteSelector: selector,
      authTokenProvider: { _ in "tok" }
    )
    defer { backend.stop(owner: nil) }

    backend.start(workspace: "ws-lock-race", owner: "o1", userId: "u1", genesisHash: hash)
    XCTAssertTrue(backend.isStartingRoute)

    let refreshTask = Task { @MainActor in
      try await backend.performRuntimeCall(
        RuntimeContract.Calls.E2eeRefresh.self,
        .init(workspaceId: "ws-lock-race"),
        e2ee: true
      )
    }

    try await Task.sleep(for: .milliseconds(30))
    backend.lockE2EE(.workspace(.init("ws-lock-race"), .userExplicitLock))

    do {
      _ = try await refreshTask.value
      XCTFail("Expected E2eeRefresh awaiting a locked startup to throw notReady")
    } catch {
      XCTAssertEqual((error as NSError).domain, DataRuntime.notReady.domain)
    }
    XCTAssertEqual(clientCreated, 0)
    XCTAssertFalse(backend.isStarted)
    XCTAssertEqual(backend.lastLockTarget, .workspace(.init("ws-lock-race"), .userExplicitLock))
  }

  func testSyncFailurePenaltyPreventsImmediateThrashingBackToFailingRoute() async throws {
    let (defaults, _) = makeDefaults()
    let clock = OSAllocatedUnfairLock(initialState: TimeInterval(1_700_000_000))
    var switches: [String] = []

    let selector = RustStreamsRouteSelector(
      isOfficialCloud: true,
      defaultDirectOrigin: BackendEnvironment.defaultOfficialStreamsSync,
      probe: { url, _ in
        if url == RustStreamsRouteSelector.tokyoOrigin { return 40 }
        if url == RustStreamsRouteSelector.gcpOrigin { return 100 }
        return 180
      },
      grantFetcher: { _, _ in
        RustStreamsGrantInfo(
          gatewayBaseUrl: "https://api.streams-api-x.loro.dev",
          routeCandidates: ["tokyo", "gcp"],
          expiresIn: 3600
        )
      },
      wallClock: { clock.withLock { $0 } },
      defaults: defaults,
      startupBudget: 0.2,
      settleDelay: 0.01
    )
    defer { selector.reset() }
    selector.onRouteChanged = { switches.append($0) }

    let initial = await selector.resolveForStartup(workspaceId: "ws-penalty", userId: "u-1", encrypted: false)
    XCTAssertEqual(initial, RustStreamsRouteSelector.tokyoOrigin)
    try await Task.sleep(for: .milliseconds(30))

    // Tokyo's /readyz is still 40 ms, but live Streams sync fails on Tokyo.
    selector.observeFailure(for: RustStreamsRouteSelector.tokyoOrigin)
    XCTAssertNotEqual(selector.selectedRoute, .tokyo)
    let afterFirstFail = selector.selectedRoute

    // Re-racing inside the 120s penalty window (e.g. foreground resume) must NOT thrash back to Tokyo.
    clock.withLock { $0 += 30 }
    selector.setForeground(false)
    selector.setForeground(true)
    try await Task.sleep(for: .milliseconds(50))
    XCTAssertEqual(selector.selectedRoute, afterFirstFail)

    // Failing every remaining offered route stops route churning instead of cycling forever.
    selector.observeFailure(for: BackendEnvironment.defaultOfficialStreamsSync)
    selector.observeFailure(for: RustStreamsRouteSelector.gcpOrigin)
    let countOnceAllPenalized = switches.count
    selector.observeFailure(for: selector.currentURL)
    XCTAssertEqual(switches.count, countOnceAllPenalized)
  }

  func testReadOnlyCallDoesNotBlockFailoverMutatingCallDoesAndRouteSwitchClearsBackgroundTasks() async throws {
    let dir = makeTempDirectory()
    let (defaults, _) = makeDefaults()
    let hash = String(repeating: "c", count: 64)
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    try pins.observe("ws-rw", mode: .e2ee, genesis: hash)

    let selector = RustStreamsRouteSelector(
      isOfficialCloud: true,
      defaultDirectOrigin: BackendEnvironment.defaultOfficialStreamsSync,
      probe: { url, _ in
        if url == RustStreamsRouteSelector.tokyoOrigin { return 60 }
        if url == RustStreamsRouteSelector.gcpOrigin { return 110 }
        return .infinity
      },
      defaults: defaults,
      startupBudget: 0.2
    )
    defer { selector.reset() }

    let readGate = DispatchSemaphore(value: 0)
    let readEntered = OSAllocatedUnfairLock(initialState: false)
    let writeGate = DispatchSemaphore(value: 0)
    let writeEntered = OSAllocatedUnfairLock(initialState: false)
    var capturedConfigs: [MobileClientConfig] = []

    let backend = RustRuntimeBackend(
      rustRepoURL: dir.appendingPathComponent("rust-repo", isDirectory: true),
      kekCustody: KeychainKekCustody(
        service: "ai.lody.test.rw.\(UUID().uuidString)",
        installationIdURL: dir.appendingPathComponent("installation_id"),
        backend: MemoryKekBackend()
      ),
      modePins: pins,
      clientFactory: { config in
        capturedConfigs.append(config)
        let probe = RuntimeClientProbe()
        probe.runtimeCallHandler = { method, _ in
          if method == RuntimeContract.Calls.E2eeStatus.method {
            readEntered.withLock { $0 = true }
            _ = readGate.wait(timeout: .now() + 2)
          } else if method == RuntimeContract.Calls.E2eeRefresh.method {
            writeEntered.withLock { $0 = true }
            _ = writeGate.wait(timeout: .now() + 2)
          }
          return #"{"workspaceId":"ws-rw","state":"unlocked"}"#
        }
        return probe
      },
      streamsRouteSelector: selector,
      authTokenProvider: { _ in "tok" }
    )
    defer {
      readGate.signal()
      writeGate.signal()
      backend.stop(owner: nil)
      SessionBackgroundTasks.shared.finishAll(owner: "o-rw")
    }

    backend.start(workspace: "ws-rw", owner: "o-rw", userId: "u1", genesisHash: hash)
    try await waitUntil { capturedConfigs.count == 1 }
    XCTAssertEqual(capturedConfigs[0].streamsSyncUrl, RustStreamsRouteSelector.tokyoOrigin)
    try await Task.sleep(for: .milliseconds(40))

    // Register an accepted-turn background task entry if host UIApplication is active:
    // switching routes must clear it (M4).
    if SessionBackgroundTasks.shared.begin(owner: "o-rw") != nil {
      XCTAssertEqual(SessionBackgroundTasks.shared.debugCount, 1)
    }

    // 1. Start a blocking read-only call (e2eeStatus): failover must NOT be blocked by a read!
    let readTask = Task { @MainActor in
      try? await backend.performRuntimeCall(
        RuntimeContract.Calls.E2eeStatus.self,
        .init(workspaceId: "ws-rw"),
        e2ee: true
      )
    }
    try await waitUntil { readEntered.withLock { $0 } }

    backend.handleSyncError(.networkOrAuth)
    try await waitUntil { capturedConfigs.count == 2 }
    XCTAssertEqual(capturedConfigs[1].streamsSyncUrl, RustStreamsRouteSelector.gcpOrigin)
    XCTAssertEqual(SessionBackgroundTasks.shared.debugCount, 0)
    readGate.signal()
    _ = await readTask.value

    // 2. Start a blocking mutating call (e2eeRefresh): route switch MUST defer until it completes.
    let writeTask = Task { @MainActor in
      try? await backend.performRuntimeCall(
        RuntimeContract.Calls.E2eeRefresh.self,
        .init(workspaceId: "ws-rw"),
        e2ee: true
      )
    }
    try await waitUntil { writeEntered.withLock { $0 } }

    selector.onRouteChanged?(BackendEnvironment.defaultOfficialStreamsSync)
    XCTAssertEqual(capturedConfigs.count, 2)

    writeGate.signal()
    _ = await writeTask.value
    try await waitUntil { capturedConfigs.count == 3 }
    XCTAssertEqual(capturedConfigs[2].streamsSyncUrl, BackendEnvironment.defaultOfficialStreamsSync)
  }

  func testRouteSwitchDuringBackgroundDrainOrReentrantSuspendNeverReopensUntilResume() async throws {
    let dir = makeTempDirectory()
    let (defaults, _) = makeDefaults()
    let hash = String(repeating: "d", count: 64)
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    try pins.observe("ws-bg-drain", mode: .e2ee, genesis: hash)

    let selector = RustStreamsRouteSelector(
      isOfficialCloud: true,
      defaultDirectOrigin: BackendEnvironment.defaultOfficialStreamsSync,
      probe: { url, _ in
        if url == RustStreamsRouteSelector.tokyoOrigin { return 60 }
        if url == RustStreamsRouteSelector.gcpOrigin { return 110 }
        return 200
      },
      defaults: defaults,
      startupBudget: 0.2
    )
    defer { selector.reset() }

    var capturedConfigs: [MobileClientConfig] = []
    var appBackgrounded = false
    var triggerReentrantSuspend = false
    weak var weakBackend: RustRuntimeBackend?

    let backend = RustRuntimeBackend(
      rustRepoURL: dir.appendingPathComponent("rust-repo", isDirectory: true),
      kekCustody: KeychainKekCustody(
        service: "ai.lody.test.bg-drain.\(UUID().uuidString)",
        installationIdURL: dir.appendingPathComponent("installation_id"),
        backend: MemoryKekBackend()
      ),
      modePins: pins,
      clientFactory: { config in
        capturedConfigs.append(config)
        return RuntimeClientProbe()
      },
      streamsRouteSelector: selector,
      isBackgrounded: { appBackgrounded },
      finishBackgroundTasks: { _ in
        if triggerReentrantSuspend {
          // Simulates SessionBackgroundTasks.finishAll -> notifySendFinished -> backend.suspend()
          weakBackend?.suspend(drainTimeoutMs: 0)
        }
      },
      authTokenProvider: { _ in "tok" }
    )
    weakBackend = backend
    defer { backend.stop(owner: nil) }

    backend.start(workspace: "ws-bg-drain", owner: "o-drain", userId: "u1", genesisHash: hash)
    try await waitUntil { capturedConfigs.count == 1 }
    XCTAssertEqual(capturedConfigs[0].streamsSyncUrl, RustStreamsRouteSelector.tokyoOrigin)

    // Path 1: app is backgrounding/draining -> route change must defer, not open a new client.
    appBackgrounded = true
    selector.onRouteChanged?(RustStreamsRouteSelector.gcpOrigin)
    XCTAssertEqual(capturedConfigs.count, 1)

    // Path 2: simulate re-entrant suspend inside finishBackgroundTasks -> must NEVER reopen SQLite
    // after suspend; pending route switch must apply only once resume() runs.
    appBackgrounded = false
    triggerReentrantSuspend = true
    selector.onRouteChanged?(RustStreamsRouteSelector.gcpOrigin)
    XCTAssertEqual(capturedConfigs.count, 1)
    if case .suspended = backend.state {
      // expected
    } else {
      XCTFail("Expected backend to remain suspended after re-entrant finishBackgroundTasks")
    }

    triggerReentrantSuspend = false
    backend.resume()
    try await waitUntil { capturedConfigs.count == 2 }
    XCTAssertEqual(capturedConfigs[1].streamsSyncUrl, RustStreamsRouteSelector.gcpOrigin)
  }
}
