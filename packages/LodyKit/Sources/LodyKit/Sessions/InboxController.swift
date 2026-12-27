import UIKit

@MainActor
final class InboxController: UIViewController {
  let list = SessionListView()
  let source: SessionSource
  private let activeFilterBar = HomeActiveFilterBar()
  private let e2eeGateView = E2EEGateStateView()
  private let chrome = InboxChrome()
  private weak var filterSheet: HomeFilterSheetController?
  private var latestFilterSnapshot: HomeFilterSheetController.Snapshot?
  private lazy var actions = SessionActions(source: source)
  private lazy var status = StatusViewActions(source: source)
  private(set) lazy var holds = HomeHoldStore(
    source: source,
    performStatus: { [weak self] command in await self?.status.perform(command) },
    onChange: { [weak self] in self?.render() }
  )
  private var query = ""
  /// Per-section extra revealed roots beyond preview cap; not persisted, reset across view/scope switches.
  private var revealedRootsBySection: [String: Int] = [:]
  private var revealScopeKey = ""
  private var shownSections: [LodyListSection] = []
  private var lastHomeInput: InboxSections.HomeInput?
  private var lastHomeOwner: String?
  private var lastCatalogSessions: [SessionItem] = []
  private var archivingBatch = false
  /// The layout the list shows (holds applied); drag, drop and accessibility moves resolve against it.
  private var shownLayout: StatusViewLayout?
  /// Current non-archived unread conversations to mark read from the view menu.
  private var markAllReadPlan = InboxSections.MarkAllReadPlan()
  private var markingAllRead = false
  var onRender: (@MainActor () -> Void)?
  /// Re-renders Later countdowns each minute while any are listed.
  private var countdownTimer: Timer?
  private struct SearchKey: Equatable {
    var userId: String
    var workspaceId: String
    var archived: Bool
    var term: String
  }

  private struct SearchInput: Equatable {
    struct Project: Equatable {
      var id: String
      var name: String
      var rootPath: String
    }

    struct Session: Equatable {
      var id: String
      var title: String
      var projectId: String
      var branchName: String?
      var archived: Bool
      var lastMessageAt: Double?
    }

    var projects: [Project]
    var sessions: [Session]

    init(_ catalog: SessionCatalog) {
      projects = catalog.projects.map { Project(id: $0.id, name: $0.name, rootPath: $0.rootPath) }
      sessions = catalog.sessions.map {
        let messageAt = $0.lastMessageAt.flatMap { $0.isFinite ? $0 : nil }
        return Session(
          id: $0.id, title: $0.title, projectId: $0.projectId, branchName: $0.branchName,
          archived: $0.archived, lastMessageAt: messageAt
        )
      }
    }
  }

  typealias SearchRunner = @Sendable (_ userId: String, _ workspaceId: String, _ query: String) async throws -> InboxSearchHits

  private var search: (key: SearchKey, input: SearchInput, hits: InboxSearchHits)?
  private var requested: (key: SearchKey, input: SearchInput)?
  private var searchTask: Task<Void, Never>?
  private let searchDebounce: Duration
  private let runSearch: SearchRunner
  private let pairingService: (SessionListState) -> MachinePairingService?
  private var pairing: (scope: PairingScope, model: HomeMachinePairing)?
  private var views: [String: Double] = [:]
  private var seenFailures: [String: String] = [:]
  private var viewsKey = ""
  private var viewsLoad = 0
  private var members: [String: WorkspaceMember] = [:]
  private var memberScope = ""
  private var membersLoadedKey = ""
  private var memberTask: Task<Void, Never>?
  private var observers: [NSObjectProtocol] = []
  private var lastCatalogPaint: ContinuousClock.Instant?
  private var catalogPaint: Task<Void, Never>?
  struct RenderInput: Equatable {
    enum Content: Equatable {
      case revision(Int)
      case snapshot(SessionCatalog)
    }
    let userId: String
    let workspaceId: String
    let filter: HomeChatFilter
    let content: Content

    init(_ state: SessionListState, filter: HomeChatFilter) {
      userId = state.userId
      workspaceId = state.workspaceId
      self.filter = filter
      content = state.listKey.map { .revision($0.revision) } ?? .snapshot(state.catalog)
    }

    func canCoalesce(with previous: Self) -> Bool {
      guard case .revision = content, case .revision = previous.content else { return false }
      return userId == previous.userId && workspaceId == previous.workspaceId && filter == previous.filter
    }
  }
  private var renderedInput: RenderInput?
  /// Account/workspace whose catalog has loaded empty once; later resyncs or reconnects keep the guide.
  private var onboardingSettledKey: String?
  private var leaving = false
  private var needsRender = false
  private var renderingPaused = false

  init(
    source: SessionSource = .live,
    searchDebounce: Duration = .milliseconds(120),
    runSearch: @escaping SearchRunner = InboxController.localSearch,
    pairingService: ((SessionListState) -> MachinePairingService?)? = nil
  ) {
    self.source = source
    self.searchDebounce = searchDebounce
    self.runSearch = runSearch
    self.pairingService = pairingService ?? { state in
      guard source === SessionSource.live, !LodyUIVerify.enabled else { return nil }
      if state.workspace?.resolvedMode == .e2ee {
        return EncryptedMachinePairing.live(userId: state.userId, workspaceId: state.workspaceId)
      }
      return MachinePairingCloud.service(userId: state.userId, workspaceId: state.workspaceId)
    }
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    searchTask?.cancel()
    memberTask?.cancel()
    countdownTimer?.invalidate()
    catalogPaint?.cancel()
    for observer in observers { NotificationCenter.default.removeObserver(observer) }
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    renderingPaused = UIApplication.shared.applicationState == .background
    list.frame = view.bounds
    list.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    list.accessibilityIdentifier = "ipad-inbox-list"
    list.forwarded = { [weak self] name, body in self?.event(name, body) }
    status.holds = holds
    actions.runArchive = { [weak self] id, archived in self?.holds.archive(id, archived: archived) }
    actions.archivedState = { [weak self] id in
      guard let self else { return nil }
      return self.holds.archived(of: id, in: self.source.state.key)
    }
    list.shareOnboarding = { [weak self] items, source in
      let sheet = UIActivityViewController(activityItems: items, applicationActivities: nil)
      sheet.popoverPresentationController?.sourceView = source
      self?.present(sheet, animated: true)
    }
    list.chats.onProjectFoldChanged = { [weak self] in self?.render() }
    list.onboardingDismissed = { [weak self] in self?.render(onlyIfContentChanged: true) }
    view.addSubview(list)
    activeFilterBar.translatesAutoresizingMaskIntoConstraints = false
    activeFilterBar.isHidden = true
    view.addSubview(activeFilterBar)
    NSLayoutConstraint.activate([
      activeFilterBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      activeFilterBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      activeFilterBar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
    ])
    LodyScrollEdges.shape(activeFilterBar, around: list.chats.collection, edge: .top)
    wireFilterBar()
    e2eeGateView.frame = view.bounds
    e2eeGateView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    e2eeGateView.isHidden = true
    view.addSubview(e2eeGateView)
    wireChrome()
    observers = (source.changes + [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification, UIApplication.didBecomeActiveNotification, .lodyWorkspaceEncryptionObserved, .lodyHomeGroupingChanged, .lodyHomeFilterChanged, .lodyProjectGroupsDidChange, .lodyWorkspaceRoleDidChange]).map { name in
      NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated {
          if name == UIApplication.willResignActiveNotification || name == UIApplication.didEnterBackgroundNotification {
            self?.renderingPaused = true
            self?.catalogPaint?.cancel()
            self?.catalogPaint = nil
            self?.countdownTimer?.invalidate()
            self?.countdownTimer = nil
            self?.list.setAppActive(false)
            return
          }
          if name == UIApplication.didBecomeActiveNotification { self?.renderingPaused = false }
          let catalogChange = name == .lodyCatalogDidChange || name == .lodySessionCatalogPreviewDidChange
          self?.render(onlyIfContentChanged: catalogChange, coalesceCatalog: catalogChange)
          if name == UIApplication.didBecomeActiveNotification { self?.list.setAppActive(true) }
          if name == UIApplication.didBecomeActiveNotification, self?.source === SessionSource.live,
             self?.source.state.workspace?.resolvedMode == .unknown {
            Task { await AuthSession.shared.refreshWorkspaceModes() }
          }
        }
      }
    }
    lodyObserveTraitChanges([.userInterfaceStyle, .horizontalSizeClass]) { (view: InboxController, _: UITraitCollection) in view.render() }
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    leaving = false
    if needsRender {
      needsRender = false
      render()
    }
    list.deselectOnReturn(animated: animated, coordinator: transitionCoordinator)
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    leaving = true
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    render(onlyIfContentChanged: true)
    list.setAppActive(UIApplication.shared.applicationState == .active)
    list.setOnboardingVisible(true)
  }

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    list.setOnboardingVisible(false)
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    LodyScrollEdges.bind(list.scrollView, to: self)
    chrome.layout()
  }

  override func didMove(toParent parent: UIViewController?) {
    super.didMove(toParent: parent)
    if let parent {
      chrome.attach(to: parent, content: self, scrollView: list.scrollView)
      render()
    } else {
      chrome.detach()
    }
  }

  func render(onlyIfContentChanged: Bool = false, coalesceCatalog: Bool = false) {
    guard isViewLoaded else { return }
    // A hidden tab defers drawing, but must retire the old account's request immediately.
    if (leaving || renderingPaused) && pairing == nil {
      needsRender = true
      return
    }
    let state = source.state
    let scope = PairingScope(state)
    let locked = scope?.mode == .e2ee && source === SessionSource.live && !E2EESessionStore.shared.isUnlocked(state.workspaceId)
    if let active = pairing, active.scope != scope || locked {
      active.model.dismiss()
      pairing = nil
    }
    if leaving || renderingPaused {
      needsRender = true
      return
    }
    needsRender = false
    let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
    if source === SessionSource.live {
      ProjectGroupStore.shared.ensure(userId: state.userId, workspaceId: state.workspaceId, catalog: state.catalog)
    }
    if memberScope != state.key {
      memberTask?.cancel()
      memberScope = state.key
      membersLoadedKey = ""
      members = [:]
      if source === SessionSource.live, !LodyUIVerify.enabled, !state.key.isEmpty {
        memberTask = Task { [weak self] in
          await WorkspaceMembers.load(userId: state.userId, workspaceId: state.workspaceId) { [weak self] members in
            guard let self, self.source.state.key == state.key else { return }
            self.members = members
            self.membersLoadedKey = state.key
            self.render()
          }
        }
      }
    }
    let archived = HomeArchive.shown
    let identities = resolvedIdentities(for: state)
    let counts = HomeFilterCounts(state.catalog, archived: archived)
    let machineCandidates = HomeMachineCandidate.list(from: state.catalog, presence: state.presence, counts: counts.machines)
    let ownerCandidates = HomeOwnerCandidate.list(members: identities, currentUserId: state.userId, counts: counts.owners)
    let catalogLoaded = !state.key.isEmpty && !state.loading && state.connected && (!state.catalog.machineIds.isEmpty || !state.catalog.sessions.isEmpty)
    let selectedMachineIds = HomeFilterStore.pruneMachines(
      for: state.key,
      candidates: machineCandidates,
      canPrune: catalogLoaded && state.presence.state == "live"
    )
    let selectedOwnerIds = HomeFilterStore.pruneOwners(
      for: state.key,
      candidates: ownerCandidates,
      canPrune: catalogLoaded && membersLoadedKey == state.key
    )
    let effectiveMachineIds = machineCandidates.count > 1 ? selectedMachineIds : []
    let effectiveOwnerIds = ownerCandidates.count > 1 ? selectedOwnerIds : []
    let activeFilter = HomeChatFilter(machineIds: Set(effectiveMachineIds), ownerIds: Set(effectiveOwnerIds))
    let storedScope = HomeScope.stored(for: state.key)
    let filterSnapshot = HomeFilterSheetController.Snapshot(
      workspaceKey: state.key,
      scope: storedScope,
      machines: machineCandidates,
      owners: ownerCandidates,
      selectedMachineIds: effectiveMachineIds,
      selectedOwnerIds: effectiveOwnerIds,
      presenceLive: state.presence.state == "live"
    )
    latestFilterSnapshot = filterSnapshot
    filterSheet?.update(filterSnapshot)
    chrome.filterState = InboxChrome.FilterMenuState(
      scope: storedScope,
      showsMachines: filterSnapshot.showsMachines,
      showsOwners: filterSnapshot.showsOwners,
      selectedMachineCount: effectiveMachineIds.count,
      selectedOwnerCount: effectiveOwnerIds.count
    )

    if state.userId.isEmpty {
      chrome.update(nil)
      list.setPlaceholder("")
      list.setRetry(nil)
    } else {
      chrome.update(InboxChrome.Model(
        accountEmail: state.accountEmail,
        workspaces: state.workspaces, selected: state.workspace,
        devices: InboxDevices(catalog: state.catalog, presence: state.presence),
        connection: syncState(state)
      ))
      if term.isEmpty { list.setPlaceholder(listPlaceholder(state, filter: activeFilter)) }
      let unknown = source === SessionSource.live && state.workspace?.resolvedMode == .unknown
      list.setRetry(unknown && term.isEmpty ? { Task { await AuthSession.shared.refreshWorkspaceModes() } } : nil)
    }
    // The guide follows loading / connection too, so it is set before the content-only guard.
    let showGuide = term.isEmpty && shouldShowOnboarding(state, scope: scope)
    if showGuide, pairing == nil, let scope {
      pairing = (scope, HomeMachinePairing(service: pairingService(state), encrypted: scope.mode == .e2ee))
    }
    if list.setOnboarding(showGuide ? pairing?.model : nil) {
      LodyScrollEdges.bind(list.scrollView, to: self)
      chrome.attachScrollEdge(list.scrollView)
    }
    updateActiveFilterBar(
      snapshot: filterSnapshot,
      hidden: showGuide || !term.isEmpty || list.chats.selectingArchive || state.userId.isEmpty
    )
    // Presence and connection updates still refresh chrome and machine presence indicators,
    // but skip rebuilding unchanged conversation rows unless the effective filter changed.
    // A published revision identifies the whole base catalog. Pending rows
    // are a local overlay and can change independently of that revision.
    if let view = state.catalog.statusView, let receivedAt = view.receivedAt {
      StatusViewActions.clock.observe(serverNow: view.nowMs, deviceNow: receivedAt)
    }
    let renderInput = RenderInput(state, filter: activeFilter)
    if onlyIfContentChanged, let renderedInput {
      if renderInput == renderedInput { return }
      // Keep chrome live, but project at most one full catalog per interval during a burst.
      // Never postpone a local mutation, a filter/scope change or a lock transition.
      if coalesceCatalog, renderInput.canCoalesce(with: renderedInput),
        !locked, term.isEmpty, let lastCatalogPaint {
        let deadline = lastCatalogPaint.advanced(by: .milliseconds(250))
        if ContinuousClock.now < deadline {
          if catalogPaint == nil {
            catalogPaint = Task { [weak self] in
              do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
              guard !Task.isCancelled else { return }
              self?.catalogPaint = nil
              self?.render(onlyIfContentChanged: true)
            }
          }
          return
        }
      }
    }
    catalogPaint?.cancel()
    catalogPaint = nil
    lastCatalogPaint = .now
    renderedInput = renderInput
    loadViews(state)
    let showE2eeGate: Bool = {
      guard source === SessionSource.live,
        term.isEmpty,
        !state.workspaceId.isEmpty,
        let workspace = AuthSession.shared.snapshot.account?.workspaces.first(where: { $0.id == state.workspaceId }),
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
    list.isHidden = showE2eeGate
    if showE2eeGate {
      updateActiveFilterBar(snapshot: filterSnapshot, hidden: true)
    }
    let canSelect = HomeArchive.shown && !showE2eeGate && !state.key.isEmpty && term.isEmpty && !StatusViewActions.readOnly(state)
    list.chats.archiveScope = canSelect ? state.key : nil
    chrome.selectArchives = canSelect ? { [weak self] in self?.list.chats.beginSelection() } : nil
    let showsProjects = !showE2eeGate && !state.userId.isEmpty && !HomeArchive.shown && term.isEmpty && HomeGrouping.stored == .project
    list.chats.projectScope = showsProjects ? state.key : nil
    if showE2eeGate {
      markAllReadPlan = .init()
      chrome.canMarkAllRead = false
      list.setSections([])
      return
    }
    guard !state.userId.isEmpty else {
      markAllReadPlan = .init()
      chrome.canMarkAllRead = false
      list.chats.previewControllerProvider = nil
      list.chats.owners = [:]
      list.setSections([])
      return
    }
    let userId = state.userId
    let workspaceId = state.workspaceId
    let usesPreviewFixture = StatusViewPreview.matches(workspaceId)
    list.chats.previewControllerProvider = { row, width in
      let fixture = usesPreviewFixture ? StatusViewPreview.previewJSON(for: row.id) : nil
      return ChatTranscriptPreviewController(
        sessionId: row.id,
        title: row.title,
        subtitle: row.subtitle,
        userId: userId,
        workspaceId: workspaceId,
        fixtureJSON: fixture,
        width: width
      )
    }
    list.chats.archivedStyle = archived
    if let view = state.catalog.statusView, view.receivedAt == nil {
      StatusViewActions.clock.observe(serverNow: view.nowMs, deviceNow: LodyRelativeTime.now())
    }
    let effectiveScope: HomeScope = activeFilter.ownerIds.isEmpty ? storedScope : .team
    let publishedLayout = state.catalog.statusView?.layout(
      team: effectiveScope == .team,
      readOnly: StatusViewActions.readOnly(state)
    )
    var catalog = state.catalog.viewed(views, seenFailures: seenFailures)
    let layout = holds.project(
      catalog: &catalog,
      publishedLayout: publishedLayout,
      workspaceKey: state.key,
      scope: effectiveScope
    )
    // The Archived switch narrows every view, search included, to archived chats.
    if archived { catalog.sessions = catalog.sessions.filter(\.archived) }
    let owners: [String: WorkspaceMember] = effectiveScope == .team ? Dictionary(catalog.sessions.map { session in
      (session.id, identities[session.userId ?? ""] ?? WorkspaceMember(id: session.userId ?? "", name: "", image: nil))
    }, uniquingKeysWith: { _, new in new }) : [:]
    list.chats.owners = owners
    list.chats.pinsGroupLabels = term.isEmpty
    let input = archived ? nil : InboxSections.HomeInput(catalog, layout: layout, filter: activeFilter)
    shownLayout = term.isEmpty ? input?.layout : nil
    list.chats.status = shownLayout == nil ? nil : statusHooks
    scheduleCountdown(shownLayout)
    let owner = effectiveScope == .mine ? state.userId : nil
    let nextRevealScope = "\(state.key)|\(HomeGrouping.stored.rawValue)|\(effectiveScope.rawValue)|\(archived)|\(activeFilter.machineIds.sorted().joined(separator: ","))|\(activeFilter.ownerIds.sorted().joined(separator: ","))"
    if nextRevealScope != revealScopeKey {
      revealScopeKey = nextRevealScope
      revealedRootsBySection = [:]
    }
    lastHomeInput = input
    lastHomeOwner = owner
    lastCatalogSessions = catalog.sessions
    markAllReadPlan = input.map { InboxSections.markAllReadPlan($0, owner: owner) } ?? .init()
    chrome.canMarkAllRead = !markingAllRead && !markAllReadPlan.isEmpty
    guard term.isEmpty else {
      renderSearch(term, state: state, catalog: catalog, archived: archived)
      onRender?()
      return
    }
    searchTask?.cancel()
    searchTask = nil
    requested = nil
    guard let input else {
      shownSections = []
      setSections(InboxSections.archived(
        catalog,
        owner: owner,
        filter: activeFilter
      ), for: state)
      onRender?()
      return
    }
    // Every size class groups by the view menu's choice (time / project / status).
    // Layout times are on the server clock, so its rows age and count down against it.
    let readOnly = StatusViewActions.readOnly(state)
    let allowCreate = !readOnly && state.workspace.map {
      switch $0.resolvedMode {
      case .plaintext: true
      case .e2ee: E2EESessionStore.shared.isUnlocked(state.workspaceId)
      case .unknown: false
      }
    } == true
    let built = InboxSections.home(
      input, grouping: HomeGrouping.stored, owner: owner, revealedBySection: revealedRootsBySection,
      now: layout == nil ? LodyRelativeTime.now() : StatusViewActions.now,
      projects: list.chats.projectGroups,
      clockOffset: StatusViewActions.clock.offset,
      allowCreate: allowCreate, allowArchive: !readOnly, allSessions: catalog.sessions
    )
    shownSections = built
    setSections(built, for: state)
    onRender?()
  }

  private func setSections(_ sections: [LodyListSection], for state: SessionListState) {
    list.setSections(StatusViewActions.readOnly(state) ? InboxSections.readOnly(sections) : sections)
  }

  // MARK: Status view

  /// Outside the Status grouping only the Pinned area is on screen, so only its rows (and the rows
  /// they carry) move there.
  private func movable(_ id: String) -> Bool {
    guard HomeGrouping.stored != .status else { return true }
    guard let area = shownLayout?.root(of: id)?.area, case .pinned = area else { return false }
    return true
  }

  private lazy var statusHooks = ChatListStatusHooks(
    menu: { [weak self] id in
      guard let self else { return [] }
      return self.status.menu(id, from: self, reorders: self.movable(id))
    },
    canDrag: { [weak self] id in
      guard let self, self.movable(id), let row = self.shownLayout?.index[id] else { return false }
      return row.tier == .pinned ? row.canPin : row.canSnooze || row.canPin
    },
    drop: { [weak self] id, sectionId, beforeId in
      guard let layout = self?.shownLayout, let row = layout.index[id], let area = StatusViewArea(sectionId: sectionId) else { return nil }
      let before = StatusViewPlanning.knownBefore(beforeId, moving: id, in: area, of: layout)
      return StatusViewPlanning.drop(row, into: area, beforeId: before)
    },
    moveDirections: { [weak self] in
      guard let self, let layout = self.shownLayout else { return [:] }
      return StatusViewPlanning.moveDirections(in: layout, includeFocus: HomeGrouping.stored == .status)
    },
    step: { [weak self] id, up in
      guard let self, self.movable(id) else { return nil }
      return self.shownLayout.flatMap { StatusViewPlanning.step(id, up: up, in: $0) }
    },
    perform: { [weak self] command in self?.holds.run(command) }
  )

  private func scheduleCountdown(_ layout: StatusViewLayout?) {
    let needed = !(layout?.later.isEmpty ?? true)
    guard needed != (countdownTimer != nil) else { return }
    countdownTimer?.invalidate()
    countdownTimer = needed
      ? Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
        MainActor.assumeIsolated { self?.render() }
      }
      : nil
  }

  private func wireChrome() {
    chrome.selectWorkspace = { [weak self] id in self?.selectWorkspace(id) }
    list.chats.selectionChanged = { [weak self] count, all in
      guard let self else { return }
      self.chrome.selection = count.map { ($0, all) }
      if let snapshot = self.latestFilterSnapshot {
        let hidden = count != nil || !self.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || self.e2eeGateView.isHidden == false
        self.updateActiveFilterBar(snapshot: snapshot, hidden: hidden)
      }
    }
    chrome.openFilter = { [weak self] tab in self?.presentFilterSheet(initialTab: tab) }
    chrome.clearFilters = { [weak self] in
      guard let self else { return }
      HomeFilterStore.clearAll(for: self.source.state.key)
    }
    chrome.selectScope = { [weak self] scope in
      guard let self else { return }
      if scope == .mine {
        HomeFilterStore.setOwnerIds([], for: self.source.state.key, notify: false)
      }
      HomeScope.store(scope, for: self.source.state.key)
    }
    chrome.markAllRead = { [weak self] in self?.confirmMarkAllRead() }
    chrome.cancelSelection = { [weak self] in self?.list.chats.endSelection() }
    chrome.toggleAll = { [weak self] in self?.list.chats.toggleAll() }
    chrome.deleteSelection = { [weak self] in
      guard let self else { return }
      self.actions.deleteArchives(self.list.chats.selectedArchives, from: self) { [weak self] in
        self?.list.chats.endSelection()
      }
    }
    // The application shell owns these presentations so external links can dismiss them.
    chrome.openSettings = { [weak self] in
      LodyShell.shared.openPage("settings", options: ["present": true], from: self?.parent)
    }
    chrome.openDebug = { [weak self] in LodyShell.shared.openPage("debug", from: self?.parent) }
    // While Schedules fills the regular-width detail column, the list's create action adds a schedule.
    chrome.newSession = { [weak self] in
      guard let self else { return }
      if self.chrome.destination == .schedules { HomeController.current?.newSchedule() } else { self.newSession() }
    }
    chrome.selectDestination = { HomeController.current?.selectTab($0) }
    chrome.searchChanged = { [weak self] text in self?.setQuery(text) }
  }

  func setQuery(_ text: String) {
    guard text != query else { return }
    query = text
    render()
  }

  private func renderSearch(_ term: String, state: SessionListState, catalog: SessionCatalog, archived: Bool) {
    let key = SearchKey(userId: state.userId, workspaceId: state.workspaceId, archived: archived, term: term)
    let input = SearchInput(catalog)
    if requested?.key != key || requested?.input != input {
      requestSearch(term, key: key, input: input, state: state, catalog: catalog)
    }
    // Keep the last completed hits for this query visible while a background refresh runs so live
    // catalog ticks never wipe results to the loading placeholder.
    let current = search.flatMap { $0.key == key ? $0 : nil }
    list.setPlaceholder(String(localized: String.LocalizationValue(current == nil ? "search.placeholder.loading" : "search.placeholder.noMatch"), bundle: .lody))
    setSections(InboxSections.search(catalog, hits: current?.hits ?? InboxSearchHits(), query: term), for: state)
  }

  private func requestSearch(_ term: String, key: SearchKey, input: SearchInput, state: SessionListState, catalog: SessionCatalog) {
    requested = (key, input)
    searchTask?.cancel()
    guard !state.workspaceId.isEmpty else { return }
    let (user, workspace) = (state.userId, state.workspaceId)
    let debounce = searchDebounce
    let runner = runSearch
    searchTask = Task { [weak self] in
      if debounce > .zero { try? await Task.sleep(for: debounce) }
      guard !Task.isCancelled else { return }
      let result: Result<InboxSearchHits, Error>
      do { result = .success(try await runner(user, workspace, term)) }
      catch { result = .failure(error) }
      guard let self, !Task.isCancelled, self.requested?.key == key, self.requested?.input == input else { return }
      let previous = self.search
      let hits: InboxSearchHits
      switch result {
      case .success(let value):
        hits = value
      case .failure:
        LodyToastOverlay.shared.show(message: String(localized: "search.toast.failed", bundle: .lody), kind: .error)
        hits = InboxSections.match(catalog, keyword: term)
      }
      self.search = (key, input, hits)
      if previous?.key != key || previous?.hits != hits { self.render() }
    }
  }

  private nonisolated static func localSearch(userId: String, workspaceId: String, query: String) async throws -> InboxSearchHits {
    try await withCheckedThrowingContinuation { done in
      LocalStore.asyncInteractive {
        done.resume(with: Result {
          Self.hits(try LocalStore.shared.searchInbox(userID: userId, workspaceID: workspaceId, query: query))
        })
      }
    }
  }

  private nonisolated static func hits(_ raw: [String: Any]) -> InboxSearchHits {
    let sessions = (raw["sessions"] as? [[String: Any]] ?? []).compactMap { item -> (id: String, snippet: String?)? in
      guard let id = item["id"] as? String else { return nil }
      return (id, item["snippet"] as? String)
    }.sorted { $0.id < $1.id }
    return InboxSearchHits(projectIds: raw["projectIds"] as? [String] ?? [], sessions: sessions)
  }

  private func syncState(_ state: SessionListState) -> HomeSyncState {
    if !state.connected { return .connecting }
    return state.loading ? .syncing : .live
  }

  /// Web mobile Home's first-run guide: a signed-in, accessible workspace, outside Archived,
  /// with neither a computer nor a conversation. Like web it waits only for the first
  /// loaded, connected catalog of that account/workspace; a later foreground resync or
  /// reconnect keeps it until a computer or conversation appears. Search is excluded by the caller.
  private func shouldShowOnboarding(_ state: SessionListState, scope: PairingScope?) -> Bool {
    let empty = state.catalog.machineIds.isEmpty && state.catalog.sessions.isEmpty
    if !empty || state.key.isEmpty {
      onboardingSettledKey = nil
    } else if !state.loading, state.connected {
      onboardingSettledKey = state.key
    }
    guard let scope, !HomeArchive.shown else { return false }
    if scope.mode == .e2ee, source === SessionSource.live, !E2EESessionStore.shared.isUnlocked(state.workspaceId) { return false }
    if empty, onboardingSettledKey == state.key { return true }
    // A newly registered computer can arrive in the catalog before its pairing status.
    return pairing?.model.keepsGuide == true
  }

  private func listPlaceholder(_ state: SessionListState, filter: HomeChatFilter) -> String {
    if source === SessionSource.live, let workspace = AuthSession.shared.snapshot.account?.workspaces.first(where: { $0.id == state.workspaceId }) {
      switch workspace.resolvedMode {
      case .e2ee:
        if !E2EESessionStore.shared.isUnlocked(state.workspaceId) {
          return E2EEGateStateView.statusTitle(workspaceId: state.workspaceId)
        }
      case .unknown: return String(localized: "workspace.mode.unknown", bundle: .lody)
      case .plaintext: break
      }
    }
    if state.loading { return String(localized: "sessions.placeholder.loading", bundle: .lody) }
    if !state.connected { return String(localized: "sessions.placeholder.offline", bundle: .lody) }
    if !filter.isEmpty && !state.catalog.sessions.isEmpty {
      return String(localized: "home.filter.empty", bundle: .lody)
    }
    let empty = HomeArchive.shown ? "home.archived.empty" : "sessions.placeholder.empty"
    return String(localized: String.LocalizationValue(empty), bundle: .lody)
  }

  // MARK: Filters

  private func resolvedIdentities(for state: SessionListState) -> [String: WorkspaceMember] {
    var identities = members
    if let me = AuthSession.shared.snapshot.account?.user, me.id == state.userId {
      identities[me.id] = identities[me.id] ?? WorkspaceMember(id: me.id, name: me.name, image: me.image)
    }
    return identities
  }

  private func wireFilterBar() {
    activeFilterBar.onTapOwners = { [weak self] in self?.presentFilterSheet(initialTab: .owners) }
    activeFilterBar.onTapMachines = { [weak self] in self?.presentFilterSheet(initialTab: .machines) }
    activeFilterBar.onClearOwners = { [weak self] in
      guard let self else { return }
      HomeFilterStore.setOwnerIds([], for: self.source.state.key)
    }
    activeFilterBar.onClearMachines = { [weak self] in
      guard let self else { return }
      HomeFilterStore.setMachineIds([], for: self.source.state.key)
    }
    activeFilterBar.onClearAll = { [weak self] in
      guard let self else { return }
      HomeFilterStore.clearAll(for: self.source.state.key)
    }
  }

  private func updateActiveFilterBar(snapshot: HomeFilterSheetController.Snapshot, hidden: Bool) {
    let machineById = Dictionary(snapshot.machines.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    let ownerById = Dictionary(snapshot.owners.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    let model = HomeActiveFilterBar.DisplayModel(
      selectedOwners: snapshot.selectedOwnerIds.compactMap { ownerById[$0] },
      selectedMachines: snapshot.selectedMachineIds.compactMap { machineById[$0] }
    )
    let visible = !hidden && model.isActive
    activeFilterBar.apply(model)
    activeFilterBar.isHidden = !visible
    list.chats.topAccessoryHeight = visible ? HomeActiveFilterBar.height : 0
  }

  func presentFilterSheet(initialTab: HomeFilterTab) {
    guard let snapshot = latestFilterSnapshot, snapshot.showsMachines || snapshot.showsOwners else { return }
    let key = snapshot.workspaceKey
    let sheet = HomeFilterSheetController(
      snapshot: snapshot,
      initialTab: initialTab,
      onToggleMachine: { id in HomeFilterStore.toggleMachine(id, for: key) },
      onToggleOwner: { id in HomeFilterStore.toggleOwner(id, for: key) },
      onSelectScope: { scope in
        HomeFilterStore.setOwnerIds([], for: key, notify: false)
        HomeScope.store(scope, for: key)
      },
      onResetAll: { HomeFilterStore.clearAll(for: key) }
    )
    filterSheet = sheet
    let nav = UINavigationController(rootViewController: sheet)
    if traitCollection.horizontalSizeClass == .regular {
      nav.modalPresentationStyle = .formSheet
      nav.preferredContentSize = CGSize(width: 440, height: 560)
    } else if let presentation = nav.sheetPresentationController {
      let fitDetent = UISheetPresentationController.Detent.custom(identifier: .init("homeFilterFit")) { ctx in
        min(ctx.maximumDetentValue, 580)
      }
      presentation.detents = [fitDetent, .large()]
      presentation.prefersGrabberVisible = true
      presentation.prefersScrollingExpandsWhenScrolledToEdge = true
    }
    present(nav, animated: true)
  }

  private func loadViews(_ state: SessionListState) {
    if state.key != viewsKey {
      viewsKey = state.key
      views = [:]
      seenFailures = [:]
    }
    viewsLoad += 1
    let load = viewsLoad
    Task { [weak self] in
      let next = await SessionSource.views(userId: state.userId, workspaceId: state.workspaceId)
      let nextFailures = await SessionSource.seenFailures(userId: state.userId, workspaceId: state.workspaceId)
      guard let self, self.viewsLoad == load, next != self.views || nextFailures != self.seenFailures else { return }
      self.views = next
      self.seenFailures = nextFailures
      self.render()
    }
  }

  private func event(_ name: String, _ body: [String: Any]) {
    guard let id = body["id"] as? String else { return }
    switch name {
    case "rowPress":
      if consume(id) { return }
      let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
      actions.open(id, findQuery: term.isEmpty ? nil : term, from: self)
      // A row stays selected only while its page covers the list; split columns and refusals clear it.
      DispatchQueue.main.async { [weak self] in
        guard let self, !self.leaving else { return }
        self.list.clearSelection()
      }
    case "rowAction":
      guard let action = body["actionId"] as? String else { return }
      if status.perform(action, row: id, from: self) { return }
      actions.perform(action, row: id, from: self)
    case "sectionAction":
      guard let action = body["actionId"] as? String else { return }
      if handleMoreSectionAction(action, sectionId: id) { return }
      status.performSection(action, section: id, from: self)
    default:
      break
    }
  }

  private func handleMoreSectionAction(_ action: String, sectionId: String) -> Bool {
    let more = InboxSections.moreSectionActions
    let state = source.state
    switch action {
    case more.markRead:
      guard let input = lastHomeInput, let section = shownSections.first(where: { $0.id == sectionId }) else { return true }
      let plan = InboxSections.markAllReadPlan(input, owner: lastHomeOwner, sessionIds: Set(section.actionSessionIds))
      performMarkAllRead(plan, in: state)
      return true
    case more.newChat:
      guard sectionId.hasPrefix("group:") else { return true }
      let key = String(sectionId.dropFirst("group:".count))
      if key == InboxSections.chatId {
        newSession(context: "chat")
      } else {
        newSession(projectId: key)
      }
      return true
    case more.archive30, more.archive7, more.archiveAll:
      guard !StatusViewActions.readOnly(state), let layout = shownLayout else { return true }
      let days: Int? = action == more.archive30 ? 30 : action == more.archive7 ? 7 : nil
      let targets = InboxSections.settledArchiveTargets(layout, sessions: lastCatalogSessions, now: StatusViewActions.now, days: days)
      confirmBatchArchive(targets, in: state)
      return true
    case more.archiveProject:
      guard !StatusViewActions.readOnly(state), let section = shownSections.first(where: { $0.id == sectionId }) else { return true }
      let candidates = section.actionSessionIds.filter { id in shownLayout?.index[id]?.canManage ?? true }
      let targets = InboxSections.safeBatchArchiveTargets(candidates: candidates, sessions: lastCatalogSessions)
      confirmBatchArchive(targets, in: state)
      return true
    default:
      return false
    }
  }

  private func confirmBatchArchive(_ targets: [String], in state: SessionListState) {
    guard !archivingBatch, !targets.isEmpty, !StatusViewActions.readOnly(state), source.state.key == state.key else { return }
    let alert = UIAlertController(
      title: String(localized: "home.section.archiveConfirm.title", bundle: .lody),
      message: String.localizedStringWithFormat(String(localized: "home.section.archiveConfirm.message", bundle: .lody), targets.count),
      preferredStyle: .alert
    )
    alert.addAction(UIAlertAction(title: String(localized: "common.cancel", bundle: .lody), style: .cancel))
    alert.addAction(UIAlertAction(title: String(localized: "session.action.archive", bundle: .lody), style: .destructive) { [weak self] _ in
      self?.performBatchArchive(targets, in: state)
    })
    present(alert, animated: true)
  }

  private func performBatchArchive(_ targets: [String], in state: SessionListState) {
    guard !archivingBatch, !targets.isEmpty, !StatusViewActions.readOnly(state), source.state.key == state.key else { return }
    archivingBatch = true
    Task { [weak self, source] in
      var failed = 0
      for id in targets {
        guard source.state.key == state.key, !StatusViewActions.readOnly(source.state) else { break }
        do {
          try await source.write(state.workspaceId, id, .archive(true))
        } catch {
          failed += 1
        }
      }
      guard let self else { return }
      self.archivingBatch = false
      self.render()
      guard source.state.key == state.key else { return }
      LodyToastOverlay.shared.show(
        message: String(localized: failed == 0 ? "home.section.archiveDone" : "home.section.archiveFailed", bundle: .lody),
        kind: failed == 0 ? .neutral : .error
      )
    }
  }

  private func consume(_ id: String) -> Bool {
    // The Chats pseudo-project and the "hidden in this view" lines have no page of their own.
    if id.hasPrefix(InboxSections.hiddenRowPrefix) { return true }
    if id.hasPrefix(InboxSections.moreRowPrefix) {
      let sectionId = String(id.dropFirst(InboxSections.moreRowPrefix.count))
      let step = sectionId == InboxSections.settledId ? InboxSections.settledLimit : InboxSections.previewLimit
      revealedRootsBySection[sectionId, default: 0] += step
      render()
      return true
    }
    if id.hasPrefix(InboxSections.lessRowPrefix) {
      let sectionId = String(id.dropFirst(InboxSections.lessRowPrefix.count))
      revealedRootsBySection.removeValue(forKey: sectionId)
      render()
      return true
    }
    return InboxSections.isChatRow(id)
  }

  private func confirmMarkAllRead() {
    let state = source.state
    let plan = markAllReadPlan
    guard !markingAllRead, !plan.isEmpty, !state.key.isEmpty else { return }
    let title = String(localized: "home.markAllRead.title", bundle: .lody)
    let message: String
    if plan.conversationCount == 1 {
      message = String(localized: "home.markAllRead.message.one", bundle: .lody)
    } else {
      message = String.localizedStringWithFormat(
        String(localized: "home.markAllRead.message.other", bundle: .lody),
        String(plan.conversationCount)
      )
    }
    let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: String(localized: "common.cancel", bundle: .lody), style: .cancel))
    alert.addAction(UIAlertAction(title: String(localized: "home.markAllRead.confirm", bundle: .lody), style: .default) { [weak self] _ in
      self?.performMarkAllRead(plan, in: state)
    })
    present(alert, animated: true)
  }

  func performMarkAllRead(_ plan: InboxSections.MarkAllReadPlan, in state: SessionListState) {
    guard !markingAllRead, !plan.isEmpty, !state.key.isEmpty, source.state.key == state.key else { return }
    markingAllRead = true
    chrome.canMarkAllRead = false
    Task { [weak self, source] in
      var succeeded: [String: Double] = [:]
      var failed = 0
      for receipt in plan.receipts {
        guard source.state.key == state.key else { break }
        do {
          try await source.write(state.workspaceId, receipt.sessionId, .read(receipt.lastReadAt, seenFailedUserMsgId: nil))
          succeeded[receipt.sessionId] = max(succeeded[receipt.sessionId] ?? -.infinity, receipt.lastReadAt)
        } catch {
          failed += 1
        }
      }
      if !succeeded.isEmpty {
        SessionSource.markViewed(userId: state.userId, workspaceId: state.workspaceId, watermarks: succeeded)
      }
      guard let self else { return }
      self.markingAllRead = false
      self.render()
      guard source.state.key == state.key else { return }
      if failed == 0 {
        LodyToastOverlay.shared.show(message: String(localized: "home.markAllRead.done", bundle: .lody), kind: .neutral)
      } else {
        LodyToastOverlay.shared.show(message: String(localized: "home.markAllRead.failed", bundle: .lody), kind: .error)
      }
    }
  }

  private func selectWorkspace(_ id: String) {
    guard NativeHomeFixture.active else {
      CatalogSession.shared.selectWorkspace(id)
      return
    }
    Task { try? await NativeHomeFixture.request("selectWorkspace", ["workspaceId": id]) }
  }

  /// Regular width: which Home destination the detail column shows (the bottom bar's selection).
  func setDestination(_ tab: HomeTab) { chrome.destination = tab }

  func newSession(projectId: String? = nil, context: String? = nil) {
    let state = source.state
    guard let workspace = state.workspace, !state.userId.isEmpty else {
      LodyToastOverlay.shared.show(message: String(localized: "tabs.toast.signInFirst", bundle: .lody), kind: .neutral)
      return
    }
    var params: [String: Any] = ["workspaceId": state.workspaceId, "zoomSourceLabel": String(localized: "tabs.newSession", bundle: .lody)]
    if let projectId { params["projectId"] = projectId }
    if let context { params["context"] = context }
    switch workspace.resolvedMode {
    case .plaintext:
      SessionActions.create(params)
    case .e2ee:
      if E2EESessionStore.shared.isUnlocked(state.workspaceId) {
        SessionActions.create(params)
      } else {
        E2EESessionStore.shared.requestUnlock(workspaceId: state.workspaceId)
        LodyToastOverlay.shared.show(message: E2EEGateStateView.statusTitle(workspaceId: state.workspaceId), kind: .warning)
      }
    case .unknown:
      if source === SessionSource.live { Task { await AuthSession.shared.refreshWorkspaceModes() } }
      LodyToastOverlay.shared.show(message: String(localized: "workspace.mode.unknown", bundle: .lody), kind: .neutral)
    }
  }
}

private struct PairingScope: Equatable {
  let userId: String
  let workspaceId: String
  let mode: WorkspaceContentMode

  init?(_ state: SessionListState) {
    guard !state.key.isEmpty, let mode = state.workspace?.resolvedMode, mode != .unknown else { return nil }
    self.userId = state.userId
    self.workspaceId = state.workspaceId
    self.mode = mode
  }
}
