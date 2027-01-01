import LodyCore
import Foundation

@MainActor
struct CreateSessionService {
  var options: (_ workspaceId: String, _ projectId: String?) async throws -> CreationOptions
  /// Full workspace options snapshot including offline machines, for the offline Share Extension.
  var shareOptions: (_ workspaceId: String) async throws -> CreationOptions = { _ in
    throw CocoaError(.featureUnsupported)
  }
  var repositories: (_ workspaceId: String) async throws -> [String]
  var branches: (_ workspaceId: String, _ repo: String, _ page: Int) async throws -> CreateBranches
  var readPrefs: (_ key: String) async -> CreatePrefs?
  var writePrefs: (_ key: String, _ prefs: CreatePrefs) -> Void
  var put: (_ userId: String, _ workspaceId: String, _ json: String, _ submitted: OutboxDraft?) -> Task<Void, Error>
  var persistShare = true
  var workspaceMode: (String) -> WorkspaceContentMode = { WorkspaceModePins.shared.mode($0) }
  var refreshCapability: (_ workspace: String, _ config: String) async throws -> Void = { _, _ in }
  /// Settings › Agents' Refresh: the machine re-reads the agent's capabilities and every model's
  /// options (progress arrives as `lodyProviderRefreshProgress`).
  var probeProvider: (_ target: ProviderTarget) async throws -> ProviderProbe = { _ in throw CancellationError() }
  var cachedOptions: (_ userId: String, _ workspaceId: String, _ projectId: String?) async -> CreationOptions? = { _, _, _ in nil }
  var cachedRoles: (_ userId: String, _ workspaceId: String) async -> [RuntimeContract.AgentRoleItem]? = { _, _ in nil }
  /// Agent Roles readable by this user (runtime `agentRoles` list); none without a runtime.
  var roles: (_ workspaceId: String) async throws -> [RuntimeContract.AgentRoleItem] = { _ in [] }
  /// The workspace's MCP server catalog and project defaults (runtime `mcpCatalog`); empty without a runtime.
  var mcpCatalog: (_ workspaceId: String) async throws -> RuntimeContract.McpCatalogResult = { _ in
    .init(servers: [], projectDefaults: [:], synced: false)
  }
  /// The workspace's multi-repository projects (runtime `projectGroups`); none without a runtime.
  var projectGroups: (_ workspaceId: String) async throws -> [RuntimeContract.ProjectGroupItem] = { _ in [] }
  /// Team-sharing visibility for local projects on other members' computers (plaintext or E2EE).
  var projectVisibility: (_ userId: String, _ workspaceId: String) async throws -> CreateProjectVisibility? = { _, _ in nil }

  var cachedBranches: (_ userId: String, _ workspaceId: String, _ repo: String) async -> CreateBranches? = { _, _, _ in nil }
  var persistBranches: (_ userId: String, _ workspaceId: String, _ repo: String, _ branches: CreateBranches) -> Void = { _, _, _, _ in }

  static func branchesKey(userId: String, workspaceId: String, repo: String) -> String {
    "creation-branches:v1:" + CreateJSON.encode([userId, workspaceId, repo])
  }

  static func optionsKey(userId: String, workspaceId: String, projectId: String?) -> String {
    "creation-options:v1:" + CreateJSON.encode([userId, workspaceId, projectId ?? ""])
  }

  static func rolesKey(userId: String, workspaceId: String) -> String {
    "creation-roles:v1:" + CreateJSON.encode([userId, workspaceId])
  }

  static func prefsKey(userId: String, workspaceId: String) -> String { "create:\(userId):\(workspaceId)" }

  static var live: CreateSessionService {
    var branchAttempts: [String: Int] = [:]
    let branchCacheGeneration = LocalStore.shared.generation
    return CreateSessionService(
      options: { workspaceId, projectId in
        var payload: [String: Any] = ["workspaceId": workspaceId]
        if let projectId { payload["projectId"] = projectId }
        let json = String(decoding: (try? JSONSerialization.data(withJSONObject: payload)) ?? Data(), as: UTF8.self)
        if let fixture = MentionFixture.response(json, options: true), let options = CreateJSON.decode(CreationOptions.self, fixture) {
          return options
        }
        let runtime = try DataRuntime.requireCurrent(workspace: workspaceId)
        let cacheKey = optionsKey(userId: runtime.userId, workspaceId: workspaceId, projectId: projectId)
        let generation = LocalStore.shared.generation
        let options = try await runtime.chatOptions(workspace: workspaceId, projectId: projectId)
        guard options.availability != "unknown" else { throw DataRuntime.notReady }
        LocalStore.queue.async {
          let value = CreateJSON.encode(options)
          try? LocalStore.shared.write(cacheKey, value, generation: generation)
        }
        return options
      },
      shareOptions: { workspaceId in
        let runtime = try DataRuntime.requireCurrent(workspace: workspaceId)
        let result = try await runtime.workspaceCall(RuntimeContract.Calls.CreationOptions.self) { workspace, _ in
          RuntimeContract.CreationOptionsParams(workspaceId: workspace, projectId: nil, includeOffline: true)
        }
        return CreationOptions(result)
      },
      repositories: { workspaceId in
        if workspaceId == "ui-home", LodyUIVerify.mentions { return ["LodyAI/FreshProject"] }
        if LodyUIVerify.enabled, workspaceId == "ui-project-picker" { return (1...20).map { "Owner/Repo\($0)" } }
        return try await GitHubCloud.repositories(workspace: workspaceId)
      },
      branches: { workspaceId, repo, page in
        if LodyUIVerify.enabled {
          let key = "\(repo):\(page)"
          branchAttempts[key, default: 0] += 1
          return try await LodyUIVerify.branches(repo: repo, page: page, attempt: branchAttempts[key] ?? 1)
        }
        return try await GitHubCloud.branches(workspace: workspaceId, repo: repo, page: page)
      },
      readPrefs: { key in
        let raw: String? = await withCheckedContinuation { continuation in
          LocalStore.queue.async { continuation.resume(returning: (try? LocalStore.shared.read(key)) ?? nil) }
        }
        return raw.flatMap { CreateJSON.decode(CreatePrefs.self, $0) }
      },
      writePrefs: { key, prefs in
        let value = CreateJSON.encode(prefs), generation = LocalStore.shared.generation
        LocalStore.queue.async { try? LocalStore.shared.write(key, value, generation: generation) }
      },
      put: { OutboxSession.shared.put(user: $0, workspace: $1, json: $2, submitted: $3) },
      refreshCapability: { workspaceId, config in
        guard let runtime = DataRuntime.current, runtime.workspace == workspaceId else { throw CancellationError() }
        _ = try await runtime.workspaceCall(RuntimeContract.Calls.CreationOptions.self) { workspace, _ in
          RuntimeContract.CreationOptionsParams(workspaceId: workspace, agentConfigId: config)
        }
      },
      probeProvider: { try await ProviderDetailService.cloud.probe($0) },
      cachedOptions: { userId, workspaceId, projectId in
        let key = optionsKey(userId: userId, workspaceId: workspaceId, projectId: projectId)
        let raw: String? = await withCheckedContinuation { continuation in
          LocalStore.queue.async { continuation.resume(returning: (try? LocalStore.shared.read(key)) ?? nil) }
        }
        return raw.flatMap { CreateJSON.decode(CreationOptions.self, $0) }
      },
      cachedRoles: { userId, workspaceId in
        let key = rolesKey(userId: userId, workspaceId: workspaceId)
        let raw: String? = await withCheckedContinuation { continuation in
          LocalStore.queue.async { continuation.resume(returning: (try? LocalStore.shared.read(key)) ?? nil) }
        }
        return raw.flatMap { CreateJSON.decode([RuntimeContract.AgentRoleItem].self, $0) }
      },
      roles: { workspaceId in
        guard !LodyUIVerify.enabled else { return [] }
        let runtime = try DataRuntime.requireCurrent(workspace: workspaceId)
        let cacheKey = rolesKey(userId: runtime.userId, workspaceId: workspaceId)
        let generation = LocalStore.shared.generation
        let roles = try await runtime.workspaceCall(RuntimeContract.Calls.AgentRoles.self) { workspace, userId in
          .list(.init(workspaceId: workspace, userId: userId))
        }.roles
        let value = CreateJSON.encode(roles)
        if value.utf8.count <= 1024 * 1024 {
          LocalStore.queue.async { try? LocalStore.shared.write(cacheKey, value, generation: generation) }
        }
        return roles
      },
      mcpCatalog: { workspaceId in
        guard !LodyUIVerify.enabled else { return .init(servers: [], projectDefaults: [:], synced: true) }
        let runtime = try DataRuntime.requireCurrent(workspace: workspaceId)
        return try await runtime.workspaceCall(RuntimeContract.Calls.McpCatalog.self) { workspace, _ in
          RuntimeContract.McpCatalogParams(workspaceId: workspace)
        }
      },
      projectGroups: { workspaceId in
        guard !LodyUIVerify.enabled, let runtime = DataRuntime.current, runtime.workspace == workspaceId else { return [] }
        return try await runtime.workspaceCall(RuntimeContract.Calls.ProjectGroups.self) { workspace, userId in
          RuntimeContract.ProjectGroupsParams(workspaceId: workspace, userId: userId)
        }.groups
      },
      projectVisibility: { userId, workspaceId in
        guard !LodyUIVerify.enabled, !userId.isEmpty, !workspaceId.isEmpty else { return nil }
        switch WorkspaceModePins.shared.mode(workspaceId) {
        case .e2ee:
          let policies = try await MachineSharingService.live.list(userId, workspaceId)
          return Self.projectVisibility(policies: policies)
        case .plaintext:
          let snapshot = try await ProjectVisibilityController.cloud(.list(workspaceId), userId: userId)
          return Self.projectVisibility(snapshot: snapshot, userId: userId)
        case .unknown:
          throw DataRuntime.notReady
        }
      },
      cachedBranches: { userId, workspaceId, repo in
        let key = branchesKey(userId: userId, workspaceId: workspaceId, repo: repo)
        let raw: String? = await withCheckedContinuation { continuation in
          LocalStore.queue.async { continuation.resume(returning: (try? LocalStore.shared.read(key)) ?? nil) }
        }
        return raw.flatMap { CreateJSON.decode(CreateBranches.self, $0) }
      },
      persistBranches: { userId, workspaceId, repo, branches in
        let key = branchesKey(userId: userId, workspaceId: workspaceId, repo: repo)
        let value = CreateJSON.encode(branches)
        guard value.utf8.count <= 1024 * 1024 else { return }
        LocalStore.queue.async { try? LocalStore.shared.write(key, value, generation: branchCacheGeneration) }
      }
    )
  }

  static func projectVisibility(snapshot: VisibilitySnapshot, userId: String) -> CreateProjectVisibility {
    var owned = Set(snapshot.ownedMachineIds ?? [])
    let sharedCloud = Set(snapshot.sharedCloudMachineIds ?? [])
    var sharedProjects = Set<String>()
    for row in snapshot.rows {
      if !userId.isEmpty && row.ownerUserId == userId {
        owned.insert(row.machineId)
      }
      if row.sharedWithTeam {
        sharedProjects.insert("\(row.machineId):local:\(row.localProjectId)")
      }
    }
    return CreateProjectVisibility(
      ownedMachineIds: owned,
      sharedCloudMachineIds: sharedCloud,
      sharedProjectIds: sharedProjects,
      encrypted: false
    )
  }

  static func projectVisibility(policies: [RuntimeContract.E2eeMachineSharingPolicySummary]) -> CreateProjectVisibility {
    var owned = Set<String>()
    var sharedProjects = Set<String>()
    for policy in policies {
      if policy.isOwner {
        owned.insert(policy.machineId)
      } else if policy.sharedWithTeam && !policy.removed && !policy.signerRevoked {
        for localProjectId in policy.projects where !localProjectId.isEmpty {
          sharedProjects.insert("\(policy.machineId):local:\(localProjectId)")
        }
      }
    }
    return CreateProjectVisibility(
      ownedMachineIds: owned,
      sharedCloudMachineIds: [],
      sharedProjectIds: sharedProjects,
      encrypted: true
    )
  }

  static func githubProject(_ repo: String) -> CreateProject? {
    let parts = repo.split(separator: "/", omittingEmptySubsequences: false)
    guard repo.trimmingCharacters(in: .whitespacesAndNewlines) == repo, parts.count == 2,
          repo.range(of: #"^[A-Za-z0-9][A-Za-z0-9-]{0,38}/[A-Za-z0-9_.-]{1,100}$"#, options: .regularExpression) != nil,
          ![".", ".."].contains(String(parts[1])) else { return nil }
    return CreateProject(id: "github:\(repo)", machineId: "", name: repo)
  }
}

extension SessionCatalog {
  private func createProjects(sort: InboxSort) -> [CreateProject] {
    InboxSections.sortProjects(projects, sessions: sessions, sort: sort)
      .filter { !SessionRows.isChat($0.id) }
      .map { CreateProject(id: $0.id, machineId: $0.machineId, name: $0.name, rootPath: $0.rootPath) }
  }

  /// New Session and Share pickers exclude local placeholders synthesized from session history.
  func creatableCreateProjects(sort: InboxSort = .activity) -> [CreateProject] {
    createProjects(sort: sort).filter(CreateSessionForm.isCreatableProject)
  }

  /// Keep history rows for catalogs that predate per-computer sync status.
  var createCatalogUpdate: CreateCatalogUpdate {
    CreateCatalogUpdate(
      projects: createProjects(sort: .activity), machineIds: machineIds, machineNames: machineNames,
      machineOs: machineOs, machineOwners: machineOwners, pendingMachineCatalogs: pendingMachineCatalogs,
      checkoutRepoKeys: projects.reduce(into: [:]) { $0[$1.id] = PullRequestsOverviewModel.checkoutRepoKey($1) }
    )
  }
}
