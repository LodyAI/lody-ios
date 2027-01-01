import LodyCore
import UIKit
import SwiftUI

@MainActor
class SessionController: UIViewController, LodyPageOwnedHeader, UIPopoverPresentationControllerDelegate {
  typealias BrowserRequest = @MainActor (SessionListState, RuntimeContract.SessionPreviewParamsAction, Bool, Bool) async throws -> RuntimeContract.SessionPreviewResult
  let chat = LodyChatView(frame: .zero)
  let source: SessionSource
  let sessionId: String
  /// Local unsent Tab (Web draftTabs); nil once the catalog holds the created session.
  var draftTab: SessionItem?
  var draftTabSubmitted = false
  var draftRestoreToken = 0
  var activeSession: SessionItem? { source.state.catalog.session(sessionId) ?? draftTab }
  var isDraftTab: Bool { draftTab != nil && !draftTabSubmitted && source.state.catalog.session(sessionId) == nil }

  /// Whether this page still owns a cataloged session, a pending Outbox creation, or an unsent draft Tab whose root conversation exists.
  func retainsSession(in state: SessionListState) -> Bool {
    if state.catalog.session(sessionId) != nil { return true }
    if draftTabSubmitted,
       environment.store(state.userId, state.workspaceId)?.snapshot.records.contains(where: { $0.sessionId == sessionId }) == true {
      return true
    }
    guard isDraftTab, let parentId = draftTab?.parentSessionId, !parentId.isEmpty else { return false }
    return state.catalog.session(parentId) != nil
  }
  var environment: SessionSendEnvironment
  /// The page as a drop target for dragged conversations (`SessionController+ReferenceDrop`).
  var referenceDrop: SessionReferenceDropTarget?
  private let feedService: SessionFeedService
  private let findQuery: String
  private lazy var actions = SessionActions(source: source)
  /// Later / Settle / Move to Focus in the More menu, from the runtime's Status view layout.
  lazy var statusActions = StatusViewActions(source: source)
  private(set) var feed: SessionFeed?
  lazy var composerModel = SessionComposerModel(choice: initialChoice, service: environment.composer)
  lazy var control = SessionControl(request: environment.control)
  var sender: SessionSender?
  let planDecision = SessionDecision(.plan)
  let errorRetry = SessionDecision(.retry)
  let itemDetailService: ItemDetailService
  let permissionService: PermissionService
  var permissionGate = SessionPermissionGate()
  weak var subagentPage: SubagentTaskController?
  /// iOS Simulator and Android Emulator previews, independent and possibly both running.
  var devicePreviews: [DevicePlatform: SessionSimulator] = [:]
  /// Most recently opened platform first; the floating preview shows the first that is live.
  var devicePreviewOrder: [DevicePlatform] = []
  weak var simulatorPicker: SimulatorPickerController?
  var connectingBrowser: BrowserPreviewController?
  var browserBusy = false
  var browserCheckTask: Task<Void, Never>?
  let previewCache: SessionPreviewCache
  let requestBrowserPreview: BrowserRequest
  let deviceServices: [DevicePlatform: SimulatorService]
  let pullRequestPage: @MainActor (SessionPullRequest, SessionListState) -> PullRequestController
  weak var processPage: ProcessController?
  weak var tasksPage: TasksController?
  weak var activeProposalSchedulePage: LodyPageController?
  var permissionPage: PermissionController?
  /// The page opened by itself (not from the transcript), so a plan approval can hand it back.
  var permissionOpenedAutomatically = false
  var permissionScope: (userId: String, workspaceId: String)?
  var openingFiles: Set<String> = []
  /// PR pages open from this conversation (`owner/repo#number`, lowercased) until their page closes.
  var openPullRequests: Set<String> = []
  /// Merge-queue flags of those open PR pages, refreshed on every action-bar render.
  var pullRequestQueueWatches: [String: PullRequestQueueWatch] = [:]
  var mentions: MentionCatalogStore?
  var mentionSequence = 0
  var editable = ""
  var editCheck = ""
  /// Whether the last rendered feed was live; edit proposals that could not be read retry on going live.
  var proposalsLive = false
  /// Debug fixtures without a live computer still show the sign-in action.
  var fixtureSignIn = false
  var rendered: [String: String] = [:]
  var infoBar: SessionInfoBar?
  var githubOperation: String?
  var githubScope = ""
  var githubUpdates = SessionPullRequestUpdates()
  var githubSettle: Task<Void, Never>?
  var optionsRefresh: Task<Void, Never>?
  var pendingRoleRefresh = false
  var connectingShown = false
  var connectingTask: Task<Void, Never>?
  let displayErrorScheduler = AutoRefreshScheduler(policy: .transientRead)
  /// The open run-config sheet, refreshed when the computer's options arrive.
  weak var runConfigSheet: CreateRunConfigSheetController?
  private let initialChoice: ModelChoice?
  private var observers: [NSObjectProtocol] = []
  private var findToken = 0
  private var listed = false
  private let moreButton = SessionMoreMenuButton(type: .system)
  private let moreMenuAnchor = UIView()
  private let backButton = UIButton(type: .system)
  private var activeDepartureTransitions: Set<UUID> = []
  private let sidebarButton = UIButton(type: .system)
  private var sidebarAction: UIAction?
  private let pageHeader = UIStackView()
  private let sideRail = UIStackView()
  private let rootView = SessionRootView()
  private var usingSideRail = false
  private var defaultHeaderConstraints: [NSLayoutConstraint] = []
  private var topBarHeaderConstraints: [NSLayoutConstraint] = []
  private var topBarHeaderTop: NSLayoutConstraint?
  private var topBarHeaderLeading: NSLayoutConstraint?
  private var topBarHeaderWidth: NSLayoutConstraint?
  private var currentTopHeaderFrame: CGRect?
  var sideRailEnvironment: (() -> LodyVerticalBarRail.Environment)?
  private lazy var tabsButton: DirectoryTabsButton = {
    let button = DirectoryTabsButton()
    button.addAction(UIAction { [weak self] _ in self?.presentTabs() }, for: .touchUpInside)
    return button
  }()
  private var tabViews: [String: Double] = [:]
  private var tabSeenFailures: [String: String] = [:]
  private var tabViewsKey = ""
  private var tabViewsLoad = 0
  private var browsingVisible = false
  var isQueueEditVisible: Bool { browsingVisible }
  let queueEditState = SessionQueueEditState()
  lazy var automationStore = SessionAutomationStore()
  weak var automationDetailSheet: SessionAutomationDetailController?
  weak var automationSettingsSheet: SessionAutomationSettingsController?
  var navigationVisit = UUID()
  var renderedEntries: String?
  private var memberScope = ""
  private var memberTask: Task<Void, Never>?
  var copyService = SessionCopyService.live
  var shareImageLoading = false
  weak var shareImageSheet: ChatShareImageController?
  var pendingOwner: (sessionId: String, userId: String)?
  /// Read receipts already sent from this page, by session, so each render does not resend them.
  private var sentReadReceipts: [String: Double] = [:]
  /// Latched once before `markViewed()` clears unread state so unread openings anchor to the last user bubble.
  private var capturedEntryUnread = false
  private var sentSeenFailures: [String: String] = [:]
  var lastCreationRuntimeLive = false
  private struct OperationMaps {
    let titles: [String: String]
    let agentTypes: [String: String]
    let cliTypes: [String: String]
    let roleIds: [String: String]
    let roots: [String: String]
    let opened: Set<String>

    static func build(sessions: [SessionItem]) -> OperationMaps {
      let count = sessions.count
      var indexed: [String: SessionItem] = [:]
      indexed.reserveCapacity(count)
      var agentTypes: [String: String] = [:]
      agentTypes.reserveCapacity(count)
      var cliTypes: [String: String] = [:]
      cliTypes.reserveCapacity(count)
      var roleIds: [String: String] = [:]
      roleIds.reserveCapacity(count)
      var opened: Set<String> = []
      for session in sessions {
        if indexed[session.id] == nil {
          indexed[session.id] = session
          agentTypes[session.id] = session.agentType
          cliTypes[session.id] = session.cliType
          if let roleId = session.agentRoleId, !roleId.isEmpty {
            roleIds[session.id] = roleId
          }
        }
        if session.parentSessionId == nil && session.openedBySessionId != nil {
          opened.insert(session.id)
        }
      }
      var titles: [String: String] = [:]
      titles.reserveCapacity(count)
      var roots: [String: String] = [:]
      roots.reserveCapacity(count)
      for (id, session) in indexed {
        guard !session.archived, session.childSessionPlacement != "side-panel" else { continue }
        if let parent = session.parentSessionId {
          guard let root = indexed[parent], !root.archived, root.parentSessionId == nil,
            root.childSessionPlacement != "side-panel" else { continue }
          titles[id] = session.title
          roots[id] = parent
        } else {
          titles[id] = session.title
          roots[id] = id
        }
      }
      return OperationMaps(titles: titles, agentTypes: agentTypes, cliTypes: cliTypes, roleIds: roleIds, roots: roots, opened: opened)
    }
  }
  private static var sharedOperationMaps: (key: SessionListState.ListKey, maps: OperationMaps)?
  private var appliedOperationMapsKey: SessionListState.ListKey?
  private var operationRoleIds: [String: String] = [:]

  init(sessionId: String, findQuery: String = "", choice: ModelChoice? = nil, source: SessionSource = .live,
       feed: SessionFeedService = .live, environment: SessionSendEnvironment = .live, permission: PermissionService = .live,
       itemDetail: ItemDetailService? = nil, simulator: SimulatorService? = nil, emulator: SimulatorService? = nil,
       pullRequest: @escaping @MainActor (SessionPullRequest, SessionListState) -> PullRequestController = SessionController.livePullRequest,
       browser: BrowserRequest? = nil,
       previewCache: SessionPreviewCache = .shared,
       draftTab: SessionItem? = nil) {
    self.draftTab = draftTab
    self.previewCache = previewCache
    requestBrowserPreview = browser ?? { state, action, restart, stopProcess in
      guard let runtime = DataRuntime.current, runtime.workspace == state.workspaceId, runtime.userId == state.userId else { throw OutboxError.scopeExpired }
      return try await runtime.perform(RuntimeContract.Calls.SessionPreview.self, .init(sessionId: sessionId, userId: state.userId, action: action, restart: restart ? true : nil, stopProcess: stopProcess ? true : nil))
    }
    self.sessionId = sessionId
    self.findQuery = findQuery
    self.source = source
    self.environment = environment
    permissionService = permission
    itemDetailService = itemDetail ?? .live(sessionId: sessionId)
    var services: [DevicePlatform: SimulatorService] = [:]
    services[.ios] = simulator
    services[.android] = emulator
    deviceServices = services
    pullRequestPage = pullRequest
    initialChoice = choice
    feedService = feed
    super.init(nibName: nil, bundle: nil)
  }

  convenience init(params: [String: Any]) {
    let keys = ["modelId", "effort", "modeId"]
    var choice: ModelChoice?
    if keys.contains(where: { params[$0] is String }) {
      choice = ModelChoice(modelId: params["modelId"] as? String, effort: params["effort"] as? String, modeId: params["modeId"] as? String)
    }
    let sessionId: String
    if let id = params["sessionId"] as? String { sessionId = id }
    else { sessionId = (params["session"] as! [String: Any])["id"] as! String }
    self.init(sessionId: sessionId, findQuery: params["findQuery"] as? String ?? "", choice: choice)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    memberTask?.cancel()
    githubSettle?.cancel()
    optionsRefresh?.cancel()
    connectingTask?.cancel()
    displayErrorScheduler.cancel()
    browserCheckTask?.cancel()
    queueEditState.leaseTask?.cancel()
    automationStore.stop()
    feed?.finish()
    for store in devicePreviews.values where !previewCache.isDeviceCached(store) { store.finish() }
    if sender != nil { environment.foreground(sessionId, false) }
    for observer in observers { NotificationCenter.default.removeObserver(observer) }
  }

  var queuedMessageBehavior: String { LodyPreferences.queuedMessageBehavior }
  var persistsDraft: Bool { true }
  /// Browser preview, simulator and emulator icons for the action bar; preview fixtures override them.
  var resourceItems: [[String: Any]] { [browserItem, deviceItem(.ios), deviceItem(.android)].compactMap { $0 } }
  func adjustComposer(_ state: inout [String: Any]) {}

  // The chat binds its title and scroll edges to its nearest controller; the shell page shows this item.
  override var navigationItem: UINavigationItem { parent?.navigationItem ?? super.navigationItem }

  override var prefersStatusBarHidden: Bool {
    #if compiler(>=6.4)
    if #available(iOS 27.1, *) {
      let effectiveTraits = viewIfLoaded?.window?.traitCollection ?? traitCollection
      return effectiveTraits.horizontalSizeClass == .compact && effectiveTraits.verticalBarEdge != .unspecified
    }
    #endif
    return false
  }

  #if compiler(>=6.4)
  @available(iOS 27.1, *)
  override var preferredVerticalBarBehavior: UIVerticalBarBehavior {
    let effectiveTraits = viewIfLoaded?.window?.traitCollection ?? traitCollection
    return effectiveTraits.horizontalSizeClass == .compact ? .disabled : .automatic
  }
  #endif

  override func loadView() {
    rootView.onReservedRegionsChanged = { [weak self] in self?.view.setNeedsLayout() }
    view = rootView
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    chat.pageOwnsHeader = true
    view.backgroundColor = .lodyBackground
    view.addSubview(chat)
    installPageHeader()
    installKeyboardProbe()
    #if compiler(>=6.4)
    if #available(iOS 27.1, *) {
      registerForTraitChanges(UITraitCollection.systemTraitsAffectingVerticalBarEdge) { (self: SessionController, _) in
        self.setNeedsStatusBarAppearanceUpdate()
        self.view.setNeedsLayout()
      }
      registerForTraitChanges([UITraitHorizontalSizeClass.self]) { (self: SessionController, _) in
        self.setNeedsStatusBarAppearanceUpdate()
        self.setNeedsUpdateOfVerticalBarConfiguration()
        self.view.setNeedsLayout()
      }
    }
    #endif
    wireEvents()
    installReferenceDrop()
    find(query: findQuery, keyboard: false)
    wireSendEvents()
    wireDecisionEvents()
    wireRouteEvents()
    chat.onPreview = { [weak self] body in
      if let action = body["action"] as? String { self?.contextAction(action) }
    }
    chat.onAutomationNotePress = { [weak self] note in
      self?.presentAutomationDetail(note)
    }
    chat.onAutomationNoteResume = { [weak self] _ in
      self?.handleAutomationResume()
    }
    chat.onAutomationNoteSecondaryAction = { [weak self] note in
      self?.handleAutomationSecondaryAction(note)
    }
    automationStore.onChange = { [weak self] in
      guard let self else { return }
      self.renderAutomationNotes()
      self.renderComposer()
      self.automationDetailSheet?.reload()
      self.automationSettingsSheet?.reload()
    }
    wireMentionEvents()
    observers = (source.changes + [UIApplication.didBecomeActiveNotification, UIApplication.didEnterBackgroundNotification, .lodyPreferencesDidChange, .lodyWorkspaceRoleDidChange, .lodyWorkspaceEncryptionObserved]).map { name in
      NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
        let activated = note.name == UIApplication.didBecomeActiveNotification
        let backgrounded = note.name == UIApplication.didEnterBackgroundNotification
        let viewsChanged = note.name == .lodySessionViewsDidChange
        MainActor.assumeIsolated {
          if viewsChanged { self?.loadTabViews() }
          if backgrounded {
            self?.stopQueueEditLeaseRenewal()
            self?.feed?.setAutoReconnectActive(false)
            self?.displayErrorScheduler.cancel()
            self?.automationStore.stop()
            return
          }
          self?.render()
          if activated {
            self?.markViewed()
            self?.chat.rereadProposals()
            self?.updateQueueEditLeaseRenewal()
            if let self, self.isQueueEditVisible {
              self.feed?.setAutoReconnectActive(!self.isDraftTab)
              self.rearmDisplayErrorIfNeeded()
            }
          }
        }
      }
    }
    observers.append(observeCreationOptions())
    observers.append(observeAgentRoles())
    observers.append(observeMcpCatalog())
    observers.append(observePromptSuggestions())
    render()
  }

  override func viewIsAppearing(_ animated: Bool) {
    super.viewIsAppearing(animated)
    updatePageBack()
    browsingVisible = true
    NotificationCenter.default.post(name: LodyScrollEdges.ownerChanged, object: self)
    let slug = source.state.workspace?.slug ?? ""
    PushNotifications.shared.visibleRoute = slug.isEmpty ? "" : "/\(slug)/sessions/\(sessionId)"
    markViewed()
    // Returning from the schedule editor (Open) or another page may have changed an edit proposal's schedule.
    chat.rereadProposals()
    feed?.setAutoReconnectActive(!isDraftTab)
    rearmDisplayErrorIfNeeded()
    renderAutomation()
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    if activeDepartureCoordinator() == nil {
      activeDepartureTransitions.removeAll()
    }
    updatePageBack()
    feed?.resume()
    view.setNeedsLayout()
    renderPermission()
    updateQueueEditLeaseRenewal()
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    if let coordinator = activeDepartureCoordinator() {
      let token = UUID()
      activeDepartureTransitions.insert(token)
      let scheduled = coordinator.animate(alongsideTransition: nil) { [weak self] context in
        guard let self else { return }
        if context.isCancelled {
          // UIKit may restore navigation/split hierarchy immediately after the completion block.
          DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.activeDepartureTransitions.remove(token)
            self.updatePageBack()
            self.updateSideRail()
          }
        } else {
          self.activeDepartureTransitions.remove(token)
        }
      }
      if !scheduled {
        activeDepartureTransitions.remove(token)
      }
    }
    #if DEBUG || targetEnvironment(simulator)
    if LodyUIVerify.enabled, let coordinator = transitionCoordinator ?? parent?.transitionCoordinator,
       coordinator.isInteractive {
      let probe = SessionHeaderTransitionProbe(page: view, controls: [backButton, chat.titleButton, moreButton], coordinator: coordinator)
      coordinator.animate(alongsideTransition: nil) { context in probe.finish(cancelled: context.isCancelled) }
    }
    #endif
    browsingVisible = false
    MessageSpeaker.shared.stop()
    stopQueueEditLeaseRenewal()
    feed?.setAutoReconnectActive(false)
    displayErrorScheduler.cancel()
    automationStore.stop()
    navigationVisit = UUID()
    PushNotifications.shared.visibleRoute = ""
    if SettingsPage.leaving(self) {
      permissionPage?.update(nil, ready: true)
      processPage?.navigationController?.presentingViewController?.dismiss(animated: false)
    }
  }

  func render() {
    guard isViewLoaded else { return }
    let state = source.state
    if state.key != memberScope {
      memberTask?.cancel()
      memberScope = state.key
      chat.members = [:]
      if source === SessionSource.live, !LodyUIVerify.enabled, !state.key.isEmpty {
        memberTask = Task { [weak self] in
          await WorkspaceMembers.load(userId: state.userId, workspaceId: state.workspaceId) { [weak self] members in
            guard let self, self.source.state.key == state.key else { return }
            self.chat.members = members
            if self.activeSession != nil {
              self.render()
            }
          }
        }
      }
    }
    if state.catalog.session(sessionId) != nil {
      draftTab = nil
    } else if !state.loading, draftTab != nil, !retainsSession(in: state) {
      draftTab = nil
      listed = true
    }
    if let activeSelection = chat.shareSelection {
      let validScope = state.userId == activeSelection.userId
        && state.workspaceId == activeSelection.workspaceId
        && sessionId == activeSelection.sessionId
        && WorkspaceModePins.shared.mode(activeSelection.workspaceId) == .plaintext
        && activeSession?.isTabClosed != true
      if !validScope {
        chat.endShareSelection()
        shareImageSheet?.navigationController?.presentingViewController?.dismiss(animated: false)
      }
    }
    guard let session = activeSession else {
      permissionPage?.update(nil, ready: true)
      if listed, !state.loading { LodyShell.shared.close(from: self) }
      return
    }
    let draft = isDraftTab
    if !draft { listed = true }
    if tabViewsKey != state.key {
      tabViewsKey = state.key
      tabViews = [:]
      tabSeenFailures = [:]
      loadTabViews()
    }
    let cacheKey = state.listKey
    let tabsProjection = resolvedDirectoryTabs(for: session, state: state, draft: draft)
    if !draft {
      if !capturedEntryUnread {
        capturedEntryUnread = true
        let rowUnread = !session.isAttachedConversation && !session.isTabClosed && !session.archived && statusActions.row(sessionId)?.unread == true
        if findQuery.isEmpty, SessionRows.needsEmphasis(session) || rowUnread {
          chat.anchorUnreadLastUser = true
        }
      }
      markViewed(state: state, session: session, tabs: tabsProjection)
      prepareSimulator(state, session)
      startFeed(state)
    }
    chat.setAttachmentContext(Self.json(["workspaceId": state.workspaceId, "sessionId": sessionId]))
    let signIn = !draft && (fixtureSignIn || state.presence.status(of: session.machineId) == "online" && !session.archived
      && SessionDecision.canAuthenticate(session, capabilities: state.catalog.machineCapabilities[session.machineId]))
    if chat.proposalUserID != state.userId || chat.agentSignInAvailable != signIn {
      chat.proposalUserID = state.userId
      chat.agentSignInAvailable = signIn
      chat.applyRows()
    }
    chat.setNavigationTitle(session.title)
    let tabs = tabsProjection.open
    if session.isSideChat {
      let owner = state.catalog.session(tabsProjection.rootId)?.title ?? ""
      let caption = [String(localized: "session.sideChat.title", bundle: .lody), owner].filter { !$0.isEmpty }
      chat.setDirectoryTabs(caption.joined(separator: " · "), symbol: "")
    } else {
      chat.setDirectoryTabs("", symbol: "")
      chat.setNavigationMachine(state.catalog.machineNames[session.machineId] ?? "")
    }
    chat.setNavigationMachineState(composerModel.navigationStatus(
      machine: session.machineId, presence: state.presence.status(of: session.machineId)))
    let viewedTabs = (tabs + tabsProjection.sideChats).map { session in
      var viewed = session
      if let at = tabViews[session.id] { viewed.lastViewedMessageAt = max(viewed.lastViewedMessageAt ?? -.infinity, at) }
      if let seen = tabSeenFailures[session.id] { viewed.localSeenFailedUserMsgId = seen }
      return viewed
    }
    // A Side Chat has no list row, so this button is also where its waiting request shows.
    tabsButton.setUnread(DirectoryTabs.hasBackgroundUnread(viewedTabs, currentId: sessionId)
      || tabsProjection.sideChats.contains { $0.id != sessionId && SessionState($0) == .attention })
    tabsButton.accessibilityLabel = String(format: String(localized: "session.tabs.count", bundle: .lody), viewedTabs.count)
    // The trailing directory button opens the panel below the header.
    directoryTabs = tabs
    sideChats = tabsProjection.sideChats
    closedDirectoryTabs = tabsProjection.closed
    if let panel = ChatTabsOverlay.shown(in: (parent ?? self).view) {
      panel.state.tabs = tabItems(directoryTabs)
      panel.state.sideChats = tabItems(sideChats)
      panel.state.closed = tabItems(closedDirectoryTabs)
    }
    chat.setTitleMenu("[]")
    chat.mentionRepository = session.projectId.hasPrefix("github:") ? String(session.projectId.dropFirst(7)) : ""
    if let cacheKey, appliedOperationMapsKey == cacheKey, chat.operationCurrentID == sessionId {
      // Catalog sessions have not changed since this page applied the operation maps.
    } else {
      let maps: OperationMaps
      if let cacheKey, let cached = Self.sharedOperationMaps, cached.key == cacheKey {
        maps = cached.maps
      } else {
        maps = OperationMaps.build(sessions: state.catalog.sessions)
        if let cacheKey { Self.sharedOperationMaps = (cacheKey, maps) }
      }
      appliedOperationMapsKey = cacheKey
      let roleBadges = Self.resolveRoleBadges(roleIds: maps.roleIds, roles: composerModel.loadedRoles)
      operationRoleIds = maps.roleIds
      if chat.operationCurrentID != sessionId || chat.operationTitles != maps.titles || chat.operationAgentTypes != maps.agentTypes || chat.operationCLITypes != maps.cliTypes || chat.operationRoleBadges != roleBadges || chat.operationRoots != maps.roots || chat.operationOpened != maps.opened {
        chat.operationCurrentID = sessionId
        chat.operationRoots = maps.roots
        chat.operationOpened = maps.opened
        chat.operationAgentTypes = maps.agentTypes
        chat.operationCLITypes = maps.cliTypes
        chat.operationRoleBadges = roleBadges
        chat.operationTitles = maps.titles
        chat.applyRows()
      }
    }
    syncOperationRoleBadges()
    renderMentions(state, session)
    renderFeed(session)
    renderAutomation()
    updateHeaderButtons()
  }

  private static func resolveRoleBadges(
    roleIds: [String: String],
    roles: [RuntimeContract.AgentRoleItem]
  ) -> [String: ChatSessionRoleBadge] {
    guard !roleIds.isEmpty, !roles.isEmpty else { return [:] }
    let byId = Dictionary(roles.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    var result: [String: ChatSessionRoleBadge] = [:]
    for (sessionId, roleId) in roleIds {
      guard let role = byId[roleId] else { continue }
      let name = role.name.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !name.isEmpty else { continue }
      result[sessionId] = ChatSessionRoleBadge(name: name, emoji: role.emoji)
    }
    return result
  }

  func syncOperationRoleBadges() {
    let badges = Self.resolveRoleBadges(roleIds: operationRoleIds, roles: composerModel.loadedRoles)
    guard chat.operationRoleBadges != badges else { return }
    chat.operationRoleBadges = badges
    chat.applyRows()
  }

  private func startFeed(_ state: SessionListState) {
    guard !state.userId.isEmpty, !state.workspaceId.isEmpty else { return }
    startSender(state)
    if feed == nil {
      let feed = SessionFeed(sessionId: sessionId, userId: state.userId, workspaceId: state.workspaceId, service: feedService)
      feed.changed = { [weak self] in
        guard let self, let session = self.source.state.catalog.session(self.sessionId) else { return }
        self.renderFeed(session)
      }
      self.feed = feed
    }
    // Defer remote stream watch until `createSession` finishes so opening a newly submitted chat
    // does not hit 404 and enter exponential backoff before the stream exists.
    if sender?.record?.creation == nil, activeSession?.pending != true || sender?.record != nil, let feed, !feed.watching {
      feed.start()
      if browsingVisible && !isDraftTab {
        feed.setAutoReconnectActive(true)
      }
    }
  }

  private func renderFeed(_ session: SessionItem) {
    let state = feed?.state ?? SessionFeedState()
    let pagingChanged = chat.remoteHasEarlierHistory != state.historyHasMore || chat.remoteHistoryLoading != state.historyLoading
    chat.remoteHasEarlierHistory = state.historyHasMore
    chat.remoteHistoryLoading = state.historyLoading
    chat.updateHistoryHeader()
    if session.isTabClosed {
      chat.setEntries("[]")
      renderedEntries = nil
      chat.setEmptyText(String(localized: "session.tabs.allClosed", bundle: .lody))
      chat.setTabClosed(true)
      chat.scheduleUpdate()
      return
    }
    chat.setTabClosed(false)
    chat.setQueuedItems(
      state.queuedMessages,
      transcriptEntryIDs: state.transcript.entryIds,
      authoritative: state.status == "live" || state.controlReady || !state.queuedMessages.isEmpty
    )
    reconcileOptimisticQueueRemovals(with: state.queuedMessages)
    reconcileQueueEdit(ready: state.status == "live" || state.controlReady, items: state.queuedMessages)
    renderComposer(session, state)
    if !isDraftTab { renderPermission() }
    chat.setEmptyText(String(localized: String.LocalizationValue(isDraftTab || state.status == "live" ? "chat.empty.prompt" : "chat.empty.loading"), bundle: .lody))
    let feedLive = state.status == "live"
    guard state.entriesJSON != renderedEntries else {
      if feedLive { chat.markEntriesSynchronized() }
      if pagingChanged { chat.scheduleUpdate() }
      return
    }
    renderedEntries = state.entriesJSON
    processPage?.update(state.entriesJSON, animate: state.isLiveUpdate)
    tasksPage?.update(state.entriesJSON)
    updateDetails(state.entriesJSON)
    chat.setEntries(state.entriesJSON, animate: state.isLiveUpdate, synced: feedLive)
    chat.scheduleUpdate()
  }

  private func projectName(_ session: SessionItem, catalog: SessionCatalog) -> String {
    if SessionRows.isChat(session.projectId) { return String(localized: "inbox.section.chat", bundle: .lody) }
    return catalog.projects.first { $0.id == session.projectId }?.name ?? ""
  }

  /// The conversation's Tabs (itself first), for the directory panel.
  private var directoryTabs: [SessionItem] = []
  private var sideChats: [SessionItem] = []
  private var closedDirectoryTabs: [SessionItem] = []
  private var changingTab = false
  var startingSideChat = false

  private struct DirectoryTabsCacheKey: Equatable {
    let list: SessionListState.ListKey
    let sessionId: String
    let draftSession: SessionItem?
  }

  private var cachedDirectoryTabs: (key: DirectoryTabsCacheKey, projection: DirectoryTabs.Projection)?

  private func resolvedDirectoryTabs(
    for session: SessionItem,
    state: SessionListState,
    draft: Bool
  ) -> DirectoryTabs.Projection {
    let cacheKey = state.listKey.map {
      DirectoryTabsCacheKey(list: $0, sessionId: session.id, draftSession: draft ? session : nil)
    }
    if let cacheKey, let cached = cachedDirectoryTabs, cached.key == cacheKey {
      return cached.projection
    }
    let tabSessions = draft ? state.catalog.sessions + [session] : state.catalog.sessions
    let projection = DirectoryTabs.project(current: session, all: tabSessions)
    if let cacheKey {
      cachedDirectoryTabs = (cacheKey, projection)
    }
    return projection
  }

  private func tabItems(_ tabs: [SessionItem]) -> [ChatTabItem] {
    let state = source.state
    return tabs.map { session in
      var viewed = session
      if let at = tabViews[session.id] { viewed.lastViewedMessageAt = max(viewed.lastViewedMessageAt ?? -.infinity, at) }
      if let seen = tabSeenFailures[session.id] { viewed.localSeenFailedUserMsgId = seen }
      let current = session.id == sessionId
      // The current Tab is where a drop lands; a draft Tab is not in the catalog yet.
      let reference = current ? nil : SessionReferenceDrag(state.catalog.session(session.id), state: state)
      return ChatTabItem(id: session.id, title: session.title, attention: Attention(viewed), current: current, reference: reference)
    }
  }

  /// Closing a Side Chat also stops its agent, which can take a while; neither the page nor the
  /// panel waits for it. A failed close brings the row back.
  private func closeSideChat(_ id: String) {
    let (source, workspace) = (source, source.state.workspaceId)
    let overlay = ChatTabsOverlay.shown(in: (parent ?? self).view)
    if id == sessionId {
      overlay?.close()
      goBack()
    } else {
      overlay?.state.sideChats.removeAll { $0.id == id }
    }
    Task { [weak self] in
      do { try await source.write(workspace, id, .tabClosed(true)) }
      catch {
        LodyToastOverlay.shared.show(message: String(localized: "session.tabs.changeFailed", bundle: .lody), kind: .error)
      }
      self?.render()
    }
  }

  private func setTabClosed(_ id: String, closed: Bool) {
    guard !changingTab else { return }
    if closed, source.state.catalog.session(id)?.isSideChat == true { return closeSideChat(id) }
    let workspace = source.state.workspaceId
    let before = directoryTabs
    let index = before.firstIndex { $0.id == id }
    let next = index.flatMap { index in before.dropFirst(index + 1).first ?? before.prefix(index).last }
    let overlay = ChatTabsOverlay.shown(in: (parent ?? self).view)
    if isDraftTab, id == sessionId, closed {
      overlay?.close {
        if let next { self.titleMenuSelected("tab:" + next.id) }
        else { self.goBack() }
      }
      return
    }
    changingTab = true
    overlay?.state.busy = id
    Task { [weak self] in
      guard let self else { return }
      defer { self.changingTab = false; overlay?.state.busy = nil }
      do {
        try await self.source.write(workspace, id, .tabClosed(closed))
        guard self.source.state.workspaceId == workspace, self.view.window != nil, overlay?.window != nil else { return }
        self.render()
        if !closed {
          overlay?.close {
            if id == self.sessionId { self.render() }
            else { self.titleMenuSelected("tab:" + id) }
          }
        } else if id == self.sessionId, let next {
          overlay?.close { self.titleMenuSelected("tab:" + next.id) }
        }
      } catch {
        LodyToastOverlay.shared.show(message: String(localized: "session.tabs.changeFailed", bundle: .lody), kind: .error)
      }
    }
  }

  /// The directory panel grows from its toolbar button; selection, creation and history stay together.
  private func presentTabs(showClosed: Bool = false) {
    let host: UIViewController = parent ?? self
    if let shown = ChatTabsOverlay.shown(in: host.view) {
      if shown.isUserInteractionEnabled { return shown.close() }
      shown.close()
    }
    guard host.presentedViewController == nil else { return }
    let items = tabItems(directoryTabs)
    let state = ChatTabsState(tabs: items, sideChats: tabItems(sideChats), closed: tabItems(closedDirectoryTabs))
    state.showingClosed = showClosed
    weak var overlay: ChatTabsOverlay?
    let panel = ChatTabsPanel(
      state: state,
      onSelect: { [weak self] id in
        overlay?.close { self?.titleMenuSelected("tab:" + id) }
      },
      onClose: { [weak self] in self?.setTabClosed($0, closed: true) },
      onRestore: { [weak self] in self?.setTabClosed($0, closed: false) }
    )
    // Hide without removing the panel, which holds the drag source, so UIKit keeps the lift alive.
    state.onReferenceDrag = { overlay?.stepAsideForDrop() }
    overlay = ChatTabsOverlay.present(panel, tabs: items.count, in: host, source: tabsButton.isHidden ? chat.tabsAnchorView : tabsButton)
  }

  /// Opens a local draft Tab in the current working directory (matching Web's draftTabs):
  /// no remote write happens until the user sends the first message.
  func createTab() {
    let state = source.state
    guard let current = activeSession,
          E2EESessionStore.shared.allowsWorkspaceContent(
            state.workspaceId,
            mode: state.workspace?.resolvedMode ?? .unknown
          ) else { return }
    let rootId = DirectoryTabs.root(current, all: state.catalog.sessions)
    let owner = state.catalog.session(rootId) ?? current
    guard !owner.archived else { return }
    let seed = current.cliType.isEmpty ? owner : current
    let initialChoice = current.cliType.isEmpty ? nil : composerModel.active
    let draft = SessionItem(
      id: UUID().uuidString.lowercased(),
      title: String(localized: "session.tabs.defaultTitle", bundle: .lody),
      status: "idle",
      archived: false,
      isTabClosed: false,
      pinned: false,
      userId: state.userId.isEmpty ? owner.userId : state.userId,
      agentConfigId: seed.agentConfigId,
      projectId: owner.projectId,
      createdAt: CreateDraftRecord.now(),
      parentSessionId: rootId,
      branchName: owner.branchName,
      baseBranch: owner.baseBranch,
      machineId: owner.machineId,
      cliType: seed.cliType,
      agentType: seed.agentType,
      projectRun: owner.projectRun,
      pending: true
    )
    if HomeController.current != nil {
      LodyShell.shared.openDraftTabFromExternal(draft, choice: initialChoice)
    } else {
      let page = SessionController(sessionId: draft.id, choice: initialChoice, source: source, draftTab: draft)
      LodyShell.shared.pushRootNative(page, title: "")
    }
  }

  override func viewSafeAreaInsetsDidChange() {
    super.viewSafeAreaInsetsDidChange()
    view.setNeedsLayout()
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    updatePageBack()
    updateSideRail()
  }

  private func updateHeaderButtons() {
    moreButton.isHidden = isDraftTab && closedDirectoryTabs.isEmpty
    tabsButton.isHidden = directoryTabs.count <= 1 && sideChats.isEmpty
    tabsButton.largeContentTitle = tabsButton.accessibilityLabel
    updateSideRail()
  }

  private func installKeyboardProbe() {
    let probe = UIView()
    probe.isHidden = true
    probe.isUserInteractionEnabled = false
    probe.isAccessibilityElement = false
    probe.accessibilityElementsHidden = true
    probe.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(probe)
    rootView.ignoredAccessibilityViews.insert(ObjectIdentifier(probe))
    NSLayoutConstraint.activate([
      probe.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      probe.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      probe.topAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
      probe.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])
  }

  private func updateSideRail() {
    guard isViewLoaded else { return }
    let visibleCount = (backButton.isHidden ? 0 : 1) + (tabsButton.isHidden ? 0 : 1) + (moreButton.isHidden ? 0 : 1)
    let env: LodyVerticalBarRail.Environment
    if let sideRailEnvironment {
      env = sideRailEnvironment()
    } else {
      var systemHasVerticalBar = false
      var occlusions = rootView.occlusions
      var divisions = rootView.divisions
      #if compiler(>=6.4)
      if #available(iOS 27.1, *) {
        let verticalBarDisabled = preferredVerticalBarBehavior == .disabled
        systemHasVerticalBar = !verticalBarDisabled && traitCollection.verticalBarEdge != .unspecified
        let liveOcclusions = view.reservedRegions(kind: .occlusion).map(\.frame)
        let liveDivisions = view.reservedRegions(kind: .division).map(\.frame)
        if !liveOcclusions.isEmpty || !occlusions.isEmpty { occlusions = liveOcclusions }
        if !liveDivisions.isEmpty || !divisions.isEmpty { divisions = liveDivisions }
      }
      #endif
      env = LodyVerticalBarRail.Environment(
        systemHasVerticalBar: systemHasVerticalBar,
        occlusions: occlusions,
        divisions: divisions,
        keyboardFrame: view.keyboardLayoutGuide.layoutFrame
      )
    }
    let placement = LodyVerticalBarRail.placement(
      in: view.bounds,
      systemHasVerticalBar: env.systemHasVerticalBar,
      safeArea: view.safeAreaInsets,
      occlusions: env.occlusions,
      divisions: env.divisions,
      keyboardFrame: env.keyboardFrame,
      itemCount: visibleCount
    )
    applySideRail(placement: placement)

    let cornerH: CGRect
    if #available(iOS 26.0, *) {
      cornerH = view.layoutGuide(for: .safeArea(cornerAdaptation: .horizontal)).layoutFrame
    } else {
      cornerH = view.safeAreaLayoutGuide.layoutFrame
    }
    let topHeaderFrame = LodyVerticalBarRail.topBarHeaderPlacement(
      in: view.bounds,
      systemHasVerticalBar: env.systemHasVerticalBar,
      safeArea: view.safeAreaInsets,
      cornerAdaptedHorizontal: cornerH,
      occlusions: env.occlusions
    )
    applyTopBarHeader(frame: topHeaderFrame)
  }

  private func applyTopBarHeader(frame: CGRect?) {
    guard frame != currentTopHeaderFrame else { return }
    currentTopHeaderFrame = frame
    if let frame {
      NSLayoutConstraint.deactivate(defaultHeaderConstraints)
      topBarHeaderTop?.constant = frame.minY
      topBarHeaderLeading?.constant = frame.minX
      topBarHeaderWidth?.constant = frame.width
      NSLayoutConstraint.activate(topBarHeaderConstraints)
      chat.pageHeaderSitsInTopSafeArea = true
    } else {
      NSLayoutConstraint.deactivate(topBarHeaderConstraints)
      NSLayoutConstraint.activate(defaultHeaderConstraints)
      chat.pageHeaderSitsInTopSafeArea = false
    }
    view.setNeedsLayout()
  }

  func applySideRail(placement: LodyVerticalBarRail.Placement?) {
    let shouldUseRail = placement != nil
    if shouldUseRail != usingSideRail {
      usingSideRail = shouldUseRail
      let railControls: [UIButton] = [backButton, tabsButton, moreButton]
      if shouldUseRail {
        for button in railControls {
          pageHeader.removeArrangedSubview(button)
          button.removeFromSuperview()
          sideRail.addArrangedSubview(button)
        }
      } else {
        for button in railControls {
          sideRail.removeArrangedSubview(button)
          button.removeFromSuperview()
        }
        // Restore canonical header order: sidebar, back, title, tabs, more.
        let ordered: [UIView] = [sidebarButton, backButton, chat.titleButton, tabsButton, moreButton]
        for control in pageHeader.arrangedSubviews {
          pageHeader.removeArrangedSubview(control)
          control.removeFromSuperview()
        }
        for control in ordered {
          pageHeader.addArrangedSubview(control)
        }
      }
      UIAccessibility.post(notification: .layoutChanged, argument: nil)
    }
    if let placement {
      sideRail.isHidden = false
      sideRail.accessibilityElementsHidden = false
      if sideRail.frame != placement.frame {
        sideRail.frame = placement.frame
      }
      let safeFrame = view.safeAreaLayoutGuide.layoutFrame
      let itemSize = LodyVerticalBarRail.itemSize
      let aboveMoreCount = (backButton.isHidden ? 0 : 1) + (tabsButton.isHidden ? 0 : 1)
      let moreY = placement.frame.minY + CGFloat(aboveMoreCount) * (itemSize + LodyVerticalBarRail.spacing)
      let anchorX = placement.edge == .left
        ? safeFrame.minX + 16
        : safeFrame.maxX - 16 - itemSize
      moreMenuAnchor.frame = CGRect(x: anchorX, y: moreY, width: itemSize, height: itemSize)
      moreButton.menuAnchorView = moreMenuAnchor
      view.bringSubviewToFront(sideRail)
    } else {
      sideRail.isHidden = true
      sideRail.accessibilityElementsHidden = true
      moreButton.menuAnchorView = nil
    }
  }

  /// Built on demand when the More button opens (uncached), so background catalog/status
  /// renders never replace an open `UIMenu` and cause UIKit to reload/flash it.
  func moreMenuElements() -> [UIMenuElement] {
    if isDraftTab {
      guard !closedDirectoryTabs.isEmpty else { return [] }
      return [UIAction(title: String(localized: "session.tabs.closed", bundle: .lody), image: UIImage(systemName: "clock.arrow.circlepath")) { [weak self] _ in
        self?.presentTabs(showClosed: true)
      }]
    }
    guard let session = activeSession else { return [] }
    let state = source.state
    let canManage = !StatusViewActions.readOnly(state)
    let deleting = SessionActions.isDeleting(state.workspaceId, sessionId)
    var changes: [UIMenuElement] = []
    if reviewable {
      changes.append(UIAction(title: String(localized: "workspaceChanges.title", bundle: .lody), image: UIImage(systemName: "plus.forwardslash.minus")) {
        [weak self] _ in self?.openWorkspaceChanges()
      })
    }
    if browsable {
      // Browse the local project and open a file (Markdown renders; Source toggles the text).
      changes.append(UIAction(title: String(localized: "session.action.projectFiles", bundle: .lody), image: UIImage(systemName: "folder")) {
        [weak self] _ in self?.openProjectFiles(title: String(localized: "files.title", bundle: .lody))
      })
    }
    var children: [UIMenuElement] = changes
    children.append(UIAction(title: String(localized: "session.action.find", bundle: .lody), image: UIImage(systemName: "magnifyingglass")) { [weak self] _ in
      self?.find(query: "", keyboard: true)
    })
    if !session.archived {
      children.append(UIAction(title: String(localized: "session.tabs.new", bundle: .lody), image: UIImage(systemName: "plus")) { [weak self] _ in
        self?.createTab()
      })
    }
    if canManage, canStartSideChat(session) {
      children.append(UIAction(title: String(localized: "session.sideChat.title", bundle: .lody), image: UIImage(systemName: "bubble.left.and.bubble.right")) { [weak self] _ in
        self?.startSideChat()
      })
    }
    if !closedDirectoryTabs.isEmpty {
      children.append(UIAction(title: String(localized: "session.tabs.closed", bundle: .lody), image: UIImage(systemName: "clock.arrow.circlepath")) { [weak self] _ in
        self?.presentTabs(showClosed: true)
      })
    }
    children += sessionMenuItems(session, canManage: canManage)
    if let remotePreview = remotePreviewMenu(session) {
      children.append(remotePreview)
    }
    if automationStore.supported, !session.archived, !session.isTabClosed {
      children.append(UIAction(
        title: SessionAutomationPresentation.localized("session.automation.tweaks.title"),
        image: UIImage(systemName: "slider.horizontal.3")
      ) { [weak self] _ in
        self?.presentAutomationSettings()
      })
    }
    if !session.archived,
       E2EESessionStore.shared.allowsWorkspaceContent(
         state.workspaceId,
         mode: state.workspace?.resolvedMode ?? .unknown
       ) {
      children.append(UIAction(
        title: String(localized: "today.action.addToToday", bundle: .lody),
        image: UIImage(systemName: "calendar.badge.plus")
      ) { [weak self] _ in
        guard let self else { return }
        TodayCoordinator.shared.appendSessionToToday(
          sessionId: session.id,
          workspaceId: state.workspaceId,
          accountUserId: state.userId,
          from: self
        )
      })
    }
    if let share = shareMenu(session) {
      children.append(share)
    }
    if let status = statusMenu(session) {
      children.append(status)
    }
    if canManage {
      children.append(UIAction(
        title: String(localized: String.LocalizationValue(session.archived ? "session.action.unarchive" : "session.action.archive"), bundle: .lody),
        image: UIImage(systemName: session.archived ? "tray.and.arrow.up" : "archivebox")
      ) { [weak self] _ in self?.perform("archive") })
      children.append(UIMenu(options: .displayInline, children: [
        UIAction(
          title: String(localized: String.LocalizationValue(deleting ? "session.delete.pending" : "session.action.delete"), bundle: .lody),
          image: UIImage(systemName: "trash"), attributes: deleting ? [.destructive, .disabled] : .destructive
        ) { [weak self] _ in self?.perform("delete") },
      ]))
    }
    return children
  }


  private func installPageHeader() {
    pageHeader.axis = .horizontal
    pageHeader.alignment = .center
    pageHeader.spacing = 8
    pageHeader.accessibilityIdentifier = "chat-page-header"
    for (button, symbol) in [(backButton, "chevron.backward"), (moreButton, "ellipsis")] {
      var configuration = UIButton.Configuration.lodyGlass()
      configuration.image = UIImage(systemName: symbol)
      configuration.baseForegroundColor = .label
      configuration.cornerStyle = .capsule
      button.configuration = configuration
      NSLayoutConstraint.activate([button.widthAnchor.constraint(equalToConstant: 44), button.heightAnchor.constraint(equalToConstant: 44)])
    }
    backButton.accessibilityIdentifier = "BackButton"
    backButton.accessibilityLabel = String(localized: "common.back", bundle: .lody)
    backButton.showsLargeContentViewer = true
    backButton.scalesLargeContentImage = true
    backButton.largeContentTitle = backButton.accessibilityLabel
    backButton.largeContentImage = UIImage(systemName: "chevron.backward")
    backButton.addAction(UIAction { [weak self] _ in self?.goBack() }, for: .touchUpInside)
    moreButton.accessibilityIdentifier = "chat-more"
    moreButton.accessibilityLabel = String(localized: "common.more", bundle: .lody)
    moreButton.showsLargeContentViewer = true
    moreButton.scalesLargeContentImage = true
    moreButton.largeContentTitle = moreButton.accessibilityLabel
    moreButton.largeContentImage = UIImage(systemName: "ellipsis")
    moreButton.showsMenuAsPrimaryAction = true
    moreButton.menu = UIMenu(children: [
      UIDeferredMenuElement.uncached { [weak self] completion in
        completion(self?.moreMenuElements() ?? [])
      }
    ])
    var tabsConfiguration = UIButton.Configuration.lodyGlass()
    tabsConfiguration.image = tabsButton.image(for: .normal)
    tabsConfiguration.baseForegroundColor = .label
    tabsConfiguration.cornerStyle = .capsule
    tabsButton.configuration = tabsConfiguration
    tabsButton.showsLargeContentViewer = true
    tabsButton.scalesLargeContentImage = true
    tabsButton.largeContentImage = tabsConfiguration.image
    sidebarButton.isHidden = sidebarAction == nil
    NSLayoutConstraint.activate([sidebarButton.widthAnchor.constraint(equalToConstant: 44), sidebarButton.heightAnchor.constraint(equalToConstant: 44)])
    for control in [sidebarButton, backButton, chat.titleButton, tabsButton, moreButton] { pageHeader.addArrangedSubview(control) }
    sideRail.axis = .vertical
    sideRail.alignment = .center
    sideRail.spacing = LodyVerticalBarRail.spacing
    sideRail.accessibilityIdentifier = "chat-side-rail"
    sideRail.isHidden = true
    sideRail.accessibilityElementsHidden = true
    sideRail.addInteraction(UILargeContentViewerInteraction())
    chat.titleButton.setContentHuggingPriority(.defaultLow, for: .horizontal)
    chat.titleButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    // Let UIKit shape the existing soft scroll edge around the page-owned controls.
    LodyScrollEdges.shape(pageHeader, around: chat.collection, edge: .top)
    // Canvas tint only: UIKit retains ownership of the underlying soft-edge blur.
    let tint = LodyEdgeFade(edge: .top, color: .lodyBackground, opacity: 0.55, fadeHeight: 32, curve: .linear)
    tint.translatesAutoresizingMaskIntoConstraints = false
    moreMenuAnchor.backgroundColor = .clear
    moreMenuAnchor.isUserInteractionEnabled = false
    moreMenuAnchor.isAccessibilityElement = false
    moreMenuAnchor.accessibilityElementsHidden = true
    view.addSubview(tint)
    view.addSubview(pageHeader)
    view.addSubview(moreMenuAnchor)
    view.addSubview(sideRail)
    rootView.headerView = pageHeader
    rootView.sideRailView = sideRail
    rootView.chatView = chat
    rootView.ignoredAccessibilityViews.insert(ObjectIdentifier(tint))
    rootView.ignoredAccessibilityViews.insert(ObjectIdentifier(moreMenuAnchor))
    NSLayoutConstraint.activate([
      tint.topAnchor.constraint(equalTo: view.topAnchor),
      tint.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      tint.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      tint.bottomAnchor.constraint(equalTo: pageHeader.bottomAnchor, constant: 32),
    ])
    chat.translatesAutoresizingMaskIntoConstraints = false
    pageHeader.translatesAutoresizingMaskIntoConstraints = false
    // The header replaces the navigation bar, so it must clear the window controls of a windowed
    // iPad app itself: the plain safe area does not include them, a navigation bar's layout does.
    // The corner-adapted guide also insets for an iPhone's rounded display corners, so it is only a
    // floor; the 16 pt margin stays measured from the plain safe area.
    let headerArea: UILayoutGuide
    if #available(iOS 26.0, *) { headerArea = view.layoutGuide(for: .safeArea(cornerAdaptation: .horizontal)) }
    else { headerArea = view.safeAreaLayoutGuide }
    let preferredLeading = pageHeader.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16)
    let preferredTrailing = pageHeader.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16)
    preferredLeading.priority = .defaultHigh
    preferredTrailing.priority = .defaultHigh
    defaultHeaderConstraints = [
      pageHeader.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
      preferredLeading,
      preferredTrailing,
      pageHeader.leadingAnchor.constraint(greaterThanOrEqualTo: headerArea.leadingAnchor),
      pageHeader.trailingAnchor.constraint(lessThanOrEqualTo: headerArea.trailingAnchor),
    ]
    let liftedTop = pageHeader.topAnchor.constraint(equalTo: view.topAnchor)
    let liftedLeading = pageHeader.leadingAnchor.constraint(equalTo: view.leadingAnchor)
    let liftedWidth = pageHeader.widthAnchor.constraint(equalToConstant: 0)
    topBarHeaderTop = liftedTop
    topBarHeaderLeading = liftedLeading
    topBarHeaderWidth = liftedWidth
    topBarHeaderConstraints = [liftedTop, liftedLeading, liftedWidth]
    NSLayoutConstraint.activate(defaultHeaderConstraints + [
      pageHeader.heightAnchor.constraint(equalToConstant: LodyVerticalBarRail.topHeaderHeight),
      chat.topAnchor.constraint(equalTo: view.topAnchor),
      chat.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      chat.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      chat.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])
  }

  var sidebarAnchorView: UIView { sidebarButton }

  func setSidebarItem(_ item: UIBarButtonItem?) {
    if let sidebarAction { sidebarButton.removeAction(sidebarAction, for: .touchUpInside) }
    sidebarAction = item?.primaryAction
    if let sidebarAction { sidebarButton.addAction(sidebarAction, for: .touchUpInside) }
    var configuration = UIButton.Configuration.lodyGlass()
    configuration.image = item?.image
    configuration.baseForegroundColor = .label
    configuration.cornerStyle = .capsule
    sidebarButton.configuration = configuration
    sidebarButton.accessibilityLabel = item?.accessibilityLabel
    sidebarButton.isHidden = item == nil
  }

  private static func containsDescendant(_ ancestor: UIViewController, _ descendant: UIViewController) -> Bool {
    var current: UIViewController? = descendant
    while let controller = current {
      if controller === ancestor { return true }
      current = controller.parent
    }
    return false
  }

  /// Returns an active view-controller transition coordinator moving this page (or an ancestor
  /// container holding it) out of view. Size/trait transitions have `nil` `.from`/`.to` controllers
  /// and return `nil`, so split collapse/expand still updates the Back button live.
  private func activeDepartureCoordinator() -> UIViewControllerTransitionCoordinator? {
    var current: UIViewController? = self
    while let controller = current {
      if let coordinator = controller.transitionCoordinator,
         let from = coordinator.viewController(forKey: .from),
         Self.containsDescendant(from, self) {
        let to = coordinator.viewController(forKey: .to)
        let stayingInTo = to.map { Self.containsDescendant($0, self) } ?? false
        if !stayingInTo {
          return coordinator
        }
      }
      current = controller.parent
    }
    return nil
  }

  private var isTransitioningOut: Bool {
    if !activeDepartureTransitions.isEmpty { return true }
    var current: UIViewController? = self
    while let controller = current {
      if controller.isMovingFromParent || controller.isBeingDismissed {
        return true
      }
      current = controller.parent
    }
    return activeDepartureCoordinator() != nil
  }

  private func updatePageBack() {
    // UIKit detaches the outgoing controller from its navigation stack / split hierarchy before
    // an interactive or animated pop settles; keep Back visibility stable while leaving so the
    // button does not disappear and shift the title left mid-swipe or during a cancel animation.
    guard !isTransitioningOut else { return }
    let canPop: Bool
    if let navigation = navigationController {
      let index = navigation.viewControllers.firstIndex { Self.containsDescendant($0, self) }
      canPop = (index ?? 0) > 0
    } else {
      canPop = false
    }
    let canDismiss = navigationController?.presentingViewController != nil
    let collapsed = splitViewController?.isCollapsed == true
    backButton.isHidden = !canPop && !canDismiss && !collapsed
  }

  private func goBack() {
    guard let navigation = navigationController, navigation.transitionCoordinator == nil else { return }
    if navigation.viewControllers.count > 1 { navigation.popViewController(animated: true) }
    else if splitViewController?.isCollapsed == true { splitViewController?.show(.primary) }
    else if navigation.presentingViewController != nil { navigation.dismiss(animated: true) }
  }

  override func accessibilityPerformEscape() -> Bool {
    guard !backButton.isHidden else { return false }
    goBack()
    return true
  }

  private func wireEvents() {
    chat.onDisplayError = { [weak self] error in
      guard let self else { return }
      if error == nil {
        self.displayErrorScheduler.reset()
      } else {
        self.scheduleDisplayErrorResync()
      }
    }
    chat.onLoadEarlierHistory = { [weak self] in
      guard let self else { return }
      DataRuntime.current?.loadOlderSession(self.sessionId)
    }
    chat.onTitleMenu = { [weak self] body in self?.titleMenuSelected(body["id"] as? String ?? "") }
    chat.onTitlePress = { [weak self] _ in self?.presentMachine() }
    chat.onPreviewShareImage = { [weak self] selection, messages in
      self?.presentShareImagePreview(selection: selection, orderedMessages: messages)
    }
  }

  private func presentMachine() {
    let state = source.state
    guard let session = activeSession,
      let name = state.catalog.machineNames[session.machineId], !name.isEmpty,
      (parent ?? self).presentedViewController == nil else { return }
    let panel = UIHostingController(rootView: ChatMachinePanel(name: name, machine: .init(
      id: session.machineId, workspaceId: state.workspaceId,
      status: state.presence.status(of: session.machineId), members: Array(chat.members.values))))
    panel.modalPresentationStyle = .popover
    panel.view.accessibilityIdentifier = "machine-details-popover"
    panel.popoverPresentationController?.delegate = self
    panel.popoverPresentationController?.permittedArrowDirections = .up
    panel.preferredContentSize = CGSize(width: 320, height: 150)
    panel.popoverPresentationController?.sourceView = chat.tabsAnchorView
    panel.popoverPresentationController?.sourceRect = chat.tabsAnchorView.bounds
    (parent ?? self).present(panel, animated: true)
  }

  func adaptivePresentationStyle(for controller: UIPresentationController) -> UIModalPresentationStyle { .none }

  func adaptivePresentationStyle(for controller: UIPresentationController, traitCollection: UITraitCollection) -> UIModalPresentationStyle { .none }

  private func titleMenuSelected(_ id: String) {
    guard id.hasPrefix("tab:") else { return }
    let target = String(id.dropFirst(4))
    guard target != sessionId else { return }
    openOverOrSwitch(target)
  }

  func perform(_ action: String) {
    let state = source.state
    if action == "archive", StatusViewActions.readOnly(state) { return }
    let scope = state.key
    let visit = navigationVisit
    let returnToList: @MainActor () -> Void = { [weak self] in
      guard let self, self.source.state.key == scope, self.navigationVisit == visit,
        self.browsingVisible, self.viewIfLoaded?.window != nil,
        let navigation = self.navigationController,
        navigation.topViewController === (self.parent ?? self),
        navigation.transitionCoordinator == nil,
        (self.parent ?? self).presentedViewController == nil else { return }
      if let home = HomeController.current, home.contains(self) {
        home.returnToList(from: self)
      } else {
        LodyShell.shared.popToRoot()
      }
    }
    guard action == "archive", let session = source.state.catalog.session(sessionId), !session.archived else {
      actions.perform(action, row: sessionId, from: self)
      return
    }
    let source = source
    let workspace = source.state.workspaceId
    let id = sessionId
    let generation = LocalStore.shared.generation
    weak var home = HomeController.current
    let hadHome = home != nil
    SessionArchive.start(
      isCurrent: {
        guard source.state.key == scope, !scope.isEmpty, LocalStore.shared.generation == generation else { return false }
        return !hadHome || (home != nil && HomeController.current === home && home?.source.state.key == scope)
      },
      write: { try await source.write(workspace, id, .archive(true)) },
      returnToList: returnToList,
      failed: {
        LodyToastOverlay.shared.show(message: String(localized: "session.toast.archiveFailed", bundle: .lody), kind: .warning)
      }
    )
  }

  func find(query: String, keyboard: Bool) {
    guard keyboard || !query.isEmpty else { return }
    findToken += 1
    chat.setFindRequest(Self.json(["token": findToken, "query": query, "keyboard": keyboard, "open": true]))
  }

  private func loadTabViews() {
    let state = source.state
    tabViewsLoad += 1
    let load = tabViewsLoad
    Task { [weak self] in
      let saved = await SessionSource.views(userId: state.userId, workspaceId: state.workspaceId)
      let savedFailures = await SessionSource.seenFailures(userId: state.userId, workspaceId: state.workspaceId)
      guard let self, self.source.state.key == state.key, self.tabViewsLoad == load else { return }
      let merged = saved.merging(self.tabViews) { max($0, $1) }
      let mergedFailures = savedFailures.merging(self.tabSeenFailures) { _, current in current }
      guard merged != self.tabViews || mergedFailures != self.tabSeenFailures else { return }
      self.tabViews = merged
      self.tabSeenFailures = mergedFailures
      self.render()
    }
  }

  private func markViewed(
    state providedState: SessionListState? = nil,
    session providedSession: SessionItem? = nil,
    tabs providedTabs: DirectoryTabs.Projection? = nil
  ) {
    guard browsingVisible, UIApplication.shared.applicationState == .active, view.window != nil else { return }
    let state = providedState ?? source.state
    guard let session = providedSession ?? state.catalog.session(sessionId), !session.isTabClosed else { return }
    let tabs = providedTabs ?? resolvedDirectoryTabs(for: session, state: state, draft: false)
    if persistsDraft {
      SessionTabSelection().remember(session, tabs: tabs, user: state.userId, workspace: state.workspaceId)
    }
    sendReadReceipts(state, session, rootId: tabs.rootId)
    var updated = false
    if session.latestTurnFailed, let failed = session.lastFailedUserMsgId, tabSeenFailures[sessionId] != failed {
      tabSeenFailures[sessionId] = failed
      SessionSource.markFailureSeen(userId: state.userId, workspaceId: state.workspaceId, sessionId: sessionId, turnId: failed)
      updated = true
    }
    if let message = session.lastMessageAt, message.isFinite, message > (tabViews[sessionId] ?? -.infinity) {
      tabViews[sessionId] = message
      SessionSource.markViewed(userId: state.userId, workspaceId: state.workspaceId, sessionId: sessionId, at: message)
      updated = true
    }
    if updated, let panel = ChatTabsOverlay.shown(in: (parent ?? self).view) {
      panel.state.tabs = tabItems(directoryTabs)
      panel.state.sideChats = tabItems(sideChats)
    }
  }

  /// Seeing the conversation marks it read for every device (`lastReadAt`), including a woken
  /// snooze on its root conversation, which only a receipt past the wake-up time clears
  /// (`StatusViewRead`), and acknowledges an unseen failed latest turn (`lastSeenFailedUserMsgId`).
  /// Each receipt is sent once per value; a failed one is retried on a later visit.
  private func sendReadReceipts(_ state: SessionListState, _ session: SessionItem, rootId providedRootId: String? = nil) {
    let rootId = providedRootId ?? DirectoryTabs.root(session, all: state.catalog.sessions)
    guard let root = state.catalog.session(rootId) else { return }
    let receipts = StatusViewRead.receipts(
      page: session, root: root, rootRow: statusActions.row(rootId), now: StatusViewActions.now
    )
    for receipt in receipts {
      let needsReadAt = receipt.at.map { (sentReadReceipts[receipt.sessionId] ?? -.infinity) < $0 } ?? false
      let needsSeenFailure = receipt.seenFailedUserMsgId.map { sentSeenFailures[receipt.sessionId] != $0 } ?? false
      guard needsReadAt || needsSeenFailure else { continue }
      let readAt = needsReadAt ? receipt.at : nil
      let seenFailed = needsSeenFailure ? receipt.seenFailedUserMsgId : nil
      if let readAt {
        sentReadReceipts[receipt.sessionId] = readAt
      }
      if let seenFailed {
        sentSeenFailures[receipt.sessionId] = seenFailed
      }
      if let viewed = receipt.viewed, receipt.sessionId != sessionId || viewed > (session.lastMessageAt ?? -.infinity) {
        // A wake-up can be newer than the message watermark markViewed stores for the page.
        SessionSource.markViewed(userId: state.userId, workspaceId: state.workspaceId, sessionId: receipt.sessionId, at: viewed)
      }
      if let seenFailed {
        SessionSource.markFailureSeen(userId: state.userId, workspaceId: state.workspaceId, sessionId: receipt.sessionId, turnId: seenFailed)
      }
      let workspace = state.workspaceId
      Task { [weak self, source] in
        do {
          try await source.write(workspace, receipt.sessionId, .read(readAt, seenFailedUserMsgId: seenFailed))
        } catch {
          guard let self else { return }
          if let readAt, self.sentReadReceipts[receipt.sessionId] == readAt {
            self.sentReadReceipts[receipt.sessionId] = nil
          }
          if let seenFailed, self.sentSeenFailures[receipt.sessionId] == seenFailed {
            self.sentSeenFailures[receipt.sessionId] = nil
          }
        }
      }
    }
  }

  static func json(_ object: [String: Any]) -> String {
    (try? JSONSerialization.data(withJSONObject: object)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
  }
}

#if DEBUG || targetEnvironment(simulator)
/// Offline UI evidence uses only owned views and public presentation-layer coordinates.
/// The navigation suite also runs against the signed Release Simulator build.
@MainActor private final class SessionHeaderTransitionProbe: NSObject {
  private weak var page: UIView?
  private let controls: [UIView]
  private let coordinator: UIViewControllerTransitionCoordinator
  private var link: CADisplayLink?
  private var samples: [[Double]] = []
  private var backHidden = false
  private var heldSince = CACurrentMediaTime()
  private var reportedHold = false

  init(page: UIView, controls: [UIView], coordinator: UIViewControllerTransitionCoordinator) {
    self.page = page
    self.controls = controls
    self.coordinator = coordinator
    super.init()
    let link = CADisplayLink(target: self, selector: #selector(sample))
    self.link = link
    link.add(to: .main, forMode: .common)
  }

  @objc private func sample() {
    guard let page, let window = page.window, samples.count < 600 else { return }
    if controls.first?.isHidden == true { backHidden = true }
    let layer = page.layer.presentation() ?? page.layer
    let root = window.layer.presentation() ?? window.layer
    var values = [Double(coordinator.percentComplete), Double(layer.convert(.zero, to: root).x)]
    for control in controls {
      let child = control.layer.presentation() ?? control.layer
      values += [Double(child.convert(.zero, to: root).x), Double(child.convert(.zero, to: layer).x)]
    }
    if let previous = samples.last, abs(previous[0] - values[0]) > 0.001 { heldSince = CACurrentMediaTime() }
    samples.append(values)
    if !reportedHold, values[0] > 0.1, values[0] < 0.8, CACurrentMediaTime() - heldSince > 0.35 {
      reportedHold = true
      if let data = try? JSONSerialization.data(withJSONObject: ["sample": values]) {
        try? data.write(to: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("lody-header-mid.json"), options: .atomic)
      }
    }
  }

  func finish(cancelled: Bool) {
    link?.invalidate()
    link = nil
    let result: [String: Any] = ["cancelled": cancelled, "backHidden": backHidden, "samples": samples]
    if let data = try? JSONSerialization.data(withJSONObject: result) {
      try? data.write(to: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("lody-header-transition.json"), options: .atomic)
    }
  }
}
#endif

/// Anchors the native pull-down `UIMenu` beside the Duo vertical-bar rail when `menuAnchorView`
/// is set, keeping the entire vertical-bar strip clear for one-handed dismissal and sibling taps.
@MainActor
private final class SessionMoreMenuButton: UIButton {
  weak var menuAnchorView: UIView?

  override func contextMenuInteraction(
    _ interaction: UIContextMenuInteraction,
    previewForHighlightingMenuWithConfiguration configuration: UIContextMenuConfiguration
  ) -> UITargetedPreview? {
    guard let menuAnchorView, menuAnchorView.window != nil else {
      return super.contextMenuInteraction(interaction, previewForHighlightingMenuWithConfiguration: configuration)
    }
    let parameters = UIPreviewParameters()
    parameters.backgroundColor = .clear
    return UITargetedPreview(view: menuAnchorView, parameters: parameters)
  }
}

/// Observes UIKit reserved regions for the vertical-bar side rail and preserves logical
/// VoiceOver order (page header → side rail → transcript/composer) when the rail is shown.
@MainActor
private final class SessionRootView: UIView {
  var onReservedRegionsChanged: (() -> Void)?
  private(set) var occlusions: [CGRect] = []
  private(set) var divisions: [CGRect] = []
  weak var headerView: UIView?
  weak var sideRailView: UIView?
  weak var chatView: UIView?
  var ignoredAccessibilityViews: Set<ObjectIdentifier> = []

  override func updateConstraints() {
    #if compiler(>=6.4)
    if #available(iOS 27.1, *) {
      let nextOcclusions = reservedRegions(kind: .occlusion).map(\.frame)
      let nextDivisions = reservedRegions(kind: .division).map(\.frame)
      if nextOcclusions != occlusions || nextDivisions != divisions {
        occlusions = nextOcclusions
        divisions = nextDivisions
        onReservedRegionsChanged?()
      }
    }
    #endif
    super.updateConstraints()
  }

  override var accessibilityElements: [Any]? {
    get {
      guard let sideRailView, !sideRailView.isHidden else { return nil }
      var ordered: [UIView] = []
      if let headerView { ordered.append(headerView) }
      ordered.append(sideRailView)
      if let chatView { ordered.append(chatView) }
      let known = Set(ordered.map(ObjectIdentifier.init)).union(ignoredAccessibilityViews)
      for subview in subviews where !subview.isHidden && !subview.accessibilityElementsHidden && !known.contains(ObjectIdentifier(subview)) {
        ordered.append(subview)
      }
      return ordered
    }
    set {}
  }
}
