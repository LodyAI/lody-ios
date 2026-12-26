import Foundation
import LodyCore

public enum E2EELedgerHistoryRow: Equatable, Identifiable, Sendable {
  case record(RuntimeContract.E2eeLedgerHistoryRecord)
  case omitted(fromIndex: Int, toIndex: Int)

  public var id: String {
    switch self {
    case .record(let rec):
      return "record-\(rec.index)-\(rec.hash)"
    case .omitted(let fromIndex, let toIndex):
      return "omitted-\(fromIndex)-\(toIndex)"
    }
  }
}

public enum E2EELedgerAuditState: Equatable, Sendable {
  case idle
  case running
  case verified(total: Int)
  case networkFailed
  case mismatch(code: String)
  case failed(code: String)
}

public enum E2EELedgerHistoryMergeResult: Equatable, Sendable {
  case merged(RuntimeContract.E2eeLedgerHistoryResult)
  case advanced(RuntimeContract.E2eeLedgerHistoryResult)
  case conflict
}

public enum E2EELedgerHistory {
  public static func toggleCountText(for history: RuntimeContract.E2eeLedgerHistoryResult) -> String {
    let shown = history.records.count
    let total = history.totalLength
    return shown < total ? "\(shown) / \(total)" : "\(total)"
  }

  public static func hasOmittedRecords(_ history: RuntimeContract.E2eeLedgerHistoryResult) -> Bool {
    history.records.count < history.totalLength
  }

  public static func rows(for history: RuntimeContract.E2eeLedgerHistoryResult) -> [E2EELedgerHistoryRow] {
    let sorted = history.records.sorted { $0.index < $1.index }
    var items: [E2EELedgerHistoryRow] = []
    var expectedIndex = 0
    for record in sorted {
      if record.index > expectedIndex {
        items.append(.omitted(fromIndex: expectedIndex, toIndex: record.index - 1))
      }
      items.append(.record(record))
      expectedIndex = max(expectedIndex, record.index + 1)
    }
    if expectedIndex < history.totalLength {
      items.append(.omitted(fromIndex: expectedIndex, toIndex: history.totalLength - 1))
    }
    return items
  }

  public static func omittedRangeLabel(fromIndex: Int, toIndex: Int) -> String {
    let from = fromIndex + 1
    let to = toIndex + 1
    return from == to ? "\(from)" : "\(from)–\(to)"
  }

  public static func omittedText(count: Int) -> String {
    if count == 1 {
      return String(localized: "e2ee.history.omittedOne", bundle: .lody)
    }
    return String.localizedStringWithFormat(
      String(localized: "e2ee.history.omittedMany", bundle: .lody),
      count
    )
  }

  /// Merges an in-memory `audited` full replay with `current`, returning an explicit
  /// `.merged`, `.advanced`, or `.conflict` outcome. Audited records always take
  /// precedence over local records for `index < audited.totalLength`. Never mutates
  /// persisted pins, caches, or runtime state.
  public static func mergeAudited(
    current: RuntimeContract.E2eeLedgerHistoryResult,
    audited: RuntimeContract.E2eeLedgerHistoryResult
  ) -> E2EELedgerHistoryMergeResult {
    guard audited.workspaceId == current.workspaceId,
          audited.genesisHash.lowercased() == current.genesisHash.lowercased(),
          audited.totalLength > 0 else {
      return .conflict
    }

    if audited.totalLength > current.totalLength {
      guard current.totalLength > 0 else { return .conflict }
      let ancestorConfirmed = audited.records.contains {
        $0.index == current.totalLength - 1 &&
          $0.hash.lowercased() == current.headHash.lowercased()
      }
      return ancestorConfirmed ? .advanced(audited) : .conflict
    }

    let confirmed: Bool
    if audited.totalLength == current.totalLength {
      let headMatches = audited.headHash.lowercased() == current.headHash.lowercased()
      let digestMatches: Bool
      if let curDigest = current.stateDigest, !curDigest.isEmpty,
         let audDigest = audited.stateDigest, !audDigest.isEmpty {
        digestMatches = curDigest.lowercased() == audDigest.lowercased()
      } else {
        digestMatches = true
      }
      confirmed = headMatches && digestMatches
    } else {
      confirmed = current.records.contains {
        $0.index == audited.totalLength - 1 &&
          $0.hash.lowercased() == audited.headHash.lowercased()
      }
    }
    guard confirmed else { return .conflict }

    var byIndex: [Int: RuntimeContract.E2eeLedgerHistoryRecord] = [:]
    // Preserve local suffix beyond audited tip first, then let audited records win
    // for all indices covered by the verified audit.
    for record in current.records {
      byIndex[record.index] = record
    }
    for record in audited.records where record.index >= 0 && record.index < audited.totalLength {
      byIndex[record.index] = record
    }
    let merged = byIndex.values.sorted { $0.index < $1.index }
    var next = current
    next.records = merged
    next.auditedFullHistory = merged.count >= current.totalLength
    return .merged(next)
  }

  /// Derives the post-merge audit state. A stale audit (`audited.totalLength < next.totalLength`)
  /// still fills the verified prefix in memory, but keeps `.idle` instead of claiming the
  /// newer `next.totalLength` tip was verified.
  public static func auditStateAfterMerge(
    result: E2EELedgerHistoryMergeResult,
    audited: RuntimeContract.E2eeLedgerHistoryResult
  ) -> E2EELedgerAuditState {
    switch result {
    case .merged(let next):
      return audited.totalLength == next.totalLength
        ? .verified(total: next.totalLength)
        : .idle
    case .advanced(let next):
      return .verified(total: next.totalLength)
    case .conflict:
      return .mismatch(code: "e2ee_audit_state_conflict")
    }
  }

  public static func shortId(_ id: String) -> String {
    String(id.prefix(8))
  }

  public static func formattedApprovedAt(_ ms: Int) -> String {
    Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
      .formatted(date: .abbreviated, time: .shortened)
  }

  public static func eventSummary(for record: RuntimeContract.E2eeLedgerHistoryRecord) -> String {
    let actor = record.actorLabel ?? String(localized: "e2ee.history.unknownSigner", bundle: .lody)
    let target = record.targetLabel ?? String(localized: "e2ee.history.unknownMember", bundle: .lody)
    let deviceText: String = {
      guard let deviceId = record.deviceId else { return "" }
      if let label = record.deviceLabel, !label.isEmpty {
        return "\(label) · \(shortId(deviceId))"
      }
      return shortId(deviceId)
    }()

    switch record.operationType {
    case "genesis":
      return String.localizedStringWithFormat(
        String(localized: "e2ee.history.summary.genesis", bundle: .lody),
        actor
      )
    case "admitMember":
      return String.localizedStringWithFormat(
        String(localized: "e2ee.history.summary.admitMember", bundle: .lody),
        actor, target
      )
    case "setRole":
      let roleText = roleDisplayName(record.role ?? "member")
      return String.localizedStringWithFormat(
        String(localized: "e2ee.history.summary.setRole", bundle: .lody),
        actor, target, roleText
      )
    case "admitDevice":
      return String.localizedStringWithFormat(
        String(localized: "e2ee.history.summary.admitDevice", bundle: .lody),
        actor, deviceText
      )
    case "revokeDevice":
      return String.localizedStringWithFormat(
        String(localized: "e2ee.history.summary.revokeDevice", bundle: .lody),
        actor, deviceText
      )
    case "revokeDeviceAndPublishEpoch":
      return String.localizedStringWithFormat(
        String(localized: "e2ee.history.summary.revokeDeviceAndPublishEpoch", bundle: .lody),
        actor, deviceText
      )
    case "transferOwner":
      return String.localizedStringWithFormat(
        String(localized: "e2ee.history.summary.transferOwner", bundle: .lody),
        actor, target
      )
    case "publishEpoch":
      return String.localizedStringWithFormat(
        String(localized: "e2ee.history.summary.publishEpoch", bundle: .lody),
        actor, record.epoch ?? 0
      )
    case "abandonEpoch":
      return String.localizedStringWithFormat(
        String(localized: "e2ee.history.summary.abandonEpoch", bundle: .lody),
        actor, record.epoch ?? 0
      )
    case "removeMember":
      return String.localizedStringWithFormat(
        String(localized: "e2ee.history.summary.removeMember", bundle: .lody),
        actor, target
      )
    case "removeMemberAndPublishEpoch":
      return String.localizedStringWithFormat(
        String(localized: "e2ee.history.summary.removeMemberAndPublishEpoch", bundle: .lody),
        actor, target, record.epoch ?? 0
      )
    case "checkpoint":
      return String.localizedStringWithFormat(
        String(localized: "e2ee.history.summary.checkpoint", bundle: .lody),
        actor, record.parentPosition ?? 0
      )
    case "admitCloudMachine":
      let machine = record.machineId ?? deviceText
      return String.localizedStringWithFormat(
        String(
          localized: record.rekey == true
            ? "e2ee.history.summary.rekeyCloudMachine"
            : "e2ee.history.summary.admitCloudMachine",
          bundle: .lody
        ),
        actor, machine
      )
    case "revokeCloudMachine":
      return String.localizedStringWithFormat(
        String(localized: "e2ee.history.summary.revokeCloudMachine", bundle: .lody),
        actor, deviceText
      )
    case "revokeCloudMachineAndPublishEpoch":
      return String.localizedStringWithFormat(
        String(localized: "e2ee.history.summary.revokeCloudMachineAndPublishEpoch", bundle: .lody),
        actor, deviceText
      )
    case "declareCapabilities":
      return String.localizedStringWithFormat(
        String(localized: "e2ee.history.summary.declareCapabilities", bundle: .lody),
        actor, record.capabilities ?? ""
      )
    default:
      return "\(actor) · \(record.operationType)"
    }
  }

  public static func operationDisplayName(_ operationType: String) -> String {
    switch operationType {
    case "genesis": return String(localized: "e2ee.history.op.genesis", bundle: .lody)
    case "admitMember": return String(localized: "e2ee.history.op.admitMember", bundle: .lody)
    case "setRole": return String(localized: "e2ee.history.op.setRole", bundle: .lody)
    case "admitDevice": return String(localized: "e2ee.history.op.admitDevice", bundle: .lody)
    case "revokeDevice": return String(localized: "e2ee.history.op.revokeDevice", bundle: .lody)
    case "revokeDeviceAndPublishEpoch": return String(localized: "e2ee.history.op.revokeDeviceAndPublishEpoch", bundle: .lody)
    case "transferOwner": return String(localized: "e2ee.history.op.transferOwner", bundle: .lody)
    case "publishEpoch": return String(localized: "e2ee.history.op.publishEpoch", bundle: .lody)
    case "abandonEpoch": return String(localized: "e2ee.history.op.abandonEpoch", bundle: .lody)
    case "removeMember": return String(localized: "e2ee.history.op.removeMember", bundle: .lody)
    case "removeMemberAndPublishEpoch": return String(localized: "e2ee.history.op.removeMemberAndPublishEpoch", bundle: .lody)
    case "checkpoint": return String(localized: "e2ee.history.op.checkpoint", bundle: .lody)
    case "admitCloudMachine": return String(localized: "e2ee.history.op.admitCloudMachine", bundle: .lody)
    case "revokeCloudMachine": return String(localized: "e2ee.history.op.revokeCloudMachine", bundle: .lody)
    case "revokeCloudMachineAndPublishEpoch": return String(localized: "e2ee.history.op.revokeCloudMachineAndPublishEpoch", bundle: .lody)
    case "declareCapabilities": return String(localized: "e2ee.history.op.declareCapabilities", bundle: .lody)
    default: return operationType
    }
  }

  public static func roleDisplayName(_ role: String) -> String {
    switch role.lowercased() {
    case "owner": return String(localized: "e2ee.role.owner", bundle: .lody)
    case "admin": return String(localized: "e2ee.role.admin", bundle: .lody)
    case "guest": return String(localized: "e2ee.role.guest", bundle: .lody)
    default: return String(localized: "e2ee.role.member", bundle: .lody)
    }
  }

  public static func classifyAuditFailure(_ error: Error) -> E2EELedgerAuditState {
    let raw = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
    return classifyAuditFailureCode(raw)
  }

  public static func classifyAuditFailureCode(_ code: String) -> E2EELedgerAuditState {
    let lower = code.lowercased()
    if lower.contains("e2ee_audit_endpoint_conflict")
      || lower.contains("e2ee_audit_cursor_conflict")
      || lower.contains("e2ee_audit_state_conflict")
      || lower.contains("e2ee_audit_upgrade_required")
      || lower.contains("e2ee_audit_empty_page")
      || lower.contains("e2ee_audit_verify_failed")
      || lower.contains("e2ee_history_")
    {
      return .mismatch(code: code.isEmpty ? "e2ee_audit_verify_failed" : code)
    }
    if lower.contains("network")
      || lower.contains("offline")
      || lower.contains("timeout")
      || lower.contains("unavailable")
      || lower.contains("e2ee_audit_fetch_failed")
    {
      return .networkFailed
    }
    return .failed(code: code.isEmpty ? "unknown" : code)
  }

  public static func fieldDisplayValue(for field: RuntimeContract.E2eeLedgerHistoryRecordField) -> String {
    if !field.value.isEmpty {
      return field.value
    }
    if field.key == "expiresAt" {
      return String(localized: "e2ee.history.noExpiry", bundle: .lody)
    }
    return "—"
  }

  public static func fieldDisplayName(_ key: String) -> String {
    switch key {
    case "signer": return String(localized: "e2ee.history.field.signer", bundle: .lody)
    case "previousHash": return String(localized: "e2ee.history.field.previousHash", bundle: .lody)
    case "userId": return String(localized: "e2ee.history.field.userId", bundle: .lody)
    case "membershipId": return String(localized: "e2ee.history.field.membershipId", bundle: .lody)
    case "deviceId": return String(localized: "e2ee.history.field.deviceId", bundle: .lody)
    case "target": return String(localized: "e2ee.history.field.target", bundle: .lody)
    case "epoch": return String(localized: "e2ee.history.field.epoch", bundle: .lody)
    case "commitment": return String(localized: "e2ee.history.field.commitment", bundle: .lody)
    case "epochCommitment": return String(localized: "e2ee.history.field.epochCommitment", bundle: .lody)
    case "role": return String(localized: "e2ee.history.field.role", bundle: .lody)
    case "kind": return String(localized: "e2ee.history.field.kind", bundle: .lody)
    case "parentPosition": return String(localized: "e2ee.history.field.parentPosition", bundle: .lody)
    case "stateDigest": return String(localized: "e2ee.history.field.stateDigest", bundle: .lody)
    case "machineId": return String(localized: "e2ee.history.field.machineId", bundle: .lody)
    default: return key
    }
  }
}
