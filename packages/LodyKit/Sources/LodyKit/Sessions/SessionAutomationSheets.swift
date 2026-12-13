import LodyCore
import UIKit

/// Shared Auto delivery option rows and iPad-safe merge-method picker reused by the Detail,
/// Settings, and Start sheets so icons, labels, and behavior stay identical across surfaces.
@MainActor
private enum AutoDeliverOptionsSection {
  enum Row: Int, CaseIterable {
    case fixCi = 0
    case resolveConflicts = 1
    case merge = 2
    case mergeMethod = 3
  }

  static func rowCount(for options: RuntimeContract.AutomationAutoDeliverOptions) -> Int {
    options.merge ? 4 : 3
  }

  static func mergeMethodTitle(_ method: RuntimeContract.AutomationAutoDeliverOptionsMergeMethod) -> String {
    switch method {
    case .auto: return SessionAutomationPresentation.localized("session.automation.autoDelivery.mergeMethod.auto")
    case .squash: return SessionAutomationPresentation.localized("session.automation.autoDelivery.mergeMethod.squash")
    case .merge: return SessionAutomationPresentation.localized("session.automation.autoDelivery.mergeMethod.merge")
    case .rebase: return SessionAutomationPresentation.localized("session.automation.autoDelivery.mergeMethod.rebase")
    }
  }

  static func makeCell(
    row rawRow: Int,
    options: RuntimeContract.AutomationAutoDeliverOptions,
    disabled: Bool,
    onToggle: @escaping @MainActor (Row, Bool) -> Void
  ) -> UITableViewCell {
    let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
    guard let row = Row(rawValue: rawRow) else { return cell }
    if row == .mergeMethod {
      var config = cell.defaultContentConfiguration()
      config.text = SessionAutomationPresentation.localized("session.automation.autoDelivery.mergeMethod.label")
      config.secondaryText = mergeMethodTitle(options.mergeMethod ?? .auto)
      cell.contentConfiguration = config
      cell.accessoryType = .disclosureIndicator
      cell.selectionStyle = disabled ? .none : .default
      return cell
    }

    cell.selectionStyle = .none
    let toggle = UISwitch()
    toggle.isEnabled = !disabled
    let titleKey: String
    let iconName: String
    switch row {
    case .fixCi:
      titleKey = "session.automation.autoDelivery.option.fixCi"
      iconName = "wrench.and.screwdriver"
      toggle.isOn = options.fixCi
    case .resolveConflicts:
      titleKey = "session.automation.autoDelivery.option.resolveConflicts"
      iconName = "arrow.triangle.branch"
      toggle.isOn = options.resolveConflicts
    case .merge:
      titleKey = "session.automation.autoDelivery.option.merge"
      iconName = "arrow.triangle.merge"
      toggle.isOn = options.merge
    case .mergeMethod:
      return cell
    }
    toggle.addAction(UIAction { action in
      guard let sw = action.sender as? UISwitch else { return }
      onToggle(row, sw.isOn)
    }, for: .valueChanged)

    var config = cell.defaultContentConfiguration()
    config.image = UIImage(systemName: iconName)
    config.imageProperties.tintColor = .secondaryLabel
    config.text = SessionAutomationPresentation.localized(titleKey)
    cell.contentConfiguration = config
    cell.accessoryView = toggle
    return cell
  }

  static func applying(
    _ row: Row,
    isOn: Bool,
    to options: RuntimeContract.AutomationAutoDeliverOptions
  ) -> RuntimeContract.AutomationAutoDeliverOptions {
    var next = options
    switch row {
    case .fixCi: next.fixCi = isOn
    case .resolveConflicts: next.resolveConflicts = isOn
    case .merge: next.merge = isOn
    case .mergeMethod: break
    }
    return next
  }

  static func presentMergeMethodPicker(
    from controller: UIViewController,
    sourceView: UIView?,
    onSelect: @escaping @MainActor (RuntimeContract.AutomationAutoDeliverOptionsMergeMethod) -> Void
  ) {
    let sheet = UIAlertController(
      title: SessionAutomationPresentation.localized("session.automation.autoDelivery.mergeMethod.label"),
      message: nil,
      preferredStyle: .actionSheet
    )
    let methods: [RuntimeContract.AutomationAutoDeliverOptionsMergeMethod] = [.auto, .squash, .merge, .rebase]
    for method in methods {
      sheet.addAction(UIAlertAction(title: mergeMethodTitle(method), style: .default) { _ in
        MainActor.assumeIsolated { onSelect(method) }
      })
    }
    sheet.addAction(UIAlertAction(title: SessionAutomationPresentation.localized("common.cancel"), style: .cancel))
    if let popover = sheet.popoverPresentationController {
      let anchor = sourceView ?? controller.view
      popover.sourceView = anchor
      popover.sourceRect = anchor?.bounds ?? CGRect(x: 0, y: 0, width: 1, height: 1)
    }
    controller.present(sheet, animated: true)
  }
}

@MainActor
private extension UITableViewController {
  func configureAutomationSheetChrome(title sheetTitle: String) {
    title = sheetTitle
    view.backgroundColor = .systemGroupedBackground
    if !(parent is LodyPageController) {
      navigationItem.rightBarButtonItem = UIBarButtonItem(
        systemItem: .close,
        primaryAction: UIAction { [weak self] _ in self?.dismiss(animated: true) }
      )
    }
  }
}

/// Native bottom sheet showing full details and actions for one Auto delivery or Continuation note.
@MainActor
final class SessionAutomationDetailController: UITableViewController {
  private let note: ChatAutomationNoteItem
  private let store: SessionAutomationStore
  private let canMutate: Bool
  private let onOpenPullRequest: ((String) -> Void)?
  private let onOpenSettings: (() -> Void)?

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
    case openSettings
  }

  private var sections: [Section] = []
  private var metaRows: [MetaRow] = []
  private var actionRows: [ActionRow] = []

  init(
    note: ChatAutomationNoteItem,
    store: SessionAutomationStore,
    canMutate: Bool,
    onOpenPullRequest: ((String) -> Void)? = nil,
    onOpenSettings: (() -> Void)? = nil
  ) {
    self.note = note
    self.store = store
    self.canMutate = canMutate
    self.onOpenPullRequest = onOpenPullRequest
    self.onOpenSettings = onOpenSettings
    super.init(style: .insetGrouped)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    configureAutomationSheetChrome(title: note.title)
    rebuildModel()
  }

  func reload() {
    guard isViewLoaded else { return }
    rebuildModel()
  }

  private var activeAutoDeliverOptions: RuntimeContract.AutomationAutoDeliverOptions? {
    guard case .autoDelivery(let status) = note.kind, !status.isMerged, canMutate, store.supported else { return nil }
    return store.settings?.autoDeliver
  }

  private func rebuildModel() {
    sections = [.summary]
    metaRows = []
    actionRows = []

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
      if status.isStalled, status.reason == "request_blocked", let block = status.blockReason, !block.isEmpty {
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
      if activeAutoDeliverOptions != nil { sections.append(.autoDeliverOptions) }
      if canMutate && store.supported {
        if note.isStoppedNudge {
          actionRows.append(.resumeSession)
        }
        actionRows.append(status.isMerged ? .dismissAutoDelivery : .turnOffAutoDelivery)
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
    case .autoDeliverOptions:
      guard let opts = activeAutoDeliverOptions else { return 0 }
      return AutoDeliverOptionsSection.rowCount(for: opts)
    case .actions: return actionRows.count
    }
  }

  override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
    switch sections[indexPath.section] {
    case .summary:
      let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
      cell.selectionStyle = .none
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
      return cell

    case .metadata:
      let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
      cell.selectionStyle = .none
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
      return cell

    case .autoDeliverOptions:
      guard let opts = activeAutoDeliverOptions else { return UITableViewCell() }
      return AutoDeliverOptionsSection.makeCell(row: indexPath.row, options: opts, disabled: store.busy) { [weak self] row, isOn in
        guard let self, let current = self.activeAutoDeliverOptions else { return }
        let next = AutoDeliverOptionsSection.applying(row, isOn: isOn, to: current)
        Task { @MainActor [weak self] in
          _ = await self?.store.setAutoDeliver(next)
          self?.reload()
        }
      }

    case .actions:
      let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
      let action = actionRows[indexPath.row]
      var config = cell.defaultContentConfiguration()
      cell.selectionStyle = store.busy ? .none : .default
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
      case .openSettings:
        config.text = SessionAutomationPresentation.localized("session.automation.continuation.moreTweaks")
        config.textProperties.color = .label
        cell.accessoryType = .disclosureIndicator
      }
      cell.contentConfiguration = config
      return cell
    }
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
      guard indexPath.row == AutoDeliverOptionsSection.Row.mergeMethod.rawValue,
            let opts = activeAutoDeliverOptions, !store.busy else { return }
      AutoDeliverOptionsSection.presentMergeMethodPicker(from: self, sourceView: tableView.cellForRow(at: indexPath)) { [weak self] method in
        guard let self else { return }
        var next = opts
        next.mergeMethod = method
        Task { @MainActor [weak self] in
          _ = await self?.store.setAutoDeliver(next)
          self?.reload()
        }
      }
    case .actions:
      guard !store.busy else { return }
      switch actionRows[indexPath.row] {
      case .resumeSession:
        Task { @MainActor [weak self] in
          guard let self else { return }
          if await self.store.resumeCollaboration() { self.dismiss(animated: true) }
        }
      case .turnOffAutoDelivery, .dismissAutoDelivery:
        Task { @MainActor [weak self] in
          guard let self else { return }
          if await self.store.setAutoDeliver(nil) { self.dismiss(animated: true) }
        }
      case .cancelWait(let id):
        Task { @MainActor [weak self] in
          guard let self else { return }
          if await self.store.cancelWait(id: id) { self.dismiss(animated: true) }
        }
      case .openSettings:
        dismiss(animated: true) { [onOpenSettings] in onOpenSettings?() }
      }
    }
  }
}

/// Native per-session Automation Settings sheet (mirrors Web `SessionContinuationTweaks`).
@MainActor
final class SessionAutomationSettingsController: UITableViewController {
  private let store: SessionAutomationStore
  private let canMutate: Bool
  private let recoverCapacitySupported: Bool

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
    configureAutomationSheetChrome(title: SessionAutomationPresentation.localized("session.automation.tweaks.title"))
    store.refresh(includeSettings: true)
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
    section == 0
      ? SessionAutomationPresentation.localized("session.automation.tweaks.scope")
      : SessionAutomationPresentation.localized("session.automation.autoDelivery.title")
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
    guard let opts = store.settings?.autoDeliver else { return 0 }
    return AutoDeliverOptionsSection.rowCount(for: opts)
  }

  override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
    let settings = store.settings
    let disabled = !canMutate || store.busy || store.settingsUnavailable || settings == nil

    if indexPath.section == 0 {
      let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
      cell.selectionStyle = .none
      let toggle = UISwitch()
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

    guard let opts = settings?.autoDeliver else { return UITableViewCell() }
    return AutoDeliverOptionsSection.makeCell(row: indexPath.row, options: opts, disabled: disabled) { [weak self] row, isOn in
      guard let self, let current = self.store.settings?.autoDeliver else { return }
      let next = AutoDeliverOptionsSection.applying(row, isOn: isOn, to: current)
      Task { @MainActor [weak self] in
        _ = await self?.store.setAutoDeliver(next)
        self?.reload()
      }
    }
  }

  override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
    tableView.deselectRow(at: indexPath, animated: true)
    guard indexPath.section == 1,
          indexPath.row == AutoDeliverOptionsSection.Row.mergeMethod.rawValue,
          canMutate, !store.busy,
          let opts = store.settings?.autoDeliver else { return }
    AutoDeliverOptionsSection.presentMergeMethodPicker(from: self, sourceView: tableView.cellForRow(at: indexPath)) { [weak self] method in
      var next = opts
      next.mergeMethod = method
      Task { @MainActor [weak self] in
        _ = await self?.store.setAutoDeliver(next)
        self?.reload()
      }
    }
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
      patch = checked
        ? .init(compactWhenIdleEnabled: true, compactWhenIdle: store.settings?.compactWhenIdle)
        : .init(compactWhenIdleEnabled: false)
    default:
      patch = checked
        ? .init(autoDeliverEnabled: true, autoDeliver: store.settings?.autoDeliver ?? SessionAutomationPresentation.defaultAutoDeliverOptions)
        : .init(autoDeliverEnabled: false)
    }
    Task { @MainActor [weak self] in
      _ = await self?.store.configure(patch)
      self?.reload()
    }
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
    configureAutomationSheetChrome(title: SessionAutomationPresentation.localized("session.automation.autoDelivery.title"))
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
    case .options: return AutoDeliverOptionsSection.rowCount(for: options)
    case .pullRequests: return openPullRequests.count
    case .start: return 1
    }
  }

  override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
    let disabled = submitting || store.busy
    switch sections[indexPath.section] {
    case .options:
      return AutoDeliverOptionsSection.makeCell(row: indexPath.row, options: options, disabled: disabled) { [weak self] row, isOn in
        guard let self else { return }
        self.options = AutoDeliverOptionsSection.applying(row, isOn: isOn, to: self.options)
        self.tableView.reloadData()
      }
    case .pullRequests:
      let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
      let pr = openPullRequests[indexPath.row]
      let selected = selectedPrUrls.contains(pr.url)
      cell.selectionStyle = disabled ? .none : .default
      cell.accessoryType = selected ? .checkmark : .none
      var config = cell.defaultContentConfiguration()
      config.image = UIImage(systemName: "arrow.triangle.pull")
      config.imageProperties.tintColor = selected ? view.tintColor : .secondaryLabel
      config.text = pr.label
      cell.contentConfiguration = config
      return cell
    case .start:
      let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
      cell.selectionStyle = canStart ? .default : .none
      var config = cell.defaultContentConfiguration()
      config.text = SessionAutomationPresentation.localized("session.automation.autoDelivery.start")
      config.textProperties.alignment = .center
      config.textProperties.font = .preferredFont(forTextStyle: .headline)
      config.textProperties.color = canStart ? view.tintColor : .tertiaryLabel
      cell.contentConfiguration = config
      return cell
    }
  }

  override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
    tableView.deselectRow(at: indexPath, animated: true)
    let disabled = submitting || store.busy
    guard !disabled else { return }
    switch sections[indexPath.section] {
    case .options:
      guard indexPath.row == AutoDeliverOptionsSection.Row.mergeMethod.rawValue else { return }
      AutoDeliverOptionsSection.presentMergeMethodPicker(from: self, sourceView: tableView.cellForRow(at: indexPath)) { [weak self] method in
        self?.options.mergeMethod = method
        self?.tableView.reloadData()
      }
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
        payload.prUrls = ordered.count < openPullRequests.count ? ordered : nil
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
      chat.setAutomationNotes([])
      return
    }
    let nowMs = Date().timeIntervalSince1970 * 1000
    let notes = SessionAutomationPresentation.notes(
      autoDelivery: session.autoDelivery,
      waits: automationStore.waits,
      statusUnavailable: automationStore.listError,
      nowMs: nowMs,
      busy: automationStore.busy
    )
    chat.setAutomationNotes(notes)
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

  private func presentAutomationSheet(_ controller: UIViewController, title: String, detents: [Double]) {
    let presenter = LodyShell.shared.presenter ?? parent ?? self
    guard presenter.presentedViewController == nil else { return }
    if LodyShell.shared.presenter != nil {
      LodyShell.shared.presentNative(controller, title: title, detents: detents, grabber: true)
      return
    }
    let nav = UINavigationController(rootViewController: controller)
    if let presentation = nav.sheetPresentationController {
      presentation.detents = [.medium(), .large()]
      presentation.prefersGrabberVisible = true
    }
    presenter.present(nav, animated: true)
  }

  func presentAutomationDetail(_ note: ChatAutomationNoteItem) {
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
    automationDetailSheet = controller
    presentAutomationSheet(controller, title: note.title, detents: [0.65, 1])
  }

  func presentAutomationSettings() {
    guard automationStore.supported else { return }
    let canMutate = !StatusViewActions.readOnly(source.state)
    let recoverSupported = activeSession.map { recoverCapacitySupported(for: $0) } ?? true
    let controller = SessionAutomationSettingsController(
      store: automationStore,
      canMutate: canMutate,
      recoverCapacitySupported: recoverSupported
    )
    automationSettingsSheet = controller
    presentAutomationSheet(
      controller,
      title: SessionAutomationPresentation.localized("session.automation.tweaks.title"),
      detents: [0.7, 1]
    )
  }

  func presentAutoDeliveryStart() {
    guard automationStore.supported, !StatusViewActions.readOnly(source.state) else { return }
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
        let url = pr.resolvedURL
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
    presentAutomationSheet(
      controller,
      title: SessionAutomationPresentation.localized("session.automation.autoDelivery.title"),
      detents: [0.65, 1]
    )
  }
}
