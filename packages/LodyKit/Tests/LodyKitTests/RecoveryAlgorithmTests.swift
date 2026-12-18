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
    let sending = creating.with(phase: .sending, dropCreation: true)
    var malformed = waiting
    malformed.send["attachments"] = nil
    let saved = OutboxRecord.encode([waiting, creating, malformed, sending, record("uploaded")])
    let restored = OutboxRecord.restore(saved, awaitingConfirmation: "confirm")
    XCTAssertEqual(restored, [waiting, creating.with(phase: .unknown, reason: "confirm"),
                              sending.with(phase: .unknown, reason: "confirm"), record("uploaded")])
    XCTAssertEqual(OutboxRecord.restore(OutboxRecord.encode(restored), awaitingConfirmation: "again"), restored)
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
    reconcile: (@MainActor (String, String) async throws -> RuntimeContract.RetryPendingInputResultState)? = nil,
    releaseReserve: @escaping @MainActor (String) -> Void = { _ in }
  ) -> OutboxServices {
    OutboxServices(
      createSession: { _ in .unknown(.init()) },
      ensureSession: { _ in },
      sendSessionTurn: { _ in .unknown(.init(id: "")) },
      reconcilePendingInput: reconcile,
      now: { now },
      releaseReserve: releaseReserve,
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
    let acceptedAt = sentAt + 120_000 // Offline draft dispatched 2 minutes later.
    let expectedAuthorTime = ChatAuthors.time(Date(timeIntervalSince1970: sentAt / 1000).ISO8601Format())

    // Anchor prefers acceptedAt over startedAt and expires at exact 30 s boundary.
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
    let beforeExpiry = pending.rows(entries: [], now: acceptedAt + 29_999)
    XCTAssertTrue(beforeExpiry.contains { $0.kind == "duration" && $0.running })
    XCTAssertEqual(beforeExpiry.first?.readState, "seen")
    XCTAssertEqual(beforeExpiry.first?.authorTime, expectedAuthorTime)

    let atExpiry = pending.rows(entries: [], now: acceptedAt + 30_000)
    XCTAssertFalse(atExpiry.contains { $0.kind == "duration" })
    XCTAssertTrue(atExpiry.contains { $0.kind == "delivery" })
    XCTAssertEqual(atExpiry.first?.readState, "sent")
    XCTAssertEqual(atExpiry.first?.authorTime, expectedAuthorTime)

    // Legacy record without acceptedAt falls back to startedAt; non-finite / nil anchors fail closed.
    let legacy = record(startedAt: sentAt)
    XCTAssertTrue(legacy.isOptimisticallyWorking(now: sentAt + 29_999))
    XCTAssertFalse(legacy.isOptimisticallyWorking(now: sentAt + 30_000))
    XCTAssertNil(ChatPendingSend.optimisticWorkingDeadline(phase: "accepted", rpcAccepted: nil, acceptedAt: .nan, startedAt: nil))
    XCTAssertFalse(record(startedAt: sentAt, rpcAccepted: false).isOptimisticallyWorking(now: sentAt + 1_000))
    XCTAssertFalse(record(startedAt: sentAt, phase: .uploaded).isOptimisticallyWorking(now: sentAt + 1_000))
    XCTAssertFalse(record(startedAt: sentAt, phase: .queued).isOptimisticallyWorking(now: sentAt + 1_000))
    XCTAssertFalse(record(startedAt: sentAt, creation: "{}").isOptimisticallyWorking(now: sentAt + 1_000))

    // Unified reconcile outcome mapping enforces acceptedAt/rpcAccepted cleanup across all outcomes.
    let rpcAcked = legacy.accepting(rpcAccepted: true, now: acceptedAt)
    XCTAssertEqual(rpcAcked.acceptedAtMs, acceptedAt)
    XCTAssertEqual(rpcAcked.applyingReconcileResult(.settled), .remove)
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

  func testOutboxDispatcherBackgroundWatermarkRemovesSettledRecord() async {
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

    // 1. Orphaned accepted record absent from the live window reconciles and removes on .settled.
    let settledStore = await memoryStore(initial: [record(sessionId: "s1", sendId: "turn-1", startedAt: oldStartedAt)])
    var settledCalls: [(String, String)] = []
    let settledDispatcher = OutboxDispatcher(
      services: makeServices(now: baseNow, reconcile: { sessionId, inputId in
        settledCalls.append((sessionId, inputId))
        return .settled
      }),
      inflight: OutboxInflight(),
      foreground: "s1"
    ) { $0 }
    settledDispatcher.update(
      store: settledStore,
      inputs: OutboxDispatcher.Inputs(userId: "u1", connected: true, context: laterWindow)
    )
    await waitUntil(settledStore) { $0.isEmpty }
    XCTAssertEqual(settledCalls.count, 1)
    XCTAssertEqual(settledCalls.first?.1, "turn-1")

    // 2. Absent-from-window .accepted and .queued records reconcile once and never loop on subsequent updates.
    for (phase, outcome) in [
      (OutboxPhase.accepted, RuntimeContract.RetryPendingInputResultState.accepted),
      (OutboxPhase.queued, RuntimeContract.RetryPendingInputResultState.queued),
    ] {
      let store = await memoryStore(initial: [record(sessionId: "s1", sendId: "turn-loop", startedAt: oldStartedAt, phase: phase)])
      let inflight = OutboxInflight()
      var reconcileCount = 0
      let dispatcher = OutboxDispatcher(
        services: makeServices(now: baseNow, reconcile: { _, _ in
          reconcileCount += 1
          return outcome
        }),
        inflight: inflight,
        foreground: "s1"
      ) { $0 }
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        var resumed = false
        dispatcher.settled = {
          guard !resumed, reconcileCount == 1, !inflight.contains("s1") else { return }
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
      if outcome == .accepted {
        XCTAssertEqual(store.snapshot.records.first?.isRpcAccepted, false)
        XCTAssertNil(store.snapshot.records.first?.acceptedAtMs)
      }
    }

    // 3. Expired optimistic working window without reconcile downgrades locally only when !promptBusy.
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
