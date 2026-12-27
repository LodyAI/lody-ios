import UIKit

@MainActor
class ProjectController: UIViewController {
  let list = SessionListView()
  let source: SessionSource
  let projectId: String
  private let connected: @MainActor () -> Bool
  private lazy var actions = SessionActions(source: source)
  private lazy var status = StatusViewActions(source: source)
  private var revealedRootsBySection: [String: Int] = [:]
  private var revealScopeKey = ""
  private var shownSections: [LodyListSection] = []
  private var lastHomeInput: InboxSections.HomeInput?
  private var lastLayout: StatusViewLayout?
  private var lastCatalogSessions: [SessionItem] = []
  private var markingAllRead = false
  private var archivingBatch = false
  private var countdownTimer: Timer?
  private var views: [String: Double] = [:]
  private var seenFailures: [String: String] = [:]
  private var viewsKey = ""
  private var viewsLoad = 0
  private var observers: [NSObjectProtocol] = []
  private lazy var newSessionItem = LodyFormController.barButton(
    symbol: "plus", label: String(localized: "project.newSession.accessibility", bundle: .lody)
  ) { [weak self] in self?.newSession() }

  init(
    projectId: String, source: SessionSource = .live,
    connected: @escaping @MainActor () -> Bool = { SessionCatalogPreview.state != nil || SettingsWorkspace.current.connected }
  ) {
    self.projectId = projectId
    self.source = source
    self.connected = connected
    super.init(nibName: nil, bundle: nil)
    title = String(localized: "project.title", bundle: .lody)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    countdownTimer?.invalidate()
    for observer in observers { NotificationCenter.default.removeObserver(observer) }
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    list.frame = view.bounds
    list.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    list.accessibilityIdentifier = "ipad-project-list"
    list.forwarded = { [weak self] name, body in self?.event(name, body) }
    view.addSubview(list)
    observers = (source.changes + [UIApplication.didBecomeActiveNotification, .lodyProjectGroupsDidChange]).map { name in
      NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.render() }
      }
    }
    render()
  }

  override func didMove(toParent parent: UIViewController?) {
    super.didMove(toParent: parent)
    render()
  }

  func render() {
    let state = source.state
    loadViews(state)
    let catalog = state.catalog.viewed(views, seenFailures: seenFailures)
    // A Project group without conversations is known only from the workspace's group list.
    let named = source === SessionSource.live ? ProjectGroupStore.shared.merged(catalog) : catalog
    let project = named.projects.first { $0.id == projectId }
    let page = parent ?? self
    page.title = project?.name ?? String(localized: "project.title", bundle: .lody)
    page.navigationItem.title = page.title
    let items = project.map { SessionRows.isChat($0.id) } == false ? [newSessionItem] : []
    if (page.navigationItem.rightBarButtonItems ?? []) != items { page.navigationItem.rightBarButtonItems = items }
    let nextRevealScope = "\(state.key)|\(projectId)"
    if nextRevealScope != revealScopeKey {
      revealScopeKey = nextRevealScope
      revealedRootsBySection = [:]
    }
    let now = catalog.statusView == nil ? LodyRelativeTime.now() : StatusViewActions.now
    let readOnly = StatusViewActions.readOnly(state)
    let sessions = catalog.sessions.filter { $0.projectId == projectId }.sorted(by: SessionRows.byActivity)
    let projectIds = Set(sessions.map(\.id))
    let indexed = Dictionary(catalog.sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    let filteredLayout = catalog.statusView?.layout(team: true, readOnly: readOnly)
      .filtered(projectId: projectId, sessions: indexed)
    var scoped = catalog
    scoped.sessions = catalog.sessions.filter { projectIds.contains($0.id) || ($0.parentSessionId.map { projectIds.contains($0) } == true) }
    let homeInput = InboxSections.HomeInput(scoped, layout: filteredLayout)
    lastHomeInput = homeInput
    lastLayout = filteredLayout
    lastCatalogSessions = catalog.sessions
    let isChat = project.map { SessionRows.isChat($0.id) } ?? false
    var sections = InboxSections.home(
      homeInput, grouping: .time, owner: nil, revealedBySection: revealedRootsBySection,
      now: now, projects: nil, clockOffset: StatusViewActions.clock.offset,
      allowCreate: !readOnly && !isChat, allowArchive: !readOnly, allSessions: catalog.sessions
    )
    let archivedRows = SessionRows.treeRows(sessions.filter(\.archived), all: catalog.sessions) {
      SessionRows.row($0, now: now)
    }
    if !archivedRows.isEmpty {
      sections.append(LodyListSection(id: "archived", header: String(localized: "session.state.archived", bundle: .lody), rows: archivedRows))
    }
    shownSections = sections
    scheduleCountdown(filteredLayout)
    var placeholder = "project.empty"
    if state.loading {
      placeholder = "common.loading"
    } else if !connected() {
      placeholder = "project.offline"
    }
    list.setPlaceholder(String(localized: String.LocalizationValue(placeholder), bundle: .lody))
    list.setSections(readOnly ? InboxSections.readOnly(sections) : sections)
  }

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

  private func newSession() {
    let workspace = source.state.workspaceId
    guard !workspace.isEmpty else { return }
    SessionActions.create([
      "workspaceId": workspace, "projectId": projectId,
      "zoomSourceLabel": String(localized: "project.newSession.accessibility", bundle: .lody),
    ])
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
    case "rowPress" where body["expanded"] == nil:
      if id.hasPrefix(InboxSections.moreRowPrefix) {
        let sectionId = String(id.dropFirst(InboxSections.moreRowPrefix.count))
        let step = sectionId == InboxSections.settledId ? InboxSections.settledLimit : InboxSections.previewLimit
        revealedRootsBySection[sectionId, default: 0] += step
        render()
        return
      }
      if id.hasPrefix(InboxSections.lessRowPrefix) {
        let sectionId = String(id.dropFirst(InboxSections.lessRowPrefix.count))
        revealedRootsBySection.removeValue(forKey: sectionId)
        render()
        return
      }
      if id.hasPrefix(InboxSections.hiddenRowPrefix) { return }
      actions.open(id, from: self)
    case "rowAction":
      guard let action = body["actionId"] as? String else { return }
      if status.perform(action, row: id, from: self) { return }
      actions.perform(action, row: id, from: self)
    case "sectionAction":
      guard let action = body["actionId"] as? String else { return }
      handleSectionAction(action, sectionId: id)
    default:
      break
    }
  }

  private func handleSectionAction(_ action: String, sectionId: String) {
    let state = source.state
    let more = InboxSections.moreSectionActions
    switch action {
    case more.markRead:
      guard let input = lastHomeInput, let section = shownSections.first(where: { $0.id == sectionId }) else { return }
      let plan = InboxSections.markAllReadPlan(input, owner: nil, sessionIds: Set(section.actionSessionIds))
      guard !markingAllRead, !plan.isEmpty, !state.key.isEmpty, source.state.key == state.key else { return }
      markingAllRead = true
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
        LodyToastOverlay.shared.show(
          message: String(localized: failed == 0 ? "home.markAllRead.done" : "home.markAllRead.failed", bundle: .lody),
          kind: failed == 0 ? .neutral : .error
        )
      }
    case more.newChat:
      newSession()
    case more.archive30, more.archive7, more.archiveAll:
      guard !StatusViewActions.readOnly(state), let layout = lastLayout else { return }
      let days: Int? = action == more.archive30 ? 30 : action == more.archive7 ? 7 : nil
      let now = StatusViewActions.now
      let targets = InboxSections.settledArchiveTargets(layout, sessions: lastCatalogSessions, now: now, days: days)
      confirmBatchArchive(targets, in: state)
    default:
      break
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
}
