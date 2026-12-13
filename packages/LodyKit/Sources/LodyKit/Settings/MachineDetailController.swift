import UIKit

/// One machine: a hero carrying name, owner, system and status, then only the controls the user can use.
@MainActor
final class MachineDetailController: UIViewController {
  private let list = LodyGroupedList(frame: .zero)
  private var machine: ResolvedMachine
  private var snapshot: MachinesSnapshot
  private var live: Bool
  private let service: MachinesService
  private let onMutated: @MainActor () -> Void

  private var busy = false
  private var cloudBusy = false
  private var pinging = false
  private var pingLatencyMs: Int?
  private var pingFailed = false
  private var revocableCredentials = 0
  private var pendingShare: Bool?
  private var version = 0
  private var cloudObserver: NSObjectProtocol?
  private var roleObserver: NSObjectProtocol?

  private lazy var heroRegistration = UICollectionView.CellRegistration<UICollectionViewListCell, MachineHeroContent> { cell, _, content in
    cell.contentConfiguration = content
    cell.accessories = []
  }

  private lazy var moreItem: UIBarButtonItem = {
    let item = UIBarButtonItem(image: UIImage(systemName: "ellipsis"), menu: nil)
    item.accessibilityLabel = MachinesProjection.text("more")
    item.accessibilityIdentifier = "machine-more"
    return item
  }()

  init(
    machine: ResolvedMachine,
    snapshot: MachinesSnapshot,
    live: Bool,
    service: MachinesService,
    onMutated: @escaping @MainActor () -> Void
  ) {
    self.machine = machine
    self.snapshot = snapshot
    self.live = live
    self.service = service
    self.onMutated = onMutated
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  private var canRename: Bool { live && machine.access.isOwn && !isCloudMachine && !busy }
  private var isCloudMachine: Bool { machine.isCloud || resolvedCloud != nil }
  private var isOnline: Bool {
    if let cloud = resolvedCloud { return cloud.displayState == .awake }
    return machine.online(presenceState: snapshot.presenceState) == true
  }
  private var resolvedCloud: CloudMachineDisplayInfo? {
    guard !snapshot.encrypted, machine.isCloud else { return nil }
    if let liveInfo = CloudMachinesStore.shared.displayInfo(workspaceId: snapshot.workspaceId, machineId: machine.id) {
      return liveInfo
    }
    guard WorkspaceModePins.shared.allowsPlaintextOnlyFeature(snapshot.workspaceId) else { return nil }
    return machine.cloud
  }
  private var canAdminCloud: Bool {
    if live && !snapshot.overlay.memberNames.isEmpty {
      return snapshot.overlay.isWorkspaceAdmin
    }
    return snapshot.overlay.isWorkspaceAdmin
      || WorkspaceMembers.isAdmin(userId: snapshot.userId, workspaceId: snapshot.workspaceId) == true
  }

  isolated deinit {
    if let cloudObserver { NotificationCenter.default.removeObserver(cloudObserver) }
    if let roleObserver { NotificationCenter.default.removeObserver(roleObserver) }
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    _ = heroRegistration
    list.frame = view.bounds
    list.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    list.forwarded = { [weak self] name, body in self?.event(name, body) }
    list.setRefreshEnabled(true)
    list.setPlaceholder("")
    view.addSubview(list)
    cloudObserver = NotificationCenter.default.addObserver(forName: .lodyCloudMachinesDidChange, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.render() }
    }
    roleObserver = NotificationCenter.default.addObserver(forName: .lodyWorkspaceRoleDidChange, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.render() }
    }
    render()
    loadCredentials()
    if !snapshot.encrypted && machine.isCloud {
      let workspaceId = snapshot.workspaceId
      let userId = snapshot.userId
      Task { @MainActor [weak self] in
        _ = await CloudMachinesStore.shared.refresh(workspaceId: workspaceId)
        await WorkspaceMembers.load(userId: userId, workspaceId: workspaceId) { _ in }
        self?.render()
      }
    }
  }

  override func didMove(toParent parent: UIViewController?) {
    super.didMove(toParent: parent)
    renderHeader()
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    renderHeader()
  }

  private func renderHeader() {
    guard let item = parent?.navigationItem else { return }
    item.title = ""
    var actions: [UIMenuElement] = []
    if canRename {
      let rename = UIAction(title: MachinesProjection.text("rename"), image: UIImage(systemName: "pencil")) { [weak self] _ in
        self?.openRename()
      }
      rename.accessibilityIdentifier = "machine-rename"
      actions.append(rename)
    }
    let copy = UIAction(title: MachinesProjection.text("copyId"), image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
      guard let self else { return }
      UIPasteboard.general.string = self.machine.id
      LodyToastOverlay.shared.show(message: MachinesProjection.text("copied"), kind: .neutral)
    }
    copy.accessibilityIdentifier = "machine-copy-id"
    actions.append(copy)
    moreItem.menu = UIMenu(children: actions)
    item.rightBarButtonItems = [moreItem]
  }

  private func reload() {
    version += 1
    let current = version
    let userId = snapshot.userId, workspaceId = snapshot.workspaceId, encrypted = snapshot.encrypted
    let machineId = machine.id
    Task { [weak self, service] in
      if !encrypted && self?.machine.isCloud == true {
        _ = await CloudMachinesStore.shared.refresh(workspaceId: workspaceId, force: true)
      }
      let next = try? await service.load(userId, workspaceId, encrypted)
      guard let self, self.version == current else { return }
      if let next {
        self.snapshot = next
        self.live = true
        let cloudMap = next.encrypted ? [:] : CloudMachinesStore.shared.displayInfoMap(for: next.workspaceId)
        if let updated = MachinesProjection.resolve(next, cloudMachines: cloudMap).first(where: { $0.id == machineId }) {
          self.machine = updated
        }
        self.onMutated()
      } else {
        LodyToastOverlay.shared.show(message: MachinesProjection.text("refreshFailed"), kind: .error)
      }
      self.list.setRefreshing(false)
      self.render()
      self.loadCredentials()
    }
  }

  private func loadCredentials() {
    guard live, !snapshot.encrypted, machine.access.isOwn else {
      revocableCredentials = 0
      render()
      return
    }
    let workspaceId = snapshot.workspaceId, machineId = machine.id
    Task { [weak self, service] in
      let count = (try? await service.credentialCount(workspaceId, machineId)) ?? 0
      guard let self, self.machine.id == machineId else { return }
      self.revocableCredentials = count
      self.render()
    }
  }

  // MARK: - Layout

  private func render() {
    renderHeader()
    var sections: [LodyListSection] = [heroSection()]

    if let cloudSection = cloudComputeSection() {
      sections.append(cloudSection)
    }

    if MachinesProjection.sharingApplies(machine, snapshot: snapshot), live {
      var share = LodyListRow()
      share.id = "share-toggle"
      share.image = "person.2"
      share.title = MachinesProjection.text("share")
      share.toggle = pendingShare ?? machine.sharedWithTeam
      share.action = !busy
      sections.append(section("share", [share]))
    }

    var resources: [LodyListRow] = []
    if !machine.item.projects.isEmpty {
      resources.append(drillRow("folders", symbol: "folder", title: MachinesProjection.text("folders"), count: machine.item.projects.count))
    }
    if !machine.item.agents.isEmpty {
      resources.append(drillRow("agents", symbol: "sparkles", title: MachinesProjection.text("agents"), count: machine.item.agents.count))
    }
    if !resources.isEmpty { sections.append(section("resources", resources)) }

    if live, !isCloudMachine, machine.access.isOwn, isOnline {
      var ping = LodyListRow()
      ping.id = "ping"
      ping.image = "waveform.path.ecg"
      ping.title = MachinesProjection.text("ping")
      ping.action = !busy && !pinging
      if pinging {
        ping.valueSegments = [LodyListValueSegment(text: "…")]
      } else if let ms = pingLatencyMs {
        ping.valueSegments = [LodyListValueSegment(text: String(format: MachinesProjection.text("pingLatency"), ms), tint: "green")]
      } else if pingFailed {
        ping.valueSegments = [LodyListValueSegment(text: MachinesProjection.text("pingFailed"), tint: "danger")]
      }
      sections.append(section("ping", [ping]))
    }

    var danger: [LodyListRow] = []
    if live, !isCloudMachine, !snapshot.encrypted, machine.access.isOwn, revocableCredentials > 0 {
      danger.append(destructiveRow("revoke-credentials", symbol: "key.slash", title: MachinesProjection.text("revoke")))
    }
    if live, !isCloudMachine, machine.access.canDeleteOffline {
      danger.append(destructiveRow("remove-offline", symbol: "trash", title: MachinesProjection.text("remove")))
    }
    if !danger.isEmpty { sections.append(section("danger", danger)) }

    list.setSections(sections, animated: false)
  }

  private func cloudComputeSection() -> LodyListSection? {
    guard isCloudMachine, !snapshot.encrypted else { return nil }
    guard let cloud = resolvedCloud else { return nil }

    var rows: [LodyListRow] = []

    var powerRow = LodyListRow()
    powerRow.id = "cloud-power"
    powerRow.image = cloud.displayState == .asleep || cloud.displayState == .stopping ? "moon.fill" : "bolt.fill"
    powerRow.title = String(localized: "cloudMachines.compute.powerStateLabel", bundle: .lody)
    let stateLabel = cloud.displayState == .provisioning
      ? CloudMachineFormatting.provisionStageLabel(cloud.provisionStage)
      : CloudMachineFormatting.displayStateLabel(cloud.displayState)
    powerRow.value = stateLabel
    rows.append(powerRow)

    var specRow = LodyListRow()
    specRow.id = "cloud-spec"
    specRow.image = "cpu"
    specRow.title = String(localized: "cloudMachines.compute.specLabel", bundle: .lody)
    specRow.value = CloudMachineFormatting.shapeLabel(cloud.shape)
    rows.append(specRow)

    if let region = CloudMachineFormatting.regionDisplayLabel(cloud.region) {
      var regionRow = LodyListRow()
      regionRow.id = "cloud-region"
      regionRow.image = "globe"
      regionRow.title = String(localized: "cloudMachines.regionLabel", bundle: .lody)
      regionRow.value = region
      rows.append(regionRow)
    }

    if cloud.displayState == .error, let errorText = cloud.sanitizedLastError {
      var errorRow = LodyListRow()
      errorRow.id = "cloud-error"
      errorRow.image = "exclamationmark.triangle.fill"
      errorRow.imageTint = "orange"
      errorRow.title = CloudMachineFormatting.displayStateLabel(.error)
      errorRow.subtitle = errorText
      errorRow.wrapSubtitle = true
      rows.append(errorRow)
    }

    if cloud.isWakeable || cloud.displayState == .waking {
      var wakeRow = LodyListRow()
      wakeRow.id = "cloud-wake"
      wakeRow.image = "bolt.fill"
      wakeRow.title = cloud.displayState == .waking
        ? CloudMachineFormatting.wakingIndicatorLabel()
        : CloudMachineFormatting.wakeActionLabel()
      wakeRow.action = cloud.isWakeable && !cloudBusy && !busy
      rows.append(wakeRow)
    }

    if cloud.displayState == .awake && canAdminCloud {
      var sleepRow = LodyListRow()
      sleepRow.id = "cloud-sleep"
      sleepRow.image = "moon.fill"
      sleepRow.title = CloudMachineFormatting.sleepActionLabel()
      sleepRow.action = !cloudBusy && !busy
      rows.append(sleepRow)
    }

    var section = section("cloud-compute", rows)
    section.header = String(localized: "cloudMachines.compute.title", bundle: .lody)
    section.footer = String(localized: "cloudMachines.compute.autoSleepNote", bundle: .lody)
    return section
  }

  private func heroSection() -> LodyListSection {
    let cloud = resolvedCloud
    var effectiveMachine = machine
    if let cloud { effectiveMachine.cloud = cloud }
    var hero = LodyListRow()
    hero.id = "hero"
    hero.title = effectiveMachine.displayName
    hero.action = canRename
    let content = MachineHeroContent(
      name: effectiveMachine.displayName,
      detail: effectiveMachine.detailLine,
      symbol: effectiveMachine.symbol,
      online: effectiveMachine.online(presenceState: snapshot.presenceState),
      statusOverride: cloud.map { CloudMachineFormatting.listStatus(for: $0) }
    )
    let registration = heroRegistration
    let editable = canRename
    hero.customCell = { collection, index in
      let cell = collection.dequeueConfiguredReusableCell(using: registration, for: index, item: content)
      cell.accessibilityIdentifier = "hero"
      cell.isAccessibilityElement = true
      cell.accessibilityLabel = content.accessibilityLabel
      cell.accessibilityTraits = editable ? [.header, .button] : .header
      return cell
    }
    return section("hero", [hero])
  }

  private func section(_ id: String, _ rows: [LodyListRow]) -> LodyListSection {
    var section = LodyListSection()
    section.id = id
    section.rows = rows
    return section
  }

  private func drillRow(_ id: String, symbol: String, title: String, count: Int) -> LodyListRow {
    var row = LodyListRow()
    row.id = id
    row.image = symbol
    row.title = title
    row.value = "\(count)"
    row.action = true
    row.navigates = true
    row.disclosure = true
    return row
  }

  private func destructiveRow(_ id: String, symbol: String, title: String) -> LodyListRow {
    var row = LodyListRow()
    row.id = id
    row.image = symbol
    row.title = title
    row.destructive = true
    row.action = !busy
    return row
  }

  // MARK: - Events

  private func event(_ name: String, _ body: [String: Any]) {
    if name == "refresh" { reload(); return }
    if name == "rowToggle", body["id"] as? String == "share-toggle", let value = body["value"] as? Bool {
      toggleShare(value)
      return
    }
    guard name == "rowPress", let id = body["id"] as? String else { return }
    switch id {
    case "hero" where canRename: openRename()
    case "ping": runPing()
    case "folders": openResources(.folders)
    case "agents": openResources(.agents)
    case "revoke-credentials": confirmRevoke()
    case "remove-offline": confirmRemove()
    case "cloud-wake": wakeCloudMachine()
    case "cloud-sleep": sleepCloudMachine()
    default: break
    }
  }

  private func wakeCloudMachine() {
    guard isCloudMachine, !cloudBusy, !busy, !snapshot.encrypted else { return }
    let workspaceId = snapshot.workspaceId
    let machineId = machine.id
    cloudBusy = true
    render()
    Task { @MainActor [weak self] in
      defer {
        self?.cloudBusy = false
        self?.render()
      }
      do {
        _ = try await CloudMachinesStore.shared.ensureAwake(
          workspaceId: workspaceId,
          machineId: machineId,
          reason: .manual,
          force: true
        )
      } catch {
        let message = CloudMachineFormatting.mapOperationError(
          error,
          fallback: String(localized: "cloudMachines.compute.wakeFailed", bundle: .lody)
        )
        LodyToastOverlay.shared.show(message: message, kind: .error)
      }
    }
  }

  private func sleepCloudMachine() {
    guard isCloudMachine, !cloudBusy, !busy, !snapshot.encrypted, canAdminCloud else { return }
    let workspaceId = snapshot.workspaceId
    let machineId = machine.id
    cloudBusy = true
    render()
    Task { @MainActor [weak self] in
      defer {
        self?.cloudBusy = false
        self?.render()
      }
      do {
        try await CloudMachinesStore.shared.sleep(workspaceId: workspaceId, machineId: machineId)
      } catch {
        let message = CloudMachineFormatting.mapOperationError(
          error,
          fallback: String(localized: "cloudMachines.compute.sleepFailed", bundle: .lody)
        )
        LodyToastOverlay.shared.show(message: message, kind: .error)
      }
    }
  }

  private func openResources(_ kind: MachineResourcesController.Kind) {
    let page = MachineResourcesController(kind: kind, machine: machine)
    let title = kind == .folders ? MachinesProjection.text("folders") : MachinesProjection.text("agents")
    LodyShell.shared.pushNative(page, title: title, from: self)
  }

  private func openRename() {
    guard canRename else { return }
    let editor = MachineRenameController(
      machine: machine,
      userId: snapshot.userId,
      workspaceId: snapshot.workspaceId,
      service: service,
      onSaved: { [weak self] newName in
        guard let self else { return }
        self.machine.item.name = newName
        self.render()
        self.onMutated()
      }
    )
    LodyShell.shared.presentNative(editor, title: MachinesProjection.text("rename"))
  }

  private func runPing() {
    guard !pinging, !busy else { return }
    pinging = true
    pingFailed = false
    render()
    let userId = snapshot.userId, workspaceId = snapshot.workspaceId, machineId = machine.id
    Task { [weak self, service] in
      let latency = try? await service.ping(userId, workspaceId, machineId)
      guard let self else { return }
      self.pingLatencyMs = latency
      self.pingFailed = latency == nil
      self.pinging = false
      self.render()
    }
  }

  private func toggleShare(_ next: Bool) {
    guard !busy else { return }
    busy = true
    pendingShare = next
    render()
    let workspaceId = snapshot.workspaceId, machineId = machine.id
    Task { [weak self, service] in
      let succeeded = (try? await service.setShared(workspaceId, machineId, next)) != nil
      guard let self else { return }
      if succeeded {
        self.machine.sharedWithTeam = next
        self.onMutated()
      } else {
        LodyToastOverlay.shared.show(message: MachinesProjection.text("errorFailed"), kind: .error)
      }
      self.pendingShare = nil
      self.busy = false
      self.render()
    }
  }

  private func confirm(title: String, message: String, action: String, perform: @escaping @MainActor () -> Void) {
    let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: String(localized: "common.cancel", bundle: .lody), style: .cancel))
    alert.addAction(UIAlertAction(title: action, style: .destructive) { _ in
      MainActor.assumeIsolated { perform() }
    })
    present(alert, animated: true)
  }

  private func confirmRevoke() {
    confirm(
      title: MachinesProjection.text("revokeTitle"),
      message: String(format: MachinesProjection.text("revokeMessage"), machine.displayName),
      action: MachinesProjection.text("revokeAction")
    ) { [weak self] in self?.performRevoke() }
  }

  private func performRevoke() {
    guard !busy else { return }
    busy = true
    render()
    let workspaceId = snapshot.workspaceId, machineId = machine.id
    Task { [weak self, service] in
      let succeeded = (try? await service.revokeCredentials(workspaceId, machineId)) != nil
      guard let self else { return }
      if succeeded {
        self.revocableCredentials = 0
        self.onMutated()
      } else {
        LodyToastOverlay.shared.show(message: MachinesProjection.text("errorFailed"), kind: .error)
      }
      self.busy = false
      self.render()
    }
  }

  private func confirmRemove() {
    confirm(
      title: MachinesProjection.text("removeTitle"),
      message: String(format: MachinesProjection.text("removeMessage"), machine.displayName),
      action: MachinesProjection.text("removeAction")
    ) { [weak self] in self?.performRemove() }
  }

  private func performRemove() {
    guard !busy else { return }
    busy = true
    render()
    let userId = snapshot.userId, workspaceId = snapshot.workspaceId, machineId = machine.id
    let allowAdmin = snapshot.overlay.isWorkspaceAdmin
    Task { [weak self, service] in
      do {
        try await service.removeOffline(userId, workspaceId, machineId, allowAdmin)
        guard let self else { return }
        self.busy = false
        self.onMutated()
        self.navigationController?.popViewController(animated: true)
      } catch {
        guard let self else { return }
        self.busy = false
        LodyToastOverlay.shared.show(message: MachineSettingsError.message(error), kind: .error)
        self.render()
      }
    }
  }
}

// MARK: - Hero

struct MachineHeroContent: UIContentConfiguration, Hashable {
  var name: String
  var detail: String
  var symbol: String
  var online: Bool?
  var statusOverride: String? = nil

  var accessibilityLabel: String {
    var parts = [name, detail]
    if let online {
      parts.append(String(localized: String.LocalizationValue(online ? "devices.online" : "devices.offline"), bundle: .lody))
    }
    return parts.filter { !$0.isEmpty }.joined(separator: ", ")
  }

  func makeContentView() -> any UIView & UIContentView { MachineHeroView(configuration: self) }
  func updated(for state: any UIConfigurationState) -> MachineHeroContent { self }
}

final class MachineHeroView: UIView, UIContentView {
  private let tile = UIView()
  private let glyph = UIImageView()
  private let ring = UIView()
  private let dot = UIView()
  private let title = UILabel()
  private let detail = UILabel()
  private var current: MachineHeroContent

  var configuration: any UIContentConfiguration {
    get { current }
    set {
      guard let next = newValue as? MachineHeroContent else { return }
      current = next
      apply()
    }
  }

  init(configuration: MachineHeroContent) {
    current = configuration
    super.init(frame: .zero)
    tile.backgroundColor = .tertiarySystemFill
    tile.layer.cornerRadius = 16
    tile.layer.cornerCurve = .continuous
    glyph.contentMode = .scaleAspectFit
    glyph.tintColor = .label
    glyph.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 26, weight: .regular)
    ring.backgroundColor = .lodyGround
    ring.layer.cornerRadius = 8
    dot.layer.cornerRadius = 5
    title.font = .preferredFont(forTextStyle: .title3).withWeight(.semibold)
    title.adjustsFontForContentSizeCategory = true
    title.numberOfLines = 2
    detail.font = .preferredFont(forTextStyle: .subheadline)
    detail.textColor = .secondaryLabel
    detail.adjustsFontForContentSizeCategory = true
    detail.numberOfLines = 2

    for view in [tile, glyph, ring, dot] { view.translatesAutoresizingMaskIntoConstraints = false }
    tile.addSubview(glyph)
    let text = UIStackView(arrangedSubviews: [title, detail])
    text.axis = .vertical
    text.spacing = 3
    let row = UIStackView(arrangedSubviews: [tile, text])
    row.axis = .horizontal
    row.spacing = 14
    row.alignment = .center
    row.translatesAutoresizingMaskIntoConstraints = false
    addSubview(row)
    ring.addSubview(dot)
    addSubview(ring)
    NSLayoutConstraint.activate([
      row.leadingAnchor.constraint(equalTo: layoutMarginsGuide.leadingAnchor),
      row.trailingAnchor.constraint(lessThanOrEqualTo: layoutMarginsGuide.trailingAnchor),
      row.topAnchor.constraint(equalTo: topAnchor, constant: 12),
      row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
      tile.widthAnchor.constraint(equalToConstant: 56),
      tile.heightAnchor.constraint(equalToConstant: 56),
      glyph.centerXAnchor.constraint(equalTo: tile.centerXAnchor),
      glyph.centerYAnchor.constraint(equalTo: tile.centerYAnchor),
      ring.widthAnchor.constraint(equalToConstant: 16),
      ring.heightAnchor.constraint(equalToConstant: 16),
      ring.centerXAnchor.constraint(equalTo: tile.trailingAnchor, constant: -4),
      ring.centerYAnchor.constraint(equalTo: tile.bottomAnchor, constant: -4),
      dot.widthAnchor.constraint(equalToConstant: 10),
      dot.heightAnchor.constraint(equalToConstant: 10),
      dot.centerXAnchor.constraint(equalTo: ring.centerXAnchor),
      dot.centerYAnchor.constraint(equalTo: ring.centerYAnchor),
    ])
    apply()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  private func apply() {
    title.text = current.name
    detail.text = current.detail
    detail.isHidden = current.detail.isEmpty
    glyph.image = UIImage(systemName: current.symbol)
    if let overrideStatus = current.statusOverride, let color = LodyListStatus.color(overrideStatus) {
      ring.isHidden = false
      dot.backgroundColor = color
    } else {
      ring.isHidden = current.online == nil
      dot.backgroundColor = current.online == true ? .systemGreen : .systemGray3
    }
  }
}
