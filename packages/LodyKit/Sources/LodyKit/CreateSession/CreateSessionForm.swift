import LodyCore
import Foundation

struct CreateSessionSelection: Equatable {
  var chat: Bool { projectId.isEmpty }
  var projectId = ""
  /// A selected checkout can temporarily lack a path on initial sync or runtime restart.
  var awaitingCheckout = false
  var options: CreationOptions?
  /// PR drafts follow live membership even if an old options read finishes later.
  /// Other handoffs (including offline Share) may not have an authoritative catalog.
  struct PullRequest: Equatable {
    var machineIds: Set<String>
    /// An explicit project pick replaces the suggestion. A computer without a checkout keeps it.
    var repoKey: String?
  }
  var pullRequest: PullRequest?
  var machineId = ""
  /// Losing a chosen computer must not redirect an in-progress draft to the first agent.
  var requiresMachineChoice = false
  var agentKey = ""
  var choice = ModelChoice()
  /// The Agent Role last picked; it names the composer only while still applied (`activeRole`).
  var roleId = ""
  var branch = ""
  var branches: CreateBranches?
  var branchesStale = false
  var branchesLoading = false
  var branchesFailed = false
  /// Local projects only: start the session in a new git worktree (web's workdir mode). GitHub
  /// sessions always run in a worktree.
  var worktree = false
  var loading = true
  var failed = false

  var target: String { chat ? CreateLogic.chatTarget : projectId }
  var github: Bool { !chat && projectId.hasPrefix("github:") }
  /// A multi-repository project (web Project group): every member, worktrees on its computer.
  var group: Bool { !chat && projectId.hasPrefix(Self.groupPrefix) }
  var local: Bool { !chat && !projectId.isEmpty && !github && !group }
  static let groupPrefix = "group:"

  func includesMachine(_ id: String) -> Bool {
    pullRequest?.machineIds.contains(id) != false || options?.cloudMachineNames?[id] != nil
  }

  // The workspace snapshot covers every machine; the selected project determines the target.
  var machines: [(id: String, name: String)] {
    var seen = Set<String>()
    var result: [(id: String, name: String)] = (options?.agents ?? []).compactMap { agent in
      guard includesMachine(agent.machineId), seen.insert(agent.machineId).inserted else { return nil }
      return (agent.machineId, agent.machineName)
    }
    // Cloud inventory can arrive before this machine's agent snapshot.
    for (id, name) in (options?.cloudMachineNames ?? [:]).sorted(by: { $0.key < $1.key }) where seen.insert(id).inserted {
      result.append((id, name))
    }
    return result
  }
  var machine: (id: String, name: String)? {
    // A computer can appear after options were restored. Until a PR draft has chosen
    // its machine, the first row must still be tappable so the user can bind an agent.
    if machineId.isEmpty { return pullRequest == nil ? machines.first : nil }
    return machines.first { $0.id == machineId }
  }
  var unavailableMessage: String? {
    unavailableKey.map { String(localized: String.LocalizationValue($0), bundle: .lody) }
  }
  private var unavailableKey: String? {
    guard !loading, !failed, let options, options.availability != "unknown" else { return nil }
    if !machineId.isEmpty && machine == nil {
      return !chat && !github ? "create.devices.projectOffline" : "create.devices.selectedOffline"
    }
    if options.availability == "offline", options.cloudMachineNames?[machine?.id ?? machineId] == nil {
      return !chat && !github ? "create.devices.projectOffline" : "create.devices.offline"
    }
    if !agents.isEmpty && agent == nil { return "create.devices.chooseAgent" }
    return nil
  }
  var agents: [CreationAgent] { (options?.agents ?? []).filter { $0.machineId == machine?.id } }
  var agent: CreationAgent? { agents.first { $0.key == agentKey } }
  var capability: Capability? { CreateLogic.capabilityFor(options, agent) }
}

struct CreateSessionDraft: Codable, Equatable {
  var sessionId: String
  var userId: String
  var workspaceId: String
  var projectId: String?
  var projectName: String
  var branch: String?
  var agent: CreationAgent
  var choice: ModelChoice
  var reasoningEffortConfigId: String?
  /// The Role the first turn runs as; the runtime re-reads its row (web: provenance at its revision).
  var agentRoleId: String?
  var agentRoleRevision: Int?
  /// Local project in a new git worktree; nil keeps drafts saved before the field decodable.
  var useWorktree: Bool?
  /// Explicit per-turn MCP server selection; nil falls back to runtime default resolution.
  var mcpServerIds: [String]?
}

/// Preserves every user choice made in the Share Extension even when cached options/branches
/// were incomplete or when recovering from a permanent creation failure.
struct ShareSelectionSnapshot: Codable, Equatable {
  var machineId: String?
  var projectId: String?
  var context: String?
  var branch: String?
  var agentKey: String?
  var agentConfigId: String?
  var choice: ModelChoice?
  var agentRoleId: String?
  var agentRoleRevision: Int?
  var useWorktree: Bool?
  var mcpServerIds: [String]?

  init(
    machineId: String? = nil,
    projectId: String? = nil,
    context: String? = nil,
    branch: String? = nil,
    agentKey: String? = nil,
    agentConfigId: String? = nil,
    choice: ModelChoice? = nil,
    agentRoleId: String? = nil,
    agentRoleRevision: Int? = nil,
    useWorktree: Bool? = nil,
    mcpServerIds: [String]? = nil
  ) {
    self.machineId = machineId
    self.projectId = projectId
    self.context = context
    self.branch = branch
    self.agentKey = agentKey
    self.agentConfigId = agentConfigId
    self.choice = choice
    self.agentRoleId = agentRoleId
    self.agentRoleRevision = agentRoleRevision
    self.useWorktree = useWorktree
    self.mcpServerIds = mcpServerIds
  }

  init(draft: CreateSessionDraft) {
    self.init(
      machineId: draft.agent.machineId,
      projectId: draft.projectId,
      context: draft.projectId == nil ? "chat" : "project",
      branch: draft.branch,
      agentKey: draft.agent.key,
      agentConfigId: draft.agent.id,
      choice: draft.choice,
      agentRoleId: draft.agentRoleId,
      agentRoleRevision: draft.agentRoleRevision,
      useWorktree: draft.useWorktree,
      mcpServerIds: draft.mcpServerIds
    )
  }
}

/// Typed handoff request for presenting the in-app New Session screen from Swift callers
/// (Share Extension edit handoff, permanent-creation failure recovery, etc.), avoiding untyped
/// dictionary assembly and closure smuggling through `SessionNavigation.handle`.
struct CreateNavigationRequest {
  var workspaceId: String?
  var userId: String?
  var projectId: String?
  var context: String?
  var pullRequestRepoKey: String?
  var initialText: String?
  var initialAttachmentsJSON: String?
  var initialSelection: ShareSelectionSnapshot?
  var sheet: Bool = false
  var zoomSourceLabel: String?
  var onFormReady: (@MainActor () -> Void)?
  var onSubmitted: (@MainActor () -> Void)?
}

/// The run-config sheet's "Refresh <agent>" action under the Agent list, as on web and Android.
struct CreateAgentRefresh: Equatable {
  var title: String
  /// While running: "Reading options for <model> (n/total)", or Refreshing… before the first model.
  var detail = ""
  var running = false
  /// Another agent's refresh is still running; one refresh at a time.
  var disabled = false
}

/// The agent whose capabilities are being re-read, and its latest progress line.
struct CreateAgentRefreshing: Equatable {
  var agentKey: String
  var detail = ""
}

/// Workspace-scoped authorization for local projects on other members' personal computers.
/// Own computers and plaintext shared workspace Cloud Machines always show all valid local
/// projects; another member's personal computer shows only projects explicitly shared with the team.
struct CreateProjectVisibility: Equatable, Sendable {
  var ownedMachineIds: Set<String> = []
  var sharedCloudMachineIds: Set<String> = []
  var sharedProjectIds: Set<String> = []
  var encrypted = false
}

/// Live catalog fields streamed into an open New Session form as machine catalogs catch up.
struct CreateCatalogUpdate: Equatable {
  var projects: [CreateProject]
  var machineIds: [String]
  var machineNames: [String: String]
  var machineOs: [String: String]
  var machineOwners: [String: String]
  var pendingMachineCatalogs: Set<String>?
  var checkoutRepoKeys: [String: String] = [:]
}

struct CreateSessionForm {
  var userId = ""
  var workspaceId = ""
  var projects: [CreateProject] = []
  /// All known computer ids in the workspace (including ones without a custom name yet).
  var machineIds: [String] = []
  var machineNames: [String: String] = [:]
  /// Computer id to OS, for the computer's icon.
  var machineOs: [String: String] = [:]
  /// Computer id to owner user id (`svc_ws_<workspaceId>` for shared workspace Cloud Machines).
  var machineOwners: [String: String] = [:]
  /// Whether this workspace is end-to-end encrypted (`svc_ws_` never grants plaintext team access).
  var workspaceEncrypted = false
  /// Loaded shared-machine project visibility policy; nil while loading or in offline Share mode.
  var projectVisibility: CreateProjectVisibility?
  var projectVisibilityFailed = false
  var prefs: CreatePrefs?
  /// The workspace's Agent Roles readable by this user; nil until listed (no Role row then).
  var roles: [RuntimeContract.AgentRoleItem]?
  /// The workspace's MCP server catalog and per-project defaults; nil until loaded.
  var mcpCatalog: RuntimeContract.McpCatalogResult?
  /// User's manual MCP selection override, scoped to the current target project key.
  var mcpOverride: (projectKey: String?, ids: [String])?
  /// Members per multi-repository project, by project id (`group:<uuid>`), for the picker.
  var groupMembers: [String: Int] = [:]
  var locked = false
  // Share Extension: a selection without cached options is sent and finished in the app.
  var deferUnresolved = false
  var signedOut = false
  var current = CreateSessionSelection()
  /// Set while the host re-reads an agent's capabilities on its computer.
  var refreshingAgent: CreateAgentRefreshing?
  /// Projects added or picked outside the synced catalog (folder browser, remote GitHub repo,
  /// seeded handoff) so live catalog refreshes preserve them until the catalog catches up.
  private var manualProjects: [CreateProject] = []
  private var checkoutRepoKeys: [String: String] = [:]
  /// Preserves an explicit model choice seeded from Share Extension or failure recovery across
  /// async cached/live options loads so in-app `LocalStore` prefs never clobber it. Cleared once
  /// live options hydrate or the user explicitly changes any selection knob.
  private var pendingSeededChoice: ModelChoice?

  var prefsTarget: String { current.target }

  /// Canonical deduplicated list of known computer ids in the workspace (from both `machineIds`
  /// and `machineNames`).
  var knownMachineIds: [String] {
    var seen = Set<String>()
    var ids: [String] = []
    for id in machineIds where !id.isEmpty && seen.insert(id).inserted { ids.append(id) }
    for id in machineNames.keys.sorted() where !id.isEmpty && seen.insert(id).inserted { ids.append(id) }
    return ids
  }

  /// Excludes `:unassigned` sentinels and pathless local project placeholders synthesized from
  /// `:meta` session history before a machine's catalog syncs (or after a local folder is deleted).
  static func isCreatableProject(_ project: CreateProject) -> Bool {
    guard !project.id.isEmpty, !project.id.hasSuffix(":unassigned") else { return false }
    if project.id.hasPrefix("github:") || project.id.hasPrefix(CreateSessionSelection.groupPrefix) {
      return true
    }
    return !project.rootPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  enum ProjectAccess { case allowed, pending, denied }

  private func access(to project: CreateProject) -> ProjectAccess {
    guard Self.isCreatableProject(project) else { return .denied }
    if project.id.hasPrefix("github:") || project.id.hasPrefix(CreateSessionSelection.groupPrefix) {
      return .allowed
    }
    return localAccess(projectId: project.id, machineId: project.machineId)
  }

  private func localAccess(projectId: String, machineId: String) -> ProjectAccess {
    if deferUnresolved { return .allowed }
    if current.pullRequest?.machineIds.contains(machineId) == false { return .denied }
    let owner = machineOwners[machineId] ?? ""
    let encrypted = projectVisibility?.encrypted ?? workspaceEncrypted
    if (!userId.isEmpty && owner == userId) || projectVisibility?.ownedMachineIds.contains(machineId) == true {
      return .allowed
    }
    if !encrypted {
      let isSharedCloudOwner = !workspaceId.isEmpty && owner == "svc_ws_\(workspaceId)"
      if isSharedCloudOwner || projectVisibility?.sharedCloudMachineIds.contains(machineId) == true {
        return .allowed
      }
    }
    if let visibility = projectVisibility {
      return visibility.sharedProjectIds.contains(projectId) ? .allowed : .denied
    }
    return !owner.isEmpty && !userId.isEmpty ? .pending : .allowed
  }

  var canRetryVisibility: Bool { projectVisibilityFailed && waitingForVisibility }

  var waitingForVisibility: Bool {
    !locked && current.local && localAccess(projectId: current.projectId, machineId: current.machineId) == .pending
  }

  /// The folder and sharing policy arrive independently. Neither one alone authorizes Send.
  var selectedProjectAccess: ProjectAccess {
    guard !locked, current.local, !deferUnresolved else { return .allowed }
    if let selected = projects.first(where: { $0.id == current.projectId }) {
      if let expected = current.pullRequest?.repoKey, checkoutRepoKeys[selected.id] != expected {
        return .denied
      }
      return access(to: selected)
    }
    guard current.awaitingCheckout, machineIds.contains(current.machineId),
          localAccess(projectId: current.projectId, machineId: current.machineId) != .denied else { return .denied }
    return .pending
  }

  /// Creatable, team-visible projects across all computers in this workspace.
  var selectableProjects: [CreateProject] {
    projects.filter { access(to: $0) == .allowed }
  }

  /// Shared by recent, search and the full picker. Unbound groups and GitHub repositories
  /// can run on any computer; local projects and bound groups stay on their own computer.
  var availableProjects: [CreateProject] {
    let machine = current.machine?.id ?? current.machineId
    return selectableProjects.filter {
      $0.id.hasPrefix("github:") || machine.isEmpty || $0.machineId == machine
        || ($0.id.hasPrefix(CreateSessionSelection.groupPrefix) && $0.machineId.isEmpty)
    }
  }

  mutating func open(
    projectId: String?, context: String?, seeded: ShareSelectionSnapshot? = nil,
    pullRequestRepoKey: String? = nil, liveCatalog: CreateCatalogUpdate? = nil
  ) {
    if let liveCatalog { syncCatalog(liveCatalog) }
    if let pullRequestRepoKey {
      // No matching repository means a project-free chat, never the last or first project.
      locked = false
      current = CreateSessionSelection(pullRequest: .init(machineIds: Set(machineIds), repoKey: pullRequestRepoKey))
      if let seeded { applySeededSelection(seeded) }
      // Reading preferences can span a catalog revision, including removal of the PR checkout.
      revalidateSelectedLocalProject(in: liveCatalog)
      clearUnpairedMachine()
      return
    }
    let selectable = selectableProjects
    let selected = context == "chat" ? nil : (projectId
      ?? CreateLogic.rememberedProject(prefs, selectable)
      ?? selectable.first?.id)
    locked = projectId != nil && context != "chat"
    current = CreateSessionSelection(projectId: selected ?? "")
    if let seeded {
      applySeededSelection(seeded)
      return
    }
    if current.local {
      current.machineId = projects.first { $0.id == selected }?.machineId ?? ""
    } else if deferUnresolved {
      let targetMachine = prefs?.projects?[current.target]?.machineId
      let recentMachine = prefs?.recents?.first?.machineId
      if let targetMachine, !targetMachine.isEmpty {
        current.machineId = targetMachine
      } else if let recentMachine, !recentMachine.isEmpty {
        current.machineId = recentMachine
      } else if knownMachineIds.count == 1 {
        current.machineId = knownMachineIds[0]
      }
    }
  }

  /// Applies an explicit handoff/recovery selection (from Share Extension or a failed creation)
  /// so the form restores the user's exact machine, project, branch, agent, model, role, worktree,
  /// and MCP choices instead of reverting to unrelated in-app `LocalStore` preferences.
  mutating func applySeededSelection(_ selection: ShareSelectionSnapshot) {
    locked = false
    if let projectId = selection.projectId, !projectId.isEmpty {
      if projectId.hasPrefix("github:"), !projects.contains(where: { $0.id == projectId }) {
        let repo = String(projectId.dropFirst(7))
        let added = CreateProject(id: projectId, machineId: "", name: repo)
        projects.append(added)
        manualProjects.append(added)
      }
      current.projectId = projectId
    } else if selection.context == "chat" {
      current.projectId = ""
    }
    if let machineId = selection.machineId, !machineId.isEmpty {
      current.machineId = machineId
      current.awaitingCheckout = selection.context == "local" && current.local
        && !projects.contains { $0.id == current.projectId }
    } else if current.local, let localMachine = projects.first(where: { $0.id == current.projectId })?.machineId, !localMachine.isEmpty {
      current.machineId = localMachine
    }
    if let agentKey = selection.agentKey, !agentKey.isEmpty {
      current.agentKey = agentKey
    } else if let machineId = selection.machineId, !machineId.isEmpty,
              let configId = selection.agentConfigId, !configId.isEmpty {
      current.agentKey = "\(machineId):\(configId)"
    }
    if let choice = selection.choice {
      current.choice = choice
      pendingSeededChoice = choice
    }
    if let roleId = selection.agentRoleId, !roleId.isEmpty {
      current.roleId = roleId
    }
    if let branch = selection.branch, !branch.isEmpty {
      current.branch = branch
    }
    if let worktree = selection.useWorktree {
      current.worktree = worktree
    }
    if let mcpServerIds = selection.mcpServerIds {
      mcpOverride = (mcpProjectKey, mcpServerIds)
    }
  }

  var selectionSnapshot: ShareSelectionSnapshot {
    let page = current
    let resolvedMachineId: String?
    if let id = page.machine?.id, !id.isEmpty {
      resolvedMachineId = id
    } else if !page.machineId.isEmpty {
      resolvedMachineId = page.machineId
    } else {
      resolvedMachineId = nil
    }
    let resolvedAgentKey: String?
    if let key = page.agent?.key, !key.isEmpty {
      resolvedAgentKey = key
    } else if !page.agentKey.isEmpty {
      resolvedAgentKey = page.agentKey
    } else {
      resolvedAgentKey = nil
    }
    let resolvedAgentConfigId: String?
    if let id = page.agent?.id {
      resolvedAgentConfigId = id
    } else if let key = resolvedAgentKey {
      let parts = key.split(separator: ":", maxSplits: 1)
      resolvedAgentConfigId = parts.count == 2 ? String(parts[1]) : nil
    } else {
      resolvedAgentConfigId = nil
    }
    let trimmedBranch = page.branch.trimmingCharacters(in: .whitespaces)
    let resolvedBranch: String? = page.github && !trimmedBranch.isEmpty ? trimmedBranch : nil
    let role = activeRole?.role
    let resolvedRoleId: String?
    if let id = role?.id {
      resolvedRoleId = id
    } else if !page.roleId.isEmpty {
      resolvedRoleId = page.roleId
    } else {
      resolvedRoleId = nil
    }
    let resolvedProjectId: String? = (page.chat || page.projectId.isEmpty) ? nil : page.projectId
    return ShareSelectionSnapshot(
      machineId: resolvedMachineId,
      projectId: resolvedProjectId,
      context: page.chat ? "chat" : "project",
      branch: resolvedBranch,
      agentKey: resolvedAgentKey,
      agentConfigId: resolvedAgentConfigId,
      choice: page.choice,
      agentRoleId: resolvedRoleId,
      agentRoleRevision: role?.revision,
      useWorktree: page.local && page.worktree ? true : nil,
      mcpServerIds: mcpCatalog != nil ? selectedMcpIds : nil
    )
  }

  mutating func applyCachedOptions(_ options: CreationOptions) {
    applyOptions(options, live: false)
    // Cache is for display only; live validation still controls Send.
    current.loading = true
  }

  mutating func applyOptions(_ options: CreationOptions, live: Bool = true) {
    let previous = current
    current.options = options
    current.loading = false
    current.failed = false
    guard !current.requiresMachineChoice else { return }
    var available = options
    if previous.machineId.isEmpty, current.pullRequest != nil {
      available.agents.removeAll { !current.includesMachine($0.machineId) }
    }
    let restored = CreateLogic.restoreSelection(prefs, target: current.target, options: available)
    current.machineId = restored.machineId
    current.agentKey = restored.agentKey
    current.choice = restored.choice
    // Preserve a computer picked while loading, including before the cache arrives.
    if !previous.machineId.isEmpty {
      current.machineId = previous.machineId
      current.agentKey = previous.agentKey
      if previous.agentKey.isEmpty {
        if current.agents.contains(where: { $0.key == restored.agentKey }) {
          current.agentKey = restored.agentKey
          current.choice = restored.choice
          return
        }
        // The computer's own last agent and choice, as when it is picked.
        let machine = CreateLogic.restoreMachine(prefs, machineId: current.machine?.id ?? previous.machineId, options: options)
        current.agentKey = machine.agentKey
        current.choice = machine.choice
        return
      }
      current.choice = previous.choice
      if let agent = current.agent {
        if let seeded = pendingSeededChoice {
          current.choice = CreateLogic.applicableChoice(seeded, capability: current.capability)
          if live { pendingSeededChoice = nil }
        } else {
          current.choice = CreateLogic.rememberedModelChoice(
            prefs, agentKey: agent.key, capability: current.capability, modelId: previous.choice.modelId)
        }
      }
    }
  }

  mutating func failOptions() {
    current.loading = false
    current.failed = true
  }

  /// One form and one workspace-wide options snapshot; changing project only changes selection.
  /// Lists the workspace's multi-repository projects (one that cannot run — local members on
  /// two computers — is left out), as projects pinned to their computer or to none.
  mutating func applyGroups(_ groups: [RuntimeContract.ProjectGroupItem]) {
    let runnable = groups.filter { !$0.conflict && $0.members.count > 1 }
    projects.removeAll { $0.id.hasPrefix(CreateSessionSelection.groupPrefix) }
    projects += runnable.map { CreateProject(id: CreateSessionSelection.groupPrefix + $0.id, machineId: $0.machineId ?? "", name: $0.name) }
    groupMembers = Dictionary(runnable.map { (CreateSessionSelection.groupPrefix + $0.id, $0.members.count) }, uniquingKeysWith: { first, _ in first })
  }

  /// Applies live catalog updates (e.g. a shared machine's `:mf:` stream completing after New
  /// Session opened) while preserving loaded project groups and manually picked/browsed projects.
  @discardableResult
  mutating func syncCatalog(_ update: CreateCatalogUpdate) -> Bool {
    let existingGroups = projects.filter { $0.id.hasPrefix(CreateSessionSelection.groupPrefix) }
    var merged: [CreateProject] = []
    var seen = Set<String>()
    for project in update.projects where Self.isCreatableProject(project) {
      if seen.insert(project.id).inserted { merged.append(project) }
    }
    for group in existingGroups {
      if seen.insert(group.id).inserted { merged.append(group) }
    }
    for manual in manualProjects where Self.isCreatableProject(manual) {
      if seen.insert(manual.id).inserted { merged.append(manual) }
    }
    let previousProjects = projects
    let previousMachineIds = machineIds
    let previousMachineNames = machineNames
    let previousMachineOs = machineOs
    let previousMachineOwners = machineOwners
    let previousSelection = current
    projects = merged
    checkoutRepoKeys = update.checkoutRepoKeys
    machineIds = update.machineIds
    machineNames = update.machineNames
    machineOs = update.machineOs
    machineOwners = update.machineOwners
    current.pullRequest?.machineIds = Set(update.machineIds)
    revalidateSelectedLocalProject(in: update)
    clearUnpairedMachine()
    return projects != previousProjects
      || machineIds != previousMachineIds
      || machineNames != previousMachineNames
      || machineOs != previousMachineOs
      || machineOwners != previousMachineOwners
      || current != previousSelection
  }

  /// Applies loaded team-sharing visibility for local projects on other members' machines.
  @discardableResult
  mutating func applyProjectVisibility(_ visibility: CreateProjectVisibility) -> Bool {
    let previousVisibility = projectVisibility
    let previousSelection = current
    projectVisibility = visibility
    projectVisibilityFailed = false
    revalidateSelectedLocalProject()
    return projectVisibility != previousVisibility || current != previousSelection
  }

  private mutating func clearUnpairedMachine() {
    guard !current.machineId.isEmpty, !current.includesMachine(current.machineId) else { return }
    current.machineId = ""
    current.requiresMachineChoice = true
    current.roleId = ""
    current.agentKey = ""
    current.choice = ModelChoice()
    pendingSeededChoice = nil
  }

  private mutating func revalidateSelectedLocalProject(in catalog: CreateCatalogUpdate? = nil) {
    guard !locked, current.local, !deferUnresolved else { return }
    if let pending = catalog?.pendingMachineCatalogs {
      // After a restart :meta can omit the checkout entirely until its computer catches up.
      current.awaitingCheckout = pending.contains(current.machineId)
        && !projects.contains { $0.id == current.projectId }
    } else if current.awaitingCheckout, let catalog {
      // Older snapshots only identify an initially pending checkout via session history.
      current.awaitingCheckout = catalog.projects.contains {
        $0.id == current.projectId && $0.machineId == current.machineId && !Self.isCreatableProject($0)
      }
    }
    guard selectedProjectAccess == .denied else { return }
    current.awaitingCheckout = false
    current.projectId = ""
    current.worktree = false
  }

  mutating func selectProject(_ picked: CreateProject?) {
    current.pullRequest?.repoKey = picked.flatMap { checkoutRepoKeys[$0.id] }
    setProject(picked)
  }

  private mutating func setProject(_ picked: CreateProject?) {
    if let picked, !projects.contains(where: { $0.id == picked.id }) {
      projects.append(picked)
      if !picked.id.hasPrefix(CreateSessionSelection.groupPrefix),
         !manualProjects.contains(where: { $0.id == picked.id }) {
        manualProjects.append(picked)
      }
    }
    current.awaitingCheckout = false
    let id = picked?.id ?? ""
    guard id != current.projectId else { return }
    let previousMcpKey = mcpProjectKey
    current.projectId = id
    if mcpProjectKey != previousMcpKey { mcpOverride = nil }
    current.branch = ""
    current.branches = nil
    current.branchesStale = false
    current.branchesLoading = false
    current.branchesFailed = false
    current.worktree = false
    if current.local, let picked, picked.machineId != current.machineId { bindMachine(picked.machineId) }
    // A group with local members runs on their computer.
    if current.group, let picked, !picked.machineId.isEmpty, picked.machineId != current.machine?.id { bindMachine(picked.machineId) }
    var value = prefs ?? CreatePrefs()
    value.context = current.chat ? "chat" : "project"
    if let picked { value.projectId = picked.id }
    prefs = value
    updateChoice(current.choice)
  }

  mutating func applyCachedBranches(_ value: CreateBranches) {
    applyBranches(value)
    current.branchesStale = true
  }

  mutating func selectBranch(_ name: String) {
    guard current.branches?.names.contains(name) == true else { return }
    current.branch = name
    if prefs == nil { prefs = CreatePrefs() }
    if prefs?.branches == nil { prefs?.branches = [:] }
    prefs?.branches?[current.projectId] = name
  }

  mutating func applyBranches(_ value: CreateBranches, replacing: Bool = false) {
    if current.branches == nil || replacing { current.branches = value }
    else { current.branches?.append(value) }
    current.branchesStale = false
    current.branchesLoading = false
    current.branchesFailed = false
    if current.branch.isEmpty, let remembered = prefs?.branches?[current.projectId],
      current.branches?.names.contains(remembered) == true { current.branch = remembered }
    if current.branch.isEmpty, let name = current.branches?.defaultBranch,
      current.branches?.names.contains(name) == true { current.branch = name }
  }

  mutating func selectMachine(_ id: String) {
    guard current.includesMachine(id) else { return }
    if id != current.machineId, current.local || (current.chat && current.pullRequest?.repoKey != nil) {
      // Ordinary drafts follow recency. A computer choice alone must never attach a different repo to a PR.
      let next = selectableProjects.first { project in
        guard project.machineId == id, !CreateProjectPicker.isGithub(project.id) else { return false }
        guard let request = current.pullRequest else { return true }
        return request.repoKey != nil && checkoutRepoKeys[project.id] == request.repoKey
      }
      setProject(next)
      if next != nil { return }
    }
    bindMachine(id)
  }

  private mutating func bindMachine(_ id: String) {
    guard current.includesMachine(id) else { return }
    current.requiresMachineChoice = false
    pendingSeededChoice = nil
    // A Role binds one machine's agent exactly, so another computer clears it (web).
    current.roleId = ""
    // A group pinned to another computer cannot run here.
    if current.group, let pinned = projects.first(where: { $0.id == current.projectId })?.machineId, !pinned.isEmpty, pinned != id {
      current.projectId = ""
    }
    current.machineId = id
    // The last agent and choice used on this computer, else its first agent.
    let restored = CreateLogic.restoreMachine(prefs, machineId: id, options: current.options)
    current.agentKey = restored.agentKey
    updateChoice(restored.choice)
  }

  mutating func selectAgent(_ key: String) {
    pendingSeededChoice = nil
    current.agentKey = key
    let selected = current.options?.agents.first { $0.key == key }
    updateChoice(CreateLogic.rememberedModelChoice(
      prefs, agentKey: key, capability: CreateLogic.capabilityFor(current.options, selected)))
  }

  mutating func selectModel(_ modelId: String?) {
    updateChoice(CreateLogic.rememberedModelChoice(
      prefs, agentKey: current.agentKey, capability: current.capability, modelId: modelId))
  }

  mutating func updateChoice(_ next: ModelChoice) {
    pendingSeededChoice = nil
    current.choice = next
    guard let agent = current.agent else { return }
    prefs = CreateLogic.withSelection(prefs, target: prefsTarget, selection: ProjectPrefs(
      modelId: next.modelId, effort: next.effort, modeId: next.modeId, configOptionValues: next.configOptionValues,
      machineId: agent.machineId, agentKey: agent.key), chat: current.chat)
  }

  /// Records the configuration a chat is started with (web: on start, never on a knob change).
  mutating func recordRecent(at usedAt: Date = Date()) {
    guard let agent = current.agent else { return }
    prefs = CreateLogic.withRecent(prefs, RecentRunConfig(
      machineId: agent.machineId, agentKey: agent.key, choice: current.choice,
      agentRoleId: activeRole?.role.id, usedAt: usedAt.timeIntervalSince1970 * 1000))
  }

  /// Recent configurations offered now (web `buildRecentRunConfigItems`): on the selected
  /// computer, with the agent still offered and a recorded Role still runnable, excluding
  /// the current one.
  var recentRunConfigs: [(key: String, record: RecentRunConfig)] {
    guard let machine = current.machine else { return [] }
    let currentKey = current.agent.map {
      CreateLogic.recentKey(agentKey: $0.key, choice: current.choice, agentRoleId: activeRole?.role.id)
    }
    let runnableRoles = Set(roleItems.filter { $0.unavailable == nil }.map(\.role.id))
    var seen = Set<String>()
    var items: [(key: String, record: RecentRunConfig)] = []
    for record in prefs?.recents ?? [] where items.count < CreateLogic.maxVisibleRecents {
      let key = CreateLogic.recentKey(record)
      guard record.machineId == machine.id, key != currentKey, !seen.contains(key),
            current.agents.contains(where: { $0.key == record.agentKey }) else { continue }
      if let role = record.agentRoleId, !runnableRoles.contains(role) { continue }
      seen.insert(key)
      items.append((key, record))
    }
    return items
  }

  /// Applies one recent configuration whole. One recorded as a Role re-applies the Role,
  /// whose instruction and provenance ride with it, not just the values it set.
  mutating func selectRecent(_ key: String) {
    pendingSeededChoice = nil
    guard let record = recentRunConfigs.first(where: { $0.key == key })?.record else { return }
    if let role = record.agentRoleId { return selectRole(role) }
    guard let agent = current.agents.first(where: { $0.key == record.agentKey }) else { return }
    current.roleId = ""
    current.agentKey = agent.key
    updateChoice(CreateLogic.applicableChoice(record.choice, capability: CreateLogic.capabilityFor(current.options, agent)))
  }

  /// "Refresh <agent>" for the selected agent: only from a live online read, on a computer this
  /// account may manage (`CreateLogic.canRefreshCapabilities`), and never in deferred Share mode.
  /// A refresh still running keeps its own line (spinner and progress) and blocks starting another.
  var agentRefresh: CreateAgentRefresh? {
    guard !deferUnresolved, !current.loading, !current.failed, let agent = current.agent,
          CreateLogic.canRefreshCapabilities(current.options, agent: agent) else { return nil }
    let title = String.localizedStringWithFormat(
      String(localized: "create.runConfig.refreshAgent", bundle: .lody), agent.name)
    guard let refreshing = refreshingAgent else { return CreateAgentRefresh(title: title) }
    guard refreshing.agentKey == agent.key else { return CreateAgentRefresh(title: title, disabled: true) }
    let detail = refreshing.detail.isEmpty
      ? String(localized: "settings.providers.refreshing", bundle: .lody) : refreshing.detail
    return CreateAgentRefresh(title: title, detail: detail, running: true)
  }

  var canSend: Bool {
    !userId.isEmpty && !current.loading && selectedProjectAccess == .allowed &&
      (deferUnresolved || (!current.failed && current.options?.availability != "unknown" && current.agent != nil && (!current.github || !current.branch.isEmpty)))
  }

  var notice: String {
    if signedOut { return "" }
    if !deferUnresolved, current.unavailableMessage != nil { return "" }
    if current.loading || current.failed || current.options?.availability == "unknown" {
      if deferUnresolved {
        return current.agent == nil ? String(localized: "native.share.deferred", bundle: .lody) : ""
      }
      return String(localized: "create.composer.loading", bundle: .lody)
    }
    if current.agent == nil {
      return String(localized: String.LocalizationValue(deferUnresolved ? "native.share.deferred" : "create.composer.needAgent"), bundle: .lody)
    }
    return ""
  }

  var mcpProjectKey: String? {
    SessionMcpLogic.projectKey(projectId: current.chat ? nil : current.projectId)
  }

  var selectedMcpIds: [String] {
    let scopedOverride = mcpOverride?.projectKey == mcpProjectKey ? mcpOverride?.ids : nil
    return SessionMcpLogic.resolveSelected(
      catalog: mcpCatalog,
      override: scopedOverride,
      persisted: nil,
      existingSession: false,
      projectId: current.chat ? nil : current.projectId
    )
  }

  mutating func setSelectedMcpIds(_ ids: [String]) {
    mcpOverride = (mcpProjectKey, ids)
  }

  func draft(sessionId: String) -> CreateSessionDraft? {
    let page = current
    guard let agent = page.agent, !userId.isEmpty, selectedProjectAccess == .allowed,
          !page.github || !page.branch.isEmpty else { return nil }
    let project = projects.first { $0.id == page.projectId }
    return CreateSessionDraft(
      sessionId: sessionId,
      userId: userId,
      workspaceId: workspaceId,
      projectId: page.chat ? nil : page.projectId,
      projectName: page.chat ? "" : (project?.name ?? page.options?.project?.name ?? ""),
      branch: page.github ? page.branch.trimmingCharacters(in: .whitespaces) : nil,
      agent: agent,
      choice: page.choice,
      reasoningEffortConfigId: page.capability?.reasoningEffortConfigId,
      agentRoleId: activeRole?.role.id,
      agentRoleRevision: activeRole?.role.revision,
      useWorktree: page.local && page.worktree ? true : nil,
      mcpServerIds: mcpCatalog != nil ? selectedMcpIds : nil
    )
  }
}

/// A Role offered on the selected computer (web `buildComposerAgentRoleItems`): bound to that
/// machine's target, listed even when it cannot run, with the reason.
struct CreateRoleItem: Equatable {
  let role: RuntimeContract.AgentRoleItem
  let target: RuntimeContract.AgentRoleItemTargetsItem
  /// Localization key of why it cannot run here; nil when it can.
  let unavailable: String?
  var glyph: String { role.emoji.flatMap { $0.isEmpty ? nil : $0 } ?? "🪼" }
}

extension CreateSessionForm {
  var roleItems: [CreateRoleItem] {
    guard let roles, let machine = current.machine else { return [] }
    return roles.compactMap { role -> CreateRoleItem? in
      guard let target = role.targets.first(where: { $0.machineId == machine.id }) else { return nil }
      var reason: String?
      switch target.state {
      case .machineUnavailable: reason = "create.role.unavailable.machine"
      case .agentUnavailable: reason = "create.role.unavailable.agent"
      default:
        let online = current.agents.contains { $0.id == target.agentConfigId }
        if !online { reason = "create.role.unavailable.offline" }
      }
      return CreateRoleItem(role: role, target: target, unavailable: reason)
    }
    .sorted { lhs, rhs in
      let order = lhs.role.name.localizedCompare(rhs.role.name)
      return order == .orderedSame ? lhs.role.id < rhs.role.id : order == .orderedAscending
    }
  }

  /// The Role the composer IS, not merely the last picked (web `isComposerAgentRoleApplied`):
  /// its agent and every value it pins are still what will run.
  var activeRole: CreateRoleItem? {
    guard !current.roleId.isEmpty, let item = roleItems.first(where: { $0.role.id == current.roleId }),
          item.unavailable == nil, let agent = current.agent,
          agent.id == item.target.agentConfigId, agent.machineId == item.target.machineId else { return nil }
    return Self.applied(item.target.runConfig, to: current.choice, effortId: current.capability?.reasoningEffortConfigId) ? item : nil
  }

  /// Picking a Role sets exactly what it says: its agent, then the values it pins. None clears
  /// only the name; the values it seeded stay the user's own (web).
  mutating func selectRole(_ id: String?) {
    pendingSeededChoice = nil
    guard let id else { current.roleId = ""; return }
    guard let item = roleItems.first(where: { $0.role.id == id }), item.unavailable == nil,
          let agent = current.agents.first(where: { $0.id == item.target.agentConfigId }) else { return }
    current.agentKey = agent.key
    let capability = CreateLogic.capabilityFor(current.options, agent)
    updateChoice(Self.choice(item.target.runConfig, effortId: capability?.reasoningEffortConfigId))
    current.roleId = id
  }

  /// A target's pins as the composer's choice; the reasoning option becomes `effort`.
  static func choice(_ pinned: RuntimeContract.AgentRoleRunConfig?, effortId: String?) -> ModelChoice {
    let effortKey = effortId ?? "reasoning_effort"
    var effort: String?
    var options: [String: ConfigValue] = [:]
    for (key, value) in pinned?.configOptionValues ?? [:] {
      switch value {
      case .string(let text) where key == effortKey: effort = text
      case .string(let text): options[key] = .string(text)
      case .bool(let flag): options[key] = .bool(flag)
      default: continue
      }
    }
    return ModelChoice(modelId: pinned?.modelId, effort: effort, modeId: pinned?.modeId, configOptionValues: options.isEmpty ? nil : options)
  }

  /// Runtime `roleRunConfigApplied` on the composer's choice: unpinned values are the agent's
  /// own, and independent Plan toggles keep the Role.
  static func applied(_ pinned: RuntimeContract.AgentRoleRunConfig?, to choice: ModelChoice, effortId: String?) -> Bool {
    guard let pinned else { return true }
    if let mode = pinned.modeId, choice.modeId != mode { return false }
    if let model = pinned.modelId, choice.modelId != model { return false }
    let effortKey = effortId ?? "reasoning_effort"
    for (key, value) in pinned.configOptionValues ?? [:] {
      let selected: RuntimeContract.JSONValue?
      if key == effortKey, let effort = choice.effort, !effort.isEmpty {
        selected = .string(effort)
      } else {
        switch choice.configOptionValues?[key] {
        case .string(let text): selected = .string(text)
        case .bool(let flag): selected = .bool(flag)
        case nil: selected = nil
        }
      }
      if key == "plan_mode", case .bool(_) = value, case .bool(_)? = selected { continue }
      let plan: (RuntimeContract.JSONValue?) -> Bool = { $0 == .string("plan") || $0 == .string("default") }
      if key == "collaboration_mode", plan(value), plan(selected) { continue }
      if selected != value { return false }
    }
    return true
  }
}
