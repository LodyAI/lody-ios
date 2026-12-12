import UIKit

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
