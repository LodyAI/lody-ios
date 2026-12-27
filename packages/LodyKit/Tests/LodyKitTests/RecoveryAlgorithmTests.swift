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
    ensureSession: @escaping @MainActor (String) async throws -> Void = { _ in },
    reconcile: (@MainActor (String, String, Bool) async throws -> RuntimeContract.RetryPendingInputResultState)? = nil,
    releaseReserve: @escaping @MainActor (String) -> Void = { _ in }
  ) -> OutboxServices {
    OutboxServices(
      createSession: { _ in .unknown(.init()) },
      ensureSession: ensureSession,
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

  func testArchivedRecoveryKeepsOriginalUntilUnarchivedWithoutOpeningHistory() async {
    let store = await memoryStore(initial: [
      record(sessionId: "old", startedAt: 1, phase: .unknown),
      record(sessionId: "active", sendId: "turn-2", startedAt: 2, phase: .uploaded),
    ])
    var probes: [String] = []
    var services = makeServices(
      now: 100, ensureSession: { _ in XCTFail("unexpected reserve") },
      reconcile: { _, _, _ in XCTFail("unexpected foreground recovery"); return .pending }
    )
    services.probeBackgroundInput = { id, input in
      probes.append(id + "/" + input)
      return .settled
    }
    let dispatcher = OutboxDispatcher(services: services, inflight: OutboxInflight()) { $0 }
    var inputs = OutboxDispatcher.Inputs(userId: "u1", connected: true,
      sessionWatermarks: ["old": .init(archived: true)])
    dispatcher.update(store: store, inputs: inputs)
    await waitUntil(store) { $0.count == 1 }
    XCTAssertEqual(probes, ["active/turn-2"])
    XCTAssertEqual(store.snapshot.records.first?.sendId, "turn-1")
    XCTAssertEqual(store.snapshot.records.first?.typedPhase, .unknown)
    inputs.sessionWatermarks["old"]?.archived = false
    dispatcher.update(store: store, inputs: inputs)
    await waitUntil(store) { $0.isEmpty }
    XCTAssertEqual(probes, ["active/turn-2", "old/turn-1"])
  }

  func testBackgroundRecoveryRechecksRecordAfterReserve() async {
    let store = await memoryStore(initial: [record(startedAt: 1, phase: .unknown)])
    let released = expectation(description: "release after record removal")
    let services = makeServices(
      now: 100,
      ensureSession: { id in _ = await store.remove(id).result },
      reconcile: { _, _, _ in XCTFail("Record already removed"); return .pending },
      releaseReserve: { _ in released.fulfill() }
    )
    let dispatcher = OutboxDispatcher(services: services, inflight: OutboxInflight()) { $0 }
    dispatcher.update(store: store, inputs: .init(userId: "u1", connected: true))
    await fulfillment(of: [released], timeout: 3)
    withExtendedLifetime(dispatcher) {}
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

    // 1. Orphaned accepted record absent from the live window inspects read-only, stays non-blocking, releases reserve, and removes on .settled.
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
        reconcile: { sessionId, inputId, readOnly in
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
        guard !resumed, settledStore.snapshot.records.isEmpty, !settledInflight.isInspecting("s1") else { return }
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
          reconcile: { _, _, readOnly in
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
        reconcile: { _, _, _ in throw OutboxError.scopeExpired },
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
    XCTAssertTrue(context.plan([:]).guide)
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
