import Foundation
import LodyCore

typealias AgentRole = RuntimeContract.AgentRoleItem
typealias AgentRoleAgent = RuntimeContract.AgentRoleSnapshotAgentsItem
typealias AgentRoleSnapshot = RuntimeContract.AgentRoleSnapshot
typealias AgentRoleTarget = RuntimeContract.AgentRoleItemTargetsItem

enum AgentRoleRequest: Sendable {
  case list
  case save(
    id: String,
    base: AgentRole?,
    fields: RuntimeContract.AgentRolesParamsSaveFields,
    target: RuntimeContract.AgentRolesParamsSaveTarget? = nil,
    targetChanges: [RuntimeContract.AgentRolesParamsSaveTargetChangesItem]? = nil,
    targets: [RuntimeContract.AgentRolesParamsSaveTargetsItem]? = nil
  )
  case delete(AgentRole)
}

typealias AgentRoleService = @MainActor (AgentRoleRequest) async throws -> AgentRoleSnapshot

extension Notification.Name {
  static let lodyRolesChanged = Notification.Name("lody.roles-changed")
}

enum AgentRoleSections {
  static let searchThreshold = 8

  static func editable(_ role: AgentRole, userId: String) -> Bool {
    role.ownerUserId == userId && role.name.unicodeScalars.count <= 60
      && role.description.unicodeScalars.count <= 140 && role.promptPrefix.utf16.count <= 32000
  }

  static func readOnlyHint(_ role: AgentRole, userId: String, live: Bool = true) -> String? {
    if role.ownerUserId != userId { return text("readOnly") }
    if !editable(role, userId: userId) { return text("longReadOnly") }
    if !live { return text("cachedReadOnly") }
    return nil
  }

  // Any unrecognised failure may have followed a durable write; only a fresh read can tell.
  static func failure(_ error: any Error) -> (message: String, uncertain: Bool) {
    let value = "\(error) \(error.localizedDescription)"
    let keys = [
      ("role_read_only", "settings.roles.readOnly"),
      ("role_conflict", "settings.remote.conflict"),
      ("role_duplicate", "settings.roles.duplicate"),
      ("role_forbidden", "settings.roles.accessDenied"),
      ("role_target_unavailable", "settings.roles.targetUnavailable"),
      ("role_invalid", "settings.roles.invalid"),
    ]
    for (code, key) in keys where value.contains(code) { return (String(localized: String.LocalizationValue(key), bundle: .lody), false) }
    return (text("unknown"), true)
  }

  /// Web `DEFAULT_AGENT_ROLE_EMOJI`.
  static let defaultEmoji = "🪼"

  /// Headerless icon-led groups: your Roles first, then workspace-shared Roles (no verbose footers).
  static func make(
    _ roles: [AgentRole],
    userId: String,
    agents: [AgentRoleAgent] = [],
    capabilities: [RuntimeContract.Capability] = [],
    onlineMachineIds: Set<String>? = nil
  ) -> [LodyListSection] {
    let mine = roles.filter { $0.ownerUserId == userId }
    let others = roles.filter { $0.ownerUserId != userId }
    var sections: [LodyListSection] = []
    for (id, items) in [("mine", mine), ("shared", others)] where !items.isEmpty {
      var section = LodyListSection()
      section.id = id
      section.rows = items.map {
        row($0, agents: agents, capabilities: capabilities, onlineMachineIds: onlineMachineIds)
      }
      sections.append(section)
    }
    return sections
  }

  private static func row(
    _ role: AgentRole,
    agents: [AgentRoleAgent],
    capabilities: [RuntimeContract.Capability],
    onlineMachineIds: Set<String>?
  ) -> LodyListRow {
    var row = LodyListRow()
    row.id = "role:\(role.id)"
    row.title = role.name
    row.emoji = role.emoji ?? defaultEmoji
    row.imageOriginal = true

    let targetSummaries = role.targets.map { target -> (summary: String, identity: String, agentKind: String) in
      let agent = agents.first { $0.machineId == target.machineId && $0.id == target.agentConfigId }
      let cap = capability(for: target, agent: agent, in: capabilities)
      let summary = runConfigSummary(for: target, capability: cap)
      let identity = canonicalRunConfigIdentity(target.runConfig)
      let kind = agent.map { "\($0.cliType ?? ""):\(($0.agentType ?? "").lowercased())" } ?? target.agentName
      return (summary, identity, kind)
    }
    let uniform = targetSummaries.allSatisfy {
      $0.identity == targetSummaries.first?.identity && $0.agentKind == targetSummaries.first?.agentKind
    }
    let firstTarget = role.targets.first
    let runLine: String
    if !uniform {
      runLine = text("configuredPerMachine")
    } else if let summary = targetSummaries.first?.summary, !summary.isEmpty {
      runLine = summary
    } else if let agentName = firstTarget?.agentName, !agentName.isEmpty {
      runLine = agentName
    } else {
      runLine = role.description.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    let unavailableTarget = role.targets.first { $0.state != .configured }
    if let unavailableTarget {
      row.subtitle = [text(unavailableTarget.state.rawValue), runLine].filter { !$0.isEmpty }.joined(separator: " · ")
      row.trailingSymbol = "exclamationmark.triangle.fill"
      row.trailingSymbolLabel = text(unavailableTarget.state.rawValue)
    } else {
      row.subtitle = runLine
      if role.visibility == .workspace {
        row.trailingSymbol = "globe"
        row.trailingSymbolLabel = text("sharedValue")
      }
    }

    if role.targets.count == 1, let only = firstTarget {
      row.value = only.machineName
      if let onlineMachineIds {
        row.status = onlineMachineIds.contains(only.machineId) ? "online" : "offline"
      }
    } else if role.targets.count > 1 {
      row.value = "\(role.targets.count)"
      row.valueSymbol = "desktopcomputer"
    }

    row.accessibilityValue = [row.value, row.trailingSymbolLabel].filter { !$0.isEmpty }.joined(separator: ", ")
    row.action = true
    row.disclosure = true
    row.navigates = true
    return row
  }

  private static func capability(
    for target: AgentRoleTarget,
    agent: AgentRoleAgent?,
    in capabilities: [RuntimeContract.Capability]
  ) -> RuntimeContract.Capability? {
    if let exact = capabilities.first(where: { $0.machineId == target.machineId && $0.agentConfigId == target.agentConfigId }) {
      return exact
    }
    guard let cliType = agent?.cliType, let agentType = agent?.agentType else { return nil }
    return capabilities.first {
      $0.machineId == target.machineId && $0.agentConfigId == nil && $0.cliType == cliType && $0.agentType == agentType
    }
  }

  private static func canonicalRunConfigIdentity(_ runConfig: RuntimeContract.AgentRoleItemTargetsItemRunConfig?) -> String {
    guard let runConfig else { return "" }
    let opts = (runConfig.configOptionValues ?? [:]).sorted { $0.key < $1.key }.map { key, val -> String in
      switch val {
      case .string(let str): return "\(key)=\(str)"
      case .bool(let flag): return "\(key)=\(flag)"
      default: return ""
      }
    }.filter { !$0.isEmpty }.joined(separator: ",")
    return "\(runConfig.modelId ?? "")|\(runConfig.modeId ?? "")|\(opts)"
  }

  private static func runConfigSummary(
    for target: AgentRoleTarget,
    capability: RuntimeContract.Capability?
  ) -> String {
    guard let runConfig = target.runConfig else { return "" }
    var parts: [String] = []
    let effortKeys: Set<String> = ["reasoning_effort", "effort", "thought_level", "thinking"]
    let options = runConfig.configOptionValues ?? [:]

    var resolvedModelId = runConfig.modelId
    if (resolvedModelId ?? "").isEmpty, let cap = capability {
      for opt in cap.configOptions ?? [] {
        if case .select(let sel) = opt, sel.category == "model", case .string(let id)? = options[sel.id], !id.isEmpty {
          resolvedModelId = id
          break
        }
      }
    }
    if let modelId = resolvedModelId, !modelId.isEmpty {
      let label = capability?.models.first { $0.id == modelId }?.name ?? modelId
      parts.append(label)
    }

    let sorted = options.sorted { $0.key < $1.key }
    for (key, value) in sorted where effortKeys.contains(key) {
      if case .string(let id) = value, !id.isEmpty, id.lowercased() != "default" {
        let label = optionValueLabel(configId: key, value: id, capability: capability) ?? formatEffort(id)
        parts.append(label)
      }
    }
    if let modeId = runConfig.modeId, !modeId.isEmpty {
      let modes = capability?.legacyModes ?? capability?.modes ?? []
      parts.append(modes.first { $0.id == modeId }?.name ?? modeId)
    }
    for (key, value) in sorted where !effortKeys.contains(key) {
      if isModelConfigOption(key, capability: capability) { continue }
      switch value {
      case .bool(true):
        parts.append(optionLabel(configId: key, capability: capability) ?? key)
      case .string(let str) where !str.isEmpty && str != "off" && str != "default":
        parts.append(optionValueLabel(configId: key, value: str, capability: capability) ?? str)
      default:
        continue
      }
    }
    return parts.joined(separator: " · ")
  }

  private static func isModelConfigOption(_ id: String, capability: RuntimeContract.Capability?) -> Bool {
    guard let opts = capability?.configOptions else { return id == "model" }
    for opt in opts {
      if case .select(let sel) = opt, sel.id == id, sel.category == "model" { return true }
    }
    return false
  }

  private static func optionLabel(configId: String, capability: RuntimeContract.Capability?) -> String? {
    for opt in capability?.configOptions ?? [] {
      switch opt {
      case .select(let sel) where sel.id == configId: return sel.name
      case .boolean(let flag) where flag.id == configId: return flag.name
      default: continue
      }
    }
    return nil
  }

  private static func optionValueLabel(configId: String, value: String, capability: RuntimeContract.Capability?) -> String? {
    for opt in capability?.configOptions ?? [] {
      if case .select(let sel) = opt, sel.id == configId {
        return sel.options.first { $0.id == value }?.name
      }
    }
    return nil
  }

  private static func formatEffort(_ id: String) -> String {
    if id == "xhigh" { return "X-High" }
    guard let first = id.first else { return id }
    return String(first).uppercased() + id.dropFirst()
  }

  static func text(_ key: String) -> String {
    String(localized: String.LocalizationValue("settings.roles." + key), bundle: .lody)
  }
}
