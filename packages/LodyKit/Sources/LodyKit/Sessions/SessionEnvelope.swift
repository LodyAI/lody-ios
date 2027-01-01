import Foundation
import LodyCore

struct SessionBrowserPreview: Equatable, Sendable {
  var label: String
  var active: Bool
}

struct SessionLiveStatus: Equatable, Sendable {
  var type: String
  var stage: String?
  var detail: String?
  var phase: String?
  var activity: String?

  static func parse(_ raw: Any?) -> SessionLiveStatus? {
    guard let dict = raw as? [String: Any],
          let type = dict["type"] as? String, !type.isEmpty else { return nil }
    let stage = (dict["stage"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    let detail = (dict["detail"] as? String).flatMap {
      let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
      return trimmed.isEmpty ? nil : trimmed
    }
    let phase = (dict["phase"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    let activity = (dict["activity"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    return SessionLiveStatus(type: type, stage: stage, detail: detail, phase: phase, activity: activity)
  }
}

enum SessionLiveStatusLabel {
  private static let projectPrepPrefix = "lody-project-prep:"

  static func text(for status: SessionLiveStatus?) -> String? {
    guard let status else { return nil }
    switch status.type {
    case "initializing":
      switch status.stage {
      case "git-clone":
        if let prep = projectPrepText(status.detail) { return prep }
        switch status.detail {
        case "Preparing worktree":
          return String(localized: "native.chat.liveStatus.preparingWorktree", bundle: .lody)
        case "Running worktree setup":
          return String(localized: "native.chat.liveStatus.worktreeSetup", bundle: .lody)
        default:
          return String(localized: "native.chat.liveStatus.cloningRepo", bundle: .lody)
        }
      case "managed-runtime":
        if let detail = status.detail, !detail.isEmpty { return detail }
        return String(localized: "native.chat.liveStatus.preparingRuntime", bundle: .lody)
      case "resuming":
        if status.detail == "Resolving agent runtime" {
          return String(localized: "native.chat.liveStatus.preparingRuntime", bundle: .lody)
        }
        return String(localized: "native.chat.liveStatus.resuming", bundle: .lody)
      case "acp":
        switch status.detail {
        case "Resolving agent runtime":
          return String(localized: "native.chat.liveStatus.preparingRuntime", bundle: .lody)
        case "Negotiating ACP capabilities":
          return String(localized: "native.chat.liveStatus.connectingAgent", bundle: .lody)
        case "Creating ACP session":
          return String(localized: "native.chat.liveStatus.creatingAgentSession", bundle: .lody)
        default:
          return String(localized: "native.chat.liveStatus.startingAgent", bundle: .lody)
        }
      default:
        if status.detail == "Resolving Git identity" {
          return String(localized: "native.chat.liveStatus.gitIdentity", bundle: .lody)
        }
        return String(localized: "native.chat.liveStatus.initializing", bundle: .lody)
      }
    case "running":
      if status.phase == "finalizing" {
        return String(localized: "native.chat.liveStatus.finalizing", bundle: .lody)
      }
      if status.activity == "image_generation" {
        return String(localized: "native.chat.liveStatus.generatingImage", bundle: .lody)
      }
      return nil
    default:
      return nil
    }
  }

  private static func projectPrepText(_ detail: String?) -> String? {
    guard let detail, detail.hasPrefix(projectPrepPrefix) else { return nil }
    let payload = String(detail.dropFirst(projectPrepPrefix.count))
    guard let data = payload.data(using: .utf8),
          let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let step = dict["step"] as? String else { return nil }
    switch step {
    case "resolve":
      return String(localized: "native.chat.liveStatus.projectPrep.resolve", bundle: .lody)
    case "member":
      let done = (dict["done"] as? NSNumber)?.intValue ?? 0
      let total = (dict["total"] as? NSNumber)?.intValue ?? 0
      let path = dict["path"] as? String ?? ""
      return String.localizedStringWithFormat(
        String(localized: "native.chat.liveStatus.projectPrep.member", bundle: .lody),
        done, total, path
      )
    case "submodules":
      return String(localized: "native.chat.liveStatus.projectPrep.submodules", bundle: .lody)
    case "setup":
      let path = dict["path"] as? String ?? ""
      return String.localizedStringWithFormat(
        String(localized: "native.chat.liveStatus.projectPrep.setup", bundle: .lody),
        path
      )
    default:
      return nil
    }
  }
}

struct QueuedMessageItem: Equatable, Sendable {
  var cid: String
  var revision: String? = nil
  var id: String
  var task: String
  var displayText: String
  var editText: String
  var references: [ChatTextReference] = []
  var quotes: [QueuedMessageQuote] = []
  var attachments: [QueuedMessageAttachment] = []
  var userId: String?
  var userName: String?
  var timestamp: String?
  var paused = false
  var isEditing = false
  var editingStartedAt: Double?
  var steering = false
  var canSteer = true
  var runConfig: QueuedMessageRunConfig?

  /// A cached copy must decode completely. Live display can omit an
  /// unusable optional field without losing the other queue rows.
  struct Content: Decodable {
    let cid: String
    let id: String?
    let userId: String?
    let revision: String?
    let task: String?
    let displayText: String?
    let editText: String?
    let attachments: [QueuedMessageAttachment]?
    let references: [ChatTextReference]?
    let quotes: [QueuedMessageQuote]?

    var item: QueuedMessageItem {
      QueuedMessageItem(cid: cid, revision: revision, id: id.flatMap { $0.isEmpty ? nil : $0 } ?? cid,
                        task: task ?? "", displayText: displayText ?? task ?? "", editText: editText ?? task ?? "",
                        references: references ?? [], quotes: quotes ?? [], attachments: attachments ?? [], userId: userId)
    }
  }

  static func parseList(_ raw: Any?) -> [QueuedMessageItem] {
    guard let list = raw as? [[String: Any]] else { return [] }
    return list.compactMap { item in
      guard let cid = item["cid"] as? String, !cid.isEmpty else { return nil }
      func list<Element: Decodable>(_ key: String) -> [Element]? {
        guard let raw = item[key] as? [[String: Any]],
              let data = try? JSONSerialization.data(withJSONObject: raw) else { return nil }
        return try? JSONDecoder().decode([Element].self, from: data)
      }
      func nonempty(_ key: String) -> String? {
        (item[key] as? String).flatMap { $0.isEmpty ? nil : $0 }
      }
      var row = Content(
        cid: cid, id: nonempty("id"), userId: nonempty("userId"), revision: item["revision"] as? String,
        task: item["task"] as? String, displayText: item["displayText"] as? String, editText: item["editText"] as? String,
        attachments: list("attachments"), references: list("references"), quotes: list("quotes")
      ).item
      row.userName = nonempty("userName")
      row.timestamp = nonempty("timestamp")
      row.paused = item["paused"] as? Bool == true
      row.isEditing = item["isEditing"] as? Bool == true
      row.editingStartedAt = (item["editingStartedAt"] as? NSNumber)?.doubleValue
      row.steering = item["steering"] as? Bool == true
      row.canSteer = item["canSteer"] as? Bool != false
      row.runConfig = (item["runConfig"] as? [String: Any]).map(QueuedMessageRunConfig.init(json:))
      return row
    }
  }
}

struct SessionEnvelope: Sendable {
  var version: Int?
  var revision: Int?
  var status = ""
  var liveStatus: SessionLiveStatus?
  var overflow = false
  var sendReady: Bool?
  var controlReady: Bool?
  var entriesJSON = "[]"
  var queuedMessages: [QueuedMessageItem] = []
  var billableTurnCount: Int?
  var historyHasMore = false
  var historyLoading = false
  var composerJSON: String?
  var composerTurnKey: String?
  var usageJSON: String?
  var preview: SessionBrowserPreview?
  var transcript = SessionTranscriptFacts()

  static func prepare(_ json: String) -> SessionEnvelope? {
    guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else { return nil }
    var envelope = SessionEnvelope(
      version: (object["v"] as? NSNumber)?.intValue, revision: (object["revision"] as? NSNumber)?.intValue,
      status: object["status"] as? String ?? "", liveStatus: SessionLiveStatus.parse(object["liveStatus"]),
      overflow: object["overflow"] as? Bool == true
    )
    envelope.sendReady = object["sendReady"] as? Bool
    envelope.controlReady = object["controlReady"] as? Bool
    if let preview = object["preview"] as? [String: Any], let label = preview["label"] as? String {
      envelope.preview = SessionBrowserPreview(label: label, active: preview["active"] as? Bool == true)
    }
    if let usage = object["usage"] as? [String: Any], let data = try? JSONSerialization.data(withJSONObject: usage) {
      envelope.usageJSON = String(decoding: data, as: UTF8.self)
    }
    envelope.billableTurnCount = (object["billableTurnCount"] as? NSNumber)?.intValue
    envelope.historyHasMore = object["historyHasMore"] as? Bool == true
    envelope.historyLoading = object["historyLoading"] as? Bool == true
    if let composer = object["composer"] as? [String: Any], let data = try? JSONSerialization.data(withJSONObject: composer) {
      envelope.composerJSON = String(decoding: data, as: UTF8.self)
    }
    envelope.composerTurnKey = (object["composerTurnKey"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    envelope.queuedMessages = QueuedMessageItem.parseList(object["queuedMessages"])
    let queuedIds = Set(envelope.queuedMessages.map(\.id))
    guard let entries = object["entries"] as? [[String: Any]] else {
      envelope.transcript.queued = queuedIds
      return envelope
    }
    envelope.transcript = SessionTranscriptFacts(entries: entries, queuedIds: queuedIds)
    let augmented = entries.map { entry in entry.merging(["fileDiffs": changedFiles(entry)]) { _, new in new } }
    if let data = try? JSONSerialization.data(withJSONObject: augmented) {
      envelope.entriesJSON = String(decoding: data, as: UTF8.self)
    }
    return envelope
  }

  static func changedFiles(_ entry: [String: Any]) -> [[String: Any]] {
    func count(_ value: Any?) -> Int { (value as? NSNumber)?.intValue ?? 0 }
    var order: [String] = []
    var files: [String: [String: Any]] = [:]
    let diffs = entry["fileDiffs"] as? [[String: Any]] ?? []
    let recorded = Set(diffs.compactMap { $0["path"] as? String })
    for diff in diffs {
      guard let path = diff["path"] as? String else { continue }
      if files[path] == nil { order.append(path) }
      files[path] = ["path": path, "add": count(diff["add"]), "del": count(diff["del"]), "status": "M"]
    }
    for item in entry["items"] as? [[String: Any]] ?? [] {
      guard item["type"] as? String == "tool_call", let path = item["path"] as? String, !path.isEmpty else { continue }
      let kind = item["kind"] as? String ?? ""
      guard kind != "read", kind != "search", !recorded.contains(path) else { continue }
      let status = ["delete": "D", "write": "A"][kind] ?? "M"
      if var existing = files[path] {
        existing["add"] = count(existing["add"]) + count(item["added"])
        existing["del"] = count(existing["del"]) + count(item["removed"])
        if status == "D" { existing["status"] = "D" }
        files[path] = existing
      } else {
        order.append(path)
        files[path] = ["path": path, "add": count(item["added"]), "del": count(item["removed"]), "status": status]
      }
    }
    return order.compactMap { files[$0] }
  }

  func accepted(generation: Int, after cursor: (generation: Int, revision: Int)) -> Bool {
    guard version == 1, generation >= cursor.generation else { return false }
    if generation > cursor.generation { return revision != nil }
    return (revision ?? .min) > cursor.revision
  }
}

struct SessionItemTarget: Equatable, Sendable {
  var entryId: String
  var itemId: String
  var detail: String
}

struct SessionTranscriptFacts: Equatable, Sendable {
  /// User-turn statuses that hand ownership cleanly from the local Outbox to the live transcript
  /// (superset of `cloud-runtime` `SETTLED_USER_TURN_STATUSES`, adding `"seen"` and `"processing"`).
  static let settledUserStatuses: Set<String> = [
    "seen", "processing", "handled", "failed", "canceled", "completed", "done", "delivery_unknown",
  ]

  static let recoverable: Set<String> = [
    "acp_provider_overloaded", "acp_upstream_api_error", "acp_internal_error", "acp_unknown_error",
    "agent_disconnected", "agent_no_output", "acp_not_ready",
  ]

  var permission: SessionPermission?
  var permissionError: String?
  var entryIds: Set<String> = []
  var replied: Set<String> = []
  var settled: Set<String> = []
  var queued: Set<String> = []
  var delivered: Set<String> = []
  var ownedOutcomes: [String: SessionInputEvidence] = [:]
  var steerUnknown: Set<String> = []
  var pendingSteers: [String: OutboxRecord.SteerDelivery] = [:]
  var answered: Set<String> = []
  var unfinishedTurnId: String?
  /// The latest finished reply, which a Side Chat forks from.
  var finishedAssistantId: String?
  var conversational = false
  var proposedPlan: SessionItemTarget?
  var retryableError: SessionItemTarget?
  var editableUserId: String?
  var editEligibility = ""

  init() {}

  init(entries: [[String: Any]], queuedIds: Set<String> = []) {
    queued = queuedIds
    do { permission = try SessionPermission.first(in: entries) }
    catch { permissionError = error.localizedDescription }
    proposedPlan = Self.latestProposedPlan(entries)
    retryableError = Self.latestRetryableError(entries)
    let latest = entries.lastIndex { $0["role"] as? String == "user" && $0["status"] as? String != "queued" }
    let goal = entries.last { ($0["items"] as? [[String: Any]] ?? []).contains { $0["type"] as? String == "goal" } }
    if let latest {
      editableUserId = entries[latest]["id"] as? String
      let preceding = latest > 0 ? entries[latest - 1] : [:]
      editEligibility = [
        editableUserId ?? "", entries[latest]["status"] as? String ?? "", preceding["id"] as? String ?? "",
        "\(preceding["finished"] as? Bool ?? false)", goal?["id"] as? String ?? "", "\(goal?["rev"] ?? "")",
      ].joined(separator: ":")
    }
    var userIndices: [String: Int] = [:]
    for (index, entry) in entries.enumerated() where entry["role"] as? String == "user" {
      if let id = entry["id"] as? String { userIndices[id] = index }
    }
    var preceding: String?
    var highestAnsweredUserIndex = -1
    var highestUnlinkedAssistantIndex = -1
    for (index, entry) in entries.enumerated() {
      guard let id = entry["id"] as? String else { continue }
      entryIds.insert(id)
      if let delivery = entry["delivery"] as? String, !delivery.isEmpty { delivered.insert(id) }
      switch entry["role"] as? String {
      case "user":
        if entry["status"] as? String != "queued" {
          ownedOutcomes[id] = SessionInputEvidence(
            revision: entry["inputRevision"] as? String, user: entry["userId"] as? String,
            target: entry["inputTarget"] as? String, result: entry["inputResult"] as? String)
        }
        preceding = id
        conversational = true
        if let status = entry["status"] as? String {
          if status == "delivery_unknown" { steerUnknown.insert(id) }
          if status == "pending_apply" {
            pendingSteers[id] = (entry["delivery"] as? String).flatMap(OutboxRecord.SteerDelivery.init(rawValue:)) ?? .unknown
          }
          if status == "queued" {
            queued.insert(id)
          } else if Self.settledUserStatuses.contains(status) {
            settled.insert(id)
          }
        }
      case "assistant":
        conversational = true
        let explicitTarget = (entry["userTurnId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        if let explicitTarget {
          replied.insert(explicitTarget)
          answered.insert(explicitTarget)
          if let targetIndex = userIndices[explicitTarget] {
            highestAnsweredUserIndex = max(highestAnsweredUserIndex, targetIndex)
          }
        } else {
          if let preceding { replied.insert(preceding) }
          highestUnlinkedAssistantIndex = max(highestUnlinkedAssistantIndex, index)
        }
        if entry["finished"] as? Bool == true { finishedAssistantId = id }
        if entry["finished"] as? Bool == true || entry["endedAt"] is NSNumber {
          unfinishedTurnId = nil
        } else {
          unfinishedTurnId = id
        }
      default:
        break
      }
    }
    for (userId, index) in userIndices where index <= highestAnsweredUserIndex || index < highestUnlinkedAssistantIndex {
      answered.insert(userId)
    }
  }

  static func latestProposedPlan(_ entries: [[String: Any]]) -> SessionItemTarget? {
    for entry in entries.reversed() {
      // A subsequent user turn consumes the previous decision even after remount.
      if entry["role"] as? String == "user" { return nil }
      for item in (entry["items"] as? [[String: Any]] ?? []).reversed() {
        guard item["type"] as? String == "proposed_plan", let markdown = item["markdown"] as? String else { continue }
        guard item["status"] as? String == "completed", item["isLatest"] as? Bool == true,
              !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let entryId = entry["id"] as? String, let itemId = item["itemId"] as? String else { return nil }
        return SessionItemTarget(entryId: entryId, itemId: itemId, detail: item["turnId"] as? String ?? "")
      }
    }
    return nil
  }

  static func latestRetryableError(_ entries: [[String: Any]]) -> SessionItemTarget? {
    for entry in entries.reversed() {
      if entry["role"] as? String == "user" { return nil }
      for item in (entry["items"] as? [[String: Any]] ?? []).reversed() {
        guard item["type"] as? String == "system_notice", item["name"] as? String == "chat_failed" else { continue }
        let meta = item["meta"] as? [String: Any] ?? [:]
        let reason = meta["reason"] as? String ?? ""
        guard recoverable.contains(reason), meta["code"] as? String != "git_executable_not_found",
              let entryId = entry["id"] as? String, let itemId = item["itemId"] as? String else { return nil }
        return SessionItemTarget(entryId: entryId, itemId: itemId, detail: reason)
      }
    }
    return nil
  }
}
