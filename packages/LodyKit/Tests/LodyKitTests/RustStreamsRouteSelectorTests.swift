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
    // 3-route cold race: fastest wins even without 20%/50ms margin.
    let closeScores = RustStreamsRouteScores(direct: 120, tokyo: 110, gcp: 105)
    XCTAssertEqual(
      RustStreamsRouteSelector.choose(current: nil, scores: closeScores, threeRouteMode: true),
      .gcp
    )

    // Tokyo-only cold race requires candidate + 50 < current * 0.8.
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

    // Warm re-race keeps current unless another route is clearly faster.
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

    // All routes unreachable falls back to direct.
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
        return .infinity // direct blocked/unreachable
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
          try? await Task.sleep(for: .milliseconds(15))
          return 95
        }
        // direct and tokyo hang beyond startup budget
        try? await Task.sleep(for: .milliseconds(400))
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
      startupBudget: 0.08
    )

    let started = ContinuousClock.now
    let resolved = await selector.resolveForStartup(workspaceId: "ws-budget", userId: "u-1", encrypted: false)
    let elapsed = started.duration(to: .now)
    XCTAssertEqual(resolved, RustStreamsRouteSelector.gcpOrigin)
    XCTAssertLessThan(elapsed, .milliseconds(300))
  }

  func testRememberedRouteStartsImmediatelyAfterOwnProbePasses() async throws {
    let (defaults, _) = makeDefaults()
    let wallNow: TimeInterval = 1_700_000_000

    // First cold run remembers .tokyo.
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
    let firstURL = await first.resolveForStartup(workspaceId: "ws-mem", userId: "u-1", encrypted: false)
    XCTAssertEqual(firstURL, RustStreamsRouteSelector.tokyoOrigin)
    // Wait for background race to persist memory.
    try await Task.sleep(for: .milliseconds(50))

    // Second startup: direct & gcp hang, tokyo responds quickly -> returns immediately without waiting for budget.
    let second = RustStreamsRouteSelector(
      isOfficialCloud: true,
      defaultDirectOrigin: BackendEnvironment.defaultOfficialStreamsSync,
      probe: { url, _ in
        if url == RustStreamsRouteSelector.tokyoOrigin {
          try? await Task.sleep(for: .milliseconds(10))
          return 75
        }
        try? await Task.sleep(for: .milliseconds(500))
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
      startupBudget: 0.4
    )
    let started = ContinuousClock.now
    let secondURL = await second.resolveForStartup(workspaceId: "ws-mem", userId: "u-1", encrypted: false)
    let elapsed = started.duration(to: .now)
    XCTAssertEqual(secondURL, RustStreamsRouteSelector.tokyoOrigin)
    XCTAssertLessThan(elapsed, .milliseconds(250))
    second.reset()
  }

  // MARK: - RustRuntimeBackend Integration (Startup, Fallback, In-Flight Deferral)

  func testRustRuntimeBackendStartsOnFastestRouteAndFallsBackOnSyncError() async throws {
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
    var clients: [RuntimeClientProbe] = []
    var sendsInFlight = false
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
        let probe = RuntimeClientProbe()
        clients.append(probe)
        return probe
      },
      streamsRouteSelector: selector,
      hasInFlightSends: { sendsInFlight },
      authTokenProvider: { _ in "tok" }
    )
    defer { backend.stop(owner: nil) }

    backend.start(workspace: "ws-route", owner: "o1", userId: "u1", genesisHash: nil)
    try await waitUntil { capturedConfigs.count == 1 }
    XCTAssertEqual(capturedConfigs[0].streamsSyncUrl, RustStreamsRouteSelector.tokyoOrigin)

    // Allow background race to finish recording fresh scores [direct: ∞, tokyo: 80, gcp: 110].
    try await Task.sleep(for: .milliseconds(50))

    // Simulate a send in flight when tokyo fails: route switch must defer until idle.
    sendsInFlight = true
    backend.handleSyncError(.networkOrAuth)
    XCTAssertEqual(capturedConfigs.count, 1)

    // Once the send finishes, backend switches cleanly to gcp.
    sendsInFlight = false
    backend.applyPendingRouteSwitchIfIdle()
    try await waitUntil { capturedConfigs.count == 2 }
    XCTAssertEqual(capturedConfigs[1].streamsSyncUrl, RustStreamsRouteSelector.gcpOrigin)
  }
}
