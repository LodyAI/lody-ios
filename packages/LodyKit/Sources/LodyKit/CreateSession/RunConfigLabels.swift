import Foundation
import LodyCore

/// Localizes ACP run-config labels by id, following desktop's `acp-selector-i18n.ts`.
///
/// Option ids that Lody's own adapters (builtin Claude, Codex, Kimi, Pi, DeepSeek, Grok) or Lody
/// itself define are translated here, keyed by agent, option id and value. Everything else
/// (registry and custom agents, dynamic providers, model names, unknown ids) keeps the provider's
/// text verbatim. The id decides, never the displayed text.
struct RunConfigLabels {
  /// The lowercased builtin agent type, or nil for registry and custom agents.
  let agent: String?
  private let text: (String) -> String

  init(cliType: String?, agentType: String?, text: @escaping (String) -> String = RunConfigLabels.catalog) {
    agent = cliType == "builtin" ? agentType?.lowercased() : nil
    self.text = text
  }

  init(_ capability: Capability?, text: @escaping (String) -> String = RunConfigLabels.catalog) {
    self.init(cliType: capability?.cliType, agentType: capability?.agentType, text: text)
  }

  static func catalog(_ key: String) -> String {
    String(localized: String.LocalizationValue(key), bundle: .lody)
  }

  // MARK: Option titles

  /// The localized title of a config option, or the provider's name for unknown ids.
  func optionTitle(_ option: ConfigOption) -> String {
    (own(option)?.label ?? generic(option)?.label).map(text) ?? option.name
  }

  /// The localized description of a config option, or the provider's description.
  func optionDescription(_ option: ConfigOption) -> String? {
    (own(option)?.description ?? generic(option)?.description).map(text) ?? option.description
  }

  /// The localized title of a config option known only by id (no provider name at hand).
  func optionTitle(id: String) -> String? {
    let option = ConfigOption(id: id, name: id, type: "")
    return (own(option)?.label ?? generic(option)?.label).map(text)
  }

  // MARK: Option values

  func valueTitle(_ option: ConfigOption, _ id: String) -> String {
    let provider = option.options.first { $0.id == id }?.name ?? id
    return valueText(option, id)?.label.map(text) ?? provider
  }

  func valueDescription(_ option: ConfigOption, _ id: String) -> String? {
    let provider = option.options.first { $0.id == id }?.description
    return valueText(option, id)?.description.map(text) ?? provider
  }

  // MARK: Modes and permissions

  /// A dedicated mode (`capability.modes` / `legacyModes`), keyed by normalized permission id.
  func modeTitle(_ mode: CapabilityChoice) -> String {
    lookup(vocabulary?.modes, mode.id)?.label.map(text) ?? mode.name
  }

  func modeDescription(_ mode: CapabilityChoice) -> String? {
    lookup(vocabulary?.modes, mode.id)?.description.map(text) ?? mode.description
  }

  /// A mode id without its choice (queued messages, schedules); nil when the id is unknown.
  func modeTitle(id: String) -> String? {
    lookup(vocabulary?.modes, id)?.label.map(text)
  }

  /// A permission row: a config option's value when `configId` is set, else a dedicated mode.
  func permissionTitle(_ choice: CapabilityChoice, configId: String?) -> String {
    guard let configId else { return modeTitle(choice) }
    return lookup(vocabulary?.selectors[configId]?.options, choice.id)?.label.map(text) ?? choice.name
  }

  func permissionDescription(_ choice: CapabilityChoice, configId: String?) -> String? {
    guard let configId else { return modeDescription(choice) }
    return lookup(vocabulary?.selectors[configId]?.options, choice.id)?.description.map(text) ?? choice.description
  }

  /// Every permission choice with localized name and description, ids unchanged.
  func permissionChoices(_ state: ResolvedRunConfig.PermissionState) -> [CapabilityChoice] {
    permissionChoices(state.options, configId: state.configId)
  }

  func permissionChoices(_ options: [CapabilityChoice], configId: String?) -> [CapabilityChoice] {
    options.map {
      CapabilityChoice(
        id: $0.id,
        name: permissionTitle($0, configId: configId),
        description: permissionDescription($0, configId: configId)
      )
    }
  }

  // MARK: Models

  func modelTitle(_ model: CapabilityChoice) -> String {
    lookup(vocabulary?.selectors["model"]?.options, model.id)?.label.map(text) ?? model.name
  }

  // MARK: Efforts

  /// Effort ladders are Lody's shared vocabulary across every adapter.
  func effortTitle(_ effort: CapabilityChoice) -> String {
    Self.effortLabel(id: effort.id, name: effort.name, text: text)
  }

  func effortTitle(id: String, name: String? = nil) -> String {
    Self.effortLabel(id: id, name: name, text: text)
  }

  /// The localized effort for a known ladder id, else the provider's name, else the id verbatim.
  /// Needs no agent: surfaces that only know an effort id (headers, tasks) call it directly.
  static func effortLabel(id: String, name: String? = nil, text: (String) -> String = catalog) -> String {
    if let key = effortKeys[id] ?? effortKeys[id.lowercased()] { return text(key) }
    if let name, !name.isEmpty { return name }
    return id
  }

  func resolvedEffortTitle(_ resolved: ResolvedRunConfig) -> String? {
    resolved.resolvedEffort.map { id in effortTitle(id: id, name: resolved.efforts.first { $0.id == id }?.name) }
  }

  func onOff(_ enabled: Bool) -> String {
    text(enabled ? "model.config.on" : "model.config.off")
  }

  // MARK: Vocabulary

  private struct Entry {
    var label: String?
    var description: String?
  }

  private struct Selector {
    var label: String?
    var description: String?
    var options: [String: Entry] = [:]
  }

  private struct Vocabulary {
    var selectors: [String: Selector]
    var modes: [String: Entry] = [:]
  }

  private var vocabulary: Vocabulary? { agent.flatMap { Self.vocabularies[$0] } }

  private func own(_ option: ConfigOption) -> Selector? { vocabulary?.selectors[option.id] }

  private func valueText(_ option: ConfigOption, _ id: String) -> Entry? {
    let ownEntry = lookup(own(option)?.options, id)
    let genericEntry = lookup(generic(option)?.options, id)
    let label = ownEntry?.label ?? genericEntry?.label
    let description = ownEntry?.description ?? genericEntry?.description
    guard label != nil || description != nil else { return nil }
    return Entry(label: label, description: description)
  }

  private func lookup(_ table: [String: Entry]?, _ id: String) -> Entry? {
    guard let table else { return nil }
    return table[id] ?? table[Self.normalizedPermissionId(id)]
  }

  /// Claude spells permission modes in camelCase; other agents use kebab-case.
  static func normalizedPermissionId(_ id: String) -> String {
    ["acceptEdits": "accept-edits", "dontAsk": "dont-ask", "bypassPermissions": "bypass-permissions"][id] ?? id
  }

  private static func isOnOff(_ option: ConfigOption) -> Bool {
    let ids = Set(option.options.map(\.id))
    return ids.contains("on") && ids.contains("off")
  }

  private static func isFastId(_ id: String) -> Bool { CreateLogic.fastModeOptionIds.contains(id) }

  /// Lody-defined ids whose meaning does not depend on the agent.
  private func generic(_ option: ConfigOption) -> Selector? {
    if option.id == "plan_mode" {
      return Selector(label: "create.runConfig.plan", description: "runConfig.config.plan.description")
    }
    if Self.isFastId(option.id) {
      if option.type == "select" && !option.options.isEmpty && !Self.isOnOff(option) {
        return Selector(
          label: "runConfig.config.speed.label", description: "runConfig.config.speed.description",
          options: Self.speedTiers)
      }
      return Selector(label: "model.config.fast", options: Self.onOffOptions)
    }
    if CreateLogic.isThoughtLevel(option) || option.category == "thought_level" {
      return Selector(options: Self.effortOptions)
    }
    if let label = Self.genericLabels[option.id] {
      return Selector(label: label, options: Self.isOnOff(option) ? Self.onOffOptions : [:])
    }
    if option.type == "select" && Self.isOnOff(option) { return Selector(options: Self.onOffOptions) }
    // The legacy modes/models fallback synthesizes these exact names.
    if option.id == "mode" && option.name == "Mode" { return Selector(label: "model.tab.mode") }
    if option.id == "model" && option.name == "Model" { return Selector(label: "model.tab.model") }
    return nil
  }

  private static let genericLabels = [
    "permission_mode": "model.tab.permission",
    "collaboration_mode": "model.config.collaboration",
    "agent_preset": "model.config.preset",
    "behavior:plan": "runConfig.config.planMode.label",
    "prompt_suggestions": "runConfig.config.promptSuggestions.label",
    "behavior:prompt_suggestion": "runConfig.config.promptSuggestions.label",
  ]

  private static let effortKeys = [
    "default": "runConfig.value.default",
    "off": "model.config.off",
    "minimal": "runConfig.effort.minimal",
    "low": "runConfig.effort.low",
    "medium": "runConfig.effort.medium",
    "high": "runConfig.effort.high",
    "xhigh": "runConfig.effort.xhigh",
    "max": "runConfig.effort.max",
    "ultra": "runConfig.effort.ultra",
  ]

  private static let effortOptions = effortKeys.mapValues { Entry(label: $0) }

  private static let onOffOptions = ["on": Entry(label: "model.config.on"), "off": Entry(label: "model.config.off")]

  private static let speedTiers = [
    "off": Entry(label: "runConfig.speed.standard.label", description: "runConfig.speed.standard.description"),
    "fast": Entry(label: "create.runConfig.fast"),
    "ultrafast": Entry(label: "runConfig.speed.ultrafast.label", description: "runConfig.speed.ultrafast.description"),
  ]

  private static func mode(_ agent: String, _ id: String, label: String) -> Entry {
    Entry(label: label, description: "runConfig.permissionMode.\(agent).\(id).description")
  }

  private static func permissionLabel(_ id: String) -> String { "runConfig.permissionMode.\(id).label" }

  private static let defaultLabel = "runConfig.value.default"
  private static let planLabel = "create.runConfig.plan"
  private static let autoLabel = permissionLabel("auto")
  private static let readOnlyLabel = permissionLabel("readOnly")
  private static let fullAccessLabel = permissionLabel("fullAccess")
  private static let reasoningEffort = Selector(
    label: "runConfig.config.reasoningEffort.label", description: "runConfig.config.reasoningEffort.description")

  private static let claudeModes = [
    "default": mode("claude", "default", label: permissionLabel("manual")),
    "accept-edits": mode("claude", "acceptEdits", label: permissionLabel("acceptEdits")),
    "plan": mode("claude", "plan", label: planLabel),
    "auto": mode("claude", "auto", label: autoLabel),
    "bypass-permissions": mode("claude", "bypassPermissions", label: permissionLabel("bypassPermissions")),
    "dont-ask": mode("claude", "dontAsk", label: permissionLabel("dontAsk")),
  ]

  private static let codexModes = [
    "read-only": mode("codex", "readOnly", label: readOnlyLabel),
    "agent": mode("codex", "agent", label: permissionLabel("agent")),
    "agent-auto-review": mode("codex", "autoReview", label: permissionLabel("autoReview")),
    "agent-full-access": mode("codex", "fullAccess", label: fullAccessLabel),
  ]

  private static let kimiModes = [
    "default": mode("kimi", "default", label: defaultLabel),
    "plan": mode("kimi", "plan", label: planLabel),
    "auto": mode("kimi", "auto", label: autoLabel),
    "yolo": mode("kimi", "yolo", label: permissionLabel("yolo")),
  ]

  private static let deepSeekModes = [
    "read-only": mode("deepseek", "readOnly", label: readOnlyLabel),
    "workspace-write": mode("deepseek", "workspaceWrite", label: permissionLabel("workspaceWrite")),
    "danger-full-access": mode("deepseek", "fullAccess", label: fullAccessLabel),
  ]

  private static let deepSeekPresets = Dictionary(uniqueKeysWithValues: ["standard", "ptc", "minimal", "cordis"].map {
    ($0, Entry(label: "runConfig.agentPreset.\($0).label", description: "runConfig.agentPreset.\($0).description"))
  })

  private static func grok(_ group: String, _ id: String, label: String? = nil) -> Entry {
    Entry(
      label: label ?? "runConfig.grok.\(group).\(id).label",
      description: "runConfig.grok.\(group).\(id).description")
  }

  private static let vocabularies: [String: Vocabulary] = [
    "claude": Vocabulary(
      selectors: [
        "mode": Selector(
          label: "model.tab.mode", description: "runConfig.config.mode.claudeDescription", options: claudeModes),
        "model": Selector(
          label: "model.tab.model", description: "runConfig.config.model.claudeDescription",
          options: ["default": Entry(label: defaultLabel)]),
        "effort": Selector(label: "runConfig.config.effort.label", description: "runConfig.config.effort.description"),
      ],
      modes: claudeModes),
    "codex": Vocabulary(
      selectors: [
        "mode": Selector(
          label: "model.tab.mode", description: "runConfig.config.mode.codexDescription", options: codexModes),
        "model": Selector(label: "model.tab.model", description: "runConfig.config.model.codexDescription"),
        "reasoning_effort": reasoningEffort,
        "fast-mode": Selector(description: "runConfig.config.fastMode.codexDescription"),
      ],
      modes: codexModes),
    "kimi": Vocabulary(
      selectors: [
        "model": Selector(label: "model.tab.model"),
        "thinking": Selector(label: "runConfig.config.thinking.label"),
        "permission_mode": Selector(label: "model.tab.permission", options: kimiModes),
      ],
      modes: kimiModes),
    "pi": Vocabulary(selectors: [
      "model": Selector(label: "model.tab.model"),
      "thinking": Selector(label: "runConfig.config.thinking.label"),
    ]),
    "deepseek": Vocabulary(
      selectors: [
        "mode": Selector(
          label: "model.tab.permission", description: "runConfig.config.mode.deepseekDescription",
          options: deepSeekModes),
        "agent_preset": Selector(
          label: "model.config.preset", description: "runConfig.config.agentPreset.description",
          options: deepSeekPresets),
        "model": Selector(label: "model.tab.model", description: "runConfig.config.model.deepseekDescription"),
        "reasoning_effort": reasoningEffort,
      ],
      modes: deepSeekModes),
    // The Lody-owned compatibility options synthesized for builtin Grok.
    "grok": Vocabulary(selectors: [
      "model": Selector(label: "model.tab.model"),
      "interaction_mode": Selector(
        label: "runConfig.grok.interaction.label", description: "runConfig.grok.interaction.description",
        options: [
          "agent": grok("interaction", "agent"),
          "plan": grok("interaction", "plan"),
          "ask": grok("interaction", "ask"),
        ]),
      "permission_mode": Selector(
        label: "runConfig.grok.permission.label", description: "runConfig.grok.permission.description",
        options: [
          "ask": grok("permission", "ask", label: "model.permission.ask"),
          "auto": grok("permission", "auto", label: autoLabel),
          "always-approve": grok("permission", "alwaysApprove", label: "model.permission.alwaysApprove"),
        ]),
    ]),
  ]
}
