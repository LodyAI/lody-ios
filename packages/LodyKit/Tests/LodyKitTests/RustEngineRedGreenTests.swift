import Foundation
import LodyCore
import LodyRuntime
import os
import UIKit
import XCTest
@testable import LodyKit

@MainActor
final class RustEngineRedGreenTests: XCTestCase {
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

  // MARK: - Bug 1: Multi-Account rust-repo Storage Isolation

  func testMultiAccountRustRepoStorageIsIsolatedAndProtectedAndCleaned() async throws {
    let dir = makeTempDirectory()
    let rustRoot = dir.appendingPathComponent("rust-repo", isDirectory: true)
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    try pins.observe("ws-a", mode: .plaintext)
    try pins.observe("ws-b", mode: .plaintext)

    var capturedConfigs: [MobileClientConfig] = []
    let clientA = RuntimeClientProbe()
    let clientB = RuntimeClientProbe()
    var clients = [clientA, clientB]

    let custody = KeychainKekCustody(
      service: "ai.lody.test.multi-acct.\(UUID().uuidString)",
      installationIdURL: dir.appendingPathComponent("installation_id"),
      backend: MemoryKekBackend()
    )
    let backend = RustRuntimeBackend(
      rustRepoURL: rustRoot,
      kekCustody: custody,
      modePins: pins,
      clientFactory: { config in
        capturedConfigs.append(config)
        return clients.removeFirst()
      },
      authTokenProvider: { _ in "tok" }
    )
    defer { backend.stop(owner: nil) }

    let accountA = "acct-a@example.com"
    let accountB = "acct-b/weird:id"
    backend.start(workspace: "ws-a", owner: "o1", userId: accountA, genesisHash: nil)
    backend.start(workspace: "ws-b", owner: "o2", userId: accountB, genesisHash: nil)

    XCTAssertEqual(capturedConfigs.count, 2)
    let pathA = capturedConfigs[0].baseDataDir
    let pathB = capturedConfigs[1].baseDataDir
    XCTAssertNotEqual(pathA, pathB)
    XCTAssertTrue(pathA.hasPrefix(rustRoot.appendingPathComponent("accounts", isDirectory: true).path + "/"))
    XCTAssertTrue(pathB.hasPrefix(rustRoot.appendingPathComponent("accounts", isDirectory: true).path + "/"))
    XCTAssertFalse(pathB.contains("weird:id"))
    XCTAssertTrue(try StorageProtection.isExcludedFromBackup(at: URL(fileURLWithPath: pathA, isDirectory: true)))
    XCTAssertTrue(try StorageProtection.isExcludedFromBackup(at: URL(fileURLWithPath: pathB, isDirectory: true)))

    let dirA = URL(fileURLWithPath: pathA, isDirectory: true)
    let dirB = URL(fileURLWithPath: pathB, isDirectory: true)
    let nsA = dirA.appendingPathComponent("repo/namespaces", isDirectory: true)
    let nsB = dirB.appendingPathComponent("repo/namespaces", isDirectory: true)
    try FileManager.default.createDirectory(at: nsA, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: nsB, withIntermediateDirectories: true)
    let hexA = "ws-a".utf8.map { String(format: "%02x", $0) }.joined()
    let hexB = "ws-b".utf8.map { String(format: "%02x", $0) }.joined()
    let fileA = nsA.appendingPathComponent("ns_\(hexA).sqlite3")
    let fileB = nsB.appendingPathComponent("ns_\(hexB).sqlite3")
    let identityA = dirA.appendingPathComponent("e2ee.sqlite3")
    let identityB = dirB.appendingPathComponent("e2ee.sqlite3")
    try Data([1]).write(to: fileA)
    try Data([2]).write(to: fileB)
    try Data([3]).write(to: identityA)
    try Data([4]).write(to: identityB)

    let store = LocalStore(url: dir.appendingPathComponent("local.sqlite"))
    await RuntimeStorageCleanup.removeWorkspaceStorage(
      accountId: accountA,
      workspaceId: "ws-a",
      localStore: store,
      root: rustRoot,
      custody: custody
    )
    XCTAssertFalse(FileManager.default.fileExists(atPath: fileA.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: fileB.path))

    try RuntimeStorageCleanup.clearSessionCaches(root: rustRoot, custody: custody)
    XCTAssertFalse(FileManager.default.fileExists(atPath: dirA.appendingPathComponent("repo").path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: dirB.appendingPathComponent("repo").path))
    XCTAssertEqual(try Data(contentsOf: identityA), Data([3]))
    XCTAssertEqual(try Data(contentsOf: identityB), Data([4]))
  }

  // MARK: - Bug 2: Broadcast Lag Self-Heal

  func testBroadcastLagSubsequentReadyTriggersCatalogAndSessionRestore() async throws {
    let dir = makeTempDirectory()
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    try pins.observe("ws-lag", mode: .plaintext)
    let client = RuntimeClientProbe()
    let runtime = DataRuntime(
      localStore: LocalStore(url: dir.appendingPathComponent("lag.sqlite")),
      preferredBackend: .rust,
      rustClientFactory: { _ in client },
      modePins: pins
    )
    defer { runtime.stop() }

    runtime.start(workspace: "ws-lag", owner: "owner-lag", userId: "user-lag")
    runtime.openSession("sess-lag")

    let listener = try XCTUnwrap(client.eventListener)
    listener.onClientEvent(event: .init(
      seq: 2, timestampMs: 0, kind: .catalog(event: .workspaceAttached(workspaceId: "ws-lag", securityMode: .plaintext))
    ))
    listener.onClientEvent(event: .init(
      seq: 3, timestampMs: 0, kind: .status(status: .ready(activeWorkspace: "ws-lag"))
    ))
    try await waitUntil {
      client.runtimeCalls.filter { $0.method == RuntimeContract.Calls.RequestCatalog.method }.count == 1
    }

    let initialRestoreCount = client.runtimeCalls.filter { $0.method == RuntimeContract.Calls.RestoreSessions.method }.count

    // Simulate Rust emitting a subsequent Ready after broadcast RecvError::Lagged.
    listener.onClientEvent(event: .init(
      seq: 4, timestampMs: 100, kind: .status(status: .ready(activeWorkspace: "ws-lag"))
    ))

    try await waitUntil {
      client.runtimeCalls.filter { $0.method == RuntimeContract.Calls.RequestCatalog.method }.count == 2
        && client.runtimeCalls.filter { $0.method == RuntimeContract.Calls.RestoreSessions.method }.count > initialRestoreCount
    }
  }

  // MARK: - Bug 3: ReadOnly, Legacy TS Marker, E2EEGateStateView & Engine Switch

  func testE2EEGateStateViewRecognizesAllLocalDataIncompatibleMessages() {
    let reasons = [
      "localdataincompatible",
      "local_data_incompatible",
      "This device needs pairing or Recovery Vault restore after switching engines.",
    ]
    for reason in reasons {
      let state = E2EEWorkspaceState(
        workspaceId: "ws-inc",
        kind: .error,
        reason: reason,
        requiresRecovery: true
      )
      let config = E2EEGateStateView.configuration(for: state, handlers: nil)
      XCTAssertEqual(config.text, String(localized: "e2ee.gate.locked.title", bundle: .lody), "Failed for reason: \(reason)")
      XCTAssertEqual(config.secondaryText, String(localized: "e2ee.gate.incompatible", bundle: .lody), "Failed for reason: \(reason)")
      XCTAssertEqual(config.button.title, String(localized: "e2ee.gate.locked.pairButton", bundle: .lody), "Failed for reason: \(reason)")
    }
  }

  func testRustStartupPropagatesWorkspaceReadOnlyAndLegacyTsMarker() async throws {
    let dir = makeTempDirectory()
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    let wsRO = "ws-ro-\(UUID().uuidString)"
    let wsLegacy = "ws-legacy-\(UUID().uuidString)"
    let hash = String(repeating: "a", count: 64)
    try pins.observe(wsRO, mode: .plaintext)
    try pins.observe(wsLegacy, mode: .e2ee, genesis: hash)

    let userRO = "user-ro-\(UUID().uuidString)"
    WorkspaceMembers.learn([userRO: .init(id: userRO, name: "Viewer", image: nil, role: "viewer")], userId: userRO, workspaceId: wsRO)

    let clientRO = RuntimeClientProbe()
    let custody = KeychainKekCustody(
      service: "ai.lody.test.ro.\(UUID().uuidString)",
      installationIdURL: dir.appendingPathComponent("installation_id"),
      backend: MemoryKekBackend()
    )
    let backendRO = RustRuntimeBackend(
      rustRepoURL: dir.appendingPathComponent("rust-ro"),
      kekCustody: custody,
      modePins: pins,
      clientFactory: { _ in clientRO },
      authTokenProvider: { _ in "tok" }
    )
    backendRO.start(workspace: wsRO, owner: "o1", userId: userRO, genesisHash: nil)
    XCTAssertEqual(clientRO.readOnlyFlags, [true])
    backendRO.stop(owner: nil)

    let userLeg = "user-leg-\(UUID().uuidString)"
    let legacyKeychain = E2EEKeychain(
      service: "ai.lody.test.legacy.\(UUID().uuidString)",
      backend: EncryptedLocalStoreTests.MemoryKeychain()
    )
    try legacyKeychain.writeSlot(
      accountId: userLeg,
      workspaceId: wsLegacy,
      slot: "device.sealed.v2",
      dataBase64: Data("legacy-custody".utf8).base64EncodedString()
    )

    let clientLeg = RuntimeClientProbe()
    let backendLeg = RustRuntimeBackend(
      rustRepoURL: dir.appendingPathComponent("rust-leg"),
      kekCustody: custody,
      legacyKeychain: legacyKeychain,
      modePins: pins,
      clientFactory: { _ in clientLeg },
      authTokenProvider: { _ in "tok" }
    )
    backendLeg.start(workspace: wsLegacy, owner: "o2", userId: userLeg, genesisHash: hash)
    XCTAssertEqual(clientLeg.markedLegacyWorkspaces, [wsLegacy])
    backendLeg.stop(owner: nil)
  }

  func testLiveEngineSwitchResetsE2EESessionStoreAndReopensTodayPages() async throws {
    let developer = LodyPreferences.developerModeEnabled
    let rustPref = LodyPreferences.rustRuntimeExperimentEnabled
    defer {
      LodyPreferences.saveRustRuntimeExperiment(rustPref)
      LodyPreferences.saveDeveloperMode(developer)
      E2EESessionStore.shared.clearAll()
    }
    LodyPreferences.saveDeveloperMode(true)
    LodyPreferences.saveRustRuntimeExperiment(false)

    let dir = makeTempDirectory()
    let ws = "ws-switch-\(UUID().uuidString)"
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    try pins.observe(ws, mode: .plaintext)

    let client = RuntimeClientProbe()
    let runtime = DataRuntime(
      localStore: LocalStore(url: dir.appendingPathComponent("switch.sqlite")),
      rustClientFactory: { _ in client },
      backendKindResolver: { LodyPreferences.rustRuntimeEnabled ? .rust : .webview },
      isBackgroundedProvider: { false },
      modePins: pins
    )
    runtime.backgroundProbe = true
    runtime.start(workspace: ws, owner: "owner-switch", userId: "u-switch")
    defer { runtime.stop() }
    XCTAssertEqual(runtime.backendKind, .webview)
    XCTAssertEqual(runtime.billing.warmCount, 1)

    var openPageCount = 0
    let today = "2026-12-17"
    let service = TodayService(
      listDates: { _, _ in [today] },
      openPage: { wsId, userId, date, _ in
        openPageCount += 1
        return TodayPageModel(
          workspaceId: wsId,
          userId: userId,
          date: date,
          visible: [],
          isEmpty: true,
          canUndo: false,
          canRedo: false,
          syncState: .live,
          revision: openPageCount
        )
      },
      closePage: { _, _, _ in },
      closeAll: {},
      getSubtree: { _, _, _, _ in fatalError("unused") },
      runCommand: { _, _, _, _ in fatalError("unused") },
      extract: { _, _, _, _, _ in fatalError("unused") },
      appendSession: { _, _, _, _, _ in fatalError("unused") },
      readLocalSnapshot: { _, _, _, _ in nil },
      writeLocalSnapshot: { _, _, _, _, _, _ in },
      listLocalDates: { _, _, _ in [] },
      workspaceMode: { _ in .plaintext }
    )
    let source = SessionSource(changes: [], read: { SessionListState(userId: "u-switch", workspaceId: ws) }, write: { _, _, _ in })
    let todayStore = TodayStore(
      workspaceId: ws,
      accountUserId: "u-switch",
      ownerUserId: "u-switch",
      anchorDate: today,
      source: source,
      service: service
    )
    defer { todayStore.dispose() }
    todayStore.start()
    try await waitUntil { openPageCount == 1 }

    let otherE2eeWs = "ws-other-e2ee-\(UUID().uuidString)"
    E2EESessionStore.shared.apply(.init(workspaceId: otherE2eeWs, state: .unlocked))
    XCTAssertTrue(E2EESessionStore.shared.isUnlocked(otherE2eeWs))

    LodyPreferences.saveRustRuntimeExperiment(true)
    runtime.applyBackendPreference()

    XCTAssertEqual(runtime.backendKind, .rust)
    XCTAssertEqual(runtime.billing.warmCount, 2)
    XCTAssertNil(E2EESessionStore.shared.state(for: otherE2eeWs))

    let listener = try XCTUnwrap(client.eventListener)
    listener.onClientEvent(event: .init(
      seq: 2, timestampMs: 0, kind: .catalog(event: .workspaceAttached(workspaceId: ws, securityMode: .plaintext))
    ))
    listener.onClientEvent(event: .init(
      seq: 3, timestampMs: 0, kind: .status(status: .ready(activeWorkspace: ws))
    ))

    try await waitUntil { openPageCount == 2 }
  }

  // MARK: - Bug 4b: Key Export Race & Stuck State

  func testKeyExportClearsAfterCompletionAndDoesNotCancelIdenticalInFlight() async throws {
    let dir = makeTempDirectory()
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    let hash = String(repeating: "f", count: 64)
    try pins.observe("ws-exp", mode: .e2ee, genesis: hash)

    let client = RuntimeClientProbe()
    client.providesKeys = true
    var handledUnlocks = 0

    var exportedEpochs: [UInt32] = []
    let backend = RustRuntimeBackend(
      rustRepoURL: dir.appendingPathComponent("rust-repo"),
      modePins: pins,
      clientFactory: { _ in client },
      replaceKeys: { _, _, keys in exportedEpochs += keys.map(\.epoch) },
      onRuntimeEvent: { event in
        if case .e2eeStateChanged(let state) = event, state.state == .unlocked, state.epoch == 3 {
          handledUnlocks += 1
        }
      }
    )
    defer { backend.stop(owner: nil) }

    backend.start(workspace: "ws-exp", owner: "one", userId: "u", genesisHash: nil)
    try await waitUntil { exportedEpochs == [1] }

    let listener = try XCTUnwrap(client.eventListener)
    listener.onClientEvent(event: .init(
      seq: 2, timestampMs: 0, kind: .catalog(event: .workspaceAttached(workspaceId: "ws-exp", securityMode: .encrypted(genesisHash: hash)))
    ))
    listener.onClientEvent(event: .init(
      seq: 3, timestampMs: 0, kind: .status(status: .ready(activeWorkspace: "ws-exp"))
    ))
    try await waitUntil { backend.phase == "live" }

    // After completion, keyExport must not stay stuck non-nil (an explicit re-export/resume without suspend must run again).
    backend.resume()
    try await waitUntil { exportedEpochs == [1, 2] }

    // Inject the duplicate from inside the third export, while it is still in flight.
    let attempts = OSAllocatedUnfairLock(initialState: UInt32(exportedEpochs.count))
    client.exportNotificationKeysHandler = { @Sendable in
      let attempt = attempts.withLock { count in
        count += 1
        return count
      }
      if attempt == 3 {
        listener.onClientEvent(event: .init(
          seq: 5, timestampMs: 0, kind: .e2ee(state: .init(workspaceId: "ws-exp", state: .unlocked, genesisHash: hash, epoch: 3))
        ))
        // HostEventListener enqueues on main. Drain that event before the FFI worker returns.
        DispatchQueue.main.sync { XCTAssertEqual(handledUnlocks, 2) }
      }
      return [(attempt, Data(repeating: 42, count: 32))]
    }
    listener.onClientEvent(event: .init(
      seq: 4, timestampMs: 0, kind: .e2ee(state: .init(workspaceId: "ws-exp", state: .unlocked, genesisHash: hash, epoch: 3))
    ))
    try await waitUntil { exportedEpochs == [1, 2, 3] }
    XCTAssertEqual(attempts.withLock { $0 }, 3)
  }

  // MARK: - Bug 5: Background Cold-Start 0xdead10cc

  func testLifecycleCoordinatorBackgroundBindMustSuspendToAvoidDead10cc() {
    var suspendTimeouts: [UInt64] = []
    let coordinator = RuntimeLifecycleCoordinator(
      hasInFlightSends: { false },
      onBeforeSuspend: {},
      performSuspend: { timeout in suspendTimeouts.append(timeout) },
      performResume: {},
      performTrimMemory: {}
    )
    coordinator.bindScope(owner: "o1", generation: 1, isBackground: true)
    XCTAssertEqual(coordinator.currentState, .suspended)
    XCTAssertEqual(suspendTimeouts.count, 1)
  }

  func testDataRuntimeRustColdStartInBackgroundImmediatelySuspendsClient() throws {
    let dir = makeTempDirectory()
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    try pins.observe("ws-bg", mode: .plaintext)

    let client = RuntimeClientProbe()
    let runtime = DataRuntime(
      localStore: LocalStore(url: dir.appendingPathComponent("bg.sqlite")),
      preferredBackend: .rust,
      rustClientFactory: { _ in client },
      isBackgroundedProvider: { true },
      modePins: pins
    )
    runtime.start(workspace: "ws-bg", owner: "owner-bg", userId: "user-bg")
    defer { runtime.stop() }

    XCTAssertEqual(runtime.lifecycleCoordinator.currentState, .suspended)
    XCTAssertEqual(client.suspendDrainTimeouts.count, 1)
  }

  // MARK: - Bug 6: Workspace Cleanup Removes Rust KEK

  func testWorkspaceCleanupDeletesRustWorkspaceDekKek() async throws {
    let dir = makeTempDirectory()
    let backend = MemoryKekBackend()
    let custody = KeychainKekCustody(
      service: "ai.lody.test.del-kek",
      installationIdURL: dir.appendingPathComponent("installation_id"),
      backend: backend
    )
    let ws = UUID().uuidString
    try custody.ensureKek(accountId: "alice", namespace: ws, keyId: "e2ee-dek-v1")
    try custody.ensureKek(accountId: "alice", namespace: "other-ws", keyId: "e2ee-dek-v1")
    let store = LocalStore(url: dir.appendingPathComponent("store.sqlite"))

    await RuntimeStorageCleanup.removeWorkspaceStorage(
      accountId: "alice",
      workspaceId: ws,
      localStore: store,
      root: dir,
      custody: custody
    )

    XCTAssertEqual(try custody.status(accountId: "alice", namespace: ws, keyId: "e2ee-dek-v1"), .missing)
    guard case .present = try custody.status(accountId: "alice", namespace: "other-ws", keyId: "e2ee-dek-v1") else {
      return XCTFail("Unrelated workspace KEK must be preserved")
    }
  }

  // MARK: - Bug 7: E2EEMachineOfferController Approved Outcome

  func testMachineOfferPollOutcomeMapsApprovedToRegistered() throws {
    XCTAssertEqual(MachineOfferPollOutcome(status: "approved"), .registered)
    let reply = RuntimeContract.Calls.E2eeMachineOffer.Result(
      status: "approved",
      offerId: "offer-123",
      autoApproved: false
    )
    let request = try EncryptedMachinePairing.pollRequest(id: "offer-123", reply: reply)
    XCTAssertEqual(request?.id, "offer-123")
    XCTAssertEqual(request?.status, .registered)
  }

  // MARK: - Bug 8b: Diagnostics Export Header Includes BackendKind

  func testDiagnosticsExportHeaderIncludesBackendKind() throws {
    let dir = makeTempDirectory()
    let store = DiagnosticsStore(directory: dir, process: .app)
    store.setBackendKind("rust")
    store.record("runtime", "rust_ready")
    store.flush()
    let url = try store.export(since: 3600)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let content = try String(contentsOf: url, encoding: .utf8)
    XCTAssertTrue(content.contains("\nBackend: rust\n"), "Diagnostics header missing Backend line:\n\(content)")
  }

  // MARK: - Bug 8c: User-Content Previews Do Not Trigger DataRuntime WebView Guard

  func testUserContentPreviewsDoNotIncrementDataRuntimeWebViewCount() {
    let before = DataRuntimeDiagnostics.webViewInstantiationCount

    let handle = ContentStore.shared.put(StoredContent(
      data: Data("<html><body><h1>Preview</h1></body></html>".utf8),
      kind: "html",
      path: "index.html",
      session: "sess-preview",
      mimeType: "text/html"
    ))
    let htmlView = LodyHTMLPreviewView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
    htmlView.setHandle(handle, documentPath: "/tmp/index.html")
    XCTAssertEqual(DataRuntimeDiagnostics.webViewInstantiationCount, before)

    let browser = BrowserPreviewController(url: URL(string: "https://example.com")!)
    _ = browser.view
    browser.teardown()
    XCTAssertEqual(DataRuntimeDiagnostics.webViewInstantiationCount, before)
  }

  // MARK: - Wave G4: Attachment Token Force Refresh

  func testRefreshE2EEAttachmentTokenForwardsForceRefreshFlag() async throws {
    let dir = makeTempDirectory()
    let wsId = UUID().uuidString
    let hash = String(repeating: "a", count: 64)
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    try pins.observe(wsId, mode: .e2ee, genesis: hash)

    let client = RuntimeClientProbe()
    let runtime = DataRuntime(
      localStore: LocalStore(url: dir.appendingPathComponent("local.sqlite")),
      preferredBackend: .rust,
      rustClientFactory: { _ in client },
      modePins: pins
    )
    defer {
      runtime.stop()
      E2EESessionStore.shared.clearWorkspace(wsId)
    }

    runtime.start(workspace: wsId, owner: "owner-attach", userId: "user-attach")
    let listener = try XCTUnwrap(client.eventListener)
    listener.onClientEvent(event: .init(
      seq: 2,
      timestampMs: 0,
      kind: .e2ee(state: .init(workspaceId: wsId, state: .unlocked, genesisHash: hash, epoch: 1))
    ))
    try await waitUntil { E2EESessionStore.shared.isUnlocked(wsId) }

    let initial = await runtime.refreshE2EEAttachmentToken(for: wsId, forceRefresh: false)
    XCTAssertEqual(initial, "grant-" + wsId)
    let forced = await runtime.refreshE2EEAttachmentToken(for: wsId, forceRefresh: true)
    XCTAssertEqual(forced, "grant-" + wsId)

    let calls = client.refreshAttachmentTokenCalls
    XCTAssertEqual(calls.count, 2)
    XCTAssertEqual(calls[0].workspaceId, wsId)
    XCTAssertEqual(calls[0].forceRefresh, false)
    XCTAssertEqual(calls[1].workspaceId, wsId)
    XCTAssertEqual(calls[1].forceRefresh, true)
  }

  func testRunClientBlockingProvidesLargeStackOffCooperativePool() async throws {
    let dir = makeTempDirectory()
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    let backend = RustRuntimeBackend(
      rustRepoURL: dir.appendingPathComponent("rust-repo"),
      modePins: pins,
      clientFactory: { _ in RuntimeClientProbe() }
    )
    let stackBytes = try await backend.runClientBlocking {
      Int(pthread_get_stacksize_np(pthread_self()))
    }
    XCTAssertGreaterThanOrEqual(stackBytes, 4 * 1024 * 1024)
  }

  func testOfficialCloudStreamsSyncUrlAvoidsWorkerOriginAndPreservesSelfhost() {
    XCTAssertEqual(
      BackendEnvironment.resolvedStreamsSync(worker: "https://api.lody.ai", site: "https://backend.lody.ai"),
      BackendEnvironment.defaultOfficialStreamsSync
    )
    XCTAssertEqual(
      BackendEnvironment.resolvedStreamsSync(worker: "https://api.lody.ai/", site: "https://backend.lody.ai/"),
      BackendEnvironment.defaultOfficialStreamsSync
    )
    XCTAssertEqual(
      BackendEnvironment.resolvedStreamsSync(worker: "", site: "https://backend.lody.ai"),
      BackendEnvironment.defaultOfficialStreamsSync
    )
    XCTAssertEqual(
      BackendEnvironment.resolvedStreamsSync(worker: "https://127.0.0.1:3233", site: "https://127.0.0.1:3231"),
      "https://127.0.0.1:3233"
    )
    XCTAssertEqual(
      BackendEnvironment.resolvedStreamsSync(
        worker: "https://127.0.0.1:3233", site: "https://127.0.0.1:3231", gateway: "https://127.0.0.1:18083"
      ),
      "https://127.0.0.1:18083"
    )
    XCTAssertEqual(
      BackendEnvironment.resolvedStreamsSync(worker: "https://selfhost.example", site: "https://selfhost.example"),
      "https://selfhost.example"
    )
    // Self-hosted build that only overrides Convex URLs leaves CF_WORKER_URL at production default:
    // resolve to empty so MobileClientConfig passes nil and Rust uses the server's grant sync_url.
    let selfhostDefaultWorker = BackendEnvironment.resolvedStreamsSync(
      worker: "https://api.lody.ai",
      site: "https://selfhost.example"
    )
    XCTAssertEqual(selfhostDefaultWorker, "")
    XCTAssertNil(
      MobileClientConfig(
        serverId: "",
        baseDataDir: "/tmp/lody-rust-test",
        streamsSyncUrl: selfhostDefaultWorker
      ).streamsSyncUrl
    )
    XCTAssertEqual(
      BackendEnvironment.resolvedStreamsSync(worker: "", site: "https://selfhost.example"),
      ""
    )

    let defaultConfig = MobileClientConfig(serverId: "", baseDataDir: "/tmp/lody-rust-test")
    XCTAssertEqual(defaultConfig.streamsSyncUrl, BackendEnvironment.streamsSync)
    XCTAssertNotEqual(defaultConfig.streamsSyncUrl, "https://api.lody.ai")

    let overrideConfig = MobileClientConfig(
      serverId: "",
      baseDataDir: "/tmp/lody-rust-test",
      streamsSyncUrl: "https://streams.custom.example"
    )
    XCTAssertEqual(overrideConfig.streamsSyncUrl, "https://streams.custom.example")
  }
}
