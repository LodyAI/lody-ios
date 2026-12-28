import Foundation
import LodyCore

struct OutboxDraft: Sendable, Equatable {
  let submission = UUID()
  let key: String
  let text: String
}

struct OutboxPersistence: Sendable {
  var trace: @Sendable (_ record: OutboxRecord, _ stage: String) -> Void = { _, _ in }
  var generation: @Sendable () -> Int
  var read: @Sendable (String) async -> String?
  var write: @Sendable (_ key: String, _ value: String, _ generation: Int, _ submitted: OutboxDraft?) async throws -> Void
}

enum OutboxError: Error, Equatable {
  case scopeExpired
  case invalidRecord
}

@MainActor
final class OutboxStore {
  struct Snapshot: Equatable {
    var records: [OutboxRecord] = []
    var ready = false

    func record(_ key: OutboxRecord.Key) -> OutboxRecord? { records.first { $0.key == key } }
    func turns(_ sessionId: String) -> [OutboxRecord] { records.filter { $0.sessionId == sessionId } }

    func pendingSessions(excluding serverIds: some Collection<String>) -> [OutboxValue] {
      var shown = Set<String>()
      return records.compactMap { record in
        guard !record.awaitingTranscript, !serverIds.contains(record.sessionId),
              shown.insert(record.sessionId).inserted else { return nil }
        return .object(record.session)
      }
    }

    /// Only one turn owns input/dispatch. Earlier released turns still own their local rows.
    func primary(_ sessionId: String) -> OutboxRecord? {
      let turns = turns(sessionId)
      return turns.first(where: { $0.creation != nil || $0.holdsComposer }) ?? turns.last
    }
  }

  let key: String
  let generation: Int
  private(set) var snapshot = Snapshot()
  private(set) var revision = 0
  /// Exposed during the synchronous publication only, so a view still decoding
  /// history can distinguish cache takeover from an explicit user discard.
  private(set) var cacheHandoff: (key: OutboxRecord.Key, queued: Bool)?
  var onChange: (() -> Void)?
  private let persistence: OutboxPersistence
  private let admit: () throws -> Void
  private var durable: [OutboxRecord] = []
  // A later successful write must also preserve earlier failed bubbles,
  // even when the user chooses to send a different turn instead of retrying.
  private var uncommitted: [OutboxRecord]?
  private var touched = Set<OutboxRecord.Key>()
  private var unsavedDrafts: [OutboxRecord.Key: OutboxDraft] = [:]
  private var moving = Set<OutboxRecord.Key>()
  private var cachedUsers = Set<OutboxRecord.Key>()
  private var cachedQueue = Set<OutboxRecord.Key>()
  private var writes: Task<Void, Never>
  private var restoreFinished = false
  private var readyWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]

  init(key: String, generation: Int, persistence: OutboxPersistence, awaitingConfirmation: String, admit: @escaping () throws -> Void = {}) {
    self.key = key
    self.generation = generation
    self.persistence = persistence
    self.admit = admit
    writes = Task {}
    writes = Task { @MainActor [weak self] in
      let saved = await persistence.read(key)
      guard let self else { return }
      guard generation == persistence.generation() else {
        self.finishRestore(ready: false)
        return
      }
      self.durable = OutboxRecord.restore(saved, awaitingConfirmation: awaitingConfirmation)
      let restored = self.durable.filter { !self.touched.contains($0.key) }
      self.touched.removeAll()
      self.publish(restored + self.snapshot.records, ready: true)
      self.finishRestore(ready: true)
    }
  }

  /// Waits until initial SQLite restoration settles (or returns `nil` if cancelled or scope
  /// expired during restore), then looks up any existing record matching `sessionId` or `sendId`.
  func existingRecord(sessionId: String, sendId: String) async -> OutboxRecord? {
    if !snapshot.ready && !restoreFinished {
      let token = UUID()
      let becameReady = await withTaskCancellationHandler {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
          if snapshot.ready {
            continuation.resume(returning: true)
          } else if restoreFinished || Task.isCancelled {
            continuation.resume(returning: false)
          } else {
            readyWaiters[token] = continuation
          }
        }
      } onCancel: {
        Task { @MainActor [weak self] in
          self?.cancelReadyWaiter(token)
        }
      }
      guard becameReady else { return nil }
    }
    guard !Task.isCancelled, snapshot.ready else { return nil }
    return snapshot.records.first { $0.sessionId == sessionId || $0.sendId == sendId }
  }

  private func finishRestore(ready: Bool) {
    restoreFinished = true
    let waiters = readyWaiters.values
    readyWaiters.removeAll()
    for waiter in waiters { waiter.resume(returning: ready) }
  }

  private func cancelReadyWaiter(_ token: UUID) {
    readyWaiters.removeValue(forKey: token)?.resume(returning: false)
  }

  /// Wait through the last mutation enqueued so far, including cache handoffs.
  func flush() async { await writes.value }

  var json: String {
    let records = OutboxRecord.encode(snapshot.records)
    return #"{"ready":\#(snapshot.ready),"records":\#(records)}"#
  }

  @discardableResult
  func put(_ record: OutboxRecord, replacing old: OutboxRecord? = nil, submitted: OutboxDraft? = nil) -> Task<Void, Error> {
    do { try admit() } catch { return Task { throw error } }
    let key = old?.key ?? record.key
    if let old, snapshot.record(key) != old { return Task { throw OutboxError.scopeExpired } }
    guard key == record.key || snapshot.record(record.key) == nil else { return Task { throw OutboxError.invalidRecord } }
    return change(key, record, submitted: submitted)
  }

  @discardableResult
  func remove(_ record: OutboxRecord) -> Task<Void, Error> {
    guard snapshot.record(record.key) == record else { return Task { throw OutboxError.scopeExpired } }
    return change(record.key, nil)
  }

  /// Only a live move owns this guard. Its durable source remains inspectable
  /// even if the application is terminated before the request returns.
  func beginQueueMove(_ key: OutboxRecord.Key) throws -> @MainActor () -> Void {
    guard moving.insert(key).inserted else { throw OutboxError.invalidRecord }
    return { [weak self] in
      guard let self, self.moving.remove(key) != nil else { return }
      if self.snapshot.record(key)?.needsQueueRecovery == true {
        self.revision += 1
        self.onChange?()
      }
    }
  }

  func isMoving(_ key: OutboxRecord.Key) -> Bool { moving.contains(key) }

  /// The receipt can precede the send result, arrive offscreen, or follow a
  /// new submission. Only its own still-live input and target can consume it.
  func receiveSteer(_ receipt: RuntimeContract.SteerReceiptEvent, sessionId: String,
                    at now: Double = Date().timeIntervalSince1970 * 1000) {
    let key = OutboxRecord.Key(sessionId: sessionId, sendId: receipt.inputId)
    guard admitted, let record = snapshot.record(key), record.isGuide,
          record.steerTarget == receipt.targetId,
          record.typedPhase == .sending || record.tracksSteer ||
            (record.awaitingTranscript && record.send["queueSourceId"] != nil && record.steerDelivery == nil) else { return }
    // The runtime emits a provider receipt only after both writes commit.
    let next = record.verifiedTransfer().recordingSteer(receipt.delivery, at: now)
    if next != record { put(next, replacing: record) }
  }

  func discardDeletedSessions(_ ids: Set<String>) {
    for turn in snapshot.records where turn.awaitingTranscript && ids.contains(turn.sessionId) {
      remove(turn)
    }
  }

  /// Invalidate the old proof before a new page can replace it on disk.
  /// A receipt racing the write must wait for that write's actual payload.
  func cacheWillChange(sessionId: String) {
    cachedUsers = cachedUsers.filter { $0.sessionId != sessionId }
    cachedQueue = cachedQueue.filter { $0.sessionId != sessionId }
  }

  /// Called only after SQLite has committed the snapshot. A watermark, a linked
  /// reply, or the absence of an ID from a history window is not a replacement.
  func cacheCommitted(sessionId: String, users: Set<String>, queued: Set<String>) {
    guard current else { return }
    for record in snapshot.turns(sessionId) {
      if users.contains(record.sendId) { cachedUsers.insert(record.key) } else { cachedUsers.remove(record.key) }
      if queued.contains(record.sendId) { cachedQueue.insert(record.key) } else { cachedQueue.remove(record.key) }
      if covered(record) { _ = change(record.key, nil, handingOff: true) }
    }
  }

  private func covered(_ record: OutboxRecord) -> Bool {
    guard !record.needsHandoffRecovery else { return false }
    if record.typedPhase == .queued {
      return cachedQueue.contains(record.key) || cachedUsers.contains(record.key)
    }
    // Coverage for guides requires both the body and a settled user status.
    return (record.awaitingTranscript || record.tracksSteer) && cachedUsers.contains(record.key)
  }

  func canDispatch(_ record: OutboxRecord) -> Bool {
    admitted && snapshot.ready && durable.contains(record) && snapshot.record(record.key) == record
  }

  var admitted: Bool { current && (try? admit()) != nil }

  private var current: Bool { generation == persistence.generation() }

  private func change(_ target: OutboxRecord.Key, _ next: OutboxRecord?, handingOff: Bool = false, submitted: OutboxDraft? = nil) -> Task<Void, Error> {
    guard current else { return Task { throw OutboxError.scopeExpired } }
    if !snapshot.ready {
      touched.insert(target)
      if let next { touched.insert(next.key) }
    }
    let old = snapshot.record(target)
    let record = next.flatMap { covered($0) ? nil : $0 }
    let cacheTookOver = handingOff || (next != nil && record == nil)
    let handedToQueue = cachedQueue.contains(target) && !cachedUsers.contains(target)
    if record?.key != target {
      unsavedDrafts[target] = nil
      cachedUsers.remove(target)
      cachedQueue.remove(target)
    }
    if let event = record ?? old {
      let stage: String
      if event.awaitingTranscript { stage = "awaiting_history" }
      else if let delivery = event.steerDelivery { stage = "steer_" + delivery.rawValue }
      else { stage = event.phase }
      persistence.trace(event, cacheTookOver ? "handoff" : record == nil ? "removed" : stage)
    }
    if let record, let submitted { unsavedDrafts[record.key] = submitted }
    let draft = record.flatMap { $0.typedPhase == .waiting ? unsavedDrafts[$0.key] : nil }
    let previous = writes, key = key, generation = generation, persistence = persistence
    let write = Task { @MainActor [weak self] in
      await previous.value
      guard let self, self.current else { throw OutboxError.scopeExpired }
      let next = Self.replace(self.uncommitted ?? self.durable, target, record)
      do {
        if record != nil { try self.admit() }
        try await persistence.write(key, OutboxRecord.serialize(next), generation, draft)
      } catch {
        if let event = record ?? old { persistence.trace(event, "write_failed") }
        if let record, record.typedPhase == .waiting {
          let failed = record.with(phase: .failed, reason: String(localized: "send.error.draftSaveShort", bundle: .lody))
          self.uncommitted = Self.replace(next, record.key, failed)
          if self.current, self.snapshot.record(record.key) == record {
            self.publish(Self.replace(self.snapshot.records, record.key, failed), ready: self.snapshot.ready)
          }
        } else {
          self.uncommitted = next
        }
        throw error
      }
      guard self.current else { throw OutboxError.scopeExpired }
      self.durable = next
      self.uncommitted = nil
      if let record, let draft, self.unsavedDrafts[record.key] == draft { self.unsavedDrafts[record.key] = nil }
      if let record, record.typedPhase == .waiting, self.snapshot.record(record.key) == record {
        persistence.trace(record, "saved")
        self.publish(self.snapshot.records, ready: self.snapshot.ready)
      }
    }
    // Enqueue before notifying observers. Synchronous follow-up writes must not overtake this one.
    writes = Task { _ = await write.result }
    let previousHandoff = cacheHandoff
    cacheHandoff = cacheTookOver ? (target, handedToQueue) : nil
    publish(Self.replace(snapshot.records, target, record), ready: snapshot.ready)
    cacheHandoff = previousHandoff
    return write
  }

  private static func replace(_ records: [OutboxRecord], _ key: OutboxRecord.Key, _ record: OutboxRecord?) -> [OutboxRecord] {
    var next = records
    if let record, record.key != key { next.removeAll { $0.key == record.key } }
    if let index = next.firstIndex(where: { $0.key == key }) {
      if let record { next[index] = record } else { next.remove(at: index) }
    } else if let record {
      next.append(record)
    }
    return next
  }

  private func publish(_ records: [OutboxRecord], ready: Bool) {
    snapshot = Snapshot(records: records, ready: ready)
    revision += 1
    onChange?()
  }
}

@MainActor
final class OutboxStores {
  private let persistence: OutboxPersistence
  private let awaitingConfirmation: () -> String
  private let admit: (String) throws -> Void
  private var stores: [String: OutboxStore] = [:]
  private var generation: Int
  var onChange: ((OutboxStore) -> Void)?
  var onReset: (() -> Void)?

  init(persistence: OutboxPersistence, admit: @escaping (String) throws -> Void = { _ in }, awaitingConfirmation: @escaping () -> String) {
    self.persistence = persistence
    self.awaitingConfirmation = awaitingConfirmation
    self.admit = admit
    generation = persistence.generation()
  }

  nonisolated static func key(user: String, workspace: String) -> String {
    user.isEmpty || workspace.isEmpty ? "" : "pending-sends:\(user):\(workspace)"
  }

  func existing(user: String, workspace: String) -> OutboxStore? {
    guard generation == persistence.generation() else { return nil }
    return stores[Self.key(user: user, workspace: workspace)]
  }

  func store(user: String, workspace: String) -> OutboxStore? {
    let current = persistence.generation()
    if generation != current {
      stores.removeAll()
      generation = current
      onReset?()
    }
    let key = Self.key(user: user, workspace: workspace)
    guard !key.isEmpty else { return nil }
    if let store = stores[key] { return store }
    let admit = self.admit
    let store = OutboxStore(key: key, generation: current, persistence: persistence, awaitingConfirmation: awaitingConfirmation(), admit: { try admit(workspace) })
    store.onChange = { [weak self, unowned store] in self?.onChange?(store) }
    stores[key] = store
    return store
  }
}
