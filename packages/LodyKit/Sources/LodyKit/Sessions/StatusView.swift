import Foundation

// The Status view (Focus / Later / Settled) and the pin sections, as the shared runtime computes
// them (`catalog.statusView`, `catalog.pinSections`). Swift renders this layout and never sorts or
// classifies these rows itself; writes go back as `StatusViewCommand`s that the runtime plans.
// Shapes: Lody `.agents/notes/implemented/architecture/2026-11-21-status-view-on-phones.md`.

struct StatusViewRow: Equatable, Sendable {
  enum Tier: String, Decodable, Sendable { case pinned, focus, later, settled }

  var id: String
  var tier: Tier
  /// Opened-by children rendered under this row (one level on phones; deeper ones are flattened).
  var children: [StatusViewRow] = []
  /// `max(lastMessageAt, expired snoozedUntil)`.
  var activityAt: Double = .nan
  var unread = false
  /// Set while the row is in Later.
  var snoozedUntil: Double?
  /// An expired snooze floating at the top of Focus.
  var woken = false
  /// Quiet for seven days in Focus or the Pinned area: a subtle display mark, never a tier.
  var idle = false
  /// Later / Settle / Move to Focus / reorder in Focus.
  var canManage = false
  /// Pin, unpin and pin placement.
  var canPrefer = false
  /// The parent places this row: it has no Later, pin, section or order of its own.
  var followsParent = false
  /// On a top-level Settled row whose parent is not settled: the row that parent is listed under.
  var placeholderParentId: String?

  /// Later, Move to Focus from an active tier, a place in Focus.
  var canSnooze: Bool { canManage && !followsParent }
  /// Pin, unpin, a place in a pin section.
  var canPin: Bool { canPrefer && !followsParent }

  /// This row and its children, depth first.
  var family: [StatusViewRow] { [self] + children.flatMap(\.family) }

  static func == (left: StatusViewRow, right: StatusViewRow) -> Bool {
    // `activityAt` defaults to NaN when absent; compare it by value so equal snapshots stay equal.
    left.id == right.id && left.tier == right.tier && left.children == right.children
      && (left.activityAt == right.activityAt || (left.activityAt.isNaN && right.activityAt.isNaN))
      && left.unread == right.unread && left.snoozedUntil == right.snoozedUntil
      && left.woken == right.woken && left.idle == right.idle && left.canManage == right.canManage && left.canPrefer == right.canPrefer
      && left.followsParent == right.followsParent && left.placeholderParentId == right.placeholderParentId
  }
}

extension StatusViewRow: Decodable {
  private enum CodingKeys: String, CodingKey {
    case id, tier, children, activityAt, unread, snoozedUntil, woken, idle, canManage, canPrefer, followsParent, placeholderParentId
  }

  init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    func value<T: Decodable>(_ key: CodingKeys) -> T? { (try? values.decodeIfPresent(T.self, forKey: key)) ?? nil }
    id = try values.decode(String.self, forKey: .id)
    tier = try values.decode(Tier.self, forKey: .tier)
    let children: [Lossy<StatusViewRow>] = value(.children) ?? []
    self.children = children.compactMap(\.value)
    activityAt = value(.activityAt) ?? .nan
    unread = value(.unread) ?? false
    snoozedUntil = value(.snoozedUntil)
    woken = value(.woken) ?? false
    idle = value(.idle) ?? false
    canManage = value(.canManage) ?? false
    canPrefer = value(.canPrefer) ?? false
    followsParent = value(.followsParent) ?? false
    placeholderParentId = value(.placeholderParentId)
  }
}

struct StatusViewPinnedSection: Equatable, Sendable {
  /// nil is the default "Pinned" section.
  var sectionId: String?
  var name: String?
  var rows: [StatusViewRow] = []
  /// Rows of this section the current scope hides.
  var hiddenCount = 0
}

extension StatusViewPinnedSection: Decodable {
  private enum CodingKeys: String, CodingKey { case sectionId, name, rows, hiddenCount }

  init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    sectionId = (try? values.decodeIfPresent(String.self, forKey: .sectionId)) ?? nil
    name = (try? values.decodeIfPresent(String.self, forKey: .name)) ?? nil
    rows = ((try? values.decodeIfPresent([Lossy<StatusViewRow>].self, forKey: .rows)) ?? nil)?.compactMap(\.value) ?? []
    hiddenCount = (try? values.decodeIfPresent(Int.self, forKey: .hiddenCount)) ?? 0
  }
}

struct StatusViewLayout: Equatable, Sendable {
  var pinned: [StatusViewPinnedSection] = []
  var focus: [StatusViewRow] = []
  var later: [StatusViewRow] = []
  var settled: [StatusViewRow] = []
  /// May create, rename, reorder and delete pin sections.
  var canManageSections = false
  /// Earliest future instant at which the layout can change by time alone.
  var nextChangeAt: Double?

  /// Every row by id, children included, each with the tier it renders in.
  var index: [String: StatusViewRow] { indexed { _ in } }

  /// Visit each first occurrence in display order while building the row lookup.
  func indexed(onFirst: (String) -> Void) -> [String: StatusViewRow] {
    var result: [String: StatusViewRow] = [:]
    result.reserveCapacity(focus.count + later.count + settled.count)
    func add(_ rows: [StatusViewRow]) {
      for row in rows {
        if result[row.id] == nil {
          result[row.id] = row
          onFirst(row.id)
        }
        if !row.children.isEmpty { add(row.children) }
      }
    }
    for section in pinned { add(section.rows) }
    add(focus)
    add(later)
    add(settled)
    return result
  }

  /// Ids rendered in the Pinned area, children included.
  var pinnedIds: Set<String> { Set(pinned.flatMap(\.rows).flatMap(\.family).map(\.id)) }

  /// The layout with every status, pin and section action withdrawn (a read-only member).
  var readOnly: StatusViewLayout {
    func strip(_ row: StatusViewRow) -> StatusViewRow {
      var row = row
      row.canManage = false
      row.canPrefer = false
      row.children = row.children.map(strip)
      return row
    }
    var result = self
    result.mutateRowLists { $0 = $0.map(strip) }
    result.canManageSections = false
    return result
  }

  /// Filters a layout to a single project's conversations, promoting matching children whose
  /// parent belongs to another project and omitting empty pin sections (single-project lists do
  /// not host workspace-wide drop targets).
  func filtered(projectId: String, sessions: some SessionLookup) -> StatusViewLayout {
    func filterRows(_ rows: [StatusViewRow]) -> [StatusViewRow] {
      var result: [StatusViewRow] = []
      result.reserveCapacity(rows.count)
      for row in rows {
        let keptChildren: [StatusViewRow] = row.children.flatMap(\.family).compactMap { child in
          guard let session = sessions[child.id], session.projectId == projectId else { return nil }
          var kept = child
          kept.children = []
          return kept
        }
        if let session = sessions[row.id], session.projectId == projectId {
          var kept = row
          kept.children = keptChildren
          result.append(kept)
        } else {
          result.append(contentsOf: keptChildren)
        }
      }
      return result
    }

    var next = self
    next.pinned = layoutPinnedFiltered(pinned, filterRows)
    next.focus = filterRows(focus)
    next.later = filterRows(later)
    next.settled = filterRows(settled)
    next.canManageSections = false
    return next
  }

  private func layoutPinnedFiltered(
    _ sections: [StatusViewPinnedSection],
    _ filterRows: ([StatusViewRow]) -> [StatusViewRow]
  ) -> [StatusViewPinnedSection] {
    sections.compactMap { section in
      let kept = filterRows(section.rows)
      guard !kept.isEmpty else { return nil }
      var updated = section
      updated.rows = kept
      updated.hiddenCount = 0
      return updated
    }
  }

  mutating func mutateRowLists(_ body: (inout [StatusViewRow]) -> Void) {
    body(&focus)
    body(&later)
    body(&settled)
    for index in pinned.indices { body(&pinned[index].rows) }
  }

  fileprivate mutating func extractRow(id: String, keepChildren: Bool) -> StatusViewRow? {
    var found: StatusViewRow?
    mutateRowLists { rows in
      var next: [StatusViewRow] = []
      next.reserveCapacity(rows.count)
      for var row in rows {
        if row.id == id {
          if !keepChildren {
            next.append(contentsOf: row.children.filter { !$0.followsParent })
            row.children.removeAll { !$0.followsParent }
          }
          found = row
          continue
        }
        if let childIndex = row.children.firstIndex(where: { $0.id == id }) {
          found = row.children.remove(at: childIndex)
        }
        next.append(row)
      }
      rows = next
    }
    return found
  }

  fileprivate mutating func insertRow(
    _ row: StatusViewRow, in area: StatusViewArea, beforeId: String?, atTop: Bool = false
  ) {
    var rows = self.rows(in: area)
    let position = atTop ? 0 : (beforeId.flatMap { before in rows.firstIndex { $0.id == before } } ?? rows.count)
    rows.insert(row, at: position)
    switch area {
    case .focus:
      focus = rows
    case .pinned(let id):
      if let section = pinned.firstIndex(where: { $0.sectionId == id }) {
        pinned[section].rows = rows
      } else {
        // The default section is omitted from the layout while it is empty.
        pinned.insert(StatusViewPinnedSection(sectionId: id, name: nil, rows: rows), at: id == nil ? 0 : pinned.count)
      }
    }
  }

  /// Nests a settled row its parent places back under that parent; false when none is listed.
  fileprivate mutating func returnToParent(_ row: StatusViewRow) -> Bool {
    guard row.followsParent, let parentId = row.placeholderParentId else { return false }
    var returned = false
    mutateRowLists { rows in
      guard !returned, let index = rows.firstIndex(where: { $0.id == parentId }) else { return }
      for member in row.family {
        var child = member
        child.children = []
        child.tier = rows[index].tier
        child.snoozedUntil = rows[index].tier == .later ? rows[index].snoozedUntil : nil
        child.woken = false
        child.followsParent = true
        child.placeholderParentId = nil
        rows[index].children.append(child)
      }
      returned = true
    }
    return returned
  }

  func rows(in area: StatusViewArea) -> [StatusViewRow] {
    switch area {
    case .focus: focus
    case .pinned(let id): pinned.first { $0.sectionId == id }?.rows ?? []
    }
  }

  /// The root row containing `id` (itself when it is a root) and the area it renders in.
  func root(of id: String) -> (row: StatusViewRow, area: StatusViewArea?)? {
    for section in pinned {
      if let row = section.rows.first(where: { $0.family.contains { $0.id == id } }) { return (row, .pinned(section.sectionId)) }
    }
    if let row = focus.first(where: { $0.family.contains { $0.id == id } }) { return (row, .focus) }
    if let row = (later + settled).first(where: { $0.family.contains { $0.id == id } }) { return (row, nil) }
    return nil
  }
}

extension StatusViewLayout: Decodable {
  private enum CodingKeys: String, CodingKey { case pinned, focus, later, settled, canManageSections, nextChangeAt }

  init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    func rows(_ key: CodingKeys) -> [StatusViewRow] {
      ((try? values.decodeIfPresent([Lossy<StatusViewRow>].self, forKey: key)) ?? nil)?.compactMap(\.value) ?? []
    }
    pinned = ((try? values.decodeIfPresent([Lossy<StatusViewPinnedSection>].self, forKey: .pinned)) ?? nil)?.compactMap(\.value) ?? []
    focus = rows(.focus)
    later = rows(.later)
    settled = rows(.settled)
    canManageSections = (try? values.decodeIfPresent(Bool.self, forKey: .canManageSections)) ?? false
    nextChangeAt = (try? values.decodeIfPresent(Double.self, forKey: .nextChangeAt)) ?? nil
  }
}

/// `catalog.statusView`: one layout per Home scope.
struct StatusViewLayouts: Decodable, Equatable, Sendable {
  var mine: StatusViewLayout
  var team: StatusViewLayout
  /// Server-clock instant the layouts were computed at.
  var nowMs: Double = .nan
  /// False until the workspace `pinSection` rows have been read once.
  var sectionsLoaded = true
  /// Device-clock instant this catalog was received (the saved catalog's `syncedAt`), so `nowMs`
  /// calibrates the clock correctly even when the catalog is restored from cache later.
  var receivedAt: Double?
  /// Each open conversation's parent row by the shared rule (`resolveStatusViewParentRowId`):
  /// `parentConversationId`, else the opener, through Tabs and past archived ancestors. Roots are
  /// absent. nil from a runtime older than the field.
  var parents: [String: String]?

  private enum CodingKeys: String, CodingKey { case mine, team, nowMs, sectionsLoaded, parents }

  init(mine: StatusViewLayout, team: StatusViewLayout, nowMs: Double = .nan, sectionsLoaded: Bool = true) {
    self.mine = mine
    self.team = team
    self.nowMs = nowMs
    self.sectionsLoaded = sectionsLoaded
  }

  init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    mine = try values.decode(StatusViewLayout.self, forKey: .mine)
    team = try values.decode(StatusViewLayout.self, forKey: .team)
    nowMs = (try? values.decodeIfPresent(Double.self, forKey: .nowMs)) ?? .nan
    sectionsLoaded = (try? values.decodeIfPresent(Bool.self, forKey: .sectionsLoaded)) ?? true
    parents = (try? values.decodeIfPresent([String: String].self, forKey: .parents)) ?? nil
  }

  /// Every open conversation below `id` by the runtime's parent rule, nearest first; what an
  /// "apply to opened sub-conversations" choice reaches (the planner's opened tree).
  func descendants(of id: String) -> [String] {
    var children: [String: [String]] = [:]
    for (child, parent) in (parents ?? [:]).sorted(by: { $0.key < $1.key }) { children[parent, default: []].append(child) }
    var result: [String] = []
    var seen: Set = [id]
    var queue = [id]
    while !queue.isEmpty {
      let next = queue.removeFirst()
      for child in children[next] ?? [] where seen.insert(child).inserted {
        result.append(child)
        queue.append(child)
      }
    }
    return result
  }

  /// The layout a Home scope renders. A read-only member (the host knows the role, the runtime
  /// may not yet) gets no actions; sections are not managed before their rows have been read.
  func layout(team: Bool, readOnly: Bool = false) -> StatusViewLayout {
    var layout = team ? self.team : mine
    if readOnly { layout = layout.readOnly }
    if !sectionsLoaded { layout.canManageSections = false }
    return layout
  }

  /// The row as the scope that lists it renders it (the conversation page has no scope of its own).
  func row(_ id: String, team preferred: Bool, readOnly: Bool = false) -> StatusViewRow? {
    layout(team: preferred, readOnly: readOnly).index[id] ?? layout(team: !preferred, readOnly: readOnly).index[id]
  }

  static func == (left: StatusViewLayouts, right: StatusViewLayouts) -> Bool {
    // `nowMs` is NaN until a runtime sends it; compare it by value so equal snapshots stay equal.
    left.mine == right.mine && left.team == right.team && left.sectionsLoaded == right.sectionsLoaded && left.parents == right.parents
      && (left.nowMs == right.nowMs || (left.nowMs.isNaN && right.nowMs.isNaN))
  }
}

/// The runtime's server clock as the host sees it: an offset learned from a `nowMs` paired with the
/// device instant it was produced at, applied to the device clock. A catalog pairs its `nowMs` with
/// the instant it was received (`receivedAt`), so a catalog restored from cache calibrates as well
/// as a live one; `snoozePresets()` replies pair theirs with the reply's arrival. Any skew is
/// accepted: a device clock hours off still gets server-correct countdowns and past-time checks.
struct StatusViewClock: Equatable, Sendable {
  private(set) var offset = 0.0
  /// The device instant of the sample the offset came from; older samples never replace it.
  private var sampledAt = -Double.infinity

  mutating func observe(serverNow: Double, deviceNow: Double) {
    guard serverNow.isFinite, deviceNow.isFinite, deviceNow >= sampledAt else { return }
    sampledAt = deviceNow
    offset = serverNow - deviceNow
  }

  func now(device: Double) -> Double { device + offset }
}

/// `catalog.pinSections`: section definitions in display order (the default section is implicit).
struct StatusViewPinSection: Decodable, Equatable, Sendable {
  var id: String
  var name: String
  var orderKey: String?
}

/// Where a moved row lands: Focus, or a pin section (nil is the default section).
enum StatusViewArea: Hashable, Sendable {
  case focus
  case pinned(String?)

  var tier: StatusViewRow.Tier {
    switch self {
    case .focus: .focus
    case .pinned: .pinned
    }
  }
}

/// The runtime's command union; encodes to the note's JSON shape.
enum StatusViewCommand: Equatable, Sendable {
  case snooze(sessionId: String, until: Double, includeOpened: Bool)
  case settle(sessionId: String, includeOpened: Bool)
  case moveToFocus(sessionId: String, includeOpened: Bool)
  case setPinned(sessionId: String, pinned: Bool)
  /// `beforeId` is the row it lands in front of; nil is the end of the area.
  case move(sessionId: String, to: StatusViewArea, beforeId: String?)
  case createSection(sectionId: String, name: String)
  case renameSection(sectionId: String, name: String)
  case deleteSection(sectionId: String)
  case moveSection(sectionId: String, beforeId: String?)

  /// The JSON object the runtime's `statusViewCommand` takes as `command`. Explicit nulls stay,
  /// because `beforeId: null` (end) and the default section (`sectionId: null`) carry meaning.
  var json: [String: Any] {
    switch self {
    case let .snooze(id, until, opened):
      return ["type": "snooze", "sessionId": id, "until": until, "includeOpened": opened]
    case let .settle(id, opened):
      return ["type": "settle", "sessionId": id, "includeOpened": opened]
    case let .moveToFocus(id, opened):
      return ["type": "moveToFocus", "sessionId": id, "includeOpened": opened]
    case let .setPinned(id, pinned):
      return ["type": "setPinned", "sessionId": id, "pinned": pinned]
    case let .move(id, area, before):
      return ["type": "move", "sessionId": id, "to": Self.json(area), "beforeId": before.map { $0 as Any } ?? NSNull()]
    case let .createSection(id, name):
      return ["type": "createSection", "sectionId": id, "name": name]
    case let .renameSection(id, name):
      return ["type": "renameSection", "sectionId": id, "name": name]
    case let .deleteSection(id):
      return ["type": "deleteSection", "sectionId": id]
    case let .moveSection(id, before):
      return ["type": "moveSection", "sectionId": id, "beforeId": before.map { $0 as Any } ?? NSNull()]
    }
  }

  private static func json(_ area: StatusViewArea) -> [String: Any] {
    switch area {
    case .focus: return ["area": "focus"]
    case .pinned(let id): return ["area": "pinned", "sectionId": id.map { $0 as Any } ?? NSNull()]
    }
  }
}

/// One `snoozePresets()` entry: `oneHour`, `laterToday`, `tomorrowMorning` or `nextWeek`, with the
/// wake-up instant it resolves to on the server clock.
struct StatusViewSnoozePreset: Equatable, Sendable {
  var id: String
  var timestamp: Double
}

enum StatusViewFormat {
  /// Web `formatSnoozeCountdown`: `3d`, `2h`, `45m`, `<1m`; nil once expired.
  static func countdown(until: Double, now: Double) -> String? {
    let remaining = until - now
    guard remaining.isFinite, remaining > 0 else { return nil }
    let minute = 60_000.0
    let hour = 60 * minute
    let day = 24 * hour
    if remaining < minute { return "<1m" }
    if remaining < 59.5 * minute { return "\(Int((remaining / minute).rounded(.up)))m" }
    if remaining < 23.5 * hour { return "\(Int((remaining / hour).rounded(.up)))h" }
    return "\(max(1, Int((remaining / day).rounded())))d"
  }
}

struct StatusViewMoveDirections: Equatable {
  let up: Bool
  let down: Bool
}

enum StatusViewPlanning {
  /// The row a drop lands in front of. `items` are the destination section's row ids in display
  /// order (children and footer rows included) before the drop; `roots` says which are top-level
  /// conversations; `index` is the final position UIKit proposes, counted without the dragged row.
  /// A drop among the dragged opener's own children (`family`) lands after that family.
  static func beforeId(
    moving id: String, family: Set<String>, items: [String], roots: Set<String>, index: Int
  ) -> String? {
    let remaining = items.filter { $0 != id }
    guard index < remaining.count else { return nil }
    return remaining[max(0, index)...].first { roots.contains($0) && !family.contains($0) }
  }

  /// The command for dropping root row `id` into `area`, or nil when the drop is not allowed:
  /// Focus takes Focus, Later and Settled rows (`canManage`) and pinned rows, which it unpins
  /// (`canManage` and `canPrefer`, Spec "Dragging a row from … the Pinned area (which unpins it)
  /// into Focus"); the Pinned area takes any row (`canPrefer`). A row its parent places moves with it.
  static func drop(_ row: StatusViewRow, into area: StatusViewArea, beforeId: String?) -> StatusViewCommand? {
    guard !row.followsParent else { return nil }
    switch area {
    case .focus:
      guard row.canManage, row.tier != .pinned || row.canPrefer else { return nil }
    case .pinned:
      guard row.canPrefer else { return nil }
    }
    return .move(sessionId: row.id, to: area, beforeId: beforeId == row.id ? nil : beforeId)
  }

  /// A drop target names a row the planner knows. Rows the layout does not list (an Outbox creation
  /// shown at the top of Focus before it reads back) stand for the top of the area, never its end.
  static func knownBefore(_ beforeId: String?, moving id: String, in area: StatusViewArea, of layout: StatusViewLayout) -> String? {
    guard let beforeId else { return nil }
    let ids = layout.rows(in: area).map(\.id)
    if ids.contains(beforeId) { return beforeId }
    return ids.first { $0 != id }
  }

  /// Accessibility Move up / Move down within the row's area: the command, or nil at the edge.
  static func step(_ id: String, up: Bool, in layout: StatusViewLayout) -> StatusViewCommand? {
    guard let found = layout.root(of: id), found.row.id == id, let area = found.area else { return nil }
    guard drop(found.row, into: area, beforeId: nil) != nil else { return nil }
    let ids = layout.rows(in: area).map(\.id)
    guard let position = ids.firstIndex(of: id) else { return nil }
    if up {
      guard position > 0 else { return nil }
      return .move(sessionId: id, to: area, beforeId: ids[position - 1])
    }
    guard position < ids.count - 1 else { return nil }
    return .move(sessionId: id, to: area, beforeId: position + 2 < ids.count ? ids[position + 2] : nil)
  }

  static func moveDirections(in layout: StatusViewLayout, includeFocus: Bool = true) -> [String: StatusViewMoveDirections] {
    var result: [String: StatusViewMoveDirections] = [:]
    func add(_ rows: [StatusViewRow], in area: StatusViewArea) {
      guard rows.count > 1 else { return }
      for (index, row) in rows.enumerated() where drop(row, into: area, beforeId: nil) != nil {
        result[row.id] = .init(up: index > 0, down: index < rows.count - 1)
      }
    }
    if includeFocus { add(layout.focus, in: .focus) }
    for section in layout.pinned {
      add(section.rows, in: .pinned(section.sectionId))
    }
    return result
  }

  /// "Move to top" of the row's own area (Focus or its pin section); nil when already first.
  static func moveToTop(_ id: String, in layout: StatusViewLayout) -> StatusViewCommand? {
    guard let found = layout.root(of: id), found.row.id == id, let area = found.area else { return nil }
    let row = found.row
    switch area {
    case .focus: guard row.canSnooze else { return nil }
    case .pinned: guard row.canPin else { return nil }
    }
    guard let first = layout.rows(in: area).first?.id, first != id else { return nil }
    return .move(sessionId: id, to: area, beforeId: first)
  }

  /// Section header Move up / Move down among the user sections (the default section stays first).
  static func moveSection(_ id: String, up: Bool, sections: [String]) -> StatusViewCommand? {
    guard let position = sections.firstIndex(of: id) else { return nil }
    if up {
      guard position > 0 else { return nil }
      return .moveSection(sectionId: id, beforeId: sections[position - 1])
    }
    guard position < sections.count - 1 else { return nil }
    return .moveSection(sectionId: id, beforeId: position + 2 < sections.count ? sections[position + 2] : nil)
  }

  /// The commands that undo a Settle or Later, one per conversation it changed, each restoring that
  /// conversation's own prior tier (an opened child already settled stays settled). `previous` is
  /// the acted-on row followed by the opened sub-conversations it carried, as they were rendered.
  /// `pins` holds where each pinned row sat (its section and the row after it): settling a pinned
  /// row unpins it, so its Undo restores it to Focus state and pins it back in place. The commands
  /// run in order.
  static func undo(
    _ previous: [StatusViewRow], now: Double, pins: [String: (area: StatusViewArea, beforeId: String?)] = [:]
  ) -> [StatusViewCommand] {
    var seen = Set<String>()
    return previous.filter { seen.insert($0.id).inserted }.flatMap { row -> [StatusViewCommand] in
      let restore = undo(row, includeOpened: false, now: now)
      guard row.tier == .pinned, !row.followsParent, let pin = pins[row.id] else { return [restore] }
      return [restore, .move(sessionId: row.id, to: pin.area, beforeId: pin.beforeId)]
    }
  }

  /// The command that undoes a Settle or Later on `previous` (the row as it was rendered). A row
  /// its parent places only has to leave Settled to be back.
  static func undo(_ previous: StatusViewRow, includeOpened: Bool, now: Double) -> StatusViewCommand {
    if previous.followsParent, previous.tier != .settled {
      return .moveToFocus(sessionId: previous.id, includeOpened: includeOpened)
    }
    switch previous.tier {
    case .later:
      if let until = previous.snoozedUntil, until > now {
        return .snooze(sessionId: previous.id, until: until, includeOpened: includeOpened)
      }
      return .moveToFocus(sessionId: previous.id, includeOpened: includeOpened)
    case .settled:
      return .settle(sessionId: previous.id, includeOpened: includeOpened)
    case .focus, .pinned:
      return .moveToFocus(sessionId: previous.id, includeOpened: includeOpened)
    }
  }
}

/// An optimistic Status view change held on screen until the catalog reads the write back (or the
/// write fails). Applying a move places the row before `beforeId`; status and pin commands place
/// the affected row(s) in their target tier without reclassifying anything else.
struct StatusViewHold: Equatable, Sendable {
  enum Kind: Equatable, Sendable {
    case move(area: StatusViewArea, beforeId: String?)
    case settle(ids: [String])
    case snooze(until: Double, ids: [String])
    case moveToFocus(ids: [String])
    case setPinned(pinned: Bool)
  }

  var sessionId: String
  var kind: Kind
  /// The published layout when the command ran.
  var base: StatusViewLayout
  /// Other local moves in flight can change a neighbour without moving this row.
  var concurrentMoves: Set<String> = []

  init?(_ command: StatusViewCommand, base: StatusViewLayout, openedIds: [String] = []) {
    switch command {
    case let .move(id, area, before):
      sessionId = id
      kind = .move(area: area, beforeId: before)
    case let .settle(id, includeOpened):
      guard let row = base.index[id] else { return nil }
      sessionId = id
      kind = .settle(ids: Self.targetIds(root: row, openedIds: openedIds, includeOpened: includeOpened))
    case let .snooze(id, until, includeOpened):
      guard let row = base.index[id] else { return nil }
      sessionId = id
      kind = .snooze(until: until, ids: Self.targetIds(root: row, openedIds: openedIds, includeOpened: includeOpened))
    case let .moveToFocus(id, includeOpened):
      guard let row = base.index[id] else { return nil }
      sessionId = id
      kind = .moveToFocus(ids: Self.targetIds(root: row, openedIds: openedIds, includeOpened: includeOpened))
    case let .setPinned(id, pinned):
      guard base.index[id] != nil else { return nil }
      sessionId = id
      kind = .setPinned(pinned: pinned)
    case .createSection, .renameSection, .deleteSection, .moveSection:
      return nil
    }
    self.base = base
  }

  private static func targetIds(root: StatusViewRow, openedIds: [String], includeOpened: Bool) -> [String] {
    guard includeOpened else { return [root.id] }
    let extras = openedIds.isEmpty ? root.children.flatMap(\.family).map(\.id) : openedIds
    var seen: Set = [root.id]
    var result = [root.id]
    for id in extras where seen.insert(id).inserted {
      result.append(id)
    }
    return result
  }

  /// Whether `layout`, the one now published, replaces the held state: the target state already
  /// landed, or the write was accepted and the published layout moved this row away from `base`.
  func released(by layout: StatusViewLayout, catalog: SessionCatalog? = nil, acknowledged: Bool = false) -> Bool {
    landed(in: layout, catalog: catalog) || (acknowledged && placement(in: layout) != placement(in: base))
  }

  /// Where the row renders: its area/tier and the row after it (or its parent and tier when nested).
  private func placement(in layout: StatusViewLayout) -> String {
    let containers: [(String, [StatusViewRow])] = [("focus", layout.focus), ("later", layout.later), ("settled", layout.settled)]
      + layout.pinned.map { ("pinned:" + ($0.sectionId ?? ""), $0.rows) }
    for (name, rows) in containers {
      if let position = rows.firstIndex(where: { $0.id == sessionId }) {
        let next = rows[(position + 1)...].first { !concurrentMoves.contains($0.id) }
        return name + ">" + (next?.id ?? "")
      }
      if let parent = rows.first(where: { $0.children.contains { $0.id == sessionId } }),
         let child = parent.children.first(where: { $0.id == sessionId }) {
        return name + ":child:" + parent.id + ":" + child.tier.rawValue
      }
    }
    return ""
  }

  /// Several holds apply in order, so a second quick command never drops the first one's change.
  static func apply(_ holds: [StatusViewHold], to layout: StatusViewLayout) -> StatusViewLayout {
    holds.reduce(layout) { $1.apply(to: $0) }
  }

  /// Overlays optimistic pin changes onto `catalog` so row flags match the held layout before read-back.
  static func apply(_ holds: [StatusViewHold], to catalog: inout SessionCatalog) {
    for hold in holds { hold.apply(to: &catalog) }
  }

  var pinnedOverrides: (ids: [String], pinned: Bool)? {
    switch kind {
    case .move(let area, _):
      ([sessionId], area.tier == .pinned)
    case .settle(let ids):
      (ids, false)
    case .setPinned(let pinned):
      ([sessionId], pinned)
    case .snooze(_, let ids), .moveToFocus(let ids):
      (ids, false)
    }
  }

  /// The optimistic `pinned` flag this hold imposes on `id`, or nil when unchanged.
  func pinnedOverride(for id: String) -> Bool? {
    guard let (ids, pinned) = pinnedOverrides, ids.contains(id) else { return nil }
    return pinned
  }

  func apply(to catalog: inout SessionCatalog) {
    guard let (ids, pinned) = pinnedOverrides else { return }
    let targets = Set(ids)
    for index in catalog.sessions.indices where targets.contains(catalog.sessions[index].id) {
      catalog.sessions[index].pinned = pinned
    }
  }

  /// The published layout already reflects this hold's target state.
  func landed(in layout: StatusViewLayout, catalog: SessionCatalog? = nil) -> Bool {
    switch kind {
    case let .move(area, beforeId):
      let ids = layout.rows(in: area).map(\.id)
      guard let position = ids.firstIndex(of: sessionId) else { return false }
      let next = position + 1 < ids.count ? ids[position + 1] : nil
      return next == beforeId
    case let .settle(ids):
      return Self.targetsLanded(ids, in: layout) { $0.tier == .settled }
    case let .snooze(until, ids):
      return Self.targetsLanded(ids, in: layout) { row in
        guard row.tier == .later else { return false }
        if let rowUntil = row.snoozedUntil { return abs(rowUntil - until) < 1 }
        return true
      }
    case let .moveToFocus(ids):
      // A row restored to its parent stands wherever that parent does.
      return Self.targetsLanded(ids, in: layout) { row in
        if row.followsParent { return row.tier != .settled }
        return row.tier == .focus && !row.woken
      }
    case let .setPinned(pinned):
      // The catalog flag is also true in named sections. Wait for the destination itself.
      if let session = catalog?.session(sessionId), session.pinned != pinned { return false }
      let destination: StatusViewArea = pinned ? .pinned(nil) : .focus
      return layout.root(of: sessionId)?.area == destination
    }
  }

  private static func targetsLanded(
    _ ids: [String], in layout: StatusViewLayout, matching: (StatusViewRow) -> Bool
  ) -> Bool {
    guard let primary = ids.first, let root = layout.index[primary], matching(root) else { return false }
    return ids.dropFirst().allSatisfy { id in
      guard let row = layout.index[id] else { return true }
      return matching(row)
    }
  }

  func apply(to layout: StatusViewLayout) -> StatusViewLayout {
    switch kind {
    case let .move(area, beforeId):
      return applyPlacement(area: area, beforeId: beforeId, atTop: false, to: layout)
    case let .settle(ids):
      return applyStatus(ids: ids, to: layout)
    case let .snooze(_, ids):
      return applyStatus(ids: ids, to: layout)
    case let .moveToFocus(ids):
      return applyStatus(ids: ids, to: layout)
    case let .setPinned(pinned):
      return applyPlacement(area: pinned ? .pinned(nil) : .focus, beforeId: nil, atTop: true, to: layout)
    }
  }

  private func applyPlacement(
    area: StatusViewArea, beforeId: String?, atTop: Bool, to layout: StatusViewLayout
  ) -> StatusViewLayout {
    // The rows that follow the moved one come along; other nested rows stay where they are.
    var result = layout
    guard let extracted = result.extractRow(id: sessionId, keepChildren: layout.root(of: sessionId)?.area == area) else { return layout }
    let moved = Self.retier(extracted, to: area.tier)
    result.insertRow(moved, in: area, beforeId: beforeId, atTop: atTop)
    return result
  }

  private func applyStatus(ids: [String], to layout: StatusViewLayout) -> StatusViewLayout {
    let targetSet = Set(ids)
    guard !targetSet.isEmpty, layout.index[sessionId] != nil else { return layout }
    var result = layout
    var extracted: [String: StatusViewRow] = [:]
    // Left by a parent that settles: they place themselves again, in Focus.
    var orphaned: [StatusViewRow] = []
    var settles = false
    if case .settle = kind { settles = true }

    func extract(from rows: inout [StatusViewRow]) {
      var next: [StatusViewRow] = []
      next.reserveCapacity(rows.count)
      for var row in rows {
        if targetSet.contains(row.id) {
          var keptChildren: [StatusViewRow] = []
          var promoted: [StatusViewRow] = []
          for child in row.children {
            if targetSet.contains(child.id) || (child.followsParent && !settles) {
              keptChildren.append(child)
            } else if child.followsParent {
              orphaned.append(Self.unfollowed(child))
            } else {
              promoted.append(child)
            }
          }
          row.children = keptChildren
          extracted[row.id] = row
          next.append(contentsOf: promoted)
        } else {
          var keptChildren: [StatusViewRow] = []
          for child in row.children {
            if targetSet.contains(child.id) {
              var child = child
              if child.followsParent { child.placeholderParentId = row.id }
              extracted[child.id] = child
            } else {
              keptChildren.append(child)
            }
          }
          row.children = keptChildren
          next.append(row)
        }
      }
      rows = next
    }

    result.mutateRowLists { extract(from: &$0) }
    result.focus.insert(contentsOf: orphaned, at: 0)

    guard let rawRoot = extracted[sessionId] else { return layout }
    if case .moveToFocus = kind, result.returnToParent(rawRoot) { return result }
    var movedRoot = transformed(rawRoot)
    var movedChildren: [StatusViewRow] = []
    var seen: Set = [sessionId]
    for source in rawRoot.children + ids.dropFirst().compactMap({ extracted[$0] }) {
      for member in source.family where seen.insert(member.id).inserted {
        var flat = transformed(member)
        flat.children = []
        flat.followsParent = !settles
        flat.placeholderParentId = nil
        movedChildren.append(flat)
      }
    }
    movedRoot.children = movedChildren

    switch kind {
    case .settle:
      result.settled.insert(movedRoot, at: 0)
    case .snooze(let until, _):
      let position = result.later.firstIndex { existing in
        let existingUntil = existing.snoozedUntil ?? .infinity
        if existingUntil != until { return existingUntil > until }
        return existing.id > movedRoot.id
      } ?? result.later.count
      result.later.insert(movedRoot, at: position)
    case .moveToFocus:
      result.focus.insert(movedRoot, at: 0)
    case .move, .setPinned:
      break
    }
    return result
  }

  private static func unfollowed(_ row: StatusViewRow) -> StatusViewRow {
    var row = row
    row.tier = .focus
    row.snoozedUntil = nil
    row.followsParent = false
    return row
  }

  private func transformed(_ row: StatusViewRow) -> StatusViewRow {
    var updated = row
    switch kind {
    case .settle:
      updated.tier = .settled
      updated.snoozedUntil = nil
      updated.woken = false
      updated.idle = false
    case .snooze(let until, _):
      updated.tier = .later
      updated.snoozedUntil = until
      updated.woken = false
      updated.idle = false
    case .moveToFocus:
      updated.tier = .focus
      updated.snoozedUntil = nil
      updated.woken = false
    case .move, .setPinned:
      break
    }
    return updated
  }

  private static func retier(_ row: StatusViewRow, to tier: StatusViewRow.Tier) -> StatusViewRow {
    var row = row
    row.tier = tier
    row.snoozedUntil = nil
    row.woken = false
    row.children = row.children.map { retier($0, to: tier) }
    return row
  }
}

/// An optimistic Archive / Unarchive write held until the catalog reads back `archived`.
/// Applies `archived` across `sessionId` and its open tabs / opened tree, and drops
/// newly archived sessions from the Status view layout until read-back.
struct ArchiveHold: Equatable, Sendable {
  var sessionId: String
  var archived: Bool
  var ids: Set<String>

  init(sessionId: String, archived: Bool, catalog: SessionCatalog) {
    self.sessionId = sessionId
    self.archived = archived
    var children: [String: [String]] = [:]
    for session in catalog.sessions {
      for owner in [session.parentSessionId, session.openedBySessionId, session.openedByRootSessionId] {
        guard let owner, !owner.isEmpty, owner != session.id else { continue }
        children[owner, default: []].append(session.id)
      }
    }
    var visited: Set = [sessionId]
    var queue = [sessionId]
    while !queue.isEmpty {
      let current = queue.removeFirst()
      for child in children[current] ?? [] where visited.insert(child).inserted {
        queue.append(child)
      }
    }
    ids = visited
  }

  func released(by catalog: SessionCatalog) -> Bool {
    guard let session = catalog.session(sessionId) else { return true }
    return session.archived == archived
  }

  static func apply(_ holds: [ArchiveHold], to catalog: inout SessionCatalog) {
    for hold in holds { hold.apply(to: &catalog) }
  }

  func apply(to catalog: inout SessionCatalog) {
    for index in catalog.sessions.indices where ids.contains(catalog.sessions[index].id) {
      catalog.sessions[index].archived = archived
    }
  }

  static func apply(_ holds: [ArchiveHold], to layout: StatusViewLayout) -> StatusViewLayout {
    holds.reduce(layout) { $1.apply(to: $0) }
  }

  func apply(to layout: StatusViewLayout) -> StatusViewLayout {
    guard archived else { return layout }
    var result = layout
    result.mutateRowLists { rows in
      var next: [StatusViewRow] = []
      next.reserveCapacity(rows.count)
      for row in rows {
        if ids.contains(row.id) {
          for child in row.children where !ids.contains(child.id) {
            next.append(child)
          }
        } else {
          var kept = row
          kept.children = kept.children.filter { !ids.contains($0.id) }
          next.append(kept)
        }
      }
      rows = next
    }
    return result
  }
}

extension SessionCatalog {
  /// Active (not archived) conversations below `id` by the runtime's parent rule (the planner's
  /// opened tree), Tabs excluded. A runtime older than `parents` falls back to direct openers.
  func activeOpenedDescendants(of id: String) -> [String] {
    if let view = statusView, view.parents != nil {
      return view.descendants(of: id).filter { childId in
        guard let session = session(childId) else { return false }
        return !session.archived && !SessionRows.isTab(session)
      }
    }
    return sessions.compactMap { session in
      guard !session.archived, !SessionRows.isTab(session), session.id != id,
        session.openedBySessionId == id || session.openedByRootSessionId == id
      else { return nil }
      return session.id
    }
  }
}

/// What opening a conversation marks read. The page's own conversation is read up to its latest
/// message; its root conversation (itself, or the conversation a Tab belongs to) is also read up to
/// a woken snooze, the unread the Status view derives from `max(lastMessageAt, snoozedUntil)`. A Tab
/// never clears its root's own unread messages, which the person has not seen.
enum StatusViewRead {
  struct Receipt: Equatable, Sendable {
    var sessionId: String
    /// `lastReadAt` to write (server clock), or nil when only acknowledging a failed turn.
    var at: Double?
    /// The watermark the local viewed store records, so the list clears before the receipt syncs.
    var viewed: Double?
    /// Latest failed turn id to acknowledge on `sessionId`, if unseen.
    var seenFailedUserMsgId: String?
  }

  static func receipts(page: SessionItem, root: SessionItem, rootRow: StatusViewRow?, now: Double) -> [Receipt] {
    var result: [Receipt] = []
    let readAt: Double?
    let viewedAt: Double?
    if let message = page.lastMessageAt, message.isFinite, !page.isTabClosed, message > (page.lastReadAt ?? -.infinity) {
      readAt = max(now, message)
      viewedAt = message
    } else {
      readAt = nil
      viewedAt = nil
    }
    let seenFailed = page.latestTurnFailed ? page.lastFailedUserMsgId : nil
    if readAt != nil || seenFailed != nil {
      result.append(Receipt(sessionId: page.id, at: readAt, viewed: viewedAt, seenFailedUserMsgId: seenFailed))
    }
    guard let rootRow, rootRow.id == root.id else { return result }
    let read = root.lastReadAt ?? -.infinity
    if let wokeAt = root.snoozedUntil, wokeAt.isFinite, wokeAt <= now, rootRow.woken, wokeAt > read {
      let at = max(now, wokeAt)
      if let index = result.firstIndex(where: { $0.sessionId == root.id }) {
        result[index].at = max(result[index].at ?? -.infinity, at)
        result[index].viewed = max(result[index].viewed ?? -.infinity, wokeAt)
      } else {
        result.append(Receipt(sessionId: root.id, at: at, viewed: wokeAt, seenFailedUserMsgId: nil))
      }
    }
    return result
  }
}
