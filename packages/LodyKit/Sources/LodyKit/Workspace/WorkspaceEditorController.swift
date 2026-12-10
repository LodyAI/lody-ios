import Kingfisher
import UIKit

enum WorkspaceDeletePolicy: Equatable, Sendable {
  case forbidden
  case blockedActiveSubscription
  case allowed(cancelScheduledEnd: Date?)

  static func resolve(role: WorkspaceRole, billingGuard: WorkspaceDeleteBillingGuard?) -> WorkspaceDeletePolicy {
    guard role.canDeleteWorkspace else { return .forbidden }
    switch billingGuard {
    case .activeSubscription:
      return .blockedActiveSubscription
    case .cancelScheduled(let endDate):
      return .allowed(cancelScheduledEnd: endDate)
    case nil:
      return .allowed(cancelScheduledEnd: nil)
    }
  }
}

struct WorkspaceEditorAccess: Equatable, Sendable {
  let role: WorkspaceRole
  let deletePolicy: WorkspaceDeletePolicy

  var canEdit: Bool { role.canEditWorkspace }
  var canShowDelete: Bool { deletePolicy != .forbidden }
}

struct WorkspaceEditorTarget: Equatable, Sendable {
  let workspaceId: String
  let name: String
  let image: String?
  let encrypted: Bool
  let color: UIColor

  init(workspaceId: String, name: String, image: String? = nil, encrypted: Bool = false, color: UIColor = .lodyAccent) {
    self.workspaceId = workspaceId
    self.name = name
    self.image = image
    self.encrypted = encrypted
    self.color = color
  }

  init(params: [String: Any]) {
    self.init(
      workspaceId: params["workspaceId"] as? String ?? "",
      name: params["name"] as? String ?? "",
      image: params["image"] as? String,
      encrypted: params["encrypted"] as? Bool ?? false,
      color: lodyTint(params["color"] as? String ?? "") ?? .lodyAccent
    )
  }
}

@MainActor
struct WorkspaceEditorService {
  var rename: @MainActor (String, String) async throws -> Void
  var upload: @MainActor (String, WorkspaceIconFile) async throws -> String
  var pick: @MainActor (UIViewController) async throws -> WorkspaceIconFile?
  /// Resolves live role and delete billing guard atomically so Delete Workspace is never enabled
  /// before an active-subscription block is known.
  var loadAccess: @MainActor (String) async -> WorkspaceEditorAccess?
  var delete: @MainActor (String, Bool) async throws -> Void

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
      loadAccess: { id in
        if NativeHomeFixture.active {
          return WorkspaceEditorAccess(role: .owner, deletePolicy: .allowed(cancelScheduledEnd: nil))
        }
        guard let userId = AuthSession.shared.snapshot.account?.user.id else { return nil }
        guard let team = try? await AuthSession.shared.team({ try await $0.team(token: $1, workspaceId: id) }),
              let me = team.me(userId) else {
          return nil
        }
        let role = me.resolvedRole
        let billingGuard: WorkspaceDeleteBillingGuard? = role.canDeleteWorkspace
          ? await WorkspaceBilling.deleteBillingGuard(workspaceId: id)
          : nil
        return WorkspaceEditorAccess(
          role: role,
          deletePolicy: WorkspaceDeletePolicy.resolve(role: role, billingGuard: billingGuard)
        )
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
  private enum MetadataState: Equatable {
    case loading
    case loaded(WorkspaceEditorAccess)
    case failed
  }

  private enum Activity: Equatable {
    case idle
    case pickingIcon
    case uploadingIcon
    case saving
    case deleting
  }

  private let target: WorkspaceEditorTarget
  private let service: WorkspaceEditorService
  private var activity: Activity = .idle
  private var metadata: MetadataState = .loading
  /// The icon uploads as soon as it is picked, so it alone makes the form confirmable.
  private var iconChanged = false
  private var metadataTask: Task<Void, Never>?
  private var authObserver: NSObjectProtocol?
  private lazy var name = LodyFormField(id: "workspace-name", label: text("name"), text: target.name, limit: 120)
  private let avatar = UIImageView()
  private let letter = UILabel()
  private let spinner = UIActivityIndicatorView(style: .medium)
  private let overlay = UIView()
  private let changeLabel = UILabel()
  private let iconButton = UIButton(type: .custom)
  private lazy var deleteButton = LodyFormButton.make(
    id: "workspace-delete-button",
    title: deleteText("button"),
    destructive: true
  ) { [weak self] in
    self?.requestDelete()
  }
  private lazy var deleteGroup = LodyFormGroup(
    header: deleteText("section"),
    footer: deleteText(target.encrypted ? "encryptedDescription" : "description"),
    deleteButton
  )
  private lazy var cancelItem = Self.barButton(symbol: "xmark", label: String(localized: "common.cancel", bundle: .lody)) { [weak self] in
    self?.closeForm()
  }
  private lazy var saveItem = Self.barButton(symbol: "checkmark", label: text("save"), prominent: true) { [weak self] in
    self?.save()
  }

  init(target: WorkspaceEditorTarget, service: WorkspaceEditorService = .live) {
    self.target = target
    self.service = service
    super.init(nibName: nil, bundle: nil)
    setImage(target.image)
  }

  convenience init(params: [String: Any], service: WorkspaceEditorService = .live) {
    self.init(target: WorkspaceEditorTarget(params: params), service: service)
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
    metadata = .loading
    let workspaceId = target.workspaceId
    metadataTask = Task { @MainActor [weak self, service] in
      let access = await service.loadAccess(workspaceId)
      guard !Task.isCancelled, let self else { return }
      self.metadata = access.map(MetadataState.loaded) ?? .failed
      self.render()
    }
  }

  /// Suppresses auto-close while `.deleting` owns the confirmation sheet dismissal + toast,
  /// preventing `.lodyAuthDidChange` emitted inside `AuthSession.deleteWorkspace` from racing it.
  private func handleAuthChange() {
    guard !NativeHomeFixture.active, activity != .deleting else { return }
    let stillPresent = AuthSession.shared.snapshot.account?.workspaces.contains { $0.id == target.workspaceId } == true
    if !stillPresent {
      closeForm()
    }
  }

  private var loadedAccess: WorkspaceEditorAccess? {
    guard case .loaded(let access) = metadata else { return nil }
    return access
  }

  private var canEditWorkspace: Bool {
    loadedAccess?.canEdit == true
  }

  private func iconRow() -> UIView {
    let size: CGFloat = 96
    let circle = UIView()
    circle.backgroundColor = target.color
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
    let busy = activity != .idle
    let trimmed = name.trimmed
    let editable = !busy && canEditWorkspace
    letter.text = String((trimmed.isEmpty ? target.name : name.text ?? "").prefix(1))
    saveItem.isEnabled = editable && !trimmed.isEmpty && (trimmed != target.name || iconChanged)
    cancelItem.isEnabled = !busy
    name.isEnabled = editable
    iconButton.isEnabled = editable
    changeLabel.isHidden = !canEditWorkspace
    changeLabel.textColor = editable ? target.color : .tertiaryLabel
    let showDelete = loadedAccess?.canShowDelete == true
    deleteGroup.isHidden = !showDelete
    deleteButton.isEnabled = !busy && showDelete
  }

  private func save() {
    let trimmed = name.trimmed
    let renamed = trimmed != target.name
    guard activity == .idle, canEditWorkspace, !trimmed.isEmpty, renamed || iconChanged else { return }
    activity = .saving
    render()
    Task {
      do {
        if renamed { try await service.rename(target.workspaceId, trimmed) }
        LodyShell.shared.finish(from: self, value: nil)
        closeForm()
      } catch {
        LodyToastOverlay.shared.show(message: error.localizedDescription, kind: .error)
      }
      activity = .idle
      render()
    }
  }

  private func changeIcon() {
    guard activity == .idle, canEditWorkspace else { return }
    activity = .pickingIcon
    render()
    Task {
      do {
        guard let file = try await service.pick(self) else {
          activity = .idle
          render()
          return
        }
        activity = .uploadingIcon
        uploading(true)
        render()
        setImage(try await service.upload(target.workspaceId, file))
        iconChanged = true
      } catch {
        LodyToastOverlay.shared.show(message: error.localizedDescription, kind: .error)
      }
      activity = .idle
      uploading(false)
      render()
    }
  }

  private func requestDelete() {
    guard activity == .idle, let policy = loadedAccess?.deletePolicy else { return }
    view.endEditing(true)
    switch policy {
    case .forbidden:
      return
    case .blockedActiveSubscription:
      let alert = UIAlertController(
        title: deleteText("blockedTitle"),
        message: deleteText("blockedMessage"),
        preferredStyle: .alert
      )
      alert.addAction(UIAlertAction(title: String(localized: "common.ok", bundle: .lody), style: .default))
      present(alert, animated: true)
    case .allowed(let cancelScheduledEnd):
      activity = .deleting
      render()
      let workspaceId = target.workspaceId
      let encrypted = target.encrypted
      let confirm = DeleteWorkspaceConfirmController(
        workspaceName: target.name,
        encrypted: encrypted,
        cancelScheduledEnd: cancelScheduledEnd,
        onConfirm: { [service] in
          try await service.delete(workspaceId, encrypted)
        },
        onDeleted: { [weak self] in
          guard let self else { return }
          LodyToastOverlay.shared.show(message: self.deleteText("success"), kind: .neutral)
          LodyShell.shared.finish(from: self, value: nil)
          self.activity = .idle
          self.closeForm()
        },
        onCancelled: { [weak self] in
          guard let self, self.activity == .deleting else { return }
          self.activity = .idle
          self.render()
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
/// Constructible only for `.allowed(cancelScheduledEnd:)` policies so forbidden or
/// active-subscription states cannot open this confirmation flow.
@MainActor
final class DeleteWorkspaceConfirmController: LodyFormController {
  private let workspaceName: String
  private let encrypted: Bool
  private let cancelScheduledEnd: Date?
  private let onConfirm: @MainActor () async throws -> Void
  private let onDeleted: @MainActor () -> Void
  private let onCancelled: @MainActor () -> Void
  private var deleting = false
  private var completed = false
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
    cancelScheduledEnd: Date?,
    onConfirm: @escaping @MainActor () async throws -> Void,
    onDeleted: @escaping @MainActor () -> Void,
    onCancelled: @escaping @MainActor () -> Void = {}
  ) {
    self.workspaceName = workspaceName
    self.encrypted = encrypted
    self.cancelScheduledEnd = cancelScheduledEnd
    self.onConfirm = onConfirm
    self.onDeleted = onDeleted
    self.onCancelled = onCancelled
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
    stack.addArrangedSubview(LodyFormGroup.inset(description))

    if encrypted {
      let notice = Self.banner(
        text: text("encryptedLoss") + "\n\n" + text("encryptedDownloaded"),
        tint: .systemRed
      )
      notice.accessibilityIdentifier = "workspace-delete-encrypted-warning"
      stack.addArrangedSubview(LodyFormGroup.inset(notice))
    }

    if let endDate = cancelScheduledEnd {
      let formatted = DateFormatter.localizedString(from: endDate, dateStyle: .medium, timeStyle: .none)
      let notice = Self.banner(
        text: String.localizedStringWithFormat(text("cancelingWarning"), formatted),
        tint: .systemOrange
      )
      notice.accessibilityIdentifier = "workspace-delete-billing-warning"
      stack.addArrangedSubview(LodyFormGroup.inset(notice))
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
    stack.addArrangedSubview(LodyFormGroup.inset(errorLabel))

    var config = UIButton.Configuration.filled()
    config.baseBackgroundColor = .systemRed
    config.baseForegroundColor = .white
    config.cornerStyle = .large
    config.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16)
    confirmButton.configuration = config
    confirmButton.accessibilityIdentifier = "workspace-delete-confirm-button"
    confirmButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
    confirmButton.addAction(UIAction { [weak self] _ in self?.submit() }, for: .primaryActionTriggered)
    stack.addArrangedSubview(LodyFormGroup.inset(confirmButton))

    render()
  }

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    if (isBeingDismissed || navigationController?.isBeingDismissed == true) && !completed {
      onCancelled()
    }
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
        self.completed = true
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

  static func mapError(_ error: any Error) -> String {
    let code = ((error as? AuthFailure)?.code ?? error.localizedDescription).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if code == "workspace_deletion_in_progress" || code.contains("workspace_deletion_in_progress") {
      return String(localized: "e2ee.security.deleteInProgressError", bundle: .lody)
    }
    if code == "active_subscription" || code == "workspace_active_subscription" {
      return String(localized: "workspace.delete.blockedMessage", bundle: .lody)
    }
    return error.localizedDescription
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
