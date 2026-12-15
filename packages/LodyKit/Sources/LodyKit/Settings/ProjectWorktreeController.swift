import LodyCore
import UIKit

/// Level 3A: Focused Worktree setup & cleanup script editor with shell selector,
/// monospace code canvas, ephemeral-env warning pill, and explicit Save.
@MainActor
final class ProjectWorktreeController: LodyFormController, UITextViewDelegate {
  private enum Phase: Int {
    case setup = 0
    case cleanup = 1

    var wireValue: String { self == .cleanup ? "cleanup" : "setup" }
  }

  private enum Shell: Int {
    case bash = 0
    case powershell = 1

    var wireValue: String { self == .powershell ? "powershell" : "bash" }
    var title: String { self == .powershell ? "PowerShell" : "Bash" }
  }

  private var target: ProjectSettingsTarget
  private let workspaceId: String
  private let userId: String
  private let service: ProjectSettingsService
  private let onLocalScriptsChanged: @MainActor (ProjectWorktreeConfigData, ProjectWorktreeConfigData) -> Void
  private let onGithubUpdated: @MainActor (VisibilitySnapshot) -> Void

  private var phase: Phase = .setup
  private var shell: Shell = .bash
  private var localShellLocked = false
  private var loading = false
  private var saving = false
  private var loadError: String?

  private var savedSetup = ProjectWorktreeConfigData()
  private var savedCleanup = ProjectWorktreeConfigData()
  private var draftSetup = ProjectWorktreeConfigData()
  private var draftCleanup = ProjectWorktreeConfigData()

  private let phaseControl = UISegmentedControl(items: [
    ProjectVisibilitySections.text("worktreeSetup"),
    ProjectVisibilitySections.text("worktreeCleanup"),
  ])
  private let shellBar = UIStackView()
  private let shellControl = UISegmentedControl(items: ["Bash", "PowerShell"])
  private let shellPill = LodyFormPill()
  private let offlinePill = LodyFormPill()
  private let editorCard = UIView()
  private let textView = UITextView()
  private let placeholderLabel = UILabel()
  private let loadingView = UIActivityIndicatorView(style: .medium)
  private let envWarningPill = LodyFormPill()
  private let errorLabel = LodyFormGroup.caption(color: .systemRed, size: 13)
  private var errorBox: UIView?

  private lazy var copyItem = Self.barButton(
    symbol: "doc.on.doc",
    label: String(localized: "common.copy", bundle: .lody)
  ) { [weak self] in self?.copyScript() }

  private lazy var clearItem = Self.barButton(
    symbol: "trash",
    label: ProjectVisibilitySections.text("clear")
  ) { [weak self] in self?.clearScript() }

  private lazy var saveItem = Self.barButton(
    symbol: "checkmark",
    label: RemoteSettingsSections.remote("save"),
    prominent: true
  ) { [weak self] in self?.save() }

  private var loadTask: Task<Void, Never>?

  init(
    target: ProjectSettingsTarget,
    workspaceId: String,
    userId: String,
    service: ProjectSettingsService = .live,
    onLocalScriptsChanged: @escaping @MainActor (ProjectWorktreeConfigData, ProjectWorktreeConfigData) -> Void = { _, _ in },
    onGithubUpdated: @escaping @MainActor (VisibilitySnapshot) -> Void = { _ in }
  ) {
    self.target = target
    self.workspaceId = workspaceId
    self.userId = userId
    self.service = service
    self.onLocalScriptsChanged = onLocalScriptsChanged
    self.onGithubUpdated = onGithubUpdated
    super.init(nibName: nil, bundle: nil)
    title = ProjectVisibilitySections.text("worktree")

    switch target {
    case .local(let item):
      localShellLocked = true
      shell = item.machineOs == "win32" ? .powershell : .bash
    case .github(let repo):
      localShellLocked = false
      savedSetup = repo.worktreeSetup ?? ProjectWorktreeConfigData()
      savedCleanup = repo.worktreeCleanup ?? ProjectWorktreeConfigData()
      draftSetup = savedSetup
      draftCleanup = savedCleanup
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    loadTask?.cancel()
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    stack.spacing = 12

    // Phase segmented switch (Setup | Cleanup)
    phaseControl.selectedSegmentIndex = phase.rawValue
    phaseControl.addAction(UIAction { [weak self] _ in
      guard let self, let next = Phase(rawValue: self.phaseControl.selectedSegmentIndex) else { return }
      self.phase = next
      self.syncTextFromDraft()
      self.render()
    }, for: .valueChanged)
    stack.addArrangedSubview(LodyFormGroup.inset(phaseControl))

    // Shell row: pill for local machine OS, segmented switch for GitHub repos
    shellControl.selectedSegmentIndex = shell.rawValue
    shellControl.addAction(UIAction { [weak self] _ in
      guard let self, let next = Shell(rawValue: self.shellControl.selectedSegmentIndex) else { return }
      self.shell = next
      self.syncTextFromDraft()
      self.render()
    }, for: .valueChanged)

    shellBar.axis = .horizontal
    shellBar.alignment = .center
    shellBar.spacing = 8
    shellBar.addArrangedSubview(shellPill)
    shellBar.addArrangedSubview(shellControl)
    shellBar.addArrangedSubview(offlinePill)
    shellBar.addArrangedSubview(UIView())
    stack.addArrangedSubview(LodyFormGroup.inset(shellBar))

    // Monospace code editor card
    editorCard.backgroundColor = .secondarySystemGroupedBackground
    editorCard.layer.cornerRadius = 14
    editorCard.layer.cornerCurve = .continuous
    editorCard.layer.borderWidth = 0.5
    editorCard.layer.borderColor = UIColor.separator.withAlphaComponent(0.28).cgColor

    textView.font = .monospacedSystemFont(ofSize: 13.5, weight: .regular)
    textView.textColor = .lodyInk
    textView.backgroundColor = .clear
    textView.autocorrectionType = .no
    textView.autocapitalizationType = .none
    textView.smartQuotesType = .no
    textView.smartDashesType = .no
    textView.smartInsertDeleteType = .no
    textView.isScrollEnabled = false
    textView.textContainerInset = UIEdgeInsets(top: 14, left: 12, bottom: 14, right: 12)
    textView.delegate = self
    textView.translatesAutoresizingMaskIntoConstraints = false

    placeholderLabel.font = .monospacedSystemFont(ofSize: 13.5, weight: .regular)
    placeholderLabel.textColor = .placeholderText
    placeholderLabel.numberOfLines = 0
    placeholderLabel.isUserInteractionEnabled = false
    placeholderLabel.translatesAutoresizingMaskIntoConstraints = false

    loadingView.hidesWhenStopped = true
    loadingView.translatesAutoresizingMaskIntoConstraints = false

    editorCard.addSubview(textView)
    editorCard.addSubview(placeholderLabel)
    editorCard.addSubview(loadingView)
    NSLayoutConstraint.activate([
      editorCard.heightAnchor.constraint(greaterThanOrEqualToConstant: 240),
      textView.topAnchor.constraint(equalTo: editorCard.topAnchor),
      textView.bottomAnchor.constraint(equalTo: editorCard.bottomAnchor),
      textView.leadingAnchor.constraint(equalTo: editorCard.leadingAnchor),
      textView.trailingAnchor.constraint(equalTo: editorCard.trailingAnchor),
      placeholderLabel.topAnchor.constraint(equalTo: editorCard.topAnchor, constant: 14),
      placeholderLabel.leadingAnchor.constraint(equalTo: editorCard.leadingAnchor, constant: 17),
      placeholderLabel.trailingAnchor.constraint(equalTo: editorCard.trailingAnchor, constant: -17),
      loadingView.centerXAnchor.constraint(equalTo: editorCard.centerXAnchor),
      loadingView.centerYAnchor.constraint(equalTo: editorCard.centerYAnchor),
    ])
    stack.addArrangedSubview(LodyFormGroup.inset(editorCard))

    // Ephemeral env warning pill (hidden unless export / $env: detected)
    let warnRow = UIStackView(arrangedSubviews: [envWarningPill, UIView()])
    warnRow.axis = .horizontal
    stack.addArrangedSubview(LodyFormGroup.inset(warnRow))

    // Error notice
    let errContainer = LodyFormGroup.inset(errorLabel)
    errContainer.isHidden = true
    errorBox = errContainer
    stack.addArrangedSubview(errContainer)

    syncTextFromDraft()
    render()

    if case .local = target {
      loadLocalScripts()
    }
  }

  override func didMove(toParent parent: UIViewController?) {
    super.didMove(toParent: parent)
    updateBarItems()
  }

  private var isMachineOffline: Bool {
    if case .local(let item) = target { return item.machineStatus == "offline" }
    return false
  }

  private var canEdit: Bool {
    if loading || saving { return false }
    switch target {
    case .local(let item): return item.canManageResources && !isMachineOffline
    case .github: return true
    }
  }

  private var currentDraftText: String {
    let cfg = phase == .cleanup ? draftCleanup : draftSetup
    return shell == .powershell ? (cfg.powershell ?? "") : (cfg.bash ?? "")
  }

  private func setCurrentDraftText(_ value: String) {
    if phase == .cleanup {
      if shell == .powershell { draftCleanup.powershell = value } else { draftCleanup.bash = value }
    } else {
      if shell == .powershell { draftSetup.powershell = value } else { draftSetup.bash = value }
    }
  }

  private var hasDirtyCurrentPhase: Bool {
    if phase == .cleanup {
      return !configsEquivalent(draftCleanup, savedCleanup)
    }
    return !configsEquivalent(draftSetup, savedSetup)
  }

  private func configsEquivalent(_ a: ProjectWorktreeConfigData, _ b: ProjectWorktreeConfigData) -> Bool {
    let aBash = (a.bash ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let bBash = (b.bash ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let aPs = (a.powershell ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let bPs = (b.powershell ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    return aBash == bBash && aPs == bPs
  }

  private func syncTextFromDraft() {
    let value = currentDraftText
    if textView.text != value { textView.text = value }
  }

  private func loadLocalScripts() {
    guard case .local(let item) = target else { return }
    if isMachineOffline {
      render()
      return
    }
    loading = true
    loadError = nil
    render()
    loadTask?.cancel()
    loadTask = Task { [weak self, service, workspaceId, userId] in
      do {
        let params = RuntimeContract.ProjectSettingsParams.getWorktree(
          RuntimeContract.ProjectSettingsParamsGetWorktree(
            workspaceId: workspaceId,
            userId: userId,
            machineId: item.machineId,
            localProjectId: item.localProjectId
          )
        )
        let result = try await service.call(params)
        guard let self, !Task.isCancelled else { return }
        if case .worktree(let payload) = result {
          self.shell = payload.shell == .powershell ? .powershell : .bash
          self.savedSetup = ProjectWorktreeConfigData(
            bash: payload.setup.bash,
            powershell: payload.setup.powershell,
            timeoutMs: payload.setup.timeoutMs
          )
          self.savedCleanup = ProjectWorktreeConfigData(
            bash: payload.cleanup.bash,
            powershell: payload.cleanup.powershell,
            timeoutMs: payload.cleanup.timeoutMs
          )
          self.draftSetup = self.savedSetup
          self.draftCleanup = self.savedCleanup
          self.onLocalScriptsChanged(self.savedSetup, self.savedCleanup)
        }
        self.loading = false
        self.syncTextFromDraft()
        self.render()
      } catch {
        guard let self, !Task.isCancelled else { return }
        self.loading = false
        self.loadError = ProjectVisibilitySections.text("worktreeLoadFailed")
        self.render()
      }
    }
  }

  private func render() {
    shellControl.isHidden = localShellLocked
    if localShellLocked {
      shellPill.update(text: shell.title, symbol: "terminal", tone: .neutral)
    } else {
      shellPill.update(text: nil)
    }

    if isMachineOffline {
      offlinePill.update(
        text: String(localized: "devices.offline", bundle: .lody),
        symbol: "wifi.slash",
        tone: .neutral
      )
    } else {
      offlinePill.update(text: nil)
    }

    textView.isEditable = canEdit
    if loading {
      textView.alpha = 0.2
    } else if canEdit {
      textView.alpha = 1.0
    } else {
      textView.alpha = 0.65
    }
    placeholderLabel.text = ProjectSettingsService.worktreePlaceholder(
      shell: shell.wireValue,
      phase: phase.wireValue
    )
    placeholderLabel.isHidden = loading || !textView.text.isEmpty
    if loading { loadingView.startAnimating() } else { loadingView.stopAnimating() }

    let hasEnv = ProjectSettingsService.scriptSetsEphemeralEnv(
      shell: shell.wireValue,
      script: textView.text
    )
    if hasEnv {
      envWarningPill.update(
        text: ProjectVisibilitySections.text("worktreeEnvHint"),
        symbol: "info.circle",
        tone: .neutral
      )
    } else {
      envWarningPill.update(text: nil)
    }

    errorLabel.text = loadError
    errorBox?.isHidden = loadError == nil

    updateBarItems()
  }

  private func updateBarItems() {
    let hasText = !textView.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    copyItem.isEnabled = hasText && !loading
    clearItem.isEnabled = canEdit && hasText
    saveItem.isEnabled = canEdit && hasDirtyCurrentPhase
    var right: [UIBarButtonItem] = [saveItem]
    if canEdit && hasText { right.append(clearItem) }
    if hasText { right.append(copyItem) }
    header?.rightBarButtonItems = right
  }

  func textViewDidChange(_ textView: UITextView) {
    setCurrentDraftText(textView.text)
    render()
  }

  private func copyScript() {
    guard !textView.text.isEmpty else { return }
    UIPasteboard.general.string = textView.text
    LodyToastOverlay.shared.show(message: String(localized: "native.chat.copied", bundle: .lody), kind: .neutral)
  }

  private func clearScript() {
    guard canEdit else { return }
    textView.text = ""
    setCurrentDraftText("")
    render()
  }

  private func save() {
    guard canEdit, hasDirtyCurrentPhase else { return }
    view.endEditing(true)
    saving = true
    loadError = nil
    let activePhase = phase
    let configToSave = activePhase == .cleanup ? draftCleanup : draftSetup
    render()

    Task { [weak self, service, target, workspaceId, userId] in
      do {
        switch target {
        case .local(let item):
          let wireConfig = RuntimeContract.WorktreeScriptConfig(
            bash: configToSave.bash?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? configToSave.bash : nil,
            powershell: configToSave.powershell?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? configToSave.powershell : nil,
            timeoutMs: configToSave.timeoutMs
          )
          let params = RuntimeContract.ProjectSettingsParams.setWorktree(
            RuntimeContract.ProjectSettingsParamsSetWorktree(
              workspaceId: workspaceId,
              userId: userId,
              machineId: item.machineId,
              localProjectId: item.localProjectId,
              phase: activePhase == .cleanup ? .cleanup : .setup,
              config: wireConfig
            )
          )
          let result = try await service.call(params)
          guard let self else { return }
          if case .worktreeSaved(let payload) = result {
            let normalized = ProjectWorktreeConfigData(
              bash: payload.config.bash,
              powershell: payload.config.powershell,
              timeoutMs: payload.config.timeoutMs
            )
            if activePhase == .cleanup {
              self.savedCleanup = normalized
              self.draftCleanup = normalized
            } else {
              self.savedSetup = normalized
              self.draftSetup = normalized
            }
            self.onLocalScriptsChanged(self.savedSetup, self.savedCleanup)
          }
        case .github(let repo):
          let snapshot = try await service.visibility(
            .setGithubWorktree(workspaceId, repoFullName: repo.repoFullName, phase: activePhase.wireValue, config: configToSave),
            userId
          )
          guard let self else { return }
          if let fresh = snapshot.githubRepos?.first(where: { $0.repoFullName == repo.repoFullName }) {
            self.savedSetup = fresh.worktreeSetup ?? ProjectWorktreeConfigData()
            self.savedCleanup = fresh.worktreeCleanup ?? ProjectWorktreeConfigData()
            if activePhase == .cleanup { self.draftCleanup = self.savedCleanup } else { self.draftSetup = self.savedSetup }
          } else {
            if activePhase == .cleanup { self.savedCleanup = configToSave } else { self.savedSetup = configToSave }
          }
          self.onGithubUpdated(snapshot)
        }
        guard let self else { return }
        self.saving = false
        self.syncTextFromDraft()
        LodyToastOverlay.shared.show(message: ProjectVisibilitySections.text("saved"), kind: .neutral)
        self.render()
      } catch {
        guard let self else { return }
        self.saving = false
        self.loadError = ProjectVisibilitySections.text("worktreeSaveFailed")
        LodyToastOverlay.shared.show(message: ProjectVisibilitySections.text("worktreeSaveFailed"), kind: .error)
        self.render()
      }
    }
  }
}
