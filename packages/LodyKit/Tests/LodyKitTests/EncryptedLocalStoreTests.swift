import Foundation
import LodyCore
import SQLite3
import XCTest
@testable import LodyKit

@MainActor
final class EncryptedLocalStoreTests: XCTestCase {
  final class MemoryKeychain: E2EEKeychain.Backend, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]
    private var refusing = false
    /// As the system does with `errSecMissingEntitlement` or before the first unlock after a restart.
    func refuse(_ value: Bool) { lock.withLock { refusing = value } }
    func read(service: String, account: String) throws -> Data? {
      try lock.withLock {
        if refusing { throw E2EEKeychain.CustodyError.keychainStatus(-34018) }
        return storage[account]
      }
    }
    func write(service: String, account: String, data: Data) throws { lock.withLock { storage[account] = data } }
    func delete(service: String, account: String) throws { lock.withLock { _ = storage.removeValue(forKey: account) } }
    func deleteMatching(service: String, accountPrefix: String?) throws {
      lock.withLock { storage = storage.filter { !$0.key.hasPrefix(accountPrefix ?? "") } }
    }
  }

  private var folder: URL!
  private var workspace = ""
  private var keychain: E2EEKeychain!
  private var vault: WorkspaceCacheVault!
  private var states: E2EESessionStore!
  private var store: LocalStore!
  private var database: URL { folder.appendingPathComponent("catalog.sqlite") }
  private var catalogKey: String { "catalog:user-a:\(workspace)" }

  override func setUp() async throws {
    folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    workspace = "encrypted-\(UUID().uuidString)"
    try WorkspaceModePins.shared.observe(workspace, mode: .e2ee)
    keychain = E2EEKeychain(service: "ai.lody.test.local-store", backend: MemoryKeychain())
    _ = try keychain.getOrCreateKek(accountId: "user-a")
    _ = try keychain.getOrCreateKek(accountId: "user-b")
    relaunch()
  }

  override func tearDown() async throws {
    store = nil
    try? FileManager.default.removeItem(at: folder)
  }

  private func relaunch() {
    vault = WorkspaceCacheVault(keychain: keychain)
    states = E2EESessionStore(pins: .shared, vault: vault)
    store = LocalStore(url: database, vault: vault)
  }

  private func report(_ state: RuntimeContract.E2eeWorkspaceStateKind) {
    states.apply(.init(workspaceId: workspace, state: state))
  }

  private func sql(_ statement: String) {
    var handle: OpaquePointer?
    XCTAssertEqual(sqlite3_open(database.path, &handle), SQLITE_OK)
    XCTAssertEqual(sqlite3_exec(handle, statement, nil, nil, nil), SQLITE_OK)
    sqlite3_close(handle)
  }

  func testOutboxCommitAndDraftRemovalRollbackTogetherAcrossReopen() throws {
    report(.unlocked)
    let draft = OutboxDraft(key: "draft:user-a:\(workspace):s", text: "my first turn")
    let key = OutboxStores.key(user: "user-a", workspace: workspace)
    let turn = OutboxRecord(session: ["id": .string("s")], send: [
      "id": .string("input"), "text": .string(draft.text), "attachments": .array([]),
      "choice": .object([:]), "phase": .string("waiting"),
    ])
    let value = OutboxRecord.encode([turn])
    try store.stageDraft(draft, generation: store.generation)
    sql("""
      CREATE TRIGGER reject_clear BEFORE DELETE ON cache WHEN OLD.key = '\(draft.key)'
      BEGIN SELECT RAISE(ABORT, 'disk full'); END;
      """)
    XCTAssertThrowsError(try store.commit(key, value, generation: store.generation, clearing: draft))
    relaunch()
    report(.unlocked)
    XCTAssertNil(try store.read(key))
    XCTAssertEqual(try store.read(draft.key), draft.text)
    sql("DROP TRIGGER reject_clear")
    XCTAssertFalse(try store.commit(key, value, generation: store.generation + 1, clearing: draft))
    XCTAssertEqual(try store.read(draft.key), draft.text)
    try store.write(draft.key, "my next turn")
    XCTAssertTrue(try store.commit(key, value, generation: store.generation, clearing: draft))
    relaunch()
    report(.unlocked)
    XCTAssertEqual(try store.read(draft.key), "my next turn")
    XCTAssertEqual(OutboxRecord.restore(try store.read(key), awaitingConfirmation: ""), [turn])
    let next = OutboxDraft(key: draft.key, text: "my next turn")
    try store.stageDraft(next, generation: store.generation)
    try store.write(next.key, next.text)
    XCTAssertTrue(try store.commit(key, value, generation: store.generation, clearing: next))
    XCTAssertEqual(try store.read(next.key), next.text, "Identical text retyped after submission is a newer draft")
    try store.stageDraft(next, generation: store.generation)
    XCTAssertTrue(try store.commit(key, value, generation: store.generation, clearing: next))
    relaunch()
    report(.unlocked)
    XCTAssertNil(try store.read(draft.key))
    XCTAssertEqual(OutboxRecord.restore(try store.read(key), awaitingConfirmation: ""), [turn])
  }

  func testSteerVerdictsReopenByExactInputAfterUnlock() async throws {
    report(.unlocked)
    let key = OutboxStores.key(user: "user-a", workspace: workspace)
    func open() async -> OutboxStore {
      let box = OutboxStore(key: key, generation: store.generation, persistence: .stored(in: store), awaitingConfirmation: "pending")
      _ = await box.existingRecord(sessionId: "s", sendId: "turn-0")
      return box
    }
    let box = await open()
    let turns = (0..<10).map { index in
      OutboxRecord(session: ["id": .string("s")], send: [
        "id": .string("turn-\(index)"), "text": .string("private direction \(index)"),
        "attachments": .array([]), "choice": .object([:]), "guide": .bool(true),
        "steerTarget": .string("private-target"), "phase": .string("sending"),
      ])
    }
    for turn in turns { try await box.put(turn).value }
    // One interrupted send, one outstanding application and eight out-of-order receipts.
    let receipts: [OutboxRecord.SteerDelivery] = [.accepted, .rejected, .waiting, .unknown, .accepted, .accepted, .unknown, .waiting, .confirming]
    for index in [8, 1, 5, 0, 7, 6, 4, 3, 2] {
      box.receiveSteer(.init(inputId: turns[index].sendId, targetId: "private-target", delivery: receipts[index]), sessionId: "s")
    }
    await box.flush()
    try assertNotOnDisk("private direction")
    try assertNotOnDisk("private-target")
    relaunch()
    XCTAssertNil(try store.read(key))
    report(.unlocked)
    let restored = await open()
    let records = restored.snapshot.records
    XCTAssertEqual(records.map(\.sendId), turns.map(\.sendId))
    XCTAssertEqual(records.map(\.steerDelivery), [.accepted, .rejected, .waiting, .unknown, .accepted, .accepted, .unknown, .waiting, .unknown, nil])
    XCTAssertEqual(records.last?.typedPhase, .unknown)
    XCTAssertTrue(records.allSatisfy { $0.releasesComposer && $0.steerTarget == "private-target" })
    XCTAssertEqual(records.filter(\.needsSteerInspection).map(\.sendId), ["turn-1", "turn-3", "turn-6", "turn-8", "turn-9"])
  }

  func testQueueTransferSurvivesEncryptedReopenAndFailedReceiptCommit() async throws {
    report(.unlocked)
    let key = OutboxStores.key(user: "user-a", workspace: workspace)
    func open() async -> OutboxStore {
      let box = OutboxStore(key: key, generation: store.generation, persistence: .stored(in: store), awaitingConfirmation: "pending")
      _ = await box.existingRecord(sessionId: "s", sendId: "q")
      return box
    }
    let box = await open()
    let services = OutboxServices(createSession: { _ in throw OutboxError.invalidRecord }, ensureSession: { _ in },
      sendSessionTurn: { _ in XCTFail("Snapshot cannot submit"); throw OutboxError.invalidRecord },
      releaseReserve: { _ in }, alert: { _, _ in })
    let sender = SessionSender(sessionId: "s", store: box, services: services, inflight: OutboxInflight())
    sender.update(.init(userId: "user-a", session: SessionItem(id: "s", title: "Chat", status: "running", machineId: "m")))
    let revision = String(repeating: "c", count: 64)
    let item = QueuedMessageItem(cid: "private-container", revision: revision, id: "q", task: "private queue text",
                                 displayText: "private queue text", editText: "private queue text", paused: true)
    let trigger = """
      CREATE TRIGGER reject_transfer BEFORE INSERT ON cache WHEN NEW.key = '\(key)'
      BEGIN SELECT RAISE(ABORT, 'disk full'); END;
      """
    sql(trigger)
    do {
      _ = try await sender.stageQueueHandoff(item, steerTarget: "target")
      XCTFail("A failed local commit cannot authorize a queue transfer")
    } catch {}
    await box.flush()
    XCTAssertTrue(box.snapshot.records.isEmpty)
    sql("DROP TRIGGER reject_transfer")
    let move = try await sender.stageQueueHandoff(item, steerTarget: "target")
    let staged = try XCTUnwrap(sender.record)
    sql(trigger)
    box.receiveSteer(.init(inputId: staged.sendId, targetId: "target", delivery: .accepted), sessionId: "s")
    move.finish()
    await box.flush()
    XCTAssertEqual(sender.record?.steerDelivery, .accepted)
    XCTAssertEqual(sender.record?.needsQueueRecovery, false)
    try assertNotOnDisk("private queue text")
    try assertNotOnDisk("private-container")
    try assertNotOnDisk(revision)
    relaunch()
    XCTAssertNil(try store.read(key))
    report(.unlocked)
    sql("DROP TRIGGER reject_transfer")
    let restored = await open()
    let pending = try XCTUnwrap(restored.snapshot.records.first)
    XCTAssertEqual(pending, staged)
    XCTAssertTrue(pending.needsQueueRecovery)
    XCTAssertFalse(restored.isMoving(pending.key))
    XCTAssertEqual(pending.recoveryRequest(readOnly: false).queueSourceRevision, revision)
    restored.cacheCommitted(sessionId: "s", users: [pending.sendId], queued: [])
    XCTAssertEqual(restored.snapshot.records, [pending])
    guard case .update(let settled) = pending.applyingReconcileResult(.settled) else { return XCTFail() }
    try await restored.put(settled, replacing: pending).value
    relaunch()
    report(.unlocked)
    XCTAssertTrue(OutboxRecord.restore(try store.read(key), awaitingConfirmation: "pending").isEmpty)
  }

  func testSavingAnotherTurnPreservesAnEarlierFailedWriteWithoutReplayingIt() async throws {
    report(.unlocked)
    let key = OutboxStores.key(user: "user-a", workspace: workspace)
    let box = OutboxStore(key: key, generation: store.generation, persistence: .stored(in: store), awaitingConfirmation: "pending")
    _ = await box.existingRecord(sessionId: "s", sendId: "first")
    let first = OutboxRecord(session: ["id": .string("s")], send: [
      "id": .string("first"), "text": .string("Keep this"), "attachments": .array([]),
      "choice": .object([:]), "phase": .string("waiting"),
    ])
    sql("""
      CREATE TRIGGER reject_save BEFORE INSERT ON cache WHEN NEW.key = '\(key)'
      BEGIN SELECT RAISE(ABORT, 'disk full'); END;
      """)
    if case .success = await box.put(first).result { XCTFail("The first write should fail") }
    XCTAssertEqual(box.snapshot.record(first.key)?.typedPhase, .failed)
    XCTAssertFalse(box.canDispatch(first))
    sql("DROP TRIGGER reject_save")
    var next = first
    next.send["id"] = .string("second")
    next.send["text"] = .string("New text")
    try await box.put(next).value
    relaunch()
    report(.unlocked)
    let saved = OutboxRecord.restore(try store.read(key), awaitingConfirmation: "pending")
    XCTAssertEqual(saved.map(\.sendId), ["first", "second"])
    XCTAssertEqual(saved.map(\.typedPhase), [.failed, .waiting])
    XCTAssertEqual(saved.first?.send["text"], first.send["text"])
  }

  func testMembersAndSessionViewsRequireWorkspaceUnlock() throws {
    let keys = [
      WorkspaceMembers.key(userId: "user-a", workspaceId: workspace),
      #"session-views:["user-a","\#(workspace)"]"#,
    ]
    report(.unlocked)
    for key in keys { try store.write(key, "protected") }
    relaunch()
    for key in keys { XCTAssertNil(try store.read(key)) }
    report(.unlocked)
    for key in keys { XCTAssertEqual(try store.read(key), "protected") }
    try store.removeWorkspace(userId: "user-a", workspaceId: workspace)
    for key in keys { XCTAssertNil(try store.read(key)) }
  }

  func testCachesOpenOnlyWhileUnlocked() throws {
    report(.unlocked)
    let large = String(repeating: "secret catalog ", count: 1000)
    try store.write(catalogKey, large)
    try store.writeTodaySnapshot(Data("secret note".utf8), accountUserId: "user-a", workspaceId: workspace,
                                 ownerUserId: "user-a", date: "2026-12-10", generation: nil)
    func today() throws -> Data? {
      try store.readTodaySnapshot(accountUserId: "user-a", workspaceId: workspace, ownerUserId: "user-a", date: "2026-12-10")
    }
    func dates() throws -> [String] {
      try store.listCachedTodayDates(accountUserId: "user-a", workspaceId: workspace, ownerUserId: "user-a")
    }

    relaunch()
    XCTAssertNil(try store.read(catalogKey))
    XCTAssertNil(try today())
    XCTAssertEqual(try dates(), [])

    report(.unlocked)
    XCTAssertEqual(try store.read(catalogKey), large)
    XCTAssertEqual(try today(), Data("secret note".utf8))
    XCTAssertEqual(try dates(), ["2026-12-10"])

    for state in [RuntimeContract.E2eeWorkspaceStateKind.revoked, .locked, .awaitingKeys, .error] {
      report(state)
      XCTAssertNil(try store.read(catalogKey), state.rawValue)
      XCTAssertNil(try today(), state.rawValue)
    }
  }

  func testNothingReadableReachesTheDisk() throws {
    report(.unlocked)
    let session = #"{"v":1,"entries":[{"id":"e","role":"assistant","items":[{"itemId":"i","type":"text","text":"lighthouse"}]}]}"#
    try store.writeSession(session, userId: "user-a", workspace: workspace, id: "s")
    try store.write("pending-sends:user-a:\(workspace)", #"[{"text":"lighthouse"}]"#)
    XCTAssertEqual(try store.read(#"session:["user-a","\#(workspace)","s"]"#), session)
    XCTAssertEqual(store.proseIndexMutationCount, 0)
    for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
      XCTAssertNil(try Data(contentsOf: file).range(of: Data("lighthouse".utf8)), file.lastPathComponent)
    }
  }

  func testAnotherAccountCannotOpenTheCache() throws {
    report(.unlocked)
    try store.write(catalogKey, "secret")
    let other = "catalog:user-b:\(workspace)"
    XCTAssertNil(try store.read(other))
    sql("INSERT INTO cache SELECT '\(other)', value FROM cache WHERE key = '\(catalogKey)'")
    XCTAssertNil(try store.read(other))
    XCTAssertEqual(try store.read(catalogKey), "secret")
  }

  func testSignOutLeavesNothingToOpen() throws {
    report(.unlocked)
    try store.write(catalogKey, "secret")
    keychain.clearAll()
    XCTAssertNil(try store.read(catalogKey))
    XCTAssertThrowsError(try store.write(catalogKey, "late write"))
    XCTAssertNil(try keychain.existingKek(accountId: "user-a"))

    // A new sign-in has a new key, even if the rows had survived.
    _ = try keychain.getOrCreateKek(accountId: "user-a")
    XCTAssertNil(try store.read(catalogKey))

    try store.write(catalogKey, "new")
    try store.clear()
    XCTAssertNil(try store.read(catalogKey))
    states.clearAll()
    XCTAssertFalse(vault.isUnlocked(workspace))
  }

  func testARefusingKeychainLosesNothing() throws {
    let backend = MemoryKeychain()
    keychain = E2EEKeychain(service: "ai.lody.test.local-store", backend: backend)
    _ = try keychain.getOrCreateKek(accountId: "user-a")
    relaunch()
    report(.unlocked)
    let unsent = OutboxStores.key(user: "user-a", workspace: workspace)
    func writeToday(_ text: String, in workspaceId: String) throws {
      try store.writeTodaySnapshot(Data(text.utf8), accountUserId: "user-a", workspaceId: workspaceId,
                                   ownerUserId: "user-a", date: "2026-12-10", generation: nil)
    }
    func today(in workspaceId: String) throws -> String? {
      try store.readTodaySnapshot(accountUserId: "user-a", workspaceId: workspaceId, ownerUserId: "user-a", date: "2026-12-10")
        .map { String(decoding: $0, as: UTF8.self) }
    }
    try store.write(unsent, "first")
    try writeToday("first", in: workspace)

    // The runtime read the key to unlock the workspace, so a later refusal changes nothing.
    backend.refuse(true)
    XCTAssertEqual(try store.read(unsent), "first")
    XCTAssertEqual(try today(in: workspace), "first")
    try store.write(unsent, "second")
    try writeToday("second", in: workspace)

    // Refused from the start: nothing encrypted is replaced, and a standard workspace works.
    keychain = E2EEKeychain(service: "ai.lody.test.local-store", backend: backend)
    relaunch()
    XCTAssertThrowsError(try store.write(unsent, "lost"))
    XCTAssertThrowsError(try writeToday("lost", in: workspace))
    let standard = "standard-\(UUID().uuidString)"
    try WorkspaceModePins.shared.observe(standard, mode: .plaintext)
    try store.write("catalog:user-a:\(standard)", "catalog")
    XCTAssertEqual(try store.read("catalog:user-a:\(standard)"), "catalog")
    try writeToday("note", in: standard)
    XCTAssertEqual(try today(in: standard), "note")

    backend.refuse(false)
    report(.unlocked)
    XCTAssertEqual(try store.read(unsent), "second")
    XCTAssertEqual(try today(in: workspace), "second")
  }

  func testPlaintextRowsAreNotTrusted() throws {
    report(.unlocked)
    XCTAssertNil(try store.read(catalogKey))
    sql("INSERT INTO cache VALUES ('\(catalogKey)', 'planted')")
    XCTAssertNil(try store.read(catalogKey))
  }

  private var cacheKeys: [String] {
    [
      #"schedules:v1:["user-a","\#(workspace)"]"#, "settings-snapshot:v1:agent-roles:user-a:\(workspace)",
      "remote-settings:user-a:\(workspace):agent",
    ]
  }
  private var textKeys: [String] {
    [
      "draft:user-a:\(workspace):s", "create:user-a:\(workspace)", #"create-draft:v1:["user-a","\#(workspace)"]"#,
      "pending-sends:user-a:\(workspace)",
    ]
  }

  private func assertNotOnDisk(_ text: String, line: UInt = #line) throws {
    for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
      XCTAssertNil(try Data(contentsOf: file).range(of: Data(text.utf8)), file.lastPathComponent, line: line)
    }
  }

  /// Rows as the previous version wrote them, with an overwritten one left in the free pages.
  private func plantOldRows() throws {
    _ = try store.read("account")
    for key in cacheKeys + textKeys {
      sql("INSERT INTO cache VALUES ('\(key)', '\(String(repeating: "lighthouse ", count: 2000))')")
      sql("UPDATE cache SET value = 'lighthouse \(key)' WHERE key = '\(key)'")
    }
  }

  func testSchedulesSettingsAndDraftsAreSealed() throws {
    report(.unlocked)
    for key in cacheKeys + textKeys { try store.write(key, "lighthouse") }
    try assertNotOnDisk("lighthouse")
    for key in cacheKeys + textKeys { XCTAssertEqual(try store.read(key), "lighthouse", key) }

    relaunch()
    for key in cacheKeys + textKeys { XCTAssertNil(try store.read(key), key) }
    report(.unlocked)
    for key in cacheKeys + textKeys { XCTAssertEqual(try store.read(key), "lighthouse", key) }
    report(.revoked)
    for key in cacheKeys + textKeys { XCTAssertNil(try store.read(key), key) }
  }

  func testOldPlaintextRowsAreSealedOrRemoved() throws {
    let standard = "standard-\(UUID().uuidString)"
    try WorkspaceModePins.shared.observe(standard, mode: .plaintext)
    try store.write("draft:user-a:\(standard):s", "kept")
    try store.write("settings-snapshot:v1:agent-roles:user-a:\(standard)", "kept")
    try plantOldRows()

    // Sealing needs only the account key, so it does not wait for the unlock.
    try store.sealOldRows()
    try assertNotOnDisk("lighthouse")
    for key in textKeys { XCTAssertNil(try store.read(key), key) }
    report(.unlocked)
    for key in textKeys { XCTAssertEqual(try store.read(key), "lighthouse \(key)", key) }
    for key in cacheKeys { XCTAssertNil(try store.read(key), key) }
    XCTAssertEqual(try store.read("draft:user-a:\(standard):s"), "kept")
    XCTAssertEqual(try store.read("settings-snapshot:v1:agent-roles:user-a:\(standard)"), "kept")

    try store.sealOldRows()
    for key in textKeys { XCTAssertEqual(try store.read(key), "lighthouse \(key)", key) }
  }

  func testOldDraftsSurviveUntilTheyCanBeSealed() throws {
    try plantOldRows()
    keychain.clearAll()
    try store.sealOldRows()
    for key in textKeys { XCTAssertNil(try store.read(key), "Locked: \(key)") }

    _ = try keychain.getOrCreateKek(accountId: "user-a")
    report(.unlocked)
    for key in textKeys { XCTAssertEqual(try store.read(key), "lighthouse \(key)", "Read before it is sealed: \(key)") }
    try store.sealOldRows()
    try assertNotOnDisk("lighthouse")
    for key in textKeys { XCTAssertEqual(try store.read(key), "lighthouse \(key)", key) }
  }

  func testALockedDraftIsNotReplacedByAnEmptyComposer() async throws {
    let key = textKeys[0]
    report(.unlocked)
    try store.write(key, "unsent")

    relaunch()
    @MainActor final class Shown { var texts: [String] = [] }
    let shown = Shown()
    let draft = StoredDraft(key: key, store: store)
    let restore = draft.restore { shown.texts.append($0) }
    draft.save("")
    try await Task.sleep(nanoseconds: 100_000_000)
    XCTAssertEqual(shown.texts, [])

    report(.unlocked)
    await restore.value
    XCTAssertEqual(shown.texts, ["unsent"])
    XCTAssertEqual(try store.read(key), "unsent")

    draft.save("edited")
    let saved = await store.readWhenUnlocked(key)
    XCTAssertEqual(saved, "edited")
  }

  func testTextTypedWhileLockedSurvivesAKillAndKeepsTheStoredDraft() async throws {
    @MainActor final class Shown { var texts: [String] = [] }
    let key = textKeys[0]
    report(.unlocked)
    try store.write(key, "stored")

    // Two launches end while the workspace is still locked.
    for (index, text) in ["lighthouse one", "lighthouse two"].enumerated() {
      relaunch()
      let draft = StoredDraft(key: key, store: store, now: Date(timeIntervalSince1970: Double(index + 1)))
      draft.save(text)
      LocalStore.queue.sync {}
    }
    try assertNotOnDisk("lighthouse")

    relaunch()
    let shown = Shown()
    let draft = StoredDraft(key: key, store: store)
    let restore = draft.restore { shown.texts.append($0) }
    draft.save("typed now")
    report(.unlocked)
    await restore.value
    LocalStore.queue.sync {}

    let composer = ChatComposerView(frame: CGRect(x: 0, y: 0, width: 390, height: 220))
    composer.setStoredDraft(try XCTUnwrap(shown.texts.first))
    XCTAssertEqual(shown.texts.count, 1)
    XCTAssertEqual(composer.draftSnapshot()["displayText"] as? String, "stored\n\nlighthouse one\n\nlighthouse two")

    // The stored draft also holds what was typed in this launch, and the extra rows are gone.
    let saved = ChatComposerView(frame: CGRect(x: 0, y: 0, width: 390, height: 220))
    saved.setStoredDraft(try XCTUnwrap(store.read(key)))
    XCTAssertEqual(
      saved.draftSnapshot()["displayText"] as? String, "stored\n\nlighthouse one\n\nlighthouse two\n\ntyped now"
    )
    XCTAssertEqual(try store.keys(withPrefix: key), [key])
  }

  func testAStoredDraftGoesBeforeTypedText() {
    let composer = ChatComposerView(frame: CGRect(x: 0, y: 0, width: 390, height: 220))
    composer.setStoredDraft("typed")
    composer.prependStoredDraft("first\nsecond")
    XCTAssertEqual(composer.draftSnapshot()["displayText"] as? String, "first\nsecond\n\ntyped")

    let quote = #"{"v":1,"text":"with quote","quotes":[{"id":"q","text":"quoted","comment":""}]}"#
    composer.prependStoredDraft(quote)
    XCTAssertEqual(composer.draftSnapshot()["displayText"] as? String, "with quote\n\nfirst\nsecond\n\ntyped")
    XCTAssertEqual((composer.draftSnapshot()["quotes"] as? [Any])?.count, 1)
  }

  func testPrependingAStoredDraftNeverSavesAnEmptyComposer() {
    let composer = ChatComposerView(frame: CGRect(x: 0, y: 0, width: 390, height: 220))
    composer.setStoredDraft("typed")
    var saves: [String] = []
    composer.onDraftChange = { saves.append($0) }
    composer.prependStoredDraft("first")
    RunLoop.main.run(until: Date().addingTimeInterval(0.6))
    XCTAssertFalse(saves.contains(""), "an empty composer was saved over the draft")
    XCTAssertEqual(composer.draftSnapshot()["displayText"] as? String, "first\n\ntyped")
  }

  func testUnsentMessagesWaitForTheUnlock() async throws {
    report(.unlocked)
    let key = OutboxStores.key(user: "user-a", workspace: workspace)
    func record(_ id: String) -> OutboxRecord {
      OutboxRecord(session: ["id": .string(id)], send: [
        "id": .string("send-\(id)"), "text": .string("hello"), "phase": .string("waiting"), "attachments": .array([]), "choice": .object([:]),
      ])
    }
    let saved = OutboxRecord.encode([record("first")])
    XCTAssertEqual(OutboxRecord.restore(saved, awaitingConfirmation: "").map(\.sessionId), ["first"])
    try store.write(key, saved)

    relaunch()
    let outbox = OutboxStore(key: key, generation: store.generation, persistence: .stored(in: store), awaitingConfirmation: "")
    let write = outbox.put(record("second"))
    try await Task.sleep(nanoseconds: 100_000_000)
    XCTAssertFalse(outbox.snapshot.ready)

    report(.unlocked)
    try await write.value
    XCTAssertTrue(outbox.snapshot.ready)
    let stored = try store.read(key)
    XCTAssertEqual(OutboxRecord.restore(stored, awaitingConfirmation: "").map(\.sessionId), ["first", "second"])
  }

  func testMissingMembershipClosesOnlyItsOpenContentAndPreservesSealedRows() throws {
    let other = workspace + "-other"
    states.apply(.init(workspaceId: other, state: .unlocked))
    report(.unlocked)
    try store.write(catalogKey, "sealed catalog")
    final class Closures: @unchecked Sendable { var ids: [String] = [] }
    let closed = Closures()
    let observer = NotificationCenter.default.addObserver(forName: .lodyE2EEWorkspaceDidClose, object: states, queue: nil) {
      if let id = $0.userInfo?["workspaceId"] as? String { closed.ids.append(id) }
    }
    defer { NotificationCenter.default.removeObserver(observer) }
    states.clearWorkspace(workspace, closeContent: true)
    states.clearWorkspace(workspace, closeContent: true)
    XCTAssertEqual(closed.ids, [workspace])
    XCTAssertTrue(states.isUnlocked(other))
    XCTAssertNil(try store.read(catalogKey))
    report(.unlocked)
    XCTAssertEqual(try store.read(catalogKey), "sealed catalog")
  }

  func testARefusalClosesAnOpenedWorkspaceOnce() {
    final class Counter: @unchecked Sendable { var value = 0 }
    let closed = Counter()
    let observer = NotificationCenter.default.addObserver(forName: .lodyE2EEWorkspaceDidClose, object: states, queue: nil) { _ in
      closed.value += 1
    }
    defer { NotificationCenter.default.removeObserver(observer) }
    report(.revoked)
    XCTAssertEqual(closed.value, 0, "Nothing was open")

    report(.unlocked)
    report(.awaitingKeys)
    states.apply(.init(workspaceId: workspace, state: .error, reason: "e2ee_network_offline"))
    XCTAssertEqual(closed.value, 0, "A wait keeps the page")
    report(.revoked)
    report(.revoked)
    XCTAssertEqual(closed.value, 1)

    report(.unlocked)
    states.apply(.init(workspaceId: workspace, state: .error, reason: "e2ee_ledger_fork"))
    XCTAssertEqual(closed.value, 2)

    report(.unlocked)
    states.clearWorkspace(workspace)
    report(.revoked)
    XCTAssertEqual(closed.value, 2, "Deletion already leaves the workspace")
  }

  func testDeletingAWorkspaceRemovesOnlyItsRows() throws {
    report(.unlocked)
    let other = workspace + "-2"
    try WorkspaceModePins.shared.observe(other, mode: .e2ee)
    states.apply(.init(workspaceId: other, state: .unlocked))
    func keys(_ id: String) -> [String] {
      [
        "catalog:user-a:\(id)", "pending-sends:user-a:\(id)", "draft:user-a:\(id):s",
        #"session:["user-a","\#(id)","s"]"#, #"creation-roles:v1:["user-a","\#(id)"]"#,
      ]
    }
    func dates(_ id: String) throws -> [String] {
      try store.listCachedTodayDates(accountUserId: "user-a", workspaceId: id, ownerUserId: "user-a")
    }
    for id in [workspace, other] {
      for key in keys(id) { try store.write(key, "saved") }
      try store.writeTodaySnapshot(Data("note".utf8), accountUserId: "user-a", workspaceId: id,
                                   ownerUserId: "user-a", date: "2026-12-10", generation: nil)
    }
    try store.write("account", "saved")

    try store.removeWorkspace(userId: "user-a", workspaceId: workspace)
    for key in keys(workspace) { XCTAssertNil(try store.read(key), key) }
    XCTAssertEqual(try dates(workspace), [])
    for key in keys(other) + ["account"] { XCTAssertEqual(try store.read(key), "saved", key) }
    XCTAssertEqual(try dates(other), ["2026-12-10"])

    // The write cache forgets the removed rows too.
    try store.write(catalogKey, "saved")
    XCTAssertEqual(try store.read(catalogKey), "saved")
  }

  func testGateShowsUnlockingUntilTheRuntimeReports() {
    let unlocking = E2EEGateStateView.unlockingConfiguration()
    XCTAssertTrue(unlocking.loading)
    XCTAssertNil(unlocking.button.title)
    XCTAssertNil(unlocking.secondaryButton.title)

    let gate = E2EEGateStateView()
    gate.applyUnreported(workspaceId: workspace, running: true)
    XCTAssertEqual(gate.accessibilityIdentifier, "e2ee-gate-unlocking")
    gate.applyUnreported(workspaceId: workspace, running: false)
    XCTAssertEqual(gate.accessibilityIdentifier, "e2ee-gate-error")
  }
}
