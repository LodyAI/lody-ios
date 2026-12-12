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
    targets: [RuntimeContract.AgentRoleTargetInput]
  )
  case delete(AgentRole)
}

typealias AgentRoleService = @MainActor (AgentRoleRequest) async throws -> AgentRoleSnapshot

extension Notification.Name {
  static let lodyRolesChanged = Notification.Name("lody.roles-changed")
}

/// Typed editability state for an Agent Role on mobile so callers never mix up
/// ownership, length ceilings, and offline-cache read-only banners.
enum AgentRoleEditAccess: Equatable, Sendable {
  case editable
  case notOwner
  case exceedsMobileLimits
  case cachedOffline

  var isEditable: Bool { self == .editable }

  var notice: String? {
    switch self {
    case .editable: return nil
    case .notOwner: return AgentRoleSections.text("readOnly")
    case .exceedsMobileLimits: return AgentRoleSections.text("longReadOnly")
    case .cachedOffline: return AgentRoleSections.text("cachedReadOnly")
    }
  }
}

enum AgentRoleSections {
  static let searchThreshold = 8
  static let maxNameScalars = 60
  static let maxDescriptionScalars = 140
  static let maxPromptUTF16 = 32000

  /// Web `DEFAULT_AGENT_ROLE_EMOJI`.
  static let defaultEmoji = "🪼"

  static func editAccess(for role: AgentRole?, userId: String, live: Bool = true) -> AgentRoleEditAccess {
    guard let role else { return live ? .editable : .cachedOffline }
    if role.ownerUserId != userId { return .notOwner }
    if role.name.unicodeScalars.count > maxNameScalars
      || role.description.unicodeScalars.count > maxDescriptionScalars
      || role.promptPrefix.utf16.count > maxPromptUTF16 {
      return .exceedsMobileLimits
    }
    return live ? .editable : .cachedOffline
  }

  static func editable(_ role: AgentRole, userId: String) -> Bool {
    editAccess(for: role, userId: userId, live: true).isEditable
  }

  static func readOnlyHint(_ role: AgentRole, userId: String, live: Bool = true) -> String? {
    editAccess(for: role, userId: userId, live: live).notice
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
    for (code, key) in keys where value.contains(code) {
      return (String(localized: String.LocalizationValue(key), bundle: .lody), false)
    }
    return (text("unknown"), true)
  }

  /// Headerless icon-led groups: your Roles first, then workspace-shared Roles (no verbose footers).
  static func make(
    _ roles: [AgentRole],
    userId: String,
    agents: [AgentRoleAgent] = [],
    capabilities: [RuntimeContract.Capability] = [],
    onlineMachineIds: Set<String>? = nil
  ) -> [LodyListSection] {
    let decodedCapabilities = capabilities.map(Capability.init)
    let mine = roles.filter { $0.ownerUserId == userId }
    let others = roles.filter { $0.ownerUserId != userId }
    var sections: [LodyListSection] = []
    for (id, items) in [("mine", mine), ("shared", others)] where !items.isEmpty {
      var section = LodyListSection()
      section.id = id
      section.rows = items.map {
        row($0, agents: agents, capabilities: decodedCapabilities, onlineMachineIds: onlineMachineIds)
      }
      sections.append(section)
    }
    return sections
  }

  private static func row(
    _ role: AgentRole,
    agents: [AgentRoleAgent],
    capabilities: [Capability],
    onlineMachineIds: Set<String>?
  ) -> LodyListRow {
    var row = LodyListRow()
    row.id = "role:\(role.id)"
    row.title = role.name
    row.emoji = role.emoji ?? defaultEmoji
    row.imageOriginal = true

    let targetSummaries = role.targets.map { target -> (summary: String, choice: ModelChoice, agentKind: String) in
      let agent = agents.first { $0.machineId == target.machineId && $0.id == target.agentConfigId }
      let cap = CreateLogic.capability(
        in: capabilities,
        machineId: target.machineId,
        configId: target.agentConfigId,
        cliType: agent?.cliType ?? "",
        agentType: agent?.agentType ?? ""
      )
      let choice = modelChoice(from: target.runConfig)
      let summary = runConfigSummary(choice: choice, capability: cap)
      let kind = agent.map { "\($0.cliType ?? ""):\(($0.agentType ?? "").lowercased())" } ?? target.agentName
      return (summary, choice, kind)
    }
    let uniform = targetSummaries.allSatisfy {
      $0.choice == targetSummaries.first?.choice && $0.agentKind == targetSummaries.first?.agentKind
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

  private static func modelChoice(from runConfig: RuntimeContract.AgentRoleRunConfig?) -> ModelChoice {
    guard let runConfig else { return ModelChoice() }
    let values = (runConfig.configOptionValues ?? [:]).compactMapValues(ConfigValue.init)
    return ModelChoice(
      modelId: runConfig.modelId,
      modeId: runConfig.modeId,
      configOptionValues: values.isEmpty ? nil : values
    )
  }

  private static func runConfigSummary(choice: ModelChoice, capability: Capability?) -> String {
    let options = choice.configOptionValues ?? [:]
    let hasPinned = !(choice.modelId ?? "").isEmpty || !(choice.modeId ?? "").isEmpty || !options.isEmpty
    guard hasPinned else { return "" }

    var parts: [String] = []
    let chosenModel = CreateLogic.chosenModelId(capability, choice)
    if let chosenModel, !chosenModel.isEmpty {
      parts.append(capability?.models.first { $0.id == chosenModel }?.name ?? chosenModel)
    }

    let effective = CreateLogic.effectiveConfigOptions(capability, modelId: chosenModel)
    let effortKeys = Set(CreateLogic.effortAliasIds + [capability?.reasoningEffortConfigId].compactMap { $0 })
    let modelOptId = effective.first { $0.type == "select" && $0.category == "model" }?.id ?? "model"
    let sorted = options.sorted { $0.key < $1.key }

    for (key, value) in sorted where effortKeys.contains(key) {
      if case .string(let id) = value, !id.isEmpty, id.lowercased() != "default" {
        let label = effective.first { $0.id == key }?.options.first { $0.id == id }?.name ?? formatEffort(id)
        parts.append(label)
      }
    }
    if let modeId = choice.modeId, !modeId.isEmpty {
      let modes = capability?.legacyModes ?? capability?.modes ?? []
      parts.append(modes.first { $0.id == modeId }?.name ?? modeId)
    }
    for (key, value) in sorted where !effortKeys.contains(key) && key != modelOptId {
      let opt = effective.first { $0.id == key }
      switch value {
      case .bool(true):
        parts.append(opt?.name ?? key)
      case .string(let str) where !str.isEmpty && str != "off" && str != "default":
        parts.append(opt?.options.first { $0.id == str }?.name ?? str)
      default:
        continue
      }
    }
    return parts.joined(separator: " · ")
  }

  static func formatEffort(_ id: String) -> String {
    if id == "xhigh" { return "X-High" }
    guard let first = id.first else { return id }
    return String(first).uppercased() + id.dropFirst()
  }

  static func text(_ key: String) -> String {
    String(localized: String.LocalizationValue("settings.roles." + key), bundle: .lody)
  }
}
