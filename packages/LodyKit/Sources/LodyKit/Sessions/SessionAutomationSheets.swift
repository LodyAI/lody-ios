import LodyCore
import UIKit

/// Native bottom sheet showing full details and actions for one Auto delivery or Continuation note.
@MainActor
final class SessionAutomationDetailController: UITableViewController {
  private let note: ChatAutomationNoteItem
  private let store: SessionAutomationStore
  private let canMutate: Bool
  private let onOpenPullRequest: ((String) -> Void)?
  private let onOpenSettings: (() -> Void)?
  private let onAskAgent: ((RuntimeContract.AutomationWait) -> Void)?

  private enum Section {
    case summary
    case metadata
    case autoDeliverOptions
    case actions
  }

  private struct MetaRow {
    let icon: String
    let label: String
    let value: String
    let prUrl: String?
  }

  private enum ActionRow {
    case resumeSession
    case turnOffAutoDelivery
    case dismissAutoDelivery
    case cancelWait(String)
    case askAgent(RuntimeContract.AutomationWait)
    case openSettings
  }

  private var sections: [Section] = []
  private var metaRows: [MetaRow] = []
  private var actionRows: [ActionRow] = []
  private var currentAutoDeliverOptions: RuntimeContract.AutomationAutoDeliverOptions?
  private var showMergeMethod = false

  init(
    note: ChatAutomationNoteItem,
    store: SessionAutomationStore,
    canMutate: Bool,
    onOpenPullRequest: ((String) -> Void)? = nil,
    onOpenSettings: (() -> Void)? = nil,
    onAskAgent: ((RuntimeContract.AutomationWait) -> Void)? = nil
  ) {
    self.note = note
    self.store = store
    self.canMutate = canMutate
    self.onOpenPullRequest = onOpenPullRequest
    self.onOpenSettings = onOpenSettings
    self.onAskAgent = onAskAgent
    super.init(style: .insetGrouped)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    title = note.title
    view.backgroundColor = .systemGroupedBackground
    if !(parent is LodyPageController) {
      navigationItem.rightBarButtonItem = UIBarButtonItem(
        barButtonSystemItem: .close,
        target: self,
        action: #selector(closeTapped)
      )
    }
    tableView.register(UITableViewCell.self, forCellReuseIdentifier: "cell")
    rebuildModel()
  }

  @objc private func closeTapped() {
    dismiss(animated: true)
  }

  private func rebuildModel() {
    sections = [.summary]
    metaRows = []
    actionRows = []
    currentAutoDeliverOptions = nil
    showMergeMethod = false

    let nowMs = Date().timeIntervalSince1970 * 1000
    switch note.kind {
    case .autoDelivery(let status):
      if let prUrl = status.prUrl, !prUrl.isEmpty {
        metaRows.append(MetaRow(
          icon: "arrow.triangle.pull",
          label: SessionAutomationPresentation.localized("session.automation.autoDelivery.currentPr"),
          value: SessionAutomationPresentation.shortPrLabel(prUrl),
          prUrl: prUrl
        ))
      }
      if status.state == "stalled", status.reason == "request_blocked", let block = status.blockReason, !block.isEmpty {
        metaRows.append(MetaRow(
          icon: "exclamationmark.triangle",
          label: SessionAutomationPresentation.localized("session.automation.autoDelivery.blockDetail"),
          value: SessionAutomationPresentation.autoDeliveryBlockReasonLabel(block) ?? block,
          prUrl: nil
        ))
      }
      if status.updatedAt > 0 {
        metaRows.append(MetaRow(
          icon: "clock",
          label: SessionAutomationPresentation.localized("session.automation.continuation.lastChecked"),
          value: LodyRelativeTime.text(status.updatedAt, now: nowMs),
          prUrl: nil
        ))
      }
      if !metaRows.isEmpty { sections.append(.metadata) }
      if status.state != "merged", canMutate, store.supported, let opts = store.settings?.autoDeliver {
        currentAutoDeliverOptions = opts
        showMergeMethod = opts.merge
        sections.append(.autoDeliverOptions)
      }
      if canMutate && store.supported {
        if note.isStoppedNudge {
          actionRows.append(.resumeSession)
        }
        if status.state == "merged" {
          actionRows.append(.dismissAutoDelivery)
        } else {
          actionRows.append(.turnOffAutoDelivery)
        }
      }
      if onOpenSettings != nil && store.supported {
        actionRows.append(.openSettings)
      }
      if !actionRows.isEmpty { sections.append(.actions) }

    case .continuation(let wait, let statusUnavailable):
      let descriptor = SessionAutomationPresentation.describeWait(wait, nowMs: nowMs, statusUnavailable: statusUnavailable)
      if let lastError = wait.lastError, !lastError.isEmpty {
        let clipped = lastError.count > 160 ? String(lastError.prefix(160)) + "…" : lastError
        metaRows.append(MetaRow(
          icon: "exclamationmark.triangle",
          label: SessionAutomationPresentation.localized("session.automation.continuation.lastError"),
          value: clipped,
          prUrl: nil
        ))
      }
      if let timeText = descriptor?.timeText, !timeText.isEmpty {
        metaRows.append(MetaRow(
          icon: "clock",
          label: SessionAutomationPresentation.localized("session.automation.continuation.nextCheck"),
          value: timeText,
          prUrl: nil
        ))
      }
      if let expiresAt = wait.expiresAt, expiresAt > 0 {
        metaRows.append(MetaRow(
          icon: "calendar.badge.clock",
          label: SessionAutomationPresentation.localized("session.automation.continuation.expires"),
          value: SessionAutomationPresentation.formatAbsoluteDate(ms: expiresAt),
          prUrl: nil
        ))
      }
      if !metaRows.isEmpty { sections.append(.metadata) }
      if canMutate, store.supported, note.isStoppedNudge {
        actionRows.append(.resumeSession)
      }
      if descriptor?.canAskAgent == true, onAskAgent != nil {
        actionRows.append(.askAgent(wait))
      }
      if canMutate, store.supported, descriptor?.canCancel == true {
        actionRows.append(.cancelWait(wait.id))
      }
      if onOpenSettings != nil && store.supported {
        actionRows.append(.openSettings)
      }
      if !actionRows.isEmpty { sections.append(.actions) }
    }
    tableView.reloadData()
  }

  override func numberOfSections(in tableView: UITableView) -> Int { sections.count }

  override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
    switch sections[section] {
    case .summary: return 1
    case .metadata: return metaRows.count
    case .autoDeliverOptions: return showMergeMethod ? 4 : 3
    case .actions: return actionRows.count
    }
  }

  override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
    let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
    cell.selectionStyle = .none
    switch sections[indexPath.section] {
    case .summary:
      var config = cell.defaultContentConfiguration()
      config.image = UIImage(systemName: note.symbolName)
      switch note.tone {
      case .attention: config.imageProperties.tintColor = .lodyAttention
      case .active: config.imageProperties.tintColor = view.tintColor
      case .calm: config.imageProperties.tintColor = .lodySecondary
      }
      config.text = note.title
      config.textProperties.font = .preferredFont(forTextStyle: .headline)
      config.secondaryText = note.detail
      config.secondaryTextProperties.color = .secondaryLabel
      config.secondaryTextProperties.numberOfLines = 0
      cell.contentConfiguration = config

    case .metadata:
      let row = metaRows[indexPath.row]
      var config = cell.defaultContentConfiguration()
      config.image = UIImage(systemName: row.icon)
      config.imageProperties.tintColor = .tertiaryLabel
      config.text = row.label
      config.secondaryText = row.value
      config.secondaryTextProperties.numberOfLines = 0
      cell.contentConfiguration = config
      if row.prUrl != nil && onOpenPullRequest != nil {
        cell.accessoryType = .disclosureIndicator
        cell.selectionStyle = .default
      }

    case .autoDeliverOptions:
      guard let opts = currentAutoDeliverOptions else { return cell }
      if indexPath.row < 3 {
        let toggle = UISwitch()
        toggle.isEnabled = !store.busy
        let labelKey: String
        let iconName: String
        switch indexPath.row {
        case 0:
          labelKey = "session.automation.autoDelivery.option.fixCi"
          iconName = "wrench"
          toggle.isOn = opts.fixCi
        case 1:
          labelKey = "session.automation.autoDelivery.option.resolveConflicts"
          iconName = "arrow.triangle.merge"
          toggle.isOn = opts.resolveConflicts
        default:
          labelKey = "session.automation.autoDelivery.option.merge"
          iconName = "arrow.triangle.pull"
          toggle.isOn = opts.merge
        }
        var config = cell.defaultContentConfiguration()
        config.image = UIImage(systemName: iconName)
        config.imageProperties.tintColor = .secondaryLabel
        config.text = SessionAutomationPresentation.localized(labelKey)
        cell.contentConfiguration = config
        toggle.tag = indexPath.row
        toggle.addTarget(self, action: #selector(autoDeliverSwitchChanged(_:)), for: .valueChanged)
        cell.accessoryView = toggle
      } else {
        var config = cell.defaultContentConfiguration()
        config.text = SessionAutomationPresentation.localized("session.automation.autoDelivery.mergeMethod.label")
        let method = opts.mergeMethod ?? .auto
        config.secondaryText = Self.mergeMethodTitle(method)
        cell.contentConfiguration = config
        cell.accessoryType = .disclosureIndicator
        cell.selectionStyle = .default
      }

    case .actions:
      let action = actionRows[indexPath.row]
      var config = cell.defaultContentConfiguration()
      cell.selectionStyle = .default
      switch action {
      case .resumeSession:
        config.text = SessionAutomationPresentation.localized("session.automation.continuation.resume")
        config.textProperties.color = view.tintColor
        config.textProperties.font = .preferredFont(forTextStyle: .headline)
      case .turnOffAutoDelivery:
        config.text = SessionAutomationPresentation.localized("session.automation.autoDelivery.turnOff")
        config.textProperties.color = .systemRed
      case .dismissAutoDelivery:
        config.text = SessionAutomationPresentation.localized("common.dismiss")
        config.textProperties.color = view.tintColor
      case .cancelWait:
        config.text = SessionAutomationPresentation.localized("session.automation.continuation.cancel")
        config.textProperties.color = .systemRed
      case .askAgent:
        config.text = SessionAutomationPresentation.localized("session.automation.continuation.askAgent")
        config.textProperties.color = view.tintColor
      case .openSettings:
        config.text = SessionAutomationPresentation.localized("session.automation.continuation.moreTweaks")
        config.textProperties.color = .label
        cell.accessoryType = .disclosureIndicator
      }
      cell.contentConfiguration = config
    }
    return cell
  }

  override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
    tableView.deselectRow(at: indexPath, animated: true)
    switch sections[indexPath.section] {
    case .summary:
      break
    case .metadata:
      let row = metaRows[indexPath.row]
      if let prUrl = row.prUrl, let onOpenPullRequest {
        dismiss(animated: true) { onOpenPullRequest(prUrl) }
      }
    case .autoDeliverOptions:
      guard indexPath.row == 3, let opts = currentAutoDeliverOptions, !store.busy else { return }
      presentMergeMethodPicker(current: opts)
    case .actions:
      let action = actionRows[indexPath.row]
      switch action {
      case .resumeSession:
        Task { @MainActor [weak self] in
          guard let self else { return }
          let ok = await self.store.resumeCollaboration()
          if ok { self.dismiss(animated: true) }
        }
      case .turnOffAutoDelivery, .dismissAutoDelivery:
        Task { @MainActor [weak self] in
          guard let self else { return }
          let ok = await self.store.setAutoDeliver(nil)
          if ok { self.dismiss(animated: true) }
        }
      case .cancelWait(let id):
        Task { @MainActor [weak self] in
          guard let self else { return }
          let ok = await self.store.cancelWait(id: id)
          if ok { self.dismiss(animated: true) }
        }
      case .askAgent(let wait):
        dismiss(animated: true) { [onAskAgent] in onAskAgent?(wait) }
      case .openSettings:
        dismiss(animated: true) { [onOpenSettings] in onOpenSettings?() }
      }
    }
  }

  @objc private func autoDeliverSwitchChanged(_ sender: UISwitch) {
    guard var next = currentAutoDeliverOptions else { return }
    switch sender.tag {
    case 0: next.fixCi = sender.isOn
    case 1: next.resolveConflicts = sender.isOn
    default: next.merge = sender.isOn
    }
    currentAutoDeliverOptions = next
    showMergeMethod = next.merge
    tableView.reloadData()
    Task { @MainActor [weak self] in
      guard let self else { return }
      _ = await self.store.setAutoDeliver(next)
      self.rebuildModel()
    }
  }

  private func presentMergeMethodPicker(current: RuntimeContract.AutomationAutoDeliverOptions) {
    let sheet = UIAlertController(
      title: SessionAutomationPresentation.localized("session.automation.autoDelivery.mergeMethod.label"),
      message: nil,
      preferredStyle: .actionSheet
    )
    let methods: [RuntimeContract.AutomationAutoDeliverOptionsMergeMethod] = [.auto, .squash, .merge, .rebase]
    for method in methods {
      sheet.addAction(UIAlertAction(title: Self.mergeMethodTitle(method), style: .default) { [weak self] _ in
        guard let self else { return }
        var next = current
        next.mergeMethod = method
        self.currentAutoDeliverOptions = next
        self.tableView.reloadData()
        Task { @MainActor [weak self] in
          guard let self else { return }
          _ = await self.store.setAutoDeliver(next)
          self.rebuildModel()
        }
      })
    }
    sheet.addAction(UIAlertAction(title: SessionAutomationPresentation.localized("common.cancel"), style: .cancel))
    present(sheet, animated: true)
  }

  static func mergeMethodTitle(_ method: RuntimeContract.AutomationAutoDeliverOptionsMergeMethod) -> String {
    switch method {
    case .auto: return SessionAutomationPresentation.localized("session.automation.autoDelivery.mergeMethod.auto")
    case .squash: return SessionAutomationPresentation.localized("session.automation.autoDelivery.mergeMethod.squash")
    case .merge: return SessionAutomationPresentation.localized("session.automation.autoDelivery.mergeMethod.merge")
    case .rebase: return SessionAutomationPresentation.localized("session.automation.autoDelivery.mergeMethod.rebase")
    }
  }
}

/// Native per-session Automation Settings sheet (mirrors Web `SessionContinuationTweaks`).
@MainActor
final class SessionAutomationSettingsController: UITableViewController {
  private let store: SessionAutomationStore
  private let canMutate: Bool
  private let recoverCapacitySupported: Bool
  private var observerToken: (() -> Void)?

  init(store: SessionAutomationStore, canMutate: Bool, recoverCapacitySupported: Bool = true) {
    self.store = store
    self.canMutate = canMutate
    self.recoverCapacitySupported = recoverCapacitySupported
    super.init(style: .insetGrouped)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    title = SessionAutomationPresentation.localized("session.automation.tweaks.title")
    view.backgroundColor = .systemGroupedBackground
    if !(parent is LodyPageController) {
      navigationItem.rightBarButtonItem = UIBarButtonItem(
        barButtonSystemItem: .close,
        target: self,
        action: #selector(closeTapped)
      )
    }
    store.refresh(includeSettings: true)
  }

  @objc private func closeTapped() {
    dismiss(animated: true)
  }

  func reload() {
    guard isViewLoaded else { return }
    tableView.reloadData()
  }

  private var autoDeliverEnabled: Bool {
    store.settings?.autoDeliverEnabled == true && store.settings?.autoDeliver != nil
  }

  override func numberOfSections(in tableView: UITableView) -> Int {
    autoDeliverEnabled ? 2 : 1
  }

  override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
    if section == 0 {
      return SessionAutomationPresentation.localized("session.automation.tweaks.scope")
    }
    return SessionAutomationPresentation.localized("session.automation.autoDelivery.title")
  }

  override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
    let lastSection = autoDeliverEnabled ? 1 : 0
    guard section == lastSection else { return nil }
    if store.settingsUnavailable || store.settings == nil {
      return SessionAutomationPresentation.localized("session.automation.tweaks.unavailable")
    }
    return SessionAutomationPresentation.localized("session.automation.tweaks.footer")
  }

  override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
    if section == 0 { return 4 }
    let mergeOn = store.settings?.autoDeliver?.merge == true
    return mergeOn ? 4 : 3
  }

  override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
    let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
    cell.selectionStyle = .none
    let settings = store.settings
    let disabled = !canMutate || store.busy || store.settingsUnavailable || settings == nil

    if indexPath.section == 0 {
      let toggle = UISwitch()
      toggle.isEnabled = !disabled
      toggle.tag = indexPath.row
      toggle.addTarget(self, action: #selector(tweakSwitchChanged(_:)), for: .valueChanged)

      let titleKey: String
      let descKey: String
      let iconName: String
      var rowSupported = true
      switch indexPath.row {
      case 0:
        titleKey = "session.automation.tweaks.recover"
        rowSupported = (settings?.recoverCapacity == true) || recoverCapacitySupported
        descKey = rowSupported
          ? "session.automation.tweaks.recoverDescription"
          : "session.automation.continuation.quotaUnavailable"
        iconName = "battery.100.bolt"
        toggle.isOn = settings?.recoverCapacity == true
      case 1:
        titleKey = "session.automation.tweaks.archive"
        descKey = "session.automation.tweaks.archiveDescription"
        iconName = "archivebox"
        toggle.isOn = settings?.archiveAfterMerge == true
      case 2:
        titleKey = "session.automation.tweaks.compact"
        descKey = "session.automation.tweaks.compactDescription"
        iconName = "square.stack.3d.up"
        toggle.isOn = settings?.compactWhenIdleEnabled == true
      default:
        titleKey = "session.automation.tweaks.autoDeliver"
        descKey = "session.automation.tweaks.autoDeliverDescription"
        iconName = "paperplane"
        toggle.isOn = settings?.autoDeliverEnabled == true
      }
      toggle.isEnabled = !disabled && rowSupported
      var config = cell.defaultContentConfiguration()
      config.image = UIImage(systemName: iconName)
      config.imageProperties.tintColor = rowSupported ? .secondaryLabel : .tertiaryLabel
      config.text = SessionAutomationPresentation.localized(titleKey)
      config.textProperties.color = rowSupported ? .label : .secondaryLabel
      config.secondaryText = SessionAutomationPresentation.localized(descKey)
      config.secondaryTextProperties.color = .secondaryLabel
      config.secondaryTextProperties.numberOfLines = 0
      cell.contentConfiguration = config
      cell.accessoryView = toggle
      return cell
    }

    guard let opts = settings?.autoDeliver else { return cell }
    if indexPath.row < 3 {
      let toggle = UISwitch()
      toggle.isEnabled = !disabled
      toggle.tag = 100 + indexPath.row
      toggle.addTarget(self, action: #selector(autoDeliverOptionChanged(_:)), for: .valueChanged)
      let labelKey: String
      switch indexPath.row {
      case 0:
        labelKey = "session.automation.autoDelivery.option.fixCi"
        toggle.isOn = opts.fixCi
      case 1:
        labelKey = "session.automation.autoDelivery.option.resolveConflicts"
        toggle.isOn = opts.resolveConflicts
      default:
        labelKey = "session.automation.autoDelivery.option.merge"
        toggle.isOn = opts.merge
      }
      var config = cell.defaultContentConfiguration()
      config.text = SessionAutomationPresentation.localized(labelKey)
      cell.contentConfiguration = config
      cell.accessoryView = toggle
      return cell
    }

    let methodCell = UITableViewCell(style: .value1, reuseIdentifier: nil)
    var config = methodCell.defaultContentConfiguration()
    config.text = SessionAutomationPresentation.localized("session.automation.autoDelivery.mergeMethod.label")
    config.secondaryText = SessionAutomationDetailController.mergeMethodTitle(opts.mergeMethod ?? .auto)
    methodCell.contentConfiguration = config
    methodCell.accessoryType = .disclosureIndicator
    methodCell.selectionStyle = disabled ? .none : .default
    return methodCell
  }

  override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
    tableView.deselectRow(at: indexPath, animated: true)
    guard indexPath.section == 1, indexPath.row == 3, canMutate, !store.busy,
          let opts = store.settings?.autoDeliver else { return }
    let sheet = UIAlertController(
      title: SessionAutomationPresentation.localized("session.automation.autoDelivery.mergeMethod.label"),
      message: nil,
      preferredStyle: .actionSheet
    )
    let methods: [RuntimeContract.AutomationAutoDeliverOptionsMergeMethod] = [.auto, .squash, .merge, .rebase]
    for method in methods {
      sheet.addAction(UIAlertAction(title: SessionAutomationDetailController.mergeMethodTitle(method), style: .default) { [weak self] _ in
        guard let self else { return }
        var next = opts
        next.mergeMethod = method
        Task { @MainActor [weak self] in
          _ = await self?.store.setAutoDeliver(next)
          self?.reload()
        }
      })
    }
    sheet.addAction(UIAlertAction(title: SessionAutomationPresentation.localized("common.cancel"), style: .cancel))
    present(sheet, animated: true)
  }

  @objc private func tweakSwitchChanged(_ sender: UISwitch) {
    let checked = sender.isOn
    let patch: RuntimeContract.AutomationSettings
    switch sender.tag {
    case 0:
      patch = .init(recoverCapacity: checked)
    case 1:
      patch = .init(archiveAfterMerge: checked)
    case 2:
      if checked {
        let existing = store.settings?.compactWhenIdle
        patch = .init(compactWhenIdleEnabled: true, compactWhenIdle: existing)
      } else {
        patch = .init(compactWhenIdleEnabled: false)
      }
    default:
      if checked {
        let existing = store.settings?.autoDeliver ?? SessionAutomationPresentation.defaultAutoDeliverOptions
        patch = .init(autoDeliverEnabled: true, autoDeliver: existing)
      } else {
        patch = .init(autoDeliverEnabled: false)
      }
    }
    Task { @MainActor [weak self] in
      _ = await self?.store.configure(patch)
      self?.reload()
    }
  }

  @objc private func autoDeliverOptionChanged(_ sender: UISwitch) {
    guard var next = store.settings?.autoDeliver else { return }
    switch sender.tag - 100 {
    case 0: next.fixCi = sender.isOn
    case 1: next.resolveConflicts = sender.isOn
    default: next.merge = sender.isOn
    }
    Task { @MainActor [weak self] in
      _ = await self?.store.setAutoDeliver(next)
      self?.reload()
    }
  }
}

extension SessionController {
  func renderAutomation() {
    let state = source.state
    guard let session = activeSession, !isDraftTab, !session.archived, !session.isTabClosed else {
      automationStore.update(target: nil, visible: false, autoDelivery: nil)
      chat.setAutomationNotes([])
      return
    }
    let allowsPlaintext = WorkspaceModePins.shared.allowsPlaintextOnlyFeature(state.workspaceId)
    let machineSupportsRemote = (state.catalog.machineCapabilities[session.machineId]?["remoteAutomationControl"] ?? 0) >= 1
    let target: SessionAutomationStore.Target?
    if allowsPlaintext, machineSupportsRemote, !state.workspaceId.isEmpty, !state.userId.isEmpty, !session.machineId.isEmpty {
      target = SessionAutomationStore.Target(
        workspaceId: state.workspaceId,
        machineId: session.machineId,
        sessionId: session.id,
        userId: state.userId
      )
    } else {
      target = nil
    }
    let foreground = isQueueEditVisible && UIApplication.shared.applicationState != .background
    automationStore.update(target: target, visible: foreground, autoDelivery: session.autoDelivery)
    renderAutomationNotes()
  }

  func renderAutomationNotes() {
    guard let session = activeSession, !isDraftTab, !session.archived, !session.isTabClosed else {
      chat.setAutomationNotes([], busy: false)
      return
    }
    let nowMs = Date().timeIntervalSince1970 * 1000
    let notes = SessionAutomationPresentation.notes(
      autoDelivery: session.autoDelivery,
      waits: automationStore.waits,
      statusUnavailable: automationStore.listError,
      nowMs: nowMs
    )
    chat.setAutomationNotes(notes, busy: automationStore.busy)
  }

  func handleAutomationResume() {
    guard !StatusViewActions.readOnly(source.state) else { return }
    Task { @MainActor [weak self] in
      _ = await self?.automationStore.resumeCollaboration()
    }
  }

  func handleAutomationSecondaryAction(_ note: ChatAutomationNoteItem) {
    guard !StatusViewActions.readOnly(source.state) else { return }
    Task { @MainActor [weak self] in
      guard let self else { return }
      switch note.kind {
      case .autoDelivery:
        _ = await self.automationStore.setAutoDeliver(nil)
      case .continuation(let wait, _):
        _ = await self.automationStore.cancelWait(id: wait.id)
      }
    }
  }

  func recoverCapacitySupported(for session: SessionItem) -> Bool {
    if automationStore.settings?.recoverCapacity == true { return true }
    if session.agentType == "codex" { return true }
    guard let configId = session.agentConfigId, !configId.isEmpty else { return false }
    let usage = RemoteSettingsContext.current().agentUsage[session.machineId]
    guard let config = usage?.configs.first(where: { $0.id == configId && $0.provider == session.agentType }) else {
      return false
    }
    return config.eligible && config.rateLimitsAvailable == true
  }

  func presentAutomationDetail(_ note: ChatAutomationNoteItem) {
    let presenter = LodyShell.shared.presenter ?? parent ?? self
    guard presenter.presentedViewController == nil else { return }
    let canMutate = !StatusViewActions.readOnly(source.state)
    let controller = SessionAutomationDetailController(
      note: note,
      store: automationStore,
      canMutate: canMutate,
      onOpenPullRequest: { [weak self] urlString in
        guard let self, let url = URL(string: urlString) else { return }
        if let link = ChatPullRequestLink(urlString), self.openPullRequestLink(link) {
          return
        }
        UIApplication.shared.open(url)
      },
      onOpenSettings: automationStore.supported ? { [weak self] in
        self?.presentAutomationSettings()
      } : nil
    )
    if LodyShell.shared.presenter != nil {
      LodyShell.shared.presentNative(controller, title: note.title, detents: [0.65, 1], grabber: true)
      return
    }
    let nav = UINavigationController(rootViewController: controller)
    if let presentation = nav.sheetPresentationController {
      presentation.detents = [UISheetPresentationController.Detent.medium(), .large()]
      presentation.prefersGrabberVisible = true
    }
    presenter.present(nav, animated: true)
  }

  func presentAutomationSettings() {
    let presenter = LodyShell.shared.presenter ?? parent ?? self
    guard automationStore.supported, presenter.presentedViewController == nil else { return }
    let canMutate = !StatusViewActions.readOnly(source.state)
    let recoverSupported = activeSession.map { recoverCapacitySupported(for: $0) } ?? true
    let controller = SessionAutomationSettingsController(
      store: automationStore,
      canMutate: canMutate,
      recoverCapacitySupported: recoverSupported
    )
    automationSettingsSheet = controller
    if LodyShell.shared.presenter != nil {
      let sheetTitle = String(localized: "session.automation.tweaks.title", bundle: .lody)
      LodyShell.shared.presentNative(controller, title: sheetTitle, detents: [0.7, 1], grabber: true)
      return
    }
    let nav = UINavigationController(rootViewController: controller)
    if let presentation = nav.sheetPresentationController {
      presentation.detents = [UISheetPresentationController.Detent.medium(), .large()]
      presentation.prefersGrabberVisible = true
    }
    presenter.present(nav, animated: true)
  }

  func presentAutoDeliveryStart() {
    let presenter = LodyShell.shared.presenter ?? parent ?? self
    guard automationStore.supported, !StatusViewActions.readOnly(source.state), presenter.presentedViewController == nil else { return }
    let openPrs: [SessionAutoDeliveryStartController.PullRequestOption]
    if let session = activeSession {
      let prs: [SessionPullRequest]
      if let run = session.projectRun, !run.members.isEmpty {
        prs = run.pullRequests
      } else {
        prs = session.pullRequests
      }
      var seen = Set<String>()
      openPrs = prs.compactMap { pr in
        guard pr.status == "open" || pr.status == "draft" else { return nil }
        let url = pr.url ?? "https://github.com/\(pr.repository)/pull/\(pr.number)"
        guard seen.insert(url).inserted else { return nil }
        return .init(url: url, label: SessionAutomationPresentation.shortPrLabel(url))
      }
    } else {
      openPrs = []
    }
    let controller = SessionAutoDeliveryStartController(
      store: automationStore,
      openPullRequests: openPrs
    )
    if LodyShell.shared.presenter != nil {
      let sheetTitle = String(localized: "session.automation.autoDelivery.title", bundle: .lody)
      LodyShell.shared.presentNative(controller, title: sheetTitle, detents: [0.65, 1], grabber: true)
      return
    }
    let nav = UINavigationController(rootViewController: controller)
    if let presentation = nav.sheetPresentationController {
      presentation.detents = [UISheetPresentationController.Detent.medium(), .large()]
      presentation.prefersGrabberVisible = true
    }
    presenter.present(nav, animated: true)
  }
}

/// Native bottom sheet to start Auto delivery from the PR action bar (mirrors Web `AutoDeliveryDialog`),
/// including multi-PR selection when the session has more than one open PR.
@MainActor
final class SessionAutoDeliveryStartController: UITableViewController {
  struct PullRequestOption: Equatable {
    let url: String
    let label: String
  }

  private let store: SessionAutomationStore
  private let openPullRequests: [PullRequestOption]
  private var options = SessionAutomationPresentation.defaultAutoDeliverOptions
  private var selectedPrUrls: Set<String>
  private var submitting = false

  init(store: SessionAutomationStore, openPullRequests: [PullRequestOption]) {
    self.store = store
    self.openPullRequests = openPullRequests
    self.selectedPrUrls = Set(openPullRequests.map(\.url))
    super.init(style: .insetGrouped)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  private var multiPr: Bool { openPullRequests.count > 1 }
  private var canStart: Bool { !submitting && !store.busy && (!multiPr || !selectedPrUrls.isEmpty) }

  private enum SectionKind {
    case options
    case pullRequests
    case start
  }

  private var sections: [SectionKind] {
    var list: [SectionKind] = [.options]
    if multiPr { list.append(.pullRequests) }
    list.append(.start)
    return list
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    title = SessionAutomationPresentation.localized("session.automation.autoDelivery.title")
    view.backgroundColor = .systemGroupedBackground
    if !(parent is LodyPageController) {
      navigationItem.rightBarButtonItem = UIBarButtonItem(
        barButtonSystemItem: .close,
        target: self,
        action: #selector(closeTapped)
      )
    }
  }

  @objc private func closeTapped() {
    dismiss(animated: true)
  }

  override func numberOfSections(in tableView: UITableView) -> Int {
    sections.count
  }

  override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
    switch sections[section] {
    case .options:
      return SessionAutomationPresentation.localized("session.automation.autoDelivery.description")
    case .pullRequests:
      return SessionAutomationPresentation.localized("session.automation.autoDelivery.targetPrs")
    case .start:
      return nil
    }
  }

  override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
    switch sections[section] {
    case .options:
      return options.merge ? 4 : 3
    case .pullRequests:
      return openPullRequests.count
    case .start:
      return 1
    }
  }

  override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
    let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
    let disabled = submitting || store.busy
    switch sections[indexPath.section] {
    case .options:
      if indexPath.row < 3 {
        cell.selectionStyle = .none
        let toggle = UISwitch()
        toggle.isEnabled = !disabled
        toggle.tag = indexPath.row
        toggle.addTarget(self, action: #selector(optionSwitchChanged(_:)), for: .valueChanged)
        let titleKey: String
        let iconName: String
        switch indexPath.row {
        case 0:
          titleKey = "session.automation.autoDelivery.option.fixCi"
          iconName = "wrench.and.screwdriver"
          toggle.isOn = options.fixCi
        case 1:
          titleKey = "session.automation.autoDelivery.option.resolveConflicts"
          iconName = "arrow.triangle.branch"
          toggle.isOn = options.resolveConflicts
        default:
          titleKey = "session.automation.autoDelivery.option.merge"
          iconName = "arrow.triangle.merge"
          toggle.isOn = options.merge
        }
        var config = cell.defaultContentConfiguration()
        config.image = UIImage(systemName: iconName)
        config.imageProperties.tintColor = .secondaryLabel
        config.text = SessionAutomationPresentation.localized(titleKey)
        cell.contentConfiguration = config
        cell.accessoryView = toggle
      } else {
        cell.selectionStyle = disabled ? .none : .default
        cell.accessoryType = .disclosureIndicator
        var config = cell.defaultContentConfiguration()
        config.text = SessionAutomationPresentation.localized("session.automation.autoDelivery.mergeMethod.label")
        config.secondaryText = SessionAutomationDetailController.mergeMethodTitle(options.mergeMethod ?? .auto)
        cell.contentConfiguration = config
      }
    case .pullRequests:
      let pr = openPullRequests[indexPath.row]
      let selected = selectedPrUrls.contains(pr.url)
      cell.selectionStyle = disabled ? .none : .default
      cell.accessoryType = selected ? .checkmark : .none
      var config = cell.defaultContentConfiguration()
      config.image = UIImage(systemName: "arrow.triangle.pull")
      config.imageProperties.tintColor = selected ? view.tintColor : .secondaryLabel
      config.text = pr.label
      cell.contentConfiguration = config
    case .start:
      cell.selectionStyle = canStart ? .default : .none
      var config = cell.defaultContentConfiguration()
      config.text = SessionAutomationPresentation.localized("session.automation.autoDelivery.start")
      config.textProperties.alignment = .center
      config.textProperties.font = .preferredFont(forTextStyle: .headline)
      config.textProperties.color = canStart ? view.tintColor : .tertiaryLabel
      cell.contentConfiguration = config
    }
    return cell
  }

  override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
    tableView.deselectRow(at: indexPath, animated: true)
    let disabled = submitting || store.busy
    guard !disabled else { return }
    switch sections[indexPath.section] {
    case .options:
      guard indexPath.row == 3 else { return }
      let sheet = UIAlertController(
        title: SessionAutomationPresentation.localized("session.automation.autoDelivery.mergeMethod.label"),
        message: nil,
        preferredStyle: .actionSheet
      )
      let methods: [RuntimeContract.AutomationAutoDeliverOptionsMergeMethod] = [.auto, .squash, .merge, .rebase]
      for method in methods {
        sheet.addAction(UIAlertAction(title: SessionAutomationDetailController.mergeMethodTitle(method), style: .default) { [weak self] _ in
          self?.options.mergeMethod = method
          self?.tableView.reloadData()
        })
      }
      sheet.addAction(UIAlertAction(title: SessionAutomationPresentation.localized("common.cancel"), style: .cancel))
      present(sheet, animated: true)
    case .pullRequests:
      let pr = openPullRequests[indexPath.row]
      if selectedPrUrls.contains(pr.url) {
        selectedPrUrls.remove(pr.url)
      } else {
        selectedPrUrls.insert(pr.url)
      }
      tableView.reloadData()
    case .start:
      guard canStart else { return }
      submitting = true
      tableView.reloadData()
      var payload = options
      if multiPr {
        let ordered = openPullRequests.map(\.url).filter { selectedPrUrls.contains($0) }
        if ordered.count < openPullRequests.count {
          payload.prUrls = ordered
        } else {
          payload.prUrls = nil
        }
      }
      Task { @MainActor [weak self] in
        guard let self else { return }
        let ok = await self.store.setAutoDeliver(payload)
        self.submitting = false
        if ok {
          self.dismiss(animated: true)
        } else {
          self.tableView.reloadData()
        }
      }
    }
  }

  @objc private func optionSwitchChanged(_ sender: UISwitch) {
    switch sender.tag {
    case 0: options.fixCi = sender.isOn
    case 1: options.resolveConflicts = sender.isOn
    default: options.merge = sender.isOn
    }
    tableView.reloadData()
  }
}
