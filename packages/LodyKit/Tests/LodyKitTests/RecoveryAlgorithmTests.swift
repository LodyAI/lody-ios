import LodyCore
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
    let sending = creating.with(phase: "sending", dropCreation: true)
    var malformed = waiting
    malformed.send["attachments"] = nil
    let saved = OutboxRecord.encode([waiting, creating, malformed, sending, record("uploaded")])
    let restored = OutboxRecord.restore(saved, awaitingConfirmation: "confirm")
    XCTAssertEqual(restored, [waiting, creating.with(phase: "unknown", reason: "confirm"),
                              sending.with(phase: "unknown", reason: "confirm"), record("uploaded")])
    XCTAssertEqual(OutboxRecord.restore(OutboxRecord.encode(restored), awaitingConfirmation: "again"), restored)
  }

  func testLegacyReferencesNeedANewTapAndPermanentFailureSurvivesRestart() {
    var legacy = record("waiting")
    legacy.send["literalReferences"] = .bool(true)
    var rejected = record("failed")
    rejected.send["reasonCode"] = .string("project_unavailable")
    let restored = OutboxRecord.restore(OutboxRecord.encode([legacy, rejected]), awaitingConfirmation: "confirm")
    XCTAssertEqual(restored.first, record("waiting").with(phase: "failed", reason: "mention_expansion_failed"))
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
      write: { _, _, _ in }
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

  private func acceptedRecord(
    sessionId: String = "s1",
    sendId: String = "turn-1",
    startedAt: Double,
    acceptedAt: Double? = nil,
    rpcAccepted: Bool? = nil,
    phase: String = "accepted",
    guide: Bool? = nil
  ) -> OutboxRecord {
    var send: [String: OutboxValue] = [
      "id": .string(sendId),
      "text": .string("合入吧"),
      "phase": .string(phase),
      "startedAt": .number(startedAt),
      "choice": .object([:]),
      "attachments": .array([]),
    ]
    if let acceptedAt { send["acceptedAt"] = .number(acceptedAt) }
    if let rpcAccepted { send["rpcAccepted"] = .bool(rpcAccepted) }
    if let guide { send["guide"] = .bool(guide) }
    return OutboxRecord(session: ["id": .string(sessionId), "status": .string("idle")], send: send)
  }

  func testPendingSendOptimisticWorkingWindowExpiresAndUsesStartedAtTimestamp() {
    let sentAt: Double = 1_700_000_000_000
    let pending = ChatPendingSend(
      id: "turn-1",
      text: "合入吧",
      attachments: [],
      status: "Waiting",
      startedAt: sentAt,
      acceptedAt: sentAt,
      phase: "accepted",
      rpcAccepted: nil
    )

    // Within 30s handoff window: optimistically working.
    let freshRows = pending.rows(entries: [], now: sentAt + 5_000)
    XCTAssertTrue(freshRows.contains { $0.kind == "duration" && $0.running })
    XCTAssertEqual(freshRows.first?.authorTime, ChatAuthors.time(Date(timeIntervalSince1970: sentAt / 1000).ISO8601Format()))

    // Past 30s (e.g. 21 hours later): must not emit fake running duration row.
    let staleNow = sentAt + 21 * 3_600 * 1_000
    let staleRows = pending.rows(entries: [], now: staleNow)
    XCTAssertFalse(staleRows.contains { $0.kind == "duration" })
    XCTAssertTrue(staleRows.contains { $0.kind == "delivery" })
    XCTAssertEqual(staleRows.first?.authorTime, ChatAuthors.time(Date(timeIntervalSince1970: sentAt / 1000).ISO8601Format()))
  }

  func testComposerSetPendingSendDoesNotRelockLoadingOnAcceptedQueuedOrGuideUploaded() {
    let sentAt: Double = 1_700_000_000_000
    let readyState = #"{"editable":true,"canSend":true,"sending":false,"running":false,"canStop":false,"stopping":false,"controlling":false,"notice":"","placeholder":"Ask"}"#
    for (phase, rpcAccepted, guide) in [
      ("accepted", Optional<Bool>.none, Optional<Bool>.none),
      ("accepted", false, nil),
      ("queued", nil, nil),
      ("uploaded", nil, true),
    ] {
      let composer = ChatComposerView(frame: CGRect(x: 0, y: 0, width: 390, height: 120))
      composer.setComposerState(readyState)
      let pending = ChatPendingSend(
        id: "turn-\(phase)",
        text: "合入吧",
        attachments: [],
        status: "Waiting",
        startedAt: sentAt,
        guide: guide,
        phase: phase,
        rpcAccepted: rpcAccepted
      )
      XCTAssertTrue(pending.isHandedOff)
      composer.setPendingSend(pending)
      // Typing content must immediately enable Send instead of being stuck in `.loading`.
      composer.input.text = "next message"
      composer.textViewDidChange(composer.input)
      let sendButton = composer.findButton(accessibilityIdentifier: "session-send")
      XCTAssertEqual(sendButton?.isEnabled, true, "Composer remained locked for phase=\(phase)")
    }

    // Sanity check: a genuinely in-flight local send still holds `.loading` until handed off.
    let inflightComposer = ChatComposerView(frame: CGRect(x: 0, y: 0, width: 390, height: 120))
    inflightComposer.setComposerState(readyState)
    inflightComposer.setPendingSend(ChatPendingSend(
      id: "turn-inflight",
      text: "合入吧",
      attachments: [],
      status: "Sending",
      startedAt: sentAt,
      phase: "sending"
    ))
    inflightComposer.input.text = "next message"
    inflightComposer.textViewDidChange(inflightComposer.input)
    XCTAssertEqual(inflightComposer.findButton(accessibilityIdentifier: "session-send")?.isEnabled, false)
  }

  func testSessionSenderAwaitingReplyIsBoundedAndExcludesUploaded() async {
    let baseNow: Double = 1_700_000_000_000
    var currentNow = baseNow
    let accepted = acceptedRecord(startedAt: baseNow, acceptedAt: baseNow)
    let store = await memoryStore(initial: [accepted])
    let services = OutboxServices(
      createSession: { _ in .unknown(.init()) },
      ensureSession: { _ in },
      sendSessionTurn: { _ in .unknown(.init(id: "")) },
      sleep: { _ in try await Task.sleep(for: .seconds(60)) },
      now: { currentNow },
      releaseReserve: { _ in },
      alert: { _, _ in }
    )
    let sender = SessionSender(
      sessionId: "s1",
      store: store,
      services: services,
      inflight: OutboxInflight(),
      now: { currentNow }
    )

    XCTAssertTrue(sender.awaitingReply)
    currentNow = baseNow + ChatPendingSend.optimisticWorkingWindowMs
    XCTAssertFalse(sender.awaitingReply)
    let pending = try? JSONDecoder().decode(ChatPendingSend.self, from: Data(sender.pendingSendJSON.utf8))
    XCTAssertEqual(pending?.rpcAccepted, false)

    // Non-guide uploaded must never claim awaitingReply.
    _ = await store.put(acceptedRecord(startedAt: baseNow, phase: "uploaded")).result
    currentNow = baseNow
    XCTAssertFalse(sender.awaitingReply)
  }

  func testOutboxDispatcherRemovesSettledRecordsInBackgroundAndReconcilesOrphanedAcceptedInForeground() async {
    let baseNow: Double = 1_700_000_000_000
    let oldStartedAt = baseNow - 21 * 3_600 * 1_000

    // 1. Background dispatcher removes accepted record when catalog reports lastHandledUserMsgId.
    let bgStore = await memoryStore(initial: [acceptedRecord(sessionId: "s1", sendId: "turn-1", startedAt: oldStartedAt)])
    var released: [String] = []
    let bgServices = OutboxServices(
      createSession: { _ in .unknown(.init()) },
      ensureSession: { _ in },
      sendSessionTurn: { _ in .unknown(.init(id: "")) },
      now: { baseNow },
      releaseReserve: { released.append($0) },
      alert: { _, _ in }
    )
    let bgDispatcher = OutboxDispatcher(services: bgServices, inflight: OutboxInflight()) { $0 }
    bgDispatcher.update(
      store: bgStore,
      inputs: OutboxDispatcher.Inputs(
        userId: "u1",
        connected: true,
        settledUserMessages: ["s1": ["turn-1"]]
      )
    )
    try? await Task.sleep(for: .milliseconds(50))
    XCTAssertTrue(bgStore.snapshot.records.isEmpty)
    XCTAssertTrue(released.contains("s1"))

    // 2. Foreground dispatcher reconciles orphaned 21h-old accepted record absent from 6-turn window and removes it when settled.
    let fgStore = await memoryStore(initial: [acceptedRecord(sessionId: "s1", sendId: "turn-1", startedAt: oldStartedAt)])
    var reconcileCalls: [(String, String)] = []
    let fgServices = OutboxServices(
      createSession: { _ in .unknown(.init()) },
      ensureSession: { _ in },
      sendSessionTurn: { _ in .unknown(.init(id: "")) },
      reconcilePendingInput: { sessionId, inputId in
        reconcileCalls.append((sessionId, inputId))
        return .settled
      },
      now: { baseNow },
      releaseReserve: { _ in },
      alert: { _, _ in }
    )
    let fgDispatcher = OutboxDispatcher(services: fgServices, inflight: OutboxInflight(), foreground: "s1") { $0 }
    let context = OutboxForeground(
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
    fgDispatcher.update(
      store: fgStore,
      inputs: OutboxDispatcher.Inputs(userId: "u1", connected: true, context: context)
    )
    try? await Task.sleep(for: .milliseconds(80))
    XCTAssertEqual(reconcileCalls.count, 1)
    XCTAssertEqual(reconcileCalls.first?.0, "s1")
    XCTAssertEqual(reconcileCalls.first?.1, "turn-1")
    XCTAssertTrue(fgStore.snapshot.records.isEmpty)

    // 3. When reconcile confirms an expired optimistic accepted record is still pending, it downgrades rpcAccepted=false once without looping.
    let pendingStore = await memoryStore(initial: [acceptedRecord(sessionId: "s1", sendId: "turn-2", startedAt: oldStartedAt)])
    var pendingReconciles = 0
    let pendingServices = OutboxServices(
      createSession: { _ in .unknown(.init()) },
      ensureSession: { _ in },
      sendSessionTurn: { _ in .unknown(.init(id: "")) },
      reconcilePendingInput: { _, _ in
        pendingReconciles += 1
        return .accepted
      },
      now: { baseNow },
      releaseReserve: { _ in },
      alert: { _, _ in }
    )
    let pendingDispatcher = OutboxDispatcher(services: pendingServices, inflight: OutboxInflight(), foreground: "s1") { $0 }
    let pendingContext = OutboxForeground(
      live: true,
      overflow: false,
      serverCreated: true,
      steerable: false,
      promptBusy: false,
      transcript: SessionTranscriptFacts(entries: [
        ["id": "turn-2", "role": "user", "status": "pending"],
      ])
    )
    pendingDispatcher.update(
      store: pendingStore,
      inputs: OutboxDispatcher.Inputs(userId: "u1", connected: true, context: pendingContext)
    )
    try? await Task.sleep(for: .milliseconds(80))
    XCTAssertEqual(pendingReconciles, 1)
    XCTAssertEqual(pendingStore.snapshot.records.first?.phase, "accepted")
    XCTAssertEqual(pendingStore.snapshot.records.first?.send["rpcAccepted"], .bool(false))
  }

  func testChatViewClearsPendingSendWhenOutboxRemovesRecordAbsentFromTranscript() {
    let chat = LodyChatView(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
    let json = #"{"id":"turn-old","text":"合入吧","attachments":[],"status":"Waiting","startedAt":1700000000000,"phase":"accepted"}"#
    chat.setPendingSendJSON(json)
    XCTAssertEqual(chat.pendingSend?.id, "turn-old")
    chat.setPendingSendJSON("")
    XCTAssertNil(chat.pendingSend)
  }
}

private extension UIView {
  func findButton(accessibilityIdentifier: String) -> UIButton? {
    if let button = self as? UIButton, button.accessibilityIdentifier == accessibilityIdentifier {
      return button
    }
    for subview in subviews {
      if let found = subview.findButton(accessibilityIdentifier: accessibilityIdentifier) {
        return found
      }
    }
    return nil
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
