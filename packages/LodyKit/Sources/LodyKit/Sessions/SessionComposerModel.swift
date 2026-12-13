import Foundation
import LodyCore

@MainActor
struct SessionComposerService {
  /// A nil project reads the workspace-wide options (plain chats have no catalog project).
  var options: @MainActor (_ workspaceId: String, _ projectId: String?) async throws -> CreationOptions
  var tier: @MainActor (_ workspaceId: String, _ userId: String) async -> String?
  var cachedRoles: @MainActor (_ workspaceId: String) async -> [RuntimeContract.AgentRoleItem]? = { _ in nil }
  /// Agent Roles readable by this user (runtime `agentRoles` list).
  var roles: @MainActor (_ workspaceId: String) async throws -> [RuntimeContract.AgentRoleItem] = { _ in [] }
  /// Workspace MCP server catalog and project defaults (runtime `mcpCatalog`).
  var mcpCatalog: @MainActor (_ workspaceId: String) async throws -> RuntimeContract.McpCatalogResult = { _ in
    .init(servers: [], projectDefaults: [:], synced: false)
  }
  /// Asks the computer to probe an agent config the options list without a capability (the
  /// new-chat page's `creationOptions` with `agentConfigId`); the result arrives as changed options.
  var probe: @MainActor (_ workspaceId: String, _ projectId: String?, _ agentConfigId: String) async -> Void = { _, _, _ in }
  /// The agent config's configured name from the computer's synced configs, whether or not it is
  /// online (creation options list only online agents).
  var configName: @MainActor (_ machineId: String, _ agentConfigId: String) -> String? = { _, _ in nil }
  var isMachineSleeping: @MainActor (_ workspaceId: String, _ machineId: String) -> Bool = { _, _ in false }

  static let live = SessionComposerService(
    options: { workspaceId, projectId in
      guard let runtime = DataRuntime.current else { throw OutboxError.scopeExpired }
      var body: [String: Any] = ["workspaceId": workspaceId]
      if let projectId { body["projectId"] = projectId }
      let payload = SessionController.json(body)
      let json: String = try await withCheckedThrowingContinuation { runtime.creationOptions(payload, sink: .continuation($0)) }
      guard let baseOptions = CreateJSON.decode(CreationOptions.self, json) else { throw OutboxError.invalidRecord }
      let readyIds = CloudMachinesStore.shared.readyCloudMachineIds(for: workspaceId)
      guard !readyIds.isEmpty else { return baseOptions }
      var offlineBody: [String: Any] = ["workspaceId": workspaceId, "includeOffline": true]
      if let projectId { offlineBody["projectId"] = projectId }
      let offlinePayload = SessionController.json(offlineBody)
      if let offlineJson: String = try? await withCheckedThrowingContinuation({ runtime.creationOptions(offlinePayload, sink: .continuation($0)) }),
         let offlineOptions = CreateJSON.decode(CreationOptions.self, offlineJson) {
        return mergeReadyCloudCreationOptions(
          base: baseOptions,
          offline: offlineOptions,
          readyCloudMachineIds: readyIds,
          realOnlineMachineIds: CloudMachinesStore.shared.realOnlineMachineIds(for: workspaceId)
        )
      }
      return baseOptions
    },
    tier: { workspaceId, userId in
      guard let runtime = DataRuntime.current, runtime.workspace == workspaceId, runtime.userId == userId else { return nil }
      return await runtime.billing.entitlement(workspace: workspaceId, user: userId)?["effectivePlanTier"] as? String
    },
    cachedRoles: { workspaceId in
      guard !LodyUIVerify.enabled, let runtime = DataRuntime.current,
            runtime.workspace == workspaceId, !runtime.userId.isEmpty else { return nil }
      return await CreateSessionService.live.cachedRoles(runtime.userId, workspaceId)
    },
    roles: { workspaceId in
      try await CreateSessionService.live.roles(workspaceId)
    },
    mcpCatalog: { workspaceId in
      try await CreateSessionService.live.mcpCatalog(workspaceId)
    },
    probe: { workspaceId, projectId, agentConfigId in
      guard let runtime = DataRuntime.current else { return }
      var body: [String: Any] = ["workspaceId": workspaceId, "agentConfigId": agentConfigId]
      if let projectId { body["projectId"] = projectId }
      let payload = SessionController.json(body)
      _ = try? await withCheckedThrowingContinuation { (done: CheckedContinuation<String, Error>) in
        runtime.creationOptions(payload, sink: .continuation(done))
      }
    },
    configName: { machineId, agentConfigId in
      RemoteSettingsContext.current().agentUsage[machineId]?.configs.first { $0.id == agentConfigId }?.name
    },
    isMachineSleeping: { workspaceId, machineId in
      CloudMachinesStore.shared.isSleepingOrStopping(workspaceId: workspaceId, machineId: machineId)
    }
  )
}

@MainActor
final class SessionComposerModel {
  private struct OptionsRead {
    var workspaceId: String
    var projectId: String?
    var session: SessionItem
  }

  var changed: (() -> Void)?
  /// Called when an unsent draft Tab switches to another Agent Config on the same computer.
  var draftAgentChanged: ((CreationAgent) -> Void)?
  private(set) var capability: Capability?
  private(set) var tier: String?
  /// The session's provider mark; the composer's model chip leads with it (web's run-config chip).
  private(set) var agentAsset: String?
  private enum SyncProjection: Equatable {
    case unresolved
    case resolved(choice: ModelChoice?, turnKey: String?)

    var isResolved: Bool {
      if case .resolved = self { return true }
      return false
    }

    var choice: ModelChoice? {
      if case .resolved(let choice, _) = self { return choice }
      return nil
    }

    var turnKey: String? {
      if case .resolved(_, let turnKey) = self { return turnKey }
      return nil
    }
  }

  private struct EditedFields: Equatable {
    enum EffortEdit: Equatable { case untouched, set, cleared }
    var model = false
    var effort: EffortEdit = .untouched
    var mode = false
    var configOptionIds: Set<String> = []
  }

  private enum LocalChoiceState: Equatable {
    case inherited
    case initial(ModelChoice)
    case pendingOutbox(choice: ModelChoice)
    case edited(choice: ModelChoice, fields: EditedFields, awaitingInitialSync: Bool)

    var isUserEdited: Bool {
      if case .edited = self { return true }
      return false
    }

    var effortCleared: Bool {
      if case .edited(_, let fields, _) = self { return fields.effort == .cleared }
      return false
    }
  }

  private struct QueueEditScope {
    let savedLocal: LocalChoiceState
    let savedPickedRole: String??
    var originalChoice: ModelChoice
    var originalRole: String??
  }

  private let service: SessionComposerService
  private var syncProjection: SyncProjection = .unresolved
  private var localState: LocalChoiceState
  private var lastOutboxSendId = ""
  private var capabilityKey: String?
  private(set) var capabilityTask: Task<Void, Never>?
  /// The active provider's request, shared by option refreshes and capability probes.
  private var lastRead: OptionsRead?
  private var latestOptions: CreationOptions?
  /// The conversation's agent config was probed once for a missing capability (per load key).
  private var probed = false
  private(set) var probeTask: Task<Void, Never>?
  /// The agent config's synced name, for when the options do not list its agent.
  private var configuredName: String?
  private var tierKey = ""
  private var tierTimer: Timer?
  private var switchSupported = false
  private var baseAgentId: String?
  private(set) var stagedAgent: CreationAgent?
  // A handover can arrive before the agent catalog. Never fall back to the old provider.
  private var pendingAgentId: String?
  private var targetId: String? { stagedAgent?.id ?? pendingAgentId }
  var turnAgent: CreationAgent? {
    guard switchSupported, let targetId else { return nil }
    return machineAgents.first { $0.id == targetId && $0.machineId == machineId }
  }
  var awaitingAgent: Bool { targetId != nil && turnAgent == nil }
  private var canSelectAgent: Bool {
    !isQueueEditing && (isDraftTab || (switchSupported && machineAgents.contains { $0.id != baseAgentId }))
  }

  func configureSwitch(session: SessionItem, pendingId: String? = nil, supported: Bool) {
    switchSupported = supported
    pendingAgentId = pendingId != session.agentConfigId ? pendingId : nil
    baseAgentId = pendingAgentId ?? session.agentConfigId ?? machineAgents.first {
      $0.cliType == session.cliType && $0.agentType == session.agentType
    }?.id
    if let stagedAgent, !supported || stagedAgent.id == baseAgentId || stagedAgent.machineId != session.machineId {
      self.stagedAgent = nil
      localState = .inherited
      pickedRole = nil
    }
  }

  func revertSwitch() {
    stagedAgent = nil
    if let base = machineAgents.first(where: { $0.id == baseAgentId }) {
      applyAgent(base, resetChoice: false)
    }
    localState = .inherited
    pickedRole = nil
    changed?()
  }

  private(set) var agentName: String?
  private var agentKind: (cliType: String, agentType: String) = ("", "")
  private var machineId = ""
  private var agentConfigId: String?
  /// Resolved agent config id (from session metadata, or matched from options for legacy sessions).
  private(set) var matchedAgentConfigId: String?
  /// Agent configs online on the conversation's computer, from the creation options.
  private var machineAgents: [CreationAgent] = []
  private var online: Set<String> = []
  /// Readable Roles; nil until listed, and then no Role is claimed either way.
  private var roles: [RuntimeContract.AgentRoleItem]?
  private var rolesKey = ""
  private var rolesLoaded = false
  private(set) var rolesTask: Task<Void, Never>?
  /// The Role picked in this composer; `.some(nil)` is an explicit None. Dropped once a newer
  /// turn lands (web fences its selection override by turn keys).
  private var pickedRole: String??
  /// The Role the latest turn ran as (runtime composer projection); `.some(nil)` after a None.
  private var durableRole: String??
  /// Workspace MCP server catalog and project defaults; nil until loaded.
  private(set) var mcpCatalog: RuntimeContract.McpCatalogResult?
  private var mcpKey = ""
  private var mcpLoaded = false
  private(set) var mcpTask: Task<Void, Never>?
  /// Persisted MCP server selection from the session composer projection; nil before any turn.
  private var durableMcpIds: [String]?
  /// User's explicit MCP selection edit in this composer; cleared when a newer turn lands.
  private var pickedMcpIds: [String]?
  private var isDraftTab = false
  private var sessionProjectId: String?

  private var queueEditScope: QueueEditScope?
  var isQueueEditing: Bool { queueEditScope != nil }

  init(choice: ModelChoice?, service: SessionComposerService = .live) {
    self.localState = choice.map(LocalChoiceState.initial) ?? .inherited
    self.service = service
  }

  isolated deinit {
    capabilityTask?.cancel()
    probeTask?.cancel()
    rolesTask?.cancel()
    mcpTask?.cancel()
    tierTimer?.invalidate()
  }

  /// Existing conversation whose session composer projection (cached or live) has not arrived
  /// yet and has no local edit, pending Outbox choice, or initial choice.
  var isComposerUnresolved: Bool {
    !isDraftTab && !syncProjection.isResolved && localState == .inherited
  }

  var active: ModelChoice {
    switch localState {
    case .edited(let choice, _, _), .pendingOutbox(let choice):
      return choice
    case .initial(let choice):
      return syncProjection.choice ?? choice
    case .inherited:
      return syncProjection.choice ?? ModelChoice()
    }
  }
  var steerable: Bool { targetId == nil && capability?.steer == true }

  /// Hydrates composer state from the session feed and durable outbox.
  ///
  /// Lifecycle invariants (this model is 1:1 with a `SessionController`):
  /// - Once `.resolved`, transient offline/reconnect states keep the last resolved projection.
  /// - Edits made before initial sync (`awaitingInitialSync == true`) survive first hydration;
  ///   untouched fields merge from the synced snapshot via `CreateLogic.mergingUntouchedFields`.
  /// - After initial sync, any `turnKey` change (including `nil -> turnKey` when another client
  ///   sends the first turn) supersedes unsent local edits.
  func hydrate(
    pending: OutboxRecord?,
    ready: Bool,
    snapshot: ModelChoice?,
    role: String??,
    mcpServerIds: [String]? = nil,
    turnKey: String? = nil,
    resolved: Bool? = nil
  ) {
    let previousProjection = syncProjection
    let isResolved = resolved ?? (snapshot != nil || turnKey != nil || ready)
    let nextProjection: SyncProjection
    if isResolved {
      nextProjection = .resolved(choice: snapshot, turnKey: turnKey)
    } else if case .resolved = previousProjection {
      nextProjection = .resolved(choice: snapshot ?? previousProjection.choice, turnKey: turnKey ?? previousProjection.turnKey)
    } else {
      nextProjection = .unresolved
    }
    syncProjection = nextProjection
    // The queue edit or staged provider owns the visible settings until we leave it.
    if isQueueEditing || stagedAgent != nil {
      durableRole = role
      durableMcpIds = mcpServerIds
      return
    }

    if !previousProjection.isResolved, nextProjection.isResolved,
       case .edited(let editedChoice, let fields, awaitingInitialSync: true) = localState {
      // Initial sync arrived after the user made an explicit edit before history loaded:
      // preserve explicit changes and fill untouched fields from the synced snapshot.
      let merged = snapshot.map {
        CreateLogic.mergingUntouchedFields(
          from: $0,
          into: editedChoice,
          capability: capability,
          editedModel: fields.model,
          editedEffort: fields.effort != .untouched,
          editedMode: fields.mode,
          editedConfigOptionIds: fields.configOptionIds
        )
      } ?? editedChoice
      localState = .edited(choice: merged, fields: fields, awaitingInitialSync: false)
    } else if turnKey != previousProjection.turnKey {
      if previousProjection.turnKey != nil || (previousProjection.isResolved && localState.isUserEdited && turnKey != nil) {
        localState = .inherited
        pickedRole = nil
        pickedMcpIds = nil
      }
    }

    if role != durableRole {
      durableRole = role
      if !localState.isUserEdited { pickedRole = nil }
    }
    if mcpServerIds != durableMcpIds {
      durableMcpIds = mcpServerIds
      pickedMcpIds = nil
    }
    guard ready else { return }
    if let pending, !["accepted", "queued"].contains(pending.phase) {
      if lastOutboxSendId != pending.sendId {
        lastOutboxSendId = pending.sendId
        if let rawChoice = pending.send["choice"], rawChoice.object?.isEmpty == false,
           let restoredChoice = Self.choice(rawChoice) {
          localState = .pendingOutbox(choice: restoredChoice)
        } else {
          localState = .inherited
        }
        switch pending.send["agentRoleId"] {
        case .string(let id)?: pickedRole = .some(id)
        case .null?: pickedRole = .some(nil)
        default: break
        }
        if case .array(let items)? = pending.send["mcpServerIds"] {
          pickedMcpIds = items.compactMap(\.string)
        }
      }
    } else {
      if let pending, lastOutboxSendId != pending.sendId {
        lastOutboxSendId = pending.sendId
        localState = .inherited
        pickedMcpIds = nil
      } else if case .pendingOutbox = localState {
        localState = .inherited
      }
    }
  }

  func load(workspaceId: String, projectId: String?, session: SessionItem, isDraftTab: Bool = false) {
    var session = session
    if let target = turnAgent, !isQueueEditing { session.selectAgent(target) }
    self.isDraftTab = isDraftTab
    self.sessionProjectId = session.projectId
    let key = Self.loadKey(workspaceId: workspaceId, projectId: projectId, session: session)
    guard key != capabilityKey else { return }
    agentAsset = LodyAgentIcon.asset(cliType: session.cliType, agentType: session.agentType)
    agentKind = (session.cliType, session.agentType)
    machineId = session.machineId
    agentConfigId = session.agentConfigId
    matchedAgentConfigId = session.agentConfigId
    capabilityKey = key
    capabilityTask?.cancel()
    lastRead = nil
    probed = false
    configuredName = session.agentConfigId.flatMap { service.configName(session.machineId, $0) }
    loadRoles(workspaceId)
    loadMcp(workspaceId)
    // A plain chat's `<machine>:unassigned` project is not in the catalog: still load the
    // workspace's options, or the composer loses its model, reasoning and permission controls.
    guard !workspaceId.isEmpty, !session.cliType.isEmpty, !session.agentType.isEmpty else {
      capability = nil
      return
    }
    let read = OptionsRead(workspaceId: workspaceId, projectId: projectId, session: session)
    lastRead = read
    readOptions(read, key: key, retry: false)
  }

  private static func loadKey(workspaceId: String, projectId: String?, session: SessionItem) -> String {
    [workspaceId, projectId ?? "", session.machineId, session.agentConfigId ?? "", session.cliType, session.agentType].joined(separator: "\n")
  }

  /// The runtime reports changed creation options (a computer caught up, came online or the
  /// runtime became ready): read them again while the last read left this conversation's
  /// capability, agent or Role list incomplete. When `refreshRoles` is true (a machine stream
  /// or presence changed), re-read Roles even after an earlier read so target availability
  /// updates once the computer's stream catches up (matching `CreateSessionHostController`).
  func optionsChanged(refreshRoles: Bool = false) {
    if !rolesKey.isEmpty, refreshRoles || !rolesLoaded {
      readRoles(rolesKey)
    }
    if !mcpLoaded, !mcpKey.isEmpty {
      readMcp(mcpKey)
    }
    // A selectable picker needs catalog changes even after the current provider is ready.
    guard isDraftTab || switchSupported || capability == nil || agentName == nil,
          let read = lastRead, let key = capabilityKey else { return }
    readOptions(read, key: key, retry: true)
  }

  func cloudStateChanged() {
    if (capability == nil || agentName == nil || machineAgents.isEmpty),
       let read = lastRead, let key = capabilityKey {
      readOptions(read, key: key, retry: true)
    } else {
      probeIfNeeded()
    }
  }

  /// The workspace's Role rows changed: refresh the composer's Role list while keeping the last one on error.
  func rolesChanged() {
    guard !rolesKey.isEmpty else { return }
    readRoles(rolesKey)
  }

  /// The workspace's MCP rows changed: refresh the composer's MCP catalog while keeping the last one on error.
  func mcpCatalogChanged() {
    guard !mcpKey.isEmpty else { return }
    readMcp(mcpKey)
  }

  private func readOptions(_ read: OptionsRead, key: String, retry: Bool) {
    capabilityTask?.cancel()
    let service = service, session = read.session
    capabilityTask = Task { [weak self] in
      let options = try? await service.options(read.workspaceId, read.projectId)
      guard let self, !Task.isCancelled, self.capabilityKey == key else { return }
      // A retry keeps what an earlier read of this conversation found: the computer drops out of
      // the options again while its stream imports updates or reconnects.
      guard let options else {
        if !retry {
          self.capability = nil
          self.agentName = nil
          self.latestOptions = nil
          self.machineAgents = []
          self.online = []
          self.changed?()
        }
        return
      }
      self.latestOptions = options
      let capability = CreateLogic.capability(
        in: options.capabilities, machineId: session.machineId, configId: session.agentConfigId,
        cliType: session.cliType, agentType: session.agentType)
      let agents = options.agents.filter { $0.machineId == session.machineId }
      let matched = agents.first { $0.id == session.agentConfigId }
        ?? agents.first { session.agentConfigId == nil && $0.cliType == session.cliType && $0.agentType == session.agentType }
      let agentName = matched?.name
      if let id = matched?.id { self.matchedAgentConfigId = id }
      self.machineAgents = agents
      self.online = Set(agents.map(\.id))
      self.capability = capability ?? (retry ? self.capability : nil)
      self.agentName = agentName ?? (retry ? self.agentName : nil)
      if let configId = session.agentConfigId, let name = service.configName(session.machineId, configId) { self.configuredName = name }
      self.probeIfNeeded()
      self.changed?()
    }
  }

  private func probeIfNeeded() {
    guard capability == nil, !probed, let read = lastRead,
          !service.isMachineSleeping(read.workspaceId, read.session.machineId),
          let id = read.session.agentConfigId, online.contains(id) else { return }
    probed = true
    let service = service
    probeTask = Task { await service.probe(read.workspaceId, read.projectId, id) }
  }

  private func loadRoles(_ workspaceId: String) {
    guard workspaceId != rolesKey else { return }
    rolesKey = workspaceId
    roles = nil
    rolesLoaded = false
    rolesTask?.cancel()
    guard !workspaceId.isEmpty else { return }
    readRoles(workspaceId)
  }

  private func readRoles(_ workspaceId: String) {
    rolesTask?.cancel()
    let service = service
    rolesTask = Task { [weak self] in
      if let self, self.roles == nil, let cached = await service.cachedRoles(workspaceId) {
        guard !Task.isCancelled, self.rolesKey == workspaceId else { return }
        if self.roles == nil {
          self.roles = cached
          self.changed?()
        }
      }
      guard let roles = try? await service.roles(workspaceId), let self, !Task.isCancelled, self.rolesKey == workspaceId else { return }
      self.rolesLoaded = true
      self.roles = roles
      self.changed?()
    }
  }

  private func loadMcp(_ workspaceId: String) {
    guard workspaceId != mcpKey else { return }
    mcpKey = workspaceId
    mcpCatalog = nil
    mcpLoaded = false
    mcpTask?.cancel()
    guard !workspaceId.isEmpty else { return }
    readMcp(workspaceId)
  }

  private func readMcp(_ workspaceId: String) {
    mcpTask?.cancel()
    let service = service
    mcpTask = Task { [weak self] in
      guard let catalog = try? await service.mcpCatalog(workspaceId), let self, !Task.isCancelled, self.mcpKey == workspaceId else { return }
      self.mcpLoaded = true
      self.mcpCatalog = catalog
      self.changed?()
    }
  }

  // MARK: MCP (web composer "+" menu)

  var selectedMcpIds: [String] {
    SessionMcpLogic.resolveSelected(
      catalog: mcpCatalog,
      override: pickedMcpIds,
      persisted: durableMcpIds,
      existingSession: !isDraftTab,
      projectId: sessionProjectId
    )
  }

  func setSelectedMcpIds(_ ids: [String]) {
    pickedMcpIds = ids
    changed?()
  }

  func mcpState(disabled: Bool) -> ChatComposerMcpState? {
    guard let mcpCatalog, !mcpCatalog.servers.isEmpty else { return nil }
    return ChatComposerMcpState(
      servers: mcpCatalog.servers,
      selectedIds: selectedMcpIds,
      existingSession: !isDraftTab,
      disabled: disabled
    )
  }

  /// Explicit MCP server IDs to attach to the next turn, or nil to let the runtime resolve defaults/persisted selection.
  var sendMcpServerIds: [String]? {
    if pickedMcpIds != nil {
      return selectedMcpIds
    }
    if isDraftTab {
      return mcpCatalog != nil ? selectedMcpIds : nil
    }
    if durableMcpIds != nil {
      return selectedMcpIds
    }
    return nil
  }

  // MARK: Roles and agent switching

  var roleItems: [CreateRoleItem] {
    if isDraftTab {
      return SessionRoles.machineItems(roles: roles ?? [], machineId: machineId, online: online)
    }
    return SessionRoles.items(roles: roles ?? [], machineId: machineId, agentConfigId: agentConfigId, online: online)
  }

  var activeRole: CreateRoleItem? {
    SessionRoles.active(
      roleItems, picked: pickedRole, durable: durableRole,
      agentConfigId: agentConfigId ?? matchedAgentConfigId,
      choice: active, effortId: capability?.reasoningEffortConfigId)
  }

  /// Draft Tabs change their Agent Config immediately.
  /// In an existing conversation the target stays local until submission.
  func selectAgent(_ id: String) {
    guard canSelectAgent, let agent = machineAgents.first(where: { $0.id == id }) else { return }
    let currentId = agentConfigId ?? matchedAgentConfigId
    if agent.id == currentId && agent.cliType == agentKind.cliType && agent.agentType == agentKind.agentType {
      return
    }
    if !isDraftTab {
      if agent.id == baseAgentId {
        revertSwitch()
        return
      }
      stagedAgent = agent
    }
    applyAgent(agent, resetChoice: true)
    changed?()
  }

  private func applyAgent(_ agent: CreationAgent, resetChoice: Bool) {
    agentConfigId = agent.id
    matchedAgentConfigId = agent.id
    agentKind = (agent.cliType, agent.agentType)
    agentAsset = LodyAgentIcon.asset(cliType: agent.cliType, agentType: agent.agentType)
    agentName = agent.name
    configuredName = service.configName(machineId, agent.id)
    capability = latestOptions.flatMap {
      CreateLogic.capability(
        in: $0.capabilities, machineId: machineId, configId: agent.id,
        cliType: agent.cliType, agentType: agent.agentType)
    }
    if var read = lastRead {
      read.session.selectAgent(agent)
      lastRead = read
      capabilityKey = Self.loadKey(workspaceId: read.workspaceId, projectId: read.projectId, session: read.session)
    }
    probed = false
    probeTask?.cancel()
    probeTask = nil
    probeIfNeeded()
    if resetChoice {
      localState = isDraftTab ? .inherited : .edited(choice: ModelChoice(), fields: EditedFields(), awaitingInitialSync: false)
      if isDraftTab { syncProjection = .unresolved }
      pickedRole = isDraftTab ? nil : .some(nil)
    }
    if isDraftTab { draftAgentChanged?(agent) }
  }

  /// Picking a Role applies the values it pins (and moves an unsent draft Tab to that Role's
  /// Agent Config on the same computer, matching web `DraftSessionChatInterface`); None clears only its name.
  func selectRole(_ id: String?) {
    guard let id else {
      pickedRole = .some(nil)
      changed?()
      return
    }
    guard let item = roleItems.first(where: { $0.role.id == id }), item.unavailable == nil else { return }
    if isDraftTab {
      guard let agent = machineAgents.first(where: { $0.id == item.target.agentConfigId }) else { return }
      let currentId = agentConfigId ?? matchedAgentConfigId
      if agent.id != currentId || agent.cliType != agentKind.cliType || agent.agentType != agentKind.agentType {
        applyAgent(agent, resetChoice: false)
      }
      // Compute after `applyAgent` so the new agent's `reasoningEffortConfigId` is used.
      let pinned = CreateSessionForm.choice(item.target.runConfig, effortId: capability?.reasoningEffortConfigId)
      let fields = EditedFields(
        model: pinned.modelId != nil,
        effort: pinned.effort != nil ? .set : .untouched,
        mode: pinned.modeId != nil,
        configOptionIds: Set(pinned.configOptionValues?.keys ?? Dictionary<String, ConfigValue>().keys)
      )
      localState = .edited(choice: pinned, fields: fields, awaitingInitialSync: false)
      syncProjection = .unresolved
      pickedRole = .some(id)
      changed?()
      return
    }
    let pinned = CreateSessionForm.choice(item.target.runConfig, effortId: capability?.reasoningEffortConfigId)
    var fields: EditedFields
    var awaitingInitialSync: Bool
    if case .edited(_, let existingFields, let existingAwaiting) = localState {
      fields = existingFields
      awaitingInitialSync = existingAwaiting
    } else {
      fields = EditedFields()
      awaitingInitialSync = !syncProjection.isResolved && !isDraftTab && queueEditScope == nil
    }
    if pinned.modelId != nil { fields.model = true }
    if pinned.effort != nil { fields.effort = .set }
    if pinned.modeId != nil { fields.mode = true }
    if let pinnedOpts = pinned.configOptionValues { fields.configOptionIds.formUnion(pinnedOpts.keys) }
    let nextChoice = SessionRoles.choice(applying: item, to: active, capability: capability)
    localState = .edited(choice: nextChoice, fields: fields, awaitingInitialSync: awaitingInitialSync)
    pickedRole = .some(id)
    changed?()
  }

  /// The next turn's Role (`agentRoleId`): the Role, an explicit None, or nothing to inherit.
  var sendRole: OutboxValue? {
    switch SessionRoles.send(loaded: roles != nil, active: activeRole, picked: pickedRole, durable: durableRole) {
    case .inherit: nil
    case .none: .null
    case .role(let id): .string(id)
    }
  }

  /// Web's mobile run-config sheet in a conversation: Role, Agent, Model, Reasoning,
  /// Mode, Plan, Fast, and any dynamic ACP `config:<id>` options.
  var runConfig: [CreatePicker] {
    var rows: [CreatePicker] = []
    let text = { (key: String) in String(localized: String.LocalizationValue(key), bundle: .lody) }
    if roles != nil {
      rows.append(CreateSessionContext.roleRow(active: activeRole, items: roleItems))
    }
    if canSelectAgent && !machineAgents.isEmpty {
      let currentAgentId = agentConfigId ?? matchedAgentConfigId
      rows.append(CreatePicker(
        id: "agent", glyph: CreateSessionContext.agentGlyph(agentKind.cliType, agentKind.agentType),
        title: displayAgentName ?? text("create.row.selectAgent"), placeholder: displayAgentName == nil,
        options: machineAgents.map {
          CreateOption(id: $0.id, title: $0.name, glyph: CreateSessionContext.agentGlyph($0.cliType, $0.agentType), selected: $0.id == currentAgentId)
        }))
    } else {
      // No options: the row shows the conversation's agent and cannot be opened.
      rows.append(CreatePicker(
        id: "agent", glyph: CreateSessionContext.agentGlyph(agentKind.cliType, agentKind.agentType),
        title: displayAgentName ?? text("create.row.selectAgent"), placeholder: displayAgentName == nil))
    }
    guard let capability else { return rows }
    rows += CreateSessionContext.capabilityRunConfigRows(capability: capability, choice: active, unresolved: isComposerUnresolved)
    return rows
  }

  /// A row picked in the run-config sheet.
  func pick(_ row: String, _ option: String) {
    switch row {
    case "role":
      selectRole(option == CreateSessionContext.roleNoneOption ? nil : option)
    case "agent":
      selectAgent(option)
    default:
      if let mutation = CreateSessionContext.runConfigMutation(
        row: row, option: option, capability: capability, choice: active
      ) {
        apply([mutation])
      }
    }
  }

  /// The conversation's agent name, falling back to its provider's name before (or without) the
  /// computer's options, as the collapsed mark already shows the agent from the session alone.
  private var displayAgentName: String? {
    if let agentName, !agentName.isEmpty { return agentName }
    if let configuredName, !configuredName.isEmpty { return configuredName }
    if agentKind.cliType == "custom" { return String(localized: "settings.providers.custom", bundle: .lody) }
    return agentKind.agentType.isEmpty ? nil : RemoteSettingsSections.agentName(agentKind.agentType)
  }

  func watchTier(workspaceId: String, userId: String, watch: Bool) {
    let key = watch && !workspaceId.isEmpty && !userId.isEmpty ? "\(userId):\(workspaceId)" : ""
    guard key != tierKey else { return }
    tierKey = key
    tier = nil
    tierTimer?.invalidate()
    tierTimer = nil
    guard !key.isEmpty else { return }
    refreshTier(workspaceId, userId, key)
    tierTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.refreshTier(workspaceId, userId, key) }
    }
  }

  private func refreshTier(_ workspaceId: String, _ userId: String, _ key: String) {
    let service = service
    Task { [weak self] in
      let tier = await service.tier(workspaceId, userId)
      guard let self, self.tierKey == key else { return }
      self.tier = ["free", "plus", "enterprise"].contains(tier ?? "") ? tier : nil
      self.changed?()
    }
  }

  var optionsJSON: String {
    CreateSessionContext.composerOptionsJSON(
      capability: capability,
      choice: active,
      unresolved: isComposerUnresolved,
      agentAsset: agentAsset,
      agentName: displayAgentName,
      role: activeRole
    )
  }

  func change(_ body: [String: Any]) {
    apply(CreateLogic.composerMutations(from: body))
  }

  private func apply(_ mutations: [RunConfigMutation]) {
    guard !mutations.isEmpty else { return }
    var nextChoice = active
    var fields: EditedFields
    var awaitingInitialSync: Bool
    if case .edited(_, let existingFields, let existingAwaiting) = localState {
      fields = existingFields
      awaitingInitialSync = existingAwaiting
    } else {
      fields = EditedFields()
      awaitingInitialSync = !syncProjection.isResolved && !isDraftTab && queueEditScope == nil
    }
    for mutation in mutations {
      let result = CreateLogic.applying(mutation, to: nextChoice, capability: capability)
      nextChoice = result.choice
      switch mutation {
      case .model:
        fields.model = true
        if result.clearedEffort { fields.effort = .cleared }
      case .effort(let raw):
        fields.effort = raw == nil ? .cleared : .set
      case .permission:
        if let id = result.touchedConfigId { fields.configOptionIds.insert(id) }
        else { fields.mode = true }
      case .plan, .fast, .configOption:
        if let id = result.touchedConfigId { fields.configOptionIds.insert(id) }
      }
    }
    localState = .edited(choice: nextChoice, fields: fields, awaitingInitialSync: awaitingInitialSync)
    changed?()
  }

  var sendChoice: [String: OutboxValue] {
    switch localState {
    case .edited, .initial:
      return explicitSendChoice
    case .inherited, .pendingOutbox:
      return [:]
    }
  }

  var explicitSendChoice: [String: OutboxValue] {
    let value = active
    var result: [String: OutboxValue] = [:]
    let chosenModel = CreateLogic.chosenModelId(capability, value)
    let chosenEffort = CreateLogic.chosenEffort(capability, value)
    if let chosenModel {
      result["modelId"] = .string(chosenModel)
    }
    if let chosenEffort {
      result["effort"] = .string(chosenEffort)
    } else if localState.effortCleared && capability != nil {
      result["effort"] = .null
    }
    if let mode = value.modeId { result["modeId"] = .string(mode) }
    if let values = value.configOptionValues {
      result["configOptionValues"] = .object(values.mapValues { config in
        switch config {
        case .string(let text): .string(text)
        case .bool(let flag): .bool(flag)
        }
      })
    }
    if let config = capability?.reasoningEffortConfigId { result["reasoningEffortConfigId"] = .string(config) }
    return result
  }

  static func choice(_ value: OutboxValue) -> ModelChoice? {
    guard let data = try? JSONEncoder().encode(value) else { return nil }
    return try? JSONDecoder().decode(ModelChoice.self, from: data)
  }

  // MARK: Queue edit run-config scope

  func beginQueueEdit(runConfig: QueuedMessageRunConfig?) {
    let baseChoice = Self.modelChoice(from: runConfig, fallback: active)
    let baseRole: String??
    if let runConfig, runConfig.hasAgentRoleId {
      baseRole = .some(runConfig.agentRoleId)
    } else {
      baseRole = pickedRole ?? durableRole
    }
    if queueEditScope == nil {
      queueEditScope = QueueEditScope(
        savedLocal: localState,
        savedPickedRole: pickedRole,
        originalChoice: baseChoice,
        originalRole: baseRole
      )
    } else {
      queueEditScope?.originalChoice = baseChoice
      queueEditScope?.originalRole = baseRole
    }
    localState = .edited(choice: baseChoice, fields: EditedFields(), awaitingInitialSync: false)
    pickedRole = baseRole
    changed?()
  }

  func endQueueEdit() {
    guard let scope = queueEditScope else { return }
    queueEditScope = nil
    localState = scope.savedLocal
    pickedRole = scope.savedPickedRole
    changed?()
  }

  var queueEditConfigChanged: Bool {
    guard let scope = queueEditScope else { return false }
    if active != scope.originalChoice { return true }
    let origRole = scope.originalRole.flatMap { $0 }
    let curRole = pickedRole.flatMap { $0 }
    return origRole != curRole
  }

  func queueEditRunConfigPayload() -> [String: Any] {
    var payload: [String: Any] = [:]
    let value = active
    let chosenModel = CreateLogic.chosenModelId(capability, value)
    let chosenEffort = CreateLogic.chosenEffort(capability, value)
    if let chosenModel { payload["modelId"] = chosenModel }
    if let chosenEffort { payload["reasoningEffort"] = chosenEffort }
    else if localState.effortCleared && capability != nil { payload["reasoningEffort"] = NSNull() }
    if let effortId = capability?.reasoningEffortConfigId {
      payload["reasoningEffortConfigId"] = effortId
    }
    if let mode = value.modeId { payload["modeId"] = mode }
    if let values = value.configOptionValues {
      payload["configOptionValues"] = values.mapValues { config -> Any in
        switch config {
        case .string(let text): return text
        case .bool(let flag): return flag
        }
      }
    }
    if let pickedRole {
      if let id = pickedRole {
        payload["agentRoleId"] = id
      } else {
        payload["agentRoleId"] = NSNull()
      }
    }
    return payload
  }

  func describeQueuedRunConfig(_ runConfig: QueuedMessageRunConfig?) -> DescribedQueuedRunConfig {
    let frozenChoice = Self.modelChoice(from: runConfig, fallback: active)
    let resolved = CreateLogic.resolveRunConfig(capability, frozenChoice)
    let modelId = resolved.resolvedModelId ?? runConfig?.modelId
    let modelLabel = modelId.flatMap { id in capability?.models.first(where: { $0.id == id })?.name } ?? modelId
    let reasoningLabel = resolved.resolvedEffortName ?? runConfig?.effort
    let modeLabel: String?
    if let modeId = runConfig?.modeId {
      modeLabel = resolved.permission?.options.first(where: { $0.id == modeId })?.name ?? modeId
    } else {
      modeLabel = nil
    }
    let roleName: String?
    if let explicitName = runConfig?.agentRoleName, !explicitName.isEmpty {
      roleName = explicitName
    } else if let roleId = runConfig?.agentRoleId,
              let item = roleItems.first(where: { $0.role.id == roleId }) {
      roleName = item.role.name
    } else {
      roleName = nil
    }
    return DescribedQueuedRunConfig(
      agentLabel: displayAgentName,
      roleName: roleName,
      modelLabel: modelLabel,
      reasoningLabel: reasoningLabel,
      modeLabel: modeLabel,
      planOn: resolved.plan?.enabled == true,
      fastOn: resolved.fast?.enabled == true
    )
  }

  private static func modelChoice(from runConfig: QueuedMessageRunConfig?, fallback: ModelChoice) -> ModelChoice {
    guard let runConfig else { return fallback }
    var values: [String: ConfigValue] = fallback.configOptionValues ?? [:]
    for (key, text) in runConfig.configOptionValues {
      values[key] = .string(text)
    }
    for (key, flag) in runConfig.configOptionBools {
      values[key] = .bool(flag)
    }
    return ModelChoice(
      modelId: runConfig.modelId ?? fallback.modelId,
      effort: runConfig.effort ?? fallback.effort,
      modeId: runConfig.modeId ?? fallback.modeId,
      configOptionValues: values.isEmpty ? nil : values
    )
  }
}

extension SessionItem {
  mutating func selectAgent(_ agent: CreationAgent) {
    guard agent.machineId == machineId else { return }
    agentConfigId = agent.id
    cliType = agent.cliType
    agentType = agent.agentType
  }
}
