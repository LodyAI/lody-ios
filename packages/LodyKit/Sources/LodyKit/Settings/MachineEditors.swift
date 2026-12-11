import UIKit

/// Rename: one field, Save only when changed, unsaved edits guarded on every dismissal path.
@MainActor
final class MachineRenameController: LodyFormController, UIAdaptivePresentationControllerDelegate {
  private let machine: ResolvedMachine
  private let userId: String
  private let workspaceId: String
  private let service: MachinesService
  private let onSaved: @MainActor (String) -> Void
  private var busy = false

  private lazy var nameField = LodyFormField(
    id: "machine-rename-input",
    label: MachinesProjection.text("rename"),
    text: machine.displayName,
    limit: 200
  )
  private lazy var cancelItem = Self.barButton(
    symbol: "xmark",
    label: String(localized: "common.cancel", bundle: .lody)
  ) { [weak self] in
    self?.attemptClose()
  }
  private lazy var saveItem = Self.barButton(
    symbol: "checkmark",
    label: String(localized: "settings.remote.save", bundle: .lody),
    prominent: true
  ) { [weak self] in
    self?.save()
  }

  private var hasUnsavedChanges: Bool {
    nameField.trimmed != machine.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  init(
    machine: ResolvedMachine,
    userId: String,
    workspaceId: String,
    service: MachinesService,
    onSaved: @escaping @MainActor (String) -> Void
  ) {
    self.machine = machine
    self.userId = userId
    self.workspaceId = workspaceId
    self.service = service
    self.onSaved = onSaved
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    nameField.placeholder = machine.displayName
    nameField.clearButtonMode = .whileEditing
    nameField.returnKeyType = .done
    nameField.changed = { [weak self] in self?.render() }
    stack.addArrangedSubview(LodyFormGroup(nameField))
    render()
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    // Focused with the name selected, so typing replaces it.
    guard nameField.becomeFirstResponder() else { return }
    DispatchQueue.main.async { [weak self] in self?.nameField.selectAll(nil) }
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
    guard hasUnsavedChanges else {
      closeForm()
      return
    }
    let alert = UIAlertController(title: MachinesProjection.text("discardTitle"), message: nil, preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: MachinesProjection.text("keepEditing"), style: .cancel))
    alert.addAction(UIAlertAction(title: MachinesProjection.text("discard"), style: .destructive) { [weak self] _ in
      MainActor.assumeIsolated { self?.closeForm() }
    })
    present(alert, animated: true)
  }

  private func render() {
    guard isViewLoaded else { return }
    nameField.isEnabled = !busy
    cancelItem.isEnabled = !busy
    saveItem.isEnabled = !busy && !nameField.trimmed.isEmpty && hasUnsavedChanges
    navigationController?.isModalInPresentation = hasUnsavedChanges || busy
  }

  private func save() {
    let trimmed = nameField.trimmed
    guard !busy, !trimmed.isEmpty, hasUnsavedChanges else { return }
    busy = true
    render()
    Task { [weak self, service, userId, workspaceId, machine] in
      do {
        try await service.rename(userId, workspaceId, machine.id, machine.item.name, trimmed)
        guard let self else { return }
        self.busy = false
        self.onSaved(trimmed)
        self.closeForm()
      } catch {
        guard let self else { return }
        self.busy = false
        LodyToastOverlay.shared.show(message: MachineSettingsError.message(error), kind: .error)
        self.render()
      }
    }
  }
}

/// A machine's folders or agents, nothing else.
@MainActor
final class MachineResourcesController: UIViewController {
  enum Kind { case folders, agents }

  private let list = LodyGroupedList(frame: .zero)
  private let kind: Kind
  private let machine: ResolvedMachine

  init(kind: Kind, machine: ResolvedMachine) {
    self.kind = kind
    self.machine = machine
    super.init(nibName: nil, bundle: nil)
    title = MachinesProjection.text(kind == .folders ? "folders" : "agents")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    list.frame = view.bounds
    list.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    list.setPlaceholder("")
    view.addSubview(list)
    var section = LodyListSection()
    section.id = kind == .folders ? "folders" : "agents"
    section.rows = kind == .folders ? folderRows() : agentRows()
    list.setSections([section], animated: false)
  }

  private func folderRows() -> [LodyListRow] {
    machine.item.projects.map { project in
      var row = LodyListRow()
      row.id = "folder:\(project.id)"
      row.image = "folder"
      row.title = project.name
      // Paths stay private to the machine's owner.
      if machine.access.isOwn {
        row.subtitle = project.rootPath
        row.subtitleMono = true
      }
      return row
    }
  }

  private func agentRows() -> [LodyListRow] {
    machine.item.agents.map { agent in
      var row = LodyListRow()
      row.id = "agent:\(agent.id)"
      row.title = agent.name
      if let asset = LodyAgentIcon.asset(cliType: agent.cliType ?? "", agentType: agent.agentType ?? "") {
        row.imageAsset = asset
      } else {
        row.image = "sparkles"
      }
      return row
    }
  }
}
