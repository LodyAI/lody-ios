import Foundation

/// Active orthogonal filters for the Home chat list (Status, Project, Time, and Archived views).
struct HomeChatFilter: Equatable, Sendable {
  var machineIds: Set<String> = []
  var ownerIds: Set<String> = []

  var isEmpty: Bool { machineIds.isEmpty && ownerIds.isEmpty }

  func matches(_ session: SessionItem) -> Bool {
    if !machineIds.isEmpty && !machineIds.contains(session.machineId) {
      return false
    }
    if !ownerIds.isEmpty {
      guard let uid = session.userId, ownerIds.contains(uid) else { return false }
    }
    return true
  }

  /// Filters a runtime `StatusViewLayout` without re-sorting any rows.
  ///
  /// - Cross-machine / cross-owner parent-child sessions are filtered per session:
  ///   a matching child whose parent is filtered out is promoted in place so no matching
  ///   conversation disappears.
  /// - Filtered-out pinned roots increment each pin section's `hiddenCount` so the existing
  ///   "N sessions hidden in this view" line stays accurate.
  func filtered(_ layout: StatusViewLayout, sessions: some SessionLookup) -> StatusViewLayout {
    guard !isEmpty else { return layout }

    func filterRows(_ rows: [StatusViewRow]) -> (rows: [StatusViewRow], hiddenRoots: Int) {
      var result: [StatusViewRow] = []
      result.reserveCapacity(rows.count)
      var hiddenRoots = 0
      for row in rows {
        let matchingChildren: [StatusViewRow] = row.children.flatMap(\.family).compactMap { child in
          guard let session = sessions[child.id], matches(session) else { return nil }
          var kept = child
          kept.children = []
          return kept
        }
        if let session = sessions[row.id], matches(session) {
          var kept = row
          kept.children = matchingChildren
          result.append(kept)
        } else {
          hiddenRoots += 1
          result.append(contentsOf: matchingChildren)
        }
      }
      return (result, hiddenRoots)
    }

    var next = layout
    next.pinned = layout.pinned.compactMap { section in
      let (kept, hidden) = filterRows(section.rows)
      var updated = section
      updated.rows = kept
      updated.hiddenCount += hidden
      // Keep user pin sections even when empty (drop targets) and keep default section when any row or hidden notice remains.
      if updated.sectionId == nil && updated.rows.isEmpty && updated.hiddenCount == 0 {
        return nil
      }
      return updated
    }
    next.focus = filterRows(layout.focus).rows
    next.later = filterRows(layout.later).rows
    next.settled = filterRows(layout.settled).rows
    return next
  }
}

/// Both pickers count the same set of visible conversations.
struct HomeFilterCounts: Sendable {
  private(set) var machines: [String: Int] = [:]
  private(set) var owners: [String: Int] = [:]

  init() {}

  mutating func include(_ session: SessionItem) {
    if !session.machineId.isEmpty { machines[session.machineId, default: 0] += 1 }
    if let owner = session.userId, !owner.isEmpty { owners[owner, default: 0] += 1 }
  }

  init(_ catalog: SessionCatalog, archived: Bool) {
    if let index = catalog.preparedIndex.value {
      self = archived ? index.archived : index.active
      return
    }
    let sessions = catalog.sessions
    for i in sessions.indices where sessions[i].archived == archived && !SessionRows.isTab(sessions[i]) {
      include(sessions[i])
    }
  }
}

/// One candidate computer in the Machine filter picker.
struct HomeMachineCandidate: Equatable, Sendable {
  let id: String
  let name: String
  let os: String
  /// `true` when online, `false` when offline (live presence), `nil` when presence is unknown.
  let online: Bool?
  let sessionCount: Int

  var symbol: String {
    CreateSessionContext.machineSymbol(os: os.isEmpty ? nil : os, name: name)
  }

  /// Builds the ordered machine candidate list for a workspace:
  /// - Live presence: online machines first (sorted by name), then offline machines that still
  ///   have >= 1 visible session below (sorted by name); offline machines with 0 sessions are omitted.
  /// - Unknown presence: all known workspace machines (plus any machine owning visible sessions),
  ///   sorted by name with `online == nil`.
  static func list(
    from catalog: SessionCatalog,
    presence: SettingsMachinePresence,
    archived: Bool
  ) -> [HomeMachineCandidate] {
    list(from: catalog, presence: presence, counts: HomeFilterCounts(catalog, archived: archived).machines)
  }

  static func list(
    from catalog: SessionCatalog, presence: SettingsMachinePresence, counts: [String: Int]
  ) -> [HomeMachineCandidate] {
    var allIds: Set<String> = []
    for id in catalog.machineIds where !id.isEmpty { allIds.insert(id) }
    for id in counts.keys where !id.isEmpty { allIds.insert(id) }

    func displayName(_ id: String) -> String {
      if let name = catalog.machineNames[id], !name.isEmpty { return name }
      return id
    }

    func sortByName(_ lhs: HomeMachineCandidate, _ rhs: HomeMachineCandidate) -> Bool {
      let cmp = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
      if cmp != .orderedSame { return cmp == .orderedAscending }
      return lhs.id < rhs.id
    }

    if presence.state == "live" {
      for id in presence.onlineMachineIds where !id.isEmpty && catalog.machineIds.contains(id) {
        allIds.insert(id)
      }
      var onlineList: [HomeMachineCandidate] = []
      var offlineList: [HomeMachineCandidate] = []
      for id in allIds {
        let isOnline = presence.status(of: id) == "online"
        let count = counts[id] ?? 0
        if isOnline {
          onlineList.append(HomeMachineCandidate(
            id: id,
            name: displayName(id),
            os: catalog.machineOs[id] ?? "",
            online: true,
            sessionCount: count
          ))
        } else if count > 0 {
          offlineList.append(HomeMachineCandidate(
            id: id,
            name: displayName(id),
            os: catalog.machineOs[id] ?? "",
            online: false,
            sessionCount: count
          ))
        }
      }
      onlineList.sort(by: sortByName)
      offlineList.sort(by: sortByName)
      return onlineList + offlineList
    }

    return allIds.map { id in
      HomeMachineCandidate(
        id: id,
        name: displayName(id),
        os: catalog.machineOs[id] ?? "",
        online: nil,
        sessionCount: counts[id] ?? 0
      )
    }.sorted(by: sortByName)
  }
}

/// One candidate person in the Owner filter picker.
struct HomeOwnerCandidate: Equatable, Sendable {
  let id: String
  let name: String
  let image: String?
  let isMe: Bool
  let sessionCount: Int

  var initial: String {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    return String((trimmed.isEmpty ? "?" : trimmed).prefix(1)).uppercased()
  }

  /// Current user first, followed by other workspace members and session owners sorted by name.
  static func list(
    from catalog: SessionCatalog,
    members: [String: WorkspaceMember],
    currentUserId: String,
    archived: Bool
  ) -> [HomeOwnerCandidate] {
    list(members: members, currentUserId: currentUserId, counts: HomeFilterCounts(catalog, archived: archived).owners)
  }

  static func list(
    members: [String: WorkspaceMember], currentUserId: String, counts: [String: Int]
  ) -> [HomeOwnerCandidate] {
    var ids = Set(members.keys)
    ids.formUnion(counts.keys)
    if !currentUserId.isEmpty { ids.insert(currentUserId) }

    let candidates = ids.compactMap { id -> HomeOwnerCandidate? in
      guard !id.isEmpty else { return nil }
      let member = members[id]
      let rawName = member?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let displayName = rawName.isEmpty ? id : rawName
      return HomeOwnerCandidate(
        id: id,
        name: displayName,
        image: member?.image,
        isMe: id == currentUserId,
        sessionCount: counts[id] ?? 0
      )
    }

    return candidates.sorted { lhs, rhs in
      if lhs.isMe != rhs.isMe { return lhs.isMe }
      let cmp = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
      if cmp != .orderedSame { return cmp == .orderedAscending }
      return lhs.id < rhs.id
    }
  }
}

enum HomeFilterTab: Int, Sendable {
  case machines = 0
  case owners = 1
}

/// Per-workspace local persistence for Machine and Owner filters, with automatic pruning of removed candidates.
enum HomeFilterStore {
  private static let machinePrefix = "homeMachineFilter:"
  private static let ownerPrefix = "homeOwnerFilter:"

  static func machineIds(for workspaceKey: String, defaults: UserDefaults = .standard) -> [String] {
    guard !workspaceKey.isEmpty else { return [] }
    return sanitized(defaults.stringArray(forKey: machinePrefix + workspaceKey) ?? [])
  }

  static func setMachineIds(_ ids: [String], for workspaceKey: String, defaults: UserDefaults = .standard, notify: Bool = true) {
    guard !workspaceKey.isEmpty else { return }
    let clean = sanitized(ids)
    let key = machinePrefix + workspaceKey
    let existing = sanitized(defaults.stringArray(forKey: key) ?? [])
    guard clean != existing else { return }
    if clean.isEmpty {
      defaults.removeObject(forKey: key)
    } else {
      defaults.set(clean, forKey: key)
    }
    if notify { NotificationCenter.default.post(name: .lodyHomeFilterChanged, object: nil) }
  }

  static func ownerIds(for workspaceKey: String, defaults: UserDefaults = .standard) -> [String] {
    guard !workspaceKey.isEmpty else { return [] }
    return sanitized(defaults.stringArray(forKey: ownerPrefix + workspaceKey) ?? [])
  }

  static func setOwnerIds(_ ids: [String], for workspaceKey: String, defaults: UserDefaults = .standard, notify: Bool = true) {
    guard !workspaceKey.isEmpty else { return }
    let clean = sanitized(ids)
    let key = ownerPrefix + workspaceKey
    let existing = sanitized(defaults.stringArray(forKey: key) ?? [])
    guard clean != existing else { return }
    if clean.isEmpty {
      defaults.removeObject(forKey: key)
    } else {
      defaults.set(clean, forKey: key)
    }
    if notify { NotificationCenter.default.post(name: .lodyHomeFilterChanged, object: nil) }
  }

  static func toggleMachine(_ id: String, for workspaceKey: String, defaults: UserDefaults = .standard) {
    var current = machineIds(for: workspaceKey, defaults: defaults)
    if let index = current.firstIndex(of: id) {
      current.remove(at: index)
    } else {
      current.append(id)
    }
    setMachineIds(current, for: workspaceKey, defaults: defaults)
  }

  static func toggleOwner(_ id: String, for workspaceKey: String, defaults: UserDefaults = .standard) {
    var current = ownerIds(for: workspaceKey, defaults: defaults)
    if let index = current.firstIndex(of: id) {
      current.remove(at: index)
    } else {
      current.append(id)
    }
    setOwnerIds(current, for: workspaceKey, defaults: defaults)
    if !current.isEmpty && HomeScope.stored(for: workspaceKey, defaults: defaults) != .team {
      HomeScope.store(.team, for: workspaceKey, defaults: defaults)
    }
  }

  static func clearAll(for workspaceKey: String, defaults: UserDefaults = .standard) {
    guard !workspaceKey.isEmpty else { return }
    let hadMachines = !machineIds(for: workspaceKey, defaults: defaults).isEmpty
    let hadOwners = !ownerIds(for: workspaceKey, defaults: defaults).isEmpty
    guard hadMachines || hadOwners else { return }
    defaults.removeObject(forKey: machinePrefix + workspaceKey)
    defaults.removeObject(forKey: ownerPrefix + workspaceKey)
    NotificationCenter.default.post(name: .lodyHomeFilterChanged, object: nil)
  }

  /// Auto-prunes removed machines (or clears when <= 1 candidate remains) once the catalog & live presence have loaded.
  @discardableResult
  static func pruneMachines(
    for workspaceKey: String,
    candidates: [HomeMachineCandidate],
    canPrune: Bool,
    defaults: UserDefaults = .standard
  ) -> [String] {
    let current = machineIds(for: workspaceKey, defaults: defaults)
    guard canPrune, !current.isEmpty else { return current }
    if candidates.count <= 1 {
      setMachineIds([], for: workspaceKey, defaults: defaults, notify: false)
      return []
    }
    let valid = Set(candidates.map(\.id))
    let pruned = current.filter { valid.contains($0) }
    if pruned != current {
      setMachineIds(pruned, for: workspaceKey, defaults: defaults, notify: false)
    }
    return pruned
  }

  /// Auto-prunes removed owners once workspace members and catalog have loaded.
  @discardableResult
  static func pruneOwners(
    for workspaceKey: String,
    candidates: [HomeOwnerCandidate],
    canPrune: Bool,
    defaults: UserDefaults = .standard
  ) -> [String] {
    let current = ownerIds(for: workspaceKey, defaults: defaults)
    guard canPrune, !current.isEmpty else { return current }
    if candidates.count <= 1 {
      setOwnerIds([], for: workspaceKey, defaults: defaults, notify: false)
      return []
    }
    let valid = Set(candidates.map(\.id))
    let pruned = current.filter { valid.contains($0) }
    if pruned != current {
      setOwnerIds(pruned, for: workspaceKey, defaults: defaults, notify: false)
    }
    return pruned
  }

  private static func sanitized(_ ids: [String]) -> [String] {
    var seen: Set<String> = []
    var result: [String] = []
    for id in ids where !id.isEmpty && seen.insert(id).inserted {
      result.append(id)
    }
    return result
  }
}

extension Notification.Name {
  static let lodyHomeFilterChanged = Notification.Name("LodyHomeFilterChanged")
}
