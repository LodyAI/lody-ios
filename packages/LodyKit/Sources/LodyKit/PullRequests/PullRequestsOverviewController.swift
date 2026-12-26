import LodyCore
import LodyDesignSystem
import UIKit

@MainActor
final class PullRequestsOverviewController: UIViewController, UICollectionViewDelegate {
  private let store: PullRequestsOverviewStore
  private lazy var sessionActions = SessionActions(source: store.source)

  var inDetailColumn = false

  private var collectionView: UICollectionView!
  private var dataSource: UICollectionViewDiffableDataSource<String, String>!
  private let refreshControl = UIRefreshControl()
  private let filterBar = PullRequestsFilterBar()
  private let errorBanner = PullRequestsErrorBanner()
  private let e2eeGateView = E2EEGateStateView()
  private let search = LodyNavigationSearch()

  private var groupsByKey: [String: PullRequestOverviewGroup] = [:]
  private var itemsByKey: [String: PullRequestOverviewItem] = [:]
  private var previousArchivingKeys: Set<String> = []
  private var lastGroupMode: PullRequestOverviewGroupMode = .repo
  private var observers: [NSObjectProtocol] = []
  private var clockTimer: Timer?
  private var openDetailKeys: Set<String> = []
  private var lastLoadingRemote = false
  private var filterBarHeightConstraint: NSLayoutConstraint?

  private lazy var viewOptionsItem: UIBarButtonItem = {
    let item = UIBarButtonItem(
      image: UIImage(systemName: "line.3.horizontal.decrease"),
      menu: buildViewOptionsMenu()
    )
    item.accessibilityLabel = String(localized: "prs.viewOptions.accessibility", bundle: .lody)
    return item
  }()

  private lazy var refreshItem: UIBarButtonItem = {
    let item = UIBarButtonItem(
      image: UIImage(systemName: "arrow.clockwise"),
      primaryAction: UIAction { [weak self] _ in self?.store.refreshRemote(force: true) }
    )
    item.accessibilityLabel = String(localized: "prs.action.refresh", bundle: .lody)
    return item
  }()

  private lazy var loadingItem: UIBarButtonItem = {
    let spinner = UIActivityIndicatorView(style: .medium)
    spinner.startAnimating()
    return UIBarButtonItem(customView: spinner)
  }()

  init(
    source: SessionSource = .live,
    service: PullRequestsOverviewService = .live
  ) {
    self.store = PullRequestsOverviewStore(source: source, service: service)
    super.init(nibName: nil, bundle: nil)
    title = String(localized: "prs.title", bundle: .lody)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    clockTimer?.invalidate()
    for observer in observers {
      NotificationCenter.default.removeObserver(observer)
    }
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = LodyUIColor.bgBase
    view.accessibilityIdentifier = "pull-requests-overview"

    configureSearch()
    configureCollectionView()
    configureChromeOverlays()

    store.watch(self) { [weak self] in
      self?.render()
    }

    observers.append(NotificationCenter.default.addObserver(
      forName: UIApplication.didBecomeActiveNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.store.refreshRemote(force: false)
      }
    })

    clockTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.render(reconfigure: true)
      }
    }

    render()
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    collectionView.deselectOnReturn(animated: animated, coordinator: transitionCoordinator)
    store.refreshRemote(force: false)
    updateNavigationItems()
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    LodyScrollEdges.bind(collectionView, to: self)
    updateCollectionInsets()
  }

  override func didMove(toParent parent: UIViewController?) {
    super.didMove(toParent: parent)
    if isViewLoaded {
      updateNavigationItems()
    }
  }

  // MARK: - Setup

  private func configureSearch() {
    search.configure(LodyNavigationSearch.Config(
      placeholder: String(localized: "prs.search.placeholder", bundle: .lody),
      placement: "integratedButton",
      hideWhenScrolling: false,
      allowToolbarIntegration: false
    ))
    search.emit = { [weak self] event, text in
      guard let self else { return }
      switch event {
      case "change":
        self.store.filter.query = text
      case "cancel":
        self.store.filter.query = ""
      default:
        break
      }
    }
  }

  private func configureCollectionView() {
    let layout = UICollectionViewCompositionalLayout { [weak self] sectionIndex, environment in
      var config = UICollectionLayoutListConfiguration(appearance: .plain)
      config.showsSeparators = false
      config.backgroundColor = .clear
      let showHeaders = self?.store.groupMode == .repo
      config.headerMode = showHeaders ? .supplementary : .none
      config.headerTopPadding = 0
      let section = NSCollectionLayoutSection.list(using: config, layoutEnvironment: environment)
      if showHeaders {
        section.boundarySupplementaryItems.forEach {
          $0.pinToVisibleBounds = true
          $0.zIndex = 2
        }
      }
      return section
    }
    let layoutConfig = UICollectionViewCompositionalLayoutConfiguration()
    layoutConfig.interSectionSpacing = LodySpacing.sm
    layout.configuration = layoutConfig

    collectionView = UICollectionView(frame: view.bounds, collectionViewLayout: layout)
    collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    collectionView.backgroundColor = .clear
    collectionView.alwaysBounceVertical = true
    collectionView.keyboardDismissMode = .onDrag
    collectionView.accessibilityIdentifier = "pull-requests-list"
    collectionView.delegate = self
    LodyScrollEdges.navigation(collectionView)

    refreshControl.addAction(UIAction { [weak self] _ in
      self?.store.refreshRemote(force: true)
    }, for: .valueChanged)
    collectionView.refreshControl = refreshControl
    view.addSubview(collectionView)

    let cellReg = UICollectionView.CellRegistration<PullRequestOverviewCell, String> { [weak self] cell, _, key in
      guard let self, let item = self.itemsByKey[key] else { return }
      cell.configure(
        item: item,
        showRepoName: self.store.groupMode == .flat,
        nowMs: LodyRelativeTime.now(),
        archiving: self.store.archivingKeys.contains(item.key),
        actions: PullRequestOverviewCell.Actions(
          onOpenSession: { [weak self] sessionId in self?.openSession(sessionId) },
          onShowAllSessions: { [weak self] item in self?.showAllSessions(for: item) },
          onStartConversation: { [weak self] item in self?.startConversation(for: item) },
          onArchiveSessions: { [weak self] item in self?.archiveSessions(for: item) }
        )
      )
    }

    let headerReg = UICollectionView.SupplementaryRegistration<PullRequestOverviewHeaderView>(
      elementKind: UICollectionView.elementKindSectionHeader
    ) { [weak self] header, _, indexPath in
      guard let self,
            let sectionId = self.dataSource.sectionIdentifier(for: indexPath.section),
            let group = self.groupsByKey[sectionId]
      else { return }
      header.configure(group: group)
    }

    dataSource = UICollectionViewDiffableDataSource<String, String>(collectionView: collectionView) { cv, indexPath, key in
      cv.dequeueConfiguredReusableCell(using: cellReg, for: indexPath, item: key)
    }
    dataSource.supplementaryViewProvider = { cv, _, indexPath in
      cv.dequeueConfiguredReusableSupplementary(using: headerReg, for: indexPath)
    }
  }

  private func configureChromeOverlays() {
    filterBar.translatesAutoresizingMaskIntoConstraints = false
    filterBar.onSelectState = { [weak self] state in
      self?.store.filter.state = state
    }
    filterBar.onToggleSettled = { [weak self] in
      guard let self else { return }
      if self.store.filter.attention == .settledUnmerged {
        self.store.filter.attention = .all
      } else {
        self.store.filter.attention = .settledUnmerged
      }
    }
    filterBar.onToggleAttention = { [weak self] in
      guard let self else { return }
      if self.store.filter.attention == .needsAction {
        self.store.filter.attention = .all
      } else {
        self.store.filter.attention = .needsAction
      }
    }
    filterBar.onToggleLinked = { [weak self] in
      self?.store.filter.linkedOnly.toggle()
    }
    filterBar.onSelectRepo = { [weak self] repoKey in
      self?.store.filter.repoKey = repoKey
    }
    view.addSubview(filterBar)

    errorBanner.translatesAutoresizingMaskIntoConstraints = false
    errorBanner.isHidden = true
    errorBanner.onRetry = { [weak self] in
      self?.store.refreshRemote(force: true)
    }
    view.addSubview(errorBanner)

    e2eeGateView.frame = view.bounds
    e2eeGateView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    e2eeGateView.isHidden = true
    view.addSubview(e2eeGateView)

    let heightConstraint = filterBar.heightAnchor.constraint(equalToConstant: PullRequestsFilterBar.height)
    filterBarHeightConstraint = heightConstraint

    NSLayoutConstraint.activate([
      filterBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      filterBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      filterBar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
      heightConstraint,

      errorBanner.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: LodyLayout.screenPaddingX),
      errorBanner.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -LodyLayout.screenPaddingX),
      errorBanner.topAnchor.constraint(equalTo: filterBar.bottomAnchor, constant: LodySpacing.xs),
    ])

    LodyScrollEdges.shape(filterBar, around: collectionView, edge: .top)
  }

  private func updateNavigationItems() {
    let host = parent ?? self
    let titleText = String(localized: "prs.title", bundle: .lody)
    let header = LodyNavigationHeader.of(host.navigationItem)
    if header.title != titleText {
      header.title = titleText
    }
    if header.search !== search {
      header.search = search
    }
    let trailingRefresh = store.loadingRemote ? loadingItem : refreshItem
    let right = [viewOptionsItem, trailingRefresh]
    if header.rightItems != right || lastLoadingRemote != store.loadingRemote {
      lastLoadingRemote = store.loadingRemote
      header.rightItems = right
    }
  }

  private func buildViewOptionsMenu() -> UIMenu {
    let groupElement = UIDeferredMenuElement.uncached { [weak self] completion in
      guard let self else { completion([]); return }
      completion([
        UIAction(
          title: String(localized: "prs.group.repo", bundle: .lody),
          image: UIImage(systemName: "folder"),
          state: self.store.groupMode == .repo ? .on : .off
        ) { [weak self] _ in self?.store.groupMode = .repo },
        UIAction(
          title: String(localized: "prs.group.flat", bundle: .lody),
          image: UIImage(systemName: "list.bullet"),
          state: self.store.groupMode == .flat ? .on : .off
        ) { [weak self] _ in self?.store.groupMode = .flat },
      ])
    }

    let sortElement = UIDeferredMenuElement.uncached { [weak self] completion in
      guard let self else { completion([]); return }
      completion([
        UIAction(
          title: String(localized: "prs.sort.attention", bundle: .lody),
          image: UIImage(systemName: "exclamationmark.circle"),
          state: self.store.sortMode == .attention ? .on : .off
        ) { [weak self] _ in self?.store.sortMode = .attention },
        UIAction(
          title: String(localized: "prs.sort.updated", bundle: .lody),
          image: UIImage(systemName: "clock"),
          state: self.store.sortMode == .updated ? .on : .off
        ) { [weak self] _ in self?.store.sortMode = .updated },
      ])
    }

    let groupMenu = UIMenu(
      title: String(localized: "prs.menu.grouping", bundle: .lody),
      options: [.displayInline, .singleSelection],
      children: [groupElement]
    )
    let sortMenu = UIMenu(
      title: String(localized: "prs.menu.sorting", bundle: .lody),
      options: [.displayInline, .singleSelection],
      children: [sortElement]
    )
    return UIMenu(children: [groupMenu, sortMenu])
  }

  // MARK: - Rendering

  private func render(reconfigure: Bool = false) {
    guard isViewLoaded else { return }
    let state = store.source.state

    if !store.loadingRemote && refreshControl.isRefreshing {
      refreshControl.endRefreshing()
    }
    updateNavigationItems()

    let showE2eeGate: Bool = {
      guard store.source === SessionSource.live,
            !state.workspaceId.isEmpty,
            let workspace = state.workspace,
            workspace.resolvedMode == .e2ee,
            !E2EESessionStore.shared.isUnlocked(state.workspaceId)
      else { return false }
      if let gateState = E2EESessionStore.shared.state(for: state.workspaceId) {
        e2eeGateView.apply(state: gateState)
      } else {
        e2eeGateView.applyUnreported(workspaceId: state.workspaceId, running: state.connected || state.loading)
      }
      e2eeGateView.wireDefaultNavigation(workspaceId: state.workspaceId, from: self)
      return true
    }()

    e2eeGateView.isHidden = !showE2eeGate
    collectionView.isHidden = showE2eeGate
    filterBar.isHidden = showE2eeGate || state.userId.isEmpty

    if showE2eeGate {
      errorBanner.isHidden = true
      let emptySnapshot = NSDiffableDataSourceSnapshot<String, String>()
      dataSource.apply(emptySnapshot, animatingDifferences: false)
      refreshEmptyState(showGate: true)
      return
    }

    filterBar.apply(
      filter: store.filter,
      counts: store.stateCounts,
      repos: store.repoOptions
    )

    if let err = store.remoteError, !store.mergedItems.isEmpty {
      errorBanner.configure(message: err)
      errorBanner.isHidden = false
    } else {
      errorBanner.isHidden = true
    }

    updateCollectionInsets()

    let previousItems = itemsByKey
    let oldArchiving = previousArchivingKeys
    previousArchivingKeys = store.archivingKeys
    let groupModeChanged = lastGroupMode != store.groupMode
    lastGroupMode = store.groupMode
    var nextGroups: [String: PullRequestOverviewGroup] = [:]
    var nextItems: [String: PullRequestOverviewItem] = [:]
    var snapshot = NSDiffableDataSourceSnapshot<String, String>()

    for group in store.groups {
      nextGroups[group.repoKey] = group
      snapshot.appendSections([group.repoKey])
      var ids: [String] = []
      for item in group.items {
        nextItems[item.key] = item
        ids.append(item.key)
      }
      snapshot.appendItems(ids, toSection: group.repoKey)
    }

    groupsByKey = nextGroups
    itemsByKey = nextItems

    let changedIds = snapshot.itemIdentifiers.filter { key in
      guard let before = previousItems[key] else { return false }
      if reconfigure || groupModeChanged { return true }
      return before != nextItems[key] || (oldArchiving.contains(key) != store.archivingKeys.contains(key))
    }
    snapshot.reconfigureItems(changedIds)

    dataSource.apply(snapshot, animatingDifferences: view.window != nil && !UIAccessibility.isReduceMotionEnabled)
    refreshEmptyState(showGate: false)
  }

  private func updateCollectionInsets() {
    let filterVisible = !filterBar.isHidden
    let bannerVisible = !errorBanner.isHidden
    var topInset: CGFloat = filterVisible ? PullRequestsFilterBar.height : 0
    if bannerVisible {
      let bannerHeight = errorBanner.systemLayoutSizeFitting(
        CGSize(width: max(200, view.bounds.width - LodyLayout.screenPaddingX * 2), height: UIView.layoutFittingCompressedSize.height),
        withHorizontalFittingPriority: .required,
        verticalFittingPriority: .fittingSizeLevel
      ).height
      topInset += bannerHeight + LodySpacing.sm
    }
    if abs(collectionView.contentInset.top - topInset) > 0.5 {
      collectionView.contentInset.top = topInset
      collectionView.verticalScrollIndicatorInsets.top = topInset
    }
  }

  private func refreshEmptyState(showGate: Bool) {
    if showGate {
      if #available(iOS 17.0, *) {
        contentUnavailableConfiguration = nil
      } else {
        lodyContentUnavailable = nil
      }
      return
    }
    let config = buildEmptyState()
    if #available(iOS 17.0, *) {
      contentUnavailableConfiguration = config?.system()
    } else {
      lodyContentUnavailable = config
    }
  }

  private func buildEmptyState() -> LodyEmptyConfiguration? {
    let state = store.source.state
    guard !state.userId.isEmpty else { return nil }
    guard store.filteredItems.isEmpty else { return nil }

    if store.mergedItems.isEmpty && store.loadingRemote {
      var loading = LodyEmptyConfiguration()
      loading.loading = true
      loading.text = String(localized: "prs.state.loading", bundle: .lody)
      return loading
    }

    if store.mergedItems.isEmpty, let err = store.remoteError {
      var failure = LodyEmptyConfiguration()
      failure.image = UIImage(systemName: "exclamationmark.triangle")
      failure.text = err
      failure.button = .bordered()
      failure.button.title = String(localized: "common.retry", bundle: .lody)
      failure.buttonAction = { [weak self] in self?.store.refreshRemote(force: true) }
      return failure
    }

    let hasActiveFilters = store.filter.state != .all
      || store.filter.repoKey != "all"
      || store.filter.attention != .all
      || store.filter.linkedOnly
      || !store.filter.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

    if !store.mergedItems.isEmpty && hasActiveFilters {
      var filtered = LodyEmptyConfiguration()
      filtered.image = UIImage(systemName: "line.3.horizontal.decrease.circle")
      filtered.text = String(localized: "prs.empty.filteredTitle", bundle: .lody)
      filtered.secondaryText = String(localized: "prs.empty.filteredBody", bundle: .lody)
      filtered.button = .bordered()
      filtered.button.title = String(localized: "prs.action.resetFilters", bundle: .lody)
      filtered.buttonAction = { [weak self] in
        guard let self else { return }
        self.store.filter = PullRequestOverviewFilter(state: .all)
      }
      return filtered
    }

    var empty = LodyEmptyConfiguration()
    empty.image = LodyIcon.pullRequest.uiImage
    empty.text = String(localized: "prs.empty.title", bundle: .lody)
    empty.secondaryText = String(localized: "prs.empty.body", bundle: .lody)
    return empty
  }

  // MARK: - Actions

  private func canOpenNativePullRequestDetail(_ item: PullRequestOverviewItem) -> Bool {
    guard item.provider == .github else { return false }
    let mode = store.source.state.workspace?.resolvedMode ?? .unknown
    guard mode == .plaintext else { return false }
    return store.hostedRepoKeys.contains(item.repoKey)
  }

  private func openPullRequest(_ item: PullRequestOverviewItem) {
    if canOpenNativePullRequestDetail(item) {
      let state = store.source.state
      let detailKey = "\(item.repoFullName.lowercased())#\(item.number)"
      guard openDetailKeys.insert(detailKey).inserted else { return }
      let scope = SettingsActor.live(["workspaceId": state.workspaceId, "userId": state.userId])
      let prStore = PullRequestStore(
        repository: item.repoFullName,
        number: item.number,
        scope: scope,
        service: .live(workspaceId: state.workspaceId, repository: item.repoFullName, number: item.number)
      )
      let page = PullRequestController(store: prStore)
      LodyShell.shared.presentDetail(page, title: "PR #\(item.number)", from: self) { [weak self] in
        self?.openDetailKeys.remove(detailKey)
      }
      return
    }
    openInBrowser(item)
  }

  private func openInBrowser(_ item: PullRequestOverviewItem) {
    guard let url = PullRequestsOverviewModel.safeHttpURL(item.url) else { return }
    UIApplication.shared.open(url)
  }

  private func openSession(_ sessionId: String) {
    sessionActions.open(sessionId, from: self)
  }

  private func showAllSessions(for item: PullRequestOverviewItem) {
    let sheet = UIAlertController(
      title: String.localizedStringWithFormat(
        String(localized: "prs.sessions.sheetTitle", bundle: .lody),
        item.formattedNumber
      ),
      message: item.title,
      preferredStyle: .actionSheet
    )
    for linked in item.linkedSessions {
      let label: String
      if linked.isArchived {
        label = "\(linked.title) (\(String(localized: "session.state.archived", bundle: .lody)))"
      } else {
        label = linked.title
      }
      sheet.addAction(UIAlertAction(title: label, style: .default) { [weak self] _ in
        self?.openSession(linked.sessionId)
      })
    }
    sheet.addAction(UIAlertAction(title: String(localized: "common.cancel", bundle: .lody), style: .cancel))
    if let popover = sheet.popoverPresentationController {
      popover.sourceView = view
      popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
    }
    present(sheet, animated: true)
  }

  private func startConversation(for item: PullRequestOverviewItem) {
    let state = store.source.state
    guard !state.workspaceId.isEmpty else { return }
    do {
      try SessionNavigation.openCreate(Self.createRequest(for: item, in: state))
    } catch {
      LodyToastOverlay.shared.show(message: String(localized: "session.toast.openFailed", bundle: .lody), kind: .error)
    }
  }

  static func createRequest(for item: PullRequestOverviewItem, in state: SessionListState) -> CreateNavigationRequest {
    let target = PullRequestsOverviewModel.resolveCreateTarget(
      for: item,
      catalog: state.catalog,
      onlineMachineIds: Set(state.presence.onlineMachineIds),
      allowHostedGitHub: state.workspace?.resolvedMode == .plaintext
    )
    // A PR suggests a repository. Passing a fixed projectId would lock both pickers.
    return CreateNavigationRequest(
      workspaceId: state.workspaceId,
      userId: state.userId,
      context: CreateNavigationRequest.pullRequestContext,
      initialText: item.url,
      initialSelection: target.projectId.map {
        ShareSelectionSnapshot(machineId: target.machineId, projectId: $0, context: target.context)
      }
    )
  }

  private func archiveSessions(for item: PullRequestOverviewItem) {
    Task { [weak self] in
      guard let self else { return }
      let ok = await self.store.archiveActiveSessions(for: item)
      let key = ok ? "prs.toast.archived" : "prs.toast.archiveFailed"
      LodyToastOverlay.shared.show(
        message: String(localized: String.LocalizationValue(key), bundle: .lody),
        kind: ok ? .neutral : .error
      )
    }
  }

  // MARK: - UICollectionViewDelegate

  func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
    collectionView.deselectItem(at: indexPath, animated: true)
    guard let key = dataSource.itemIdentifier(for: indexPath),
          let item = itemsByKey[key]
    else { return }
    openPullRequest(item)
  }

  func collectionView(
    _ collectionView: UICollectionView,
    contextMenuConfigurationForItemsAt indexPaths: [IndexPath],
    point: CGPoint
  ) -> UIContextMenuConfiguration? {
    guard let indexPath = indexPaths.first,
          let key = dataSource.itemIdentifier(for: indexPath),
          let item = itemsByKey[key]
    else { return nil }

    return UIContextMenuConfiguration(identifier: key as NSString, previewProvider: nil) { [weak self] _ in
      guard let self else { return nil }
      var actions: [UIMenuElement] = []
      if self.canOpenNativePullRequestDetail(item) {
        actions.append(UIAction(
          title: String(localized: "prs.context.openDetails", bundle: .lody),
          image: UIImage(systemName: "doc.text.magnifyingglass")
        ) { [weak self] _ in self?.openPullRequest(item) })
      }
      actions.append(UIAction(
        title: String(localized: "prs.context.openInBrowser", bundle: .lody),
        image: UIImage(systemName: "safari")
      ) { [weak self] _ in self?.openInBrowser(item) })
      actions.append(UIAction(
        title: String(localized: "prs.context.copyLink", bundle: .lody),
        image: UIImage(systemName: "link")
      ) { _ in
        UIPasteboard.general.string = item.url
        LodyToastOverlay.shared.show(message: String(localized: "prs.toast.copiedLink", bundle: .lody), kind: .neutral)
      })
      if let branch = item.headRefName, !branch.isEmpty {
        actions.append(UIAction(
          title: String(localized: "prs.context.copyBranch", bundle: .lody),
          image: UIImage(systemName: "arrow.triangle.branch")
        ) { _ in
          UIPasteboard.general.string = branch
          LodyToastOverlay.shared.show(message: String(localized: "prs.toast.copiedBranch", bundle: .lody), kind: .neutral)
        })
      }
      actions.append(UIAction(
        title: String(localized: "prs.action.startConversation", bundle: .lody),
        image: UIImage(systemName: "plus.bubble")
      ) { [weak self] _ in self?.startConversation(for: item) })

      if item.mergedWithActiveSessions {
        actions.append(UIAction(
          title: String(localized: "prs.action.archiveChats", bundle: .lody),
          image: UIImage(systemName: "archivebox")
        ) { [weak self] _ in self?.archiveSessions(for: item) })
      }
      return UIMenu(children: actions)
    }
  }
}

// MARK: - Filter Bar

@MainActor
private final class PullRequestsFilterBar: UIView {
  static let height: CGFloat = 46

  var onSelectState: ((PullRequestOverviewStateFilter) -> Void)?
  var onToggleSettled: (() -> Void)?
  var onToggleAttention: (() -> Void)?
  var onToggleLinked: (() -> Void)?
  var onSelectRepo: ((String) -> Void)?

  private let scroll = UIScrollView()
  private let stack = UIStackView()

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .clear

    scroll.showsHorizontalScrollIndicator = false
    scroll.alwaysBounceHorizontal = true
    scroll.contentInset = UIEdgeInsets(top: 0, left: LodyLayout.listEdgeX, bottom: 0, right: LodyLayout.listEdgeX)
    scroll.translatesAutoresizingMaskIntoConstraints = false
    addSubview(scroll)

    stack.axis = .horizontal
    stack.alignment = .center
    stack.spacing = LodySpacing.sm
    stack.translatesAutoresizingMaskIntoConstraints = false
    scroll.addSubview(stack)

    NSLayoutConstraint.activate([
      scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
      scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
      scroll.topAnchor.constraint(equalTo: topAnchor),
      scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
      stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
      stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
      stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
      stack.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func apply(
    filter: PullRequestOverviewFilter,
    counts: (open: Int, merged: Int, closed: Int, all: Int, settledUnmerged: Int, needsAttention: Int),
    repos: [PullRequestOverviewRepoOption]
  ) {
    for sub in stack.arrangedSubviews {
      stack.removeArrangedSubview(sub)
      sub.removeFromSuperview()
    }

    let stateEntries: [(PullRequestOverviewStateFilter, String, Int)] = [
      (.open, String(localized: "prs.state.open", bundle: .lody), counts.open),
      (.merged, String(localized: "prs.state.merged", bundle: .lody), counts.merged),
      (.closed, String(localized: "prs.state.closed", bundle: .lody), counts.closed),
      (.all, String(localized: "prs.state.all", bundle: .lody), counts.all),
    ]
    for (stateFilter, label, count) in stateEntries {
      let title = count > 0 ? "\(label) \(count)" : label
      let active = filter.state == stateFilter
      stack.addArrangedSubview(makeChip(
        title: title,
        active: active,
        tone: .accent
      ) { [weak self] in
        self?.onSelectState?(stateFilter)
      })
    }

    let settledLabel = String(localized: "prs.filter.settledUnmerged", bundle: .lody)
    let settledTitle = counts.settledUnmerged > 0 ? "\(settledLabel) \(counts.settledUnmerged)" : settledLabel
    stack.addArrangedSubview(makeChip(
      title: settledTitle,
      active: filter.attention == .settledUnmerged,
      tone: .warning
    ) { [weak self] in
      self?.onToggleSettled?()
    })

    let attentionLabel = String(localized: "prs.filter.needsAttention", bundle: .lody)
    let attentionTitle = counts.needsAttention > 0 ? "\(attentionLabel) \(counts.needsAttention)" : attentionLabel
    stack.addArrangedSubview(makeChip(
      title: attentionTitle,
      active: filter.attention == .needsAction,
      tone: .warning
    ) { [weak self] in
      self?.onToggleAttention?()
    })

    stack.addArrangedSubview(makeChip(
      title: String(localized: "prs.filter.linkedOnly", bundle: .lody),
      active: filter.linkedOnly,
      tone: .accent
    ) { [weak self] in
      self?.onToggleLinked?()
    })

    if repos.count > 1 || filter.repoKey != "all" {
      stack.addArrangedSubview(makeRepoMenuChip(repos: repos, selectedRepoKey: filter.repoKey))
    }
  }

  private enum ChipTone { case accent, warning }

  private func makeChip(title: String, active: Bool, tone: ChipTone, action: @escaping () -> Void) -> UIButton {
    var config = UIButton.Configuration.filled()
    if active {
      if tone == .warning {
        config.baseBackgroundColor = LodyUIColor.warningSubtle
        config.baseForegroundColor = LodyUIColor.warningOnSubtle
      } else {
        config.baseBackgroundColor = LodyUIColor.accentSubtle
        config.baseForegroundColor = LodyUIColor.accentFg
      }
    } else {
      config.baseBackgroundColor = LodyUIColor.fillSecondary
      config.baseForegroundColor = LodyUIColor.textSecondary
    }
    config.cornerStyle = .capsule
    config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 11, bottom: 6, trailing: 11)
    config.title = title
    config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
      var out = incoming
      out.font = LodyTextStyle.label.uiFont
      return out
    }
    let button = UIButton(configuration: config)
    button.addAction(UIAction { _ in action() }, for: .primaryActionTriggered)
    return button
  }

  private func makeRepoMenuChip(repos: [PullRequestOverviewRepoOption], selectedRepoKey: String) -> UIButton {
    let selectedRepo = repos.first { $0.repoKey == selectedRepoKey }
    let label: String
    if let selectedRepo {
      label = selectedRepo.repoFullName.split(separator: "/").last.map(String.init) ?? selectedRepo.repoFullName
    } else {
      label = String(localized: "prs.filter.allRepos", bundle: .lody)
    }

    var config = UIButton.Configuration.filled()
    if selectedRepo != nil {
      config.baseBackgroundColor = LodyUIColor.accentSubtle
      config.baseForegroundColor = LodyUIColor.accentFg
    } else {
      config.baseBackgroundColor = LodyUIColor.fillSecondary
      config.baseForegroundColor = LodyUIColor.textSecondary
    }
    config.cornerStyle = .capsule
    config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 11, bottom: 6, trailing: 10)
    config.imagePlacement = .trailing
    config.imagePadding = 4
    let chevron = UIImage(systemName: "chevron.down", withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .semibold))
    config.image = chevron
    config.title = label
    config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
      var out = incoming
      out.font = LodyTextStyle.label.uiFont
      return out
    }

    var actions: [UIAction] = [
      UIAction(
        title: String(localized: "prs.filter.allRepos", bundle: .lody),
        state: selectedRepoKey == "all" ? .on : .off
      ) { [weak self] _ in self?.onSelectRepo?("all") },
    ]
    for repo in repos {
      let subtitle = repo.openCount > 0
        ? String.localizedStringWithFormat(String(localized: "prs.repo.openCount", bundle: .lody), repo.openCount)
        : nil
      let action = UIAction(
        title: repo.repoFullName,
        subtitle: subtitle,
        state: repo.repoKey == selectedRepoKey ? .on : .off
      ) { [weak self] _ in self?.onSelectRepo?(repo.repoKey) }
      actions.append(action)
    }

    let button = UIButton(configuration: config)
    button.menu = UIMenu(children: actions)
    button.showsMenuAsPrimaryAction = true
    return button
  }
}

// MARK: - Soft Non-Blocking Error Banner

@MainActor
private final class PullRequestsErrorBanner: UIView {
  var onRetry: (() -> Void)?

  private let iconView = UIImageView()
  private let label = UILabel()
  private let retryButton = UIButton(type: .system)

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = LodyUIColor.warningSubtle
    layer.cornerRadius = LodyRadius.md
    layer.cornerCurve = .continuous

    iconView.image = UIImage(systemName: "exclamationmark.triangle.fill")
    iconView.tintColor = LodyUIColor.warningOnSubtle
    iconView.contentMode = .scaleAspectFit
    iconView.setContentHuggingPriority(.required, for: .horizontal)

    label.font = LodyTextStyle.footnote.uiFont
    label.textColor = LodyUIColor.warningOnSubtle
    label.numberOfLines = 2
    label.adjustsFontForContentSizeCategory = true
    label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    var btnConfig = UIButton.Configuration.plain()
    btnConfig.title = String(localized: "common.retry", bundle: .lody)
    btnConfig.baseForegroundColor = LodyUIColor.warningOnSubtle
    btnConfig.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 6, bottom: 4, trailing: 6)
    btnConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
      var out = incoming
      out.font = LodyTextStyle.label.uiFont
      return out
    }
    retryButton.configuration = btnConfig
    retryButton.setContentHuggingPriority(.required, for: .horizontal)
    retryButton.addAction(UIAction { [weak self] _ in self?.onRetry?() }, for: .primaryActionTriggered)

    let row = UIStackView(arrangedSubviews: [iconView, label, retryButton])
    row.axis = .horizontal
    row.alignment = .center
    row.spacing = LodySpacing.sm
    row.translatesAutoresizingMaskIntoConstraints = false
    addSubview(row)

    NSLayoutConstraint.activate([
      iconView.widthAnchor.constraint(equalToConstant: 16),
      iconView.heightAnchor.constraint(equalToConstant: 16),
      row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: LodySpacing.md),
      row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -LodySpacing.sm),
      row.topAnchor.constraint(equalTo: topAnchor, constant: LodySpacing.sm),
      row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -LodySpacing.sm),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func configure(message: String) {
    label.text = message
  }
}
