import LodyCore
import LodyDesignSystem
import SwiftUI
import UIKit

/// Level 2: Compact, icon-led Agent Role editor matching the New Chat composer pattern.
/// Detailed Agent run options (Agent, Model, Reasoning, Mode, Fast, Plan, dynamic ACP options)
/// live behind each target machine's Composer-style `Model · Reasoning` summary row and open in
/// `CreateRunConfigSheetController`.
@MainActor
final class AgentRoleEditorController: LodyFormController, UITextFieldDelegate {
  /// The Role as it will read once saved, or nil for a delete; shown in the list immediately.
  var willChange: ((_ id: String, _ role: AgentRole?) -> Void)?
  var saved: ((AgentRoleSnapshot) -> Void)?
  var failed: (() -> Void)?

  private let workspace: SettingsWorkspace
  private let scope: SettingsScope
  private let role: AgentRole?
  private let draft: AgentRoleDraft
  private let service: AgentRoleService
  private let writable: Bool
  private let readOnly: Bool

  private var busy = false
  private var uncertain = false
  private var failure = ""
  private var observer: NSObjectProtocol?
  private var draftObserverToken: UUID?
  private weak var activeRunConfigSheet: CreateRunConfigSheetController?
  private var activeRunConfigMachineId: String?

  // Header bar items
  private let savingSpinner: UIActivityIndicatorView = {
    let view = UIActivityIndicatorView(style: .medium)
    view.hidesWhenStopped = true
    return view
  }()
  private lazy var savingItem = UIBarButtonItem(customView: savingSpinner)
  private lazy var saveItem = Self.barButton(
    symbol: "checkmark",
    label: String(localized: "common.save", bundle: .lody),
    prominent: true
  ) { [weak self] in self?.mutate() }

  // Identity section controls
  private let emojiButton = UIButton(type: .system)
  private let emojiEditBadge = UIImageView(image: UIImage(systemName: "pencil.circle.fill"))
  private let nameField = UITextField()
  private let mentionPill = LodyFormPill()
  private let readOnlyPill = LodyFormPill()
  private let descriptionField = UITextField()

  // Targets section
  private let targetsSectionStack = UIStackView()
  private let targetsHeaderRow = UIStackView()
  private let addMachineButton = UIButton(type: .system)
  private let targetsCardsStack = UIStackView()

  // Behavior section
  private let promptRow = LodyFormValueRow(
    id: "role-prompt",
    title: AgentRoleSections.text("prompt"),
    symbol: "text.alignleft"
  )
  private let shareIcon = UIImageView(image: UIImage(systemName: "globe"))
  private let shareSwitch = UISwitch()
  private let deleteRow = LodyFormValueRow(
    id: "role-delete",
    title: AgentRoleSections.text("delete"),
    symbol: "trash",
    destructive: true
  )

  // Inline error banner
  private let errorLabel = LodyFormGroup.caption(color: .systemRed, size: 13.5)
  private lazy var errorView = LodyFormGroup.inset(errorLabel)
  private var lastTargetsRenderKey = ""

  init(
    workspace: SettingsWorkspace,
    scope: SettingsScope,
    role: AgentRole?,
    snapshot: AgentRoleSnapshot,
    writable: Bool = true,
    service: @escaping AgentRoleService
  ) {
    self.workspace = workspace
    self.scope = scope
    self.role = role
    self.writable = writable
    self.service = service
    let roleReadOnly = role.map { !AgentRoleSections.editable($0, userId: workspace.userId) } ?? false
    self.readOnly = !writable || roleReadOnly
    self.draft = AgentRoleDraft(role: role, snapshot: snapshot)
    super.init(nibName: nil, bundle: nil)
    if let existingName = role?.name, !existingName.isEmpty {
      title = existingName
    } else {
      title = text(role == nil ? "add" : "edit")
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    if let observer { NotificationCenter.default.removeObserver(observer) }
    if let draftObserverToken { draft.removeObserver(draftObserverToken) }
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    errorLabel.accessibilityIdentifier = "role-error"
    errorLabel.numberOfLines = 0
    errorView.isHidden = true

    stack.addArrangedSubview(errorView)
    stack.addArrangedSubview(LodyFormGroup(identityHeroRow(), descriptionCompactRow()))
    stack.addArrangedSubview(buildTargetsSection())
    stack.addArrangedSubview(LodyFormGroup(promptRow, shareRow()))
    if role != nil, !readOnly {
      deleteRow.update(chevron: false)
      deleteRow.addAction(UIAction { [weak self] _ in self?.confirmDelete() }, for: .touchUpInside)
      stack.addArrangedSubview(LodyFormGroup(deleteRow))
    }

    promptRow.addAction(UIAction { [weak self] _ in self?.openPromptEditor() }, for: .touchUpInside)

    draftObserverToken = draft.observe { [weak self] in
      guard let self else { return }
      self.render()
      self.syncActiveRunConfigSheet()
    }
    observer = NotificationCenter.default.addObserver(forName: scope.change, object: nil, queue: .main) { [weak self] _ in
      Task { @MainActor [weak self] in
        guard let self, !self.scopeValid else { return }
        self.activeRunConfigSheet?.dismissCleanly(animated: false)
        LodyShell.shared.close(from: self)
      }
    }

    render()
  }

  override func didMove(toParent parent: UIViewController?) {
    super.didMove(toParent: parent)
    renderHeaderAndValidation()
  }

  private var editable: Bool { !readOnly && !busy && !uncertain }
  private var scopeValid: Bool { scope.current().key == workspace.key }

  // MARK: - Identity Hero Card

  private func identityHeroRow() -> UIView {
    let container = UIView()

    emojiButton.translatesAutoresizingMaskIntoConstraints = false
    emojiButton.titleLabel?.font = .systemFont(ofSize: 28)
    emojiButton.backgroundColor = .tertiarySystemFill
    emojiButton.layer.cornerRadius = 16
    emojiButton.layer.cornerCurve = .continuous
    emojiButton.accessibilityIdentifier = "role-emoji"
    emojiButton.accessibilityLabel = text("emoji")
    emojiButton.addAction(UIAction { [weak self] _ in self?.openEmojiPicker() }, for: .touchUpInside)

    emojiEditBadge.translatesAutoresizingMaskIntoConstraints = false
    emojiEditBadge.tintColor = .lodySecondary
    emojiEditBadge.backgroundColor = .systemBackground
    emojiEditBadge.layer.cornerRadius = 9
    emojiEditBadge.clipsToBounds = true
    emojiEditBadge.isUserInteractionEnabled = false
    emojiButton.addSubview(emojiEditBadge)

    NSLayoutConstraint.activate([
      emojiButton.widthAnchor.constraint(equalToConstant: 54),
      emojiButton.heightAnchor.constraint(equalToConstant: 54),
      emojiEditBadge.widthAnchor.constraint(equalToConstant: 18),
      emojiEditBadge.heightAnchor.constraint(equalToConstant: 18),
      emojiEditBadge.trailingAnchor.constraint(equalTo: emojiButton.trailingAnchor, constant: 3),
      emojiEditBadge.bottomAnchor.constraint(equalTo: emojiButton.bottomAnchor, constant: 3),
    ])

    nameField.font = .dynamic(of: 18, weight: .semibold)
    nameField.textColor = .lodyInk
    nameField.placeholder = text("name")
    nameField.clearButtonMode = .whileEditing
    nameField.returnKeyType = .done
    nameField.accessibilityIdentifier = "role-name"
    nameField.delegate = self
    nameField.addAction(UIAction { [weak self] _ in self?.nameChanged() }, for: .editingChanged)

    let pillsRow = UIStackView(arrangedSubviews: [mentionPill, readOnlyPill, UIView()])
    pillsRow.axis = .horizontal
    pillsRow.alignment = .center
    pillsRow.spacing = 6

    let rightStack = UIStackView(arrangedSubviews: [nameField, pillsRow])
    rightStack.axis = .vertical
    rightStack.spacing = 4

    let hStack = UIStackView(arrangedSubviews: [emojiButton, rightStack])
    hStack.axis = .horizontal
    hStack.alignment = .center
    hStack.spacing = 14
    hStack.translatesAutoresizingMaskIntoConstraints = false
    container.addSubview(hStack)

    NSLayoutConstraint.activate([
      hStack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
      hStack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
      hStack.topAnchor.constraint(equalTo: container.topAnchor, constant: 14),
      hStack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -14),
    ])
    return container
  }

  private func descriptionCompactRow() -> UIView {
    descriptionField.font = .dynamic(of: 15, weight: .regular)
    descriptionField.textColor = .lodyInk
    descriptionField.placeholder = text("description")
    descriptionField.clearButtonMode = .whileEditing
    descriptionField.returnKeyType = .done
    descriptionField.accessibilityIdentifier = "role-description"
    descriptionField.delegate = self
    descriptionField.addAction(UIAction { [weak self] _ in self?.descriptionChanged() }, for: .editingChanged)
    return makeBorderlessFieldRow(symbol: "text.quote", field: descriptionField, trailingView: nil)
  }

  // MARK: - Targets Section

  private func buildTargetsSection() -> UIView {
    targetsSectionStack.axis = .vertical
    targetsSectionStack.spacing = 10

    let icon = UIImageView(image: UIImage(systemName: "desktopcomputer"))
    icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
    icon.tintColor = .lodySecondary
    icon.setContentHuggingPriority(.required, for: .horizontal)

    let titleLabel = UILabel()
    titleLabel.text = text("target")
    titleLabel.font = .dynamic(of: 13, weight: .semibold)
    titleLabel.textColor = .lodySecondary

    var addConfig = UIButton.Configuration.plain()
    addConfig.image = UIImage(
      systemName: "plus.circle.fill",
      withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
    )
    addConfig.title = text("addMachine")
    addConfig.imagePadding = 4
    addConfig.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 2)
    addConfig.baseForegroundColor = .lodyAccent
    addConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
      var out = incoming
      out.font = .dynamic(of: 13, weight: .semibold)
      return out
    }
    addMachineButton.configuration = addConfig
    addMachineButton.showsMenuAsPrimaryAction = true
    addMachineButton.accessibilityIdentifier = "role-add-machine"

    targetsHeaderRow.axis = .horizontal
    targetsHeaderRow.alignment = .center
    targetsHeaderRow.spacing = 6
    targetsHeaderRow.isLayoutMarginsRelativeArrangement = true
    targetsHeaderRow.layoutMargins = UIEdgeInsets(top: 2, left: 4, bottom: 0, right: 2)
    targetsHeaderRow.addArrangedSubview(icon)
    targetsHeaderRow.addArrangedSubview(titleLabel)
    targetsHeaderRow.addArrangedSubview(UIView())
    targetsHeaderRow.addArrangedSubview(addMachineButton)

    targetsCardsStack.axis = .vertical
    targetsCardsStack.spacing = 12
    targetsCardsStack.accessibilityIdentifier = "role-targets"

    targetsSectionStack.addArrangedSubview(targetsHeaderRow)
    targetsSectionStack.addArrangedSubview(targetsCardsStack)
    return targetsSectionStack
  }

  private func shareRow() -> UIView {
    let row = UIView()
    shareIcon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 16, weight: .medium)
    shareIcon.contentMode = .scaleAspectFit
    shareIcon.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      shareIcon.widthAnchor.constraint(equalToConstant: 20),
      shareIcon.heightAnchor.constraint(equalToConstant: 20),
    ])

    let label = UILabel()
    label.text = text("workspace")
    label.font = .dynamic(of: 16, weight: .regular)
    label.textColor = .lodyInk

    shareSwitch.onTintColor = .lodyAccent
    shareSwitch.accessibilityIdentifier = "role-shared"
    shareSwitch.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      self.draft.shareWithWorkspace = self.shareSwitch.isOn
      self.renderBehavior()
    }, for: .valueChanged)

    let hStack = UIStackView(arrangedSubviews: [shareIcon, label, UIView(), shareSwitch])
    hStack.axis = .horizontal
    hStack.alignment = .center
    hStack.spacing = 12
    hStack.translatesAutoresizingMaskIntoConstraints = false
    row.addSubview(hStack)

    NSLayoutConstraint.activate([
      row.heightAnchor.constraint(greaterThanOrEqualToConstant: 48),
      hStack.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 16),
      hStack.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -16),
      hStack.topAnchor.constraint(equalTo: row.topAnchor, constant: 8),
      hStack.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -8),
    ])
    return row
  }

  // MARK: - Rendering

  private func render() {
    renderHeaderAndValidation()
    renderTargetsIfNeeded()
    renderBehavior()
  }

  private func renderHeaderAndValidation() {
    let trimmedName = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
    title = trimmedName.isEmpty ? text("add") : trimmedName

    emojiButton.setTitle(draft.emoji, for: .normal)
    emojiButton.isEnabled = editable
    emojiEditBadge.isHidden = !editable

    if nameField.text != draft.name { nameField.text = draft.name }
    nameField.isEnabled = editable
    if descriptionField.text != draft.description { descriptionField.text = draft.description }
    descriptionField.isEnabled = editable

    let errors = draft.validationErrors()
    let slug = AgentRoleDraft.normalizeMentionSlug(draft.name)
    if draft.targets.count <= 1 && !slug.isEmpty {
      let tone: LodyFormBadgeTone = errors.contains(.nameTaken) ? .destructive : .neutral
      mentionPill.update(text: "@\(slug)", tone: tone)
    } else {
      mentionPill.update(text: nil)
    }

    if errors.contains(.nameTaken) {
      readOnlyPill.update(text: text("duplicate"), symbol: "exclamationmark.circle", tone: .destructive)
    } else if readOnly {
      let reason: String? = !writable ? text("cachedReadOnly") : nil
      readOnlyPill.update(text: reason, symbol: "lock.fill", tone: .neutral)
    } else {
      readOnlyPill.update(text: nil)
    }

    if !failure.isEmpty {
      errorLabel.text = failure
      errorView.isHidden = false
    } else if let role, !AgentRoleSections.editable(role, userId: workspace.userId) {
      errorLabel.textColor = .lodySecondary
      errorLabel.text = role.ownerUserId != workspace.userId ? text("readOnly") : text("invalid")
      errorView.isHidden = false
    } else if !writable {
      errorLabel.textColor = .lodySecondary
      errorLabel.text = text("cachedReadOnly")
      errorView.isHidden = false
    } else {
      errorView.isHidden = true
    }

    if readOnly {
      header?.rightBarButtonItems = []
    } else if busy {
      savingSpinner.startAnimating()
      header?.rightBarButtonItems = [savingItem]
    } else {
      savingSpinner.stopAnimating()
      saveItem.isEnabled = editable && errors.isEmpty
      header?.rightBarButtonItems = [saveItem]
    }
    deleteRow.isEnabled = editable
  }

  private func renderBehavior() {
    let trimmedPrompt = draft.promptPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmedPrompt.isEmpty {
      promptRow.update(value: "", placeholder: false, badge: nil, chevron: true)
    } else {
      let singleLine = trimmedPrompt.replacingOccurrences(of: "\n", with: " ")
      promptRow.update(value: singleLine, placeholder: false, badge: nil, chevron: true)
    }
    promptRow.isEnabled = !busy

    if shareSwitch.isOn != draft.shareWithWorkspace { shareSwitch.setOn(draft.shareWithWorkspace, animated: false) }
    shareSwitch.isEnabled = editable
    shareIcon.tintColor = draft.shareWithWorkspace ? .lodyAccent : .lodySecondary
  }

  private func renderTargetsIfNeeded() {
    let key = targetsRenderKey()
    guard key != lastTargetsRenderKey else { return }
    lastTargetsRenderKey = key
    renderTargets()
  }

  private func targetsRenderKey() -> String {
    let parts = draft.targets.map { t in
      let opts = t.configOptionValues.keys.sorted().map { "\($0)=\(String(describing: t.configOptionValues[$0]))" }.joined(separator: ",")
      return "\(t.machineId)|\(t.agentConfigId)|\(t.state.rawValue)|\(t.modelId ?? "")|\(t.modeId ?? "")|\(opts)|\(t.alias)"
    }
    let aliasDup = draft.validationErrors().contains(.aliasTaken)
    return "\(editable)|\(aliasDup)|\(parts.joined(separator: ";"))"
  }

  private func renderTargets() {
    let addable = draft.addableMachines
    addMachineButton.isHidden = !editable || addable.isEmpty
    if !addable.isEmpty {
      addMachineButton.menu = UIMenu(children: addable.map { machine in
        let sym = machine.online == true ? "circle.fill" : "desktopcomputer"
        let img = UIImage(systemName: sym)?.withTintColor(
          machine.online == true ? .systemGreen : .lodySecondary,
          renderingMode: .alwaysOriginal
        )
        return UIAction(title: machine.name, image: img) { [weak self] _ in
          self?.draft.addMachine(machine.id)
        }
      })
    }

    targetsCardsStack.arrangedSubviews.forEach {
      targetsCardsStack.removeArrangedSubview($0)
      $0.removeFromSuperview()
    }

    if draft.targets.isEmpty {
      let emptyRow = LodyFormBadgeRow(id: "role-no-machines", title: text("target"), symbol: "desktopcomputer")
      emptyRow.update(badge: text("machineUnavailable"), tone: .warning)
      targetsCardsStack.addArrangedSubview(LodyFormGroup(emptyRow))
      return
    }

    let multi = draft.targets.count > 1
    for target in draft.targets {
      targetsCardsStack.addArrangedSubview(makeTargetCard(target: target, multi: multi))
    }
  }

  private func makeTargetCard(target: AgentRoleTargetDraft, multi: Bool) -> UIView {
    let machineId = target.machineId
    let online = draft.isOnline(machineId)
    var rows: [UIView] = []

    // 1. Computer row (single-target picker OR multi-target header with @slug + quick remove)
    if multi {
      rows.append(makeMultiTargetHeaderRow(target: target, online: online))
    } else {
      rows.append(makeSingleTargetMachineRow(target: target, online: online))
    }

    // 2. Composer-style Run Config Summary Row (`Model · Effort` / `Agent · Mode ›`)
    rows.append(makeComposerRunConfigRow(target: target))

    // 3. Per-target borderless @Alias row (multi-target only)
    if multi {
      let aliasField = UITextField()
      aliasField.font = .dynamic(of: 15, weight: .regular)
      aliasField.textColor = .lodyInk
      aliasField.text = target.alias
      aliasField.placeholder = AgentRoleDraft.mentionSlug(
        roleName: draft.name,
        alias: "",
        machineName: target.machineName,
        multiTarget: true
      )
      aliasField.clearButtonMode = .whileEditing
      aliasField.returnKeyType = .done
      aliasField.autocorrectionType = .no
      aliasField.autocapitalizationType = .none
      aliasField.isEnabled = editable
      aliasField.accessibilityIdentifier = "role-alias:\(machineId)"
      aliasField.delegate = self
      aliasField.addAction(UIAction { [weak self, weak aliasField] _ in
        guard let self, let aliasField else { return }
        let value = String((aliasField.text ?? "").prefix(60))
        if aliasField.text != value { aliasField.text = value }
        if let idx = self.draft.index(of: machineId) {
          self.draft.targets[idx].alias = value
          self.renderHeaderAndValidation()
        }
      }, for: .editingChanged)

      let dupPill: LodyFormPill?
      if draft.validationErrors().contains(.aliasTaken) {
        let pill = LodyFormPill()
        pill.update(text: text("duplicate"), symbol: "exclamationmark.circle", tone: .destructive)
        dupPill = pill
      } else {
        dupPill = nil
      }
      rows.append(makeBorderlessFieldRow(symbol: "at", field: aliasField, trailingView: dupPill))
    }

    // 4. Compatibility Warning Banner (only if saved runConfig has unsupported pins)
    let issues = draft.issues(for: target)
    if !issues.isEmpty {
      rows.append(makeIssuesBanner(issues: issues))
    }

    return LodyFormGroup(rows: rows)
  }

  private func makeSingleTargetMachineRow(target: AgentRoleTargetDraft, online: Bool?) -> UIView {
    let machineId = target.machineId
    let available = draft.availableMachines
    if editable && available.count > 1 {
      let picker = UIButton.lodyFormPicker("role-machine")
      picker.configuration?.title = target.machineName
      picker.configuration?.baseForegroundColor = target.state == .machineUnavailable ? .systemOrange : .lodyInk
      picker.menu = UIMenu(children: available.map { machine in
        let sym = machine.online == true ? "circle.fill" : "desktopcomputer"
        let img = UIImage(systemName: sym)?.withTintColor(
          machine.online == true ? .systemGreen : .lodySecondary,
          renderingMode: .alwaysOriginal
        )
        return UIAction(
          title: machine.name,
          image: img,
          state: machine.id == machineId ? .on : .off
        ) { [weak self] _ in
          self?.draft.switchMachine(from: machineId, to: machine.id)
        }
      })
      return makeIconPickerRow(
        id: "role-machine-row",
        symbol: "desktopcomputer",
        statusOnline: online,
        title: String(localized: "create.label.machine", bundle: .lody),
        picker: picker
      )
    }

    let badgeRow = LodyFormBadgeRow(
      id: "role-machine-readonly",
      title: String(localized: "create.label.machine", bundle: .lody),
      symbol: "desktopcomputer"
    )
    let tone: LodyFormBadgeTone = target.state == .machineUnavailable ? .warning : .neutral
    let status = target.state == .machineUnavailable ? text("machineUnavailable") : target.machineName
    badgeRow.update(badge: status, tone: tone)
    return badgeRow
  }

  private func makeMultiTargetHeaderRow(target: AgentRoleTargetDraft, online: Bool?) -> UIView {
    let container = UIView()
    container.accessibilityIdentifier = "role-target-header:\(target.machineId)"

    let leading = UIView()
    leading.translatesAutoresizingMaskIntoConstraints = false
    if let online {
      let dot = makeStatusDot(online: online)
      leading.addSubview(dot)
      NSLayoutConstraint.activate([
        leading.widthAnchor.constraint(equalToConstant: 20),
        leading.heightAnchor.constraint(equalToConstant: 20),
        dot.centerXAnchor.constraint(equalTo: leading.centerXAnchor),
        dot.centerYAnchor.constraint(equalTo: leading.centerYAnchor),
      ])
    } else {
      let icon = UIImageView(image: UIImage(systemName: "desktopcomputer"))
      icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)
      icon.tintColor = .lodySecondary
      icon.translatesAutoresizingMaskIntoConstraints = false
      leading.addSubview(icon)
      NSLayoutConstraint.activate([
        leading.widthAnchor.constraint(equalToConstant: 20),
        leading.heightAnchor.constraint(equalToConstant: 20),
        icon.centerXAnchor.constraint(equalTo: leading.centerXAnchor),
        icon.centerYAnchor.constraint(equalTo: leading.centerYAnchor),
      ])
    }

    let titleLabel = UILabel()
    titleLabel.text = target.machineName
    titleLabel.font = .dynamic(of: 15, weight: .semibold)
    titleLabel.textColor = target.state == .machineUnavailable ? .systemOrange : .lodyInk
    titleLabel.lineBreakMode = .byTruncatingTail

    let slugPill = LodyFormPill()
    let slug = draft.mentionSlug(for: target)
    if !slug.isEmpty {
      slugPill.update(text: "@\(slug)", tone: .neutral)
    }

    var arranged: [UIView] = [leading, titleLabel, UIView(), slugPill]

    if editable {
      let removeBtn = UIButton(type: .system)
      removeBtn.setImage(
        UIImage(
          systemName: "minus.circle.fill",
          withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .regular)
        ),
        for: .normal
      )
      removeBtn.tintColor = .systemRed
      removeBtn.accessibilityLabel = text("removeMachine")
      removeBtn.accessibilityIdentifier = "role-remove-target:\(target.machineId)"
      removeBtn.setContentHuggingPriority(.required, for: .horizontal)
      removeBtn.addAction(UIAction { [weak self] _ in
        self?.draft.removeMachine(target.machineId)
      }, for: .touchUpInside)
      arranged.append(removeBtn)
    }

    let row = UIStackView(arrangedSubviews: arranged)
    row.axis = .horizontal
    row.alignment = .center
    row.spacing = 10
    row.translatesAutoresizingMaskIntoConstraints = false
    container.addSubview(row)

    NSLayoutConstraint.activate([
      container.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
      row.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
      row.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
      row.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),
      row.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -10),
    ])
    return container
  }

  /// Composer-style summary row: `[Agent Mark] Model  Reasoning` + `Agent · Mode` + compact status
  /// icons (`⚡`, `🗺`, warning) + disclosure chevron. Tapping opens `CreateRunConfigSheetController`.
  private func makeComposerRunConfigRow(target: AgentRoleTargetDraft) -> UIView {
    let machineId = target.machineId
    let sel = draft.selectors(for: target)
    let issues = draft.issues(for: target)
    let machineAgents = draft.agents(on: machineId)
    let canOpen = editable && (!machineAgents.isEmpty || !sel.capabilitiesUnavailable)

    let button = UIControl()
    button.accessibilityIdentifier = "role-run-config:\(machineId)"
    button.isEnabled = canOpen
    if canOpen {
      button.addAction(UIAction { [weak self] _ in
        self?.presentRunConfigSheet(for: machineId)
      }, for: .touchUpInside)
    }

    let brandView = UIImageView(image: agentImage(cliType: target.cliType, agentType: target.agentType))
    brandView.tintColor = .lodyInk
    brandView.contentMode = .scaleAspectFit
    brandView.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      brandView.widthAnchor.constraint(equalToConstant: 22),
      brandView.heightAnchor.constraint(equalToConstant: 22),
    ])

    let modelName: String? = sel.selectedModelId.flatMap { id in
      sel.models.first(where: { $0.id == id })?.name ?? (id.isEmpty ? nil : id)
    }
    let effortName: String? = sel.selectedEffort.flatMap { id in
      sel.efforts.first(where: { $0.id == id })?.name ?? AgentRoleDraft.formatEffortLabel(id)
    }

    let primaryLabel = UILabel()
    primaryLabel.lineBreakMode = .byTruncatingTail
    if let modelName, !modelName.isEmpty {
      let attributed = NSMutableAttributedString(
        string: modelName,
        attributes: [.font: UIFont.dynamic(of: 16, weight: .semibold), .foregroundColor: UIColor.lodyInk]
      )
      if let effortName, !effortName.isEmpty {
        attributed.append(NSAttributedString(
          string: "  \(effortName)",
          attributes: [.font: UIFont.dynamic(of: 15, weight: .regular), .foregroundColor: UIColor.lodySecondary]
        ))
      }
      primaryLabel.attributedText = attributed
    } else {
      primaryLabel.text = target.agentName
      primaryLabel.font = .dynamic(of: 16, weight: .semibold)
      primaryLabel.textColor = target.state == .configured ? .lodyInk : .systemOrange
    }

    let subtitleStack = UIStackView()
    subtitleStack.axis = .horizontal
    subtitleStack.alignment = .center
    subtitleStack.spacing = 6

    var metaParts: [String] = []
    if modelName != nil {
      metaParts.append(target.agentName)
    }
    if target.state != .configured {
      metaParts.append(text(target.state.rawValue))
    } else if sel.capabilitiesUnavailable {
      metaParts.append(text("capabilitiesUnavailable"))
    } else if let perm = sel.permission, let selectedPermId = perm.selectedId {
      let permName = perm.options.first(where: { $0.id == selectedPermId })?.name ?? selectedPermId
      let permStyle = AgentRoleDraft.permissionSymbol(for: selectedPermId)
      if permStyle.warning {
        let shield = UIImageView(image: UIImage(systemName: permStyle.symbol))
        shield.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        shield.tintColor = .systemOrange
        subtitleStack.addArrangedSubview(shield)
      }
      metaParts.append(permName)
    }

    let subLabel = UILabel()
    subLabel.text = metaParts.joined(separator: " · ")
    subLabel.font = .dynamic(of: 13, weight: .regular)
    subLabel.textColor = target.state == .configured ? .lodySecondary : .systemOrange
    subLabel.lineBreakMode = .byTruncatingTail
    subtitleStack.addArrangedSubview(subLabel)

    if sel.fast?.enabled == true {
      let bolt = UIImageView(image: UIImage(systemName: "bolt.fill"))
      bolt.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
      bolt.tintColor = .systemOrange
      subtitleStack.addArrangedSubview(bolt)
    }
    if sel.plan?.enabled == true {
      let planIcon = UIImageView(image: UIImage(systemName: "map.fill"))
      planIcon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
      planIcon.tintColor = .lodyAccent
      subtitleStack.addArrangedSubview(planIcon)
    }
    subtitleStack.addArrangedSubview(UIView())

    let textStack = UIStackView(arrangedSubviews: [primaryLabel, subtitleStack])
    textStack.axis = .vertical
    textStack.spacing = 3

    var hItems: [UIView] = [brandView, textStack]
    if !issues.isEmpty {
      let warn = UIImageView(image: UIImage(systemName: "exclamationmark.triangle.fill"))
      warn.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
      warn.tintColor = .systemOrange
      warn.setContentHuggingPriority(.required, for: .horizontal)
      hItems.append(warn)
    }
    if canOpen {
      let chevron = UIImageView(image: UIImage(systemName: "chevron.right"))
      chevron.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
      chevron.tintColor = .lodyTertiary
      chevron.setContentHuggingPriority(.required, for: .horizontal)
      hItems.append(chevron)
    }

    let hStack = UIStackView(arrangedSubviews: hItems)
    hStack.axis = .horizontal
    hStack.alignment = .center
    hStack.spacing = 12
    hStack.isUserInteractionEnabled = false
    hStack.translatesAutoresizingMaskIntoConstraints = false
    button.addSubview(hStack)

    NSLayoutConstraint.activate([
      button.heightAnchor.constraint(greaterThanOrEqualToConstant: 58),
      hStack.leadingAnchor.constraint(equalTo: button.leadingAnchor, constant: 16),
      hStack.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -16),
      hStack.topAnchor.constraint(equalTo: button.topAnchor, constant: 12),
      hStack.bottomAnchor.constraint(equalTo: button.bottomAnchor, constant: -12),
    ])

    let spokenSummary = [modelName, effortName, target.agentName].compactMap { $0 }.joined(separator: ", ")
    button.isAccessibilityElement = true
    button.accessibilityLabel = spokenSummary
    button.accessibilityTraits = canOpen ? .button : .staticText
    return button
  }

  // MARK: - Composer-style Run Configuration Sheet

  private func presentRunConfigSheet(for machineId: String) {
    view.endEditing(true)
    guard let target = draft.targets.first(where: { $0.machineId == machineId }) else { return }

    let state = CreatePanelState()
    state.runConfig = buildRunConfigPickers(for: target)
    state.onPick = { [weak self] rowId, optionId in
      self?.handleRunConfigPick(machineId: machineId, rowId: rowId, optionId: optionId)
    }

    let sheetTitle = draft.targets.count > 1
      ? target.machineName
      : String(localized: "create.runConfig.title", bundle: .lody)
    let sheet = CreateRunConfigSheetController(
      state: state,
      title: sheetTitle,
      detentIdentifier: "roleRunConfigContent"
    )
    sheet.onDismissed = { [weak self] in
      self?.activeRunConfigSheet = nil
      self?.activeRunConfigMachineId = nil
    }
    activeRunConfigSheet = sheet
    activeRunConfigMachineId = machineId
    present(sheet, animated: true)
  }

  private func syncActiveRunConfigSheet() {
    guard let sheet = activeRunConfigSheet,
          sheet.isActive,
          let machineId = activeRunConfigMachineId,
          let target = draft.targets.first(where: { $0.machineId == machineId }) else { return }
    sheet.state.runConfig = buildRunConfigPickers(for: target)
  }

  private func buildRunConfigPickers(for target: AgentRoleTargetDraft) -> [CreatePicker] {
    let machineId = target.machineId
    let machineAgents = draft.agents(on: machineId)
    let sel = draft.selectors(for: target)
    var rows: [CreatePicker] = []

    if !machineAgents.isEmpty {
      let agentOptions = machineAgents.map { agent in
        CreateOption(
          id: agent.id,
          title: agent.name,
          glyph: CreateSessionContext.agentGlyph(agent.cliType, agent.agentType),
          selected: agent.id == target.agentConfigId
        )
      }
      rows.append(CreatePicker(
        id: "agent",
        glyph: CreateSessionContext.agentGlyph(target.cliType, target.agentType),
        title: target.agentName,
        placeholder: target.agentConfigId.isEmpty,
        options: agentOptions,
        searchOptions: agentOptions.count > 6 ? agentOptions : nil,
        searchPlaceholder: AgentProviderSections.text("searchPlaceholder")
      ))
    }

    guard !sel.capabilitiesUnavailable else { return rows }

    if !sel.models.isEmpty || !(sel.selectedModelId ?? "").isEmpty {
      let selectedId = sel.selectedModelId
      let modelTitle = selectedId.flatMap { id in sel.models.first(where: { $0.id == id })?.name ?? id }
        ?? String(localized: "create.runConfig.notSet", bundle: .lody)
      let modelOptions = sel.models.map { choice in
        CreateOption(
          id: choice.id,
          title: choice.name,
          subtitle: choice.description ?? "",
          selected: choice.id == selectedId,
          searchText: choice.id
        )
      }
      rows.append(CreatePicker(
        id: "model",
        glyph: .symbol("cpu"),
        title: modelTitle,
        placeholder: selectedId == nil,
        options: modelOptions,
        searchOptions: modelOptions.count > 6 ? modelOptions : nil,
        searchPlaceholder: String(localized: "create.context.searchModels", bundle: .lody)
      ))
    }

    if !sel.efforts.isEmpty {
      let selectedId = sel.selectedEffort
      let effortTitle = selectedId.flatMap { id in
        sel.efforts.first(where: { $0.id == id })?.name ?? AgentRoleDraft.formatEffortLabel(id)
      } ?? String(localized: "create.runConfig.notSet", bundle: .lody)
      rows.append(CreatePicker(
        id: "effort",
        glyph: .symbol("brain"),
        title: effortTitle,
        placeholder: selectedId == nil,
        options: sel.efforts.map { effort in
          CreateOption(id: effort.id, title: effort.name, selected: effort.id == selectedId)
        }
      ))
    }

    if let perm = sel.permission, !perm.options.isEmpty {
      let selectedId = perm.selectedId
      let permTitle = selectedId.flatMap { id in perm.options.first(where: { $0.id == id })?.name ?? id }
        ?? String(localized: "create.runConfig.notSet", bundle: .lody)
      rows.append(CreatePicker(
        id: "permission",
        glyph: .symbol(AgentRoleDraft.permissionSymbol(for: selectedId).symbol),
        title: permTitle,
        label: perm.label,
        placeholder: selectedId == nil,
        options: perm.options.map { option in
          CreateOption(
            id: option.id,
            title: option.name,
            subtitle: option.description ?? "",
            glyph: .symbol(AgentRoleDraft.permissionSymbol(for: option.id).symbol),
            selected: option.id == selectedId
          )
        }
      ))
    }

    if let plan = sel.plan {
      rows.append(CreatePicker(
        id: "plan",
        glyph: .symbol("map"),
        title: "",
        label: plan.label,
        toggle: plan.enabled
      ))
    }

    if let fast = sel.fast {
      if fast.isToggle {
        rows.append(CreatePicker(
          id: "fast",
          glyph: .symbol("bolt"),
          title: "",
          label: fast.label,
          toggle: fast.enabled
        ))
      } else {
        let selectedTier = fast.selectedTier
        let tierTitle = selectedTier.flatMap { id in fast.options.first(where: { $0.id == id })?.name ?? id }
          ?? String(localized: "create.runConfig.notSet", bundle: .lody)
        rows.append(CreatePicker(
          id: "fast-tier",
          glyph: .symbol("bolt"),
          title: tierTitle,
          label: fast.label,
          placeholder: selectedTier == nil,
          options: fast.options.map { opt in
            CreateOption(id: opt.id, title: opt.name, selected: opt.id == selectedTier)
          }
        ))
      }
    }

    for extra in sel.extraOptions {
      let opt = extra.option
      let label = CreateModelOptions.configTitle(opt)
      let rowId = "config:" + opt.id
      if opt.type == "boolean" {
        rows.append(CreatePicker(
          id: rowId,
          glyph: .symbol("slider.horizontal.3"),
          title: "",
          label: label,
          toggle: extra.value == .bool(true)
        ))
      } else {
        let currentId: String?
        if case .string(let str)? = extra.value { currentId = str } else { currentId = nil }
        let matched = currentId.flatMap { id in opt.options.first(where: { $0.id == id }) }
        let displayTitle: String
        if let matched {
          displayTitle = CreateModelOptions.configValueTitle(opt, matched.id)
        } else if let currentId {
          displayTitle = currentId
        } else {
          displayTitle = String(localized: "create.runConfig.notSet", bundle: .lody)
        }
        rows.append(CreatePicker(
          id: rowId,
          glyph: .symbol("slider.horizontal.3"),
          title: displayTitle,
          label: label,
          placeholder: currentId == nil,
          options: opt.options.map { item in
            CreateOption(
              id: item.id,
              title: CreateModelOptions.configValueTitle(opt, item.id),
              subtitle: item.description ?? "",
              selected: item.id == currentId
            )
          }
        ))
      }
    }

    return rows
  }

  private func handleRunConfigPick(machineId: String, rowId: String, optionId: String) {
    if rowId == "agent" {
      if let agent = draft.agents(on: machineId).first(where: { $0.id == optionId }) {
        draft.selectAgent(agent, for: machineId)
      }
      return
    }
    if rowId == "model" {
      draft.selectModel(optionId, for: machineId)
      return
    }
    if rowId == "effort" {
      draft.selectEffort(optionId, for: machineId)
      return
    }
    if rowId == "permission" {
      draft.selectPermission(optionId, for: machineId)
      return
    }
    if rowId == "plan" {
      draft.setPlan(optionId == CreateSessionContext.toggleOn, for: machineId)
      return
    }
    if rowId == "fast" {
      draft.setFastToggle(optionId == CreateSessionContext.toggleOn, for: machineId)
      return
    }
    if rowId == "fast-tier" {
      draft.selectFastTier(optionId, for: machineId)
      return
    }
    if rowId.hasPrefix("config:") {
      let configId = String(rowId.dropFirst("config:".count))
      guard let target = draft.targets.first(where: { $0.machineId == machineId }),
            let extra = draft.selectors(for: target).extraOptions.first(where: { $0.option.id == configId }) else { return }
      if extra.option.type == "boolean" {
        draft.setConfigOption(id: configId, value: .bool(optionId == CreateSessionContext.toggleOn), for: machineId)
      } else {
        draft.setConfigOption(id: configId, value: .string(optionId), for: machineId)
      }
    }
  }

  // MARK: - Compact Row Helpers

  private func makeBorderlessFieldRow(symbol: String, field: UITextField, trailingView: UIView?) -> UIView {
    let container = UIView()
    let icon = UIImageView(image: UIImage(systemName: symbol))
    icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)
    icon.tintColor = .lodySecondary
    icon.contentMode = .scaleAspectFit
    icon.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      icon.widthAnchor.constraint(equalToConstant: 20),
      icon.heightAnchor.constraint(equalToConstant: 20),
    ])

    var items: [UIView] = [icon, field]
    if let trailingView { items.append(trailingView) }
    let row = UIStackView(arrangedSubviews: items)
    row.axis = .horizontal
    row.alignment = .center
    row.spacing = 12
    row.translatesAutoresizingMaskIntoConstraints = false
    container.addSubview(row)

    NSLayoutConstraint.activate([
      container.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
      row.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
      row.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
      row.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),
      row.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -10),
    ])
    return container
  }

  private func makeStatusDot(online: Bool) -> UIView {
    let dot = UIView()
    dot.translatesAutoresizingMaskIntoConstraints = false
    dot.backgroundColor = online ? .systemGreen : .systemGray3
    dot.layer.cornerRadius = 4
    NSLayoutConstraint.activate([
      dot.widthAnchor.constraint(equalToConstant: 8),
      dot.heightAnchor.constraint(equalToConstant: 8),
    ])
    return dot
  }

  private func agentImage(cliType: String?, agentType: String?) -> UIImage? {
    let mark = LodyAgentIcon.mark(cliType: cliType, agentType: agentType)
    switch mark {
    case .asset(let name):
      return UIImage(named: name)?.withRenderingMode(.alwaysTemplate)
        ?? UIImage(named: name, in: .lody, with: nil)?.withRenderingMode(.alwaysTemplate)
        ?? UIImage(systemName: "sparkles")
    case .terminal:
      return UIImage(systemName: "terminal")
    case .generic:
      return UIImage(systemName: "sparkles")
    }
  }

  private func makeIconPickerRow(
    id: String,
    symbol: String,
    statusOnline: Bool?,
    title: String,
    picker: UIButton
  ) -> UIView {
    let row = UIView()
    row.accessibilityIdentifier = id

    let icon = UIImageView(image: UIImage(systemName: symbol))
    icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 16, weight: .medium)
    icon.tintColor = .lodySecondary
    icon.contentMode = .scaleAspectFit
    icon.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      icon.widthAnchor.constraint(equalToConstant: 20),
      icon.heightAnchor.constraint(equalToConstant: 20),
    ])

    let label = UILabel()
    label.text = title
    label.font = .dynamic(of: 16, weight: .regular)
    label.textColor = .lodyInk
    label.setContentCompressionResistancePriority(.required, for: .horizontal)

    var items: [UIView] = [icon]
    if let online = statusOnline { items.append(makeStatusDot(online: online)) }
    items.append(label)
    items.append(UIView())
    items.append(picker)

    let stack = UIStackView(arrangedSubviews: items)
    stack.axis = .horizontal
    stack.alignment = .center
    stack.spacing = 10
    stack.translatesAutoresizingMaskIntoConstraints = false
    row.addSubview(stack)
    NSLayoutConstraint.activate([
      row.heightAnchor.constraint(greaterThanOrEqualToConstant: 46),
      stack.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 16),
      stack.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -12),
      stack.topAnchor.constraint(equalTo: row.topAnchor, constant: 6),
      stack.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -6),
    ])
    return row
  }

  private func makeIssuesBanner(issues: [AgentRoleRunConfigIssue]) -> UIView {
    let container = UIView()
    let card = UIView()
    card.translatesAutoresizingMaskIntoConstraints = false
    card.backgroundColor = UIColor.systemOrange.withAlphaComponent(0.12)
    card.layer.cornerRadius = 10
    card.layer.cornerCurve = .continuous

    let icon = UIImageView(image: UIImage(systemName: "exclamationmark.triangle.fill"))
    icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
    icon.tintColor = .systemOrange
    icon.setContentHuggingPriority(.required, for: .horizontal)

    let lines = issues.map(formatIssue).joined(separator: "\n")
    let label = UILabel()
    label.text = lines
    label.font = .dynamic(of: 12.5, weight: .medium)
    label.textColor = .systemOrange
    label.numberOfLines = 0

    let hStack = UIStackView(arrangedSubviews: [icon, label])
    hStack.axis = .horizontal
    hStack.alignment = .top
    hStack.spacing = 8
    hStack.translatesAutoresizingMaskIntoConstraints = false
    card.addSubview(hStack)
    container.addSubview(card)

    NSLayoutConstraint.activate([
      card.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
      card.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
      card.topAnchor.constraint(equalTo: container.topAnchor, constant: 8),
      card.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -8),
      hStack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 10),
      hStack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -10),
      hStack.topAnchor.constraint(equalTo: card.topAnchor, constant: 8),
      hStack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -8),
    ])
    return container
  }

  private func formatIssue(_ issue: AgentRoleRunConfigIssue) -> String {
    switch issue {
    case .capabilitiesUnknown:
      return text("issue.capabilitiesUnknown")
    case .modelUnsupported(let value):
      return String(format: text("issue.modelUnsupported"), value)
    case .modeUnsupported(let value):
      return String(format: text("issue.modeUnsupported"), value)
    case .optionUnsupported(let key):
      return String(format: text("issue.optionUnsupported"), key)
    case .optionValueUnsupported(let key, let value):
      return String(format: text("issue.optionValueUnsupported"), key, value)
    }
  }

  // MARK: - Navigation & Mutations

  private func openPromptEditor() {
    view.endEditing(true)
    let editor = AgentRolePromptController(draft: draft, editable: editable)
    LodyShell.shared.pushNative(editor, title: text("prompt"), from: self)
  }

  private func openEmojiPicker() {
    guard editable else { return }
    view.endEditing(true)
    let sheet = UIHostingController(rootView: AgentRoleEmojiGrid(selected: draft.emoji) { [weak self] glyph in
      self?.draft.emoji = glyph
      self?.draft.notifyChanged()
      self?.dismiss(animated: true)
    })
    sheet.modalPresentationStyle = .pageSheet
    sheet.sheetPresentationController?.detents = [.medium()]
    sheet.sheetPresentationController?.prefersGrabberVisible = true
    present(sheet, animated: true)
  }

  private func nameChanged() {
    let raw = nameField.text ?? ""
    if raw.count > 60 { nameField.text = String(raw.prefix(60)) }
    draft.name = nameField.text ?? ""
    renderHeaderAndValidation()
  }

  private func descriptionChanged() {
    let raw = descriptionField.text ?? ""
    if raw.count > 140 { descriptionField.text = String(raw.prefix(140)) }
    draft.description = descriptionField.text ?? ""
  }

  func textFieldShouldReturn(_ textField: UITextField) -> Bool {
    textField.resignFirstResponder()
    return true
  }

  private func confirmDelete() {
    guard let role else { return }
    SettingsPage.confirm(
      from: self,
      title: text("delete"),
      message: String.localizedStringWithFormat(
        String(localized: "settings.roles.deleteHint", bundle: .lody),
        String(describing: role.name)
      ),
      action: String(localized: "common.delete", bundle: .lody),
      destructive: true
    ) { [weak self] in self?.mutate(remove: true) }
  }

  private func mutate(remove: Bool = false) {
    guard !busy, !readOnly, !uncertain, scopeValid else { return }
    if !remove && !draft.isValid { return }
    view.endEditing(true)
    let request: AgentRoleRequest
    let preview: AgentRole?
    if remove, let role {
      request = .delete(role)
      preview = nil
    } else {
      let fields = RuntimeContract.AgentRolesParamsSaveFields(
        name: draft.name,
        description: draft.description,
        promptPrefix: draft.promptPrefix,
        visibility: draft.shareWithWorkspace ? .workspace : .private,
        emoji: draft.emoji
      )
      request = .save(
        id: draft.id,
        base: role,
        fields: fields,
        targets: draft.buildSaveTargets()
      )
      preview = draft.provisionalRole(userId: workspace.userId)
    }
    busy = true
    failure = ""
    renderHeaderAndValidation()
    willChange?(draft.id, preview)

    Task { [weak self] in
      guard let self else { return }
      do {
        let snapshot = try await self.service(request)
        guard self.scopeValid else { return }
        self.saved?(snapshot)
        LodyShell.shared.close(from: self)
      } catch is CancellationError {
        return
      } catch {
        guard self.scopeValid else { return }
        let result = AgentRoleSections.failure(error)
        self.busy = false
        self.uncertain = result.uncertain
        self.failure = result.message
        self.errorLabel.textColor = .systemRed
        self.renderHeaderAndValidation()
        self.failed?()
      }
    }
  }

  private func text(_ key: String) -> String { AgentRoleSections.text(key) }
}

// MARK: - Emoji Grid Sheet

struct AgentRoleEmojiGrid: View {
  let selected: String
  let onSelect: (String) -> Void
  @State private var customInput = ""

  private static let choices = [
    "🪼", "🤖", "🧠", "🛠️", "🔍", "🧪", "📝", "🎨", "🚀", "🐛", "🔒", "📦",
    "🧭", "📊", "💡", "⚙️", "🧹", "🔧", "🧩", "📚", "🗂️", "🌐", "📱", "🖥️",
    "☁️", "🗄️", "🔥", "✅", "🎯", "🧑‍💻", "👀", "✍️", "🦉", "🐙", "🦊", "🐝",
  ]

  var body: some View {
    ScrollView {
      VStack(spacing: 16) {
        HStack(spacing: 10) {
          TextField(AgentRoleSections.text("emoji"), text: $customInput)
            .font(.system(size: 22))
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10))
            .onChange(of: customInput) { value in
              let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
              if let first = trimmed.first {
                onSelect(String(first))
              }
            }
        }
        .padding(.horizontal, 16)

        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 6), spacing: 10) {
          ForEach(Self.choices, id: \.self) { glyph in
            Button { onSelect(glyph) } label: {
              Text(glyph)
                .font(.system(size: 28))
                .frame(maxWidth: .infinity, minHeight: 46)
                .background(
                  glyph == selected ? Color.accentColor.opacity(0.16) : Color(uiColor: .tertiarySystemFill),
                  in: RoundedRectangle(cornerRadius: 12)
                )
            }
            .buttonStyle(.plain)
          }
        }
        .padding(.horizontal, 16)
      }
      .padding(.top, 20)
      .padding(.bottom, 24)
    }
    .background(Color(uiColor: .lodyGroupedBackground))
  }
}
