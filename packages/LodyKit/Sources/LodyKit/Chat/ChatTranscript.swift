import CoreGraphics
import Foundation
import LodyCore

struct ChatFileDiff: Decodable, Equatable {
  let path: String
  let add: Int?
  let del: Int?
  let status: String?
}

struct ChatMessageAuthor: Decodable, Equatable {
  struct Role: Decodable, Equatable {
    let id: String
    let revision: Int
    let name: String
    let emoji: String
  }
  struct Model: Decodable, Equatable {
    let id: String
    let name: String?
    let displayName: String?
    let source: String
  }
  let kind: String
  let sessionId: String
  let turnId: String
  var agentConfigId: String? = nil
  var cliType: String? = nil
  var agentType: String? = nil
  var brandId: String? = nil
  let name: String
  var role: Role? = nil
  var model: Model? = nil
  var reasoningEffort: String? = nil
  var fastMode: Bool? = nil
  var planMode: Bool? = nil

  var displayName: String {
    if let roleName = role?.name.trimmingCharacters(in: .whitespacesAndNewlines), !roleName.isEmpty {
      return roleName
    }
    return name
  }

  var resolvedEmoji: String? {
    guard let role else { return nil }
    let trimmed = role.emoji.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return "\u{1FABC}" }
    return trimmed
  }

  var resolvedModelDisplayName: String? {
    guard let model else { return nil }
    if let displayName = model.displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !displayName.isEmpty {
      return displayName
    }
    if let rawName = model.name?.trimmingCharacters(in: .whitespacesAndNewlines), !rawName.isEmpty, rawName != model.id {
      return rawName
    }
    return model.id
  }
}

struct ChatEntry: Decodable, Equatable {
  struct ModelInfo: Decodable, Equatable {
    let modelId: String?
    let name: String?
    let thoughtLevel: String?

    var title: String {
      let name = self.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let model = name.isEmpty ? (modelId ?? "") : name
      return [model, thoughtLevel ?? ""]
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }.joined(separator: " · ")
    }
  }
  let id: String
  let role: String
  let status: String
  var finished: Bool
  let timestamp: String?
  let endedAt: Double?
  let startedAt: Double?
  var permissionWaitMs: Double? = nil
  var items: [ChatItem]
  let fileDiffs: [ChatFileDiff]?
  var inputConfig: ChatTurnInput? = nil
  var tokenUsage: ChatTurnUsage? = nil
  var modelInfo: ModelInfo? = nil
  var userTurnId: String? = nil
  /// A user turn's sender, for its avatar and name.
  var userId: String? = nil
  /// Frozen sender snapshot when an Agent or Role sent this user turn.
  var author: ChatMessageAuthor? = nil
  var executionId: String? = nil
  var executionFinished: Bool? = nil
  var steerCount: Int? = nil
  var delivery: String? = nil
  var delivered: Bool? = nil
  var holdOpen: Bool? = nil
  var canSteer: Bool? = nil
  var isRunning: Bool { role == "assistant" && !finished }
  var isQueued: Bool { role == "user" && status == "queued" }
  /// A later visible process settles earlier prose, even while the turn runs.
  var textTailID: String? {
    guard let item = items.last(where: {
      !$0.hidesFromTranscript && !($0.type == "system_notice" && $0.name == nil)
    }), item.type == "text" || item.type == "thought" else { return nil }
    return item.itemId
  }
}

extension ChatEntry {
  /// Web `PlanExitBlock`: a plan-approval card (ACP `switch_mode`) that carries its plan
  /// (Claude's `rawInput.plan`, Kimi's content) shows it as the turn's plan, directly above the
  /// decision, with the same surface as a `proposed_plan`. A turn that already renders its own
  /// `proposed_plan` (Codex, web `hasSeparatePlanItem`) keeps only that one, or the plan would
  /// print twice. Idempotent: the inserted plan is itself a `proposed_plan`.
  static func showingCarriedPlans(_ entries: [ChatEntry]) -> [ChatEntry] {
    entries.map { entry in
      guard entry.role == "assistant",
            entry.items.contains(where: { $0.carriedPlan != nil }),
            !entry.items.contains(where: { $0.type == "proposed_plan" && !$0.hidesFromTranscript }) else { return entry }
      var result = entry
      result.items = entry.items.flatMap { item -> [ChatItem] in
        guard let markdown = item.carriedPlan else { return [item] }
        var plan = item
        plan.itemId = ChatCarriedPlan.itemID(item.itemId)
        plan.type = "proposed_plan"
        plan.markdown = markdown
        plan.status = "completed"
        plan.isLatest = true
        plan.permission = nil
        plan.plan = nil
        return [plan, item]
      }
      return result
    }
  }
}

extension ChatItem {
  var carriedPlan: String? {
    guard type == "tool_call", kind == "switch_mode",
          let plan = plan?.trimmingCharacters(in: .whitespacesAndNewlines), !plan.isEmpty else { return nil }
    return plan
  }
}

struct ChatImage: Codable, Equatable {
  let id: String
  let fileName: String
  let storageSessionId: String?
  let width: Double?
  let height: Double?
  var encryption: RuntimeContract.E2eeAttachmentManifest? = nil
}

struct ChatMessageAttachment: Decodable, Equatable {
  let id: String
  let fileName: String
  var image: ChatImage? = nil
  var localURI: String? = nil
  var localID: String? = nil
  var storageSessionId: String? = nil
  var transport: String? = nil
  var sizeBytes: Int? = nil
  var mimeType: String? = nil
  var encryption: RuntimeContract.E2eeAttachmentManifest? = nil
}

struct ChatOperationCard: Decodable, Equatable {
  let id: String
  let kind: String
  let sessionId: String
  let label: String?
  let status: String
  let detail: String?
  let reply: String?
  var replyTruncated: Bool? = nil

  var statusLabel: String {
    let prefix = kind == "reply" ? "session.operation.reply." : "session.operation.status."
    return String(localized: String.LocalizationValue(prefix + status), bundle: .lody)
  }
  var opening: String {
    (detail ?? reply ?? "").split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
  }
}

struct ChatOperationPresentation: Decodable, Equatable {
  struct Notice: Decodable, Equatable {
    let kind: String
    let detail: String?
    let count: Int?
  }
  let cards: [ChatOperationCard]
  let notices: [Notice]

  func rows(entryID: String, itemID: String) -> [ChatRow] {
    let prefix = entryID + ":" + itemID
    var rows: [ChatRow] = []
    for (index, notice) in notices.enumerated() {
      var title = String(localized: String.LocalizationValue("session.operation." + notice.kind), bundle: .lody)
      if let count = notice.count { title = String.localizedStringWithFormat(title, count) }
      rows.append(ChatRow(id: prefix + ":notice:\(index)", entryID: entryID, kind: "operationNotice", text: title,
        itemID: itemID, detail: notice.detail ?? ""))
    }
    let created = cards.filter { $0.kind == "created" }
    if !created.isEmpty {
      rows.append(ChatRow(id: prefix + ":created", entryID: entryID, kind: "operationHeader",
        text: String.localizedStringWithFormat(String(localized: "session.operation.createdCount", bundle: .lody), created.count),
        itemID: itemID, actionable: created.count > 5))
    }
    for card in cards {
      rows.append(ChatRow(id: prefix + ":card:" + card.id, entryID: entryID, kind: "operationCard",
        text: card.label ?? "", itemID: itemID, actionable: true, operation: card, detail: card.opening))
    }
    return rows
  }

  /// Keep large creation groups compact without losing their rows from history.
  static func visible(_ rows: [ChatRow], expanded: Set<String>, titles: [String: String]) -> [ChatRow] {
    guard rows.contains(where: { $0.kind == "operationHeader" || $0.operation != nil }) else { return rows }
    var grouped: [ChatRow] = []
    var pending: [ChatRow] = []
    var groupForRow: [String: String] = [:]
    func flush() {
      guard var header = pending.first else { return }
      let cards = pending.filter { $0.operation != nil }
      let group = header.entryID + ":" + header.itemID
      header.text = String.localizedStringWithFormat(String(localized: "session.operation.createdCount", bundle: .lody), cards.count)
      header.actionable = cards.count > 5
      grouped.append(header)
      for card in cards { groupForRow[card.id] = group; grouped.append(card) }
      pending.removeAll()
    }
    for row in rows {
      if row.kind == "operationHeader" || row.operation?.kind == "created" { pending.append(row) }
      else { flush(); grouped.append(row) }
    }
    flush()
    var counts: [String: Int] = [:]
    return grouped.compactMap { source in
      var row = source
      let group = groupForRow[row.id] ?? (row.entryID + ":" + row.itemID)
      if row.kind == "operationHeader" { row.disclosed = expanded.contains(group) }
      if let card = row.operation {
        if card.kind == "created" {
          counts[group, default: 0] += 1
          if counts[group, default: 0] > 5 && !expanded.contains(group) { return nil }
        }
        row.text = titles[card.sessionId]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if row.text.isEmpty { row.text = card.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
        if row.text.isEmpty { row.text = String(localized: "session.operation.untitled", bundle: .lody) }
        row.actionable = titles[card.sessionId] != nil
      }
      return row
    }
  }
}

struct ChatItem: Decodable, Equatable {
  var references: [ChatTextReference]? = nil
  struct Permission: Decodable, Equatable {
    /// Lenient: a malformed option must not fail the whole transcript decode.
    struct Option: Decodable, Equatable { let optionId: String?; let name: String? }
    let requestId: String
    let pending: Bool
    var options: [Option]? = nil
    /// The option a settled request was answered with (runtime `chosenOptionId`).
    var chosenOptionId: String? = nil
    var withdrawn: Bool? = nil
  }
  struct Plan: Decodable, Equatable { let content: String; let status: String }
  struct NoticeMeta: Decodable, Equatable {
    struct SettledTarget: Decodable, Equatable {
      let sessionId: String?
      var title: String? = nil
      var settledAt: Double? = nil
      var deferred: Bool? = nil
    }
    struct SettledSource: Decodable, Equatable {
      let sessionId: String?
      var title: String? = nil
    }
    let reason: String?
    let code: String?
    let message: String?
    var source: String? = nil
    var sourceSessionId: String? = nil
    var sourceTitle: String? = nil
    var truncated: Bool? = nil
    var targets: [SettledTarget]? = nil
    var sourceSession: SettledSource? = nil
    var sourceTurnId: String? = nil
  }
  /// One command of a `worktree_script` with the tail of its output.
  struct ScriptStep: Decodable, Equatable { let command: String; let status: String; let output: String }
  var operation: ChatOperationPresentation? = nil
  var meta: NoticeMeta? = nil
  /// An Agent's Role or schedule proposal carried by a `system_notice` (web proposal notices).
  var proposal: ChatProposal? = nil
  var isChatFailure: Bool { type == "system_notice" && name == "chat_failed" }
  /// Web system rows (notices and worktree scripts) stand on their own; they never fold into work.
  var isNotice: Bool { (type == "system_notice" && name != nil) || type == "worktree_script" }
  var phase: String? = nil
  var steps: [ScriptStep]? = nil
  var itemId: String
  var type: String
  let name: String?
  var text: String?
  var copyText: String? = nil
  let kind: String?
  let title: String?
  var status: String?
  let path: String?
  let hasDetail: Bool?
  var permission: Permission?
  /// Plan text a plan-approval card (`switch_mode`) carries (runtime `planExitMarkdown`).
  var plan: String? = nil
  let entries: [Plan]?
  let description: String?
  let actor: String?
  var markdown: String? = nil
  var isLatest: Bool? = nil
  var lastToolName: String? = nil
  var summary: String? = nil
  var error: String? = nil
  var isBackgrounded: Bool? = nil
  var skipTranscript: Bool? = nil
  var processDurationMs: Int? = nil
  /// Web `isProcessStatusToolCall`: `context_compaction` reads as a one-line status, not a tool.
  var activityKind: String? = nil
  var isContextCompaction: Bool { type == "tool_call" && activityKind == "context_compaction" }
  var isProcess: Bool { operation == nil && proposal == nil && type != "text" && type != "proposed_plan" && !isAttachment && !isNotice && type != "subagent_task" }
  var hidesFromTranscript: Bool {
    if let operation { return operation.cards.isEmpty && operation.notices.isEmpty }
    if type == "thought" {
      return (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    if type == "proposed_plan" {
      return !["delta", "completed"].contains(status ?? "") || (markdown ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    return type == "subagent_task" && skipTranscript == true
  }
  var isLiveSubagent: Bool {
    type == "subagent_task" && skipTranscript != true && (status == "in_progress" || status == "pending")
  }
  let image: ChatImage?
  var file: ChatMessageAttachment? = nil
  var images: [ChatImage]? = nil
  var isImage: Bool { type == "image" || type == "image_group" }
  var isAttachment: Bool { isImage || type == "file" }
}

struct ChatRow: Equatable {
  let id: String
  let entryID: String
  var kind: String
  var text: String
  /// Portable expanded copy text when user references or quotes collapse in `text`.
  var copyText: String? = nil
  var references: [ChatTextReference] = []

  var copiedText: String { copyText ?? text }
  var errorMeta: ChatItem.NoticeMeta? = nil
  var errorRetry: ChatErrorRetryState? = nil
  /// The failure asks for agent sign-in and this session's agent can start it from here.
  var errorSignIn = false
  var planIsLatest = true
  var planPermissionItemID = ""
  var planDecision: ChatPlanDecisionState? = nil
  var symbol = ""
  var itemID = ""
  var processStartID = ""
  var actionable = false
  var running = false
  var attention = false
  var streaming = false
  var localImageURI: String? = nil
  var image: ChatImage? = nil
  /// An `imageStack` row: the consecutive images it fans together, each keeping its own
  /// single-image row id so the preview, sharing and zoom sources address it individually.
  var stack: [ChatImagePreviewItem] = []
  var file: ChatMessageAttachment? = nil
  var fileDiff: ChatFileDiff? = nil
  var fileDiffs: [ChatFileDiff] = []
  var attachments: [ChatMessageAttachment] = []
  var uploadProgress: [String: ChatAttachmentUploadProgress] = [:]
  var workDurationMs: Int? = nil
  var imageAsset = ""
  var subagent: ChatSubagentCard? = nil
  var operation: ChatOperationCard? = nil
  var proposal: ChatProposal? = nil
  /// The signed-in user may decide this proposal (a Role proposal binds its requester).
  var proposalDecidable = false
  var proposalState: ChatProposalState? = nil
  /// A `schedule_edit` proposal's live schedule (runtime `inspectProposal`); nil until read.
  var proposalInspection: RuntimeContract.InspectProposalResult? = nil
  var operationCurrent = false
  var operationPeers: [ChatOperationPeer] = []
  var operationCLIType: String? = nil
  var operationAgentType: String? = nil
  var detail = ""
  var treeChild = false
  var treeLast = false
  var treeDown = false
  /// `only` / `first` / `middle` / `last` for consecutive file rows in one group.
  var group = ""
  /// A "Worked for …" row whose folded work is open in place (its chevron points down).
  var disclosed = false
  /// A user turn's first row: its sender's user id (`ChatAuthors.unknownSender` when the turn
  /// predates the field or is a local send), when, and whether the agent picked it up
  /// (`seen` / `sent` / `queued` / `sending`), drawn above the bubble with the avatar beside it.
  var author = ""
  var authorImage = ""
  var authorName = ""
  var authorTime = ""
  var readState = ""
  var agentAuthor: ChatMessageAuthor? = nil
  var authorSourceNavigable = false
  var authorSourceTitle = ""
  /// Trailing in-conversation automation note (Auto delivery or continuation wait).
  var automationNote: ChatAutomationNoteItem? = nil
  /// Parsed `session_settled` notice payload before parent/child classification and merging.
  var settledPayload: ChatSettledPayload? = nil
  var settledPureEntry = false
  var settledCard: ChatSettledCard? = nil
  var settledNotice: ChatSettledNotice? = nil
}

private enum ISO8601Timestamp {
  private static let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
  private static let plain = Date.ISO8601FormatStyle()

  static func parse(_ value: String) -> Date? {
    (try? fractional.parse(value)) ?? (try? plain.parse(value))
  }
}

/// Formatting shared by user-turn headers and local sends.
enum ChatAuthors {
  /// Turns without a recorded sender: older history, and this device's own sends.
  static let unknownSender = "-"
  private struct TimeCacheKey: Hashable {
    let timestamp: String
    let dayBucket: Int
    let localeID: String
    let tzOffset: Int
  }
  private static let timeCache = LockedBoundedCache<TimeCacheKey, String>(limit: 512)

  static func time(_ timestamp: String?) -> String {
    guard let timestamp, !timestamp.isEmpty else { return "" }
    let now = Date()
    let calendar = Calendar.current
    let key = TimeCacheKey(
      timestamp: timestamp,
      dayBucket: Int(calendar.startOfDay(for: now).timeIntervalSince1970),
      localeID: Locale.current.identifier,
      tzOffset: calendar.timeZone.secondsFromGMT(for: now)
    )
    if let cached = timeCache.value(for: key) {
      return cached
    }
    guard let date = ISO8601Timestamp.parse(timestamp) else {
      return ""
    }
    let formatted: String
    if calendar.isDateInToday(date) {
      formatted = date.formatted(date: .omitted, time: .shortened)
    } else {
      formatted = date.formatted(.dateTime.month(.defaultDigits).day().hour().minute())
    }
    timeCache.set(formatted, for: key)
    return formatted
  }

  static func readState(_ status: String, delivered: Bool = false) -> String {
    if delivered && status != "queued" && status != "delivery_unknown" {
      return "seen"
    }
    switch status {
    // Execution outcomes acknowledge receipt even if the run failed or was canceled.
    case "seen", "processing", "handled", "failed", "canceled", "completed", "done": return "seen"
    case "queued": return "queued"
    default: return "sent"
    }
  }
}

enum ChatMetaTime {
  static let relativeDayLimit = 7
  /// Sane calendar range (0001-01-01 .. 9999-12-31 UTC) so malformed finite timestamps
  /// (e.g. `1e23`) never trap on `Int64` conversion or `Calendar.startOfDay`.
  private static let maxValidEpochSeconds: Int64 = 253_402_300_799
  private struct CacheKey: Hashable, Sendable {
    let endedSecond: Int64
    let currentDayStart: Int64
    let calendarID: Calendar.Identifier
    let tzOffset: Int
    let localeID: String
  }
  private static let cache = LockedBoundedCache<CacheKey, String>(limit: 512)

  private final class LockedRelativeFormatter: @unchecked Sendable {
    private let lock = NSLock()
    private let formatter: RelativeDateTimeFormatter

    init() {
      let formatter = RelativeDateTimeFormatter()
      formatter.unitsStyle = .full
      self.formatter = formatter
    }

    func string(days: Int) -> String {
      lock.withLock {
        formatter.localizedString(from: DateComponents(day: -days))
      }
    }
  }

  private static let relativeFormatter = LockedRelativeFormatter()

  static func label(_ endedAt: Double?, now: Double, calendar: Calendar = .current) -> String {
    guard let endedAt, endedAt.isFinite, endedAt > 0, now.isFinite else { return "" }
    guard let endedSecond = Int64(exactly: (endedAt / 1000).rounded(.towardZero)),
          let nowSecond = Int64(exactly: (now / 1000).rounded(.towardZero)),
          endedSecond > 0,
          endedSecond <= maxValidEpochSeconds,
          abs(nowSecond) <= maxValidEpochSeconds else {
      return ""
    }
    let ended = Date(timeIntervalSince1970: TimeInterval(endedSecond))
    let current = Date(timeIntervalSince1970: TimeInterval(nowSecond))
    let dayStartSeconds = calendar.startOfDay(for: current).timeIntervalSince1970.rounded(.towardZero)
    guard let currentDayStart = Int64(exactly: dayStartSeconds) else { return "" }
    let key = CacheKey(
      endedSecond: endedSecond,
      currentDayStart: currentDayStart,
      calendarID: calendar.identifier,
      tzOffset: calendar.timeZone.secondsFromGMT(for: current),
      localeID: (calendar.locale ?? Locale.current).identifier
    )
    if let cached = cache.value(for: key) {
      return cached
    }

    let formatted: String
    if calendar.isDate(ended, inSameDayAs: current) {
      formatted = ended.formatted(date: .omitted, time: .shortened)
    } else {
      let days = calendar.dateComponents(
        [.day], from: calendar.startOfDay(for: ended), to: calendar.startOfDay(for: current)
      ).day
      if let days, days >= 1, days < relativeDayLimit {
        formatted = relativeFormatter.string(days: days)
      } else {
        formatted = ended.formatted(date: .abbreviated, time: .omitted)
      }
    }
    cache.set(formatted, for: key)
    return formatted
  }
}

enum ChatWorkDuration {
  private static let hourUnit = String(localized: "native.chat.duration.hour", bundle: .lody)
  private static let minuteUnit = String(localized: "native.chat.duration.minute", bundle: .lody)
  private static let secondUnit = String(localized: "native.chat.duration.second", bundle: .lody)
  private static let workingForFormat = String(localized: "native.chat.transcript.status.workingFor", bundle: .lody)
  private static let workedForFormat = String(localized: "native.chat.transcript.status.workedFor", bundle: .lody)

  static func startMilliseconds(for entry: ChatEntry) -> Double? {
    let parsedTimestamp = entry.timestamp.flatMap(ISO8601Timestamp.parse)
    return parsedTimestamp.map { $0.timeIntervalSince1970 * 1000 } ?? entry.startedAt
  }

  static func milliseconds(for entry: ChatEntry, now: Double, startOverride: Double? = nil) -> Int? {
    let start = startOverride ?? startMilliseconds(for: entry)
    let end = entry.finished ? entry.endedAt : now
    guard let start, let end, start.isFinite, end.isFinite, end >= start,
          end - start <= Double(Int.max) else { return nil }
    var wait = 0.0
    if let written = entry.permissionWaitMs, written.isFinite, written > 0,
       written <= Double(Int.max)
    {
      wait = written
    }
    return Int(max(0, end - start - wait))
  }

  static func needsTimer(_ rows: [ChatRow]) -> Bool {
    rows.contains { $0.kind == "duration" && $0.running && $0.workDurationMs != nil }
  }

  static func format(
    _ milliseconds: Int,
    hour: String,
    minute: String,
    second: String
  ) -> String {
    guard milliseconds >= 0 else { return "" }
    let totalSeconds = milliseconds / 1000
    let hours = totalSeconds / 3600
    let minutes = totalSeconds % 3600 / 60
    let seconds = totalSeconds % 60
    if hours > 0 {
      return "\(hours)\(hour) \(pad2(minutes))\(minute) \(pad2(seconds))\(second)"
    }
    if minutes > 0 {
      return "\(minutes)\(minute) \(pad2(seconds))\(second)"
    }
    return "\(seconds)\(second)"
  }

  private static func pad2(_ value: Int) -> String {
    value < 10 ? "0\(value)" : String(value)
  }

  static func label(_ milliseconds: Int) -> String {
    format(
      milliseconds,
      hour: hourUnit,
      minute: minuteUnit,
      second: secondUnit
    )
  }

  static func title(_ milliseconds: Int, running: Bool) -> String {
    let template = running ? workingForFormat : workedForFormat
    return String.localizedStringWithFormat(template, label(milliseconds))
  }
}

/// Conversation stays readable on wide hosts; the scroll view itself stays full-bleed
/// so the vertical indicator remains on the screen edge.
enum ChatReadingColumn {
  static let maximumWidth: CGFloat = 800
  /// Web's mobile conversation inset.
  static let cellMargin: CGFloat = 16
  static let sectionTop: CGFloat = 4
  static let sectionBottom: CGFloat = 4

  static func columnWidth(in collectionWidth: CGFloat) -> CGFloat {
    min(max(1, collectionWidth), maximumWidth)
  }

  static func horizontalInset(in collectionWidth: CGFloat) -> CGFloat {
    (max(0, collectionWidth - columnWidth(in: collectionWidth)) / 2) + cellMargin
  }

  static func itemWidth(in collectionWidth: CGFloat) -> CGFloat {
    max(1, collectionWidth - horizontalInset(in: collectionWidth) * 2)
  }
}

enum ChatTranscriptPreviewMetrics {
  static let width: CGFloat = 320
  static let sectionInset: CGFloat = 16
  static let symbolGutter: CGFloat = 36

  static func itemWidth(collectionWidth: CGFloat) -> CGFloat {
    let width = collectionWidth > 1 ? collectionWidth : Self.width
    return max(1, width - sectionInset * 2)
  }

  static func textWidth(itemWidth: CGFloat, hasSymbol: Bool) -> CGFloat {
    if !hasSymbol { return itemWidth }
    return max(1, itemWidth - symbolGutter)
  }
}

/// Stable identities belong to the protocol, never to the streamed text.
struct ChatTranscript {
  /// Pure memo shared across value copies of `ChatTranscript` so repeated `rows()` projections
  /// skip settled turns. Invariant: every input that can change a finished turn's emitted rows
  /// MUST be part of `UserKey` or `AssistantKey`; never mutate cached rows in place.
  private final class FinishedEntryCache: @unchecked Sendable {
    struct UserKey: Equatable, Sendable {
      let entry: ChatEntry
      let replied: Bool
      let explicitReplied: Bool
      let dayBucket: Int64
    }
    struct UserValue: Sendable {
      let key: UserKey
      let rows: [ChatRow]
    }
    struct AssistantKey: Equatable, Sendable {
      let entry: ChatEntry
      let expandedWork: Bool
      let scopedExpandedThoughts: Set<String>
      let durationOwnerID: String
      let startMs: Double?
      let dayBucket: Int64
    }
    struct AssistantValue: Sendable {
      let key: AssistantKey
      let usedDurationOwner: Bool
      let rows: [ChatRow]
    }
    let users = LockedBoundedCache<String, UserValue>(limit: 512)
    let assistants = LockedBoundedCache<String, AssistantValue>(limit: 512)
  }

  var entries: [ChatEntry] = []
  /// Finished turns whose folded work the reader opened in place, by entry id.
  var expandedWork: Set<String> = []
  var expandedThoughts: Set<String> = []
  private let finishedCache = FinishedEntryCache()

  init(entries: [ChatEntry] = [], expandedWork: Set<String> = [], expandedThoughts: Set<String> = []) {
    self.entries = entries
    self.expandedWork = expandedWork
    self.expandedThoughts = expandedThoughts
  }

  func liveSubagentItems() -> [ChatItem] {
    entries.flatMap(\.items).filter(\.isLiveSubagent)
  }

  private struct CachedEnvelope: Decodable {
    let entries: [ChatEntry]?
  }

  static func previewRows(from cache: String) -> [ChatRow] {
    guard let data = cache.data(using: .utf8) else { return [] }
    if let envelope = try? JSONDecoder().decode(CachedEnvelope.self, from: data),
       let entries = envelope.entries {
      return ChatTranscript(entries: ChatEntry.showingCarriedPlans(entries)).rows(hasLivePrompt: false).filter { $0.kind != "meta" }
    }
    if let entries = try? JSONDecoder().decode([ChatEntry].self, from: data) {
      return ChatTranscript(entries: ChatEntry.showingCarriedPlans(entries)).rows(hasLivePrompt: false).filter { $0.kind != "meta" }
    }
    return []
  }

  /// The most recent visible tail of a conversation for context-menu peek previews.
  static func previewTailRows(from cache: String, limit: Int = 8) -> [ChatRow] {
    guard limit > 0 else { return [] }
    let visible = previewRows(from: cache).filter { row in
      if row.kind == "delivery" { return false }
      let text = [row.text, row.detail].joined().trimmingCharacters(in: .whitespacesAndNewlines)
      if !text.isEmpty { return true }
      return row.kind == "image" || row.kind == "imageStack" || row.kind == "file" || row.kind == "attachments"
    }
    guard visible.count > limit else { return visible }
    return Array(visible.suffix(limit))
  }

  /// Provider-proven continuation groups retain original row identities. Only
  /// the finished presentation moves user bubbles above the combined process.
  func rows(
    processEntryID: String = "",
    processStartID: String = "",
    now: Double = Date().timeIntervalSince1970 * 1000,
    turnStartedAt: [String: Double] = [:],
    hasLivePrompt: Bool = true
  ) -> [ChatRow] {
    if processStartID == "__tasks__" {
      return entries.flatMap { entry in
        entry.items.compactMap { item -> ChatRow? in
          guard item.type == "subagent_task", item.skipTranscript != true else { return nil }
          return ChatTranscript.subagentRow(entry: entry, item: item)
        }
      }
    }
    let hasExecutionGroups = entries.contains { $0.executionId != nil }
    let groups: [String: [ChatEntry]] = hasExecutionGroups
      ? Dictionary(grouping: entries.filter { $0.executionId != nil }, by: { $0.executionId! })
      : [:]
    if processStartID == "__execution__",
       let groupID = entries.first(where: { $0.id == processEntryID })?.executionId,
       let members = groups[groupID] {
      return executionProcess(members)
    }
    if !processEntryID.isEmpty {
      return entryRows(processEntryID: processEntryID, processStartID: processStartID, now: now, turnStartedAt: turnStartedAt,
        flatItems: processStartID == "__subagent__")
    }
    let liveID = hasLivePrompt ? entries.last(where: { $0.role == "assistant" })?.id : nil
    let flatOrdinary = entryRows(now: now, turnStartedAt: turnStartedAt, liveID: liveID)
    if !hasExecutionGroups && entries.allSatisfy({ $0.holdOpen != true }) {
      guard flatOrdinary.contains(where: { $0.subagent != nil }) else {
        return flatOrdinary
      }
      let ordinary = Dictionary(grouping: flatOrdinary, by: \.entryID)
      return entries.flatMap { ChatTranscript.hangSubagents(ordinary[$0.id] ?? []) }
    }
    let ordinary = Dictionary(grouping: flatOrdinary, by: \.entryID)
    var emitted = Set<String>()
    var usedDurationOwners = Set<String>()
    func recordDurationOwners(_ rows: [ChatRow]) {
      for row in rows where row.kind == "duration" && row.id.hasSuffix(":duration") {
        usedDurationOwners.insert(String(row.id.dropLast(":duration".count)))
      }
    }
    return entries.enumerated().flatMap { entryIndex, entry -> [ChatRow] in
      if let groupID = entry.executionId, let members = groups[groupID],
         let tail = members.last(where: { $0.role == "assistant" }),
         tail.executionFinished == true, members.filter({ $0.role == "assistant" }).allSatisfy(\.finished), !executionResultIDs(tail).isEmpty {
        guard emitted.insert(groupID).inserted else { return [] }
        let users = members.filter { $0.role == "user" && $0.id == groupID }.flatMap {
          ChatTranscript(entries: [$0]).entryRows(now: now)
        }
        let process = executionProcess(members)
        var result = users
        if !process.isEmpty {
          result.append(ChatRow(id: groupID + ":execution", entryID: tail.id, kind: "summary",
            text: String.localizedStringWithFormat(String(localized: "native.chat.transcript.execution", bundle: .lody), String(describing: String(tail.steerCount ?? 0))),
            symbol: "", processStartID: "__execution__", actionable: true))
        }
        result += members.filter { $0.role == "assistant" }.flatMap {
          ChatTranscript(entries: [$0]).entryRows(processEntryID: $0.id, flatItems: true).filter { $0.kind == "proposed_plan" }
        }
        let ids = executionResultIDs(tail)
        result += ChatTranscript(entries: [tail]).entryRows(processEntryID: tail.id, flatItems: true).filter { ids.contains($0.itemID) }
        result += ChatTranscript(entries: [tail]).entryRows(now: now).filter { ["meta", "changesHeader", "changes"].contains($0.kind) }
        return result
      }
      // Preserve existing duration attribution for ordinary conversation rows.
      if entry.executionId == nil && entry.holdOpen != true {
        let rows = ChatTranscript.hangSubagents(ordinary[entry.id] ?? [])
        recordDurationOwners(rows)
        return rows
      }
      var visible = entry
      visible.finished = false
      var result = ChatTranscript(entries: [visible], expandedThoughts: expandedThoughts).entryRows(
        now: now,
        turnStartedAt: turnStartedAt,
        reservedDurationOwners: usedDurationOwners,
        entryIndexOffset: entryIndex,
        liveID: liveID
      )
      if entry.finished && !visible.finished {
        result.removeAll { $0.kind == "duration" }
        for index in result.indices {
          result[index].streaming = false
          result[index].running = false
        }
      }
      recordDurationOwners(result)
      return ChatTranscript.hangSubagents(result)
    }
  }

  private func executionResultIDs(_ entry: ChatEntry) -> Set<String> {
    var result = Set<String>()
    for item in entry.items.reversed() {
      if item.isAttachment || (item.type == "text" && !(item.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
        result.insert(item.itemId)
      } else { break }
    }
    return result
  }

  private func executionProcess(_ members: [ChatEntry]) -> [ChatRow] {
    let assistants = members.filter { $0.role == "assistant" }
    guard let tail = assistants.last else { return [] }
    let resultIDs = executionResultIDs(tail)
    return members.flatMap { entry -> [ChatRow] in
      if entry.role == "user" {
        // The execution ID identifies the initial prompt. Later user messages
        // are guides and belong at their original position in the process.
        guard entry.id != entry.executionId else { return [] }
        return ChatTranscript(entries: [entry]).entryRows()
      }
      return ChatTranscript(entries: [entry]).entryRows(processEntryID: entry.id, flatItems: true).filter {
        $0.kind != "proposed_plan" && (entry.id != tail.id || !resultIDs.contains($0.itemID))
      }
    }
  }

  private func scopedExpandedThoughts(for entryID: String) -> Set<String> {
    guard !expandedThoughts.isEmpty else { return [] }
    let base = entryID + ":process"
    let prefix = base + ":"
    var scoped: Set<String> = []
    for id in expandedThoughts where id == base || id.hasPrefix(prefix) {
      scoped.insert(id)
    }
    return scoped
  }

  private static func resolveDurationOwner(
    for entry: ChatEntry,
    at entryIndex: Int,
    in entries: [ChatEntry],
    userByID: [String: ChatEntry],
    turnStartedAt: [String: Double],
    usedDurationIDs: Set<String>,
    entryIndexOffset: Int
  ) -> (ownerID: String, startMs: Double?) {
    let explicitUserTurnID = entry.userTurnId.flatMap { $0.isEmpty ? nil : $0 }
    let turn: ChatEntry?
    if let userTurnID = explicitUserTurnID {
      // A reply may arrive before its input; never borrow a neighboring turn's clock.
      turn = userByID[userTurnID]
    } else if let userIndex = entries[..<entryIndex].lastIndex(where: { $0.role == "user" }),
              !entries[(userIndex + 1)..<entryIndex].contains(where: { $0.role == "assistant" }) {
      // Only the first unlinked assistant entry after a user turn inherits that turn's clock;
      // later autonomous/goal turns measure from their own entry clock and keep a unique row id.
      turn = entries[userIndex]
    } else {
      turn = nil
    }
    let candidateTurnID = explicitUserTurnID ?? turn?.id ?? entry.id
    if !usedDurationIDs.contains(candidateTurnID) {
      return (candidateTurnID, turnStartedAt[candidateTurnID] ?? turn.flatMap(ChatWorkDuration.startMilliseconds))
    }
    // A second assistant entry sharing the same userTurnId keeps a unique row/section id
    // and measures from its own clock instead of colliding with the first reply.
    let globalIndex = entryIndex + entryIndexOffset
    let ownerID = usedDurationIDs.contains(entry.id) ? "\(entry.id):\(globalIndex)" : entry.id
    return (ownerID, turnStartedAt[entry.id])
  }

  private func entryRows(
    processEntryID: String = "",
    processStartID: String = "",
    now: Double = Date().timeIntervalSince1970 * 1000,
    turnStartedAt: [String: Double] = [:],
    flatItems: Bool = false,
    reservedDurationOwners: Set<String> = [],
    entryIndexOffset: Int = 0,
    liveID: String? = nil
  ) -> [ChatRow] {
    var explicitRepliedIDs: Set<String> = []
    var repliedIDs: Set<String> = []
    var userByID: [String: ChatEntry] = [:]
    userByID.reserveCapacity(entries.count / 2 + 1)
    var precedingUserID: String?
    for item in entries {
      if item.role == "user" {
        precedingUserID = item.id
        if userByID[item.id] == nil {
          userByID[item.id] = item
        }
      } else if item.role == "assistant" {
        if let target = item.userTurnId, !target.isEmpty {
          explicitRepliedIDs.insert(target)
          repliedIDs.insert(target)
        } else if let precedingUserID {
          repliedIDs.insert(precedingUserID)
        }
      }
    }
    let processOnly = !processEntryID.isEmpty
    let dayBucket: Int64
    if !processOnly, now.isFinite,
       let nowSec = Int64(exactly: (now / 1000).rounded(.towardZero)),
       abs(nowSec) <= 253_402_300_799,
       let bucket = Int64(exactly: Calendar.current.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(nowSec))).timeIntervalSince1970.rounded(.towardZero)) {
      dayBucket = bucket
    } else {
      dayBucket = 0
    }
    var usedDurationIDs = reservedDurationOwners
    return entries.enumerated().flatMap { entryIndex, source -> [ChatRow] in
      if processOnly && source.id != processEntryID { return [] }
      let isCacheable = !processOnly && source.finished && source.executionId == nil && source.holdOpen != true
      let userCacheKey: FinishedEntryCache.UserKey?
      if isCacheable && source.role == "user" {
        if source.isQueued { return [] }
        let key = FinishedEntryCache.UserKey(
          entry: source,
          replied: repliedIDs.contains(source.id),
          explicitReplied: explicitRepliedIDs.contains(source.id),
          dayBucket: dayBucket
        )
        if let hit = finishedCache.users.value(for: source.id), hit.key == key {
          return hit.rows
        }
        userCacheKey = key
      } else {
        userCacheKey = nil
      }
      let durationInfo: (ownerID: String, startMs: Double?)?
      if source.role == "assistant", !processOnly, source.finished || (source.id == liveID && source.endedAt == nil) {
        durationInfo = Self.resolveDurationOwner(
          for: source,
          at: entryIndex,
          in: entries,
          userByID: userByID,
          turnStartedAt: turnStartedAt,
          usedDurationIDs: usedDurationIDs,
          entryIndexOffset: entryIndexOffset
        )
      } else {
        durationInfo = nil
      }
      let assistantCacheKey: FinishedEntryCache.AssistantKey?
      if isCacheable && source.role == "assistant", let durationInfo {
        let key = FinishedEntryCache.AssistantKey(
          entry: source,
          expandedWork: expandedWork.contains(source.id),
          scopedExpandedThoughts: scopedExpandedThoughts(for: source.id),
          durationOwnerID: durationInfo.ownerID,
          startMs: durationInfo.startMs,
          dayBucket: dayBucket
        )
        if let hit = finishedCache.assistants.value(for: source.id), hit.key == key {
          if hit.usedDurationOwner { usedDurationIDs.insert(durationInfo.ownerID) }
          return hit.rows
        }
        assistantCacheKey = key
      } else {
        assistantCacheKey = nil
      }
      var entry = source
      // Older cached projections omitted notice names; these placeholders are not part of the conversation.
      entry.items.removeAll { $0.hidesFromTranscript || ($0.type == "system_notice" && $0.name == nil) }
      if entry.role == "user" {
        if processOnly || entry.isQueued { return [] }
        var result: [ChatRow] = []
        let attachments = entry.items.compactMap { item -> ChatMessageAttachment? in
          if let image = item.image, item.type == "image" {
            return ChatMessageAttachment(
              id: image.id,
              fileName: image.fileName,
              image: image,
              storageSessionId: image.storageSessionId,
              encryption: image.encryption
            )
          }
          return item.type == "file" ? item.file : nil
        }
        if !attachments.isEmpty {
          result.append(ChatRow(id: entry.id + ":user", entryID: entry.id, kind: "attachments", text: "", attachments: attachments))
        }
        var text = ""
        var copyText = ""
        var hasDistinctCopyText = false
        var references: [ChatTextReference] = []
        for item in entry.items where item.type == "text" {
          guard let value = item.text else { continue }
          if !text.isEmpty {
            text += "\n\n"
            copyText += "\n\n"
          }
          let offset = (text as NSString).length
          references += (item.references ?? []).map { reference in
            var shifted = reference
            shifted.start += offset; shifted.end += offset
            return shifted
          }
          text += value
          let itemCopy = item.copyText ?? ChatReferenceCopy.reconstruct(text: value, references: item.references ?? [])
          if itemCopy != value { hasDistinctCopyText = true }
          copyText += itemCopy
        }
        if !text.isEmpty {
          result.append(ChatRow(
            id: entry.id + (result.isEmpty ? ":user" : ":user-text"),
            entryID: entry.id,
            kind: "user",
            text: text,
            copyText: hasDistinctCopyText ? copyText : nil,
            references: references
          ))
        }
        // The turn's first row (its attachments, else its bubble) carries its sender, time and
        // read state (web's header), so attachments read as part of the message.
        if !result.isEmpty {
          if let agentAuthor = entry.author, agentAuthor.kind == "agent" {
            result[0].agentAuthor = agentAuthor
            result[0].author = "agent:" + agentAuthor.sessionId + ":" + agentAuthor.turnId
            result[0].authorName = agentAuthor.displayName
          } else {
            result[0].author = entry.userId ?? ChatAuthors.unknownSender
          }
          result[0].authorTime = ChatAuthors.time(entry.timestamp)
          let delivered = entry.delivered == true
            || entry.delivery == "accepted"
            || (entry.status == "pending" && repliedIDs.contains(entry.id))
            || (entry.status == "pending_apply" && explicitRepliedIDs.contains(entry.id))
          result[0].readState = ChatAuthors.readState(entry.status, delivered: delivered)
        }
        if let delivery = entry.delivery, delivery != "accepted" {
          let key = "native.chat.message.guide." + delivery
          result.append(ChatRow(id: entry.id + ":delivery", entryID: entry.id, kind: "delivery",
            text: String(localized: String.LocalizationValue(key), bundle: .lody), attention: delivery == "rejected" || delivery == "unknown"))
        }
        if let userCacheKey {
          finishedCache.users.set(.init(key: userCacheKey, rows: result), for: source.id)
        }
        return result
      }
      let answer = ChatTranscript.answerRun(entry.items)
      // Web folds a finished turn only when something answers it below the fold; a cancelled or
      // tool-only turn stays expanded.
      let folds = entry.finished && entry.items.indices.contains { index in
        answer.contains(index) || entry.items[index].type == "proposed_plan" || entry.items[index].isAttachment || entry.items[index].isChatFailure
      }
      var visible: [Int] = []
      var groups: [Int: [Int]] = [:]
      var inlineGroups = Set<Int>()
      if entry.role != "assistant" {
        if processOnly { return [] }
        visible = Array(entry.items.indices)
      } else if processOnly {
        func hiddenThink(_ item: ChatItem) -> Bool { item.type == "tool_call" && item.kind == "think" }
        if flatItems {
          visible = entry.items.indices.filter { !entry.items[$0].hidesFromTranscript && !hiddenThink(entry.items[$0]) }
        } else if !processStartID.isEmpty, let start = entry.items.firstIndex(where: { $0.itemId == processStartID }) {
          let toolGroup = entry.items[start].type == "tool_call"
          let end = entry.items.indices.dropFirst(start + 1).first {
            let item = entry.items[$0]
            if toolGroup { return item.type != "tool_call" || item.kind == "switch_mode" || item.isContextCompaction }
            return item.type == "text" || item.type == "proposed_plan" || item.isAttachment
          } ?? entry.items.endIndex
          visible = Array(start..<end).filter {
            entry.items[$0].type != "proposed_plan" && !entry.items[$0].isAttachment && !entry.items[$0].isNotice
              && !entry.items[$0].hidesFromTranscript && !hiddenThink(entry.items[$0])
          }
        } else {
          visible = entry.items.indices.filter {
            !answer.contains($0) && entry.items[$0].type != "proposed_plan" && !entry.items[$0].isAttachment
              && !entry.items[$0].isNotice && !entry.items[$0].hidesFromTranscript && !hiddenThink(entry.items[$0])
          }
        }
      } else if folds && !expandedWork.contains(entry.id) {
        let process = entry.items.indices.filter {
          let item = entry.items[$0]
          return !answer.contains($0) && item.type != "proposed_plan" && !item.isAttachment && !item.isNotice
            && item.type != "subagent_task" && item.operation == nil
            && !(item.type == "tool_call" && item.kind == "think")
        }
        if let first = process.first { groups[first] = process }
        visible = process.first.map { [$0] } ?? []
        visible.append(contentsOf: answer)
        visible.append(contentsOf: entry.items.indices.filter {
          entry.items[$0].type == "proposed_plan" || entry.items[$0].isAttachment || entry.items[$0].isNotice
            || entry.items[$0].operation != nil || (entry.items[$0].type == "subagent_task" && !entry.items[$0].hidesFromTranscript)
        })
        visible.sort()
      } else {
        // Prose and standalone cards split activity. A thought/tool transition does not.
        var start: Int?
        for index in entry.items.indices {
          let item = entry.items[index]
          if item.hidesFromTranscript || (item.type == "tool_call" && item.kind == "think") { continue }
          if item.type == "thought" || (item.type == "tool_call" && item.kind != "switch_mode" && !item.isContextCompaction) {
            let first = start ?? index
            groups[first, default: []].append(index)
            if item.type == "thought" { inlineGroups.insert(first) }
            if start != nil { continue }
            start = first
          } else {
            start = nil
          }
          visible.append(index)
        }
      }
      let firstGroup = groups.keys.min()
      func groupID(_ index: Int) -> String {
        entry.id + ":process" + (index == firstGroup ? "" : ":" + entry.items[index].itemId)
      }
      let collapsedWork = folds && !expandedWork.contains(entry.id)
      // Reuse the normal item renderer so inline tools keep their details and permission actions.
      if !expandedThoughts.isEmpty && !inlineGroups.isEmpty {
        visible = visible.flatMap { index -> [Int] in
          if inlineGroups.contains(index), expandedThoughts.contains(groupID(index)), let indices = groups[index] {
            return indices
          }
          return [index]
        }
      }
      var result: [ChatRow] = []
      var absorbed: Int?
      let visibleTailIndex = entry.items.indices.last {
        let item = entry.items[$0]
        return !item.hidesFromTranscript && !(item.type == "tool_call" && item.kind == "think")
      }
      let liveAssistant = entry.isRunning && (processOnly || entry.id == liveID) && entry.endedAt == nil
      let streamingTextTailID = liveAssistant ? entry.textTailID : nil
      if entry.role == "assistant", !processOnly, let durationInfo {
        let durationOwnerID = durationInfo.ownerID
        if let duration = ChatWorkDuration.milliseconds(for: entry, now: now, startOverride: durationInfo.startMs) {
          usedDurationIDs.insert(durationOwnerID)
          var row = ChatRow(
            id: durationOwnerID + ":duration",
            entryID: entry.id,
            kind: "duration",
            text: ChatWorkDuration.title(duration, running: liveAssistant),
            running: liveAssistant,
            workDurationMs: duration
          )
          if folds {
            // "Worked for …" opens its folded work in place, below itself.
            row.actionable = true
            row.processStartID = "__work__"
            row.disclosed = expandedWork.contains(entry.id)
            // Only the collapsed whole-turn placeholder belongs to the duration row.
            // Expanded tool groups stay after their preceding prose and open their own calls.
            if !row.disclosed { absorbed = groups.keys.min() }
          } else if !entry.finished, entry.holdOpen != true, entry.executionId == nil,
                    let first = visible.first(where: { entry.items[$0].type != "subagent_task" }),
                    let indices = groups[first], !inlineGroups.contains(first) {
            let process = indices.map { entry.items[$0] }
            let live = liveAssistant && indices.last == visibleTailIndex
            row.detail = ChatProcessSummary.title(items: process, running: live)
            row.actionable = true
            row.processStartID = entry.items[first].itemId
            absorbed = first
          }
          result.append(row)
        }
      }
      for index in visible {
        if let indices = groups[index] {
          if index == absorbed { continue }
          let process = indices.map { entry.items[$0] }
          let needsPermission = process.contains { $0.permission?.pending == true }
          let running = liveAssistant && indices.last == visibleTailIndex
          // Only a step waiting on the person flags the summary; a failed command needs no special
          // treatment (its own row says it failed).
          let attention = needsPermission
          // Desktop uses the tool counts alone when the group also contains thoughts.
          let mixed = inlineGroups.contains(index) && process.contains { $0.type == "tool_call" }
          var title = ChatProcessSummary.title(items: process, running: running, includesThought: !mixed)
          if !running, !folds, let duration = process.first?.processDurationMs {
            let summary = ChatProcessSummary.title(items: process, running: false, includesThought: false)
            title = ChatWorkDuration.title(duration, running: false)
            if !summary.isEmpty { title += " · " + summary }
          }
          let startID = collapsedWork ? "" : entry.items[index].itemId
          var groupRow = ChatRow(id: groupID(index), entryID: entry.id, kind: "summary",
            text: title,
            symbol: ChatProcessSummary.mark(attention: attention),
            processStartID: inlineGroups.contains(index) ? "__thought__" : startID,
            actionable: true, running: running, attention: attention)
          groupRow.disclosed = inlineGroups.contains(index) && expandedThoughts.contains(groupRow.id)
          result.append(groupRow)
          if !groupRow.disclosed { continue }
        }
        let item = entry.items[index]
        if let operation = item.operation {
          result += operation.rows(entryID: entry.id, itemID: item.itemId)
          continue
        }
        if item.isImage {
          let images = item.type == "image" ? item.image.map { [$0] } ?? [] : item.images ?? []
          for (imageIndex, image) in images.enumerated() {
            result.append(ChatRow(id: entry.id + ":" + item.itemId + ":image:\(imageIndex)",
              entryID: entry.id, kind: "image", text: "", itemID: item.itemId, image: image))
          }
          continue
        }
        let attention = item.permission?.pending == true
        var row = ChatRow(id: entry.id + ":" + item.itemId, entryID: entry.id,
          kind: item.type, text: item.text ?? "", itemID: item.itemId,
          running: liveAssistant && item.status == "in_progress", attention: attention,
          streaming: streamingTextTailID != nil && item.itemId == streamingTextTailID)
        switch item.type {
        case "system_notice" where item.proposal != nil:
          row.kind = "proposal"
          row.proposal = item.proposal
          row.text = item.proposal?.headline ?? ""
          row.actionable = false
        case "system_notice" where item.isChatFailure:
          row.kind = "chat_failed"
          row.text = ChatFailure.title(item.meta)
          row.symbol = "exclamationmark.circle"
          row.attention = true
          row.errorMeta = item.meta
          row.actionable = false
        case "system_notice" where item.name == "agent_warning":
          // Web `AgentWarningNoticeView`: nothing without a message; the label names the Lody path.
          guard let warning = ChatNotice.warning(item.meta) else { continue }
          row.kind = "agent_warning"
          row.text = warning.label
          row.detail = warning.summary
          row.errorMeta = item.meta
          row.actionable = false
        case "system_notice" where item.name == "session_fork_origin":
          guard let title = item.meta?.sourceTitle, let source = item.meta?.sourceSessionId, !source.isEmpty else { continue }
          row.kind = "notice"
          row.symbol = "arrow.triangle.branch"
          row.text = String.localizedStringWithFormat(String(localized: "native.chat.notice.forkOrigin", bundle: .lody), title)
          row.actionable = true
        case "system_notice" where item.name == "resume_from_external_chat_history":
          row.kind = "notice"
          row.symbol = "clock.arrow.circlepath"
          row.text = String(localized: "native.chat.notice.resumeHistory", bundle: .lody)
          if item.meta?.truncated == true { row.text += " " + String(localized: "native.chat.notice.resumeHistoryTruncated", bundle: .lody) }
          row.actionable = false
        case "system_notice" where item.name == "session_settled":
          guard let payload = ChatSettledPayload.parse(item.meta) else { continue }
          row.kind = "session_settled"
          row.settledPayload = payload
          row.settledPureEntry = entry.items.allSatisfy { candidate in
            candidate.type == "system_notice" && candidate.name == "session_settled"
          }
          row.text = ChatSettledPresentation.fallbackSummary(payload)
          row.actionable = false
        case "system_notice":
          // Web renders no other notice (unknown names, `task_proposal`, malformed proposals).
          continue
        case "worktree_script":
          // Web `WorktreeScriptNoticeView`: the phase, live or failed; its commands open on tap.
          row.symbol = item.phase == "cleanup" ? "paintbrush" : "wrench.and.screwdriver"
          let phase = String(localized: String.LocalizationValue(item.phase == "cleanup" ? "native.chat.worktree.cleanup" : "native.chat.worktree.setup"), bundle: .lody)
          row.text = item.status == "failed"
            ? String.localizedStringWithFormat(String(localized: "native.chat.transcript.failed", bundle: .lody), phase)
            : phase
          row.running = item.status == "in_progress"
          row.attention = item.status == "failed"
          row.actionable = !(item.steps ?? []).isEmpty
        case "file":
          guard let file = item.file else { continue }
          row.file = file
          row.text = file.fileName
          row.symbol = "doc"
          row.actionable = true
        case "proposed_plan":
          row.text = item.markdown ?? ""
          row.streaming = item.status == "delta"
          row.planIsLatest = item.isLatest == true
          if row.planIsLatest {
            row.planPermissionItemID = entry.items.first {
              $0.type == "tool_call" && $0.kind == "switch_mode" && $0.permission?.pending == true
            }?.itemId ?? ""
          }
        case "text": break
        case "thought": row.symbol = processOnly ? "brain" : ""
        case "tool_call" where item.isContextCompaction:
          // Web `ToolCallBlock` compaction status: live while pending, then its outcome.
          let compacting = item.status == "pending" || item.status == "in_progress"
          let key: String
          if compacting { key = "native.chat.transcript.compacting" }
          else if item.status == "failed" { key = "native.chat.transcript.compactionFailed" }
          else { key = "native.chat.transcript.compacted" }
          row.text = String(localized: String.LocalizationValue(key), bundle: .lody)
          row.symbol = "arrow.down.right.and.arrow.up.left"
          row.running = liveAssistant && compacting
          row.actionable = false
        case "tool_call":
          row.symbol = ["read": "doc.text.magnifyingglass", "search": "magnifyingglass", "edit": "square.and.pencil",
            "write": "square.and.pencil", "execute": "terminal", "bash": "terminal", "fetch": "globe"][item.kind ?? ""] ?? "wrench.and.screwdriver"
          row.text = ChatTranscript.compactParentHops(item.title.flatMap { $0.isEmpty ? nil : $0 } ?? item.path ?? String(localized: "native.chat.transcript.tool", bundle: .lody))
          if item.permission?.pending == true { row.text = String.localizedStringWithFormat(String(localized: "native.chat.transcript.pending", bundle: .lody), String(describing: row.text)) }
          else if item.status == "failed" { row.text = String.localizedStringWithFormat(String(localized: "native.chat.transcript.failed", bundle: .lody), String(describing: row.text)) }
          // Web `PermissionRequestBlock`: an answered plan approval reads as the chosen option.
          if item.kind == "switch_mode", let permission = item.permission, !permission.pending, permission.withdrawn != true,
             let chosen = permission.chosenOptionId,
             let name = permission.options?.first(where: { $0.optionId == chosen })?.name?.trimmingCharacters(in: .whitespacesAndNewlines),
             !name.isEmpty {
            row.text = name
          }
          row.actionable = item.hasDetail == true || item.permission?.pending == true
        case "plan":
          row.text = (item.entries ?? []).map { planPrefix($0.status) + $0.content }.joined(separator: "\n")
        case "subagent_task":
          row = ChatTranscript.subagentRow(entry: entry, item: item)
        default:
          row.text = item.title ?? String(localized: "native.chat.transcript.event", bundle: .lody)
          row.symbol = "info.circle"
        }
        if !row.text.isEmpty { result.append(row) }
      }
      if entry.role == "assistant", entry.finished, !processOnly {
        // The turn's output card: one row for its changed files (the task row joins it in
        // `hangSubagents`); the view folds its bounded file list beneath this row.
        let files = (entry.fileDiffs ?? []).filter { !$0.path.isEmpty }
        if !files.isEmpty {
          let add = files.reduce(0) { $0 + ($1.add ?? 0) }
          let del = files.reduce(0) { $0 + ($1.del ?? 0) }
          var header = ChatRow(
            id: entry.id + ":changes", entryID: entry.id, kind: "changesHeader",
            text: String.localizedStringWithFormat(String(localized: "native.chat.transcript.fileCount", bundle: .lody), files.count),
            actionable: true,
            fileDiff: ChatFileDiff(path: "", add: add, del: del, status: nil)
          )
          header.group = "only"
          result.append(header)
        }
        // Time follows the actions; model and reasoning remain in turn information.
        let finishedAt = ChatMetaTime.label(entry.endedAt, now: now)
        if !finishedAt.isEmpty || entry.items.contains(where: { $0.type == "text" || $0.isImage }) {
          result.append(ChatRow(id: entry.id + ":meta", entryID: entry.id, kind: "meta", text: finishedAt))
        }
      }
      let stacked = Self.stackImages(result)
      if let assistantCacheKey {
        let usedDuration = usedDurationIDs.contains(assistantCacheKey.durationOwnerID)
        finishedCache.assistants.set(
          .init(key: assistantCacheKey, usedDurationOwner: usedDuration, rows: stacked),
          for: source.id
        )
      }
      return stacked
    }
  }
}

extension ChatTranscript {
  private static let parentHopsRegex = try? NSRegularExpression(pattern: #"(?:\.\./){2,}"#)

  static func compactParentHops(_ text: String) -> String {
    guard text.contains("../.."), let regex = parentHopsRegex else { return text }
    let range = NSRange(text.startIndex..<text.endIndex, in: text)
    return regex.stringByReplacingMatches(in: text, range: range, withTemplate: "…/")
  }

  /// Images of one turn that only tool work separates (an agent uploading several images, one
  /// image group, or repeated upload calls) become ONE fanned `imageStack` row instead of a long
  /// column of photos. The stack sits where its first image was; the process rows between its
  /// images follow it. Prose or any other row ends the stack. The stack's id derives from its
  /// first image, so it stays stable while later images join; a lone image keeps its `image` row.
  static func stackImages(_ rows: [ChatRow]) -> [ChatRow] {
    guard rows.contains(where: { $0.kind == "image" && $0.image != nil }) else { return rows }
    let transparent: Set<String> = ["summary", "tool_call", "thought"]
    var result: [ChatRow] = []
    var run: [ChatRow] = []
    var between: [ChatRow] = []
    func flush() {
      defer { run = []; between = [] }
      guard let first = run.first else { result += between; return }
      if run.count == 1 {
        result.append(first)
      } else {
        var row = ChatRow(id: first.id + ":stack", entryID: first.entryID, kind: "imageStack", text: "", itemID: first.itemID)
        row.stack = run.compactMap { image in
          image.image.map { ChatImagePreviewItem(id: image.id, image: $0, localURI: image.localImageURI) }
        }
        result.append(row)
      }
      result += between
    }
    for row in rows {
      let isImage = row.kind == "image" && row.image != nil
      if isImage, let first = run.first, first.entryID == row.entryID {
        run.append(row)
      } else if isImage {
        flush()
        run.append(row)
      } else if !run.isEmpty, transparent.contains(row.kind), row.entryID == run[0].entryID {
        between.append(row)
      } else {
        flush()
        result.append(row)
      }
    }
    flush()
    return result
  }

  /// Web `getFinalTextRunStart`: the answer is the final contiguous run of text before the
  /// never-folded tail (plans, attachments, failures, sub-tasks, plan approvals), not just the
  /// last text item. Empty when the turn ends in work.
  static func answerRun(_ items: [ChatItem]) -> [Int] {
    func neverFolded(_ item: ChatItem) -> Bool {
      item.type == "proposed_plan" || item.type == "plan" || item.isAttachment || item.isNotice
        || item.type == "subagent_task" || (item.type == "tool_call" && item.kind == "switch_mode")
    }
    func prose(_ item: ChatItem) -> Bool { item.type == "text" && !(item.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var index = items.count - 1
    while index >= 0 && neverFolded(items[index]) { index -= 1 }
    guard index >= 0, prose(items[index]) else { return [] }
    var start = index
    while start > 0 && items[start - 1].type == "text" { start -= 1 }
    return (start...index).filter { prose(items[$0]) }
  }

  /// Web's task panel, compact: ONE inset card row after the turn's answer ("Waiting on N tasks"
  /// while any runs, "N tasks" once settled; the newest running task's latest step as its detail).
  /// The tasks themselves live in the task sheet it opens (`TasksController`), never inline.
  /// Neutral: no attention mark on the card.
  static func hangSubagents(_ rows: [ChatRow]) -> [ChatRow] {
    let tasks = rows.filter { $0.kind == "subagent_task" }
    var result = rows.filter { $0.kind != "subagent_task" }
    guard let first = tasks.first else { return rows }
    let running = tasks.filter(\.running).count
    let background = tasks.allSatisfy { $0.subagent?.background == true }
    let key: String
    switch (running > 0, background) {
    case (true, true): key = "native.chat.tasks.waitingBackground"
    case (true, false): key = "native.chat.tasks.waiting"
    case (false, true): key = "native.chat.tasks.countBackground"
    case (false, false): key = "native.chat.tasks.count"
    }
    var header = ChatRow(
      id: first.entryID + ":tasks", entryID: first.entryID, kind: "tasksHeader",
      text: String.localizedStringWithFormat(String(localized: String.LocalizationValue(key), bundle: .lody), running > 0 ? running : tasks.count),
      actionable: true, running: running > 0
    )
    header.detail = tasks.last { $0.running && !($0.subagent?.detail ?? "").isEmpty }?.subagent?.detail ?? ""
    // The output card: tasks first, then the changed files row when the turn has one; the meta
    // line stays last.
    let files = result.firstIndex { $0.kind == "changesHeader" }
    header.group = files == nil ? "only" : "first"
    if let files { result[files].group = "last" }
    let anchor = files ?? result.firstIndex { $0.kind == "meta" } ?? result.endIndex
    result.insert(header, at: anchor)
    return result
  }

  fileprivate static func subagentRow(entry: ChatEntry, item: ChatItem) -> ChatRow {
    let actor = item.actor?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let description = item.description?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let tool = item.lastToolName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let summary = item.summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let error = item.error?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let running = item.status == "in_progress" || item.status == "pending"
    var detail = ""
    if item.status == "in_progress", !tool.isEmpty {
      detail = String.localizedStringWithFormat(String(localized: "native.chat.subagent.runningTool", bundle: .lody), String(describing: tool))
    } else if item.status == "completed" {
      detail = summary
    } else if item.status == "failed" {
      detail = error
    }
    let card = ChatSubagentCard(
      actor: actor.isEmpty ? String(localized: "native.chat.transcript.subtask", bundle: .lody) : actor,
      description: description == actor ? "" : description,
      status: item.status ?? "pending",
      detail: detail,
      background: item.isBackgrounded == true
    )
    var row = ChatRow(
      id: entry.id + ":" + item.itemId,
      entryID: entry.id,
      kind: "subagent_task",
      text: [card.actor, card.description, detail].filter { !$0.isEmpty }.joined(separator: " · "),
      itemID: item.itemId,
      running: running,
      attention: item.status == "failed"
    )
    row.symbol = "point.3.connected.trianglepath.dotted"
    row.actionable = true
    row.subagent = card
    return row
  }
}

struct ChatSubagentCard: Equatable {
  var actor: String
  var description: String
  var status: String
  var detail: String
  var background: Bool
}

enum ChatProcessSummary {
  /// No pip for a process (the row's shine shows it is live); a mark only while a step waits on the
  /// person's permission.
  static func mark(attention: Bool) -> String {
    attention ? "exclamationmark.triangle.fill" : ""
  }

  static func title(items: [ChatItem], running: Bool, includesThought: Bool = true) -> String {
    var readPaths = Set<String>()
    var editPaths = Set<String>()
    var readWithout = 0
    var editWithout = 0
    var commands = 0
    var searches = 0
    var fetches = 0
    var others = 0
    var hasThought = false
    for item in items {
      if item.type == "thought" || item.kind == "think" {
        hasThought = true
        continue
      }
      guard item.type == "tool_call", !item.isContextCompaction else { continue }
      switch item.kind {
      case "execute", "bash":
        commands += 1
      case "read":
        if let path = item.path, !path.isEmpty { readPaths.insert(path) }
        else { readWithout += 1 }
      case "edit", "write", "delete", "move":
        if let path = item.path, !path.isEmpty { editPaths.insert(path) }
        else { editWithout += 1 }
      case "search":
        searches += 1
      case "fetch":
        fetches += 1
      default:
        others += 1
      }
    }
    var parts: [String] = []
    if hasThought && includesThought {
      parts.append(String(localized: String.LocalizationValue(running
          ? "native.chat.transcript.activity.thinking"
          : "native.chat.transcript.activity.thought"), bundle: .lody))
    }
    add(&parts, "native.chat.transcript.activity.commands", commands)
    add(&parts, "native.chat.transcript.activity.readFiles", readPaths.count + readWithout)
    add(&parts, "native.chat.transcript.activity.editedFiles", editPaths.count + editWithout)
    add(&parts, "native.chat.transcript.activity.searches", searches)
    add(&parts, "native.chat.transcript.activity.fetches", fetches)
    add(&parts, "native.chat.transcript.activity.tools", others)
    if parts.isEmpty && includesThought {
      return String(localized: "native.chat.transcript.status.done", bundle: .lody)
    }
    return parts.joined(separator: " · ")
  }

  private static func add(_ parts: inout [String], _ key: String, _ count: Int) {
    guard count > 0 else { return }
    parts.append(String.localizedStringWithFormat(String(localized: String.LocalizationValue(key), bundle: .lody), count))
  }
}


private func planPrefix(_ status: String?) -> String {
  switch status {
  case "completed": return "✓ "
  case "in_progress": return "› "
  default: return "○ "
  }
}

extension ChatPendingSend {
  static func hidingStatus(_ rows: [ChatRow], inFlight: Set<String>) -> [ChatRow] {
    guard !inFlight.isEmpty else { return rows }
    return rows.filter { row in
      switch row.kind {
      case "duration", "pending":
        return !inFlight.contains(row.entryID)
      default:
        return true
      }
    }
  }

  func rows(entries: [ChatEntry], now: Double = Date().timeIntervalSince1970 * 1000) -> [ChatRow] {
    let messages = ChatLocalMessages(pending: [self], entries: entries)
    return messages.rows(merging: [], now: now)
  }

  func localRows(hasBody: Bool, hasReply: Bool, hasDelivery: Bool, now: Double) -> [ChatRow] {
    let recoverable = isRecoverable
    let acknowledged = isOptimisticallyWorking(now: now)
    var result: [ChatRow] = []
    if !hasBody {
      let media = attachments.compactMap { attachment -> ChatMessageAttachment? in
        if let queued = attachment.queued {
          let image = queued.imageId.map {
            ChatImage(id: $0, fileName: attachment.name, storageSessionId: queued.storageSessionId,
                      width: queued.width, height: queued.height, encryption: queued.encryption)
          }
          return ChatMessageAttachment(
            id: attachment.id, fileName: attachment.name, image: image, storageSessionId: queued.storageSessionId,
            sizeBytes: queued.sizeBytes, mimeType: queued.mimeType, encryption: queued.encryption
          )
        }
        guard URL(string: attachment.uri)?.isFileURL == true else { return nil }
        let image = attachment.kind == "image"
          ? ChatImage(id: attachment.id, fileName: attachment.name, storageSessionId: nil, width: nil, height: nil)
          : nil
        return ChatMessageAttachment(id: attachment.id, fileName: attachment.name, image: image, localURI: attachment.uri)
      }
      if !media.isEmpty {
        result.append(ChatRow(id: id + ":user", entryID: id, kind: "attachments", text: status,
          running: failed != true && reconnect != true && !["accepted", "uploaded", "unknown"].contains(phase ?? ""),
          attachments: media, uploadProgress: uploadProgress ?? [:]))
      }
      var body = displayText ?? text
      var copied = copyText ?? text
      var shown: [ChatTextReference] = displayText == nil ? [] : references ?? []
      // Quote cards follow the text as the runtime will send them, drawn as history draws them.
      for quote in quotes ?? [] {
        if !body.isEmpty { body += "\n\n" }
        let start = (body as NSString).length
        body += quote.text
        shown.append(ChatTextReference(start: start, end: (body as NSString).length, kind: "message_quote", target: quote.id, quote: quote.text))
        if !quote.comment.isEmpty { body += "\n\n" + quote.comment }
        if !copied.isEmpty { copied += "\n\n" }
        copied += ChatMessageQuote.wireFormat(quote.text)
        if !quote.comment.isEmpty { copied += "\n\n" + quote.comment }
      }
      if !body.isEmpty {
        result.append(ChatRow(
          id: id + (result.isEmpty ? ":user" : ":user-text"),
          entryID: id,
          kind: "user",
          text: body,
          copyText: copied == body ? nil : copied,
          references: shown
        ))
      }
      // A local send in flight is the signed-in user's own turn; its first row carries the header.
      if !result.isEmpty {
        result[0].author = ChatAuthors.unknownSender
        let timestampDate: Date
        if let startedAt, startedAt.isFinite {
          timestampDate = Date(timeIntervalSince1970: startedAt / 1000)
        } else {
          timestampDate = Date()
        }
        result[0].authorTime = ChatAuthors.time(timestampDate.ISO8601Format())
        if phase == "queued" {
          result[0].readState = "queued"
        } else if acknowledged || steerDelivery == "accepted" {
          result[0].readState = "seen"
        } else if phase == "accepted" {
          result[0].readState = "sent"
        } else {
          result[0].readState = "sending"
        }
      }
    }
    if failed == true {
      result.append(ChatRow(id: id + ":pending", entryID: id, kind: "pending", text: status,
        actionable: true, attention: true))
      return result
    }
    if handoffBlocked == true {
      let label = String(localized: "send.recover.title", bundle: .lody) + " · " + String(localized: "send.recover.action", bundle: .lody)
      result.append(ChatRow(id: id + ":delivery", entryID: id, kind: "delivery", text: label,
                            actionable: true, attention: true))
      return result
    }
    if guide == true, phase == "uploaded" || phase == "unknown" {
      // A linked assistant entry cannot erase a terminal delivery_unknown
      // or the action to check it. A projected receipt already owns its row.
      guard !hasDelivery, !hasReply || recoverable, steerDelivery != "accepted" else { return result }
      result.append(ChatRow(id: id + ":delivery", entryID: id, kind: "delivery", text: status,
                            actionable: recoverable, attention: recoverable))
      return result
    }
    if !hasReply && !acknowledged && !hasDelivery {
      let delivery = status.isEmpty ? String(localized: "send.status.awaitingConnection", bundle: .lody) : status
      let label: String
      if phase == "unknown" && reconciling == true {
        label = delivery
      } else if phase == "unknown" && recoverable {
        label = String(localized: "send.recover.title", bundle: .lody) + " · " + String(localized: "send.recover.action", bundle: .lody)
      } else if phase == "unknown" {
        label = String(localized: "send.recover.title", bundle: .lody) + " · " + String(localized: "send.forget.hint", bundle: .lody)
      } else {
        label = delivery
      }
      result.append(ChatRow(id: id + ":delivery", entryID: id, kind: "delivery", text: label,
        actionable: phase == "unknown" || recoverable, attention: phase == "unknown"))
    }
    if !hasReply && acknowledged && !hasDelivery {
      let anchor = ChatPendingSend.optimisticWorkingAnchor(acceptedAt: acceptedAt, startedAt: startedAt)
      let start = anchor.flatMap { $0.isFinite && $0 <= now ? $0 : nil } ?? now
      let duration = Int(max(0, now - start))
      result.append(ChatRow(
        id: id + ":duration",
        entryID: id,
        kind: "duration",
        text: ChatWorkDuration.title(duration, running: true),
        running: true,
        workDurationMs: duration
      ))
    }
    return result
  }
}

// Unknown reasons retain their payload in the detail page and use a localized fallback.
/// Web `AgentWarningNoticeBody` copy for an `agent_warning`.
enum ChatNotice {
  private static let sources = [
    "sessionCancelFailed": "stopRequestFailed", "sessionStopTimedOut": "stopTimedOut",
    "sessionTerminationFailed": "stopTerminationFailed", "nativeWorkInterrupted": "nativeWorkInterrupted",
  ]

  static func warning(_ meta: ChatItem.NoticeMeta?) -> (label: String, summary: String, detail: String)? {
    let message = (meta?.message ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !message.isEmpty else { return nil }
    let key = sources[meta?.source ?? ""]
    let label = String(localized: String.LocalizationValue("native.chat.warning." + (key ?? "title")), bundle: .lody)
    let guidance = key.map { String(localized: String.LocalizationValue("native.chat.warning." + $0 + "Guidance"), bundle: .lody) }
    let summary = guidance ?? message.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? message
    return (label, summary, guidance.map { $0 + "\n\n" + message } ?? message)
  }

  /// A worktree script's commands, each followed by the tail of its output.
  static func script(_ steps: [ChatItem.ScriptStep]) -> String {
    steps.map { step in
      let output = step.output.trimmingCharacters(in: .whitespacesAndNewlines)
      let waiting = step.status == "in_progress" ? String(localized: "native.chat.worktree.waiting", bundle: .lody) : ""
      return "$ " + step.command + "\n" + (output.isEmpty ? waiting : output)
    }.joined(separator: "\n\n")
  }
}

enum ChatFailure {
  static func title(_ meta: ChatItem.NoticeMeta?) -> String {
    if meta?.code == "git_executable_not_found" {
      return String(localized: "native.chat.error.git_executable_not_found", bundle: .lody)
    }
    let known: Set<String> = ["unknown", "session_archived", "agent_type_mismatch", "session_init_failed", "session_restore_failed", "session_not_found", "memory_pressure", "acp_not_ready", "agent_disconnected", "agent_no_output", "turn_pre_prompt_failed", "message_delivery_failed", "machine_access_denied", "acp_auth_required", "acp_internal_error", "acp_upstream_api_error", "acp_provider_overloaded", "acp_session_storage_incompatible", "acp_resource_not_found", "acp_request_cancelled", "acp_method_not_found", "acp_invalid_params", "acp_invalid_request", "acp_parse_error", "acp_unknown_error"]
    let reason = meta?.reason ?? "unknown"
    return String(localized: String.LocalizationValue("native.chat.error." + (known.contains(reason) ? reason : "unknown")), bundle: .lody)
  }
}


struct ChatErrorRetryState: Decodable, Equatable {
  let entryId: String
  let itemId: String
  let enabled: Bool
  let pending: Bool
  let visible: Bool
  let message: String
}

extension ChatFailure {
  static func hasDetail(_ meta: ChatItem.NoticeMeta?) -> Bool {
    [meta?.message, meta?.code].contains { !($0 ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
  }
  static func summary(_ meta: ChatItem.NoticeMeta?) -> String {
    if meta?.code == "git_executable_not_found" { return String(localized: "native.chat.error.gitSummary", bundle: .lody) }
    let descriptions = ["acp_provider_overloaded": "capacitySummary", "acp_auth_required": "authSummary", "machine_access_denied": "accessSummary"]
    if let key = descriptions[meta?.reason ?? ""] { return String(localized: String.LocalizationValue("native.chat.error." + key), bundle: .lody) }
    let message = (meta?.message ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    if message.isEmpty || message.hasPrefix("{") || message.hasPrefix("[") { return String(localized: "native.chat.error.summary", bundle: .lody) }
    return String(message.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ").prefix(260))
  }
}

struct ChatPlanDecisionState: Decodable, Equatable {
  let entryId: String
  let itemId: String
  let enabled: Bool
  let pending: Bool
  let message: String
}

struct ChatOperationPeer: Equatable {
  var card: ChatOperationCard
  var text: String
  var detail: String
  var actionable: Bool
  var cliType: String?
  var agentType: String?
  var current = false
}

enum ChatOperationGrouping {
  /// Group only adjacent receipts in the same turn; never cross a notice or reorder history.
  static func rows(_ rows: [ChatRow], roots: [String: String], opened: Set<String>) -> [ChatRow] {
    guard rows.contains(where: { $0.operation != nil }) else { return rows }
    var result: [ChatRow] = []
    var index = 0
    while index < rows.count {
      var row = rows[index]
      guard let card = row.operation else { result.append(row); index += 1; continue }
      let root = roots[card.sessionId] ?? card.sessionId
      var group = [row]
      index += 1
      while index < rows.count, let next = rows[index].operation,
        rows[index].entryID == row.entryID, (roots[next.sessionId] ?? next.sessionId) == root {
        group.append(rows[index]); index += 1
      }
      row.treeChild = group.contains { $0.operation?.sessionId == root } && opened.contains(root)
      if group.count > 1 {
        row.operationPeers = group.compactMap { member in
          guard let card = member.operation else { return nil }
          return ChatOperationPeer(card: card, text: member.text, detail: member.detail, actionable: member.actionable,
            cliType: member.operationCLIType, agentType: member.operationAgentType, current: member.operationCurrent)
        }
      }
      result.append(row)
    }
    for index in result.indices where result[index].operation != nil {
      result[index].treeLast = index + 1 == result.count || !result[index + 1].treeChild || result[index + 1].entryID != result[index].entryID
    }
    return result
  }
}

/// web `AgentRoleProposalMeta` / `ScheduleProposalMeta` / `ScheduleEditProposalMeta` as the runtime presents them.
struct ChatProposal: Decodable, Equatable {
  struct Fields: Decodable, Equatable {
    var name: String? = nil
    var description: String? = nil
    var promptPrefix: String? = nil
  }
  /// `schedule_edit`: only these fields change.
  struct Patch: Decodable, Equatable {
    var title: String? = nil
    var prompt: String? = nil
    var rule: RuntimeContract.ScheduleRule? = nil
  }
  let kind: String
  var action: String? = nil
  var roleId: String? = nil
  var requesterUserId: String? = nil
  var fields: Fields? = nil
  var before: Fields? = nil
  var outcome: String? = nil
  var proposalId: String? = nil
  var title: String? = nil
  var prompt: String? = nil
  var rule: RuntimeContract.ScheduleRule? = nil
  var destination: String? = nil
  var scheduleId: String? = nil
  var patch: Patch? = nil
  var baseActivityId: String? = nil

  var isRole: Bool { kind == "agent_role" }
  var isEdit: Bool { kind == "schedule_edit" }
  var decided: Bool { outcome != nil }

  /// The card's heading: the question while open, the receipt once decided.
  var headline: String {
    let key: String
    switch (kind, outcome, action) {
    case (_, "dismissed"?, _): key = "native.chat.proposal.dismissed"
    case ("agent_role", "saved"?, _): key = "native.chat.proposal.role.saved"
    case ("agent_role", _, "update"?): key = "native.chat.proposal.role.update"
    case ("agent_role", _, _): key = "native.chat.proposal.role.create"
    case ("schedule_edit", "applied"?, _): key = "native.chat.proposal.edit.applied"
    case ("schedule_edit", _, _): key = "native.chat.proposal.edit.title"
    case (_, "created"?, _): key = "native.chat.proposal.schedule.created"
    default: key = "native.chat.proposal.schedule.title"
    }
    return String(localized: String.LocalizationValue(key), bundle: .lody)
  }
}

/// A decision in flight or its failure, kept by the chat view per proposal row.
struct ChatProposalState: Equatable {
  var pending = false
  var message = ""
}
