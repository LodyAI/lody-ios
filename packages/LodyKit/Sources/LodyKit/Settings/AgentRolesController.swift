import LodyCore
import UIKit

@MainActor
class AgentRolesController: UIViewController {
  let list = LodyGroupedList(frame: .zero)
  let scope: SettingsScope
  private let service: AgentRoleService
  private let search = LodyNavigationSearch()
  private var workspace = SettingsWorkspace()
  private var snapshot: AgentRoleSnapshot?
  private var query = ""
  private var loading = true
  private var failed = false
  private var pulled = false
  private var syncedAt: Double?
  private var version = 0
  private var scopeVersion = 0
  /// Whether the shown list is from a live read; cached rows never authorize writes.
  private var live = false
  private var mutating = false
  private var pendingRefresh = false
  private var observer: NSObjectProtocol?
  private var rolesObserver: NSObjectProtocol?
  private var foregroundObserver: NSObjectProtocol?
  private var cloudObserver: NSObjectProtocol?
  private var store: SettingsSnapshotStore<AgentRoleSnapshot> {
    SettingsSnapshotStore(kind: "agent-roles", userId: workspace.userId, workspaceId: workspace.workspaceId)
  }

  private var searchable: Bool { (snapshot?.roles.count ?? 0) > AgentRoleSections.searchThreshold }

  init(scope: SettingsScope = .catalog, service: @escaping AgentRoleService = AgentRolesController.cloud) {
    self.scope = scope
    self.service = service
    super.init(nibName: nil, bundle: nil)
    title = AgentRoleSections.text("title")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    if let observer { NotificationCenter.default.removeObserver(observer) }
    if let rolesObserver { NotificationCenter.default.removeObserver(rolesObserver) }
    if let foregroundObserver { NotificationCenter.default.removeObserver(foregroundObserver) }
    if let cloudObserver { NotificationCenter.default.removeObserver(cloudObserver) }
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    list.frame = view.bounds
    list.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    list.forwarded = { [weak self] name, body in self?.event(name, body) }
    list.setRefreshEnabled(true)
    view.addSubview(list)

    search.configure(LodyNavigationSearch.Config(
      placeholder: AgentRoleSections.text("search"),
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

    observer = NotificationCenter.default.addObserver(forName: scope.change, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.handleScopeChange() }
    }
    rolesObserver = NotificationCenter.default.addObserver(forName: .lodyRolesChanged, object: nil, queue: .main) { [weak self] notification in
      let eventScope = notification.userInfo?["scopeKey"] as? String
      MainActor.assumeIsolated { self?.handleRolesChanged(scopeKey: eventScope) }
    }
    foregroundObserver = NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.handleForeground() }
    }
    cloudObserver = NotificationCenter.default.addObserver(forName: .lodyCloudMachinesDidChange, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.render() }
    }
    sync(force: true)
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    renderHeader()
    if pendingRefresh, !loading, !mutating {
      pendingRefresh = false
      refresh()
    }
  }

  override func didMove(toParent parent: UIViewController?) {
    super.didMove(toParent: parent)
    renderHeader()
  }

  private func handleScopeChange() {
    let next = scope.current()
    if next.key != workspace.key {
      sync()
      return
    }
    guard viewIfLoaded?.window != nil, !loading, !mutating else { return }
    if !live || failed { refresh() }
  }

  private func handleRolesChanged(scopeKey: String?) {
    guard let scopeKey, scopeKey == workspace.key else { return }
    if mutating || loading || viewIfLoaded?.window == nil {
      pendingRefresh = true
      return
    }
    refresh()
  }

  private func handleForeground() {
    if mutating || loading || viewIfLoaded?.window == nil {
      pendingRefresh = true
      return
    }
    refresh()
  }

  func sync(force: Bool = false) {
    let next = scope.current()
    guard force || next.key != workspace.key else { return }
    workspace = next
    snapshot = nil
    query = ""
    syncedAt = nil
    live = false
    mutating = false
    pendingRefresh = false
    scopeVersion += 1
    let currentScopeVersion = scopeVersion, store = store
    // Restore the last accepted list in parallel while the live read runs immediately.
    Task { [weak self] in
      let cached = await store.read()
      guard let self, self.scopeVersion == currentScopeVersion else { return }
      if let cached, self.snapshot == nil, !self.live {
        self.snapshot = cached
        self.render()
      }
    }
    refresh()
  }

  private func refresh() {
    version += 1
    let id = version
    loading = true
    failed = false
    render()
    Task { [weak self, service] in
      let next = try? await service(.list)
      guard let self, self.version == id else { return }
      if let next {
        self.accept(next)
      } else {
        self.failed = true
      }
      self.loading = false
      self.pulled = false
      self.render()
      if self.pendingRefresh, !self.mutating, self.viewIfLoaded?.window != nil {
        self.pendingRefresh = false
        self.refresh()
      }
    }
  }

  private func accept(_ next: AgentRoleSnapshot) {
    snapshot = next
    syncedAt = LodyRelativeTime.now()
    live = true
    failed = false
    store.write(next)
  }

  private func render() {
    if !searchable, !query.isEmpty { query = "" }
    let state = LodyListState.make(
      title: AgentRoleSections.text("unavailable"), hasData: snapshot != nil, loading: loading, failed: failed,
      syncedAt: syncedAt
    )
    list.setRefreshing(pulled && loading)
    list.setLoading(state.loading)
    list.setNotice(state.notice)
    list.setUnavailable(state.unavailable)
    if let snapshot {
      let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      let visibleRoles: [AgentRole]
      if needle.isEmpty {
        visibleRoles = snapshot.roles
      } else {
        visibleRoles = snapshot.roles.filter { role in
          role.name.lowercased().contains(needle)
            || role.description.lowercased().contains(needle)
            || role.targets.contains {
              $0.machineName.lowercased().contains(needle)
                || $0.agentName.lowercased().contains(needle)
                || ($0.alias?.lowercased().contains(needle) == true)
            }
        }
      }
      list.setPlaceholder(visibleRoles.isEmpty ? AgentRoleSections.text(needle.isEmpty ? "empty" : "noMatchingRoles") : "")
      let effective = effectiveSnapshot(snapshot)
      list.setSections(
        AgentRoleSections.make(
          visibleRoles,
          userId: workspace.userId,
          agents: effective.agents,
          capabilities: effective.capabilities ?? [],
          onlineMachineIds: effective.onlineMachineIds.map(Set.init)
        ),
        animated: false
      )
    } else {
      list.setPlaceholder("")
      list.setSections([], animated: false)
    }
    renderHeader()
  }

  private func renderHeader() {
    guard let item = parent?.navigationItem else { return }
    LodyNavigationHeader.of(item).search = searchable ? search : nil
    let add = LodyFormController.barButton(symbol: "plus", label: AgentRoleSections.text("add")) { [weak self] in
      self?.edit(nil)
    }
    add.isEnabled = live && snapshot?.agents.isEmpty == false
    item.rightBarButtonItems = [add]
  }

  private func event(_ name: String, _ body: [String: Any]) {
    switch name {
    case "rowPress":
      guard let role = snapshot?.roles.first(where: { "role:\($0.id)" == body["id"] as? String }) else { return }
      edit(role)
    case "refresh":
      pulled = true
      refresh()
    case "noticeAction", "unavailableAction":
      refresh()
    default:
      break
    }
  }

  private func edit(_ role: AgentRole?) {
    guard let rawSnapshot = snapshot else { return }
    let snapshot = effectiveSnapshot(rawSnapshot)
    if role == nil, !live { return }
    let key = workspace.key
    let editor = AgentRoleEditorController(
      workspace: workspace,
      scope: scope,
      role: role,
      snapshot: snapshot,
      writable: live,
      service: service
    )
    var previous: AgentRoleSnapshot?
    editor.willChange = { [weak self] id, next in
      guard let self, self.workspace.key == key, var current = self.snapshot else { return }
      previous = current
      self.mutating = true
      self.pendingRefresh = false
      // Older reads must not overwrite the optimistic row.
      self.version += 1
      self.loading = false
      if let next {
        if let index = current.roles.firstIndex(where: { $0.id == id }) { current.roles[index] = next }
        else { current.roles.append(next) }
        current.roles.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
      } else {
        current.roles.removeAll { $0.id == id }
      }
      self.snapshot = current
      self.render()
    }
    editor.failed = { [weak self] in
      guard let self, self.workspace.key == key else { return }
      self.mutating = false
      self.pendingRefresh = false
      if let previous { self.snapshot = previous }
      self.render()
      self.refresh()
    }
    editor.saved = { [weak self] next in
      guard let self, self.workspace.key == key else { return }
      self.mutating = false
      self.version += 1
      self.loading = false
      self.accept(next)
      self.render()
      if self.pendingRefresh, self.viewIfLoaded?.window != nil {
        self.pendingRefresh = false
        self.refresh()
      }
    }
    let pageTitle = role?.name.isEmpty == false ? (role?.name ?? "") : AgentRoleSections.text("add")
    LodyShell.shared.pushNative(editor, title: pageTitle, from: self)
  }

  private func effectiveSnapshot(_ raw: AgentRoleSnapshot) -> AgentRoleSnapshot {
    let readyCloudIds = CloudMachinesStore.shared.readyCloudMachineIds(for: workspace.workspaceId)
    guard !readyCloudIds.isEmpty else { return raw }
    var next = raw
    let merged = Set(raw.onlineMachineIds ?? []).union(readyCloudIds)
    next.onlineMachineIds = Array(merged).sorted()
    return next
  }

  static func cloud(_ request: AgentRoleRequest) async throws -> AgentRoleSnapshot {
    guard let runtime = DataRuntime.current else {
      throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
    }
    return try await runtime.workspaceCall(RuntimeContract.Calls.AgentRoles.self) { workspaceId, userId in
      switch request {
      case .list:
        .list(.init(workspaceId: workspaceId, userId: userId))
      case .save(let id, let base, let fields, let targets):
        .save(.init(
          workspaceId: workspaceId,
          userId: userId,
          id: id,
          base: base,
          fields: fields,
          targets: targets
        ))
      case .delete(let base):
        .delete(.init(workspaceId: workspaceId, userId: userId, base: base))
      }
    }
  }
}

@MainActor
struct SettingsScope {
  var change: Notification.Name
  var current: @MainActor () -> SettingsWorkspace

  static let catalog = SettingsScope(change: .lodyCatalogDidChange) { .current }
}
