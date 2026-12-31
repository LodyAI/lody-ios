import Foundation
import LodyCore

struct OutboxServices {
  var createSession: @MainActor (String) async throws -> RuntimeContract.CreateSessionResult
  var ensureSession: @MainActor (String) async throws -> Void
  var sendSessionTurn: @MainActor (String, OutboxUpload) async throws -> RuntimeContract.SendTurnResult
  typealias Reconcile = @MainActor (RuntimeContract.RetryPendingInputParams) async throws -> RuntimeContract.RetryPendingInputResult
  var reconcilePendingInput: Reconcile? = nil
  // Only a backend without one-shot reads returns nil. A failed read must
  // never fall through to opening the transcript.
  var probeBackgroundInput: @MainActor (RuntimeContract.RetryPendingInputParams) async throws -> RuntimeContract.RetryPendingInputResult? = { _ in nil }
  var sleep: @MainActor (_ milliseconds: Int) async throws -> Void = { milliseconds in
    try await Task.sleep(for: .milliseconds(milliseconds))
  }
  var scheduleScan: @MainActor (@escaping @MainActor () -> Void) -> Void = { work in
    Task { @MainActor in work() }
  }
  var now: @MainActor () -> Double = { Date().timeIntervalSince1970 * 1000 }
  var canAccess: @MainActor (OutboxStore) -> Bool = { _ in true }
  var releaseReserve: @MainActor (String) -> Void
  var releaseIdleReserve: @MainActor (String) -> Void = { _ in }
  var alert: @MainActor (_ title: String, _ message: String) -> Void
}

final class OutboxInflight: @unchecked Sendable {
  private let lock = NSLock()
  private var ids = Set<String>()
  private var reconcilingIds = Set<String>()
  private var inspectingIds = Set<String>()

  /// True while a blocking dispatch or uncertain-record recovery is in flight for `id`.
  func contains(_ id: String) -> Bool { lock.withLock { ids.contains(id) } }
  func count(excluding foreground: String) -> Int {
    lock.withLock { ids.count - (ids.contains(foreground) ? 1 : 0) }
  }
  func set(_ id: String, _ active: Bool) {
    lock.withLock {
      if active { ids.insert(id) } else { ids.remove(id) }
    }
  }
  func isReconciling(_ id: String) -> Bool { lock.withLock { reconcilingIds.contains(id) } }
  func setReconciling(_ id: String, _ active: Bool) {
    lock.withLock {
      if active { reconcilingIds.insert(id) } else { reconcilingIds.remove(id) }
    }
  }
  /// True while a non-blocking read-only post-handoff inspection is in flight for `id`.
  func isInspecting(_ id: String) -> Bool { lock.withLock { inspectingIds.contains(id) } }
  func setInspecting(_ id: String, _ active: Bool) {
    lock.withLock {
      if active { inspectingIds.insert(id) } else { inspectingIds.remove(id) }
    }
  }
}

/// Manages bounded per-input retry budgets, sleep timers, and readiness-edge
/// resets for a single retry domain (reconcile, session creation, or transient send sync).
///
/// Invariants:
/// - `reserveRetry` marks a session waiting *before* any async store write so synchronous store
///   change notifications cannot re-dispatch early; `armTimer` is fenced by `epoch` so teardown or
///   reconnect during the write cannot resurrect a stale timer.
/// - A later send cannot cancel an earlier turn’s inspection timer or reset its retry budget.
@MainActor
private final class SessionRetryTracker {
  private struct Entry {
    var retriesUsed = 0
    var waiting = false
    var exhausted = false
    var task: Task<Void, Never>?
  }

  let backoffMs: [Int]
  private var entries: [OutboxRecord.Key: Entry] = [:]
  private var wasReady = false
  private var epoch = 0

  init(backoffMs: [Int]) {
    self.backoffMs = backoffMs
  }

  isolated deinit {
    resetAll()
  }

  @discardableResult
  func updateReadiness(_ ready: Bool, active: Bool) -> Bool {
    guard active else {
      resetAll()
      wasReady = false
      return true
    }
    let reset = ready && !wasReady
    if reset { resetAll() }
    wasReady = ready
    return reset
  }

  func prune(keeping active: Set<OutboxRecord.Key>) {
    for key in Array(entries.keys) where !active.contains(key) {
      clear(key)
    }
  }

  func clear(_ sessionId: String) {
    for key in Array(entries.keys) where key.sessionId == sessionId { clear(key) }
  }

  func clear(_ key: OutboxRecord.Key) {
    entries.removeValue(forKey: key)?.task?.cancel()
  }

  func resetAll() {
    epoch &+= 1
    for entry in entries.values { entry.task?.cancel() }
    entries.removeAll()
  }

  func canAttempt(_ record: OutboxRecord) -> Bool {
    guard let entry = entries[record.key] else { return true }
    return !entry.waiting && !entry.exhausted
  }

  func isExhausted(_ record: OutboxRecord) -> Bool {
    entries[record.key]?.exhausted == true
  }

  func beginInflight(_ record: OutboxRecord) -> Int {
    let id = record.key
    var entry = entries[id] ?? Entry()
    entry.task?.cancel()
    entry.task = nil
    entry.waiting = true
    entry.exhausted = false
    entries[id] = entry
    return epoch
  }

  func reserveRetry(
    for record: OutboxRecord,
    requireExisting: Bool = false,
    keepExhausted: Bool = false,
    expectedEpoch: Int? = nil
  ) -> (delayMs: Int, epoch: Int)? {
    if let expectedEpoch, epoch != expectedEpoch { return nil }
    let id = record.key
    if requireExisting, entries[id] == nil { return nil }
    var entry = entries[id] ?? Entry()
    guard entry.retriesUsed < backoffMs.count else {
      if keepExhausted {
        entry.task?.cancel()
        entry.task = nil
        entry.waiting = false
        entry.exhausted = true
        entries[id] = entry
      } else {
        clear(id)
      }
      return nil
    }
    let delayMs = backoffMs[entry.retriesUsed]
    entry.retriesUsed += 1
    entry.task?.cancel()
    entry.task = nil
    entry.waiting = true
    entry.exhausted = false
    entries[id] = entry
    return (delayMs: delayMs, epoch: epoch)
  }

  func armTimer(
    for record: OutboxRecord,
    delayMs: Int,
    epoch: Int,
    sleep: @escaping @MainActor (Int) async throws -> Void,
    onWake: @escaping @MainActor () -> Void
  ) {
    let id = record.key
    guard self.epoch == epoch, entries[id] != nil else { return }
    entries[id]?.task?.cancel()
    entries[id]?.task = Task { @MainActor [weak self] in
      do { try await sleep(delayMs) } catch { return }
      guard let self, !Task.isCancelled, self.epoch == epoch, self.entries[id] != nil else { return }
      self.entries[id]?.task = nil
      self.entries[id]?.waiting = false
      onWake()
    }
  }
}

/// Coordinates durable Outbox dispatch, bounded transient-sync retries, and non-replaying
/// reconciliation for either one foreground conversation or all background sessions.
///
/// Key invariants:
/// - **No silent replay of uncertain writes:** Once `createSession` or `sendSessionTurn` is invoked,
///   throws or ambiguous replies always transition to `unknown` (never back to `waiting`) and rely
///   on `reconcilePendingInput`. Only explicitly unwritten outcomes (`rejected`, `ensureSession`
///   transient `RuntimeFailure`, or `not_sent` with a transient sync reason) return to `waiting`.
/// - **Stable identity:** Retrying preserves `record.sendId` and never re-runs `createSession` after
///   `creation` has been dropped.
/// - **In-flight retry budgets stay intact:** Exhaustive `Phase` handling keeps retry counters alive
///   across `.creating` and `.sending` transitions so store notifications during dispatch cannot
///   reset backoff into an infinite loop.
@MainActor
final class OutboxDispatcher {
  struct Inputs: Equatable {
    var userId = ""
    var connected = false
    var foregroundSessionId = ""
    var sessionWatermarks: [String: CatalogSessionWatermarks] = [:]
    var catalogRevision = 0
    var presenceLive = false
    var onlineMachines: Set<String> = []
    var context = OutboxForeground()
  }

  private typealias Plan = (queue: Bool, guide: Bool)

  private struct Trigger: Equatable {
    let store: ObjectIdentifier?
    let revision: Int
    let userId: String
    let connected: Bool
    let foregroundSessionId: String
    let catalogRevision: Int
    let context: OutboxForeground
    /// Only compared when `catalogRevision == 0` (e.g. unit tests); live catalogs version `sessionWatermarks` by `catalogRevision`.
    let sessionWatermarks: [String: CatalogSessionWatermarks]?

    init(store: ObjectIdentifier?, revision: Int, inputs: Inputs) {
      self.store = store
      self.revision = revision
      self.userId = inputs.userId
      self.connected = inputs.connected
      self.foregroundSessionId = inputs.foregroundSessionId
      self.catalogRevision = inputs.catalogRevision
      self.context = inputs.context
      self.sessionWatermarks = inputs.catalogRevision == 0 ? inputs.sessionWatermarks : nil
    }
  }

  static let maxSessionReserves = 8
  static let handedOffAbsenceGraceMs: Double = 5_000
  static let reconcileBackoffMs = [1_000, 2_000]
  static let maxReconcileAttempts = reconcileBackoffMs.count + 1
  static let creationRetryBackoffMs = [500, 1_500, 3_000]
  static let maxCreationRetries = creationRetryBackoffMs.count
  static let sendSyncRetryBackoffMs = [500, 1_500, 3_000]
  static let maxSendSyncRetries = sendSyncRetryBackoffMs.count

  private static let retryableSendReasons: Set<String> = [
    "session_not_ready",
    "metadata_not_ready",
  ]
  private static let retryableEnsureCodes: Set<String> = [
    "not_ready",
    "timeout",
    "send_timeout",
    "runtime_replaced",
    "session_not_ready",
    "metadata_not_ready",
    "machine_not_ready",
    "connection_switched",
    "sync_failed",
    "history_failed",
    "network_error",
    "rate_limited",
    "stalled_cursor",
    "stream_closed",
    "offline",
  ]
  static let busy: Set<String> = ["running", "initializing", "processing", "in_progress", "queued", "requestPermission", "waiting"]

  let inflight: OutboxInflight
  var settled: (() -> Void)?
  private let services: OutboxServices
  private let text: (String) -> String
  private let foreground: String?
  private var store: OutboxStore?
  private var inputs = Inputs()
  private var released: [String: String] = [:]
  private var trigger: Trigger?
  private var scheduled = false
  private var observer: NSObjectProtocol?
  private enum HandedOffAction: Equatable {
    case reconcile(downgradeIfUnavailable: Bool)
    case wake(deadlineMs: Double)
    case expireSteer
    case idle
  }

  private var inspecting = Set<String>()
  private var inspected = Set<String>()
  private var handedOffWakeTask: Task<Void, Never>?
  private var handedOffWakeKey = ""
  private let reconcileRetries = SessionRetryTracker(backoffMs: reconcileBackoffMs)
  private let creationRetries = SessionRetryTracker(backoffMs: creationRetryBackoffMs)
  private let sendSyncRetries = SessionRetryTracker(backoffMs: sendSyncRetryBackoffMs)

  private var isSendReady: Bool {
    foreground == nil ? inputs.connected : (inputs.context.live && !inputs.context.overflow)
  }

  init(services: OutboxServices, inflight: OutboxInflight, foreground: String? = nil, text: @escaping (String) -> String) {
    self.services = services
    self.inflight = inflight
    self.foreground = foreground
    self.text = text
    // The page and background dispatchers share one inflight set. A dispatcher that saw a session
    // held by the other one recorded its trigger and returned; nothing else wakes it once the hold
    // ends, so a settled record (unknown, accepted, waiting) would keep its stale status.
    observer = NotificationCenter.default.addObserver(forName: .lodyOutboxInflightReleased, object: inflight, queue: nil) {
      [weak self] note in
      let releaser = note.userInfo?["dispatcher"] as? ObjectIdentifier
      MainActor.assumeIsolated {
        guard let self, releaser != ObjectIdentifier(self) else { return }
        self.trigger = nil
        self.schedule()
        // The page's composer reads the shared set for canSend; refresh it even if no record changes.
        self.settled?()
      }
    }
  }

  isolated deinit {
    if let observer { NotificationCenter.default.removeObserver(observer) }
    handedOffWakeTask?.cancel()
    for id in inspecting { inflight.setInspecting(id, false) }
    inspecting.removeAll()
    reconcileRetries.resetAll()
    creationRetries.resetAll()
    sendSyncRetries.resetAll()
  }

  func update(store: OutboxStore?, inputs: Inputs) {
    if self.store !== store {
      reconcileRetries.resetAll()
      creationRetries.resetAll()
      sendSyncRetries.resetAll()
      inspected.removeAll()
      released.removeAll()
      clearHandedOffWake()
    } else if let store, inputs.onlineMachines != self.inputs.onlineMachines {
      // A locally live session can exhaust its checks before the host has
      // reconnected. Only a transition for the original machine grants a
      // new bounded check of that input. Never reset the send retry budget.
      let returned = inputs.onlineMachines.subtracting(self.inputs.onlineMachines)
      if !returned.isEmpty {
        for turn in store.snapshot.records where turn.needsHandoffRecovery || turn.needsSteerInspection {
          guard let machine = turn.session["machineId"]?.string, returned.contains(machine) else { continue }
          reconcileRetries.clear(turn.key)
          inspected.remove(turn.sendId)
          trigger = nil
        }
      }
    }
    if foreground == nil, inputs.presenceLive, !self.inputs.presenceLive, let store {
      for turn in store.snapshot.records where sendSyncRetries.isExhausted(turn) {
        sendSyncRetries.clear(turn.key)
        trigger = nil
      }
    }
    self.store = store
    self.inputs = inputs
    let active = store != nil
    if reconcileRetries.updateReadiness(isSendReady, active: active) {
      inspected.removeAll()
      clearHandedOffWake()
    }
    sendSyncRetries.updateReadiness(isSendReady, active: active)
    creationRetries.updateReadiness(inputs.connected, active: active)
    schedule()
  }

  private func clearHandedOffWake() {
    handedOffWakeTask?.cancel()
    handedOffWakeTask = nil
    handedOffWakeKey = ""
  }

  private func scheduleHandedOffWake(for record: OutboxRecord, deadlineMs: Double, nowMs: Double) {
    let key = "\(record.sessionId):\(record.sendId):\(record.phase):\(Int64(deadlineMs.rounded()))"
    if handedOffWakeKey == key, handedOffWakeTask != nil { return }
    clearHandedOffWake()
    handedOffWakeKey = key
    let delayMs = max(1, Int(ceil(deadlineMs - nowMs)))
    let sleep = services.sleep
    handedOffWakeTask = Task { @MainActor [weak self] in
      do { try await sleep(delayMs) } catch { return }
      guard let self, !Task.isCancelled, self.handedOffWakeKey == key else { return }
      self.handedOffWakeTask = nil
      self.handedOffWakeKey = ""
      self.trigger = nil
      self.schedule()
      self.settled?()
    }
  }

  func schedule() {
    guard !scheduled else { return }
    scheduled = true
    services.scheduleScan { [weak self] in
      guard let self else { return }
      self.scheduled = false
      self.run()
    }
  }

  private func run() {
    guard let store, store.admitted, services.canAccess(store) else {
      trigger = nil
      return
    }
    let next = Trigger(store: ObjectIdentifier(store), revision: store.revision, inputs: inputs)
    guard next != trigger else { return }
    trigger = next
    guard store.snapshot.ready else { return }
    let records = store.snapshot.records
    let activeSessions = Set(records.map(\.sessionId))
    let activeTurns = Set(records.lazy.filter { (!$0.awaitingTranscript || $0.needsHandoffRecovery) && $0.typedPhase != .failed }.map(\.key))
    reconcileRetries.prune(keeping: activeTurns)
    creationRetries.prune(keeping: activeTurns)
    sendSyncRetries.prune(keeping: activeTurns)
    let sessions = Dictionary(grouping: records, by: \.sessionId)
    if let foreground {
      let turns = sessions[foreground] ?? []
      inspected.formIntersection(turns.map(\.sendId))
      guard !inflight.contains(foreground) else { return }
      let context = inputs.context
      let remaining = turns.filter { turn in
        let id = turn.sendId
        if turn.localSaveFailed { return false }
        if turn.typedPhase == .waiting, !store.canDispatch(turn) { return true }
        let owner = context.transcript.ownedOutcomes[turn.inputId]
        if turn.ownedRequest != nil || turn.inputRevision != nil || owner != nil {
          // The queue source still needs its own dequeue/transfer proof.
          if turn.needsQueueRecovery { return !store.isMoving(turn.key) }
          if turn.awaitingTranscript || turn.typedPhase == .queued { return false }
          if let result = owner?.verdict(for: turn),
             case .update(let next) = turn.applyingReconcileResult(result), next != turn {
            store.put(next, replacing: turn)
            return false
          }
          return !turn.deliveryUnknown && !store.isMoving(turn.key)
        }
        if turn.awaitingTranscript || turn.needsHandoffRecovery {
          // The application may have closed between the history write and the
          // first receipt. Presentation can advance while the source is checked.
          if turn.isGuide, turn.send["queueSourceId"] != nil, turn.steerDelivery == nil,
             context.transcript.pendingSteers[id] != nil || context.transcript.steerUnknown.contains(id) {
            var delivery = context.transcript.pendingSteers[id] ?? .unknown
            if !context.live && delivery == .confirming { delivery = .unknown }
            store.put(turn.recordingSteer(delivery, at: services.now()), replacing: turn)
            return false
          }
          return turn.needsHandoffRecovery && !store.isMoving(turn.key)
        }
        if turn.tracksSteer {
          // A later turn, a generic watermark or a still-open assistant
          // cannot prove which Steer was applied.
          if context.transcript.steerUnknown.contains(id) {
            let next = turn.withUnknownSteerOutcome()
            if next != turn { store.put(next, replacing: turn) }
            return false
          }
          if context.transcript.settled.contains(id) {
            store.put(turn.awaitingTranscriptEntry(), replacing: turn)
            return false
          }
          return true
        }
        let handedOff = turn.typedPhase?.isHandedOff == true
        if turn.creation == nil, context.transcript.settled.contains(id) || context.watermarks.isSettled(id)
          || (handedOff && (context.transcript.replied.contains(id) || context.transcript.answered.contains(id))) {
          store.put(turn.awaitingTranscriptEntry(), replacing: turn)
          return false
        }
        return true
      }
      // Serialize dispatch, not presentation. Released turns must not consume a
      // retry budget, a timer or a dispatch slot belonging to a newer input.
      if let owner = remaining.first(where: { $0.holdsComposer || $0.creation != nil }) {
        considerForeground(owner, store: store)
      } else {
        inspectHandoffs(remaining, store: store, sessionId: foreground)
      }
      return
    }
    guard !inputs.userId.isEmpty else { return }
    released = released.filter { activeSessions.contains($0.key) }
    var visited = Set<String>()
    for record in records where visited.insert(record.sessionId).inserted {
      let id = record.sessionId
      guard let turns = sessions[id], !inflight.contains(id) else { continue }
      let marks = inputs.sessionWatermarks[id]
      var owner: OutboxRecord?
      for turn in turns where !turn.awaitingTranscript {
        guard let phase = turn.typedPhase else { continue }
        if turn.needsOwnerReceipt {
          if owner == nil { owner = turn }
          continue
        }
        // A guide receipt may still arrive after the latest catalog watermark.
        if turn.ownedRequest != nil || turn.inputRevision != nil || turn.tracksSteer || turn.needsHandoffRecovery
          || turn.localSaveFailed || turn.deliveryUnknown { continue }
        if turn.creation == nil,
           ((phase.isHandedOff || phase.isUncertain || phase == .failed) && marks?.isSettled(turn.sendId) == true)
           || (phase.isUncertain && marks?.matchesLatest(turn.sendId) == true) {
          store.put(turn.awaitingTranscriptEntry(), replacing: turn)
        } else if owner == nil && (turn.holdsComposer || turn.creation != nil && phase != .failed) {
          owner = turn
        }
      }
      guard let owner else {
        reconcileRetries.clear(id)
        creationRetries.clear(id)
        sendSyncRetries.clear(id)
        if let last = turns.last, released[id] != last.sendId {
          released[id] = last.sendId
          services.releaseIdleReserve(id)
        }
        continue
      }
      consider(owner, store: store)
    }
  }

  // A durable phase can outlive the task by days. Only work holding the
  // shared dispatch slot competes with other sessions for background sync.
  private var hasBackgroundReserve: Bool {
    inflight.count(excluding: inputs.foregroundSessionId) < Self.maxSessionReserves
  }

  private func consider(_ record: OutboxRecord, store: OutboxStore) {
    let id = record.sessionId
    guard let phase = record.typedPhase else { return }
    if record.creation == nil { creationRetries.clear(id) }
    else { sendSyncRetries.clear(id) }
    released[id] = nil
    let watermarks = inputs.sessionWatermarks[id]

    if record.creation != nil, watermarks != nil, phase == .unknown, !record.missingProgress, targetMatches(record) {
      creationRetries.clear(id)
      store.put(record.with(phase: .waiting, dropCreation: true), replacing: record)
      return
    }
    if id == inputs.foregroundSessionId {
      creationRetries.clear(id)
      sendSyncRetries.clear(id)
      return
    }

    switch phase {
    case .creating, .sending:
      // run() skipped active holders. A lock or scope change may have prevented
      // the previous holder from recording its result. Never silently replay it.
      store.put(record.with(phase: .unknown), replacing: record)
      return
    case .unknown, .uploaded:
      sendSyncRetries.clear(id)
      // Keep the original ID actionable. Only positive watermarks above may retire it.
      if !targetMatches(record) {
        reconcileRetries.clear(record.key)
        return
      }
      guard record.creation == nil, !inflight.contains(id), hasBackgroundReserve,
            inputs.connected, services.reconcilePendingInput != nil,
            phase == .unknown || !record.isGuide,
            reconcileRetries.canAttempt(record) else { return }
      startReconcile(record, store: store, nonBlocking: false)
    case .waiting:
      let tracker = record.creation == nil ? sendSyncRetries : creationRetries
      guard !inflight.contains(id), inputs.connected, store.canDispatch(record), targetMatches(record),
            hasBackgroundReserve, tracker.canAttempt(record) else { return }
      start(record, store: store, plan: nil)
    case .accepted, .queued, .failed:
      return
    }
  }

  private static func handedOffAction(
    for record: OutboxRecord,
    context: OutboxForeground,
    inspected: Bool,
    nowMs: Double
  ) -> HandedOffAction {
    if record.tracksSteer {
      guard record.needsSteerInspection else { return .idle }
      // The live RPC gets 35s from submission, independent of offline draft
      // age. If its source disappears, the bubble must still become actionable.
      if record.steerDelivery == .confirming {
        let start = record.send["steerRequestedAt"]?.number ?? record.send["startedAt"]?.number
        if let start, start.isFinite, start <= nowMs, start + 40_000 > nowMs {
          return .wake(deadlineMs: start + 40_000)
        }
        return .expireSteer
      }
      guard context.live, !context.overflow else { return .idle }
      return .reconcile(downgradeIfUnavailable: false)
    }
    let anchor = record.optimisticWorkingAnchorMs
    let optimisticDeadline = record.optimisticWorkingDeadlineMs()
    let optimisticWorking = record.isOptimisticallyWorking(now: nowMs)
    let optimisticExpired = record.typedPhase == .accepted && record.isRpcAccepted && !context.promptBusy && !optimisticWorking

    let absentFromWindow = context.live && !context.overflow
      && !context.transcript.entryIds.contains(record.sendId)
      && !context.transcript.queued.contains(record.sendId)
    let canReconcileAbsent = absentFromWindow && !inspected
    let absenceDeadline = canReconcileAbsent ? anchor.map { $0 + handedOffAbsenceGraceMs } : nil
    let absentPastGrace: Bool
    if !canReconcileAbsent {
      absentPastGrace = false
    } else if let absenceDeadline {
      absentPastGrace = nowMs >= absenceDeadline
    } else {
      absentPastGrace = true
    }

    if optimisticExpired || absentPastGrace {
      return .reconcile(downgradeIfUnavailable: optimisticExpired)
    }
    let nextDeadline = [optimisticWorking ? optimisticDeadline : nil, absenceDeadline]
      .compactMap { $0 }
      .min()
    if let nextDeadline {
      return .wake(deadlineMs: nextDeadline)
    }
    return .idle
  }

  private func inspectHandoffs(_ turns: [OutboxRecord], store: OutboxStore, sessionId: String) {
    creationRetries.clear(sessionId)
    sendSyncRetries.clear(sessionId)
    guard !inflight.isInspecting(sessionId) else { return }
    let context = inputs.context, now = services.now()
    let canRead = context.live && !context.overflow && !inputs.userId.isEmpty && services.reconcilePendingInput != nil
    var wake: (record: OutboxRecord, deadline: Double)?
    for turn in turns where turn.needsHandoffRecovery || turn.typedPhase?.isHandedOff == true || turn.needsSteerInspection {
      if turn.needsHandoffRecovery {
        if canRead, canInspect(turn, store: store), reconcileRetries.canAttempt(turn) {
          clearHandedOffWake()
          startReconcile(turn, store: store, nonBlocking: true)
          return
        }
        continue
      }
      switch Self.handedOffAction(for: turn, context: context, inspected: inspected.contains(turn.sendId), nowMs: now) {
      case .reconcile(let downgrade):
        guard canInspect(turn, store: store) else { continue }
        if canRead, !reconcileRetries.isExhausted(turn) {
          guard reconcileRetries.canAttempt(turn) else { continue }
          clearHandedOffWake()
          startReconcile(turn, store: store, nonBlocking: true)
          return
        }
        if canRead { inspected.insert(turn.sendId) }
        if downgrade { store.put(turn.accepting(.unconfirmed), replacing: turn) }
      case .expireSteer:
        store.put(turn.recordingSteer(.unknown), replacing: turn)
      case .wake(let deadline):
        if deadline < (wake?.deadline ?? .infinity) { wake = (turn, deadline) }
      case .idle:
        break
      }
    }
    if let wake { scheduleHandedOffWake(for: wake.record, deadlineMs: wake.deadline, nowMs: now) }
    else { clearHandedOffWake() }
  }

  private func considerForeground(_ record: OutboxRecord, store: OutboxStore) {
    let id = record.sessionId, context = inputs.context
    guard let phase = record.typedPhase else { return }
    if record.creation == nil { creationRetries.clear(id) }
    else { sendSyncRetries.clear(id) }
    guard !inflight.contains(id) else { return }

    if record.creation != nil, context.serverCreated, phase == .unknown, !record.missingProgress, targetMatches(record) {
      creationRetries.clear(id)
      clearHandedOffWake()
      store.put(record.with(phase: .waiting, dropCreation: true), replacing: record)
      return
    }

    let canReconcile = !context.overflow && !inputs.userId.isEmpty && context.live && services.reconcilePendingInput != nil
    let waitingLanded = phase == .waiting && record.creation == nil && context.transcript.entryIds.contains(record.sendId)
    let uncertain = record.creation == nil
      && (phase == .unknown || (phase == .uploaded && !record.isGuide) || waitingLanded)
    if uncertain {
      if waitingLanded && !store.canDispatch(record) { return }
      clearHandedOffWake()
      sendSyncRetries.clear(id)
      if canReconcile, reconcileRetries.canAttempt(record) {
        startReconcile(record, store: store, nonBlocking: false)
      }
      return
    }

    clearHandedOffWake()
    reconcileRetries.clear(record.key)
    switch phase {
    case .creating, .sending:
      store.put(record.with(phase: .unknown), replacing: record)
      return
    case .accepted, .queued, .failed:
      sendSyncRetries.clear(id)
      return
    case .unknown, .uploaded:
      return
    case .waiting:
      guard !context.overflow, !inputs.userId.isEmpty,
            record.creation != nil || !context.transcript.entryIds.contains(record.sendId) else { return }
      let readyToStart: Bool
      if record.creation == nil {
        readyToStart = context.live && sendSyncRetries.canAttempt(record)
      } else {
        readyToStart = inputs.connected && creationRetries.canAttempt(record)
      }
      guard readyToStart else { return }
      start(record, store: store, plan: context.plan(record.send))
    }
  }

  static func isRetryableEnsureError(_ error: Error) -> Bool {
    guard let failure = error as? RuntimeFailure else { return false }
    if failure.retryable || retryableEnsureCodes.contains(failure.code) { return true }
    guard let detail = failure.detail?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
    return retryableEnsureCodes.contains(detail)
  }

  // Completing a check triggers another scan. Reject an ineligible row
  // before taking a slot, then recheck the same conditions across awaits.
  private func canInspect(_ record: OutboxRecord, store: OutboxStore) -> Bool {
    targetMatches(record) && !store.isMoving(record.key) && record.creation == nil
      && (!record.awaitingTranscript || record.needsHandoffRecovery) && record.typedPhase?.isReconcilable == true
  }

  private func startReconcile(_ record: OutboxRecord, store: OutboxStore, nonBlocking: Bool) {
    guard canInspect(record, store: store), let reconcilePendingInput = services.reconcilePendingInput else { return }
    let id = record.sessionId
    let startEpoch = reconcileRetries.beginInflight(record)
    if nonBlocking {
      inflight.setInspecting(id, true)
      inspecting.insert(id)
    } else {
      inflight.set(id, true)
      inflight.setReconciling(id, true)
      settled?()
    }
    Task { @MainActor [self] in
      let resolved = await self.reconcile(
        record,
        store: store,
        readOnly: nonBlocking && !record.needsHandoffRecovery,
        reconcilePendingInput: reconcilePendingInput
      )
      if nonBlocking {
        self.releaseInspecting(id)
      } else {
        self.inflight.setReconciling(id, false)
        self.release(id)
      }
      // A replacement workspace may already have deferred the same session
      // ID while this operation held the shared slot. Wake its owner too.
      defer {
        self.trigger = nil
        self.schedule()
        self.settled?()
      }
      guard self.store === store else { return }
      if resolved || store.snapshot.record(record.key) != record {
        self.reconcileRetries.clear(record.key)
      } else if let slot = self.reconcileRetries.reserveRetry(
        for: record, requireExisting: true, keepExhausted: true, expectedEpoch: startEpoch
      ) {
        self.reconcileRetries.armTimer(for: record, delayMs: slot.delayMs, epoch: slot.epoch, sleep: self.services.sleep) {
          [weak self] in
          self?.trigger = nil
          self?.schedule()
        }
      } else if self.reconcileRetries.isExhausted(record),
                let current = store.snapshot.record(record.key) {
        if current.needsHandoffRecovery {
          // Preserve the known route and any receipt. Failure to verify the
          // queue or dispatch marker is not a new Steer delivery verdict.
          if !current.handoffBlocked {
            var blocked = current
            blocked.send["handoffBlocked"] = .bool(true)
            store.put(blocked, replacing: current)
          }
        } else if current.tracksSteer && current.steerDelivery == .confirming {
          store.put(current.recordingSteer(.unknown), replacing: current)
        } else if current.typedPhase == .waiting {
          store.put(current.with(phase: .unknown))
        } else if current.typedPhase == .accepted, current.isRpcAccepted {
          store.put(current.accepting(.unconfirmed))
        }
      }
    }
  }

  private func reconcile(
    _ record: OutboxRecord,
    store: OutboxStore,
    readOnly: Bool,
    reconcilePendingInput: OutboxServices.Reconcile
  ) async -> Bool {
    let id = record.sessionId, sendId = record.sendId
    let stillMatches = { () -> OutboxRecord? in
      guard self.store === store, store.admitted, self.services.canAccess(store),
            let current = store.snapshot.record(record.key), current == record,
            self.canInspect(current, store: store) else { return nil }
      return current
    }
    guard stillMatches() != nil else { return true }
    do {
      let request = record.recoveryRequest(readOnly: readOnly)
      let result: RuntimeContract.RetryPendingInputResult
      if foreground == nil, let outcome = try await services.probeBackgroundInput(request) {
        result = outcome
      } else {
        try await services.ensureSession(id)
        defer { if services.canAccess(store) { services.releaseReserve(id) } }
        guard stillMatches() != nil else { return true }
        result = try await reconcilePendingInput(request)
      }
      guard let current = stillMatches() else { return true }
      switch current.applyingReconcileReceipt(result) {
      case .remove:
        let removal = store.remove(current)
        _ = await removal.result
        return true
      case .update(let next):
        if current.typedPhase?.isHandedOff == true && (result.state == .accepted || result.state == .queued) {
          inspected.insert(sendId)
        }
        _ = await store.put(next, replacing: current).result
        return true
      case .unchanged:
        return false
      }
    } catch {
      return false
    }
  }

  private func targetMatches(_ record: OutboxRecord) -> Bool {
    let current = foreground == nil ? inputs.sessionWatermarks[record.sessionId] : inputs.context.watermarks
    guard current?.archived != true else { return false }
    guard let machine = current?.machineId, !machine.isEmpty,
          let intended = record.session["machineId"]?.string, !intended.isEmpty else { return true }
    return machine == intended
  }

  private func start(_ record: OutboxRecord, store: OutboxStore, plan: Plan?) {
    guard store.canDispatch(record), targetMatches(record) else { return }
    let id = record.sessionId
    inflight.set(id, true)
    let marked = record.with(phase: record.creation == nil ? .sending : .creating)
    let marking = store.put(marked, replacing: record)
    let userId = inputs.userId
    Task { @MainActor in
      await self.dispatch(record, marked: marked, marking: marking, store: store, userId: userId, plan: plan)
      self.release(id)
      self.trigger = nil
      self.schedule()
      self.settled?()
    }
  }

  private func release(_ id: String) {
    inflight.set(id, false)
    // Other dispatchers may have deferred this session while this one held it.
    NotificationCenter.default.post(name: .lodyOutboxInflightReleased, object: inflight,
                                    userInfo: ["dispatcher": ObjectIdentifier(self)])
  }

  private func releaseInspecting(_ id: String) {
    guard inspecting.remove(id) != nil else { return }
    inflight.setInspecting(id, false)
  }

  private func dispatch(_ record: OutboxRecord, marked: OutboxRecord, marking: Task<Void, Error>,
                        store: OutboxStore, userId: String, plan: Plan?) async {
    let id = record.sessionId
    do {
      try await marking.value
    } catch {
      creationRetries.clear(id)
      sendSyncRetries.clear(id)
      // The durable body is still owned by this device. Surface the failed
      // marker on that bubble, without starting a request or opening a modal.
      _ = await store.put(record.with(phase: .failed, reason: text("send.error.draftSaveFailed")), replacing: marked).result
      return
    }
    guard store.snapshot.record(marked.key) == marked else { return }
    guard self.store === store, services.canAccess(store), store.admitted, inputs.userId == userId, targetMatches(record) else {
      _ = await store.put(record, replacing: marked).result
      return
    }
    if let creation = record.creation {
      await dispatchCreation(record, creation: creation, store: store)
    } else {
      await dispatchSend(record, store: store, userId: userId, plan: plan)
    }
  }

  private func dispatchCreation(_ record: OutboxRecord, creation: String, store: OutboxStore) async {
    let id = record.sessionId
    let marked = record.with(phase: .creating)
    let result: RuntimeContract.CreateSessionResult
    do {
      result = try await services.createSession(creation)
    } catch {
      creationRetries.clear(id)
      _ = await store.put(record.with(phase: .unknown), replacing: marked).result
      return
    }
    guard store.snapshot.record(record.key) == marked else { return }
    switch result {
    case .created(let value):
      creationRetries.clear(id)
      // Keep the session until start's single release. Publishing the durable
      // waiting row can wake this dispatcher before the write await resumes.
      // An early release lets creation's cleanup clear the first send's hold.
      var created = record.with(phase: .waiting, dropCreation: true)
      let session = value.session
      guard session.id == id, record.session["machineId"]?.string.map({ $0 == session.machineId }) ?? true else {
        _ = await store.put(record.with(phase: .unknown), replacing: marked).result
        return
      }
      created.session = [
        "id": .string(session.id), "machineId": .string(session.machineId), "title": .string(session.title),
        "status": .string(session.status), "archived": .bool(session.archived), "pinned": .bool(session.pinned),
        "projectId": .string(session.projectId), "createdAt": .string(session.createdAt),
      ]
      created.session["parentSessionId"] = session.parentSessionId.map(OutboxValue.string)
      created.session["cliType"] = session.cliType.map(OutboxValue.string)
      created.session["agentType"] = session.agentType.map(OutboxValue.string)
      _ = await store.put(created, replacing: marked).result
    case .rejected(let value):
      let reason = value.reason?.rawValue
      if value.reason?.isRetryableCreation == true {
        do {
          if try await retryTransient(record, store: store, tracker: creationRetries, isReady: { self.inputs.connected }) {
            return
          }
        } catch {
          creationRetries.clear(id)
          await fail(record, store: store, reason: text("send.error.draftSaveFailed"))
          return
        }
      }
      creationRetries.clear(id)
      await fail(record, store: store, reason: quotaError(reason, fallback: "send.error.sessionNotCreated"), reasonCode: reason)
    case .unknown:
      creationRetries.clear(id)
      _ = await store.put(record.with(phase: .unknown), replacing: marked).result
    }
  }

  private func dispatchSend(_ record: OutboxRecord, store: OutboxStore, userId: String, plan: Plan?) async {
    let id = record.sessionId
    do {
      try await services.ensureSession(id)
    } catch {
      if Self.isRetryableEnsureError(error) {
        do {
          if try await retryTransient(record, store: store, tracker: sendSyncRetries, isReady: { self.isSendReady }) {
            return
          }
        } catch {
          sendSyncRetries.clear(id)
          await fail(record, store: store, reason: text("send.error.draftSaveFailed"))
          return
        }
      }
      sendSyncRetries.clear(id)
      await fail(record, store: store, reason: text("native.runtime.sessionNotSyncedRetry"))
      return
    }

    // Every successful ensure owns one reserve, including each transient
    // retry and each consecutive Steer in the same session.
    defer { if services.canAccess(store) { services.releaseReserve(id) } }
    var record = record
    var marked = record.with(phase: .sending)
    guard store.snapshot.record(record.key) == marked else { return }
    guard self.store === store, services.canAccess(store), store.admitted, inputs.userId == userId, targetMatches(record) else {
      _ = await store.put(record, replacing: marked).result
      return
    }
    var result: RuntimeContract.SendTurnResult
    do {
      result = try await services.sendSessionTurn(Self.turn(record, userId: userId, plan: plan)) { blocks in
        guard self.store === store, self.services.canAccess(store), store.admitted,
              self.inputs.userId == userId, self.targetMatches(record),
              store.snapshot.record(record.key) == marked else { throw OutboxError.scopeExpired }
        do {
          record = try record.recordingUploads(blocks)
          let next = record.with(phase: .sending)
          let write = store.put(next, replacing: marked)
          marked = next
          try await write.value
        } catch {
          // No request was issued. Keep the original files retryable and
          // prevent the outer transport error path from treating this as sent.
          if let current = store.snapshot.record(record.key), current == marked {
            _ = await store.put(record.failingLocalSave(), replacing: current).result
          }
          throw error
        }
        guard self.store === store, self.services.canAccess(store), store.admitted,
              self.inputs.userId == userId, self.targetMatches(record),
              store.snapshot.record(record.key) == marked else { throw OutboxError.scopeExpired }
      }
      if case .prepared(let prepared) = result {
        guard record.ownedRequest == nil, prepared.id == record.sendId, !prepared.ownedRequest.isEmpty,
              store.snapshot.record(record.key) == marked, self.store === store, services.canAccess(store),
              store.admitted, inputs.userId == userId, targetMatches(record) else { throw OutboxError.scopeExpired }
        var frozen = record
        // A provider switch or unsupported guide was prepared as ordinary
        // input. Persist the target actually sent so recovery checks it too.
        frozen.send["guide"] = .bool(record.submissionTarget != nil)
        frozen.send["steerTarget"] = record.submissionTarget.map(OutboxValue.string)
        frozen.send["ownedRequest"] = .string(prepared.ownedRequest)
        frozen.send["ownedRevision"] = .string(prepared.ownedRevision)
        let persisted = frozen.with(phase: .sending)
        do { try await store.put(persisted, replacing: marked).value }
        catch {
          // No external write is permitted after failed local persistence.
          if self.store === store, services.canAccess(store), store.admitted,
             let current = store.snapshot.record(record.key), current == marked || current == persisted {
            _ = await store.put(record.failingLocalSave(), replacing: current).result
          }
          return
        }
        record = frozen
        marked = persisted
        guard store.snapshot.record(record.key) == marked, self.store === store, services.canAccess(store),
              store.admitted, inputs.userId == userId, targetMatches(record) else { throw OutboxError.scopeExpired }
        result = try await services.sendSessionTurn(Self.turn(record, userId: userId, plan: plan)) { _ in
          throw OutboxError.invalidRecord
        }
      }
    } catch {
      sendSyncRetries.clear(id)
      _ = await store.put(record.with(phase: .unknown), replacing: marked).result
      return
    }

    guard store.snapshot.record(record.key) == marked else { return }
    // A late result for another input proves neither acceptance nor
    // non-delivery of this one. Keep its original ID for inspection.
    if let id = result.receiptInputID, id != record.sendId {
      result = .unknown(.init(id: record.sendId))
    }
    var next: OutboxRecord
    switch result {
    case .prepared:
      next = record.with(phase: .unknown)
    case .notSent where record.ownedRequest != nil:
      next = record.with(phase: .unknown)
    case .notSent(let refusal):
      let reason = refusal.reason
      if Self.retryableSendReasons.contains(reason) {
        do {
          if try await retryTransient(record, store: store, tracker: sendSyncRetries, isReady: { self.isSendReady }) {
            return
          }
        } catch {
          sendSyncRetries.clear(id)
          await fail(record, store: store, reason: text("send.error.draftSaveFailed"))
          return
        }
      }
      sendSyncRetries.clear(id)
      await fail(record, store: store, reason: quotaError(reason, fallback: "send.error.notSent"))
      return
    case .accepted(let receipt):
      let acceptedReceipt: OutboxRecord.AcceptedReceipt = receipt.rpcAccepted == false
        ? .unconfirmed
        : .rpcConfirmed(at: services.now())
      next = record.accepting(acceptedReceipt)
      next.send["guide"] = .bool(false)
      next.send["route"] = .string("direct")
    case .uploaded(let receipt):
      // A requested Steer can fall back to ordinary delivery during preparation.
      if receipt.awaitingGuide == true {
        next = record.recordingSteer(.confirming, at: services.now())
      } else {
        next = record.with(phase: .uploaded)
        next.send["guide"] = .bool(false)
        next.send["route"] = .string("direct")
      }
    case .queued(let receipt):
      let acknowledgement = RuntimeContract.RetryPendingInputResult(revisionId: receipt.revisionId, state: .queued)
      if case .update(let queued) = record.applyingReconcileReceipt(acknowledgement) {
        next = queued
      } else {
        next = record.with(phase: .unknown)
      }
    case .unknown:
      next = record.with(phase: .unknown)
    }
    sendSyncRetries.clear(id)
    inspected.remove(record.sendId)
    if case .failure = await store.put(next, replacing: marked).result {
      _ = await store.put(record.with(phase: .unknown), replacing: next).result
    }
  }

  /// Returns an explicitly unwritten record back to `waiting` with its original `sendId` and
  /// either pauses quietly while offline/handed off, or arms the next bounded retry timer.
  private func retryTransient(
    _ record: OutboxRecord,
    store: OutboxStore,
    tracker: SessionRetryTracker,
    isReady: () -> Bool
  ) async throws -> Bool {
    let id = record.sessionId
    let marked = record.with(phase: record.creation == nil ? .sending : .creating)
    guard store.snapshot.record(record.key) == marked else {
      tracker.clear(id)
      return true
    }
    let waiting = record.resettingToWaiting()
    if foreground == nil && inputs.foregroundSessionId == id {
      tracker.clear(id)
      try await store.put(waiting, replacing: marked).value
      return true
    }
    if !isReady() {
      tracker.clear(id)
      try await store.put(waiting, replacing: marked).value
      if isReady() {
        trigger = nil
        schedule()
      }
      return true
    }
    // Local catalog data can remain available through a partition. After
    // the bounded checks only an explicitly unwritten background turn can
    // wait for live presence. A new send needs no presence prerequisite.
    let waitForPresence = foreground == nil && record.creation == nil && record.ownedRequest == nil && !inputs.presenceLive
    guard let slot = tracker.reserveRetry(for: record, keepExhausted: waitForPresence) else {
      guard waitForPresence else { return false }
      try await store.put(waiting, replacing: marked).value
      return true
    }
    try await store.put(waiting, replacing: marked).value
    tracker.armTimer(for: record, delayMs: slot.delayMs, epoch: slot.epoch, sleep: services.sleep) { [weak self] in
      self?.trigger = nil
      self?.schedule()
    }
    return true
  }

  private func fail(_ record: OutboxRecord, store: OutboxStore, reason: String, reasonCode: String? = nil) async {
    var failed = record.with(phase: .failed, reason: reason)
    if let reasonCode, !reasonCode.isEmpty {
      failed.send["reasonCode"] = .string(reasonCode)
    } else {
      failed.send["reasonCode"] = nil
    }
    _ = await store.put(failed).result
    services.alert(text("send.alert.title"), reason == "mention_expansion_failed" ? text("send.error.mentions") : reason)
  }

  func quotaError(_ reason: String?, fallback: String) -> String {
    let keys = [
      "session_not_ready": "native.runtime.sessionNotSyncedRetry",
      "metadata_not_ready": "native.runtime.sessionNotSyncedRetry",
      "machine_not_ready": "native.runtime.sessionNotSyncedRetry",
      "connection_switched": "native.runtime.sessionNotSyncedRetry",
      "machine_unavailable": "send.error.machineUnavailable",
      "agent_unavailable": "send.error.agentUnavailable",
      "project_unavailable": "send.error.projectUnavailable",
      "project_group_unavailable": "send.error.projectGroupUnavailable",
      "branch_required": "create.toast.branchRequired",
      "invalid_params": "send.error.notSent",
      "roost_input_unsupported": "send.error.notSent",
      "workspace_read_only": "send.error.notSent",
      "storage_quota_exceeded": "send.error.notSent",
      "shortcut_unavailable": "send.error.shortcut",
      "mcp_catalog_unavailable": "send.error.mcpCatalog",
      "mcp_connection_missing": "send.error.mcpConnection",
      "workspace_payment_required": "send.error.workspacePaymentRequired",
      "free_session_limit_reached": "send.error.freeSessionLimit",
    ]
    if let reason, let key = keys[reason] { return text(key) }
    if let reason, !reason.isEmpty { return reason }
    return text(fallback)
  }

  static func turn(_ record: OutboxRecord, userId: String, plan: (queue: Bool, guide: Bool)? = nil) -> String {
    let session = record.session, send = record.send
    let busy = send["queue"] == .bool(true) || Self.busy.contains(session["status"]?.string ?? "")
    let boundGuide = record.submissionTarget != nil
    let plan = plan ?? (!boundGuide && busy, boundGuide)
    var payload: [String: OutboxValue] = [
      "userId": .string(userId),
      "guide": .bool(plan.guide && boundGuide),
      "queue": .bool(plan.queue),
    ]
    payload["sessionId"] = session["id"]
    payload["steerTarget"] = record.submissionTarget.map(OutboxValue.string)
    payload["ownedRequest"] = send["ownedRequest"]
    payload["ownedRevision"] = send["ownedRevision"]
    for key in ["machineId", "cliType", "agentType", "resume"] { payload[key] = session[key] }
    for key in ["id", "text", "attachments", "agentRoleId", "quotes", "mcpServerIds"] { payload[key] = send[key] }
    // The prepared request already includes the ordered uploaded references.
    if record.ownedRequest != nil { payload["attachments"] = nil }
    if let target = send["switchAgentConfigId"] {
      payload["switchAgentConfigId"] = target
      payload["cliType"] = send["cliType"]
      payload["agentType"] = send["agentType"]
      payload["resume"] = nil
    }
    let choice = send["choice"]?.object ?? [:]
    for (from, to) in [("modelId", "modelId"), ("modeId", "modeId"), ("effort", "reasoningEffort"),
                       ("reasoningEffortConfigId", "reasoningEffortConfigId"), ("configOptionValues", "configOptionValues")] {
      payload[to] = choice[from]
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = .withoutEscapingSlashes
    return (try? encoder.encode(OutboxValue.object(payload))).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
  }
}

private extension RuntimeContract.SendTurnResult {
  var receiptInputID: String? {
    switch self {
    case .accepted(let receipt): receipt.id
    case .queued(let receipt): receipt.id
    case .uploaded(let receipt): receipt.id
    case .prepared(let receipt): receipt.id
    case .unknown(let receipt): receipt.id
    case .notSent(let receipt): receipt.id
    }
  }
}
