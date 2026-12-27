import LodyCore
import UIKit

// MARK: - Level 3: Title Generation

/// Native grouped editor for automatic conversation title generation options (Model, Mode, and
/// boolean flags). Unset options display no default label; edits apply immediately to the draft.
@MainActor
final class AgentProviderTitleGenController: LodyFormController {
  private let draft: AgentProviderDraft
  private let editable: Bool
  private let contentStack = UIStackView()

  init(draft: AgentProviderDraft, editable: Bool) {
    self.draft = draft
    self.editable = editable
    super.init(nibName: nil, bundle: nil)
    title = AgentProviderSections.text("titleGeneration")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    contentStack.axis = .vertical
    contentStack.spacing = LodyDesign.Rail.groupGap
    stack.addArrangedSubview(contentStack)
    render()
  }

  private func render() {
    contentStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
    var rows: [UIView] = []
    for option in draft.titleOptions {
      let button = UIButton.lodyFormPicker("title-picker:\(option.id)")
      button.isEnabled = editable
      let choices = draft.titleChoices(for: option)
      let current = draft.titleValues[option.id]
      let selectedLabel = choices.first(where: { $0.value == current })?.name ?? "—"
      button.configuration?.title = selectedLabel
      var actions: [UIAction] = []
      if current != nil {
        actions.append(UIAction(title: AgentProviderSections.text("clear"), attributes: .destructive) { [weak self] _ in
          guard let self else { return }
          self.draft.titleValues.removeValue(forKey: option.id)
          self.draft.titleChanged = true
          self.draft.notifyChanged()
          self.render()
        })
      }
      actions.append(contentsOf: choices.map { choice in
        UIAction(title: choice.name, state: current == choice.value ? .on : .off) { [weak self] _ in
          guard let self else { return }
          self.draft.titleValues[option.id] = choice.value
          self.draft.titleChanged = true
          self.draft.notifyChanged()
          self.render()
        }
      })
      button.menu = UIMenu(children: actions)
      rows.append(LodyFormRow(label: draft.titleOptionName(option), content: button, picker: true))
    }
    if !rows.isEmpty {
      contentStack.addArrangedSubview(LodyFormGroup(rows: rows))
    }
    if editable, !draft.titleValues.isEmpty {
      let clearRow = LodyFormValueRow(
        id: "title-clear",
        title: AgentProviderSections.text("clear"),
        symbol: "trash",
        destructive: true
      )
      clearRow.update(chevron: false)
      clearRow.addAction(UIAction { [weak self] _ in
        guard let self else { return }
        self.draft.titleValues.removeAll()
        self.draft.titleChanged = true
        self.draft.notifyChanged()
        self.render()
      }, for: .touchUpInside)
      contentStack.addArrangedSubview(LodyFormGroup(clearRow))
    }
  }
}

// MARK: - Level 3: Shared Prompt Editor

/// Full-screen prompt editor shared by Agent Providers (custom prompt) and Agent Roles (instructions),
/// with Copy, Clear, and optional character counter.
@MainActor
final class LodyPromptEditorController: LodyFormController {
  private let inputId: String
  private let promptTitle: String
  private let editable: Bool
  private let limit: Int
  private let showsCounter: Bool
  private let read: () -> String
  private let write: (String) -> Void
  private lazy var textView = LodyFormTextView(
    id: inputId,
    label: promptTitle,
    text: read(),
    limit: limit,
    minHeight: 280
  )
  private let counterLabel = LodyFormGroup.caption(color: .lodyTertiary, size: 12)
  private lazy var copyItem = Self.barButton(symbol: "doc.on.doc", label: String(localized: "common.copy", bundle: .lody)) { [weak self] in
    guard let text = self?.read(), !text.isEmpty else { return }
    UIPasteboard.general.string = text
    LodyToastOverlay.shared.show(message: String(localized: "native.chat.copied", bundle: .lody), kind: .neutral)
  }
  private lazy var clearItem = Self.barButton(symbol: "trash", label: AgentProviderSections.text("clear")) { [weak self] in
    guard let self, self.editable else { return }
    self.textView.replaceText("")
    self.write("")
    self.renderBarItems()
  }

  init(
    id: String,
    title: String,
    editable: Bool,
    limit: Int = 32000,
    showsCounter: Bool = false,
    read: @escaping () -> String,
    write: @escaping (String) -> Void
  ) {
    self.inputId = id
    self.promptTitle = title
    self.editable = editable
    self.limit = limit
    self.showsCounter = showsCounter
    self.read = read
    self.write = write
    super.init(nibName: nil, bundle: nil)
    self.title = title
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    textView.isEditable = editable
    textView.changed = { [weak self] in
      guard let self else { return }
      self.write(self.textView.text)
      self.renderBarItems()
    }
    stack.addArrangedSubview(LodyFormGroup(textView))
    if showsCounter {
      counterLabel.textAlignment = .right
      stack.addArrangedSubview(LodyFormGroup.inset(counterLabel))
    }
    renderBarItems()
  }

  override func didMove(toParent parent: UIViewController?) {
    super.didMove(toParent: parent)
    renderBarItems()
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    if editable, read().isEmpty { textView.becomeFirstResponder() }
  }

  private func renderBarItems() {
    let current = read()
    if showsCounter {
      counterLabel.text = "\(current.utf16.count) / \(limit.formatted())"
    }
    let hasText = !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    copyItem.isEnabled = hasText
    clearItem.isEnabled = editable && hasText
    var items = [copyItem]
    if editable { items.append(clearItem) }
    header?.rightBarButtonItems = items
  }
}

// MARK: - Level 3: Environment Variables

/// Dedicated Level 3 screen for write-only environment variables with status icons/pills and
/// push-to-edit Level 4 flow.
@MainActor
final class AgentProviderEnvListController: LodyFormController {
  private let draft: AgentProviderDraft
  private let editable: Bool
  private let groupStack = UIStackView()
  private lazy var addItem = Self.barButton(symbol: "plus", label: AgentProviderSections.text("envAdd")) { [weak self] in
    self?.openEditor(for: nil)
  }

  init(draft: AgentProviderDraft, editable: Bool) {
    self.draft = draft
    self.editable = editable
    super.init(nibName: nil, bundle: nil)
    title = AgentProviderSections.text("environment")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    groupStack.axis = .vertical
    groupStack.spacing = LodyDesign.Rail.groupGap
    stack.addArrangedSubview(groupStack)
    render()
  }

  override func didMove(toParent parent: UIViewController?) {
    super.didMove(toParent: parent)
    header?.rightBarButtonItems = editable ? [addItem] : []
  }

  private func choice(for key: String) -> AgentProviderEnvSheet.Choice {
    guard let change = draft.envPatch[key] else { return .keep }
    return change == nil ? .remove : .replace
  }

  private func isValidName(_ candidate: String) -> Bool {
    candidate.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil
      && !draft.protectedEnvKeys.contains(candidate)
      && !draft.envKeys.contains(candidate)
      && !draft.envPatch.keys.contains(candidate)
  }

  private func openEditor(for key: String?) {
    guard editable else { return }
    let editor = AgentProviderEnvSheet(
      name: key,
      saved: key.map { draft.envKeys.contains($0) } ?? false,
      choice: key.map { choice(for: $0) } ?? .replace,
      isValidName: { [weak self] in self?.isValidName($0) ?? false }
    ) { [weak self] finalKey, choice, value in
      guard let self else { return }
      switch choice {
      case .replace:
        self.draft.envPatch.updateValue(value, forKey: finalKey)
      case .remove:
        if self.draft.envKeys.contains(finalKey) { self.draft.envPatch.updateValue(nil, forKey: finalKey) }
        else { self.draft.envPatch.removeValue(forKey: finalKey) }
      case .keep:
        self.draft.envPatch.removeValue(forKey: finalKey)
      }
      self.draft.notifyChanged()
      self.render()
    }
    let pageTitle = key ?? AgentProviderSections.text("envAdd")
    LodyShell.shared.pushNative(editor, title: pageTitle, from: self)
  }

  private func render() {
    groupStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
    let keys = draft.visibleEnvKeys
    if keys.isEmpty {
      let empty = LodyFormBadgeRow(id: "provider-env-empty", title: AgentProviderSections.text("envEmpty"), symbol: "lock.shield")
      empty.update(badge: "")
      groupStack.addArrangedSubview(LodyFormGroup(empty))
    } else {
      let rows: [UIView] = keys.map { key in
        let state = choice(for: key)
        let row = LodyFormValueRow(id: "provider-env:\(key)", title: key, symbol: state == .remove ? "minus.circle" : "lock")
        let badge: String
        let tone: LodyFormBadgeTone
        switch state {
        case .keep:
          badge = AgentProviderSections.text("envStateSaved")
          tone = .neutral
        case .replace:
          let isExisting = draft.envKeys.contains(key)
          badge = AgentProviderSections.text(isExisting ? "envStateReplaced" : "envStateNew")
          tone = isExisting ? .warning : .accent
        case .remove:
          badge = AgentProviderSections.text("envStateRemoved")
          tone = .destructive
        }
        row.update(badge: badge, badgeTone: tone, chevron: editable)
        row.isEnabled = editable
        row.addAction(UIAction { [weak self] _ in self?.openEditor(for: key) }, for: .touchUpInside)
        return row
      }
      groupStack.addArrangedSubview(LodyFormGroup(rows: rows))
    }
    if editable {
      let addRow = LodyFormValueRow(id: "provider-env-add", title: AgentProviderSections.text("envAdd"), symbol: "plus.circle")
      addRow.setSymbol("plus.circle", tint: .lodyAccent)
      addRow.update(chevron: true)
      addRow.addAction(UIAction { [weak self] _ in self?.openEditor(for: nil) }, for: .touchUpInside)
      groupStack.addArrangedSubview(LodyFormGroup(addRow))
    }
  }
}
