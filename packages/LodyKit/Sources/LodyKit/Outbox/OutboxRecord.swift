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

  /// True once background dispatch has finished and no reserve slot is needed.
  var isSettled: Bool {
    switch self {
    case .accepted, .queued, .failed: return true
    case .waiting, .creating, .sending, .unknown, .uploaded: return false
    }
  }

  /// True once the turn has durably left the local sending phase (history or queue).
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

struct OutboxRecord: Codable, Sendable, Equatable {
  var session: [String: OutboxValue]
  var send: [String: OutboxValue]

  var sessionId: String { session["id"]?.string ?? "" }
  var sendId: String { send["id"]?.string ?? "" }
  var phase: String { send["phase"]?.string ?? "" }
  var typedPhase: OutboxPhase? { OutboxPhase(rawValue: phase) }
  var isGuide: Bool { send["guide"]?.truthy == true }
  var isHandedOff: Bool { typedPhase?.isHandedOff == true || (typedPhase == .uploaded && isGuide) }
  var isRpcAccepted: Bool { send["rpcAccepted"] != .bool(false) }
  var startedAtMs: Double? { send["startedAt"]?.number }
  var acceptedAtMs: Double? { send["acceptedAt"]?.number }
  var optimisticWorkingAnchorMs: Double? {
    ChatPendingSend.optimisticWorkingAnchor(acceptedAt: acceptedAtMs, startedAt: startedAtMs)
  }
  var creation: String? { send["creation"]?.truthy == true ? send["creation"]?.string : nil }
  var creationRejectReason: RuntimeContract.CreateSessionRejectReason? {
    send["reasonCode"]?.string.flatMap(RuntimeContract.CreateSessionRejectReason.init(rawValue:))
  }
  var isPermanentCreationFailure: Bool {
    creationRejectReason?.isPermanentCreationTarget == true
  }

  func isOptimisticallyWorking(now: Double) -> Bool {
    guard creation == nil else { return false }
    return ChatPendingSend.isOptimisticallyWorking(
      phase: phase,
      rpcAccepted: isRpcAccepted ? nil : false,
      acceptedAt: acceptedAtMs,
      startedAt: startedAtMs,
      now: now
    )
  }

  /// Wall-clock deadline (epoch ms) at which an RPC-accepted turn's local optimistic working window expires.
  func optimisticWorkingDeadlineMs() -> Double? {
    guard creation == nil, typedPhase == .accepted, isRpcAccepted, let anchor = optimisticWorkingAnchorMs else { return nil }
    return anchor + ChatPendingSend.optimisticWorkingWindowMs
  }

  func with(phase: String, reason: String? = nil, dropCreation: Bool = false) -> OutboxRecord {
    var next = self
    next.send["phase"] = .string(phase)
    if let reason { next.send["reason"] = .string(reason) }
    if dropCreation { next.send["creation"] = nil }
    return next
  }

  func with(phase: OutboxPhase, reason: String? = nil, dropCreation: Bool = false) -> OutboxRecord {
    with(phase: phase.rawValue, reason: reason, dropCreation: dropCreation)
  }

  /// Transitions to durable `.accepted`, maintaining the invariant that `acceptedAt` is present
  /// if and only if `rpcAccepted` is true.
  func accepting(rpcAccepted: Bool, now: Double? = nil) -> OutboxRecord {
    var next = with(phase: .accepted)
    next.send["reason"] = nil
    if rpcAccepted {
      next.send["rpcAccepted"] = nil
      next.send["acceptedAt"] = now.map(OutboxValue.number)
    } else {
      next.send["rpcAccepted"] = .bool(false)
      next.send["acceptedAt"] = nil
    }
    return next
  }

  /// Clears the optimistic local working flag while keeping the durable `.accepted` record intact.
  func downgradingOptimisticWork() -> OutboxRecord {
    var next = self
    next.send["rpcAccepted"] = .bool(false)
    next.send["acceptedAt"] = nil
    return next
  }

  /// Transitions to durable `.queued` and clears transient dispatch metadata.
  func markingQueued() -> OutboxRecord {
    var next = with(phase: .queued)
    next.send["reason"] = nil
    next.send["queue"] = .bool(true)
    next.send["rpcAccepted"] = nil
    next.send["acceptedAt"] = nil
    return next
  }

  /// Resets to `.waiting` for a clean retry while preserving `sendId` and draft payload.
  func resettingToWaiting(dropCreation: Bool = false) -> OutboxRecord {
    var next = with(phase: .waiting, dropCreation: dropCreation)
    next.send["reason"] = nil
    next.send["reasonCode"] = nil
    next.send["rpcAccepted"] = nil
    next.send["acceptedAt"] = nil
    return next
  }

  static func restore(_ raw: String?, awaitingConfirmation: String) -> [OutboxRecord] {
    guard let raw, let saved = try? JSONDecoder().decode(OutboxValue.self, from: Data(raw.utf8)),
          case .array(let items) = saved else { return [] }
    return items.compactMap { item in
      guard let session = item.object?["session"]?.object, session["id"]?.truthy == true,
            let send = item.object?["send"]?.object, send["id"]?.truthy == true,
            send["text"]?.string != nil, case .array? = send["attachments"],
            send["choice"]?.truthy == true else { return nil }
      var record = OutboxRecord(session: session, send: send)
      // An older client queued the displayed wording. Expanding its references requires a new tap.
      if record.send.removeValue(forKey: "literalReferences") == .bool(true), record.typedPhase == .waiting {
        return record.with(phase: .failed, reason: "mention_expansion_failed")
      }
      guard record.typedPhase == .creating || record.typedPhase == .sending else { return record }
      return record.with(phase: .unknown, reason: awaitingConfirmation)
    }
  }

  static func encode(_ records: [OutboxRecord]) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .withoutEscapingSlashes
    return (try? encoder.encode(records)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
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
