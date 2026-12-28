import Foundation

/// A delivery status or an empty user entry cannot stand in for a local body.
struct ChatUserBody: Sendable {
  let text: Bool
  let attachments: Int
  let quotes: Int

  init(text: Bool, attachments: Int, quotes: Int) {
    self.text = text
    self.attachments = attachments
    self.quotes = quotes
  }

  init(_ entry: ChatEntry) {
    let items = entry.items.filter { !$0.hidesFromTranscript }
    text = items.contains { $0.type == "text" && !($0.text ?? "").isEmpty }
    quotes = items.reduce(0) { total, item in
      guard item.type == "text" else { return total }
      return total + (item.references ?? []).count { $0.kind == "message_quote" && $0.quote != nil }
    }
    attachments = items.count {
      ($0.type == "image" && $0.image != nil) || ($0.type == "file" && $0.file != nil)
    }
  }

  func covers(text needed: Bool, attachments count: Int, quotes requiredQuotes: Int = 0) -> Bool {
    (text || attachments > 0) && (!needed || text) && attachments >= count && quotes >= requiredQuotes
  }

  func covers(_ record: OutboxRecord) -> Bool {
    let send = record.send
    let needsText = !(send["text"]?.string ?? "").isEmpty || send["quotes"]?.countOfItems ?? 0 > 0
    return covers(text: needsText, attachments: send["attachments"]?.countOfItems ?? 0,
                  quotes: send["quotes"]?.countOfItems ?? 0)
  }
}

private extension OutboxValue {
  var countOfItems: Int {
    if case .array(let items) = self { return items.count }
    return 0
  }
}

/// Decode the actual SQLite payload, not a different revision from the live feed.
/// Only compute this for sessions with local turns. A malformed page fails closed.
struct OutboxCacheCoverage: Sendable {
  var users = Set<String>()
  var queued = Set<String>()

  private struct Page: Decodable {
    let v: Int
    let overflow: Bool?
    let entries: [ChatEntry]
    let queuedMessages: [QueueRow]?
  }

  private struct QueueRow: Decodable {
    let cid: String
    let id: String?
    let task: String?
    let displayText: String?
    let attachments: [QueuedMessageAttachment]?
    let quotes: [QueuedMessageQuote]?
  }

  init(_ json: String, turns: [OutboxRecord]) {
    guard !turns.isEmpty, let page = try? JSONDecoder().decode(Page.self, from: Data(json.utf8)),
          page.v == 1, page.overflow != true else { return }
    let pending = Dictionary(turns.map { ($0.sendId, $0) }, uniquingKeysWith: { _, last in last })
    for entry in page.entries where entry.role == "user" && !entry.isQueued {
      guard let record = pending[entry.id], ChatUserBody(entry).covers(record) else { continue }
      // Raw intent alone cannot restore the outcome of a submitted Steer.
      if record.isGuide, entry.status == "delivery_unknown" || !SessionTranscriptFacts.settledUserStatuses.contains(entry.status) { continue }
      users.insert(entry.id)
    }
    for item in page.queuedMessages ?? [] where !item.cid.isEmpty {
      let id = item.id.flatMap { $0.isEmpty ? nil : $0 } ?? item.cid
      guard let record = pending[id] else { continue }
      let body = ChatUserBody(
        text: !(item.displayText ?? item.task ?? "").isEmpty || !(item.quotes ?? []).isEmpty,
        attachments: item.attachments?.count ?? 0, quotes: item.quotes?.count ?? 0
      )
      if body.covers(record) { queued.insert(id) }
    }
  }
}

/// One projection for the queue and timeline. Neither RPC state nor the order in
/// which history and queue snapshots arrive determines whether a local body exists.
struct ChatLocalMessages {
  private var timeline: [ChatPendingSend] = []
  private(set) var covered = Set<String>()
  private var partial = Set<String>()
  private var delivery = Set<String>()
  private var localVerdicts = Set<String>()
  private var applied = Set<String>()
  private var replied = Set<String>()
  private var replyTargets: [String: String] = [:]
  private(set) var hiddenQueueIDs = Set<String>()
  private(set) var localQueue: [ChatPendingSend] = []

  init(pending: [ChatPendingSend], entries: [ChatEntry], queuedIDs: Set<String>? = nil) {
    guard !pending.isEmpty || queuedIDs?.isEmpty == false || (queuedIDs == nil && entries.contains(where: \.isQueued)) else { return }
    let local = Dictionary(pending.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
    var queued = queuedIDs ?? []
    var preceding: String?
    for entry in entries {
      if entry.isQueued {
        if queuedIDs == nil { queued.insert(entry.id) }
      } else if entry.role == "user" {
        preceding = entry.id
        guard let turn = local[entry.id] else {
          if (queuedIDs == nil || queued.contains(entry.id)), ChatUserBody(entry).covers(text: false, attachments: 0) {
            hiddenQueueIDs.insert(entry.id)
          }
          continue
        }
        if turn.handoffBlocked == true {
          localVerdicts.insert(entry.id)
        } else if turn.guide == true, turn.phase == "uploaded" || turn.phase == "unknown" {
          if entry.delivery == "accepted" || SessionTranscriptFacts.settledUserStatuses.contains(entry.status) && entry.status != "delivery_unknown" {
            delivery.insert(entry.id)
          } else if entry.status == "pending_apply" || entry.status == "delivery_unknown" {
            // A raw history window cannot recover an applied RPC receipt.
            // Override its transient placeholder without rewriting history.
            localVerdicts.insert(entry.id)
            if turn.steerDelivery == "accepted" && entry.status != "delivery_unknown" { applied.insert(entry.id) }
          } else if entry.delivery != nil { delivery.insert(entry.id) }
        } else if entry.delivery != nil { delivery.insert(entry.id) }
        if ChatUserBody(entry).covers(text: !turn.text.isEmpty || !(turn.quotes ?? []).isEmpty,
                                     attachments: turn.attachments.count, quotes: turn.quotes?.count ?? 0) {
          covered.insert(entry.id)
        } else {
          partial.insert(entry.id)
        }
      } else if entry.role == "assistant", let target = entry.userTurnId ?? preceding, local[target] != nil {
        if entry.userTurnId != nil || local[target]?.guide != true { replied.insert(target) }
        replyTargets[entry.id] = target
      }
    }
    var seen = Set<String>()
    for turn in pending where seen.insert(turn.id).inserted {
      let source = turn.queueSourceId ?? turn.id
      if covered.contains(turn.id) {
        hiddenQueueIDs.insert(source)
      } else if turn.failed == true || turn.isRecoverable {
        hiddenQueueIDs.insert(source)
      } else if queued.contains(source) {
        continue
      } else if turn.queue == true {
        localQueue.append(turn)
        continue
      }
      timeline.append(turn)
    }
  }

  func rows(merging history: [ChatRow], now: Double) -> [ChatRow] {
    var rows = history
    if !partial.isEmpty || !localVerdicts.isEmpty {
      rows.removeAll { row in
        (partial.contains(row.entryID) && (row.kind == "user" || row.kind == "attachments")) ||
        (localVerdicts.contains(row.entryID) && row.kind == "delivery")
      }
      if !applied.isEmpty {
        for index in rows.indices where applied.contains(rows[index].entryID) && !rows[index].author.isEmpty {
          rows[index].readState = "seen"
        }
      }
    }
    guard !timeline.isEmpty else { return rows }
    var first: [String: Int] = [:], last: [String: Int] = [:]
    var occupied = Set<String>()
    for (index, row) in rows.enumerated() {
      occupied.insert(row.id)
      if first[row.entryID] == nil { first[row.entryID] = index }
      if let target = replyTargets[row.entryID], first[target] == nil { first[target] = index }
      last[row.entryID] = index
    }
    // Walk backward so a missing earlier Steer goes before its next visible
    // sibling, or before its own linked reply if the reply arrived first.
    var insertions: [Int: [[ChatRow]]] = [:]
    var anchor = rows.count
    for turn in timeline.reversed() {
      let id = turn.id
      let hasBody = covered.contains(id)
      if let index = first[id] { anchor = min(anchor, index) }
      if hasBody && turn.handoffBlocked != true && (turn.awaitingTranscript == true || turn.queue == true) { continue }
      let local = turn.localRows(
        hasBody: hasBody, hasReply: replied.contains(id), hasDelivery: delivery.contains(id), now: now
      ).filter { occupied.insert($0.id).inserted }
      guard !local.isEmpty else { continue }
      let position = hasBody ? last[id].map { $0 + 1 } ?? anchor : anchor
      insertions[position, default: []].append(local)
    }
    guard !insertions.isEmpty else { return rows }
    var merged: [ChatRow] = []
    for index in 0...rows.count {
      if let groups = insertions[index] {
        for group in groups.reversed() { merged.append(contentsOf: group) }
      }
      if index < rows.count { merged.append(rows[index]) }
    }
    return merged
  }
}

extension ChatPendingSend {
  static func decodeList(_ json: String) throws -> [ChatPendingSend] {
    guard !json.isEmpty else { return [] }
    let data = Data(json.utf8)
    let decoder = JSONDecoder()
    if json.first == "[" {
      let turns = try decoder.decode([Lossy<ChatPendingSend>].self, from: data)
      return turns.compactMap(\.value).filter { !$0.id.isEmpty }
    }
    return [try decoder.decode(ChatPendingSend.self, from: data)]
  }
}
