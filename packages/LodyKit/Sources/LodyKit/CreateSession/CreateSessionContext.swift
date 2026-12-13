import LodyCore
import LodyDesignSystem
import SwiftUI
import UIKit

// The new-session page's context and run configuration, after web's mobile new-chat page
// (`components/mobile/mobile-new-chat-sheet.tsx`, `mobile-inline-picker.tsx`,
// `mobile-run-config-sheet.tsx`), checked by driving its Storybook stories:
//
// - Computer and project are full-width cards with a pop-up indicator. Tapping one expands its
//   options in place right below it (an accordion, not a menu); one list is open at a time.
//   Computers without an online assistant are listed but disabled. The project list searches
//   every project and leads with No project (chat only), then recent projects, then More projects….
// - Below them: the worktree chip for local projects, or the branch picker for GitHub projects,
//   expanding inline with search.
// - The assistant is not on the page: it lives in the composer's run-config chip, whose sheet
//   holds Agent / Model / Reasoning / Mode rows that expand the same way. New sessions have no
//   Plan / Fast toggles.

// MARK: - Model

enum CreateGlyph: Equatable {
  case lody(LodyIcon)
  case repository(String)
  /// An agent mark from the app's asset catalog, drawn in its own colours.
  case asset(String)
  case symbol(String)
  /// An Agent Role's emoji.
  case emoji(String)
}

struct CreateOption: Identifiable, Equatable {
  var id: String
  var title: String
  var subtitle = ""
  var glyph: CreateGlyph?
  var selected = false
  var disabled = false
  /// Matched by search in addition to the title and subtitle.
  var searchText = ""
}

struct CreatePicker: Identifiable, Equatable {
  var id: String
  var glyph: CreateGlyph
  var title: String
  /// Custom row label for `CreateRunConfigSheet`; nil falls back to `CreateSessionContext.runConfigLabel`.
  var label: String?
  var placeholder = false
  var loading = false
  /// Empty: the line is not a choice here.
  var options: [CreateOption] = []
  /// Search runs over these instead of `options` when present (every project, not just recent).
  var searchOptions: [CreateOption]?
  var searchPlaceholder = ""
  /// A run-config switch (web's Plan / Fast) instead of a list; picks report "on" / "off".
  var toggle: Bool?
  var searchable: Bool { searchOptions != nil || options.count > 8 }
}

struct CreateCloudStatus: Equatable {
  var machineId: String
  var displayState: CloudMachineDisplayState
  var symbol: String
  var label: String
  var canWake: Bool
  var isBusy: Bool
  var isError: Bool
}

struct CreatePanel: Equatable {
  var cards: [CreatePicker] = []
  /// Local projects: the worktree chip's state; nil hides it.
  var worktree: Bool?
  var branch: CreatePicker?
  var cloudStatus: CreateCloudStatus?
  var note = ""
  var noteWarning = false
}

enum CreateSessionContext {
  static let chatOption = "chat"
  static let moreOption = "more"
  static let addProjectOption = "add-project"
  static let loadMoreOption = "load-more"
  static let recentLimit = 5

  private static func text(_ key: String) -> String { String(localized: String.LocalizationValue(key), bundle: .lody) }

  static func panel(_ form: CreateSessionForm, canAddProject: Bool = false) -> CreatePanel {
    let page = form.current
    var panel = CreatePanel()

    // Computer: every known computer; in the live app ones without an online assistant are
    // disabled, as web. In the offline Share Extension (`deferUnresolved`), presence is not live,
    // so every known computer stays visible and selectable; unsynced ones read as not yet synced.
    let machines = allMachines(form)
    let online = form.deferUnresolved ? nil : onlineMachines(form)
    let cachedMachines = form.deferUnresolved ? onlineMachines(form) : nil
    let selectedMachine = page.machine?.id ?? (page.machineId.isEmpty ? nil : page.machineId)
    let machineName = page.machine?.name ?? selectedMachine.flatMap { id in
      machines.first(where: { $0.id == id })?.name ?? form.machineNames[id]
    }
    var machineOptions: [CreateOption] = []
    if !form.locked && (machines.count > 1 || (machines.count == 1 && selectedMachine == nil)) {
      machineOptions = machines.map { machine in
        let cloud = form.cloudDisplayByMachineId[machine.id]
        let offline = (online.map { !$0.contains(machine.id) } ?? false) && (cloud == nil || cloud?.isReadyForNewChat != true)
        let unsynced = cachedMachines.map { !$0.contains(machine.id) } ?? false
        let subtitle: String
        let disabled: Bool
        if let cloud {
          if cloud.displayState == .provisioning {
            subtitle = CloudMachineFormatting.provisionStageLabel(cloud.provisionStage)
          } else if cloud.displayState == .error {
            subtitle = cloud.sanitizedLastError ?? CloudMachineFormatting.displayStateLabel(.error)
          } else {
            subtitle = [
              CloudMachineFormatting.shapeCompactLabel(cloud.shape),
              CloudMachineFormatting.displayStateShortLabel(cloud.displayState),
            ].joined(separator: " · ")
          }
          disabled = !cloud.isReadyForNewChat
        } else if offline {
          subtitle = text("create.context.offline")
          disabled = true
        } else if unsynced {
          subtitle = text("create.context.notSynced")
          disabled = false
        } else {
          subtitle = ""
          disabled = false
        }
        return CreateOption(
          id: machine.id, title: machine.name, subtitle: subtitle,
          glyph: machineGlyph(form, machine.id, name: machine.name), selected: machine.id == selectedMachine, disabled: disabled)
      }
    }
    panel.cards.append(CreatePicker(
      id: "machine", glyph: selectedMachine.map { machineGlyph(form, $0, name: machineName ?? "") } ?? .lody(.machine),
      title: machineName ?? text(page.loading ? "common.reading" : "create.row.selectMachine"),
      placeholder: machineName == nil, loading: page.loading && machineName == nil, options: machineOptions,
      searchPlaceholder: text("create.context.searchMachines")
    ))

    // Project, or chat only.
    let project = form.projects.first { $0.id == page.projectId }
    var projectTitle = text("create.context.chat")
    if !page.chat { projectTitle = project?.name ?? text("create.row.selectProject") }
    panel.cards.append(CreatePicker(
      id: "project",
      glyph: page.chat ? .symbol("circle.slash") : projectGlyph(page.projectId),
      title: projectTitle,
      placeholder: !page.chat && project == nil,
      options: form.locked ? [] : projectOptions(form, recent: true, canAddProject: canAddProject),
      searchOptions: form.locked ? nil : projectOptions(form, recent: false, canAddProject: canAddProject),
      searchPlaceholder: text("create.context.searchProjects")
    ))

    if page.local { panel.worktree = page.worktree }
    if page.github { panel.branch = branchPicker(form) }

    if form.deferUnresolved && page.options == nil {
      panel.note = text("native.share.deferred")
    } else if !form.deferUnresolved, let message = page.unavailableMessage {
      panel.note = message
      panel.noteWarning = true
    }
    if let selectedMachine, let cloud = form.cloudDisplayByMachineId[selectedMachine] {
      panel.cloudStatus = cloudStatus(for: cloud)
    }
    return panel
  }

  private static func cloudStatus(for cloud: CloudMachineDisplayInfo) -> CreateCloudStatus? {
    switch cloud.displayState {
    case .asleep, .stopping:
      return CreateCloudStatus(
        machineId: cloud.machineId,
        displayState: cloud.displayState,
        symbol: "moon.fill",
        label: CloudMachineFormatting.sleepingHintLabel(),
        canWake: true,
        isBusy: false,
        isError: false
      )
    case .waking:
      return CreateCloudStatus(
        machineId: cloud.machineId,
        displayState: cloud.displayState,
        symbol: "bolt.fill",
        label: CloudMachineFormatting.wakingIndicatorLabel(),
        canWake: false,
        isBusy: true,
        isError: false
      )
    case .updatingSpec:
      return CreateCloudStatus(
        machineId: cloud.machineId,
        displayState: cloud.displayState,
        symbol: "slider.horizontal.3",
        label: CloudMachineFormatting.updatingSpecIndicatorLabel(),
        canWake: false,
        isBusy: true,
        isError: false
      )
    case .error:
      return CreateCloudStatus(
        machineId: cloud.machineId,
        displayState: cloud.displayState,
        symbol: "exclamationmark.triangle.fill",
        label: cloud.sanitizedLastError ?? CloudMachineFormatting.displayStateLabel(.error),
        canWake: false,
        isBusy: false,
        isError: true
      )
    case .provisioning:
      return CreateCloudStatus(
        machineId: cloud.machineId,
        displayState: cloud.displayState,
        symbol: "cloud",
        label: CloudMachineFormatting.provisionStageLabel(cloud.provisionStage),
        canWake: false,
        isBusy: true,
        isError: false
      )
    case .awake:
      return nil
    }
  }

  private static func branchPicker(_ form: CreateSessionForm) -> CreatePicker {
    let page = form.current
    var title = page.branch
    var placeholder = false
    if title.isEmpty {
      placeholder = true
      if page.branchesLoading { title = text("create.context.branchLoading") }
      else if page.branchesFailed {
        title = text(form.deferUnresolved ? "create.branch.notSynced" : "create.branch.unavailable")
      }
      else { title = text("create.branch.placeholder") }
    }
    let names = (page.branches?.names ?? []).map { CreateOption(id: $0, title: $0, selected: $0 == page.branch) }
    var options = names
    if page.branches?.nextPage != nil && !form.deferUnresolved {
      options.append(CreateOption(
        id: loadMoreOption, title: text(page.branchesLoading ? "common.reading" : "create.context.loadMore"), glyph: .symbol("ellipsis")))
    }
    return CreatePicker(
      id: "branch", glyph: .lody(.branch), title: title, placeholder: placeholder,
      loading: page.branchesLoading && page.branch.isEmpty, options: options, searchOptions: names,
      searchPlaceholder: text("create.context.searchBranches"))
  }

  /// The SF Symbol name for a computer, like the system draws Apple devices: a Mac laptop or
  /// desktop by its name, a PC for Windows, a server for Linux; the generic computer when unknown.
  static func machineSymbol(os: String?, name: String) -> String {
    let lower = name.lowercased()
    switch os {
    case "darwin":
      if lower.contains("macbook") || lower.contains("powerbook") { return "laptopcomputer" }
      if lower.contains("mini") { return "macmini" }
      if lower.contains("studio") { return "macstudio" }
      if lower.contains("mac pro") { return "macpro.gen3" }
      return lower.contains("imac") ? "desktopcomputer" : "laptopcomputer"
    case "win32":
      return "pc"
    case "linux":
      return "server.rack"
    default:
      return "desktopcomputer"
    }
  }

  static func machineGlyph(_ form: CreateSessionForm, _ id: String, name: String) -> CreateGlyph {
    if form.cloudDisplayByMachineId[id] != nil {
      return .symbol("cloud")
    }
    return .symbol(machineSymbol(os: form.machineOs[id], name: name))
  }

  private static func projectGlyph(_ id: String) -> CreateGlyph {
    if id.hasPrefix(CreateSessionSelection.groupPrefix) { return .lody(.projectGroup) }
    return CreateProjectPicker.isGithub(id) ? .repository(String(id.dropFirst("github:".count))) : .lody(.folder)
  }

  /// A project row's second line: GitHub, the folder, or how many repositories a group holds.
  private static func projectSubtitle(_ form: CreateSessionForm, _ project: CreateProject) -> String {
    if let members = form.groupMembers[project.id] {
      return String.localizedStringWithFormat(String(localized: "create.context.groupMembers", bundle: .lody), members)
    }
    return CreateProjectPicker.isGithub(project.id) ? "GitHub" : abbreviated(project.rootPath)
  }

  /// No project first; then recent projects usable on the chosen computer (its local projects
  /// and any GitHub project) and More projects…, or for search every usable project.
  private static func projectOptions(_ form: CreateSessionForm, recent: Bool, canAddProject: Bool) -> [CreateOption] {
    let chat = CreateOption(id: chatOption, title: text("create.context.chat"), glyph: .symbol("circle.slash"), selected: form.current.chat)
    let shown = recent ? recentProjects(form) : form.availableProjects
    var options = [chat] + shown.map { project in
      CreateOption(
        id: project.id, title: project.name,
        subtitle: projectSubtitle(form, project),
        glyph: projectGlyph(project.id), selected: !form.current.chat && project.id == form.current.projectId,
        searchText: project.rootPath)
    }
    if recent {
      options.append(CreateOption(id: moreOption, title: text("create.context.moreProjects"), glyph: .symbol("ellipsis")))
      if !form.deferUnresolved && canAddProject {
        options.append(CreateOption(
          id: addProjectOption,
          title: text("create.context.addProject"),
          glyph: .symbol("folder.badge.plus")
        ))
      }
    }
    return options
  }

  private static func abbreviated(_ path: String) -> String {
    path.replacingOccurrences(of: #"^/(Users|home)/[^/]+"#, with: "~", options: .regularExpression)
  }

  /// Preserve the selected project only while it remains usable on this computer.
  static func recentProjects(_ form: CreateSessionForm) -> [CreateProject] {
    let available = form.availableProjects
    var recent = Array(available.prefix(recentLimit))
    if !form.current.chat, let current = available.first(where: { $0.id == form.current.projectId }), !recent.contains(where: { $0.id == current.id }) {
      recent.insert(current, at: 0)
    }
    return recent
  }

  /// Computers with assistants online plus every computer the workspace knows (including unnamed ones).
  static func allMachines(_ form: CreateSessionForm) -> [(id: String, name: String)] {
    var seen = Set<String>()
    let fallbackName = text("create.machine.unnamed")
    let known = form.knownMachineIds.map { id -> (id: String, name: String) in
      let raw = form.machineNames[id] ?? form.cloudDisplayByMachineId[id]?.displayName
      let name = (raw?.isEmpty == false) ? raw! : fallbackName
      return (id: id, name: name)
    }.sorted { lhs, rhs in
      let order = lhs.name.localizedCompare(rhs.name)
      return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
    }
    return (form.current.machines + known).filter { seen.insert($0.id).inserted }
  }

  /// Computers with an assistant online, read from the full options snapshot (covering every
  /// computer); nil while unknown, so nothing is disabled on a guess.
  private static func onlineMachines(_ form: CreateSessionForm) -> Set<String>? {
    guard form.current.options != nil else { return nil }
    return Set(form.current.machines.map(\.id))
  }

  // MARK: Run configuration

  static func runConfig(_ form: CreateSessionForm) -> [CreatePicker] {
    let page = form.current
    var rows: [CreatePicker] = []
    // Role sits above Agent because a Role answers every row under it (web). Shown whenever the
    // Roles are listed, even with none to pick: then it reads None.
    if form.roles != nil, !page.agents.isEmpty {
      rows.append(roleRow(active: form.activeRole, items: form.roleItems))
    }
    if !page.agents.isEmpty {
      rows.append(CreatePicker(
        id: "agent", glyph: agentGlyph(page.agent?.cliType, page.agent?.agentType), title: page.agent?.name ?? text("create.row.selectAgent"),
        placeholder: page.agent == nil,
        options: page.agents.map { CreateOption(id: $0.key, title: $0.name, glyph: agentGlyph($0.cliType, $0.agentType), selected: $0.key == page.agentKey) }))
    }
    guard let capability = page.capability else { return rows }
    rows += capabilityRunConfigRows(capability: capability, choice: page.choice)
    return rows
  }

  /// Shared Role row for both New Session and in-conversation run-config sheets.
  static func roleRow(active: CreateRoleItem?, items: [CreateRoleItem]) -> CreatePicker {
    // An empty glyph keeps None's title in line with the Roles' emoji.
    let none = CreateOption(id: roleNoneOption, title: text("create.role.none"), glyph: .emoji(""), selected: active == nil)
    return CreatePicker(
      id: "role", glyph: active.map { CreateGlyph.emoji($0.glyph) } ?? .lody(.user),
      title: active?.role.name ?? text("create.role.none"),
      placeholder: active == nil,
      options: [none] + items.map { item in
        CreateOption(
          id: item.role.id, title: item.role.name, subtitle: item.unavailable.map(text) ?? "",
          glyph: .emoji(item.glyph), selected: item.role.id == active?.role.id, disabled: item.unavailable != nil)
      })
  }

  /// Shared Model, Reasoning, Mode, Plan, Fast, and dynamic `config:<id>` rows for both New Session
  /// and in-conversation run-config sheets. When `unresolved` is true (existing conversation still
  /// syncing), every selector shows a neutral loading placeholder with no checkmarks and boolean
  /// toggles are hidden so probed values never masquerade as the conversation's persisted settings.
  static func capabilityRunConfigRows(
    capability: Capability,
    choice: ModelChoice,
    unresolved: Bool = false
  ) -> [CreatePicker] {
    let resolved = CreateLogic.resolveRunConfig(capability, choice)
    let selectedModelId = unresolved ? nil : resolved.selectedModelOptionId
    let selectedEffortId = unresolved ? nil : resolved.resolvedEffort
    var rows: [CreatePicker] = []

    if !capability.models.isEmpty {
      let title = unresolved ? text("common.reading") : CreateModelOptions.modelTitle(capability, resolved)
      rows.append(CreatePicker(
        id: "model", glyph: .symbol("cpu"), title: title, placeholder: unresolved || selectedModelId == nil,
        options: capability.models.map { CreateOption(id: $0.id, title: $0.name, selected: $0.id == selectedModelId) },
        searchPlaceholder: text("create.context.searchModels")))
    }

    if !resolved.efforts.isEmpty {
      let title = unresolved ? text("common.reading") : CreateModelOptions.effortTitle(resolved)
      rows.append(CreatePicker(
        id: "effort", glyph: .symbol("brain"), title: title, placeholder: unresolved || selectedEffortId == nil,
        options: resolved.efforts.map { effort in
          CreateOption(id: effort.id, title: effort.name, selected: effort.id == selectedEffortId)
        }))
    }

    if let permission = resolved.permission, !permission.options.isEmpty {
      let currentId = unresolved ? nil : permission.value
      let current = currentId.flatMap { id in permission.options.first { $0.id == id } }
      let title = unresolved ? text("common.reading") : (current?.name ?? text("create.runConfig.notSet"))
      rows.append(CreatePicker(
        id: "permission", glyph: .symbol("checkmark.shield"), title: title, placeholder: current == nil,
        options: permission.options.map { CreateOption(id: $0.id, title: $0.name, subtitle: $0.description ?? "", selected: $0.id == currentId) }))
    }

    if !unresolved {
      if let plan = resolved.plan {
        rows.append(CreatePicker(id: "plan", glyph: .symbol("checklist"), title: "", toggle: plan.enabled))
      }
      if let fast = resolved.fast {
        rows.append(CreatePicker(id: "fast", glyph: .symbol("bolt"), title: "", toggle: fast.enabled))
      }
    }

    for dynamic in resolved.extraDynamicOptions {
      let option = dynamic.option
      let rowId = "config:" + option.id
      let label = CreateModelOptions.configTitle(option)
      if option.type == "boolean" {
        if !unresolved {
          rows.append(CreatePicker(id: rowId, glyph: .symbol("slider.horizontal.3"), title: "", label: label, toggle: dynamic.value == .bool(true)))
        }
      } else {
        var currentId: String?
        if !unresolved, case .string(let id)? = dynamic.value { currentId = id }
        let matched = currentId.flatMap { id in option.options.first { $0.id == id } }
        let title: String
        if unresolved {
          title = text("common.reading")
        } else if let matched {
          title = CreateModelOptions.configValueTitle(option, matched.id)
        } else if let currentId {
          title = currentId
        } else {
          title = text("create.runConfig.notSet")
        }
        rows.append(CreatePicker(
          id: rowId, glyph: .symbol("slider.horizontal.3"), title: title, label: label,
          placeholder: unresolved || currentId == nil,
          options: option.options.map { item in
            CreateOption(
              id: item.id, title: CreateModelOptions.configValueTitle(option, item.id),
              subtitle: item.description ?? "", selected: item.id == currentId)
          }))
      }
    }
    return rows
  }

  /// Parses a run-config sheet pick (`model`, `effort`, `permission`, `plan`, `fast`, or `config:<id>`)
  /// into a typed `RunConfigMutation`.
  static func runConfigMutation(
    row: String,
    option: String,
    capability: Capability?,
    choice: ModelChoice
  ) -> RunConfigMutation? {
    switch row {
    case "model": return .model(option)
    case "effort": return .effort(option)
    case "permission": return .permission(option)
    case "plan": return .plan(option == toggleOn)
    case "fast": return .fast(option == toggleOn)
    case let id where id.hasPrefix("config:"):
      let configId = String(id.dropFirst("config:".count))
      let configOption = CreateLogic.resolveRunConfig(capability, choice).extraDynamicOptions.first { $0.option.id == configId }?.option
      if configOption?.type == "boolean" {
        return .configOption(id: configId, value: .bool(option == toggleOn))
      }
      return .configOption(id: configId, value: .string(option))
    default:
      return nil
    }
  }

  /// Serializes `ChatComposerOptions` JSON for both New Session and existing conversation composers.
  static func composerOptionsJSON(
    capability: Capability?,
    choice: ModelChoice,
    unresolved: Bool = false,
    agentAsset: String?,
    agentName: String?,
    role: CreateRoleItem?
  ) -> String {
    let resolved = CreateLogic.resolveRunConfig(capability, choice)
    let permission = unresolved ? nil : resolved.permission
    let options = ChatComposerOptions(
      modelId: unresolved ? "" : (resolved.chosenModelId ?? ""),
      effort: unresolved ? "" : (resolved.chosenEffort ?? ""),
      displayModelId: unresolved ? "" : (resolved.resolvedModelId ?? ""),
      displayEffort: unresolved ? "" : (resolved.resolvedEffort ?? ""),
      permissionId: permission?.value ?? "",
      permissions: permission.map { state in
        state.options.map { ChatComposerOption(id: $0.id, title: $0.name, description: $0.description ?? "") }
      },
      fast: unresolved ? nil : resolved.fast?.enabled,
      models: (capability?.models ?? []).map { ChatComposerOption(id: $0.id, title: $0.name) },
      efforts: resolved.efforts.map { ChatComposerOption(id: $0.id, title: $0.name) },
      agentAsset: agentAsset,
      agentName: agentName,
      roleEmoji: unresolved ? nil : role?.glyph,
      roleName: unresolved ? nil : role?.role.name
    )
    guard let data = try? JSONEncoder().encode(options) else { return "{}" }
    return String(decoding: data, as: UTF8.self)
  }

  /// Web's "Recently used" group atop the run-config menu: whole configurations a chat was
  /// started with on this computer, read like the chip (agent or Role · model · effort · mode).
  /// Picking one applies all of it.
  static func recents(_ form: CreateSessionForm) -> [CreateOption] {
    let page = form.current
    let roles = Dictionary(form.roleItems.map { ($0.role.id, $0) }, uniquingKeysWith: { first, _ in first })
    return form.recentRunConfigs.compactMap { item in
      let record = item.record
      guard let agent = page.agents.first(where: { $0.key == record.agentKey }) else { return nil }
      let capability = CreateLogic.capabilityFor(page.options, agent)
      let choice = record.choice
      let model = choice.modelId.map { id in capability?.models.first { $0.id == id }?.name ?? id }
      let mode = CreateLogic.permissionMode(capability, choice).flatMap { permission in
        permission.options.first { $0.id == permission.value }?.name
      }
      let role = record.agentRoleId.flatMap { roles[$0] }
      return CreateOption(
        id: item.key, title: role?.role.name ?? agent.name,
        subtitle: [model, choice.effort, mode].compactMap { $0 }.joined(separator: " · "),
        glyph: role.map { CreateGlyph.emoji($0.glyph) } ?? agentGlyph(agent.cliType, agent.agentType))
    }
  }

  static let recentRow = "recent"
  static let roleNoneOption = "__none__"
  static let toggleOn = "on"
  static let toggleOff = "off"

  private static let runConfigLabels = [
    "role": "create.runConfig.role",
    "agent": "create.runConfig.agent", "model": "create.runConfig.model",
    "effort": "create.runConfig.reasoning", "permission": "create.runConfig.mode",
    "plan": "create.runConfig.plan", "fast": "create.runConfig.fast",
  ]

  static func runConfigLabel(_ id: String) -> String { text(runConfigLabels[id] ?? "create.runConfig.mode") }

  static func agentGlyph(_ cliType: String?, _ agentType: String?) -> CreateGlyph {
    switch LodyAgentIcon.mark(cliType: cliType, agentType: agentType) {
    case .asset(let name): .asset(name)
    case .terminal: .lody(.terminal)
    case .generic: .lody(.agent)
    }
  }
}

// MARK: - State

/// Drives the SwiftUI context panel and run-config sheet from the UIKit controller.
@MainActor
final class CreatePanelState: ObservableObject {
  @Published var panel = CreatePanel()
  @Published var runConfig: [CreatePicker] = []
  /// Recently used configurations atop the run-config sheet; empty hides the group.
  @Published var recents: [CreateOption] = []
  /// The one expanded list on the page, and separately in the sheet.
  @Published var open: String? {
    didSet { if oldValue != open { onOpenChange?(open != nil) } }
  }
  @Published var openInSheet: String?
  /// "Refresh <agent>" at the foot of the sheet's Agent list; nil hides it.
  @Published var agentRefresh: CreateAgentRefresh?
  var onPick: (String, String) -> Void = { _, _ in }
  var onRefreshAgent: () -> Void = {}
  var onWorktree: (Bool) -> Void = { _ in }
  var onWakeCloud: (String) -> Void = { _ in }
  var onCollapsedHeight: ((CGFloat) -> Void)?
  var onOpenChange: ((Bool) -> Void)?
}

// MARK: - Page panel

struct CreateContextPanel: View {
  @ObservedObject var state: CreatePanelState
  @State private var cardHeights: [String: CGFloat] = [:]
  @State private var branchRowHeight: CGFloat = 0
  @State private var cloudRowHeight: CGFloat = 0
  @State private var noteHeight: CGFloat = 0

  private var collapsedHeight: CGFloat {
    var heights: [CGFloat] = []
    for card in state.panel.cards {
      if let height = cardHeights[card.id], height > 0 { heights.append(height) }
    }
    if (state.panel.worktree != nil || state.panel.branch != nil), branchRowHeight > 0 {
      heights.append(branchRowHeight)
    }
    if state.panel.cloudStatus != nil, cloudRowHeight > 0 {
      heights.append(cloudRowHeight)
    }
    if !state.panel.note.isEmpty, noteHeight > 0 {
      heights.append(noteHeight)
    }
    guard !heights.isEmpty else { return 0 }
    return heights.reduce(0, +) + CGFloat(max(0, heights.count - 1)) * LodySpacing.sm + LodySpacing.md
  }

  var body: some View {
    GeometryReader { geometry in
      ScrollView {
        VStack(spacing: 0) {
          Spacer(minLength: 0)
          VStack(alignment: .leading, spacing: LodySpacing.sm) {
            ForEach(state.panel.cards) { picker in
              VStack(spacing: 0) {
                PickerFace(picker: picker, prominent: true) { toggle(picker.id) }
                  .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    if abs((cardHeights[picker.id] ?? 0) - height) > 0.5 { cardHeights[picker.id] = height }
                  }
                list(picker)
              }
            }
            if state.panel.worktree != nil || state.panel.branch != nil { branchLine }
            if let status = state.panel.cloudStatus {
              cloudRow(status)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                  if abs(cloudRowHeight - height) > 0.5 { cloudRowHeight = height }
                }
            }
            if !state.panel.note.isEmpty {
              noteRow
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                  if abs(noteHeight - height) > 0.5 { noteHeight = height }
                }
            }
          }
          .padding(.horizontal, LodyLayout.screenPaddingX)
          .padding(.bottom, LodySpacing.md)
        }
        .frame(minHeight: geometry.size.height, alignment: .bottom)
        .background {
          Color.clear.contentShape(Rectangle()).onTapGesture { state.open = nil }
        }
      }
      .scrollBounceBehavior(.basedOnSize)
      .lodyScrollAnchor(.bottom)
    }
    .onChange(of: collapsedHeight) { height in state.onCollapsedHeight?(height) }
    .onAppear { if collapsedHeight > 0 { state.onCollapsedHeight?(collapsedHeight) } }
  }

  private func cloudRow(_ status: CreateCloudStatus) -> some View {
    HStack(spacing: LodySpacing.sm) {
      if status.isBusy {
        ProgressView()
          .controlSize(.small)
      } else {
        Image(systemName: status.symbol)
          .font(.system(size: LodyIconSize.xs))
          .foregroundStyle(status.isError ? LodyColor.warningDefault : LodyColor.textSecondary)
      }
      Text(status.label)
        .lodyTextStyle(.footnote)
        .foregroundStyle(status.isError ? LodyColor.warningDefault : LodyColor.textSecondary)
        .lineLimit(2)
      Spacer(minLength: LodySpacing.xs)
      if status.canWake {
        Button { state.onWakeCloud(status.machineId) } label: {
          Text(CloudMachineFormatting.wakeActionLabel())
            .lodyTextStyle(.caption)
            .fontWeight(.medium)
            .padding(.horizontal, LodySpacing.sm)
            .padding(.vertical, 5)
        }
        .foregroundStyle(LodyColor.textPrimary)
        .lodyGlass(interactive: true, in: Capsule())
      }
    }
    .padding(.horizontal, LodySpacing.xs)
  }

  private var noteRow: some View {
    note
  }

  private var note: some View {
    Text(state.panel.note)
      .lodyTextStyle(.footnote)
      .foregroundStyle(state.panel.noteWarning ? LodyColor.warningDefault : LodyColor.textTertiary)
      .padding(.horizontal, LodySpacing.xs)
  }

  private var branchLine: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: LodySpacing.md) {
        if let worktree = state.panel.worktree {
          Button { state.onWorktree(!worktree) } label: {
            HStack(spacing: LodySpacing.md) {
              Image(systemName: worktree ? "checkmark.square.fill" : "square")
                .font(.system(size: LodyIconSize.md))
                .frame(width: LodyIconSize.md, height: LodyIconSize.md)
                .foregroundStyle(worktree ? LodyColor.accentDefault : LodyColor.iconTertiary)
              Text(String(localized: "create.context.worktree", bundle: .lody))
                .lodyTextStyle(.body)
                .foregroundStyle(LodyColor.textSecondary)
            }
            .padding(.horizontal, LodySpacing.xs)
            .frame(minHeight: LodySize.touchTarget)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityAddTraits(worktree ? [.isButton, .isSelected] : .isButton)
        }
        if let branch = state.panel.branch {
          PickerFace(picker: branch, prominent: false) { toggle(branch.id) }
        }
        Spacer(minLength: 0)
      }
      .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
        if abs(branchRowHeight - height) > 0.5 { branchRowHeight = height }
      }
      if let branch = state.panel.branch { list(branch) }
    }
  }

  private func list(_ picker: CreatePicker) -> some View {
    CreateInlineOptions(picker: picker, expanded: state.open == picker.id) { id in
      if id != CreateSessionContext.loadMoreOption { state.open = nil }
      state.onPick(picker.id, id)
    }
  }

  private func toggle(_ id: String) { state.open = state.open == id ? nil : id }
}

/// Keep the measured list mounted so its height and the trigger's position interpolate in
/// the same layout transaction. Clipping prevents options appearing ahead of that movement.
private struct CreateInlineOptions: View {
  let picker: CreatePicker
  let expanded: Bool
  let onPick: (String) -> Void
  @State private var contentHeight: CGFloat = 0

  var body: some View {
    OptionList(picker: picker, onPick: onPick)
      .fixedSize(horizontal: false, vertical: true)
      .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
      .padding(.top, LodySpacing.xs)
      .modifier(CreateOptionsReveal(height: expanded ? contentHeight + LodySpacing.xs : 0))
      .animation(.smooth(duration: 0.22), value: expanded)
      .allowsHitTesting(expanded)
      .accessibilityHidden(!expanded)
  }
}

private struct CreateOptionsReveal: AnimatableModifier {
  nonisolated var height: CGFloat
  nonisolated var animatableData: CGFloat {
    get { height }
    set { height = newValue }
  }

  func body(content: Content) -> some View {
    content.frame(height: max(0, height), alignment: .top)
      .clipped()
      .transaction { $0.animation = nil }
  }
}

/// A picker's closed face: a filled full-width card (computer, project) or a plain line (branch).
private struct PickerFace: View {
  let picker: CreatePicker
  let prominent: Bool
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      HStack(spacing: LodySpacing.md) {
        if picker.loading { ProgressView().controlSize(.small) } else { GlyphView(glyph: picker.glyph, size: LodyIconSize.md) }
        Text(picker.title)
          .lodyTextStyle(.body)
          .foregroundStyle(picker.placeholder ? LodyColor.textTertiary : LodyColor.textPrimary)
          .lineLimit(1)
          .truncationMode(.middle)
          .frame(maxWidth: prominent ? .infinity : nil, alignment: .leading)
        if !picker.options.isEmpty {
          Image(systemName: "chevron.up.chevron.down")
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(LodyColor.iconTertiary)
        }
      }
      .padding(.horizontal, LodySpacing.xs)
      .frame(minHeight: prominent ? LodySize.controlLg : LodySize.controlMd)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(picker.options.isEmpty)
    .accessibilityValue(picker.title)
  }
}

/// The expanded options: optional search, then rows with a check on the selected one.
struct OptionList: View {
  let picker: CreatePicker
  var expandsToContent = false
  let onPick: (String) -> Void
  @State private var query = ""

  private var shown: [CreateOption] {
    let term = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !term.isEmpty else { return picker.options }
    return (picker.searchOptions ?? picker.options).filter {
      "\($0.title) \($0.subtitle) \($0.searchText)".lowercased().contains(term)
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      if picker.searchable {
        HStack(spacing: LodySpacing.sm) {
          LodyIcon.search.image.resizable().renderingMode(.template)
            .frame(width: LodyIconSize.sm, height: LodyIconSize.sm)
            .foregroundStyle(LodyColor.iconTertiary)
          TextField(picker.searchPlaceholder, text: $query)
            .lodyTextStyle(.body)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        }
        .padding(.horizontal, LodySpacing.xs)
        .frame(minHeight: LodySize.controlMd)
      }
      if expandsToContent {
        VStack(spacing: 0) { optionRows }
      } else {
        ScrollView {
          LazyVStack(spacing: 0) { optionRows }
        }
        .frame(height: min(280, CGFloat(shown.count) * LodySize.listRow))
      }
    }
  }

  private var optionRows: some View {
    ForEach(shown) { option in
      Button { onPick(option.id) } label: { row(option) }
        .buttonStyle(.plain)
        .disabled(option.disabled)
    }
  }

  private func row(_ option: CreateOption) -> some View {
    HStack(spacing: LodySpacing.md) {
      if let glyph = option.glyph { GlyphView(glyph: glyph, size: LodyIconSize.md) }
      VStack(alignment: .leading, spacing: 0) {
        Text(option.title).lodyTextStyle(.body).lineLimit(1)
          .foregroundStyle(option.disabled ? LodyColor.textTertiary : LodyColor.textPrimary)
        if !option.subtitle.isEmpty {
          Text(option.subtitle).lodyTextStyle(.footnote).lineLimit(1).truncationMode(.middle)
            .foregroundStyle(LodyColor.textTertiary)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      if option.selected {
        LodyIcon.check.image.resizable().renderingMode(.template)
          .frame(width: LodyIconSize.sm, height: LodyIconSize.sm)
          .foregroundStyle(LodyColor.accentFg)
      }
    }
    .padding(.horizontal, LodySpacing.xs)
    .frame(minHeight: LodySize.listRow)
    .contentShape(Rectangle())
    .accessibilityAddTraits(option.selected ? [.isButton, .isSelected] : .isButton)
  }
}

struct GlyphView: View {
  let glyph: CreateGlyph
  let size: CGFloat

  var body: some View {
    switch glyph {
    case .repository(let name):
      RepositoryIcon(repository: name, size: size, opacity: 0.8)
    case .lody(let icon):
      icon.image.resizable().renderingMode(.template).frame(width: size, height: size).foregroundStyle(LodyColor.iconSecondary)
    case .asset(let name):
      Image(name, bundle: .main).resizable().scaledToFit().frame(width: size, height: size)
    case .symbol(let name):
      Image(systemName: name).font(.system(size: size * 0.8)).frame(width: size, height: size).foregroundStyle(LodyColor.iconSecondary)
    case .emoji(let glyph):
      Text(glyph).font(.system(size: size * 0.85)).frame(width: size, height: size).accessibilityHidden(true)
    }
  }
}

// MARK: - Run configuration sheet

/// Web's `MobileRunConfigSheet`: labelled rows whose value expands its options in place.
struct CreateRunConfigSheet: View {
  @ObservedObject var state: CreatePanelState
  var title: String = String(localized: "create.runConfig.title", bundle: .lody)
  var onHeightChange: (CGFloat) -> Void = { _ in }

  var body: some View {
    ScrollView {
      VStack(spacing: LodySpacing.md) {
        Text(title)
          .lodyTextStyle(.headline)
          .foregroundStyle(LodyColor.textPrimary)
          .padding(.top, LodySpacing.xl)
        VStack(spacing: LodySpacing.sm) {
          if !state.recents.isEmpty { recentGroup }
          ForEach(state.runConfig) { row in
            VStack(spacing: LodySpacing.xs) {
              rowFace(row)
              if state.openInSheet == row.id {
                VStack(spacing: 0) {
                  OptionList(picker: row, expandsToContent: true) { id in
                    state.openInSheet = nil
                    state.onPick(row.id, id)
                  }
                  if row.id == "agent", let refresh = state.agentRefresh {
                    AgentRefreshRow(refresh: refresh, onRefresh: state.onRefreshAgent)
                  }
                }
                .transition(.lodyBlurReplace)
              }
            }
          }
        }
        .padding(.horizontal, LodyLayout.screenPaddingX)
        .padding(.bottom, LodySpacing.lg)
        .animation(.smooth(duration: 0.3), value: state.openInSheet)
      }
      .frame(maxWidth: .infinity)
      .onGeometryChange(for: CGFloat.self) { geometry in
        geometry.size.height
      } action: { height in
        guard !state.runConfig.isEmpty || !state.recents.isEmpty else { return }
        onHeightChange(height)
      }
    }
    .frame(maxWidth: .infinity)
    .background(LodyColor.bgBase.ignoresSafeArea())
  }

  /// Terminal "run it like this" rows: a pick applies the whole configuration and closes nothing
  /// else open, like web's group above Agent / Model / Reasoning.
  private var recentGroup: some View {
    VStack(alignment: .leading, spacing: 0) {
      Text(String(localized: "create.runConfig.recent", bundle: .lody))
        .lodyTextStyle(.footnote)
        .foregroundStyle(LodyColor.textTertiary)
        .padding(.bottom, LodySpacing.xs)
      OptionList(
        picker: CreatePicker(id: CreateSessionContext.recentRow, glyph: .symbol("clock"), title: "", options: state.recents),
        expandsToContent: true
      ) { id in
        state.openInSheet = nil
        state.onPick(CreateSessionContext.recentRow, id)
      }
      Divider().padding(.top, LodySpacing.xs)
    }
    .accessibilityIdentifier("run-config-recent")
  }

  @ViewBuilder
  private func rowFace(_ row: CreatePicker) -> some View {
    let label = row.label ?? CreateSessionContext.runConfigLabel(row.id)
    if let on = row.toggle {
      Toggle(isOn: Binding(get: { on }, set: { state.onPick(row.id, $0 ? CreateSessionContext.toggleOn : CreateSessionContext.toggleOff) })) {
        Text(label)
          .lodyTextStyle(.subhead)
          .foregroundStyle(LodyColor.textSecondary)
      }
      .tint(LodyColor.accentDefault)
      .frame(minHeight: LodySize.controlMd)
      .padding(.vertical, LodySpacing.xs)
      .accessibilityIdentifier("run-config-" + row.id)
    } else {
      listFace(row, label: label)
    }
  }

  private func listFace(_ row: CreatePicker, label: String) -> some View {
    HStack(spacing: LodySpacing.md) {
      Text(label)
        .lodyTextStyle(.subhead)
        .foregroundStyle(LodyColor.textSecondary)
        .frame(width: 96, alignment: .leading)
      Button { state.openInSheet = state.openInSheet == row.id ? nil : row.id } label: {
        HStack(spacing: LodySpacing.sm) {
          if row.id == "agent" || row.id == "permission" || (row.id == "role" && !row.placeholder) {
            GlyphView(glyph: row.glyph, size: LodyIconSize.sm)
          }
          Text(row.title).lodyTextStyle(.body).lineLimit(1)
            .foregroundStyle(valueColor(row))
          // The value is a choice only with options: a quiet disclosure says so, turning while its
          // list is open in place; a fixed line (the conversation's locked Agent) has none.
          if row.id == "agent", state.agentRefresh?.running == true, state.openInSheet != row.id {
            ProgressView()
              .controlSize(.small)
              .accessibilityHidden(true)
          }
          if !row.options.isEmpty {
            Image(systemName: "chevron.down")
              .font(.system(size: 12, weight: .semibold))
              .foregroundStyle(LodyColor.iconTertiary)
              .rotationEffect(.degrees(state.openInSheet == row.id ? 180 : 0))
              .accessibilityHidden(true)
          }
          Spacer(minLength: 0)
        }
        .frame(minHeight: LodySize.controlMd)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .disabled(row.options.isEmpty)
      .accessibilityLabel(label)
      .accessibilityValue(row.title)
      .accessibilityIdentifier("run-config-" + row.id)
    }
    .padding(.vertical, LodySpacing.xs)
  }

  private func valueColor(_ row: CreatePicker) -> Color {
    if row.placeholder { return LodyColor.textTertiary }
    return row.options.isEmpty ? LodyColor.textSecondary : LodyColor.textPrimary
  }
}

/// The Agent list's last line, set apart from the agents by a hairline: an action, not an option.
/// It re-reads the selected agent's models and modes on its computer; while that runs the glyph
/// turns into a spinner, the progress reads underneath and the line cannot be tapped again.
private struct AgentRefreshRow: View {
  let refresh: CreateAgentRefresh
  let onRefresh: () -> Void

  // PlainButtonStyle also dims the progress text when the button is disabled.
  private struct RefreshStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
      configuration.label.opacity(configuration.isPressed ? 0.5 : 1)
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      Divider().padding(.vertical, LodySpacing.xs)
      Button(action: onRefresh) {
        HStack(spacing: LodySpacing.md) {
          ZStack {
            if refresh.running {
              ProgressView().controlSize(.small).tint(LodyColor.iconSecondary)
            } else {
              Image(systemName: "arrow.clockwise")
                .font(.system(size: LodyIconSize.md * 0.75, weight: .medium))
                .foregroundStyle(refresh.disabled ? LodyColor.iconTertiary : LodyColor.iconSecondary)
            }
          }
          .frame(width: LodyIconSize.md, height: LodyIconSize.md)
          VStack(alignment: .leading, spacing: 0) {
            Text(refresh.title).lodyTextStyle(.body).lineLimit(1)
              .foregroundStyle(refresh.disabled ? LodyColor.textTertiary : LodyColor.textPrimary)
            if !refresh.detail.isEmpty {
              Text(refresh.detail).lodyTextStyle(.footnote).lineLimit(1).truncationMode(.middle)
                .monospacedDigit()
                .foregroundStyle(LodyColor.textSecondary)
                .contentTransition(.numericText())
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, LodySpacing.xs)
        // A compact floating sheet scales its contents down slightly on iPhone.
        .frame(minHeight: LodySize.controlLg)
        .contentShape(Rectangle())
        .animation(.smooth(duration: 0.2), value: refresh)
      }
      .buttonStyle(RefreshStyle())
      .disabled(refresh.running || refresh.disabled)
      .accessibilityLabel(refresh.title)
      .accessibilityValue(refresh.detail)
      .accessibilityIdentifier("run-config-agent-refresh")
    }
  }
}

@MainActor
final class CreateRunConfigSheetController: UIHostingController<CreateRunConfigSheet> {
  static let minimumDetentHeight: CGFloat = LodySpacing.xl + LodySize.controlMd + LodySpacing.md
    + (LodySize.controlMd + LodySpacing.xs * 2) + LodySpacing.lg

  let state: CreatePanelState
  var onDismissed: (() -> Void)?
  private(set) var isDismissPending = false
  private var didNotifyDismissed = false
  private(set) var contentHeight: CGFloat

  var isActive: Bool {
    !isDismissPending && !isBeingDismissed && !didNotifyDismissed
  }

  init(
    state: CreatePanelState,
    title: String = String(localized: "create.runConfig.title", bundle: .lody),
    detentIdentifier: String = "runConfigContent"
  ) {
    self.state = state
    let rowCount = max(1, state.runConfig.count + state.recents.count)
    let estimated = CGFloat(rowCount) * (LodySize.controlMd + LodySpacing.xs * 2)
      + LodySpacing.xl + LodySize.controlMd + LodySpacing.lg
    contentHeight = max(estimated, Self.minimumDetentHeight)
    super.init(rootView: CreateRunConfigSheet(state: state, title: title))
    modalPresentationStyle = .pageSheet
    rootView = CreateRunConfigSheet(state: state, title: title) { [weak self] height in
      guard let self, height > 0, !self.isDismissPending, !self.isBeingDismissed else { return }
      let clamped = max(height, Self.minimumDetentHeight)
      guard abs(self.contentHeight - clamped) > 1 else { return }
      self.contentHeight = clamped
      guard self.presentingViewController != nil else { return }
      self.sheetPresentationController?.animateChanges {
        self.sheetPresentationController?.invalidateDetents()
      }
    }
    if let presentation = sheetPresentationController {
      presentation.detents = [.custom(identifier: .init(detentIdentifier)) { [weak self] context in
        let desired = max(self?.contentHeight ?? Self.minimumDetentHeight, Self.minimumDetentHeight)
        return min(desired, context.maximumDetentValue)
      }]
      presentation.prefersGrabberVisible = true
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = LodyUIColor.bgBase
  }

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    if isBeingDismissed || presentingViewController == nil {
      notifyDismissed()
    }
  }

  private func notifyDismissed() {
    guard !didNotifyDismissed else { return }
    didNotifyDismissed = true
    let callback = onDismissed
    onDismissed = nil
    callback?()
  }

  func dismissCleanly(animated: Bool = UIView.areAnimationsEnabled, completion: (() -> Void)? = nil) {
    isDismissPending = true
    state.openInSheet = nil
    let finish = { [weak self] in
      self?.notifyDismissed()
      completion?()
    }
    if isBeingDismissed {
      if let coordinator = transitionCoordinator,
         coordinator.animate(alongsideTransition: nil, completion: { _ in finish() }) {
        return
      }
      DispatchQueue.main.async { finish() }
      return
    }
    let performDismiss = { [weak self] in
      guard let self else {
        finish()
        return
      }
      guard !self.isBeingDismissed, let presenter = self.presentingViewController else {
        finish()
        return
      }
      presenter.dismiss(animated: animated, completion: finish)
    }
    if let coordinator = transitionCoordinator,
       coordinator.animate(alongsideTransition: nil, completion: { _ in
         DispatchQueue.main.async(execute: performDismiss)
       }) {
      return
    }
    if isBeingPresented {
      DispatchQueue.main.async(execute: performDismiss)
      return
    }
    performDismiss()
  }
}

private extension View {
  /// `defaultScrollAnchor` is iOS 17; earlier systems keep the top anchor.
  @ViewBuilder
  func lodyScrollAnchor(_ anchor: UnitPoint) -> some View {
    if #available(iOS 17.0, *) {
      defaultScrollAnchor(anchor)
    } else {
      self
    }
  }
}

private extension AnyTransition {
  /// `blurReplace` is iOS 17; earlier systems fall back to opacity.
  static var lodyBlurReplace: AnyTransition {
    if #available(iOS 17.0, *) { return AnyTransition(BlurReplaceTransition(configuration: .downUp)) }
    return .opacity
  }
}
