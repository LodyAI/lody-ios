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
    try? FileManager.default.removeItem(at: OutboxFiles.workingDirectory(database: database))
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
    let entry = OutboxEntry(position: 1, record: turn)
    var change = OutboxChange(previous: nil, next: entry)
    try store.stageDraft(draft, generation: store.generation)
    sql("""
      CREATE TRIGGER reject_clear BEFORE DELETE ON cache WHEN OLD.key = '\(draft.key)'
      BEGIN SELECT RAISE(ABORT, 'disk full'); END;
      """)
    XCTAssertThrowsError(try store.commitOutbox(key, change, generation: store.generation, clearing: draft))
    relaunch()
    report(.unlocked)
    XCTAssertTrue(try store.readOutbox(key).isEmpty)
    XCTAssertEqual(try store.read(draft.key), draft.text)
    sql("DROP TRIGGER reject_clear")
    XCTAssertThrowsError(try store.commitOutbox(key, change, generation: store.generation + 1, clearing: draft))
    XCTAssertEqual(try store.read(draft.key), draft.text)
    try store.write(draft.key, "my next turn")
    XCTAssertNoThrow(try store.commitOutbox(key, change, generation: store.generation, clearing: draft))
    relaunch()
    report(.unlocked)
    XCTAssertEqual(try store.read(draft.key), "my next turn")
    XCTAssertEqual(try store.readOutbox(key).map(\.record), [turn])
    change = OutboxChange(previous: entry, next: entry)
    let next = OutboxDraft(key: draft.key, text: "my next turn")
    try store.stageDraft(next, generation: store.generation)
    try store.write(next.key, next.text)
    XCTAssertNoThrow(try store.commitOutbox(key, change, generation: store.generation, clearing: next))
    XCTAssertEqual(try store.read(next.key), next.text, "Identical text retyped after submission is a newer draft")
    try store.stageDraft(next, generation: store.generation)
    XCTAssertNoThrow(try store.commitOutbox(key, change, generation: store.generation, clearing: next))
    relaunch()
    report(.unlocked)
    XCTAssertNil(try store.read(draft.key))
    XCTAssertEqual(try store.readOutbox(key).map(\.record), [turn])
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
    XCTAssertThrowsError(try store.readOutbox(key))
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
      sendSessionTurn: { _, _ in XCTFail("Snapshot cannot submit"); throw OutboxError.invalidRecord },
      releaseReserve: { _ in }, alert: { _, _ in })
    let sender = SessionSender(sessionId: "s", store: box, services: services, inflight: OutboxInflight())
    sender.update(.init(userId: "user-a", session: SessionItem(id: "s", title: "Chat", status: "running", machineId: "m")))
    let revision = String(repeating: "c", count: 64)
    let item = QueuedMessageItem(cid: "private-container", revision: revision, id: "q", task: "private queue text",
                                 displayText: "private queue text", editText: "private queue text", paused: true)
    let trigger = """
      CREATE TRIGGER reject_transfer BEFORE INSERT ON cache WHEN NEW.key LIKE 'pending-state:user-a:\(workspace):%'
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
    XCTAssertThrowsError(try store.readOutbox(key))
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
    XCTAssertTrue(try store.readOutbox(key).map(\.record).isEmpty)
  }

  func testQueueEditConflictSurvivesReopenWithReferencesAndLocalOriginals() async throws {
    report(.unlocked)
    func editor(_ box: OutboxStore) -> SessionSender {
      let services = OutboxServices(createSession: { _ in throw OutboxError.invalidRecord }, ensureSession: { _ in },
        sendSessionTurn: { _, _ in XCTFail("Editing must not submit"); throw OutboxError.invalidRecord },
        releaseReserve: { _ in }, alert: { _, _ in })
      let sender = SessionSender(sessionId: "s", store: box, services: services, inflight: OutboxInflight())
      sender.update(.init(userId: "user-a", session: SessionItem(id: "s", title: "Chat", status: "running", machineId: "m")))
      return sender
    }
    let box = await openOutbox()
    let sender = editor(box)
    let revision = "qr1:" + String(repeating: "a", count: 64)
    let draft = ChatQueuedDraft(cid: revision, id: "q", text: "v1", keptAttachments: [
      .init(editId: "kept:0", type: "file", fileName: "original.txt", fileId: "original",
            mimeType: "text/plain", sizeBytes: 4, storageSessionId: "s", transport: "r2",
            sha256: String(repeating: "b", count: 64), textPreview: false, uploadedAt: 14),
    ])
    let source = folder.appendingPathComponent("new.txt")
    let bytes = Data("private queue attachment".utf8)
    try bytes.write(to: source)
    let (edit, finish) = try await sender.stageQueueEdit(draft, payload: [
      "userId": "user-a", "text": "private replacement", "retainedIds": ["kept:0"],
      "quotes": [["id": "quote", "text": "new quote"]],
      "attachments": [["id": "new", "name": "new.txt", "kind": "file", "uri": source.absoluteString]],
    ], choice: ["modelId": .string("selected")], role: .string("role"))
    XCTAssertNotEqual(edit.sendId, "q")
    let local = try ChatPendingSend.decodeList(sender.pendingSendJSON)
    let pending = ChatLocalMessages(pending: local, entries: [])
    XCTAssertEqual(pending.localQueue.first?.text, "private replacement")
    XCTAssertTrue(pending.hidesQueueItem(id: "q", cid: revision))
    sender.resolveQueueEdit(edit, state: "gone")
    sender.discardQueued("q", cid: revision)
    box.cacheCommitted(sessionId: "s", users: ["q"], queued: [])
    finish()
    await box.flush()
    XCTAssertTrue(sender.pendingSendJSON.contains("private replacement"))
    try FileManager.default.removeItem(at: source)
    try assertNotOnDisk("private replacement")
    try assertNotOnDisk("private queue attachment")
    relaunch()
    report(.unlocked)
    let reopened = await openOutbox()
    let restored = try XCTUnwrap(reopened.snapshot.record(edit.key))
    XCTAssertTrue(restored.isQueueEdit)
    XCTAssertFalse(restored.queueEditUnconfirmed)
    XCTAssertEqual(restored.typedPhase, .failed)
    XCTAssertEqual(restored.send["editRevision"], .string(revision))
    for field in ["text", "quotes", "choice", "agentRoleId"] {
      XCTAssertEqual(restored.send[field], edit.send[field])
    }
    let json = try JSONEncoder().encode(restored.send["attachments"])
    let attachments = try XCTUnwrap(try JSONSerialization.jsonObject(with: json) as? [[String: Any]])
    let split = try DataRuntime.splitQueueAttachments(attachments, encrypted: false)
    XCTAssertEqual(split.retained.first?["fileId"] as? String, "original")
    XCTAssertNil(split.retained.first?["editId"])
    XCTAssertEqual(split.retained.first?["sha256"] as? String, String(repeating: "b", count: 64))
    XCTAssertEqual(split.retained.first?["transport"] as? String, "r2")
    XCTAssertEqual(split.retained.first?["uploadedAt"] as? Double, 14)
    XCTAssertEqual(split.retained.first?["textPreview"] as? Bool, false)
    var incomplete = try XCTUnwrap(attachments.first?["queued"] as? [String: Any])
    incomplete.removeValue(forKey: "sha256")
    XCTAssertThrowsError(try DataRuntime.splitQueueAttachments([["queued": incomplete]], encrypted: false))
    XCTAssertThrowsError(try DataRuntime.splitQueueAttachments(attachments, encrypted: true))
    let url = try XCTUnwrap((split.local.first?["uri"] as? String).flatMap(URL.init(string:)))
    XCTAssertEqual(try Data(contentsOf: url), bytes)
    defer { try? FileManager.default.removeItem(at: url) }
    let after = editor(reopened)
    after.retry(edit.sendId)
    await reopened.flush()
    XCTAssertEqual(reopened.snapshot.record(edit.key), restored)
    for cid in ["legacy", revision] {
      let source = ChatQueuedDraft(cid: cid, id: "q", text: "first")
      let (saved, done) = try await after.stageQueueEdit(source,
        payload: ["userId": "user-a", "text": "edited", "retainedIds": [String]()], choice: [:], role: nil)
      let nextRevision = "qr1:" + String(repeating: "c", count: 64)
      after.resolveQueueEdit(saved, state: "ok", revision: cid == "legacy" ? nil : nextRevision)
      done()
      await reopened.flush()
      if cid == "legacy" {
        XCTAssertTrue(reopened.snapshot.record(saved.key)?.queueEditUnconfirmed == true)
        try await reopened.remove(saved).value
      } else {
        let pending = try XCTUnwrap(reopened.snapshot.record(saved.key))
        XCTAssertTrue(pending.awaitingTranscript)
        XCTAssertEqual(pending.inputRevision, nextRevision)
        XCTAssertEqual(pending.inputId, "q")
        let page = #"{"v":1,"entries":[],"queuedMessages":[{"cid":"\#(revision)","id":"q","task":"edited","userId":"user-a"}]}"#
        let older = OutboxCacheCoverage(page, turns: [pending])
        reopened.cacheCommitted(sessionId: "s", copies: older.copies)
        XCTAssertEqual(reopened.snapshot.record(saved.key), pending)
        let matching = OutboxCacheCoverage(page.replacingOccurrences(of: revision, with: nextRevision), turns: [pending])
        reopened.cacheCommitted(sessionId: "s", copies: matching.copies)
        XCTAssertNil(reopened.snapshot.record(saved.key))
      }
    }
    let same = ChatQueuedDraft(cid: revision, id: "q", text: "first")
    let (unchanged, finishSave) = try await after.stageQueueEdit(same,
      payload: ["userId": "user-a", "text": "first", "retainedIds": [String]()], choice: [:], role: nil)
    after.resolveQueueEdit(unchanged, state: "ok", revision: revision)
    after.discardQueued("q", cid: revision, preserving: unchanged.key)
    finishSave()
    await reopened.flush()
    let retained = try XCTUnwrap(reopened.snapshot.record(unchanged.key))
    XCTAssertEqual(retained.inputRevision, revision)
    let persisted = #"{"v":1,"entries":[],"queuedMessages":[{"cid":"\#(revision)","id":"q","task":"first","userId":"user-a"}]}"#
    reopened.cacheCommitted(sessionId: "s", copies: OutboxCacheCoverage(persisted, turns: [retained]).copies)
    XCTAssertNil(reopened.snapshot.record(unchanged.key))
    after.sendEditAsNew(restored)
    await reopened.flush()
    let next = try XCTUnwrap(reopened.snapshot.record(edit.key))
    XCTAssertEqual(next.typedPhase, .waiting)
    XCTAssertFalse(next.isQueueEdit)
    XCTAssertEqual(next.send["attachments"], restored.send["attachments"])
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
      CREATE TRIGGER reject_save BEFORE INSERT ON cache WHEN NEW.key LIKE 'pending-state:user-a:\(workspace):%'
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
    await box.flush()
    relaunch()
    report(.unlocked)
    let saved = try store.readOutbox(key).map(\.record)
    XCTAssertEqual(saved.map(\.sendId), ["first", "second"])
    XCTAssertEqual(saved.map(\.typedPhase), [.failed, .waiting])
    XCTAssertEqual(saved.first?.send["text"], first.send["text"])
  }

  private var outboxKey: String { OutboxStores.key(user: "user-a", workspace: workspace) }

  private func openOutbox() async -> OutboxStore {
    let box = OutboxStore(key: outboxKey, generation: store.generation, persistence: .stored(in: store), awaitingConfirmation: "confirm")
    await box.flush()
    return box
  }

  private func input(_ id: String, session: String = "s", text: String = "a message") -> OutboxRecord {
    OutboxRecord(session: ["id": .string(session)], send: [
      "id": .string(id), "text": .string(text), "displayText": .string(text), "attachments": .array([]),
      "choice": .object([:]), "phase": .string("waiting"),
    ])
  }

  func testWorkspaceRemovalFencesOnlyItsOwnPendingSavesAndReceipts() async throws {
    report(.unlocked)
    let registry = OutboxStores(persistence: .stored(in: store)) { "confirm" }
    let other = UUID().uuidString
    try WorkspaceModePins.shared.observe(other, mode: .plaintext)
    let first = try XCTUnwrap(registry.store(user: "user-a", workspace: workspace))
    let second = try XCTUnwrap(registry.store(user: "user-a", workspace: other))
    await first.flush()
    await second.flush()
    let pending = input("turn")
    try await first.put(pending).value
    try await second.put(pending).value
    let stale = first.put(input("after-removal"))
    try store.removeWorkspace(userId: "user-a", workspaceId: workspace)
    if case .success = await stale.result { XCTFail("A queued write reopened the deleted workspace") }
    XCTAssertFalse(first.canDispatch(pending))
    XCTAssertTrue(second.canDispatch(pending))
    XCTAssertNil(registry.existing(user: "user-a", workspace: workspace))
    let replacement = try XCTUnwrap(registry.store(user: "user-a", workspace: workspace))
    await replacement.flush()
    XCTAssertTrue(replacement.snapshot.records.isEmpty)
    try await replacement.put(input("new")).value
    if case .success = await first.put(pending.with(phase: .accepted)).result { XCTFail("Late receipt recreated a turn") }
    XCTAssertEqual(try store.readOutbox(outboxKey).map(\.record.sendId), ["new"])
    try store.clear()
    XCTAssertFalse(second.canDispatch(pending))
    XCTAssertTrue(try store.keys(withPrefix: "pending-").isEmpty)
  }

  func testFailedUpgradePreservesLegacyContentAndOrderWithoutBlockingNewInputs() async throws {
    report(.unlocked)
    let first = input("old")
    let interrupted = input("interrupted").with(phase: .sending)
    let legacy = OutboxRecord.encode([first, interrupted])
    try store.write(outboxKey, legacy)
    sql("""
      CREATE TRIGGER reject_upgrade BEFORE DELETE ON cache WHEN OLD.key = '\(outboxKey)'
      BEGIN SELECT RAISE(ABORT, 'full'); END;
      """)
    let box = await openOutbox()
    let failed = try XCTUnwrap(box.snapshot.record(first.key))
    XCTAssertTrue(failed.localSaveFailed)
    XCTAssertFalse(box.canDispatch(first))
    XCTAssertEqual(box.snapshot.record(interrupted.key)?.typedPhase, .unknown)
    XCTAssertEqual(try store.read(outboxKey), legacy)
    XCTAssertTrue(try store.keys(withPrefix: "pending-input:").isEmpty)
    let other = input("new", session: "other")
    try await box.put(other).value
    XCTAssertTrue(box.canDispatch(other))
    sql("DROP TRIGGER reject_upgrade")
    try await box.put(first, replacing: failed).value
    XCTAssertTrue(box.canDispatch(first))
    relaunch()
    report(.unlocked)
    let restored = await openOutbox()
    XCTAssertNil(try store.read(outboxKey))
    XCTAssertEqual(restored.snapshot.records.map(\.sendId), ["old", "interrupted", "new"])
    XCTAssertEqual(restored.snapshot.record(interrupted.key)?.typedPhase, .unknown)
  }

  func testOwnedRequestRestoresEncryptedAndNeverFallsBackToAnotherSend() async throws {
    report(.unlocked)
    let box = await openOutbox()
    let original = input("first")
    try await box.put(original).value
    let sending = original.with(phase: .sending)
    try await box.put(sending, replacing: original).value
    var prepared = sending
    let request = #"{"command":{"action":"dispatch","inputId":"first","body":{"task":"a message"}}}"#
    prepared.send["ownedRequest"] = .string(request)
    prepared.send["ownedRevision"] = .string("qr1:test")
    try await box.put(prepared, replacing: sending).value
    relaunch()
    report(.unlocked)
    let reopened = await openOutbox()
    let uncertain = try XCTUnwrap(reopened.snapshot.record(original.key))
    XCTAssertTrue(uncertain.needsOwnerReceipt)
    XCTAssertEqual(uncertain.ownedRequest, request)
    XCTAssertEqual(uncertain.ownedRevision, "qr1:test")
    XCTAssertFalse(reopened.canDispatch(uncertain))
    XCTAssertFalse(uncertain.canCopySteer)
    guard case .update(let unresolved) = uncertain.applyingReconcileResult(.deliveryUnknown) else {
      return XCTFail("Missing external submission evidence")
    }
    try await reopened.put(unresolved, replacing: uncertain).value
    reopened.cacheCommitted(sessionId: "s", users: ["first"], queued: [])
    await reopened.flush()
    relaunch()
    report(.unlocked)
    let final = await openOutbox()
    let saved = try XCTUnwrap(final.snapshot.record(original.key))
    XCTAssertFalse(saved.holdsComposer)
    XCTAssertTrue(saved.canCopySteer)
    XCTAssertEqual(saved.recoveryRequest(readOnly: false).readOnly, true)
    XCTAssertEqual(saved.applyingReconcileResult(.accepted), .unchanged)
    XCTAssertEqual(saved.applyingReconcileResult(.notSaved), .unchanged)
    XCTAssertEqual(saved.ownedRequest, request)
    XCTAssertFalse(final.canDispatch(saved))
  }

  func testRollbackWriteCannotTurnAnUnconfirmedSteerIntoALegacySend() async throws {
    report(.unlocked)
    let box = await openOutbox()
    var steer = input("guide", text: "original").with(phase: .sending)
    steer.send["guide"] = .bool(true)
    steer.send["steerTarget"] = .string("assistant-a")
    steer.send["ownedRequest"] = .string(#"{"command":{"action":"dispatch","inputId":"guide","expectedTurnId":"assistant-a","body":{"task":"original"}}}"#)
    steer.send["ownedRevision"] = .string("qr1:guide")
    try await box.put(steer).value

    // The old app sees only its workspace array. Reuse of the ID on
    // rollback must leave both bodies on disk without reissuing either.
    relaunch()
    report(.unlocked)
    XCTAssertNil(try store.read(outboxKey))
    let stale = input("guide", text: "older copy")
    let other = input("next", session: "independent")
    try store.write(outboxKey, OutboxRecord.encode([stale, other]))

    for _ in 0..<2 {
      relaunch()
      report(.unlocked)
      let restored = await openOutbox()
      let saved = try XCTUnwrap(restored.snapshot.record(steer.key))
      XCTAssertEqual(restored.snapshot.records.count, 2)
      XCTAssertEqual(saved.send["text"], .string("original"))
      XCTAssertEqual(saved.typedPhase, .unknown)
      XCTAssertFalse(restored.canDispatch(saved))
      XCTAssertFalse(restored.canDispatch(stale))
      XCTAssertTrue(restored.canDispatch(other))
      let check = saved.recoveryRequest(readOnly: true)
      XCTAssertEqual(check.steerTarget, "assistant-a")
      XCTAssertEqual(check.ownedRequest, steer.ownedRequest)
      XCTAssertEqual(check.ownedRevision, steer.ownedRevision)
      XCTAssertEqual(check.readOnly, true)
      XCTAssertNil(try store.read(outboxKey))
      let retained = try store.keys(withPrefix: "pending-invalid:")
      XCTAssertEqual(retained.count, 1)
      let key = try XCTUnwrap(retained.first)
      let raw = try XCTUnwrap(store.read(key))
      XCTAssertEqual(OutboxRecord.legacy(raw)?.records, [stale])
    }
  }

  func testDuplicateAdmissionCannotReplaceTheBodyOrRewindAnInterruptedSend() async throws {
    report(.unlocked)
    let box = await openOutbox()
    let original = input("same-id")
    let first = box.put(original)
    let duplicate = box.put(original)
    try await first.value
    try await duplicate.value
    let other = input("same-id", text: "different")
    if case .success = await box.put(other).result { XCTFail("Same identity accepted different content") }
    XCTAssertEqual(box.snapshot.records, [original])
    let sending = original.with(phase: .sending)
    try await box.put(sending, replacing: original).value
    relaunch()
    report(.unlocked)
    let restored = await openOutbox()
    if case .success = await restored.put(original).result { XCTFail("Duplicate admission authorized a replay") }
    let uncertain = try XCTUnwrap(restored.snapshot.record(original.key))
    XCTAssertEqual(uncertain.typedPhase, .unknown)
    XCTAssertFalse(restored.canDispatch(uncertain))
    XCTAssertEqual(try store.readOutbox(outboxKey).map(\.record), [sending])
  }

  func testFailedReplacementCannotOrphanThePriorCreationOrClearAnUnrelatedDraft() async throws {
    report(.unlocked)
    let box = await openOutbox()
    var original = input("old").with(phase: .failed)
    original.send["creation"] = .string("configuration")
    try await box.put(original).value
    var edited = input("new", text: "edited")
    edited.send["creation"] = original.send["creation"]
    let unrelated = OutboxDraft(key: "draft:user-a:\(workspace):another", text: "edited")
    try store.stageDraft(unrelated, generation: store.generation)
    if case .success = await box.put(edited, replacing: original, submitted: unrelated).result {
      XCTFail("A draft from another conversation cannot authorize the handoff")
    }
    XCTAssertEqual(try store.read(unrelated.key), unrelated.text)
    XCTAssertEqual(try store.readOutbox(outboxKey).map(\.record), [original])
    let failed = try XCTUnwrap(box.snapshot.record(edited.key))
    XCTAssertTrue(failed.localSaveFailed)
    let draft = OutboxDraft(key: #"create-draft:v1:["user-a","\#(workspace)"]"#, text: "edited")
    try store.stageDraft(draft, generation: store.generation)
    try await box.put(edited, replacing: failed, submitted: draft).value
    XCTAssertNil(try store.read(draft.key))
    XCTAssertEqual(try store.readOutbox(outboxKey).map(\.record), [edited])
  }

  func testLegacyWorkspaceAtTheLimitCanGrowAndProgressNeverRewritesTheBody() async throws {
    report(.unlocked)
    let text = String(repeating: "中", count: 31_000)
    let large = (0..<68).map { input("turn-\($0)", text: text).with(phase: .failed) }
    let legacy = OutboxRecord.encode(Array(large.dropLast()))
    XCTAssertLessThan(legacy.utf8.count, 12 * 1024 * 1024)
    XCTAssertGreaterThan(OutboxRecord.encode(large).utf8.count, 12 * 1024 * 1024)
    try store.write(outboxKey, legacy)
    let box = await openOutbox()
    XCTAssertEqual(box.snapshot.records.map(\.sendId), large.dropLast().map(\.sendId))
    XCTAssertNil(try store.read(outboxKey))
    try await box.put(large[67]).value
    let short = input("other", session: "other", text: "Hi")
    try await box.put(short).value
    XCTAssertTrue(box.canDispatch(short))
    sql("""
      CREATE TRIGGER reject_body BEFORE INSERT ON cache WHEN NEW.key LIKE 'pending-input:%'
      BEGIN SELECT RAISE(ABORT, 'body must stay intact'); END;
      """)
    let marked = short.with(phase: .sending)
    try await box.put(marked, replacing: short).value
    try await box.remove(large[1]).value
    relaunch()
    report(.unlocked)
    let restored = await openOutbox()
    XCTAssertEqual(restored.snapshot.records.map(\.sendId), large.filter { $0 != large[1] }.map(\.sendId) + ["other"])
    XCTAssertEqual(restored.snapshot.record(short.key)?.typedPhase, .unknown)
    XCTAssertEqual(restored.snapshot.record(large[67].key)?.send["text"], .string(text))
  }

  func testOversizedInputKeepsItsDraftAndCannotBlockOtherSessions() async throws {
    report(.unlocked)
    let box = await openOutbox()
    let draft = OutboxDraft(key: "draft:user-a:\(workspace):s", text: "keep me")
    try store.stageDraft(draft, generation: store.generation)
    var oversized = input("large", text: draft.text)
    oversized.send["text"] = .string(String(repeating: "x", count: 12 * 1024 * 1024))
    let rejected = box.put(oversized, submitted: draft)
    XCTAssertEqual(box.snapshot.record(oversized.key), oversized)
    XCTAssertFalse(box.canDispatch(oversized))
    do {
      try await rejected.value
      XCTFail("Unexpected durable admission")
    } catch { XCTAssertEqual(error as? OutboxError, .inputTooLarge) }
    let failed = try XCTUnwrap(box.snapshot.record(oversized.key))
    XCTAssertEqual(failed.typedPhase, .failed)
    XCTAssertEqual(failed.send["text"], oversized.send["text"])
    XCTAssertFalse(box.hasSavedInput(oversized.key))
    let other = input("tiny", session: "independent")
    try await box.put(other).value
    XCTAssertTrue(box.canDispatch(other))
    XCTAssertEqual(box.snapshot.record(oversized.key), failed)
    relaunch()
    report(.unlocked)
    let restored = await openOutbox()
    XCTAssertEqual(restored.snapshot.records, [other])
    XCTAssertEqual(try store.read(draft.key), draft.text)
  }

  func testUnreadableRowsNeverAuthorizeReplayOrBlockOtherInputs() async throws {
    report(.unlocked)
    let box = await openOutbox()
    let first = input("broken")
    try await box.put(first).value
    let badKey = try XCTUnwrap(store.keys(withPrefix: "pending-input:").first)
    var unknown = input("missing-state", session: "older")
    unknown.send["intent"] = .string("guide")
    unknown.send["guide"] = .bool(true)
    unknown.send["steerTarget"] = .string("original-turn")
    try await box.put(unknown).value
    sql("UPDATE cache SET value = X'4C53433100' WHERE key = '\(badKey)'")
    sql("DELETE FROM cache WHERE key LIKE 'pending-state:%'")
    relaunch()
    report(.unlocked)
    let restored = await openOutbox()
    XCTAssertNil(restored.snapshot.record(first.key))
    let interrupted = try XCTUnwrap(restored.snapshot.record(unknown.key))
    XCTAssertEqual(interrupted.typedPhase, .unknown)
    XCTAssertFalse(restored.canDispatch(interrupted))
    XCTAssertTrue(interrupted.tracksSteer)
    let probe = interrupted.recoveryRequest(readOnly: false)
    XCTAssertEqual(probe.readOnly, true)
    XCTAssertEqual(probe.steerTarget, "original-turn")
    XCTAssertEqual(interrupted.applyingReconcileResult(.notSaved), .unchanged)
    XCTAssertEqual(interrupted.applyingReconcileResult(.accepted), .unchanged)
    guard case .update(let observed) = interrupted.applyingReconcileResult(.steerApplied) else {
      return XCTFail("A specific receipt should settle this Steer")
    }
    XCTAssertEqual(observed.steerDelivery, .accepted)
    XCTAssertFalse(observed.missingProgress)
    let new = input("short", session: "other")
    try await restored.put(new).value
    XCTAssertTrue(restored.canDispatch(new))
    XCTAssertTrue(try store.keys(withPrefix: "pending-input:").contains(badKey))
    relaunch()
    report(.unlocked)
    let later = await openOutbox()
    XCTAssertEqual(later.snapshot.record(new.key), new)
    XCTAssertEqual(later.snapshot.record(unknown.key)?.typedPhase, .unknown)
  }

  func testOriginalAttachmentsSurviveTemporaryFileEvictionAndRetireWithTheInput() async throws {
    report(.unlocked)
    let box = await openOutbox()
    var turn = input("file")
    let source = folder.appendingPathComponent("private-original.txt")
    let bytes = Data(String(repeating: "private bytes ", count: 75_000).utf8)
    try bytes.write(to: source)
    turn.send["attachments"] = .array([.object([
      "id": .string("private-id"), "name": .string("private-original.txt"), "kind": .string("file"),
      "uri": .string(source.absoluteString),
    ])])
    try await box.put(turn).value
    XCTAssertGreaterThan(try store.keys(withPrefix: "pending-file:").count, 1)
    try FileManager.default.removeItem(at: source)
    try assertNotOnDisk("private-original")
    try assertNotOnDisk("private bytes")
    relaunch()
    XCTAssertThrowsError(try store.readOutbox(outboxKey))
    report(.unlocked)
    let restored = await openOutbox()
    let recovered = try XCTUnwrap(restored.snapshot.record(turn.key))
    guard case .array(let items)? = recovered.send["attachments"],
          let raw = items.first?.object?["uri"]?.string, let url = URL(string: raw) else { return XCTFail("Lost attachment") }
    defer { try? FileManager.default.removeItem(at: url) }
    XCTAssertNotEqual(url, source)
    XCTAssertEqual(try Data(contentsOf: url), bytes)
    XCTAssertTrue(restored.canDispatch(recovered))
    try Data("replacement".utf8).write(to: url)
    if case .success = await restored.put(recovered.with(phase: .sending), replacing: recovered).result {
      XCTFail("A different file at the same path must not be sent")
    }
    relaunch()
    report(.unlocked)
    let reopened = await openOutbox()
    let current = try XCTUnwrap(reopened.snapshot.record(turn.key))
    XCTAssertTrue(reopened.canDispatch(current))
    XCTAssertEqual(try Data(contentsOf: url), bytes)
    try await reopened.remove(current).value
    XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    for prefix in ["pending-input:", "pending-state:", "pending-file:"] {
      XCTAssertTrue(try store.keys(withPrefix: prefix).isEmpty)
    }
  }

  func testMissingFileRollsBackAllPartsAndNeverSendsOnlyText() async throws {
    report(.unlocked)
    let box = await openOutbox()
    let draft = OutboxDraft(key: "draft:user-a:\(workspace):s", text: "with files")
    try store.stageDraft(draft, generation: store.generation)
    let source = folder.appendingPathComponent("exists.txt")
    try Data("first".utf8).write(to: source)
    var item = input("files", text: draft.text)
    item.send["attachments"] = .array([source, folder.appendingPathComponent("missing.txt")].map { url in
      .object(["id": .string(url.lastPathComponent), "name": .string(url.lastPathComponent),
               "kind": .string("file"), "uri": .string(url.absoluteString)])
    })
    if case .success = await box.put(item, submitted: draft).result { XCTFail("Missing file should fail local admission") }
    XCTAssertFalse(box.canDispatch(item))
    XCTAssertEqual(box.snapshot.record(item.key)?.typedPhase, .failed)
    XCTAssertEqual(box.snapshot.record(item.key)?.send["attachments"], item.send["attachments"])
    XCTAssertEqual(try store.read(draft.key), draft.text)
    XCTAssertTrue(try store.keys(withPrefix: "pending-file:").isEmpty)
    XCTAssertTrue(try store.readOutbox(outboxKey).isEmpty)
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
    XCTAssertThrowsError(try store.readOutbox(key))
    XCTAssertFalse(outbox.snapshot.ready)

    report(.unlocked)
    try await write.value
    XCTAssertTrue(outbox.snapshot.ready)
    XCTAssertNil(try store.read(key))
    XCTAssertEqual(try store.readOutbox(key).map(\.record.sessionId), ["first", "second"])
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
