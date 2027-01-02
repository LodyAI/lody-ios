import LodyCore
import LodyDesignSystem
import UIKit

@MainActor
final class HomeController: UIViewController, UISplitViewControllerDelegate, UIPopoverPresentationControllerDelegate {
  static weak var current: HomeController?
  let source: SessionSource
  private let split = UISplitViewController(style: .doubleColumn)
  private let primary = UINavigationController()
  private let compactChats = UINavigationController()
  private let secondary = UINavigationController()
  private lazy var detailHost = PinnedTodaySplitController(mainNavigation: secondary)
  private lazy var detailColumn = PinnedTodayColumnNavigation(host: detailHost)
  private let inspector = UINavigationController()
  private let inbox: InboxController
  var firstRun: FirstRunConnectFlow? { inbox.firstRun }
  /// iPhone tabs: each root page is built on first use and kept, so lists keep their scroll and state.
  private var selectedTab: HomeTab = .chats
  private var tabPages: [HomeTab: LodyPageController] = [:]
  private weak var today: TodayTabController?
  private weak var schedules: SchedulesController?
  private weak var pullRequests: PullRequestsOverviewController?
  private var todayPinned = TodayPinnedPreferences.loadPinned()
  private let tabsHost = HomeTabsController()
  private let compactNavigation = HomeCompactNavigation()
  private var tabNavigations: [HomeTab: UINavigationController] = [:]
  private var compactTabsInstalled = false
  private var updatingTabContainer = false
  /// The conversation on top of the detail column.
  private var session: SessionController?
  /// The conversation under `session` while a Side Chat or related conversation is open over it.
  private var covered: SessionController?
  private weak var coveringPage: LodyPageController?
  private var scope = ""
  private var observers: [NSObjectProtocol] = []
  private var panelOpen = false
  private var layoutKey = ""
  private let parking = UIViewController()
  private lazy var foldHost = LodyFoldHost.make { [weak self] in self?.view.setNeedsLayout() }
  private var folded = false
  private var bookPosture = false
  private var foldPanes: [UIViewController] = []
  private var inspectorSheet: UIViewController?
  private var inspectorInSheet: Bool { inspectorSheet != nil }
  private var adaptingInspector = false
  private var updatingLayout = false
  private var listInPopover = false
  private var presentationRetry: Timer?
  private lazy var bookSidebarItem: UIBarButtonItem = {
    let item = UIBarButtonItem(image: UIImage(systemName: "sidebar.left"), primaryAction: UIAction { [weak self] _ in self?.showBookList() })
    item.accessibilityLabel = String(localized: "tabs.sessions", bundle: .lody)
    return item
  }()
  private lazy var sidebarItem = UIBarButtonItem(
    image: UIImage(systemName: "sidebar.left"), primaryAction: UIAction { [weak self] _ in self?.toggleSidebar() }
  )
  private var detailDetents: [Double] = [0.6, 1]
  private var layout: LodyHomeLayout {
    LodyHomeLayout(size: view.bounds.size, regular: traitCollection.horizontalSizeClass == .regular, book: bookPosture)
  }
  private var wide: Bool { layout.sideBySide }
  private var interactivelyResizing: Bool {
    guard #available(iOS 26.0, *) else { return false }
    return viewIfLoaded?.window?.windowScene?.effectiveGeometry.isInteractivelyResizing == true
  }
  /// The inspector column is iOS 26 only; earlier systems open panels as pages or sheets, as on iPhone.
  private var splitColumns: [(UIViewController, UISplitViewController.Column)] {
    guard #available(iOS 26.0, *) else { return [(primary, .primary), (detailColumn, .secondary)] }
    return [(primary, .primary), (detailColumn, .secondary), (inspector, .inspector)]
  }
  var isShowingPinnedToday: Bool { detailHost.isShowingTodayColumn }
  func isPinnedTodayNavigation(_ navigation: UINavigationController?) -> Bool {
    navigation === detailHost.todayNavigation && detailHost.isShowingTodayColumn
  }
  private func setInspectorColumn(_ controller: UIViewController?) {
    if #available(iOS 26.0, *) { split.setViewController(controller, for: .inspector) }
  }
  private func showInspector(_ visible: Bool) {
    guard #available(iOS 26.0, *), split.isShowing(.inspector) != visible else { return }
    if visible { split.show(.inspector) } else { split.hide(.inspector) }
  }

  func geometryChanged(in scene: UIWindowScene) {
    guard viewIfLoaded?.window?.windowScene === scene else { return }
    invalidateLayout()
  }

  init(source: SessionSource = .live, pairingService: ((SessionListState) -> MachinePairingService?)? = nil) {
    self.source = source; inbox = InboxController(source: source, pairingService: pairingService)
    super.init(nibName: nil, bundle: nil)
  }
  required init?(coder: NSCoder) { fatalError() }
  isolated deinit {
    presentationRetry?.invalidate()
    observers.forEach(NotificationCenter.default.removeObserver)
  }

  private var activeChildForBarAppearance: UIViewController? {
    if folded { return foldHost?.controller }
    if compactTabsInstalled { return compactNavigation }
    return split
  }

  override var childForStatusBarStyle: UIViewController? { activeChildForBarAppearance }
  override var childForStatusBarHidden: UIViewController? { activeChildForBarAppearance }

  #if compiler(>=6.4)
  @available(iOS 27.1, *)
  override var childForPreferredVerticalBarBehavior: UIViewController? { activeChildForBarAppearance }
  #endif

  override func viewDidLoad() {
    super.viewDidLoad()
    Self.current = self
    view.accessibilityIdentifier = "home"
    view.backgroundColor = .lodyBackground
    split.delegate = self
    split.primaryBackgroundStyle = .none
    split.preferredDisplayMode = .oneBesideSecondary
    split.showsSecondaryOnlyButton = true
    split.displayModeButtonVisibility = .never
    split.preferredPrimaryColumnWidth = 320
    if #available(iOS 26.0, *) {
      split.preferredInspectorColumnWidthFraction = 0.45
      split.maximumInspectorColumnWidth = .greatestFiniteMagnitude
    }
    primary.setViewControllers([tabPage(.chats)], animated: false)
    secondary.setViewControllers([DetailPlaceholderController()], animated: false)
    primary.view.accessibilityIdentifier = "ipad-panel"
    secondary.view.accessibilityIdentifier = "ipad-detail"
    inspector.view.accessibilityIdentifier = "ipad-inspector"
    detailHost.onColumnVisibilityChanged = { [weak self] _ in
      self?.pinnedTodayVisibilityChanged()
    }
    for controller in [primary, secondary, inspector] { LodyShell.shared.configureNavigation(controller) }
    for (controller, column) in splitColumns { split.setViewController(controller, for: column) }
    configureTabs()
    adopt(split)
    addChild(parking); parking.view.isHidden = true; view.addSubview(parking.view); parking.didMove(toParent: self)
    LodyFoldHost.observeHinge(on: view) { [weak self] book in
      guard let self, self.bookPosture != book else { return }
      self.bookPosture = book
      self.layoutColumns()
    }
    observers = source.changes.map { name in
      NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated {
          self?.scopeChanged()
          self?.inbox.firstRun?.update()
        }
      }
    }
    observers.append(NotificationCenter.default.addObserver(forName: .lodyPageDidClose, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.settleCoveredSession()
        self?.invalidateLayout()
      }
      // The closing page is still leaving; present once it has gone.
      DispatchQueue.main.async { self?.inbox.firstRun?.update() }
    })
    inbox.firstRun = FirstRunConnectFlow(source: source, home: self, chats: inbox)
    scopeChanged()
  }
  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    invalidateLayout()
    _ = reconcileCollapsedDetail(animated: false)
    inbox.firstRun?.update()
  }
  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    // A size transition can finish while the resize handle is still held. Keep
    // container ownership stable until the scene reports the end of the gesture.
    guard !interactivelyResizing, !updatingTabContainer, !updatingLayout else { return }
    if #available(iOS 17.0, *) {
      primary.traitOverrides.horizontalSizeClass = traitCollection.horizontalSizeClass
    } else {
      split.setOverrideTraitCollection(
        UITraitCollection(horizontalSizeClass: traitCollection.horizontalSizeClass),
        forChild: primary)
    }
    (folded ? foldHost?.controller : split)?.view.frame = view.bounds
    view.accessibilityIdentifier = traitCollection.horizontalSizeClass == .regular ? "ipad-home" : "home"
    // Tabs exist only on compact width; a wide layout keeps Chats in the list column and shows
    // Schedules in the detail column.
    if traitCollection.horizontalSizeClass == .regular, selectedTab == .settings { selectTab(.chats) }
    updateTabContainer()
    layoutColumns()
  }
  private func scopeChanged() {
    let next = source.state
    updateTabsWorkspaceHeader(from: next)
    guard next.key != scope else {
      if let session, !next.loading {
        let coveredGone = covered.map { !$0.retainsSession(in: next) } ?? false
        if !session.retainsSession(in: next) {
          if covered == nil || coveredGone { clearSession() } else { uncoverSession(animated: false) }
        } else if coveredGone, let coveringPage {
          covered = nil
          self.coveringPage = nil
          secondary.setViewControllers([coveringPage], animated: false)
        }
      }
      return
    }
    scope = next.key
    reset()
  }

  private func updateTabsWorkspaceHeader(from state: SessionListState) {
    let selected = state.workspaces.first(where: { $0.id == state.workspaceId })
    let name = selected?.name ?? String(localized: "common.workspace", bundle: .lody)
    tabsHost.workspaceHeader = HomeMenuWorkspace(name: name, image: selected?.image ?? "")
  }
  func reset() {
    for navigation in Set(tabNavigations.values).union([primary]) { navigation.popToRootViewController(animated: false) }
    detailHost.popTodayToRoot(animated: false)
    if compactTabsInstalled {
      compactNavigation.popToRootViewController(animated: false)
      compactNavigation.view.layoutIfNeeded()
    }
    let detail = detailDestination
    clearSession()
    if let detail { showInDetail(detail) }
  }
  /// Clear only the initiating conversation when Archive optimistically returns to Home.
  func returnToList(from controller: SessionController) {
    guard session === controller, !panelOpen else { return }
    if covered != nil { uncoverSession(animated: true) } else { clearSession() }
  }
  private enum CollapsedDetailClear {
    case idle
    case deferred
  }

  private var pendingCollapsedClear = false
  private var collapsedClearRetries = 0
  private var primaryHost: UINavigationController { compactTabsInstalled ? compactNavigation : primary }
  private var isDetailIdle: Bool { session == nil && !panelOpen && detailDestination == nil }

  private var hasPresentedModal: Bool {
    [self, compactNavigation, detailColumn, secondary].contains { $0.presentedViewController != nil }
  }

  private func isSplitSecondary(_ controller: UIViewController) -> Bool {
    controller === detailColumn || controller === detailHost || controller === secondary
  }

  private func isSplitDetail(_ controller: UIViewController) -> Bool {
    isSplitSecondary(controller) || controller === inspector
  }

  private func installPlaceholderIfNeeded() {
    if !(secondary.viewControllers.count == 1 && secondary.viewControllers.first is DetailPlaceholderController) {
      secondary.setViewControllers([DetailPlaceholderController()], animated: false)
    }
    if compactTabsInstalled, split.isCollapsed,
       let top = compactNavigation.topViewController, isSplitSecondary(top) {
      compactNavigation.syncBarVisibility(for: top, animated: false)
      PageHeaderPopGestureDelegate.install(on: compactNavigation)
    }
  }

  private func clearSession() {
    let hadPanel = panelOpen
    leaveDetailDestination()
    session = nil
    covered = nil
    // Clear inspector state before layoutColumns() runs split.hide(.inspector),
    // which otherwise transitions back to detailColumn and drops the pop to primary.
    if hadPanel { resetInspectorState() }
    let canAnimate = compactTabsInstalled && !hadPanel && viewIfLoaded?.window != nil && !hasPresentedModal
    if reconcileCollapsedDetail(animated: canAnimate) == .idle {
      installPlaceholderIfNeeded()
    }
    updateBookSidebar()
    markListSelection()
    layoutColumns()
  }

  /// Ensures collapsed (compact) Home never rests on `.secondary` once no session, panel, or
  /// regular detail destination is active. Returns `.deferred` when installing the placeholder
  /// must wait for an in-flight navigation transition to finish.
  @discardableResult
  private func reconcileCollapsedDetail(animated: Bool) -> CollapsedDetailClear {
    guard split.isCollapsed, !folded, isDetailIdle, !updatingTabContainer else { return .idle }
    let host = primaryHost
    let detailInWindow = detailColumn.viewIfLoaded?.window != nil || detailHost.viewIfLoaded?.window != nil

    if let index = host.viewControllers.firstIndex(where: isSplitDetail), index > 0 {
      // Pop directly without pre-checking `host.transitionCoordinator`: UIKit inherits an
      // ancestor's coordinator (e.g. a presented sheet), which would falsely block popping.
      host.popToViewController(host.viewControllers[index - 1], animated: animated)
      let stillShowingDetail = host.viewControllers.contains(where: isSplitDetail)
      if stillShowingDetail || (animated && host.transitionCoordinator != nil) {
        scheduleCollapsedClear(on: host, retryOnFailure: stillShowingDetail)
        return .deferred
      }
      collapsedClearRetries = 0
      if !animated { host.view.layoutIfNeeded() }
      return .idle
    }

    // Detail is out of the stack (mid-animated-pop or interactive swipe-back) while still on
    // screen: never issue a second `split.show(.primary)` mid-transition; wait for settlement.
    if detailInWindow {
      if host.transitionCoordinator != nil {
        scheduleCollapsedClear(on: host, retryOnFailure: true)
        return .deferred
      }
      split.show(.primary)
    }
    collapsedClearRetries = 0
    return .idle
  }

  private func scheduleCollapsedClear(on host: UINavigationController, retryOnFailure: Bool) {
    guard !pendingCollapsedClear else { return }
    pendingCollapsedClear = true
    let finish: @MainActor (Bool) -> Void = { [weak self] cancelled in
      guard let self else { return }
      self.pendingCollapsedClear = false
      // When an interactive pop is cancelled, UIKit may restore `viewControllers` right after
      // the coordinator completion block; re-check one main-queue turn later.
      if cancelled {
        DispatchQueue.main.async { [weak self] in self?.settleCollapsedClear() }
      } else {
        self.settleCollapsedClear()
      }
    }
    if let coordinator = host.transitionCoordinator,
       coordinator.animate(alongsideTransition: nil, completion: { context in finish(context.isCancelled) }) {
      return
    }
    guard retryOnFailure, collapsedClearRetries < 3 else {
      pendingCollapsedClear = false
      return
    }
    collapsedClearRetries += 1
    DispatchQueue.main.async { finish(false) }
  }

  private func settleCollapsedClear() {
    guard isDetailIdle else {
      collapsedClearRetries = 0
      return
    }
    if reconcileCollapsedDetail(animated: false) == .idle {
      installPlaceholderIfNeeded()
    }
  }

  func isShowingSession(_ id: String) -> Bool {
    guard session?.sessionId == id, detailDestination == nil, !listInPopover, !panelOpen,
          secondary.viewControllers.count == (covered == nil ? 1 : 2) else { return false }
    if split.isCollapsed {
      return primaryHost.topViewController.map(isSplitSecondary) == true
    }
    return true
  }

  private func showSecondaryColumn() {
    if split.isCollapsed, !primaryHost.viewControllers.contains(where: isSplitSecondary) {
      // Resync UISplitViewController if primaryHost was popped directly behind a modal or
      // inspector; otherwise UIKit can treat `.secondary` as already shown and drop the push.
      UIView.performWithoutAnimation { split.show(.primary) }
    }
    split.show(.secondary)
  }

  private func revealSession(_ next: SessionController? = nil) {
    collapsedClearRetries = 0
    if let next {
      session = next
      covered = nil
      secondary.setViewControllers([page(next, title: "")], animated: false)
      updateBookSidebar()
    }
    markListSelection()
    layoutColumns()
    if !folded, !panelOpen, session != nil { showSecondaryColumn() }
  }

  func openSession(_ id: String, query: String = "", choice: ModelChoice? = nil) {
    guard source.state.catalog.session(id) != nil else { return }
    if listInPopover {
      dismissBookList { [weak self] in self?.openSession(id, query: query, choice: choice) }
      return
    }
    leaveDetailDestination()
    if session?.sessionId != id {
      closePanel()
      if covered?.sessionId == id, query.isEmpty, choice == nil { return uncoverSession(animated: true) }
      let next = SessionController(sessionId: id, findQuery: query, choice: choice, source: source)
      revealSession(next)
      coverOwner(of: next)
    } else {
      if !query.isEmpty { session?.find(query: query, keyboard: false) }
      revealSession()
    }
  }
  /// Opens `id` over the conversation that opened it. One conversation covers another: opening a
  /// second replaces the first, so a single Back always returns to the covered one.
  func openSession(_ id: String, over controller: SessionController, switches: Bool) -> Bool {
    guard session === controller, !listInPopover, detailDestination == nil, id != controller.sessionId,
          source.state.catalog.session(id) != nil, let basePage = secondary.viewControllers.first else { return false }
    if covered?.sessionId == id {
      closePanel()
      uncoverSession(animated: true)
      return true
    }
    guard !switches else { return false }
    closePanel()
    let next = SessionController(sessionId: id, source: source)
    let nextPage = page(next, title: "")
    let replacing = covered != nil
    if covered == nil { covered = controller }
    session = next
    coveringPage = nextPage
    // Resigning first keeps the covered composer from reclaiming the keyboard on return.
    controller.view.endEditing(true)
    if replacing {
      secondary.setViewControllers([basePage, nextPage], animated: false)
    } else {
      if secondary.viewControllers.count > 1 { secondary.popToViewController(basePage, animated: false) }
      secondary.pushViewController(nextPage, animated: UIView.areAnimationsEnabled)
    }
    revealSession()
    updateBookSidebar()
    return true
  }

  /// A Side Chat opened from a link has its conversation underneath, where Back leads.
  private func coverOwner(of controller: SessionController) {
    let catalog = source.state.catalog
    guard let item = catalog.session(controller.sessionId), item.isSideChat,
          let owner = catalog.session(DirectoryTabs.root(item, all: catalog.sessions)), owner.id != item.id, !owner.archived,
          let top = secondary.viewControllers.first as? LodyPageController else { return }
    let base = SessionController(sessionId: owner.id, source: source)
    covered = base
    coveringPage = top
    secondary.setViewControllers([page(base, title: ""), top], animated: false)
    markListSelection()
  }

  private func uncoverSession(animated: Bool) {
    guard covered != nil, let basePage = secondary.viewControllers.first else { return }
    secondary.popToViewController(basePage, animated: animated && UIView.areAnimationsEnabled)
    settleCoveredSession()
  }

  /// Back, the swipe and a closed page all leave the stack first; follow it.
  private func settleCoveredSession() {
    guard let base = covered else { return }
    if let coveringPage, secondary.viewControllers.contains(coveringPage) { return }
    session = base
    covered = nil
    // An open side panel belongs to the conversation that just left.
    if panelOpen { closePanel() }
    updateBookSidebar()
    markListSelection()
  }

  /// Opens a local draft Tab (Web draftTabs): no remote write until the first message is sent.
  func openDraftTab(_ draft: SessionItem, choice: ModelChoice? = nil) {
    if listInPopover {
      dismissBookList { [weak self] in self?.openDraftTab(draft, choice: choice) }
      return
    }
    if compactTabsInstalled, session != nil {
      reset()
    } else {
      leaveDetailDestination()
      closePanel()
    }
    revealSession(SessionController(sessionId: draft.id, choice: choice, source: source, draftTab: draft))
  }
  /// Only a list shown beside its conversation (iPad and unfolded iPhone Duo split) marks the open row.
  /// Compact Home pushes the conversation over the list, so returning must not leave a highlighted row.
  private func markListSelection() {
    // A Side Chat has no row of its own, so its conversation stays marked.
    let shown = session?.activeSession?.isSideChat == true ? covered ?? session : session
    let id = compactTabsInstalled ? "" : shown?.sessionId ?? ""
    inbox.list.selectedSessionId = id
    Set(tabNavigations.values).union([primary]).flatMap(\.viewControllers).flatMap(\.children).compactMap { $0 as? ProjectController }.forEach { $0.list.selectedSessionId = id }
  }
  func contains(_ controller: UIViewController) -> Bool {
    var ancestor: UIViewController? = controller
    while let current = ancestor {
      if current === self { return true }
      ancestor = current.parent
    }
    return false
  }
  func showPanel(_ content: UIViewController, title: String, from: UIViewController, push: Bool, detents: [Double], onClose: (() -> Void)? = nil) -> Bool {
    guard #available(iOS 26.0, *) else { return false }
    guard contains(from) || from.navigationController === inspector, session != nil else { return false }
    if layout == .compact, !push, !panelOpen { return false }
    let next = page(content, title: title)
    next.onClose = onClose
    if from.navigationController === inspector {
      inspector.pushViewController(next, animated: true)
    } else {
      clearInspector()
      detailDetents = detents
      inspector.setViewControllers([next], animated: false)
    }
    panelOpen = true
    invalidateLayout()
    layoutColumns()
    return true
  }
  func closePanel(from controller: UIViewController) -> Bool {
    guard controller.navigationController === inspector else { return false }
    if inspector.viewControllers.count > 1 { inspector.popViewController(animated: true) }
    else { closePanel() }
    return true
  }
  private func resetInspectorState() {
    panelOpen = false
    if !inspectorInSheet { clearInspector() }
    invalidateLayout()
  }
  private func closePanel() {
    resetInspectorState()
    layoutColumns()
  }
  private func clearInspector() {
    inspector.viewControllers.compactMap { $0 as? LodyPageController }.forEach { $0.markClosed() }
    inspector.setViewControllers([], animated: false)
  }
  func splitViewController(_ svc: UISplitViewController, topColumnForCollapsingToProposedTopColumn proposed: UISplitViewController.Column) -> UISplitViewController.Column {
    if #available(iOS 26.0, *), panelOpen, session != nil { return .inspector }
    return session == nil ? .primary : .secondary
  }
  func splitViewController(_ svc: UISplitViewController, willChangeTo displayMode: UISplitViewController.DisplayMode) {
    updateBookSidebar(sidebarShown: displayMode != .secondaryOnly)
  }
  func splitViewController(_ svc: UISplitViewController, didHide column: UISplitViewController.Column) {
    guard #available(iOS 26.0, *), column == .inspector, layout == .compact, svc.isCollapsed, panelOpen,
          !inspectorInSheet, !adaptingInspector, !updatingLayout, !updatingTabContainer, !svc.isShowing(.inspector) else { return }
    panelOpen = false
    clearInspector()
    invalidateLayout()
  }
  func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
    if presentationController.presentedViewController === primary { restoreBookList(); return }
    guard let modal = inspectorSheet, presentationController.presentedViewController === modal else { return }
    LodyShell.shared.releaseNavigation(from: modal)
    inspectorSheet = nil
    panelOpen = false
    clearInspector()
    setInspectorColumn(inspector)
    invalidateLayout()
  }
  func popoverPresentationControllerDidDismissPopover(_ popoverPresentationController: UIPopoverPresentationController) {
    restoreBookList()
  }
  private func configureTabs() {
    // The split retains its secondary stack after a compact pop. Release the page's
    // feed only once UIKit commits the return, including an interactive swipe, and
    // dismiss any stray detail column if UIKit settles back onto an idle placeholder.
    compactNavigation.onDidShow = { [weak self] controller in
      guard let self, self.compactTabsInstalled, self.split.isCollapsed, !self.updatingTabContainer else { return }
      if controller is HomeTabsController {
        if !self.panelOpen, let session = self.session, !session.isDraftTab { self.clearSession() }
      } else if self.isSplitDetail(controller), self.isDetailIdle {
        self.settleCollapsedClear()
      }
    }
    tabsHost.onSelect = { [weak self] in self?.selectedTab = $0 }
    tabsHost.onCreate = { [weak self] in
      guard let self else { return }
      if self.selectedTab == .schedules { self.schedules?.newSchedule() } else { self.inbox.newSession() }
    }
    tabsHost.onDebug = { [weak self] in
      guard let self else { return }
      LodyShell.shared.openPage("debug", from: self.tabPages[.settings])
    }
    LodyShell.shared.configureNavigation(compactChats)
    tabNavigations[.chats] = compactChats
    updateTabContainer()
  }

  /// Keep iPad's existing split/fold navigation; only compact Home uses system tabs.
  private func updateTabContainer() {
    let compact = traitCollection.horizontalSizeClass != .regular
    guard compact != compactTabsInstalled, !updatingTabContainer else { return }
    updatingTabContainer = true
    defer { updatingTabContainer = false }
    if folded { setFolded(false) }
    split.setViewController(nil, for: .primary)
    if compact {
      moveChatPages(from: primary, to: compactChats)
      // Today leaves the pinned column (or detail column) and returns to its compact tab;
      // the persisted `todayPinned` preference stays untouched so widening restores it.
      detailHost.clearTodayRoot()
      detailHost.updateState(pinned: todayPinned, regular: false, folded: false, panelOpen: panelOpen, animated: false)
      // Today, Pull Requests and Schedules leave the regular-width detail column for their tabs; the selection stays.
      if detailDestination != nil {
        today?.inDetailColumn = false
        schedules?.inDetailColumn = false
        pullRequests?.inDetailColumn = false
        installPlaceholderIfNeeded()
      }
      tabsHost.install { [weak self] destination in
        guard let self else { return UINavigationController() }
        return self.tabNavigation(destination)
      }
      tabsHost.show(selectedTab)
      compactNavigation.setViewControllers([tabsHost], animated: false)
      compactNavigation.setNavigationBarHidden(true, animated: false)
      split.setViewController(compactNavigation, for: .primary)
    } else {
      tabsHost.detachAll()
      compactNavigation.setViewControllers([], animated: false)
      moveChatPages(from: compactChats, to: primary)
      split.setViewController(primary, for: .primary)
    }
    compactTabsInstalled = compact
    setNeedsStatusBarAppearanceUpdate()
    #if compiler(>=6.4)
    if #available(iOS 27.1, *) {
      setNeedsUpdateOfVerticalBarConfiguration()
    }
    #endif
    markListSelection()
    if !compact {
      if todayPinned, !folded {
        if selectedTab == .today { selectedTab = .chats }
        attachPinnedToday()
        syncPinnedToday(animated: false)
        if (selectedTab == .schedules || selectedTab == .pullRequests), session == nil {
          showInDetail(selectedTab)
        }
      } else if (selectedTab == .today || selectedTab == .pullRequests || selectedTab == .schedules), session == nil {
        showInDetail(selectedTab)
      } else {
        selectedTab = .chats
      }
      inbox.setDestination(selectedTab)
    }
    syncTodayPinState()
  }

  /// Each container keeps its own navigation host; only the retained pages move.
  private func moveChatPages(from source: UINavigationController, to destination: UINavigationController) {
    // During collapse UIKit may already have appended its detail columns to the
    // primary stack. Those remain split-owned, not pages of the Chats tab.
    let pages = source.viewControllers.filter { !isSplitDetail($0) }
    let hosted = pages.compactMap { $0 as? LodyPageController }
    hosted.forEach { $0.isTransferringNavigation = true }
    source.setViewControllers([], animated: false)
    destination.setViewControllers(pages, animated: false)
    hosted.forEach { $0.isTransferringNavigation = false }
  }

  private func tabNavigation(_ destination: HomeTab) -> UINavigationController {
    if destination == .today {
      detailHost.clearTodayRoot()
    }
    if let navigation = tabNavigations[destination] {
      // Regular width moved this tab's root into the detail or pinned column; take it back.
      if navigation.viewControllers.isEmpty { navigation.setViewControllers([tabPage(destination)], animated: false) }
      return navigation
    }
    let navigation = UINavigationController(rootViewController: tabPage(destination))
    LodyShell.shared.configureNavigation(navigation)
    tabNavigations[destination] = navigation
    return navigation
  }

  /// On iPhone, pages opened from a tab push over the whole tab controller, as conversations do.
  /// UIKit's hide-bottom-bar return draws the Liquid Glass tab bar's items before its glass,
  /// whereas the tab controller sliding back brings the bar in already composed.
  func pushTarget(for navigation: UINavigationController) -> UINavigationController? {
    guard compactTabsInstalled, tabNavigations.values.contains(where: { $0 === navigation }) else { return nil }
    return compactNavigation
  }

  func selectTab(_ next: HomeTab) {
    guard compactTabsInstalled else {
      // Regular width: the list column keeps Chats (the desktop sidebar); its bottom bar shows
      // Today or Schedules in the detail column (the desktop main area) or returns to the conversation view.
      if listInPopover {
        dismissBookList { [weak self] in self?.selectTab(next) }
        return
      }
      switch next {
      case .settings: return
      case .today:
        if todayPinned, !folded, detailHost.canFitPinnedColumn || panelOpen {
          if panelOpen { closePanel() }
          attachPinnedToday()
          syncPinnedToday(animated: true)
          detailHost.popTodayToRoot(animated: true)
          today?.focusToday(animated: true)
          syncTodayPinState()
          updateBookSidebar()
        } else {
          showInDetail(.today)
        }
      case .pullRequests: showInDetail(.pullRequests)
      case .schedules: showInDetail(.schedules)
      case .chats:
        if detailDestination != nil { clearSession() }
        else { primary.popToRootViewController(animated: !UIAccessibility.isReduceMotionEnabled) }
      }
      return
    }
    if next == selectedTab { tabNavigations[next]?.popToRootViewController(animated: !UIAccessibility.isReduceMotionEnabled) }
    selectedTab = next
    tabsHost.show(next)
  }

  /// Switches to the Today tab (or pinned/detail column on regular width) and optionally jumps to a member/date/focus target.
  func openToday(ownerUserId: String? = nil, anchorDate: String? = nil, focus: String? = nil) {
    if !compactTabsInstalled, todayPinned, !folded, detailHost.canFitPinnedColumn || panelOpen {
      if panelOpen { closePanel() }
      attachPinnedToday()
      syncPinnedToday(animated: true)
      detailHost.popTodayToRoot(animated: true)
      today?.open(ownerUserId: ownerUserId, anchorDate: anchorDate, focus: focus)
      syncTodayPinState()
      updateBookSidebar()
      return
    }
    selectTab(.today)
    _ = tabPage(.today)
    today?.open(ownerUserId: ownerUserId, anchorDate: anchorDate, focus: focus)
  }

  /// Pins or unpins Today beside the sidebar on regular-width iPad layouts, matching Web's
  /// `todayPinnedAtom`: pinning moves Today out of the main area into its own persistent column;
  /// unpinning hides the column while keeping the main area's current content unchanged.
  func setTodayPinned(_ pinned: Bool) {
    guard pinned != todayPinned else { return }
    todayPinned = pinned
    TodayPinnedPreferences.storePinned(pinned)
    if pinned, !compactTabsInstalled, !folded {
      attachPinnedToday()
    }
    syncPinnedToday(animated: true)
    syncTodayPinState()
    updateBookSidebar()
    layoutKey = ""
  }

  private func attachPinnedToday() {
    let root = tabPage(.today)
    if let navigation = tabNavigations[.today], !navigation.viewControllers.isEmpty {
      root.isTransferringNavigation = true
      navigation.setViewControllers([], animated: false)
      root.isTransferringNavigation = false
    }
    if secondary.viewControllers.first === root {
      leaveDetailDestination()
      root.isTransferringNavigation = true
      secondary.setViewControllers([DetailPlaceholderController()], animated: false)
      root.isTransferringNavigation = false
    }
    detailHost.setTodayRoot(root)
    today?.inDetailColumn = false
  }

  private func syncPinnedToday(animated: Bool) {
    let regular = !compactTabsInstalled && traitCollection.horizontalSizeClass == .regular
    if todayPinned, regular, !folded, !panelOpen {
      attachPinnedToday()
    }
    detailHost.updateState(
      pinned: todayPinned,
      regular: regular,
      folded: folded,
      panelOpen: panelOpen,
      animated: animated
    )
  }

  private func syncTodayPinState() {
    guard let today else { return }
    let available = !compactTabsInstalled && !folded && detailHost.isPinAvailable
    today.pinState = TodayPinState(
      available: available,
      isPinned: detailHost.isShowingTodayColumn,
      onToggle: { [weak self] in
        guard let self else { return }
        self.setTodayPinned(!self.todayPinned)
      }
    )
  }

  private func pinnedTodayVisibilityChanged() {
    syncTodayPinState()
    updateBookSidebar()
  }

  private var detailDestination: HomeTab? {
    guard !compactTabsInstalled, (selectedTab == .today || selectedTab == .pullRequests || selectedTab == .schedules) else { return nil }
    return tabPages[selectedTab].map { secondary.viewControllers.first === $0 } == true ? selectedTab : nil
  }

  /// Regular width: Today, Pull Requests or Schedules fills the detail column, as the desktop main area, while the list
  /// column keeps Chats. A root page has one parent, so it leaves its compact tab navigation here.
  private func showInDetail(_ destination: HomeTab) {
    if destination == .today {
      detailHost.clearTodayRoot()
    }
    let root = tabPage(destination)
    if let navigation = tabNavigations[destination] {
      root.isTransferringNavigation = true
      navigation.setViewControllers([], animated: false)
      root.isTransferringNavigation = false
    }
    session = nil
    covered = nil
    closePanel()
    markListSelection()
    selectedTab = destination
    today?.inDetailColumn = destination == .today
    pullRequests?.inDetailColumn = destination == .pullRequests
    schedules?.inDetailColumn = destination == .schedules
    if secondary.viewControllers.first !== root { secondary.setViewControllers([root], animated: false) }
    inbox.setDestination(destination)
    syncTodayPinState()
    updateBookSidebar()
    layoutColumns()
    if !folded { split.show(.secondary) }
  }

  /// A conversation or the empty detail replaces Today/Pull Requests/Schedules; the bottom bar returns to Chats.
  private func leaveDetailDestination() {
    guard !compactTabsInstalled, selectedTab == .today || selectedTab == .pullRequests || selectedTab == .schedules else { return }
    selectedTab = .chats
    today?.inDetailColumn = false
    pullRequests?.inDetailColumn = false
    schedules?.inDetailColumn = false
    inbox.setDestination(.chats)
  }

  func newSchedule() { schedules?.newSchedule() }

  private func tabPage(_ tab: HomeTab) -> LodyPageController {
    if let page = tabPages[tab] { return page }
    let (content, title): (UIViewController, String) = switch tab {
    case .chats: (inbox, "")
    case .today: (todayPage(), tab.title)
    case .pullRequests: (pullRequestsPage(), tab.title)
    // Schedules shares the Chats header (workspace capsule, search): no title.
    case .schedules: (schedulesPage(), "")
    case .settings: (SettingsController(), tab.title)
    }
    let next = page(content, title: title)
    next.hidesBottomBarWhenPushed = false
    tabPages[tab] = next
    return next
  }

  private func todayPage() -> TodayTabController {
    let page = TodayTabController(source: source)
    today = page
    syncTodayPinState()
    return page
  }

  private func pullRequestsPage() -> PullRequestsOverviewController {
    let page = PullRequestsOverviewController(source: source)
    pullRequests = page
    return page
  }

  private func schedulesPage() -> SchedulesController {
    let page = SchedulesController(source: source)
    schedules = page
    return page
  }

  private func page(_ content: UIViewController, title: String) -> LodyPageController {
    LodyPageController(spec: .init(title: title, style: "push", animation: "slide", dismissible: true,
      headerShown: true, headerVariant: "transparent"), inSheet: false, content: content)
  }
  private func layoutColumns() {
    guard isViewLoaded, !interactivelyResizing, !adaptingInspector, !updatingLayout, !updatingTabContainer else { return }
    _ = reconcileCollapsedDetail(animated: false)
    let mode = layout
    // A portrait iPad can hide the list. Let the idle detail host the guide instead.
    if let detail = secondary.viewControllers.first as? DetailPlaceholderController {
      let flow = !compactTabsInstalled && isDetailIdle ? inbox.firstRun : nil
      detail.firstRun = flow?.showsGuide == true ? flow : nil
    }
    let key = "\(mode):\(panelOpen):\(split.isCollapsed):\(inspectorInSheet):\(todayPinned)"
    guard key != layoutKey else { return }
    layoutKey = key
    if listInPopover, mode != .book || !panelOpen {
      // Keep a creation/settings Sheet above the sidebar alive until it closes.
      if let child = primary.presentedViewController { retryAfterDismissal(of: child); return }
      dismissBookList { [weak self] in self?.invalidateLayout() }
      return
    }
    if inspectorInSheet, mode != .tall || !panelOpen {
      dismissInspectorForLayout()
      return
    }
    updatingLayout = true
    defer { updatingLayout = false }
    let useFold = mode == .book && foldHost != nil
    let frames = useFold != folded ? visiblePaneFrames() : []
    setFolded(useFold)
    syncPinnedToday(animated: false)
    syncTodayPinState()
    updateInspectorChrome()
    updateBookSidebar()
    if folded {
      placeFoldPanes()
      animatePaneFrames(from: frames)
      return
    }
    split.preferredSplitBehavior = wide ? .tile : .overlay
    if panelOpen, mode == .tall {
      showInspector(false)
      split.hide(.primary)
      if !inspectorInSheet {
        setInspectorColumn(nil)
        if let modal = LodyShell.shared.presentNavigation(inspector, detents: detailDetents) {
          inspectorSheet = modal
          modal.presentationController?.delegate = self
        } else { setInspectorColumn(inspector) }
      }
    } else if panelOpen {
      showInspector(true)
      if wide { split.hide(.primary) }
    }
    else {
      showInspector(false)
      if wide { split.show(.primary) }
      else if !split.isCollapsed { split.hide(.primary) }
    }
    animatePaneFrames(from: frames)
  }

  private func invalidateLayout() { layoutKey = ""; if isViewLoaded { view.setNeedsLayout() } }

  private func updateBookSidebar(sidebarShown: Bool? = nil) {
    guard isViewLoaded else { return }
    var toggle: UIBarButtonItem?
    if folded {
      toggle = panelOpen ? bookSidebarItem : nil
    } else if !split.isCollapsed, traitCollection.horizontalSizeClass == .regular {
      toggle = sidebarItem
      let shown = sidebarShown ?? (split.displayMode != .secondaryOnly)
      let key = shown ? "ipad.sidebar.hide" : "ipad.sidebar.show"
      sidebarItem.accessibilityLabel = String(localized: String.LocalizationValue(key), bundle: .lody)
    }

    let todayItem = tabPages[.today]?.navigationItem
    let secondaryItem = secondary.viewControllers.first?.navigationItem
    if detailHost.isShowingTodayColumn, let todayItem {
      // With Today pinned beside the sidebar, Today is the leftmost detail surface and carries
      // the sidebar toggle (matching Web's `mainPageAtWindowEdgeAtom`), leaving the main page clean.
      let todayHeader = LodyNavigationHeader.of(todayItem)
      if let toggle {
        if todayHeader.leftItems != [toggle] { todayHeader.leftItems = [toggle] }
      } else if let current = todayHeader.leftItems, current == [bookSidebarItem] || current == [sidebarItem] {
        todayHeader.leftItems = nil
        todayItem.leftBarButtonItems = nil
      }
      session?.setSidebarItem(nil)
      if let secondaryItem {
        let secondaryHeader = LodyNavigationHeader.of(secondaryItem)
        if let current = secondaryHeader.leftItems, current == [bookSidebarItem] || current == [sidebarItem] {
          secondaryHeader.leftItems = nil
          secondaryItem.leftBarButtonItems = nil
        }
      }
      return
    }

    if let todayItem, todayItem !== secondaryItem {
      let todayHeader = LodyNavigationHeader.of(todayItem)
      if let current = todayHeader.leftItems, current == [bookSidebarItem] || current == [sidebarItem] {
        todayHeader.leftItems = nil
        todayItem.leftBarButtonItems = nil
      }
    }

    guard let item = secondaryItem else { return }
    let header = LodyNavigationHeader.of(item)
    if let session {
      session.setSidebarItem(toggle)
      return
    }
    if let toggle {
      if header.leftItems != [toggle] { header.leftItems = [toggle] }
    } else if let current = header.leftItems, current == [bookSidebarItem] || current == [sidebarItem] {
      header.leftItems = nil
      item.leftBarButtonItems = nil
    }
  }

  /// A conversation dragged out of the list toward the conversation: an overlaid list (portrait
  /// iPad) dims the conversation and takes its touches, so it steps aside for the drop.
  func uncoverConversationForDrop() {
    guard session != nil, !folded, split.displayMode == .oneOverSecondary || split.displayMode == .twoOverSecondary else { return }
    split.hide(.primary)
  }

  private func toggleSidebar() {
    if split.displayMode == .secondaryOnly { split.show(.primary) } else { split.hide(.primary) }
  }

  private func showBookList() {
    guard folded, panelOpen, !listInPopover else { return }
    release(primary)
    let anchor = session?.sidebarAnchorView
    if LodyShell.shared.presentNavigation(primary, popoverFrom: anchor == nil ? bookSidebarItem : nil,
      sourceView: anchor, sourceRect: anchor?.bounds) != nil {
      listInPopover = true
      primary.viewControllers.compactMap { $0 as? LodyPageController }.forEach { $0.isRehosting = true }
      primary.popoverPresentationController?.delegate = self
    } else { park(primary) }
  }

  private func dismissBookList(completion: @escaping () -> Void) {
    if primary.presentingViewController == nil {
      restoreBookList()
      completion()
      return
    }
    primary.dismiss(animated: false) { [weak self] in
      self?.restoreBookList()
      completion()
    }
  }

  private func restoreBookList() {
    guard listInPopover else { return }
    listInPopover = false
    primary.modalPresentationStyle = .automatic
    primary.viewControllers.compactMap { $0 as? LodyPageController }.forEach { $0.isRehosting = false }
    park(primary)
    invalidateLayout()
  }

  private func park(_ controller: UIViewController) {
    release(controller)
    parking.addChild(controller); parking.view.addSubview(controller.view); controller.didMove(toParent: parking)
  }

  private func updateInspectorChrome() {
    guard let root = inspector.viewControllers.first else { return }
    if layout == .compact { root.navigationItem.leftBarButtonItem = nil; return }
    let close = root.navigationItem.leftBarButtonItem ?? UIBarButtonItem(image: UIImage(systemName: "xmark"),
      primaryAction: UIAction { [weak self] _ in self?.closePanel() })
    if layout == .tall {
      close.accessibilityLabel = String.localizedStringWithFormat(String(localized: "accessibility.closeSheet", bundle: .lody), root.title ?? "")
    } else { close.accessibilityLabel = String(localized: "accessibility.closePanel", bundle: .lody) }
    root.navigationItem.leftBarButtonItem = close
  }

  private func dismissInspectorForLayout() {
    guard let modal = inspectorSheet else { return }
    // A transient form above the detail keeps its own presentation until it closes.
    if let child = modal.presentedViewController ?? inspector.presentedViewController { retryAfterDismissal(of: child); return }
    if let transition = modal.transitionCoordinator {
      adaptingInspector = true
      let coordinated = transition.animate(alongsideTransition: nil) { [weak self] _ in
        self?.adaptingInspector = false
        self?.invalidateLayout()
      }
      if coordinated { return }
      adaptingInspector = false
    }
    adaptingInspector = true
    let pages = inspector.viewControllers.compactMap { $0 as? LodyPageController }
    pages.forEach { $0.isRehosting = panelOpen }
    let reattach = { [weak self] in
      LodyShell.shared.releaseNavigation(from: modal)
      pages.forEach { $0.isRehosting = false }
      guard let self else { return }
      self.inspectorSheet = nil
      self.adaptingInspector = false
      if !self.panelOpen { self.clearInspector() }
      self.setInspectorColumn(self.inspector)
      self.invalidateLayout()
    }
    if modal.presentingViewController == nil { reattach() }
    else { modal.dismiss(animated: false, completion: reattach) }
  }

  private func retryAfterDismissal(of controller: UIViewController) {
    guard presentationRetry == nil else { return }
    // UIKit-owned Share/alert controllers have no LodyPage close notification.
    // Watch only while a modal blocks rehosting; never dismiss that modal for layout.
    let timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self, weak controller] _ in
      MainActor.assumeIsolated {
        guard controller?.presentingViewController == nil else { return }
        self?.presentationRetry?.invalidate()
        self?.presentationRetry = nil
        self?.invalidateLayout()
      }
    }
    timer.tolerance = 0.1
    presentationRetry = timer
  }

  private func visiblePaneFrames() -> [(UIView, CGRect)] {
    guard view.window != nil, !UIAccessibility.isReduceMotionEnabled else { return [] }
    return [primary, detailColumn, inspector].compactMap { controller in
      guard controller.view.window != nil, !controller.view.isHidden else { return nil }
      let frame = controller.view.convert(controller.view.bounds, to: view)
      return frame.intersects(view.bounds) ? (controller.view, frame) : nil
    }
  }

  private func animatePaneFrames(from frames: [(UIView, CGRect)]) {
    guard !frames.isEmpty else { return }
    view.layoutIfNeeded()
    let panes = frames.compactMap { pane, previous -> UIView? in
      guard pane.window != nil else { return nil }
      let target = pane.convert(pane.bounds, to: view)
      guard target.width > 0, target.height > 0 else { return nil }
      pane.transform = CGAffineTransform(translationX: previous.midX - target.midX, y: previous.midY - target.midY)
        .scaledBy(x: previous.width / target.width, y: previous.height / target.height)
      return pane
    }
    UIView.animate(withDuration: 0.32, delay: 0, options: [.beginFromCurrentState, .curveEaseInOut, .allowUserInteraction]) {
      panes.forEach { $0.transform = .identity }
    }
  }
  private func setFolded(_ value: Bool) {
    guard value != folded, let foldHost else { return }
    release(folded ? foldHost.controller : split)
    if value {
      for (_, column) in splitColumns { split.setViewController(nil, for: column) }
    } else {
      foldHost.show(leading: nil, trailing: nil); foldPanes = []
      for column in [primary, detailColumn, inspector] where column.parent === parking { release(column) }
      for (controller, column) in splitColumns where controller !== inspector || !inspectorInSheet {
        split.setViewController(controller, for: column)
      }
    }
    folded = value
    adopt(value ? foldHost.controller : split)
  }
  private func placeFoldPanes() {
    guard let foldHost else { return }
    let panes: [UIViewController] = panelOpen ? [detailColumn, inspector] : [primary, detailColumn]
    guard panes != foldPanes else { return }
    foldHost.show(leading: nil, trailing: nil)
    for column in [primary, detailColumn, inspector] where !panes.contains(column) {
      park(column)
    }
    for pane in panes where pane.parent === parking { release(pane) }
    foldHost.show(leading: panes[0], trailing: panes[1]); foldPanes = panes
  }
  private func adopt(_ controller: UIViewController) {
    addChild(controller); view.insertSubview(controller.view, at: 0); controller.view.frame = view.bounds
    controller.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]; controller.didMove(toParent: self)
  }
  private func release(_ controller: UIViewController) {
    guard controller.parent != nil else { return }
    controller.willMove(toParent: nil); controller.view.removeFromSuperview(); controller.removeFromParent()
  }
}

/// Regular-width empty detail state ("Select a session"). Compact layouts never rest on this controller.
@MainActor
private final class DetailPlaceholderController: UIViewController {
  weak var firstRun: FirstRunConnectFlow? {
    didSet { if oldValue !== firstRun, isViewLoaded { render() } }
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .lodyBackground
    view.accessibilityIdentifier = "ipad-detail-placeholder"
    render()
  }

  private func render() {
    if let firstRun {
      lodyContentUnavailable = firstRunEmptyChats { [weak firstRun] in firstRun?.present() }
      return
    }
    var configuration = LodyEmptyConfiguration()
    configuration.image = UIImage(systemName: "bubble.left.and.bubble.right")
    configuration.text = String(localized: "ipad.detail.title", bundle: .lody)
    configuration.secondaryText = String(localized: "ipad.detail.message", bundle: .lody)
    lodyContentUnavailable = configuration
  }
}
