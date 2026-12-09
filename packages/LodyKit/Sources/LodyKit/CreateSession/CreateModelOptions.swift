import LodyCore
import Foundation

enum CreateModelOptions {
  private static func text(_ key: String) -> String { String(localized: String.LocalizationValue(key), bundle: .lody) }

  static func configRowId(_ id: String, _ value: String) -> String { "config:\(id):\(value)" }

  static func configTitle(_ option: ConfigOption) -> String {
    let titles = [
      "permission_mode": "model.tab.permission", "fast-mode": "model.config.fast", "fast": "model.config.fast",
      "collaboration_mode": "model.config.collaboration", "agent_preset": "model.config.preset",
    ]
    return titles[option.id].map(text) ?? option.name
  }

  static func configValueTitle(_ option: ConfigOption, _ id: String) -> String {
    if CreateLogic.isPermissionOption(option) {
      let labels = [
        "ask": "model.permission.ask", "auto": "model.permission.auto",
        "always-approve": "model.permission.alwaysApprove",
      ]
      if let key = labels[id] { return text(key) }
    }
    return option.options.first { $0.id == id }?.name ?? id
  }

  static func hasTabs(_ capability: Capability) -> Bool {
    !capability.modes.isEmpty || !capability.reasoningEfforts.isEmpty
      || !CreateLogic.effortsFor(capability).isEmpty || !CreateLogic.extraConfigOptions(capability).isEmpty
  }

  static func modelTitle(_ capability: Capability, _ resolved: ResolvedRunConfig) -> String {
    guard let id = resolved.resolvedModelId else {
      return capability.models.isEmpty ? text("model.unavailable") : text("create.runConfig.notSet")
    }
    return capability.models.first { $0.id == id }?.name ?? id
  }

  static func modelTitle(_ capability: Capability, _ value: ModelChoice) -> String {
    modelTitle(capability, CreateLogic.resolveRunConfig(capability, value))
  }

  static func effortTitle(_ resolved: ResolvedRunConfig) -> String {
    if let name = resolved.resolvedEffortName { return name }
    return resolved.efforts.isEmpty ? text("model.effortUnavailable") : text("create.runConfig.notSet")
  }

  static func effortTitle(_ capability: Capability, _ value: ModelChoice) -> String {
    effortTitle(CreateLogic.resolveRunConfig(capability, value))
  }

  static func summary(_ capability: Capability, _ value: ModelChoice) -> String {
    let resolved = CreateLogic.resolveRunConfig(capability, value)
    let model = modelTitle(capability, resolved)
    let mode = capability.modes.first { $0.id == value.modeId }
    let extras = CreateLogic.extraConfigOptions(capability, modelId: resolved.resolvedModelId).compactMap { option -> String? in
      switch value.configOptionValues?[option.id] {
      case .bool(let flag): "\(configTitle(option)): \(text(flag ? "model.config.on" : "model.config.off"))"
      case .string(let id): configValueTitle(option, id)
      case nil: nil
      }
    }
    return ([model, resolved.resolvedEffortName, mode?.name] + extras)
      .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
  }

  static func tabs(_ capability: Capability, _ value: ModelChoice) -> [(id: String, title: String)] {
    let resolved = CreateLogic.resolveRunConfig(capability, value)
    let extras = CreateLogic.extraConfigOptions(capability, modelId: resolved.resolvedModelId)
    var tabs = [("model", text("model.tab.model"))]
    if !resolved.efforts.isEmpty { tabs.append(("effort", text("model.tab.effort"))) }
    if !capability.modes.isEmpty { tabs.append(("mode", text("model.tab.mode"))) }
    if extras.contains(where: CreateLogic.isPermissionOption) { tabs.append(("permission", text("model.tab.permission"))) }
    if extras.contains(where: { !CreateLogic.isPermissionOption($0) }) { tabs.append(("more", text("model.tab.more"))) }
    return tabs
  }

  private static func visibleOptions(_ capability: Capability, _ value: ModelChoice, tab: String) -> [ConfigOption] {
    let modelId = CreateLogic.resolvedModelId(capability, value)
    return CreateLogic.extraConfigOptions(capability, modelId: modelId).filter {
      tab == "permission" ? CreateLogic.isPermissionOption($0) : !CreateLogic.isPermissionOption($0)
    }
  }

  static func sections(_ capability: Capability, _ value: ModelChoice, tab: String) -> [LodyListSection] {
    let resolved = CreateLogic.resolveRunConfig(capability, value)
    if tab == "permission" || tab == "more" {
      return visibleOptions(capability, value, tab: tab).map { option in
        let current = CreateLogic.resolvedConfigValue(capability, value, option: option)
        var rows: [LodyListRow] = []
        if option.type == "boolean" {
          rows.append(.item(option.id, configTitle(option), toggle: current == .bool(true)))
        } else {
          rows += option.options.map { item in
            .item(
              configRowId(option.id, item.id), configValueTitle(option, item.id), subtitle: item.description ?? "",
              image: current == .string(item.id) ? "checkmark" : "")
          }
        }
        return .group(option.id, header: configTitle(option), footer: option.description ?? "", rows)
      }
    }
    let rows: [(id: String, title: String, subtitle: String, selected: Bool)]
    switch tab {
    case "effort":
      rows = resolved.efforts.map { ($0.id, $0.name, "", $0.id == resolved.resolvedEffort) }
    case "mode":
      let selectedMode = resolved.permission?.value ?? value.modeId
      rows = capability.modes.map { ($0.id, $0.name, $0.description ?? "", $0.id == selectedMode) }
    default:
      rows = capability.models.map { ($0.id, $0.name, "", $0.id == resolved.selectedModelOptionId) }
    }
    let footers = ["effort": "model.footer.effort", "mode": "model.footer.mode"]
    return [.group(tab, footer: text(footers[tab] ?? "model.footer.model"), rows.map {
      .item($0.id, $0.title, subtitle: $0.subtitle, image: $0.selected ? "checkmark" : "")
    })]
  }

  static func toggled(_ value: ModelChoice, id: String, on: Bool) -> ModelChoice {
    CreateLogic.withConfigOption(value, id: id, value: .bool(on))
  }

  // Returns nil for a model pick: switching models restores that model's remembered choice.
  static func pressed(_ capability: Capability, _ value: ModelChoice, tab: String, id: String) -> ModelChoice? {
    if tab == "permission" || tab == "more" {
      for option in visibleOptions(capability, value, tab: tab) {
        if let item = option.options.first(where: { id == configRowId(option.id, $0.id) }) {
          return CreateLogic.withConfigOption(value, id: option.id, value: .string(item.id))
        }
      }
      return value
    }
    var next = value
    switch tab {
    case "effort": next.effort = id
    case "mode": next.modeId = id
    default: return nil
    }
    return next
  }
}
