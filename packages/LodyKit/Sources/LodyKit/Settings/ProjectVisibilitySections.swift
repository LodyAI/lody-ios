import Foundation

struct VisibilityRow: Codable, Equatable, Sendable {
  var machineId: String
  var localProjectId: String
  var ownerUserId: String
  var sharedWithTeam: Bool
  var updatedAt: Double

  var id: String {
    "visibility:\(ProjectVisibilitySections.uriComponent(machineId)):\(ProjectVisibilitySections.uriComponent(localProjectId))"
  }
}

struct ProjectWorktreeConfigData: Codable, Equatable, Sendable {
  var bash: String?
  var powershell: String?
  var timeoutMs: Int?

  var isEmpty: Bool {
    let hasBash = !(bash?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    let hasPs = !(powershell?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    return !hasBash && !hasPs
  }

  func wireDictionary() -> [String: Any] {
    var scripts: [String: String] = [:]
    if let bash, !bash.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { scripts["bash"] = bash }
    if let powershell, !powershell.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { scripts["powershell"] = powershell }
    var dict: [String: Any] = ["scripts": scripts]
    if let timeoutMs, timeoutMs > 0 { dict["timeoutMs"] = timeoutMs }
    return dict
  }
}

struct GitHubProjectRow: Codable, Equatable, Sendable {
  var repoFullName: String
  var name: String
  var `private`: Bool
  var worktreeSetup: ProjectWorktreeConfigData?
  var worktreeCleanup: ProjectWorktreeConfigData?

  var id: String { "github:\(repoFullName)" }
  var owner: String { repoFullName.split(separator: "/").first.map(String.init) ?? "" }

  var valid: Bool {
    let parts = repoFullName.split(separator: "/", omittingEmptySubsequences: false)
    return parts.count == 2 && parts.allSatisfy { !$0.isEmpty && !$0.contains(where: \.isWhitespace) }
  }
}

struct VisibilitySnapshot: Codable, Equatable, Sendable {
  var userId: String
  var rows: [VisibilityRow]
  /// The user's own machines; nil when the machine read failed (or a cache predates it).
  var ownedMachineIds: [String]?
  /// Registered shared workspace Cloud Machines (`svc_ws_<workspaceId>`).
  var sharedCloudMachineIds: [String]?
  /// Enabled GitHub repositories in this workspace, with their worktree script configs.
  var githubRepos: [GitHubProjectRow]?

  init(
    userId: String,
    rows: [VisibilityRow],
    ownedMachineIds: [String]? = nil,
    sharedCloudMachineIds: [String]? = nil,
    githubRepos: [GitHubProjectRow]? = nil
  ) {
    self.userId = userId
    self.rows = rows
    self.ownedMachineIds = ownedMachineIds
    self.sharedCloudMachineIds = sharedCloudMachineIds
    self.githubRepos = githubRepos
  }

  func isSharedCloudMachine(_ machineId: String) -> Bool {
    sharedCloudMachineIds?.contains(machineId) == true
  }

  /// Registrations plus, as desktop does, a private row for each catalog project on the user's
  /// own machine and a shared row for each catalog project on a shared workspace Cloud Machine.
  func effectiveRows(catalog: SettingsCatalog) -> [VisibilityRow] {
    let owned = ownedMachineIds.map { Set($0) } ?? []
    let sharedCloud = sharedCloudMachineIds.map { Set($0) } ?? []
    guard !owned.isEmpty || !sharedCloud.isEmpty else { return rows }
    var result = rows
    var keys = Set(rows.map(\.id))
    for project in catalog.projects {
      guard let local = ProjectVisibilitySections.localId(project) else { continue }
      if owned.contains(project.machineId) {
        let row = VisibilityRow(machineId: project.machineId, localProjectId: local, ownerUserId: userId, sharedWithTeam: false, updatedAt: 0)
        if keys.insert(row.id).inserted { result.append(row) }
      } else if sharedCloud.contains(project.machineId) {
        let cloudOwner = catalog.machineOwners[project.machineId] ?? ""
        let ownerId = cloudOwner.isEmpty ? "svc_ws" : cloudOwner
        let row = VisibilityRow(machineId: project.machineId, localProjectId: local, ownerUserId: ownerId, sharedWithTeam: true, updatedAt: 1)
        if keys.insert(row.id).inserted { result.append(row) }
      }
    }
    return result
  }

  var valid: Bool {
    !userId.isEmpty && rows.count <= 10000 && rows.allSatisfy {
      !$0.machineId.isEmpty && !$0.localProjectId.isEmpty && !$0.ownerUserId.isEmpty
        && $0.updatedAt.isFinite && $0.updatedAt >= 0
    } && (githubRepos?.allSatisfy(\.valid) != false)
  }
}

struct VisibilityRequest: Encodable, Equatable, Sendable {
  var page = "projects"
  var workspaceId: String
  var action: String
  var machineId: String?
  var localProjectId: String?
  var sharedWithTeam: Bool?
  var repoFullName: String?
  var phase: String?
  var config: WorktreeWirePayload?

  struct WorktreeWirePayload: Encodable, Equatable, Sendable {
    var scripts: [String: String]
    var timeoutMs: Int?
  }

  static func list(_ workspaceId: String) -> VisibilityRequest {
    VisibilityRequest(workspaceId: workspaceId, action: "list")
  }

  static func set(_ workspaceId: String, row: VisibilityRow, shared: Bool) -> VisibilityRequest {
    VisibilityRequest(
      workspaceId: workspaceId, action: "set", machineId: row.machineId, localProjectId: row.localProjectId,
      sharedWithTeam: shared
    )
  }

  static func setGithubWorktree(
    _ workspaceId: String,
    repoFullName: String,
    phase: String,
    config: ProjectWorktreeConfigData
  ) -> VisibilityRequest {
    var scripts: [String: String] = [:]
    if let bash = config.bash, !bash.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      scripts["bash"] = bash
    }
    if let ps = config.powershell, !ps.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      scripts["powershell"] = ps
    }
    return VisibilityRequest(
      workspaceId: workspaceId,
      action: "setGithubWorktree",
      repoFullName: repoFullName,
      phase: phase,
      config: WorktreeWirePayload(scripts: scripts, timeoutMs: config.timeoutMs)
    )
  }
}

/// The request and the signed-in account the page already holds (so the list skips a session lookup).
typealias VisibilityService = @MainActor (VisibilityRequest, String) async throws -> VisibilitySnapshot

enum ProjectVisibilitySections {
  private static let unreserved = CharacterSet(
    charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()"
  )

  static func uriComponent(_ value: String) -> String {
    value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? value
  }

  /// Short trailing path (`parent/folder`) for compact list rows; full path stays in detail.
  static func pathTail(_ path: String) -> String {
    let parts = path.split(whereSeparator: { $0 == "/" || $0 == "\\" })
    if parts.count <= 2 { return path }
    return parts.suffix(2).joined(separator: "/")
  }

  static func make(
    _ snapshot: VisibilitySnapshot?,
    catalog: SettingsCatalog,
    enabled: Bool,
    presence: SettingsMachinePresence = .unknown,
    query: String = ""
  ) -> [LodyListSection] {
    let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
    var order: [String] = []
    var groups: [String: LodyListSection] = [:]
    func machineName(for machine: String) -> String {
      catalog.machineNames[machine].flatMap { $0.isEmpty ? nil : $0 } ?? machine
    }
    func matches(_ values: String...) -> Bool {
      guard !needle.isEmpty else { return true }
      return values.contains { $0.localizedCaseInsensitiveContains(needle) }
    }
    func append(_ row: LodyListRow, to machine: String) {
      if groups[machine] == nil {
        var section = LodyListSection()
        section.id = machine
        SettingsText.statusHeader(
          &section, name: machineName(for: machine),
          status: presence.status(of: machine)
        )
        groups[machine] = section
        order.append(machine)
      }
      groups[machine]?.rows.append(row)
    }

    let effective = snapshot?.effectiveRows(catalog: catalog) ?? []
    for item in effective {
      let project = catalog.projects.first { $0.id == "\(item.machineId):local:\(item.localProjectId)" }
      let owned = item.ownerUserId == snapshot?.userId
      let sharedCloud = snapshot?.isSharedCloudMachine(item.machineId) == true
      let canViewPath = owned || sharedCloud
      let title = project.flatMap { $0.name.isEmpty ? nil : $0.name } ?? item.localProjectId
      let path = canViewPath ? (project?.rootPath ?? "") : ""
      let hostName = machineName(for: item.machineId)
      guard matches(title, path, hostName) else { continue }
      let valueLabel = text(item.sharedWithTeam ? "sharedValue" : "private")
      var row = LodyListRow()
      row.id = item.id
      row.title = title
      row.subtitle = canViewPath ? pathTail(path) : text("othersOwner")
      row.subtitleMono = canViewPath
      row.image = "folder"
      row.accessibilityValue = valueLabel
      // Icon-first: show compact trailing status symbol without repeating verbose prose.
      row.valueSymbol = symbol(item.sharedWithTeam)
      row.disclosure = true
      row.navigates = true
      row.action = true
      if canViewPath, project != nil {
        row.menuActions = [LodyListAction(id: "rename", title: String(localized: "session.action.rename", bundle: .lody), symbol: "pencil")]
      }
      append(row, to: item.machineId)
    }

    // The local catalog is the list's source. Before the first registration read, or when the
    // machine read failed, a project without a row shows as unknown. Once the user's machines
    // are known, unregistered projects on others' machines stay hidden (desktop).
    let ownershipKnown = snapshot?.ownedMachineIds != nil
    for project in catalog.projects {
      guard let local = localId(project) else { continue }
      if effective.contains(where: { $0.machineId == project.machineId && $0.localProjectId == local }) { continue }
      if ownershipKnown { continue }
      let title = project.name.isEmpty ? local : project.name
      let hostName = machineName(for: project.machineId)
      guard matches(title, project.rootPath, hostName) else { continue }
      var row = LodyListRow()
      row.id = "unknown:\(project.id)"
      row.title = title
      row.subtitle = pathTail(project.rootPath)
      row.subtitleMono = true
      row.image = "folder"
      row.valueSymbol = "questionmark.circle"
      row.accessibilityValue = text("unknown")
      row.disclosure = true
      row.navigates = true
      row.action = true
      append(row, to: project.machineId)
    }
    return order.compactMap { groups[$0] }
  }

  /// Enabled workspace GitHub repositories, sorted by owner/name, using owner avatars + lock icons.
  static func githubSection(_ repos: [GitHubProjectRow]?, query: String = "") -> LodyListSection? {
    guard let repos, !repos.isEmpty else { return nil }
    let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
    let filtered = repos
      .filter { needle.isEmpty || $0.repoFullName.localizedCaseInsensitiveContains(needle) || $0.name.localizedCaseInsensitiveContains(needle) }
      .sorted { $0.repoFullName.localizedStandardCompare($1.repoFullName) == .orderedAscending }
    guard !filtered.isEmpty else { return nil }
    let rows = filtered.map { repo -> LodyListRow in
      var row = LodyListRow()
      row.id = repo.id
      row.title = repo.name.isEmpty ? repo.repoFullName : repo.name
      row.subtitle = repo.owner
      row.subtitleMono = true
      row.repository = repo.repoFullName
      if repo.private {
        row.valueSymbol = "lock"
        row.accessibilityValue = text("private")
      }
      row.disclosure = true
      row.navigates = true
      row.action = true
      return row
    }
    var section = LodyListSection()
    section.id = "githubProjects"
    section.header = "GitHub"
    section.rows = rows
    return section
  }

  /// The local project id of a catalog `<machine>:local:<id>` project.
  static func localId(_ project: SettingsProject) -> String? {
    let prefix = "\(project.machineId):local:"
    guard project.id.hasPrefix(prefix) else { return nil }
    return String(project.id.dropFirst(prefix.count))
  }

  static func symbol(_ shared: Bool) -> String { shared ? "person.2" : "lock" }

  static func text(_ key: String) -> String { String(localized: String.LocalizationValue("settings.projects." + key), bundle: .lody) }
}
