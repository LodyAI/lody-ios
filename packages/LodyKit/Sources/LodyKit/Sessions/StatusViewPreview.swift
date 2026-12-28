import Foundation

/// Offline responses for Home's Status review scene. Production controllers use
/// the same commands and catalog readback path with the actual runtime.
@MainActor
enum StatusViewPreview {
  private static var layout = StatusViewLayout()
  private static var pendingMove: StatusViewLayout?
  private static var initialIds: [String] = []
  private static var showsChildren = false
  private static var archivedIds: Set<String> = []
  // A stored nil explicitly detaches a conversation. Only a missing key inherits its opener.
  private static var parentOverrides: [String: String?] = [:]
  private static var snapshotNow = 0.0
  private static let hour = 3_600_000.0

  static func matches(_ workspaceId: String) -> Bool {
    LodyUIVerify.status && workspaceId == "ui-home"
  }

  /// Synthetic conversation tail JSON for offline Status review context-menu peeks.
  static func previewJSON(for sessionId: String) -> String? {
    let entries: [[String: Any]] = [
      [
        "id": "\(sessionId)-u1",
        "role": "user",
        "status": "completed",
        "finished": true,
        "timestamp": "2026-12-11T09:00:00Z",
        "items": [["itemId": "t1", "type": "text", "text": "Can you check the latest status for \(sessionId)?"]],
      ],
      [
        "id": "\(sessionId)-a1",
        "role": "assistant",
        "status": "completed",
        "finished": true,
        "timestamp": "2026-12-11T09:00:12Z",
        "items": [
          ["itemId": "tool1", "type": "tool_call", "kind": "edit", "status": "completed", "title": "Edit ChatListView.swift", "path": "ChatListView.swift", "added": 18, "removed": 4],
          ["itemId": "reply1", "type": "text", "text": "Updated \(sessionId) and verified the tail preview renders cleanly above the context menu."],
        ],
      ],
    ]
    let payload: [String: Any] = ["v": 1, "status": "live", "revision": 1, "entries": entries]
    guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
    return String(decoding: data, as: UTF8.self)
  }

  static func reset(children: Bool = LodyUIVerify.has("--ui-review-status-children")) {
    let now = LodyRelativeTime.now()
    snapshotNow = now
    func row(_ id: String, _ tier: StatusViewRow.Tier, until: Double? = nil, follows: Bool = false) -> StatusViewRow {
      let woken = id == "focus-woken" || (id == "ui-design" && LodyUIVerify.has("--ui-review-status-woken-tab"))
      return StatusViewRow(id: id, tier: tier, activityAt: now - hour, unread: woken,
        snoozedUntil: until, woken: woken, canManage: true, canPrefer: true, followsParent: follows)
    }
    let extraFocus = LodyUIVerify.has("--ui-review-status-long")
      ? (1...24).map { row("focus-extra-\($0)", .focus) } : []
    let family = LodyUIVerify.has("--ui-review-status-family")
    var pinned = row("pin-a", .pinned)
    if family { pinned.children = [row("pin-child", .pinned, follows: true)] }
    layout = StatusViewLayout(
      pinned: [
        .init(sectionId: nil, name: nil, rows: [pinned, row("pin-c", .pinned)]),
        .init(sectionId: "maintenance", name: "Maintenance", rows: [row("pin-b", .pinned)], hiddenCount: 2),
        .init(sectionId: "review", name: "Review"),
      ],
      focus: [row("focus-woken", .focus), row("focus-a", .focus), row("ui-design", .focus)] + extraFocus,
      later: [row("later-a", .later, until: now + 2 * hour)],
      settled: [row("settled-a", .settled)],
      canManageSections: true
    )
    if LodyUIVerify.has("--ui-review-status-parity") {
      var quiet = row("quiet-week", .focus)
      quiet.activityAt = now - 8 * 24 * hour
      quiet.idle = true
      layout.pinned = [
        // Navigation needs the raw session in DebugHome as well as the projected row.
        .init(rows: [row("ui-pinned", .pinned)]),
        .init(sectionId: "maintenance", name: "Maintenance", rows: [row("pin-b", .pinned)]),
      ]
      layout.focus = [row("focus-a", .focus), row("focus-b", .focus), quiet]
      layout.later = []
      layout.settled = [row("settled-new", .settled), row("settled-old", .settled)]
    } else if LodyUIVerify.has("--ui-review-status-undo") {
      var done = row("settled-child", .settled, follows: true)
      done.placeholderParentId = "focus-a"
      layout.settled.append(done)
    }
    showsChildren = children
    if children {
      var parent = row("parent", .focus)
      parent.children = ["waiting", "running", "error", "unread"].map { row($0, .focus, follows: true) }
      layout.pinned = [.init(sectionId: "review", name: "Review")]
      layout.focus = [parent, row("refused", .focus)]
      layout.later = []
      layout.settled = []
    }
    initialIds = layout.index.keys.sorted().filter { $0 != "ui-design" && $0 != "ui-pinned" }
    archivedIds = []
    parentOverrides = [:]
    pendingMove = nil
  }

  static func project(into catalog: inout SessionCatalog) {
    let now = snapshotNow > 0 ? snapshotNow : LodyRelativeTime.now()
    var view = StatusViewLayouts(mine: layout, team: layout, nowMs: now)
    let index = layout.index
    // The runtime's parent rule for the fixture's open conversations.
    view.parents = Dictionary(uniqueKeysWithValues: index.keys.compactMap { id in parent(of: id).map { (id, $0) } })
    catalog.statusView = view
    catalog.pinSections = layout.pinned.compactMap { section in
      guard let id = section.sectionId, let name = section.name else { return nil }
      return .init(id: id, name: name, orderKey: nil)
    }
    let parity = LodyUIVerify.has("--ui-review-status-parity")
    if parity {
      catalog.projects.append(.init(id: "ui:docs", name: "Docs"))
      if let pin = catalog.sessions.firstIndex(where: { $0.id == "ui-pinned" }) {
        catalog.sessions[pin].userId = "ui-home"
      }
    }
    catalog.sessions += initialIds.map { id in
      let activity = index[id]?.activityAt
      let message = id == "focus-woken" ? activity.map { $0 - hour } : activity
      var item = SessionItem(id: id, title: id, archived: archivedIds.contains(id),
        pinned: id != "pin-child" && index[id]?.tier == .pinned, userId: "ui-home",
        openedBySessionId: opener(of: id), lastMessageAt: message,
        lastReadAt: id == "focus-woken" ? message : nil)
      if parity {
        item.projectId = ["focus-b", "settled-old"].contains(id) ? "ui:docs" : "ui:local:lody"
        item.lastReadAt = message
        item.machineId = "ui"
      }
      if showsChildren {
        item.projectId = "ui:local:lody"
        item.machineId = "ui"
        if ["waiting", "running", "error"].contains(id) { item.status = id }
        if id != "unread" { item.lastReadAt = message }
      }
      return item
    }
    for (id, parent) in parentOverrides {
      guard let i = catalog.sessions.firstIndex(where: { $0.id == id }) else { continue }
      catalog.sessions[i].parentConversationId = parent
      catalog.sessions[i].detached = parent == nil
    }
    if let wake = index["ui-design"], wake.woken, let root = catalog.sessions.firstIndex(where: { $0.id == wake.id }) {
      let message = wake.activityAt - hour
      catalog.sessions[root].lastMessageAt = message
      catalog.sessions[root].lastReadAt = message
    }
    if LodyUIVerify.has("--ui-review-status-pending") {
      catalog.sessions.append(.init(id: "pending-new", title: "pending-new", userId: "ui-home",
        lastMessageAt: now, pending: true))
    }
  }

  static func presets() -> (nowMs: Double, presets: [StatusViewSnoozePreset]) {
    let now = LodyRelativeTime.now()
    let hours: [(String, Double)] = [("oneHour", 1), ("laterToday", 3), ("tomorrowMorning", 13), ("nextWeek", 168)]
    return (now, hours.map { StatusViewSnoozePreset(id: $0.0, timestamp: now + $0.1 * hour) })
  }

  static func archive(_ id: String, archived: Bool) {
    if archived {
      removeRow(id)
      archivedIds.insert(id)
    } else {
      archivedIds.remove(id)
      layout.focus.append(.init(id: id, tier: .focus, activityAt: LodyRelativeTime.now(), canManage: true, canPrefer: true))
    }
    publish()
  }

  static func apply(_ command: StatusViewCommand) -> Int {
    let before = layout
    switch command {
    case .move(let id, _, _):
      if id == "refused" { return 0 }
      let base = pendingMove ?? layout
      guard let hold = StatusViewHold(command, base: base) else { return 0 }
      let next = hold.apply(to: base)
      if LodyUIVerify.has("--ui-review-status-hold") {
        guard next != base else { return 0 }
        pendingMove = next
        return 1
      }
      layout = next
    case .setPinned(let id, let pinned):
      let move = StatusViewCommand.move(sessionId: id, to: pinned ? .pinned(nil) : .focus, beforeId: nil)
      if let hold = StatusViewHold(move, base: layout) { layout = hold.apply(to: layout) }
    case .snooze(_, let until, _) where until <= LodyRelativeTime.now():
      return 0
    case .snooze(let id, _, let includeOpened), .settle(let id, let includeOpened), .moveToFocus(let id, let includeOpened):
      let opened = includeOpened ? initialIds.filter { parent(of: $0) == id } : []
      if let hold = StatusViewHold(command, base: layout, openedIds: opened) { layout = hold.apply(to: layout) }
    case .createSection(let id, let name):
      layout.pinned.append(.init(sectionId: id, name: name))
    case .renameSection(let id, let name):
      guard let index = layout.pinned.firstIndex(where: { $0.sectionId == id }) else { return 0 }
      layout.pinned[index].name = name
    case .deleteSection(let id):
      guard let index = layout.pinned.firstIndex(where: { $0.sectionId == id }) else { return 0 }
      let removed = layout.pinned.remove(at: index)
      layout.pinned[0].rows += removed.rows
    case .moveSection(let id, let beforeId):
      guard let index = layout.pinned.firstIndex(where: { $0.sectionId == id }) else { return 0 }
      let moving = layout.pinned.remove(at: index)
      let target = beforeId.flatMap { id in layout.pinned.firstIndex { $0.sectionId == id } } ?? layout.pinned.count
      layout.pinned.insert(moving, at: target)
    }
    guard layout != before else { return 0 }
    publish()
    return 1
  }

  static func publishCatalog(readBackMove: Bool) {
    guard LodyUIVerify.status, LodyUIVerify.has("--ui-review-status-hold") else { return }
    if readBackMove, let pendingMove {
      layout = pendingMove
      self.pendingMove = nil
    }
    publish()
  }

  private static func opener(of id: String) -> String? {
    switch id {
    case "pin-child": return "pin-a"
    case "settled-child": return "focus-a"
    case "waiting", "running", "error", "unread": return "parent"
    default: return nil
    }
  }

  private static func parent(of id: String) -> String? {
    parentOverrides[id] ?? opener(of: id)
  }

  // Scripted responses for the picker in the small Focus fixture.
  static func parentCandidates(_ id: String) -> [String] {
    layout.focus.map(\.id).filter { $0 != id }
  }

  static func setParent(_ id: String, to parent: String?) -> Int {
    guard var child = layout.index[id], child.tier == .focus,
          parent.map({ parentCandidates(id).contains($0) }) ?? true else { return 0 }
    layout.focus.removeAll { $0.id == id }
    for index in layout.focus.indices { layout.focus[index].children.removeAll { $0.id == id } }
    parentOverrides.updateValue(parent, forKey: id)
    child.followsParent = parent != nil
    if let index = layout.focus.firstIndex(where: { $0.id == parent }) {
      layout.focus[index].children.append(child)
    } else {
      layout.focus.append(child)
    }
    publish()
    return 1
  }

  private static func removeRow(_ id: String) {
    layout.focus.removeAll { $0.id == id }
    layout.later.removeAll { $0.id == id }
    layout.settled.removeAll { $0.id == id }
    for section in layout.pinned.indices {
      layout.pinned[section].rows.removeAll { $0.id == id }
      for row in layout.pinned[section].rows.indices {
        layout.pinned[section].rows[row].children.removeAll { $0.id == id }
      }
    }
  }

  private static func publish() {
    snapshotNow = LodyRelativeTime.now()
    NotificationCenter.default.post(name: .lodySessionCatalogPreviewDidChange, object: nil)
  }
}
