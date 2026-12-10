import Kingfisher
import UIKit

enum WorkspaceGeneralRole: Equatable, Sendable {
  case owner
  case admin
  case member

  var canEdit: Bool { self == .owner || self == .admin }
  var canDelete: Bool { self == .owner }
}

@MainActor
struct WorkspaceEditorService {
  var rename: @MainActor (String, String) async throws -> Void
  var upload: @MainActor (String, WorkspaceIconFile) async throws -> String
  var pick: @MainActor (UIViewController) async throws -> WorkspaceIconFile?
  var role: @MainActor (String) async -> WorkspaceGeneralRole? = { _ in nil }
  var deleteBillingGuard: @MainActor (String) async -> WorkspaceDeleteBillingGuard? = { _ in nil }
  var delete: @MainActor (String, Bool) async throws -> Void = { _, _ in }

  static var live: WorkspaceEditorService {
    WorkspaceEditorService(
      rename: { id, name in
        guard NativeHomeFixture.active else { return try await AuthSession.shared.updateWorkspace(id: id, name: name) }
        try await NativeHomeFixture.request("updateWorkspace", ["workspaceId": id, "name": name])
      },
      upload: { id, file in
        guard NativeHomeFixture.active else { return try await AuthSession.shared.updateWorkspaceIcon(id: id, file: file) }
        let uri = file.url.absoluteString
        try await NativeHomeFixture.request("updateWorkspaceIcon", ["workspaceId": id, "uri": uri])
        return uri
      },
      pick: { try await WorkspaceIconPicker().pick(from: $0) },
      role: { id in
        if NativeHomeFixture.active {
          return NativeHomeFixture.workspaceRole(id)
        }
        guard let userId = AuthSession.shared.snapshot.account?.user.id else { return nil }
        guard let team = try? await AuthSession.shared.team({ try await $0.team(token: $1, workspaceId: id) }),
              let me = team.me(userId) else {
          return nil
        }
        if me.isOwner { return .owner }
        if me.isAdmin { return .admin }
        return .member
      },
      deleteBillingGuard: { id in
        if NativeHomeFixture.active {
          return NativeHomeFixture.workspaceDeleteBillingGuard(id)
        }
        return await WorkspaceBilling.deleteBillingGuard(workspaceId: id)
      },
      delete: { id, encrypted in
        if NativeHomeFixture.active {
          try await NativeHomeFixture.request("deleteWorkspace", ["workspaceId": id])
          return
        }
        try await AuthSession.shared.deleteWorkspace(id: id, encrypted: encrypted)
      }
    )
  }
}

@MainActor
final class WorkspaceEditorController: LodyFormController {
  private let workspaceId: String
  private let original: String
  private let encrypted: Bool
  private let color: UIColor
  private let service: WorkspaceEditorService
  private var busy = false
  private var saving = false
  /// The icon uploads as soon as it is picked, so it alone makes the form confirmable.
  private var iconChanged = false
  private var resolvedRole: WorkspaceGeneralRole?
  private var deleteGuard: WorkspaceDeleteBillingGuard?
  private var metadataTask: Task<Void, Never>?
  private var authObserver: NSObjectProtocol?
  private lazy var name = LodyFormField(id: "workspace-name", label: text("name"), text: original, limit: 120)
  private let avatar = UIImageView()
  private let letter = UILabel()
  private let spinner = UIActivityIndicatorView(style: .medium)
  private let overlay = UIView()
  private let changeLabel = UILabel()
  private let iconButton = UIButton(type: .custom)
  private let deleteButton = UIButton(type: .system)
  private lazy var deleteGroup = LodyFormGroup(
    header: deleteText("section"),
    footer: deleteText(encrypted ? "encryptedDescription" : "description"),
    deleteButton
  )
  private lazy var cancelItem = Self.barButton(symbol: "xmark", label: String(localized: "common.cancel", bundle: .lody)) { [weak self] in
    self?.closeForm()
  }
  private lazy var saveItem = Self.barButton(symbol: "checkmark", label: text("save"), prominent: true) { [weak self] in
    self?.save()
  }

  init(params: [String: Any], service: WorkspaceEditorService = .live) {
    workspaceId = params["workspaceId"] as? String ?? ""
    original = params["name"] as? String ?? ""
    encrypted = params["encrypted"] as? Bool ?? false
    color = lodyTint(params["color"] as? String ?? "") ?? .lodyAccent
    self.service = service
    super.init(nibName: nil, bundle: nil)
    setImage(params["image"] as? String)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    metadataTask?.cancel()
    if let authObserver { NotificationCenter.default.removeObserver(authObserver) }
    avatar.kf.cancelDownloadTask()
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    name.clearButtonMode = .whileEditing
    name.returnKeyType = .done
    name.placeholder = text("placeholder")
    name.changed = { [weak self] in self?.render() }
    name.addAction(UIAction { [weak self] _ in self?.save() }, for: .editingDidEndOnExit)
    name.addAction(UIAction { [weak self] _ in
      DispatchQueue.main.async { self?.name.selectAll(nil) }
    }, for: .editingDidBegin)

    var deleteConfig = UIButton.Configuration.plain()
    deleteConfig.title = deleteText("button")
    deleteConfig.baseForegroundColor = .systemRed
    deleteButton.configuration = deleteConfig
    deleteButton.accessibilityIdentifier = "workspace-delete-button"
    deleteButton.addAction(UIAction { [weak self] _ in self?.requestDelete() }, for: .primaryActionTriggered)
    deleteGroup.isHidden = true

    stack.addArrangedSubview(iconRow())
    stack.addArrangedSubview(LodyFormGroup(footer: text("nameFooter"), name))
    stack.addArrangedSubview(deleteGroup)

    authObserver = NotificationCenter.default.addObserver(forName: .lodyAuthDidChange, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.handleAuthChange() }
    }
    loadMetadata()
    render()
  }

  override func didMove(toParent parent: UIViewController?) {
    super.didMove(toParent: parent)
    header?.leftBarButtonItems = [cancelItem]
    header?.rightBarButtonItems = [saveItem]
    render()
  }

  private func loadMetadata() {
    metadataTask?.cancel()
    metadataTask = Task { @MainActor [weak self, service, workspaceId] in
      let role = await service.role(workspaceId)
      guard !Task.isCancelled, let self else { return }
      self.resolvedRole = role
      self.render()
      guard role?.canDelete == true else { return }
      let billingGuard = await service.deleteBillingGuard(workspaceId)
      guard !Task.isCancelled else { return }
      self.deleteGuard = billingGuard
    }
  }

  private func handleAuthChange() {
    guard !NativeHomeFixture.active else { return }
    let stillPresent = AuthSession.shared.snapshot.account?.workspaces.contains { $0.id == workspaceId } == true
    if !stillPresent {
      closeForm()
    }
  }

  private var canEditWorkspace: Bool {
    resolvedRole?.canEdit ?? true
  }

  private func iconRow() -> UIView {
    let size: CGFloat = 96
    let circle = UIView()
    circle.backgroundColor = color
    circle.layer.cornerRadius = size / 2
    circle.clipsToBounds = true
    circle.isUserInteractionEnabled = false
    letter.font = .systemFont(ofSize: 38, weight: .semibold)
    letter.textColor = .white
    letter.textAlignment = .center
    avatar.contentMode = .scaleAspectFill
    overlay.backgroundColor = UIColor.black.withAlphaComponent(0.4)
    spinner.color = .white
    spinner.hidesWhenStopped = true
    for child in [letter, avatar, overlay, spinner] as [UIView] {
      child.translatesAutoresizingMaskIntoConstraints = false
      circle.addSubview(child)
      NSLayoutConstraint.activate([
        child.centerXAnchor.constraint(equalTo: circle.centerXAnchor),
        child.centerYAnchor.constraint(equalTo: circle.centerYAnchor),
      ])
    }
    for fill in [letter, avatar, overlay] {
      NSLayoutConstraint.activate([
        fill.widthAnchor.constraint(equalTo: circle.widthAnchor),
        fill.heightAnchor.constraint(equalTo: circle.heightAnchor),
      ])
    }
    overlay.isHidden = true
    changeLabel.text = text("changeIconButton")
    changeLabel.font = .dynamic(of: 15)
    let column = UIStackView(arrangedSubviews: [circle, changeLabel])
    column.axis = .vertical
    column.alignment = .center
    column.spacing = 10
    column.isUserInteractionEnabled = false
    column.translatesAutoresizingMaskIntoConstraints = false
    iconButton.addSubview(column)
    iconButton.isAccessibilityElement = true
    iconButton.accessibilityTraits = .button
    iconButton.accessibilityLabel = text("changeIcon")
    iconButton.addAction(UIAction { [weak self] _ in self?.changeIcon() }, for: .primaryActionTriggered)
    iconButton.translatesAutoresizingMaskIntoConstraints = false
    let row = UIView()
    row.addSubview(iconButton)
    NSLayoutConstraint.activate([
      circle.widthAnchor.constraint(equalToConstant: size),
      circle.heightAnchor.constraint(equalToConstant: size),
      column.topAnchor.constraint(equalTo: iconButton.topAnchor),
      column.bottomAnchor.constraint(equalTo: iconButton.bottomAnchor),
      column.leadingAnchor.constraint(equalTo: iconButton.leadingAnchor),
      column.trailingAnchor.constraint(equalTo: iconButton.trailingAnchor),
      iconButton.topAnchor.constraint(equalTo: row.topAnchor),
      iconButton.bottomAnchor.constraint(equalTo: row.bottomAnchor),
      iconButton.centerXAnchor.constraint(equalTo: row.centerXAnchor),
    ])
    return row
  }

  private func render() {
    let trimmed = name.trimmed
    let editable = !busy && canEditWorkspace
    letter.text = String((trimmed.isEmpty ? original : name.text ?? "").prefix(1))
    saveItem.isEnabled = editable && !trimmed.isEmpty && (trimmed != original || iconChanged)
    cancelItem.isEnabled = !busy
    name.isEnabled = editable
    iconButton.isEnabled = editable
    changeLabel.isHidden = !canEditWorkspace
    changeLabel.textColor = editable ? color : .tertiaryLabel
    let canDelete = resolvedRole?.canDelete == true
    deleteGroup.isHidden = !canDelete
    deleteButton.isEnabled = !busy && canDelete
  }

  private func save() {
    let trimmed = name.trimmed
    let renamed = trimmed != original
    guard !saving, canEditWorkspace, !trimmed.isEmpty, renamed || iconChanged else { return }
    saving = true
    busy = true
    render()
    Task {
      do {
        if renamed { try await service.rename(workspaceId, trimmed) }
        LodyShell.shared.finish(from: self, value: nil)
        closeForm()
      } catch {
        LodyToastOverlay.shared.show(message: error.localizedDescription, kind: .error)
      }
      saving = false
      busy = false
      render()
    }
  }

  private func changeIcon() {
    guard !busy, canEditWorkspace else { return }
    Task {
      do {
        guard let file = try await service.pick(self) else { return }
        busy = true
        uploading(true)
        render()
        setImage(try await service.upload(workspaceId, file))
        iconChanged = true
      } catch {
        LodyToastOverlay.shared.show(message: error.localizedDescription, kind: .error)
      }
      busy = false
      uploading(false)
      render()
    }
  }

  private func requestDelete() {
    guard !busy, resolvedRole?.canDelete == true else { return }
    view.endEditing(true)
    if case .activeSubscription = deleteGuard {
      let alert = UIAlertController(
        title: deleteText("blockedTitle"),
        message: deleteText("blockedMessage"),
        preferredStyle: .alert
      )
      alert.addAction(UIAlertAction(title: String(localized: "common.ok", bundle: .lody), style: .default))
      present(alert, animated: true)
      return
    }
    let confirm = DeleteWorkspaceConfirmController(
      workspaceName: original,
      encrypted: encrypted,
      billingGuard: deleteGuard,
      onConfirm: { [service, workspaceId, encrypted] in
        try await service.delete(workspaceId, encrypted)
      },
      onDeleted: { [weak self] in
        guard let self else { return }
        LodyToastOverlay.shared.show(message: self.deleteText("success"), kind: .neutral)
        LodyShell.shared.finish(from: self, value: nil)
        self.closeForm()
      }
    )
    let nav = UINavigationController(rootViewController: confirm)
    nav.modalPresentationStyle = .pageSheet
    if let sheet = nav.sheetPresentationController {
      sheet.detents = [.medium(), .large()]
      sheet.prefersGrabberVisible = true
    }
    present(nav, animated: true)
  }

  private func uploading(_ value: Bool) {
    overlay.isHidden = !value
    if value { spinner.startAnimating() } else { spinner.stopAnimating() }
  }

  private func setImage(_ value: String?) {
    avatar.kf.cancelDownloadTask()
    avatar.image = nil
    guard let value, !value.isEmpty, let url = URL(string: value) else { return }
    let options = LodyImagePipeline.publicOptions()
    if url.isFileURL {
      avatar.kf.setImage(with: LocalFileImageDataProvider(fileURL: url), options: options)
    } else {
      avatar.kf.setImage(with: url, options: options)
    }
  }

  private func text(_ key: String) -> String { String(localized: String.LocalizationValue("workspace.edit." + key), bundle: .lody) }
  private func deleteText(_ key: String) -> String { String(localized: String.LocalizationValue("workspace.delete." + key), bundle: .lody) }
}

/// Type-to-confirm destructive sheet mirroring Web `MobileDeleteWorkspaceSheet`.
@MainActor
final class DeleteWorkspaceConfirmController: LodyFormController {
  private let workspaceName: String
  private let encrypted: Bool
  private let billingGuard: WorkspaceDeleteBillingGuard?
  private let onConfirm: @MainActor () async throws -> Void
  private let onDeleted: @MainActor () -> Void
  private var deleting = false
  private var errorMessage: String?

  private lazy var confirmField = LodyFormField(
    id: "workspace-delete-confirm-field",
    label: text("confirmFieldLabel"),
    text: nil,
    limit: 160
  )
  private let errorLabel = LodyFormGroup.caption(color: .systemRed, size: 13)
  private let confirmButton = UIButton(type: .system)
  private lazy var cancelItem = Self.barButton(symbol: "xmark", label: String(localized: "common.cancel", bundle: .lody)) { [weak self] in
    guard self?.deleting != true else { return }
    self?.closeForm()
  }

  init(
    workspaceName: String,
    encrypted: Bool,
    billingGuard: WorkspaceDeleteBillingGuard?,
    onConfirm: @escaping @MainActor () async throws -> Void,
    onDeleted: @escaping @MainActor () -> Void
  ) {
    self.workspaceName = workspaceName
    self.encrypted = encrypted
    self.billingGuard = billingGuard
    self.onConfirm = onConfirm
    self.onDeleted = onDeleted
    super.init(nibName: nil, bundle: nil)
    title = text("confirmTitle")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    navigationItem.leftBarButtonItems = [cancelItem]

    let description = LodyFormGroup.caption(color: .lodySecondary, size: 14)
    description.text = String.localizedStringWithFormat(text("confirmDescription"), workspaceName)
    stack.addArrangedSubview(Self.padded(description))

    if encrypted {
      let notice = Self.banner(
        text: text("encryptedLoss") + "\n\n" + text("encryptedDownloaded"),
        tint: .systemRed
      )
      notice.accessibilityIdentifier = "workspace-delete-encrypted-warning"
      stack.addArrangedSubview(Self.padded(notice))
    }

    if case .cancelScheduled(let endDate) = billingGuard {
      let formatted = endDate.map { DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .none) } ?? ""
      let notice = Self.banner(
        text: String.localizedStringWithFormat(text("cancelingWarning"), formatted),
        tint: .systemOrange
      )
      notice.accessibilityIdentifier = "workspace-delete-billing-warning"
      stack.addArrangedSubview(Self.padded(notice))
    }

    confirmField.autocapitalizationType = .none
    confirmField.autocorrectionType = .no
    confirmField.spellCheckingType = .no
    confirmField.clearButtonMode = .whileEditing
    confirmField.returnKeyType = .done
    confirmField.placeholder = text("inputPlaceholder")
    confirmField.changed = { [weak self] in
      self?.errorMessage = nil
      self?.render()
    }
    confirmField.addAction(UIAction { [weak self] _ in self?.submit() }, for: .editingDidEndOnExit)
    let prompt = String.localizedStringWithFormat(text("typeToConfirm"), workspaceName)
    stack.addArrangedSubview(LodyFormGroup(header: prompt, confirmField))

    errorLabel.isHidden = true
    errorLabel.accessibilityIdentifier = "workspace-delete-error"
    stack.addArrangedSubview(Self.padded(errorLabel))

    var config = UIButton.Configuration.filled()
    config.baseBackgroundColor = .systemRed
    config.baseForegroundColor = .white
    config.cornerStyle = .large
    config.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16)
    confirmButton.configuration = config
    confirmButton.accessibilityIdentifier = "workspace-delete-confirm-button"
    confirmButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
    confirmButton.addAction(UIAction { [weak self] _ in self?.submit() }, for: .primaryActionTriggered)
    stack.addArrangedSubview(Self.padded(confirmButton))

    render()
  }

  private var matchesName: Bool {
    (confirmField.text ?? "") == workspaceName
  }

  private func render() {
    isModalInPresentation = deleting
    navigationController?.isModalInPresentation = deleting
    cancelItem.isEnabled = !deleting
    confirmField.isEnabled = !deleting
    confirmButton.isEnabled = !deleting && matchesName
    var config = confirmButton.configuration ?? UIButton.Configuration.filled()
    config.title = deleting ? text("deleting") : text("confirmButton")
    config.showsActivityIndicator = deleting
    confirmButton.configuration = config
    errorLabel.text = errorMessage
    errorLabel.isHidden = errorMessage == nil
  }

  private func submit() {
    guard !deleting, matchesName else { return }
    deleting = true
    errorMessage = nil
    view.endEditing(true)
    render()
    Task { @MainActor [weak self, onConfirm, onDeleted] in
      do {
        try await onConfirm()
        guard let self else { return }
        self.dismiss(animated: true) {
          onDeleted()
        }
      } catch {
        guard let self else { return }
        self.deleting = false
        self.errorMessage = Self.mapError(error)
        self.render()
      }
    }
  }

  private static func mapError(_ error: any Error) -> String {
    let raw = ((error as? AuthFailure)?.code ?? error.localizedDescription).lowercased()
    if raw.contains("workspace_deletion_in_progress") {
      return String(localized: "e2ee.security.deleteInProgressError", bundle: .lody)
    }
    if raw.contains("active_subscription") || raw.contains("subscription") {
      return String(localized: "workspace.delete.blockedMessage", bundle: .lody)
    }
    return error.localizedDescription
  }

  private static func padded(_ child: UIView) -> UIView {
    let box = UIView()
    child.translatesAutoresizingMaskIntoConstraints = false
    box.addSubview(child)
    NSLayoutConstraint.activate([
      child.topAnchor.constraint(equalTo: box.topAnchor),
      child.bottomAnchor.constraint(equalTo: box.bottomAnchor),
      child.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: LodyFormGroup.margin),
      child.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -LodyFormGroup.margin),
    ])
    return box
  }

  private static func banner(text: String, tint: UIColor) -> UIView {
    let box = UIView()
    box.backgroundColor = tint.withAlphaComponent(0.1)
    box.layer.borderColor = tint.withAlphaComponent(0.3).cgColor
    box.layer.borderWidth = 1
    box.layer.cornerRadius = 12
    let label = LodyFormGroup.caption(color: .label, size: 13)
    label.text = text
    label.translatesAutoresizingMaskIntoConstraints = false
    box.addSubview(label)
    NSLayoutConstraint.activate([
      label.topAnchor.constraint(equalTo: box.topAnchor, constant: 12),
      label.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -12),
      label.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 12),
      label.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -12),
    ])
    return box
  }

  private func text(_ key: String) -> String {
    String(localized: String.LocalizationValue("workspace.delete." + key), bundle: .lody)
  }
}
