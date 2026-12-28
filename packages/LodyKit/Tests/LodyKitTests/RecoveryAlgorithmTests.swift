import LodyCore
import UIKit
import XCTest
@testable import LodyKit

final class OutboxRecoveryTests: XCTestCase {
  private func record(_ phase: String) -> OutboxRecord {
    OutboxRecord(session: ["id": .string("session")], send: [
      "id": .string("input-\(phase)"), "text": .string("hello"), "phase": .string(phase),
      "choice": .object([:]), "attachments": .array([]), "creation": .string("payload"),
    ])
  }

  func testInterruptedWritesRequireReconciliationAndNeverReplayCreation() {
    let waiting = record("waiting")
    let creating = record("creating")
    let sending = record("sending").with(phase: .sending, dropCreation: true)
    var malformed = waiting
    malformed.send["attachments"] = nil
    var missingPhase = record("legacy")
    missingPhase.send["phase"] = nil
    let saved = OutboxRecord.encode([waiting, creating, malformed, sending, missingPhase, record("uploaded")])
    let restored = OutboxRecord.restore(saved, awaitingConfirmation: "confirm")
    XCTAssertEqual(restored, [waiting, creating.with(phase: .unknown, reason: "confirm"),
                              sending.with(phase: .unknown, reason: "confirm"),
                              missingPhase.with(phase: .unknown, reason: "confirm"), record("uploaded")])
    XCTAssertEqual(OutboxRecord.restore(OutboxRecord.encode(restored), awaitingConfirmation: "again"), restored)
  }

  func testDuplicateRestoreKeepsLastSavedPhaseWithoutReplayingTheOlderWaitingCopy() {
    let original = record("waiting")
    let latest = original.with(phase: .sending, dropCreation: true)
    let saved = OutboxRecord.encode([original, record("queued"), latest])
    XCTAssertEqual(OutboxRecord.restore(saved, awaitingConfirmation: "confirm"),
                   [latest.with(phase: .unknown, reason: "confirm"), record("queued")])
  }

  func testLegacyReferencesNeedANewTapAndPermanentFailureSurvivesRestart() {
    var legacy = record("waiting")
    legacy.send["literalReferences"] = .bool(true)
    var rejected = record("failed")
    rejected.send["reasonCode"] = .string("project_unavailable")
    let restored = OutboxRecord.restore(OutboxRecord.encode([legacy, rejected]), awaitingConfirmation: "confirm")
    XCTAssertEqual(restored.first, record("waiting").with(phase: .failed, reason: "mention_expansion_failed"))
    XCTAssertEqual(restored.last?.isPermanentCreationFailure, true)
    XCTAssertEqual(restored.last?.creationRejectReason?.isRetryableCreation, false)
  }
}

@MainActor
final class StuckLocalWorkingStateTests: XCTestCase {
  private func memoryStore(initial: [OutboxRecord]) async -> OutboxStore {
    let encoded = OutboxRecord.encode(initial)
    let persistence = OutboxPersistence(
      generation: { 1 },
      read: { _ in encoded },
      write: { _, _, _, _ in }
    )
    let store = OutboxStore(
      key: "outbox:u1:w1",
      generation: 1,
      persistence: persistence,
      awaitingConfirmation: "confirm"
    )
    _ = await store.existingRecord(sessionId: "__ready__", sendId: "__ready__")
    return store
  }

  private func record(
    sessionId: String = "s1",
    sendId: String = "turn-1",
    startedAt: Double,
    acceptedAt: Double? = nil,
    rpcAccepted: Bool? = nil,
    phase: OutboxPhase = .accepted,
    creation: String? = nil
  ) -> OutboxRecord {
    var send: [String: OutboxValue] = [
      "id": .string(sendId),
      "text": .string("合入吧"),
      "phase": .string(phase.rawValue),
      "startedAt": .number(startedAt),
      "choice": .object([:]),
      "attachments": .array([]),
    ]
    if let acceptedAt { send["acceptedAt"] = .number(acceptedAt) }
    if let rpcAccepted { send["rpcAccepted"] = .bool(rpcAccepted) }
    if let creation { send["creation"] = .string(creation) }
    return OutboxRecord(session: ["id": .string(sessionId), "status": .string("idle")], send: send)
  }

  private func makeServices(
    now: Double,
    ensureSession: @escaping @MainActor (String) async throws -> Void = { _ in },
    reconcile: (@MainActor (String, String, Bool, String?) async throws -> RuntimeContract.RetryPendingInputResultState)? = nil,
    releaseReserve: @escaping @MainActor (String) -> Void = { _ in }
  ) -> OutboxServices {
    var inspect: OutboxServices.Reconcile?
    if let reconcile {
      inspect = { params in try await reconcile(params.sessionId, params.inputId, params.readOnly == true, params.steerTarget) }
    }
    return OutboxServices(
      createSession: { _ in .unknown(.init()) },
      ensureSession: ensureSession,
      sendSessionTurn: { _ in .unknown(.init(id: "")) },
      reconcilePendingInput: inspect,
      now: { now },
      releaseReserve: releaseReserve,
      releaseIdleReserve: releaseReserve,
      alert: { _, _ in }
    )
  }

  private func waitUntil(_ store: OutboxStore, predicate: @escaping @MainActor ([OutboxRecord]) -> Bool) async {
    if predicate(store.snapshot.records) { return }
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let previous = store.onChange
      var resumed = false
      store.onChange = {
        previous?()
        guard !resumed, predicate(store.snapshot.records) else { return }
        resumed = true
        store.onChange = previous
        continuation.resume()
      }
    }
  }

  func testOptimisticWorkingWindowBoundariesFallbacksAndTypedTransitions() {
    let sentAt: Double = 1_700_000_000_000
    let acceptedAt = sentAt + 20 * 3_600 * 1_000 // Offline draft dispatched 20 hours later.
    let expectedAuthorTime = ChatAuthors.time(Date(timeIntervalSince1970: sentAt / 1000).ISO8601Format())

    // Anchor prefers acceptedAt over startedAt for both expiry and displayed work duration (never shows offline wait as work time).
    let pending = ChatPendingSend(
      id: "turn-1",
      text: "合入吧",
      attachments: [],
      status: "Waiting",
      startedAt: sentAt,
      acceptedAt: acceptedAt,
      phase: "accepted",
      rpcAccepted: nil
    )
    XCTAssertFalse(pending.isOptimisticallyWorking(now: acceptedAt - 1))
    let beforeExpiry = pending.rows(entries: [], now: acceptedAt + 5_000)
    let durationRow = beforeExpiry.first { $0.kind == "duration" && $0.running }
    XCTAssertNotNil(durationRow)
    XCTAssertEqual(durationRow?.workDurationMs, 5_000)
    XCTAssertEqual(beforeExpiry.first?.readState, "seen")
    XCTAssertEqual(beforeExpiry.first?.authorTime, expectedAuthorTime)

    let atExpiry = pending.rows(entries: [], now: acceptedAt + 30_000)
    XCTAssertFalse(atExpiry.contains { $0.kind == "duration" })
    XCTAssertTrue(atExpiry.contains { $0.kind == "delivery" })
    XCTAssertEqual(atExpiry.first?.readState, "sent")
    XCTAssertEqual(atExpiry.first?.authorTime, expectedAuthorTime)

    // Legacy record without acceptedAt falls back to startedAt; non-finite / nil anchors fail closed.
    let legacy = record(startedAt: sentAt)
    XCTAssertFalse(legacy.isOptimisticallyWorking(now: sentAt - 1))
    XCTAssertTrue(legacy.isOptimisticallyWorking(now: sentAt + 29_999))
    XCTAssertFalse(legacy.isOptimisticallyWorking(now: sentAt + 30_000))
    XCTAssertNil(ChatPendingSend.optimisticWorkingDeadline(phase: "accepted", rpcAccepted: nil, acceptedAt: .nan, startedAt: nil))
    XCTAssertFalse(record(startedAt: sentAt, rpcAccepted: false).isOptimisticallyWorking(now: sentAt + 1_000))
    XCTAssertFalse(record(startedAt: sentAt, phase: .uploaded).isOptimisticallyWorking(now: sentAt + 1_000))
    XCTAssertFalse(record(startedAt: sentAt, phase: .queued).isOptimisticallyWorking(now: sentAt + 1_000))
    XCTAssertFalse(record(startedAt: sentAt, creation: "{}").isOptimisticallyWorking(now: sentAt + 1_000))

    // Unified reconcile outcome mapping enforces acceptedAt/rpcAccepted cleanup across all outcomes.
    let rpcAcked = legacy.accepting(.rpcConfirmed(at: acceptedAt))
    XCTAssertEqual(rpcAcked.acceptedAtMs, acceptedAt)
    XCTAssertEqual(rpcAcked.applyingReconcileResult(.settled), .update(rpcAcked.awaitingTranscriptEntry()))
    XCTAssertEqual(rpcAcked.applyingReconcileResult(.pending), .unchanged)
    if case .update(let accepted) = rpcAcked.applyingReconcileResult(.accepted) {
      XCTAssertEqual(accepted.typedPhase, .accepted)
      XCTAssertFalse(accepted.isRpcAccepted)
      XCTAssertNil(accepted.acceptedAtMs)
    } else {
      XCTFail("Expected .update for .accepted")
    }
    if case .update(let queued) = rpcAcked.applyingReconcileResult(.queued) {
      XCTAssertEqual(queued.typedPhase, .queued)
      XCTAssertNil(queued.acceptedAtMs)
    } else {
      XCTFail("Expected .update for .queued")
    }
    if case .update(let notSaved) = rpcAcked.applyingReconcileResult(.notSaved) {
      XCTAssertEqual(notSaved.typedPhase, .failed)
      XCTAssertEqual(notSaved.send["reason"]?.string, "not_saved")
      XCTAssertNil(notSaved.acceptedAtMs)
    } else {
      XCTFail("Expected .update for .notSaved")
    }
    if case .update(let terminal) = rpcAcked.applyingReconcileResult(.terminal, replacementId: "fresh-id") {
      XCTAssertEqual(terminal.typedPhase, .failed)
      XCTAssertEqual(terminal.sendId, "fresh-id")
      XCTAssertNil(terminal.acceptedAtMs)
    } else {
      XCTFail("Expected .update for .terminal")
    }
  }

  func testArchivedRecoveryKeepsOriginalUntilUnarchivedWithoutOpeningHistory() async {
    let store = await memoryStore(initial: [
      record(sessionId: "old", startedAt: 1, phase: .unknown),
      record(sessionId: "active", sendId: "turn-2", startedAt: 2, phase: .uploaded),
    ])
    var probes: [String] = []
    var services = makeServices(
      now: 100, ensureSession: { _ in XCTFail("unexpected reserve") },
      reconcile: { _, _, _, _ in XCTFail("unexpected foreground recovery"); return .pending }
    )
    services.probeBackgroundInput = { request in
      probes.append(request.sessionId + "/" + request.inputId)
      return .settled
    }
    let dispatcher = OutboxDispatcher(services: services, inflight: OutboxInflight()) { $0 }
    var inputs = OutboxDispatcher.Inputs(userId: "u1", connected: true,
      sessionWatermarks: ["old": .init(archived: true)])
    dispatcher.update(store: store, inputs: inputs)
    await waitUntil(store) { $0.first { $0.sessionId == "active" }?.awaitingTranscript == true }
    XCTAssertEqual(probes, ["active/turn-2"])
    XCTAssertEqual(store.snapshot.records.count, 2)
    XCTAssertEqual(store.snapshot.records.first { $0.sessionId == "old" }?.sendId, "turn-1")
    XCTAssertEqual(store.snapshot.records.first { $0.sessionId == "old" }?.typedPhase, .unknown)
    inputs.sessionWatermarks["old"]?.archived = false
    dispatcher.update(store: store, inputs: inputs)
    await waitUntil(store) { $0.count == 2 && $0.allSatisfy(\.awaitingTranscript) }
    XCTAssertEqual(probes, ["active/turn-2", "old/turn-1"])
  }

  func testBackgroundRecoveryRechecksRecordAfterReserve() async {
    let store = await memoryStore(initial: [record(startedAt: 1, phase: .unknown)])
    let released = expectation(description: "release after record removal")
    let services = makeServices(
      now: 100,
      ensureSession: { id in
        let turn = try XCTUnwrap(store.snapshot.records.first { $0.sessionId == id })
        _ = await store.remove(turn).result
      },
      reconcile: { _, _, _, _ in XCTFail("Record already removed"); return .pending },
      releaseReserve: { _ in released.fulfill() }
    )
    let dispatcher = OutboxDispatcher(services: services, inflight: OutboxInflight()) { $0 }
    dispatcher.update(store: store, inputs: .init(userId: "u1", connected: true))
    await fulfillment(of: [released], timeout: 3)
    withExtendedLifetime(dispatcher) {}
  }

  func testOutboxDiagnosticsCorrelatePhasesWithoutLoggingUserContent() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let diagnostics = DiagnosticsStore(directory: directory, process: .app)
    let persistence = OutboxPersistence.stored(in: LocalStore(url: directory.appending(path: "test.sqlite")), diagnostics: diagnostics)
    var turn = record(sessionId: "private-session", sendId: "private-input", startedAt: 1)
    turn.send["text"] = .string("private-body")
    turn.send["reason"] = .string("private-failure")
    let phases = ["saved", "steer_confirming", "steer_accepted", "steer_waiting", "steer_rejected",
                  "steer_unknown", "awaiting_history", "handoff"]
    for phase in phases { persistence.trace(turn, phase) }
    diagnostics.flush()
    let url = try diagnostics.export(since: 3600)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let report = try String(contentsOf: url, encoding: .utf8)
    XCTAssertFalse(report.contains("private-"))
    let metadata = try report.split(separator: "\n").filter { $0.hasPrefix("{") }.map {
      let item = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
      return try XCTUnwrap(item["fields"] as? [String: String])
    }
    XCTAssertEqual(Set(metadata.compactMap { $0["outboxPhase"] }), Set(phases))
    XCTAssertEqual(Set(metadata.compactMap { $0["turn"] }), [DiagnosticsStore.correlation(turn.sendId)])
    XCTAssertEqual(Set(metadata.compactMap { $0["session"] }), [DiagnosticsStore.correlation(turn.sessionId)])
  }

  func testConsecutiveGuidesKeepOrderAndExactIdentityAcrossReopen() async throws {
    let store = await memoryStore(initial: [])
    var turns = (0..<10).map { record(sendId: "guide-\($0)", startedAt: 1000, phase: .uploaded) }
    for index in turns.indices {
      turns[index].send["guide"] = .bool(true)
      turns[index].send["text"] = .string("direction \(index)")
      try await store.put(turns[index]).value
    }
    try await store.put(turns[3].accepting(.unconfirmed)).value
    let reopened = await memoryStore(initial: store.snapshot.records)
    XCTAssertEqual(reopened.snapshot.records.map(\.sendId), turns.map(\.sendId))
    let page = SessionSender(sessionId: "s1", store: reopened, services: makeServices(now: 1000), inflight: OutboxInflight())
    let pending = try ChatPendingSend.decodeList(page.pendingSendJSON)
    XCTAssertEqual(pending.map(\.id), turns.map(\.sendId))
    XCTAssertEqual(pending.filter { $0.primary == true }.map(\.id), ["guide-9"])
    let rows = ChatLocalMessages(pending: pending, entries: []).rows(merging: [], now: 1_001)
    XCTAssertEqual(rows.filter { $0.kind == "user" }.map(\.text), (0..<10).map { "direction \($0)" })
    page.discardMatching("guide-2")
    XCTAssertEqual(reopened.snapshot.records.map(\.sendId), turns.map(\.sendId).filter { $0 != "guide-2" })
  }

  func testLateReplyAndIncompleteHistoryNeverReplaceOrDuplicateLocalBodies() throws {
    let turns = ["a", "b"].map {
      ChatPendingSend(id: $0, text: "local \($0)", attachments: [], status: "Syncing", phase: "accepted", awaitingTranscript: true, rpcAccepted: false)
    }
    let reply = try JSONDecoder().decode(ChatEntry.self, from: Data(
      #"{"id":"r","role":"assistant","status":"done","finished":true,"userTurnId":"a","items":[]}"#.utf8))
    let b = try JSONDecoder().decode(ChatEntry.self, from: Data(
      #"{"id":"b","role":"user","status":"done","finished":true,"items":[{"itemId":"t","type":"text","text":"history b"}]}"#.utf8))
    let a = try JSONDecoder().decode(ChatEntry.self, from: Data(
      #"{"id":"a","role":"user","status":"done","finished":true,"items":[{"itemId":"t","type":"text","text":"history a"}]}"#.utf8))
    var empty = a
    empty.items = []
    let response = ChatRow(id: "r:t", entryID: "r", kind: "text", text: "reply")
    let first = ChatRow(id: "a:user", entryID: "a", kind: "user", text: "history a")
    let second = ChatRow(id: "b:user", entryID: "b", kind: "user", text: "history b")
    func visible(_ entries: [ChatEntry], _ history: [ChatRow]) -> [String] {
      let projection = ChatLocalMessages(pending: turns, entries: entries)
      let rows = projection.rows(merging: history, now: 1_000)
      XCTAssertEqual(Set(rows.map(\.id)).count, rows.count)
      return rows.filter { $0.kind == "user" || $0.kind == "text" }.map(\.text)
    }
    XCTAssertEqual(visible([], []), ["local a", "local b"])
    XCTAssertEqual(visible([b], [second]), ["local a", "history b"])
    XCTAssertEqual(visible([empty, reply, b], [response, second]), ["local a", "reply", "history b"])
    XCTAssertEqual(visible([a, reply, b], [first, response, second]), ["history a", "reply", "history b"])
    XCTAssertEqual(visible([reply], [response]), ["local a", "reply", "local b"])
  }

  func testCacheCoverageRequiresRenderableUserBodiesAndDistinguishesQueueProof() async throws {
    let a = record(sendId: "a", startedAt: 1)
    let b = record(sendId: "b", startedAt: 2, phase: .sending)
    var photo = record(sendId: "photo", startedAt: 3)
    photo.send["attachments"] = .array([.object(["id": .string("upload")])])
    let turns = [a, b, photo]
    let page = #"""
    {"v":1,"entries":[
      {"id":"r","role":"assistant","status":"done","finished":true,"userTurnId":"a","items":[]},
      {"id":"a","role":"user","status":"done","finished":true,"items":[]},
      {"id":"photo","role":"user","status":"done","finished":true,"items":[{"type":"text","itemId":"t","text":"caption"}]}
    ],"queuedMessages":[{"cid":"q","id":"b","task":"draft"}]}
    """#
    let proof = OutboxCacheCoverage(page, turns: turns)
    XCTAssertTrue(proof.users.isEmpty)
    XCTAssertEqual(proof.queued, ["b"])
    let store = await memoryStore(initial: turns)
    store.cacheCommitted(sessionId: "s1", users: proof.users, queued: proof.queued)
    try await store.put(a.awaitingTranscriptEntry()).value
    try await store.put(b.markingQueued()).value
    try await store.put(photo.awaitingTranscriptEntry()).value
    XCTAssertEqual(store.snapshot.records.map(\.sendId), ["a", "photo"])
    let valid = #"{"v":1,"entries":[{"id":"a","role":"user","status":"done","finished":true,"items":[{"itemId":"t","type":"text","text":"history"}]}]}"#
    let committed = OutboxCacheCoverage(valid, turns: turns)
    XCTAssertEqual(committed.users, ["a"])
    store.cacheCommitted(sessionId: "s1", users: committed.users, queued: committed.queued)
    XCTAssertEqual(store.snapshot.records.map(\.sendId), ["photo"])
    XCTAssertTrue(OutboxCacheCoverage("{}", turns: turns).users.isEmpty)
  }

  func testNewCacheWriteInvalidatesOldBodyProofUntilTheNextCommit() async throws {
    let a = record(sendId: "a", startedAt: 1)
    let store = await memoryStore(initial: [a])
    store.cacheCommitted(sessionId: "s1", users: ["a"], queued: [])
    store.cacheWillChange(sessionId: "s1")
    try await store.put(a.awaitingTranscriptEntry(), replacing: a).value
    store.cacheCommitted(sessionId: "s1", users: [], queued: [])
    XCTAssertEqual(store.snapshot.records, [a.awaitingTranscriptEntry()])
    store.cacheCommitted(sessionId: "s1", users: ["a"], queued: [])
    XCTAssertTrue(store.snapshot.records.isEmpty)
  }

  func testIncompleteQuotedHistoryCannotTakeOverLocalMessage() {
    var quoted = record(sendId: "q", startedAt: 1)
    quoted.send["quotes"] = .array([.object(["id": .string("quoted"), "text": .string("source")])])
    let partial = #"{"v":1,"entries":[{"id":"q","role":"user","status":"handled","finished":true,"items":[{"itemId":"t","type":"text","text":"caption"}]}]}"#
    let complete = #"{"v":1,"entries":[{"id":"q","role":"user","status":"handled","finished":true,"items":[{"itemId":"t","type":"text","text":"caption\n\nsource","references":[{"start":9,"end":15,"kind":"message_quote","quote":"source"}]}]}]}"#
    XCTAssertTrue(OutboxCacheCoverage(partial, turns: [quoted]).users.isEmpty)
    XCTAssertEqual(OutboxCacheCoverage(complete, turns: [quoted]).users, ["q"])
  }

  func testQueueSteerBridgeSurvivesEmptyWindowsAndNeverDispatchesAfterReopen() async throws {
    for paused in [false, true] {
      let id = paused ? "queue-resend:a" : "a"
      let original = record(sendId: "a", startedAt: 1).markingQueued()
      let store = await memoryStore(initial: paused ? [] : [original])
      let sender = SessionSender(sessionId: "s1", store: store, services: makeServices(now: 5), inflight: OutboxInflight())
      sender.update(.init(userId: "u", session: SessionItem(id: "s1", title: "Chat", status: "running", machineId: "m")))
      let item = QueuedMessageItem(
        cid: "row", id: "a", task: "step", displayText: "step", editText: "step",
        quotes: [.init(id: "quote", text: "source")],
        attachments: [.init(editId: "kept:0", type: "file", fileName: "doc", fileId: "file")], paused: paused
      )
      let move = try await sender.stageQueueHandoff(item, steerTarget: "assistant-1")
      defer { move.finish() }
      XCTAssertEqual(store.snapshot.records.map(\.sendId), [id])
      XCTAssertEqual(sender.record?.send["steerTarget"], .string("assistant-1"))
      XCTAssertTrue(sender.canSend)
      // The last queue snapshot may be written *after* the control request began.
      store.cacheCommitted(sessionId: "s1", users: [], queued: ["a"])
      let reopened = await memoryStore(initial: store.snapshot.records)
      let next = SessionSender(sessionId: "s1", store: reopened, services: makeServices(now: 7), inflight: OutboxInflight())
      let turns = try ChatPendingSend.decodeList(next.pendingSendJSON)
      XCTAssertEqual(turns.map(\.id), [id])
      XCTAssertTrue(try XCTUnwrap(next.record).awaitingTranscript)
      let queued = ChatLocalMessages(pending: turns, entries: [], queuedIDs: ["a"])
      XCTAssertTrue(queued.rows(merging: [], now: 7).isEmpty)
      XCTAssertTrue(queued.hiddenQueueIDs.isEmpty)
      // Both mq and the Roost history window are empty, including at applied.
      let gap = ChatLocalMessages(pending: turns, entries: [], queuedIDs: [])
      let rows = gap.rows(merging: [], now: 8)
      XCTAssertEqual(rows.first?.attachments.first?.fileName, "doc")
      XCTAssertEqual(rows.filter { $0.kind == "user" }.map(\.text), ["step\n\nsource"])
      XCTAssertEqual(rows.first { $0.kind == "user" }?.references.first?.quote, "source")
      XCTAssertTrue(gap.localQueue.isEmpty)
      reopened.cacheCommitted(sessionId: "s1", users: ["other"], queued: [])
      XCTAssertNotNil(next.record)
      reopened.cacheCommitted(sessionId: "s1", users: [id], queued: [])
      let stillInspecting = try XCTUnwrap(next.record)
      XCTAssertTrue(stillInspecting.needsQueueRecovery, "A cached body alone cannot prove the queue write")
      guard case .update(let done) = stillInspecting.applyingReconcileResult(.settled) else { return XCTFail() }
      try await reopened.put(done, replacing: stillInspecting).value
      XCTAssertNil(next.record)
    }
  }

  func testPausedQueueRecoveryReturnsToTheOriginalIDWithoutTakingTheComposer() async throws {
    let store = await memoryStore(initial: [])
    let inflight = OutboxInflight()
    let session = SessionItem(id: "s1", title: "Chat", status: "running", machineId: "m1")
    let item = QueuedMessageItem(cid: "container", revision: String(repeating: "a", count: 64), id: "draft",
                                 task: "pause", displayText: "pause", editText: "pause", paused: true)
    var services = makeServices(now: 12)
    services.sendSessionTurn = { _ in XCTFail("A queue snapshot cannot send"); throw OutboxError.invalidRecord }
    services.reconcilePendingInput = { request in
      XCTAssertFalse(inflight.contains("s1"))
      XCTAssertTrue(inflight.isInspecting("s1"))
      XCTAssertEqual(request.inputId, "queue-resend:draft")
      XCTAssertEqual(request.queueSourceId, item.id)
      XCTAssertEqual(request.queueSourceCid, item.cid)
      XCTAssertEqual(request.queueSourceRevision, item.revision)
      XCTAssertEqual(request.steerTarget, "target")
      XCTAssertNotEqual(request.readOnly, true)
      return .queued
    }
    let sender = SessionSender(sessionId: "s1", store: store, services: services, inflight: inflight)
    let inputs = SessionSender.Inputs(userId: "u", connected: true, session: session, context: OutboxForeground(live: true))
    sender.update(inputs)
    store.onChange = { [weak sender] in sender?.update(inputs) }
    let move = try await sender.stageQueueHandoff(item, steerTarget: "target")
    let staged = try XCTUnwrap(sender.record)
    XCTAssertTrue(store.isMoving(staged.key))
    XCTAssertTrue(sender.canSend)
    var payload: [String: Any] = [:]
    move.bind(&payload)
    XCTAssertEqual(payload["queueSourceCid"] as? String, item.cid)
    XCTAssertEqual(payload["queueSourceRevision"] as? String, item.revision)
    XCTAssertEqual(staged.applyingReconcileResult(.notSaved), .unchanged)
    move.finish()
    await waitUntil(store) { $0.first?.typedPhase == .queued }
    let returned = try XCTUnwrap(sender.record)
    XCTAssertEqual(returned.sendId, item.id)
    XCTAssertEqual(returned.send["text"], .string("pause"))
    XCTAssertTrue(returned.awaitingTranscript)
    XCTAssertFalse(returned.needsQueueRecovery)
    XCTAssertTrue(sender.canSend)
    store.cacheCommitted(sessionId: "s1", users: [], queued: [item.id])
    XCTAssertNil(sender.record)
  }

  func testStalledHandoffCanBeCheckedOrRemovedAfterAReplyWithoutSendingItAgain() async throws {
    for guide in [false, true] {
      let store = await memoryStore(initial: [])
      let session = SessionItem(id: "s1", title: "Chat", status: "running", machineId: "m1")
      var services = makeServices(now: 12)
      services.sleep = { _ in }
      services.sendSessionTurn = { _ in XCTFail("A queue snapshot cannot send"); throw OutboxError.invalidRecord }
      services.reconcilePendingInput = { _ in .pending }
      let sender = SessionSender(sessionId: "s1", store: store, services: services, inflight: OutboxInflight())
      let inputs = SessionSender.Inputs(userId: "u", connected: true, session: session, context: OutboxForeground(live: true))
      sender.update(inputs)
      store.onChange = { [weak sender] in sender?.update(inputs) }
      let item = QueuedMessageItem(cid: "container", id: "draft", task: "step", displayText: "step", editText: "step")
      let move = try await sender.stageQueueHandoff(item, steerTarget: guide ? "target" : nil)
      store.cacheCommitted(sessionId: "s1", users: ["draft"], queued: [])
      move.finish()
      await waitUntil(store) { $0.first?.handoffBlocked == true }
      let blocked = try XCTUnwrap(sender.record)
      XCTAssertTrue(sender.canSend)
      XCTAssertFalse(blocked.canCopySteer)
      let pending = try ChatPendingSend.decodeList(sender.pendingSendJSON)
      XCTAssertEqual(pending.first?.isRecoverable, true)
      let entries = try JSONDecoder().decode([ChatEntry].self, from: Data("""
        [{"id":"draft","role":"user","status":"handled","finished":true,"items":[{"itemId":"t","type":"text","text":"step"}]},
         {"id":"reply","role":"assistant","userTurnId":"draft","status":"done","finished":true,"items":[]}]
        """.utf8))
      let rows = ChatLocalMessages(pending: pending, entries: entries).rows(merging: [
        ChatRow(id: "draft:user", entryID: "draft", kind: "user", text: "step"),
        ChatRow(id: "draft:delivery", entryID: "draft", kind: "delivery", text: "stale"),
        ChatRow(id: "reply:t", entryID: "reply", kind: "text", text: "reply"),
      ], now: 12)
      XCTAssertEqual(rows.map(\.id), ["draft:user", "draft:delivery", "reply:t"])
      XCTAssertTrue(rows[1].actionable)
      try await sender.applyReconcileResult(.notSaved, for: "draft")
      XCTAssertEqual(sender.record, blocked)
      if guide {
        try await sender.applyReconcileResult(.settled, for: "draft")
      } else {
        try await sender.discardPending("draft")
      }
      XCTAssertNil(sender.record)
      XCTAssertTrue(sender.canSend)
    }
  }

  func testInterruptedSteerFallbackKeepsItsMissingDispatchAcrossASecondRestart() async throws {
    for queued in [false, true] {
      let interrupted = guide("direction", phase: .sending)
      let reopened = await memoryStore(initial: [interrupted])
      let original = try XCTUnwrap(reopened.snapshot.records.first)
      XCTAssertEqual(original.typedPhase, .unknown)
      XCTAssertEqual(original.recoveryRequest(readOnly: true).steerTarget, "assistant-1")
      let observed: RuntimeContract.RetryPendingInputResultState = queued ? .queued : .accepted
      guard case .update(let routed) = original.applyingReconcileResult(observed) else { return XCTFail() }
      XCTAssertEqual(routed.send["route"], .string(queued ? "queue" : "direct"))
      XCTAssertFalse(routed.isGuide)
      XCTAssertTrue(routed.releasesComposer)
      XCTAssertTrue(routed.needsHandoffRecovery)
      try await reopened.put(routed, replacing: original).value
      reopened.cacheCommitted(sessionId: "s1", users: queued ? [] : ["direction"], queued: queued ? ["direction"] : [])
      XCTAssertEqual(reopened.snapshot.record(routed.key), routed)
      let restored = await memoryStore(initial: reopened.snapshot.records)
      let inflight = OutboxInflight()
      var services = makeServices(now: 24)
      services.sendSessionTurn = { _ in XCTFail("The original turn has already been written"); throw OutboxError.invalidRecord }
      services.reconcilePendingInput = { request in
        XCTAssertEqual(request.inputId, "direction")
        XCTAssertNil(request.steerTarget)
        XCTAssertNil(request.queueSourceId)
        XCTAssertEqual(request.repairDispatch, true)
        XCTAssertNotEqual(request.readOnly, true)
        XCTAssertFalse(inflight.contains("s1"))
        return observed
      }
      let dispatcher = OutboxDispatcher(services: services, inflight: inflight, foreground: "s1") { $0 }
      restored.onChange = { [weak dispatcher] in dispatcher?.schedule() }
      var context = OutboxForeground(live: true)
      if queued { context.transcript.queued = ["direction"] }
      else { context.transcript.entryIds = ["direction"] }
      dispatcher.update(store: restored, inputs: .init(userId: "u", connected: true, context: context))
      await waitUntil(restored) { $0.first?.needsHandoffRecovery == false }
      let done = try XCTUnwrap(restored.snapshot.records.first)
      XCTAssertEqual(done.sendId, "direction")
      XCTAssertEqual(done.typedPhase, queued ? .queued : .accepted)
      XCTAssertEqual(done.send["text"], original.send["text"])
      XCTAssertFalse(done.needsHandoffRecovery)
      let submitted = original.recordingSteer(.unknown)
      XCTAssertEqual(submitted.applyingReconcileResult(observed), .unchanged)
    }
  }

  func testQueueRecoveryAfterReopenRequiresHistoryAndDispatchProofInEitherOrder() async throws {
    for guide in [true, false] {
      let stagedStore = await memoryStore(initial: [])
      let session = SessionItem(id: "s1", title: "Chat", status: "running", machineId: "m1")
      let initial = SessionSender(sessionId: "s1", store: stagedStore, services: makeServices(now: 1), inflight: OutboxInflight())
      initial.update(.init(userId: "u", session: session))
      let item = QueuedMessageItem(cid: "original", id: "step", task: "message", displayText: "message", editText: "message")
      let move = try await initial.stageQueueHandoff(item, steerTarget: guide ? "assistant" : nil)
      defer { move.finish() }
      let store = await memoryStore(initial: stagedStore.snapshot.records)
      let inflight = OutboxInflight()
      var services = makeServices(now: 50)
      services.reconcilePendingInput = { request in
        XCTAssertEqual(request.inputId, "step")
        XCTAssertEqual(request.queueSourceCid, "original")
        XCTAssertEqual(request.steerTarget, guide ? "assistant" : nil)
        XCTAssertFalse(inflight.contains("s1"))
        return guide ? .steerApplied : .accepted
      }
      services.sendSessionTurn = { _ in XCTFail("Reopening must not write history"); throw OutboxError.invalidRecord }
      let dispatcher = OutboxDispatcher(services: services, inflight: inflight, foreground: "s1") { $0 }
      store.onChange = { [weak dispatcher] in dispatcher?.schedule() }
      var context = OutboxForeground(live: true)
      context.transcript.settled = ["step"]
      if !guide { store.cacheCommitted(sessionId: "s1", users: ["step"], queued: ["step"]) }
      XCTAssertTrue(try XCTUnwrap(store.snapshot.records.first).needsQueueRecovery)
      dispatcher.update(store: store, inputs: .init(userId: "u", connected: true, context: context))
      await waitUntil(store) { $0.first?.needsQueueRecovery != true }
      if guide {
        let verified = try XCTUnwrap(store.snapshot.records.first)
        XCTAssertEqual(verified.steerDelivery, .accepted)
        XCTAssertEqual(verified.send["text"], .string("message"))
        store.cacheCommitted(sessionId: "s1", users: ["step"], queued: [])
      }
      XCTAssertTrue(store.snapshot.records.isEmpty)
      await store.flush()
    }
  }

  func testQueueProjectionDoesNotDoubleShowAnAlreadyPromotedRow() throws {
    let turn = ChatPendingSend(id: "a", text: "local", attachments: [], status: "Syncing", phase: "accepted",
                               awaitingTranscript: true, queueSourceId: "a")
    let user = try JSONDecoder().decode(ChatEntry.self, from: Data(
      #"{"id":"a","role":"user","status":"pending_apply","finished":true,"items":[{"itemId":"t","type":"text","text":"remote"}]}"#.utf8))
    let history = [ChatRow(id: "a:user", entryID: "a", kind: "user", text: "remote")]
    let both = ChatLocalMessages(pending: [turn], entries: [user], queuedIDs: ["a"])
    XCTAssertEqual(both.hiddenQueueIDs, ["a"])
    XCTAssertTrue(both.localQueue.isEmpty)
    XCTAssertEqual(both.rows(merging: history, now: 5), history)
    let retired = ChatLocalMessages(pending: [], entries: [user], queuedIDs: ["a"])
    XCTAssertEqual(retired.hiddenQueueIDs, ["a"])
    var incomplete = turn
    incomplete.quotes = [ChatMessageQuote(id: "quote", text: "still in the queue")]
    let earlier = ChatLocalMessages(pending: [incomplete], entries: [user], queuedIDs: ["a"])
    XCTAssertTrue(earlier.hiddenQueueIDs.isEmpty)
    XCTAssertTrue(earlier.rows(merging: history, now: 5).isEmpty)
  }

  func testChatRetainsEarlierSteerAcrossOutOfOrderCacheAndRendering() throws {
    let chat = LodyChatView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let a = #"{"id":"a","text":"first","attachments":[],"status":"Syncing","phase":"accepted","awaitingTranscript":true}"#
    let b = #"{"id":"b","text":"second","attachments":[],"status":"Syncing","phase":"accepted","awaitingTranscript":true}"#
    let entry = try JSONDecoder().decode(ChatEntry.self, from: Data(
      #"{"id":"b","role":"user","status":"handled","finished":true,"items":[{"type":"text","itemId":"t","text":"remote b"}]}"#.utf8))
    func visible(_ entries: [ChatEntry]) -> [String] {
      chat.transcript.entries = entries
      let rows = entries.map { ChatRow(id: $0.id + ":user", entryID: $0.id, kind: "user", text: "remote " + $0.id) }
      return chat.localMessages().rows(merging: rows, now: 1).filter { $0.kind == "user" }.map(\.text)
    }
    chat.setPendingSendJSON("[\(a),{},\(b)]")
    XCTAssertEqual(visible([]), ["first", "second"])
    chat.retainUntilRendered("b")
    chat.setPendingSendJSON(a)
    XCTAssertEqual(visible([]), ["first", "second"])
    XCTAssertEqual(visible([entry]), ["first", "remote b"])
    XCTAssertEqual(visible([entry]), ["first", "remote b"])
    XCTAssertEqual(visible([]), ["first", "second"])
    chat.discardRetiredSend("b")
    XCTAssertEqual(visible([]), ["first"])
    chat.setPendingSendJSON("")
    XCTAssertTrue(visible([]).isEmpty)
  }

  func testRestoredOlderTurnCannotDiscardDraftReadLaterOnReopen() {
    let composer = ChatComposerView(frame: .zero)
    var saved: [String] = []
    composer.onDraftChange = { saved.append($0) }
    composer.setPendingSend(ChatPendingSend(id: "previous", text: "already sent", attachments: [], status: "Sending", phase: "sending"))
    composer.prependStoredDraft("unsent next draft")
    composer.clearPendingSend(id: "previous")
    XCTAssertEqual(composer.draftText, "unsent next draft")
    XCTAssertTrue(saved.last?.contains("unsent next draft") == true)
  }

  func testCreateRelayDoesNotSubmitTheSameDraftToTheConversation() {
    let composer = ChatComposerView(frame: .zero)
    var stored: [String: String] = [:]
    composer.onDraftSubmit = { id, text in stored[id] = text }
    composer.prependStoredDraft("source text")
    composer.commitSend(["id": "relay", "text": "source text"], alreadySubmitted: true)
    composer.clearPendingSend(id: "relay")
    XCTAssertTrue(stored.isEmpty)
    composer.prependStoredDraft("next draft")
    composer.commitSend(["id": "direct", "text": "next draft"])
    XCTAssertEqual(Set(stored.keys), ["direct"])
    XCTAssertTrue(stored["direct"]?.contains("next draft") == true)
  }

  private func guide(_ id: String, phase: OutboxPhase = .waiting) -> OutboxRecord {
    var turn = record(sendId: id, startedAt: 10, phase: phase)
    turn.send["guide"] = .bool(true)
    turn.send["steerTarget"] = .string("assistant-1")
    turn.send["intent"] = .string("guide")
    return turn
  }

  func testSteerReceiptBeforeUploadResponseSurvivesRestartAndStaleHistory() async throws {
    let original = guide("first")
    let store = await memoryStore(initial: [original])
    let inflight = OutboxInflight()
    var services = makeServices(now: 10)
    services.sendSessionTurn = { payload in
      let sent = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any])
      XCTAssertEqual(sent["steerTarget"] as? String, "assistant-1")
      XCTAssertEqual(sent["guide"] as? Bool, true)
      store.receiveSteer(.init(inputId: "first", targetId: "assistant-2", delivery: .accepted), sessionId: "s1")
      XCTAssertEqual(store.snapshot.record(original.key)?.typedPhase, .sending)
      store.receiveSteer(.init(inputId: "first", targetId: "assistant-1", delivery: .accepted), sessionId: "s1")
      return .uploaded(.init(id: "first", awaitingGuide: true))
    }
    let dispatcher = OutboxDispatcher(services: services, inflight: inflight, foreground: "s1") { $0 }
    var context = OutboxForeground(live: true, steerable: true, promptBusy: true)
    context.transcript.unfinishedTurnId = "assistant-1"
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
      dispatcher.settled = {
        guard !inflight.contains("s1") else { return }
        dispatcher.settled = nil
        done.resume()
      }
      dispatcher.update(store: store, inputs: .init(userId: "u", connected: true, context: context))
    }
    await store.flush()
    let reopened = await memoryStore(initial: store.snapshot.records)
    reopened.receiveSteer(.init(inputId: "first", targetId: "assistant-1", delivery: .unknown), sessionId: "s1")
    XCTAssertEqual(reopened.snapshot.record(original.key)?.steerDelivery, .accepted)
    let sender = SessionSender(sessionId: "s1", store: reopened, services: makeServices(now: 12), inflight: inflight)
    let pending = try ChatPendingSend.decodeList(sender.pendingSendJSON)
    let page = #"{"v":1,"entries":[{"id":"first","role":"user","status":"pending_apply","delivery":"unknown","finished":true,"items":[{"itemId":"t","type":"text","text":"direction"}]}]}"#
    XCTAssertTrue(OutboxCacheCoverage(page, turns: reopened.snapshot.records).users.isEmpty)
    struct Page: Decodable { let entries: [ChatEntry] }
    let entry = try JSONDecoder().decode(Page.self, from: Data(page.utf8)).entries
    let history = [ChatRow(id: "first:user", entryID: "first", kind: "user", text: "direction"),
                   ChatRow(id: "first:delivery", entryID: "first", kind: "delivery", text: "Unknown")]
    let rows = ChatLocalMessages(pending: pending, entries: entry).rows(merging: history, now: 12)
    XCTAssertEqual(rows.map(\.text), ["direction"])
    XCTAssertEqual(ChatLocalMessages(pending: pending, entries: []).rows(merging: [], now: 12).map(\.text), ["合入吧"])
    context.transcript.unfinishedTurnId = "assistant-2"
    let plan = context.plan(original.send)
    XCTAssertFalse(plan.guide)
    XCTAssertTrue(plan.queue)
  }

  func testExplicitCopyPreservesTheUnknownSteerAndUsesANewOrdinaryInput() async throws {
    var original = guide("old").recordingSteer(.unknown)
    original.send["choice"] = .object(["modelId": .string("selected")])
    original.send["attachments"] = .array([.object(["id": .string("a"), "uri": .string("file:///example")])])
    original.send["quotes"] = .array([.object(["id": .string("source"), "text": .string("quote")])])
    let store = await memoryStore(initial: [original])
    let sender = SessionSender(sessionId: "s1", store: store, services: makeServices(now: 42), inflight: OutboxInflight())
    var context = OutboxForeground(steerable: true, promptBusy: true, queuedMessageBehavior: "guide")
    context.transcript.unfinishedTurnId = "assistant-2"
    sender.update(.init(userId: "u", session: .init(id: "s1", title: "Chat", status: "running", machineId: "m"), context: context))
    sender.clearDraft = { _, _ in XCTFail("A copy cannot own an unrelated draft") }
    sender.resendAsNew(original)
    sender.resendAsNew(original)
    await store.flush()
    let saved = store.snapshot.records
    XCTAssertEqual(saved.count, 2)
    XCTAssertEqual(saved.first, original)
    let copy = try XCTUnwrap(saved.last)
    XCTAssertNotEqual(copy.key, original.key)
    XCTAssertNil(copy.steerDelivery)
    XCTAssertNil(copy.steerTarget)
    XCTAssertEqual(copy.typedPhase, .waiting)
    XCTAssertEqual(copy.send["startedAt"], .number(42))
    XCTAssertFalse(context.plan(copy.send).guide)
    XCTAssertTrue(context.plan(copy.send).queue)
    for key in ["text", "choice", "attachments", "quotes"] { XCTAssertEqual(copy.send[key], original.send[key]) }
    try await store.put(copy.markingQueued(), replacing: copy).value
    store.receiveSteer(.init(inputId: "old", targetId: "assistant-1", delivery: .accepted), sessionId: "s1")
    sender.resendAsNew(original)
    await store.flush()
    let reopened = await memoryStore(initial: store.snapshot.records)
    XCTAssertEqual(reopened.snapshot.records.map(\.key), [original.key, copy.key])
    XCTAssertEqual(reopened.snapshot.record(original.key)?.steerDelivery, .accepted)
    XCTAssertEqual(reopened.snapshot.record(copy.key)?.typedPhase, .queued)
    XCTAssertEqual(original.applyingReconcileResult(.terminal), .unchanged)
  }

  func testQueueSteerInterruptedBeforeFirstReceiptWaitsForItsExactHistory() async throws {
    var staged = guide("transfer").awaitingTranscriptEntry()
    staged.send["queueSourceId"] = .string("transfer")
    let store = await memoryStore(initial: [staged])
    let sender = SessionSender(sessionId: "s1", store: store, services: makeServices(now: 10), inflight: OutboxInflight())
    let transcript = SessionTranscriptFacts(entries: [
      ["id": "transfer", "role": "user", "status": "pending_apply"],
      ["id": "later", "role": "assistant", "finished": false],
    ])
    sender.update(.init(userId: "u", context: .init(transcript: transcript)))
    await waitUntil(store) { $0.first?.steerDelivery == .unknown }
    let recovered = try XCTUnwrap(sender.record)
    XCTAssertTrue(recovered.releasesComposer)
    XCTAssertFalse(recovered.canCopySteer)
    XCTAssertTrue(recovered.needsSteerInspection)
    XCTAssertEqual(recovered.steerTarget, "assistant-1")
    let raw = #"{"v":1,"entries":[{"id":"transfer","role":"user","status":"delivery_unknown","finished":true,"items":[{"itemId":"body","type":"text","text":"step"}]}]}"#
    struct Page: Decodable { let entries: [ChatEntry] }
    let body = try JSONDecoder().decode(Page.self, from: Data(raw.utf8)).entries
    let reply = try JSONDecoder().decode(ChatEntry.self, from: Data(
      #"{"id":"answer","role":"assistant","userTurnId":"transfer","status":"done","finished":true,"items":[]}"#.utf8))
    let local = try ChatPendingSend.decodeList(sender.pendingSendJSON)
    let rows = ChatLocalMessages(pending: local, entries: body + [reply]).rows(merging: [
      ChatRow(id: "transfer:user", entryID: "transfer", kind: "user", text: "step"),
      ChatRow(id: "transfer:delivery", entryID: "transfer", kind: "delivery", text: "stale"),
      ChatRow(id: "answer:t", entryID: "answer", kind: "text", text: "reply"),
    ], now: 10)
    XCTAssertEqual(rows.map(\.id), ["transfer:user", "transfer:delivery", "answer:t"])
    XCTAssertEqual(rows.first { $0.kind == "delivery" }?.actionable, true)
    let incomplete = OutboxCacheCoverage(raw, turns: [recovered])
    XCTAssertTrue(incomplete.users.isEmpty)
    let complete = OutboxCacheCoverage(raw.replacingOccurrences(of: "delivery_unknown", with: "handled"), turns: [recovered])
    store.cacheCommitted(sessionId: "s1", users: complete.users, queued: complete.queued)
    XCTAssertNil(sender.record)
  }

  func testRestartInspectsSteersReadOnlyAndIgnoresAnotherTurnsWatermark() async throws {
    let a = guide("first").recordingSteer(.confirming)
    let b = guide("second").recordingSteer(.accepted)
    let store = await memoryStore(initial: [a, b])
    XCTAssertEqual(store.snapshot.records.map(\.steerDelivery), [.unknown, .accepted])
    let inflight = OutboxInflight()
    var services = makeServices(now: 25, reconcile: { session, id, readOnly, target in
      XCTAssertEqual(session, "s1")
      XCTAssertEqual(id, "first")
      XCTAssertEqual(target, "assistant-1")
      XCTAssertTrue(readOnly)
      XCTAssertFalse(inflight.contains(session))
      return .steerWaiting
    })
    services.sendSessionTurn = { _ in XCTFail("A restored Steer cannot dispatch"); throw OutboxError.invalidRecord }
    let dispatcher = OutboxDispatcher(services: services, inflight: inflight, foreground: "s1") { $0 }
    var context = OutboxForeground(live: true)
    context.transcript.answered = ["first", "second"]
    store.onChange = { [weak dispatcher] in dispatcher?.schedule() }
    dispatcher.update(store: store, inputs: .init(userId: "u", connected: true, context: context))
    await waitUntil(store) { $0.first?.steerDelivery == .waiting || $0.first?.awaitingTranscript == true }
    XCTAssertEqual(store.snapshot.records.map(\.steerDelivery), [.waiting, .accepted])
    XCTAssertTrue(store.snapshot.records.allSatisfy(\.releasesComposer))
    context.transcript.settled = ["second"]
    dispatcher.update(store: store, inputs: .init(userId: "u", connected: true, context: context))
    await waitUntil(store) { $0.last?.awaitingTranscript == true }
    store.cacheCommitted(sessionId: "s1", users: ["second"], queued: [])
    XCTAssertEqual(store.snapshot.records.map(\.sendId), ["first"])
    XCTAssertEqual(store.snapshot.records.first?.steerDelivery, .waiting)
  }

  func testBackgroundSerializesTenSteersAndUsesTheActualUploadReceipt() async throws {
    let turns = (0..<10).map { index in
      guide("steer-\(index)")
    }
    let store = await memoryStore(initial: turns)
    var sent: [String] = []
    var held = Set<String>()
    var services = makeServices(now: 10, ensureSession: { id in
      XCTAssertTrue(held.insert(id).inserted, "Earlier turns must return their session reserve")
    }, releaseReserve: { id in
      XCTAssertEqual(held.remove(id), id)
    })
    services.sendSessionTurn = { payload in
      let json = try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
      let id = try XCTUnwrap(json?["id"] as? String)
      XCTAssertEqual(store.snapshot.records.filter { $0.typedPhase == .sending }.map(\.sendId), [id])
      sent.append(id)
      return .uploaded(.init(id: id, awaitingGuide: id != "steer-9"))
    }
    let dispatcher = OutboxDispatcher(services: services, inflight: OutboxInflight()) { $0 }
    store.onChange = { [weak dispatcher] in dispatcher?.schedule() }
    dispatcher.update(store: store, inputs: .init(userId: "user", connected: true))
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
      dispatcher.settled = {
        guard store.snapshot.records.allSatisfy({ $0.typedPhase == .uploaded }) else { return }
        dispatcher.settled = nil
        done.resume()
      }
    }
    XCTAssertTrue(held.isEmpty)
    XCTAssertEqual(sent, turns.map(\.sendId))
    XCTAssertEqual(store.snapshot.records.map(\.sendId), sent)
    XCTAssertTrue(store.snapshot.records.dropLast().allSatisfy { $0.releasesComposer })
    let last = try XCTUnwrap(store.snapshot.primary("s1"))
    XCTAssertTrue(last.holdsComposer)
    XCTAssertFalse(last.isGuide)
    XCTAssertEqual(last.send["intent"], .string("guide"))
    XCTAssertEqual(last.send["route"], .string("direct"))
  }

  func testFailedInitialSaveCannotDispatchAndRetryKeepsTheOriginalDraftGuard() async throws {
    actor Journal {
      private(set) var saves: [OutboxDraft?] = []
      private(set) var durable: [OutboxRecord] = []

      func write(_ json: String, submitted: OutboxDraft?) throws {
        saves.append(submitted)
        if saves.count == 1 { throw CocoaError(.fileWriteOutOfSpace) }
        durable = try JSONDecoder().decode([OutboxRecord].self, from: Data(json.utf8))
      }
    }

    let journal = Journal()
    let draft = OutboxDraft(key: "draft:user:w:s1", text: "original")
    let persistence = OutboxPersistence(
      generation: { 1 }, read: { _ in nil },
      write: { _, json, _, submitted in try await journal.write(json, submitted: submitted) }
    )
    let store = OutboxStore(key: "pending-sends:user:w", generation: 1, persistence: persistence, awaitingConfirmation: "")
    _ = await store.existingRecord(sessionId: "s1", sendId: "a")
    var sent: [String] = []
    var services = makeServices(now: 100)
    services.sendSessionTurn = { payload in
      let json = try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
      let id = try XCTUnwrap(json?["id"] as? String)
      let saved = await journal.durable
      XCTAssertEqual(saved.map(\.typedPhase), [.sending])
      XCTAssertEqual(saved.first?.sendId, id)
      sent.append(id)
      return .queued(.init(id: id))
    }
    let sender = SessionSender(sessionId: "s1", store: store, services: services, inflight: OutboxInflight())
    store.onChange = { [weak store] in NotificationCenter.default.post(name: .lodyOutboxDidChange, object: store) }
    sender.update(.init(userId: "user", connected: true, session: .init(id: "s1", title: "Chat", status: "idle", machineId: "m"),
                        context: .init(live: true)))
    sender.restoreDraft = { _ in XCTFail("A duplicate submission must not put the draft back") }
    sender.submit(["id": "a", "text": draft.text, "attachments": []], choice: [:], submitted: draft)
    sender.submit(["id": "a", "text": "duplicate", "attachments": []], choice: [:])
    XCTAssertEqual(sender.record?.send["text"], .string(draft.text))
    XCTAssertFalse(store.canDispatch(try XCTUnwrap(sender.record)))
    await waitUntil(store) { $0.first?.typedPhase == .failed }
    XCTAssertTrue(sent.isEmpty)
    let bubble = try XCTUnwrap(ChatPendingSend.decodeList(sender.pendingSendJSON).first)
    XCTAssertEqual(bubble.rows(entries: [], now: 100).first?.text, draft.text)
    XCTAssertTrue(bubble.rows(entries: [], now: 100).last?.actionable == true)
    sender.retry("a")
    await waitUntil(store) { $0.first?.typedPhase == .queued }
    let saves = await journal.saves
    XCTAssertEqual(saves.compactMap { $0 }, [draft, draft])
    XCTAssertEqual(sent, ["a"])
  }

  func testWorkspaceLockDuringReceiptRecoversWithoutReplayingAfterUnlock() async throws {
    let turn = record(startedAt: 1, phase: .waiting)
    let initial = OutboxRecord.encode([turn])
    final class Gate {
      var open = true
    }
    let gate = Gate()
    let store = OutboxStore(
      key: "pending-sends:user:w", generation: 1,
      persistence: .init(generation: { 1 }, read: { _ in initial }, write: { _, _, _, _ in }),
      awaitingConfirmation: "confirm",
      admit: { if !gate.open { throw WorkspaceContentError.blocked } }
    )
    _ = await store.existingRecord(sessionId: "s1", sendId: turn.sendId)
    var services = makeServices(now: 2, reconcile: { _, inputId, _, _ in
      XCTAssertEqual(inputId, turn.sendId)
      return .settled
    })
    var dispatched = false
    services.sendSessionTurn = { _ in
      XCTAssertFalse(dispatched, "The accepted turn must not dispatch again")
      dispatched = true
      gate.open = false
      return .accepted(.init(id: turn.sendId))
    }
    let dispatcher = OutboxDispatcher(services: services, inflight: OutboxInflight()) { $0 }
    store.onChange = { [weak dispatcher] in dispatcher?.schedule() }
    let inputs = OutboxDispatcher.Inputs(userId: "user", connected: true)
    await withCheckedContinuation { (settled: CheckedContinuation<Void, Never>) in
      dispatcher.settled = {
        dispatcher.settled = nil
        settled.resume()
      }
      dispatcher.update(store: store, inputs: inputs)
    }
    XCTAssertFalse(gate.open)
    XCTAssertFalse(dispatcher.inflight.contains("s1"))
    gate.open = true
    dispatcher.update(store: store, inputs: inputs)
    await waitUntil(store) { $0.first?.awaitingTranscript == true }
    XCTAssertEqual(store.snapshot.records, [turn.awaitingTranscriptEntry()])
  }

  func testOfflineSteerExpiryUsesRequestTimeAndStillAcceptsALateReceipt() async throws {
    let store = await memoryStore(initial: [])
    let original = guide("delayed", phase: .sending)
    try await store.put(original).value
    let confirming = RuntimeContract.SteerReceiptEvent(inputId: "delayed", targetId: "assistant-1", delivery: .confirming)
    store.receiveSteer(confirming, sessionId: "s1", at: 90_000)
    store.receiveSteer(confirming, sessionId: "s1", at: 95_000)
    final class Clock { var time = 95_000.0 }
    let clock = Clock()
    var services = makeServices(now: clock.time, reconcile: { _, _, _, _ in
      XCTFail("An offline deadline does not authorize a remote call")
      return .pending
    })
    services.now = { clock.time }
    services.sleep = { delay in
      XCTAssertEqual(store.snapshot.record(original.key)?.steerDelivery, .confirming)
      clock.time += Double(delay)
    }
    let dispatcher = OutboxDispatcher(services: services, inflight: OutboxInflight(), foreground: "s1") { $0 }
    store.onChange = { [weak dispatcher] in dispatcher?.schedule() }
    dispatcher.update(store: store, inputs: .init(userId: "u", connected: false))
    await waitUntil(store) { $0.first?.steerDelivery == .unknown }
    XCTAssertEqual(clock.time, 130_000)
    XCTAssertTrue(try XCTUnwrap(store.snapshot.record(original.key)).canCopySteer)
    store.receiveSteer(.init(inputId: "delayed", targetId: "assistant-1", delivery: .accepted), sessionId: "s1")
    await store.flush()
    XCTAssertEqual(store.snapshot.records, [original.recordingSteer(.accepted)])
  }

  func testIndependentReadOnlyInspectionSurvivesEarlierTurnExhaustion() async {
    let a = record(sendId: "a", startedAt: 1), b = record(sendId: "b", startedAt: 2)
    let store = await memoryStore(initial: [a, b])
    var services = makeServices(now: 50_000, reconcile: { _, id, readOnly, _ in
      XCTAssertTrue(readOnly)
      return id == "a" ? .pending : .settled
    })
    services.sleep = { _ in }
    let dispatcher = OutboxDispatcher(services: services, inflight: OutboxInflight(), foreground: "s1") { $0 }
    store.onChange = { [weak dispatcher] in dispatcher?.schedule() }
    dispatcher.update(store: store, inputs: .init(userId: "user", connected: true, context: .init(live: true)))
    await waitUntil(store) { $0 == [a.accepting(.unconfirmed), b.awaitingTranscriptEntry()] }
    XCTAssertFalse(dispatcher.inflight.contains("s1"))
    store.cacheCommitted(sessionId: "s1", users: ["b"], queued: [])
    XCTAssertEqual(store.snapshot.records, [a.accepting(.unconfirmed)])
  }

  func testLateResultFromPreviousScopeReleasesTheNewOwnerWithoutEditingIt() async {
    let old = record(startedAt: 1, phase: .unknown)
    let next = record(startedAt: 2, phase: .unknown)
    let witness = record(sessionId: "s2", sendId: "seen", startedAt: 3)
    let earlier = await memoryStore(initial: [old])
    let current = await memoryStore(initial: [next, witness])
    var pending: CheckedContinuation<RuntimeContract.RetryPendingInputResultState, Never>?
    var started: CheckedContinuation<Void, Never>?
    let services = makeServices(now: 4, reconcile: { _, _, _, _ in
      guard let ready = started else { return .settled }
      started = nil
      return await withCheckedContinuation {
        pending = $0
        ready.resume()
      }
    })
    let dispatcher = OutboxDispatcher(services: services, inflight: OutboxInflight()) { $0 }
    await withCheckedContinuation { ready in
      started = ready
      dispatcher.update(store: earlier, inputs: .init(userId: "first-user", connected: true))
    }
    dispatcher.update(store: current, inputs: .init(
      userId: "next-user", connected: true, sessionWatermarks: ["s2": .init(lastHandledUserMsgId: "seen")]
    ))
    // The other session proves that the new scope has run with s1 still held.
    await waitUntil(current) { $0.last?.awaitingTranscript == true }
    XCTAssertEqual(current.snapshot.records.first, next)
    pending?.resume(returning: .notSaved)
    await waitUntil(current) { $0.first?.awaitingTranscript == true }
    XCTAssertEqual(earlier.snapshot.records, [old])
    XCTAssertEqual(current.snapshot.records, [next.awaitingTranscriptEntry(), witness.awaitingTranscriptEntry()])
  }

  func testLateInspectionCannotOverwriteANewerSettlementOrTheNextTurn() async throws {
    let a = record(sendId: "a", startedAt: 1)
    let b = record(sendId: "b", startedAt: 2, phase: .failed)
    let store = await memoryStore(initial: [a])
    let inflight = OutboxInflight()
    var reply: CheckedContinuation<RuntimeContract.RetryPendingInputResultState, Never>?
    var started: CheckedContinuation<Void, Never>?
    let services = makeServices(now: 50_000, reconcile: { _, id, readOnly, _ in
      XCTAssertTrue(readOnly)
      XCTAssertEqual(id, "a")
      return await withCheckedContinuation {
        reply = $0
        started?.resume()
        started = nil
      }
    })
    let dispatcher = OutboxDispatcher(services: services, inflight: inflight, foreground: "s1") { $0 }
    await withCheckedContinuation { ready in
      started = ready
      dispatcher.update(store: store, inputs: .init(userId: "user", connected: true, context: .init(live: true)))
    }
    XCTAssertFalse(inflight.contains("s1"))
    try await store.put(b).value
    try await store.put(a.awaitingTranscriptEntry(), replacing: a).value
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
      dispatcher.settled = {
        dispatcher.settled = nil
        done.resume()
      }
      reply?.resume(returning: .notSaved)
    }
    XCTAssertEqual(store.snapshot.records, [a.awaitingTranscriptEntry(), b])
    XCTAssertFalse(inflight.isInspecting("s1"))
  }

  func testRetryOfOlderFailureKeepsNewerPayloadAndDraft() async throws {
    let a = record(sendId: "a", startedAt: 1, phase: .failed)
    var b = record(sendId: "b", startedAt: 2, phase: .failed)
    b.send["text"] = .string("another draft")
    let store = await memoryStore(initial: [a, b])
    let page = SessionSender(sessionId: "s1", store: store, services: makeServices(now: 3), inflight: OutboxInflight())
    page.update(.init(userId: "u1"))
    page.retry("a")
    XCTAssertEqual(store.snapshot.records.map(\.typedPhase), [.waiting, .failed])
    XCTAssertEqual(store.snapshot.records.last, b)
    XCTAssertFalse(page.canSend)
  }

  func testReopeningFailedSendBeforeTranscriptCatchesUp() async throws {
    let now: Double = 1_700_000_000_000
    let draft = record(startedAt: now, phase: .waiting)
    let store = await memoryStore(initial: [draft])
    var services = makeServices(now: now)
    services.sendSessionTurn = { _ in .notSent(.init(reason: "Storage full", id: draft.sendId)) }
    let inflight = OutboxInflight()
    var page: SessionSender? = SessionSender(sessionId: "s1", store: store, services: services, inflight: inflight)
    page?.update(.init(userId: "u1", connected: true, context: .init(live: true)))
    await waitUntil(store) { $0.first?.typedPhase == .failed }
    func pending(_ page: SessionSender) throws -> ChatPendingSend {
      try JSONDecoder().decode(ChatPendingSend.self, from: Data(page.pendingSendJSON.utf8))
    }
    let failed = try pending(XCTUnwrap(page))
    let rows = failed.rows(entries: [], now: now)
    XCTAssertEqual(rows.first?.text, "合入吧")
    XCTAssertEqual(rows.last?.kind, "pending")
    XCTAssertEqual(rows.last?.actionable, true)
    XCTAssertEqual(failed.status, String(localized: "native.chat.message.retry", bundle: .lody))
    page = nil

    let reopened = SessionSender(sessionId: "s1", store: store, services: services, inflight: inflight)
    let context = OutboxForeground(watermarks: .init(lastHandledUserMsgId: draft.sendId))
    reopened.update(.init(userId: "u1", connected: true, context: context))
    await waitUntil(store) { $0.first?.typedPhase != .failed }
    XCTAssertEqual(try XCTUnwrap(reopened.record).sendId, draft.sendId)
    let restored = try pending(reopened)
    XCTAssertEqual(restored.rows(entries: [], now: now).first?.text, "合入吧")
    XCTAssertFalse(restored.rows(entries: [], now: now).contains { $0.actionable })
    XCTAssertFalse(reopened.awaitingReply)
    XCTAssertTrue(reopened.canSend)
    reopened.retry(draft.sendId)
    XCTAssertEqual(reopened.record?.typedPhase, .accepted)

    // Even after leaving the page again, background cleanup must wait for the matching row.
    let saved = await memoryStore(initial: store.snapshot.records)
    var released: (@MainActor () -> Void)?
    let background = OutboxDispatcher(
      services: makeServices(now: now, releaseReserve: { _ in released?() }), inflight: inflight
    ) { $0 }
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
      released = { released = nil; done.resume() }
      background.update(store: saved, inputs: .init(userId: "u1", connected: true, sessionWatermarks: ["s1": context.watermarks]))
    }
    let next = SessionSender(sessionId: "s1", store: saved, services: services, inflight: inflight)
    XCTAssertEqual(try pending(next).id, draft.sendId)
    let history = SessionTranscriptFacts(entries: [["id": draft.sendId, "role": "user", "status": "handled"]])
    next.update(.init(userId: "u1", connected: true, context: .init(live: true, transcript: history)))
    XCTAssertFalse(next.pendingSendJSON.isEmpty)
    saved.cacheCommitted(sessionId: "s1", users: ["another"], queued: [draft.sendId])
    XCTAssertEqual(next.record?.sendId, draft.sendId)
    saved.cacheCommitted(sessionId: "s1", users: [draft.sendId], queued: [])
    XCTAssertTrue(saved.snapshot.records.isEmpty)
    XCTAssertTrue(next.pendingSendJSON.isEmpty)
  }

  func testUnwrittenTurnRemainsRetryableOnReopenWithUnrelatedSettlement() async throws {
    let now: Double = 1_700_000_000_000
    let draft = record(startedAt: now, phase: .unknown)
    let store = await memoryStore(initial: [draft])
    let inflight = OutboxInflight()
    let services = makeServices(now: now, reconcile: { _, _, _, _ in .notSaved })
    var page: SessionSender? = SessionSender(sessionId: "s1", store: store, services: services, inflight: inflight)
    page?.update(.init(userId: "u1", connected: true, context: .init(live: true)))
    await waitUntil(store) { $0.first?.typedPhase == .failed }
    page = nil

    let saved = await memoryStore(initial: store.snapshot.records)
    let reopened = SessionSender(sessionId: "s1", store: saved, services: services, inflight: OutboxInflight())
    let context = OutboxForeground(watermarks: .init(lastHandledUserMsgId: "other"))
    reopened.update(.init(userId: "u1", connected: true, context: context))
    let failed = try JSONDecoder().decode(ChatPendingSend.self, from: Data(reopened.pendingSendJSON.utf8))
    XCTAssertEqual(failed.rows(entries: [], now: now).last?.actionable, true)
    reopened.retry(draft.sendId)
    XCTAssertEqual(reopened.record?.typedPhase, .waiting)
    XCTAssertEqual(reopened.record?.sendId, draft.sendId)
    XCTAssertEqual(reopened.record?.send["text"], draft.send["text"])
  }

  func testReopeningShowsOnePendingConversationUntilItsCatalogRowArrives() async {
    let store = await memoryStore(initial: [
      record(sessionId: "cached", startedAt: 1).awaitingTranscriptEntry(),
      record(sessionId: "new", sendId: "first", startedAt: 2).awaitingTranscriptEntry(),
      record(sessionId: "new", sendId: "second", startedAt: 3, phase: .failed),
      record(sessionId: "new", sendId: "third", startedAt: 4, phase: .queued),
      record(sessionId: "known", startedAt: 5, phase: .failed),
    ])
    var catalog = ["known": CatalogSessionWatermarks()]
    let pending = store.snapshot.pendingSessions(excluding: catalog.keys)
    XCTAssertEqual(pending.compactMap { $0.object?["id"]?.string }, ["new"])
    catalog["new"] = CatalogSessionWatermarks()
    XCTAssertTrue(store.snapshot.pendingSessions(excluding: catalog.keys).isEmpty)
    XCTAssertEqual(store.snapshot.turns("new").map(\.sendId), ["first", "second", "third"])
  }

  func testBackgroundWatermarkReleasesReserveButKeepsBodyUntilCacheCommit() async {
    let baseNow: Double = 1_700_000_000_000
    let oldStartedAt = baseNow - 21 * 3_600 * 1_000
    let bgStore = await memoryStore(initial: [record(sessionId: "s1", sendId: "turn-1", startedAt: oldStartedAt)])
    var released: [String] = []
    var onRelease: (@MainActor () -> Void)?
    let bgDispatcher = OutboxDispatcher(
      services: makeServices(now: baseNow, releaseReserve: { id in
        released.append(id)
        onRelease?()
      }),
      inflight: OutboxInflight()
    ) { $0 }
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      onRelease = {
        onRelease = nil
        continuation.resume()
      }
      bgDispatcher.update(
        store: bgStore,
        inputs: OutboxDispatcher.Inputs(
          userId: "u1",
          connected: true,
          sessionWatermarks: ["s1": CatalogSessionWatermarks(lastHandledUserMsgId: "turn-1")]
        )
      )
    }
    XCTAssertEqual(bgStore.snapshot.records.first?.awaitingTranscript, true)
    XCTAssertEqual(bgStore.snapshot.records.first?.send["text"], .string("合入吧"))
    bgStore.cacheCommitted(sessionId: "s1", users: ["turn-1"], queued: [])
    XCTAssertTrue(bgStore.snapshot.records.isEmpty)
    XCTAssertEqual(released, ["s1"])
  }

  func testOutboxDispatcherForegroundHandedOffReconcileNoLoopAndBusyGate() async {
    let baseNow: Double = 1_700_000_000_000
    let oldStartedAt = baseNow - 21 * 3_600 * 1_000
    let laterWindow = OutboxForeground(
      live: true,
      overflow: false,
      serverCreated: true,
      steerable: false,
      promptBusy: false,
      transcript: SessionTranscriptFacts(entries: [
        ["id": "later-user", "role": "user", "status": "handled"],
        ["id": "later-assistant", "role": "assistant", "userTurnId": "later-user", "finished": true],
      ])
    )

    // 1. Orphaned accepted record absent from the live window inspects read-only, stays non-blocking, releases reserve, and awaits history on .settled.
    let settledStore = await memoryStore(initial: [record(sessionId: "s1", sendId: "turn-1", startedAt: oldStartedAt)])
    let settledInflight = OutboxInflight()
    var settledCalls: [(String, String, Bool)] = []
    var ensureCount = 0
    var releaseCount = 0
    var blockedDuringInspection = false
    let settledDispatcher = OutboxDispatcher(
      services: makeServices(
        now: baseNow,
        ensureSession: { _ in ensureCount += 1 },
        reconcile: { sessionId, inputId, readOnly, _ in
          blockedDuringInspection = settledInflight.contains(sessionId)
          settledCalls.append((sessionId, inputId, readOnly))
          return .settled
        },
        releaseReserve: { _ in releaseCount += 1 }
      ),
      inflight: settledInflight,
      foreground: "s1"
    ) { $0 }
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      var resumed = false
      settledDispatcher.settled = {
        guard !resumed, settledStore.snapshot.records.first?.awaitingTranscript == true, !settledInflight.isInspecting("s1") else { return }
        resumed = true
        continuation.resume()
      }
      settledDispatcher.update(
        store: settledStore,
        inputs: OutboxDispatcher.Inputs(userId: "u1", connected: true, context: laterWindow)
      )
    }
    XCTAssertEqual(settledCalls.count, 1)
    XCTAssertEqual(settledCalls.first?.1, "turn-1")
    XCTAssertEqual(settledCalls.first?.2, true, "Handed-off foreground inspection must be readOnly")
    XCTAssertFalse(blockedDuringInspection, "Handed-off read-only inspection must not block canSend via inflight.contains")
    XCTAssertEqual(ensureCount, 1)
    XCTAssertEqual(releaseCount, 1)

    // 2. Absent-from-window .accepted and .queued records inspect once, release reserves, and never loop on subsequent updates.
    for (phase, outcome) in [
      (OutboxPhase.accepted, RuntimeContract.RetryPendingInputResultState.accepted),
      (OutboxPhase.queued, RuntimeContract.RetryPendingInputResultState.queued),
    ] {
      let store = await memoryStore(initial: [record(sessionId: "s1", sendId: "turn-loop", startedAt: oldStartedAt, phase: phase)])
      let inflight = OutboxInflight()
      var reconcileCount = 0
      var loopEnsures = 0
      var loopReleases = 0
      let dispatcher = OutboxDispatcher(
        services: makeServices(
          now: baseNow,
          ensureSession: { _ in loopEnsures += 1 },
          reconcile: { _, _, readOnly, _ in
            XCTAssertTrue(readOnly)
            XCTAssertFalse(inflight.contains("s1"))
            reconcileCount += 1
            return outcome
          },
          releaseReserve: { _ in loopReleases += 1 }
        ),
        inflight: inflight,
        foreground: "s1"
      ) { $0 }
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        var resumed = false
        dispatcher.settled = {
          guard !resumed, reconcileCount == 1, !inflight.isInspecting("s1") else { return }
          resumed = true
          continuation.resume()
        }
        dispatcher.update(
          store: store,
          inputs: OutboxDispatcher.Inputs(userId: "u1", connected: true, context: laterWindow)
        )
      }
      dispatcher.update(
        store: store,
        inputs: OutboxDispatcher.Inputs(userId: "u1", connected: true, catalogRevision: 2, context: laterWindow)
      )
      await Task.yield()
      await Task.yield()
      XCTAssertEqual(reconcileCount, 1, "Reconcile looped for phase=\(phase.rawValue)")
      XCTAssertEqual(loopEnsures, 1)
      XCTAssertEqual(loopReleases, 1)
      if outcome == .accepted {
        XCTAssertEqual(store.snapshot.records.first?.isRpcAccepted, false)
        XCTAssertNil(store.snapshot.records.first?.acceptedAtMs)
      }
    }

    // 3. Thrown reconcile still releases its ensureSession reserve on every attempt.
    let errorStore = await memoryStore(initial: [record(sessionId: "s1", sendId: "turn-err", startedAt: oldStartedAt)])
    let errorInflight = OutboxInflight()
    var errEnsures = 0
    var errReleases = 0
    let errorDispatcher = OutboxDispatcher(
      services: makeServices(
        now: baseNow,
        ensureSession: { _ in errEnsures += 1 },
        reconcile: { _, _, _, _ in throw OutboxError.scopeExpired },
        releaseReserve: { _ in errReleases += 1 }
      ),
      inflight: errorInflight,
      foreground: "s1"
    ) { $0 }
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      var resumed = false
      errorDispatcher.settled = {
        guard !resumed, errEnsures >= 1, !errorInflight.isInspecting("s1") else { return }
        resumed = true
        continuation.resume()
      }
      errorDispatcher.update(
        store: errorStore,
        inputs: OutboxDispatcher.Inputs(userId: "u1", connected: true, context: laterWindow)
      )
    }
    XCTAssertEqual(errEnsures, errReleases)

    // 4. Expired optimistic working window without reconcile downgrades locally only when !promptBusy.
    let busyStore = await memoryStore(initial: [record(sessionId: "s1", sendId: "turn-busy", startedAt: oldStartedAt)])
    let busyDispatcher = OutboxDispatcher(services: makeServices(now: baseNow), inflight: OutboxInflight(), foreground: "s1") { $0 }
    var busyContext = laterWindow
    busyContext.live = false
    busyContext.promptBusy = true
    busyDispatcher.update(store: busyStore, inputs: OutboxDispatcher.Inputs(userId: "u1", connected: false, context: busyContext))
    await Task.yield()
    XCTAssertEqual(busyStore.snapshot.records.first?.isRpcAccepted, true)

    busyContext.promptBusy = false
    busyDispatcher.update(store: busyStore, inputs: OutboxDispatcher.Inputs(userId: "u1", connected: false, context: busyContext))
    await waitUntil(busyStore) { $0.first?.isRpcAccepted == false }
    XCTAssertNil(busyStore.snapshot.records.first?.acceptedAtMs)
  }

  func testExplicitInterruptWithoutHeartbeatTargetsOnlyTheSelectedTurn() async {
    let session = SessionItem(id: "s", title: "Chat", status: "idle", machineId: "m")
    let transcript = SessionTranscriptFacts(entries: [
      ["role": "assistant", "id": "a", "finished": false],
    ])
    let control = SessionControl { payload in
      let body = try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
      XCTAssertEqual(body?["turnId"] as? String, "a")
      XCTAssertEqual(body?["messageId"] as? String, "queued")
      XCTAssertEqual(body?["interrupt"] as? Bool, true)
      return #"{"state":"applied"}"#
    }
    func snapshot(_ busy: Bool) -> SessionControl.State {
      control.state(session: session, transcript: transcript, promptBusy: busy, live: true, overflow: false, steerable: true)
    }
    XCTAssertTrue(snapshot(true).canSteer)
    XCTAssertFalse(snapshot(false).canSteer)
    XCTAssertTrue(snapshot(false).canStop)
    control.act("steer", messageId: "queued", session: session, transcript: transcript, live: true, overflow: false, interruptTurnID: "stale")
    XCTAssertFalse(snapshot(false).controlling)
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
      control.changed = {
        guard !snapshot(false).controlling else { return }
        control.changed = nil
        done.resume()
      }
      control.act("steer", messageId: "queued", session: session, transcript: transcript, live: true, overflow: false, interruptTurnID: "a")
    }
    XCTAssertTrue(snapshot(false).canStop)
  }

  func testQueueSteerHandoffReleasesGuidanceBeforeItsRPCAndCannotUnlockANewerStop() async {
    let session = SessionItem(id: "s", title: "Chat", status: "running", machineId: "m")
    let running: [String: Any] = ["role": "assistant", "id": "a", "finished": false]
    for inputID in ["queued", "queue-resend:queued"] {
      var began: CheckedContinuation<Void, Never>?
      var finished: CheckedContinuation<Void, Never>?
      var steer: CheckedContinuation<String, Never>?
      var stop: CheckedContinuation<String, Never>?
      let control = SessionControl { payload in
        let request = try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
        let result = await withCheckedContinuation { (response: CheckedContinuation<String, Never>) in
          if request?["action"] as? String == "steer" { steer = response } else { stop = response }
          began?.resume()
          began = nil
        }
        finished?.resume()
        finished = nil
        return result
      }
      let queued = SessionTranscriptFacts(entries: [running], queuedIds: ["queued"])
      let entry: [String: Any] = ["role": "user", "id": inputID, "status": "pending_apply", "delivery": "confirming"]
      let moving = SessionTranscriptFacts(entries: [running, entry], queuedIds: ["queued"])
      let moved = SessionTranscriptFacts(entries: [running, entry])
      func snapshot(_ facts: SessionTranscriptFacts) -> SessionControl.State {
        control.state(session: session, transcript: facts, promptBusy: true, live: true, overflow: false, steerable: true)
      }
      await withCheckedContinuation { ready in
        began = ready
        control.act("steer", messageId: "queued", session: session, transcript: queued, live: true, overflow: false)
      }
      XCTAssertTrue(snapshot(queued).controlling)
      XCTAssertFalse(snapshot(moving).canSteer, "The queue removal has not committed yet")
      let submitted = snapshot(moved)
      XCTAssertTrue(submitted.canSteer, "A second direction must not silently become ordinary queue input")
      XCTAssertTrue(submitted.canStop)
      XCTAssertFalse(submitted.controlling)
      guard submitted.canStop else {
        steer?.resume(returning: #"{"state":"unknown"}"#)
        continue
      }
      await withCheckedContinuation { ready in
        began = ready
        control.act("stop", session: session, transcript: moved, live: true, overflow: false)
      }
      await withCheckedContinuation { done in
        finished = done
        steer?.resume(returning: #"{"state":"unknown"}"#)
      }
      XCTAssertTrue(snapshot(moved).stopping)
      XCTAssertFalse(snapshot(moved).canSteer)
      await withCheckedContinuation { done in
        finished = done
        stop?.resume(returning: #"{"state":"stopped"}"#)
      }
      XCTAssertTrue(snapshot(moved).canSteer)
    }
  }

  func testStopReceiptReleasesComposerEvenIfTranscriptDoesNotAdvance() async {
    let session = SessionItem(id: "s", title: "Chat", status: "running", machineId: "m")
    let transcript = SessionTranscriptFacts(entries: [
      ["role": "assistant", "id": "a", "finished": false],
    ])
    let control = SessionControl { _ in #"{"state":"stopped"}"# }
    func snapshot(_ facts: SessionTranscriptFacts) -> SessionControl.State {
      control.state(session: session, transcript: facts, promptBusy: false, live: true, overflow: false, steerable: true)
    }
    XCTAssertFalse(snapshot(SessionTranscriptFacts()).running)
    XCTAssertTrue(snapshot(transcript).canStop)
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
      control.changed = {
        guard !snapshot(transcript).stopping else { return }
        control.changed = nil
        done.resume()
      }
      control.act("stop", session: session, transcript: transcript, live: true, overflow: false)
      XCTAssertTrue(snapshot(transcript).controlling)
    }
    XCTAssertFalse(snapshot(transcript).controlling)
    XCTAssertTrue(snapshot(transcript).canStop)
    var context = OutboxForeground(live: true, steerable: true, queuedMessageBehavior: "guide", transcript: transcript)
    let followUp = context.plan(["guide": .bool(true)])
    XCTAssertTrue(followUp.queue)
    XCTAssertFalse(followUp.guide)
    context.transcript = SessionTranscriptFacts()
    XCTAssertFalse(context.plan([:]).queue)
    context.transcript = transcript
    context.promptBusy = true
    XCTAssertFalse(context.plan([:]).guide)
    XCTAssertTrue(context.plan(["guide": .bool(true)]).queue)
    XCTAssertTrue(context.plan(["guide": .bool(true), "steerTarget": .string(try XCTUnwrap(transcript.unfinishedTurnId))]).guide)
  }

  func testTranscriptFactsAnsweredRespectsCausalUserTurnId() {
    // Out-of-order reply(A) arriving after pending user turn B must NOT mark B as answered or replied.
    let outOfOrder = SessionTranscriptFacts(entries: [
      ["id": "user-a", "role": "user", "status": "handled"],
      ["id": "user-b", "role": "user", "status": "pending"],
      ["id": "assistant-a", "role": "assistant", "userTurnId": "user-a", "finished": true],
    ])
    XCTAssertTrue(outOfOrder.replied.contains("user-a"))
    XCTAssertTrue(outOfOrder.answered.contains("user-a"))
    XCTAssertFalse(outOfOrder.replied.contains("user-b"))
    XCTAssertFalse(outOfOrder.answered.contains("user-b"))

    // Reply explicitly linked to a strictly later user turn C does supersede earlier turn B.
    let superseded = SessionTranscriptFacts(entries: [
      ["id": "user-b", "role": "user", "status": "pending"],
      ["id": "user-c", "role": "user", "status": "handled"],
      ["id": "assistant-c", "role": "assistant", "userTurnId": "user-c", "finished": true],
    ])
    XCTAssertTrue(superseded.answered.contains("user-b"))
    XCTAssertTrue(superseded.answered.contains("user-c"))
  }

  func testComposerRetryAfterNotSavedWithSameIdPreservesNewDraftAndUnlocks() {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    defer { window.isHidden = true }
    let composer = ChatComposerView(frame: CGRect(x: 0, y: 520, width: 390, height: 220))
    window.addSubview(composer)
    window.makeKeyAndVisible()
    composer.layoutIfNeeded()

    func find<T: UIView>(_ type: T.Type, id: String? = nil, in root: UIView) -> T? {
      if let match = root as? T, id == nil || root.accessibilityIdentifier == id { return match }
      for child in root.subviews {
        if let found = find(type, id: id, in: child) { return found }
      }
      return nil
    }
    let input = find(ChatComposerInput.self, in: composer)!
    let attach = find(UIButton.self, id: "session-attach", in: composer)!
    let sendButton = find(UIButton.self, id: "session-send", in: composer)!
    let sendingState = #"{"editable":true,"canSend":false,"sending":true,"notice":"","reconnect":false,"placeholder":"Reply"}"#
    let idleState = #"{"editable":true,"canSend":true,"sending":false,"notice":"","reconnect":false,"placeholder":"Reply"}"#

    // 1. Initial send A commits and hands off to queued/accepted.
    composer.setComposerState(idleState)
    input.text = "first message"
    composer.commitSend(["id": "send-a", "text": "first message"])
    composer.setComposerState(sendingState)
    composer.setPendingSend(ChatPendingSend(id: "send-a", text: "first message", attachments: [], status: "Sending", phase: "waiting"))
    composer.clearDraft(token: 1)
    composer.setComposerState(idleState)
    composer.setPendingSend(ChatPendingSend(id: "send-a", text: "first message", attachments: [], status: "Queued", queue: true, phase: "queued"))
    XCTAssertTrue(attach.isEnabled)

    // 2. Reconcile discovers not_saved -> failed with same ID, while user composes a brand-new draft.
    composer.setPendingSend(ChatPendingSend(id: "send-a", text: "first message", attachments: [], status: "Failed", failed: true, phase: "failed"))
    input.text = "next draft"

    // 3. User taps Retry on historical failed send-a (same ID): setComposerState(sending: true) arrives before setPendingSend.
    composer.setComposerState(sendingState)
    composer.setPendingSend(ChatPendingSend(id: "send-a", text: "first message", attachments: [], status: "Sending", phase: "waiting"))
    XCTAssertEqual(input.text, "next draft", "Retrying a historical record must never steal the user's new composer draft")

    // 4. Retry succeeds (queued/accepted) -> composer unlocks completely with new draft intact and Send enabled.
    composer.setComposerState(idleState)
    composer.setPendingSend(ChatPendingSend(id: "send-a", text: "first message", attachments: [], status: "Queued", queue: true, phase: "queued"))
    XCTAssertEqual(input.text, "next draft")
    XCTAssertTrue(attach.isEnabled)
    XCTAssertTrue(sendButton.isEnabled)

    // 5. Retry failing again also unlocks cleanly without losing the draft.
    composer.setPendingSend(ChatPendingSend(id: "send-a", text: "first message", attachments: [], status: "Failed", failed: true, phase: "failed"))
    composer.setComposerState(sendingState)
    composer.setPendingSend(ChatPendingSend(id: "send-a", text: "first message", attachments: [], status: "Sending", phase: "waiting"))
    composer.setComposerState(idleState)
    composer.setPendingSend(ChatPendingSend(id: "send-a", text: "first message", attachments: [], status: "Failed", failed: true, phase: "failed"))
    XCTAssertEqual(input.text, "next draft")
    XCTAssertTrue(attach.isEnabled)
    XCTAssertTrue(sendButton.isEnabled)
  }

  func testUncreatedUnknownPendingSendShowsForgetHintInsteadOfCheckAndContinue() async throws {
    let baseNow: Double = 1_700_000_000_000
    let uncreatedRecord = record(
      sessionId: "s-ghost",
      sendId: "turn-ghost",
      startedAt: baseNow,
      phase: .unknown,
      creation: #"{"sessionId":"s-ghost"}"#
    )
    let uncreatedStore = await memoryStore(initial: [uncreatedRecord])
    let uncreatedSender = SessionSender(
      sessionId: "s-ghost",
      store: uncreatedStore,
      services: makeServices(now: baseNow),
      inflight: OutboxInflight()
    )
    let uncreatedPending = try JSONDecoder().decode(ChatPendingSend.self, from: Data(uncreatedSender.pendingSendJSON.utf8))
    XCTAssertEqual(uncreatedPending.creating, true)
    XCTAssertFalse(uncreatedPending.isRecoverable)

    let uncreatedRows = uncreatedPending.rows(entries: [], now: baseNow)
    let uncreatedDelivery = try XCTUnwrap(uncreatedRows.first { $0.kind == "delivery" })
    let expectedForget = String(localized: "send.recover.title", bundle: .lody) + " · " + String(localized: "send.forget.hint", bundle: .lody)
    let expectedRecover = String(localized: "send.recover.title", bundle: .lody) + " · " + String(localized: "send.recover.action", bundle: .lody)
    XCTAssertEqual(uncreatedDelivery.text, expectedForget)
    XCTAssertNotEqual(uncreatedDelivery.text, expectedRecover)
    XCTAssertTrue(uncreatedDelivery.actionable)
    XCTAssertTrue(uncreatedDelivery.attention)

    // Contrast with an already-created session's unknown pending turn, which remains recoverable.
    let createdRecord = record(
      sessionId: "s-created",
      sendId: "turn-created",
      startedAt: baseNow,
      phase: .unknown,
      creation: nil
    )
    let createdStore = await memoryStore(initial: [createdRecord])
    let createdSender = SessionSender(
      sessionId: "s-created",
      store: createdStore,
      services: makeServices(now: baseNow),
      inflight: OutboxInflight()
    )
    let createdPending = try JSONDecoder().decode(ChatPendingSend.self, from: Data(createdSender.pendingSendJSON.utf8))
    XCTAssertEqual(createdPending.creating, false)
    XCTAssertTrue(createdPending.isRecoverable)
    let createdDelivery = try XCTUnwrap(createdPending.rows(entries: [], now: baseNow).first { $0.kind == "delivery" })
    XCTAssertEqual(createdDelivery.text, expectedRecover)
  }

  func testForgetPendingInputRemovesUncreatedUnknownWithoutCallingForgetInputOrStartingFeed() async {
    let baseNow: Double = 1_700_000_000_000
    let ghostRecord = record(
      sessionId: "s-ghost",
      sendId: "turn-ghost",
      startedAt: baseNow,
      phase: .unknown,
      creation: #"{"sessionId":"s-ghost"}"#
    )
    let store = await memoryStore(initial: [ghostRecord])
    let inflight = OutboxInflight()
    var forgetCalls = 0
    var feedWatchCalls = 0

    let source = SessionSource(
      changes: [],
      read: {
        let sessions: [SessionItem] = store.snapshot.records.contains { $0.sessionId == "s-ghost" }
          ? [SessionItem.markedPending(SessionItem(id: "s-ghost", title: "Ghost", status: "idle", machineId: "m1"))]
          : []
        return SessionListState(
          userId: "u1",
          workspaceId: "w1",
          workspaces: [AuthWorkspace(id: "w1", name: "Workspace", slug: "ws", image: nil)],
          catalog: SessionCatalog(sessions: sessions)
        )
      },
      write: { _, _, _ in }
    )
    var env = SessionSendEnvironment(
      store: { _, _ in store },
      services: { self.makeServices(now: baseNow) },
      inflight: inflight,
      serverCreated: { _ in false },
      foreground: { _, _ in },
      control: { _ in "{}" },
      composer: SessionComposerService(
        options: { _, _ in CreationOptions(sessionId: "s-ghost", agents: [], capabilities: []) },
        tier: { _, _ in nil }
      )
    )
    env.forgetInput = { _, _, _, _ in
      forgetCalls += 1
      throw DataRuntime.notReady
    }
    let controller = SessionController(
      sessionId: "s-ghost",
      source: source,
      feed: SessionFeedService(
        watch: { _, _ in
          feedWatchCalls += 1
          return {}
        },
        reconnect: { _, _ in },
        cached: { _, _, _ in nil }
      ),
      environment: env,
      previewCache: SessionPreviewCache(observeMemoryWarning: false)
    )
    controller.loadViewIfNeeded()
    XCTAssertEqual(feedWatchCalls, 0, "Uncreated session must not start SessionFeed")
    XCTAssertEqual(store.snapshot.records.count, 1)

    await controller.performForgetPendingInput("turn-ghost", workspace: "w1", user: "u1")

    XCTAssertEqual(forgetCalls, 0, "Uncreated session removal must bypass runtime forgetInput")
    XCTAssertTrue(store.snapshot.records.isEmpty, "Uncreated unknown Outbox record must be removed locally")
    XCTAssertEqual(feedWatchCalls, 0, "Removing uncreated session must not spuriously start SessionFeed")

    // Created (creation == nil) unknown records still invoke forgetInput and abort removal if it fails.
    let createdRecord = record(
      sessionId: "s-created",
      sendId: "turn-created",
      startedAt: baseNow,
      phase: .unknown,
      creation: nil
    )
    let createdStore = await memoryStore(initial: [createdRecord])
    var createdForgetCalls = 0
    var shouldFailForget = true
    let createdSource = SessionSource(
      changes: [],
      read: {
        SessionListState(
          userId: "u1",
          workspaceId: "w1",
          workspaces: [AuthWorkspace(id: "w1", name: "Workspace", slug: "ws", image: nil)],
          catalog: SessionCatalog(sessions: [SessionItem(id: "s-created", title: "Created", status: "idle", machineId: "m1")])
        )
      },
      write: { _, _, _ in }
    )
    var createdEnv = env
    createdEnv.store = { _, _ in createdStore }
    createdEnv.serverCreated = { _ in true }
    createdEnv.forgetInput = { _, _, _, _ in
      createdForgetCalls += 1
      if shouldFailForget { throw DataRuntime.notReady }
    }
    let createdController = SessionController(
      sessionId: "s-created",
      source: createdSource,
      feed: SessionFeedService(watch: { _, _ in {} }, reconnect: { _, _ in }, cached: { _, _, _ in nil }),
      environment: createdEnv,
      previewCache: SessionPreviewCache(observeMemoryWarning: false)
    )
    createdController.loadViewIfNeeded()

    await createdController.performForgetPendingInput("turn-created", workspace: "w1", user: "u1")
    XCTAssertEqual(createdForgetCalls, 1)
    XCTAssertEqual(createdStore.snapshot.records.count, 1, "Failed runtime forgetInput on a created session must keep the record")

    shouldFailForget = false
    await createdController.performForgetPendingInput("turn-created", workspace: "w1", user: "u1")
    XCTAssertEqual(createdForgetCalls, 2)
    XCTAssertTrue(createdStore.snapshot.records.isEmpty, "Successful runtime forgetInput on a created session must remove the record")
  }
}

@MainActor
final class SessionDecisionTests: XCTestCase {
  func testOnlyDefiniteRejectionPermitsAnotherDispatch() async {
    let target = SessionItemTarget(entryId: "failure", itemId: "error", detail: "acp_provider_overloaded")
    for reply in ["{broken", #"{"state":"unknown"}"#, "cancel"] {
      let retry = SessionDecision(.retry)
      var calls: [String] = []
      let request: SessionDecision.Request = { _, id in
        calls.append(id)
        if id == "first" { return #"{"state":"not_sent"}"# }
        if reply == "cancel" { throw CancellationError() }
        return reply
      }
      for id in ["first", "second", "third"] {
        await retry.decide(target: target, enabled: true, entryId: "failure", itemId: "error", id: id, request: request)
      }
      XCTAssertEqual(calls, ["first", "second"])
      XCTAssertEqual(retry.attempt?.phase, "unknown")
      XCTAssertEqual(retry.state(target: nil, enabled: true, answered: [])["enabled"] as? Bool, false)
      XCTAssertTrue(retry.state(target: nil, enabled: true, answered: ["second"]).isEmpty)
    }
  }
}

final class RuntimeWatchdogTests: XCTestCase {
  func testNewGenerationsAndHeartbeatsDoNotResetStartupBudget() {
    var health = RuntimeHealth()
    health.started(at: 0)
    for time in [0.9, 20.9] {
      XCTAssertTrue(health.allowRestart(at: time))
      health.started(at: time)
    }
    health.acknowledged(at: 39)
    XCTAssertTrue(health.timedOut(at: 40))
    XCTAssertFalse(health.allowRestart(at: 40))
  }

  func testNestedSuspensionChargesOnlyForegroundTime() {
    var health = RuntimeHealth()
    health.started(at: 0)
    health.suspend(at: 10)
    health.suspend(at: 20)
    health.resume(at: 110)
    health.started(at: 110)
    health.acknowledged(at: 139)
    XCTAssertFalse(health.timedOut(at: 139))
    XCTAssertTrue(health.timedOut(at: 140))
  }
}

final class LocalStoreCompressionTests: XCTestCase {
  func testLargeUnicodeRowSurvivesReopenAndStaleGenerationCannotReplaceIt() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("catalog.sqlite")
    let store = LocalStore(url: url)
    let stale = store.generation
    try store.clear()
    let text = String(repeating: "large body 👩🏽‍💻 with 中文\n", count: 1024)
    try store.write("large", text)
    let writes = store.cacheWriteCount
    try store.write("large", text)
    XCTAssertEqual(store.cacheWriteCount, writes)
    try store.write("large", "stale", generation: stale)
    XCTAssertEqual(try LocalStore(url: url).read("large"), text)
  }
}
