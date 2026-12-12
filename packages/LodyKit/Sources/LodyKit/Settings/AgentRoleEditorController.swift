import LodyCore
import SwiftUI
import UIKit

/// Level 2: Icon-led, collapsible Agent Role editor with full Agent-type run configuration,
/// multi-machine targets, and Level-3 push subpages (Model picker, Agent picker, Prompt editor).
@MainActor
final class AgentRoleEditorController: LodyFormController {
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
  private let descriptionField = LodyFormInlineFieldRow(
    id: "role-description",
    title: AgentRoleSections.text("description"),
    symbol: "text.quote",
    placeholder: AgentRoleSections.text("descriptionPlaceholder"),
    limit: 140
  )

  // Dynamic targets section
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
    stack.addArrangedSubview(LodyFormGroup(identityHeroRow(), descriptionField))
    stack.addArrangedSubview(buildTargetsSection())
    stack.addArrangedSubview(LodyFormGroup(promptRow, shareRow()))
    if role != nil, !readOnly {
      deleteRow.update(chevron: false)
      deleteRow.addAction(UIAction { [weak self] _ in self?.confirmDelete() }, for: .touchUpInside)
      stack.addArrangedSubview(LodyFormGroup(deleteRow))
    }

    descriptionField.text = draft.description
    descriptionField.onChanged = { [weak self] value in
      guard let self else { return }
      self.draft.description = value
      self.renderHeaderAndValidation()
    }
    promptRow.addAction(UIAction { [weak self] _ in self?.openPromptEditor() }, for: .touchUpInside)

    draftObserverToken = draft.observe { [weak self] in
      self?.render()
    }
    observer = NotificationCenter.default.addObserver(forName: scope.change, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.checkScope() }
    }
    render()
  }

  override func didMove(toParent parent: UIViewController?) {
    super.didMove(toParent: parent)
    if !isPushedInNavigation {
      let cancel = Self.barButton(symbol: "xmark", label: String(localized: "common.cancel", bundle: .lody)) { [weak self] in
        self?.closeForm()
      }
      header?.leftBarButtonItems = [cancel]
    }
    renderBarItems()
  }

  // MARK: - Identity Hero Row

  private func identityHeroRow() -> UIView {
    var cfg = UIButton.Configuration.filled()
    cfg.baseBackgroundColor = .tertiarySystemFill
    cfg.cornerStyle = .fixed
    cfg.background.cornerRadius = 16
    cfg.contentInsets = .zero
    emojiButton.configuration = cfg
    emojiButton.accessibilityIdentifier = "role-emoji"
    emojiButton.addAction(UIAction { [weak self] _ in self?.pickEmoji() }, for: .touchUpInside)
    emojiButton.translatesAutoresizingMaskIntoConstraints = false

    emojiEditBadge.tintColor = .lodySecondary
    emojiEditBadge.backgroundColor = .lodyGround
    emojiEditBadge.layer.cornerRadius = 9
    emojiEditBadge.clipsToBounds = true
    emojiEditBadge.isUserInteractionEnabled = false
    emojiEditBadge.translatesAutoresizingMaskIntoConstraints = false

    let avatarHost = UIView()
    avatarHost.translatesAutoresizingMaskIntoConstraints = false
    avatarHost.addSubview(emojiButton)
    avatarHost.addSubview(emojiEditBadge)
    NSLayoutConstraint.activate([
      avatarHost.widthAnchor.constraint(equalToConstant: 58),
      avatarHost.heightAnchor.constraint(equalToConstant: 58),
      emojiButton.leadingAnchor.constraint(equalTo: avatarHost.leadingAnchor),
      emojiButton.topAnchor.constraint(equalTo: avatarHost.topAnchor),
      emojiButton.widthAnchor.constraint(equalToConstant: 56),
      emojiButton.heightAnchor.constraint(equalToConstant: 56),
      emojiEditBadge.widthAnchor.constraint(equalToConstant: 18),
      emojiEditBadge.heightAnchor.constraint(equalToConstant: 18),
      emojiEditBadge.trailingAnchor.constraint(equalTo: avatarHost.trailingAnchor),
      emojiEditBadge.bottomAnchor.constraint(equalTo: avatarHost.bottomAnchor),
    ])

    nameField.accessibilityIdentifier = "role-name"
    nameField.accessibilityLabel = String(localized: "settings.remote.name", bundle: .lody)
    nameField.placeholder = String(localized: "settings.remote.name", bundle: .lody)
    nameField.font = .dynamic(of: 17, weight: .semibold)
    nameField.textColor = .lodyInk
    nameField.text = draft.name
    nameField.autocorrectionType = .no
    nameField.clearButtonMode = .whileEditing
    nameField.returnKeyType = .done
    nameField.delegate = self
    nameField.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      self.draft.name = self.nameField.text ?? ""
      self.renderIdentityAndMentions()
      self.renderHeaderAndValidation()
    }, for: .editingChanged)

    let badges = UIStackView(arrangedSubviews: [mentionPill, readOnlyPill, UIView()])
    badges.axis = .horizontal
    badges.alignment = .center
    badges.spacing = 6

    let textColumn = UIStackView(arrangedSubviews: [nameField, badges])
    textColumn.axis = .vertical
    textColumn.spacing = 6

    let row = UIStackView(arrangedSubviews: [avatarHost, textColumn])
    row.axis = .horizontal
    row.alignment = .center
    row.spacing = 14
    row.isLayoutMarginsRelativeArrangement = true
    row.directionalLayoutMargins = NSDirectionalEdgeInsets(
      top: 14, leading: LodyFormGroup.margin, bottom: 14, trailing: LodyFormGroup.margin
    )
    return row
  }

  // MARK: - Targets Section ("Runs on")

  private func buildTargetsSection() -> UIView {
    targetsSectionStack.axis = .vertical
    targetsSectionStack.spacing = 6

    let sectionIcon = UIImageView(image: UIImage(systemName: "desktopcomputer"))
    sectionIcon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 12.5, weight: .semibold)
    sectionIcon.tintColor = .lodySecondary
    sectionIcon.setContentHuggingPriority(.required, for: .horizontal)

    let sectionTitle = UILabel()
    sectionTitle.text = text("target")
    sectionTitle.font = .dynamic(of: 13, weight: .semibold)
    sectionTitle.textColor = .lodySecondary
    sectionTitle.accessibilityTraits = .header

    var addCfg = UIButton.Configuration.plain()
    addCfg.image = UIImage(systemName: "plus.circle.fill")
    addCfg.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 14, weight: .medium)
    addCfg.imagePadding = 4
    addCfg.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 4)
    addCfg.baseForegroundColor = .lodyAccent
    addCfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attrs in
      var next = attrs
      next.font = .dynamic(of: 13, weight: .semibold)
      return next
    }
    addMachineButton.configuration = addCfg
    addMachineButton.showsMenuAsPrimaryAction = true
    addMachineButton.accessibilityIdentifier = "role-add-machine"
    addMachineButton.setContentHuggingPriority(.required, for: .horizontal)

    targetsHeaderRow.axis = .horizontal
    targetsHeaderRow.alignment = .center
    targetsHeaderRow.spacing = 6
    targetsHeaderRow.isLayoutMarginsRelativeArrangement = true
    targetsHeaderRow.directionalLayoutMargins = NSDirectionalEdgeInsets(
      top: 0, leading: LodyFormGroup.margin, bottom: 0, trailing: LodyFormGroup.margin - 4
    )
    targetsHeaderRow.addArrangedSubview(sectionIcon)
    targetsHeaderRow.addArrangedSubview(sectionTitle)
    targetsHeaderRow.addArrangedSubview(UIView())
    targetsHeaderRow.addArrangedSubview(addMachineButton)

    targetsCardsStack.axis = .vertical
    targetsCardsStack.spacing = 0
    targetsCardsStack.accessibilityIdentifier = "role-targets"

    targetsSectionStack.addArrangedSubview(targetsHeaderRow)
    targetsSectionStack.addArrangedSubview(targetsCardsStack)
    return targetsSectionStack
  }

  private func shareRow() -> UIView {
    shareIcon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 16, weight: .regular)
    shareIcon.contentMode = .scaleAspectFit
    shareIcon.setContentHuggingPriority(.required, for: .horizontal)
    shareIcon.widthAnchor.constraint(equalToConstant: 22).isActive = true

    let label = UILabel()
    label.text = text("workspace")
    label.font = .dynamic(of: 15)
    label.textColor = .lodyInk
    label.numberOfLines = 0
    label.isAccessibilityElement = false

    shareSwitch.isOn = draft.shareWithWorkspace
    shareSwitch.accessibilityIdentifier = "role-shared"
    shareSwitch.accessibilityLabel = text("workspace")
    shareSwitch.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      self.draft.shareWithWorkspace = self.shareSwitch.isOn
      self.updateShareTint()
    }, for: .valueChanged)

    let row = UIStackView(arrangedSubviews: [shareIcon, label, shareSwitch])
    row.axis = .horizontal
    row.alignment = .center
    row.spacing = 10
    row.isLayoutMarginsRelativeArrangement = true
    row.directionalLayoutMargins = NSDirectionalEdgeInsets(
      top: 10, leading: LodyFormGroup.margin, bottom: 10, trailing: LodyFormGroup.margin
    )
    row.heightAnchor.constraint(greaterThanOrEqualToConstant: 50).isActive = true
    return row
  }

  // MARK: - Rendering

  private var scopeValid: Bool { scope.current().key == workspace.key }
  private var editable: Bool { !readOnly && !busy && !uncertain && scopeValid }

  private func checkScope() {
    if !scopeValid { closeForm() }
  }

  private func render() {
    guard isViewLoaded else { return }
    renderIdentityAndMentions()
    renderTargets()
    renderBehavior()
    renderHeaderAndValidation()
  }

  private func renderIdentityAndMentions() {
    nameField.isEnabled = editable
    descriptionField.isEnabled = editable
    emojiButton.isEnabled = editable
    emojiEditBadge.isHidden = !editable
    var cfg = emojiButton.configuration
    cfg?.attributedTitle = AttributedString(draft.emoji, attributes: AttributeContainer([.font: UIFont.systemFont(ofSize: 30)]))
    emojiButton.configuration = cfg
    emojiButton.accessibilityLabel = String.localizedStringWithFormat(text("emojiLabel"), draft.emoji)

    let errors = draft.validationErrors()
    let slug = AgentRoleDraft.normalizeMentionSlug(draft.name)
    if errors.contains(.nameTaken) {
      mentionPill.update(text: text("duplicate"), symbol: "exclamationmark.circle", tone: .destructive)
    } else if !slug.isEmpty {
      mentionPill.update(text: "@\(slug)", symbol: nil, tone: .neutral)
    } else {
      mentionPill.update(text: nil)
    }

    if readOnly {
      let lockHint = role.flatMap { AgentRoleSections.readOnlyHint($0, userId: workspace.userId, live: writable) }
      readOnlyPill.update(text: lockHint == text("cachedReadOnly") ? text("cachedBadge") : text("readOnlyBadge"), symbol: "lock.fill", tone: .warning)
    } else {
      readOnlyPill.update(text: nil)
    }
  }

  private func renderTargets() {
    let addable = draft.addableMachines
    addMachineButton.isHidden = !editable || addable.isEmpty
    addMachineButton.configuration?.title = text("addMachine")
    addMachineButton.menu = UIMenu(children: addable.map { machine in
      let symbol: String
      if machine.online == true { symbol = "circle.fill" }
      else if machine.online == false { symbol = "circle" }
      else { symbol = "desktopcomputer" }
      return UIAction(title: machine.name, image: UIImage(systemName: symbol)) { [weak self] _ in
        self?.draft.addMachine(machine.id)
      }
    })

    // Rebuild target rows only when structural state changes to preserve keyboard focus inside alias field.
    let renderKey = computeTargetsRenderKey()
    guard renderKey != lastTargetsRenderKey else { return }
    lastTargetsRenderKey = renderKey

    targetsCardsStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
    if draft.targets.isEmpty {
      let emptyRow = LodyFormBadgeRow(id: "role-no-machines", title: text("target"), symbol: "desktopcomputer")
      emptyRow.update(badge: text("noMachines"), badgeSymbol: "exclamationmark.triangle", tone: .warning)
      targetsCardsStack.addArrangedSubview(LodyFormGroup(emptyRow))
      return
    }

    let multi = draft.targets.count > 1
    var allRows: [UIView] = []
    for target in draft.targets {
      let expanded = !multi || draft.expandedMachineId == target.machineId
      if multi {
        allRows.append(makeTargetAccordionHeader(for: target, expanded: expanded))
      }
      if expanded {
        allRows.append(contentsOf: makeTargetBodyRows(for: target, multi: multi))
      }
    }
    targetsCardsStack.addArrangedSubview(LodyFormGroup(rows: allRows))
  }

  private func computeTargetsRenderKey() -> String {
    let multi = draft.targets.count > 1
    let errors = draft.validationErrors()
    let aliasTaken = errors.contains(.aliasTaken)
    let parts = draft.targets.map { t -> String in
      let opts = t.configOptionValues.sorted { $0.key < $1.key }.map { k, v in "\(k)=\(v)" }.joined(separator: ",")
      return [
        t.machineId, t.agentConfigId, t.state.rawValue,
        t.modelId ?? "", t.modeId ?? "", opts,
        "\(t.moreOptionsExpanded)", "\(draft.expandedMachineId == t.machineId)",
      ].joined(separator: "|")
    }
    return "\(editable)|\(multi)|\(aliasTaken)|\(parts.joined(separator: ";"))"
  }

  private func makeTargetAccordionHeader(for target: AgentRoleTargetDraft, expanded: Bool) -> UIView {
    let button = UIControl()
    button.accessibilityIdentifier = "role-target-header:\(target.machineId)"
    button.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      if self.draft.expandedMachineId == target.machineId {
        self.draft.expandedMachineId = nil
      } else {
        self.draft.expandedMachineId = target.machineId
      }
      self.renderTargets()
    }, for: .touchUpInside)

    let dot = makeStatusDot(online: draft.isOnline(target.machineId))

    let titleLabel = UILabel()
    titleLabel.text = target.machineName
    titleLabel.font = .dynamic(of: 15, weight: .semibold)
    titleLabel.textColor = .lodyInk
    titleLabel.lineBreakMode = .byTruncatingTail

    let summaryParts = draft.runConfigSummary(for: target)
    let subtitleText: String
    if target.state != .configured {
      subtitleText = text(target.state.rawValue)
    } else if !summaryParts.isEmpty {
      subtitleText = "\(target.agentName) · \(summaryParts.joined(separator: " · "))"
    } else {
      subtitleText = target.agentName
    }

    let subtitleLabel = UILabel()
    subtitleLabel.text = subtitleText
    subtitleLabel.font = .dynamic(of: 12.5)
    subtitleLabel.textColor = target.state == .configured ? .lodySecondary : .systemOrange
    subtitleLabel.lineBreakMode = .byTruncatingTail
    subtitleLabel.isHidden = expanded

    let textCol = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel])
    textCol.axis = .vertical
    textCol.spacing = 2
    textCol.isUserInteractionEnabled = false

    let trailing = UIStackView()
    trailing.axis = .horizontal
    trailing.alignment = .center
    trailing.spacing = 6
    trailing.isUserInteractionEnabled = false

    let slug = draft.mentionSlug(for: target)
    if !slug.isEmpty {
      let pill = LodyFormPill()
      pill.update(text: "@\(slug)", tone: .neutral)
      trailing.addArrangedSubview(pill)
    }
    let targetIssues = draft.issues(for: target)
    if target.state != .configured || !targetIssues.isEmpty {
      let warn = UIImageView(image: UIImage(systemName: "exclamationmark.triangle.fill"))
      warn.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
      warn.tintColor = .systemOrange
      trailing.addArrangedSubview(warn)
    }

    let chevron = UIImageView(image: UIImage(systemName: expanded ? "chevron.up" : "chevron.down"))
    chevron.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
    chevron.tintColor = .lodyTertiary
    trailing.addArrangedSubview(chevron)

    let row = UIStackView(arrangedSubviews: [dot, textCol, trailing])
    row.axis = .horizontal
    row.alignment = .center
    row.spacing = 10
    row.isUserInteractionEnabled = false
    row.translatesAutoresizingMaskIntoConstraints = false
    button.addSubview(row)
    let margin = LodyFormGroup.margin
    NSLayoutConstraint.activate([
      button.heightAnchor.constraint(greaterThanOrEqualToConstant: 52),
      row.leadingAnchor.constraint(equalTo: button.leadingAnchor, constant: margin),
      row.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -margin),
      row.topAnchor.constraint(equalTo: button.topAnchor, constant: 10),
      row.bottomAnchor.constraint(equalTo: button.bottomAnchor, constant: -10),
    ])
    return button
  }

  private func makeTargetBodyRows(for target: AgentRoleTargetDraft, multi: Bool) -> [UIView] {
    var rows: [UIView] = []
    let machineId = target.machineId

    // 1. Machine selector row (single-target mode so machine is visible & switchable in 1 tap)
    if !multi {
      let machines = draft.availableMachines
      if editable, machines.count > 1 {
        let picker = UIButton.lodyFormPicker("role-machine")
        picker.configuration?.title = target.machineName
        picker.menu = UIMenu(children: machines.map { machine in
          UIAction(
            title: machine.name,
            state: machine.id == machineId ? .on : .off
          ) { [weak self] _ in
            self?.draft.switchMachine(from: machineId, to: machine.id)
          }
        })
        rows.append(makeIconPickerRow(
          id: "role-machine-row",
          symbol: "desktopcomputer",
          statusOnline: draft.isOnline(machineId),
          title: String(localized: "create.label.machine", bundle: .lody),
          picker: picker
        ))
      } else {
        let badgeRow = LodyFormBadgeRow(
          id: "role-machine-readonly",
          title: String(localized: "create.label.machine", bundle: .lody),
          symbol: "desktopcomputer"
        )
        let tone: LodyFormBadgeTone = target.state == .machineUnavailable ? .warning : .neutral
        let status = target.state == .machineUnavailable ? text("machineUnavailable") : target.machineName
        badgeRow.update(badge: status, tone: tone)
        rows.append(badgeRow)
      }
    }

    // 2. Agent Config row (branded with Agent logo!)
    let machineAgents = draft.agents(on: machineId)
    let agentIconImage = agentImage(cliType: target.cliType, agentType: target.agentType)
    if editable, !machineAgents.isEmpty {
      if machineAgents.count <= 5 {
        let picker = UIButton.lodyFormPicker("role-agent:\(machineId)")
        let titleText = target.state == .configured ? target.agentName : "\(target.agentName) · \(text(target.state.rawValue))"
        picker.configuration?.title = titleText
        picker.configuration?.baseForegroundColor = target.state == .configured ? .lodyInk : .systemOrange
        picker.menu = UIMenu(children: machineAgents.map { agent in
          UIAction(
            title: agent.name,
            image: agentImage(cliType: agent.cliType, agentType: agent.agentType),
            state: agent.id == target.agentConfigId ? .on : .off
          ) { [weak self] _ in
            self?.draft.selectAgent(agent, for: machineId)
          }
        })
        rows.append(makeCustomIconPickerRow(
          id: "role-agent-row:\(machineId)",
          icon: agentIconImage,
          title: text("agent"),
          picker: picker
        ))
      } else {
        let navRow = LodyFormValueRow(id: "role-agent-nav:\(machineId)", title: text("agent"), symbol: "sparkles")
        let val = target.state == .configured ? target.agentName : "\(target.agentName) · \(text(target.state.rawValue))"
        navRow.update(value: val, badge: target.state == .configured ? nil : text("agentUnavailable"), badgeTone: .warning)
        navRow.addAction(UIAction { [weak self] _ in
          self?.openAgentPicker(for: target)
        }, for: .touchUpInside)
        rows.append(navRow)
      }
    } else {
      let row = LodyFormBadgeRow(id: "role-agent-readonly:\(machineId)", title: text("agent"), symbol: "sparkles")
      let tone: LodyFormBadgeTone = target.state == .configured ? .neutral : .warning
      row.update(badge: target.agentName, tone: tone)
      rows.append(row)
    }

    // 3. Capability-driven Agent Run Configuration
    let sel = draft.selectors(for: target)
    if sel.capabilitiesUnavailable {
      let infoRow = LodyFormBadgeRow(
        id: "role-caps-unavailable:\(machineId)",
        title: text("runConfig"),
        symbol: "slider.horizontal.3"
      )
      infoRow.update(badge: text("capabilitiesUnavailable"), badgeSymbol: "exclamationmark.triangle", tone: .warning)
      rows.append(infoRow)
    } else {
      // 3a. Model (pushes searchable Level-3 picker!)
      if !sel.models.isEmpty {
        let modelRow = LodyFormValueRow(
          id: "role-model:\(machineId)",
          title: String(localized: "create.runConfig.model", bundle: .lody),
          symbol: "cpu"
        )
        let modelName = sel.selectedModelId.flatMap { id in
          sel.models.first { $0.id == id }?.name ?? id
        } ?? "—"
        let modelUnsupported = sel.selectedModelId != nil && !sel.models.contains { $0.id == sel.selectedModelId }
        modelRow.isEnabled = editable
        modelRow.update(
          value: modelName,
          placeholder: sel.selectedModelId == nil,
          badge: modelUnsupported ? text("unsupportedBadge") : nil,
          badgeTone: .warning,
          chevron: editable
        )
        modelRow.addAction(UIAction { [weak self] _ in
          self?.openModelPicker(for: target, models: sel.models, selectedId: sel.selectedModelId)
        }, for: .touchUpInside)
        rows.append(modelRow)
      }

      // 3b. Reasoning Effort (inline segmented control for 2-4 choices, picker menu for 5+)
      if !sel.efforts.isEmpty {
        if sel.efforts.count <= 4 {
          let seg = LodyFormSegmentedRow(
            id: "role-effort-seg:\(machineId)",
            title: String(localized: "create.runConfig.reasoning", bundle: .lody),
            symbol: "brain"
          )
          seg.isEnabled = editable
          seg.update(
            options: sel.efforts.map { ($0.id, AgentRoleDraft.formatEffortLabel($0.name)) },
            selectedID: sel.selectedEffort
          )
          seg.onSelect = { [weak self] effortId in
            self?.draft.selectEffort(effortId, for: machineId)
          }
          rows.append(seg)
        } else {
          let picker = UIButton.lodyFormPicker("role-effort-menu:\(machineId)")
          picker.isEnabled = editable
          let label = sel.selectedEffort.flatMap { id in
            sel.efforts.first { $0.id == id }?.name ?? AgentRoleDraft.formatEffortLabel(id)
          } ?? "—"
          picker.configuration?.title = label
          picker.menu = UIMenu(children: sel.efforts.map { choice in
            UIAction(
              title: AgentRoleDraft.formatEffortLabel(choice.name),
              state: choice.id == sel.selectedEffort ? .on : .off
            ) { [weak self] _ in
              self?.draft.selectEffort(choice.id, for: machineId)
            }
          })
          rows.append(makeIconPickerRow(
            id: "role-effort-row:\(machineId)",
            symbol: "brain",
            title: String(localized: "create.runConfig.reasoning", bundle: .lody),
            picker: picker
          ))
        }
      }

      // 3c. Mode / Permission (with semantic shield icon!)
      if let perm = sel.permission, !perm.options.isEmpty {
        let iconMeta = AgentRoleDraft.permissionSymbol(for: perm.selectedId)
        let picker = UIButton.lodyFormPicker("role-mode:\(machineId)")
        picker.isEnabled = editable
        let currentLabel = perm.selectedId.flatMap { id in
          perm.options.first { $0.id == id }?.name ?? id
        } ?? "—"
        picker.configuration?.title = currentLabel
        picker.configuration?.baseForegroundColor = iconMeta.warning ? .systemOrange : .lodyInk
        picker.menu = UIMenu(children: perm.options.map { choice in
          let choiceIcon = AgentRoleDraft.permissionSymbol(for: choice.id)
          return UIAction(
            title: choice.name,
            subtitle: choice.description,
            image: UIImage(systemName: choiceIcon.symbol),
            state: choice.id == perm.selectedId ? .on : .off
          ) { [weak self] _ in
            self?.draft.selectPermission(choice.id, for: machineId)
          }
        })
        rows.append(makeIconPickerRow(
          id: "role-mode-row:\(machineId)",
          symbol: iconMeta.symbol,
          symbolTint: iconMeta.warning ? .systemOrange : .lodySecondary,
          title: perm.label,
          picker: picker
        ))
      }

      // 3d. Fast Mode / Speed Tier
      if let fast = sel.fast {
        if fast.isToggle {
          rows.append(makeIconSwitchRow(
            id: "role-fast:\(machineId)",
            symbol: "bolt.fill",
            activeTint: .systemOrange,
            title: fast.label,
            isOn: fast.enabled,
            enabled: editable
          ) { [weak self] isOn in
            self?.draft.setFastToggle(isOn, for: machineId)
          })
        } else if fast.options.count <= 4 {
          let seg = LodyFormSegmentedRow(
            id: "role-speed-seg:\(machineId)",
            title: fast.label,
            symbol: "bolt.fill"
          )
          seg.isEnabled = editable
          seg.update(
            options: fast.options.map { ($0.id, $0.name) },
            selectedID: fast.selectedTier
          )
          seg.onSelect = { [weak self] tier in
            self?.draft.selectFastTier(tier, for: machineId)
          }
          rows.append(seg)
        } else {
          let picker = UIButton.lodyFormPicker("role-speed-menu:\(machineId)")
          picker.isEnabled = editable
          picker.configuration?.title = fast.options.first { $0.id == fast.selectedTier }?.name ?? (fast.selectedTier ?? "—")
          picker.menu = UIMenu(children: fast.options.map { choice in
            UIAction(title: choice.name, state: choice.id == fast.selectedTier ? .on : .off) { [weak self] _ in
              self?.draft.selectFastTier(choice.id, for: machineId)
            }
          })
          rows.append(makeIconPickerRow(id: "role-speed-row:\(machineId)", symbol: "bolt.fill", title: fast.label, picker: picker))
        }
      }

      // 3e. Plan Mode
      if let plan = sel.plan {
        rows.append(makeIconSwitchRow(
          id: "role-plan:\(machineId)",
          symbol: "map",
          activeTint: .lodyAccent,
          title: plan.label,
          isOn: plan.enabled,
          enabled: editable
        ) { [weak self] isOn in
          self?.draft.setPlan(isOn, for: machineId)
        })
      }

      // 3f. Extra Dynamic ACP Config Options (fold behind collapsible row when 3+)
      if !sel.extraOptions.isEmpty {
        let shouldFold = sel.extraOptions.count >= 3
        if shouldFold {
          let toggleRow = LodyFormValueRow(
            id: "role-more-options:\(machineId)",
            title: text("moreOptions"),
            symbol: "slider.horizontal.3"
          )
          toggleRow.update(
            badge: "\(sel.extraOptions.count)",
            badgeSymbol: target.moreOptionsExpanded ? "chevron.up" : "chevron.down",
            badgeTone: .neutral,
            chevron: false
          )
          toggleRow.addAction(UIAction { [weak self] _ in
            self?.draft.toggleMoreOptions(for: machineId)
          }, for: .touchUpInside)
          rows.append(toggleRow)
        }
        if !shouldFold || target.moreOptionsExpanded {
          for extra in sel.extraOptions {
            rows.append(makeExtraOptionRow(extra: extra, machineId: machineId))
          }
        }
      }
    }

    // 4. Compatibility Issues Warning Banner (only if saved runConfig has unsupported values)
    let targetIssues = draft.issues(for: target)
    if !targetIssues.isEmpty {
      rows.append(makeIssuesBanner(issues: targetIssues))
    }

    // 5. Per-target Alias (only when Role runs on 2+ machines)
    if multi {
      let aliasRow = LodyFormInlineFieldRow(
        id: "role-alias:\(machineId)",
        title: text("alias"),
        symbol: "at",
        placeholder: AgentRoleDraft.mentionSlug(
          roleName: draft.name,
          alias: "",
          machineName: target.machineName,
          multiTarget: true
        ),
        limit: 60
      )
      aliasRow.text = target.alias
      aliasRow.isEnabled = editable
      if draft.validationErrors().contains(.aliasTaken) {
        aliasRow.setBadge(text: text("duplicate"), symbol: "exclamationmark.circle", tone: .destructive)
      }
      aliasRow.onChanged = { [weak self] value in
        guard let self else { return }
        if let idx = self.draft.index(of: machineId) {
          self.draft.targets[idx].alias = value
          self.renderHeaderAndValidation()
        }
      }
      rows.append(aliasRow)

      if editable {
        let removeRow = LodyFormValueRow(
          id: "role-remove-target:\(machineId)",
          title: text("removeMachine"),
          symbol: "minus.circle",
          destructive: true
        )
        removeRow.update(value: target.machineName, chevron: false)
        removeRow.addAction(UIAction { [weak self] _ in
          self?.draft.removeMachine(machineId)
        }, for: .touchUpInside)
        rows.append(removeRow)
      }
    }

    return rows
  }

  private func makeExtraOptionRow(extra: AgentRoleTargetSelectors.ExtraOption, machineId: String) -> UIView {
    let option = extra.option
    let title = CreateModelOptions.configTitle(option)
    if option.type == "boolean" {
      let isOn = extra.value == .bool(true)
      return makeIconSwitchRow(
        id: "role-opt:\(machineId):\(option.id)",
        symbol: "switch.2",
        activeTint: .lodyAccent,
        title: title,
        isOn: isOn,
        enabled: editable
      ) { [weak self] flag in
        self?.draft.setConfigOption(id: option.id, value: .bool(flag), for: machineId)
      }
    }
    let currentId: String?
    if case .string(let str)? = extra.value { currentId = str }
    else { currentId = nil }

    let shortOptions = option.options.count >= 2 && option.options.count <= 3
      && option.options.allSatisfy { $0.name.count <= 12 }
    if shortOptions {
      let seg = LodyFormSegmentedRow(
        id: "role-opt-seg:\(machineId):\(option.id)",
        title: title,
        symbol: "slider.horizontal.3"
      )
      seg.isEnabled = editable
      seg.update(
        options: option.options.map { ($0.id, CreateModelOptions.configValueTitle(option, $0.id)) },
        selectedID: currentId
      )
      seg.onSelect = { [weak self] val in
        self?.draft.setConfigOption(id: option.id, value: .string(val), for: machineId)
      }
      return seg
    }

    let picker = UIButton.lodyFormPicker("role-opt-menu:\(machineId):\(option.id)")
    picker.isEnabled = editable
    let label = currentId.map { CreateModelOptions.configValueTitle(option, $0) } ?? "—"
    picker.configuration?.title = label
    picker.menu = UIMenu(children: option.options.map { choice in
      UIAction(
        title: CreateModelOptions.configValueTitle(option, choice.id),
        subtitle: choice.description,
        state: choice.id == currentId ? .on : .off
      ) { [weak self] _ in
        self?.draft.setConfigOption(id: option.id, value: .string(choice.id), for: machineId)
      }
    })
    return makeIconPickerRow(
      id: "role-opt-row:\(machineId):\(option.id)",
      symbol: "slider.horizontal.3",
      title: title,
      picker: picker
    )
  }

  private func makeIssuesBanner(issues: [AgentRoleRunConfigIssue]) -> UIView {
    let icon = UIImageView(image: UIImage(systemName: "exclamationmark.triangle.fill"))
    icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
    icon.tintColor = .systemOrange
    icon.setContentHuggingPriority(.required, for: .horizontal)

    let lines = issues.map { issue -> String in
      switch issue {
      case .capabilitiesUnknown:
        return text("capabilitiesUnavailable")
      case .modelUnsupported(let val):
        return "\(String(localized: "create.runConfig.model", bundle: .lody)): \(val)"
      case .modeUnsupported(let val):
        return "\(String(localized: "create.runConfig.mode", bundle: .lody)): \(val)"
      case .optionUnsupported(let key):
        return key
      case .optionValueUnsupported(let key, let val):
        return "\(key): \(val)"
      }
    }
    let body = UILabel()
    body.text = ([text("incompatibleTitle")] + lines).joined(separator: "\n")
    body.font = .dynamic(of: 12.5)
    body.textColor = .systemOrange
    body.numberOfLines = 0

    let box = UIStackView(arrangedSubviews: [icon, body])
    box.axis = .horizontal
    box.alignment = .top
    box.spacing = 8
    box.backgroundColor = UIColor.systemOrange.withAlphaComponent(0.10)
    box.layer.cornerRadius = 10
    box.layer.cornerCurve = .continuous
    box.isLayoutMarginsRelativeArrangement = true
    box.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12)

    let wrapper = UIView()
    box.translatesAutoresizingMaskIntoConstraints = false
    wrapper.addSubview(box)
    let margin = LodyFormGroup.margin
    NSLayoutConstraint.activate([
      box.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor, constant: margin),
      box.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor, constant: -margin),
      box.topAnchor.constraint(equalTo: wrapper.topAnchor, constant: 8),
      box.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor, constant: -8),
    ])
    return wrapper
  }

  private func renderBehavior() {
    let cleanPrompt = draft.promptPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
    let firstLine = cleanPrompt.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
    promptRow.update(value: firstLine, placeholder: firstLine.isEmpty)
    shareSwitch.isOn = draft.shareWithWorkspace
    shareSwitch.isEnabled = editable
    deleteRow.isEnabled = editable
    updateShareTint()
  }

  private func updateShareTint() {
    shareIcon.tintColor = shareSwitch.isOn ? .lodyAccent : .lodySecondary
  }

  private func renderHeaderAndValidation() {
    errorLabel.text = failure
    errorView.isHidden = failure.isEmpty
    saveItem.isEnabled = editable && draft.isValid
    renderBarItems()
    isModalInPresentation = busy
  }

  private func renderBarItems() {
    if readOnly {
      header?.rightBarButtonItems = []
      savingSpinner.stopAnimating()
    } else if busy {
      savingSpinner.startAnimating()
      header?.rightBarButtonItems = [savingItem]
    } else {
      savingSpinner.stopAnimating()
      header?.rightBarButtonItems = [saveItem]
    }
  }

  // MARK: - Compact Icon-Led Row Builders

  private func makeStatusDot(online: Bool?) -> UIView {
    let dot = UIView()
    dot.translatesAutoresizingMaskIntoConstraints = false
    dot.layer.cornerRadius = 4
    if online == true {
      dot.backgroundColor = .systemGreen
    } else if online == false {
      dot.backgroundColor = .tertiaryLabel
    } else {
      dot.backgroundColor = .clear
      dot.layer.borderWidth = 1.5
      dot.layer.borderColor = UIColor.tertiaryLabel.cgColor
    }
    NSLayoutConstraint.activate([
      dot.widthAnchor.constraint(equalToConstant: 8),
      dot.heightAnchor.constraint(equalToConstant: 8),
    ])
    return dot
  }

  private func makeIconPickerRow(
    id: String,
    symbol: String,
    symbolTint: UIColor = .lodySecondary,
    statusOnline: Bool? = nil,
    title: String,
    picker: UIButton
  ) -> UIView {
    let icon = UIImageView(image: UIImage(systemName: symbol))
    icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 16, weight: .regular)
    icon.tintColor = symbolTint
    icon.contentMode = .scaleAspectFit
    return makeLeadingPickerRow(id: id, iconView: icon, statusOnline: statusOnline, title: title, picker: picker)
  }

  private func makeCustomIconPickerRow(
    id: String,
    icon image: UIImage?,
    title: String,
    picker: UIButton
  ) -> UIView {
    let icon = UIImageView(image: image ?? UIImage(systemName: "sparkles"))
    icon.tintColor = .lodySecondary
    icon.contentMode = .scaleAspectFit
    icon.layer.cornerRadius = 5
    icon.clipsToBounds = true
    return makeLeadingPickerRow(id: id, iconView: icon, statusOnline: nil, title: title, picker: picker)
  }

  private func makeLeadingPickerRow(
    id: String,
    iconView: UIImageView,
    statusOnline: Bool?,
    title: String,
    picker: UIButton
  ) -> UIView {
    LodyFormRow.stylePicker(picker, alignment: .trailing)
    iconView.setContentHuggingPriority(.required, for: .horizontal)
    iconView.setContentCompressionResistancePriority(.required, for: .horizontal)
    iconView.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      iconView.widthAnchor.constraint(equalToConstant: 20),
      iconView.heightAnchor.constraint(equalToConstant: 20),
    ])

    let label = UILabel()
    label.text = title
    label.font = .dynamic(of: 15)
    label.textColor = .lodyInk
    label.setContentHuggingPriority(.defaultHigh, for: .horizontal)
    label.setContentCompressionResistancePriority(.defaultHigh + 1, for: .horizontal)

    picker.setContentHuggingPriority(.defaultLow, for: .horizontal)
    picker.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    var items: [UIView] = [iconView]
    if let statusOnline { items.append(makeStatusDot(online: statusOnline)) }
    items.append(label)
    items.append(picker)

    let row = UIStackView(arrangedSubviews: items)
    row.accessibilityIdentifier = id
    row.axis = .horizontal
    row.alignment = .center
    row.spacing = 10
    row.isLayoutMarginsRelativeArrangement = true
    row.directionalLayoutMargins = NSDirectionalEdgeInsets(
      top: 8, leading: LodyFormGroup.margin, bottom: 8, trailing: LodyFormGroup.margin
    )
    row.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
    return row
  }

  private func makeIconSwitchRow(
    id: String,
    symbol: String,
    activeTint: UIColor,
    title: String,
    isOn: Bool,
    enabled: Bool,
    onChange: @escaping (Bool) -> Void
  ) -> UIView {
    let icon = UIImageView(image: UIImage(systemName: symbol))
    icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 16, weight: .regular)
    icon.tintColor = isOn ? activeTint : .lodySecondary
    icon.contentMode = .scaleAspectFit
    icon.setContentHuggingPriority(.required, for: .horizontal)
    icon.widthAnchor.constraint(equalToConstant: 22).isActive = true

    let label = UILabel()
    label.text = title
    label.font = .dynamic(of: 15)
    label.textColor = enabled ? .lodyInk : .lodySecondary
    label.numberOfLines = 0

    let toggle = UISwitch()
    toggle.isOn = isOn
    toggle.isEnabled = enabled
    toggle.accessibilityIdentifier = id
    toggle.accessibilityLabel = title
    toggle.addAction(UIAction { [weak toggle, weak icon] _ in
      guard let toggle else { return }
      icon?.tintColor = toggle.isOn ? activeTint : .lodySecondary
      onChange(toggle.isOn)
    }, for: .valueChanged)

    let row = UIStackView(arrangedSubviews: [icon, label, toggle])
    row.axis = .horizontal
    row.alignment = .center
    row.spacing = 10
    row.isLayoutMarginsRelativeArrangement = true
    row.directionalLayoutMargins = NSDirectionalEdgeInsets(
      top: 8, leading: LodyFormGroup.margin, bottom: 8, trailing: LodyFormGroup.margin
    )
    row.heightAnchor.constraint(greaterThanOrEqualToConstant: 50).isActive = true
    return row
  }

  private func agentImage(cliType: String?, agentType: String?) -> UIImage? {
    switch LodyAgentIcon.mark(cliType: cliType, agentType: agentType) {
    case .asset(let name):
      return UIImage(named: name, in: .main, compatibleWith: nil) ?? UIImage(named: name)
    case .terminal:
      return UIImage(systemName: "terminal")
    case .generic:
      return UIImage(systemName: "sparkles")
    }
  }

  // MARK: - Navigation & Actions

  private func pickEmoji() {
    let picker = AgentRoleEmojiPicker(selected: draft.emoji) { [weak self] value in
      guard let self else { return }
      self.draft.emoji = value
      self.draft.notifyChanged()
    }
    LodyShell.shared.presentNative(picker, title: text("emoji"), detents: [0.5, 1])
  }

  private func openModelPicker(for target: AgentRoleTargetDraft, models: [CapabilityChoice], selectedId: String?) {
    guard editable else { return }
    let machineId = target.machineId
    let picker = AgentRoleModelPickerController(models: models, selectedId: selectedId) { [weak self] modelId in
      self?.draft.selectModel(modelId, for: machineId)
    }
    LodyShell.shared.pushNative(picker, title: picker.title ?? "", from: self)
  }

  private func openAgentPicker(for target: AgentRoleTargetDraft) {
    guard editable else { return }
    let machineId = target.machineId
    let choices = draft.agents(on: machineId)
    let picker = AgentRoleAgentPickerController(
      machineName: target.machineName,
      agents: choices,
      selectedId: target.agentConfigId
    ) { [weak self] agent in
      self?.draft.selectAgent(agent, for: machineId)
    }
    LodyShell.shared.pushNative(picker, title: picker.title ?? "", from: self)
  }

  private func openPromptEditor() {
    let editor = AgentRolePromptController(draft: draft, editable: editable)
    LodyShell.shared.pushNative(editor, title: editor.title ?? "", from: self)
  }

  private func confirmDelete() {
    guard let role else { return }
    SettingsPage.confirm(
      from: self,
      title: text("delete"),
      message: String.localizedStringWithFormat(String(localized: "settings.roles.deleteHint", bundle: .lody), String(describing: role.name)),
      action: String(localized: "common.delete", bundle: .lody),
      destructive: true
    ) { [weak self] in self?.mutate(remove: true) }
  }

  private func mutate(remove: Bool = false) {
    guard !busy, !readOnly, !uncertain, draft.isValid, scopeValid else { return }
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
      let saveTargets = draft.buildSaveTargets()
      request = .save(id: draft.id, base: role, fields: fields, targets: saveTargets)
      preview = draft.provisionalRole(userId: workspace.userId)
    }
    busy = true
    failure = ""
    renderHeaderAndValidation()
    willChange?(draft.id, preview)
    Task { [weak self, service] in
      do {
        let snapshot = try await service(request)
        guard let self else { return }
        self.busy = false
        self.saved?(snapshot)
        self.closeForm()
      } catch {
        guard let self else { return }
        let result = AgentRoleSections.failure(error)
        self.busy = false
        self.failure = result.message
        self.uncertain = result.uncertain
        self.failed?()
        self.render()
      }
    }
  }

  private func text(_ key: String) -> String {
    AgentRoleSections.text(key)
  }
}

extension AgentRoleEditorController: UITextFieldDelegate {
  func textFieldShouldReturn(_ textField: UITextField) -> Bool {
    textField.resignFirstResponder()
    return true
  }

  func textField(_ field: UITextField, shouldChangeCharactersIn range: NSRange, replacementString string: String) -> Bool {
    (field.text ?? "").utf16.count - range.length + string.utf16.count <= 60
  }
}

/// A grid of common Role glyphs plus a field for any other emoji.
@MainActor
final class AgentRoleEmojiPicker: UIHostingController<AgentRoleEmojiGrid> {
  init(selected: String, picked: @escaping (String) -> Void) {
    super.init(rootView: AgentRoleEmojiGrid(selected: selected) { _ in })
    rootView = AgentRoleEmojiGrid(selected: selected) { [weak self] value in
      picked(value)
      self?.dismiss(animated: true)
    }
  }

  @available(*, unavailable)
  @MainActor required dynamic init?(coder: NSCoder) { fatalError() }
}

struct AgentRoleEmojiGrid: View {
  static let choices = [
    "🪼", "🤖", "🧠", "🛠️", "🔍", "🧪", "📝", "🎨", "🚀", "🐛", "🔒", "📦",
    "🧭", "📊", "💡", "⚙️", "🧹", "🔧", "🧩", "📚", "🗂️", "🌐", "📱", "🖥️",
    "☁️", "🗄️", "🔥", "✅", "🎯", "🧑‍💻", "👀", "✍️", "🦉", "🐙", "🦊", "🐝",
  ]
  let selected: String
  let picked: (String) -> Void
  @State private var custom = ""

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 20) {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 6), spacing: 8) {
          ForEach(Self.choices, id: \.self) { glyph in
            Button { picked(glyph) } label: {
              Text(glyph)
                .font(.system(size: 30))
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(
                  RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(glyph == selected ? Color(uiColor: .tertiarySystemFill) : Color.clear)
                )
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(glyph == selected ? .isSelected : [])
          }
        }
        HStack(spacing: 12) {
          TextField(String(localized: "settings.roles.emojiCustom", bundle: .lody), text: $custom)
            .textFieldStyle(.roundedBorder)
            .submitLabel(.done)
            .onSubmit(useCustom)
          Button(String(localized: "settings.roles.emojiUse", bundle: .lody), action: useCustom)
            .buttonStyle(LodyProminentButtonStyle())
            .disabled(Self.glyph(custom) == nil)
        }
      }
      .padding(20)
    }
  }

  private func useCustom() {
    if let glyph = Self.glyph(custom) { picked(glyph) }
  }

  /// Web `normalizeAgentRoleEmoji`: the first grapheme, without whitespace or control characters.
  static func glyph(_ value: String) -> String? {
    let cleaned = value.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.controlCharacters.contains($0) }
    guard let first = String(String.UnicodeScalarView(cleaned)).first else { return nil }
    return String(first)
  }
}
