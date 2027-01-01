import LodyCore
import os
import UIKit
import XCTest
@testable import LodyKit

private extension OutboxCacheCoverage {
  var users: Set<String> { Set(copies.values.filter { !$0.queued }.map(\.input.sendId)) }
  var queued: Set<String> { Set(copies.values.filter(\.queued).map(\.input.sendId)) }
}

extension OutboxStore {
  /// Supply a completed write for tests of the dispatcher and receipt ordering.
  /// Payload tests below use the actual decoder and retain the write-time record.
  func cacheCommitted(sessionId: String, users: Set<String>, queued: Set<String>) {
    var copies: [OutboxRecord.Key: OutboxCacheCoverage.Copy] = [:]
    for record in snapshot.turns(sessionId) where users.contains(record.sendId) || queued.contains(record.sendId) {
      copies[record.key] = .init(input: record, queued: !users.contains(record.sendId))
    }
    cacheCommitted(sessionId: sessionId, copies: copies)
  }
}

func legacyOutboxFixture(_ records: [OutboxRecord]) throws -> String {
  let encoder = JSONEncoder()
  encoder.outputFormatting = .withoutEscapingSlashes
  return String(decoding: try encoder.encode(records), as: UTF8.self)
}

final class OutboxRecoveryTests: XCTestCase {
  private func migrate(_ records: [OutboxRecord]) throws -> [OutboxRecord] {
    let saved = try XCTUnwrap(OutboxRecord.legacy(legacyOutboxFixture(records)))
    return saved.records.map { $0.recovered(awaitingConfirmation: "confirm") }
  }

  private func record(_ phase: String) -> OutboxRecord {
    OutboxRecord(session: ["id": .string("session")], send: [
      "id": .string("input-\(phase)"), "text": .string("hello"), "phase": .string(phase),
      "choice": .object([:]), "attachments": .array([]), "creation": .string("payload"),
    ])
  }

  func testInterruptedWritesRequireReconciliationAndNeverReplayCreation() throws {
    let waiting = record("waiting")
    let creating = record("creating")
    let sending = record("sending").with(phase: .sending, dropCreation: true)
    var malformed = waiting
    malformed.send["attachments"] = nil
    var missingPhase = record("legacy")
    missingPhase.send["phase"] = nil
    let restored = try migrate([waiting, creating, malformed, sending, missingPhase, record("uploaded")])
    XCTAssertEqual(restored, [waiting, creating.with(phase: .unknown, reason: "confirm"),
                              sending.with(phase: .unknown, reason: "confirm"),
                              missingPhase.with(phase: .unknown, reason: "confirm"), record("uploaded")])
    XCTAssertEqual(try migrate(restored), restored)
  }

  func testDuplicateRestoreKeepsLastSavedPhaseWithoutReplayingTheOlderWaitingCopy() throws {
    let original = record("waiting")
    let latest = original.with(phase: .sending, dropCreation: true)
    XCTAssertEqual(try migrate([original, record("queued"), latest]),
                   [latest.with(phase: .unknown, reason: "confirm"), record("queued")])
  }

  func testLegacyReferencesNeedANewTapAndPermanentFailureSurvivesRestart() throws {
    var legacy = record("waiting")
    legacy.send["literalReferences"] = .bool(true)
    var rejected = record("failed")
    rejected.send["reasonCode"] = .string("project_unavailable")
    let restored = try migrate([legacy, rejected])
    XCTAssertEqual(restored.first, record("waiting").with(phase: .failed, reason: "mention_expansion_failed"))
    XCTAssertEqual(restored.last?.isPermanentCreationFailure, true)
    XCTAssertEqual(restored.last?.creationRejectReason?.isRetryableCreation, false)
  }
}

@MainActor
final class StuckLocalWorkingStateTests: XCTestCase {
  private func memoryStore(initial: [OutboxRecord]) async -> OutboxStore {
    let entries = initial.enumerated().map { OutboxEntry(position: Int64($0.offset), record: $0.element) }
    let persistence = OutboxPersistence(
      generation: { _ in 1 },
      read: { _ in entries },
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
      inspect = { params in
        .init(state: try await reconcile(params.sessionId, params.inputId, params.readOnly == true, params.steerTarget))
      }
    }
    return OutboxServices(
      createSession: { _ in .unknown(.init()) },
      ensureSession: ensureSession,
      sendSessionTurn: { _, _ in .unknown(.init(id: "")) },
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
      return .init(state: .settled)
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
      #"{"id":"b","role":"user","status":"done","finished":true,"items":[{"itemId":"t","type":"text","text":"local b"}]}"#.utf8))
    let a = try JSONDecoder().decode(ChatEntry.self, from: Data(
      #"{"id":"a","role":"user","status":"done","finished":true,"items":[{"itemId":"t","type":"text","text":"local a"}]}"#.utf8))
    var empty = a
    empty.items = []
    let response = ChatRow(id: "r:t", entryID: "r", kind: "text", text: "reply")
    let first = ChatRow(id: "a:user", entryID: "a", kind: "user", text: "local a")
    let second = ChatRow(id: "b:user", entryID: "b", kind: "user", text: "local b")
    func visible(_ entries: [ChatEntry], _ history: [ChatRow]) -> [String] {
      let projection = ChatLocalMessages(pending: turns, entries: entries)
      let rows = projection.rows(merging: history, now: 1_000)
      XCTAssertEqual(Set(rows.map(\.id)).count, rows.count)
      return rows.filter { $0.kind == "user" || $0.kind == "text" }.map { row in
        row.kind == "user" && row.author.isEmpty ? "history " + row.entryID : row.text
      }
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
    ],"queuedMessages":[{"cid":"q","id":"b","task":"合入吧"}]}
    """#
    let proof = OutboxCacheCoverage(page, turns: turns)
    XCTAssertTrue(proof.users.isEmpty)
    XCTAssertEqual(proof.queued, ["b"])
    let store = await memoryStore(initial: turns)
    store.cacheCommitted(sessionId: "s1", copies: proof.copies)
    try await store.put(a.awaitingTranscriptEntry()).value
    try await store.put(b.markingQueued()).value
    try await store.put(photo.awaitingTranscriptEntry()).value
    XCTAssertEqual(store.snapshot.records.map(\.sendId), ["a", "photo"])
    let valid = #"{"v":1,"entries":[{"id":"a","role":"user","status":"done","finished":true,"items":[{"itemId":"t","type":"text","text":"合入吧"}]}]}"#
    let committed = OutboxCacheCoverage(valid, turns: turns)
    XCTAssertEqual(committed.users, ["a"])
    store.cacheCommitted(sessionId: "s1", copies: committed.copies)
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
    quoted.send["text"] = .string("caption")
    quoted.send["quotes"] = .array([.object(["id": .string("quoted"), "text": .string("source")])])
    let partial = #"{"v":1,"entries":[{"id":"q","role":"user","status":"handled","finished":true,"items":[{"itemId":"t","type":"text","text":"caption"}]}]}"#
    let complete = #"{"v":1,"entries":[{"id":"q","role":"user","status":"handled","finished":true,"items":[{"itemId":"t","type":"text","text":"caption\n\nsource","references":[{"start":9,"end":15,"kind":"message_quote","target":"quoted","quote":"source"}]}]}]}"#
    XCTAssertTrue(OutboxCacheCoverage(partial, turns: [quoted]).users.isEmpty)
    XCTAssertEqual(OutboxCacheCoverage(complete, turns: [quoted]).users, ["q"])
  }

  func testSameCountCannotReplaceAnAttachmentOrQuoteAcrossReopen() async throws {
    var input = record(sendId: "photo", startedAt: 1).awaitingTranscriptEntry()
    input.send["text"] = .string("caption")
    input.send["quotes"] = .array([.object(["id": .string("snapshot"), "text": .string("quote")])])
    input.send["attachments"] = .array(["a", "b"].map {
      .object(["id": .string($0), "name": .string("doc"), "kind": .string("file"), "uri": .string("file:///" + $0)])
    })
    let files: [[String: OutboxValue]] = ["first", "second"].map {
      ["type": .string("file"), "fileId": .string($0), "storageSessionId": .string("s1")]
    }
    XCTAssertThrowsError(try input.recordingUploads([files[0]]))
    let resolved = try input.recordingUploads(files)
    let store = await memoryStore(initial: [resolved])
    let sender = SessionSender(sessionId: "s1", store: store, services: makeServices(now: 10), inflight: OutboxInflight())
    let pending = try ChatPendingSend.decodeList(sender.pendingSendJSON)
    let page = #"""
    {"v":1,"entries":[{"id":"photo","role":"user","status":"handled","finished":true,"items":[
      {"type":"file","itemId":"a","file":{"id":"first","fileName":"doc","storageSessionId":"s1"}},
      {"type":"file","itemId":"b","file":{"id":"second","fileName":"doc","storageSessionId":"s1"}},
      {"type":"text","itemId":"t","text":"caption\n\nquote","references":[{"kind":"message_quote","quote":"quote","target":"snapshot","start":9,"end":14}]}]}]}
    """#
    struct Page: Decodable { let entries: [ChatEntry] }
    for (key, changed) in [("first", "third"), ("s1", "s2"), ("snapshot", "old"),
                            (#""quote":"quote""#, #""quote":"other""#), ("caption", "truncated")] {
      let stale = page.replacingOccurrences(of: key, with: changed)
      let copy = OutboxCacheCoverage(stale, turns: [resolved])
      store.cacheCommitted(sessionId: "s1", copies: copy.copies)
      XCTAssertEqual(store.snapshot.record(input.key), resolved)
      let entries = try JSONDecoder().decode(Page.self, from: Data(stale.utf8)).entries
      let rows = ChatLocalMessages(pending: pending, entries: entries).rows(merging: [], now: 11)
      XCTAssertEqual(rows.first?.attachments.map(\.localID), ["a", "b"])
      XCTAssertEqual(rows.first { $0.kind == "user" }?.references.first?.target, "snapshot")
    }
    let reversed = try input.recordingUploads(files.reversed())
    XCTAssertTrue(OutboxCacheCoverage(page, turns: [reversed]).copies.isEmpty)
    XCTAssertTrue(OutboxCacheCoverage(page, turns: [input]).copies.isEmpty)
    store.cacheCommitted(sessionId: "s1", copies: OutboxCacheCoverage(page, turns: [resolved]).copies)
    XCTAssertNil(store.snapshot.record(input.key))
  }

  func testQueueSteerBridgeSurvivesEmptyWindowsAndNeverDispatchesAfterReopen() async throws {
    for paused in [false, true] {
      let id = paused ? "queue-resend:a" : "a"
      var original = record(sendId: "a", startedAt: 1).markingQueued()
      original.send["text"] = .string("step")
      original.send["quotes"] = .array([.object(["id": .string("quote"), "text": .string("source")])])
      original.send["attachments"] = .array([.object([
        "id": .string("local"), "kind": .string("file"), "name": .string("doc"), "uri": .string("file:///doc"),
      ])])
      original = try original.recordingUploads([["type": .string("file"), "fileId": .string("file")]])
      let store = await memoryStore(initial: paused ? [] : [original])
      let sender = SessionSender(sessionId: "s1", store: store, services: makeServices(now: 5), inflight: OutboxInflight())
      sender.update(.init(userId: "u", session: SessionItem(id: "s1", title: "Chat", status: "running", machineId: "m")))
      let item = QueuedMessageItem(
        cid: "row", id: "a", task: "step", displayText: "step", editText: "step",
        quotes: [.init(id: "quote", text: "source")],
        attachments: [.init(editId: "kept:0", type: "file", fileName: "doc", fileId: "file")], paused: paused
      )
      if !paused {
        var partial = item
        partial.attachments = []
        do {
          _ = try await sender.stageQueueHandoff(partial, steerTarget: "assistant-1")
          XCTFail("Cannot replace a full local copy with a partial queue snapshot")
        } catch OutboxError.invalidRecord {}
        XCTAssertEqual(store.snapshot.record(original.key), original)
      }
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
      let queued = ChatLocalMessages(pending: turns, entries: [], queue: [item])
      XCTAssertTrue(queued.rows(merging: [], now: 7).isEmpty)
      XCTAssertFalse(queued.hidesQueueItem(id: item.id, cid: item.cid))
      // Both mq and the Roost history window are empty, including at applied.
      let gap = ChatLocalMessages(pending: turns, entries: [], queue: [])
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

  func testHostQueueSteerWithoutReceiptStaysInspectableAcrossAnOfflineRestart() async throws {
    let store = await memoryStore(initial: [])
    let session = SessionItem(id: "s1", title: "Chat", status: "running", machineId: "m1")
    let revision = String(repeating: "b", count: 64)
    let item = QueuedMessageItem(cid: "qr1:" + revision, revision: revision, id: "draft",
                                 task: "guide", displayText: "guide", editText: "guide")
    var services = makeServices(now: 10)
    services.sendSessionTurn = { _, _ in XCTFail("Steer cannot become a new send"); throw OutboxError.invalidRecord }
    let sender = SessionSender(sessionId: "s1", store: store, services: services, inflight: OutboxInflight())
    sender.update(.init(userId: "u", connected: true, session: session, context: .init(live: true)))
    let move = try await sender.stageQueueHandoff(item, steerTarget: "target")
    defer { move.finish() }
    let staged = try XCTUnwrap(sender.record)
    let live = try ChatPendingSend.decodeList(sender.pendingSendJSON)
    XCTAssertEqual(live.first?.status, String(localized: "native.chat.message.guide.confirming", bundle: .lody))
    XCTAssertTrue(sender.canSend)
    let reopened = await memoryStore(initial: store.snapshot.records)
    let next = SessionSender(sessionId: "s1", store: reopened, services: services, inflight: OutboxInflight())
    next.update(.init(userId: "u", session: session))
    let pending = try ChatPendingSend.decodeList(next.pendingSendJSON)
    let projection = ChatLocalMessages(pending: pending, entries: [], queue: [item])
    let rows = projection.rows(merging: [], now: 11)
    XCTAssertEqual(rows.filter { $0.kind == "user" }.map(\.text), ["guide"])
    XCTAssertEqual(rows.first { $0.kind == "delivery" }?.text,
                   String(localized: "native.chat.message.guide.unknown", bundle: .lody))
    XCTAssertTrue(projection.hidesQueueItem(id: item.id, cid: item.cid))
    XCTAssertFalse(projection.hidesQueueItem(id: item.id, cid: "qr1:" + String(repeating: "c", count: 64)))
    XCTAssertTrue(try XCTUnwrap(next.record).canResolve)
    XCTAssertFalse(staged.canCopySteer)
    XCTAssertTrue(staged.needsQueueRecovery)
    XCTAssertNil(staged.steerDelivery)
    XCTAssertEqual(next.record?.recoveryRequest(readOnly: true).queueOperationId, move.operationId)
    reopened.cacheCommitted(sessionId: session.id, users: [item.id], queued: [])
    XCTAssertEqual(next.record, staged, "History alone cannot confirm the owner's handoff")
  }

  func testPausedQueueRecoveryReturnsToTheOriginalIDWithoutTakingTheComposer() async throws {
    let store = await memoryStore(initial: [])
    let inflight = OutboxInflight()
    let session = SessionItem(id: "s1", title: "Chat", status: "running", machineId: "m1")
    let revision = String(repeating: "a", count: 64)
    let item = QueuedMessageItem(cid: "qr1:" + revision, revision: revision, id: "draft",
                                 task: "pause", displayText: "pause", editText: "pause", paused: true)
    var services = makeServices(now: 12)
    services.sendSessionTurn = { _, _ in XCTFail("A queue snapshot cannot send"); throw OutboxError.invalidRecord }
    services.reconcilePendingInput = { request in
      XCTAssertFalse(inflight.contains("s1"))
      XCTAssertTrue(inflight.isInspecting("s1"))
      XCTAssertEqual(request.inputId, "queue-resend:draft")
      XCTAssertEqual(request.queueSourceId, item.id)
      XCTAssertEqual(request.queueSourceCid, item.cid)
      XCTAssertEqual(request.queueSourceRevision, item.revision)
      XCTAssertEqual(request.steerTarget, "target")
      XCTAssertNotEqual(request.readOnly, true)
      return .init(state: .queued)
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
    let operation = try XCTUnwrap(payload["queueOperationId"] as? String)
    XCTAssertEqual(staged.recoveryRequest(readOnly: false).queueOperationId, operation)
    for other in [nil, "previous-operation"] as [String?] {
      store.receiveSteer(.init(inputId: staged.sendId, targetId: "target", queueOperationId: other,
                                delivery: .accepted), sessionId: "s1")
      XCTAssertEqual(sender.record, staged)
    }
    XCTAssertEqual(staged.applyingReconcileResult(.notSaved), .unchanged)
    let detached = await memoryStore(initial: [staged])
    services.scheduleScan = { $0() }
    let detachedSlot = OutboxInflight()
    let observer = OutboxDispatcher(services: services, inflight: detachedSlot, foreground: "s1") { $0 }
    var stale = OutboxForeground(live: true)
    stale.watermarks.machineId = "other"
    observer.update(store: detached, inputs: .init(userId: "u", connected: true, context: stale))
    XCTAssertFalse(detachedSlot.isInspecting("s1"))
    XCTAssertEqual(detached.snapshot.records, [staged])
    observer.update(store: nil, inputs: .init())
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

  func testUnwrittenBackgroundInputWaitsForLivePresenceAfterOfflineChecks() async throws {
    for live in [false, true] {
      var original = record(startedAt: 5, phase: .waiting)
      original.session["machineId"] = .string("m1")
      let store = await memoryStore(initial: [original])
      let inflight = OutboxInflight()
      var services = makeServices(now: 12)
      services.scheduleScan = { $0() }
      services.sleep = { _ in }
      let ready = OSAllocatedUnfairLock(initialState: false)
      services.sendSessionTurn = { payload, _ in
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any])
        let id = try XCTUnwrap(fields["id"] as? String)
        if ready.withLock({ $0 }) { return .queued(.init(id: id)) }
        return .notSent(.init(reason: "session_not_ready", id: original.sendId))
      }
      let dispatcher = OutboxDispatcher(services: services, inflight: inflight) { $0 }
      let (states, signal) = AsyncStream.makeStream(of: OutboxPhase.self)
      dispatcher.settled = {
        if let phase = store.snapshot.record(original.key)?.typedPhase { signal.yield(phase) }
      }
      defer {
        dispatcher.update(store: nil, inputs: .init())
        signal.finish()
      }
      var inputs = OutboxDispatcher.Inputs(userId: "u", connected: true, presenceLive: live)
      dispatcher.update(store: store, inputs: inputs)
      var attempts = states.makeAsyncIterator()
      for _ in 0..<OutboxDispatcher.maxSendSyncRetries {
        let phase = await attempts.next()
        XCTAssertEqual(phase, .waiting)
      }
      let exhausted = await attempts.next()
      XCTAssertEqual(exhausted, live ? .failed : .waiting)
      if live { continue }
      let retained = try XCTUnwrap(store.snapshot.record(original.key))
      XCTAssertEqual(retained.send["text"], original.send["text"])
      XCTAssertNil(retained.ownedRequest)
      XCTAssertTrue(store.hasSavedInput(original.key))

      // Catalog updates alone are not a connection. An independent turn
      // can still proceed without waiting for machine presence.
      ready.withLock { $0 = true }
      let other = record(sessionId: "other", sendId: "unrelated", startedAt: 6, phase: .waiting)
      try await store.put(other).value
      inputs.catalogRevision += 1
      dispatcher.update(store: store, inputs: inputs)
      XCTAssertFalse(inflight.contains("s1"))
      guard inflight.contains("other") else { return XCTFail("An independent send was blocked") }
      await waitUntil(store) { $0.contains { $0.key == other.key && $0.typedPhase == .queued } }
      XCTAssertEqual(store.snapshot.record(original.key), retained)

      // The transport recovered with no machines online. No new draft or
      // target is needed to complete the explicitly unwritten input.
      inputs.presenceLive = true
      dispatcher.update(store: store, inputs: inputs)
      guard inflight.contains("s1") else { return XCTFail("An unwritten input never resumed") }
      await waitUntil(store) { $0.first?.typedPhase == .queued }
      XCTAssertEqual(store.snapshot.record(original.key)?.send["text"], original.send["text"])
    }
  }

  func testOnlyActiveChecksUseBackgroundReserves() async throws {
    let limit = OutboxDispatcher.maxSessionReserves
    let held = (0...limit).map { i in
      var turn = record(sessionId: "chat-\(i)", sendId: "input-\(i)", startedAt: 1, phase: .unknown)
      turn.session["machineId"] = .string("m1")
      turn.send["ownedRequest"] = .string("{\"operationId\":\"dispatch:input-\(i)\"}")
      turn.send["ownedRevision"] = .string("qr1:original-\(i)")
      return turn
    }
    let store = await memoryStore(initial: held)
    var services = makeServices(now: 3, reconcile: { _, _, _, _ in .pending })
    services.sleep = { _ in }
    services.scheduleScan = { $0() }
    var ready = record(sessionId: "ready", sendId: "independent", startedAt: 2, phase: .waiting)
    ready.session["machineId"] = .string("m1")
    services.sendSessionTurn = { _, _ in .queued(.init(id: ready.sendId)) }
    let inflight = OutboxInflight()
    let dispatcher = OutboxDispatcher(services: services, inflight: inflight) { $0 }
    defer { dispatcher.update(store: nil, inputs: .init()) }
    dispatcher.update(store: store, inputs: .init(userId: "user", connected: true, onlineMachines: ["m1"]))
    XCTAssertEqual(held.filter { inflight.isReconciling($0.sessionId) }.count, limit)
    await waitUntil(store) { $0.allSatisfy(\.handoffBlocked) }
    await store.flush()
    XCTAssertFalse(held.contains { inflight.contains($0.sessionId) })

    // No reconnect or removal. Idle failed checks must release their slots.
    try await store.put(ready).value
    dispatcher.schedule()
    guard inflight.contains(ready.sessionId) else { return XCTFail("Finished checks still fill the pool") }
    await waitUntil(store) { $0.contains { $0.key == ready.key && $0.typedPhase == .queued } }
    for turn in held {
      let retained = try XCTUnwrap(store.snapshot.record(turn.key))
      XCTAssertTrue(retained.handoffBlocked)
      XCTAssertEqual(retained.ownedRequest, turn.ownedRequest)
    }
  }

  func testTransferredInputsCannotFillTheReservesOrRedirectARecovery() async {
    let held = (0..<OutboxDispatcher.maxSessionReserves).map { i in
      var turn = record(sessionId: "old-\(i)", sendId: "turn-\(i)", startedAt: 1, phase: .unknown)
      turn.session["machineId"] = .string("original")
      return turn
    }
    let ready = record(sessionId: "ready", sendId: "independent", startedAt: 2, phase: .waiting)
    let store = await memoryStore(initial: held + [ready])
    var services = makeServices(now: 3, reconcile: { _, _, _, _ in
      XCTFail("A transferred input cannot be checked on the new machine")
      return .pending
    })
    services.scheduleScan = { $0() }
    services.sendSessionTurn = { _, _ in .queued(.init(id: ready.sendId)) }
    let inflight = OutboxInflight()
    let dispatcher = OutboxDispatcher(services: services, inflight: inflight) { $0 }
    defer { dispatcher.update(store: nil, inputs: .init()) }
    let marks = Dictionary(uniqueKeysWithValues: held.map { ($0.sessionId, CatalogSessionWatermarks(machineId: "other")) })
    dispatcher.update(store: store, inputs: .init(userId: "user", connected: true, sessionWatermarks: marks))
    XCTAssertFalse(held.contains { inflight.contains($0.sessionId) })
    guard inflight.contains(ready.sessionId) else { return XCTFail("The independent session could not start") }
    await waitUntil(store) { $0.contains { $0.key == ready.key && $0.typedPhase == .queued } }
    XCTAssertTrue(held.allSatisfy { store.snapshot.record($0.key) == $0 })
  }

  func testTargetReturningAfterLocalSyncRechecksOnlyTheFrozenRequest() async throws {
    for background in [false, true] {
      var original = record(startedAt: 5, phase: .unknown)
      original.session["machineId"] = .string("m1")
      original.send["ownedRequest"] = .string(#"{"operationId":"dispatch:turn-1"}"#)
      original.send["ownedRevision"] = .string("qr1:original")
      let store = await memoryStore(initial: [original])
      let inflight = OutboxInflight()
      var services = makeServices(now: 12)
      services.sleep = { _ in }
      services.scheduleScan = { $0() }
      services.sendSessionTurn = { _, _ in XCTFail("Recovery started a new send"); throw OutboxError.invalidRecord }
      let reachable = OSAllocatedUnfairLock(initialState: false)
      services.reconcilePendingInput = { request in
        XCTAssertEqual(request.inputId, original.sendId)
        XCTAssertEqual(request.ownedRequest, original.ownedRequest)
        XCTAssertEqual(request.ownedRevision, original.ownedRevision)
        XCTAssertNotEqual(request.readOnly, true)
        return .init(state: reachable.withLock { $0 } ? .settled : .pending)
      }
      let dispatcher = OutboxDispatcher(services: services, inflight: inflight, foreground: background ? nil : "s1") { $0 }
      store.onChange = { [weak dispatcher] in dispatcher?.schedule() }
      var inputs = OutboxDispatcher.Inputs(userId: "u", connected: true, onlineMachines: ["m1"], context: .init(live: true))
      // A stale live page can outlast either a transfer or an archive.
      // Inspect the slot before an asynchronous task can release it.
      for marks in [CatalogSessionWatermarks(machineId: "m2"), .init(archived: true, machineId: "m1")] {
        var stale = inputs
        stale.context.watermarks = marks
        stale.sessionWatermarks["s1"] = marks
        dispatcher.update(store: store, inputs: stale)
        XCTAssertFalse(inflight.contains("s1"))
        XCTAssertEqual(store.snapshot.record(original.key), original)
      }
      dispatcher.update(store: store, inputs: inputs)
      await waitUntil(store) { $0.first?.handoffBlocked == true }
      await store.flush()

      // A stale live page, repeated heartbeats and a different host coming
      // online must not replenish an exhausted budget for this input.
      for online in [["m1"], ["m2", "m1"], ["m2"]] {
        inputs.onlineMachines = Set(online)
        inputs.catalogRevision += 1
        dispatcher.update(store: store, inputs: inputs)
        XCTAssertFalse(inflight.contains("s1"))
        XCTAssertEqual(store.snapshot.record(original.key)?.handoffBlocked, true)
      }

      // Keep the same catalog revision and local live state. Only the
      // original target's presence changes, as on offline cold start.
      reachable.withLock { $0 = true }
      inputs.onlineMachines.insert("m1")
      dispatcher.update(store: store, inputs: inputs)
      guard inflight.contains("s1") else {
        XCTFail("Target came back but the original request stayed blocked")
        continue
      }
      await waitUntil(store) { $0.first?.awaitingTranscript == true }
      await store.flush()
      let resolved = try XCTUnwrap(store.snapshot.record(original.key))
      XCTAssertTrue(resolved.releasesComposer)
      XCTAssertEqual(resolved.ownedRevision, original.ownedRevision)
      XCTAssertEqual(resolved.send["text"], original.send["text"])
    }
  }

  func testStalledHandoffCanBeCheckedOrRemovedAfterAReplyWithoutSendingItAgain() async throws {
    for guide in [false, true] {
      let store = await memoryStore(initial: [])
      let session = SessionItem(id: "s1", title: "Chat", status: "running", machineId: "m1")
      var services = makeServices(now: 12)
      services.sleep = { _ in }
      services.sendSessionTurn = { _, _ in XCTFail("A queue snapshot cannot send"); throw OutboxError.invalidRecord }
      services.reconcilePendingInput = { _ in .init(state: .pending) }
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
      try await sender.applyReconcileResult(.init(state: .notSaved), for: "draft")
      XCTAssertEqual(sender.record, blocked)
      if guide {
        try await sender.applyReconcileResult(.init(state: .settled), for: "draft")
      } else {
        try await sender.discardPending("draft")
      }
      XCTAssertNil(sender.record)
      XCTAssertTrue(sender.canSend)
    }
  }

  func testUnconfirmedLegacyPromotionChecksTheSameTargetAfterReopen() async throws {
    let input = guide("direction").recordingSteer(.rejected)
    let original = await memoryStore(initial: [input])
    let interrupted = try XCTUnwrap(original.snapshot.records.first)
    guard case .update(let pending) = interrupted.applyingReconcileResult(.pending) else { return XCTFail() }
    let reopened = await memoryStore(initial: [pending])
    let recovered = try XCTUnwrap(reopened.snapshot.records.first)
    let request = recovered.recoveryRequest(readOnly: false)
    XCTAssertEqual(request.inputId, "direction")
    XCTAssertEqual(request.steerTarget, "assistant-1")
    XCTAssertEqual(request.repairDispatch, true)
    XCTAssertNotEqual(request.readOnly, true)
    guard case .update(let confirmed) = recovered.applyingReconcileResult(.steerWaiting) else { return XCTFail() }
    XCTAssertFalse(confirmed.needsHandoffRecovery)
    XCTAssertFalse(confirmed.needsSteerInspection)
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
      services.sendSessionTurn = { _, _ in XCTFail("The original turn has already been written"); throw OutboxError.invalidRecord }
      services.reconcilePendingInput = { request in
        XCTAssertEqual(request.inputId, "direction")
        XCTAssertNil(request.steerTarget)
        XCTAssertNil(request.queueSourceId)
        XCTAssertEqual(request.repairDispatch, true)
        XCTAssertNotEqual(request.readOnly, true)
        XCTAssertFalse(inflight.contains("s1"))
        return .init(state: observed)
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
        return .init(state: guide ? .steerApplied : .accepted)
      }
      services.sendSessionTurn = { _, _ in XCTFail("Reopening must not write history"); throw OutboxError.invalidRecord }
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

  func testHistoryDoesNotEraseTheNextQueueRevisionAfterHandoff() throws {
    let chat = LodyChatView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let old = "qr1:" + String(repeating: "1", count: 64)
    let edit = "qr1:" + String(repeating: "2", count: 64)
    chat.transcript.entries = [try JSONDecoder().decode(ChatEntry.self, from: Data(
      #"{"id":"turn","role":"user","status":"handled","finished":true,"inputRevision":"\#(old)","items":[{"itemId":"t","type":"text","text":"first"}]}"#.utf8))]
    chat.hasAuthoritativeQueue = true
    chat.queuedItems = [QueuedMessageItem(cid: edit, id: "turn", task: "edited", displayText: "edited", editText: "edited")]
    XCTAssertFalse(chat.localMessages().hidesQueueItem(id: "turn", cid: edit))
  }

  func testNativeChipAndResolvedReferenceNeedTheSameTargetInHistoryAndQueue() throws {
    var input = record(sendId: "turn", startedAt: 1)
    input.send["text"] = .string("@session:original")
    input.send["displayText"] = .string("@topic")
    input.send["references"] = .array([.object(["kind": .string("mention"), "start": .number(0), "end": .number(6)])])
    input.send["copyText"] = .string("[@topic](lody://session/original)")
    let ref = #"{"kind":"session","target":"original","start":0,"end":6}"#
    let rows = #"{"v":1,"entries":[{"id":"turn","role":"user","status":"handled","finished":true,"items":[{"itemId":"t","type":"text","text":"@topic","copyText":"[@topic](lody://session/original)","references":[\#(ref)]}]}]}"#
    let queue = #"{"v":1,"entries":[],"queuedMessages":[{"id":"turn","cid":"queue","displayText":"@topic","editText":"[@topic](lody://session/original)","references":[\#(ref)]}]}"#
    XCTAssertEqual(OutboxCacheCoverage(rows, turns: [input]).users, ["turn"])
    XCTAssertEqual(OutboxCacheCoverage(queue, turns: [input.markingQueued()]).queued, ["turn"])
    for page in [rows, queue] {
      for corrupt in [page.replacingOccurrences(of: "original", with: "other"),
                      page.replacingOccurrences(of: #""target":"original""#, with: #""target":"other""#),
                      page.replacingOccurrences(of: #""end":6"#, with: #""end":41"#)] {
        XCTAssertTrue(OutboxCacheCoverage(corrupt, turns: [input]).copies.isEmpty)
      }
    }
    input.send["references"] = nil
    input.send["copyText"] = nil
    input.send["displayText"] = nil
    input.send["text"] = .string("#41")
    let inferred = ##"{"v":1,"entries":[{"id":"turn","role":"user","status":"handled","finished":true,"items":[{"itemId":"t","type":"text","text":"#41","references":[{"start":0,"end":3,"kind":"issue"}]}]}]}"##
    XCTAssertEqual(OutboxCacheCoverage(inferred, turns: [input]).users, ["turn"])
    input.send["text"] = .string("@spec.md")
    let wrongPath = #"{"v":1,"entries":[{"id":"turn","role":"user","status":"handled","finished":true,"items":[{"itemId":"t","type":"text","text":"@spec.md","copyText":"@spec.md","references":[{"start":0,"end":8,"kind":"file","target":"other.md"}]}]}]}"#
    XCTAssertTrue(OutboxCacheCoverage(wrongPath, turns: [input]).copies.isEmpty)
  }

  func testPartialQueueAndHistoryCannotDisplaceTheOnlyCompleteLocalCopy() throws {
    let revision = "qr1:" + String(repeating: "a", count: 64)
    let draft = ChatPendingSend(id: "a", text: "original", attachments: [], status: "Syncing", queue: true,
                                phase: "queued", awaitingTranscript: true, inputRevision: revision)
    let user = try JSONDecoder().decode(ChatEntry.self, from: Data(
      #"{"id":"a","role":"user","status":"pending_apply","finished":true,"inputRevision":"\#(revision)","items":[{"itemId":"t","type":"text","text":"partial"}]}"#.utf8))
    let incomplete = QueuedMessageItem(cid: revision, id: "a", task: "partial", displayText: "partial", editText: "partial")
    let projection = ChatLocalMessages(pending: [draft], entries: [user], queue: [incomplete])
    let rows = projection.rows(merging: ChatTranscript(entries: [user]).rows(now: 12, hasLivePrompt: false), now: 12)
    XCTAssertTrue(projection.hidesQueueItem(id: "a", cid: revision))
    XCTAssertEqual((rows.filter { $0.kind == "user" }.map(\.text) + projection.localQueue.map(\.text)), ["original"])
    var legacy = draft
    legacy.queue = nil
    legacy.inputRevision = nil
    legacy.queueSourceCid = "q"
    legacy.queueSourceRevision = "first"
    legacy.guide = true
    legacy.phase = "unknown"
    legacy.awaitingTranscript = nil
    let next = QueuedMessageItem(cid: "q", revision: "second", id: "a", task: "original", displayText: "original", editText: "original")
    let conflict = ChatLocalMessages(pending: [legacy], entries: [], queue: [next])
    XCTAssertFalse(conflict.hidesQueueItem(id: "a", cid: "q"))
    XCTAssertEqual(conflict.rows(merging: [], now: 2).compactMap(\.pendingAction), [.inspect])

    var lost = draft
    lost.inputRevision = nil
    lost.phase = "unknown"
    lost.awaitingTranscript = nil
    let unknown = ChatLocalMessages(pending: [lost], entries: [user])
    let both = unknown.rows(merging: ChatTranscript(entries: [user]).rows(now: 12, hasLivePrompt: false), now: 12)
    XCTAssertEqual(both.filter { $0.kind == "user" }.map(\.text), ["partial", "original"])
    XCTAssertEqual(both.compactMap(\.pendingAction), [.inspect])
  }

  func testStaleCacheContentCannotReleaseANewerRevision() async throws {
    var turn = record(sendId: "a", startedAt: 1).awaitingTranscriptEntry()
    turn.send["text"] = .string("second")
    let store = await memoryStore(initial: [turn])
    let stale = #"{"v":1,"entries":[{"id":"a","role":"user","status":"handled","finished":true,"items":[{"type":"text","itemId":"t","text":"first"}]}]}"#
    let coverage = OutboxCacheCoverage(stale, turns: [turn])
    store.cacheCommitted(sessionId: "s1", copies: coverage.copies)
    XCTAssertEqual(store.snapshot.record(turn.key)?.send["text"], .string("second"))
  }

  func testCommittedPageCanOnlyTakeOverItsWriteTimeInput() async throws {
    let first = record(sendId: "a", startedAt: 1)
    let page = #"{"v":1,"entries":[{"id":"a","role":"user","status":"handled","finished":true,"items":[{"type":"text","itemId":"t","text":"合入吧"}]}]}"#
    let copy = OutboxCacheCoverage(page, turns: [first])
    XCTAssertEqual(copy.users, ["a"])
    for commitFirst in [false, true] {
      let store = await memoryStore(initial: [first])
      var next = first.awaitingTranscriptEntry()
      next.send["choice"] = .object(["modelId": .string("updated")])
      if commitFirst { store.cacheCommitted(sessionId: "s1", copies: copy.copies) }
      try await store.put(next, replacing: first).value
      if !commitFirst { store.cacheCommitted(sessionId: "s1", copies: copy.copies) }
      XCTAssertEqual(store.snapshot.record(first.key), next)
      let fresh = OutboxCacheCoverage(page, turns: [next])
      store.cacheCommitted(sessionId: "s1", copies: fresh.copies)
      XCTAssertNil(store.snapshot.record(first.key))
    }
  }

  func testQueueReceiptAndCacheMustAgreeInEitherOrder() async throws {
    let v1 = "qr1:" + String(repeating: "1", count: 64), v2 = "qr1:" + String(repeating: "2", count: 64)
    let page = #"{"v":1,"entries":[],"queuedMessages":[{"id":"turn","cid":"\#(v1)","task":"合入吧"}]}"#
    for (revision, prepared) in [(v1, false), (v2, false), (v1, true), (v2, true)] {
      for cacheFirst in [false, true] {
        var sending = record(sendId: "turn", startedAt: 1, phase: .sending)
        sending.send["queue"] = .bool(true)
        if prepared {
          sending.send["ownedRequest"] = .string(#"{"operationId":"enqueue:turn","command":{"action":"enqueue","inputId":"turn"}}"#)
          sending.send["ownedRevision"] = .string(revision)
          let other = revision == v1 ? v2 : v1
          XCTAssertEqual(sending.applyingReconcileReceipt(.init(revisionId: other, state: .queued)), .unchanged)
          XCTAssertEqual(sending.applyingReconcileResult(.queued), .unchanged)
          var direct = sending
          direct.send["ownedRequest"] = .string(#"{"operationId":"dispatch:turn"}"#)
          XCTAssertEqual(direct.applyingReconcileReceipt(.init(revisionId: revision, state: .queued)), .unchanged)
        }
        let store = await memoryStore(initial: [])
        try await store.put(sending).value
        let copy = OutboxCacheCoverage(page, turns: store.snapshot.records)
        if cacheFirst { store.cacheCommitted(sessionId: "s1", copies: copy.copies) }
        XCTAssertEqual(store.snapshot.record(sending.key), sending)
        guard case .update(let confirmed) = sending.applyingReconcileReceipt(.init(revisionId: revision, state: .queued)) else {
          return XCTFail("Missing queue receipt")
        }
        XCTAssertEqual(confirmed.inputRevision, revision)
        XCTAssertEqual(confirmed.typedPhase, .queued)
        try await store.put(confirmed, replacing: sending).value
        if !cacheFirst { store.cacheCommitted(sessionId: "s1", copies: copy.copies) }
        XCTAssertEqual(store.snapshot.record(sending.key), revision == v1 ? nil : confirmed)
      }
    }
  }

  func testRecoveredEnqueueUsesTheReceiptEvenIfItsCacheWasWrittenFirst() async throws {
    let v1 = "qr1:" + String(repeating: "a", count: 64), v2 = "qr1:" + String(repeating: "b", count: 64)
    let page = #"{"v":1,"entries":[],"queuedMessages":[{"id":"a","cid":"\#(v1)","task":"合入吧"}]}"#
    for background in [true, false] {
      for revision in [v1, v2] {
        let input = record(sendId: "a", startedAt: 0, phase: .unknown)
        let store = await memoryStore(initial: [input])
        let proof = OutboxCacheCoverage(page, turns: store.snapshot.records)
        store.cacheCommitted(sessionId: "s1", copies: proof.copies)
        XCTAssertEqual(store.snapshot.record(input.key)?.typedPhase, .unknown)
        var services = makeServices(now: 2)
        services.reconcilePendingInput = { _ in .init(revisionId: revision, state: .queued) }
        services.probeBackgroundInput = { _ in .init(revisionId: revision, state: .queued) }
        let dispatcher = OutboxDispatcher(services: services, inflight: OutboxInflight(), foreground: background ? nil : "s1") { $0 }
        dispatcher.update(store: store, inputs: .init(userId: "u", connected: true, context: OutboxForeground(live: true)))
        await waitUntil(store) { $0.first?.typedPhase != .unknown }
        await store.flush()
        if revision == v1 { XCTAssertNil(store.snapshot.record(input.key)) }
        else { XCTAssertEqual(store.snapshot.record(input.key)?.inputRevision, v2) }
      }
    }
    let input = record(sendId: "a", startedAt: 0, phase: .unknown)
    let store = await memoryStore(initial: [input])
    let sender = SessionSender(sessionId: "s1", store: store, services: makeServices(now: 2), inflight: OutboxInflight())
    try await sender.applyReconcileResult(.init(revisionId: v1, state: .settled), for: "a")
    let history = #"{"v":1,"entries":[{"id":"a","role":"user","status":"handled","finished":true,"inputRevision":"\#(v1)","inputResult":"settled","items":[{"itemId":"t","type":"text","text":"合入吧"}]}]}"#
    let incomplete = history.replacingOccurrences(of: "settled", with: "pending")
    store.cacheCommitted(sessionId: "s1", copies: OutboxCacheCoverage(incomplete, turns: store.snapshot.records).copies)
    XCTAssertEqual(store.snapshot.record(input.key)?.inputRevision, v1)
    store.cacheCommitted(sessionId: "s1", copies: OutboxCacheCoverage(history, turns: store.snapshot.records).copies)
    XCTAssertNil(store.snapshot.record(input.key))
  }

  func testCleanupFailureRestoresTheReceiptWithoutMakingTheMessageSendable() async throws {
    let input = record(sendId: "a", startedAt: 0, phase: .unknown)
    let persistence = OutboxPersistence(
      generation: { _ in 1 }, read: { _ in [OutboxEntry(position: 1, record: input)] },
      write: { _, change, _, _ in if change.next == nil { throw CocoaError(.fileWriteOutOfSpace) } }
    )
    let store = OutboxStore(key: "outbox:u1:w1", generation: 1, persistence: persistence, awaitingConfirmation: "")
    _ = await store.existingRecord(sessionId: "s1", sendId: "a")
    let revision = "qr1:" + String(repeating: "a", count: 64)
    let page = #"{"v":1,"entries":[],"queuedMessages":[{"id":"a","cid":"\#(revision)","task":"合入吧"}]}"#
    store.cacheCommitted(sessionId: "s1", copies: OutboxCacheCoverage(page, turns: store.snapshot.records).copies)
    let sender = SessionSender(sessionId: "s1", store: store, services: makeServices(now: 2), inflight: OutboxInflight())
    do {
      try await sender.applyReconcileResult(.init(revisionId: revision, state: .queued), for: "a")
      XCTFail("Expected cleanup to fail")
    } catch let error as CocoaError { XCTAssertEqual(error.code, .fileWriteOutOfSpace) }
    let restored = try XCTUnwrap(store.snapshot.record(input.key))
    XCTAssertEqual(restored.inputRevision, revision)
    XCTAssertEqual(restored.typedPhase, .queued)
    XCTAssertFalse(restored.holdsComposer)
    XCTAssertFalse(store.canDispatch(restored))
  }

  func testQueueProjectionDoesNotDoubleShowAnAlreadyPromotedRow() throws {
    let turn = ChatPendingSend(id: "a", text: "remote", attachments: [], status: "Syncing", phase: "accepted",
                               awaitingTranscript: true, queueSourceId: "a")
    let user = try JSONDecoder().decode(ChatEntry.self, from: Data(
      #"{"id":"a","role":"user","status":"pending_apply","finished":true,"items":[{"itemId":"t","type":"text","text":"remote"}]}"#.utf8))
    let history = [ChatRow(id: "a:user", entryID: "a", kind: "user", text: "remote")]
    let item = QueuedMessageItem(cid: "a", id: "a", task: "remote", displayText: "remote", editText: "remote")
    let both = ChatLocalMessages(pending: [turn], entries: [user], queue: [item])
    XCTAssertTrue(both.hidesQueueItem(id: item.id, cid: item.cid))
    XCTAssertTrue(both.localQueue.isEmpty)
    XCTAssertEqual(both.rows(merging: history, now: 5), history)
    var interrupted = turn
    interrupted.phase = "unknown"
    interrupted.awaitingTranscript = nil
    interrupted.queue = true
    let unresolved = ChatLocalMessages(pending: [interrupted], entries: [user], queue: [item])
    let merged = unresolved.rows(merging: history, now: 5)
    XCTAssertTrue(unresolved.hidesQueueItem(id: item.id, cid: item.cid))
    XCTAssertEqual(merged.filter { $0.kind == "user" }.map(\.text), ["remote"])
    XCTAssertEqual(merged.compactMap(\.pendingAction), [.inspect])
    let retired = ChatLocalMessages(pending: [], entries: [user], queue: [item])
    XCTAssertTrue(retired.hidesQueueItem(id: item.id, cid: item.cid))
    var incomplete = turn
    incomplete.quotes = [ChatMessageQuote(id: "quote", text: "still in the queue")]
    let earlier = ChatLocalMessages(pending: [incomplete], entries: [user], queue: [item])
    XCTAssertTrue(earlier.hidesQueueItem(id: item.id, cid: item.cid))
    XCTAssertEqual(earlier.rows(merging: history, now: 5).first?.references.first?.quote, "still in the queue")
  }

  func testRestoringAPendingMessageDoesNotScrollAsANewSend() {
    let chat = LodyChatView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let restored = #"{"id":"old","text":"waiting","attachments":[],"status":"Inspect","primary":true,"phase":"unknown","handoffBlocked":true}"#
    chat.followsBottom = false
    chat.trackingPausedByGesture = true
    chat.setPendingSendJSON(restored)
    XCTAssertNil(chat.anchoredUserID)
    XCTAssertFalse(chat.followsBottom)
    XCTAssertTrue(chat.trackingPausedByGesture)
    let restoredRows = chat.localMessages().rows(merging: [], now: 1)
    XCTAssertEqual(restoredRows.first?.text, "waiting")
    XCTAssertEqual(restoredRows.compactMap(\.pendingAction), [.inspect])

    // A real composer submission still pins the new bubble above its reply.
    chat.setPendingSend(ChatPendingSend(id: "new", text: "current", attachments: [], status: "Sending"))
    XCTAssertEqual(chat.anchoredUserID, "new:user")
    XCTAssertTrue(chat.followsBottom)
    XCTAssertFalse(chat.trackingPausedByGesture)
    chat.setPendingSendJSON(restored)
    XCTAssertNotEqual(chat.anchoredUserID, "old:user")
  }

  func testOutboxFirstFrameDoesNotHideHistoryArrivingAfterReopen() throws {
    let pending = ChatPendingSend(id: "draft", text: "unsent", attachments: [], status: "Inspect",
                                  phase: "unknown", handoffBlocked: true)
    func open() -> LodyChatView {
      let chat = LodyChatView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
      chat.pendingSends = [pending]
      return chat
    }
    func page(_ chat: LodyChatView, _ rows: [ChatRow]) -> [ChatRow] {
      let messages = chat.localMessages()
      return chat.prepareHistory(messages.rows(merging: rows, now: 1), messages: messages)
    }
    for count in [4, 80] {
      let chat = open()
      let local = page(chat, [])
      XCTAssertEqual(local.first?.text, "unsent")
      XCTAssertEqual(local.compactMap(\.pendingAction), [.inspect])
      // Queue-only snapshots have no visible history to anchor either.
      chat.transcript.entries = [try JSONDecoder().decode(ChatEntry.self, from: Data(
        #"{"id":"q","role":"user","status":"queued","finished":false,"items":[]}"#.utf8))]
      XCTAssertEqual(page(chat, []).map(\.id), local.map(\.id))
      let rows = (0..<count).map { ChatRow(id: "r\($0):t", entryID: "r\($0)", kind: "text", text: "reply \($0)") }
      let entries = try rows.map { row in
        try JSONDecoder().decode(ChatEntry.self, from: Data(
          #"{"id":"\#(row.entryID)","role":"assistant","status":"done","finished":true,"items":[]}"#.utf8))
      }
      chat.transcript.entries = entries
      let visible = page(chat, rows)
      let together = open()
      together.transcript.entries = entries
      let expected = page(together, rows)
      XCTAssertEqual(visible.map(\.id), expected.map(\.id))
      XCTAssertEqual(visible.filter { $0.kind == "text" }.last?.text, "reply \(count - 1)")
      XCTAssertEqual(visible.compactMap(\.pendingAction), [.inspect])
      XCTAssertEqual(chat.hasEarlierHistory, count == 80)
      if count == 4 { XCTAssertEqual(visible.prefix(count).map(\.id), rows.map(\.id)) }
    }
  }

  func testPageStartingAtAReplyKeepsRestoredSteerAndItsInspection() throws {
    let chat = LodyChatView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let reply = try JSONDecoder().decode(ChatEntry.self, from: Data(
      #"{"id":"r","role":"assistant","status":"done","finished":true,"userTurnId":"a","items":[]}"#.utf8))
    let response = ChatRow(id: "r:t", entryID: "r", kind: "text", text: "reply")
    chat.transcript.entries = [reply]
    XCTAssertEqual(chat.prepareHistory([response], messages: chat.localMessages()), [response])
    chat.pendingSends = [ChatPendingSend(id: "a", text: "restored", attachments: [], status: "Inspect",
                                         guide: true, phase: "unknown", steerTarget: "run")]
    func page(_ history: [ChatRow]) -> [ChatRow] {
      let messages = chat.localMessages()
      return chat.prepareHistory(messages.rows(merging: history, now: 1), messages: messages)
    }
    let first = page([response])
    XCTAssertEqual(first.map(\.text), ["restored", "Inspect", "reply"])
    XCTAssertEqual(first.compactMap(\.pendingAction), [.inspect])
    XCTAssertFalse(chat.hasEarlierHistory)

    // A late page must not pull unrelated history into the viewport.
    let earlier = (0..<80).map { ChatRow(id: "p\($0):t", entryID: "p\($0)", kind: "text", text: "past") }
    XCTAssertEqual(page(earlier + [response]).map(\.text), ["restored", "Inspect", "reply"])
    XCTAssertTrue(chat.hasEarlierHistory)

    // History now owns the visible text, but not a verdict. The recovery
    // action must remain attached to that copy on the same page.
    let body = try JSONDecoder().decode(ChatEntry.self, from: Data(
      #"{"id":"a","role":"user","status":"pending_apply","finished":false,"items":[{"itemId":"t","type":"text","text":"restored"}]}"#.utf8))
    let user = ChatRow(id: "a:user", entryID: "a", kind: "user", text: "restored")
    chat.transcript.entries = [body, reply]
    let merged = page(earlier + [user, response])
    XCTAssertEqual(merged.map(\.text), ["restored", "Inspect", "reply"])
    XCTAssertEqual(merged.compactMap(\.pendingAction), [.inspect])
    chat.pendingSends = []
    XCTAssertEqual(page(earlier + [response]), [response])
  }

  func testChatRetainsEarlierSteerAcrossOutOfOrderCacheAndRendering() throws {
    let chat = LodyChatView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let a = #"{"id":"a","text":"first","attachments":[],"status":"Syncing","phase":"accepted","awaitingTranscript":true}"#
    let b = #"{"id":"b","text":"second","attachments":[],"status":"Syncing","phase":"accepted","awaitingTranscript":true}"#
    let entry = try JSONDecoder().decode(ChatEntry.self, from: Data(
      #"{"id":"b","role":"user","status":"handled","finished":true,"items":[{"type":"text","itemId":"t","text":"second"}]}"#.utf8))
    func visible(_ entries: [ChatEntry]) -> [String] {
      chat.transcript.entries = entries
      let rows = entries.map { ChatRow(id: $0.id + ":user", entryID: $0.id, kind: "user", text: ChatInputText($0).text) }
      return chat.localMessages().rows(merging: rows, now: 1).filter { $0.kind == "user" }.map {
        $0.author.isEmpty ? "remote " + $0.entryID : $0.text
      }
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

  func testCreationCannotReleaseItsFirstSendDuringDurableHandoff() async throws {
    let first = record(startedAt: 10, phase: .waiting, creation: "{}")
    let store = await memoryStore(initial: [first])
    let (creationFinished, finishCreation) = AsyncStream<Void>.makeStream()
    var services = makeServices(
      now: 20,
      ensureSession: { _ in for await _ in creationFinished {} },
      reconcile: { _, _, _, _ in .notSaved }
    )
    // Scan as soon as the durable waiting record is published, while the
    // creation task still awaits its write. Keep the first send open until
    // that task has run its cleanup and rescan.
    services.scheduleScan = { $0() }
    services.createSession = { _ in
      .created(.init(session: .init(
        id: "s1", machineId: "m1", title: "First", status: "idle",
        archived: false, pinned: false, projectId: "p1", createdAt: "2026-01-01T00:00:00Z"
      )))
    }
    services.sendSessionTurn = { payload, _ in
      let input = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any])
      XCTAssertEqual(input["machineId"] as? String, "m1")
      XCTAssertEqual(input["text"] as? String, first.send["text"]?.string)
      return .accepted(.init(id: try XCTUnwrap(input["id"] as? String), rpcAccepted: true))
    }
    let dispatcher = OutboxDispatcher(services: services, inflight: OutboxInflight(), foreground: "s1") { $0 }
    var interrupted = false
    store.onChange = { [weak store, weak dispatcher] in
      if store?.snapshot.record(first.key)?.typedPhase == .unknown { interrupted = true }
      dispatcher?.schedule()
    }
    dispatcher.settled = { finishCreation.finish() }
    dispatcher.update(store: store, inputs: .init(userId: "u", connected: true, context: .init(live: true)))
    await waitUntil(store) { [.accepted, .failed].contains($0.first?.typedPhase) }
    await store.flush()
    let sent = try XCTUnwrap(store.snapshot.record(first.key))
    XCTAssertFalse(interrupted)
    XCTAssertEqual(sent.typedPhase, .accepted, sent.send["reason"]?.string ?? "")
    XCTAssertTrue(sent.isRpcAccepted)
    XCTAssertEqual(sent.acceptedAtMs, 20)
    XCTAssertNil(sent.creation)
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

  func testPreparedInputRequiresEncryptedSaveAndKeepsTheOriginalTargetAfterReplyLoss() async throws {
    for (full, switching, queue) in [(true, false, false), (false, false, false), (false, true, false),
                                     (true, false, true), (false, false, true)] {
      var input = queue ? record(sendId: "first", startedAt: 10, phase: .waiting) : guide("first")
      if queue { input.send["queue"] = .bool(true) }
      if switching { input.send["switchAgentConfigId"] = .string("other") }
      let original = input
      let target = switching || queue ? nil : "assistant-1"
      let frozen = queue
        ? #"{"operationId":"enqueue:first","command":{"action":"enqueue","inputId":"first","body":{"prompt":"resolved"}}}"#
        : switching
        ? #"{"command":{"inputId":"first","body":{"agentConfigId":"other","prompt":"resolved"}}}"#
        : #"{"command":{"expectedTurnId":"assistant-1","inputId":"first","body":{"prompt":"resolved"}}}"#
      let saved = OSAllocatedUnfairLock(initialState: original)
      let persistence = OutboxPersistence(generation: { _ in 1 }, read: { _ in
        [OutboxEntry(position: 0, record: saved.withLock { $0 })]
      }, write: { _, change, _, _ in
        guard let next = change.next?.record else { return }
        if full && next.ownedRequest != nil { throw OutboxError.inputTooLarge }
        saved.withLock { $0 = next }
      })
      let store = OutboxStore(key: "outbox:u1:w1", generation: 1, persistence: persistence, awaitingConfirmation: "")
      await store.flush()
      var services = makeServices(now: 10)
      var external: String?
      services.sendSessionTurn = { payload, _ in
        let sent = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any])
        XCTAssertEqual(sent["steerTarget"] as? String, target)
        if switching { XCTAssertEqual(sent["guide"] as? Bool, false) }
        if let request = sent["ownedRequest"] as? String {
          XCTAssertNil(sent["attachments"])
          let durable = saved.withLock { $0 }
          XCTAssertEqual(durable.ownedRequest, request)
          XCTAssertEqual(durable.ownedRevision, sent["ownedRevision"] as? String)
          XCTAssertEqual(durable.typedPhase, .sending)
          external = request
          throw OutboxError.scopeExpired
        }
        return .prepared(.init(id: "first", ownedRequest: frozen, ownedRevision: "qr1:test"))
      }
      let inflight = OutboxInflight()
      let dispatcher = OutboxDispatcher(services: services, inflight: inflight, foreground: "s1") { $0 }
      var context = OutboxForeground(live: true, steerable: true, promptBusy: !switching)
      context.transcript.unfinishedTurnId = switching ? nil : "assistant-2"
      await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
        dispatcher.settled = {
          guard !inflight.contains("s1") else { return }
          dispatcher.settled = nil
          done.resume()
        }
        dispatcher.update(store: store, inputs: .init(userId: "u", connected: true, context: context))
      }
      await store.flush()
      let reopened = await memoryStore(initial: [saved.withLock { $0 }])
      let retained = try XCTUnwrap(reopened.snapshot.record(original.key))
      XCTAssertEqual(retained.send["text"], original.send["text"])
      XCTAssertEqual(retained.steerTarget, target)
      if full {
        XCTAssertNil(external)
        XCTAssertEqual(retained.typedPhase, .failed)
      } else {
        XCTAssertEqual(external, frozen)
        XCTAssertTrue(retained.needsOwnerReceipt)
        XCTAssertEqual(retained.recoveryRequest(readOnly: false).ownedRequest, frozen)
        XCTAssertEqual(retained.recoveryRequest(readOnly: false).ownedRevision, retained.ownedRevision)
        XCTAssertEqual(retained.applyingReconcileResult(.notSaved), .unchanged)
        reopened.receiveSteer(.init(inputId: "first", targetId: "assistant-1", delivery: .accepted), sessionId: "s1")
        reopened.cacheCommitted(sessionId: "s1", users: ["first"], queued: [])
        XCTAssertEqual(reopened.snapshot.record(original.key), retained)
        if queue {
          guard case .update(let observed) = retained.applyingReconcileReceipt(.init(revisionId: "qr1:test", state: .settled)) else {
            return XCTFail("A consumed enqueue keeps its exact input until history commits")
          }
          XCTAssertTrue(observed.awaitingTranscript)
          XCTAssertEqual(observed.recoveryRequest(readOnly: false).readOnly, true)
          continue
        }
        if switching {
          XCTAssertNil(retained.recoveryRequest(readOnly: false).steerTarget)
          guard case .update(let confirmed) = retained.applyingReconcileResult(.accepted) else {
            return XCTFail("An ordinary switch must accept its own storage receipt")
          }
          XCTAssertFalse(confirmed.isGuide)
          XCTAssertEqual(confirmed.recoveryRequest(readOnly: false).readOnly, true)
          continue
        }
        guard case .update(let observed) = retained.applyingReconcileResult(.steerUnknown) else {
          return XCTFail("Expected an inspectable result")
        }
        XCTAssertEqual(observed.recoveryRequest(readOnly: false).readOnly, true)
        XCTAssertEqual(observed.steerDelivery, .unknown)
        XCTAssertEqual(observed.ownedRequest, frozen)
        guard case .update(let waiting) = retained.applyingReconcileResult(.steerWaiting),
              case .update(let interrupted) = waiting.applyingReconcileResult(.deliveryUnknown) else {
          return XCTFail("Missing ordinary follow-up outcome")
        }
        let restored = interrupted.recovered(awaitingConfirmation: "confirm")
        XCTAssertTrue(restored.deliveryUnknown)
        XCTAssertTrue(restored.canCopySteer)
        XCTAssertEqual(restored.steerDelivery, .unknown)
        XCTAssertEqual(restored.applyingReconcileResult(.steerWaiting), .unchanged)
        XCTAssertEqual(restored.recoveryRequest(readOnly: false).readOnly, true)
        XCTAssertEqual(restored.sendId, retained.sendId)
      }
    }
  }

  func testQueueSteerKeepsItsIntentWhenAnOrdinaryClaimWinsBeforeTheTap() async throws {
    let revision = "qr1:" + String(repeating: "a", count: 64)
    var input = guide("step", phase: .unknown)
    input.send["inputUserId"] = .string("author")
    input.send["queueSourceId"] = .string("step")
    input.send["queueSourceCid"] = .string(revision)
    input.send["queueSourceRevision"] = .string(String(revision.dropFirst(4)))
    input.send["intent"] = .string("queue_guide")
    let page = #"{"v":1,"entries":[{"id":"step","userId":"author","role":"user","status":"handled","finished":true,"inputRevision":"\#(revision)","inputResult":"settled","items":[{"itemId":"t","type":"text","text":"合入吧"}]}]}"#
    for state in [SessionInputEvidence.Result.accepted, .settled] {
      let box = await memoryStore(initial: [input])
      guard case .update(let verified) = input.applyingReconcileResult(state) else { return XCTFail() }
      XCTAssertEqual(verified.steerTarget, "assistant-1")
      XCTAssertNil(verified.steerDelivery)
      XCTAssertFalse(verified.needsQueueRecovery)
      for (field, stale) in [("author", "peer"), (revision, "qr1:other"), ("settled", "accepted"),
                             ("合入吧", "edited"), (#""handled""#, #""handled","inputTarget":"assistant-2""#)] {
        let wrong = page.replacingOccurrences(of: field, with: stale)
        XCTAssertTrue(OutboxCacheCoverage(wrong, turns: [verified]).copies.isEmpty)
      }
      func commit(_ turn: OutboxRecord) {
        box.cacheCommitted(sessionId: turn.sessionId, copies: OutboxCacheCoverage(page, turns: [turn]).copies)
      }
      if state == .settled {
        commit(input)
        XCTAssertEqual(box.snapshot.record(input.key), input)
      }
      try await box.put(verified, replacing: input).value
      if state == .accepted {
        XCTAssertEqual(box.snapshot.record(input.key), verified)
        commit(verified)
      }
      await box.flush()
      XCTAssertNil(box.snapshot.record(input.key))
    }
  }

  func testQueueSendRecognizesOnlyTheSettledSteerForItsRevision() async throws {
    let revision = "qr1:" + String(repeating: "a", count: 64)
    var send = record(sendId: "step", startedAt: 10, phase: .unknown)
    send.send["inputUserId"] = .string("author")
    send.send["queueSourceId"] = .string("step")
    send.send["queueSourceCid"] = .string(revision)
    send.send["queueSourceRevision"] = .string(String(revision.dropFirst(4)))
    send.send["intent"] = .string("queue_send")
    let page = #"{"v":1,"entries":[{"id":"step","userId":"author","role":"user","status":"handled","finished":true,"inputRevision":"\#(revision)","inputTarget":"assistant-1","inputResult":"settled","items":[{"itemId":"t","type":"text","text":"合入吧"}]}]}"#
    let store = await memoryStore(initial: [send])
    guard case .update(let verified) = send.applyingReconcileResult(.settled) else { return XCTFail() }
    XCTAssertNil(verified.steerTarget)
    XCTAssertNil(verified.steerDelivery)
    for (field, stale) in [("author", "other"), (revision, "qr1:other"), ("settled", "steer_applied"), ("合入吧", "changed")] {
      let wrong = page.replacingOccurrences(of: field, with: stale)
      XCTAssertTrue(OutboxCacheCoverage(wrong, turns: [verified]).copies.isEmpty)
    }
    try await store.put(verified, replacing: send).value
    store.cacheCommitted(sessionId: "s1", copies: OutboxCacheCoverage(page, turns: [verified]).copies)
    await store.flush()
    XCTAssertNil(store.snapshot.record(send.key))
  }

  func testUncertainSteerKeepsItsOwnActionAcrossRevisionTargetAndReplyRaces() async throws {
    let v1 = "qr1:" + String(repeating: "1", count: 64), v2 = "qr1:" + String(repeating: "2", count: 64)
    var input = guide("step", phase: .unknown)
    input.send["inputUserId"] = .string("author")
    input.send["ownedRequest"] = .string("private request")
    input.send["ownedRevision"] = .string(v2)
    input.send["reasonCode"] = .string("delivery_unknown")
    input.send["steerDelivery"] = .string("unknown")
    let store = await memoryStore(initial: [input])
    let sender = SessionSender(sessionId: "s1", store: store, services: makeServices(now: 12), inflight: OutboxInflight())
    let pending = try ChatPendingSend.decodeList(sender.pendingSendJSON)
    XCTAssertFalse(sender.pendingSendJSON.contains("private request"))
    let reply = try JSONDecoder().decode(ChatEntry.self, from: Data(
      #"{"id":"r","role":"assistant","userTurnId":"step","status":"done","finished":true,"items":[{"type":"text","itemId":"a","text":"reply"}]}"#.utf8))
    let page = #"{"v":1,"entries":[{"id":"step","userId":"author","role":"user","status":"handled","finished":true,"inputRevision":"\#(v2)","inputTarget":"assistant-1","inputResult":"settled","items":[{"itemId":"t","type":"text","text":"合入吧"}]}]}"#
    struct Page: Decodable { let entries: [ChatEntry] }
    func visible(_ entries: [ChatEntry]) -> [ChatRow] {
      let rows = ChatTranscript(entries: entries).rows(now: 12, hasLivePrompt: false)
      let merged = ChatLocalMessages(pending: pending, entries: entries).rows(merging: rows, now: 12)
      XCTAssertEqual(Set(merged.map(\.id)).count, merged.count)
      XCTAssertEqual(merged.compactMap(\.pendingAction), [.inspect])
      return merged.filter { $0.kind == "user" || $0.text == "reply" }
    }
    XCTAssertEqual(visible([reply]).map(\.text), ["合入吧", "reply"])
    for (field, stale) in [(v2, v1), ("assistant-1", "assistant-2"), (#""inputTarget":"assistant-1","#, ""),
                           ("author", "peer"), ("settled", "pending")] {
      let json = page.replacingOccurrences(of: field, with: stale)
      let entries = try JSONDecoder().decode(Page.self, from: Data(json.utf8)).entries
      let seen = visible(entries + [reply])
      XCTAssertEqual(seen.filter { $0.kind == "user" }.count, field == "settled" || field.contains("inputTarget") ? 1 : 2)
      let facts = try XCTUnwrap(SessionEnvelope.prepare(json))
      XCTAssertNotEqual(facts.transcript.ownedOutcomes["step"]?.verdict(for: input), .settled)
      XCTAssertTrue(OutboxCacheCoverage(json, turns: [input]).copies.isEmpty)
    }
    let copy = OutboxCacheCoverage(page, turns: [input])
    store.cacheCommitted(sessionId: "s1", copies: copy.copies)
    XCTAssertEqual(store.snapshot.record(input.key), input)
    try await sender.applyReconcileResult(.init(state: .settled), for: "step")
    XCTAssertNil(store.snapshot.record(input.key))
  }

  func testSteerReceiptBeforeUploadResponseSurvivesRestartAndStaleHistory() async throws {
    let original = guide("first")
    let store = await memoryStore(initial: [original])
    let inflight = OutboxInflight()
    var services = makeServices(now: 10)
    services.sendSessionTurn = { payload, _ in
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
    XCTAssertEqual(rows.map(\.text), ["合入吧"])
    XCTAssertEqual(rows.first?.readState, "seen")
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
    staged.send["text"] = .string("step")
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
    store.cacheCommitted(sessionId: "s1", copies: complete.copies)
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
    services.sendSessionTurn = { _, _ in XCTFail("A restored Steer cannot dispatch"); throw OutboxError.invalidRecord }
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
    services.sendSessionTurn = { payload, _ in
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

  func testBlockedSaveSerializesOnlyItsSessionAndDoesNotConsumeBackgroundReserves() async throws {
    let (started, signal) = AsyncStream.makeStream(of: String.self)
    let (release, resume) = AsyncStream.makeStream(of: Void.self)
    let persistence = OutboxPersistence(generation: { _ in 1 }, read: { _ in [] }, write: { _, change, _, _ in
      guard let saved = change.next?.record, saved.typedPhase == .waiting, saved.sessionId.hasPrefix("held-") else { return }
      signal.yield(saved.sendId)
      for await _ in release { break }
    })
    let store = OutboxStore(key: "pending-sends:user:w", generation: 1, persistence: persistence, awaitingConfirmation: "")
    await store.flush()
    let held = (0..<4).map { record(sessionId: "held-\($0)", sendId: "blocked-\($0)", startedAt: 1, phase: .waiting) }
    let writes = held.map { store.put($0) }
    var saving = Set<String>()
    for await id in started {
      saving.insert(id)
      if saving.count == held.count { break }
    }
    let next = record(sessionId: held[0].sessionId, sendId: "later", startedAt: 2, phase: .waiting)
    let later = store.put(next)
    let ready = record(sessionId: "ready", sendId: "independent", startedAt: 2, phase: .waiting)
    try await store.put(ready).value
    XCTAssertFalse(store.canDispatch(next))
    var services = makeServices(now: 3)
    services.sendSessionTurn = { _, _ in .queued(.init(id: ready.sendId)) }
    let dispatcher = OutboxDispatcher(services: services, inflight: OutboxInflight()) { $0 }
    dispatcher.update(store: store, inputs: .init(userId: "user", connected: true))
    await waitUntil(store) { $0.contains { $0.key == ready.key && $0.typedPhase == .queued } }
    XCTAssertTrue(held.allSatisfy { store.snapshot.record($0.key) == $0 && !store.canDispatch($0) })
    dispatcher.update(store: nil, inputs: .init())
    resume.finish()
    signal.finish()
    for write in writes { try await write.value }
    try await later.value
    XCTAssertEqual(store.snapshot.turns(held[0].sessionId).map(\.sendId), [held[0].sendId, next.sendId])
  }

  func testHostOrArchiveChangeWhileAcquiringReserveNeverRedirectsTheInput() async throws {
    for archive in [false, true] {
      var turn = record(startedAt: 1, phase: .waiting)
      turn.session["machineId"] = .string("selected")
      let store = await memoryStore(initial: [turn])
      var dispatcher: OutboxDispatcher!
      let original = OutboxDispatcher.Inputs(userId: "user", connected: true, sessionWatermarks: [
        "s1": .init(machineId: "selected"),
      ])
      var changed = original
      changed.sessionWatermarks["s1"] = .init(archived: archive, machineId: archive ? "selected" : "another")
      var services = makeServices(now: 3, ensureSession: { _ in
        dispatcher.update(store: store, inputs: changed)
      })
      services.sendSessionTurn = { _, _ in XCTFail("Changed target must not receive the message"); throw OutboxError.invalidRecord }
      dispatcher = OutboxDispatcher(services: services, inflight: OutboxInflight()) { $0 }
      await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
        dispatcher.settled = {
          dispatcher.settled = nil
          done.resume()
        }
        dispatcher.update(store: store, inputs: original)
      }
      await store.flush()
      XCTAssertEqual(store.snapshot.records, [turn])
      XCTAssertTrue(store.hasSavedInput(turn.key))
      dispatcher.update(store: nil, inputs: .init())
      dispatcher = nil
    }
  }

  func testOfflineDecisionKeepsTheComposerAndFreezesItsOriginalTargetAndConfiguration() async throws {
    let session = SessionItem(id: "s1", title: "Chat", status: "idle", machineId: "host-a")
    let plan = SessionItemTarget(entryId: "plan", itemId: "choice", detail: "turn")
    let retry = SessionItemTarget(entryId: "failure", itemId: "retry", detail: "acp_provider_overloaded")
    let choice = ModelChoice(modelId: "chosen", effort: "high", configOptionValues: ["plan_mode": .bool(true)])
    for (kind, target) in [(SessionDecision.Kind.plan, plan), (.retry, retry)] {
      let store = await memoryStore(initial: [])
      let services = makeServices(now: 3, ensureSession: { _ in XCTFail("Must not send offline") })
      let sender = SessionSender(sessionId: "s1", store: store, services: services, inflight: OutboxInflight())
      sender.update(.init(userId: "user", session: session))
      sender.clearDraft = { _, _ in XCTFail("An action cannot clear the user's draft") }
      let selected = kind == .plan ? SessionDecision.planExecutionChoice(choice, nil) : choice
      let text = kind == .plan ? "execute" : SessionDecision.capacityContinuation
      let input = SessionDecision.input(kind: kind, target: target, id: "action", session: session, text: text,
                                        choice: selected, capability: nil, now: 1)
      guard case .outbox = sender.submitDecision(input) else { return XCTFail("Missing local decision") }
      XCTAssertEqual(sender.record, input)
      XCTAssertFalse(store.canDispatch(input))
      XCTAssertTrue(sender.hasDecision(kind, target: target))
      await store.flush()
      let saved = try XCTUnwrap(sender.record)
      XCTAssertTrue(store.canDispatch(saved))
      XCTAssertEqual(saved.send["preserveDraft"], .bool(true))
      let request = OutboxDispatcher.turn(saved, userId: "user")
      let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(request.utf8)) as? [String: Any])
      XCTAssertEqual(json["machineId"] as? String, "host-a")
      XCTAssertEqual(json["modelId"] as? String, "chosen")
      XCTAssertEqual(json["text"] as? String, text)
      XCTAssertEqual((json["configOptionValues"] as? [String: Bool])?["plan_mode"], kind == .retry)
      let reopened = await memoryStore(initial: [saved.with(phase: .failed)])
      let recovered = SessionSender(sessionId: "s1", store: reopened, services: services, inflight: OutboxInflight())
      recovered.update(.init(userId: "user", session: session))
      XCTAssertTrue(recovered.hasDecision(kind, target: target))
      var duplicate = input
      duplicate.send["id"] = .string("second-tap")
      _ = recovered.submitDecision(duplicate)
      XCTAssertEqual(reopened.snapshot.records.map(\.sendId), ["action"])
      XCTAssertFalse(recovered.hasDecision(kind, target: .init(entryId: "another", itemId: target.itemId, detail: target.detail)))
    }
  }

  func testEditingAnUnsavedBubblePreservesTheNextDraft() {
    let composer = ChatComposerView(frame: .zero)
    composer.prependStoredDraft("new draft")
    let failed = ChatPendingSend(id: "earlier", text: "old input", attachments: [], status: "unsaved", failed: true)
    composer.editFailedInput(failed)
    XCTAssertTrue(composer.draftText.contains("old input"))
    XCTAssertTrue(composer.draftText.hasPrefix("new draft"))
  }

  func testReceiptForAnotherInputCanNeitherRetireNorRetryTheCurrentInput() async throws {
    let stale: [RuntimeContract.SendTurnResult] = [
      .accepted(.init(id: "other")), .uploaded(.init(id: "other", awaitingGuide: true)),
      .queued(.init(id: "other")), .notSent(.init(reason: "failed", id: "other")),
    ]
    for receipt in stale {
      let input = record(sendId: "mine", startedAt: 1, phase: .waiting)
      let store = await memoryStore(initial: [input])
      var services = makeServices(now: 5)
      services.sendSessionTurn = { _, _ in receipt }
      let inflight = OutboxInflight()
      let dispatcher = OutboxDispatcher(services: services, inflight: inflight, foreground: "s1") { $0 }
      await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
        dispatcher.settled = {
          guard !inflight.contains("s1") else { return }
          dispatcher.settled = nil
          done.resume()
        }
        dispatcher.update(store: store, inputs: .init(userId: "u1", connected: true, context: .init(live: true)))
      }
      await store.flush()
      let saved = try XCTUnwrap(store.snapshot.record(input.key))
      XCTAssertEqual(saved.typedPhase, .unknown)
      XCTAssertTrue(saved.canResolve)
      XCTAssertEqual(saved.send["text"], input.send["text"])
      XCTAssertFalse(store.canDispatch(saved))
    }
  }

  func testUploadReferencesMustSurviveStorageBeforeTheSendCanProceed() async throws {
    let persistence = OutboxPersistence(
      generation: { _ in 1 }, read: { _ in [] },
      write: { _, change, _, _ in
        if let next = change.next?.record, next.typedPhase == .sending, next.send["uploadedAttachments"] != nil {
          throw CocoaError(.fileWriteOutOfSpace)
        }
      }
    )
    let store = OutboxStore(key: "outbox:u1:w1", generation: 1, persistence: persistence, awaitingConfirmation: "")
    _ = await store.existingRecord(sessionId: "s1", sendId: "file")
    var input = record(sendId: "file", startedAt: 1, phase: .waiting)
    input.send["attachments"] = .array([.object([
      "id": .string("local"), "kind": .string("file"), "name": .string("doc"), "uri": .string("file:///doc"),
    ])])
    try await store.put(input).value
    var services = makeServices(now: 5)
    services.sendSessionTurn = { _, uploaded in
      try await uploaded([["type": .string("file"), "fileId": .string("remote")]])
      XCTFail("The request cannot leave the device after a failed attachment commit")
      return .unknown(.init(id: "file"))
    }
    let inflight = OutboxInflight()
    let dispatcher = OutboxDispatcher(services: services, inflight: inflight, foreground: "s1") { $0 }
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
      dispatcher.settled = {
        guard !inflight.contains("s1") else { return }
        dispatcher.settled = nil
        done.resume()
      }
      dispatcher.update(store: store, inputs: .init(userId: "u1", connected: true, context: .init(live: true)))
    }
    await store.flush()
    let saved = try XCTUnwrap(store.snapshot.record(input.key))
    XCTAssertEqual(saved.typedPhase, .failed)
    XCTAssertTrue(saved.localSaveFailed)
    XCTAssertEqual(saved.send["attachments"], input.send["attachments"])
    XCTAssertFalse(store.canDispatch(saved))
  }

  func testRetryWriteFailureOrLateSyncErrorPreservesTheSurvivingInputAfterReopen() async throws {
    for late in [false, true] {
      let input = record(sendId: "first", startedAt: 1, phase: .waiting)
      let saved = OSAllocatedUnfairLock(initialState: input)
      let persistence = OutboxPersistence(
        generation: { _ in 1 }, read: { _ in [OutboxEntry(position: 1, record: saved.withLock { $0 })] },
        write: { _, change, _, _ in
          guard let next = change.next?.record else { return }
          if next.typedPhase == .waiting { throw CocoaError(.fileWriteOutOfSpace) }
          saved.withLock { $0 = next }
        }
      )
      let store = OutboxStore(key: "outbox:u1:w1", generation: 1, persistence: persistence, awaitingConfirmation: "")
      await store.flush()
      let accepted = input.accepting(.rpcConfirmed(at: 5))
      var services = makeServices(now: 5, ensureSession: { _ in
        if late {
          try await store.put(accepted, replacing: input.with(phase: .sending)).value
          throw OutboxError.invalidRecord
        }
      })
      services.sendSessionTurn = { _, _ in .notSent(.init(reason: "session_not_ready", id: input.sendId)) }
      let dispatcher = OutboxDispatcher(services: services, inflight: OutboxInflight(), foreground: "s1") { $0 }
      await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
        dispatcher.settled = {
          dispatcher.settled = nil
          done.resume()
        }
        dispatcher.update(store: store, inputs: .init(userId: "u1", connected: true, context: .init(live: true)))
      }
      await store.flush()
      let reopened = await memoryStore(initial: [saved.withLock { $0 }])
      let restored = try XCTUnwrap(reopened.snapshot.record(input.key))
      XCTAssertEqual(restored, late ? accepted : input.failingLocalSave())
      XCTAssertFalse(reopened.canDispatch(restored))
    }
  }

  func testFailedInitialSaveCannotDispatchAndRetryKeepsTheOriginalDraftGuard() async throws {
    actor Journal {
      private(set) var saves: [OutboxDraft?] = []
      private(set) var durable: [OutboxRecord] = []

      func write(_ change: OutboxChange, submitted: OutboxDraft?) throws {
        saves.append(submitted)
        if saves.count == 1 { throw CocoaError(.fileWriteOutOfSpace) }
        durable = [change.next?.record].compactMap { $0 }
      }
    }

    let journal = Journal()
    let draft = OutboxDraft(key: "draft:user:w:s1", text: "original")
    let persistence = OutboxPersistence(
      generation: { _ in 1 }, read: { _ in [] },
      write: { _, change, _, submitted in try await journal.write(change, submitted: submitted) }
    )
    let store = OutboxStore(key: "pending-sends:user:w", generation: 1, persistence: persistence, awaitingConfirmation: "")
    _ = await store.existingRecord(sessionId: "s1", sendId: "a")
    var sent: [String] = []
    var services = makeServices(now: 100)
    services.sendSessionTurn = { payload, _ in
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
    let initial = [OutboxEntry(position: 1, record: turn)]
    final class Gate {
      var open = true
    }
    let gate = Gate()
    let store = OutboxStore(
      key: "pending-sends:user:w", generation: 1,
      persistence: .init(generation: { _ in 1 }, read: { _ in initial }, write: { _, _, _, _ in }),
      awaitingConfirmation: "confirm",
      admit: { if !gate.open { throw WorkspaceContentError.blocked } }
    )
    _ = await store.existingRecord(sessionId: "s1", sendId: turn.sendId)
    var services = makeServices(now: 2, reconcile: { _, inputId, _, _ in
      XCTAssertEqual(inputId, turn.sendId)
      return .settled
    })
    var dispatched = false
    services.sendSessionTurn = { _, _ in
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

  func testReplyToALaterTurnDoesNotTakeAwayAnEarlierRepairAction() async throws {
    let facts = SessionTranscriptFacts(entries: [
      ["id": "failed", "role": "user", "status": "pending"],
      ["id": "unknown", "role": "user", "status": "pending"],
      ["id": "newer", "role": "user", "status": "handled"],
      ["id": "reply", "role": "assistant", "userTurnId": "newer", "finished": true],
    ])
    let store = await memoryStore(initial: [
      record(sendId: "failed", startedAt: 1, phase: .failed),
      record(sendId: "unknown", startedAt: 2, phase: .unknown),
      record(sendId: "newer", startedAt: 3),
    ])
    let sender = SessionSender(sessionId: "s1", store: store, services: makeServices(now: 4), inflight: OutboxInflight())
    sender.update(.init(userId: "u1", connected: true, context: .init(transcript: facts)))
    await waitUntil(store) { $0.last?.awaitingTranscript == true }
    let turns = try ChatPendingSend.decodeList(sender.pendingSendJSON)
    let rows = ChatLocalMessages(pending: turns, entries: []).rows(merging: [], now: 4)
    XCTAssertEqual(rows.compactMap(\.pendingAction), [.retry, .inspect])
    XCTAssertEqual(rows.filter(\.actionable).map(\.entryID), ["failed", "unknown"])
  }

  func testReopeningFailedSendBeforeTranscriptCatchesUp() async throws {
    let now: Double = 1_700_000_000_000
    let draft = record(startedAt: now, phase: .waiting)
    let store = await memoryStore(initial: [draft])
    var services = makeServices(now: now)
    services.sendSessionTurn = { _, _ in .notSent(.init(reason: "Storage full", id: draft.sendId)) }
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
        if id == "first" { return .preview(#"{"state":"not_sent"}"#) }
        if reply == "cancel" { throw CancellationError() }
        return .preview(reply)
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
