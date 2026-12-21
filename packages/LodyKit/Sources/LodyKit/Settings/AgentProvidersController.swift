import LodyCore
import UIKit

struct AgentProviderRequest: Encodable, Sendable {
  var workspaceId: String
  var action: String
  var machineId: String?
  var id: String?
  var setup: AgentProviderSetup?
  var base: AgentProviderItem?
  var fields: AgentProviderFields?
  var revision: Int?
  var decision: String?

  private enum CodingKeys: String, CodingKey { case workspaceId, action, machineId, id, setup, base, fields, revision, decision }
  func encode(to encoder: Encoder) throws {
    var values = encoder.container(keyedBy: CodingKeys.self)
    try values.encode(workspaceId, forKey: .workspaceId)
    try values.encode(action, forKey: .action)
    try values.encodeIfPresent(machineId, forKey: .machineId)
    try values.encodeIfPresent(id, forKey: .id)
    try values.encodeIfPresent(setup, forKey: .setup)
    if let base { try values.encode(base, forKey: .base) }
    else if action == "save" { try values.encodeNil(forKey: .base) }
    try values.encodeIfPresent(fields, forKey: .fields)
    try values.encodeIfPresent(revision, forKey: .revision)
    try values.encodeIfPresent(decision, forKey: .decision)
  }
}

typealias AgentProviderService = @MainActor (AgentProviderRequest) async throws -> AgentProviderSnapshot

@MainActor
final class AgentProvidersController: UIViewController {
  let list = LodyGroupedList(frame: .zero)
  private let scope: SettingsActor
  private let service: AgentProviderService
  private let details: ProviderDetailService
  private let agentUsage: @MainActor () -> [String: AgentUsage]
  private var snapshot: AgentProviderSnapshot?
  private var selectedID: String?
  private var loading = false
  private var failed = false
  private var busy = false
  private var generation = 0
  private var loadedAt: Double?
  private var observer: NSObjectProtocol?
  private var providersObserver: NSObjectProtocol?
  private var refreshObserver: NSObjectProtocol?
  private var foregroundObserver: NSObjectProtocol?
  private var retryTask: Task<Void, Never>?
  /// Providers whose models and modes are being read (`AgentProviderSections.refreshKey`) and their
  /// progress line; each refreshes on its own, and a repeated tap on one is ignored.
  private var refreshing: [String: String] = [:]
  /// The machine whose subscription quotas were last re-read on appearing, selection or foreground.
  private var quotaMachine: String?
  private var quotaInFlight: Set<String> = []
  private var trailingButtons: [String: LodyListAccessoryButton] = [:]
  private var pendingMachines: Set<String> = []
  private var live = false
  private var lastContext = RemoteSettingsContext()
  private lazy var addItem: UIBarButtonItem = {
    let item = LodyFormController.barButton(symbol: "plus", label: AgentProviderSections.text("add")) { [weak self] in
      self?.startAddFlow()
    }
    item.accessibilityIdentifier = "provider-add"
    return item
  }()

  private lazy var quotaRowRegistration = UICollectionView.CellRegistration<UICollectionViewListCell, AgentProviderRowContent> { cell, _, content in
    cell.contentConfiguration = content
    cell.accessories = [.disclosureIndicator(options: .init(tintColor: .lodyTertiary))]
  }

  private lazy var machineStripRegistration = UICollectionView.CellRegistration<UICollectionViewListCell, AgentMachineStripContent> { cell, _, content in
    cell.contentConfiguration = content
    cell.accessories = []
    var bg = UIBackgroundConfiguration.clear()
    bg.backgroundColor = .clear
    cell.backgroundConfiguration = bg
  }

  private var store: SettingsSnapshotStore<AgentProviderSnapshot> {
    SettingsSnapshotStore(kind: "agent-providers", userId: scope.userId, workspaceId: scope.workspaceId)
  }

  init(scope: SettingsActor, service: @escaping AgentProviderService = AgentProvidersController.cloud,
       details: ProviderDetailService = .cloud,
       agentUsage: @escaping @MainActor () -> [String: AgentUsage] = { RemoteSettingsContext.current().agentUsage }) {
    self.scope = scope
    self.service = service
    self.details = details
    self.agentUsage = agentUsage
    super.init(nibName: nil, bundle: nil)
    title = RemoteSettingsSections.remote("agent")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    retryTask?.cancel()
    if let observer { NotificationCenter.default.removeObserver(observer) }
    if let providersObserver { NotificationCenter.default.removeObserver(providersObserver) }
    if let refreshObserver { NotificationCenter.default.removeObserver(refreshObserver) }
    if let foregroundObserver { NotificationCenter.default.removeObserver(foregroundObserver) }
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    SettingsPage.host(list, in: self) { [weak self] name, body in self?.event(name, body) }
    _ = quotaRowRegistration
    _ = machineStripRegistration
    list.setRefreshEnabled(true)
    scope.watch(self) { [weak self] in
      guard let self else { return }
      self.retryTask?.cancel()
      self.generation += 1
      self.pendingMachines.removeAll()
      self.snapshot = nil
      self.selectedID = nil
      self.busy = false
      self.refreshing = [:]
      self.quotaMachine = nil
      self.quotaInFlight.removeAll()
      self.loading = false
      self.loadedAt = nil
      self.live = false
      self.restoreThenRefresh()
    }
    providersObserver = NotificationCenter.default.addObserver(forName: .lodyProvidersChanged, object: nil, queue: .main) { [weak self] notification in
      guard let event = notification.object as? RuntimeContract.AgentProvidersChangedEvent else { return }
      let eventScope = notification.userInfo?["scopeKey"] as? String
      MainActor.assumeIsolated {
        guard let self, self.scope.valid, eventScope == self.scope.key else { return }
        self.pendingMachines.insert(event.machineId)
        self.render()
      }
    }
    refreshObserver = NotificationCenter.default.addObserver(forName: .lodyProviderRefreshProgress, object: nil, queue: .main) { [weak self] notification in
      guard let progress = notification.object as? RuntimeContract.AgentProviderRefreshProgress else { return }
      let eventScope = notification.userInfo?["scopeKey"] as? String
      MainActor.assumeIsolated {
        let key = AgentProviderSections.refreshKey(machineId: progress.machineId, id: progress.id)
        guard let self, self.scope.valid, eventScope == self.scope.key, self.refreshing[key] != nil else { return }
        self.refreshing[key] = AgentProviderSections.refreshProgress(
          modelName: progress.modelName, index: progress.index, total: progress.total)
        self.render()
      }
    }
    // Desktop re-reads subscription quotas whenever the page becomes visible again.
    foregroundObserver = NotificationCenter.default.addObserver(
      forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.quotaMachine = nil
        self.refreshQuotas()
      }
    }
    lastContext = RemoteSettingsContext.current()
    observer = NotificationCenter.default.addObserver(forName: .lodyCatalogDidChange, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, self.viewIfLoaded?.window != nil else { return }
        let next = RemoteSettingsContext.current()
        guard next != self.lastContext else { return }
        let presenceChanged = next.presence != self.lastContext.presence || next.connected != self.lastContext.connected
        self.lastContext = next
        if presenceChanged {
          guard !self.loading, !self.busy else { return }
          self.refresh()
        } else {
          self.render()
        }
      }
    }
    restoreThenRefresh()
  }

  override func didMove(toParent parent: UIViewController?) {
    super.didMove(toParent: parent)
    renderHeader()
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    // Coming back to the page (from the editor or Usage) reads the quotas again, as desktop's rows do.
    quotaMachine = nil
    refreshQuotas()
  }

  private func restoreThenRefresh() {
    let key = scope.key, store = store, version = generation
    guard scope.valid else { return refresh() }
    Task { [weak self] in
      let cached = await store.read()
      guard let self, self.scope.key == key, self.generation == version else { return }
      if let cached, self.snapshot == nil {
        self.snapshot = cached
        self.selectedID = AgentProviderSections.selected(cached, id: self.selectedID)?.id
      }
      self.refresh()
    }
  }

  private var machine: AgentProviderMachine? {
    snapshot.flatMap { AgentProviderSections.selected($0, id: selectedID) }
  }

  private func refresh(machineID: String? = nil, retryAttempt: Int = 0) {
    guard !busy else { return }
    retryTask?.cancel()
    generation += 1
    let version = generation, key = scope.key
    guard scope.valid else {
      failed = true
      loading = false
      render()
      return
    }
    loading = true
    failed = false
    if snapshot == nil { render() }
    let request = AgentProviderRequest(workspaceId: scope.workspaceId, action: "list", machineId: machineID)
    Task { [weak self, service] in
      do {
        let next = try await service(request)
        guard let self, self.generation == version, self.scope.key == key else { return }
        self.loading = false
        if let machineID { self.accept(AgentProviderSections.merging(next, into: self.snapshot, machineID: machineID)) }
        else { self.accept(next) }
        self.render()
      } catch {
        guard let self, self.generation == version, self.scope.key == key else { return }
        self.loading = false
        let delays = [1, 2, 4]
        if retryAttempt < delays.count {
          let wait = delays[retryAttempt]
          self.retryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(wait)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.refresh(machineID: machineID, retryAttempt: retryAttempt + 1)
          }
        } else {
          self.failed = true
          self.render()
        }
      }
    }
  }

  private func accept(_ next: AgentProviderSnapshot) {
    snapshot = next
    selectedID = AgentProviderSections.selected(next, id: selectedID)?.id
    loadedAt = LodyRelativeTime.now()
    failed = false
    live = true
    var saved = next
    saved.authRequired = nil
    store.write(saved)
  }

  private func render() {
    guard isViewLoaded else { return }
    if !busy, !loading, !failed, let changedMachine = pendingMachines.sorted().first {
      pendingMachines.remove(changedMachine)
      refresh(machineID: changedMachine)
      return
    }
    SettingsPage.apply(LodyListState.make(
      title: String(localized: "settings.unavailable.agent", bundle: .lody), hasData: snapshot != nil,
      loading: loading, failed: failed, syncedAt: loadedAt
    ), to: list)
    list.setRefreshing(false)
    list.setPlaceholder(snapshot?.machines.isEmpty == true ? AgentProviderSections.text("noMachines") : "")
    list.setSections(snapshot.map { snapshot -> [LodyListSection] in
      let usage = agentUsage()
      let sections = AgentProviderSections.make(snapshot, selectedID: selectedID, busy: busy || !live, usage: usage, refreshing: refreshing)
      guard let machine else { return sections }
      let withStrip = withMachineStrip(sections, snapshot: snapshot, selectedMachine: machine)
      // A blocked machine lists names only, without quota lines.
      guard machine.block == nil else { return withStrip }
      return withQuotaLines(withStrip, snapshot: snapshot, machine: machine,
                            windows: AgentProviderSections.usageWindows(snapshot, machine: machine, usage: usage, now: LodyRelativeTime.now()))
    } ?? [], animated: false)
    renderHeader()
    refreshQuotas()
  }

  /// Desktop's `useProviderQuotaRefresh`: once the selected machine's list is live, online and
  /// manageable, ask the machine to re-read each quota-refreshable provider's subscription usage —
  /// when the page appears, when another machine is chosen and when the app returns to the
  /// foreground. One request per provider at a time; failures stay silent (Usage keeps a manual Refresh).
  private func refreshQuotas() {
    guard live, viewIfLoaded?.window != nil, let snapshot, let machine,
          machine.online, machine.canManage, quotaMachine != machine.id else { return }
    quotaMachine = machine.id
    let key = scope.key, workspaceId = scope.workspaceId
    for provider in snapshot.providers where provider.machineId == machine.id
      && provider.quotaRefreshable == true && provider.needsReview != true {
      let target = AgentProviderSections.refreshKey(machineId: machine.id, id: provider.id)
      guard quotaInFlight.insert(target).inserted else { continue }
      let request = ProviderOperationRequest(workspaceId: workspaceId, machineId: machine.id, id: provider.id,
                                             action: "rate-limits-refresh", cliType: nil, agentType: nil)
      Task { [weak self, details] in
        _ = try? await details.operation(request)
        guard let self, self.scope.key == key else { return }
        self.quotaInFlight.remove(target)
      }
    }
  }

  /// Replaces the computer selector row with an interactive horizontal pill strip showing online
  /// presence, device icon and lock state so switching computers takes one tap with zero prose.
  private func withMachineStrip(_ sections: [LodyListSection], snapshot: AgentProviderSnapshot, selectedMachine: AgentProviderMachine) -> [LodyListSection] {
    let key = scope.key
    let registration = machineStripRegistration
    let content = AgentMachineStripContent(
      machines: snapshot.machines,
      selectedID: selectedMachine.id,
      onSelect: { [weak self] id in
        guard let self, self.scope.key == key, self.selectedID != id else { return }
        self.selectedID = id
        self.render()
      }
    )
    return sections.map { section in
      guard section.id == "provider-machine" else { return section }
      var next = section
      next.rows = section.rows.map { row in
        guard row.id == "provider-machine-picker" else { return row }
        var row = row
        row.action = false
        row.disclosure = false
        row.customCell = { collection, index in
          let cell = collection.dequeueConfiguredReusableCell(using: registration, for: index, item: content)
          cell.accessibilityIdentifier = "provider-machine-picker"
          return cell
        }
        return row
      }
      return next
    }
  }

  private func withQuotaLines(_ sections: [LodyListSection], snapshot: AgentProviderSnapshot, machine: AgentProviderMachine,
                              windows: [String: [LodyListVisualItem]]) -> [LodyListSection] {
    sections.map { section in
      guard section.id == "providers" else { return section }
      var next = section
      next.rows = section.rows.map { row in
        guard row.id.hasPrefix("provider:"),
              let provider = snapshot.providers.first(where: { "provider:\($0.id)" == row.id && $0.machineId == machine.id }),
              let quota = windows[provider.id], !quota.isEmpty else { return row }
        var row = row
        // When the quota is the only subtitle, show progress in that same slot.
        let useQuotaLine = row.trailingActionState == .running && AgentProviderSections.subtitle(provider).isEmpty
        let content = AgentProviderRowContent(
          title: row.title, subtitle: useQuotaLine ? "" : row.subtitle, asset: row.imageAsset, symbol: row.image,
          windows: quota, progress: useQuotaLine ? row.subtitle : nil,
          onQuota: { [weak self] in self?.showUsage(provider) }
        )
        let registration = quotaRowRegistration
        let id = row.id, title = row.title, subtitle = row.subtitle, summary = row.accessibilityValue
        let usageLabel = AgentProviderSections.text("usage")
        let trailing = row.trailingAction, trailingState = row.trailingActionState
        let button = trailing.map { _ in trailingButton(for: id) }
        row.customCell = { [weak self] collection, index in
          let cell = collection.dequeueConfiguredReusableCell(using: registration, for: index, item: content)
          cell.accessibilityIdentifier = id
          cell.isAccessibilityElement = true
          cell.accessibilityLabel = [title, subtitle].filter { !$0.isEmpty }.joined(separator: ", ")
          cell.accessibilityValue = summary
          cell.accessibilityTraits = .button
          cell.accessibilityCustomActions = [UIAccessibilityCustomAction(name: usageLabel) { _ in
            MainActor.assumeIsolated { self?.showUsage(provider) }
            return true
          }]
          if let trailing, let button {
            // The same quiet Refresh button the system rows draw, just inside the chevron.
            button.update(trailing, state: trailingState)
            button.accessibilityIdentifier = id + ":" + trailing.id
            button.onTap = { self?.event("rowAction", ["id": id, "actionId": trailing.id]) }
            cell.accessories = [.disclosureIndicator(options: .init(tintColor: .lodyTertiary)), button.accessory]
            if trailingState == .ready {
              cell.accessibilityCustomActions?.append(UIAccessibilityCustomAction(name: trailing.title) { _ in
                MainActor.assumeIsolated { self?.event("rowAction", ["id": id, "actionId": trailing.id]) }
                return true
              })
            }
          }
          return cell
        }
        return row
      }
      return next
    }
  }

  /// One Refresh button per quota row, kept across renders so a running spinner does not restart.
  private func trailingButton(for id: String) -> LodyListAccessoryButton {
    if let button = trailingButtons[id] { return button }
    let button = LodyListAccessoryButton()
    trailingButtons[id] = button
    return button
  }

  private func showUsage(_ provider: AgentProviderItem) {
    guard let machine, machine.id == provider.machineId else { return }
    let controller = AgentProviderUsageController(
      machine: machine,
      item: provider,
      scope: scope,
      details: details,
      canRefresh: live && !busy && machine.block == nil
    )
    LodyShell.shared.pushNative(controller, title: AgentProviderUsageController.sheetTitle(provider), from: self)
  }

  private func renderHeader() {
    addItem.isEnabled = live && !busy && machine.map { $0.canManage && $0.online } == true
    if parent?.navigationItem.rightBarButtonItems?.first !== addItem {
      parent?.navigationItem.rightBarButtonItems = [addItem]
    }
  }

  private func event(_ name: String, _ body: [String: Any]) {
    if ["refresh", "noticeAction", "unavailableAction"].contains(name) { refresh(); return }
    guard let id = body["id"] as? String else { return }
    // A blocked machine's providers are listed, not opened.
    guard let machine, machine.block == nil else { return }
    if name == "rowAction", body["actionId"] as? String == "refresh",
       let item = snapshot?.providers.first(where: { "provider:\($0.id)" == id && $0.machineId == machine.id }) {
      if live, !item.readOnly, item.needsReview != true { refreshModels(item, machine: machine) }
      return
    }
    guard !busy else { return }
    if id == "providers-empty", live, machine.canManage, machine.online {
      startAddFlow()
      return
    }
    if let item = snapshot?.providers.first(where: { "provider:\($0.id)" == id && $0.machineId == machine.id }) {
      let action = name == "rowAction" ? body["actionId"] as? String : "edit"
      switch action {
      case "edit" where item.needsReview == true:
        if live, machine.canManage { pushReview(item, machine: machine) }
      case "edit": pushEditor(for: item, selectedOption: nil, from: self)
      case "delete" where live && !item.readOnly && machine.canManage:
        confirmDelete(name: item.name) { [weak self] in self?.mutate("delete", item: item) }
      default: break
      }
    } else if let setup = snapshot?.setups.first(where: { "provider-setup:\($0.id)" == id && $0.machineId == machine.id }) {
      if name == "rowAction", body["actionId"] as? String == "deleteSetup", setup.canDelete {
        confirmDelete(name: setup.name) { [weak self] in self?.mutate("deleteSetup", setup: setup) }
      } else if setup.status == "awaiting-auth", machine.online, !machine.readOnly, machine.supportsAuthentication == true {
        let target = ProviderTarget(workspaceId: scope.workspaceId, machineId: machine.id, id: setup.id)
        let controller = AgentProviderAuthController(target: target, methods: [], scope: scope, service: details)
        controller.authenticated = { [weak self] in self?.refresh() }
        LodyShell.shared.pushNative(controller, title: setup.name, from: self)
      } else if setup.canRetry {
        mutate("retrySetup", setup: setup)
      }
    }
  }

  private func pushReview(_ item: AgentProviderItem, machine: AgentProviderMachine) {
    let controller = AgentProviderReviewController(machine: machine, item: item, scope: scope, service: service)
    controller.decided = { [weak self] next in
      guard let self else { return }
      self.accept(AgentProviderSections.merging(next, into: self.snapshot, machineID: machine.id))
      self.render()
    }
    LodyShell.shared.pushNative(controller, title: AgentProviderReviewController.title(item), from: self)
  }

  private func availableCatalog(for machine: AgentProviderMachine) -> [AgentProviderCatalogItem] {
    let filtered = (snapshot?.catalog ?? []).filter {
      $0.cliType != "custom" && (machine.supportsSetup || $0.cliType != "builtin" || $0.agentType == "deepseek")
    }
    return filtered + [
      AgentProviderCatalogItem(id: "custom", name: AgentProviderSections.text("custom"), cliType: "custom", agentType: "custom"),
    ]
  }

  /// Level 1 -> Level 2A (Type Picker) -> Level 2B (Configure), popping straight back to Level 1 on Create.
  private func startAddFlow() {
    guard let machine, !busy, live, machine.canManage, machine.online else { return }
    let options = availableCatalog(for: machine)
    var pickerRef: AgentProviderTypePickerController?
    let picker = AgentProviderTypePickerController(options: options) { [weak self] chosen in
      guard let self, let source = pickerRef else { return }
      self.pushEditor(for: nil, selectedOption: chosen, from: source)
    }
    pickerRef = picker
    LodyShell.shared.pushNative(picker, title: AgentProviderSections.text("chooseType"), from: self)
  }

  private func pushEditor(for item: AgentProviderItem?, selectedOption: AgentProviderCatalogItem?, from source: UIViewController) {
    guard let machine, !busy else { return }
    if item == nil && (!live || !machine.canManage || !machine.online) { return }
    let key = scope.key
    let sameTypeCount = AgentProviderSections.sameTypeCount(
      snapshot, machineID: machine.id, agentType: item?.agentType ?? selectedOption?.agentType ?? "", excluding: item?.id
    )
    let editor = AgentProviderEditorController(
      machine: machine,
      item: item,
      catalog: availableCatalog(for: machine),
      selectedOption: selectedOption,
      scope: scope,
      service: service,
      details: details,
      presets: snapshot?.presets ?? [],
      sameTypeCount: sameTypeCount
    )
    editor.returnTarget = self
    editor.willSave = { [weak self] provisional in
      guard let self, self.scope.key == key, var current = self.snapshot else { return }
      current.providers.removeAll { $0.id == provisional.id && $0.machineId == provisional.machineId }
      current.providers.append(provisional)
      self.snapshot = current
      self.render()
    }
    editor.saveFailed = { [weak self] in
      guard let self, self.scope.key == key else { return }
      self.refresh()
    }
    editor.deleteRequested = { [weak self] target in
      guard let self, self.scope.key == key else { return }
      self.mutate("delete", item: target)
    }
    editor.saved = { [weak self] next in
      guard let self, self.scope.key == key else { return }
      self.generation += 1
      self.accept(AgentProviderSections.merging(next, into: self.snapshot, machineID: machine.id))
      self.render()
    }
    let pageTitle: String
    if let item, !item.name.isEmpty { pageTitle = item.name }
    else if let selectedOption { pageTitle = selectedOption.name }
    else { pageTitle = AgentProviderSections.text("add") }
    LodyShell.shared.pushNative(editor, title: pageTitle, from: source)
  }

  private func confirmDelete(name: String, perform: @escaping @MainActor () -> Void) {
    let key = scope.key
    SettingsPage.confirm(from: self, title: AgentProviderSections.text("delete"), message: String.localizedStringWithFormat(
      AgentProviderSections.text("deleteConfirm"), name
    ), action: AgentProviderSections.text("delete"), destructive: true) { [weak self] in
      guard let self, self.scope.key == key else { return }
      perform()
    }
  }

  private func mutate(_ action: String, item: AgentProviderItem? = nil, setup: AgentProviderSetup? = nil) {
    guard !busy, live, let machine, machine.canManage else { return }
    generation += 1
    let version = generation, key = scope.key
    let previous = snapshot
    if action == "delete", let item, var current = snapshot {
      current.providers.removeAll { $0.id == item.id && $0.machineId == item.machineId }
      snapshot = current
    } else if action == "deleteSetup", let setup, var current = snapshot {
      current.setups.removeAll { $0.id == setup.id && $0.machineId == setup.machineId }
      snapshot = current
    }
    busy = true
    render()
    let request = AgentProviderRequest(workspaceId: scope.workspaceId, action: action, machineId: machine.id,
                                       setup: setup, base: item)
    Task { [weak self, service] in
      do {
        let next = try await service(request)
        guard let self, self.generation == version, self.scope.key == key else { return }
        self.busy = false
        self.accept(AgentProviderSections.merging(next, into: self.snapshot, machineID: machine.id))
        self.render()
        if next.authRequired == true {
          LodyToastOverlay.shared.show(message: AgentProviderSections.text("authRequired"), kind: .warning)
        }
      } catch {
        guard let self, self.generation == version, self.scope.key == key else { return }
        self.busy = false
        self.snapshot = previous
        LodyToastOverlay.shared.show(message: AgentProviderSections.writeMessage(error), kind: .error)
        self.render()
        self.refresh()
      }
    }
  }

  /// Desktop's `useProviderRefresh`: one refresh per provider at a time, others may run alongside;
  /// "Refreshing models and modes…" until the machine reports the model it is reading.
  private func refreshModels(_ item: AgentProviderItem, machine: AgentProviderMachine) {
    let target = AgentProviderSections.refreshKey(machineId: machine.id, id: item.id)
    guard live, refreshing[target] == nil, ProviderRefreshRegistry.begin(target) else { return }
    let key = scope.key
    refreshing[target] = AgentProviderSections.agentText("provider.refreshing")
    render()
    let request = ProviderTarget(workspaceId: scope.workspaceId, machineId: machine.id, id: item.id, readModelOptions: true)
    let name = AgentProviderSections.displayName(item), readAt = item.capabilitiesReadAt
    Task { [weak self, details] in
      let result: Result<ProviderProbe, Error>
      do { result = .success(try await details.probe(request)) } catch { result = .failure(error) }
      ProviderRefreshRegistry.end(target)
      guard let self, self.scope.key == key, self.refreshing.removeValue(forKey: target) != nil else { return }
      let outcome = Self.refreshOutcome(result, name: name, previousReadAt: readAt)
      LodyToastOverlay.shared.show(message: outcome.message, kind: outcome.kind)
      // Re-read this machine's list (and its "Last read" time) once nothing else is running.
      self.pendingMachines.insert(machine.id)
      self.render()
    }
  }

  /// How a capability refresh ends, for Settings › Agents and the new-chat Agent picker alike, in
  /// desktop's words: "Refreshed <name>"; sign in on that computer first; or "Failed to refresh
  /// <name>" with the reason (no usable models, the agent failed, or an unconfirmed result) and,
  /// when the machine had read the provider before, how old its cached model list is.
  static func refreshOutcome(_ result: Result<ProviderProbe, Error>, name: String,
                             previousReadAt: Double? = nil) -> (message: String, kind: LodyToastKind) {
    let reason: String
    switch result {
    case .success(let probe) where probe.authRequired:
      reason = AgentProviderSections.agentText("provider.refreshSignIn")
    case .success(let probe) where probe.success && emptyCatalog(probe.capabilities):
      reason = AgentProviderSections.agentText("provider.refreshEmptyCatalog")
    case .success(let probe) where probe.success:
      return (String.localizedStringWithFormat(AgentProviderSections.agentText("provider.refreshSuccess"), name), .success)
    case .success:
      reason = AgentProviderSections.text("operationFailed")
    case .failure:
      reason = AgentProviderSections.text("operationUnknown")
    }
    var lines = [String.localizedStringWithFormat(AgentProviderSections.agentText("provider.refreshFailed"), name), reason]
    if let previousReadAt, previousReadAt.isFinite, previousReadAt > 0 {
      lines.append(String.localizedStringWithFormat(
        AgentProviderSections.agentText("provider.previousModelList"), LodyRelativeTime.text(previousReadAt)))
    }
    return (lines.joined(separator: "\n"), .error)
  }

  /// Desktop's `hasEmptyModelSelectOption`: the agent offers a model selector but listed no models.
  /// An agent without any model selector is not empty. The runtime omits option categories, so a
  /// select option whose id names a model stands for desktop's `category == "model"`.
  static func emptyCatalog(_ capabilities: ProviderCapabilities) -> Bool {
    capabilities.options.contains {
      $0.type == "select" && $0.id.lowercased().contains("model") && $0.choices.isEmpty
    }
  }

  static func cloud(_ request: AgentProviderRequest) async throws -> AgentProviderSnapshot {
    try await DataRuntime.settingsCall(RuntimeContract.Calls.AgentProviders.self, request, as: AgentProviderSnapshot.self)
  }
}

// MARK: - Horizontal Machine Pill Strip

private struct AgentMachineStripContent: UIContentConfiguration {
  var machines: [AgentProviderMachine]
  var selectedID: String
  var onSelect: @MainActor (String) -> Void

  func makeContentView() -> UIView & UIContentView { AgentMachineStripView(self) }
  func updated(for state: UIConfigurationState) -> AgentMachineStripContent { self }
}

private final class AgentMachineStripView: UIView, UIContentView {
  private static let stripHeight: CGFloat = 48

  private let scroll = UIScrollView()
  private let stack = UIStackView()
  private var lastMachines: [AgentProviderMachine] = []
  private var lastSelectedID = ""
  private var chips: [String: AgentMachineChip] = [:]
  private var onSelect: (@MainActor (String) -> Void)?

  var configuration: UIContentConfiguration {
    didSet { apply() }
  }

  override var intrinsicContentSize: CGSize {
    CGSize(width: UIView.noIntrinsicMetric, height: Self.stripHeight)
  }

  init(_ configuration: AgentMachineStripContent) {
    self.configuration = configuration
    super.init(frame: .zero)
    scroll.showsHorizontalScrollIndicator = false
    scroll.alwaysBounceHorizontal = true
    scroll.contentInset = UIEdgeInsets(top: 6, left: LodyFormGroup.margin, bottom: 6, right: LodyFormGroup.margin)
    scroll.translatesAutoresizingMaskIntoConstraints = false
    addSubview(scroll)

    stack.axis = .horizontal
    stack.alignment = .center
    stack.spacing = 8
    stack.translatesAutoresizingMaskIntoConstraints = false
    scroll.addSubview(stack)

    let height = heightAnchor.constraint(equalToConstant: Self.stripHeight)
    height.priority = .required
    NSLayoutConstraint.activate([
      height,
      scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
      scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
      scroll.topAnchor.constraint(equalTo: topAnchor),
      scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
      stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
      stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
      stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
      stack.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor, constant: -12),
    ])
    apply()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  private func apply() {
    guard let content = configuration as? AgentMachineStripContent else { return }
    onSelect = content.onSelect
    if content.machines == lastMachines {
      guard content.selectedID != lastSelectedID else { return }
      lastSelectedID = content.selectedID
      for (id, chip) in chips {
        chip.setSelected(id == content.selectedID)
      }
      return
    }
    lastMachines = content.machines
    lastSelectedID = content.selectedID
    chips.removeAll(keepingCapacity: true)
    stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
    for machine in content.machines {
      let selected = machine.id == content.selectedID
      let machineID = machine.id
      let pill = AgentMachineChip(machine: machine, selected: selected) { [weak self] in
        self?.onSelect?(machineID)
      }
      chips[machineID] = pill
      stack.addArrangedSubview(pill)
    }
  }
}

@MainActor
private final class AgentMachineChip: UIControl {
  private let dot = UIView()
  private let icon = UIImageView()
  private let label = UILabel()
  private let lockIcon = UIImageView()

  init(machine: AgentProviderMachine, selected: Bool, onTap: @escaping @MainActor () -> Void) {
    super.init(frame: .zero)
    layer.cornerRadius = 18
    layer.cornerCurve = .continuous
    accessibilityIdentifier = "provider-machine-chip:\(machine.id)"
    isAccessibilityElement = true
    let name = machine.name.isEmpty ? machine.id : machine.name
    let status = String(localized: String.LocalizationValue(machine.online ? "devices.online" : "devices.offline"), bundle: .lody)
    accessibilityLabel = [name, status, (machine.readOnly && (machine.agentBlock ?? "not-owner") == "not-owner") ? AgentProviderSections.text("teammateMachine") : ""].filter { !$0.isEmpty }.joined(separator: ", ")

    dot.layer.cornerRadius = 3.5
    dot.backgroundColor = machine.online ? .systemGreen : .tertiaryLabel

    icon.image = UIImage(systemName: AgentProviderSections.machineSymbol(machine))
    icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 13, weight: .medium)

    label.text = name

    lockIcon.image = UIImage(systemName: "lock.fill")
    lockIcon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 11, weight: .medium)
    lockIcon.isHidden = !machine.readOnly

    setSelected(selected)

    let row = UIStackView(arrangedSubviews: [dot, icon, label, lockIcon])
    row.axis = .horizontal
    row.alignment = .center
    row.spacing = 6
    row.isUserInteractionEnabled = false
    row.translatesAutoresizingMaskIntoConstraints = false
    addSubview(row)

    NSLayoutConstraint.activate([
      heightAnchor.constraint(equalToConstant: 36),
      dot.widthAnchor.constraint(equalToConstant: 7),
      dot.heightAnchor.constraint(equalToConstant: 7),
      row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
      row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
      row.centerYAnchor.constraint(equalTo: centerYAnchor),
    ])
    addAction(UIAction { _ in onTap() }, for: .touchUpInside)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func setSelected(_ selected: Bool) {
    backgroundColor = selected ? .lodyAccent : .tertiarySystemFill
    accessibilityTraits = selected ? [.button, .selected] : .button
    let fg: UIColor = selected ? .systemBackground : .lodyInk
    let subtleFg: UIColor = selected ? UIColor.systemBackground.withAlphaComponent(0.75) : .lodySecondary
    icon.tintColor = subtleFg
    label.font = .dynamic(of: 14, weight: selected ? .semibold : .medium)
    label.textColor = fg
    lockIcon.tintColor = subtleFg
  }

  override var isHighlighted: Bool {
    didSet { alpha = isHighlighted ? 0.65 : 1 }
  }
}

/// Providers whose models are being re-read anywhere in Settings (list row or editor), so the same
/// provider is never probed twice at once, as desktop's in-flight set keys by machine and config.
@MainActor
enum ProviderRefreshRegistry {
  private static var inFlight: Set<String> = []

  /// Whether this refresh may start; false while another one for the provider is running.
  static func begin(_ key: String) -> Bool { inFlight.insert(key).inserted }

  static func end(_ key: String) { inFlight.remove(key) }
}
