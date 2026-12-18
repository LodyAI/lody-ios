import Foundation
import LodyCore

struct OutboxServices {
  var createSession: @MainActor (String) async throws -> RuntimeContract.CreateSessionResult
  var ensureSession: @MainActor (String) async throws -> Void
  var sendSessionTurn: @MainActor (String) async throws -> RuntimeContract.SendTurnResult
  var reconcilePendingInput: (@MainActor (_ sessionId: String, _ inputId: String) async throws -> RuntimeContract.RetryPendingInputResultState)? = nil
  var sleep: @MainActor (_ milliseconds: Int) async throws -> Void = { milliseconds in
    try await Task.sleep(for: .milliseconds(milliseconds))
  }
  var now: @MainActor () -> Double = { Date().timeIntervalSince1970 * 1000 }
  var releaseReserve: @MainActor (String) -> Void
  var alert: @MainActor (_ title: String, _ message: String) -> Void
}

final class OutboxInflight: @unchecked Sendable {
  private let lock = NSLock()
  private var ids = Set<String>()
  private var reconcilingIds = Set<String>()

  func contains(_ id: String) -> Bool { lock.withLock { ids.contains(id) } }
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
}

/// Manages bounded per-session retry budgets, sleep timers, `sendId` scoping, and readiness-edge
/// resets for a single retry domain (reconcile, session creation, or transient send sync).
///
/// Invariants:
/// - `reserveRetry` marks a session waiting *before* any async store write so synchronous store
///   change notifications cannot re-dispatch early; `armTimer` is fenced by `epoch` so teardown or
///   reconnect during the write cannot resurrect a stale timer.
/// - Changing `record.sendId` automatically discards prior state for that session.
@MainActor
private final class SessionRetryTracker {
  private struct Entry {
    let sendId: String
    var retriesUsed = 0
    var waiting = false
    var exhausted = false
    var task: Task<Void, Never>?
  }

  let backoffMs: [Int]
  private var entries: [String: Entry] = [:]
  private var wasReady = false
  private var epoch = 0

  init(backoffMs: [Int]) {
    self.backoffMs = backoffMs
  }

  isolated deinit {
    resetAll()
  }

  func updateReadiness(_ ready: Bool, active: Bool) {
    guard active else {
      resetAll()
      wasReady = false
      return
    }
    if ready && !wasReady { resetAll() }
    wasReady = ready
  }

  func prune(keeping activeSessions: Set<String>) {
    for sessionId in Array(entries.keys) where !activeSessions.contains(sessionId) {
      clear(sessionId)
    }
  }

  func clear(_ sessionId: String) {
    entries.removeValue(forKey: sessionId)?.task?.cancel()
  }

  func resetAll() {
    epoch &+= 1
    for entry in entries.values { entry.task?.cancel() }
    entries.removeAll()
  }

  func canAttempt(_ record: OutboxRecord) -> Bool {
    let id = record.sessionId
    guard let entry = entries[id] else { return true }
    if entry.sendId != record.sendId {
      clear(id)
      return true
    }
    return !entry.waiting && !entry.exhausted
  }

  func isExhausted(_ record: OutboxRecord) -> Bool {
    guard let entry = entries[record.sessionId], entry.sendId == record.sendId else { return false }
    return entry.exhausted
  }

  func beginInflight(_ record: OutboxRecord) -> Int {
    let id = record.sessionId
    var entry = entries[id]?.sendId == record.sendId ? entries[id]! : Entry(sendId: record.sendId)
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
    let id = record.sessionId
    let sendId = record.sendId
    var entry: Entry
    if let existing = entries[id], existing.sendId == sendId {
      entry = existing
    } else if requireExisting {
      return nil
    } else {
      clear(id)
      entry = Entry(sendId: sendId)
    }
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
    let id = record.sessionId
    let sendId = record.sendId
    guard self.epoch == epoch, entries[id]?.sendId == sendId else { return }
    entries[id]?.task?.cancel()
    entries[id]?.task = Task { @MainActor [weak self] in
      do { try await sleep(delayMs) } catch { return }
      guard let self, !Task.isCancelled, self.epoch == epoch, self.entries[id]?.sendId == sendId else { return }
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
    var latestUserMessages: [String: String] = [:]
    var settledUserMessages: [String: Set<String>] = [:]
    var catalogRevision = 0
    var context = OutboxForeground()
  }

  private typealias Plan = (queue: Bool, guide: Bool)

  private enum Phase: String {
    case waiting, creating, sending, accepted, uploaded, queued, unknown, failed

    var isOccupying: Bool {
      switch self {
      case .creating, .sending, .unknown, .uploaded: return true
      case .waiting, .accepted, .queued, .failed: return false
      }
    }

    var isSettled: Bool {
      switch self {
      case .accepted, .queued, .failed: return true
      case .waiting, .creating, .sending, .unknown, .uploaded: return false
      }
    }
  }

  private struct Trigger: Equatable {
    let store: ObjectIdentifier?
    let revision: Int
    let userId: String
    let connected: Bool
    let foregroundSessionId: String
    let catalogRevision: Int
    let context: OutboxForeground
    /// Only compared when `catalogRevision == 0` (e.g. unit tests); live catalogs version `latestUserMessages` by `catalogRevision`.
    let latestUserMessages: [String: String]?
    let settledUserMessages: [String: Set<String>]?

    init(store: ObjectIdentifier?, revision: Int, inputs: Inputs) {
      self.store = store
      self.revision = revision
      self.userId = inputs.userId
      self.connected = inputs.connected
      self.foregroundSessionId = inputs.foregroundSessionId
      self.catalogRevision = inputs.catalogRevision
      self.context = inputs.context
      self.latestUserMessages = inputs.catalogRevision == 0 ? inputs.latestUserMessages : nil
      self.settledUserMessages = inputs.catalogRevision == 0 ? inputs.settledUserMessages : nil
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
  private var holding = Set<String>()
  private var reconciledHandedOff: [String: String] = [:]
  private var handedOffWakeTask: Task<Void, Never>?
  private var handedOffWakeKey = ""
  private var wasSendReady = false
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
    reconcileRetries.resetAll()
    creationRetries.resetAll()
    sendSyncRetries.resetAll()
  }

  func update(store: OutboxStore?, inputs: Inputs) {
    self.store = store
    self.inputs = inputs
    let active = store != nil
    if !active {
      reconciledHandedOff.removeAll()
      clearHandedOffWake()
      wasSendReady = false
    } else {
      if isSendReady && !wasSendReady {
        reconciledHandedOff.removeAll()
        clearHandedOffWake()
      }
      wasSendReady = isSendReady
    }
    reconcileRetries.updateReadiness(isSendReady, active: active)
    sendSyncRetries.updateReadiness(isSendReady, active: active)
    creationRetries.updateReadiness(inputs.connected, active: active)
    schedule()
  }

  func wake() {
    trigger = nil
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
    }
  }

  func schedule() {
    guard !scheduled else { return }
    scheduled = true
    Task { @MainActor [weak self] in
      guard let self else { return }
      self.scheduled = false
      self.run()
    }
  }

  private func run() {
    let next = Trigger(store: store.map(ObjectIdentifier.init), revision: store?.revision ?? 0, inputs: inputs)
    guard next != trigger else { return }
    trigger = next
    guard let store, store.snapshot.ready else { return }
    let records = store.snapshot.records
    let activeSessions = Set(records.map(\.sessionId))
    reconcileRetries.prune(keeping: activeSessions)
    creationRetries.prune(keeping: activeSessions)
    sendSyncRetries.prune(keeping: activeSessions)
    reconciledHandedOff = reconciledHandedOff.filter { activeSessions.contains($0.key) }
    if let foreground {
      if let record = records.first(where: { $0.sessionId == foreground }) {
        considerForeground(record, store: store)
      } else {
        clearHandedOffWake()
      }
      return
    }
    guard !inputs.userId.isEmpty else { return }
    var slots = records.filter {
      $0.sessionId != inputs.foregroundSessionId && Phase(rawValue: $0.phase)?.isOccupying == true
    }.count
    for record in records { consider(record, store: store, slots: &slots) }
  }

  private func consider(_ record: OutboxRecord, store: OutboxStore, slots: inout Int) {
    let id = record.sessionId
    guard let phase = Phase(rawValue: record.phase) else { return }
    if record.creation == nil { creationRetries.clear(id) }
    else { sendSyncRetries.clear(id) }

    let settledIds = inputs.settledUserMessages[id] ?? []
    if record.creation == nil,
       [.accepted, .queued, .uploaded, .unknown].contains(phase),
       settledIds.contains(record.sendId) {
      reconcileRetries.clear(id)
      sendSyncRetries.clear(id)
      reconciledHandedOff.removeValue(forKey: id)
      let removal = store.remove(id)
      let services = services
      Task { @MainActor in
        _ = await removal.result
        services.releaseReserve(id)
      }
      return
    }

    if phase.isSettled {
      reconcileRetries.clear(id)
      creationRetries.clear(id)
      sendSyncRetries.clear(id)
      let key = "\(id):\(record.sendId):\(record.phase)"
      guard released[id] != key else { return }
      released[id] = key
      services.releaseReserve(id)
      return
    }
    released[id] = nil

    let latest = inputs.latestUserMessages[id]
    if (phase == .unknown || phase == .uploaded), latest == record.sendId {
      reconcileRetries.clear(id)
      sendSyncRetries.clear(id)
      let removal = store.remove(id)
      let services = services
      Task { @MainActor in
        _ = await removal.result
        services.releaseReserve(id)
      }
      return
    }
    if record.creation != nil, latest != nil, phase == .unknown {
      creationRetries.clear(id)
      store.put(record.with(phase: "waiting", dropCreation: true))
      return
    }
    if id == inputs.foregroundSessionId {
      creationRetries.clear(id)
      sendSyncRetries.clear(id)
      return
    }

    switch phase {
    case .creating, .sending:
      // In-flight transitions must preserve retry budgets until dispatch completes.
      return
    case .unknown, .uploaded:
      sendSyncRetries.clear(id)
      guard record.creation == nil, !inflight.contains(id),
            inputs.connected, services.reconcilePendingInput != nil,
            phase == .unknown || record.send["guide"]?.truthy != true,
            reconcileRetries.canAttempt(record) else { return }
      startReconcile(record, store: store)
    case .waiting:
      let tracker = record.creation == nil ? sendSyncRetries : creationRetries
      guard !inflight.contains(id), inputs.connected,
            slots < Self.maxSessionReserves, tracker.canAttempt(record) else { return }
      slots += 1
      start(record, store: store, plan: nil)
    case .accepted, .queued, .failed:
      return
    }
  }

  private func considerForeground(_ record: OutboxRecord, store: OutboxStore) {
    let id = record.sessionId, context = inputs.context
    guard let phase = Phase(rawValue: record.phase) else { return }
    if record.creation == nil { creationRetries.clear(id) }
    else { sendSyncRetries.clear(id) }
    guard !inflight.contains(id) else { return }

    if record.creation == nil,
       context.transcript.replied.contains(record.sendId)
       || context.transcript.settled.contains(record.sendId)
       || context.transcript.answered.contains(record.sendId)
       || context.settledUserIds.contains(record.sendId)
       || (phase == .queued && context.transcript.queued.contains(record.sendId)) {
      reconcileRetries.clear(id)
      sendSyncRetries.clear(id)
      reconciledHandedOff.removeValue(forKey: id)
      clearHandedOffWake()
      store.remove(id)
      return
    }
    if record.creation != nil, context.serverCreated, phase == .unknown {
      creationRetries.clear(id)
      clearHandedOffWake()
      store.put(record.with(phase: "waiting", dropCreation: true))
      return
    }

    let waitingLanded = phase == .waiting && record.creation == nil && context.transcript.entryIds.contains(record.sendId)
    let uncertain = record.creation == nil
      && (phase == .unknown || (phase == .uploaded && record.send["guide"]?.truthy != true) || waitingLanded)
    if uncertain {
      clearHandedOffWake()
      sendSyncRetries.clear(id)
      if !context.overflow, !inputs.userId.isEmpty, context.live,
         services.reconcilePendingInput != nil, reconcileRetries.canAttempt(record) {
        startReconcile(record, store: store)
      }
      return
    }

    if record.creation == nil, phase == .accepted || phase == .queued {
      sendSyncRetries.clear(id)
      let nowMs = services.now()
      let anchor = SessionSender.optimisticWorkingAnchor(record)
      let optimisticAccepted = phase == .accepted && record.send["rpcAccepted"] != .bool(false)
      let optimisticExpired: Bool
      if optimisticAccepted && !context.promptBusy {
        if let anchor {
          optimisticExpired = nowMs - anchor >= ChatPendingSend.optimisticWorkingWindowMs
        } else {
          optimisticExpired = true
        }
      } else {
        optimisticExpired = false
      }
      let absentFromWindow = context.live && !context.overflow
        && !context.transcript.entryIds.contains(record.sendId)
        && !context.transcript.queued.contains(record.sendId)
      let canReconcileAbsent = absentFromWindow && reconciledHandedOff[id] != record.sendId
      let absentPastGrace: Bool
      if canReconcileAbsent {
        if let anchor {
          absentPastGrace = nowMs - anchor >= Self.handedOffAbsenceGraceMs
        } else {
          absentPastGrace = true
        }
      } else {
        absentPastGrace = false
      }
      if optimisticExpired || absentPastGrace {
        clearHandedOffWake()
        let canStartReconcile = !context.overflow && !inputs.userId.isEmpty && context.live && services.reconcilePendingInput != nil
        if canStartReconcile, reconcileRetries.canAttempt(record) {
          startReconcile(record, store: store)
        } else if optimisticExpired && (!canStartReconcile || reconcileRetries.isExhausted(record)) {
          var downgraded = record
          downgraded.send["rpcAccepted"] = .bool(false)
          downgraded.send["acceptedAt"] = nil
          store.put(downgraded)
        }
        return
      }
      var nextDeadline: Double?
      if optimisticAccepted && !context.promptBusy, let anchor {
        nextDeadline = anchor + ChatPendingSend.optimisticWorkingWindowMs
      }
      if canReconcileAbsent, let anchor {
        let absenceDeadline = anchor + Self.handedOffAbsenceGraceMs
        if let existing = nextDeadline {
          nextDeadline = min(existing, absenceDeadline)
        } else {
          nextDeadline = absenceDeadline
        }
      }
      if let nextDeadline {
        scheduleHandedOffWake(for: record, deadlineMs: nextDeadline, nowMs: nowMs)
      } else {
        clearHandedOffWake()
      }
      reconcileRetries.clear(id)
      return
    }

    clearHandedOffWake()
    reconcileRetries.clear(id)
    switch phase {
    case .creating, .sending:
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

  private func startReconcile(_ record: OutboxRecord, store: OutboxStore) {
    guard let reconcilePendingInput = services.reconcilePendingInput else { return }
    let id = record.sessionId, sendId = record.sendId
    let startEpoch = reconcileRetries.beginInflight(record)
    inflight.set(id, true)
    inflight.setReconciling(id, true)
    holding.insert(id)
    settled?()
    Task { @MainActor [weak self] in
      guard let self else { return }
      let resolved = await self.reconcile(record, store: store, reconcilePendingInput: reconcilePendingInput)
      self.inflight.setReconciling(id, false)
      self.release(id)
      if resolved {
        self.reconcileRetries.clear(id)
      } else if let slot = self.reconcileRetries.reserveRetry(
        for: record, requireExisting: true, keepExhausted: true, expectedEpoch: startEpoch
      ) {
        self.reconcileRetries.armTimer(for: record, delayMs: slot.delayMs, epoch: slot.epoch, sleep: self.services.sleep) {
          [weak self] in
          self?.trigger = nil
          self?.schedule()
        }
      } else if self.reconcileRetries.isExhausted(record),
                let current = store.snapshot.records.first(where: { $0.sessionId == id }),
                current.sendId == sendId {
        if current.phase == "waiting" {
          store.put(current.with(phase: "unknown"))
        } else if current.phase == "accepted", current.send["rpcAccepted"] != .bool(false) {
          var downgraded = current
          downgraded.send["rpcAccepted"] = .bool(false)
          downgraded.send["acceptedAt"] = nil
          store.put(downgraded)
        }
      }
      if self.foreground != nil {
        self.trigger = nil
        self.schedule()
        self.settled?()
      }
    }
  }

  private func reconcile(
    _ record: OutboxRecord,
    store: OutboxStore,
    reconcilePendingInput: @MainActor (_ sessionId: String, _ inputId: String) async throws -> RuntimeContract.RetryPendingInputResultState
  ) async -> Bool {
    let id = record.sessionId, sendId = record.sendId
    let stillMatches = { () -> OutboxRecord? in
      guard let current = store.snapshot.records.first(where: { $0.sessionId == id }),
            current.sendId == sendId, current.creation == nil,
            ["unknown", "uploaded", "waiting", "accepted", "queued"].contains(current.phase) else { return nil }
      return current
    }
    guard stillMatches() != nil else { return true }
    do {
      try await services.ensureSession(id)
      guard stillMatches() != nil else { return true }
      let result = try await reconcilePendingInput(id, sendId)
      guard let current = stillMatches() else { return true }
      switch result {
      case .settled:
        reconciledHandedOff.removeValue(forKey: id)
        let removal = store.remove(id)
        _ = await removal.result
        if foreground == nil { services.releaseReserve(id) }
        return true
      case .accepted:
        if current.phase == "accepted" || current.phase == "queued" {
          reconciledHandedOff[id] = sendId
        }
        var next = current.with(phase: "accepted")
        next.send["reason"] = nil
        next.send["rpcAccepted"] = .bool(false)
        next.send["acceptedAt"] = nil
        _ = await store.put(next).result
        return true
      case .queued:
        var next = current.with(phase: "queued")
        next.send["reason"] = nil
        next.send["queue"] = .bool(true)
        _ = await store.put(next).result
        return true
      case .notSaved:
        let next = current.with(phase: "failed", reason: "not_saved")
        _ = await store.put(next).result
        return true
      case .terminal:
        var next = current.with(phase: "failed", reason: "input_already_terminal")
        next.send["id"] = .string(UUID().uuidString.lowercased())
        _ = await store.put(next).result
        return true
      case .pending:
        return false
      }
    } catch {
      return false
    }
  }

  private func start(_ record: OutboxRecord, store: OutboxStore, plan: Plan?) {
    let id = record.sessionId
    inflight.set(id, true)
    holding.insert(id)
    let marked = record.with(phase: record.creation == nil ? "sending" : "creating")
    let marking = store.put(marked)
    let userId = inputs.userId
    Task { @MainActor in
      await self.dispatch(record, marked: marked, marking: marking, store: store, userId: userId, plan: plan)
      self.release(id)
      guard self.foreground != nil else { return }
      self.trigger = nil
      self.schedule()
      self.settled?()
    }
  }

  private func release(_ id: String) {
    // A created session is released before its write settles; the page may claim it meanwhile.
    guard holding.remove(id) != nil else { return }
    inflight.set(id, false)
    // Wake only the other dispatchers; this one wakes via its retry timer or readiness updates.
    NotificationCenter.default.post(name: .lodyOutboxInflightReleased, object: inflight,
                                    userInfo: ["dispatcher": ObjectIdentifier(self)])
  }

  private func dispatch(_ record: OutboxRecord, marked: OutboxRecord, marking: Task<Void, Error>,
                        store: OutboxStore, userId: String, plan: Plan?) async {
    let id = record.sessionId
    do {
      try await marking.value
    } catch {
      creationRetries.clear(id)
      sendSyncRetries.clear(id)
      await fail(record, store: store, reason: text("send.error.draftSaveFailed"))
      return
    }
    let latest = store.snapshot.records.first { $0.sessionId == id }
    guard latest?.sendId == record.sendId, latest?.phase == marked.phase else { return }
    if let creation = record.creation {
      await dispatchCreation(record, creation: creation, store: store)
    } else {
      await dispatchSend(record, store: store, userId: userId, plan: plan)
    }
  }

  private func dispatchCreation(_ record: OutboxRecord, creation: String, store: OutboxStore) async {
    let id = record.sessionId
    let result: RuntimeContract.CreateSessionResult
    do {
      result = try await services.createSession(creation)
    } catch {
      creationRetries.clear(id)
      _ = await store.put(record.with(phase: "unknown")).result
      return
    }
    switch result {
    case .created(let value):
      creationRetries.clear(id)
      release(id)
      var created = record.with(phase: "waiting", dropCreation: true)
      let session = value.session
      created.session = [
        "id": .string(session.id), "machineId": .string(session.machineId), "title": .string(session.title),
        "status": .string(session.status), "archived": .bool(session.archived), "pinned": .bool(session.pinned),
        "projectId": .string(session.projectId), "createdAt": .string(session.createdAt),
      ]
      created.session["parentSessionId"] = session.parentSessionId.map(OutboxValue.string)
      created.session["cliType"] = session.cliType.map(OutboxValue.string)
      created.session["agentType"] = session.agentType.map(OutboxValue.string)
      if case .failure = await store.put(created).result {
        _ = await store.put(record.with(phase: "unknown")).result
      }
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
      _ = await store.put(record.with(phase: "unknown")).result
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

    let result: RuntimeContract.SendTurnResult
    do {
      result = try await services.sendSessionTurn(Self.turn(record, userId: userId, plan: plan))
    } catch {
      sendSyncRetries.clear(id)
      _ = await store.put(record.with(phase: "unknown")).result
      return
    }

    var next: OutboxRecord
    switch result {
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
    case .accepted: next = record.with(phase: "accepted")
    case .uploaded: next = record.with(phase: "uploaded")
    case .queued:
      next = record.with(phase: "queued")
      next.send["queue"] = .bool(true)
    case .unknown: next = record.with(phase: "unknown")
    }
    sendSyncRetries.clear(id)
    reconciledHandedOff.removeValue(forKey: id)
    if case .accepted(let receipt) = result {
      if receipt.rpcAccepted == false {
        next.send["rpcAccepted"] = .bool(false)
        next.send["acceptedAt"] = nil
      } else {
        next.send["rpcAccepted"] = nil
        next.send["acceptedAt"] = .number(services.now())
      }
    } else {
      next.send["rpcAccepted"] = nil
      next.send["acceptedAt"] = nil
    }
    if let plan { next.send["guide"] = .bool(plan.guide) }
    if case .failure = await store.put(next).result {
      _ = await store.put(record.with(phase: "unknown")).result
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
    let sendId = record.sendId
    guard store.snapshot.records.first(where: { $0.sessionId == id })?.sendId == sendId else {
      tracker.clear(id)
      return true
    }
    var waiting = record.with(phase: "waiting")
    waiting.send["reason"] = nil
    waiting.send["rpcAccepted"] = nil
    waiting.send["acceptedAt"] = nil
    if foreground == nil && inputs.foregroundSessionId == id {
      tracker.clear(id)
      try await store.put(waiting).value
      return true
    }
    if !isReady() {
      tracker.clear(id)
      try await store.put(waiting).value
      if isReady() {
        trigger = nil
        schedule()
      }
      return true
    }
    guard let slot = tracker.reserveRetry(for: record) else { return false }
    try await store.put(waiting).value
    tracker.armTimer(for: record, delayMs: slot.delayMs, epoch: slot.epoch, sleep: services.sleep) { [weak self] in
      self?.trigger = nil
      self?.schedule()
    }
    return true
  }

  private func fail(_ record: OutboxRecord, store: OutboxStore, reason: String, reasonCode: String? = nil) async {
    var failed = record.with(phase: "failed", reason: reason)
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
      "free_session_turn_limit_reached": "send.error.freeTurnLimit",
    ]
    if let reason, let key = keys[reason] { return text(key) }
    if let reason, !reason.isEmpty { return reason }
    return text(fallback)
  }

  static func turn(_ record: OutboxRecord, userId: String, plan: (queue: Bool, guide: Bool)? = nil) -> String {
    let session = record.session, send = record.send
    let busy = send["queue"] == .bool(true) || Self.busy.contains(session["status"]?.string ?? "")
    let plan = plan ?? (send["guide"]?.truthy != true && busy, send["guide"] == .bool(true))
    var payload: [String: OutboxValue] = [
      "userId": .string(userId),
      "guide": .bool(plan.guide),
      "queue": .bool(plan.queue),
    ]
    payload["sessionId"] = session["id"]
    for key in ["machineId", "cliType", "agentType", "resume"] { payload[key] = session[key] }
    for key in ["id", "text", "attachments", "agentRoleId", "quotes", "mcpServerIds"] { payload[key] = send[key] }
    if let target = send["switchAgentConfigId"] {
      payload["switchAgentConfigId"] = target
      payload["cliType"] = send["cliType"]
      payload["agentType"] = send["agentType"]
      payload["resume"] = nil
      payload["guide"] = .bool(false)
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
