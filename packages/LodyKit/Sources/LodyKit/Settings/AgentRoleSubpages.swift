import LodyCore
import LodyDesignSystem
import UIKit

// MARK: - Level 3: Searchable Model Picker

/// Searchable native list for selecting a Role target's pinned model.
@MainActor
final class AgentRoleModelPickerController: UIViewController {
  private let list = LodyGroupedList(frame: .zero)
  private let models: [CapabilityChoice]
  private let selectedId: String?
  private let onSelect: @MainActor (String) -> Void
  private var query = ""

  init(
    models: [CapabilityChoice],
    selectedId: String?,
    onSelect: @escaping @MainActor (String) -> Void
  ) {
    self.models = models
    self.selectedId = selectedId
    self.onSelect = onSelect
    super.init(nibName: nil, bundle: nil)
    title = String(localized: "create.runConfig.model", bundle: .lody)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    SettingsPage.host(list, in: self) { [weak self] name, body in
      self?.handle(name, body)
    }
    if models.count > 6 {
      list.setSearchPlaceholder(AgentRoleSections.text("searchModels"))
    }
    render()
  }

  private func handle(_ name: String, _ body: [String: Any]) {
    if name == "searchChange" {
      query = (body["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      render()
      return
    }
    guard name == "rowPress",
          let id = body["id"] as? String,
          let model = models.first(where: { "model:\($0.id)" == id }) else { return }
    onSelect(model.id)
    LodyShell.shared.close(from: self)
  }

  private func render() {
    let filtered: [CapabilityChoice]
    if query.isEmpty {
      filtered = models
    } else {
      let needle = query.lowercased()
      filtered = models.filter {
        $0.name.lowercased().contains(needle)
          || $0.id.lowercased().contains(needle)
          || ($0.description?.lowercased().contains(needle) == true)
      }
    }
    var section = LodyListSection()
    section.id = "models"
    section.rows = filtered.map { model in
      var row = LodyListRow()
      row.id = "model:\(model.id)"
      row.title = model.name
      row.subtitle = model.description ?? ""
      row.image = "cpu"
      row.imageAsset = LodyAgentIcon.asset(modelId: model.id, name: model.name) ?? ""
      row.action = true
      row.selected = model.id == selectedId
      if model.id == selectedId {
        row.trailingSymbol = "checkmark"
        row.trailingSymbolLabel = String(localized: "common.selected", bundle: .lody)
      }
      return row
    }
    list.setPlaceholder(filtered.isEmpty ? AgentRoleSections.text("noMatchingModels") : "")
    list.setSections(filtered.isEmpty ? [] : [section], animated: false)
  }
}

// MARK: - Level 3: Agent Config Picker

/// Branded native picker for selecting an Agent Config on a machine.
@MainActor
final class AgentRoleAgentPickerController: UIViewController {
  private let list = LodyGroupedList(frame: .zero)
  private let agents: [AgentRoleAgent]
  private let selectedId: String?
  private let onSelect: @MainActor (AgentRoleAgent) -> Void
  private var query = ""

  init(
    machineName: String,
    agents: [AgentRoleAgent],
    selectedId: String?,
    onSelect: @escaping @MainActor (AgentRoleAgent) -> Void
  ) {
    self.agents = agents
    self.selectedId = selectedId
    self.onSelect = onSelect
    super.init(nibName: nil, bundle: nil)
    title = machineName.isEmpty ? AgentRoleSections.text("agent") : machineName
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    SettingsPage.host(list, in: self) { [weak self] name, body in
      self?.handle(name, body)
    }
    if agents.count > 6 {
      list.setSearchPlaceholder(AgentProviderSections.text("searchPlaceholder"))
    }
    render()
  }

  private func handle(_ name: String, _ body: [String: Any]) {
    if name == "searchChange" {
      query = (body["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      render()
      return
    }
    guard name == "rowPress",
          let id = body["id"] as? String,
          let agent = agents.first(where: { "agent:\($0.id)" == id }) else { return }
    onSelect(agent)
    LodyShell.shared.close(from: self)
  }

  private func render() {
    let filtered: [AgentRoleAgent]
    if query.isEmpty {
      filtered = agents
    } else {
      let needle = query.lowercased()
      filtered = agents.filter {
        $0.name.lowercased().contains(needle)
          || ($0.agentType?.lowercased().contains(needle) == true)
      }
    }
    var section = LodyListSection()
    section.id = "agents"
    section.rows = filtered.map { agent in
      var row = LodyListRow()
      row.id = "agent:\(agent.id)"
      row.title = agent.name
      let kindLabel = LodyAgentIcon.displayName(cliType: agent.cliType, agentType: agent.agentType)
      if kindLabel != agent.name { row.subtitle = kindLabel }
      row.image = agent.cliType == "custom" ? "terminal" : "sparkles"
      row.imageAsset = LodyAgentIcon.asset(cliType: agent.cliType, agentType: agent.agentType) ?? ""
      row.action = true
      row.selected = agent.id == selectedId
      if agent.id == selectedId {
        row.trailingSymbol = "checkmark"
        row.trailingSymbolLabel = String(localized: "common.selected", bundle: .lody)
      }
      return row
    }
    list.setPlaceholder(filtered.isEmpty ? AgentProviderSections.text("noMatchingTypes") : "")
    list.setSections(filtered.isEmpty ? [] : [section], animated: false)
  }
}

// MARK: - Level 3: Role Prompt / Instructions Editor

/// Distraction-free full-screen editor for the Role's system prompt prefix (mirrors `AgentProviderPromptController`).
@MainActor
final class AgentRolePromptController: LodyFormController {
  private let draft: AgentRoleDraft
  private let editable: Bool
  private lazy var textView = LodyFormTextView(
    id: "role-prompt-input",
    label: AgentRoleSections.text("prompt"),
    text: draft.promptPrefix,
    limit: 32000,
    minHeight: 300
  )
  private let counterLabel = LodyFormGroup.caption(color: .lodyTertiary, size: 12)
  private lazy var copyItem = Self.barButton(symbol: "doc.on.doc", label: String(localized: "common.copy", bundle: .lody)) { [weak self] in
    guard let text = self?.draft.promptPrefix, !text.isEmpty else { return }
    UIPasteboard.general.string = text
    LodyToastOverlay.shared.show(message: String(localized: "native.chat.copied", bundle: .lody), kind: .neutral)
  }
  private lazy var clearItem = Self.barButton(symbol: "trash", label: AgentProviderSections.text("clear")) { [weak self] in
    guard let self, self.editable else { return }
    self.textView.replaceText("")
    self.draft.promptPrefix = ""
    self.draft.notifyChanged()
    self.renderBarItems()
  }

  init(draft: AgentRoleDraft, editable: Bool) {
    self.draft = draft
    self.editable = editable
    super.init(nibName: nil, bundle: nil)
    title = AgentRoleSections.text("prompt")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    textView.isEditable = editable
    textView.changed = { [weak self] in
      guard let self else { return }
      self.draft.promptPrefix = self.textView.text
      self.draft.notifyChanged()
      self.renderBarItems()
    }
    stack.addArrangedSubview(LodyFormGroup(textView))
    counterLabel.textAlignment = .right
    stack.addArrangedSubview(LodyFormGroup.inset(counterLabel))
    renderBarItems()
  }

  override func didMove(toParent parent: UIViewController?) {
    super.didMove(toParent: parent)
    renderBarItems()
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    if editable, draft.promptPrefix.isEmpty { textView.becomeFirstResponder() }
  }

  private func renderBarItems() {
    let count = draft.promptPrefix.utf16.count
    counterLabel.text = "\(count) / 32,000"
    let hasText = !draft.promptPrefix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    copyItem.isEnabled = hasText
    clearItem.isEnabled = editable && hasText
    var items = [copyItem]
    if editable { items.append(clearItem) }
    header?.rightBarButtonItems = items
  }
}
