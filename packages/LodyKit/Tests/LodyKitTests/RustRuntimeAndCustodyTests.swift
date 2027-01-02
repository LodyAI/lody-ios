import Foundation
import LodyCore
import LodyRuntime
#if canImport(LodyMobileUniffi)
import enum LodyMobileUniffi.MobileE2eeState
import func LodyMobileUniffi.openEncryptedAttachment
import func LodyMobileUniffi.sealEncryptedAttachment
#endif
import UIKit
import XCTest
@testable import LodyKit

@MainActor
final class RustRuntimeAndCustodyTests: XCTestCase {
  private final class MockBackgroundTaskManager: BackgroundTaskManaging, @unchecked Sendable {
    private let lock = NSLock()
    private var nextId = 100
    var beganNames: [String?] = []
    var endedIds: [UIBackgroundTaskIdentifier] = []
    private var handlers: [UIBackgroundTaskIdentifier: @Sendable () -> Void] = [:]

    func beginBackgroundTask(
      withName name: String?,
      expirationHandler handler: (@Sendable () -> Void)?
    ) -> UIBackgroundTaskIdentifier {
      lock.withLock {
        nextId += 1
        let id = UIBackgroundTaskIdentifier(rawValue: nextId)
        beganNames.append(name)
        if let handler {
          handlers[id] = handler
        }
        return id
      }
    }

    func endBackgroundTask(_ identifier: UIBackgroundTaskIdentifier) {
      lock.withLock {
        endedIds.append(identifier)
        handlers.removeValue(forKey: identifier)
      }
    }

    func triggerExpiration(for id: UIBackgroundTaskIdentifier) {
      let handler = lock.withLock { handlers[id] }
      handler?()
    }

    var latestId: UIBackgroundTaskIdentifier? {
      lock.withLock { handlers.keys.max(by: { $0.rawValue < $1.rawValue }) }
    }
  }

  private func makeTempDirectory() -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    addTeardownBlock {
      if FileManager.default.fileExists(atPath: dir.path) { try FileManager.default.removeItem(at: dir) }
    }
    return dir
  }

  // MARK: - Encrypted cache and identity

  func testRustCacheWorksWithoutLegacyKeyAndSurvivesEngineSwitches() throws {
    let dir = makeTempDirectory()
    let backend = MemoryKekBackend()
    let custody = KeychainKekCustody(installationIdURL: dir.appendingPathComponent("installation_id"), backend: backend)
    let legacy = E2EEKeychain(backend: EncryptedLocalStoreTests.MemoryKeychain())
    let workspace = UUID().uuidString
    try WorkspaceModePins.shared.observe(workspace, mode: .e2ee)
    let vault = WorkspaceCacheVault(keychain: legacy)
    let store = LocalStore(url: dir.appendingPathComponent("local.sqlite"), vault: vault)
    let row = "catalog:alice:\(workspace)"
    let key: WorkspaceCacheVault.CacheKey = { try custody.cacheKey(accountId: $0, workspaceId: $1, create: $2) }
    vault.configureRust(writes: true, key: key)
    vault.setUnlocked([workspace])
    try store.write(row, "private")
    XCTAssertNil(try legacy.existingKek(accountId: "alice"))
    XCTAssertEqual(try store.read(row), "private")
    vault.setUnlocked([])
    XCTAssertNil(try store.read(row))
    vault.setUnlocked([workspace])
    let sealed = try vault.seal(Data("row".utf8), name: "a", userId: "alice", workspaceId: workspace)
    XCTAssertNil(vault.open(sealed, name: "b", userId: "alice", workspaceId: workspace))
    XCTAssertNil(vault.open(sealed, name: "a", userId: "bob", workspaceId: workspace))
    XCTAssertEqual(backend.items.count, 1)
    custody.clearMemoryCache()
    backend.lockedBeforeFirstUnlock = true
    XCTAssertThrowsError(try store.write(row, "overwrite"))
    backend.lockedBeforeFirstUnlock = false
    vault.configureRust(writes: false, key: key)
    XCTAssertEqual(try store.read(row), "private")
    _ = try legacy.getOrCreateKek(accountId: "alice")
    try store.write(row, "legacy")
    vault.configureRust(writes: true, key: key)
    XCTAssertEqual(try store.read(row), "legacy")
  }

  func testWorkspaceCleanupErasesSealedRowsCacheKeyAndNamespace() async throws {
    let dir = makeTempDirectory()
    let custody = KeychainKekCustody(installationIdURL: dir.appendingPathComponent("installation_id"),
                                     backend: MemoryKekBackend())
    let workspace = UUID().uuidString
    try WorkspaceModePins.shared.observe(workspace, mode: .e2ee)
    let vault = WorkspaceCacheVault(keychain: E2EEKeychain(backend: EncryptedLocalStoreTests.MemoryKeychain()))
    vault.configureRust(writes: true) { try custody.cacheKey(accountId: $0, workspaceId: $1, create: $2) }
    vault.setUnlocked([workspace])
    let store = LocalStore(url: dir.appendingPathComponent("cache.sqlite"), vault: vault)
    let row = "catalog:alice:\(workspace)"
    try store.write(row, "private")
    XCTAssertEqual(try store.read(row), "private")
    let path = dir.appendingPathComponent("repo/namespaces")
    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
    let file = path.appendingPathComponent("ns_" + workspace.utf8.map { String(format: "%02x", $0) }.joined() + ".sqlite3")
    try Data([1]).write(to: file)
    try custody.ensureKek(accountId: "alice", namespace: KeychainKekCustody.cacheNamespace, keyId: "other")
    await RuntimeStorageCleanup.removeWorkspaceStorage(accountId: "alice", workspaceId: workspace,
                                                      localStore: store, root: dir, custody: custody)
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    XCTAssertNil(try store.read(row))
    XCTAssertEqual(try custody.status(accountId: "alice", namespace: KeychainKekCustody.cacheNamespace, keyId: workspace), .missing)
    XCTAssertNoThrow(try custody.cacheKey(accountId: "alice", workspaceId: "other", create: false))
  }

  func testWorkspaceRemovalAndSignOutRetainIdentity() throws {
    let dir = makeTempDirectory()
    let backend = MemoryKekBackend()
    let custody = KeychainKekCustody(installationIdURL: dir.appendingPathComponent("installation_id"), backend: backend)
    let legacy = E2EEKeychain(backend: EncryptedLocalStoreTests.MemoryKeychain())
    let original = try legacy.getOrCreateKek(accountId: "alice")
    try legacy.writeSlot(accountId: "alice", workspaceId: "other", slot: "device", dataBase64: original)
    try custody.ensureKek(accountId: "alice", namespace: "other", keyId: "device")
    let namespaces = dir.appendingPathComponent("repo/namespaces")
    let identity = dir.appendingPathComponent("e2ee.sqlite3")
    try FileManager.default.createDirectory(at: namespaces, withIntermediateDirectories: true)
    try Data([42]).write(to: identity)
    let files = ["ns_7773.sqlite3", "ns_7773.sqlite3-wal", "ns_7773.sqlite3-shm", "ns_7773.search_1.sqlite3",
                 "ns_777331.sqlite3"]
    for name in files { try Data([42]).write(to: namespaces.appendingPathComponent(name)) }
    try RuntimeStorageCleanup.removeRustWorkspace("ws", root: dir)
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: namespaces.path), ["ns_777331.sqlite3"])
    try RuntimeStorageCleanup.clearSessionCaches(root: dir, legacy: legacy, custody: custody)
    XCTAssertFalse(FileManager.default.fileExists(atPath: namespaces.path))
    XCTAssertEqual(try Data(contentsOf: identity), Data([42]))
    XCTAssertEqual(try legacy.existingKek(accountId: "alice")?.base64EncodedString(), original)
    XCTAssertEqual(try legacy.readSlot(accountId: "alice", workspaceId: "other", slot: "device"), original)
    XCTAssertEqual(backend.deleteCallCount, 0)
    guard case .present = try custody.status(accountId: "alice", namespace: "other", keyId: "device") else {
      return XCTFail("Lost device identity")
    }
  }

  // MARK: - Passkeys

  func testPasskeyPRFGateRequiresIOS184AndRejectsEarlierVersions() async {
    XCTAssertFalse(E2EEPasskey.supportsPRF(osVersion: .init(majorVersion: 17, minorVersion: 5, patchVersion: 0)))
    XCTAssertFalse(E2EEPasskey.supportsPRF(osVersion: .init(majorVersion: 18, minorVersion: 0, patchVersion: 0)))
    XCTAssertFalse(E2EEPasskey.supportsPRF(osVersion: .init(majorVersion: 18, minorVersion: 3, patchVersion: 2)))
    XCTAssertTrue(E2EEPasskey.supportsPRF(osVersion: .init(majorVersion: 18, minorVersion: 4, patchVersion: 0)))
    XCTAssertTrue(E2EEPasskey.supportsPRF(osVersion: .init(majorVersion: 18, minorVersion: 5, patchVersion: 0)))
    XCTAssertTrue(E2EEPasskey.supportsPRF(osVersion: .init(majorVersion: 26, minorVersion: 0, patchVersion: 0)))

    let passkeyPre184 = E2EEPasskey(prfSupportedOverride: { false })
    let availableResult = await passkeyPre184.execute(.available(.init()))
    XCTAssertEqual(availableResult.ok, true)
    XCTAssertEqual(availableResult.available, false)

    let prfBase64 = Data("lody-e2ee/vault-v1/prf-input\0".utf8).base64EncodedString()
    let registerResult = await passkeyPre184.execute(.register(.init(
      rpId: E2EEPasskey.allowedRpId,
      userHandleBase64: Data("uid".utf8).base64EncodedString(),
      userName: "user@lody.ai",
      prfInputBase64: prfBase64,
      excludeCredentialIds: []
    )))
    XCTAssertEqual(registerResult.ok, false)
    XCTAssertEqual(registerResult.errorCode, "e2ee_recovery_prf-unavailable")

    let authResult = await passkeyPre184.execute(.authenticate(.init(
      rpId: E2EEPasskey.allowedRpId,
      prfInputBase64: prfBase64,
      allowCredentialIds: []
    )))
    XCTAssertEqual(authResult.ok, false)
    XCTAssertEqual(authResult.errorCode, "e2ee_recovery_prf-unavailable")
  }

  // MARK: - Activation and event delivery

  private func waitForBridge(_ condition: @MainActor () -> Bool,
                             file: StaticString = #filePath, line: UInt = #line) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    while !condition() && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(5))
    }
    XCTAssertTrue(condition(), file: file, line: line)
  }

  private func makeRuntimeStore(in dir: URL, file: String) -> LocalStore {
    let store = LocalStore(url: dir.appendingPathComponent(file))
    // The cleanup Task still owns SQLite after the client stops. XCTest runs this
    // block before makeTempDirectory removes the database and its WAL files.
    addTeardownBlock { @MainActor [weak store] in
      try await self.waitForBridge { store == nil }
    }
    return store
  }

  private func startCatalogRuntime(
    in dir: URL, client: RuntimeClientProbe, localStore: LocalStore? = nil, outbox: OutboxStore? = nil,
    clock: @escaping () -> Date = Date.init
  ) throws -> DataRuntime {
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    try pins.observe("ws", mode: .plaintext)
    let runtime = DataRuntime(
      localStore: localStore ?? makeRuntimeStore(in: dir, file: "catalog.sqlite"),
      cacheOutbox: { outbox ?? OutboxSession.shared.cacheTarget(runtime: $0, user: $1, workspace: $2) },
      preferredBackend: .rust, widgetClock: clock, rustClientFactory: { _ in client }, modePins: pins
    )
    runtime.start(workspace: "ws", owner: "owner", userId: "user")
    let listener = try XCTUnwrap(client.eventListener)
    listener.onClientEvent(event: .init(seq: 2, timestampMs: 0, kind: .catalog(event:
      .workspaceAttached(workspaceId: "ws", securityMode: .plaintext))))
    listener.onClientEvent(event: .init(seq: 3, timestampMs: 0, kind: .status(status: .ready(activeWorkspace: "ws"))))
    return runtime
  }

  private func sendRuntimeEvent(_ listener: any MobileEventListener, seq: UInt64,
                                method: String, payload: some Encodable, workspace: String = "ws") throws {
    let json = String(decoding: try JSONEncoder().encode(payload), as: UTF8.self)
    let event = """
    {"v":\(RuntimeContract.version),"gen":1,"kind":"event","workspaceId":"\(workspace)","method":"\(method)","payload":\(json)}
    """
    listener.onClientEvent(event: .init(seq: seq, timestampMs: 0, kind: .runtime(eventJson: event)))
  }

  func testRustRuntimeEventsCommitCatalogOnlyOnSyncedAndRecoverGaps() async throws {
    let dir = makeTempDirectory()
    let client = RuntimeClientProbe()
    let runtime = try startCatalogRuntime(in: dir, client: client)
    defer { runtime.stop() }
    let listener = try XCTUnwrap(client.eventListener)
    var catalogs: [SessionCatalog] = []
    var machines: [RuntimeContract.MachinePresence] = []
    runtime.onCatalogUpdate = { owner, state, update in
      guard let update else { return }
      XCTAssertEqual(owner, "owner")
      XCTAssertEqual(state, "live")
      catalogs.append(update.catalog)
    }
    runtime.onMachinePresence = { owner, presence in
      XCTAssertEqual(owner, "owner")
      if let presence { machines.append(presence) }
    }
    try await waitForBridge { client.runtimeCalls.count == 1 }
    let rows: [(RuntimeContract.CatalogDeltaEventTable, String)] = [
      (.projects, #"{"id":"p","name":"Project"}"#),
      (.sessions, #"{"id":"s","title":"Session","projectId":"p","machineId":"m"}"#),
      (.metadata, #"{"machineIds":["m"]}"#),
    ]
    for (index, row) in rows.enumerated() {
      let frame = RuntimeContract.CatalogDeltaEvent(
        revision: 1, baseRevision: 0, index: index, total: rows.count,
        table: row.0, runs: [.insert(.init(rows: [row.1]))])
      try sendRuntimeEvent(listener, seq: UInt64(4 + index), method: "catalogDelta", payload: frame)
    }
    let presence = RuntimeContract.MachinePresence(state: .live, onlineMachineIds: ["m"])
    try sendRuntimeEvent(listener, seq: 7, method: "machinePresence", payload: presence)
    try await waitForBridge { machines == [presence] }
    XCTAssertTrue(catalogs.isEmpty)
    XCTAssertNil(runtime.widgetCatalog)
    try sendRuntimeEvent(listener, seq: 8, method: "synced", payload: RuntimeContract.SyncedEvent(revision: 1, streams: 1))
    try await waitForBridge { catalogs.count == 1 }
    XCTAssertEqual(catalogs, [SessionCatalog(
      projects: [.init(id: "p", name: "Project")],
      sessions: [.init(id: "s", title: "Session", projectId: "p", machineId: "m")], machineIds: ["m"])])
    XCTAssertEqual(runtime.phase, "live")
    XCTAssertNotNil(runtime.widgetCatalog)

    // A Rust heartbeat cannot stand in for the new remote reset baseline.
    runtime.enterBackground()
    runtime.resumeFromBackground()
    XCTAssertNil(runtime.widgetCatalog)
    let replayed = expectation(description: "local rows available for verification")
    runtime.onWidgetInputsChanged = { replayed.fulfill() }
    try sendRuntimeEvent(listener, seq: 9, method: "synced", payload: RuntimeContract.SyncedEvent(revision: 1, streams: 1))
    await fulfillment(of: [replayed], timeout: 5)
    runtime.onWidgetInputsChanged = nil
    XCTAssertNil(runtime.widgetCatalog?.rustBaselineAt)
    XCTAssertEqual(catalogs.count, 1)

    try sendRuntimeEvent(listener, seq: 10, method: "syncError",
                         payload: RuntimeContract.SyncErrorEvent(reason: .networkOrAuth, stream: "metadata"))
    try await waitForBridge { runtime.phase == "offline" }
    XCTAssertEqual(runtime.status()["state"] as? String, "offline")
    XCTAssertNil(runtime.widgetCatalog)

    try sendRuntimeEvent(listener, seq: 11, method: "synced", payload: RuntimeContract.SyncedEvent(revision: 3, streams: 1))
    try await waitForBridge { client.runtimeCalls.count == 2 }
    XCTAssertEqual(client.runtimeCalls.map(\.method), ["requestCatalog", "requestCatalog"])
    XCTAssertEqual(runtime.phase, "syncing")
    XCTAssertNil(runtime.widgetCatalog)
    XCTAssertEqual(catalogs.count, 1)
    XCTAssertNil(runtime.channel)
  }

  func testWidgetExpirySurvivesRustResumeUntilCatalogIsConfirmedAgain() async throws {
    var now = Date(timeIntervalSince1970: 100_000)
    let client = RuntimeClientProbe()
    let runtime = try startCatalogRuntime(in: makeTempDirectory(), client: client, clock: { now })
    defer { runtime.stop() }
    let listener = try XCTUnwrap(client.eventListener)
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = try XCTUnwrap(HomeWidgetStore(defaults: defaults, isPlaintext: { $0 == "ws" }))
    var list = SessionListState(userId: "user", workspaceId: "ws")
    list.workspaces = [.init(id: "ws", name: "Studio", slug: nil, image: nil)]
    var usage: [String: AgentUsage] = [:]
    list.presence = .init(state: "live", onlineMachineIds: ["m"])
    final class Computer { var online = true }
    let computer = Computer()
    let coordinator = HomeWidgetCoordinator(read: {
      .init(account: "user", mode: .plaintext, runtimeUser: runtime.userId, runtimeWorkspace: runtime.workspace,
            runtimeOwner: runtime.owner, generation: runtime.generation,
            catalog: runtime.widgetCatalog,
            list: list, usage: usage)
    }, write: { _ = store.apply($0) }, fetchUsage: { _ in nil }, refreshLimits: { _, _ in
      if !computer.online { throw URLError(.timedOut) }
    }, confirmQuery: { $0.machineId == "m" && $0.id == "c" }, now: { now })
    defer { coordinator.background() }

    func deliver(_ expected: String, _ send: () throws -> Void) async throws {
      let received = expectation(description: expected)
      runtime.onCatalogUpdate = { _, phase, update in
        if let update {
          list.catalog = update.catalog
          usage = update.agentUsage
        }
        if (update == nil ? phase : "synced") == expected { received.fulfill() }
      }
      defer { runtime.onCatalogUpdate = nil }
      try send()
      await fulfillment(of: [received], timeout: 5)
    }
    func confirm(_ revision: Int, sequence: UInt64) throws {
      let rows: [(RuntimeContract.CatalogDeltaEventTable, String)] = [
        (.projects, #"{"id":"p","name":"Project"}"#),
        (.sessions, #"{"id":"s","projectId":"p","machineId":"m","userId":"user","title":"Build","status":"running","lastMessageAt":7}"#),
        (.metadata, """
          {"machineIds":["m"],"machineOwners":{"m":"user"},"machineCapabilities":{"m":{"providerRateLimitsRefresh":1}},"agentUsage":{"m":{
            "configs":[{"id":"c","name":"Codex","provider":"codex","eligible":true,"rateLimitsAvailable":true}],
            "quotas":[{"id":"q","provider":"codex","agentConfigId":"c","windows":[{"duration":18000,"usedPercent":70}]}]
          }}}
          """),
      ]
      for (index, row) in rows.enumerated() {
        let frame = RuntimeContract.CatalogDeltaEvent(
          revision: revision, baseRevision: 0, index: index, total: rows.count,
          table: row.0, runs: [.insert(.init(rows: [row.1]))])
        try sendRuntimeEvent(listener, seq: sequence + UInt64(index), method: "catalogDelta", payload: frame)
      }
      try sendRuntimeEvent(listener, seq: sequence + UInt64(rows.count), method: "synced",
                           payload: RuntimeContract.SyncedEvent(revision: revision, streams: 1))
    }
    func snapshots() throws -> [HomeWidgetSnapshot] {
      try [HomeWidgetKind.conversations, .limits].map { try XCTUnwrap(store.load($0, now: now)) }
    }
    func waitForPull(_ start: () -> Void) async {
      let received = expectation(description: "remote catalog pull returned")
      runtime.onWidgetInputsChanged = { received.fulfill() }
      defer { runtime.onWidgetInputsChanged = nil }
      start()
      await fulfillment(of: [received], timeout: 5)
    }
    await waitForPull {}
    try await deliver("synced") { try confirm(1, sequence: 4) }
    let installed: Set<HomeWidgetKind> = [.conversations, .limits]
    coordinator.activate(installed: installed)
    for task in Array(coordinator.quotaRequests.values) { await task.value }
    let first = try snapshots()
    guard case .conversations(let items) = first[0].content, case .limits(let providers) = first[1].content
    else { return XCTFail("Missing widget data") }
    XCTAssertEqual(items.first?.title, "Build")
    XCTAssertEqual(providers.first?.windows.first?.remainingPercent, 30)
    coordinator.background()
    runtime.enterBackground()
    now.addTimeInterval(1800)
    XCTAssertTrue(first.allSatisfy { !$0.isFresh(at: now) })
    runtime.resumeFromBackground()
    coordinator.activate(installed: installed)
    XCTAssertEqual(try snapshots(), first)
    func ready(_ seq: UInt64) {
      listener.onClientEvent(event: .init(seq: seq, timestampMs: 0, kind: .status(status: .ready(activeWorkspace: "ws"))))
    }
    await waitForPull { ready(8) }
    coordinator.reconcile(force: true)
    try await deliver("offline") {
      try sendRuntimeEvent(listener, seq: 9, method: "syncError",
                           payload: RuntimeContract.SyncErrorEvent(reason: .networkOrAuth, stream: "meta"))
    }
    coordinator.reconcile(force: true)
    XCTAssertEqual(try snapshots(), first)
    try await deliver("synced") { try confirm(2, sequence: 10) }
    coordinator.reconcile(force: true)
    await coordinator.checks[.meta]?.value
    XCTAssertEqual(try snapshots(), first, "A reset decoded without a successful remote pull cannot renew")
    _ = try await runtime.perform(RuntimeContract.Calls.RequestCatalog.self, .init())
    coordinator.reconcile(force: true)
    XCTAssertEqual(try snapshots(), first, "The pull still needs its decoded baseline")
    computer.online = false
    try await deliver("synced") { try confirm(3, sequence: 14) }
    coordinator.reconcile(force: true)
    for task in Array(coordinator.quotaRequests.values) { await task.value }
    let partial = try snapshots()
    XCTAssertTrue(partial[0].isFresh(at: now))
    XCTAssertEqual(partial[1], first[1], "A workspace pull cannot prove a best-effort machine pull succeeded")
    computer.online = true
    coordinator.reconcile(force: true)
    for task in Array(coordinator.quotaRequests.values) { await task.value }
    let recovered = try snapshots()
    XCTAssertTrue(recovered.allSatisfy { $0.isFresh(at: now) })

    // A repeated Ready also replaces the baseline after broadcast lag, without suspension.
    now.addTimeInterval(301)
    await waitForPull { ready(18) }
    coordinator.reconcile(force: true)
    XCTAssertEqual(try snapshots(), recovered)
    try await deliver("synced") { try confirm(4, sequence: 19) }
    coordinator.reconcile(force: true)
    for task in Array(coordinator.quotaRequests.values) { await task.value }
    XCTAssertTrue(try snapshots().allSatisfy { $0.updatedAt == now })
  }

  func testNewWorkspaceStateCannotUnlockCurrentCatalogOrChangeItsScope() async throws {
    let dir = makeTempDirectory()
    let client = RuntimeClientProbe()
    let runtime = try startCatalogRuntime(in: dir, client: client)
    defer { runtime.stop() }
    let backend = try XCTUnwrap(runtime.activeBackend as? RustRuntimeBackend)
    let listener = try XCTUnwrap(client.eventListener)
    try await waitForBridge { client.runtimeCalls.count == 1 }
    let event = RuntimeContract.E2eeStateEvent(workspaceId: "new", state: .unlocked)
    try sendRuntimeEvent(listener, seq: 4, method: "e2eeStateChanged", payload: event, workspace: "new")
    try sendRuntimeEvent(listener, seq: 5, method: "e2eeStateChanged", payload: event, workspace: "ws")
    try await waitForBridge { backend.errorCount == 1 }
    XCTAssertEqual(backend.lastErrorCode, "runtime_scope_mismatch")
    XCTAssertEqual(backend.workspace, "ws")
    XCTAssertFalse(E2EESessionStore.shared.isUnlocked("new"))
  }

  func testRustLegacyRetryCannotDispatchARecoveryCheck() async throws {
    let client = RuntimeClientProbe()
    client.runtimeReplies["retryPendingInput"] = #"{"state":"accepted"}"#
    let runtime = try startCatalogRuntime(in: makeTempDirectory(), client: client)
    defer { runtime.stop() }
    try await waitForBridge { runtime.activeBackend.callsReady }
    typealias Retry = RuntimeContract.Calls.RetryPendingInput
    let checks: [Retry.Params] = [
      .init(sessionId: "s", inputId: "a", readOnly: true),
      .init(sessionId: "s", inputId: "a", ownedRequest: "prepared"),
      .init(sessionId: "s", inputId: "a", steerTarget: "target"),
      .init(sessionId: "s", inputId: "a", queueSourceId: "a", queueSourceCid: "c"),
      .init(sessionId: "s", inputId: "a", repairDispatch: true),
    ]
    for check in checks {
      let result = try await runtime.perform(Retry.self, check)
      XCTAssertEqual(result.state, .pending)
    }
    XCTAssertFalse(client.runtimeCalls.contains { $0.method == "retryPendingInput" })
    let retry = try await runtime.perform(Retry.self, .init(sessionId: "s", inputId: "a"))
    XCTAssertEqual(retry.state, .accepted)
  }

  func testRustInputProtocolRequiresSupportFromTheActiveSDK() async throws {
    let client = RuntimeClientProbe()
    client.runtimeReplies["sendTurn"] = #"{"state":"accepted","id":"a"}"#
    client.runtimeReplies["manageMessageQueue"] = #"{"state":"ok"}"#
    let runtime = try startCatalogRuntime(in: makeTempDirectory(), client: client)
    defer { runtime.stop() }
    try await waitForBridge { runtime.activeBackend.callsReady }
    let revision = "qr1:" + String(repeating: "a", count: 64)
    typealias Send = RuntimeContract.Calls.SendTurn
    typealias Queue = RuntimeContract.Calls.ManageMessageQueue
    let turn = Send.Params(sessionId: "s", ownedRequest: "prepared", ownedRevision: revision, id: "a", guide: true,
                           steerTarget: "target", machineId: "m", text: "guide", billingEntitlement: nil)
    let removal = Queue.Params.remove(.init(sessionId: "s", itemId: revision))
    do {
      _ = try await runtime.perform(Send.self, turn)
      XCTFail("A legacy SDK would ignore the prepared body")
    } catch {}
    do {
      _ = try await runtime.perform(Queue.self, removal)
      XCTFail("A legacy SDK would ignore the revision")
    } catch {}
    XCTAssertFalse(client.runtimeCalls.contains { ["sendTurn", "manageMessageQueue"].contains($0.method) })

    client.runtimeReplies["capabilities"] = #"{"sessionInputProtocol":1}"#
    client.runtimeReplies["retryPendingInput"] = #"{"state":"settled","revisionId":"\#(revision)"}"#
    let probe = try await runtime.perform(RuntimeContract.Calls.RetryPendingInput.self,
      .init(sessionId: "s", inputId: "a", ownedRequest: "prepared", ownedRevision: revision, steerTarget: "target", readOnly: true))
    XCTAssertEqual(probe, .init(revisionId: revision, state: .settled))
    let accepted = try await runtime.perform(Send.self, turn)
    XCTAssertEqual(accepted, .accepted(.init(id: "a")))
    let sent = try XCTUnwrap(client.runtimeCalls.last(where: { $0.method == "sendTurn" }))
    XCTAssertEqual(try JSONDecoder().decode(Send.Params.self, from: Data(sent.params.utf8)), turn)
  }

  func testRustQueueReceiptsOnlyConfirmTheLiveMove() async throws {
    try WorkspaceModePins.shared.observe("ws", mode: .plaintext)
    let dir = makeTempDirectory()
    let local = makeRuntimeStore(in: dir, file: "queue.sqlite")
    let stores = OutboxStores(persistence: .stored(in: local)) { "confirm" }
    let store = try XCTUnwrap(stores.store(user: "user", workspace: "ws"))
    _ = await store.existingRecord(sessionId: "s", sendId: "item")
    let client = RuntimeClientProbe()
    client.runtimeCallHandler = { method, json in
      switch method {
      case "controlTurn":
        let request = try JSONDecoder().decode(RuntimeContract.ControlTurnParams.self, from: Data(json.utf8))
        if request.turnId == "target" {
          // The live transcript can project pending_apply before the command returns.
          DispatchQueue.main.sync {
            guard let id = request.messageId,
                  let record = store.snapshot.record(.init(sessionId: request.sessionId, sendId: id)) else { return }
            _ = store.put(record.recordingSteer(.confirming, at: 10), replacing: record)
          }
        }
        return #"{"state":"applied"}"#
      case "manageMessageQueue": return #"{"state":"ok"}"#
      default: return "{}"
      }
    }
    let runtime = try startCatalogRuntime(in: dir, client: client, localStore: local, outbox: store)
    defer { runtime.stop() }
    try await waitForBridge { runtime.activeBackend.callsReady }
    runtime.sessionId = "s"
    for guide in [true, false] {
      let id = guide ? "item" : "ordinary"
      var staged = OutboxRecord(session: ["id": .string("s")], send: [
        "id": .string(id), "queueSourceId": .string(id), "queueSourceCid": .string("c"),
        "guide": .bool(guide), "text": .string("queued"), "attachments": .array([]), "choice": .object([:]),
      ]).awaitingTranscriptEntry()
      if guide { staged.send["steerTarget"] = .string("target") }
      let finish = try await store.beginQueueMove(staged)
      defer { finish() }
      let send = #"{"action":"send","sessionId":"s","machineId":"m","itemId":"c","queueSourceCid":"c"}"#
      let steer = #"{"action":"steer","sessionId":"s","machineId":"m","messageId":"item","turnId":"target","queueSourceCid":"c"}"#
      if guide {
        _ = try await runtime.controlTurn(steer.replacingOccurrences(of: "target", with: "stale"))
        XCTAssertEqual(store.snapshot.record(staged.key), staged)
        _ = try await runtime.controlTurn(steer)
      } else {
        _ = try await runtime.manageMessageQueue(send.replacingOccurrences(of: #""c""#, with: #""other""#))
        XCTAssertEqual(store.snapshot.record(staged.key), staged)
        _ = try await runtime.manageMessageQueue(send)
      }
      let confirmed = try XCTUnwrap(store.snapshot.record(staged.key))
      XCTAssertFalse(confirmed.needsQueueRecovery)
      XCTAssertEqual(confirmed.steerDelivery, guide ? .accepted : nil)
      store.cacheCommitted(sessionId: "s", users: [id], queued: [])
      XCTAssertNil(store.snapshot.record(staged.key))
    }
  }

  func testRustRoostCreationAndTurnReceiptsKeepTheirIdentity() async throws {
    let dir = makeTempDirectory()
    let client = RuntimeClientProbe()
    client.runtimeReplies["createSession"] = """
    {"state":"created","session":{"id":"session-a","machineId":"m","title":"Test","status":"idle",
    "archived":false,"pinned":false,"projectId":"p","createdAt":"2026-01-01T00:00:00Z"}}
    """
    client.runtimeReplies["sendTurn"] = #"{"state":"uploaded","id":"turn-a","awaitingGuide":true}"#
    client.runtimeReplies["createTab"] = client.runtimeReplies["createSession"]
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    let hash = String(repeating: "e", count: 64)
    try pins.observe("ws", mode: .e2ee, genesis: hash)
    let backend = RustRuntimeBackend(rustRepoURL: dir, modePins: pins, clientFactory: { _ in client },
                                     replaceKeys: { _, _, _ in })
    defer { backend.stop(owner: nil) }
    backend.start(workspace: "ws", owner: "one", userId: "user", genesisHash: nil)
    try await waitForBridge { client.commandActions.contains("set_active") }
    let listener = try XCTUnwrap(client.eventListener)
    listener.onClientEvent(event: .init(seq: 2, timestampMs: 0, kind: .catalog(event:
      .workspaceAttached(workspaceId: "ws", securityMode: .encrypted(genesisHash: hash)))))
    listener.onClientEvent(event: .init(seq: 3, timestampMs: 0, kind: .status(status: .ready(activeWorkspace: "ws"))))
    try await waitForBridge { backend.phase == "live" && !backend.needsLedgerSync }
    var creation = RuntimeContract.CreateSessionParams(
      workspaceId: "ws", projectId: "p", sessionId: "session-a", machineId: "m", agentConfigId: "agent",
      userId: "user", preferRoost: true, title: "Test", billingEntitlement: nil
    )
    let created = try await backend.performRuntimeCall(RuntimeContract.Calls.CreateSession.self, creation)
    guard case .created(let value) = created else { return XCTFail("Missing creation receipt") }
    XCTAssertEqual(value.session.id, "session-a")
    let request = try XCTUnwrap(client.runtimeCalls.first { $0.method == "createSession" })
    let wire = try JSONDecoder().decode(RuntimeContract.CreateSessionParams.self, from: Data(request.params.utf8))
    XCTAssertEqual(wire.preferRoost, true)
    var turn = RuntimeContract.SendTurnParams(
      sessionId: "session-a", id: "turn-a", guide: true, machineId: "m", userId: "user",
      text: "Follow up", billingEntitlement: nil
    )
    let sent = try await backend.performRuntimeCall(RuntimeContract.Calls.SendTurn.self, turn)
    XCTAssertEqual(sent, .uploaded(.init(id: "turn-a", awaitingGuide: true)))

    creation.sessionId = "session-b"
    do {
      _ = try await backend.performRuntimeCall(RuntimeContract.Calls.CreateSession.self, creation)
      XCTFail("A different session must not be acknowledged")
    } catch { XCTAssertEqual((error as NSError).userInfo[DataRuntime.failureCodeKey] as? String, "invalid_reply") }
    let tab = RuntimeContract.CreateTabParams(workspaceId: "ws", sessionId: "tab-b", parentSessionId: "session-a",
                                              preferRoost: true, title: "Tab", billingEntitlement: nil)
    do {
      _ = try await backend.performRuntimeCall(RuntimeContract.Calls.CreateTab.self, tab)
      XCTFail("The parent session cannot acknowledge creation of its tab")
    } catch { XCTAssertEqual((error as NSError).userInfo[DataRuntime.failureCodeKey] as? String, "invalid_reply") }
    turn.id = "turn-b"
    do {
      _ = try await backend.performRuntimeCall(RuntimeContract.Calls.SendTurn.self, turn)
      XCTFail("A different turn must not be acknowledged")
    } catch { XCTAssertEqual((error as NSError).userInfo[DataRuntime.failureCodeKey] as? String, "invalid_reply") }
  }

  func testRustRuntimeReportsMalformedEventsAndRejectsOtherWorkspaces() async throws {
    let dir = makeTempDirectory()
    let client = RuntimeClientProbe()
    let runtime = try startCatalogRuntime(in: dir, client: client)
    defer { runtime.stop() }
    let backend = try XCTUnwrap(runtime.activeBackend as? RustRuntimeBackend)
    let listener = try XCTUnwrap(client.eventListener)
    try await waitForBridge { client.runtimeCalls.count == 1 }
    XCTAssertEqual(backend.errorCount, 0)
    listener.onClientEvent(event: .init(seq: 4, timestampMs: 0, kind: .runtime(eventJson: "{")))
    try await waitForBridge { backend.errorCount == 1 }
    XCTAssertEqual(backend.lastErrorOperation, "runtime_event")
    XCTAssertEqual(backend.lastErrorCode, "invalid_runtime_event")
    runtime.onMachinePresence = { _, _ in XCTFail("Foreign workspace presence") }
    try sendRuntimeEvent(listener, seq: 5, method: "machinePresence",
                         payload: RuntimeContract.MachinePresence(state: .live, onlineMachineIds: ["foreign"]),
                         workspace: "other")
    try await waitForBridge { backend.errorCount == 2 }
    XCTAssertEqual(backend.lastErrorCode, "runtime_scope_mismatch")
  }

  func testSuspendDropsLatePresenceButStillProcessesRevocationAndResumesUpdates() async throws {
    let dir = makeTempDirectory()
    let client = RuntimeClientProbe()
    let runtime = try startCatalogRuntime(in: dir, client: client)
    let other = UUID().uuidString
    defer { runtime.stop(); E2EESessionStore.shared.clearWorkspace(other) }
    let backend = try XCTUnwrap(runtime.activeBackend as? RustRuntimeBackend)
    let listener = try XCTUnwrap(client.eventListener)
    try await waitForBridge { backend.phase == "live" }
    var observed: [[String]] = []
    runtime.onMachinePresence = { _, presence in
      if let presence { observed.append(presence.onlineMachineIds) }
    }
    let current = RuntimeContract.MachinePresence(state: .live, onlineMachineIds: ["current"])
    try sendRuntimeEvent(listener, seq: 4, method: "machinePresence", payload: current)
    try sendRuntimeEvent(listener, seq: 5, method: "machinePresence", payload: current)
    try await waitForBridge { observed == [["current"]] }
    backend.suspend(drainTimeoutMs: 0)
    try sendRuntimeEvent(listener, seq: 6, method: "machinePresence",
      payload: RuntimeContract.MachinePresence(state: .live, onlineMachineIds: ["stale"]))
    try sendRuntimeEvent(listener, seq: 7, method: "e2eeStateChanged",
      payload: RuntimeContract.E2eeStateEvent(workspaceId: other, state: .revoked), workspace: other)
    try await waitForBridge { E2EESessionStore.shared.state(for: other)?.kind == .revoked }
    XCTAssertEqual(observed, [["current"]])
    XCTAssertEqual(backend.errorCount, 0)
    try sendRuntimeEvent(listener, seq: 8, method: "machinePresence",
      payload: RuntimeContract.MachinePresence(state: .live, onlineMachineIds: ["foreign"]), workspace: other)
    try await waitForBridge { backend.lastErrorCode == "runtime_scope_mismatch" }
    backend.resume()
    // Home clears its presence on suspend. The first live list can be identical.
    try sendRuntimeEvent(listener, seq: 9, method: "machinePresence", payload: current)
    try await waitForBridge { observed == [["current"], ["current"]] }
    XCTAssertEqual(backend.errorCount, 1)
  }

  func testRustRuntimeRejectsAttachmentWithMismatchedSecurityMode() async throws {
    let dir = makeTempDirectory()
    let client = RuntimeClientProbe()
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    try pins.observe("ws", mode: .e2ee, genesis: String(repeating: "a", count: 64))
    let runtime = DataRuntime(
      localStore: LocalStore(url: dir.appendingPathComponent("catalog.sqlite")),
      preferredBackend: .rust, rustClientFactory: { _ in client }, modePins: pins
    )
    runtime.start(workspace: "ws", owner: "owner", userId: "user")
    defer { runtime.stop() }
    let backend = try XCTUnwrap(runtime.activeBackend as? RustRuntimeBackend)
    try await waitForBridge { client.commandActions.contains("set_active") }
    let listener = try XCTUnwrap(client.eventListener)
    listener.onClientEvent(event: .init(seq: 2, timestampMs: 0, kind: .catalog(event:
      .workspaceAttached(workspaceId: "ws", securityMode: .plaintext))))
    try await waitForBridge { backend.lastErrorCode == "security_mode_mismatch" }
    listener.onClientEvent(event: .init(seq: 3, timestampMs: 0, kind: .status(status: .ready(activeWorkspace: "ws"))))
    try sendRuntimeEvent(listener, seq: 4, method: "machinePresence",
                         payload: RuntimeContract.MachinePresence(state: .live, onlineMachineIds: ["m"]))
    try await waitForBridge { backend.lastErrorCode == "runtime_scope_mismatch" }
    XCTAssertEqual(backend.errorCount, 2)
    XCTAssertEqual(runtime.phase, "failed")
    XCTAssertTrue(client.runtimeCalls.isEmpty)
  }

  func testViewerAndGuestKeepSyncAndScopedAttachmentRefresh() async throws {
    let dir = makeTempDirectory()
    for role in ["viewer", "guest"] {
      let id = UUID().uuidString
      let hash = String(repeating: "d", count: 64)
      let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
      try pins.observe(id, mode: .e2ee, genesis: hash)
      WorkspaceMembers.learn(["u": .init(id: "u", name: "", image: nil, role: role)], userId: "u", workspaceId: id)
      XCTAssertEqual(WorkspaceMembers.readOnly(userId: "u", workspaceId: id), true)
      let client = RuntimeClientProbe()
      let runtime = DataRuntime(localStore: LocalStore(url: dir.appendingPathComponent("local.sqlite")),
        preferredBackend: .rust, rustClientFactory: { config in
          XCTAssertFalse(config.readOnlyOffline)
          return client
        }, modePins: pins)
      defer { runtime.stop(); E2EESessionStore.shared.clearWorkspace(id) }
      runtime.start(workspace: id, owner: "owner", userId: "u")
      let listener = try XCTUnwrap(client.eventListener)
      try sendRuntimeEvent(listener, seq: 2, method: "e2eeStateChanged",
        payload: RuntimeContract.E2eeStateEvent(workspaceId: id, state: .unlocked, genesisHash: hash), workspace: id)
      try await waitForBridge { E2EESessionStore.shared.isUnlocked(id) && client.commandActions.contains("set_active") }
      let token = await E2EESessionStore.shared.resolveAttachmentToken(for: id, forceRefresh: true)
      XCTAssertEqual(token, "grant-" + id)
      let wrong = await runtime.refreshE2EEAttachmentToken(for: "other")
      XCTAssertNil(wrong)
      let expiry = Date().addingTimeInterval(600)
      E2EESessionStore.shared.setAttachmentToken(workspaceId: id, token: "cached", expiresAt: expiry)
      XCTAssertEqual(E2EESessionStore.shared.attachmentToken(for: id), "cached")
      runtime.lockE2EE(.workspace(WorkspaceId(id), .userExplicitLock))
      XCTAssertNil(E2EESessionStore.shared.attachmentToken(for: id))
      let locked = await runtime.refreshE2EEAttachmentToken(for: id)
      XCTAssertNil(locked)
    }
  }

  func testLedgerOfflineStillAttachesAndForegroundRetriesOnlyLedger() async throws {
    try await checkLedgerRetry(code: "upstream_unavailable")
  }

  func testRateLimitedLedgerKeepsLocalUnlockAndRetriesOnResume() async throws {
    try await checkLedgerRetry(code: "rate_limited")
  }

  private func checkLedgerRetry(code: String) async throws {
    let dir = makeTempDirectory()
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    let hash = String(repeating: "e", count: 64)
    try pins.observe("ws", mode: .e2ee, genesis: hash)
    let client = RuntimeClientProbe()
    client.jsonReplyProvider = { json in
      if json.contains("sync_ledger") { throw MobileClientError.failed(code: code, message: "") }
      return "{}"
    }
    var removed: [String] = []
    let backend = RustRuntimeBackend(rustRepoURL: dir, modePins: pins, clientFactory: { _ in client },
                                     replaceKeys: { _, _, _ in }, removeKeys: { removed.append($0) })
    defer { backend.stop(owner: nil) }
    backend.start(workspace: "ws", owner: "one", userId: "u", genesisHash: nil)
    try await waitForBridge { client.commandActions.contains("set_active") || backend.lockCallCount > 0 }
    guard backend.lockCallCount == 0 else { return XCTFail("Temporary \(code) locked the workspace") }
    let listener = try XCTUnwrap(client.eventListener)
    listener.onClientEvent(event: .init(seq: 2, timestampMs: 0, kind: .catalog(event:
      .workspaceAttached(workspaceId: "ws", securityMode: .encrypted(genesisHash: hash)))))
    listener.onClientEvent(event: .init(seq: 3, timestampMs: 0, kind: .status(status: .ready(activeWorkspace: "ws"))))
    try await waitForBridge { backend.phase == "live" }
    XCTAssertTrue(backend.needsLedgerSync)
    XCTAssertTrue(removed.isEmpty)
    client.jsonReplyProvider = nil
    backend.suspend(drainTimeoutMs: 0)
    backend.resume()
    listener.onClientEvent(event: .init(seq: 4, timestampMs: 0, kind: .status(status: .suspended)))
    try await waitForBridge { !backend.needsLedgerSync }
    XCTAssertEqual(backend.phase, "live")
    XCTAssertEqual(client.commandActions, ["pin_security_mode", "unlock", "sync_ledger", "set_active", "sync_ledger"])
  }

  func testRejectedLedgerBlocksActivation() async throws {
    let dir = makeTempDirectory()
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    try pins.observe("ws", mode: .e2ee, genesis: String(repeating: "e", count: 64))
    let client = RuntimeClientProbe()
    client.jsonReplyProvider = { json in
      if json.contains("sync_ledger") { throw MobileClientError.failed(code: "forbidden", message: "") }
      return "{}"
    }
    var removed: [String] = []
    let backend = RustRuntimeBackend(rustRepoURL: dir, modePins: pins, clientFactory: { _ in client },
                                     removeKeys: { removed.append($0) })
    defer { backend.stop(owner: nil) }
    backend.start(workspace: "ws", owner: "one", userId: "u", genesisHash: nil)
    try await waitForBridge { backend.phase == "failed" }
    XCTAssertEqual(backend.lockCallCount, 1)
    XCTAssertEqual(removed, ["ws"])
    XCTAssertFalse(backend.needsLedgerSync)
    XCTAssertFalse(client.commandActions.contains("set_active"))
  }

  func testNotificationKeysReplacedOnUnlockAndEpochAndRemovedOnRevocation() async throws {
    let dir = makeTempDirectory()
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    let hash = String(repeating: "b", count: 64)
    try pins.observe("ws", mode: .e2ee, genesis: hash)
    let client = RuntimeClientProbe()
    client.providesKeys = true
    var epochs: [UInt32] = []
    var removed: [String] = []
    let backend = RustRuntimeBackend(rustRepoURL: dir, modePins: pins, clientFactory: { _ in client },
      replaceKeys: { id, genesis, keys in
        XCTAssertEqual(id, "ws")
        XCTAssertEqual(genesis, hash)
        XCTAssertEqual(keys.first?.key, Data(repeating: 42, count: 32))
        epochs += keys.map(\.epoch)
      }, removeKeys: { removed.append($0) })
    defer { backend.stop(owner: nil) }
    backend.start(workspace: "ws", owner: "one", userId: "u", genesisHash: nil)
    try await waitForBridge { epochs == [1] }
    let listener = try XCTUnwrap(client.eventListener)
    listener.onClientEvent(event: .init(seq: 2, timestampMs: 0, kind: .e2ee(
      state: .init(workspaceId: "ws", state: .unlocked, genesisHash: hash, epoch: 2))))
    try await waitForBridge { epochs == [1, 2] }
    try sendRuntimeEvent(listener, seq: 3, method: "e2eeStateChanged",
      payload: RuntimeContract.E2eeStateEvent(workspaceId: "ws", state: .revoked))
    try await waitForBridge { removed == ["ws"] }
  }

  func testFirstInvitationUsesOnlyAccountUntilCatalogTakesOwnership() async throws {
    let dir = makeTempDirectory()
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    let invite = RuntimeClientProbe(), catalog = RuntimeClientProbe()
    invite.runtimeReplies = [
      "e2eeInviteJoin": #"{"requestId":"request","workspaceId":"invited","status":"pending"}"#,
      "e2eeRefresh": #"{"workspaceId":"invited","state":"unlocked"}"#,
    ]
    var clients = [invite, catalog]
    let runtime = DataRuntime(localStore: makeRuntimeStore(in: dir, file: "local.sqlite"),
      preferredBackend: .rust, rustClientFactory: { config in
        XCTAssertNil(config.initialWorkspaceId)
        XCTAssertEqual(config.userId, "user")
        return clients.removeFirst()
      }, isBackgroundedProvider: { false }, modePins: pins)
    defer { runtime.stop() }
    let joined = try await runtime.performInvitation(RuntimeContract.Calls.E2eeInviteJoin.self,
      .init(inviteToken: "token"), accountId: "user", owner: "invite", manual: true) { true }
    XCTAssertEqual(joined.requestId, "request")
    XCTAssertNil(runtime.workspace)
    XCTAssertFalse(runtime.activeBackend.callsReady)
    XCTAssertTrue(invite.started)
    do {
      _ = try await runtime.performInvitation(RuntimeContract.Calls.E2eeRefresh.self,
        .init(workspaceId: joined.workspaceId), accountId: "other", owner: "invite", manual: false) { true }
      XCTFail("A different account cannot read this request")
    } catch { XCTAssertEqual((error as NSError).userInfo[DataRuntime.failureCodeKey] as? String, "not_ready") }
    let event = try await runtime.performInvitation(RuntimeContract.Calls.E2eeRefresh.self,
      .init(workspaceId: joined.workspaceId), accountId: "user", owner: "invite", manual: false) { true }
    XCTAssertEqual(event.state, .unlocked)
    XCTAssertEqual(pins.mode(joined.workspaceId), .unknown)
    XCTAssertTrue(invite.commandActions.isEmpty)
    XCTAssertNil(runtime.workspace)

    try pins.observe(joined.workspaceId, mode: .e2ee, genesis: String(repeating: "b", count: 64))
    runtime.start(workspace: joined.workspaceId, owner: "catalog", userId: "user")
    runtime.stop(owner: "invite")
    XCTAssertFalse(invite.started)
    XCTAssertTrue(catalog.started)
    XCTAssertEqual(runtime.workspace, joined.workspaceId)
    XCTAssertEqual(catalog.commandActions.first, "pin_security_mode")
  }

  func testRevocationDiscardsGrantOwnerButAllowsPairingOnAFreshLockedClient() async throws {
    let dir = makeTempDirectory()
    let id = UUID().uuidString
    let hash = String(repeating: "b", count: 64)
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    try pins.observe(id, mode: .e2ee, genesis: hash)
    let old = RuntimeClientProbe(), fresh = RuntimeClientProbe()
    fresh.runtimeReplies["e2eePairStart"] = #"{"pairingSessionId":"p","status":"pending","pairingCode":"123456"}"#
    var clients = [old, fresh]
    let runtime = DataRuntime(localStore: makeRuntimeStore(in: dir, file: "local.sqlite"),
      preferredBackend: .rust, rustClientFactory: { _ in clients.removeFirst() }, modePins: pins)
    defer { runtime.stop(); E2EESessionStore.shared.clearWorkspace(id) }
    runtime.start(workspace: id, owner: "owner", userId: "u")
    let stale = try XCTUnwrap(old.eventListener)
    try await waitForBridge { old.commandActions.contains("set_active") }
    try sendRuntimeEvent(stale, seq: 2, method: "e2eeStateChanged",
      payload: RuntimeContract.E2eeStateEvent(workspaceId: id, state: .revoked), workspace: id)
    try await waitForBridge { E2EESessionStore.shared.state(for: id)?.kind == .revoked }
    XCTAssertFalse(old.started)
    XCTAssertTrue(old.commandActions.contains("lock"))
    _ = try await runtime.performE2EE(RuntimeContract.Calls.E2eePairStart.self,
      .init(mode: .requester, workspaceId: id, deviceLabel: "iPhone"))
    XCTAssertEqual(fresh.commandActions, ["pin_security_mode"])
    try sendRuntimeEvent(stale, seq: 3, method: "e2eeStateChanged",
      payload: RuntimeContract.E2eeStateEvent(workspaceId: id, state: .unlocked, genesisHash: hash), workspace: id)
    await Task.yield()
    XCTAssertFalse(E2EESessionStore.shared.isUnlocked(id))
    let token = await runtime.refreshE2EEAttachmentToken(for: id)
    XCTAssertNil(token)
  }

  func testBackgroundRevocationDoesNotLockForeground() async throws {
    let dir = makeTempDirectory()
    let client = RuntimeClientProbe()
    let runtime = try startCatalogRuntime(in: dir, client: client)
    let other = UUID().uuidString
    defer { runtime.stop(); E2EESessionStore.shared.clearWorkspace(other) }
    let backend = try XCTUnwrap(runtime.activeBackend as? RustRuntimeBackend)
    let expiry = Date().addingTimeInterval(600)
    E2EESessionStore.shared.apply(.init(workspaceId: other, state: .unlocked))
    E2EESessionStore.shared.setAttachmentToken(workspaceId: other, token: "cached", expiresAt: expiry)
    try sendRuntimeEvent(try XCTUnwrap(client.eventListener), seq: 4, method: "e2eeStateChanged",
      payload: RuntimeContract.E2eeStateEvent(workspaceId: other, state: .revoked), workspace: other)
    try await waitForBridge { E2EESessionStore.shared.state(for: other)?.kind == .revoked }
    E2EESessionStore.shared.apply(.init(workspaceId: other, state: .unlocked))
    XCTAssertNil(E2EESessionStore.shared.attachmentToken(for: other))
    XCTAssertEqual(backend.lockCallCount, 0)
    XCTAssertEqual(backend.phase, "live")
    XCTAssertEqual(runtime.workspace, "ws")
    runtime.lockE2EE(.workspace(WorkspaceId("ws"), .memberRemoved))
    XCTAssertEqual(backend.lockCallCount, 1)
  }

  func testPendingWipeCompletesBeforeClientRetirementAndWipedDoesNotRepeatIt() async throws {
    for pending in [true, false] {
      let dir = makeTempDirectory(), id = UUID().uuidString
      let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
      try pins.observe(id, mode: .e2ee, genesis: String(repeating: "a", count: 64))
      let client = RuntimeClientProbe()
      client.jsonReplyProvider = { command in
        if command.contains("complete_pending_wipe") {
          return #"{"reply":{"kind":"json","data":{"workspaceId":"\#(id)","wipeCompleted":true}}}"#
        }
        return "{}"
      }
      let runtime = DataRuntime(localStore: makeRuntimeStore(in: dir, file: "local.sqlite"),
        preferredBackend: .rust, rustClientFactory: { _ in client }, modePins: pins)
      defer { runtime.stop(); E2EESessionStore.shared.clearWorkspace(id) }
      runtime.start(workspace: id, owner: "owner", userId: "u")
      try await waitForBridge { client.commandActions.contains("set_active") }
      E2EESessionStore.shared.apply(.init(workspaceId: id, state: .unlocked))
      E2EESessionStore.shared.setAttachmentToken(workspaceId: id, token: "cached", expiresAt: .distantFuture)
      runtime.cachedE2EEContentTokenCredential = (id, "u", "credential")
      let event = RuntimeContract.E2eeStateEvent(workspaceId: id, state: .revoked)
      try XCTUnwrap(client.eventListener).onClientEvent(event: .init(seq: 4, timestampMs: 0,
        kind: .e2ee(state: event, pendingWipe: pending)))
      try await waitForBridge { !client.started }
      XCTAssertEqual(Array(client.commandActions.dropFirst(4)), pending ? ["complete_pending_wipe", "lock"] : ["lock"])
      XCTAssertNil(runtime.cachedE2EEContentTokenCredential)
      XCTAssertEqual(E2EESessionStore.shared.state(for: id)?.kind, .revoked)
      XCTAssertNil(E2EESessionStore.shared.attachmentToken(for: id))
    }
  }

  func testResumeBeforeAttachmentAndDebugRestartCannotOpenWebViewOrReportLive() async throws {
    let (runtime, client, _, backend) = try startLifecycleRuntime { false }
    defer { runtime.stop() }
    runtime.enterBackground()
    runtime.resumeFromBackground()
    let generation = backend.generation
    runtime.debugRestart()
    try XCTUnwrap(client.eventListener).onClientEvent(event: .init(seq: 1, timestampMs: 0,
      kind: .status(status: .ready(activeWorkspace: nil))))
    await Task.yield()
    XCTAssertNotEqual(backend.phase, "live")
    XCTAssertEqual(backend.generation, generation)
    XCTAssertNil(runtime.webView)
  }

  #if canImport(LodyMobileUniffi)
  func testDeveloperPreferenceRestartsTheSameSessionOnTheSelectedEngine() throws {
    let developer = LodyPreferences.developerModeEnabled
    let rust = LodyPreferences.rustRuntimeExperimentEnabled
    defer {
      LodyPreferences.saveRustRuntimeExperiment(rust)
      LodyPreferences.saveDeveloperMode(developer)
    }
    LodyPreferences.saveDeveloperMode(true)
    LodyPreferences.saveRustRuntimeExperiment(true)
    let dir = makeTempDirectory()
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    try pins.observe("ws", mode: .plaintext)
    let client = RuntimeClientProbe()
    let runtime = DataRuntime(localStore: LocalStore(url: dir.appendingPathComponent("store.sqlite")),
      rustClientFactory: { _ in client }, modePins: pins)
    runtime.backgroundProbe = true
    runtime.start(workspace: "ws", owner: "owner", userId: "u")
    defer { runtime.stop() }
    runtime.sessionId = "session"
    let generation = runtime.generation
    runtime.applyBackendPreference()
    XCTAssertEqual(runtime.generation, generation)
    LodyPreferences.saveRustRuntimeExperiment(false)
    runtime.applyBackendPreference()
    XCTAssertFalse(client.started)
    XCTAssertNotNil(runtime.webView)
    XCTAssertEqual(runtime.backendKind, .webview)
    LodyPreferences.saveRustRuntimeExperiment(true)
    runtime.applyBackendPreference()
    XCTAssertTrue(client.started)
    XCTAssertNil(runtime.webView)
    XCTAssertEqual(runtime.backendKind, .rust)
    XCTAssertEqual(runtime.sessionId, "session")
    XCTAssertEqual(runtime.owner, "owner")
    XCTAssertEqual(runtime.workspace, "ws")
    XCTAssertEqual(runtime.userId, "u")
  }
  #endif

  func testRustIsOptInAndRequiresLinkedBindings() {
    let developer = LodyPreferences.developerModeEnabled
    let rust = LodyPreferences.rustRuntimeExperimentEnabled
    defer {
      LodyPreferences.saveDeveloperMode(developer)
      LodyPreferences.saveRustRuntimeExperiment(rust)
    }
    LodyPreferences.saveDeveloperMode(false)
    LodyPreferences.saveRustRuntimeExperiment(false)
    XCTAssertEqual(DataRuntime.resolvedDefaultBackendKind(environment: [:]), .webview)
    let enabled: DataRuntimeBackendKind = MobileLodyClientFactory.isRustLinked ? .rust : .webview
    XCTAssertEqual(DataRuntime.resolvedDefaultBackendKind(environment: ["LODY_USE_RUST_RUNTIME": "1"]), enabled)
    XCTAssertEqual(DataRuntime.resolvedDefaultBackendKind(environment: ["LODY_USE_RUST_RUNTIME": "0"]), .webview)
  }

  func testRustSwitchAloneSelectsEngineEvenWithRetiredWebViewFallbackStored() {
    let developer = LodyPreferences.developerModeEnabled
    let rust = LodyPreferences.rustRuntimeExperimentEnabled
    let retiredFallbackKey = "legacyWebViewRuntimeFallbackEnabled"
    defer {
      LodyPreferences.saveDeveloperMode(developer)
      LodyPreferences.saveRustRuntimeExperiment(rust)
      UserDefaults.standard.removeObject(forKey: retiredFallbackKey)
    }
    LodyPreferences.saveDeveloperMode(true)
    LodyPreferences.saveRustRuntimeExperiment(true)
    UserDefaults.standard.set(true, forKey: retiredFallbackKey)
    let enabled: DataRuntimeBackendKind = MobileLodyClientFactory.isRustLinked ? .rust : .webview
    XCTAssertEqual(DataRuntime.resolvedDefaultBackendKind(environment: [:]), enabled)
  }

  func testUnpairedStartRequiresPairingBeforeAttachingEncryptedContent() async throws {
    let dir = makeTempDirectory()
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    let genesis = String(repeating: "b", count: 64)
    try pins.observe("ws", mode: .e2ee, genesis: genesis)
    for missing in [true, false] {
      let client = RuntimeClientProbe()
      client.jsonReplyProvider = { json in
        if json.contains("\"unlock\"") {
          throw MobileClientError.failed(
            code: "not_found", message: missing ? "e2ee workspace custody is not initialized" : "missing ledger"
          )
        }
        return "{}"
      }
      var gate: RuntimeContract.E2eeStateEvent?
      let backend = RustRuntimeBackend(
        rustRepoURL: dir, modePins: pins, clientFactory: { _ in client },
        onRuntimeEvent: { if case .e2eeStateChanged(let event) = $0 { gate = event } }
      )
      defer { backend.stop(owner: nil) }
      backend.start(workspace: "ws", owner: "one", userId: "user", genesisHash: nil)
      try await waitForBridge { gate != nil || backend.errorCount > 0 }
      XCTAssertEqual(gate, missing ? .init(workspaceId: "ws", state: .locked, genesisHash: genesis) : nil)
      XCTAssertEqual(backend.errorCount, missing ? 0 : 1)
      XCTAssertEqual(client.commandActions, ["pin_security_mode", "unlock"])
      XCTAssertTrue(client.verifiedPlaintextWorkspaces.isEmpty)
    }
  }

  func testEncryptedStartUnlocksAndVerifiesLedgerBeforeActivation() async throws {
    let dir = makeTempDirectory()
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    let genesis = String(repeating: "b", count: 64)
    try pins.observe("ws", mode: .e2ee, genesis: genesis)
    for refuse in [false, true] {
      let client = RuntimeClientProbe()
      let backend = RustRuntimeBackend(
        rustRepoURL: dir.appendingPathComponent("repo"), modePins: pins, clientFactory: { config in
          XCTAssertNil(config.initialWorkspaceId)
          XCTAssertEqual(config.userId, "user")
          return client
        }
      )
      defer { backend.stop(owner: nil) }
      if refuse {
        client.jsonReplyProvider = { json in
          if json.contains("\"unlock\"") {
            throw MobileClientError.failed(code: "unauthorized", message: "locked")
          }
          return "{}"
        }
      }
      backend.start(workspace: "ws", owner: "one", userId: "user", genesisHash: nil)
      if refuse {
        try await waitForBridge { backend.errorCount == 1 }
        XCTAssertEqual(client.commandActions, ["pin_security_mode", "unlock"])
      } else {
        try await waitForBridge { client.commandActions.contains("set_active") }
        XCTAssertEqual(client.commandActions, ["pin_security_mode", "unlock", "sync_ledger", "set_active"])
      }
      let pin = try XCTUnwrap(DataRuntime.scope(try XCTUnwrap(client.executedCommands.first))?["command"] as? [String: Any])
      XCTAssertEqual(pin["payload"] as? [String: String], ["mode": "encrypted", "genesis_hash": genesis])
      XCTAssertTrue(client.verifiedPlaintextWorkspaces.isEmpty)
    }
  }

  func testRustRejectsMissingOrConflictingEncryptedGenesis() throws {
    let dir = makeTempDirectory()
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    try pins.observe("encrypted", mode: .e2ee)
    let backend = RustRuntimeBackend(
      rustRepoURL: dir.appendingPathComponent("repo"), modePins: pins,
      clientFactory: { _ in XCTFail("Unverified workspace must stay closed"); return RuntimeClientProbe() }
    )
    backend.start(workspace: "encrypted", owner: "one", userId: "user", genesisHash: nil)
    XCTAssertEqual(backend.lastErrorCode, "genesis_missing")
    try pins.observe("encrypted", mode: .e2ee, genesis: "known")
    backend.start(workspace: "encrypted", owner: "two", userId: "user", genesisHash: "different")
    XCTAssertEqual(backend.lastErrorCode, "genesis_mismatch")
    XCTAssertEqual(backend.phase, "failed")
    XCTAssertFalse(backend.isStarted)
  }

  // MARK: - Background suspension

  private func startLifecycleRuntime(
    timeout: UInt64 = RuntimeLifecycleCoordinator.defaultSendDrainTimeoutNanoseconds,
    inFlight: @escaping @MainActor () -> Bool
  ) throws -> (DataRuntime, RuntimeClientProbe, MockBackgroundTaskManager, RustRuntimeBackend) {
    let dir = makeTempDirectory()
    let ws = "ws-lifecycle-\(UUID().uuidString)"
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    try pins.observe(ws, mode: .plaintext)
    let client = RuntimeClientProbe()
    let manager = MockBackgroundTaskManager()
    let custody = KeychainKekCustody(installationIdURL: dir.appendingPathComponent("installation_id"), backend: MemoryKekBackend())
    let backend = RustRuntimeBackend(rustRepoURL: dir.appendingPathComponent("rust-repo"), kekCustody: custody,
      modePins: pins, clientFactory: { _ in client }, authTokenProvider: { _ in "tok" })
    let runtime = DataRuntime(localStore: LocalStore(url: dir.appendingPathComponent("catalog.sqlite")),
      backend: backend, modePins: pins, backgroundTaskManager: manager,
      sendDrainTimeoutNanoseconds: timeout, hasInFlightSends: inFlight)
    runtime.start(workspace: ws, owner: "owner-1", userId: "user-1")
    return (runtime, client, manager, backend)
  }

  func testLifecycleWillResignActiveDoesNotSuspendAndNormalBackgroundSuspendsImmediately() throws {
    let (runtime, mockClient, bgManager, rustBackend) = try startLifecycleRuntime { false }
    XCTAssertEqual(runtime.backendKind, .rust)
    XCTAssertTrue(mockClient.started)

    runtime.willResignActive()
    XCTAssertEqual(mockClient.suspendDrainTimeouts, [])
    XCTAssertTrue(bgManager.beganNames.isEmpty)

    runtime.enterBackground()
    XCTAssertEqual(bgManager.beganNames, [RuntimeLifecycleCoordinator.suspendTaskName])
    XCTAssertEqual(mockClient.suspendDrainTimeouts, [4_000])
    XCTAssertEqual(bgManager.endedIds.count, 1)
    XCTAssertEqual(rustBackend.lockCallCount, 0, "Normal background must NOT call E2eeRuntime::lock()")

    runtime.resumeFromBackground()
    runtime.resumeFromBackground()
    XCTAssertEqual(mockClient.resumeCount, 1)

    let contentHandle = ContentStore.shared.put(StoredContent(
      data: Data("temp-preview".utf8),
      kind: "text",
      path: "README.md",
      session: "s-mem",
      mimeType: "text/plain"
    ))
    XCTAssertNotNil(ContentStore.shared.get(contentHandle))
    runtime.handleMemoryWarning()
    XCTAssertEqual(mockClient.trimMemoryCount, 1)
    XCTAssertNil(ContentStore.shared.get(contentHandle))

    runtime.stop()
  }

  func testLifecycleExpirationHandlerCancelsDrainAndForcesSuspendWith500Ms() async throws {
    let (runtime, mockClient, bgManager, _) = try startLifecycleRuntime { true }
    runtime.enterBackground()

    XCTAssertEqual(bgManager.beganNames, [RuntimeLifecycleCoordinator.suspendTaskName])
    XCTAssertEqual(mockClient.suspendDrainTimeouts, [])
    XCTAssertEqual(bgManager.endedIds.count, 0)

    let taskId = try XCTUnwrap(bgManager.latestId)
    bgManager.triggerExpiration(for: taskId)

    XCTAssertEqual(mockClient.suspendDrainTimeouts, [500])
    XCTAssertEqual(bgManager.endedIds, [taskId])

    try await Task.sleep(nanoseconds: 100_000_000)
    XCTAssertEqual(mockClient.suspendDrainTimeouts, [500])
    XCTAssertEqual(bgManager.endedIds, [taskId])
    runtime.stop()
  }

  func testLifecycleWaitsForInFlightSendDrainThenSuspendsWith4000Ms() async throws {
    final class SendState { var active = true }
    let send = SendState()
    let (runtime, mockClient, bgManager, _) = try startLifecycleRuntime(timeout: 2_000_000_000) { send.active }
    runtime.enterBackground()
    XCTAssertEqual(mockClient.suspendDrainTimeouts, [])

    send.active = false
    runtime.notifySendFinished()

    try await waitForBridge { !mockClient.suspendDrainTimeouts.isEmpty }

    XCTAssertEqual(mockClient.suspendDrainTimeouts, [4_000])
    XCTAssertEqual(bgManager.endedIds.count, 1)
    runtime.stop()
  }

  func testReturningDuringDrainCancelsSuspension() throws {
    let (runtime, client, tasks, _) = try startLifecycleRuntime { true }
    defer { runtime.stop() }
    runtime.enterBackground()
    let id = try XCTUnwrap(tasks.latestId)
    runtime.resumeFromBackground()
    runtime.notifySendFinished()
    XCTAssertEqual(tasks.endedIds, [id])
    XCTAssertEqual(runtime.lifecycleCoordinator.currentState, .foreground)
    XCTAssertFalse(runtime.backgrounded)
    XCTAssertTrue(client.suspendDrainTimeouts.isEmpty)
    XCTAssertEqual(client.resumeCount, 0)
  }

  func testStaleOwnerStopDoesNotResetNewOwnerLifecycleOrState() throws {
    let ws2 = "ws-owner-2-\(UUID().uuidString)"
    let (runtime, mockClient, _, _) = try startLifecycleRuntime(timeout: 5_000_000_000) { true }
    try runtime.modePins.observe(ws2, mode: .plaintext)
    let firstGeneration = runtime.generation
    runtime.start(workspace: ws2, owner: "owner-2", userId: "user-1")
    XCTAssertGreaterThan(runtime.generation, firstGeneration)

    runtime.enterBackground()
    XCTAssertTrue(runtime.backgrounded)
    XCTAssertEqual(runtime.lifecycleCoordinator.currentState, .draining)
    XCTAssertTrue(runtime.lifecycleCoordinator.hasActiveSuspendTask)

    runtime.stop(owner: "owner-1")
    runtime.lifecycleCoordinator.resetForStop(owner: "owner-1", generation: firstGeneration)
    XCTAssertEqual(runtime.workspace, ws2)
    XCTAssertEqual(runtime.owner, "owner-2")
    XCTAssertTrue(runtime.backgrounded)
    XCTAssertEqual(runtime.lifecycleCoordinator.currentState, .draining)
    XCTAssertTrue(runtime.lifecycleCoordinator.hasActiveSuspendTask)
    XCTAssertTrue(mockClient.started)

    runtime.resumeFromBackground()
    XCTAssertFalse(runtime.backgrounded)
    XCTAssertEqual(runtime.lifecycleCoordinator.currentState, .foreground)

    runtime.stop(owner: "owner-2")
    XCTAssertNil(runtime.workspace)
    XCTAssertFalse(mockClient.started)
  }

  // MARK: - Storage, locks and command routing

  func testStorageDirectoriesArePrivateAndExcludedFromBackup() throws {
    let dir = makeTempDirectory()

    let defaultRustDir = StorageProtection.rustRepoDirectory()
    XCTAssertTrue(defaultRustDir.path.contains("/Application Support/Lody"))
    XCTAssertTrue(defaultRustDir.path.hasSuffix("/rust-repo"))
    XCTAssertFalse(defaultRustDir.path.contains("group.ai.lody.mobile"))

    let rustRepo = dir.appendingPathComponent("Lody/rust-repo", isDirectory: true)
    try StorageProtection.ensureProtectedDirectory(at: rustRepo)
    XCTAssertTrue(try StorageProtection.isExcludedFromBackup(at: rustRepo))

    let localStoreURL = dir.appendingPathComponent("Lody/catalog.sqlite")
    let localStore = LocalStore(url: localStoreURL)
    try localStore.write("k", "v")
    XCTAssertTrue(try StorageProtection.isExcludedFromBackup(at: localStoreURL.deletingLastPathComponent()))
    XCTAssertTrue(try StorageProtection.isExcludedFromBackup(at: localStoreURL))

    let pinsURL = dir.appendingPathComponent("workspace-modes.json")
    let pins = WorkspaceModePins(file: pinsURL)
    try pins.observe("ws-e2ee-1", mode: .e2ee, genesis: String(repeating: "a", count: 64))
    try pins.observe("ws-plain-1", mode: .plaintext)
    XCTAssertTrue(try StorageProtection.isExcludedFromBackup(at: pinsURL))

    try localStore.clear()
    XCTAssertTrue(pins.allowsRuntime("ws-e2ee-1"))
    XCTAssertFalse(pins.allowsPlaintextOnlyFeature("ws-e2ee-1"))
    XCTAssertTrue(pins.allowsRuntime("ws-plain-1"))
    XCTAssertTrue(pins.allowsPlaintextOnlyFeature("ws-plain-1"))
    XCTAssertFalse(pins.allowsRuntime("ws-unknown-1"))
    XCTAssertFalse(pins.allowsPlaintextOnlyFeature("ws-unknown-1"))
  }

  func testLockTargetsNeverDeleteKeychainKek() throws {
    let dir = makeTempDirectory()

    let backend = MemoryKekBackend()
    let custody = KeychainKekCustody(
      service: "ai.lody.test.d3",
      installationIdURL: dir.appendingPathComponent("installation_id"),
      backend: backend
    )
    _ = try custody.ensureKek(accountId: "user-d3", namespace: "test", keyId: "slot")
    XCTAssertEqual(backend.items.count, 1)

    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    try pins.observe("ws-d3", mode: .e2ee, genesis: String(repeating: "c", count: 64))

    let mockClient = RuntimeClientProbe()
    let rustBackend = RustRuntimeBackend(
      rustRepoURL: dir.appendingPathComponent("rust-repo", isDirectory: true),
      kekCustody: custody,
      modePins: pins,
      clientFactory: { _ in mockClient },
      authTokenProvider: { _ in "tok" }
    )
    let rustRuntime = DataRuntime(
      localStore: LocalStore(url: dir.appendingPathComponent("rust.sqlite")),
      backend: rustBackend,
      modePins: pins
    )

    let id = WorkspaceId("ws-d3")
    let targets: [E2EELockTarget] = [
      .allWorkspaces(.logout), .allWorkspaces(.accountSwitch), .workspace(id, .deviceRevoked),
      .workspace(id, .memberRemoved), .workspace(id, .userExplicitLock), .workspace(id, .ledgerRejected),
    ]
    for target in targets {
      rustRuntime.start(workspace: "ws-d3", owner: "owner-1", userId: "user-d3")
      rustRuntime.lockE2EE(.workspace(WorkspaceId("unrelated"), .memberRemoved))
      XCTAssertTrue(mockClient.started)
      rustRuntime.lockE2EE(target)
      XCTAssertEqual(mockClient.commandActions.last, "lock")
      XCTAssertFalse(mockClient.started)
      XCTAssertEqual(rustBackend.lastLockTarget, target)
    }
    XCTAssertEqual(backend.deleteCallCount, 0, "Logout / lock must NEVER call deleteKek")
    XCTAssertEqual(backend.items.count, 1)
    rustRuntime.stop()
  }

  func testRustRuntimeTypedE2eeCommandsAndMobileE2eeStateMapping() async throws {
    let dir = makeTempDirectory()
    let client = RuntimeClientProbe()
    client.runtimeReplies = [
      "e2eeMachineOffer": #"{"status":"claimed","autoApproved":false}"#,
      "e2eePairApprove": #"{"ok":true,"status":"declined"}"#,
    ]
    let runtime = try startCatalogRuntime(in: dir, client: client)
    defer { runtime.stop() }
    try await waitForBridge { client.commandActions.contains("set_active") }
    let actions = client.commandActions
    let offer = try await runtime.performE2EE(RuntimeContract.Calls.E2eeMachineOffer.self,
      .init(operation: .poll, workspaceId: "ws", offerId: "offer"))
    XCTAssertEqual(offer.autoApproved, false)
    _ = try await runtime.performE2EE(RuntimeContract.Calls.E2eePairApprove.self,
      .init(pairingSessionId: "pair", workspaceId: "ws", approve: false))
    let calls = client.runtimeCalls.filter { $0.method.hasPrefix("e2ee") }
    XCTAssertEqual(calls.map(\.method), ["e2eeMachineOffer", "e2eePairApprove"])
    XCTAssertEqual(DataRuntime.scope(try XCTUnwrap(calls.first).params)?["operation"] as? String, "poll")
    XCTAssertEqual(DataRuntime.scope(try XCTUnwrap(calls.last).params)?["approve"] as? Bool, false)
    XCTAssertEqual(client.commandActions, actions)
    XCTAssertNil(runtime.webView)
  }

  func testBackendDiagnosticsNeverPublishRawMessagesOrInvalidCodes() {
    let backend = RustRuntimeBackend()
    backend.recordBackendError(operation: "token=private", error: MobileClientError.failed(
      code: "https://private.example/path", message: "secret"))
    XCTAssertEqual(backend.lastErrorOperation, "rust_backend")
    XCTAssertEqual(backend.lastErrorCode, "command_failed")
  }

  #if canImport(LodyMobileUniffi)
  func testModernE2eeStateProjection() {
    let states: [(MobileE2eeState, RuntimeContract.E2eeWorkspaceStateKind)] = [
      (.plaintext(workspaceId: "w"), .plaintext),
      (.locked(workspaceId: "w", genesisHash: nil), .locked),
      (.unlocked(workspaceId: "w", genesisHash: "g", epoch: 3, canSealWrites: true,
                 installedEpochs: [3], writeGraceDeadlineMs: nil), .unlocked),
      (.awaitingApproval(workspaceId: "w", channelId: "c"), .awaitingApproval),
      (.awaitingKeys(workspaceId: "w", epoch: 3), .awaitingKeys),
      (.sealingHeld(workspaceId: "w", epoch: 3), .locked),
      (.pendingWipe(workspaceId: "w", wipedReason: "pending"), .revoked),
      (.wiped(workspaceId: "w", wipedReason: "removed"), .revoked),
      (.upgradeRequired(workspaceId: "w", upgradeRequired: "upgrade"), .upgradeRequired),
      (.localDataIncompatible(workspaceId: "w", reason: "incompatible"), .error),
    ]
    for (state, expected) in states {
      XCTAssertEqual(state.runtimeEvent.workspaceId, "w")
      XCTAssertEqual(state.runtimeEvent.state, expected)
    }
    XCTAssertEqual(states[2].0.runtimeEvent.epoch, 3)
    XCTAssertEqual(states[2].0.runtimeEvent.genesisHash, "g")
    XCTAssertEqual(states.last?.0.runtimeEvent.requiresRecovery, true)
  }

  func testAttachmentFunctionsBindWorkspaceAndSession() throws {
    let bytes = Data([0, 255, 17])
    let sealed = try sealEncryptedAttachment(workspaceId: "w", sessionId: "s", kind: "file",
      fileName: "a.bin", mimeType: "application/octet-stream", plaintext: bytes)
    func open(_ workspace: String, _ session: String) throws -> Data {
      try openEncryptedAttachment(workspaceId: workspace, sessionId: session,
        manifestJson: sealed.manifestJson, chunks: sealed.chunks)
    }
    XCTAssertEqual(try open("w", "s"), bytes)
    XCTAssertThrowsError(try open("other", "s"))
    XCTAssertThrowsError(try open("w", "other"))
  }
  #endif

  func testHostPasskeyBridgeEnforces18_4GateAndMainThreadSafety() async throws {
    let blockedOS = HostPasskeyBridge(prfSupported: { false })
    XCTAssertThrowsError(try blockedOS.createCredential(challenge: Data([1]), rpId: "lody.ai", userId: "u")) { err in
      XCTAssertEqual(err as? MobileClientError, .failed(code: "capability_unavailable", message: "e2ee_recovery_prf-unavailable"))
    }

    let valid = HostPasskeyBridge(
      prfSupported: { true },
      registerHandler: { challenge, _, _ in
        .init(id: challenge, userVerified: true, prfEnabled: true, attestation: nil, clientData: Data())
      },
      assertHandler: { challenge, _, _ in
        .init(id: challenge, userHandle: Data(), userVerified: false, prfOutput: nil,
              authenticatorData: Data(), clientData: Data(), signature: Data())
      }
    )
    XCTAssertThrowsError(try valid.createCredential(challenge: Data([1]), rpId: "evil.example", userId: "u")) { err in
      XCTAssertEqual(err as? MobileClientError, .failed(code: "invalid_input", message: "e2ee_passkey_invalid_rp"))
    }
    XCTAssertThrowsError(try valid.createCredential(challenge: Data([1]), rpId: "lody.ai", userId: "u")) { err in
      XCTAssertEqual(err as? MobileClientError, .failed(code: "conflict", message: "passkey_bridge_requires_background_thread"))
    }

    let regOut = try await Task.detached {
      try valid.createCredential(challenge: Data([9]), rpId: "lody.ai", userId: "u")
    }.value
    XCTAssertEqual(regOut.id, Data([9]))
    let assertOut = try await Task.detached {
      try valid.getAssertion(challenge: Data([7]), rpId: "lody.ai", allowCredentialIds: [Data([1])])
    }.value
    XCTAssertFalse(assertOut.userVerified)
  }
}
