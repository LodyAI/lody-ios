import LodyCore
import UIKit

/// Add or edit one GitLab instance on a computer. The access token is write-only: it travels
/// sealed to that computer, is never read back, and leaves memory with the form.
@MainActor
final class GitLabHostEditorController: LodyFormController, UIAdaptivePresentationControllerDelegate {
  private let host: GitHostSummary?
  private let machine: GitHostMachine
  private let service: GitLabSettingsService
  private let userId: String
  private let workspaceId: String
  private var mode: GitHostAuthMode
  private var busy = false
  /// The computer's new list and the saved instance.
  var saved: (@MainActor ([GitHostSummary], GitHostSummary?) -> Void)?

  private lazy var urlField = LodyFormField(
    id: "gitlab-url", label: GitLabSettingsSections.text("url"), text: host?.baseUrl, limit: 1024
  )
  private lazy var nameField = LodyFormField(
    id: "gitlab-name", label: GitLabSettingsSections.text("displayName"), text: host?.displayName, limit: 256
  )
  private lazy var tokenField = LodyFormField(
    id: "gitlab-token", label: GitLabSettingsSections.text("token"), text: nil, limit: 4096
  )
  private lazy var envField = LodyFormField(
    id: "gitlab-env", label: GitLabSettingsSections.text("envVar"), text: host?.envVar, limit: 128
  )
  private lazy var authPicker = UIButton.lodyFormPicker("gitlab-auth")
  private lazy var clearToken = LodyFormToggle(
    id: "gitlab-clear-token", title: GitLabSettingsSections.text("clearToken"), isOn: false
  )
  private lazy var tokenRow = LodyFormRow(label: GitLabSettingsSections.text("token"), content: tokenField)
  private lazy var envRow = LodyFormRow(label: GitLabSettingsSections.text("envVar"), content: envField)
  private let hint = LodyFormGroup.caption()

  private lazy var cancelItem = Self.barButton(
    symbol: "xmark", label: String(localized: "common.cancel", bundle: .lody)
  ) { [weak self] in self?.attemptClose() }
  private lazy var saveItem = Self.barButton(
    symbol: "checkmark", label: String(localized: "settings.remote.save", bundle: .lody), prominent: true
  ) { [weak self] in self?.save() }

  init(host: GitHostSummary?, machine: GitHostMachine, service: GitLabSettingsService, userId: String, workspaceId: String) {
    self.host = host
    self.machine = machine
    self.service = service
    self.userId = userId
    self.workspaceId = workspaceId
    mode = host?.authMode ?? .auto
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  private var editingExistingHost: Bool { host != nil }
  private var token: String { tokenField.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }

  private var hasUnsavedChanges: Bool {
    guard let host else { return !urlField.trimmed.isEmpty || !token.isEmpty }
    return nameField.trimmed != (host.displayName ?? "") || mode != host.authMode
      || envField.trimmed != (host.envVar ?? "") || !token.isEmpty || clearToken.toggle.isOn
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    urlField.placeholder = "https://gitlab.example.com"
    urlField.keyboardType = .URL
    urlField.autocapitalizationType = .none
    urlField.isEnabled = !editingExistingHost
    if editingExistingHost { urlField.textColor = .lodySecondary }
    nameField.placeholder = GitLabSettingsSections.text("optional")
    tokenField.isSecureTextEntry = true
    tokenField.textContentType = .password
    tokenField.autocapitalizationType = .none
    tokenField.placeholder = GitLabSettingsSections.text(host?.hasToken == true ? "tokenSaved" : "tokenPlaceholder")
    envField.placeholder = "GITLAB_TOKEN"
    envField.autocapitalizationType = .allCharacters
    for field in [urlField, nameField, tokenField, envField] { field.changed = { [weak self] in self?.render() } }
    clearToken.toggle.addAction(UIAction { [weak self] _ in self?.render() }, for: .valueChanged)
    hint.numberOfLines = 0

    stack.addArrangedSubview(LodyFormGroup(
      LodyFormRow(label: GitLabSettingsSections.text("url"), content: urlField),
      LodyFormRow(label: GitLabSettingsSections.text("displayName"), content: nameField)
    ))
    var auth: [UIView] = [LodyFormRow(label: GitLabSettingsSections.text("authTitle"), content: authPicker, picker: true), tokenRow, envRow]
    if host?.hasToken == true { auth.append(clearToken) }
    stack.addArrangedSubview(LodyFormGroup(rows: auth))
    stack.addArrangedSubview(LodyFormGroup.inset(hint, top: -8))
    render()
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    if !editingExistingHost { urlField.becomeFirstResponder() }
  }

  override func didMove(toParent parent: UIViewController?) {
    super.didMove(toParent: parent)
    header?.leftBarButtonItems = [cancelItem]
    header?.rightBarButtonItems = [saveItem]
    navigationController?.presentationController?.delegate = self
    render()
  }

  func presentationControllerShouldDismiss(_ presentationController: UIPresentationController) -> Bool {
    !hasUnsavedChanges && !busy
  }

  func presentationControllerDidAttemptToDismiss(_ presentationController: UIPresentationController) {
    if !busy { attemptClose() }
  }

  private func attemptClose() {
    guard hasUnsavedChanges else { return finish() }
    let alert = UIAlertController(title: MachinesProjection.text("discardTitle"), message: nil, preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: MachinesProjection.text("keepEditing"), style: .cancel))
    alert.addAction(UIAlertAction(title: MachinesProjection.text("discard"), style: .destructive) { [weak self] _ in
      MainActor.assumeIsolated { self?.finish() }
    })
    present(alert, animated: true)
  }

  private func finish() {
    tokenField.text = nil
    closeForm()
  }

  private func render() {
    guard isViewLoaded else { return }
    authPicker.configuration?.title = GitLabSettingsSections.authMode(mode)
    authPicker.menu = UIMenu(options: .singleSelection, children: GitHostAuthMode.allCases.map { option in
      UIAction(title: GitLabSettingsSections.authMode(option), state: option == mode ? .on : .off) { [weak self] _ in
        self?.mode = option
        self?.render()
      }
    })
    let tokenShown = mode == .auto || mode == .pat
    LodyFormGroup.setRow(tokenRow, hidden: !tokenShown || clearToken.toggle.isOn)
    LodyFormGroup.setRow(envRow, hidden: mode != .env)
    LodyFormGroup.setRow(clearToken, hidden: !tokenShown)
    hint.text = GitLabSettingsSections.text("authHint." + mode.rawValue)
    for view: UIControl in [urlField, nameField, tokenField, envField, authPicker, clearToken.toggle] {
      view.isEnabled = !busy && (view !== urlField || !editingExistingHost)
    }
    cancelItem.isEnabled = !busy
    saveItem.isEnabled = !busy && !urlField.trimmed.isEmpty && hasUnsavedChanges
      && (mode != .env || !envField.trimmed.isEmpty)
    navigationController?.isModalInPresentation = hasUnsavedChanges || busy
  }

  private func save() {
    guard !busy, saveItem.isEnabled else { return }
    view.endEditing(true)
    let name = nameField.trimmed
    let env = envField.trimmed
    let tokenShown = mode == .auto || mode == .pat
    // The computer drops fields an edit leaves out, so an edit resends what it keeps.
    let input = RuntimeContract.GitHostInput(
      baseUrl: host?.baseUrl ?? urlField.trimmed,
      displayName: name.isEmpty ? nil : name,
      sshHosts: host?.sshHosts,
      authMode: mode,
      envVar: mode == .env && !env.isEmpty ? env : nil,
      token: tokenShown && !clearToken.toggle.isOn && !token.isEmpty ? token : nil,
      clearToken: clearToken.toggle.isOn ? true : nil
    )
    busy = true
    render()
    Task { [weak self, service, workspaceId, userId, machine] in
      var result: RuntimeContract.GitHostsResult?
      var message: String?
      do {
        result = try await service.call(
          workspaceId, .upsert(.init(workspaceId: workspaceId, userId: userId, machineId: machine.id, input: input))
        )
        message = result?.error
      } catch {
        message = GitLabSettingsSections.failure(error)
      }
      guard let self else { return }
      self.busy = false
      if let message {
        self.render()
        let alert = UIAlertController(title: GitLabSettingsSections.text("failedTitle"), message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "common.ok", bundle: .lody), style: .default))
        self.present(alert, animated: true)
        return
      }
      self.saved?(result?.hosts ?? [], result?.host)
      self.finish()
    }
  }
}
