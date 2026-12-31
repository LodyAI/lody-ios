import LodyDesignSystem
import UIKit

/// The step after sign-in for an account with no workspace: name one, or take
/// the name suggested by the account. `LodyApplication` moves on once the
/// account has a workspace, however that happened.
@MainActor
final class FirstRunWorkspaceController: UIViewController {
  private let model: CreateWorkspaceModel
  private let suggestion: String
  private let signOut: @MainActor () -> Void

  private let field = LoginField(label: String(localized: "workspace.create.namePlaceholder", bundle: .lody))
  private let suggestionButton = UIButton(type: .system)
  private let errorLabel = UILabel()
  private lazy var submit = firstRunPrimaryButton(String(localized: "workspace.create.submitButton", bundle: .lody)) { [weak self] in self?.create() }
  private var signOutButton: UIButton!
  /// `created` follows, even if the account already lists the new workspace.
  var isCreating: Bool { model.isSubmitting }

  init(
    email: String, name: String,
    create: @escaping @MainActor (String) async throws -> AuthWorkspace,
    created: @escaping @MainActor (AuthWorkspace) -> Void,
    signOut: @escaping @MainActor () -> Void
  ) {
    suggestion = WorkspaceNameSuggestion.make(email: email, name: name)
    self.signOut = signOut
    // Encryption is not offered here, so its actions are unreachable.
    model = CreateWorkspaceModel(
      createStandardAction: create,
      createEncryptedAction: { _ in throw CancellationError() },
      onExportRecovery: { _, _, _ in },
      onStandardComplete: created,
      onEncryptedComplete: { _ in }
    )
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = LodyUIColor.bgBase
    view.accessibilityIdentifier = "first-run-workspace"
    buildLayout()
    model.onSubmittingChanged = { [weak self] submitting in
      // After a success the page is leaving, so it stays busy.
      if submitting || self?.model.errorMessage != nil { self?.render() }
    }
    model.onStandardFailed = { [weak self] message in
      guard self?.viewIfLoaded?.window == nil else { return }
      LodyToastOverlay.shared.show(message: message, kind: .error)
    }
    render()
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    // Naming is the only thing to do here, so the keyboard is up from the start.
    if model.workspaceName.isEmpty { _ = field.field.becomeFirstResponder() }
  }

  private func buildLayout() {
    let title = firstRunLabel(String(localized: "firstRun.workspace.title", bundle: .lody), .largeTitle, LodyUIColor.textPrimary, alignment: .natural)
    title.accessibilityTraits = .header
    let body = firstRunLabel(String(localized: "firstRun.workspace.body", bundle: .lody), .body, LodyUIColor.textSecondary, alignment: .natural)

    field.field.placeholder = String(localized: "firstRun.workspace.defaultName", bundle: .lody)
    field.field.accessibilityIdentifier = "first-run-workspace-name"
    field.field.autocapitalizationType = .words
    field.field.returnKeyType = .done
    field.field.addAction(UIAction { [weak self] _ in self?.edited() }, for: .editingChanged)
    field.field.addAction(UIAction { [weak self] _ in self?.create() }, for: .primaryActionTriggered)

    var pill = UIButton.Configuration.gray()
    pill.baseBackgroundColor = LodyUIColor.fillTertiary
    pill.cornerStyle = .capsule
    pill.baseForegroundColor = LodyUIColor.textPrimary
    pill.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: LodySpacing.lg, bottom: 0, trailing: LodySpacing.lg)
    pill.titleLineBreakMode = .byTruncatingTail
    pill.attributedTitle = AttributedString(
      String.localizedStringWithFormat(String(localized: "firstRun.workspace.use", bundle: .lody), suggestion),
      attributes: AttributeContainer([.font: LodyTextStyle.subhead.uiFont])
    )
    suggestionButton.configuration = pill
    suggestionButton.accessibilityIdentifier = "first-run-workspace-suggestion"
    suggestionButton.heightAnchor.constraint(greaterThanOrEqualToConstant: LodySize.touchTarget).isActive = true
    suggestionButton.addAction(UIAction { [weak self] _ in self?.useSuggestion() }, for: .primaryActionTriggered)

    errorLabel.font = LodyTextStyle.footnote.uiFont
    errorLabel.adjustsFontForContentSizeCategory = true
    errorLabel.textColor = .systemRed
    errorLabel.numberOfLines = 0
    errorLabel.accessibilityIdentifier = "first-run-workspace-error"

    submit.accessibilityIdentifier = "first-run-workspace-create"

    // The page cannot be dismissed, so a wrong account needs a way back.
    signOutButton = firstRunGlassButton(String(localized: "account.signOut", bundle: .lody)) { [weak self] in
      guard let self else { return }
      signOutButton.isEnabled = false
      // Sign-in slides in next and must not lay out around a leaving keyboard.
      view.endEditing(true)
      // A creation still running belongs to the account being left.
      model.onSubmittingChanged = nil
      model.onStandardFailed = nil
      signOut()
    }
    signOutButton.accessibilityIdentifier = "first-run-workspace-sign-out"

    let column = UIStackView(arrangedSubviews: [title, body, field, errorLabel, suggestionButton])
    column.axis = .vertical
    column.alignment = .leading
    column.spacing = LodySpacing.md
    column.setCustomSpacing(LodySpacing.sm, after: title)
    column.setCustomSpacing(LodySpacing.xxxl, after: body)
    let scroll = UIScrollView()
    scroll.keyboardDismissMode = .interactive
    scroll.alwaysBounceVertical = false
    for child in [scroll, submit, signOutButton!] {
      child.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(child)
    }
    column.translatesAutoresizingMaskIntoConstraints = false
    scroll.addSubview(column)
    let edge = LodySpacing.xxl
    let restingBottom = submit.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -LodySpacing.sm)
    restingBottom.priority = .defaultHigh
    // An iPad sheet has no top safe area to keep the button off its edge.
    let restingTop = signOutButton.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor)
    restingTop.priority = .defaultHigh
    NSLayoutConstraint.activate([
      restingTop,
      signOutButton.topAnchor.constraint(greaterThanOrEqualTo: view.topAnchor, constant: LodySpacing.lg),
      signOutButton.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -LodySpacing.lg),
      scroll.topAnchor.constraint(equalTo: signOutButton.bottomAnchor),
      scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      scroll.bottomAnchor.constraint(equalTo: submit.topAnchor, constant: -LodySpacing.md),
      column.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: LodySpacing.xxl),
      column.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
      column.leadingAnchor.constraint(equalTo: scroll.frameLayoutGuide.leadingAnchor, constant: edge),
      column.trailingAnchor.constraint(equalTo: scroll.frameLayoutGuide.trailingAnchor, constant: -edge),
      field.widthAnchor.constraint(equalTo: column.widthAnchor),
      submit.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: edge),
      submit.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -edge),
      submit.bottomAnchor.constraint(lessThanOrEqualTo: view.bottomAnchor, constant: -edge),
      submit.bottomAnchor.constraint(lessThanOrEqualTo: view.keyboardLayoutGuide.topAnchor, constant: -LodySpacing.sm),
      restingBottom,
    ])
  }

  private func edited() {
    model.workspaceName = field.field.text ?? ""
    model.errorMessage = nil
    render()
  }

  private func useSuggestion() {
    UIImpactFeedbackGenerator(style: .light).impactOccurred()
    field.field.text = suggestion
    edited()
    create()
  }

  private func create() {
    guard model.canSubmit else { return }
    view.endEditing(true)
    model.submit()
  }

  private func render() {
    let working = model.isSubmitting
    submit.isEnabled = model.canSubmit
    submit.configuration?.showsActivityIndicator = working
    suggestionButton.isHidden = !model.workspaceName.isEmpty
    field.field.isEnabled = !working
    if view.window != nil, let message = model.errorMessage, errorLabel.text != message {
      UINotificationFeedbackGenerator().notificationOccurred(.error)
      UIAccessibility.post(notification: .announcement, argument: message)
    }
    errorLabel.text = model.errorMessage
    errorLabel.isHidden = model.errorMessage == nil
  }
}

extension FirstRunWorkspaceController {
  /// The Debug scene: creating always reaches the free limit, which shows the working and error states.
  static func preview() -> FirstRunWorkspaceController {
    FirstRunWorkspaceController(
      email: "maya@gmail.com", name: "Maya Chen",
      create: { _ in
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        throw AuthFailure(message: "", code: "free_workspace_limit_reached")
      },
      created: { _ in },
      signOut: { LodyShell.shared.popToRoot() }
    )
  }
}
