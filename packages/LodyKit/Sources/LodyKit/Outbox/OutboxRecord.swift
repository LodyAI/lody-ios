import Foundation
import LodyCore

typealias OutboxValue = RuntimeContract.JSONValue

extension RuntimeContract.JSONValue {
  var string: String? {
    if case .string(let value) = self { return value }
    return nil
  }

  var object: [String: OutboxValue]? {
    if case .object(let value) = self { return value }
    return nil
  }

  var number: Double? {
    if case .number(let value) = self { return value }
    return nil
  }

  var truthy: Bool {
    switch self {
    case .null: return false
    case .bool(let value): return value
    case .number(let value): return value != 0 && !value.isNaN
    case .string(let value): return !value.isEmpty
    case .array, .object: return true
    }
  }
}

/// Lifecycle phase of a persisted Outbox turn.
enum OutboxPhase: String, Sendable {
  case waiting, creating, sending, accepted, uploaded, queued, unknown, failed

  /// True while the record occupies a background dispatch/sync reserve slot.
  var isOccupying: Bool {
    switch self {
    case .creating, .sending, .unknown, .uploaded: return true
    case .waiting, .accepted, .queued, .failed: return false
    }
  }

  /// True once the turn has durably left the local sending phase (history or queue)
  /// and is eligible for post-handoff read-only inspection.
  var isHandedOff: Bool {
    self == .accepted || self == .queued
  }

  /// True while durable outcome is unconfirmed and requires reconciliation or explicit discard.
  var isUncertain: Bool {
    self == .unknown || self == .uploaded
  }

  /// True for phases that `OutboxDispatcher.reconcile` is allowed to read back and settle.
  var isReconcilable: Bool {
    switch self {
    case .unknown, .uploaded, .waiting, .accepted, .queued: return true
    case .creating, .sending, .failed: return false
    }
  }
}

/// Store mutation produced by applying an authoritative `RetryPendingInput` outcome to an `OutboxRecord`.
enum OutboxReconcileMutation: Equatable, Sendable {
  case remove
  case update(OutboxRecord)
  case unchanged
}

struct OutboxRecord: Codable, Sendable, Equatable {
  var session: [String: OutboxValue]
  var send: [String: OutboxValue]

  /// Dispatch receipt for `.accepted`, enforcing by type that `acceptedAt` is present
  /// if and only if RPC dispatch was confirmed.
  enum AcceptedReceipt: Sendable, Equatable {
    case rpcConfirmed(at: Double)
    case unconfirmed
  }

  struct Key: Hashable, Sendable {
    let sessionId: String
    let sendId: String
  }

  var key: Key { Key(sessionId: sessionId, sendId: sendId) }
  var sessionId: String { session["id"]?.string ?? "" }
  var sendId: String { send["id"]?.string ?? "" }
  var phase: String { send["phase"]?.string ?? "" }
  var typedPhase: OutboxPhase? { OutboxPhase(rawValue: phase) }
  var isGuide: Bool { send["guide"]?.truthy == true }
  typealias SteerDelivery = RuntimeContract.SteerReceiptEventDelivery

  var steerTarget: String? { send["steerTarget"]?.string }
  var steerDelivery: SteerDelivery? {
    guard isGuide else { return nil }
    return send["steerDelivery"]?.string.flatMap(SteerDelivery.init(rawValue:))
  }

  /// The queue and history can become visible in either order. Until both
  /// halves are accounted for the local copy must survive a history cache hit.
  var needsQueueRecovery: Bool {
    send["queueSourceId"]?.string?.isEmpty == false && send["queueSourceCid"]?.string?.isEmpty == false
      && send["queueTransferVerified"] != .bool(true)
  }

  /// An interrupted request may have been routed to the regular queue or
  /// history. A read-only route check cannot prove its dispatch marker landed.
  var needsHandoffRecovery: Bool {
    needsQueueRecovery || send["dispatchUnconfirmed"] == .bool(true)
  }

  var handoffBlocked: Bool { needsHandoffRecovery && send["handoffBlocked"] == .bool(true) }
  var canResolve: Bool { handoffBlocked || typedPhase?.isUncertain == true }

  func verifiedTransfer() -> OutboxRecord {
    guard needsQueueRecovery else { return self }
    var next = self
    next.send["queueTransferVerified"] = .bool(true)
    next.send["handoffBlocked"] = nil
    return next
  }

  func recoveryRequest(readOnly: Bool) -> RuntimeContract.RetryPendingInputParams {
    RuntimeContract.RetryPendingInputParams(
      sessionId: sessionId, inputId: sendId,
      queueSourceId: needsQueueRecovery ? send["queueSourceId"]?.string : nil,
      queueSourceCid: needsQueueRecovery ? send["queueSourceCid"]?.string : nil,
      queueSourceRevision: needsQueueRecovery ? send["queueSourceRevision"]?.string : nil,
      repairDispatch: send["dispatchUnconfirmed"] == .bool(true) ? true : nil,
      steerTarget: isGuide ? steerTarget : nil, readOnly: readOnly ? true : nil
    )
  }

  /// Only an actual or potentially submitted Steer needs a delivery verdict.
  /// Keep ordinary upload/dispatch repair separate, even after a requested Steer.
  var tracksSteer: Bool {
    isGuide && creation == nil && (typedPhase == .uploaded || typedPhase == .unknown)
  }

  var needsSteerInspection: Bool {
    guard tracksSteer else { return false }
    switch steerDelivery {
    case .accepted, .waiting: return false
    case .confirming, .unknown, .rejected, nil: return true
    }
  }

  /// A queue handoff is a display snapshot. Only the original composer
  /// input has the attachment sources and configuration for a new send.
  var canCopySteer: Bool {
    guard needsSteerInspection, steerDelivery != .confirming,
          send["queueSourceId"] == nil, send["choice"]?.object != nil,
          let text = send["text"]?.string, case .array(let attachments)? = send["attachments"] else { return false }
    return !text.isEmpty || !attachments.isEmpty || send["quotes"] != nil
  }

  var releasesComposer: Bool { ChatPendingSend.releasesComposer(phase: phase, guide: isGuide) }
  var isRpcAccepted: Bool { send["rpcAccepted"] != .bool(false) }
  var awaitingTranscript: Bool { send["awaitingTranscript"] == .bool(true) }
  var holdsComposer: Bool { typedPhase != .failed && !releasesComposer }
  var acceptedAtMs: Double? { send["acceptedAt"]?.number }
  var optimisticWorkingAnchorMs: Double? {
    ChatPendingSend.optimisticWorkingAnchor(acceptedAt: acceptedAtMs, startedAt: send["startedAt"]?.number)
  }
  var creation: String? { send["creation"]?.truthy == true ? send["creation"]?.string : nil }
  var creationRejectReason: RuntimeContract.CreateSessionRejectReason? {
    send["reasonCode"]?.string.flatMap(RuntimeContract.CreateSessionRejectReason.init(rawValue:))
  }
  var isPermanentCreationFailure: Bool {
    creationRejectReason?.isPermanentCreationTarget == true
  }

  /// Wall-clock deadline (epoch ms) at which an RPC-accepted turn's local optimistic working window expires.
  func optimisticWorkingDeadlineMs() -> Double? {
    guard creation == nil else { return nil }
    return ChatPendingSend.optimisticWorkingDeadline(
      phase: phase,
      rpcAccepted: isRpcAccepted ? nil : false,
      acceptedAt: acceptedAtMs,
      startedAt: send["startedAt"]?.number
    )
  }

  func isOptimisticallyWorking(now: Double) -> Bool {
    guard now.isFinite, let deadline = optimisticWorkingDeadlineMs() else { return false }
    return now < deadline && deadline - now <= ChatPendingSend.optimisticWorkingWindowMs
  }

  /// Transitions `phase` while enforcing that non-`.accepted` records never carry stale `rpcAccepted`/`acceptedAt`.
  func with(phase: OutboxPhase, reason: String? = nil, dropCreation: Bool = false) -> OutboxRecord {
    var next = self
    next.send["phase"] = .string(phase.rawValue)
    next.send["awaitingTranscript"] = nil
    if let reason { next.send["reason"] = .string(reason) }
    if dropCreation { next.send["creation"] = nil }
    if phase != .accepted {
      next.send["rpcAccepted"] = nil
      next.send["acceptedAt"] = nil
    }
    return next
  }

  /// Transitions to durable `.accepted`, enforcing by type that `acceptedAt` is present
  /// if and only if RPC dispatch was confirmed.
  func accepting(_ receipt: AcceptedReceipt) -> OutboxRecord {
    var next = with(phase: .accepted)
    next.send["reason"] = nil
    switch receipt {
    case .rpcConfirmed(let now):
      next.send["rpcAccepted"] = nil
      next.send["acceptedAt"] = .number(now)
    case .unconfirmed:
      next.send["rpcAccepted"] = .bool(false)
      next.send["acceptedAt"] = nil
    }
    return next
  }

  /// Stop dispatching the turn, retaining its body until the session cache commits it.
  /// The projection keeps an authoritative queue row until it moves into history.
  func awaitingTranscriptEntry() -> OutboxRecord {
    var next = accepting(.unconfirmed)
    next.send["awaitingTranscript"] = .bool(true)
    next.send["preserveDraft"] = .bool(true)
    return next
  }

  /// The runtime sends a receipt independently of the sendTurn return.
  /// A reconnect or a late transport failure cannot undo a known verdict.
  func recordingSteer(_ delivery: SteerDelivery, at now: Double? = nil) -> OutboxRecord {
    if let previous = steerDelivery {
      if previous == delivery { return self }
      if previous == .accepted || previous == .waiting { return self }
      if previous == .rejected && delivery != .waiting { return self }
      if previous == .unknown && delivery == .confirming { return self }
    }
    var next = withSteerDelivery(delivery)
    if delivery == .confirming, let now { next.send["steerRequestedAt"] = .number(now) }
    return next
  }

  /// The exact user turn's terminal delivery_unknown is authoritative,
  /// unlike a timeout or lost RPC response.
  func withUnknownSteerOutcome() -> OutboxRecord {
    withSteerDelivery(.unknown)
  }

  private func withSteerDelivery(_ delivery: SteerDelivery) -> OutboxRecord {
    var next = with(phase: .uploaded)
    next.send["guide"] = .bool(true)
    next.send["route"] = .string("guide")
    next.send["steerDelivery"] = .string(delivery.rawValue)
    next.send["steerRequestedAt"] = nil
    next.send["reason"] = nil
    return next
  }

  /// Transitions to durable `.queued` and clears transient dispatch metadata.
  func markingQueued() -> OutboxRecord {
    var next = with(phase: .queued)
    next.send["reason"] = nil
    next.send["queue"] = .bool(true)
    next.send["guide"] = .bool(false)
    next.send["steerDelivery"] = nil
    next.send["route"] = .string("queue")
    return next
  }

  /// Resets to `.waiting` for a clean retry while preserving `sendId` and draft payload.
  func resettingToWaiting() -> OutboxRecord {
    var next = with(phase: .waiting)
    next.send["reason"] = nil
    next.send["reasonCode"] = nil
    next.send["steerDelivery"] = nil
    return next
  }

  /// Single source of truth mapping an authoritative `RetryPendingInput` outcome to an Outbox store mutation
  /// (shared by automatic `OutboxDispatcher.reconcile` and explicit user recovery in `SessionSender`).
  func applyingReconcileResult(
    _ result: RuntimeContract.RetryPendingInputResultState,
    replacementId: @autoclosure () -> String = UUID().uuidString.lowercased()
  ) -> OutboxReconcileMutation {
    if send["dispatchUnconfirmed"] == .bool(true) {
      // The body was observed. Never turn an interrupted activation into a
      // fresh send if a subsequent history window is missing that body.
      switch result {
      case .pending, .notSaved, .terminal:
        return .unchanged
      default:
        var verified = self
        verified.send["dispatchUnconfirmed"] = nil
        verified.send["handoffBlocked"] = nil
        return verified.applyingReconcileResult(result)
      }
    }
    if needsQueueRecovery {
      let verified = verifiedTransfer()
      switch result {
      case .pending, .notSaved, .terminal:
        // This snapshot is never an independently sendable draft.
        return .unchanged
      case .queued:
        var original = verified.markingQueued()
        original.send["id"] = send["queueSourceId"]
        original.send["steerTarget"] = nil
        original.send["awaitingTranscript"] = .bool(true)
        return .update(original)
      case .accepted, .settled:
        return .update(verified.awaitingTranscriptEntry())
      case .steerConfirming, .steerApplied, .steerWaiting, .steerRejected, .steerUnknown:
        guard isGuide else { return .unchanged }
        let verdict = verified.applyingReconcileResult(result)
        return verdict == .unchanged ? .update(verified) : verdict
      }
    }
    let delivery: SteerDelivery
    switch result {
    case .steerApplied: delivery = .accepted
    case .steerConfirming: delivery = .confirming
    case .steerUnknown: delivery = .unknown
    case .steerWaiting: delivery = .waiting
    case .steerRejected: delivery = .rejected
    case .settled:
      return .update(awaitingTranscriptEntry())
    case .accepted:
      // Older backends can acknowledge history without an ACP verdict.
      if tracksSteer, typedPhase == .uploaded { return .unchanged }
      var next = accepting(.unconfirmed)
      next.send["guide"] = .bool(false)
      next.send["route"] = .string("direct")
      if tracksSteer { next.send["dispatchUnconfirmed"] = .bool(true) }
      return .update(next)
    case .queued:
      if tracksSteer, typedPhase == .uploaded { return .unchanged }
      var next = markingQueued()
      if tracksSteer { next.send["dispatchUnconfirmed"] = .bool(true) }
      return .update(next)
    case .notSaved:
      if tracksSteer && typedPhase == .uploaded { return .unchanged }
      return .update(with(phase: .failed, reason: "not_saved"))
    case .terminal:
      if tracksSteer {
        delivery = .unknown
      } else {
        // Never replay a tombstoned input ID.
        var next = with(phase: .failed, reason: "input_already_terminal")
        next.send["id"] = .string(replacementId())
        return .update(next)
      }
    case .pending:
      return .unchanged
    }
    let next = recordingSteer(delivery)
    return next == self ? .unchanged : .update(next)
  }

  static func restore(_ raw: String?, awaitingConfirmation: String) -> [OutboxRecord] {
    guard let raw, let saved = try? JSONDecoder().decode(OutboxValue.self, from: Data(raw.utf8)),
          case .array(let items) = saved else { return [] }
    // Existing stores contain an ordered array, formerly limited to one turn per session.
    var positions: [Key: Int] = [:]
    var restored: [OutboxRecord] = []
    for item in items {
      guard let session = item.object?["session"]?.object, session["id"]?.truthy == true,
            let send = item.object?["send"]?.object, send["id"]?.truthy == true,
            send["text"]?.string != nil, case .array? = send["attachments"],
            send["choice"]?.truthy == true else { continue }
      var record = OutboxRecord(session: session, send: send)
      guard !record.sessionId.isEmpty, !record.sendId.isEmpty else { continue }
      // An older client queued the displayed wording. Expanding its references requires a new tap.
      if record.send.removeValue(forKey: "literalReferences") == .bool(true), record.typedPhase == .waiting {
        record = record.with(phase: .failed, reason: "mention_expansion_failed")
      } else if record.typedPhase == nil || record.typedPhase == .creating || record.typedPhase == .sending {
        // An unrecognized phase carries no evidence that replay is safe.
        record = record.with(phase: .unknown, reason: awaitingConfirmation)
      }
      // A process restart ends the client's wait for a response. The same
      // input may still have been applied on the computer. Inspect, never replay.
      if record.tracksSteer, record.typedPhase == .uploaded,
         record.steerDelivery == nil || record.steerDelivery == .confirming {
        record = record.recordingSteer(.unknown)
      }
      if let index = positions[record.key] {
        restored[index] = record
      } else {
        positions[record.key] = restored.count
        restored.append(record)
      }
    }
    return restored
  }

  static func serialize(_ records: [OutboxRecord]) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .withoutEscapingSlashes
    return String(decoding: try encoder.encode(records), as: UTF8.self)
  }

  static func encode(_ records: [OutboxRecord]) -> String {
    (try? serialize(records)) ?? "[]"
  }

  static func decode(_ json: String) -> OutboxRecord? {
    try? JSONDecoder().decode(OutboxRecord.self, from: Data(json.utf8))
  }
}

extension RuntimeContract.CreateSessionRejectReason {
  /// Transient reasons mean metadata or machine sync has not caught up yet and no session write
  /// happened; `OutboxDispatcher` retries them with bounded backoff.
  var isRetryableCreation: Bool {
    switch self {
    case .metadataNotReady, .machineNotReady, .connectionSwitched:
      return true
    case .workspacePaymentRequired, .freeSessionLimitReached, .freeSessionTurnLimitReached,
         .machineUnavailable, .agentUnavailable, .projectUnavailable,
         .projectGroupUnavailable, .branchRequired:
      return false
    }
  }

  /// Permanent target-configuration reasons mean retrying the same creation payload cannot succeed;
  /// the UI steers the user to edit configuration or discard instead of offering Retry.
  var isPermanentCreationTarget: Bool {
    switch self {
    case .machineUnavailable, .agentUnavailable, .projectUnavailable,
         .projectGroupUnavailable, .branchRequired:
      return true
    case .workspacePaymentRequired, .freeSessionLimitReached, .freeSessionTurnLimitReached,
         .metadataNotReady, .machineNotReady, .connectionSwitched:
      return false
    }
  }
}
