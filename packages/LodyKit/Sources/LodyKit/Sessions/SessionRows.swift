import Foundation

enum SessionState: String, Sendable {
  case live, attention, failed, idle, done, archived

  private static let statuses: [String: SessionState] = [
    "running": .live, "initializing": .live, "processing": .live, "in_progress": .live, "queued": .live,
    "requestPermission": .attention, "waiting": .attention, "error": .failed, "idle": .idle, "pending": .idle,
    "completed": .done,
  ]
  private static let tints: [SessionState: String] = [
    .live: "blue", .attention: "warning", .failed: "danger", .archived: "tertiary", .idle: "secondary", .done: "secondary",
  ]

  init(_ session: SessionItem) {
    if session.archived {
      self = .archived
      return
    }
    let state = Self.statuses[session.status] ?? .idle
    if state == .attention || state == .live {
      self = state
      return
    }
    if session.awaitingUserSince != nil || (!session.isTabClosed && session.autoDelivery?.isStalled == true) {
      self = .attention
      return
    }
    if session.latestTurnFailed {
      self = .failed
      return
    }
    self = state
  }

  var tint: String { Self.tints[self] ?? "" }

  var badge: String {
    guard [.attention, .failed, .archived].contains(self) else { return "" }
    return String(localized: String.LocalizationValue("inbox.badge." + rawValue), bundle: .lody)
  }
}

enum SessionRows {
  typealias Family = (session: SessionItem, children: [SessionItem])

  static func isChat(_ projectId: String) -> Bool { projectId.hasSuffix(":unassigned") }

  static func isUnread(_ session: SessionItem) -> Bool {
    guard let message = session.unreadAt else { return false }
    return !session.isTabClosed && (session.lastReadAt.map { message > $0 } ?? true)
  }

  static func needsEmphasis(_ session: SessionItem) -> Bool {
    guard isUnread(session), let message = session.unreadAt else { return false }
    return session.lastViewedMessageAt.map { message > $0 } ?? true
  }

  static func byActivity(_ left: SessionItem, _ right: SessionItem) -> Bool {
    if left.pinned != right.pinned { return left.pinned }
    return isMoreRecent(left.activityAt, than: right.activityAt)
  }

  /// Strict weak ordering descending by timestamp, placing finite values ahead of NaN.
  static func isMoreRecent(_ left: Double, than right: Double) -> Bool {
    switch (left.isFinite, right.isFinite) {
    case (true, true): return left > right
    case (true, false): return true
    case (false, true), (false, false): return false
    }
  }

  /// True while a non-archived session is actively executing or waiting on a user reply/permission.
  /// Excludes stalled auto-delivery so PR delivery stalls do not masquerade as live execution.
  static func isActiveExecution(_ session: SessionItem) -> Bool {
    guard !session.archived else { return false }
    if session.awaitingUserSince != nil { return true }
    switch session.status {
    case "running", "initializing", "processing", "in_progress", "queued", "requestPermission", "waiting":
      return true
    default:
      return false
    }
  }

  static func projectId(ofRow id: String) -> String? {
    let sections = ["chat", "toggle:chat", "view:chat", "project:chat", "pinned", "toggle:pinned"]
    guard !sections.contains(id), !id.hasPrefix("view:") else { return nil }
    if id.hasPrefix("toggle:") { return String(id.dropFirst(7)) }
    if id.hasPrefix("project:") { return String(id.dropFirst(8)) }
    return nil
  }

  static func row(
    _ session: SessionItem, projectName: String = "", now: Double = LodyRelativeTime.now(), includeTime: Bool = true,
    activityAt: Double? = nil
  ) -> LodyListRow {
    let state = SessionState(session)
    var row = LodyListRow()
    row.id = session.id
    row.title = session.title
    row.subtitle = [projectName, session.branchName ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
    row.subtitleMono = !(session.branchName ?? "").isEmpty
    row.modelName = session.modelNeverRan ? String(localized: "session.notRun", bundle: .lody) : session.modelName ?? ""
    row.diff = session.diff
    if includeTime {
      (row.value, row.accessibilityValue) = LodyRelativeTime.rowLabels(activityAt ?? session.activityAt, now: now)
    }
    row.unread = needsEmphasis(session)
    row.pinned = session.pinned
    row.badge = state.badge
    if [.live, .attention, .failed].contains(state) { row.imageTint = state.tint }
    row.action = true
    row.navigates = true
    let actions = session.archived ? archivedActions : (session.pinned ? pinnedActions : regularActions)
    row.actions = row.unread && !session.archived ? unreadSwipe : actions.trailing
    row.leadingActions = actions.leading
    row.menuActions = actions.menu
    row.preview = "session"
    row.branch = session.branchName ?? ""
    row.prStatus = session.pullRequests.last?.displayStatus ?? ""
    row.prCI = PullRequestCI(session.pullRequests.last?.ci)?.rawValue ?? ""
    return row
  }

  struct ListAttention: Equatable {
    var state: SessionState
    var unread: Bool
    var emphasis: Bool

    init(_ session: SessionItem) {
      state = SessionState(session)
      unread = isUnread(session)
      emphasis = needsEmphasis(session)
    }
  }

  /// Display-only summary. Closed Tabs suppress unread and failure alerts, but may still have running work.
  static func conversationAttention(_ sessions: [SessionItem]) -> [String: ListAttention] {
    let indexed = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    return conversationAttention(sessions, indexed: indexed)
  }

  static func conversationAttention(
    _ sessions: [SessionItem], indexed: some SessionLookup, tabs: [SessionItem]? = nil, tabsOnly: Bool = false
  ) -> [String: ListAttention] {
    var result: [String: ListAttention] = [:]
    // Status rows already compute their own badges and unread marks. Only
    // owners of internal Tabs need an override, even for a collapsed family.
    if !tabsOnly {
      result.reserveCapacity(sessions.count)
      for session in sessions where !isTab(session) && result[session.id] == nil {
        result[session.id] = ListAttention(session)
      }
    }
    let priority: [SessionState] = [.attention, .live, .failed]
    for tab in tabs ?? sessions where isTab(tab) && !tab.archived && tab.childSessionPlacement != "side-panel" {
      let id = DirectoryTabs.root(tab, indexed: indexed)
      guard let owner = indexed[id], !isTab(owner), !owner.archived, owner.machineId == tab.machineId else { continue }
      var summary = result[id] ?? ListAttention(owner)
      let state = SessionState(tab)
      if let rank = priority.firstIndex(of: state), rank < (priority.firstIndex(of: summary.state) ?? priority.count) {
        summary.state = state
      }
      if !owner.isAttachedConversation {
        summary.unread = summary.unread || isUnread(tab)
        summary.emphasis = summary.emphasis || needsEmphasis(tab)
      }
      result[id] = summary
    }
    return result
  }

  /// Effective activity timestamp per open conversation, rolling up non-archived internal Tabs on
  /// the same machine (matching `conversationAttention`).
  static func conversationActivity(
    _ sessions: [SessionItem], indexed: some SessionLookup, tabs: [SessionItem]? = nil
  ) -> [String: Double] {
    var result: [String: Double] = [:]
    for tab in tabs ?? sessions where isTab(tab) && !tab.archived && tab.childSessionPlacement != "side-panel" {
      let tabActivity = tab.activityAt
      guard tabActivity.isFinite else { continue }
      let id = DirectoryTabs.root(tab, indexed: indexed)
      guard let owner = indexed[id], !isTab(owner), !owner.archived, owner.machineId == tab.machineId else { continue }
      let baseline = result[id] ?? (owner.activityAt.isFinite ? owner.activityAt : tabActivity)
      result[id] = max(baseline, tabActivity)
    }
    return result
  }

  /// Conversations whose own session or a non-archived internal Tab on the same machine is actively
  /// running or waiting on user approval.
  static func conversationActive(
    _ sessions: [SessionItem], indexed: some SessionLookup, tabs: [SessionItem]? = nil
  ) -> Set<String> {
    var result: Set<String> = []
    for session in sessions where !isTab(session) && isActiveExecution(session) {
      result.insert(session.id)
    }
    for tab in tabs ?? sessions where isTab(tab) && !tab.archived && tab.childSessionPlacement != "side-panel" {
      guard isActiveExecution(tab) else { continue }
      let id = DirectoryTabs.root(tab, indexed: indexed)
      guard let owner = indexed[id], !isTab(owner), !owner.archived, owner.machineId == tab.machineId else { continue }
      result.insert(id)
    }
    return result
  }

  static func treeRows(
    _ sessions: [SessionItem], all: [SessionItem], maxRoots: Int = .max, row: (SessionItem) -> LodyListRow
  ) -> [LodyListRow] {
    let indexed = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    return treeRows(tree(sessions, indexed: indexed), attention: conversationAttention(all, indexed: indexed), maxRoots: maxRoots, row: row)
  }

  /// Render already partitioned families without rebuilding catalog-wide projections per section.
  static func treeRows(
    _ families: [Family], attention: [String: ListAttention], maxRoots: Int = .max, row: (SessionItem) -> LodyListRow
  ) -> [LodyListRow] {
    func displayRow(_ session: SessionItem) -> LodyListRow {
      var result = row(session)
      if let summary = attention[session.id], !session.archived {
        result.badge = summary.state.badge
        result.imageTint = [.live, .attention, .failed].contains(summary.state) ? summary.state.tint : ""
        result.unread = summary.emphasis
      }
      return result
    }
    return families.prefix(maxRoots).flatMap { group -> [LodyListRow] in
      var parent = displayRow(group.session)
      guard !group.children.isEmpty else { return [parent] }
      let summary = familySummary(group.children, attention: attention)
      parent.treeParent = true
      parent.childCount = group.children.count
      parent.collapsedValue = String.localizedStringWithFormat(String(localized: "inbox.session.children", bundle: .lody), group.children.count)
      // Archived families retain their archive badge without contributing to live attention.
      parent.collapsedBadge = summary.top?.badge ?? (group.session.archived ? parent.badge : "")
      parent.collapsedImageTint = summary.top?.tint ?? ""
      parent.collapsedSummary = summary.label
      return [parent] + group.children.enumerated().map { index, child in
        var item = displayRow(child)
        item.parentId = group.session.id
        item.lastChild = index == group.children.count - 1
        // A child almost always shares its opener's project: show it only when it differs.
        if item.place == parent.place && item.placeIsChat == parent.placeIsChat {
          item.place = ""
          item.placeIsChat = false
        }
        return item
      }
    }
  }

  /// What a folded family's line shows for its hidden children (desktop's collapsed opener mark):
  /// the highest status among them, Waiting > Working > Failed, and every count for
  /// VoiceOver. Archived children do not count.
  static func familySummary(
    _ children: [SessionItem], attention: [String: ListAttention]
  ) -> (top: SessionState?, label: String) {
    var counts: [SessionState: Int] = [:]
    for child in children where !child.archived {
      let state = attention[child.id]?.state ?? SessionState(child)
      if [.attention, .live, .failed].contains(state) { counts[state, default: 0] += 1 }
    }
    let order: [(SessionState, String)] = [(.attention, "home.tree.waiting"), (.live, "home.tree.working"), (.failed, "home.tree.failed")]
    let top = order.first { (counts[$0.0] ?? 0) > 0 }?.0
    let parts = order.compactMap { state, key in
      counts[state].map { String.localizedStringWithFormat(String(localized: String.LocalizationValue(key), bundle: .lody), $0) }
    }
    return (top, parts.joined(separator: ", "))
  }

  /// A Tab or side chat (`parentSessionId`) belongs to its parent conversation, not the list
  /// (web `sessionListAtom` drops them from the sidebar entirely).
  static func isTab(_ session: SessionItem) -> Bool { !(session.parentSessionId ?? "").isEmpty }

  // Input order is the list's ranking; a group takes its freshest member's place.
  // Only opened chats nest under their opener (web `buildOpenedBySessionTree`); Tabs never list.
  static func tree(_ sessions: [SessionItem], all: [SessionItem]) -> [Family] {
    tree(sessions, indexed: Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }))
  }

  /// Runtime parents take precedence, including explicit detachments (no entry).
  static func tree(_ sessions: [SessionItem], indexed: some SessionLookup, parents: [String: String]? = nil) -> [Family] {
    // Keep positions, not a second copy of every catalog record. The first
    // visible occurrence still owns the family, including for filtered lists.
    var visible: [String: Int] = [:]
    visible.reserveCapacity(sessions.count)
    for i in sessions.indices where !isTab(sessions[i]) && visible[sessions[i].id] == nil {
      visible[sessions[i].id] = i
    }
    /// The listed conversation an id stands for: a Tab resolves to the conversation it belongs to.
    func conversation(_ id: String) -> String {
      var current = id
      var seen: Set = [id]
      while let parent = indexed[current]?.parentSessionId, !parent.isEmpty, seen.insert(parent).inserted { current = parent }
      return current
    }
    func parent(of session: SessionItem) -> String? {
      func visibleParent(_ id: String) -> Bool {
        id != session.id && visible[id].map { sessions[$0].archived } == session.archived
      }
      if let parents, !session.archived {
        guard let parent = parents[session.id].map(conversation), visibleParent(parent) else { return nil }
        return parent
      }
      // Detached rows stay standalone even when a cached layout is unavailable.
      if session.detached { return nil }
      if let parent = session.parentConversationId.map(conversation) { return visibleParent(parent) ? parent : nil }
      // Older catalogs and archived rows follow the opener, resolving Tabs to conversations.
      if let opener = session.openedBySessionId.map(conversation), visibleParent(opener) { return opener }
      if let root = session.openedByRootSessionId.map(conversation), visibleParent(root) { return root }
      return nil
    }
    func root(of session: SessionItem) -> String {
      guard var id = parent(of: session) else { return session.id }
      var seen: Set = [session.id]
      while let next = visible[id] {
        guard seen.insert(id).inserted else { return session.id }
        guard let parent = parent(of: sessions[next]) else { return id }
        id = parent
      }
      return session.id
    }
    var positions: [String: Int] = [:]
    var groups: [Family] = []
    groups.reserveCapacity(visible.count)
    for session in sessions where !isTab(session) {
      let id = root(of: session)
      if positions[id] == nil, let head = visible[id] {
        positions[id] = groups.count
        groups.append((sessions[head], []))
      }
      if id != session.id, let position = positions[id] { groups[position].children.append(session) }
    }
    return groups
  }

  static func deletionTargets(_ sessions: [SessionItem], id: String) -> [SessionItem] {
    sessions.filter { $0.id == id || $0.parentSessionId == id }
  }

  /// Web `canPermanentlyDeleteSession`: the conversation's owner or a workspace owner/admin. A Tab or side
  /// chat follows the conversation it belongs to; without a recorded owner only a workspace owner/admin may.
  static func canPermanentlyDelete(_ sessions: [SessionItem], id: String, userId: String, role: WorkspaceRole?) -> Bool {
    if role?.canEditWorkspace == true { return true }
    guard !userId.isEmpty, let session = sessions.first(where: { $0.id == id }) else { return false }
    let parent = session.parentSessionId.flatMap { parent in sessions.first { $0.id == parent } }
    return (parent ?? session).userId == userId
  }

  static func deletionBlocked(_ sessions: [SessionItem]) -> Bool {
    sessions.contains { !$0.archived && !["idle", "pending", "completed", "error"].contains($0.status) }
  }

  static func projectMenu(_ project: SessionProject) -> [LodyListAction] {
    var actions = [action("open", "project.action.open", "folder")]
    if !isChat(project.id) { actions.insert(action("newSession", "session.action.newSession", "square.and.pencil"), at: 0) }
    if !project.rootPath.isEmpty { actions.append(action("copyPath", "project.action.copyPath", "doc.on.doc")) }
    return actions
  }

  static func archive(_ archived: Bool) -> LodyListAction {
    archived
      ? action("archive", "session.action.unarchive", "tray.and.arrow.up")
      : action("archive", "session.action.archive", "archivebox")
  }

  static func pin(_ pinned: Bool) -> LodyListAction {
    var item = pinned ? action("pin", "session.action.unpin", "pin.slash.fill") : action("pin", "session.action.pin", "pin.fill")
    item.tint = "yellow"
    return item
  }

  static func newChat() -> LodyListAction { action("newChat", "session.action.newChat", "square.and.pencil") }

  // Only the commands are shared. Each row keeps its own read, pin and archive state.
  private struct Commands {
    let leading: [LodyListAction]
    let trailing: [LodyListAction]
    let menu: [LodyListAction]
  }

  private static let archivedActions = Commands(
    leading: [], trailing: [archive(true)], menu: [archive(true), share(), delete()]
  )
  private static let regularActions = commands(pinned: false)
  private static let pinnedActions = commands(pinned: true)
  private static let unreadSwipe = [action("read", "session.action.read", "envelope.open"), archive(false)]

  private static func commands(pinned: Bool) -> Commands {
    Commands(
      leading: [pin(pinned)], trailing: [archive(false)],
      menu: [rename(), pin(pinned), addToToday(), archive(false), share(), delete()]
    )
  }

  private static func rename() -> LodyListAction { action("rename", "session.action.rename", "pencil") }
  private static func addToToday() -> LodyListAction { action("addToToday", "today.action.addToToday", "calendar.badge.plus") }
  private static func share() -> LodyListAction { action("share", "session.action.share", "square.and.arrow.up") }

  private static func delete() -> LodyListAction {
    var item = action("delete", "session.action.delete", "trash")
    item.destructive = true
    return item
  }

  private static func action(_ id: String, _ key: String, _ symbol: String) -> LodyListAction {
    var item = LodyListAction()
    item.id = id
    item.title = String(localized: String.LocalizationValue(key), bundle: .lody)
    item.symbol = symbol
    return item
  }
}


enum DirectoryTabs {
  struct Projection: Equatable, Sendable {
    let rootId: String
    let open: [SessionItem]
    /// Open Side Chats of the conversation, listed apart from its Tabs.
    let sideChats: [SessionItem]
    /// Closed Tabs and Side Chats; restoring either brings it back where it was.
    let closed: [SessionItem]
  }

  static func project(current: SessionItem, all: [SessionItem]) -> Projection {
    let parentById = parentIndex(all)
    let owner = rootId(for: current.id, parentById: parentById)
    var family: [SessionItem] = []
    for item in all where !item.archived && item.machineId == current.machineId {
      let itemRoot = parentById[item.id] == nil ? item.id : rootId(for: item.id, parentById: parentById)
      if itemRoot == owner {
        family.append(item)
      }
    }
    family.sort { left, right in
      if left.id != right.id && left.id == owner { return true }
      if right.id == owner { return false }
      if left.createdAt != right.createdAt { return left.createdAt < right.createdAt }
      return left.id < right.id
    }
    var open: [SessionItem] = []
    var sideChats: [SessionItem] = []
    var closed: [SessionItem] = []
    for item in family {
      if item.isTabClosed {
        closed.append(item)
      } else if item.isSideChat {
        sideChats.append(item)
      } else {
        open.append(item)
      }
    }
    return Projection(rootId: owner, open: open, sideChats: sideChats, closed: closed)
  }

  static func sessions(current: SessionItem, all: [SessionItem]) -> [SessionItem] {
    project(current: current, all: all).open
  }

  static func closed(current: SessionItem, all: [SessionItem]) -> [SessionItem] {
    project(current: current, all: all).closed
  }

  static func root(_ current: SessionItem, all: [SessionItem]) -> String {
    if current.parentSessionId == nil || current.parentSessionId?.isEmpty == true {
      return current.id
    }
    return rootId(for: current.id, parentById: parentIndex(all))
  }

  static func root(_ current: SessionItem, indexed: some SessionLookup) -> String {
    var id = current.id
    var seen = Set<String>()
    while seen.insert(id).inserted {
      guard let parent = indexed[id]?.parentSessionId, !parent.isEmpty else { return id }
      id = parent
    }
    return current.id
  }

  private static func parentIndex(_ all: [SessionItem]) -> [String: String] {
    var parents: [String: String] = [:]
    var seen = Set<String>()
    for item in all {
      guard seen.insert(item.id).inserted else { continue }
      if let parent = item.parentSessionId, !parent.isEmpty {
        parents[item.id] = parent
      }
    }
    return parents
  }

  private static func rootId(for startId: String, parentById: [String: String]) -> String {
    guard parentById[startId] != nil else { return startId }
    var id = startId
    var seen = Set<String>()
    while seen.insert(id).inserted {
      guard let parent = parentById[id] else { return id }
      id = parent
    }
    return startId
  }

  static func hasBackgroundUnread(_ sessions: [SessionItem], currentId: String) -> Bool {
    sessions.contains { $0.id != currentId && SessionRows.needsEmphasis($0) }
  }
}
