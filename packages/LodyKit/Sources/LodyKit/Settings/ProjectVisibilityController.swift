import LodyCore
import UIKit

@MainActor
class ProjectVisibilityController: UIViewController {
  let list = LodyGroupedList(frame: .zero)
  private let service: VisibilityService
  private let projectSettingsService: ProjectSettingsService
  private let fixed: SettingsWorkspace?
  private let changed: @MainActor () -> Void
  private var workspace = SettingsWorkspace()
  private var snapshot: VisibilitySnapshot?
  private var busy = true
  private var failed = false
  private var unconfirmed = false
  private var pulled = false
  private var mutating = false
  private var loadedAt: Double?
  /// Whether `snapshot` came from a live read; a cached snapshot only displays, never authorizes writes.
  private var live = false
  private var version = 0
  private var observer: NSObjectProtocol?
  private var groupObserver: NSObjectProtocol?
  /// Names shown before the catalog carries them, by catalog project id.
  private struct PendingName {
    var name: String
    /// The catalog's name when the rename was made; a different one means the catalog moved on.
    var base: String
    var saved = false
    var id: Int
  }
  private var pendingNames: [String: PendingName] = [:]
  private var renameCount = 0
  private var renameWrite: Task<Void, Never>?
  private weak var detail: ProjectDetailController?
  private let search = LodyNavigationSearch()
  private var query = ""

  /// The workspace's Project groups; previews with a fixed workspace list none.
  private var groups: [RuntimeContract.ProjectGroupItem] {
    let store = ProjectGroupStore.shared
    guard fixed == nil, store.scope == workspace.key else { return [] }
    return store.groups
  }
  /// The account/workspace-scoped last accepted registrations; previews with a fixed workspace keep none.
  private var store: SettingsSnapshotStore<VisibilitySnapshot>? {
    guard fixed == nil else { return nil }
    return SettingsSnapshotStore(kind: "project-visibility", userId: workspace.userId, workspaceId: workspace.workspaceId)
  }

  init(
    workspace: SettingsWorkspace? = nil,
    service: @escaping VisibilityService = ProjectVisibilityController.cloud,
    projectSettingsCall: (@MainActor (RuntimeContract.ProjectSettingsParams) async throws -> RuntimeContract.ProjectSettingsResult)? = nil,
    changed: @escaping @MainActor () -> Void = { CatalogSession.shared.refresh() }
  ) {
    fixed = workspace
    self.service = service
    self.projectSettingsService = ProjectSettingsService(
      call: projectSettingsCall ?? ProjectSettingsService.live.call,
      visibility: service
    )
    self.changed = changed
    super.init(nibName: nil, bundle: nil)
    title = ProjectVisibilitySections.text("title")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    if let observer { NotificationCenter.default.removeObserver(observer) }
    if let groupObserver { NotificationCenter.default.removeObserver(groupObserver) }
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    list.frame = view.bounds
    list.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    list.forwarded = { [weak self] name, body in self?.event(name, body) }
    list.setRefreshEnabled(true)
    view.addSubview(list)
    search.configure(LodyNavigationSearch.Config(
      placeholder: ProjectVisibilitySections.text("searchPlaceholder"),
      placement: "stacked",
      hideWhenScrolling: false,
      autoCapitalize: "none",
      obscureBackground: false,
      hideNavigationBar: false
    ))
    search.emit = { [weak self] event, text in
      guard let self, event == "change" || event == "cancel" else { return }
      let next = event == "cancel" ? "" : text
      guard next != self.query else { return }
      self.query = next
      self.render()
    }
    if fixed == nil {
      observer = NotificationCenter.default.addObserver(forName: .lodyCatalogDidChange, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.sync() }
      }
      groupObserver = NotificationCenter.default.addObserver(forName: .lodyProjectGroupsDidChange, object: nil, queue: .main) {
        [weak self] _ in
        MainActor.assumeIsolated { self?.render() }
      }
    }
    sync(force: true)
  }

  override func didMove(toParent parent: UIViewController?) {
    super.didMove(toParent: parent)
    guard let item = parent?.navigationItem else { return }
    LodyNavigationHeader.of(item).search = search
  }

  private func sync(force: Bool = false) {
    let next = fixed ?? .current
    let scopeChanged = next.key != workspace.key
    // Catalog events arrive every few seconds (sessions, presence); re-rendering an unchanged
    // projection reconfigures every row and makes their values blink.
    guard force || scopeChanged || next != workspace else { return }
    workspace = next
    if scopeChanged { pendingNames = [:] } else { dropArrivedNames() }
    guard force || scopeChanged else { return render() }
    snapshot = nil
    failed = false
    unconfirmed = false
    pulled = false
    loadedAt = nil
    live = false
    version += 1
    let id = version, store = store
    if fixed == nil, !next.key.isEmpty {
      ProjectGroupStore.shared.refresh(userId: next.userId, workspaceId: next.workspaceId)
    }
    render()
    Task { [weak self] in
      // The last accepted registrations show at once; the live read replaces them.
      let cached = await store?.read()
      guard let self, self.version == id else { return }
      if let cached, cached.userId == self.workspace.userId, self.snapshot == nil { self.snapshot = cached }
      self.read()
    }
  }

  private func read() {
    guard !mutating else { return }
    version += 1
    guard !workspace.key.isEmpty else {
      busy = false
      pulled = false
      return render()
    }
    let id = version
    busy = true
    failed = false
    render()
    Task { [weak self, service, workspace] in
      let next = try? await service(.list(workspace.workspaceId), workspace.userId)
      guard let self, self.version == id else { return }
      if let next {
        self.accept(next)
        self.unconfirmed = false
      } else {
        self.failed = true
      }
      self.busy = false
      self.pulled = false
      self.render()
    }
  }

  private func accept(_ next: VisibilitySnapshot) {
    snapshot = next
    live = true
    loadedAt = LodyRelativeTime.now()
    store?.write(next)
  }

  // The local project catalog is shown at once; registrations (cached, then live) add each
  // project's sharing state and enabled GitHub repositories, so a slow or failed read never blanks the page.
  private func render() {
    let catalog = namedCatalog
    let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
    let presence = workspace.connected ? workspace.presence : .unknown
    let localSections = ProjectVisibilitySections.make(
      snapshot,
      catalog: catalog,
      enabled: live && !busy && !failed && !unconfirmed,
      presence: presence,
      query: needle
    )
    let groupSection = ProjectGroupSections.section(groups, machineNames: catalog.machineNames, query: needle)
    let githubSection = ProjectVisibilitySections.githubSection(snapshot?.githubRepos, query: needle)

    let hasAnyCatalog = snapshot?.rows.isEmpty == false
      || !catalog.projects.isEmpty
      || !groups.isEmpty
      || snapshot?.githubRepos?.isEmpty == false
    let sections = localSections
      + (groupSection.map { [$0] } ?? [])
      + (githubSection.map { [$0] } ?? [])

    let state = LodyListState.make(
      title: String(localized: "settings.unavailable.projects", bundle: .lody),
      hasData: hasAnyCatalog,
      loading: busy,
      failed: failed,
      offline: !workspace.connected,
      unconfirmed: unconfirmed,
      syncedAt: loadedAt
    )
    list.setRefreshing(pulled && busy)
    list.setLoading(state.loading)
    list.setNotice(state.notice)
    list.setUnavailable(state.unavailable)
    if !needle.isEmpty && sections.isEmpty && hasAnyCatalog {
      list.setPlaceholder(ProjectVisibilitySections.text("noMatches"))
    } else if snapshot != nil && !busy && !hasAnyCatalog {
      list.setPlaceholder(ProjectVisibilitySections.text("empty"))
    } else {
      list.setPlaceholder("")
    }
    guard hasAnyCatalog else { return list.setSections([]) }
    list.setSections(sections)
  }

  private func openDetail(for rowId: String) {
    if rowId.hasPrefix(ProjectGroupSections.rowPrefix),
       let group = groups.first(where: { ProjectGroupSections.rowPrefix + $0.id == rowId }) {
      LodyShell.shared.pushNative(ProjectGroupController(group: group, scope: workspace.key), title: group.name, from: self)
      return
    }
    if rowId.hasPrefix("github:"),
       let repo = snapshot?.githubRepos?.first(where: { $0.id == rowId }) {
      pushProjectDetail(.github(repo))
      return
    }
    if let target = localTarget(for: rowId) { pushProjectDetail(.local(target)) }
  }

  private func localTarget(for rowId: String) -> ProjectSettingsTarget.LocalProjectTarget? {
    let catalog = namedCatalog
    let presence = workspace.connected ? workspace.presence : .unknown
    if let row = snapshot?.effectiveRows(catalog: catalog).first(where: { $0.id == rowId }) {
      let projectId = "\(row.machineId):local:\(row.localProjectId)"
      let project = catalog.projects.first { $0.id == projectId }
      let owned = row.ownerUserId == snapshot?.userId
      let sharedCloud = snapshot?.isSharedCloudMachine(row.machineId) == true
      return ProjectSettingsTarget.LocalProjectTarget(
        machineId: row.machineId,
        machineName: catalog.machineNames[row.machineId].flatMap { $0.isEmpty ? nil : $0 } ?? row.machineId,
        machineOs: catalog.machineOs[row.machineId] ?? "",
        machineStatus: presence.status(of: row.machineId),
        localProjectId: row.localProjectId,
        name: project.flatMap { $0.name.isEmpty ? nil : $0.name } ?? row.localProjectId,
        rootPath: (owned || sharedCloud) ? (project?.rootPath ?? "") : "",
        owned: owned,
        sharedCloud: sharedCloud,
        visibilityRow: row,
        conversationCount: catalog.sessionCounts[projectId] ?? 0
      )
    }
    if rowId.hasPrefix("unknown:") {
      let projectId = String(rowId.dropFirst("unknown:".count))
      guard let project = catalog.projects.first(where: { $0.id == projectId }),
            let localId = ProjectVisibilitySections.localId(project) else { return nil }
      let ownerId = catalog.machineOwners[project.machineId] ?? ""
      let owned = !workspace.userId.isEmpty && ownerId == workspace.userId
      let sharedCloud =
        WorkspaceModePins.shared.allowsPlaintextOnlyFeature(workspace.workspaceId) &&
        !workspace.workspaceId.isEmpty &&
        ownerId == "svc_ws_\(workspace.workspaceId)"
      return ProjectSettingsTarget.LocalProjectTarget(
        machineId: project.machineId,
        machineName: catalog.machineNames[project.machineId].flatMap { $0.isEmpty ? nil : $0 } ?? project.machineId,
        machineOs: catalog.machineOs[project.machineId] ?? "",
        machineStatus: presence.status(of: project.machineId),
        localProjectId: localId,
        name: project.name.isEmpty ? localId : project.name,
        rootPath: project.rootPath,
        owned: owned,
        sharedCloud: sharedCloud,
        visibilityRow: nil,
        conversationCount: catalog.sessionCounts[projectId] ?? 0
      )
    }
    return nil
  }

  private func pushProjectDetail(_ target: ProjectSettingsTarget) {
    let controller = ProjectDetailController(
      target: target,
      workspaceId: workspace.workspaceId,
      userId: workspace.userId,
      liveVisibility: live && !failed && !unconfirmed,
      service: projectSettingsService,
      onVisibilityChanged: { [weak self] next in
        guard let self else { return }
        self.accept(next)
        self.failed = false
        self.changed()
        self.render()
      },
      onGithubUpdated: { [weak self] next in
        guard let self else { return }
        self.accept(next)
        self.failed = false
        self.changed()
        self.render()
      },
      onDeleted: { [weak self] in
        guard let self else { return }
        self.changed()
        self.read()
      },
      onRename: { [weak self] item, name in self?.rename(item, to: name) }
    )
    detail = controller
    LodyShell.shared.pushNative(controller, title: target.title, from: self)
  }

  // MARK: Rename

  /// The catalog with the names still being saved.
  private var namedCatalog: SettingsCatalog {
    var catalog = workspace.catalog
    guard !pendingNames.isEmpty else { return catalog }
    for index in catalog.projects.indices {
      if let pending = pendingNames[catalog.projects[index].id] { catalog.projects[index].name = pending.name }
    }
    return catalog
  }

  private func dropArrivedNames() {
    guard !pendingNames.isEmpty else { return }
    let names = Dictionary(workspace.catalog.projects.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
    pendingNames = pendingNames.filter { !$0.value.saved || names[$0.key] == $0.value.base }
  }

  /// Shows the name at once in the list and the open project, then saves it. The write outlives
  /// both pages; a failure restores the name and offers the typed one again.
  private func rename(_ item: ProjectSettingsTarget.LocalProjectTarget, to name: String) {
    let projectId = "\(item.machineId):local:\(item.localProjectId)"
    renameCount += 1
    let id = renameCount, workspaceId = workspace.workspaceId, userId = workspace.userId
    let base = workspace.catalog.projects.first { $0.id == projectId }?.name ?? item.name
    pendingNames[projectId] = PendingName(name: name, base: base, id: id)
    show(name, of: projectId)
    // Renames are saved in the order they were made.
    let previous = renameWrite
    renameWrite = Task { @MainActor [weak self, projectSettingsService] in
      await previous?.value
      do {
        _ = try await projectSettingsService.call(.renameLocalProject(
          RuntimeContract.ProjectSettingsParamsRenameLocalProject(
            workspaceId: workspaceId, userId: userId, machineId: item.machineId,
            localProjectId: item.localProjectId, name: name
          )
        ))
        guard let self, self.pendingNames[projectId]?.id == id else { return }
        self.pendingNames[projectId]?.saved = true
        self.dropArrivedNames()
        self.render()
      } catch {
        if let self {
          self.renameFailed(item, name: name, base: base, id: id)
        } else {
          LodyToastOverlay.shared.show(message: ProjectVisibilitySections.text("renameFailed"), kind: .error)
        }
      }
    }
  }

  private func renameFailed(
    _ item: ProjectSettingsTarget.LocalProjectTarget, name: String, base: String, id: Int
  ) {
    let projectId = "\(item.machineId):local:\(item.localProjectId)"
    let key = workspace.key
    // A newer rename of the same project keeps its own name on screen.
    let latest = pendingNames[projectId]?.id == id
    if latest {
      pendingNames[projectId] = nil
      show(workspace.catalog.projects.first { $0.id == projectId }?.name ?? base, of: projectId)
    }
    var reopen: (() -> Void)?
    if latest, renamePresenter != nil {
      reopen = { [weak self] in
        guard let self, self.workspace.key == key, let presenter = self.renamePresenter else { return }
        let shown = self.namedCatalog.projects.first { $0.id == projectId }?.name ?? base
        ProjectDisplayName.edit(current: shown, typed: name, rootPath: item.rootPath, from: presenter) { [weak self] next in
          self?.rename(item, to: next)
        }
      }
    }
    LodyToastOverlay.shared.show(
      message: ProjectVisibilitySections.text("renameFailed"), kind: .error,
      actionTitle: reopen == nil ? nil : String(localized: "common.edit", bundle: .lody), action: reopen
    )
  }

  private func show(_ name: String, of projectId: String) {
    if detail?.localProjectId == projectId { detail?.show(name: name) }
    render()
  }

  /// The page on screen that can present the editor again.
  private var renamePresenter: UIViewController? {
    let pages: [UIViewController?] = [detail, self]
    return pages.compactMap { $0 }.first { $0.viewIfLoaded?.window != nil && $0.presentedViewController == nil }
  }

  private func event(_ name: String, _ body: [String: Any]) {
    switch name {
    case "refresh":
      pulled = true
      if fixed == nil, !workspace.key.isEmpty {
        ProjectGroupStore.shared.refresh(userId: workspace.userId, workspaceId: workspace.workspaceId)
      }
      read()
    case "rowPress":
      guard let id = body["id"] as? String else { return }
      openDetail(for: id)
    case "rowAction":
      guard body["actionId"] as? String == "rename", let id = body["id"] as? String,
            let item = localTarget(for: id), item.canRename else { return }
      ProjectDisplayName.edit(current: item.name, rootPath: item.rootPath, from: self) { [weak self] name in
        self?.rename(item, to: name)
      }
    case "noticeAction", "unavailableAction":
      read()
    default:
      break
    }
  }

  static func cloud(_ request: VisibilityRequest, userId: String) async throws -> VisibilitySnapshot {
    let payload = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
    let snapshot = try JSONDecoder().decode(
      VisibilitySnapshot.self, from: Data(try await WorkspaceSettingsCloud.run(payload, userId: userId).utf8)
    )
    guard snapshot.valid else { throw CocoaError(.coderInvalidValue) }
    return snapshot
  }
}

extension SettingsWorkspace {
  @MainActor static var current: SettingsWorkspace {
    CatalogSession.published.settings.workspace
  }
}
