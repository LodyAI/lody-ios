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

  var localizedMessage: String {
    switch self {
    case .capabilitiesUnknown:
      return AgentRoleSections.text("issue.capabilitiesUnknown")
    case .modelUnsupported(let value):
      return String(format: AgentRoleSections.text("issue.modelUnsupported"), value)
    case .modeUnsupported(let value):
      return String(format: AgentRoleSections.text("issue.modeUnsupported"), value)
    case .optionUnsupported(let key):
      return String(format: AgentRoleSections.text("issue.optionUnsupported"), key)
    case .optionValueUnsupported(let key, let value):
      return String(format: AgentRoleSections.text("issue.optionValueUnsupported"), key, value)
    }
  }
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

  init(
    agent: AgentRoleAgent,
    alias: String = "",
    modelId: String? = nil,
    modeId: String? = nil,
    configOptionValues: [String: ConfigValue] = [:]
  ) {
    self.init(
      machineId: agent.machineId,
      machineName: agent.machineName,
      agentConfigId: agent.id,
      agentName: agent.name,
      cliType: agent.cliType,
      agentType: agent.agentType,
      state: .configured,
      alias: alias,
      modelId: modelId,
      modeId: modeId,
      configOptionValues: configOptionValues
    )
  }

  /// Projection into `LodyCore`'s `ModelChoice` so `CreateLogic` and `CreateSessionContext`
  /// own all run-config resolution and Composer-sheet rendering directly.
  var modelChoice: ModelChoice {
    ModelChoice(
      modelId: modelId,
      effort: nil,
      modeId: modeId,
      configOptionValues: configOptionValues.isEmpty ? nil : configOptionValues
    )
  }
}

/// Authoring model and pure rules for Settings › Agent Roles (Web `lib/agent-role-form.ts`).
///
/// Invariants that types cannot enforce:
/// - ACP-probed (`registry`/`custom`) agents with a `category == "model"` config option store their
///   pinned model in `configOptionValues[modelOpt.id]` (with `modelId == nil`), matching Web.
/// - Reasoning effort is always stored in `configOptionValues[effortConfigId]` (never top-level),
///   clearing sibling effort aliases on write.
/// - Sensitive keys (`isSensitiveOptionKey`) are stripped on both decode and encode.
/// - Single-target Roles omit `alias` when encoded for save or provisional display.
@MainActor
final class AgentRoleDraft {
  private static let fastOptionIds = Set(CreateLogic.fastModeOptionIds)
  private static let effortAliasIds = CreateLogic.effortAliasIds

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

  private var observers: [UUID: () -> Void] = [:]

  init(
    role: AgentRole?,
    snapshot: AgentRoleSnapshot,
    defaultMachineId: String? = nil
  ) {
    self.id = role?.id ?? UUID().uuidString.lowercased()
    self.base = role
    self.agents = snapshot.agents
    self.capabilities = (snapshot.capabilities ?? []).map(Capability.init)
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
        let safeOptions = (target.runConfig?.configOptionValues ?? [:])
          .filter { !Self.isSensitiveOptionKey($0.key) }
          .compactMapValues(ConfigValue.init)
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
          configOptionValues: safeOptions
        )
      }
    } else if let agent = Self.initialAgent(
      agents: snapshot.agents,
      onlineMachineIds: snapshot.onlineMachineIds.map(Set.init),
      defaultMachineId: defaultMachineId
    ) {
      var initial = AgentRoleTargetDraft(agent: agent)
      Self.applyDefaults(to: &initial, capabilities: self.capabilities)
      self.targets = [initial]
    } else {
      self.targets = []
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
    for agent in agents where seen.insert(agent.machineId).inserted {
      list.append(MachineOption(
        id: agent.machineId,
        name: agent.machineName,
        online: onlineMachineIds?.contains(agent.machineId)
      ))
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

  func index(of machineId: String) -> Int? {
    targets.firstIndex { $0.machineId == machineId }
  }

  // MARK: - Target & Run-Config Mutations

  /// Adds a machine using Web's `suggestAgentRoleTarget`: matches the first configured target's
  /// agent type (preferring same name), copies its run config as authored so unsupported pins
  /// surface as warnings rather than disappearing, else picks the machine's first agent with defaults.
  func addMachine(_ machineId: String) {
    guard !targets.contains(where: { $0.machineId == machineId }) else { return }
    let machineAgents = agents(on: machineId)
    guard let fallback = machineAgents.first else { return }

    let source = targets.first { !$0.agentConfigId.isEmpty }
    let matched: AgentRoleAgent? = source.flatMap { src in
      let same = machineAgents.filter { candidate in
        if src.cliType == "custom" {
          return candidate.cliType == "custom" && candidate.name == src.agentName
        }
        return candidate.cliType == src.cliType && candidate.agentType == src.agentType
      }
      return same.first { $0.name == src.agentName } ?? same.first
    }

    var added: AgentRoleTargetDraft
    if let matched, let source {
      added = AgentRoleTargetDraft(
        agent: matched,
        modelId: source.modelId,
        modeId: source.modeId,
        configOptionValues: source.configOptionValues
      )
    } else {
      added = AgentRoleTargetDraft(agent: fallback)
    }
    Self.applyDefaults(to: &added, capabilities: capabilities)
    targets.append(added)
    notifyChanged()
  }

  func removeMachine(_ machineId: String) {
    guard targets.count > 1 else { return }
    targets.removeAll { $0.machineId == machineId }
    notifyChanged()
  }

  /// Switches a target's machine (when creating or re-pointing a single-target role).
  func switchMachine(from oldMachineId: String, to newMachineId: String) {
    guard oldMachineId != newMachineId,
          !targets.contains(where: { $0.machineId == newMachineId }),
          let idx = index(of: oldMachineId),
          let nextAgent = agents(on: newMachineId).first else { return }
    var next = AgentRoleTargetDraft(agent: nextAgent, alias: targets[idx].alias)
    Self.applyDefaults(to: &next, capabilities: capabilities)
    targets[idx] = next
    notifyChanged()
  }

  /// Switches the Agent Config on a target (clears prior model/mode/options and seeds new defaults).
  func selectAgent(_ agent: AgentRoleAgent, for machineId: String) {
    guard let idx = index(of: machineId) else { return }
    if targets[idx].agentConfigId == agent.id, targets[idx].machineId == agent.machineId { return }
    var updated = AgentRoleTargetDraft(agent: agent, alias: targets[idx].alias)
    Self.applyDefaults(to: &updated, capabilities: capabilities)
    targets[idx] = updated
    notifyChanged()
  }

  /// Unified typed run-config mutation delegating to `CreateLogic.applying` while preserving
  /// Role wire invariants (ACP model-in-options, effort-in-options, and model-switch defaults).
  func apply(_ mutation: RunConfigMutation, for machineId: String) {
    guard let idx = index(of: machineId) else { return }
    var target = targets[idx]
    let cap = capability(for: target)

    switch mutation {
    case .model(let rawModel):
      guard let modelId = rawModel, !modelId.isEmpty else { return }
      let next = CreateLogic.applying(.model(modelId), to: target.modelChoice, capability: cap).choice
      target.configOptionValues = next.configOptionValues ?? [:]
      if let cap, let modelOptId = Self.acpModelOptionId(for: cap) {
        target.configOptionValues[modelOptId] = .string(modelId)
        target.modelId = nil
      } else {
        target.modelId = modelId
      }
      if let cap, CreateLogic.effortsFor(cap, modelId: modelId).isEmpty {
        for key in Self.effortAliasIds { target.configOptionValues.removeValue(forKey: key) }
        if let explicit = cap.reasoningEffortConfigId { target.configOptionValues.removeValue(forKey: explicit) }
      }
      Self.applyDefaults(to: &target, capabilities: capabilities)

    case .effort(let rawEffort):
      guard let cap, let effort = rawEffort, !effort.isEmpty else { return }
      let modelId = CreateLogic.resolvedModelId(cap, target.modelChoice)
      let configId = Self.effortOptionId(for: cap, modelId: modelId)
      for key in Self.effortAliasIds where key != configId {
        target.configOptionValues.removeValue(forKey: key)
      }
      target.configOptionValues[configId] = .string(effort)

    case .permission(let value):
      let result = CreateLogic.applying(.permission(value), to: target.modelChoice, capability: cap)
      target.modeId = result.choice.modeId
      target.configOptionValues = result.choice.configOptionValues ?? [:]
      if result.touchedConfigId != nil, cap?.cliType == "registry" || cap?.cliType == "custom" {
        target.modeId = nil
      }

    case .plan, .fast, .configOption:
      let result = CreateLogic.applying(mutation, to: target.modelChoice, capability: cap)
      target.configOptionValues = result.choice.configOptionValues ?? [:]
    }

    targets[idx] = target
    notifyChanged()
  }

  func setAlias(_ alias: String, for machineId: String) {
    guard let idx = index(of: machineId) else { return }
    targets[idx].alias = alias
    notifyChanged()
  }

  // MARK: - Resolution, Issues & Validation

  func capability(for target: AgentRoleTargetDraft) -> Capability? {
    Self.capability(for: target, in: capabilities)
  }

  func resolvedState(for target: AgentRoleTargetDraft) -> (
    capability: Capability?,
    resolved: ResolvedRunConfig,
    capabilitiesUnavailable: Bool
  ) {
    let cap = capability(for: target)
    let resolved = CreateLogic.resolveRunConfig(cap, target.modelChoice)
    let hasControls = cap.map { Self.hasAnyRunConfigControl($0, resolved: resolved) } ?? false
    return (cap, resolved, !hasControls)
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

  private func externalTakenSlugs() -> Set<String> {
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
    return taken
  }

  /// Machine IDs whose custom alias collides with another Role's name/alias, this Role's name,
  /// or an earlier target's alias on this Role.
  func collidingAliasMachineIds() -> Set<String> {
    guard targets.count > 1 else { return [] }
    let external = externalTakenSlugs()
    let nameSlug = Self.normalizeMentionSlug(name)
    var seen = [String: [String]]()
    var colliding = Set<String>()
    for target in targets {
      let aliasSlug = Self.normalizeMentionSlug(target.alias)
      guard !aliasSlug.isEmpty else { continue }
      if external.contains(aliasSlug) || (!nameSlug.isEmpty && aliasSlug == nameSlug) {
        colliding.insert(target.machineId)
      }
      seen[aliasSlug, default: []].append(target.machineId)
    }
    for machineIds in seen.values where machineIds.count > 1 {
      colliding.formUnion(machineIds)
    }
    return colliding
  }

  func validationErrors() -> Set<AgentRoleValidationError> {
    var errors = Set<AgentRoleValidationError>()
    let external = externalTakenSlugs()
    let slug = Self.normalizeMentionSlug(name)
    if slug.isEmpty {
      errors.insert(.nameRequired)
    } else if external.contains(slug) {
      errors.insert(.nameTaken)
    }
    if !collidingAliasMachineIds().isEmpty {
      errors.insert(.aliasTaken)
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

  private func encodedRunConfig(for target: AgentRoleTargetDraft) -> RuntimeContract.AgentRoleRunConfig? {
    let cleanOptions = target.configOptionValues.filter { !Self.isSensitiveOptionKey($0.key) }
    let jsonOptions = cleanOptions.isEmpty ? nil : cleanOptions.mapValues(\.jsonValue)
    let modelId = target.modelId?.isEmpty == false ? target.modelId : nil
    let modeId = target.modeId?.isEmpty == false ? target.modeId : nil
    guard modelId != nil || modeId != nil || jsonOptions != nil else { return nil }
    return RuntimeContract.AgentRoleRunConfig(
      modelId: modelId,
      modeId: modeId,
      configOptionValues: jsonOptions
    )
  }

  private func normalizedAlias(for target: AgentRoleTargetDraft) -> String? {
    guard targets.count > 1 else { return nil }
    let clean = target.alias.trimmingCharacters(in: .whitespacesAndNewlines)
    return clean.isEmpty ? nil : clean
  }

  func buildSaveTargets() -> [RuntimeContract.AgentRoleTargetInput] {
    targets.map { target in
      RuntimeContract.AgentRoleTargetInput(
        machineId: target.machineId,
        agentConfigId: target.agentConfigId,
        alias: normalizedAlias(for: target),
        runConfig: encodedRunConfig(for: target)
      )
    }
  }

  func provisionalRole(userId: String) -> AgentRole {
    AgentRole(
      id: id,
      ownerUserId: base?.ownerUserId ?? userId,
      visibility: shareWithWorkspace ? .workspace : .private,
      name: name.trimmingCharacters(in: .whitespacesAndNewlines),
      description: description,
      promptPrefix: promptPrefix.trimmingCharacters(in: .whitespacesAndNewlines),
      emoji: emoji,
      revision: base?.revision ?? 0,
      updatedAt: LodyRelativeTime.now(),
      targets: targets.map { target in
        AgentRoleTarget(
          machineId: target.machineId,
          agentConfigId: target.agentConfigId,
          alias: normalizedAlias(for: target),
          runConfig: encodedRunConfig(for: target),
          machineName: target.machineName,
          agentName: target.agentName,
          state: target.state
        )
      }
    )
  }

  // MARK: - Static Pure Helpers (Testable without UI)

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

  private static func acpModelOptionId(for capability: Capability) -> String? {
    guard capability.cliType == "registry" || capability.cliType == "custom" else { return nil }
    return capability.configOptions?.first(where: { $0.type == "select" && $0.category == "model" })?.id
  }

  private static func hasAnyRunConfigControl(_ capability: Capability, resolved: ResolvedRunConfig) -> Bool {
    !capability.models.isEmpty || !resolved.efforts.isEmpty
      || resolved.permission != nil || resolved.fast != nil || resolved.plan != nil
      || !resolved.extraDynamicOptions.isEmpty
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
    let joined = noControl.split(whereSeparator: { $0.isWhitespace }).joined(separator: "-")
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

    // 1. Model default
    let currentModel: String?
    if let modelOptId = acpModelOptionId(for: capability) {
      if case .string(let id)? = target.configOptionValues[modelOptId], !id.isEmpty {
        currentModel = id
      } else if let defaultId = defaultModelId(for: capability) {
        target.configOptionValues[modelOptId] = .string(defaultId)
        currentModel = defaultId
      } else {
        currentModel = nil
      }
    } else if let existing = target.modelId, !existing.isEmpty {
      currentModel = existing
    } else if let defaultId = defaultModelId(for: capability) {
      target.modelId = defaultId
      currentModel = defaultId
    } else {
      currentModel = nil
    }

    let resolved = CreateLogic.resolveRunConfig(capability, target.modelChoice)
    let effective = CreateLogic.effectiveConfigOptions(capability, modelId: currentModel)

    // 2. Mode / Permission default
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

    // 3. Effort default
    if !resolved.efforts.isEmpty {
      let effortKey = effortOptionId(for: capability, modelId: currentModel)
      let hasPinnedEffort = effortAliasIds.contains { target.configOptionValues[$0] != nil }
        || target.configOptionValues[effortKey] != nil
      if !hasPinnedEffort, let defaultEffort = resolved.resolvedEffort ?? resolved.efforts.first?.id {
        target.configOptionValues[effortKey] = .string(defaultEffort)
      }
    }

    // 4. Plan / Fast / Extra dynamic options defaults
    if let plan = resolved.plan, target.configOptionValues[plan.id] == nil {
      let isBool = effective.first { $0.id == plan.id }?.type == "boolean"
      target.configOptionValues[plan.id] = isBool ? .bool(plan.enabled) : .string(plan.enabled ? "plan" : "default")
    }
    let fastAllowed = currentModel.flatMap { capability.fastModes?[$0] } != false
    if fastAllowed, let fast = resolved.fast, target.configOptionValues[fast.id] == nil {
      target.configOptionValues[fast.id] = .bool(fast.enabled)
    }
    for extra in resolved.extraDynamicOptions {
      guard !isSensitiveOptionKey(extra.option.id),
            (fastAllowed || !fastOptionIds.contains(extra.option.id)),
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

  /// Mirrors Web `findAgentRoleRunConfigIssues`.
  static func issues(for target: AgentRoleTargetDraft, capability: Capability?) -> [AgentRoleRunConfigIssue] {
    let hasSelection = !(target.modelId ?? "").isEmpty || !(target.modeId ?? "").isEmpty || !target.configOptionValues.isEmpty
    guard let capability else {
      return hasSelection ? [.capabilitiesUnknown] : []
    }
    let resolved = CreateLogic.resolveRunConfig(capability, target.modelChoice)
    if !hasAnyRunConfigControl(capability, resolved: resolved) {
      return hasSelection ? [.capabilitiesUnknown] : []
    }

    var found: [AgentRoleRunConfigIssue] = []
    if let modelId = target.modelId, !modelId.isEmpty,
       !capability.models.contains(where: { $0.id == modelId }) {
      found.append(.modelUnsupported(modelId))
    }
    if let modeId = target.modeId, !modeId.isEmpty {
      let validMode = resolved.permission?.options.contains(where: { $0.id == modeId }) ?? false
      if !validMode { found.append(.modeUnsupported(modeId)) }
    }

    let modelOptId = acpModelOptionId(for: capability)
    let activeModel = resolved.chosenModelId ?? resolved.resolvedModelId
    let effortKey = effortOptionId(for: capability, modelId: activeModel)
    let effective = CreateLogic.effectiveConfigOptions(capability, modelId: activeModel)
    let fastAllowed = activeModel.flatMap { capability.fastModes?[$0] } != false

    for (configId, value) in target.configOptionValues.sorted(by: { $0.key < $1.key }) {
      if configId == modelOptId {
        if case .string(let modelVal) = value, !capability.models.contains(where: { $0.id == modelVal }) {
          found.append(.modelUnsupported(modelVal))
        }
        continue
      }
      if configId == effortKey {
        if case .string(let effortVal) = value {
          if resolved.efforts.isEmpty {
            found.append(.optionUnsupported(configId))
          } else if !resolved.efforts.contains(where: { $0.id == effortVal }) {
            found.append(.optionValueUnsupported(configId: configId, value: effortVal))
          }
        }
        continue
      }
      if fastOptionIds.contains(configId) && !fastAllowed {
        found.append(.optionUnsupported(configId))
        continue
      }
      if let plan = resolved.plan, configId == plan.id {
        let isBool = effective.first { $0.id == plan.id }?.type == "boolean"
        if isBool {
          if case .string(let str) = value { found.append(.optionValueUnsupported(configId: configId, value: str)) }
        } else if case .string(let str) = value, str != "plan" && str != "default" {
          found.append(.optionValueUnsupported(configId: configId, value: str))
        }
        continue
      }
      if let perm = resolved.permission, configId == perm.configId {
        if case .string(let str) = value, !perm.options.contains(where: { $0.id == str }) {
          found.append(.optionValueUnsupported(configId: configId, value: str))
        }
        continue
      }
      guard let option = effective.first(where: { $0.id == configId }) else {
        found.append(.optionUnsupported(configId))
        continue
      }
      switch (option.type, value) {
      case ("boolean", .bool):
        break
      case ("select", .string(let str)) where option.options.contains(where: { $0.id == str }):
        break
      case (_, .string(let str)):
        found.append(.optionValueUnsupported(configId: configId, value: str))
      case (_, .bool(let flag)):
        found.append(.optionValueUnsupported(configId: configId, value: String(flag)))
      }
    }
    return found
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

  private static func effortOptionId(for capability: Capability, modelId: String?) -> String {
    if let explicit = capability.reasoningEffortConfigId, !explicit.isEmpty { return explicit }
    let opts = CreateLogic.effectiveConfigOptions(capability, modelId: modelId)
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
}
