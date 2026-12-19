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

  var sessionId: String { session["id"]?.string ?? "" }
  var sendId: String { send["id"]?.string ?? "" }
  var phase: String { send["phase"]?.string ?? "" }
  var typedPhase: OutboxPhase? { OutboxPhase(rawValue: phase) }
  var isGuide: Bool { send["guide"]?.truthy == true }
  var releasesComposer: Bool { ChatPendingSend.releasesComposer(phase: phase, guide: isGuide) }
  var isRpcAccepted: Bool { send["rpcAccepted"] != .bool(false) }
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

  /// Transitions to durable `.queued` and clears transient dispatch metadata.
  func markingQueued() -> OutboxRecord {
    var next = with(phase: .queued)
    next.send["reason"] = nil
    next.send["queue"] = .bool(true)
    return next
  }

  /// Resets to `.waiting` for a clean retry while preserving `sendId` and draft payload.
  func resettingToWaiting() -> OutboxRecord {
    var next = with(phase: .waiting)
    next.send["reason"] = nil
    next.send["reasonCode"] = nil
    return next
  }

  /// Single source of truth mapping an authoritative `RetryPendingInput` outcome to an Outbox store mutation
  /// (shared by automatic `OutboxDispatcher.reconcile` and explicit user recovery in `SessionSender`).
  func applyingReconcileResult(
    _ result: RuntimeContract.RetryPendingInputResultState,
    replacementId: @autoclosure () -> String = UUID().uuidString.lowercased()
  ) -> OutboxReconcileMutation {
    switch result {
    case .settled:
      return .remove
    case .accepted:
      return .update(accepting(.unconfirmed))
    case .queued:
      return .update(markingQueued())
    case .notSaved:
      return .update(with(phase: .failed, reason: "not_saved"))
    case .terminal:
      // Never replay a tombstoned input ID; mint a fresh UUID while preserving draft content.
      var next = with(phase: .failed, reason: "input_already_terminal")
      next.send["id"] = .string(replacementId())
      return .update(next)
    case .pending:
      return .unchanged
    }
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
