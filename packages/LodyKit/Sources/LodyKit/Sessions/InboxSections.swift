import Foundation

struct InboxSearchHits: Equatable, Sendable {
  var projectIds: [String] = []
  var sessions: [(id: String, snippet: String?)] = []

  static func == (left: InboxSearchHits, right: InboxSearchHits) -> Bool {
    left.projectIds == right.projectIds
      && left.sessions.map(\.id) == right.sessions.map(\.id) && left.sessions.map(\.snippet) == right.sessions.map(\.snippet)
  }
}

enum InboxSort: String, CaseIterable, Sendable {
  case name, activity, urgency
}

/// Project and pin-section priority is applied after each conversation has
/// resolved its own Tab attention. An unread chat uses the same dot as live work.
private struct ProjectTint {
  private(set) var value = ""

  mutating func include(_ tint: String, unread: Bool = false) {
    if tint == "danger" { value = tint }
    else if tint == "warning" && value != "danger" { value = tint }
    else if value.isEmpty && (tint == "blue" || unread) { value = "blue" }
  }
}

extension LodyListSection {
  var indexTint: String {
    if let precomputedTint { return precomputedTint }
    if let project { return project.tint }
    var tint = ProjectTint()
    for row in rows {
      tint.include(row.imageTint, unread: row.unread)
      tint.include(row.collapsedImageTint)
    }
    return tint.value
  }
}

enum InboxSections {
  static let chatId = "chat"
  static let pinnedId = "pinned"
  private static let groups = ["pinned", "attention", "live", "unread", "today", "yesterday", "week", "month", "older"]
  private static let day = 86_400_000.0

  static func inbox(
    _ catalog: SessionCatalog, keyword: String = "", now: Double = LodyRelativeTime.now()
  ) -> [LodyListSection] {
    let names = projectNames(catalog)
    let term = keyword.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let visible = catalog.sessions
      .filter { !$0.archived || !term.isEmpty }
      .filter { term.isEmpty || "\($0.title) \(place($0, names))".lowercased().contains(term) }
      .sorted(by: SessionRows.byActivity)
    let indexed = Dictionary(catalog.sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    let attention = SessionRows.conversationAttention(catalog.sessions, indexed: indexed)
    let todayStart = todayStartMs(now: now)
    var buckets: [String: [SessionRows.Family]] = [:]
    for family in SessionRows.tree(visible, indexed: indexed) {
      buckets[group(family.session, todayStart: todayStart), default: []].append(family)
    }
    return groups.compactMap { id in
      guard let families = buckets[id], !families.isEmpty else { return nil }
      let rows = SessionRows.treeRows(families, attention: attention) { session in
        var row = SessionRows.row(session, projectName: place(session, names), now: now)
        let state = SessionState(session)
        row.diff = [:]
        row.imageTint = state == .live || !state.badge.isEmpty ? state.tint : ""
        return row
      }
      guard !rows.isEmpty else { return nil }
      return section(id, header: String(localized: String.LocalizationValue("inbox.section." + id), bundle: .lody), rows: rows)
    }
  }

  /// One render uses the same overlaid catalog and filtered layout for the
  /// list, its actions and the read receipts. Never cache across revisions.
  struct HomeInput {
    let catalog: SessionCatalog
    let filter: HomeChatFilter
    let sessions: IndexedSessions
    let layout: StatusViewLayout?
    let statusRows: [String: StatusViewRow]
    let statusOrder: [String]
    let tabs: [SessionItem]
    let hasPending: Bool

    init(_ catalog: SessionCatalog, layout: StatusViewLayout?, filter: HomeChatFilter) {
      self.catalog = catalog
      self.filter = filter
      let index = catalog.preparedIndex.value ?? SessionIndex(catalog.sessions)
      let indexed = IndexedSessions(rows: catalog.sessions, positions: index.positions)
      sessions = indexed
      self.layout = layout.map { filter.filtered($0, sessions: indexed) }
      tabs = index.tabs.map { catalog.sessions[$0] }
      hasPending = index.hasPending
      var order: [String] = []
      statusRows = self.layout?.indexed { order.append($0) } ?? [:]
      statusOrder = order
    }
  }

  struct MarkAllReadPlan: Equatable, Sendable {
    struct Receipt: Equatable, Sendable {
      var sessionId: String
      var lastReadAt: Double
    }

    var conversationCount = 0
    var receipts: [Receipt] = []

    var isEmpty: Bool { receipts.isEmpty }
  }

  /// Plans the ordered read receipts for "Mark all as read" in the current non-archived Chats scope.
  /// Mirrors desktop `planSidebarMarkAllRead`: covers every scoped non-archived conversation (including
  /// collapsed groups, folded openers and rows beyond `settledLimit`), respects local viewed watermarks,
  /// includes woken snoozes from `layout`, and orders unread open internal Tabs before their parent
  /// conversation so child unread dots clear cleanly without racing parent rollup.
  static func markAllReadPlan(
    _ catalog: SessionCatalog,
    owner: String? = nil,
    layout: StatusViewLayout? = nil,
    filter: HomeChatFilter = HomeChatFilter()
  ) -> MarkAllReadPlan {
    markAllReadPlan(HomeInput(catalog, layout: layout, filter: filter), owner: owner)
  }

  static func markAllReadPlan(
    _ input: HomeInput, owner: String?, sessionIds: Set<String>? = nil
  ) -> MarkAllReadPlan {
    let catalog = input.catalog
    let indexed = input.sessions
    let filter = input.filter
    let effectiveLayout = input.layout

    var scopedIds = input.statusOrder
    if effectiveLayout == nil {
      var seenScoped: Set<String> = []
      func appendScoped(_ id: String) {
        if seenScoped.insert(id).inserted { scopedIds.append(id) }
      }
      var visible = catalog.sessions.filter { !$0.archived && !$0.pending }
      if !filter.isEmpty {
        visible = visible.filter { filter.matches($0) }
      }
      var families = SessionRows.tree(visible, indexed: input.sessions, parents: catalog.statusView?.parents)
      if let owner, filter.ownerIds.isEmpty {
        families.removeAll { $0.session.userId != owner && !$0.children.contains { $0.userId == owner } }
      }
      for family in families {
        appendScoped(family.session.id)
        for child in family.children { appendScoped(child.id) }
      }
    }
    if let sessionIds {
      let existing = Set(scopedIds)
      scopedIds = scopedIds.filter { sessionIds.contains($0) } + sessionIds.filter { !existing.contains($0) }
    }

    var tabsByOwner: [String: [SessionItem]] = [:]
    for tab in input.tabs where !tab.isTabClosed && !tab.pending {
      let rootId = DirectoryTabs.root(tab, indexed: indexed)
      guard let root = indexed[rootId], !SessionRows.isTab(root), !root.archived, root.machineId == tab.machineId else { continue }
      tabsByOwner[rootId, default: []].append(tab)
    }

    var receipts: [MarkAllReadPlan.Receipt] = []
    var receiptIndex: [String: Int] = [:]
    var conversationCount = 0

    func addReceipt(sessionId: String, at timestamp: Double) {
      guard timestamp.isFinite else { return }
      if let index = receiptIndex[sessionId] {
        receipts[index].lastReadAt = max(receipts[index].lastReadAt, timestamp)
      } else {
        receiptIndex[sessionId] = receipts.count
        receipts.append(.init(sessionId: sessionId, lastReadAt: timestamp))
      }
    }

    for id in scopedIds {
      guard let session = indexed[id], !session.archived, !SessionRows.isTab(session), !session.pending else { continue }
      var conversationUnread = false

      if let tabs = tabsByOwner[id] {
        for tab in tabs where SessionRows.needsEmphasis(tab) {
          guard let tabAt = tab.unreadAt, tabAt.isFinite else { continue }
          addReceipt(sessionId: tab.id, at: tabAt)
          conversationUnread = true
        }
      }

      var ownWatermark: Double?
      if SessionRows.needsEmphasis(session), let messageAt = session.unreadAt, messageAt.isFinite {
        ownWatermark = messageAt
      }
      if let row = input.statusRows[id], row.unread, row.activityAt.isFinite {
        let notReadRemotely = row.activityAt > (session.lastReadAt ?? -.infinity)
        let notViewedLocally = session.lastViewedMessageAt.map { $0 < row.activityAt } ?? true
        if notReadRemotely && notViewedLocally {
          ownWatermark = max(ownWatermark ?? -.infinity, row.activityAt)
        }
      }
      if let ownWatermark {
        addReceipt(sessionId: session.id, at: ownWatermark)
        conversationUnread = true
      }

      if conversationUnread {
        conversationCount += 1
      }
    }

    return MarkAllReadPlan(conversationCount: conversationCount, receipts: receipts)
  }

  /// Home in the view menu's grouping; archived chats are hidden. With the runtime's Status view
  /// `layout`, the Pinned area (every grouping) and the Status grouping's Focus / Later / Settled
  /// tiers list exactly its sections and rows in its order; only time and project buckets are
  /// grouped here. Without it (a runtime or cache older than the layout) Pinned is the flagged
  /// families and Status falls back to time buckets, since Swift never classifies tiers itself.
  /// - Parameter owner: when set ("My tasks"), time and project buckets list only families with
  ///   chats owned by this user id; the layout is already scoped by the runtime.
  static func home(
    _ catalog: SessionCatalog, grouping: HomeGrouping, owner: String? = nil, layout: StatusViewLayout? = nil,
    revealedBySection: [String: Int] = [:], now: Double = LodyRelativeTime.now(),
    projects: ProjectGroups? = nil, filter: HomeChatFilter = HomeChatFilter(), clockOffset: Double = 0,
    allowCreate: Bool = false, allowArchive: Bool = true, allSessions: [SessionItem] = []
  ) -> [LodyListSection] {
    home(HomeInput(catalog, layout: layout, filter: filter), grouping: grouping, owner: owner,
         revealedBySection: revealedBySection, now: now, projects: projects, clockOffset: clockOffset,
         allowCreate: allowCreate, allowArchive: allowArchive, allSessions: allSessions)
  }

  static func home(
    _ input: HomeInput, grouping: HomeGrouping, owner: String?, revealedBySection: [String: Int] = [:],
    now: Double, projects: ProjectGroups?, clockOffset: Double = 0,
    allowCreate: Bool = false, allowArchive: Bool = true, allSessions: [SessionItem] = []
  ) -> [LodyListSection] {
    let catalog = input.catalog
    let filter = input.filter
    let effectiveLayout = input.layout
    let needsFamilies = !(grouping == .status && effectiveLayout != nil)
    var home = HomeRows(input, now: now, clockOffset: clockOffset, owner: owner, buildFamilies: needsFamilies,
                        allowCreate: allowCreate, allowArchive: allowArchive,
                        allSessions: allSessions.isEmpty ? catalog.sessions : allSessions)
    let pinned: [LodyListSection]
    if let layout = effectiveLayout {
      pinned = pinnedArea(layout, home: home, sections: catalog.pinSections.map(\.id), revealedBySection: revealedBySection)
      if grouping == .status {
        let pending = input.hasPending ? pendingFamilies(catalog, home: home, owner: owner, pinnedIds: layout.pinnedIds, filter: filter) : []
        return pinned + tiers(layout, home: home, pending: pending, revealedBySection: revealedBySection)
      }
    } else {
      // Older catalogs pin whole families by flag and fall back to time buckets.
      func isPinned(_ family: SessionRows.Family) -> Bool { family.session.pinned || family.children.contains(where: \.pinned) }
      let pins = home.families.filter(isPinned)
      let revealed = max(0, revealedBySection[pinnedId] ?? 0)
      var pinRows = home.rows(pins, maxRoots: previewLimit + revealed)
      let totalRoots = pins.count
      let firstHiddenRootId = totalRoots > previewLimit + revealed ? pins[previewLimit + revealed].session.id : nil
      appendCapRows(&pinRows, sectionId: pinnedId, totalRoots: totalRoots, cap: previewLimit, revealed: revealed)
      if !filter.isEmpty {
        let totalPinned = catalog.sessions.filter { !$0.archived && !SessionRows.isTab($0) && $0.pinned && (owner == nil || $0.userId == owner) }
        let hiddenPinned = totalPinned.filter { !filter.matches($0) }.count
        if hiddenPinned > 0 {
          var hidden = LodyListRow()
          hidden.id = hiddenRowPrefix + pinnedId
          hidden.title = String.localizedStringWithFormat(String(localized: "home.pins.hidden", bundle: .lody), hiddenPinned)
          pinRows.append(hidden)
        }
      }
      if pinRows.isEmpty {
        pinned = []
      } else {
        var pinnedSection = section(pinnedId, header: String(localized: "inbox.section.pinned", bundle: .lody), rows: pinRows)
        pinnedSection.precomputedTint = tintOf(home.rows(pins))
        pinnedSection.firstHiddenRootId = firstHiddenRootId
        let pinAllIds = pins.flatMap { [$0.session] + $0.children }.map(\.id)
        pinnedSection.actionSessionIds = pinAllIds
        pinnedSection.headerMenu = [markReadAction(hasUnread: home.hasUnread(pinAllIds))]
        pinned = [pinnedSection]
      }
      home.families.removeAll(where: isPinned)
    }
    var sections = pinned + (
      grouping == .project
        ? (projects ?? ProjectGroups()).sections(home, revealedBySection: revealedBySection)
        : timeline(home, revealedBySection: revealedBySection)
    )
    if let layout = effectiveLayout {
      if !layout.later.isEmpty {
        sections.append(laterSection(layout, home: home))
      }
      sections.append(settledSection(layout, home: home, revealed: max(0, revealedBySection[settledId] ?? 0)))
    }
    return sections
  }

  // MARK: Status view layout

  static let focusId = "focus"
  static let laterId = "later"
  static let settledId = "settled"
  /// A user pin section's list id; the default section keeps `pinnedId`.
  static let pinSectionPrefix = "pinned:"
  /// Later and Settled start collapsed (device-local, `ChatGroupFolds`).
  static let collapsedByDefault: Set<String> = [laterId, settledId]
  /// Non-Settled capped sections (Pinned, Time, Project) fold past 5 top-level roots.
  static let previewLimit = 5
  /// Settled conversations beyond this many top-level rows fold behind "Show more".
  static let settledLimit = 20
  static let moreRowPrefix = "view:more:"
  static let lessRowPrefix = "view:less:"
  static let placeholderRowPrefix = "placeholder:"
  /// The "N hidden in this view" line under a pin section.
  static let hiddenRowPrefix = "view:hidden:"
  /// Section header menu actions (`sectionAction`).
  static let sectionActions = (create: "section:new", rename: "section:rename", up: "section:up", down: "section:down", delete: "section:delete")
  static let moreSectionActions = (
    markRead: "section:markRead",
    newChat: "section:newChat",
    archive30: "section:archive:30",
    archive7: "section:archive:7",
    archiveAll: "section:archive:all",
    archiveProject: "section:archiveProject"
  )
  /// Status row actions (`rowAction`); `later` opens the Later sheet.
  static let statusActions = (settle: "status:settle", later: "status:later", focus: "status:focus")

  /// Excludes any candidate whose lifecycle tree reaches an unarchived non-Tab session outside
  /// `candidates`, and drops descendants already covered by another safe candidate.
  static func safeBatchArchiveTargets(candidates: [String], sessions: [SessionItem]) -> [String] {
    guard !candidates.isEmpty else { return [] }
    let candidateSet = Set(candidates)
    let byId = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    var childrenByOwner: [String: [String]] = [:]
    for session in sessions {
      for owner in [session.parentSessionId, session.openedBySessionId, session.openedByRootSessionId] {
        guard let owner, !owner.isEmpty, owner != session.id else { continue }
        childrenByOwner[owner, default: []].append(session.id)
      }
    }
    func lifecycleIds(of root: String) -> [String] {
      var queue = [root]
      var seen: Set<String> = [root]
      var idx = 0
      while idx < queue.count {
        let current = queue[idx]
        idx += 1
        for child in childrenByOwner[current] ?? [] where seen.insert(child).inserted {
          queue.append(child)
        }
      }
      return queue
    }
    var lifecycles: [String: [String]] = [:]
    var safe: [String] = []
    for id in candidates {
      let tree = lifecycleIds(of: id)
      lifecycles[id] = tree
      let unsafe = tree.contains { memberId in
        guard memberId != id, !candidateSet.contains(memberId), let member = byId[memberId] else { return false }
        return !member.archived && !SessionRows.isTab(member)
      }
      if !unsafe { safe.append(id) }
    }
    let safeSet = Set(safe)
    var covered: Set<String> = []
    for id in safe {
      for memberId in lifecycles[id] ?? [] where memberId != id && safeSet.contains(memberId) {
        covered.insert(memberId)
      }
    }
    return safe.filter { !covered.contains($0) }
  }

  /// Resolves the settled batch-archive target ids for `days` (`nil` = all manageable settled rows).
  static func settledArchiveTargets(
    _ layout: StatusViewLayout,
    sessions: [SessionItem],
    now: Double,
    days: Int? = nil
  ) -> [String] {
    let byId = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    let cutoff = days.map { now - Double($0) * day }
    let candidates = layout.settled.flatMap(\.family).compactMap { row -> String? in
      guard row.canManage, let session = byId[row.id], !session.archived,
            let settledAt = session.settledAt, settledAt.isFinite, settledAt > 0 else { return nil }
      if let cutoff, !(settledAt < cutoff) { return nil }
      return row.id
    }
    return safeBatchArchiveTargets(candidates: candidates, sessions: sessions)
  }

  private static func tintOf(_ rows: [LodyListRow]) -> String {
    var tint = ProjectTint()
    for row in rows {
      tint.include(row.imageTint, unread: row.unread)
      tint.include(row.collapsedImageTint)
    }
    return tint.value
  }

  private static func appendCapRows(
    _ rows: inout [LodyListRow], sectionId: String, totalRoots: Int, cap: Int, revealed: Int
  ) {
    if totalRoots > cap + revealed {
      var more = LodyListRow()
      more.id = moreRowPrefix + sectionId
      more.title = String(localized: "home.group.showMore", bundle: .lody)
      more.action = true
      rows.append(more)
    }
    if revealed > 0 && totalRoots > cap {
      var less = LodyListRow()
      less.id = lessRowPrefix + sectionId
      less.title = String(localized: "home.group.showLess", bundle: .lody)
      less.action = true
      rows.append(less)
    }
  }

  private static func markReadAction(hasUnread: Bool) -> LodyListAction {
    var action = listAction(moreSectionActions.markRead, "home.view.markAllRead", "checkmark.circle")
    action.disabled = !hasUnread
    return action
  }

  /// `sections` are the pin section definitions in render order; Move Up / Move Down follow them.
  private static func pinnedArea(
    _ layout: StatusViewLayout, home: HomeRows, sections: [String], revealedBySection: [String: Int]
  ) -> [LodyListSection] {
    let userSections = sections.isEmpty ? layout.pinned.compactMap(\.sectionId) : sections
    let manages = layout.canManageSections
    return layout.pinned.map { pinned in
      let area = StatusViewArea.pinned(pinned.sectionId)
      let header = pinned.sectionId == nil
        ? String(localized: "inbox.section.pinned", bundle: .lody)
        : pinned.name ?? ""
      let revealed = max(0, revealedBySection[area.sectionId] ?? 0)
      let allIds = pinned.rows.flatMap(\.family).map(\.id)
      let existingRoots = pinned.rows.filter { home.sessions[$0.id] != nil }
      let maxRoots = previewLimit + revealed
      let firstHiddenRootId = existingRoots.count > maxRoots ? existingRoots[maxRoots].id : nil
      var rows = layoutRows(pinned.rows, home: home, maxRoots: maxRoots, customPin: pinned.sectionId != nil)
      appendCapRows(&rows, sectionId: area.sectionId, totalRoots: existingRoots.count, cap: previewLimit, revealed: revealed)
      if pinned.hiddenCount > 0 {
        var hidden = LodyListRow()
        hidden.id = hiddenRowPrefix + area.sectionId
        hidden.title = String.localizedStringWithFormat(String(localized: "home.pins.hidden", bundle: .lody), pinned.hiddenCount)
        rows.append(hidden)
      }
      var result = section(area.sectionId, header: header, rows: rows)
      // Keep the label even when its rows are hidden: an empty user section stays a drop target.
      result.keepsEmpty = pinned.sectionId != nil
      result.headerValue = String(allIds.count)
      result.precomputedTint = tintOf(layoutRows(pinned.rows, home: home, customPin: pinned.sectionId != nil))
      result.firstHiddenRootId = firstHiddenRootId
      result.actionSessionIds = allIds
      var menu = [markReadAction(hasUnread: home.hasUnread(allIds))]
      if manages {
        var group = LodyListAction()
        group.inline = true
        group.children = sectionMenu(pinned.sectionId, among: userSections)
        menu.append(group)
      }
      result.headerMenu = menu
      return result
    }
  }

  private static func sectionMenu(_ id: String?, among sections: [String]) -> [LodyListAction] {
    var items = [listAction(sectionActions.create, "home.pins.newSection", "plus")]
    guard let id, let position = sections.firstIndex(of: id) else { return items }
    items.append(listAction(sectionActions.rename, "home.pins.rename", "pencil"))
    if position > 0 { items.append(listAction(sectionActions.up, "home.pins.moveUp", "arrow.up")) }
    if position < sections.count - 1 { items.append(listAction(sectionActions.down, "home.pins.moveDown", "arrow.down")) }
    var delete = listAction(sectionActions.delete, "home.pins.delete", "trash")
    delete.destructive = true
    items.append(delete)
    return items
  }

  private static func tiers(
    _ layout: StatusViewLayout, home: HomeRows, pending: [SessionRows.Family], revealedBySection: [String: Int]
  ) -> [LodyListSection] {
    func header(_ key: String) -> String { String(localized: String.LocalizationValue("home.status." + key), bundle: .lody) }
    // Creations the catalog has not read back yet have no layout row; they open at the top of Focus.
    var focus = section(focusId, header: header("focus"), rows: home.rows(pending) + layoutRows(layout.focus, home: home))
    focus.keepsEmpty = true
    let focusIds = pending.flatMap { [$0.session] + $0.children }.map(\.id) + layout.focus.flatMap(\.family).map(\.id)
    focus.headerValue = String(focusIds.count)
    focus.actionSessionIds = focusIds
    focus.headerMenu = [markReadAction(hasUnread: home.hasUnread(focusIds))]
    let later = laterSection(layout, home: home)
    let settled = settledSection(layout, home: home, revealed: max(0, revealedBySection[settledId] ?? 0))
    return [focus, later, settled]
  }

  /// Snoozed conversations ordered by soonest wake-up, with countdowns on placed rows.
  private static func laterSection(_ layout: StatusViewLayout, home: HomeRows) -> LodyListSection {
    let ids = layout.later.flatMap(\.family).map(\.id)
    var later = section(laterId, header: String(localized: "home.status.later", bundle: .lody), rows: layoutRows(layout.later, home: home))
    later.headerValue = String(ids.count)
    later.actionSessionIds = ids
    later.headerMenu = [markReadAction(hasUnread: home.hasUnread(ids))]
    return later
  }

  /// Settled, newest settle first as the runtime orders it, grouping siblings under a dimmed
  /// placeholder for their unsettled parent, and folding past `settledLimit` top-level roots.
  private static func settledSection(
    _ layout: StatusViewLayout, home: HomeRows, revealed: Int
  ) -> LodyListSection {
    enum Group {
      case single(StatusViewRow)
      case placeholder(parentId: String, rows: [StatusViewRow])
    }
    let settledIds = Set(layout.settled.flatMap(\.family).map(\.id))
    var groups: [Group] = []
    var groupIndex: [String: Int] = [:]
    for row in layout.settled {
      if let parentId = row.placeholderParentId,
         let parent = home.sessions[parentId],
         !parent.archived,
         !settledIds.contains(parentId) {
        if let index = groupIndex[parentId], case let .placeholder(_, existing) = groups[index] {
          groups[index] = .placeholder(parentId: parentId, rows: existing + [row])
        } else {
          groupIndex[parentId] = groups.count
          groups.append(.placeholder(parentId: parentId, rows: [row]))
        }
      } else {
        groups.append(.single(row))
      }
    }
    let totalRoots = groups.count
    let visibleGroups = groups.prefix(settledLimit + revealed)
    var rows: [LodyListRow] = []
    for group in visibleGroups {
      switch group {
      case let .single(row):
        rows.append(contentsOf: layoutRows([row], home: home))
      case let .placeholder(parentId, childrenRows):
        guard let parent = home.sessions[parentId] else { continue }
        let placeholderId = placeholderRowPrefix + parentId
        let flattened = childrenRows.flatMap(\.family)
        let builtKids = flattened.compactMap { source -> LodyListRow? in
          guard let session = home.sessions[source.id],
                var row = home.rows([(session, [])], usingLayoutTime: true).first else { return nil }
          row = decorate(row, source, session, now: home.now, customPin: false, clockOffset: home.clockOffset)
          row.parentId = placeholderId
          row.treeParent = false
          row.childCount = 0
          return row
        }
        guard !builtKids.isEmpty else { continue }
        var placeholder = LodyListRow()
        placeholder.id = placeholderId
        placeholder.placeholderTargetId = parentId
        placeholder.title = SessionRows.row(parent, includeTime: false).title
        placeholder.treeParent = true
        placeholder.childCount = builtKids.count
        rows.append(placeholder)
        for index in builtKids.indices {
          var kid = builtKids[index]
          kid.lastChild = index == builtKids.count - 1
          rows.append(kid)
        }
      }
    }
    appendCapRows(&rows, sectionId: settledId, totalRoots: totalRoots, cap: settledLimit, revealed: revealed)
    var settled = section(settledId, header: String(localized: "home.status.settled", bundle: .lody), rows: rows)
    settled.keepsEmpty = true
    let allIds = layout.settled.flatMap(\.family).map(\.id)
    settled.headerValue = String(allIds.count)
    settled.actionSessionIds = allIds
    var menu = [markReadAction(hasUnread: home.hasUnread(allIds))]
    if home.allowArchive {
      let allTargets = settledArchiveTargets(layout, sessions: home.allSessions, now: home.now)
      if !allTargets.isEmpty {
        let older30 = settledArchiveTargets(layout, sessions: home.allSessions, now: home.now, days: 30)
        let older7 = settledArchiveTargets(layout, sessions: home.allSessions, now: home.now, days: 7)
        var archive30 = listAction(moreSectionActions.archive30, "home.section.archiveOlder", "archivebox")
        archive30.title = String.localizedStringWithFormat(String(localized: "home.section.archiveOlder", bundle: .lody), 30)
        archive30.disabled = older30.isEmpty
        var archive7 = listAction(moreSectionActions.archive7, "home.section.archiveOlder", "archivebox")
        archive7.title = String.localizedStringWithFormat(String(localized: "home.section.archiveOlder", bundle: .lody), 7)
        archive7.disabled = older7.isEmpty
        let archiveAll = listAction(moreSectionActions.archiveAll, "home.section.archiveAll", "archivebox")
        var allGroup = LodyListAction()
        allGroup.inline = true
        allGroup.children = [archiveAll]
        var submenu = listAction("", "session.action.archive", "archivebox")
        submenu.children = [archive30, archive7, allGroup]
        menu.append(submenu)
      }
    }
    settled.headerMenu = menu
    return settled
  }

  /// Quiet amber alarm mark after a snooze expires (up to 24h, until opened or moved).
  static func markWoken(_ row: LodyListRow, _ source: StatusViewRow, _ session: SessionItem) -> LodyListRow {
    guard source.woken, row.valueSymbol.isEmpty else { return row }
    if let wokeAt = session.snoozedUntil, wokeAt.isFinite,
       let viewed = session.lastViewedMessageAt, viewed >= wokeAt {
      return row
    }
    var row = row
    row.valueSymbol = "alarm"
    row.valueSymbolTint = "warning"
    let woken = String(localized: "home.status.woken", bundle: .lody)
    row.accessibilityValue = [woken, row.accessibilityValue].filter { !$0.isEmpty }.joined(separator: ", ")
    return row
  }

  /// A Focus or pinned row quiet for seven days shows a subtle moon before its age; it is only a
  /// mark (the runtime never settles it for being quiet).
  static func markIdle(_ row: LodyListRow, _ source: StatusViewRow) -> LodyListRow {
    guard source.idle, row.valueSymbol.isEmpty else { return row }
    var row = row
    row.valueSymbol = "moon.zzz"
    let idle = String(localized: "home.status.idle", bundle: .lody)
    row.accessibilityValue = [idle, row.accessibilityValue].filter { !$0.isEmpty }.joined(separator: ", ")
    return row
  }

  /// Rows in the layout's order. Session content (title, project, PR, status mark) comes from the
  /// catalog; unread, activity time, the Later countdown and the offered actions come from the
  /// layout row. Rows the catalog does not have are skipped.
  private static func pendingFamilies(
    _ catalog: SessionCatalog, home: HomeRows, owner: String?, pinnedIds: Set<String>, filter: HomeChatFilter
  ) -> [SessionRows.Family] {
    guard catalog.sessions.contains(where: { !$0.archived && $0.pending && !pinnedIds.contains($0.id) && home.index[$0.id] == nil }) else {
      return []
    }
    var visible = catalog.sessions.filter { !$0.archived }.sorted { $0.activityAt > $1.activityAt }
    if !filter.isEmpty {
      visible = visible.filter { filter.matches($0) }
    }
    var families = SessionRows.tree(visible, indexed: home.sessions, parents: catalog.statusView?.parents)
    if let owner, filter.ownerIds.isEmpty {
      families.removeAll { $0.session.userId != owner && !$0.children.contains { $0.userId == owner } }
    }
    if !pinnedIds.isEmpty {
      families.removeAll { pinnedIds.contains($0.session.id) }
      for i in families.indices {
        families[i].children.removeAll { pinnedIds.contains($0.id) }
      }
    }
    return families.filter { $0.session.pending && home.index[$0.session.id] == nil }
  }

  private static func layoutRows(
    _ rows: [StatusViewRow], home: HomeRows, maxRoots: Int = .max, customPin: Bool = false
  ) -> [LodyListRow] {
    var families: [SessionRows.Family] = []
    if maxRoots < .max { families.reserveCapacity(min(rows.count, maxRoots)) }
    for row in rows {
      guard let session = home.sessions[row.id] else { continue }
      families.append((session, row.children.flatMap(\.family).compactMap { home.sessions[$0.id] }))
      if families.count >= maxRoots { break }
    }
    return home.rows(families, maxRoots: maxRoots, usingLayoutTime: true).map { row in
      guard let source = home.index[row.id], let session = home.sessions[row.id] else { return row }
      return decorate(row, source, session, now: home.now, customPin: customPin, clockOffset: home.clockOffset)
    }
  }

  private static let settleAction = listAction(statusActions.settle, "home.status.settle", "checkmark.circle")
  private static let focusSwipe = [settleAction, listAction(statusActions.later, "home.status.later", "clock")]
  private static let settledSwipe = [SessionRows.archive(false), listAction(statusActions.focus, "home.status.focus", "arrow.uturn.backward.circle")]
  private static let pinSwipe = [SessionRows.pin(false)]
  private static let unpinSwipe = [SessionRows.pin(true)]

  static func decorate(
    _ row: LodyListRow, _ source: StatusViewRow, _ session: SessionItem, now: Double,
    customPin: Bool = false, clockOffset: Double = 0
  ) -> LodyListRow {
    var row = row
    // `row.unread` arrives with the conversation's own and its internal Tabs' unread output
    // (`SessionRows.treeRows`); the layout adds a woken snooze. Either keeps the dot.
    let tabsOrOwn = row.unread
    if source.activityAt.isFinite {
      (row.value, row.accessibilityValue) = LodyRelativeTime.rowLabels(source.activityAt, now: now)
      // The local viewed watermark clears emphasis before the read receipt syncs, as elsewhere.
      row.unread = tabsOrOwn || (source.unread && (session.lastViewedMessageAt.map { $0 < source.activityAt } ?? true))
    } else {
      row.unread = tabsOrOwn || source.unread
    }
    if source.tier == .later, !source.followsParent, let until = source.snoozedUntil, let countdown = StatusViewFormat.countdown(until: until, now: now) {
      row.value = countdown
      row.valueSymbol = "clock"
      let deviceUntil = until - clockOffset
      let date = Date(timeIntervalSince1970: deviceUntil / 1000).formatted(date: .abbreviated, time: .shortened)
      row.accessibilityValue = String.localizedStringWithFormat(String(localized: "home.status.returns", bundle: .lody), date)
    }
    row.pinned = source.tier == .pinned && !customPin && !source.followsParent && session.pinned
    switch source.tier {
    case .focus, .later: row.actions = focusSwipe
    case .settled: row.actions = settledSwipe
    case .pinned: row.actions = [settleAction]
    }
    // Pin moves into the status menu beside Move to section; the rest of the menu stays.
    row.menuActions.removeAll { $0.id == "pin" }
    return markIdle(markWoken(restrict(row, source), source, session), source)
  }

  /// Offers only what the layout row permits: pin and unpin need `canPrefer`; status actions and
  /// session management (Settle, Later, Archive, Rename, Delete) need `canManage`, which a read-only
  /// member or a conversation on a machine the user cannot manage never has. A row its parent places
  /// has neither Later nor a pin. Share and Mark Read stay.
  static func restrict(_ row: LodyListRow, _ source: StatusViewRow) -> LodyListRow {
    var row = row
    row.leadingActions = source.canPin ? (row.pinned ? unpinSwipe : pinSwipe) : []
    if source.followsParent { row.actions.removeAll { $0.id == statusActions.later } }
    return restrict(row, canManage: source.canManage, canPrefer: source.canPin)
  }

  private static func filterReadOnlyActions(_ actions: [LodyListAction]) -> [LodyListAction] {
    actions.compactMap { action in
      if !action.children.isEmpty {
        let kept = filterReadOnlyActions(action.children)
        guard !kept.isEmpty else { return nil }
        var copy = action
        copy.children = kept
        return copy
      }
      return action.id == moreSectionActions.markRead ? action : nil
    }
  }

  static func readOnly(_ sections: [LodyListSection]) -> [LodyListSection] {
    sections.map { section in
      var section = section
      section.headerMenu = filterReadOnlyActions(section.headerMenu)
      section.rows = section.rows.map { restrict($0, canManage: false, canPrefer: false) }
      return section
    }
  }

  private static func restrict(_ row: LodyListRow, canManage: Bool, canPrefer: Bool) -> LodyListRow {
    var row = row
    let managed = ["archive", "rename", "delete", statusActions.settle, statusActions.later, statusActions.focus]
    func permits(_ action: LodyListAction) -> Bool {
      action.id == "pin" ? canPrefer : canManage || !managed.contains(action.id)
    }
    row.leadingActions = row.leadingActions.filter(permits)
    row.actions = row.actions.filter(permits)
    row.menuActions = row.menuActions.filter(permits)
    return row
  }

  private static func listAction(_ id: String, _ key: String, _ symbol: String) -> LodyListAction {
    var item = LodyListAction()
    item.id = id
    item.title = String(localized: String.LocalizationValue(key), bundle: .lody)
    item.symbol = symbol
    return item
  }

  /// The view menu's Archived switch: only archived chats, in activity buckets, newest first.
  /// No Pinned group; rows offer unarchive as their swipe action.
  static func archived(
    _ catalog: SessionCatalog, owner: String? = nil, now: Double = LodyRelativeTime.now(),
    filter: HomeChatFilter = HomeChatFilter()
  ) -> [LodyListSection] {
    let input = HomeInput(catalog, layout: nil, filter: filter)
    return timeline(HomeRows(input, now: now, owner: owner, archived: true), archived: true)
  }

  /// Activity buckets only (no pinned / status groups).
  private static func timeline(
    _ home: HomeRows, archived: Bool = false, revealedBySection: [String: Int] = [:]
  ) -> [LodyListSection] {
    let todayStart = todayStartMs(now: home.now)
    var buckets: [String: [SessionRows.Family]] = [:]
    for family in home.families {
      buckets[activityBucket(home.effectiveActivityAt(family.session), todayStart: todayStart), default: []].append(family)
    }
    return ["today", "yesterday", "week", "month", "older"].compactMap { id in
      guard let sessions = buckets[id], !sessions.isEmpty else { return nil }
      let revealed = archived ? 0 : max(0, revealedBySection[id] ?? 0)
      var rows = archived
        ? home.bucketRows(sessions)
        : home.bucketRows(Array(sessions.prefix(previewLimit + revealed)))
      if !archived {
        appendCapRows(&rows, sectionId: id, totalRoots: sessions.count, cap: previewLimit, revealed: revealed)
      }
      var result = section(id, header: String(localized: String.LocalizationValue("inbox.section." + id), bundle: .lody), rows: rows)
      if !archived {
        let allIds = sessions.flatMap { [$0.session] + $0.children }.map(\.id)
        result.actionSessionIds = allIds
        result.headerMenu = [markReadAction(hasUnread: home.hasUnread(allIds))]
      }
      return result
    }
  }

  /// One group per project, most recently active first; unassigned chats form the "Chat" group.
  /// The header names the project, so rows drop it from their detail line.
  /// Keep expanded groups for one projection within the current account and workspace.
  final class ProjectGroups {
    private let isCollapsed: (String) -> Bool
    private struct CacheKey: Equatable {
      let members: [Member]
      let revealed: Int
      let hasUnread: Bool
      let allowCreate: Bool
      let canArchiveProject: Bool
    }
    private typealias Entry = (key: CacheKey, section: LodyListSection)
    private var previous: [String: Entry] = [:]
    private var day: Date?

    init(isCollapsed: @escaping (String) -> Bool = { _ in false }) {
      self.isCollapsed = isCollapsed
    }

    /// Keep every layout input used by bucketRows here, including the display-only idle mark.
    private struct Member: Equatable {
      let session: SessionItem
      let isRoot: Bool
      let attention: SessionRows.ListAttention?
      let name: String?
      let repository: String?
      let canManage: Bool?
      let canPin: Bool?
      let followsParent: Bool
      let woken: Bool
      let idle: Bool
      let activityAt: Double?
      let unread: Bool
      let ageMinutes: Double?
    }

    fileprivate func sections(_ home: HomeRows, revealedBySection: [String: Int] = [:]) -> [LodyListSection] {
      var order: [String] = []
      var groups: [String: [SessionRows.Family]] = [:]
      for family in home.families {
        let key = home.projectKey(family.session)
        if groups[key] == nil { order.append(key) }
        groups[key, default: []].append(family)
      }
      let today = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: home.now / 1000))
      if day != today { previous.removeAll(); day = today }
      var next: [String: Entry] = [:]
      let result = order.compactMap { key -> LodyListSection? in
        guard let families = groups[key], let root = families.first?.session else { return nil }
        let id = "group:\(key)"
        let header = InboxSections.place(root, home.names)
        let folded = !header.isEmpty && isCollapsed(id)
        let revealed = max(0, revealedBySection[id] ?? 0)
        var members: [Member] = []
        var allIds: [String] = []
        var tint = ProjectTint()
        func include(_ session: SessionItem, root: Bool) {
          allIds.append(session.id)
          let attention = home.attention[session.id]
          if let attention { tint.include(attention.state.tint, unread: attention.emphasis) }
          guard !folded else { return }
          let source = home.index[session.id]
          let effectiveAt = home.effectiveActivityAt(session)
          let elapsed = home.now - effectiveAt
          members.append(Member(
            session: session, isRoot: root, attention: attention, name: home.names[session.projectId],
            repository: home.repositories[session.projectId], canManage: source?.canManage, canPin: source?.canPin,
            followsParent: source?.followsParent == true, woken: source?.woken == true, idle: source?.idle == true,
            activityAt: effectiveAt.isFinite ? effectiveAt : nil, unread: source?.unread == true,
            ageMinutes: elapsed.isFinite ? floor(elapsed / 60_000) : nil
          ))
        }
        for family in families {
          include(family.session, root: true)
          for child in family.children { include(child, root: false) }
        }
        let hasUnread = home.hasUnread(allIds)
        let isChatGroup = key == InboxSections.chatId
        let archiveCandidates = (!isChatGroup && home.allowArchive)
          ? allIds.filter { id in home.index[id]?.canManage ?? true }
          : []
        let canArchiveProject = !archiveCandidates.isEmpty && !InboxSections.safeBatchArchiveTargets(candidates: archiveCandidates, sessions: home.allSessions).isEmpty
        let cacheKey = CacheKey(
          members: members, revealed: revealed, hasUnread: hasUnread,
          allowCreate: home.allowCreate, canArchiveProject: canArchiveProject
        )
        if !folded, let old = previous[id], old.key == cacheKey {
          next[id] = old
          return old.section
        }
        var rows = folded ? [] : home.bucketRows(Array(families.prefix(previewLimit + revealed)), hidingProject: key)
        if !folded {
          appendCapRows(&rows, sectionId: id, totalRoots: families.count, cap: previewLimit, revealed: revealed)
        }
        var group = section(id, header: header, rows: rows)
        // Cross-project children contribute attention, never the project logo.
        group.project = .init(repository: home.repositories[key] ?? "", tint: tint.value)
        group.actionSessionIds = allIds
        var menu: [LodyListAction] = []
        if home.allowCreate {
          menu.append(listAction(moreSectionActions.newChat, "session.action.newChat", "square.and.pencil"))
        }
        menu.append(markReadAction(hasUnread: hasUnread))
        if canArchiveProject {
          var archiveGroup = LodyListAction()
          archiveGroup.inline = true
          archiveGroup.children = [listAction(moreSectionActions.archiveProject, "session.action.archive", "archivebox")]
          menu.append(archiveGroup)
        }
        group.headerMenu = menu
        if !folded { next[id] = (cacheKey, group) }
        return group
      }
      previous = next
      return result
    }
  }

  /// Shared row building for the Home groupings.
  fileprivate struct HomeRows {
    let index: [String: StatusViewRow]
    let now: Double
    let clockOffset: Double
    let names: [String: String]
    let repositories: [String: String]
    var families: [SessionRows.Family]
    let attention: [String: SessionRows.ListAttention]
    /// Every catalog session by id, archived included.
    let sessions: IndexedSessions
    let allSessions: [SessionItem]
    let allowCreate: Bool
    let allowArchive: Bool

    /// `archived` lists only archived chats (the view menu's Archived switch) instead of open ones.
    init(
      _ input: HomeInput, now: Double, clockOffset: Double = 0, owner: String?, archived: Bool = false, buildFamilies: Bool = true,
      allowCreate: Bool = false, allowArchive: Bool = true, allSessions: [SessionItem] = []
    ) {
      let catalog = input.catalog, filter = input.filter
      index = input.statusRows
      sessions = input.sessions
      self.allSessions = allSessions.isEmpty ? catalog.sessions : allSessions
      self.allowCreate = allowCreate
      self.allowArchive = allowArchive
      // Tab attention uses the unfiltered catalog, even under owner and machine filters.
      attention = SessionRows.conversationAttention(catalog.sessions, indexed: input.sessions, tabs: input.tabs, tabsOnly: !buildFamilies)
      self.now = now
      self.clockOffset = clockOffset
      names = InboxSections.projectNames(catalog)
      repositories = Dictionary(catalog.projects.compactMap { project in project.repoFullName.map { (project.id, $0) } }, uniquingKeysWith: { first, _ in first })
      guard buildFamilies else {
        families = []
        return
      }
      var visible = catalog.sessions.filter { $0.archived == archived }.sorted { left, right in
        let leftAt = input.statusRows[left.id]?.activityAt
        let rightAt = input.statusRows[right.id]?.activityAt
        let l = (leftAt?.isFinite == true ? leftAt : nil) ?? left.activityAt
        let r = (rightAt?.isFinite == true ? rightAt : nil) ?? right.activityAt
        return l > r
      }
      if !filter.isEmpty {
        // Per-session filtering: cross-machine / cross-owner matching children promote standalone if their opener is filtered out.
        visible = visible.filter { filter.matches($0) }
      }
      // Partition first. Removing a family after nesting also removes children
      // that belong in a different section from their parent.
      if let layout = input.layout, !archived {
        var lifted = layout.pinnedIds
        for row in layout.later { lifted.formUnion(row.family.map(\.id)) }
        for row in layout.settled { lifted.formUnion(row.family.map(\.id)) }
        visible.removeAll { lifted.contains($0.id) }
      }
      families = SessionRows.tree(visible, indexed: input.sessions, parents: archived ? nil : catalog.statusView?.parents)
      // Determine My tasks ownership on the complete family when no explicit multi-select owner filter is active.
      if let owner, filter.ownerIds.isEmpty {
        families.removeAll { $0.session.userId != owner && !$0.children.contains { $0.userId == owner } }
      }
    }

    func projectKey(_ session: SessionItem) -> String {
      SessionRows.isChat(session.projectId) ? chatId : session.projectId
    }

    func effectiveActivityAt(_ session: SessionItem) -> Double {
      if let row = index[session.id], row.activityAt.isFinite { return row.activityAt }
      return session.activityAt
    }

    func hasUnread(_ ids: [String]) -> Bool {
      for id in ids {
        if attention[id]?.emphasis == true { return true }
        guard let source = index[id], source.unread, let session = sessions[id] else { continue }
        if source.activityAt.isFinite {
          let notReadRemotely = source.activityAt > (session.lastReadAt ?? -.infinity)
          let notViewedLocally = session.lastViewedMessageAt.map { $0 < source.activityAt } ?? true
          if notReadRemotely && notViewedLocally { return true }
        } else {
          return true
        }
      }
      return false
    }

    /// Use the same quick action, wake-up time, and unread state across time, project and status lists.
    func bucketRows(_ families: [SessionRows.Family], hidingProject: String? = nil) -> [LodyListRow] {
      let rows = rows(families, hidingProject: hidingProject, usingLayoutTime: !index.isEmpty)
      guard !index.isEmpty else { return rows }
      return rows.map { row in
        guard let source = index[row.id] else { return row }
        var row = row
        let tabsOrOwn = row.unread
        if source.activityAt.isFinite {
          (row.value, row.accessibilityValue) = LodyRelativeTime.rowLabels(source.activityAt, now: now)
          let viewed = sessions[row.id]?.lastViewedMessageAt
          row.unread = tabsOrOwn || (source.unread && (viewed.map { $0 < source.activityAt } ?? true))
        } else {
          row.unread = tabsOrOwn || source.unread
        }
        row.actions = focusSwipe
        row = restrict(row, source)
        row.menuActions.removeAll { $0.id == "pin" }
        if let session = sessions[row.id] {
          row = markWoken(row, source, session)
        }
        return markIdle(row, source)
      }
    }

    func rows(
      _ families: [SessionRows.Family], hidingProject: String? = nil, maxRoots: Int = .max, usingLayoutTime: Bool = false
    ) -> [LodyListRow] {
      return SessionRows.treeRows(families, attention: attention, maxRoots: maxRoots) { session in
        let place = InboxSections.place(session, names)
        // decorate supplies both labels when the runtime provided a timestamp.
        let includeTime = !usingLayoutTime || index[session.id]?.activityAt.isFinite != true
        var row = SessionRows.row(session, projectName: place, now: now, includeTime: includeTime)
        if projectKey(session) != hidingProject {
          row.place = place
          row.placeIsChat = SessionRows.isChat(session.projectId)
        }
        row.repository = repositories[session.projectId] ?? ""
        row.placeIsRepo = !row.repository.isEmpty
        return row
      }
    }
  }

  static func search(
    _ catalog: SessionCatalog, hits: InboxSearchHits, query: String = "", now: Double = LodyRelativeTime.now()
  ) -> [LodyListSection] {
    let names = projectNames(catalog)
    let projectIds = Set(hits.projectIds)
    let snippets = Dictionary(hits.sessions.map { ($0.id, $0.snippet) }, uniquingKeysWith: { first, _ in first })
    let placed = catalog.statusView?.team.index ?? [:]
    let projects = catalog.projects.filter { projectIds.contains($0.id) }.map { project in
      var row = LodyListRow()
      row.id = "project:\(project.id)"
      row.title = project.name
      row.subtitle = project.rootPath
      row.image = "folder"
      row.action = true
      row.disclosure = true
      row.navigates = true
      row.menuActions = SessionRows.projectMenu(project)
      row.highlight = query
      return row
    }
    let sessions = catalog.sessions.filter { snippets[$0.id] != nil }.sorted(by: SessionRows.byActivity)
    let rows = SessionRows.treeRows(sessions, all: catalog.sessions) { session in
      var row = SessionRows.row(session, projectName: place(session, names), now: now)
      row.highlight = query
      if let snippet = snippets[session.id] ?? nil {
        row.subtitle = snippet
        row.subtitleMono = false
        row.wrapSubtitle = true
      }
      if placed[session.id]?.followsParent == true {
        row.leadingActions.removeAll { $0.id == "pin" }
        row.menuActions.removeAll { $0.id == "pin" }
      }
      return row
    }
    return [
      section("projects", header: String(localized: "inbox.section.projects", bundle: .lody), rows: projects),
      section("sessions", header: String(localized: "inbox.section.sessions", bundle: .lody), rows: rows),
    ].filter { !$0.rows.isEmpty }
  }

  static func match(_ catalog: SessionCatalog, keyword: String) -> InboxSearchHits {
    let term = keyword.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !term.isEmpty else { return InboxSearchHits() }
    let names = projectNames(catalog)
    let projects = catalog.projects.filter { !SessionRows.isChat($0.id) && $0.name.lowercased().contains(term) }
    let sessions = catalog.sessions
      .filter { "\($0.title) \(place($0, names))".lowercased().contains(term) }
      .sorted(by: SessionRows.byActivity)
    return InboxSearchHits(projectIds: projects.map(\.id), sessions: sessions.map { ($0.id, nil) })
  }

  static func isChatRow(_ id: String) -> Bool {
    ["chat", "toggle:chat", "view:chat", "project:chat"].contains(id)
  }

  static func sortProjects(_ projects: [SessionProject], sessions: [SessionItem], sort: InboxSort) -> [SessionProject] {
    let owned = projects.filter { !SessionRows.isChat($0.id) }
    var latest: [String: Double] = [:]
    var urgency: [String: Int] = [:]
    if sort != .name {
      for session in sessions where !session.archived {
        latest[session.projectId] = max(latest[session.projectId] ?? 0, session.activityAt)
        if sort == .urgency {
          let state = SessionState(session)
          let rank: Int
          if state == .attention || state == .failed { rank = 0 }
          else if state == .live { rank = 1 }
          else { rank = 2 }
          urgency[session.projectId] = min(urgency[session.projectId] ?? 2, rank)
        }
      }
    }
    return owned.sorted { left, right in
      if sort != .name {
        if sort == .urgency {
          let rank = (urgency[left.id] ?? 2) - (urgency[right.id] ?? 2)
          if rank != 0 { return rank < 0 }
        }
        let activity = (latest[right.id] ?? 0) - (latest[left.id] ?? 0)
        if activity != 0 { return activity < 0 }
      }
      return left.name.localizedCompare(right.name) == .orderedAscending
    }
  }

  static func activityBucket(_ value: Double, now: Double, calendar: Calendar = .current) -> String {
    activityBucket(value, todayStart: todayStartMs(now: now, calendar: calendar))
  }

  private static func todayStartMs(now: Double, calendar: Calendar = .current) -> Double {
    calendar.startOfDay(for: Date(timeIntervalSince1970: now / 1000)).timeIntervalSince1970 * 1000
  }

  private static func activityBucket(_ value: Double, todayStart: Double) -> String {
    if value.isNaN || value >= todayStart { return "today" }
    if value >= todayStart - day { return "yesterday" }
    if value >= todayStart - 7 * day { return "week" }
    if value >= todayStart - 30 * day { return "month" }
    return "older"
  }

  private static func group(_ session: SessionItem, todayStart: Double) -> String {
    if session.pinned { return pinnedId }
    let state = SessionState(session)
    if state == .attention || state == .failed { return "attention" }
    if state == .live { return "live" }
    if SessionRows.isUnread(session) { return "unread" }
    return activityBucket(session.activityAt, todayStart: todayStart)
  }

  fileprivate static func projectNames(_ catalog: SessionCatalog) -> [String: String] {
    Dictionary(catalog.projects.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
  }

  static func place(_ session: SessionItem, _ names: [String: String]) -> String {
    SessionRows.isChat(session.projectId) ? String(localized: "inbox.section.chat", bundle: .lody) : names[session.projectId] ?? ""
  }

  private static func section(_ id: String, header: String = "", rows: [LodyListRow]) -> LodyListSection {
    var section = LodyListSection()
    section.id = id
    section.header = header
    section.rows = rows
    return section
  }
}

extension StatusViewArea {
  /// The Home list section rendering this area.
  var sectionId: String {
    switch self {
    case .focus: InboxSections.focusId
    case .pinned(nil): InboxSections.pinnedId
    case .pinned(let id?): InboxSections.pinSectionPrefix + id
    }
  }

  init?(sectionId: String) {
    if sectionId == InboxSections.focusId {
      self = .focus
    } else if sectionId == InboxSections.pinnedId {
      self = .pinned(nil)
    } else if sectionId.hasPrefix(InboxSections.pinSectionPrefix) {
      self = .pinned(String(sectionId.dropFirst(InboxSections.pinSectionPrefix.count)))
    } else {
      return nil
    }
  }
}
