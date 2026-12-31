import Foundation
import LodyCore

struct OutboxDraft: Sendable, Equatable {
  let submission = UUID()
  let key: String
  let text: String
}

/// Position is local insertion order. It never decides which shared edit wins.
struct OutboxEntry: Sendable {
  let position: Int64
  let record: OutboxRecord
}

struct OutboxChange: Sendable {
  let previous: OutboxEntry?
  let next: OutboxEntry?
}

struct OutboxPersistence: Sendable {
  var trace: @Sendable (_ record: OutboxRecord, _ stage: String) -> Void = { _, _ in }
  var generation: @Sendable (_ key: String) -> Int
  var read: @Sendable (String) async throws -> [OutboxEntry]
  var write: @Sendable (_ key: String, _ change: OutboxChange, _ generation: Int, _ submitted: OutboxDraft?) async throws -> Void
}

enum OutboxError: Error, Equatable {
  case scopeExpired
  case invalidRecord
  case inputTooLarge
  case missingAttachment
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
  private(set) var cacheHandoff: (key: OutboxRecord.Key, queued: Bool, revision: String?)?
  var onChange: (() -> Void)?
  private let persistence: OutboxPersistence
  private let admit: () throws -> Void
  private var durable: [OutboxRecord.Key: OutboxEntry] = [:]
  private var lastRestoredPosition: Int64 = 0
  private var sequence: Int64 = 0
  // One best-effort save of a transiently failed bubble after space returns.
  // Never turn it back into a send, or bundle it with a different transaction.
  private var unsaved: [OutboxRecord.Key: OutboxEntry] = [:]
  private var replacements: [OutboxRecord.Key: OutboxRecord.Key] = [:]
  private var touched = Set<OutboxRecord.Key>()
  private var unsavedDrafts: [OutboxRecord.Key: OutboxDraft] = [:]
  private var moving = Set<OutboxRecord.Key>()
  private var cached: [OutboxRecord.Key: OutboxCacheCoverage.Copy] = [:]
  private var restoration: Task<Void, Never>
  private var writes: [String: Task<Void, Never>] = [:]
  private var latest: [String: Int64] = [:]
  private var restoreFinished = false
  private var readyWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]

  init(key: String, generation: Int, persistence: OutboxPersistence, awaitingConfirmation: String, admit: @escaping () throws -> Void = {}) {
    self.key = key
    self.generation = generation
    self.persistence = persistence
    self.admit = admit
    restoration = Task {}
    restoration = Task { @MainActor [weak self] in
      let saved: [OutboxEntry]
      do { saved = try await persistence.read(key) }
      catch {
        self?.finishRestore(ready: false)
        return
      }
      guard let self else { return }
      guard generation == persistence.generation(key) else {
        self.finishRestore(ready: false)
        return
      }
      let restored = saved.compactMap { entry -> OutboxRecord? in
        let record = entry.record.recovered(awaitingConfirmation: awaitingConfirmation)
        self.lastRestoredPosition = max(self.lastRestoredPosition, entry.position)
        self.durable[record.key] = OutboxEntry(position: entry.position, record: record)
        return self.touched.contains(record.key) ? nil : record
      }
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
    guard !Task.isCancelled, current, snapshot.ready else { return nil }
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
  func flush() async {
    await restoration.value
    for write in writes.values { await write.value }
  }

  func hasSavedInput(_ key: OutboxRecord.Key) -> Bool {
    current && durable[key] != nil
  }

  @discardableResult
  func put(_ record: OutboxRecord, replacing old: OutboxRecord? = nil, submitted: OutboxDraft? = nil) -> Task<Void, Error> {
    do { try admit() } catch { return Task { throw error } }
    let key = old?.key ?? record.key
    guard key.sessionId == record.sessionId else { return Task { throw OutboxError.invalidRecord } }
    if let old, snapshot.record(key) != old { return Task { throw OutboxError.scopeExpired } }
    if old == nil, record.typedPhase == .waiting, let existing = snapshot.record(key) {
      // A duplicate admission cannot replace another submission, or rewind
      // an interrupted one. A retry must name the exact prior record.
      guard existing == record else { return Task { throw OutboxError.invalidRecord } }
      let pending = writes[record.sessionId]
      return Task {
        await pending?.value
        guard self.hasSavedInput(key) else { throw OutboxError.invalidRecord }
      }
    }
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
  func beginQueueMove(_ record: OutboxRecord, replacing previous: OutboxRecord? = nil) async throws -> @MainActor () -> Void {
    let key = record.key
    guard moving.insert(key).inserted else { throw OutboxError.invalidRecord }
    let finish: @MainActor () -> Void = { [weak self] in
      guard let self, self.moving.remove(key) != nil else { return }
      if let record = self.snapshot.record(key), record.needsQueueRecovery || record.isQueueEdit {
        self.revision += 1
        self.onChange?()
      }
    }
    do {
      try await put(record, replacing: previous).value
      guard admitted, snapshot.record(key) == record else { throw OutboxError.scopeExpired }
      return finish
    } catch {
      // Keep an unsaved edit retryable. A failed transfer still belongs to its source.
      if !record.isQueueEdit, snapshot.record(key) == record {
        if let previous { put(previous, replacing: record) } else { remove(record) }
      }
      finish()
      throw error
    }
  }

  func isMoving(_ key: OutboxRecord.Key) -> Bool { moving.contains(key) }

  /// The receipt can precede the send result, arrive offscreen, or follow a
  /// new submission. Only its own still-live input and target can consume it.
  func receiveSteer(_ receipt: RuntimeContract.SteerReceiptEvent, sessionId: String,
                    at now: Double = Date().timeIntervalSince1970 * 1000) {
    let key = OutboxRecord.Key(sessionId: sessionId, sendId: receipt.inputId)
    guard admitted, let record = snapshot.record(key), record.isGuide,
          record.ownedRequest == nil, record.steerTarget == receipt.targetId,
          record.send["queueOperationId"]?.string == receipt.queueOperationId,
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
    cached = cached.filter { $0.key.sessionId != sessionId }
  }

  func cacheCommitted(sessionId: String, copies: [OutboxRecord.Key: OutboxCacheCoverage.Copy]) {
    guard current else { return }
    cacheWillChange(sessionId: sessionId)
    for record in snapshot.turns(sessionId) {
      guard let copy = copies[record.key] else { continue }
      cached[record.key] = copy
      if covered(record) { _ = change(record.key, nil, handingOff: true) }
    }
  }

  private func covered(_ record: OutboxRecord) -> Bool {
    guard let copy = cached[record.key], OutboxRows.sameInput(copy.input, record),
          !record.needsHandoffRecovery, !record.deliveryUnknown else { return false }
    if record.typedPhase == .queued { return true }
    return !copy.queued && (record.awaitingTranscript || (record.ownedRequest == nil && record.tracksSteer))
  }

  func canDispatch(_ record: OutboxRecord) -> Bool {
    record.typedPhase == .waiting && admitted && snapshot.ready &&
      durable[record.key]?.record == record && snapshot.record(record.key) == record
  }

  var admitted: Bool { current && (try? admit()) != nil }

  fileprivate var current: Bool { generation == persistence.generation(key) }

  private func change(_ target: OutboxRecord.Key, _ next: OutboxRecord?, handingOff: Bool = false,
                      submitted: OutboxDraft? = nil, restoringPosition: Int64? = nil) -> Task<Void, Error> {
    guard current else { return Task { throw OutboxError.scopeExpired } }
    if !snapshot.ready {
      touched.insert(target)
      if let next { touched.insert(next.key) }
    }
    let oldIndex = snapshot.records.firstIndex { $0.key == target }
    let old = oldIndex.map { snapshot.records[$0] }
    unsaved[target] = nil
    let record = next.flatMap { covered($0) ? nil : $0 }
    let cacheTookOver = handingOff || (next != nil && record == nil)
    let handedToQueue = cached[target]?.queued == true
    if record?.key != target {
      unsavedDrafts[target] = nil
      cached[target] = nil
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
    let session = target.sessionId
    let previous = writes[session] ?? restoration
    sequence += 1
    let ticket = sequence
    let write = Task { @MainActor [weak self] in
      await previous.value
      guard let self, self.current else { throw OutboxError.scopeExpired }
      let source = self.replacements[target] ?? target
      let saved = self.durable[source]
      if old == nil, let saved, record?.typedPhase == .waiting {
        // A new creation can be published while the initial read is pending.
        // If its ID was already stored, keep that durable input and the draft.
        if self.snapshot.record(target) == record {
          self.publish(Self.replace(self.snapshot.records, target, saved.record), ready: true)
        }
        guard saved.record == record else { throw OutboxError.invalidRecord }
        return
      }
      let position = saved?.position ?? restoringPosition ?? (self.lastRestoredPosition + ticket)
      let change = OutboxChange(previous: saved, next: record.map { OutboxEntry(position: position, record: $0) })
      do {
        guard self.snapshot.ready else { throw OutboxError.scopeExpired }
        if record != nil { try self.admit() }
        if saved != nil || record != nil {
          try await self.persistence.write(self.key, change, self.generation, draft)
        }
      } catch {
        if let event = record ?? old { self.persistence.trace(event, "write_failed") }
        if self.current {
          // A failed deletion must not roll a verified receipt back to
          // an in-flight send. Re-publish the inert, confirmed version.
          let restore = cacheTookOver && next?.key == target ? next : old
          self.writeFailed(error, record: record, old: restore, source: source, position: position, oldIndex: oldIndex)
        }
        throw error
      }
      guard self.current else { throw OutboxError.scopeExpired }
      self.durable[source] = nil
      self.replacements[target] = nil
      if let entry = change.next {
        self.durable[entry.record.key] = entry
        if let draft, self.unsavedDrafts[entry.record.key] == draft { self.unsavedDrafts[entry.record.key] = nil }
        if entry.record.typedPhase == .waiting || restoringPosition != nil,
           self.snapshot.record(entry.record.key) == entry.record {
          self.persistence.trace(entry.record, "saved")
          self.publish(self.snapshot.records, ready: true)
        }
      }
      self.saveFailedBubble()
    }
    // Enqueue before notifying observers. Only writes for the same session wait on this one.
    latest[session] = ticket
    writes[session] = Task { @MainActor [weak self] in
      _ = await write.result
      if self?.latest[session] == ticket {
        self?.writes[session] = nil
        self?.latest[session] = nil
      }
    }
    let previousHandoff = cacheHandoff
    cacheHandoff = cacheTookOver ? (target, handedToQueue, (next ?? old)?.inputRevision) : nil
    publish(Self.replace(snapshot.records, target, record), ready: snapshot.ready)
    cacheHandoff = previousHandoff
    return write
  }

  private func writeFailed(_ error: Error, record: OutboxRecord?, old: OutboxRecord?, source: OutboxRecord.Key,
                           position: Int64, oldIndex: Int?) {
    guard let record else {
      // Reversing a failed discard must not overwrite a subsequent edit.
      if let old, let oldIndex, snapshot.record(old.key) == nil {
        var records = snapshot.records
        records.insert(old, at: min(records.count, oldIndex))
        publish(records, ready: snapshot.ready)
      }
      return
    }
    guard snapshot.record(record.key) == record else { return }
    if record.key != source, durable[source] != nil { replacements[record.key] = source }
    guard record.typedPhase == .waiting else { return }
    let failed = record.failingLocalSave()
    if !(error is OutboxError), !(error is EncodingError), durable[source] == nil {
      unsaved[record.key] = OutboxEntry(position: position, record: failed)
    }
    publish(Self.replace(snapshot.records, record.key, failed), ready: snapshot.ready)
  }

  private func saveFailedBubble() {
    guard let entry = unsaved.values.min(by: { $0.position < $1.position }) else { return }
    let record = entry.record
    unsaved[record.key] = nil
    guard snapshot.record(record.key) == record, admitted else { return }
    // A second failure is terminal for automatic saving. An explicit retry
    // still owns its original draft guard and can try the full input again.
    _ = change(record.key, record, restoringPosition: entry.position)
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
  var onChange: ((OutboxStore) -> Void)?

  init(persistence: OutboxPersistence, admit: @escaping (String) throws -> Void = { _ in }, awaitingConfirmation: @escaping () -> String) {
    self.persistence = persistence
    self.awaitingConfirmation = awaitingConfirmation
    self.admit = admit
  }

  nonisolated static func key(user: String, workspace: String) -> String {
    user.isEmpty || workspace.isEmpty ? "" : "pending-sends:\(user):\(workspace)"
  }

  func existing(user: String, workspace: String) -> OutboxStore? {
    guard let store = stores[Self.key(user: user, workspace: workspace)], store.current else { return nil }
    return store
  }

  func store(user: String, workspace: String) -> OutboxStore? {
    let key = Self.key(user: user, workspace: workspace)
    guard !key.isEmpty else { return nil }
    if let store = stores[key], store.current { return store }
    stores = stores.filter { $0.value.current }
    let current = persistence.generation(key)
    let admit = self.admit
    let store = OutboxStore(key: key, generation: current, persistence: persistence, awaitingConfirmation: awaitingConfirmation(), admit: { try admit(workspace) })
    store.onChange = { [weak self, unowned store] in self?.onChange?(store) }
    stores[key] = store
    return store
  }
}
