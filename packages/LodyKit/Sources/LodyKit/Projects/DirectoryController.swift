import LodyCore
import UIKit

/// Coordinates a multi-screen remote directory browse flow.
///
/// Invariants:
/// - `finish(with:from:)` marks the flow completed before dismissing so the root
///   controller's subsequent `viewDidDisappear` does not send a spurious `cancel` RPC.
/// - `close()` sends `cancel` at most once and only when the flow was not completed.
@MainActor
final class DirectoryBrowser {
  let service: DirectoryService
  private let select: (CreateProject?, UIViewController?) -> Void
  private var rootsByMachine: [String: DirectoryRoots] = [:]
  private var completed = false
  private var cancelled = false

  init(service: DirectoryService, select: @escaping (CreateProject?, UIViewController?) -> Void) {
    self.service = service
    self.select = select
  }

  func cachedRoots(for machineId: String) -> DirectoryRoots? {
    rootsByMachine[machineId]
  }

  func loadRoots(for machineId: String) async -> DirectoryRoots? {
    if let cached = rootsByMachine[machineId] { return cached }
    guard let fetched = try? await service.roots(machineId) else { return nil }
    rootsByMachine[machineId] = fetched
    return fetched
  }

  func finish(with project: CreateProject, from controller: UIViewController) {
    completed = true
    select(project, controller)
  }

  func close() {
    guard !completed, !cancelled else { return }
    cancelled = true
    service.cancel()
    select(nil, nil)
  }
}

@MainActor
class DirectoryController: UIViewController {
  private enum Mode {
    case machines(items: [DirectoryMachine], initialMachineId: String?, appliedInitial: Bool)
    case folder(machine: DirectoryMachine, requestedPath: String?, listing: DirectoryListing?)
  }

  private enum Activity: Equatable {
    case idle
    case loading
    case loadingMore
    case saving
    case creatingFolder

    var blocksInteraction: Bool { self == .saving || self == .creatingFolder }
  }

  static func browse(workspaceId: String, initialMachineId: String? = nil) async -> CreateProject? {
    await withCheckedContinuation { continuation in
      var pending = true
      let browser = DirectoryBrowser(service: .live(workspaceId: workspaceId)) { project, controller in
        guard pending else { return }
        pending = false
        continuation.resume(returning: project)
        if let controller { (controller.parent ?? controller).navigationController?.dismiss(animated: true) }
      }
      LodyShell.shared.presentNative(
        DirectoryController(browser: browser, initialMachineId: initialMachineId),
        title: text("title"),
        detents: [1],
        grabber: true
      )
    }
  }

  let list = LodyGroupedList(frame: .zero)
  private let browser: DirectoryBrowser
  private let root: Bool
  private var mode: Mode
  private var activity: Activity = .loading
  private(set) var error = ""
  private var activeTask: Task<Void, Never>?
  private var cloudObserver: NSObjectProtocol?

  private lazy var useItem = LodyFormController.barButton(symbol: "checkmark", label: Self.text("accessibility.use"), prominent: true) {
    [weak self] in self?.confirm()
  }
  private lazy var newFolderItem = LodyFormController.barButton(symbol: "folder.badge.plus", label: Self.text("newFolder.title")) {
    [weak self] in self?.promptNewFolder()
  }
  private lazy var cancelItem = LodyFormController.barButton(symbol: "xmark", label: String(localized: "common.cancel", bundle: .lody)) {
    [weak self] in self?.cancel()
  }

  init(browser: DirectoryBrowser, machine: DirectoryMachine? = nil, path: String? = nil, initialMachineId: String? = nil) {
    self.browser = browser
    if let machine {
      mode = .folder(machine: machine, requestedPath: path, listing: nil)
      root = false
    } else {
      mode = .machines(items: [], initialMachineId: initialMachineId, appliedInitial: false)
      root = path == nil
    }
    super.init(nibName: nil, bundle: nil)
    title = machine?.name ?? Self.text("title")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    activeTask?.cancel()
    if let cloudObserver { NotificationCenter.default.removeObserver(cloudObserver) }
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    SettingsPage.host(list, in: self) { [weak self] name, body in self?.event(name, body) }
    list.setTransparent(true)
    cloudObserver = NotificationCenter.default.addObserver(forName: .lodyCloudMachinesDidChange, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.render() }
    }
    load()
  }

  override func didMove(toParent parent: UIViewController?) {
    super.didMove(toParent: parent)
    render()
  }

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    if SettingsPage.leaving(self) {
      activeTask?.cancel()
      activeTask = nil
      if root { browser.close() }
    }
  }

  private func runTask(_ work: @escaping @MainActor (DirectoryController) async -> Void) {
    activeTask?.cancel()
    activeTask = Task { [weak self] in
      guard let self else { return }
      await work(self)
      if !Task.isCancelled { self.activeTask = nil }
    }
  }

  func load() {
    activity = .loading
    error = ""
    render()
    runTask { controller in
      do {
        switch controller.mode {
        case .folder(let machine, let requestedPath, _):
          let rootsTask = Task { @MainActor in
            await controller.browser.loadRoots(for: machine.id)
          }
          defer { rootsTask.cancel() }
          let next = try await controller.browser.service.browse(machine.id, requestedPath, nil)
          _ = await rootsTask.value
          guard !Task.isCancelled else { return }
          controller.mode = .folder(machine: machine, requestedPath: requestedPath, listing: next)
        case .machines(_, let initialMachineId, let appliedInitial):
          let next = try await controller.browser.service.machines()
          guard !Task.isCancelled else { return }
          let readyCloudIds = controller.browser.service.workspaceId.map {
            CloudMachinesStore.shared.readyCloudMachineIds(for: $0)
          } ?? []
          if next.count == 1, Self.isMachineSelectable(next[0], readyCloudIds: readyCloudIds) {
            controller.mode = .folder(machine: next[0], requestedPath: nil, listing: nil)
            controller.title = next[0].name
            controller.load()
            return
          }
          if !appliedInitial,
             let preferred = initialMachineId,
             let matched = next.first(where: { $0.id == preferred && Self.isMachineSelectable($0, readyCloudIds: readyCloudIds) }) {
            controller.mode = .machines(items: next, initialMachineId: initialMachineId, appliedInitial: true)
            controller.activity = .idle
            controller.render()
            LodyShell.shared.pushNative(DirectoryController(browser: controller.browser, machine: matched), title: matched.name, from: controller)
            return
          }
          controller.mode = .machines(items: next, initialMachineId: initialMachineId, appliedInitial: appliedInitial)
        }
      } catch is CancellationError {
        return
      } catch {
        guard !Task.isCancelled else { return }
        let listingMachines: Bool
        if case .machines = controller.mode { listingMachines = true } else { listingMachines = false }
        controller.error = Self.describeLoadError(error, listingMachines: listingMachines)
      }
      controller.activity = .idle
      controller.render()
    }
  }

  private func more() {
    guard case .folder(let machine, let requestedPath, let current?) = mode,
          let cursor = current.nextCursor,
          activity == .idle else { return }
    activity = .loadingMore
    render()
    runTask { controller in
      do {
        var next = try await controller.browser.service.browse(machine.id, current.path, cursor)
        guard !Task.isCancelled else { return }
        let known = Set(current.entries.map(\.absolutePath))
        next.entries = current.entries + next.entries.filter { !known.contains($0.absolutePath) }
        controller.mode = .folder(machine: machine, requestedPath: requestedPath, listing: next)
      } catch is CancellationError {
        return
      } catch {
        guard !Task.isCancelled else { return }
        controller.error = Self.text("error.loadMore")
      }
      controller.activity = .idle
      controller.render()
    }
  }

  func confirm() {
    guard case .folder(let machine, _, let listing?) = mode, activity == .idle else { return }
    if let roots = browser.cachedRoots(for: machine.id),
       Self.isSamePath(listing.path, roots.homeDir, separator: roots.pathSeparator) {
      SettingsPage.confirm(
        from: self,
        title: Self.text("homeWarning.title"),
        message: Self.text("homeWarning.message"),
        action: Self.text("homeWarning.confirm"),
        destructive: false
      ) { [weak self] in
        self?.performConfirm()
      }
      return
    }
    performConfirm()
  }

  private func performConfirm() {
    guard case .folder(let machine, _, let listing?) = mode, activity == .idle else { return }
    activity = .saving
    error = ""
    render()
    runTask { controller in
      do {
        let added = try await controller.browser.service.add(machine.id, listing.path)
        guard !Task.isCancelled else { return }
        let project = CreateProject(
          id: added.project.id,
          machineId: added.project.machineId,
          name: added.project.name,
          rootPath: added.project.rootPath
        )
        if added.alreadyRegistered == true {
          LodyToastOverlay.shared.show(message: Self.text("toast.alreadyAdded"), kind: .neutral)
        }
        controller.browser.finish(with: project, from: controller)
      } catch is CancellationError {
        return
      } catch {
        guard !Task.isCancelled else { return }
        controller.error = Self.describeRegisterError(error)
      }
      controller.activity = .idle
      controller.render()
    }
  }

  private func cancel() {
    (parent ?? self).navigationController?.dismiss(animated: true)
  }

  private func enter(_ path: String) {
    guard case .folder(let machine, _, _) = mode, !activity.blocksInteraction else { return }
    let name = path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? path
    LodyShell.shared.pushNative(DirectoryController(browser: browser, machine: machine, path: path), title: name, from: self)
  }

  func event(_ name: String, _ body: [String: Any]) {
    guard name == "rowPress", let id = body["id"] as? String, !activity.blocksInteraction else { return }
    switch mode {
    case .machines(let items, _, _):
      if id == "retry" { return load() }
      guard let picked = items.first(where: { $0.id == id }) else { return }
      if !picked.canAdd {
        error = Self.text("error.ownerOnly")
        render()
        return
      }
      let readyCloudIds = browser.service.workspaceId.map {
        CloudMachinesStore.shared.readyCloudMachineIds(for: $0)
      } ?? []
      guard Self.isMachineSelectable(picked, readyCloudIds: readyCloudIds) else { return }
      if let workspaceId = browser.service.workspaceId {
        Task { @MainActor in
          _ = try? await CloudMachinesStore.shared.ensureAwake(
            workspaceId: workspaceId,
            machineId: picked.id,
            reason: .send
          )
        }
      }
      error = ""
      LodyShell.shared.pushNative(DirectoryController(browser: browser, machine: picked), title: picked.name, from: self)
    case .folder(_, _, let listing):
      switch id {
      case "retry": load()
      case "path": promptPath()
      case "parent":
        if let parentPath = listing?.parentPath { enter(parentPath) }
      case "more": more()
      default:
        if id.hasPrefix("drive:") {
          let drive = String(id.dropFirst(6))
          if !drive.isEmpty { enter(drive) }
          return
        }
        guard id.hasPrefix("entry:"), let index = Int(id.dropFirst(6)), let entries = listing?.entries,
              entries.indices.contains(index), entries[index].error == nil else { return }
        enter(entries[index].absolutePath)
      }
    }
  }

  private func promptPath() {
    guard case .folder(_, _, let listing) = mode else { return }
    let alert = UIAlertController(title: Self.text("prompt.title"), message: Self.text("prompt.message"), preferredStyle: .alert)
    alert.addTextField { field in
      field.text = listing?.path ?? ""
      field.autocorrectionType = .no
      field.autocapitalizationType = .none
    }
    alert.addAction(UIAlertAction(title: String(localized: "common.cancel", bundle: .lody), style: .cancel))
    alert.addAction(UIAlertAction(title: String(localized: "common.open", bundle: .lody), style: .default) { [weak self, weak alert] _ in
      MainActor.assumeIsolated {
        let value = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !value.isEmpty { self?.enter(value) }
      }
    })
    present(alert, animated: true)
  }

  private func promptNewFolder() {
    guard case .folder(let machine, _, let listing?) = mode,
          machine.supportsCreateDirectory,
          activity == .idle else { return }
    let alert = UIAlertController(title: Self.text("newFolder.title"), message: listing.path, preferredStyle: .alert)
    alert.addTextField { field in
      field.placeholder = Self.text("newFolder.placeholder")
      field.autocorrectionType = .no
      field.autocapitalizationType = .none
    }
    alert.addAction(UIAlertAction(title: String(localized: "common.cancel", bundle: .lody), style: .cancel))
    alert.addAction(UIAlertAction(title: Self.text("newFolder.create"), style: .default) { [weak self, weak alert] _ in
      MainActor.assumeIsolated {
        let name = alert?.textFields?.first?.text ?? ""
        self?.createFolder(named: name)
      }
    })
    present(alert, animated: true)
  }

  func createFolder(named name: String) {
    guard case .folder(let machine, _, let listing?) = mode, activity == .idle else { return }
    guard Self.isValidFolderName(name) else {
      error = Self.text("newFolder.error.invalidName")
      render()
      return
    }
    activity = .creatingFolder
    error = ""
    render()
    runTask { controller in
      do {
        let createdPath = try await controller.browser.service.createDirectory(machine.id, listing.path, name)
        guard !Task.isCancelled else { return }
        controller.activity = .idle
        controller.render()
        controller.enter(createdPath)
      } catch is CancellationError {
        return
      } catch {
        guard !Task.isCancelled else { return }
        controller.activity = .idle
        controller.error = Self.describeCreateFolderError(error)
        controller.render()
      }
    }
  }

  private func render() {
    let busy = activity.blocksInteraction
    let header = parent?.navigationItem
    if root, let parent, parent.navigationController?.viewControllers.first === parent {
      cancelItem.isEnabled = !busy
      if header?.leftBarButtonItems != [cancelItem] { header?.leftBarButtonItems = [cancelItem] }
    }
    switch mode {
    case .machines(let items, _, _):
      header?.rightBarButtonItems = nil
      list.setPlaceholder(placeholder())
      list.setSections(machineSections(items))
    case .folder(let machine, let requestedPath, let listing):
      let ready = listing != nil && activity == .idle
      useItem.accessibilityLabel = Self.text(activity == .saving ? "accessibility.using" : "accessibility.use")
      useItem.isEnabled = ready
      var rightItems = [useItem]
      if machine.supportsCreateDirectory {
        newFolderItem.isEnabled = ready
        rightItems.append(newFolderItem)
      }
      if header?.rightBarButtonItems != rightItems { header?.rightBarButtonItems = rightItems }
      list.setPlaceholder(placeholder())
      list.setSections(folderSections(machine: machine, requestedPath: requestedPath, listing: listing))
    }
  }

  private func placeholder() -> String {
    if activity == .loading { return String(localized: "common.reading", bundle: .lody) }
    switch mode {
    case .machines: return Self.text("noMachine")
    case .folder: return Self.text("empty")
    }
  }

  private func machineSections(_ items: [DirectoryMachine]) -> [LodyListSection] {
    let workspaceId = browser.service.workspaceId
    let cloudMap = workspaceId.map { CloudMachinesStore.shared.displayInfoMap(for: $0) } ?? [:]
    let readyCloudIds = workspaceId.map { CloudMachinesStore.shared.readyCloudMachineIds(for: $0) } ?? []
    var rows = items.map { item -> LodyListRow in
      let cloud = cloudMap[item.id]
      let selectable = Self.isMachineSelectable(item, readyCloudIds: readyCloudIds)
      let subtitle: String
      if !item.canAdd {
        subtitle = Self.text("machine.ownerOnly")
      } else if let cloud {
        subtitle = "\(CloudMachineFormatting.shapeCompactLabel(cloud.shape)) · \(CloudMachineFormatting.displayStateShortLabel(cloud.displayState))"
      } else if item.online == false {
        subtitle = String(localized: "create.context.offline", bundle: .lody)
      } else {
        subtitle = ""
      }
      let icon = cloud != nil ? "cloud" : CreateSessionContext.machineSymbol(os: item.os, name: item.name)
      let canTap = selectable || !item.canAdd
      var row = LodyListRow.item(
        item.id,
        item.name,
        subtitle: subtitle,
        image: icon,
        action: canTap,
        disclosure: selectable,
        navigates: selectable
      )
      if let cloud {
        row.status = CloudMachineFormatting.listStatus(for: cloud)
      } else {
        row.status = item.online == true ? "online" : "offline"
      }
      return row
    }
    if !error.isEmpty { rows.append(.item("retry", String(localized: "common.retry", bundle: .lody))) }
    return [.group("machines", footer: error, rows)]
  }

  private func folderSections(
    machine: DirectoryMachine,
    requestedPath: String?,
    listing: DirectoryListing?
  ) -> [LodyListSection] {
    let busy = activity.blocksInteraction
    let loading = activity == .loading
    var footer = error
    if footer.isEmpty {
      switch activity {
      case .saving: footer = Self.text("saving")
      case .creatingFolder: footer = Self.text("newFolder.creating")
      case .loading: footer = Self.text("loading")
      case .idle, .loadingMore: break
      }
    }
    var locationRows = [LodyListRow.item(
      "path", listing?.path ?? requestedPath ?? Self.text("home"), subtitle: Self.text("enterPath"), image: "folder",
      action: !busy, subtitleMono: true
    )]
    if let parentPath = listing?.parentPath, !parentPath.isEmpty {
      locationRows.append(.item("parent", "..", subtitle: parentPath, image: "arrow.up.to.line", action: !busy && !loading, subtitleMono: true))
    }
    if !error.isEmpty { locationRows.append(.item("retry", String(localized: "common.retry", bundle: .lody), action: !busy)) }
    var sections: [LodyListSection] = [
      .group("location", header: machine.name, footer: footer, locationRows),
    ]
    if let drives = browser.cachedRoots(for: machine.id)?.drives, drives.count > 1 {
      sections.append(.group("drives", drives.map { drive in
        .item("drive:\(drive)", drive, image: "externaldrive", action: !busy && !loading, disclosure: true, navigates: true)
      }))
    }
    let directoryRows = (listing?.entries ?? []).enumerated().map { index, entry -> LodyListRow in
      let unreadable = entry.error != nil
      let image: String
      if unreadable {
        image = "lock"
      } else if entry.isGit == true {
        image = "folder.badge.gearshape"
      } else {
        image = "folder"
      }
      let value = entry.registeredProjectId != nil ? Self.text("entry.added") : ""
      return .item(
        "entry:\(index)",
        entry.name,
        subtitle: unreadable ? Self.text("entry.noAccess") : "",
        value: value,
        image: image,
        action: !unreadable && !busy,
        disclosure: !unreadable,
        navigates: !unreadable
      )
    }
    sections.append(.group("directories", directoryRows))
    if listing?.truncated == true {
      let loadMoreKey = activity == .loadingMore ? "common.reading" : "common.loadMore"
      sections.append(.group("more", [
        .item("more", String(localized: String.LocalizationValue(loadMoreKey), bundle: .lody), action: activity == .idle),
      ]))
    }
    return sections
  }

  private static func isMachineSelectable(_ machine: DirectoryMachine, readyCloudIds: Set<String> = []) -> Bool {
    machine.canAdd && (machine.online != false || readyCloudIds.contains(machine.id))
  }

  private static func isValidFolderName(_ name: String) -> Bool {
    if name.isEmpty || name.count > 255 { return false }
    if name != name.trimmingCharacters(in: .whitespacesAndNewlines) { return false }
    if name == "." || name == ".." { return false }
    if name.contains("/") || name.contains("\\") { return false }
    return !name.unicodeScalars.contains { $0.value < 32 }
  }

  private static func isSamePath(_ left: String, _ right: String, separator: String) -> Bool {
    func normalize(_ value: String) -> String {
      var trimmed = value
      while trimmed.count > 1 && (trimmed.hasSuffix("/") || trimmed.hasSuffix("\\")) {
        trimmed.removeLast()
      }
      if trimmed.count == 2, trimmed.last == ":", trimmed.first?.isLetter == true {
        return trimmed + separator
      }
      return trimmed
    }
    let a = normalize(left)
    let b = normalize(right)
    if separator == "\\" { return a.lowercased() == b.lowercased() }
    return a == b
  }

  private static func errorCode(of error: Error) -> String? {
    if let runtimeFailure = error as? RuntimeFailure { return runtimeFailure.code }
    if let settingsError = error as? SettingsError { return settingsError.description }
    let nsError = error as NSError
    if let wireCode = nsError.userInfo[DataRuntime.runtimeCodeKey] as? String, !wireCode.isEmpty {
      return wireCode
    }
    if let code = nsError.userInfo[DataRuntime.failureCodeKey] as? String, !code.isEmpty {
      if code == "send_timeout" { return "timeout" }
      if code == "command_failed" {
        let prefix = "command_failed: "
        if nsError.localizedDescription.hasPrefix(prefix) {
          return String(nsError.localizedDescription.dropFirst(prefix.count))
        }
      }
      return code
    }
    return nil
  }

  private static func describeLoadError(_ error: Error, listingMachines: Bool) -> String {
    if listingMachines { return text("error.machines") }
    switch errorCode(of: error) {
    case "access_denied": return text("error.ownerOnly")
    case "timeout", "daemon_unavailable", "machine_unavailable": return text("error.offline")
    default: return text("error.read")
    }
  }

  private static func describeRegisterError(_ error: Error) -> String {
    let code = errorCode(of: error)
    if code == "project_write_unknown" || "\(error)".contains("project_write_unknown") {
      return text("error.registerUnknown")
    }
    if code == "access_denied" || code == "workspace_read_only" {
      return text("error.ownerOnly")
    }
    return text("error.register")
  }

  private static func describeCreateFolderError(_ error: Error) -> String {
    switch errorCode(of: error) {
    case "already_exists": return text("newFolder.error.exists")
    case "access_denied", "workspace_read_only": return text("newFolder.error.permission")
    case "invalid_request": return text("newFolder.error.invalidName")
    case "path_invalid": return text("newFolder.error.invalidPath")
    case "timeout", "daemon_unavailable", "execution_failed": return text("newFolder.error.offline")
    default: return text("newFolder.error.failed")
    }
  }

  static func text(_ key: String) -> String { String(localized: String.LocalizationValue("directory." + key), bundle: .lody) }
}
