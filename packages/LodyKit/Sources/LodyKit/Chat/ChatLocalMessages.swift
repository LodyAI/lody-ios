import Foundation

/// Decode the page that actually committed. Bind each proof to the
/// immutable input at write time, even when its receipt arrives later.
struct OutboxCacheCoverage: Sendable {
  struct Copy: Sendable {
    let input: OutboxRecord
    let queued: Bool
  }
  private(set) var copies: [OutboxRecord.Key: Copy] = [:]

  private struct Page: Decodable {
    let v: Int
    let overflow: Bool?
    let entries: [ChatEntry]
    let queuedMessages: [QueueRow]?
  }

  private struct QueueRow: Decodable {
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

  init(_ json: String, turns: [OutboxRecord]) {
    let decoder = JSONDecoder()
    guard !turns.isEmpty, let page = try? decoder.decode(Page.self, from: Data(json.utf8)),
          page.v == 1, page.overflow != true else { return }
    let pending = Dictionary(grouping: turns, by: \.inputId)
    for entry in page.entries where entry.role == "user" && !entry.isQueued {
      guard let inputs = pending[entry.id], entry.status != "delivery_unknown",
            SessionTranscriptFacts.settledUserStatuses.contains(entry.status) else { continue }
      let history = ChatInputCopy(entry)
      for input in inputs {
        let record = input.bindingQueueRevision(history.revision)
        guard let local = record.inputCopy, local.matches(history) else { continue }
        if record.ownedRequest != nil || record.inputRevision != nil {
          guard let evidence = entry.inputEvidence, evidence.result == .settled else { continue }
          if record.isGuide || record.ownedRequest != nil {
            guard evidence.verdict(for: record) == .settled else { continue }
          }
        }
        copies[record.key] = Copy(input: record, queued: false)
      }
    }
    for row in page.queuedMessages ?? [] where !row.cid.isEmpty {
      let item = row.item
      guard let inputs = pending[item.id] else { continue }
      let queued = ChatInputCopy(item)
      for input in inputs where copies[input.key] == nil {
        let record = input.bindingQueueRevision(queued.revision)
        guard let local = record.inputCopy, local.matches(queued) else { continue }
        if let source = record.send["queueSourceRevision"]?.string, source != item.revision { continue }
        copies[record.key] = Copy(input: record, queued: true)
      }
    }
  }
}

extension OutboxRecord {
  /// A queue page can commit before the RPC returns. Keep its proof
  /// conditional on the receipt naming this exact revision. This does
  /// not write the observed revision into the actual Outbox record.
  fileprivate func bindingQueueRevision(_ revision: String?) -> OutboxRecord {
    guard let revision, inputRevision == nil, ownedRequest == nil, !needsQueueRecovery,
          isQueueEdit || typedPhase == .sending || typedPhase == .unknown || send["queue"] == .bool(true) else { return self }
    var bound = markingQueued()
    bound.send["inputRevision"] = .string(revision)
    return bound
  }

  var inputCopy: ChatInputCopy? {
    var value = send
    value["status"] = .string("")
    value["ownedRequest"] = nil
    value["inputRevision"] = inputRevision.map(OutboxValue.string)
    guard let data = try? JSONEncoder().encode(OutboxValue.object(value)),
          let turn = try? JSONDecoder().decode(ChatPendingSend.self, from: data) else { return nil }
    return ChatInputCopy(turn)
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
  private var conflicts = Set<String>()
  private var previews: [String: [ChatPendingSend.Attachment]] = [:]
  private var hidden = Set<QueueKey>()
  private(set) var localQueue: [ChatPendingSend] = []
  private(set) var coveredByQueue = Set<String>()

  private struct QueueKey: Hashable {
    let id: String
    let cid: String
  }

  func hidesQueueItem(id: String, cid: String) -> Bool {
    hidden.contains(QueueKey(id: id, cid: cid))
  }

  init(pending: [ChatPendingSend], entries: [ChatEntry], queue: [QueuedMessageItem]? = nil) {
    var queued: [QueueKey: ChatInputCopy] = [:]
    var revisions: [QueueKey: String] = [:]
    for item in queue ?? [] {
      let key = QueueKey(id: item.id, cid: item.cid)
      queued[key] = ChatInputCopy(item)
      revisions[key] = item.revision
    }
    if queue == nil {
      for entry in entries where entry.isQueued {
        queued[QueueKey(id: entry.id, cid: entry.id)] = ChatInputCopy(entry)
      }
    }
    guard !pending.isEmpty || !queued.isEmpty else { return }
    let bySource = Dictionary(grouping: queued.keys, by: \.id)
    let relevant = Set(pending.map(\.inputId)).union(bySource.keys)
    var history: [String: (entry: ChatEntry, copy: ChatInputCopy)] = [:]
    var preceding: String?
    var replies: [(String, String, Bool)] = []
    for entry in entries where !entry.isQueued {
      if entry.role == "user" {
        preceding = entry.id
        if relevant.contains(entry.id) { history[entry.id] = (entry, ChatInputCopy(entry)) }
      } else if entry.role == "assistant", let target = entry.userTurnId ?? preceding, relevant.contains(target) {
        replies.append((entry.id, target, entry.userTurnId != nil))
      }
    }
    for (key, copy) in queued where history[key.id]?.copy.matches(copy) == true {
      hidden.insert(key)
    }

    var seen = Set<String>()
    for turn in pending where seen.insert(turn.id).inserted {
      let id = turn.inputId
      let local = ChatInputCopy(turn)
      let source = turn.queueSourceId ?? id
      let sourceCopy = source == id ? local : ChatInputCopy(turn, sourceId: source)
      var matches: [QueueKey] = []
      for key in bySource[source] ?? [] {
        guard turn.queueSourceCid == nil || turn.queueSourceCid == key.cid,
              turn.queueSourceRevision == nil || turn.queueSourceRevision == revisions[key],
              let copy = queued[key], !sourceCopy.conflicts(with: copy) else { continue }
        if sourceCopy.matches(copy) {
          matches.append(key)
        } else if let revision = sourceCopy.revision, copy.revision == revision {
          // A partial projection of this version cannot displace the
          // original or create an extra actionable queue row.
          hidden.insert(key)
        }
      }
      if let prior = turn.editRevision, let edited = turn.editInputId, turn.queue == true, prior != turn.inputRevision {
        hidden.insert(QueueKey(id: edited, cid: prior))
      }
      if let (entry, copy) = history[id] {
        if local.conflicts(with: copy) || (local.revision == nil && copy.revision != nil) {
          // A reply can be lost before we learn our revision. A host row
          // with that message ID may already belong to someone else's edit.
          conflicts.insert(turn.id)
        } else {
          if local.matches(copy) {
            covered.insert(turn.id)
            if !turn.attachments.isEmpty { previews[id] = turn.attachments }
          } else if local.revision == copy.revision || turn.queue != true && matches.isEmpty {
            partial.insert(id)
          }
          let verdict = entry.inputEvidence?.verdict(
            revision: turn.inputRevision, user: turn.inputUserId, target: turn.steerTarget)
          if turn.handoffBlocked == true || turn.reasonCode == "delivery_unknown"
            || (turn.isRecoverable && (turn.guide != true || (turn.inputRevision != nil && verdict == nil))) {
            localVerdicts.insert(id)
          } else if turn.guide == true, turn.phase == "uploaded" || turn.phase == "unknown" {
            if entry.delivery == "accepted" || SessionTranscriptFacts.settledUserStatuses.contains(entry.status) && entry.status != "delivery_unknown" {
              delivery.insert(turn.id)
            } else if entry.status == "pending_apply" || entry.status == "delivery_unknown" {
              localVerdicts.insert(id)
              if turn.steerDelivery == "accepted" && entry.status != "delivery_unknown" { applied.insert(id) }
            } else if entry.delivery != nil { delivery.insert(turn.id) }
          } else if entry.delivery != nil { delivery.insert(turn.id) }
        }
      }
      if covered.contains(turn.id) || turn.failed == true || turn.isRecoverable {
        hidden.formUnion(matches)
      } else if matches.contains(where: { !hidden.contains($0) }) {
        coveredByQueue.insert(turn.id)
        continue
      } else if turn.queue == true {
        localQueue.append(turn)
        continue
      }
      timeline.append(turn)
    }

    let local = Dictionary(timeline.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
    for (reply, target, explicit) in replies where !conflicts.contains(target) {
      guard let turn = local[target] else { continue }
      if explicit || turn.guide != true { replied.insert(target) }
      replyTargets[reply] = target
    }
  }

  private static let localSuffix = ":local"

  /// Keep the local body (or the history copy that represents it) together
  /// with its own action. An older conflicting revision stays on its page.
  func retainedBeforePage(_ rows: ArraySlice<ChatRow>) -> [ChatRow] {
    guard !rows.isEmpty, !timeline.isEmpty else { return [] }
    var ids = Set(timeline.map(\.id))
    for turn in timeline where covered.contains(turn.id) { ids.insert(turn.inputId) }
    return rows.filter { row in
      ids.contains(row.entryID) && (!conflicts.contains(row.entryID) || row.id.hasSuffix(Self.localSuffix))
    }
  }

  func rows(merging history: [ChatRow], now: Double) -> [ChatRow] {
    var rows = history
    if !partial.isEmpty || !localVerdicts.isEmpty {
      rows.removeAll { row in
        (partial.contains(row.entryID) && (row.kind == "user" || row.kind == "attachments" || row.kind == "delivery")) ||
        (localVerdicts.contains(row.entryID) && row.kind == "delivery")
      }
      if !applied.isEmpty {
        for index in rows.indices where applied.contains(rows[index].entryID) && !rows[index].author.isEmpty {
          rows[index].readState = "seen"
        }
      }
    }
    // Reuse the local preview only after comparing ordered remote IDs,
    // storage scopes and manifests. A matching filename is insufficient.
    if !previews.isEmpty {
      for index in rows.indices where rows[index].kind == "attachments" {
        guard let local = previews[rows[index].entryID], local.count == rows[index].attachments.count else { continue }
        for (offset, item) in local.enumerated() where URL(string: item.uri)?.isFileURL == true {
          rows[index].attachments[offset].localURI = item.uri
          rows[index].attachments[offset].localID = item.id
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
      if !conflicts.contains(id), let index = first[turn.inputId] { anchor = min(anchor, index) }
      if hasBody && !turn.isRecoverable && turn.failed != true &&
          (turn.awaitingTranscript == true || turn.queue == true) { continue }
      var local = turn.localRows(
        hasBody: hasBody, hasReply: replied.contains(id), hasDelivery: delivery.contains(id), now: now
      )
      for index in local.indices {
        if conflicts.contains(id) { local[index].id += Self.localSuffix }
        if local[index].actionable {
          local[index].pendingAction = turn.failed == true ? .retry : (turn.isRecoverable ? .inspect : .forget)
        }
      }
      local.removeAll { !occupied.insert($0.id).inserted }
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
  var inputId: String { inputRevision != nil ? editInputId ?? id : id }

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
