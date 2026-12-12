import Foundation
import LodyCore

/// Validation errors mirroring Web `AgentRoleFormError`.
enum AgentRoleValidationError: Equatable, Hashable, Sendable {
  case nameRequired
  case nameTaken
  case aliasTaken
  case machineRequired
  case agentConfigRequired
}

/// Saved run-config issues mirroring Web `AgentRoleRunConfigIssue`.
enum AgentRoleRunConfigIssue: Equatable, Sendable {
  case capabilitiesUnknown
  case modelUnsupported(String)
  case modeUnsupported(String)
  case optionUnsupported(String)
  case optionValueUnsupported(configId: String, value: String)
}

/// One machine target while authoring a Role (Web `AgentRoleTargetFormValue`).
struct AgentRoleTargetDraft: Equatable, Sendable {
  var machineId: String
  var machineName: String
  var agentConfigId: String
  var agentName: String
  var cliType: String?
  var agentType: String?
  var state: RuntimeContract.AgentRoleItemTargetsItemState
  var alias: String
  var modelId: String?
  var modeId: String?
  var configOptionValues: [String: ConfigValue]
  /// Local-only UI disclosure state when 3+ extra ACP config options exist.
  var moreOptionsExpanded: Bool = false

  init(
    machineId: String,
    machineName: String,
    agentConfigId: String,
    agentName: String,
    cliType: String? = nil,
    agentType: String? = nil,
    state: RuntimeContract.AgentRoleItemTargetsItemState = .configured,
    alias: String = "",
    modelId: String? = nil,
    modeId: String? = nil,
    configOptionValues: [String: ConfigValue] = [:]
  ) {
    self.machineId = machineId
    self.machineName = machineName
    self.agentConfigId = agentConfigId
    self.agentName = agentName
    self.cliType = cliType
    self.agentType = agentType
    self.state = state
    self.alias = alias
    self.modelId = modelId
    self.modeId = modeId
    self.configOptionValues = configOptionValues
  }
}

/// Capability-derived controls for one target, mirroring Web `AcpSelectorOptions` + mobile `CreateLogic`.
struct AgentRoleTargetSelectors: Equatable, Sendable {
  struct PermissionControl: Equatable, Sendable {
    let label: String
    let options: [CapabilityChoice]
    let selectedId: String?
    /// Non-nil when stored in `configOptionValues[configId]`; nil when stored in `runConfig.modeId`.
    let configId: String?
  }

  struct FastControl: Equatable, Sendable {
    let configId: String
    let label: String
    let isToggle: Bool
    let options: [CapabilityChoice]
    let enabled: Bool
    let selectedTier: String?
  }

  struct PlanControl: Equatable, Sendable {
    let configId: String
    let label: String
    let isBoolean: Bool
    let enabled: Bool
  }

  struct ExtraOption: Equatable, Sendable {
    let option: ConfigOption
    let value: ConfigValue?
  }

  let capability: Capability?
  let capabilitiesUnavailable: Bool
  let models: [CapabilityChoice]
  let selectedModelId: String?
  /// Non-nil when an ACP-probed (`registry`/`custom`) agent stores model in `configOptionValues[id]`.
  let modelConfigOptionId: String?
  let efforts: [CapabilityChoice]
  let selectedEffort: String?
  let effortConfigId: String?
  let permission: PermissionControl?
  let fast: FastControl?
  let plan: PlanControl?
  let extraOptions: [ExtraOption]
}

/// Authoring model and pure rules for Settings › Agent Roles (Web `lib/agent-role-form.ts`).
@MainActor
final class AgentRoleDraft {
  private static let fastOptionIds: Set<String> = ["fast-mode", "fast"]
  private static let effortAliasIds = ["reasoning_effort", "effort", "thought_level", "thinking"]

  let id: String
  let base: AgentRole?
  let agents: [AgentRoleAgent]
  let capabilities: [Capability]
  let onlineMachineIds: Set<String>?
  let accessibleRoles: [AgentRole]

  var name: String
  var description: String
  var promptPrefix: String
  var emoji: String
  var shareWithWorkspace: Bool
  var targets: [AgentRoleTargetDraft]
  /// Which machine target accordion is expanded when `targets.count > 1`.
  var expandedMachineId: String?

  private var observers: [UUID: () -> Void] = [:]

  init(
    role: AgentRole?,
    snapshot: AgentRoleSnapshot,
    defaultMachineId: String? = nil
  ) {
    self.id = role?.id ?? UUID().uuidString.lowercased()
    self.base = role
    self.agents = snapshot.agents
    self.capabilities = Self.decodeCapabilities(snapshot.capabilities)
    self.onlineMachineIds = snapshot.onlineMachineIds.map(Set.init)
    self.accessibleRoles = snapshot.roles

    self.name = role?.name ?? ""
    self.description = role?.description ?? ""
    self.promptPrefix = role?.promptPrefix ?? ""
    self.emoji = role?.emoji ?? AgentRoleSections.defaultEmoji
    self.shareWithWorkspace = role?.visibility == .workspace

    if let role {
      self.targets = role.targets.map { target in
        let agent = snapshot.agents.first { $0.machineId == target.machineId && $0.id == target.agentConfigId }
        return AgentRoleTargetDraft(
          machineId: target.machineId,
          machineName: target.machineName,
          agentConfigId: target.agentConfigId,
          agentName: target.agentName,
          cliType: agent?.cliType,
          agentType: agent?.agentType,
          state: target.state,
          alias: target.alias ?? "",
          modelId: target.runConfig?.modelId,
          modeId: target.runConfig?.modeId,
          configOptionValues: Self.decodeConfigValues(target.runConfig?.configOptionValues)
        )
      }
      self.expandedMachineId = self.targets.first?.machineId
    } else {
      let preferredAgent = Self.initialAgent(
        agents: snapshot.agents,
        onlineMachineIds: snapshot.onlineMachineIds.map(Set.init),
        defaultMachineId: defaultMachineId
      )
      if let agent = preferredAgent {
        var initial = AgentRoleTargetDraft(
          machineId: agent.machineId,
          machineName: agent.machineName,
          agentConfigId: agent.id,
          agentName: agent.name,
          cliType: agent.cliType,
          agentType: agent.agentType
        )
        Self.applyDefaults(to: &initial, capabilities: self.capabilities)
        self.targets = [initial]
        self.expandedMachineId = initial.machineId
      } else {
        self.targets = []
        self.expandedMachineId = nil
      }
    }
  }

  // MARK: - Observers

  @discardableResult
  func observe(_ handler: @escaping () -> Void) -> UUID {
    let token = UUID()
    observers[token] = handler
    return token
  }

  func removeObserver(_ token: UUID) {
    observers.removeValue(forKey: token)
  }

  func notifyChanged() {
    for handler in observers.values { handler() }
  }

  // MARK: - Machines & Availability

  struct MachineOption: Equatable {
    let id: String
    let name: String
    let online: Bool?
  }

  var availableMachines: [MachineOption] {
    var seen = Set<String>()
    var list: [MachineOption] = []
    for agent in agents {
      if seen.insert(agent.machineId).inserted {
        let online = onlineMachineIds?.contains(agent.machineId)
        list.append(MachineOption(id: agent.machineId, name: agent.machineName, online: online))
      }
    }
    return list.sorted { lhs, rhs in
      let lhsOnline = lhs.online == true
      let rhsOnline = rhs.online == true
      if lhsOnline != rhsOnline { return lhsOnline }
      return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
    }
  }

  var addableMachines: [MachineOption] {
    let active = Set(targets.map(\.machineId))
    return availableMachines.filter { !active.contains($0.id) }
  }

  func agents(on machineId: String) -> [AgentRoleAgent] {
    agents.filter { $0.machineId == machineId }
  }

  func isOnline(_ machineId: String) -> Bool? {
    onlineMachineIds?.contains(machineId)
  }

  // MARK: - Target Mutations

  func index(of machineId: String) -> Int? {
    targets.firstIndex { $0.machineId == machineId }
  }

  /// Adds a machine using Web's `suggestAgentRoleTarget`: matches the first configured target's
  /// agent type (preferring same name), copies its run config as authored so unsupported pins
  /// surface as warnings rather than disappearing, else picks the machine's first agent with defaults.
  func addMachine(_ machineId: String) {
    guard !targets.contains(where: { $0.machineId == machineId }) else { return }
    let machineAgents = agents(on: machineId)
    guard !machineAgents.isEmpty else { return }

    let source = targets.first { !$0.agentConfigId.isEmpty }
    let matched: AgentRoleAgent?
    if let source {
      let sameAgent = machineAgents.filter { candidate in
        if source.cliType == "custom" {
          return candidate.cliType == "custom" && candidate.name == source.agentName
        }
        return candidate.cliType == source.cliType && candidate.agentType == source.agentType
      }
      matched = sameAgent.first { $0.name == source.agentName } ?? sameAgent.first
    } else {
      matched = nil
    }

    var added: AgentRoleTargetDraft
    if let matched, let source {
      added = AgentRoleTargetDraft(
        machineId: matched.machineId,
        machineName: matched.machineName,
        agentConfigId: matched.id,
        agentName: matched.name,
        cliType: matched.cliType,
        agentType: matched.agentType,
        state: .configured,
        modelId: source.modelId,
        modeId: source.modeId,
        configOptionValues: source.configOptionValues
      )
      Self.applyDefaults(to: &added, capabilities: capabilities)
    } else if let first = machineAgents.first {
      added = AgentRoleTargetDraft(
        machineId: first.machineId,
        machineName: first.machineName,
        agentConfigId: first.id,
        agentName: first.name,
        cliType: first.cliType,
        agentType: first.agentType,
        state: .configured
      )
      Self.applyDefaults(to: &added, capabilities: capabilities)
    } else {
      return
    }

    targets.append(added)
    expandedMachineId = added.machineId
    notifyChanged()
  }

  func removeMachine(_ machineId: String) {
    guard targets.count > 1 else { return }
    targets.removeAll { $0.machineId == machineId }
    if expandedMachineId == machineId {
      expandedMachineId = targets.first?.machineId
    }
    notifyChanged()
  }

  /// Switches a target's machine (when creating or re-pointing a single-target role).
  func switchMachine(from oldMachineId: String, to newMachineId: String) {
    guard oldMachineId != newMachineId,
          !targets.contains(where: { $0.machineId == newMachineId }),
          let idx = index(of: oldMachineId),
          let nextAgent = agents(on: newMachineId).first else { return }
    var next = AgentRoleTargetDraft(
      machineId: nextAgent.machineId,
      machineName: nextAgent.machineName,
      agentConfigId: nextAgent.id,
      agentName: nextAgent.name,
      cliType: nextAgent.cliType,
      agentType: nextAgent.agentType,
      state: .configured,
      alias: targets[idx].alias
    )
    Self.applyDefaults(to: &next, capabilities: capabilities)
    targets[idx] = next
    if expandedMachineId == oldMachineId { expandedMachineId = newMachineId }
    notifyChanged()
  }

  /// Switches the Agent Config on a target (clears prior model/mode/options and seeds new defaults).
  func selectAgent(_ agent: AgentRoleAgent, for machineId: String) {
    guard let idx = index(of: machineId) else { return }
    if targets[idx].agentConfigId == agent.id, targets[idx].machineId == agent.machineId { return }
    var updated = AgentRoleTargetDraft(
      machineId: agent.machineId,
      machineName: agent.machineName,
      agentConfigId: agent.id,
      agentName: agent.name,
      cliType: agent.cliType,
      agentType: agent.agentType,
      state: .configured,
      alias: targets[idx].alias
    )
    Self.applyDefaults(to: &updated, capabilities: capabilities)
    targets[idx] = updated
    notifyChanged()
  }

  /// Changes the pinned Model and carries compatible per-model options (Web `carryAgentRoleOptionsToModel`).
  func selectModel(_ modelId: String, for machineId: String) {
    guard let idx = index(of: machineId) else { return }
    let outgoing = selectors(for: targets[idx])
    var target = targets[idx]
    if let optId = outgoing.modelConfigOptionId {
      target.configOptionValues[optId] = .string(modelId)
      target.modelId = nil
    } else {
      target.modelId = modelId
    }

    // Carry compatible effort / fast / dynamic options to the new model.
    if let capability = capability(for: target) {
      let allowedEfforts = CreateLogic.effortsFor(capability, modelId: modelId)
      if let effortKey = outgoing.effortConfigId {
        if case .string(let currentEffort)? = target.configOptionValues[effortKey] {
          if !allowedEfforts.isEmpty, !allowedEfforts.contains(currentEffort) {
            target.configOptionValues.removeValue(forKey: effortKey)
          } else if allowedEfforts.isEmpty {
            target.configOptionValues.removeValue(forKey: effortKey)
          }
        }
      }
      if capability.fastModes?[modelId] == false {
        for key in Self.fastOptionIds {
          target.configOptionValues.removeValue(forKey: key)
        }
      }
      Self.applyDefaults(to: &target, capabilities: capabilities)
    }

    targets[idx] = target
    notifyChanged()
  }

  func selectEffort(_ effort: String, for machineId: String) {
    guard let idx = index(of: machineId) else { return }
    let current = selectors(for: targets[idx])
    guard let configId = current.effortConfigId else { return }
    for key in Self.effortAliasIds where key != configId {
      targets[idx].configOptionValues.removeValue(forKey: key)
    }
    targets[idx].configOptionValues[configId] = .string(effort)
    notifyChanged()
  }

  func selectPermission(_ value: String, for machineId: String) {
    guard let idx = index(of: machineId) else { return }
    let current = selectors(for: targets[idx])
    guard let permission = current.permission else { return }
    if let configId = permission.configId {
      targets[idx].configOptionValues[configId] = .string(value)
      if current.capability?.cliType == "registry" || current.capability?.cliType == "custom" {
        targets[idx].modeId = nil
      }
    } else {
      targets[idx].modeId = value
    }
    notifyChanged()
  }

  func setFastToggle(_ enabled: Bool, for machineId: String) {
    guard let idx = index(of: machineId),
          let fast = selectors(for: targets[idx]).fast else { return }
    if fast.isToggle {
      let opt = capability(for: targets[idx])?.configOptions?.first { $0.id == fast.configId }
      if opt?.type == "select" {
        targets[idx].configOptionValues[fast.configId] = .string(enabled ? "on" : "off")
      } else {
        targets[idx].configOptionValues[fast.configId] = .bool(enabled)
      }
    }
    notifyChanged()
  }

  func selectFastTier(_ tier: String, for machineId: String) {
    guard let idx = index(of: machineId),
          let fast = selectors(for: targets[idx]).fast else { return }
    targets[idx].configOptionValues[fast.configId] = .string(tier)
    notifyChanged()
  }

  func setPlan(_ enabled: Bool, for machineId: String) {
    guard let idx = index(of: machineId),
          let plan = selectors(for: targets[idx]).plan else { return }
    if plan.isBoolean {
      targets[idx].configOptionValues[plan.configId] = .bool(enabled)
    } else {
      targets[idx].configOptionValues[plan.configId] = .string(enabled ? "plan" : "default")
    }
    notifyChanged()
  }

  func setConfigOption(id optionId: String, value: ConfigValue, for machineId: String) {
    guard let idx = index(of: machineId) else { return }
    targets[idx].configOptionValues[optionId] = value
    notifyChanged()
  }

  func setAlias(_ alias: String, for machineId: String) {
    guard let idx = index(of: machineId) else { return }
    targets[idx].alias = alias
    notifyChanged()
  }

  func toggleMoreOptions(for machineId: String) {
    guard let idx = index(of: machineId) else { return }
    targets[idx].moreOptionsExpanded.toggle()
    notifyChanged()
  }

  // MARK: - Selectors, Issues, Summary & Validation

  func capability(for target: AgentRoleTargetDraft) -> Capability? {
    Self.capability(for: target, in: capabilities)
  }

  func selectors(for target: AgentRoleTargetDraft) -> AgentRoleTargetSelectors {
    Self.selectors(for: target, capability: capability(for: target))
  }

  func issues(for target: AgentRoleTargetDraft) -> [AgentRoleRunConfigIssue] {
    Self.issues(for: target, capability: capability(for: target))
  }

  func mentionSlug(for target: AgentRoleTargetDraft) -> String {
    Self.mentionSlug(
      roleName: name,
      alias: target.alias,
      machineName: target.machineName,
      multiTarget: targets.count > 1
    )
  }

  func runConfigSummary(for target: AgentRoleTargetDraft) -> [String] {
    Self.runConfigSummary(
      modelId: target.modelId,
      modeId: target.modeId,
      configOptionValues: target.configOptionValues,
      capability: capability(for: target)
    )
  }

  func validationErrors() -> Set<AgentRoleValidationError> {
    var errors = Set<AgentRoleValidationError>()
    var taken = Set<String>()
    for role in accessibleRoles where role.id != id {
      taken.insert(Self.normalizeMentionSlug(role.name))
      for target in role.targets {
        if let alias = target.alias, !alias.isEmpty {
          let aliasSlug = Self.normalizeMentionSlug(alias)
          if !aliasSlug.isEmpty { taken.insert(aliasSlug) }
        }
      }
    }
    let slug = Self.normalizeMentionSlug(name)
    if slug.isEmpty {
      errors.insert(.nameRequired)
    } else if taken.contains(slug) {
      errors.insert(.nameTaken)
    }
    if targets.count > 1 {
      var own = Set<String>()
      if !slug.isEmpty { own.insert(slug) }
      for target in targets {
        let aliasSlug = Self.normalizeMentionSlug(target.alias)
        if aliasSlug.isEmpty { continue }
        if taken.contains(aliasSlug) || own.contains(aliasSlug) {
          errors.insert(.aliasTaken)
          break
        }
        own.insert(aliasSlug)
      }
    }
    if targets.isEmpty { errors.insert(.machineRequired) }
    if targets.contains(where: { $0.agentConfigId.isEmpty }) {
      errors.insert(.agentConfigRequired)
    }
    return errors
  }

  var isValid: Bool {
    validationErrors().isEmpty
  }

  func buildSaveTargets() -> [RuntimeContract.AgentRolesParamsSaveTargetsItem] {
    let multi = targets.count > 1
    return targets.map { target in
      let cleanOptions = target.configOptionValues.filter { !Self.isSensitiveOptionKey($0.key) }
      let jsonOptions: [String: RuntimeContract.JSONValue]? = cleanOptions.isEmpty
        ? nil
        : Dictionary(uniqueKeysWithValues: cleanOptions.map { key, value -> (String, RuntimeContract.JSONValue) in
          switch value {
          case .string(let text): return (key, .string(text))
          case .bool(let flag): return (key, .bool(flag))
          }
        })
      let hasRunConfig = !(target.modelId ?? "").isEmpty || !(target.modeId ?? "").isEmpty || jsonOptions != nil
      let runConfig = hasRunConfig
        ? RuntimeContract.AgentRolesParamsSaveTargetsItemRunConfig(
          modelId: target.modelId?.isEmpty == false ? target.modelId : nil,
          modeId: target.modeId?.isEmpty == false ? target.modeId : nil,
          configOptionValues: jsonOptions
        )
        : nil
      let cleanAlias = multi ? target.alias.trimmingCharacters(in: .whitespacesAndNewlines) : ""
      return RuntimeContract.AgentRolesParamsSaveTargetsItem(
        machineId: target.machineId,
        agentConfigId: target.agentConfigId,
        alias: cleanAlias.isEmpty ? nil : cleanAlias,
        runConfig: runConfig
      )
    }
  }

  func provisionalRole(userId: String) -> AgentRole {
    let multi = targets.count > 1
    let builtTargets = targets.map { target in
      let cleanOptions = target.configOptionValues.filter { !Self.isSensitiveOptionKey($0.key) }
      let jsonOptions: [String: RuntimeContract.JSONValue]? = cleanOptions.isEmpty
        ? nil
        : Dictionary(uniqueKeysWithValues: cleanOptions.map { key, value -> (String, RuntimeContract.JSONValue) in
          switch value {
          case .string(let text): return (key, .string(text))
          case .bool(let flag): return (key, .bool(flag))
          }
        })
      let hasRunConfig = !(target.modelId ?? "").isEmpty || !(target.modeId ?? "").isEmpty || jsonOptions != nil
      let runConfig = hasRunConfig
        ? RuntimeContract.AgentRoleItemTargetsItemRunConfig(
          modelId: target.modelId?.isEmpty == false ? target.modelId : nil,
          modeId: target.modeId?.isEmpty == false ? target.modeId : nil,
          configOptionValues: jsonOptions
        )
        : nil
      let cleanAlias = multi ? target.alias.trimmingCharacters(in: .whitespacesAndNewlines) : ""
      return AgentRoleTarget(
        machineId: target.machineId,
        agentConfigId: target.agentConfigId,
        alias: cleanAlias.isEmpty ? nil : cleanAlias,
        runConfig: runConfig,
        machineName: target.machineName,
        agentName: target.agentName,
        state: target.state
      )
    }
    return AgentRole(
      id: id,
      ownerUserId: base?.ownerUserId ?? userId,
      visibility: shareWithWorkspace ? .workspace : .private,
      name: name.trimmingCharacters(in: .whitespacesAndNewlines),
      description: description,
      promptPrefix: promptPrefix.trimmingCharacters(in: .whitespacesAndNewlines),
      emoji: emoji,
      revision: base?.revision ?? 0,
      updatedAt: LodyRelativeTime.now(),
      targets: builtTargets
    )
  }

  // MARK: - Static Pure Helpers (Testable without UI)

  static func decodeCapabilities(_ wire: [RuntimeContract.Capability]?) -> [Capability] {
    guard let wire, !wire.isEmpty,
          let data = try? JSONEncoder().encode(wire),
          let decoded = try? JSONDecoder().decode([Capability].self, from: data) else {
      return []
    }
    return decoded
  }

  static func decodeConfigValues(_ wire: [String: RuntimeContract.JSONValue]?) -> [String: ConfigValue] {
    guard let wire else { return [:] }
    var values: [String: ConfigValue] = [:]
    for (key, entry) in wire where !isSensitiveOptionKey(key) {
      switch entry {
      case .string(let text): values[key] = .string(text)
      case .bool(let flag): values[key] = .bool(flag)
      default: continue
      }
    }
    return values
  }

  private static func initialAgent(
    agents: [AgentRoleAgent],
    onlineMachineIds: Set<String>?,
    defaultMachineId: String?
  ) -> AgentRoleAgent? {
    if let defaultMachineId, let match = agents.first(where: { $0.machineId == defaultMachineId }) {
      return match
    }
    if let onlineMachineIds, let match = agents.first(where: { onlineMachineIds.contains($0.machineId) }) {
      return match
    }
    return agents.first
  }

  static func capability(for target: AgentRoleTargetDraft, in capabilities: [Capability]) -> Capability? {
    CreateLogic.capability(
      in: capabilities,
      machineId: target.machineId,
      configId: target.agentConfigId,
      cliType: target.cliType ?? "",
      agentType: target.agentType ?? ""
    )
  }

  static func isSensitiveOptionKey(_ key: String) -> Bool {
    let lower = key.lowercased()
    let patterns = [
      "api_key", "api-key", "apikey", "auth", "bearer", "credential",
      "password", "passwd", "secret", "token", "cookie", "session_id", "session-id", "sessionid", "private",
    ]
    if patterns.contains(where: { lower.contains($0) }) { return true }
    let tokens = lower.split { !$0.isLetter && !$0.isNumber }
    return tokens.contains("key")
  }

  static func normalizeMentionSlug(_ value: String) -> String {
    var trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    while trimmed.hasPrefix("@") { trimmed.removeFirst() }
    let noControl = String(trimmed.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
    let parts = noControl.split(whereSeparator: { $0.isWhitespace })
    let joined = parts.joined(separator: "-")
    var collapsed = ""
    var prevDash = false
    for ch in joined {
      if ch == "-" {
        if !prevDash { collapsed.append(ch) }
        prevDash = true
      } else {
        collapsed.append(ch)
        prevDash = false
      }
    }
    while collapsed.hasPrefix("-") { collapsed.removeFirst() }
    while collapsed.hasSuffix("-") { collapsed.removeLast() }
    return String(collapsed.prefix(40))
  }

  static func mentionSlug(roleName: String, alias: String, machineName: String, multiTarget: Bool) -> String {
    if !multiTarget {
      return normalizeMentionSlug(roleName)
    }
    let cleanAlias = alias.trimmingCharacters(in: .whitespacesAndNewlines)
    if !cleanAlias.isEmpty {
      let slug = normalizeMentionSlug(cleanAlias)
      if !slug.isEmpty { return slug }
    }
    let combined = normalizeMentionSlug("\(roleName.trimmingCharacters(in: .whitespacesAndNewlines)) \(machineName)")
    return combined.isEmpty ? normalizeMentionSlug(roleName) : combined
  }

  /// Seeds concrete defaults for unset fields (Web `applyAgentRoleRunConfigDefaults`),
  /// never overwriting an already-pinned value so incompatible pins stay visible.
  static func applyDefaults(to target: inout AgentRoleTargetDraft, capabilities: [Capability]) {
    guard let capability = capability(for: target, in: capabilities) else { return }
    let isAcpProbed = capability.cliType == "registry" || capability.cliType == "custom"
    let modelOpt = capability.configOptions?.first { $0.type == "select" && $0.category == "model" }

    // 1. Model default
    let currentModel: String?
    if isAcpProbed, let modelOpt {
      if case .string(let id)? = target.configOptionValues[modelOpt.id], !id.isEmpty {
        currentModel = id
      } else if let defaultId = Self.defaultModelId(for: capability) {
        target.configOptionValues[modelOpt.id] = .string(defaultId)
        currentModel = defaultId
      } else {
        currentModel = nil
      }
    } else if let existing = target.modelId, !existing.isEmpty {
      currentModel = existing
    } else if let defaultId = Self.defaultModelId(for: capability) {
      target.modelId = defaultId
      currentModel = defaultId
    } else {
      currentModel = nil
    }

    // 2. Mode / Permission default
    let choice = ModelChoice(
      modelId: target.modelId,
      effort: nil,
      modeId: target.modeId,
      configOptionValues: target.configOptionValues.isEmpty ? nil : target.configOptionValues
    )
    let resolved = CreateLogic.resolveRunConfig(capability, choice)
    if let perm = resolved.permission {
      if let configId = perm.configId {
        if target.configOptionValues[configId] == nil,
           let defaultVal = perm.value ?? perm.options.first?.id {
          target.configOptionValues[configId] = .string(defaultVal)
        }
      } else if (target.modeId ?? "").isEmpty,
                let defaultMode = perm.value ?? perm.options.first?.id {
        target.modeId = defaultMode
      }
    }

    // 3. Effort default (only when current model's options are known or model-independent)
    let effortOptionId = Self.effortOptionId(for: capability, modelId: currentModel)
    if let effortKey = effortOptionId, !resolved.efforts.isEmpty {
      let hasPinnedEffort = Self.effortAliasIds.contains { target.configOptionValues[$0] != nil }
        || target.configOptionValues[effortKey] != nil
      if !hasPinnedEffort, let defaultEffort = resolved.resolvedEffort ?? resolved.efforts.first?.id {
        target.configOptionValues[effortKey] = .string(defaultEffort)
      }
    }

    // 4. Plan / Fast / Extra dynamic options defaults
    if let plan = resolved.plan, target.configOptionValues[plan.id] == nil {
      let opt = Self.effectiveOptions(for: capability, modelId: currentModel).first { $0.id == plan.id }
      if opt?.type == "boolean" {
        target.configOptionValues[plan.id] = .bool(plan.enabled)
      } else {
        target.configOptionValues[plan.id] = .string(plan.enabled ? "plan" : "default")
      }
    }
    let fastAllowed = currentModel.flatMap { capability.fastModes?[$0] } != false
    if fastAllowed, let fast = resolved.fast, target.configOptionValues[fast.id] == nil {
      target.configOptionValues[fast.id] = .bool(fast.enabled)
    }
    for extra in resolved.extraDynamicOptions {
      guard !isSensitiveOptionKey(extra.option.id),
            (fastAllowed || !Self.fastOptionIds.contains(extra.option.id)),
            target.configOptionValues[extra.option.id] == nil else { continue }
      if let val = extra.value {
        target.configOptionValues[extra.option.id] = val
      } else if extra.option.type == "boolean" {
        target.configOptionValues[extra.option.id] = .bool(false)
      } else if let first = extra.option.options.first?.id {
        target.configOptionValues[extra.option.id] = .string(first)
      }
    }
  }

  static func selectors(for target: AgentRoleTargetDraft, capability: Capability?) -> AgentRoleTargetSelectors {
    guard let capability else {
      return AgentRoleTargetSelectors(
        capability: nil,
        capabilitiesUnavailable: true,
        models: [],
        selectedModelId: target.modelId,
        modelConfigOptionId: nil,
        efforts: [],
        selectedEffort: nil,
        effortConfigId: nil,
        permission: nil,
        fast: nil,
        plan: nil,
        extraOptions: []
      )
    }
    let isAcpProbed = capability.cliType == "registry" || capability.cliType == "custom"
    let modelOpt = capability.configOptions?.first { $0.type == "select" && $0.category == "model" }
    let modelConfigOptionId: String? = isAcpProbed ? modelOpt?.id : nil

    let selectedModelId: String?
    if let optId = modelConfigOptionId, case .string(let id)? = target.configOptionValues[optId], !id.isEmpty {
      selectedModelId = id
    } else if let id = target.modelId, !id.isEmpty {
      selectedModelId = id
    } else {
      selectedModelId = nil
    }

    let choice = ModelChoice(
      modelId: selectedModelId,
      effort: nil,
      modeId: target.modeId,
      configOptionValues: target.configOptionValues.isEmpty ? nil : target.configOptionValues
    )
    let resolved = CreateLogic.resolveRunConfig(capability, choice)
    let effective = effectiveOptions(for: capability, modelId: selectedModelId ?? resolved.resolvedModelId)

    let effortConfigId = Self.effortOptionId(for: capability, modelId: selectedModelId ?? resolved.resolvedModelId)
    let pinnedEffort: String? = {
      if let key = effortConfigId, case .string(let val)? = target.configOptionValues[key], !val.isEmpty {
        return val
      }
      for key in Self.effortAliasIds {
        if case .string(let val)? = target.configOptionValues[key], !val.isEmpty { return val }
      }
      return nil
    }()

    let permissionControl: AgentRoleTargetSelectors.PermissionControl? = resolved.permission.map { perm in
      let label: String
      if let cid = perm.configId, let opt = effective.first(where: { $0.id == cid }) {
        label = CreateModelOptions.configTitle(opt)
      } else {
        label = String(localized: "create.runConfig.mode", bundle: .lody)
      }
      let pinnedValue: String?
      if let cid = perm.configId {
        if case .string(let val)? = target.configOptionValues[cid] { pinnedValue = val }
        else { pinnedValue = nil }
      } else {
        pinnedValue = target.modeId
      }
      return AgentRoleTargetSelectors.PermissionControl(
        label: label,
        options: perm.options,
        selectedId: pinnedValue ?? perm.value,
        configId: perm.configId
      )
    }

    // Fast toggle or multi-tier speed select
    let activeModelForFast = selectedModelId ?? resolved.resolvedModelId
    let fastSupported = activeModelForFast.flatMap { capability.fastModes?[$0] } != false
    let fastControl: AgentRoleTargetSelectors.FastControl? = {
      if fastSupported, let fast = resolved.fast {
        let opt = effective.first { $0.id == fast.id }
        let label = opt.map(CreateModelOptions.configTitle) ?? String(localized: "create.runConfig.fast", bundle: .lody)
        let enabled: Bool
        if case .bool(let flag)? = target.configOptionValues[fast.id] {
          enabled = flag
        } else {
          enabled = fast.enabled
        }
        return AgentRoleTargetSelectors.FastControl(
          configId: fast.id,
          label: label,
          isToggle: true,
          options: [],
          enabled: enabled,
          selectedTier: nil
        )
      }
      if let speedSelect = effective.first(where: { Self.fastOptionIds.contains($0.id) && $0.type == "select" && !$0.options.isEmpty }) {
        let values = Set(speedSelect.options.map(\.id))
        let isOnOff = values.contains("on") && values.contains("off") && values.count == 2
        let pinnedStr: String?
        if case .string(let str)? = target.configOptionValues[speedSelect.id] { pinnedStr = str }
        else if case .string(let cur)? = speedSelect.currentValue { pinnedStr = cur }
        else { pinnedStr = speedSelect.options.first?.id }
        return AgentRoleTargetSelectors.FastControl(
          configId: speedSelect.id,
          label: CreateModelOptions.configTitle(speedSelect),
          isToggle: isOnOff,
          options: speedSelect.options,
          enabled: pinnedStr == "on",
          selectedTier: pinnedStr
        )
      }
      return nil
    }()

    let planControl: AgentRoleTargetSelectors.PlanControl? = resolved.plan.map { plan in
      let opt = effective.first { $0.id == plan.id }
      let isBool = opt?.type == "boolean"
      let enabled: Bool
      if let pinned = target.configOptionValues[plan.id] {
        enabled = pinned == .bool(true) || pinned == .string("plan")
      } else {
        enabled = plan.enabled
      }
      return AgentRoleTargetSelectors.PlanControl(
        configId: plan.id,
        label: String(localized: "create.runConfig.plan", bundle: .lody),
        isBoolean: isBool,
        enabled: enabled
      )
    }

    let fastId = fastControl?.configId
    let extraOptions: [AgentRoleTargetSelectors.ExtraOption] = resolved.extraDynamicOptions.compactMap { item in
      if isSensitiveOptionKey(item.option.id) { return nil }
      if !fastSupported, Self.fastOptionIds.contains(item.option.id) { return nil }
      if let fastId, item.option.id == fastId { return nil }
      let pinned = target.configOptionValues[item.option.id] ?? item.value
      return AgentRoleTargetSelectors.ExtraOption(option: item.option, value: pinned)
    }

    let hasAnyControl = !capability.models.isEmpty || !resolved.efforts.isEmpty
      || permissionControl != nil || fastControl != nil || planControl != nil || !extraOptions.isEmpty

    return AgentRoleTargetSelectors(
      capability: capability,
      capabilitiesUnavailable: !hasAnyControl,
      models: capability.models,
      selectedModelId: selectedModelId,
      modelConfigOptionId: modelConfigOptionId,
      efforts: resolved.efforts,
      selectedEffort: pinnedEffort ?? resolved.resolvedEffort,
      effortConfigId: effortConfigId,
      permission: permissionControl,
      fast: fastControl,
      plan: planControl,
      extraOptions: extraOptions
    )
  }

  /// Mirrors Web `findAgentRoleRunConfigIssues`.
  static func issues(for target: AgentRoleTargetDraft, capability: Capability?) -> [AgentRoleRunConfigIssue] {
    let hasSelection = !(target.modelId ?? "").isEmpty || !(target.modeId ?? "").isEmpty || !target.configOptionValues.isEmpty
    guard let capability else {
      return hasSelection ? [.capabilitiesUnknown] : []
    }
    let sel = selectors(for: target, capability: capability)
    if sel.capabilitiesUnavailable {
      return hasSelection ? [.capabilitiesUnknown] : []
    }

    var issues: [AgentRoleRunConfigIssue] = []
    if let modelId = target.modelId, !modelId.isEmpty,
       !sel.models.contains(where: { $0.id == modelId }) {
      issues.append(.modelUnsupported(modelId))
    }
    if let modeId = target.modeId, !modeId.isEmpty {
      let validMode = sel.permission?.options.contains(where: { $0.id == modeId }) ?? false
      if !validMode {
        issues.append(.modeUnsupported(modeId))
      }
    }

    let effective = effectiveOptions(for: capability, modelId: sel.selectedModelId)
    for (configId, value) in target.configOptionValues.sorted(by: { $0.key < $1.key }) {
      if configId == sel.modelConfigOptionId {
        if case .string(let modelVal) = value, !sel.models.contains(where: { $0.id == modelVal }) {
          issues.append(.modelUnsupported(modelVal))
        }
        continue
      }
      if configId == sel.effortConfigId {
        if case .string(let effortVal) = value {
          if sel.efforts.isEmpty {
            issues.append(.optionUnsupported(configId))
          } else if !sel.efforts.contains(where: { $0.id == effortVal }) {
            issues.append(.optionValueUnsupported(configId: configId, value: effortVal))
          }
        }
        continue
      }
      if let fast = sel.fast, configId == fast.configId {
        if fast.isToggle {
          if case .string(let str) = value, str != "on" && str != "off" && str != "fast" && str != "normal" {
            issues.append(.optionValueUnsupported(configId: configId, value: str))
          }
        } else if case .string(let str) = value, !fast.options.contains(where: { $0.id == str }) {
          issues.append(.optionValueUnsupported(configId: configId, value: str))
        }
        continue
      }
      if let plan = sel.plan, configId == plan.configId {
        if plan.isBoolean {
          if case .string(let str) = value {
            issues.append(.optionValueUnsupported(configId: configId, value: str))
          }
        } else if case .string(let str) = value, str != "plan" && str != "default" {
          issues.append(.optionValueUnsupported(configId: configId, value: str))
        }
        continue
      }
      if let perm = sel.permission, configId == perm.configId {
        if case .string(let str) = value, !perm.options.contains(where: { $0.id == str }) {
          issues.append(.optionValueUnsupported(configId: configId, value: str))
        }
        continue
      }
      guard let option = effective.first(where: { $0.id == configId }) else {
        issues.append(.optionUnsupported(configId))
        continue
      }
      switch (option.type, value) {
      case ("boolean", .bool):
        break
      case ("select", .string(let str)) where option.options.contains(where: { $0.id == str }):
        break
      case (_, .string(let str)):
        issues.append(.optionValueUnsupported(configId: configId, value: str))
      case (_, .bool(let flag)):
        issues.append(.optionValueUnsupported(configId: configId, value: String(flag)))
      }
    }
    return issues
  }

  /// Mirrors Web `buildAgentRoleRunConfigSummary`: model, reasoning effort, mode, then active options.
  static func runConfigSummary(
    modelId: String?,
    modeId: String?,
    configOptionValues: [String: ConfigValue],
    capability: Capability?
  ) -> [String] {
    var parts: [String] = []
    let effective = capability.map { effectiveOptions(for: $0, modelId: modelId) } ?? []
    let modelOpt = effective.first { $0.type == "select" && $0.category == "model" }
    let resolvedModelId: String?
    if let modelId, !modelId.isEmpty {
      resolvedModelId = modelId
    } else if let modelOpt, case .string(let id)? = configOptionValues[modelOpt.id], !id.isEmpty {
      resolvedModelId = id
    } else {
      resolvedModelId = nil
    }
    if let resolvedModelId {
      let label = capability?.models.first { $0.id == resolvedModelId }?.name ?? resolvedModelId
      parts.append(label)
    }

    let sorted = configOptionValues.sorted { $0.key < $1.key }
    let effortKeys = Set(Self.effortAliasIds + [capability?.reasoningEffortConfigId].compactMap { $0 })
    // Reasoning effort second
    for (key, value) in sorted where effortKeys.contains(key) {
      if case .string(let id) = value, !id.isEmpty, id.lowercased() != "default" {
        let opt = effective.first { $0.id == key }
        let label = opt?.options.first { $0.id == id }?.name ?? Self.formatEffortLabel(id)
        parts.append(label)
      }
    }
    // Mode third
    if let modeId, !modeId.isEmpty {
      let modes = capability?.legacyModes ?? capability?.modes ?? []
      let label = modes.first { $0.id == modeId }?.name ?? modeId
      parts.append(label)
    }
    // Remaining active options (skip model, effort, false booleans, "off" values)
    for (key, value) in sorted {
      if effortKeys.contains(key) || key == modelOpt?.id { continue }
      let opt = effective.first { $0.id == key }
      switch value {
      case .bool(let flag):
        if flag {
          let label = opt.map(CreateModelOptions.configTitle) ?? key
          parts.append(label)
        }
      case .string(let str):
        if str.isEmpty || str == "off" || str == "default" { continue }
        let label = opt.map { CreateModelOptions.configValueTitle($0, str) } ?? str
        parts.append(label)
      }
    }
    return parts
  }

  static func formatEffortLabel(_ id: String) -> String {
    if id == "xhigh" { return "X-High" }
    guard let first = id.first else { return id }
    return String(first).uppercased() + id.dropFirst()
  }

  /// Semantic SF Symbol for permission/mode rows (matching cross-platform permission face rules).
  static func permissionSymbol(for modeId: String?) -> (symbol: String, warning: Bool) {
    let lower = (modeId ?? "").lowercased()
    if CreateLogic.fullAccessModes.contains(where: { $0.lowercased() == lower }) {
      return ("exclamationmark.shield", true)
    }
    if lower.contains("read") { return ("eye", false) }
    if lower.contains("plan") { return ("map", false) }
    if lower.contains("edit") || lower.contains("write") { return ("pencil.line", false) }
    return ("shield", false)
  }

  private static func defaultModelId(for capability: Capability) -> String? {
    if let resolved = CreateLogic.resolvedModelId(capability, modelId: nil),
       capability.models.contains(where: { $0.id == resolved }) {
      return resolved
    }
    return capability.models.first?.id
  }

  private static func effortOptionId(for capability: Capability, modelId: String?) -> String? {
    if let explicit = capability.reasoningEffortConfigId, !explicit.isEmpty { return explicit }
    let opts = effectiveOptions(for: capability, modelId: modelId)
    if let thought = opts.first(where: CreateLogic.isThoughtLevel) { return thought.id }
    if capability.cliType == "builtin" {
      switch capability.agentType {
      case "codex": return "reasoning_effort"
      case "claude": return "effort"
      case "pi": return "thinking"
      default: break
      }
    }
    return "reasoning_effort"
  }

  private static func effectiveOptions(for capability: Capability, modelId: String?) -> [ConfigOption] {
    if let modelId, let observed = capability.modelConfigOptions?[modelId], !observed.isEmpty {
      let snapshot = capability.configOptions ?? []
      let byId = Dictionary(observed.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
      var composed: [ConfigOption] = []
      var used = Set<String>()
      for opt in snapshot {
        if opt.type == "select" && opt.category == "model" {
          composed.append(opt)
          continue
        }
        if let replacement = byId[opt.id] {
          composed.append(replacement)
          used.insert(opt.id)
        }
      }
      for opt in observed where !used.contains(opt.id) && !(opt.type == "select" && opt.category == "model") {
        composed.append(opt)
      }
      return composed
    }
    return capability.configOptions ?? []
  }
}
