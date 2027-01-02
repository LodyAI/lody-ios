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
    for family in SessionRows.tree(visible, indexed: indexed, parents: catalog.statusView?.parents) {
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

  static func markAllReadPlan(_ input: HomeInput, owner: String?) -> MarkAllReadPlan {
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
      guard let session = indexed[id], !session.archived, !session.isAttachedConversation, !SessionRows.isTab(session), !session.pending else { continue }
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
    settledExpanded: Bool = false, now: Double = LodyRelativeTime.now(),
    projects: ProjectGroups? = nil, filter: HomeChatFilter = HomeChatFilter()
  ) -> [LodyListSection] {
    home(HomeInput(catalog, layout: layout, filter: filter), grouping: grouping, owner: owner,
         settledExpanded: settledExpanded, now: now, projects: projects)
  }

  static func home(
    _ input: HomeInput, grouping: HomeGrouping, owner: String?, settledExpanded: Bool,
    now: Double, projects: ProjectGroups?
  ) -> [LodyListSection] {
    let catalog = input.catalog
    let filter = input.filter
    let effectiveLayout = input.layout
    let needsFamilies = !(grouping == .status && effectiveLayout != nil)
    var home = HomeRows(input, now: now, owner: owner, buildFamilies: needsFamilies)
    let pinned: [LodyListSection]
    if let layout = effectiveLayout {
      pinned = pinnedArea(layout, home: home, sections: catalog.pinSections.map(\.id))
      if grouping == .status {
        let pending = input.hasPending ? pendingFamilies(catalog, home: home, owner: owner, pinnedIds: layout.pinnedIds, filter: filter) : []
        return pinned + tiers(layout, home: home, pending: pending, settledExpanded: settledExpanded)
      }
    } else {
      // Older catalogs pin whole families by flag and fall back to time buckets.
      func isPinned(_ family: SessionRows.Family) -> Bool { family.session.pinned || family.children.contains(where: \.pinned) }
      let pins = home.families.filter(isPinned)
      var pinRows = home.rows(pins)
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
      pinned = pinRows.isEmpty ? [] : [
        section(pinnedId, header: String(localized: "inbox.section.pinned", bundle: .lody), rows: pinRows)
      ]
      home.families.removeAll(where: isPinned)
    }
    var sections = pinned + (grouping == .project ? (projects ?? ProjectGroups()).sections(home) : timeline(home))
    if let layout = effectiveLayout {
      sections.append(settledSection(layout, home: home, expanded: settledExpanded))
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
  /// Settled conversations beyond this many top-level rows fold behind "Show all".
  static let settledLimit = 20
  static let settledMoreId = "view:settled"
  /// The "N hidden in this view" line under a pin section.
  static let hiddenRowPrefix = "view:hidden:"
  /// Section header menu actions (`sectionAction`).
  static let sectionActions = (create: "section:new", rename: "section:rename", up: "section:up", down: "section:down", delete: "section:delete")
  /// Status row actions (`rowAction`); `later` opens the Later sheet.
  static let statusActions = (settle: "status:settle", later: "status:later", focus: "status:focus")

  /// `sections` are the pin section definitions in render order; Move Up / Move Down follow them.
  private static func pinnedArea(
    _ layout: StatusViewLayout, home: HomeRows, sections: [String]
  ) -> [LodyListSection] {
    let userSections = sections.isEmpty ? layout.pinned.compactMap(\.sectionId) : sections
    let manages = layout.canManageSections
    return layout.pinned.map { pinned in
      let area = StatusViewArea.pinned(pinned.sectionId)
      let header = pinned.sectionId == nil
        ? String(localized: "inbox.section.pinned", bundle: .lody)
        : pinned.name ?? ""
      var rows = layoutRows(pinned.rows, home: home, customPin: pinned.sectionId != nil)
      if pinned.hiddenCount > 0 {
        var hidden = LodyListRow()
        hidden.id = hiddenRowPrefix + area.sectionId
        hidden.title = String.localizedStringWithFormat(String(localized: "home.pins.hidden", bundle: .lody), pinned.hiddenCount)
        rows.append(hidden)
      }
      var result = section(area.sectionId, header: header, rows: rows)
      // Keep the label even when its rows are hidden: an empty user section stays a drop target.
      result.keepsEmpty = pinned.sectionId != nil
      result.headerValue = String(pinned.rows.flatMap(\.family).count)
      if manages { result.headerMenu = sectionMenu(pinned.sectionId, among: userSections) }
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
    _ layout: StatusViewLayout, home: HomeRows, pending: [SessionRows.Family], settledExpanded: Bool
  ) -> [LodyListSection] {
    func header(_ key: String) -> String { String(localized: String.LocalizationValue("home.status." + key), bundle: .lody) }
    // Creations the catalog has not read back yet have no layout row; they open at the top of Focus.
    var focus = section(focusId, header: header("focus"), rows: home.rows(pending) + layoutRows(layout.focus, home: home))
    focus.keepsEmpty = true
    focus.headerValue = String(layout.focus.flatMap(\.family).count + pending.count)
    var later = section(laterId, header: header("later"), rows: layoutRows(layout.later, home: home))
    later.headerValue = String(layout.later.flatMap(\.family).count)
    let settled = settledSection(layout, home: home, expanded: settledExpanded)
    return [focus, later, settled]
  }

  /// Settled, newest settle first as the runtime orders it, folding past `settledLimit` roots. Rows
  /// keep their project label in every grouping.
  private static func settledSection(
    _ layout: StatusViewLayout, home: HomeRows, expanded: Bool
  ) -> LodyListSection {
    let roots = layout.settled.count
    var rows = layoutRows(layout.settled, home: home, maxRoots: expanded ? .max : settledLimit)
    if roots > settledLimit {
      var toggle = LodyListRow()
      toggle.id = settledMoreId
      toggle.title = expanded
        ? String(localized: "home.group.showLess", bundle: .lody)
        : String.localizedStringWithFormat(String(localized: "home.group.showAll", bundle: .lody), roots)
      toggle.action = true
      rows.append(toggle)
    }
    var settled = section(settledId, header: String(localized: "home.status.settled", bundle: .lody), rows: rows)
    settled.keepsEmpty = true
    settled.headerValue = String(layout.settled.flatMap(\.family).count)
    return settled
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
    var visible = catalog.sessions.filter { !$0.archived }.sorted { SessionRows.isMoreRecent($0.activityAt, than: $1.activityAt) }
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
      return decorate(row, source, session, now: home.now, customPin: customPin)
    }
  }

  private static let settleAction = listAction(statusActions.settle, "home.status.settle", "checkmark.circle")
  private static let focusSwipe = [settleAction, listAction(statusActions.later, "home.status.later", "clock")]
  private static let settledSwipe = [SessionRows.archive(false), listAction(statusActions.focus, "home.status.focus", "arrow.uturn.backward.circle")]
  private static let pinSwipe = [SessionRows.pin(false)]
  private static let unpinSwipe = [SessionRows.pin(true)]

  static func decorate(
    _ row: LodyListRow, _ source: StatusViewRow, _ session: SessionItem, now: Double, customPin: Bool = false
  ) -> LodyListRow {
    var row = row
    // `row.unread` arrives with the conversation's own and its internal Tabs' unread output
    // (`SessionRows.treeRows`); the layout adds a woken snooze. Either keeps the dot.
    let tabsOrOwn = row.unread
    let layoutUnread = !session.isAttachedConversation && source.unread
    if source.activityAt.isFinite {
      (row.value, row.accessibilityValue) = LodyRelativeTime.rowLabels(source.activityAt, now: now)
      // The local viewed watermark clears emphasis before the read receipt syncs, as elsewhere.
      row.unread = tabsOrOwn || (layoutUnread && (session.lastViewedMessageAt.map { $0 < source.activityAt } ?? true))
    } else {
      row.unread = tabsOrOwn || layoutUnread
    }
    if source.tier == .later, let until = source.snoozedUntil, let countdown = StatusViewFormat.countdown(until: until, now: now) {
      row.value = countdown
      row.valueSymbol = "clock"
      let date = Date(timeIntervalSince1970: until / 1000).formatted(date: .abbreviated, time: .shortened)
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
    return markIdle(restrict(row, source), source)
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

  static func readOnly(_ sections: [LodyListSection]) -> [LodyListSection] {
    sections.map { section in
      var section = section
      section.headerMenu = []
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
    return timeline(HomeRows(input, now: now, owner: owner, archived: true))
  }

  /// Activity buckets only (no pinned / status groups).
  private static func timeline(_ home: HomeRows) -> [LodyListSection] {
    let todayStart = todayStartMs(now: home.now)
    var buckets: [String: [SessionRows.Family]] = [:]
    for family in home.families {
      let bucket = home.isLiveRecent(family.session)
        ? "today"
        : activityBucket(home.activityAt(family.session), todayStart: todayStart)
      buckets[bucket, default: []].append(family)
    }
    return ["today", "yesterday", "week", "month", "older"].compactMap { id in
      guard let sessions = buckets[id], !sessions.isEmpty else { return nil }
      return section(id, header: String(localized: String.LocalizationValue("inbox.section." + id), bundle: .lody), rows: home.bucketRows(sessions))
    }
  }

  /// One group per project, most recently active first; unassigned chats form the "Chat" group.
  /// The header names the project, so rows drop it from their detail line.
  /// Keep expanded groups for one projection within the current account and workspace.
  final class ProjectGroups {
    private let isCollapsed: (String) -> Bool
    private typealias Entry = (members: [Member], section: LodyListSection)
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
      let idle: Bool
      let ageMinutes: Double?
    }

    fileprivate func sections(_ home: HomeRows) -> [LodyListSection] {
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
        var members: [Member] = []
        var tint = ProjectTint()
        func include(_ session: SessionItem, root: Bool) {
          let attention = home.attention[session.id]
          if let attention { tint.include(attention.state.tint, unread: attention.emphasis) }
          guard !folded else { return }
          let source = home.index[session.id]
          let elapsed = home.now - home.activityAt(session)
          members.append(Member(
            session: session, isRoot: root, attention: attention, name: home.names[session.projectId],
            repository: home.repositories[session.projectId], canManage: source?.canManage, canPin: source?.canPin,
            followsParent: source?.followsParent == true, idle: source?.idle == true,
            ageMinutes: elapsed.isFinite ? floor(elapsed / 60_000) : nil
          ))
        }
        for family in families {
          include(family.session, root: true)
          for child in family.children { include(child, root: false) }
        }
        if !folded, let old = previous[id], old.members == members {
          next[id] = old
          return old.section
        }
        let rows = folded ? [] : home.bucketRows(families, hidingProject: key)
        var group = section(id, header: header, rows: rows)
        // Cross-project children contribute attention, never the project logo.
        group.project = .init(repository: home.repositories[key] ?? "", tint: tint.value)
        if !folded { next[id] = (members, group) }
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
    let archived: Bool
    let recentActiveCutoff: Double
    let names: [String: String]
    let repositories: [String: String]
    var families: [SessionRows.Family]
    let attention: [String: SessionRows.ListAttention]
    let activity: [String: Double]
    let active: Set<String>
    /// Every catalog session by id, archived included.
    let sessions: IndexedSessions

    /// `archived` lists only archived chats (the view menu's Archived switch) instead of open ones.
    init(
      _ input: HomeInput, now: Double, owner: String?, archived: Bool = false, buildFamilies: Bool = true
    ) {
      let catalog = input.catalog, filter = input.filter
      index = input.statusRows
      sessions = input.sessions
      self.archived = archived
      recentActiveCutoff = InboxSections.todayStartMs(now: now) - InboxSections.day
      // Tab attention uses the unfiltered catalog, even under owner and machine filters.
      attention = SessionRows.conversationAttention(catalog.sessions, indexed: input.sessions, tabs: input.tabs, tabsOnly: !buildFamilies)
      activity = buildFamilies && !archived
        ? SessionRows.conversationActivity(catalog.sessions, indexed: input.sessions, tabs: input.tabs)
        : [:]
      active = buildFamilies && !archived
        ? SessionRows.conversationActive(catalog.sessions, indexed: input.sessions, tabs: input.tabs)
        : []
      self.now = now
      names = InboxSections.projectNames(catalog)
      repositories = Dictionary(catalog.projects.compactMap { project in project.repoFullName.map { (project.id, $0) } }, uniquingKeysWith: { first, _ in first })
      guard buildFamilies else {
        families = []
        return
      }
      let activityById = activity
      let activeIds = active
      let cutoff = recentActiveCutoff
      func resolvedActivity(_ session: SessionItem) -> Double {
        activityById[session.id] ?? session.activityAt
      }
      func liveRecent(_ session: SessionItem) -> Bool {
        guard !archived, activeIds.contains(session.id) else { return false }
        let stamp = resolvedActivity(session)
        return !stamp.isFinite || stamp >= cutoff
      }
      var visible = catalog.sessions.filter { $0.archived == archived }.sorted { left, right in
        let leftLive = liveRecent(left)
        let rightLive = liveRecent(right)
        if leftLive != rightLive { return leftLive }
        return SessionRows.isMoreRecent(resolvedActivity(left), than: resolvedActivity(right))
      }
      if !filter.isEmpty {
        // Per-session filtering: cross-machine / cross-owner matching children promote standalone if their opener is filtered out.
        visible = visible.filter { filter.matches($0) }
      }
      // Partition first. Removing a family after nesting also removes children
      // that belong in a different section from their parent.
      if let layout = input.layout, !archived {
        var lifted = layout.pinnedIds
        for row in layout.settled { lifted.formUnion(row.family.map(\.id)) }
        visible.removeAll { lifted.contains($0.id) }
      }
      families = SessionRows.tree(visible, indexed: input.sessions, parents: archived ? nil : catalog.statusView?.parents)
      // Determine My tasks ownership on the complete family when no explicit multi-select owner filter is active.
      if let owner, filter.ownerIds.isEmpty {
        families.removeAll { $0.session.userId != owner && !$0.children.contains { $0.userId == owner } }
      }
    }

    func activityAt(_ session: SessionItem) -> Double {
      activity[session.id] ?? session.activityAt
    }

    /// True while a non-archived conversation is actively running/waiting within the recent window
    /// (today or yesterday, avoiding stale durable statuses from days ago).
    func isLiveRecent(_ session: SessionItem) -> Bool {
      guard !archived, active.contains(session.id) else { return false }
      let stamp = activityAt(session)
      return !stamp.isFinite || stamp >= recentActiveCutoff
    }

    func projectKey(_ session: SessionItem) -> String {
      SessionRows.isChat(session.projectId) ? chatId : session.projectId
    }

    /// Use the same quick action across time, project and status lists.
    func bucketRows(_ families: [SessionRows.Family], hidingProject: String? = nil) -> [LodyListRow] {
      let rows = rows(families, hidingProject: hidingProject)
      guard !index.isEmpty else { return rows }
      return rows.map { row in
        guard let source = index[row.id] else { return row }
        var row = row
        row.actions = focusSwipe
        row = restrict(row, source)
        row.menuActions.removeAll { $0.id == "pin" }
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
        var row = SessionRows.row(session, projectName: place, now: now, includeTime: includeTime, activityAt: activityAt(session))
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
    let rows = SessionRows.treeRows(sessions, all: catalog.sessions, parents: catalog.statusView?.parents) { session in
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
        let activity = session.activityAt
        if activity.isFinite {
          latest[session.projectId] = max(latest[session.projectId] ?? 0, activity)
        }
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
