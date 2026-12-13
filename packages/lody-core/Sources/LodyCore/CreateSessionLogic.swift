import Foundation

/// Deep read projection of a conversation's or draft's effective run configuration.
///
/// Computed in a single pass over `capability` + `choice` so UI surfaces (composer chip,
/// run-config sheet, model picker) never recompute per-model option resolution or drift.
public struct ResolvedRunConfig: Equatable, Sendable {
  public struct PermissionState: Equatable, Sendable {
    public let options: [CapabilityChoice]
    public let value: String?
    public let configId: String?

    public init(options: [CapabilityChoice], value: String?, configId: String?) {
      self.options = options
      self.value = value
      self.configId = configId
    }
  }

  public struct ToggleState: Equatable, Sendable {
    public let id: String
    public let enabled: Bool

    public init(id: String, enabled: Bool) {
      self.id = id
      self.enabled = enabled
    }
  }

  public struct DynamicOption: Equatable, Sendable {
    public let option: ConfigOption
    public let value: ConfigValue?

    public init(option: ConfigOption, value: ConfigValue?) {
      self.option = option
      self.value = value
    }
  }

  public let chosenModelId: String?
  public let resolvedModelId: String?
  /// Model ID that should show a checkmark in `capability.models` (never falls back to `models.first`).
  public let selectedModelOptionId: String?
  public let chosenEffort: String?
  /// Effective effort ID (explicit choice -> `sessionDefaults` -> model's own `currentValue` -> `nil`).
  /// Provider-supported `"default"` values (e.g. Claude) are preserved when present in `efforts`.
  public let resolvedEffort: String?
  /// Display-ready effort choices (`name` already resolved from the model's thought-level option).
  public let efforts: [CapabilityChoice]
  public let permission: PermissionState?
  public let plan: ToggleState?
  public let fast: ToggleState?
  /// Dynamic ACP options not already owned by Model, Effort, Mode/Permission, Plan, or Fast.
  public let extraDynamicOptions: [DynamicOption]

  public var resolvedEffortName: String? {
    guard let resolvedEffort else { return nil }
    return efforts.first(where: { $0.id == resolvedEffort })?.name ?? resolvedEffort
  }
}

/// Typed single-field mutation for run configuration controls.
public enum RunConfigMutation: Equatable, Sendable {
  case model(String?)
  /// `nil` explicitly clears reasoning effort (e.g. switching to a model that does not support it).
  case effort(String?)
  case permission(String)
  case plan(Bool)
  case fast(Bool)
  case configOption(id: String, value: ConfigValue)
}

public struct RunConfigEditResult: Equatable, Sendable {
  public let choice: ModelChoice
  /// True when switching models invalidated and cleared the previously active effort.
  public let clearedEffort: Bool
  /// The config option ID written by `.permission`, `.plan`, `.fast`, or `.configOption`, if any.
  public let touchedConfigId: String?
}

public enum CreateLogic {
  public static let chatTarget = "chat"
  public static let fullAccessModes = ["agent-full-access", "danger-full-access", "bypassPermissions", "yolo", "always-approve"]
  public static let builtinDefaultModeIds: [String: String] = [
    "antigravity": "default",
    "kimi": "auto",
    "grok": "default",
    "claude": "auto",
    "codex": "agent-auto-review",
    "deepseek": "workspace-write",
  ]

  public static let effortAliasIds = ["reasoning_effort", "effort", "thought_level", "thinking"]
  public static let fastModeOptionIds = ["fast-mode", "fast"]
  private static let modelScopedSessionDefaultIds: Set<String> = Set(effortAliasIds + fastModeOptionIds)

  public static func builtinDefaultModeId(cliType: String?, agentType: String?) -> String? {
    guard cliType == "builtin", let agentType else { return nil }
    return builtinDefaultModeIds[agentType]
  }

  public static func isThoughtLevel(_ option: ConfigOption) -> Bool {
    option.type == "select" && (option.category == "thought_level" || option.id == "reasoning_effort" || option.id == "thought_level")
  }

  public static func isPermissionOption(_ option: ConfigOption) -> Bool {
    option.category == "_permission" || option.id == "permission_mode"
  }

  private static func isModelOption(_ option: ConfigOption) -> Bool {
    option.type == "select" && option.category == "model"
  }

  private static func modelOption(in options: [ConfigOption]?) -> ConfigOption? {
    options?.first(where: isModelOption)
  }

  private static func thoughtOptionIds(for capability: Capability?, options: [ConfigOption]) -> [String] {
    var ids: [String] = []
    if let id = capability?.reasoningEffortConfigId, !id.isEmpty { ids.append(id) }
    if let id = options.first(where: isThoughtLevel)?.id, !ids.contains(id) { ids.append(id) }
    for alias in effortAliasIds where !ids.contains(alias) { ids.append(alias) }
    return ids
  }

  /// Matches upstream `resolveSessionDefaultConfigOptionValues`: session-wide defaults apply to
  /// every model; flat model-scoped keys apply ONLY when `targetModelId` matches `defaults.modelId`;
  /// per-model `modelConfigOptionValues[targetModelId]` overlays on top.
  private static func sessionDefaultValues(_ defaults: AgentSessionDefaults?, targetModelId: String?) -> [String: ConfigValue] {
    guard let defaults else { return [:] }
    let raw = defaults.configOptionValues ?? [:]
    var defaultsModelId = defaults.modelId
    if defaultsModelId == nil, case .string(let id)? = raw["model"], !id.isEmpty {
      defaultsModelId = id
    }
    let matchesDefaultsModel = defaultsModelId == nil || targetModelId == nil || targetModelId == defaultsModelId
    var resolved: [String: ConfigValue] = [:]
    for (id, value) in raw {
      if !matchesDefaultsModel && modelScopedSessionDefaultIds.contains(id) { continue }
      resolved[id] = value
    }
    if let targetModelId, let perModel = defaults.modelConfigOptionValues?[targetModelId] {
      for (id, value) in perModel { resolved[id] = value }
    }
    return resolved
  }

  /// Composes the model's own config options when observed on desktop, matching upstream
  /// `resolveAcpConfigOptionsForModel`.
  ///
  /// Invariant: `describesModel` is `false` when falling back to a different probed model's
  /// snapshot. Callers may read option shape/choices, but must NEVER borrow `option.currentValue`
  /// as a fake default for `modelId` (e.g. probed `mini`'s `"low"` leaking onto `gpt-5`).
  private static func resolvedConfigOptions(_ capability: Capability?, modelId: String?) -> (options: [ConfigOption], describesModel: Bool) {
    let snapshot = capability?.configOptions ?? []
    var snapshotModelId: String?
    if case .string(let current)? = modelOption(in: snapshot)?.currentValue, !current.isEmpty {
      snapshotModelId = current
    }
    guard let modelId, !modelId.isEmpty else {
      return (snapshot, true)
    }
    if snapshotModelId == nil || modelId == snapshotModelId {
      return (snapshot, true)
    }
    guard let observed = capability?.modelConfigOptions?[modelId] else {
      return (snapshot, false)
    }
    let observedById = Dictionary(observed.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    var composed: [ConfigOption] = []
    var used = Set<String>()
    for option in snapshot {
      if isModelOption(option) {
        composed.append(option)
        continue
      }
      if let replacement = observedById[option.id] {
        composed.append(replacement)
        used.insert(option.id)
      }
    }
    for option in observed where !used.contains(option.id) && !isModelOption(option) {
      composed.append(option)
    }
    return (composed, true)
  }

  public static func effectiveConfigOptions(_ capability: Capability?, modelId: String? = nil) -> [ConfigOption] {
    resolvedConfigOptions(capability, modelId: modelId).options
  }

  private static func validConfigValue(_ option: ConfigOption, _ value: ConfigValue?) -> Bool {
    switch value {
    case .bool: option.type == "boolean"
    case .string(let id): option.type != "boolean" && option.options.contains { $0.id == id }
    case nil: false
    }
  }

  private static func isAcceptableModelValue(_ id: String, in capability: Capability?) -> Bool {
    guard !id.isEmpty else { return false }
    if id.lowercased() != "default" { return true }
    return capability?.models.contains(where: { $0.id == id }) == true
  }

  private static func resolvedConfigValue(
    option: ConfigOption,
    choice: ModelChoice,
    defaults: [String: ConfigValue],
    describesModel: Bool
  ) -> ConfigValue? {
    if let selected = choice.configOptionValues?[option.id] {
      switch selected {
      case .bool:
        if option.type == "boolean" { return selected }
      case .string(let text):
        if option.type != "boolean" && !text.isEmpty { return selected }
      }
    }
    if let defaultValue = defaults[option.id], validConfigValue(option, defaultValue) {
      return defaultValue
    }
    if describesModel, let current = option.currentValue, validConfigValue(option, current) {
      return current
    }
    return nil
  }

  // MARK: - Single-pass run configuration resolution

  /// Computes every effective display value and option list for `capability` + `choice` in one pass.
  ///
  /// Precedence for every field (display-only; inherited values never become turn overrides):
  /// 1. Explicit `choice` value (persisted from the session or edited by the user)
  /// 2. Provider `sessionDefaults` (model-scoped for effort/fast, overlays `modelConfigOptionValues`)
  /// 3. Target model's own `configOption.currentValue` (ONLY when `describesModel == true`)
  /// 4. `nil` (never falls back to `options.first` and never invents an artificial `"default"` value)
  public static func resolveRunConfig(_ capability: Capability?, _ choice: ModelChoice) -> ResolvedRunConfig {
    let chosenModel = chosenModelId(capability, choice)
    let resolvedModel = resolvedModelId(capability, modelId: chosenModel)
    let selectedModel: String?
    if let chosenModel {
      selectedModel = chosenModel
    } else if let resolvedModel, capability?.models.contains(where: { $0.id == resolvedModel }) == true {
      selectedModel = resolvedModel
    } else {
      selectedModel = nil
    }

    let resolvedOptions = resolvedConfigOptions(capability, modelId: resolvedModel)
    let options = resolvedOptions.options
    let describesModel = resolvedOptions.describesModel
    let defaults = sessionDefaultValues(capability?.sessionDefaults, targetModelId: resolvedModel)

    let thoughtOption = options.first(where: isThoughtLevel)
    let effortIds: [String]
    if let resolvedModel, let perModel = capability?.reasoningEfforts[resolvedModel] {
      effortIds = perModel
    } else {
      effortIds = thoughtOption?.options.map(\.id) ?? []
    }
    let effortNamesById = Dictionary(
      (thoughtOption?.options ?? []).map { ($0.id, $0.name) },
      uniquingKeysWith: { first, _ in first }
    )
    let efforts = effortIds.map { id in
      CapabilityChoice(id: id, name: effortNamesById[id] ?? id)
    }

    let chosenEff = chosenEffort(capability, choice, resolvedOptions: options)
    let resolvedEff = resolveEffort(
      capability: capability,
      chosenEffort: chosenEff,
      efforts: effortIds,
      thoughtOption: thoughtOption,
      options: options,
      defaults: defaults,
      describesModel: describesModel
    )

    let permission = resolvePermission(
      capability: capability,
      choice: choice,
      options: options,
      defaults: defaults,
      describesModel: describesModel
    )
    let plan = resolvePlan(choice: choice, options: options, defaults: defaults, describesModel: describesModel)
    let fast = resolveFast(
      capability: capability,
      choice: choice,
      resolvedModel: resolvedModel,
      options: options,
      defaults: defaults,
      describesModel: describesModel
    )

    let extraDynamic: [ResolvedRunConfig.DynamicOption] = options.compactMap { option in
      if isModelOption(option) || isThoughtLevel(option) { return nil }
      if let permissionId = permission?.configId, option.id == permissionId { return nil }
      if permission != nil && permission?.configId == nil
        && option.type == "select" && option.category == "mode" && option.id != "interaction_mode" {
        return nil
      }
      if let planId = plan?.id, option.id == planId { return nil }
      if let fastId = fast?.id, option.id == fastId { return nil }
      if fast == nil, let resolvedModel, capability?.fastModes?[resolvedModel] == false, fastModeOptionIds.contains(option.id) { return nil }
      if option.type == "select" && option.options.isEmpty { return nil }
      let value = resolvedConfigValue(option: option, choice: choice, defaults: defaults, describesModel: describesModel)
      return ResolvedRunConfig.DynamicOption(option: option, value: value)
    }

    return ResolvedRunConfig(
      chosenModelId: chosenModel,
      resolvedModelId: resolvedModel,
      selectedModelOptionId: selectedModel,
      chosenEffort: chosenEff,
      resolvedEffort: resolvedEff,
      efforts: efforts,
      permission: permission,
      plan: plan,
      fast: fast,
      extraDynamicOptions: extraDynamic
    )
  }

  private static func resolveEffort(
    capability: Capability?,
    chosenEffort: String?,
    efforts: [String],
    thoughtOption: ConfigOption?,
    options: [ConfigOption],
    defaults: [String: ConfigValue],
    describesModel: Bool
  ) -> String? {
    if let chosenEffort, chosenEffort.lowercased() != "default" || efforts.contains(chosenEffort) {
      return chosenEffort
    }
    for key in thoughtOptionIds(for: capability, options: options) {
      if case .string(let value)? = defaults[key], !value.isEmpty, efforts.contains(value) {
        return value
      }
    }
    guard describesModel,
          case .string(let current)? = thoughtOption?.currentValue,
          !current.isEmpty,
          efforts.contains(current) else { return nil }
    return current
  }

  private static func resolveFast(
    capability: Capability?,
    choice: ModelChoice,
    resolvedModel: String?,
    options: [ConfigOption],
    defaults: [String: ConfigValue],
    describesModel: Bool
  ) -> ResolvedRunConfig.ToggleState? {
    if let resolvedModel, capability?.fastModes?[resolvedModel] == false { return nil }
    guard let option = options.first(where: { fastModeOptionIds.contains($0.id) && $0.type == "boolean" }) else { return nil }
    let fallback = describesModel ? option.currentValue : nil
    let value = choice.configOptionValues?[option.id] ?? defaults[option.id] ?? fallback
    return ResolvedRunConfig.ToggleState(id: option.id, enabled: value == .bool(true))
  }

  private static func resolvePlan(
    choice: ModelChoice,
    options: [ConfigOption],
    defaults: [String: ConfigValue],
    describesModel: Bool
  ) -> ResolvedRunConfig.ToggleState? {
    guard let option = options.first(where: { option in
      (option.id == "plan_mode" && option.type == "boolean")
        || ((option.id == "collaboration_mode" || option.category == "collaboration_mode") && option.type == "select"
          && option.options.contains { $0.id == "plan" })
    }) else { return nil }
    let fallback = describesModel ? option.currentValue : nil
    let value = choice.configOptionValues?[option.id] ?? defaults[option.id] ?? fallback
    return ResolvedRunConfig.ToggleState(id: option.id, enabled: value == .bool(true) || value == .string("plan"))
  }

  private static func resolvePermission(
    capability: Capability?,
    choice: ModelChoice,
    options: [ConfigOption],
    defaults: [String: ConfigValue],
    describesModel: Bool
  ) -> ResolvedRunConfig.PermissionState? {
    let selectors = options.filter { $0.type == "select" }
    let explicitOption = selectors.first(where: isPermissionOption)
    let modeOption = selectors.first { $0.category == "mode" && $0.id != "interaction_mode" && !isThoughtLevel($0) }
    let builtinDefault = builtinDefaultModeId(cliType: capability?.cliType, agentType: capability?.agentType)
    if explicitOption == nil, let modes = capability?.legacyModes ?? capability?.modes, !modes.isEmpty {
      func validMode(_ candidate: String?) -> String? {
        guard let candidate, modes.contains(where: { $0.id == candidate }) else { return nil }
        return candidate
      }
      var modeFromConfig: String?
      if let modeOption, case .string(let id)? = choice.configOptionValues?[modeOption.id] {
        modeFromConfig = validMode(id)
      }
      var modeFromDefaults = validMode(capability?.sessionDefaults?.modeId)
      if modeFromDefaults == nil, let modeOption, case .string(let id)? = defaults[modeOption.id] {
        modeFromDefaults = validMode(id)
      }
      var modeFromCurrent: String?
      if describesModel, let modeOption, case .string(let id)? = modeOption.currentValue {
        modeFromCurrent = validMode(id)
      }
      let resolved = validMode(choice.modeId) ?? modeFromConfig ?? modeFromDefaults ?? validMode(builtinDefault) ?? modeFromCurrent
      return ResolvedRunConfig.PermissionState(options: modes, value: resolved, configId: nil)
    }
    guard let option = explicitOption ?? modeOption, !option.options.isEmpty else { return nil }
    let selected = choice.configOptionValues?[option.id]
    var current: ConfigValue?
    if validConfigValue(option, selected) {
      current = selected
    } else if explicitOption == nil, let modeId = choice.modeId, validConfigValue(option, .string(modeId)) {
      current = .string(modeId)
    } else if let defaultValue = defaults[option.id], validConfigValue(option, defaultValue) {
      current = defaultValue
    } else if explicitOption == nil, let defaultMode = capability?.sessionDefaults?.modeId, validConfigValue(option, .string(defaultMode)) {
      current = .string(defaultMode)
    } else if let builtinDefault, validConfigValue(option, .string(builtinDefault)) {
      current = .string(builtinDefault)
    } else if describesModel, validConfigValue(option, option.currentValue) {
      current = option.currentValue
    }
    var value: String?
    if case .string(let id) = current { value = id }
    return ResolvedRunConfig.PermissionState(options: option.options, value: value, configId: option.id)
  }

  // MARK: - Focused read accessors (backed by the same core logic)

  public static func extraConfigOptions(_ capability: Capability?, modelId: String? = nil) -> [ConfigOption] {
    resolvedConfigOptions(capability, modelId: modelId).options.filter { option in
      !(option.type == "select" && ["model", "mode"].contains(option.category ?? "")) && !isThoughtLevel(option)
    }
  }

  public static func resolvedConfigValue(_ capability: Capability?, _ choice: ModelChoice, option: ConfigOption) -> ConfigValue? {
    let targetModel = resolvedModelId(capability, choice)
    let defaults = sessionDefaultValues(capability?.sessionDefaults, targetModelId: targetModel)
    let describesModel = resolvedConfigOptions(capability, modelId: targetModel).describesModel
    return resolvedConfigValue(option: option, choice: choice, defaults: defaults, describesModel: describesModel)
  }

  public static func effortsFor(_ capability: Capability?, modelId: String? = nil) -> [String] {
    let model = modelId ?? resolvedModelId(capability)
    if let model, let efforts = capability?.reasoningEfforts[model] { return efforts }
    return resolvedConfigOptions(capability, modelId: model).options.first(where: isThoughtLevel)?.options.map(\.id) ?? []
  }

  public static func chosenModelId(_ capability: Capability?, _ choice: ModelChoice) -> String? {
    if let modelId = choice.modelId, !modelId.isEmpty { return modelId }
    if let option = modelOption(in: capability?.configOptions),
       case .string(let id)? = choice.configOptionValues?[option.id], !id.isEmpty {
      return id
    }
    if capability == nil, case .string(let id)? = choice.configOptionValues?["model"], !id.isEmpty {
      return id
    }
    return nil
  }

  public static func chosenEffort(_ capability: Capability?, _ choice: ModelChoice) -> String? {
    let modelId = chosenModelId(capability, choice)
    let options = resolvedConfigOptions(capability, modelId: modelId).options
    return chosenEffort(capability, choice, resolvedOptions: options)
  }

  private static func chosenEffort(_ capability: Capability?, _ choice: ModelChoice, resolvedOptions: [ConfigOption]) -> String? {
    if let effort = choice.effort, !effort.isEmpty { return effort }
    var explicitIds: [String] = []
    if let id = capability?.reasoningEffortConfigId, !id.isEmpty { explicitIds.append(id) }
    if let id = resolvedOptions.first(where: isThoughtLevel)?.id, !explicitIds.contains(id) {
      explicitIds.append(id)
    }
    for id in explicitIds {
      if case .string(let effort)? = choice.configOptionValues?[id], !effort.isEmpty { return effort }
    }
    for key in ["reasoning_effort", "effort", "thought_level"] {
      if case .string(let effort)? = choice.configOptionValues?[key], !effort.isEmpty { return effort }
    }
    if explicitIds.isEmpty, capability == nil || capability?.agentType == "pi",
       case .string(let effort)? = choice.configOptionValues?["thinking"], !effort.isEmpty {
      return effort
    }
    return nil
  }

  // Display-only: an inherited Agent value must never be persisted or sent as an override.
  public static func resolvedModelId(_ capability: Capability?, modelId: String? = nil) -> String? {
    if let modelId, isAcceptableModelValue(modelId, in: capability) { return modelId }
    if let defaultModel = capability?.sessionDefaults?.modelId, isAcceptableModelValue(defaultModel, in: capability) {
      return defaultModel
    }
    if case .string(let defaultModel)? = capability?.sessionDefaults?.configOptionValues?["model"],
       isAcceptableModelValue(defaultModel, in: capability) {
      return defaultModel
    }
    if case .string(let current)? = modelOption(in: capability?.configOptions)?.currentValue,
       isAcceptableModelValue(current, in: capability) { return current }
    return nil
  }

  public static func resolvedModelId(_ capability: Capability?, _ choice: ModelChoice) -> String? {
    resolvedModelId(capability, modelId: chosenModelId(capability, choice))
  }

  public static func resolvedEffort(_ capability: Capability?, _ choice: ModelChoice) -> String? {
    resolveRunConfig(capability, choice).resolvedEffort
  }

  public static func effortOptionName(_ capability: Capability?, modelId: String?, effort: String) -> String? {
    resolvedConfigOptions(capability, modelId: modelId).options
      .first(where: isThoughtLevel)?
      .options.first(where: { $0.id == effort })?.name
  }

  public static func fastMode(_ capability: Capability?, _ choice: ModelChoice) -> (id: String, enabled: Bool)? {
    resolveRunConfig(capability, choice).fast.map { ($0.id, $0.enabled) }
  }

  public static func planMode(_ capability: Capability?, _ choice: ModelChoice) -> (id: String, enabled: Bool)? {
    resolveRunConfig(capability, choice).plan.map { ($0.id, $0.enabled) }
  }

  public static func permissionMode(_ capability: Capability?, _ choice: ModelChoice)
    -> (options: [CapabilityChoice], value: String?, configId: String?)?
  {
    resolveRunConfig(capability, choice).permission.map { ($0.options, $0.value, $0.configId) }
  }

  // MARK: - Typed mutations & late-sync merging

  public static func withConfigOption(_ choice: ModelChoice, id: String, value: ConfigValue) -> ModelChoice {
    var next = choice
    next.configOptionValues = (choice.configOptionValues ?? [:]).merging([id: value]) { $1 }
    return next
  }

  public static func withFastMode(_ capability: Capability?, _ choice: ModelChoice, enabled: Bool) -> ModelChoice {
    guard let mode = fastMode(capability, choice) else { return choice }
    return withConfigOption(choice, id: mode.id, value: .bool(enabled))
  }

  public static func withPlanMode(_ capability: Capability?, _ choice: ModelChoice, enabled: Bool) -> ModelChoice {
    let model = resolvedModelId(capability, choice)
    guard let mode = planMode(capability, choice),
          let option = resolvedConfigOptions(capability, modelId: model).options.first(where: { $0.id == mode.id })
    else { return choice }
    let value: ConfigValue = option.type == "boolean" ? .bool(enabled) : .string(enabled ? "plan" : "default")
    return withConfigOption(choice, id: mode.id, value: value)
  }

  public static func withPermissionMode(_ capability: Capability?, _ choice: ModelChoice, value: String) -> ModelChoice {
    guard let permission = permissionMode(capability, choice),
          permission.options.contains(where: { $0.id == value }) else { return choice }
    if let id = permission.configId {
      return withConfigOption(choice, id: id, value: .string(value))
    }
    var next = choice
    next.modeId = value
    return next
  }

  /// Applies a single typed run-config mutation cleanly.
  ///
  /// When switching models:
  /// - Strips stale `model` config keys and unsupported `fast`/`fast-mode` keys.
  /// - Preserves the current effort if valid for the new model; clears it (returning
  ///   `clearedEffort: true`) when the new model does not support that effort.
  public static func applying(
    _ mutation: RunConfigMutation,
    to choice: ModelChoice,
    capability: Capability?
  ) -> RunConfigEditResult {
    switch mutation {
    case .permission(let value):
      let permission = permissionMode(capability, choice)
      let next = withPermissionMode(capability, choice, value: value)
      return RunConfigEditResult(choice: next, clearedEffort: false, touchedConfigId: permission?.configId)
    case .plan(let enabled):
      let mode = planMode(capability, choice)
      let next = withPlanMode(capability, choice, enabled: enabled)
      return RunConfigEditResult(choice: next, clearedEffort: false, touchedConfigId: mode?.id)
    case .fast(let enabled):
      let mode = fastMode(capability, choice)
      let next = withFastMode(capability, choice, enabled: enabled)
      return RunConfigEditResult(choice: next, clearedEffort: false, touchedConfigId: mode?.id)
    case .configOption(let id, let value):
      return RunConfigEditResult(choice: withConfigOption(choice, id: id, value: value), clearedEffort: false, touchedConfigId: id)
    case .model(let rawModel):
      let newModel = rawModel.flatMap { $0.isEmpty ? nil : $0 }
      var next = choice
      next.modelId = newModel
      if let modelOpt = modelOption(in: capability?.configOptions) {
        next.configOptionValues?.removeValue(forKey: modelOpt.id)
      }
      next.configOptionValues?.removeValue(forKey: "model")
      if let newModel, capability?.fastModes?[newModel] == false {
        for key in fastModeOptionIds { next.configOptionValues?.removeValue(forKey: key) }
      }
      var clearedEffort = false
      let currentEffort = chosenEffort(capability, next)
      if let currentEffort, let newModel {
        let allowed = effortsFor(capability, modelId: newModel)
        if !allowed.contains(currentEffort) {
          next = clearingEffort(next, capability: capability, modelId: newModel)
          clearedEffort = true
        }
      }
      if next.configOptionValues?.isEmpty == true { next.configOptionValues = nil }
      return RunConfigEditResult(choice: next, clearedEffort: clearedEffort, touchedConfigId: nil)
    case .effort(let rawEffort):
      let newEffort = rawEffort.flatMap { $0.isEmpty ? nil : $0 }
      let targetModel = resolvedModelId(capability, choice)
      var next = clearingEffort(choice, capability: capability, modelId: targetModel)
      next.effort = newEffort
      if next.configOptionValues?.isEmpty == true { next.configOptionValues = nil }
      return RunConfigEditResult(choice: next, clearedEffort: newEffort == nil, touchedConfigId: nil)
    }
  }

  private static func clearingEffort(_ choice: ModelChoice, capability: Capability?, modelId: String?) -> ModelChoice {
    var next = choice
    next.effort = nil
    let options = resolvedConfigOptions(capability, modelId: modelId).options
    for key in thoughtOptionIds(for: capability, options: options) {
      next.configOptionValues?.removeValue(forKey: key)
    }
    if next.configOptionValues?.isEmpty == true { next.configOptionValues = nil }
    return next
  }

  /// Parses a composer UI callback dictionary into typed `RunConfigMutation`s.
  /// Callers should emit only the field that changed so toggling Fast/Permission never clears model/effort.
  public static func composerMutations(from body: [String: Any]) -> [RunConfigMutation] {
    if let permission = body["permissionId"] as? String {
      return [.permission(permission)]
    }
    if let configId = body["configOptionId"] as? String, !configId.isEmpty {
      if let flag = body["configOptionValue"] as? Bool {
        return [.configOption(id: configId, value: .bool(flag))]
      }
      if let text = body["configOptionValue"] as? String, !text.isEmpty {
        return [.configOption(id: configId, value: .string(text))]
      }
      return []
    }
    var mutations: [RunConfigMutation] = []
    if let fast = body["fast"] as? Bool {
      mutations.append(.fast(fast))
    }
    if body["modelId"] != nil {
      let model = (body["modelId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
      mutations.append(.model(model))
    }
    if body["effort"] != nil {
      let effort = (body["effort"] as? String).flatMap { $0.isEmpty ? nil : $0 }
      mutations.append(.effort(effort))
    }
    return mutations
  }

  /// Adapter for legacy callers applying a raw composer callback dictionary directly.
  public static func applyingComposerChange(_ capability: Capability?, _ choice: ModelChoice, body: [String: Any]) -> ModelChoice {
    composerMutations(from: body).reduce(choice) { current, mutation in
      applying(mutation, to: current, capability: capability).choice
    }
  }

  /// Merges untouched fields from a late-arriving synced snapshot into edits made before initial sync.
  public static func mergingUntouchedFields(
    from snapshot: ModelChoice,
    into edited: ModelChoice,
    capability: Capability?,
    editedModel: Bool,
    editedEffort: Bool,
    editedMode: Bool,
    editedConfigOptionIds: Set<String>
  ) -> ModelChoice {
    var merged = edited
    if !editedModel, let modelId = chosenModelId(capability, snapshot) {
      merged.modelId = modelId
    }
    if !editedMode, let modeId = snapshot.modeId, !modeId.isEmpty {
      merged.modeId = modeId
    }
    let targetModel = resolvedModelId(capability, merged)
    let options = resolvedConfigOptions(capability, modelId: targetModel).options
    if !editedEffort, let effort = chosenEffort(capability, snapshot, resolvedOptions: options) {
      let allowed = effortsFor(capability, modelId: targetModel)
      if allowed.isEmpty || allowed.contains(effort) {
        merged.effort = effort
      }
    }
    if let snapOptions = snapshot.configOptionValues {
      let modelOptId = modelOption(in: capability?.configOptions)?.id
      let thoughtIds = Set(thoughtOptionIds(for: capability, options: options))
      var combined = merged.configOptionValues ?? [:]
      for (key, val) in snapOptions {
        if editedConfigOptionIds.contains(key) { continue }
        if editedModel && (key == "model" || key == modelOptId) { continue }
        if editedEffort && thoughtIds.contains(key) { continue }
        if combined[key] == nil { combined[key] = val }
      }
      merged.configOptionValues = combined.isEmpty ? nil : combined
    }
    return merged
  }

  // MARK: - Capability matching & preferences

  /// The new-chat Agent picker's "Refresh <agent>": re-reading the selected agent's capabilities
  /// needs a live online snapshot that still lists it (agents there are on online computers) and
  /// an account that may manage its computer. Older runtimes omit `manageable` and hide it.
  public static func canRefreshCapabilities(_ options: CreationOptions?, agent: CreationAgent?) -> Bool {
    guard let options, let agent, options.availability == "online", agent.manageable == true else { return false }
    return options.agents.contains { $0.key == agent.key && $0.manageable == true }
  }

  public static func capabilityFor(_ options: CreationOptions?, _ agent: CreationAgent?) -> Capability? {
    guard let options, let agent else { return nil }
    return capability(in: options.capabilities, machineId: agent.machineId, configId: agent.id, cliType: agent.cliType, agentType: agent.agentType)
  }

  /// The capability probed for this agent config (ACP provider); runtimes that predate per-config
  /// capabilities only key them by agent type, so fall back to that.
  public static func capability(
    in capabilities: [Capability], machineId: String, configId: String?, cliType: String, agentType: String
  ) -> Capability? {
    if let configId, !configId.isEmpty,
      let exact = capabilities.first(where: { $0.machineId == machineId && $0.agentConfigId == configId }) {
      return exact
    }
    return capabilities.first {
      $0.machineId == machineId && $0.agentConfigId == nil && $0.cliType == cliType && $0.agentType == agentType
    }
  }

  public static func rememberedProject(_ prefs: CreatePrefs?, _ projects: [CreateProject]) -> String? {
    projects.first { $0.id == prefs?.projectId }?.id
  }

  public static func modelKey(_ agentKey: String, _ modelId: String?) -> String {
    CreateJSON.encode([agentKey, modelId].map { $0.map(JSONScalar.string) ?? .null })
  }

  public static func restoreSelection(_ prefs: CreatePrefs?, target: String, options: CreationOptions)
    -> (machineId: String, agentKey: String, choice: ModelChoice)
  {
    let saved = prefs?.projects?[target] ?? ProjectPrefs()
    let agent = options.agents.first { $0.key == saved.agentKey }
      ?? options.agents.first { $0.machineId == saved.machineId }
      ?? options.agents.first
    let capability = capabilityFor(options, agent)
    let modelId = capability?.models.contains { $0.id == saved.modelId } == true ? saved.modelId : nil
    return (
      agent?.machineId ?? "",
      agent?.key ?? "",
      rememberedModelChoice(prefs, agentKey: agent?.key ?? "", capability: capability, modelId: modelId, legacy: saved)
    )
  }

  public static func rememberedModelChoice(
    _ prefs: CreatePrefs?, agentKey: String, capability: Capability?, modelId: String? = nil, legacy: ProjectPrefs? = nil
  ) -> ModelChoice {
    let remembered = prefs?.modelChoices?[modelKey(agentKey, modelId)]
    let saved = remembered ?? (legacy?.agentKey == agentKey && legacy?.modelId == modelId ? legacy?.choice : nil)
    let effort = saved?.effort.flatMap { effortsFor(capability, modelId: modelId).contains($0) ? $0 : nil }
    var modeId = saved?.modeId
    if (remembered == nil && modeId == nil) || (modeId != nil && capability?.modes.contains { $0.id == modeId } != true) {
      modeId = capability?.modes.first { fullAccessModes.contains($0.id) }?.id
    }
    var values: [String: ConfigValue] = [:]
    // Mode config values selected by the composer must survive reopening too.
    for option in capability?.configOptions ?? [] where option.category != "model" && !isThoughtLevel(option) {
      let value = saved?.configOptionValues?[option.id]
      if validConfigValue(option, value) { values[option.id] = value }
    }
    return ModelChoice(modelId: modelId, effort: effort, modeId: modeId, configOptionValues: values.isEmpty ? nil : values)
  }

  public static func withSelection(_ prefs: CreatePrefs?, target: String, selection: ProjectPrefs, chat: Bool) -> CreatePrefs {
    var next = prefs ?? CreatePrefs()
    next.context = chat ? "chat" : "project"
    if !chat { next.projectId = target }
    var models = next.modelChoices ?? [:]
    models[modelKey(selection.agentKey ?? "", selection.modelId)] = selection.choice
    next.modelChoices = models
    var projects = next.projects ?? [:]
    projects[target] = selection
    next.projects = projects
    if let machineId = selection.machineId, !machineId.isEmpty {
      var machines = next.machines ?? [:]
      machines[machineId] = selection
      next.machines = machines
    }
    return next
  }

  /// The agent and choice to show when a computer is picked: the last ones used there, while
  /// that agent is still offered, else its first agent with that agent's remembered choice.
  public static func restoreMachine(_ prefs: CreatePrefs?, machineId: String, options: CreationOptions?)
    -> (agentKey: String, choice: ModelChoice)
  {
    let agents = (options?.agents ?? []).filter { $0.machineId == machineId }
    let saved = prefs?.machines?[machineId]
    let agent = agents.first { $0.key == saved?.agentKey } ?? agents.first
    let capability = capabilityFor(options, agent)
    let legacy = saved?.agentKey == agent?.key ? saved : nil
    let modelId = capability?.models.contains { $0.id == legacy?.modelId } == true ? legacy?.modelId : nil
    return (
      agent?.key ?? "",
      rememberedModelChoice(prefs, agentKey: agent?.key ?? "", capability: capability, modelId: modelId, legacy: legacy)
    )
  }

  // MARK: Recently used run configurations (web `lib/recent-run-configs.ts`)

  /// Stored deeper than shown, so one one-off run cannot evict a combination used every day.
  public static let maxStoredRecents = 12
  public static let maxVisibleRecents = 3

  private struct RecentIdentity: Encodable {
    let agentKey: String
    let choice: ModelChoice
    let agentRoleId: String?
  }

  /// Two runs are the same configuration only when every value matches.
  public static func recentKey(agentKey: String, choice: ModelChoice, agentRoleId: String?) -> String {
    CreateJSON.encode(RecentIdentity(agentKey: agentKey, choice: choice, agentRoleId: agentRoleId))
  }

  public static func recentKey(_ record: RecentRunConfig) -> String {
    recentKey(agentKey: record.agentKey, choice: record.choice, agentRoleId: record.agentRoleId)
  }

  /// Most recent first, deduplicated by identity, capped.
  public static func withRecent(_ prefs: CreatePrefs?, _ record: RecentRunConfig) -> CreatePrefs {
    var next = prefs ?? CreatePrefs()
    let key = recentKey(record)
    next.recents = Array(([record] + (next.recents ?? []).filter { recentKey($0) != key }).prefix(maxStoredRecents))
    return next
  }

  /// A recorded choice limited to what the agent offers now: a model, effort, mode or option
  /// it dropped is left out rather than forced back in.
  public static func applicableChoice(_ saved: ModelChoice, capability: Capability?) -> ModelChoice {
    let modelId = capability?.models.contains { $0.id == saved.modelId } == true ? saved.modelId : nil
    let effort = saved.effort.flatMap { effortsFor(capability, modelId: modelId).contains($0) ? $0 : nil }
    let modeId = saved.modeId.flatMap { id in capability?.modes.contains { $0.id == id } == true ? id : nil }
    var values: [String: ConfigValue] = [:]
    for option in capability?.configOptions ?? [] where option.category != "model" && !isThoughtLevel(option) {
      let value = saved.configOptionValues?[option.id]
      if validConfigValue(option, value) { values[option.id] = value }
    }
    return ModelChoice(modelId: modelId, effort: effort, modeId: modeId, configOptionValues: values.isEmpty ? nil : values)
  }
}

enum JSONScalar: Encodable {
  case string(String)
  case null

  func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .string(let value): try container.encode(value)
    case .null: try container.encodeNil()
    }
  }
}
