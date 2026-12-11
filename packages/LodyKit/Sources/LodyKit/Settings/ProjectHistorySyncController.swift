import LodyCore
import UIKit

/// Level 3C: Conversation history sync & batch import for a local project.
/// Provider pill strip + inline search + filter chips + selectable list + floating bottom import bar.
@MainActor
final class ProjectHistorySyncController: UIViewController, UITableViewDataSource, UITableViewDelegate, UISearchTextFieldDelegate {
  private enum Filter: Int, CaseIterable {
    case all = 0
    case available = 1
    case imported = 2
    case conflict = 3
  }

  private let machineId: String
  private let machineName: String
  private let machineOnline: Bool
  private let localProjectId: String
  private let workspaceId: String
  private let userId: String
  private let service: ProjectSettingsService
  private let onUpdated: @MainActor ([RuntimeContract.ProjectHistoryProviderState]) -> Void

  private var providers: [RuntimeContract.ProjectHistoryProviderState]
  private var activeProviderKey: String?
  private var filter: Filter = .all
  private var query = ""
  private var selectedIdsByProvider: [String: Set<String>] = [:]
  private var loading = false
  private var syncing = false
  private var importing = false
  private var resolvingIds: Set<String> = []
  private var loadTask: Task<Void, Never>?

  private let headerStack = UIStackView()
  private let providerScroll = UIScrollView()
  private let providerStrip = UIStackView()
  private let searchField = UISearchTextField()
  private let filterScroll = UIScrollView()
  private let filterStrip = UIStackView()
  private let tableView = UITableView(frame: .zero, style: .plain)
  private let emptyStateView = LodyEmptyStateView()
  private let bottomBar = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterial))
  private let selectAllButton = UIButton(type: .system)
  private let importButton = UIButton(type: .system)
  private var bottomBarConstraint: NSLayoutConstraint?

  private lazy var syncItem = LodyFormController.barButton(
    symbol: "arrow.clockwise",
    label: ProjectVisibilitySections.text("sync")
  ) { [weak self] in self?.syncCurrentProvider() }

  private let relativeFormatter: RelativeDateTimeFormatter = {
    let f = RelativeDateTimeFormatter()
    f.unitsStyle = .abbreviated
    return f
  }()

  private let isoWithFraction: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
  }()

  private let isoPlain = ISO8601DateFormatter()

  init(
    machineId: String,
    machineName: String,
    machineOnline: Bool,
    localProjectId: String,
    workspaceId: String,
    userId: String,
    initialProviders: [RuntimeContract.ProjectHistoryProviderState]? = nil,
    service: ProjectSettingsService = .live,
    onUpdated: @escaping @MainActor ([RuntimeContract.ProjectHistoryProviderState]) -> Void = { _ in }
  ) {
    self.machineId = machineId
    self.machineName = machineName
    self.machineOnline = machineOnline
    self.localProjectId = localProjectId
    self.workspaceId = workspaceId
    self.userId = userId
    self.providers = initialProviders ?? []
    self.activeProviderKey = initialProviders?.first?.providerKey
    self.service = service
    self.onUpdated = onUpdated
    super.init(nibName: nil, bundle: nil)
    title = ProjectVisibilitySections.text("conversationSync")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    loadTask?.cancel()
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .lodyGround

    headerStack.axis = .vertical
    headerStack.spacing = 10
    headerStack.translatesAutoresizingMaskIntoConstraints = false

    providerScroll.showsHorizontalScrollIndicator = false
    providerScroll.contentInset = UIEdgeInsets(top: 0, left: 16, bottom: 0, right: 16)
    providerStrip.axis = .horizontal
    providerStrip.spacing = 8
    providerStrip.translatesAutoresizingMaskIntoConstraints = false
    providerScroll.addSubview(providerStrip)
    NSLayoutConstraint.activate([
      providerScroll.heightAnchor.constraint(equalToConstant: 36),
      providerStrip.topAnchor.constraint(equalTo: providerScroll.contentLayoutGuide.topAnchor),
      providerStrip.bottomAnchor.constraint(equalTo: providerScroll.contentLayoutGuide.bottomAnchor),
      providerStrip.leadingAnchor.constraint(equalTo: providerScroll.contentLayoutGuide.leadingAnchor),
      providerStrip.trailingAnchor.constraint(equalTo: providerScroll.contentLayoutGuide.trailingAnchor),
      providerStrip.heightAnchor.constraint(equalTo: providerScroll.frameLayoutGuide.heightAnchor),
    ])

    searchField.placeholder = ProjectVisibilitySections.text("searchConversations")
    searchField.autocapitalizationType = .none
    searchField.autocorrectionType = .no
    searchField.returnKeyType = .search
    searchField.delegate = self
    searchField.translatesAutoresizingMaskIntoConstraints = false
    searchField.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      self.query = self.searchField.text ?? ""
      self.renderList()
    }, for: .editingChanged)
    let searchContainer = UIView()
    searchContainer.translatesAutoresizingMaskIntoConstraints = false
    searchContainer.addSubview(searchField)
    NSLayoutConstraint.activate([
      searchField.topAnchor.constraint(equalTo: searchContainer.topAnchor),
      searchField.bottomAnchor.constraint(equalTo: searchContainer.bottomAnchor),
      searchField.leadingAnchor.constraint(equalTo: searchContainer.leadingAnchor, constant: 16),
      searchField.trailingAnchor.constraint(equalTo: searchContainer.trailingAnchor, constant: -16),
      searchField.heightAnchor.constraint(equalToConstant: 40),
    ])
    headerStack.setContentHuggingPriority(.required, for: .vertical)

    filterScroll.showsHorizontalScrollIndicator = false
    filterScroll.contentInset = UIEdgeInsets(top: 0, left: 16, bottom: 0, right: 16)
    filterStrip.axis = .horizontal
    filterStrip.spacing = 8
    filterStrip.translatesAutoresizingMaskIntoConstraints = false
    filterScroll.addSubview(filterStrip)
    NSLayoutConstraint.activate([
      filterScroll.heightAnchor.constraint(equalToConstant: 32),
      filterStrip.topAnchor.constraint(equalTo: filterScroll.contentLayoutGuide.topAnchor),
      filterStrip.bottomAnchor.constraint(equalTo: filterScroll.contentLayoutGuide.bottomAnchor),
      filterStrip.leadingAnchor.constraint(equalTo: filterScroll.contentLayoutGuide.leadingAnchor),
      filterStrip.trailingAnchor.constraint(equalTo: filterScroll.contentLayoutGuide.trailingAnchor),
      filterStrip.heightAnchor.constraint(equalTo: filterScroll.frameLayoutGuide.heightAnchor),
    ])

    headerStack.addArrangedSubview(providerScroll)
    headerStack.addArrangedSubview(searchContainer)
    headerStack.addArrangedSubview(filterScroll)
    view.addSubview(headerStack)

    tableView.backgroundColor = .lodyGround
    tableView.separatorInset = UIEdgeInsets(top: 0, left: 50, bottom: 0, right: 0)
    tableView.keyboardDismissMode = .onDrag
    tableView.dataSource = self
    tableView.delegate = self
    tableView.register(HistorySessionCell.self, forCellReuseIdentifier: HistorySessionCell.reuseId)
    tableView.translatesAutoresizingMaskIntoConstraints = false
    LodyScrollEdges.navigation(tableView)
    view.addSubview(tableView)

    emptyStateView.translatesAutoresizingMaskIntoConstraints = false
    emptyStateView.isHidden = true
    view.addSubview(emptyStateView)

    // Floating bottom bar for selection & batch import
    bottomBar.layer.cornerRadius = 24
    bottomBar.layer.cornerCurve = .continuous
    bottomBar.clipsToBounds = true
    bottomBar.layer.borderWidth = 0.5
    bottomBar.layer.borderColor = UIColor.separator.withAlphaComponent(0.3).cgColor
    bottomBar.translatesAutoresizingMaskIntoConstraints = false

    var selectConfig = UIButton.Configuration.plain()
    selectConfig.imagePadding = 6
    selectConfig.baseForegroundColor = .lodyInk
    selectAllButton.configuration = selectConfig
    selectAllButton.addAction(UIAction { [weak self] _ in self?.toggleSelectAllShown() }, for: .touchUpInside)

    var importConfig = UIButton.Configuration.filled()
    importConfig.baseBackgroundColor = .lodyInk
    importConfig.baseForegroundColor = .lodyGround
    importConfig.cornerStyle = .capsule
    importConfig.imagePadding = 6
    importConfig.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16)
    importButton.configuration = importConfig
    importButton.addAction(UIAction { [weak self] _ in self?.importSelected() }, for: .touchUpInside)

    let barRow = UIStackView(arrangedSubviews: [selectAllButton, UIView(), importButton])
    barRow.axis = .horizontal
    barRow.alignment = .center
    barRow.spacing = 8
    barRow.translatesAutoresizingMaskIntoConstraints = false
    bottomBar.contentView.addSubview(barRow)
    view.addSubview(bottomBar)

    let bottomConstraint = bottomBar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -10)
    bottomBarConstraint = bottomConstraint

    NSLayoutConstraint.activate([
      headerStack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
      headerStack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      headerStack.trailingAnchor.constraint(equalTo: view.trailingAnchor),

      tableView.topAnchor.constraint(equalTo: headerStack.bottomAnchor, constant: 8),
      tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      tableView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

      emptyStateView.topAnchor.constraint(equalTo: headerStack.bottomAnchor),
      emptyStateView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      emptyStateView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      emptyStateView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),

      bottomBar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
      bottomBar.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
      bottomBar.heightAnchor.constraint(equalToConstant: 52),
      bottomConstraint,

      barRow.leadingAnchor.constraint(equalTo: bottomBar.contentView.leadingAnchor, constant: 12),
      barRow.trailingAnchor.constraint(equalTo: bottomBar.contentView.trailingAnchor, constant: -8),
      barRow.centerYAnchor.constraint(equalTo: bottomBar.contentView.centerYAnchor),
    ])

    renderAll()
    loadHistory()
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    LodyScrollEdges.bind(tableView, to: self)
  }

  override func didMove(toParent parent: UIViewController?) {
    super.didMove(toParent: parent)
    updateNavBar()
  }

  func textFieldShouldReturn(_ textField: UITextField) -> Bool {
    textField.resignFirstResponder()
    return true
  }

  private var activeProvider: RuntimeContract.ProjectHistoryProviderState? {
    if let key = activeProviderKey, let match = providers.first(where: { $0.providerKey == key }) {
      return match
    }
    return providers.first
  }

  private var activeSessions: [RuntimeContract.ProjectHistoryItem] {
    activeProvider?.sessions ?? []
  }

  private var filteredSessions: [RuntimeContract.ProjectHistoryItem] {
    let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
    return activeSessions.filter { item in
      switch filter {
      case .all: break
      case .available: if item.status != .available { return false }
      case .imported: if item.status != .imported { return false }
      case .conflict: if item.status != .syncConflict { return false }
      }
      if needle.isEmpty { return true }
      return item.title.localizedCaseInsensitiveContains(needle)
    }
  }

  private var selectedIds: Set<String> {
    guard let key = activeProvider?.providerKey else { return [] }
    return selectedIdsByProvider[key] ?? []
  }

  private func setSelectedIds(_ ids: Set<String>) {
    guard let key = activeProvider?.providerKey else { return }
    selectedIdsByProvider[key] = ids
  }

  private func loadHistory() {
    loading = providers.isEmpty
    renderAll()
    loadTask?.cancel()
    loadTask = Task { [weak self, service, machineId, localProjectId, workspaceId, userId] in
      do {
        let params = RuntimeContract.ProjectSettingsParams.getHistory(
          RuntimeContract.ProjectSettingsParamsGetHistory(
            workspaceId: workspaceId,
            userId: userId,
            machineId: machineId,
            localProjectId: localProjectId
          )
        )
        let result = try await service.call(params)
        guard let self, !Task.isCancelled else { return }
        if case .history(let payload) = result {
          self.providers = payload.providers
          if self.activeProviderKey == nil || !payload.providers.contains(where: { $0.providerKey == self.activeProviderKey }) {
            self.activeProviderKey = payload.providers.first?.providerKey
          }
          self.onUpdated(payload.providers)
        }
        self.loading = false
        self.renderAll()
      } catch {
        guard let self, !Task.isCancelled else { return }
        self.loading = false
        self.renderAll()
      }
    }
  }

  private func syncCurrentProvider() {
    guard let current = activeProvider, current.canSync, !syncing, !importing else { return }
    syncing = true
    updateNavBar()
    renderEmptyState()
    Task { [weak self, service, machineId, localProjectId, workspaceId, userId] in
      do {
        let params = RuntimeContract.ProjectSettingsParams.syncHistory(
          RuntimeContract.ProjectSettingsParamsSyncHistory(
            workspaceId: workspaceId,
            userId: userId,
            machineId: machineId,
            localProjectId: localProjectId,
            provider: current.provider
          )
        )
        let result = try await service.call(params)
        guard let self else { return }
        self.syncing = false
        if case .historySynced(let payload) = result {
          self.replaceProvider(payload.provider)
          self.selectedIdsByProvider[payload.provider.providerKey] = []
        }
        self.renderAll()
      } catch {
        guard let self else { return }
        self.syncing = false
        LodyToastOverlay.shared.show(message: ProjectVisibilitySections.text("syncFailed"), kind: .error)
        self.renderAll()
      }
    }
  }

  private func importSelected() {
    guard let current = activeProvider, current.canSync, !syncing, !importing else { return }
    let ids = Array(selectedIds)
    guard !ids.isEmpty else { return }
    importing = true
    renderBottomBar()
    updateNavBar()
    Task { [weak self, service, machineId, localProjectId, workspaceId, userId] in
      do {
        let params = RuntimeContract.ProjectSettingsParams.importHistory(
          RuntimeContract.ProjectSettingsParamsImportHistory(
            workspaceId: workspaceId,
            userId: userId,
            machineId: machineId,
            localProjectId: localProjectId,
            provider: current.provider,
            acpSessionIds: ids
          )
        )
        let result = try await service.call(params)
        guard let self else { return }
        self.importing = false
        if case .historyImported(let payload) = result {
          self.replaceProvider(payload.provider)
          self.selectedIdsByProvider[payload.provider.providerKey] = []
          let importedCount = payload.summary.imported + payload.summary.refreshed
          let kind: LodyToastKind = payload.summary.failed > 0 ? .warning : .neutral
          let msg = String(format: ProjectVisibilitySections.text("importedToast"), importedCount)
          LodyToastOverlay.shared.show(message: msg, kind: kind)
        }
        self.renderAll()
      } catch {
        guard let self else { return }
        self.importing = false
        LodyToastOverlay.shared.show(message: ProjectVisibilitySections.text("importFailed"), kind: .error)
        self.renderAll()
      }
    }
  }

  private func confirmResolveConflict(_ item: RuntimeContract.ProjectHistoryItem) {
    guard let current = activeProvider, current.canSync, let sessionId = item.importedSessionId,
          !syncing, !importing, !resolvingIds.contains(item.acpSessionId) else { return }
    let alert = UIAlertController(
      title: ProjectVisibilitySections.text("reimportTitle"),
      message: String(format: ProjectVisibilitySections.text("reimportConfirm"), current.label),
      preferredStyle: .alert
    )
    alert.addAction(UIAlertAction(title: String(localized: "common.cancel", bundle: .lody), style: .cancel))
    alert.addAction(UIAlertAction(title: ProjectVisibilitySections.text("reimport"), style: .destructive) { [weak self] _ in
      self?.performResolveConflict(provider: current.provider, sessionId: sessionId, acpSessionId: item.acpSessionId)
    })
    present(alert, animated: true)
  }

  private func performResolveConflict(
    provider: RuntimeContract.ProjectHistoryProviderRef,
    sessionId: String,
    acpSessionId: String
  ) {
    resolvingIds.insert(acpSessionId)
    tableView.reloadData()
    Task { [weak self, service, machineId, localProjectId, workspaceId, userId] in
      do {
        let params = RuntimeContract.ProjectSettingsParams.resolveHistoryConflict(
          RuntimeContract.ProjectSettingsParamsResolveHistoryConflict(
            workspaceId: workspaceId,
            userId: userId,
            machineId: machineId,
            localProjectId: localProjectId,
            provider: provider,
            sessionId: sessionId,
            acpSessionId: acpSessionId
          )
        )
        let result = try await service.call(params)
        guard let self else { return }
        self.resolvingIds.remove(acpSessionId)
        if case .historyConflictResolved(let payload) = result {
          self.replaceProvider(payload.provider)
        }
        self.renderAll()
      } catch {
        guard let self else { return }
        self.resolvingIds.remove(acpSessionId)
        LodyToastOverlay.shared.show(message: ProjectVisibilitySections.text("importFailed"), kind: .error)
        self.renderAll()
      }
    }
  }

  private func replaceProvider(_ next: RuntimeContract.ProjectHistoryProviderState) {
    if let index = providers.firstIndex(where: { $0.providerKey == next.providerKey }) {
      providers[index] = next
    } else {
      providers.append(next)
    }
    onUpdated(providers)
  }

  private func toggleSelectAllShown() {
    guard let current = activeProvider, current.canSync, !importing else { return }
    let shownSelectable = filteredSessions.filter { $0.status == .available }.map(\.acpSessionId)
    guard !shownSelectable.isEmpty else { return }
    var next = selectedIds
    let allSelected = shownSelectable.allSatisfy { next.contains($0) }
    if allSelected {
      shownSelectable.forEach { next.remove($0) }
    } else {
      shownSelectable.forEach { next.insert($0) }
    }
    setSelectedIds(next)
    renderList()
  }

  private func updateNavBar() {
    guard let parentItem = parent?.navigationItem else { return }
    if syncing {
      let spinner = UIActivityIndicatorView(style: .medium)
      spinner.startAnimating()
      parentItem.rightBarButtonItems = [UIBarButtonItem(customView: spinner)]
    } else if let current = activeProvider, current.canSync {
      syncItem.isEnabled = !importing && machineOnline
      parentItem.rightBarButtonItems = [syncItem]
    } else {
      parentItem.rightBarButtonItems = []
    }
  }

  private func renderAll() {
    updateNavBar()
    renderProviderStrip()
    let hasSessions = !activeSessions.isEmpty
    searchField.superview?.isHidden = !hasSessions
    filterScroll.isHidden = !hasSessions
    renderFilters()
    renderList()
  }

  private func renderProviderStrip() {
    providerStrip.arrangedSubviews.forEach { $0.removeFromSuperview() }
    providerScroll.isHidden = providers.count <= 1
    guard providers.count > 1 else { return }
    let currentKey = activeProvider?.providerKey
    for provider in providers {
      let active = provider.providerKey == currentKey
      var cfg = UIButton.Configuration.filled()
      cfg.cornerStyle = .capsule
      cfg.title = provider.label
      cfg.baseBackgroundColor = active ? .lodyInk : .tertiarySystemFill
      cfg.baseForegroundColor = active ? .lodyGround : .lodyInk
      cfg.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12)
      cfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attrs in
        var next = attrs
        next.font = .dynamic(of: 13, weight: active ? .semibold : .medium)
        return next
      }
      let btn = UIButton(configuration: cfg, primaryAction: UIAction { [weak self] _ in
        guard let self else { return }
        self.activeProviderKey = provider.providerKey
        self.filter = .all
        self.renderAll()
      })
      providerStrip.addArrangedSubview(btn)
    }
  }

  private func renderFilters() {
    filterStrip.arrangedSubviews.forEach { $0.removeFromSuperview() }
    let all = activeSessions
    guard !all.isEmpty else { return }
    let avail = all.filter { $0.status == .available }.count
    let imp = all.filter { $0.status == .imported }.count
    let conf = all.filter { $0.status == .syncConflict }.count
    if filter == .conflict && conf == 0 { filter = .all }

    var specs: [(Filter, String, Int)] = [
      (.all, ProjectVisibilitySections.text("filterAll"), all.count),
      (.available, ProjectVisibilitySections.text("filterAvailable"), avail),
      (.imported, ProjectVisibilitySections.text("filterImported"), imp),
    ]
    if conf > 0 {
      specs.append((.conflict, ProjectVisibilitySections.text("filterConflicts"), conf))
    }
    for (kind, label, count) in specs {
      let active = filter == kind
      var cfg = UIButton.Configuration.filled()
      cfg.cornerStyle = .capsule
      cfg.title = "\(label) \(count)"
      if active {
        cfg.baseBackgroundColor = .lodyInk
        cfg.baseForegroundColor = .lodyGround
      } else {
        cfg.baseBackgroundColor = .tertiarySystemFill
        cfg.baseForegroundColor = .lodySecondary
      }
      cfg.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 10, bottom: 5, trailing: 10)
      cfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attrs in
        var next = attrs
        next.font = .dynamic(of: 12.5, weight: active ? .semibold : .medium)
        return next
      }
      let btn = UIButton(configuration: cfg, primaryAction: UIAction { [weak self] _ in
        guard let self else { return }
        self.filter = kind
        self.renderFilters()
        self.renderList()
      })
      filterStrip.addArrangedSubview(btn)
    }
  }

  private func renderList() {
    renderEmptyState()
    renderBottomBar()
    tableView.contentInset.bottom = bottomBar.isHidden ? 16 : 80
    tableView.reloadData()
  }

  private func renderEmptyState() {
    let shown = filteredSessions
    let hasShown = !shown.isEmpty
    tableView.isHidden = !hasShown
    emptyStateView.isHidden = hasShown
    guard !hasShown else { return }

    if loading || syncing {
      var config = LodyEmptyConfiguration()
      config.loading = true
      config.text = ProjectVisibilitySections.text(syncing ? "syncing" : "loading")
      emptyStateView.configuration = config
      return
    }
    guard let current = activeProvider else {
      var config = LodyEmptyConfiguration()
      config.image = UIImage(systemName: "cpu")
      config.text = ProjectVisibilitySections.text("historyNoAgents")
      emptyStateView.configuration = config
      return
    }
    if !activeSessions.isEmpty {
      var config = LodyEmptyConfiguration()
      config.image = UIImage(systemName: "magnifyingglass")
      config.text = ProjectVisibilitySections.text("noMatches")
      emptyStateView.configuration = config
      return
    }
    var config = LodyEmptyConfiguration()
    config.image = UIImage(systemName: "arrow.triangle.2.circlepath")
    config.text = ProjectVisibilitySections.text(current.lastListedAt != nil ? "historyEmpty" : "historyNotSynced")
    if current.canSync && machineOnline {
      config.button.title = ProjectVisibilitySections.text("sync")
      config.buttonAction = { [weak self] in self?.syncCurrentProvider() }
    }
    emptyStateView.configuration = config
  }

  private func renderBottomBar() {
    guard let current = activeProvider, current.canSync else {
      bottomBar.isHidden = true
      return
    }
    let shownSelectable = filteredSessions.filter { $0.status == .available }
    let selected = selectedIds
    let showBar = !shownSelectable.isEmpty || !selected.isEmpty
    bottomBar.isHidden = !showBar
    guard showBar else { return }

    let allSelected = !shownSelectable.isEmpty && shownSelectable.allSatisfy { selected.contains($0.acpSessionId) }
    selectAllButton.configuration?.image = UIImage(
      systemName: allSelected ? "checkmark.circle.fill" : "circle"
    )
    selectAllButton.configuration?.title = "\(shownSelectable.count)"
    selectAllButton.isEnabled = !shownSelectable.isEmpty && !importing

    let count = selected.count
    importButton.configuration?.showsActivityIndicator = importing
    importButton.configuration?.title = count > 0
      ? String(format: ProjectVisibilitySections.text("importCount"), count)
      : ProjectVisibilitySections.text("import")
    importButton.isEnabled = count > 0 && !importing && !syncing && machineOnline
  }

  private func formatRelativeDate(_ raw: String?) -> String {
    guard let raw, !raw.isEmpty else { return "" }
    let parsed = isoWithFraction.date(from: raw) ?? isoPlain.date(from: raw)
    guard let parsed else { return "" }
    return relativeFormatter.localizedString(for: parsed, relativeTo: Date())
  }

  // MARK: - UITableViewDataSource / Delegate

  func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
    filteredSessions.count
  }

  func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
    let cell = tableView.dequeueReusableCell(withIdentifier: HistorySessionCell.reuseId, for: indexPath) as! HistorySessionCell
    let item = filteredSessions[indexPath.row]
    let canManage = (activeProvider?.canSync ?? false) && !importing
    let isSelected = selectedIds.contains(item.acpSessionId)
    let isResolving = resolvingIds.contains(item.acpSessionId)
    cell.configure(
      item: item,
      timeText: formatRelativeDate(item.updatedAt),
      selected: isSelected,
      canSelect: canManage && item.status == .available,
      resolving: isResolving,
      canResolve: canManage && !syncing && machineOnline && item.importedSessionId != nil
    ) { [weak self] in
      self?.confirmResolveConflict(item)
    }
    return cell
  }

  func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
    tableView.deselectRow(at: indexPath, animated: true)
    let item = filteredSessions[indexPath.row]
    guard let current = activeProvider, current.canSync, !importing, item.status == .available else { return }
    var next = selectedIds
    if next.contains(item.acpSessionId) { next.remove(item.acpSessionId) } else { next.insert(item.acpSessionId) }
    setSelectedIds(next)
    tableView.reloadRows(at: [indexPath], with: .none)
    renderBottomBar()
  }
}

@MainActor
private final class HistorySessionCell: UITableViewCell {
  static let reuseId = "HistorySessionCell"

  private let statusIcon = UIImageView()
  private let titleLabel = UILabel()
  private let timeLabel = UILabel()
  private let reimportButton = UIButton(type: .system)
  private let spinner = UIActivityIndicatorView(style: .medium)
  private var onReimport: (() -> Void)?

  override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
    super.init(style: style, reuseIdentifier: reuseIdentifier)
    backgroundColor = .lodyGround
    selectedBackgroundView = UIView()
    selectedBackgroundView?.backgroundColor = .lodyLine

    statusIcon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 19, weight: .regular)
    statusIcon.contentMode = .scaleAspectFit
    statusIcon.setContentHuggingPriority(.required, for: .horizontal)

    titleLabel.font = .dynamic(of: 15)
    titleLabel.numberOfLines = 2
    titleLabel.lineBreakMode = .byTruncatingTail

    timeLabel.font = .dynamic(of: 12.5)
    timeLabel.textColor = .lodySecondary

    let textStack = UIStackView(arrangedSubviews: [titleLabel, timeLabel])
    textStack.axis = .vertical
    textStack.spacing = 2
    textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    var cfg = UIButton.Configuration.filled()
    cfg.cornerStyle = .capsule
    cfg.image = UIImage(systemName: "arrow.clockwise")
    cfg.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
    cfg.baseForegroundColor = .lodyInk
    cfg.baseBackgroundColor = .tertiarySystemFill
    cfg.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 10, bottom: 6, trailing: 10)
    reimportButton.configuration = cfg
    reimportButton.accessibilityLabel = ProjectVisibilitySections.text("reimport")
    reimportButton.setContentHuggingPriority(.required, for: .horizontal)
    reimportButton.addAction(UIAction { [weak self] _ in self?.onReimport?() }, for: .touchUpInside)

    spinner.hidesWhenStopped = true
    spinner.transform = CGAffineTransform(scaleX: 0.78, y: 0.78)

    let row = UIStackView(arrangedSubviews: [statusIcon, textStack, spinner, reimportButton])
    row.axis = .horizontal
    row.alignment = .center
    row.spacing = 12
    row.translatesAutoresizingMaskIntoConstraints = false
    contentView.addSubview(row)

    NSLayoutConstraint.activate([
      statusIcon.widthAnchor.constraint(equalToConstant: 24),
      row.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
      row.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
      row.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 10),
      row.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -10),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func configure(
    item: RuntimeContract.ProjectHistoryItem,
    timeText: String,
    selected: Bool,
    canSelect: Bool,
    resolving: Bool,
    canResolve: Bool,
    onReimport: @escaping () -> Void
  ) {
    self.onReimport = onReimport
    titleLabel.text = item.title
    timeLabel.text = timeText
    timeLabel.isHidden = timeText.isEmpty

    switch item.status {
    case .available:
      statusIcon.image = UIImage(systemName: selected ? "checkmark.circle.fill" : "circle")
      statusIcon.tintColor = selected ? .lodyInk : .lodyTertiary
      titleLabel.textColor = canSelect ? .lodyInk : .lodySecondary
      reimportButton.isHidden = true
      spinner.stopAnimating()
      selectionStyle = canSelect ? .default : .none
    case .imported:
      statusIcon.image = UIImage(systemName: "checkmark.circle")
      statusIcon.tintColor = .lodyTertiary
      titleLabel.textColor = .lodySecondary
      reimportButton.isHidden = true
      spinner.stopAnimating()
      selectionStyle = .none
    case .syncConflict:
      statusIcon.image = UIImage(systemName: "exclamationmark.triangle")
      statusIcon.tintColor = .lodySecondary
      titleLabel.textColor = .lodyInk
      reimportButton.isHidden = resolving || !canResolve
      if resolving { spinner.startAnimating() } else { spinner.stopAnimating() }
      selectionStyle = .none
    }
  }
}
