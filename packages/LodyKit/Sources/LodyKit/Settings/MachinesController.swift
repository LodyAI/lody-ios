import UIKit

/// Settings › Machines: the user's machines, then teammates', with status carried by the glyph.
@MainActor
class MachinesController: UIViewController {
  let list = LodyGroupedList(frame: .zero)
  private let service: MachinesService
  private let fixedScope: Bool
  private let search = LodyNavigationSearch()
  private var scopeKey = ""
  private var userId = ""
  private var workspaceId = ""
  private var encrypted = false
  private var snapshot: MachinesSnapshot?
  private var resolved: [ResolvedMachine] = []
  private var query = ""
  private var loading = true
  private var failed = false
  private var pulled = false
  private var live = false
  private var version = 0
  private var observer: NSObjectProtocol?
  private var cloudObserver: NSObjectProtocol?

  private var store: SettingsSnapshotStore<MachinesSnapshot>? {
    guard !fixedScope, !userId.isEmpty, !workspaceId.isEmpty else { return nil }
    return SettingsSnapshotStore(kind: "machines-v2", userId: userId, workspaceId: workspaceId)
  }

  private var searchable: Bool { resolved.count > MachinesProjection.searchThreshold }

  init(service: MachinesService = MachineSettingsCloud.live(), fixedScope: Bool = false) {
    self.service = service
    self.fixedScope = fixedScope
    super.init(nibName: nil, bundle: nil)
    title = MachinesProjection.text("title")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    if let observer { NotificationCenter.default.removeObserver(observer) }
    if let cloudObserver { NotificationCenter.default.removeObserver(cloudObserver) }
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    list.frame = view.bounds
    list.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    list.forwarded = { [weak self] name, body in self?.event(name, body) }
    list.setRefreshEnabled(true)
    list.setPlaceholder("")
    view.addSubview(list)

    search.configure(LodyNavigationSearch.Config(
      placeholder: MachinesProjection.text("search"),
      placement: "stacked",
      hideWhenScrolling: false,
      autoCapitalize: "none",
      obscureBackground: false,
      hideNavigationBar: false
    ))
    search.emit = { [weak self] event, text in
      guard let self, event == "change" || event == "cancel" else { return }
      let next = event == "cancel" ? "" : text
      guard next != query else { return }
      query = next
      render()
    }

    if !fixedScope {
      observer = NotificationCenter.default.addObserver(forName: .lodyCatalogDidChange, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.syncScope() }
      }
      cloudObserver = NotificationCenter.default.addObserver(forName: .lodyCloudMachinesDidChange, object: nil, queue: .main) { [weak self] note in
        let changedWorkspace = note.userInfo?["workspaceId"] as? String
        MainActor.assumeIsolated {
          guard let self else { return }
          if let changedWorkspace, !self.workspaceId.isEmpty, changedWorkspace != self.workspaceId { return }
          self.reapplyCloudMachines()
        }
      }
    }
    syncScope(force: true)
  }

  override func didMove(toParent parent: UIViewController?) {
    super.didMove(toParent: parent)
    renderHeader()
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    renderHeader()
  }

  private func syncScope(force: Bool = false) {
    guard let current = service.scope() else {
      scopeKey = ""
      userId = ""
      workspaceId = ""
      encrypted = false
      snapshot = nil
      resolved = []
      loading = false
      failed = false
      live = false
      render()
      return
    }
    let nextKey = "\(current.userId):\(current.workspaceId):\(current.encrypted)"
    guard force || nextKey != scopeKey else { return }
    scopeKey = nextKey
    userId = current.userId
    workspaceId = current.workspaceId
    encrypted = current.encrypted
    snapshot = nil
    resolved = []
    loading = true
    failed = false
    pulled = false
    live = false
    query = ""
    version += 1
    let requestVersion = version
    let cacheStore = store
    render()
    Task { [weak self] in
      let cached = await cacheStore?.read()
      guard let self, self.version == requestVersion else { return }
      if let cached, cached.userId == self.userId, cached.workspaceId == self.workspaceId, self.snapshot == nil {
        self.apply(cached, live: false)
      }
      self.refresh()
    }
  }

  func refresh(userInitiated: Bool = false) {
    guard !userId.isEmpty, !workspaceId.isEmpty else {
      loading = false
      pulled = false
      render()
      return
    }
    version += 1
    let requestVersion = version
    let currentUser = userId
    let currentWorkspace = workspaceId
    let isEncrypted = encrypted
    loading = true
    pulled = userInitiated
    render()
    if !isEncrypted && !fixedScope {
      Task { @MainActor in
        _ = await CloudMachinesStore.shared.refresh(workspaceId: currentWorkspace, force: userInitiated)
      }
    }
    Task { [weak self, service] in
      let result: Result<MachinesSnapshot, Error>
      do {
        result = .success(try await service.load(currentUser, currentWorkspace, isEncrypted))
      } catch {
        result = .failure(error)
      }
      guard let self, self.version == requestVersion else { return }
      switch result {
      case .success(let next):
        self.apply(next, live: true)
        self.store?.write(next)
        self.failed = false
      case .failure:
        self.failed = true
      }
      self.loading = false
      self.pulled = false
      self.render()
    }
  }

  private func apply(_ next: MachinesSnapshot, live: Bool) {
    snapshot = next
    let cloudMap = next.encrypted ? [:] : CloudMachinesStore.shared.displayInfoMap(for: next.workspaceId)
    resolved = MachinesProjection.resolve(next, cloudMachines: cloudMap)
    if live { self.live = true }
  }

  private func reapplyCloudMachines() {
    guard let snapshot else { return }
    let cloudMap = snapshot.encrypted ? [:] : CloudMachinesStore.shared.displayInfoMap(for: snapshot.workspaceId)
    let nextResolved = MachinesProjection.resolve(snapshot, cloudMachines: cloudMap)
    guard nextResolved != resolved else { return }
    resolved = nextResolved
    render()
  }

  private func renderHeader() {
    guard let item = parent?.navigationItem else { return }
    LodyNavigationHeader.of(item).search = searchable ? search : nil
    item.rightBarButtonItems = []
  }

  private func render() {
    renderHeader()
    if !searchable, !query.isEmpty { query = "" }
    let hasItems = !resolved.isEmpty
    list.setRefreshing(pulled && loading)
    list.setLoading(loading && !hasItems && !pulled)

    if !hasItems && !loading {
      list.setNotice(nil)
      list.setSections([], animated: false)
      list.setUnavailable(failed
        ? LodyListUnavailable(
          symbol: "wifi.exclamationmark",
          title: MachinesProjection.text("unavailableTitle"),
          message: MachinesProjection.text("unavailableMessage"),
          actionTitle: String(localized: "settings.state.tryAgain", bundle: .lody)
        )
        : LodyListUnavailable(
          symbol: "desktopcomputer",
          title: MachinesProjection.text("emptyTitle"),
          message: MachinesProjection.text("emptyMessage")
        ))
      return
    }

    list.setNotice(failed && !loading
      ? LodyListNotice(
        symbol: "exclamationmark.triangle",
        text: MachinesProjection.text("refreshFailed"),
        tint: "orange",
        actionSymbol: "arrow.clockwise",
        actionLabel: String(localized: "settings.state.tryAgain", bundle: .lody)
      )
      : nil)

    guard let snapshot else {
      list.setUnavailable(nil)
      list.setSections([], animated: false)
      return
    }
    let filtered = MachinesProjection.filter(resolved, query: query)
    if filtered.isEmpty {
      list.setSections([], animated: false)
      list.setUnavailable(LodyListUnavailable(symbol: "magnifyingglass", title: MachinesProjection.text("noResults")))
      return
    }
    list.setUnavailable(nil)
    let groups = MachinesProjection.groups(filtered, presenceState: snapshot.presenceState)
    var sections: [LodyListSection] = []
    for (id, machines) in [("mine", groups.mine), ("team", groups.team)] where !machines.isEmpty {
      var section = LodyListSection()
      section.id = id
      section.rows = machines.map { row(for: $0, snapshot: snapshot) }
      sections.append(section)
    }
    list.setSections(sections, animated: false)
  }

  private func row(for machine: ResolvedMachine, snapshot: MachinesSnapshot) -> LodyListRow {
    var row = LodyListRow()
    row.id = "machine:\(machine.id)"
    row.title = machine.displayName
    row.image = machine.symbol
    row.action = true
    row.navigates = true
    row.disclosure = true
    if !machine.access.isOwn { row.subtitle = machine.ownerDisplayName }
    var spoken: [String] = []
    if machine.isCloud {
      if let cloud = machine.cloud {
        row.status = CloudMachineFormatting.listStatus(for: cloud)
        let stateLabel = cloud.displayState == .provisioning
          ? CloudMachineFormatting.provisionStageLabel(cloud.provisionStage)
          : CloudMachineFormatting.displayStateShortLabel(cloud.displayState)
        row.subtitle = "\(CloudMachineFormatting.shapeCompactLabel(cloud.shape)) · \(stateLabel)"
        spoken.append(CloudMachineFormatting.badgeLabel())
        spoken.append(stateLabel)
      } else {
        row.subtitle = CloudMachineFormatting.badgeLabel()
        spoken.append(CloudMachineFormatting.badgeLabel())
      }
    } else if let online = machine.online(presenceState: snapshot.presenceState) {
      row.status = online ? "online" : "offline"
      spoken.append(String(localized: String.LocalizationValue(online ? "devices.online" : "devices.offline"), bundle: .lody))
    }
    if MachinesProjection.showsPrivateMark(machine, snapshot: snapshot) {
      row.trailingSymbol = "lock"
      row.trailingSymbolLabel = MachinesProjection.text("private")
    }
    row.accessibilityValue = spoken.joined(separator: ", ")
    return row
  }

  private func event(_ name: String, _ body: [String: Any]) {
    switch name {
    case "refresh":
      refresh(userInitiated: true)
    case "noticeAction", "unavailableAction":
      refresh(userInitiated: false)
    case "rowPress":
      guard let id = body["id"] as? String, id.hasPrefix("machine:") else { return }
      openDetail(machineId: String(id.dropFirst("machine:".count)))
    default:
      break
    }
  }

  private func openDetail(machineId: String) {
    guard let snapshot, let machine = resolved.first(where: { $0.id == machineId }) else { return }
    let detail = MachineDetailController(
      machine: machine,
      snapshot: snapshot,
      live: live,
      service: service,
      onMutated: { [weak self] in self?.refresh(userInitiated: false) }
    )
    LodyShell.shared.pushNative(detail, title: "", from: self)
  }
}
