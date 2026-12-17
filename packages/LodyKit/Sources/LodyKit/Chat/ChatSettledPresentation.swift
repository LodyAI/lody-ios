import Foundation

struct ChatSessionRoleBadge: Equatable {
  let name: String
  let emoji: String?

  var resolvedEmoji: String {
    let trimmed = (emoji ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return "\u{1FABC}" }
    return trimmed
  }
}

struct ChatSettledPayload: Equatable {
  struct Target: Equatable {
    let sessionId: String
    let title: String?
    let settledAt: Double?
    let deferred: Bool
  }

  struct Source: Equatable {
    let sessionId: String
    let title: String?
  }

  let targets: [Target]
  let sourceSession: Source?
  let sourceTurnId: String?

  static func parse(_ meta: ChatItem.NoticeMeta?) -> ChatSettledPayload? {
    guard let rawTargets = meta?.targets, !rawTargets.isEmpty else { return nil }
    let targets: [Target] = rawTargets.compactMap { raw in
      let id = (raw.sessionId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      guard !id.isEmpty else { return nil }
      let rawTitle = raw.title?.trimmingCharacters(in: .whitespacesAndNewlines)
      let title = (rawTitle?.isEmpty == false) ? rawTitle : nil
      let settledAt = (raw.settledAt?.isFinite == true) ? raw.settledAt : nil
      return Target(
        sessionId: id,
        title: title,
        settledAt: settledAt,
        deferred: raw.deferred == true
      )
    }
    guard !targets.isEmpty else { return nil }

    let sourceSession: Source?
    if let rawSource = meta?.sourceSession {
      let sourceId = (rawSource.sessionId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      if !sourceId.isEmpty {
        let rawTitle = rawSource.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (rawTitle?.isEmpty == false) ? rawTitle : nil
        sourceSession = Source(sessionId: sourceId, title: title)
      } else {
        sourceSession = nil
      }
    } else {
      sourceSession = nil
    }

    let rawTurnId = meta?.sourceTurnId?.trimmingCharacters(in: .whitespacesAndNewlines)
    let sourceTurnId = (rawTurnId?.isEmpty == false) ? rawTurnId : nil
    return ChatSettledPayload(
      targets: targets,
      sourceSession: sourceSession,
      sourceTurnId: sourceTurnId
    )
  }
}

struct ChatSettledRowItem: Equatable {
  let sessionId: String
  let title: String
  let deferred: Bool
  let actionable: Bool
  let cliType: String?
  let agentType: String?
  let roleBadge: ChatSessionRoleBadge?
  let hasLiveAgent: Bool
}

struct ChatSettledCard: Equatable {
  static let collapsedLimit = 5

  let groupKey: String
  let targets: [ChatSettledRowItem]
  let expanded: Bool

  var collapsible: Bool { targets.count > Self.collapsedLimit }

  var visibleTargets: [ChatSettledRowItem] {
    if collapsible && !expanded {
      return Array(targets.prefix(Self.collapsedLimit))
    }
    return targets
  }
}

struct ChatSettledNotice: Equatable {
  let sourceSessionId: String?
  let sourceTitle: String?
  let sourceActionable: Bool

  var isSelfSettled: Bool { sourceSessionId == nil }
}

enum ChatSettledPresentation {
  static func countText(_ count: Int) -> String {
    String.localizedStringWithFormat(
      String(localized: "native.chat.settled.count", bundle: .lody),
      Int64(count)
    )
  }

  static func toggleText(expanded: Bool) -> String {
    let toggleKey = expanded ? "native.chat.settled.collapse" : "native.chat.settled.expand"
    return String(localized: String.LocalizationValue(toggleKey), bundle: .lody)
  }

  static func deferredText() -> String {
    String(localized: "native.chat.settled.deferred", bundle: .lody)
  }

  static func bySourceParts() -> (prefix: String, suffix: String) {
    let format = String(localized: "native.chat.settled.bySource", bundle: .lody)
    if let range = format.range(of: "%@") {
      let prefix = String(format[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
      let suffix = String(format[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
      return (prefix, suffix)
    }
    return (format.trimmingCharacters(in: .whitespacesAndNewlines), "")
  }

  static func selfSettledText() -> String {
    String(localized: "native.chat.settled.self", bundle: .lody)
  }

  static func fallbackSummary(_ payload: ChatSettledPayload) -> String {
    if let source = payload.sourceSession {
      let title = nonEmpty(source.title) ?? untitled()
      return String.localizedStringWithFormat(
        String(localized: "native.chat.settled.bySource", bundle: .lody),
        title
      )
    }
    return countText(payload.targets.count)
  }

  static func visible(
    _ rows: [ChatRow],
    currentSessionID: String,
    expanded: Set<String>,
    titles: [String: String],
    agentTypes: [String: String],
    cliTypes: [String: String],
    roleBadges: [String: ChatSessionRoleBadge] = [:]
  ) -> [ChatRow] {
    struct PendingCard {
      var anchor: ChatRow
      var groupKey: String
      var targets: [ChatSettledRowItem]
      var lastEntryID: String
      var pureEntry: Bool
    }

    var result: [ChatRow] = []
    result.reserveCapacity(rows.count)
    var pending: PendingCard?

    func flushPending() {
      guard let card = pending else { return }
      pending = nil
      var out = card.anchor
      let isExpanded = expanded.contains(card.groupKey)
      let model = ChatSettledCard(
        groupKey: card.groupKey,
        targets: card.targets,
        expanded: isExpanded
      )
      out.kind = "settledCard"
      out.settledCard = model
      out.settledNotice = nil
      out.text = countText(model.targets.count)
      out.actionable = false
      result.append(out)
    }

    for row in rows {
      guard row.kind == "session_settled", let payload = row.settledPayload else {
        flushPending()
        result.append(row)
        continue
      }

      let isCurrentOnly: Bool
      if !currentSessionID.isEmpty {
        isCurrentOnly = payload.targets.allSatisfy { $0.sessionId == currentSessionID }
      } else {
        isCurrentOnly = payload.sourceSession != nil && payload.targets.count == 1
      }

      if isCurrentOnly {
        flushPending()
        var noticeRow = row
        noticeRow.kind = "settledNotice"
        noticeRow.settledCard = nil
        noticeRow.actionable = false
        if let source = payload.sourceSession {
          let title = nonEmpty(titles[source.sessionId]) ?? nonEmpty(source.title) ?? untitled()
          let actionable = source.sessionId != currentSessionID && titles[source.sessionId] != nil
          noticeRow.settledNotice = ChatSettledNotice(
            sourceSessionId: source.sessionId,
            sourceTitle: title,
            sourceActionable: actionable
          )
          noticeRow.text = String.localizedStringWithFormat(
            String(localized: "native.chat.settled.bySource", bundle: .lody),
            title
          )
        } else {
          noticeRow.settledNotice = ChatSettledNotice(
            sourceSessionId: nil,
            sourceTitle: nil,
            sourceActionable: false
          )
          noticeRow.text = selfSettledText()
        }
        result.append(noticeRow)
        continue
      }

      let resolvedTargets = payload.targets.map { target -> ChatSettledRowItem in
        let title = nonEmpty(titles[target.sessionId]) ?? nonEmpty(target.title) ?? untitled()
        let actionable = target.sessionId != currentSessionID && titles[target.sessionId] != nil
        let cliType = nonEmpty(cliTypes[target.sessionId])
        let agentType = nonEmpty(agentTypes[target.sessionId])
        let roleBadge = roleBadges[target.sessionId]
        let hasLiveAgent = cliType != nil || agentType != nil
        return ChatSettledRowItem(
          sessionId: target.sessionId,
          title: title,
          deferred: target.deferred,
          actionable: actionable,
          cliType: cliType,
          agentType: agentType,
          roleBadge: roleBadge,
          hasLiveAgent: hasLiveAgent
        )
      }

      if var current = pending,
         current.lastEntryID == row.entryID || (current.pureEntry && row.settledPureEntry) {
        current.targets.append(contentsOf: resolvedTargets)
        current.lastEntryID = row.entryID
        current.pureEntry = current.pureEntry && row.settledPureEntry
        pending = current
      } else {
        flushPending()
        pending = PendingCard(
          anchor: row,
          groupKey: row.entryID + ":" + row.itemID,
          targets: resolvedTargets,
          lastEntryID: row.entryID,
          pureEntry: row.settledPureEntry
        )
      }
    }

    flushPending()
    return result
  }

  private static func nonEmpty(_ value: String?) -> String? {
    guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
      return nil
    }
    return trimmed
  }

  private static func untitled() -> String {
    String(localized: "session.operation.untitled", bundle: .lody)
  }
}
