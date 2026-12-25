import Foundation
import LodyCore
import UIKit

/// Application-wide coordinator for Today entry points, deep links, and add-to-Today.
@MainActor
final class TodayCoordinator {
  static let shared = TodayCoordinator()

  func openStream(
    workspaceId: String,
    accountUserId: String,
    ownerUserId: String,
    anchorDate: String?,
    focus: String? = nil,
    source: SessionSource = .live,
    service: TodayService = .live,
    from presenter: UIViewController?
  ) {
    let targetDate = anchorDate ?? TodayDateHelper.localToday()
    let store = TodayStore(
      workspaceId: workspaceId,
      accountUserId: accountUserId,
      ownerUserId: ownerUserId,
      anchorDate: targetDate,
      source: source,
      service: service
    )
    let controller = TodayStreamController(store: store, initialFocus: focus.map { (date: targetDate, focus: $0) })
    if let presenter {
      LodyShell.shared.pushNative(controller, title: String(localized: "today.title", bundle: .lody), from: presenter)
    } else {
      LodyShell.shared.pushRootNative(controller, title: String(localized: "today.title", bundle: .lody))
    }
  }

  func openDeepLink(workspaceId: String, ownerUserId: String, date: String, focus: String? = nil) {
    let state = SessionSource.live.state
    guard !state.userId.isEmpty else { return }
    if state.workspaceId != workspaceId {
      guard state.workspaces.contains(where: { $0.id == workspaceId }) else { return }
      CatalogSession.shared.selectWorkspace(workspaceId)
    }
    if HomeController.current != nil {
      LodyShell.shared.openTodayFromExternal(ownerUserId: ownerUserId, anchorDate: date, focus: focus)
    } else {
      openStream(workspaceId: workspaceId, accountUserId: state.userId, ownerUserId: ownerUserId, anchorDate: date, focus: focus, from: nil)
    }
  }

  func appendSessionToToday(
    sessionId: String,
    workspaceId: String,
    accountUserId: String,
    source: SessionSource = .live,
    service: TodayService = .live,
    from presenter: UIViewController?
  ) {
    guard E2EESessionStore.shared.allowsWorkspaceContent(workspaceId, mode: service.workspaceMode(workspaceId)) else {
      LodyToastOverlay.shared.show(message: String(localized: "today.e2ee.blockedToast", bundle: .lody), kind: .warning)
      return
    }
    let today = TodayDateHelper.localToday()
    let generation = LocalStore.shared.generation
    Task { @MainActor [weak presenter] in
      do {
        let cached = await service.readLocalSnapshot(accountUserId, workspaceId, accountUserId, today)
        let result = try await service.appendSession(workspaceId, accountUserId, today, sessionId, cached)
        if let snapshot = result.snapshotBase64 {
          service.writeLocalSnapshot(snapshot, accountUserId, workspaceId, accountUserId, today, generation)
        }
        LodyToastOverlay.shared.show(
          message: String(localized: "today.toast.addedToToday", bundle: .lody),
          kind: .neutral,
          actionTitle: String(localized: "today.toast.open", bundle: .lody)
        ) { [weak presenter] in
          if (presenter == nil || presenter is InboxController), let home = HomeController.current {
            home.openToday(ownerUserId: accountUserId, anchorDate: today)
          } else {
            self.openStream(
              workspaceId: workspaceId,
              accountUserId: accountUserId,
              ownerUserId: accountUserId,
              anchorDate: today,
              source: source,
              service: service,
              from: presenter
            )
          }
        }
      } catch {
        LodyToastOverlay.shared.show(message: String(localized: "today.toast.addFailed", bundle: .lody), kind: .error)
      }
    }
  }
}

/// Manages Today pages, paginated lazy loading/release, local snapshot caching, member switching, and live runtime updates.
@MainActor
final class TodayStore {
  enum SaveState: Equatable {
    case writeFailed(code: String)
    case syncFailed(code: String)
    case datesFailed(code: String)
    case retrying

    static func isTransientNotReady(_ code: String) -> Bool {
      switch code {
      case "not_ready", "metadata_not_ready", "runtime_replaced", "workspace_blocked":
        return true
      default:
        return false
      }
    }

    var shouldShowErrorToast: Bool {
      switch self {
      case .retrying: return false
      case .writeFailed(let code):
        return !RuntimeError.isConnectionFailure(code)
      case .syncFailed(let code), .datesFailed(let code):
        return !RuntimeError.isConnectionFailure(code) && !Self.isTransientNotReady(code)
      }
    }
  }

  struct TodayDateSlot {
    var page: TodayPageModel?
    var rows: [String: TodayNodeRow] = [:]
    var saveState: SaveState?
    var load: Task<Void, Never>?
    var registered = false
    var open = false
    var failed = false
    var pinned = false
    var linked = false
    var moving = false
    var retained: Bool { pinned || linked || moving }

    mutating func evictPage() {
      guard !open, !retained else { return }
      page = nil
      rows.removeAll()
    }
  }

  private var slots: [String: TodayDateSlot] = [:]
  private var openDates: [String] { slots.compactMap { $1.open ? $0 : nil } }
  private var loadedDates: [String] { slots.compactMap { $1.page == nil ? nil : $0 } }
  var registeredDates: Set<String> { Set(slots.compactMap { $1.registered ? $0 : nil }) }
  func page(for date: String) -> TodayPageModel? { slots[date]?.page }
  func saveState(for date: String) -> SaveState? { slots[date]?.saveState }
  var loadedPageCount: Int { loadedDates.count }

  private func setDates(_ dates: Set<String>, for flag: WritableKeyPath<TodayDateSlot, Bool>) {
    for date in slots.keys where slots[date]?[keyPath: flag] == true && !dates.contains(date) {
      slots[date]?[keyPath: flag] = false
    }
    for date in dates { slots[date, default: .init()][keyPath: flag] = true }
  }

  struct Change: Equatable {
    var changedDates: Set<String> = []
    var structureChanged = false
    var sessionsChanged = false

    static let structure = Change(structureChanged: true)
    static let sessions = Change(sessionsChanged: true)

    mutating func merge(_ other: Change) {
      changedDates.formUnion(other.changedDates)
      structureChanged = structureChanged || other.structureChanged
      sessionsChanged = sessionsChanged || other.sessionsChanged
    }

    var isEmpty: Bool {
      changedDates.isEmpty && !structureChanged && !sessionsChanged
    }
  }

  let workspaceId: String
  let accountUserId: String
  let source: SessionSource
  let service: TodayService
  let storeGeneration: Int

  private(set) var ownerUserId: String
  private(set) var anchorDate: String
  private(set) var localToday: String
  private(set) var streamDates: [String] = []
  private(set) var members: [String: WorkspaceMember] = [:]
  private(set) var isPlaintext: Bool
  private(set) var sessionSnapshot: TodaySessionSnapshot
  private(set) var sessionSnapshotVersion: Int = 0

  var onChange: ((Change) -> Void)?
  var onFocusIntent: ((String, TodayFocusTarget) -> Void)?
  var onDayRollover: ((String) -> Void)?

  private var allCandidateDates: [String] = []
  private var streamLimit: Int
  private var pendingLoadDates: [String] = []
  private var loadGeneration: Int = 0
  private var awaitingRuntimeReady = false
  private var registeredSurfaces: Set<ObjectIdentifier> = []
  private var visibleSurfaces: Set<ObjectIdentifier> = []
  private var observers: [NSObjectProtocol] = []
  private var membersTask: Task<Void, Never>?

  func setSurfaceVisible(_ visible: Bool, owner: AnyObject) {
    let id = ObjectIdentifier(owner)
    registeredSurfaces.insert(id)
    if visible {
      visibleSurfaces.insert(id)
    } else {
      visibleSurfaces.remove(id)
    }
  }

  func unregisterSurface(_ owner: AnyObject) {
    let id = ObjectIdentifier(owner)
    registeredSurfaces.remove(id)
    visibleSurfaces.remove(id)
  }

  var allowsErrorToasts: Bool {
    guard source.state.workspaceId == workspaceId else { return false }
    return registeredSurfaces.isEmpty || !visibleSurfaces.isEmpty
  }

  private let initialStreamLimit = 3
  private let streamPageStep = 3
  private let maxRetainedPages = 8
  private let maxConcurrentLoads = 2

  var isViewingOtherMember: Bool { ownerUserId != accountUserId }
  var isAnchoredAtToday: Bool { anchorDate == localToday }
  var hasMoreDates: Bool { streamDates.count < allCandidateDates.count }
  var hasUnsettledStreamDates: Bool {
    streamDates.contains { slots[$0]?.open != true && slots[$0]?.failed != true }
  }

  init(
    workspaceId: String,
    accountUserId: String,
    ownerUserId: String,
    anchorDate: String,
    source: SessionSource = .live,
    service: TodayService = .live
  ) {
    self.workspaceId = workspaceId
    self.accountUserId = accountUserId
    self.ownerUserId = ownerUserId
    self.localToday = TodayDateHelper.localToday()
    self.anchorDate = anchorDate
    self.source = source
    self.service = service
    self.storeGeneration = LocalStore.shared.generation
    self.isPlaintext = E2EESessionStore.shared.allowsWorkspaceContent(workspaceId, mode: service.workspaceMode(workspaceId))
    self.streamLimit = initialStreamLimit
    self.sessionSnapshot = TodaySessionSnapshot(source: source)
    installObservers()
  }

  isolated deinit {
    membersTask?.cancel()
    for slot in slots.values { slot.load?.cancel() }
    observers.forEach(NotificationCenter.default.removeObserver)
  }

  func row(date: String, nodeId: String) -> TodayNodeRow? {
    slots[date]?.rows[nodeId]
  }

  func start() {
    awaitingRuntimeReady = false
    isPlaintext = E2EESessionStore.shared.allowsWorkspaceContent(workspaceId, mode: service.workspaceMode(workspaceId))
    guard isPlaintext else {
      onChange?(.structure)
      return
    }
    setDates([], for: \.failed)
    loadMembers()
    rebuildStreamDates()
    Task { @MainActor [weak self] in
      await self?.refreshDatesAndOpenInitial()
    }
  }

  func dispose() {
    membersTask?.cancel()
    closeDates()
  }

  private func closeDates() {
    loadGeneration += 1
    awaitingRuntimeReady = false
    pendingLoadDates.removeAll()
    let previous = slots
    slots.removeAll()
    for (date, slot) in previous {
      slot.load?.cancel()
      if slot.open { service.closePage(workspaceId, ownerUserId, date) }
    }
  }

  func pinDate(_ date: String, pinned: Bool) {
    slots[date, default: .init()].pinned = pinned
  }

  func switchOwner(to nextOwnerUserId: String) {
    guard nextOwnerUserId != ownerUserId else { return }
    closeDates()
    ownerUserId = nextOwnerUserId
    anchorDate = TodayDateHelper.localToday()
    localToday = anchorDate
    streamLimit = initialStreamLimit
    rebuildStreamDates()
    onChange?(.structure)
    Task { @MainActor [weak self] in
      await self?.refreshDatesAndOpenInitial()
    }
  }

  func jumpToDate(_ date: String) {
    guard AppLink.validTodayDate(date) != nil else { return }
    anchorDate = date
    streamLimit = initialStreamLimit
    setDates([], for: \.failed)
    pendingLoadDates.removeAll()
    rebuildStreamDates()
    let activeSet = Set(streamDates)
    for open in openDates where !activeSet.contains(open) && slots[open]?.retained != true {
      service.closePage(workspaceId, ownerUserId, open)
      slots[open]?.open = false
      slots[open]?.page = nil
      slots[open]?.rows = [:]
    }
    onChange?(.structure)
    enqueueLoads(Array(streamDates.prefix(initialStreamLimit)), prioritize: true)
  }

  func backToToday() {
    localToday = TodayDateHelper.localToday()
    jumpToDate(localToday)
  }

  func ownerDisplayName() -> String {
    if let member = members[ownerUserId], !member.name.isEmpty {
      return member.name
    }
    if ownerUserId == accountUserId, let me = AuthSession.shared.snapshot.account?.user, !me.name.isEmpty {
      return me.name
    }
    return ownerUserId
  }

  func memberName(for userId: String) -> String? {
    if let member = members[userId], !member.name.isEmpty { return member.name }
    if userId == accountUserId, let me = AuthSession.shared.snapshot.account?.user, !me.name.isEmpty {
      return me.name
    }
    return nil
  }

  func orderedMembers() -> [WorkspaceMember] {
    var list = Array(members.values)
    if !list.contains(where: { $0.id == accountUserId }),
       let me = AuthSession.shared.snapshot.account?.user, me.id == accountUserId {
      list.insert(WorkspaceMember(id: me.id, name: me.name, image: me.image), at: 0)
    }
    return list.sorted { lhs, rhs in
      if lhs.id == accountUserId { return true }
      if rhs.id == accountUserId { return false }
      return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
    }
  }

  func ensureDateLoaded(_ date: String) {
    guard isPlaintext, slots[date]?.open != true else { return }
    slots[date]?.failed = false
    enqueueLoads([date], prioritize: true)
  }

  /// Lazily extends the paginated stream, loads nearby dates with bounded concurrency,
  /// and releases distant runtime docs (never releasing pinned/linked/moving dates).
  func updateVisibleWindow(visibleDates: Set<String>) {
    guard isPlaintext, !visibleDates.isEmpty else { return }
    let indices = visibleDates.compactMap { streamDates.firstIndex(of: $0) }
    guard let minIdx = indices.min(), let maxIdx = indices.max() else { return }

    // Only extend the stream once currently materialized dates have settled, preventing empty-header collapse
    // from pulling dozens of days onto screen during initial load.
    if hasMoreDates, !hasUnsettledStreamDates, maxIdx >= max(0, streamDates.count - 2) {
      let previousCount = streamDates.count
      streamLimit = min(allCandidateDates.count, streamLimit + streamPageStep)
      rebuildStreamDates()
      if streamDates.count > previousCount {
        let newlyRevealed = Array(streamDates[previousCount..<streamDates.count])
        onChange?(.structure)
        enqueueLoads(newlyRevealed)
      }
    }

    let loadStart = max(0, minIdx - 1)
    let loadEnd = min(streamDates.count - 1, maxIdx + 1)
    if loadStart <= loadEnd {
      let toLoad = (loadStart...loadEnd).map { streamDates[$0] }.filter {
        slots[$0]?.open != true && slots[$0]?.failed != true
      }
      if !toLoad.isEmpty {
        enqueueLoads(toLoad)
      }
    }

    let keepStart = max(0, minIdx - 2)
    let keepEnd = min(streamDates.count - 1, maxIdx + 2)
    let keepSet = Set((keepStart...keepEnd).map { streamDates[$0] })

    if openDates.count > maxRetainedPages {
      pendingLoadDates.removeAll { !keepSet.contains($0) && $0 != anchorDate && slots[$0]?.pinned != true }
      for date in openDates where date != anchorDate && !keepSet.contains(date) && slots[date]?.retained != true {
        service.closePage(workspaceId, ownerUserId, date)
        slots[date]?.open = false
      }
    }

    if loadedDates.count > maxRetainedPages {
      var evictedBelowViewport = false
      for date in loadedDates where date != anchorDate && slots[date]?.open != true && !keepSet.contains(date) && slots[date]?.retained != true {
        let index = streamDates.firstIndex(of: date)
        if index == nil || index! > keepEnd {
          slots[date]?.evictPage()
          evictedBelowViewport = true
        }
      }
      if evictedBelowViewport {
        streamLimit = max(initialStreamLimit, keepEnd + 1)
        rebuildStreamDates()
        onChange?(.structure)
      }
    }
  }

  func runCommand(date: String, command: RuntimeContract.TodayCommand) async -> TodayPageModel? {
    await commandOutcome(date: date, command: command)?.page
  }

  /// Resolves the image of `nodeId` on `date` to a local file path via `today_resolve_image`,
  /// ensuring the page is opened first so the Rust manager has the node loaded.
  func resolveImage(date: String, nodeId: String) async throws -> String {
    guard isPlaintext else {
      throw DataRuntime.failure("unavailable", "Today images require a plaintext workspace")
    }
    let generation = loadGeneration
    if slots[date]?.open != true {
      await ensureLoadedNow(dates: [date])
    }
    guard loadGeneration == generation, isPlaintext, !Task.isCancelled else {
      throw CancellationError()
    }
    return try await service.resolveImage(workspaceId, ownerUserId, date, nodeId)
  }

  private func commandOutcome(date: String, command: RuntimeContract.TodayCommand, notifyFocus: Bool = true) async -> (changed: Bool, page: TodayPageModel, otherPage: TodayPageModel?)? {
    guard isPlaintext else { return nil }
    let generation = loadGeneration
    if slots[date]?.open != true {
      await ensureLoadedNow(dates: [date])
    }
    guard loadGeneration == generation, isPlaintext, !Task.isCancelled else { return nil }
    let owner = ownerUserId
    do {
      let result = try await runReopening(date: date, owner: owner, generation: generation, command: command)
      guard generation == loadGeneration, owner == ownerUserId, slots[date]?.open == true else { return nil }
      setSaveState(nil, date: date)
      if let other = result.otherPage {
        setDates([date, other.date], for: \.linked)
        applyPageUpdate(result.page, notifyFocus: false)
        applyPageUpdate(other, notifyFocus: false)
        if notifyFocus, let focus = other.focusIntent ?? result.page.focusIntent {
          let destination = other.focusIntent == nil ? date : other.date
          onFocusIntent?(destination, focus)
        }
      } else {
        applyPageUpdate(result.page, notifyFocus: notifyFocus)
      }
      return result
    } catch {
      guard owner == ownerUserId, generation == loadGeneration, !Task.isCancelled else { return nil }
      reportFailure(.writeFailed(code: Self.failureCode(error)), date: date)
      return nil
    }
  }

  private static func failureCode(_ error: Error) -> String {
    if error is WorkspaceContentError { return "workspace_blocked" }
    if let url = error as? URLError, RuntimeError.isConnectionFailure(url) { return "network_error" }
    let info = (error as NSError).userInfo
    let code = info[DataRuntime.runtimeCodeKey] as? String ?? info[DataRuntime.failureCodeKey] as? String
    return code ?? (error as? RuntimeFailure)?.code ?? "command_failed"
  }

  private func setSaveState(_ state: SaveState?, date: String) {
    guard slots[date]?.saveState != state else { return }
    slots[date, default: .init()].saveState = state
    onChange?(Change(changedDates: [date]))
  }

  private func reportFailure(_ state: SaveState, date: String) {
    guard slots[date]?.saveState != state else { return }
    if case .writeFailed = slots[date]?.saveState, case .syncFailed = state { return }
    setSaveState(state, date: date)
    guard state.shouldShowErrorToast, allowsErrorToasts else { return }
    let message: String
    if case .writeFailed = state {
      message = String(localized: "today.toast.editFailed", bundle: .lody)
    } else {
      message = String(localized: "today.toast.syncFailed", bundle: .lody)
    }
    let generation = loadGeneration
    LodyToastOverlay.shared.show(message: message, kind: .error,
      actionTitle: String(localized: "today.retrySync", bundle: .lody)) { [weak self] in
        guard let self, self.loadGeneration == generation else { return }
        self.retrySync(date: date)
      }
  }

  // A failed write may already have committed. Reconcile with the document
  // on explicit retry without issuing a second insert, move or delete.
  func retrySync(date: String) {
    let state = slots[date]?.saveState
    guard isPlaintext, state != .retrying, state != nil || slots[date]?.page?.syncState == .offline else { return }
    setSaveState(.retrying, date: date)
    if case .datesFailed = state {
      let generation = loadGeneration
      Task { [weak self] in
        guard let self, generation == self.loadGeneration else { return }
        await self.refreshDatesAndOpenInitial()
        guard generation == self.loadGeneration, self.slots[date]?.saveState == .retrying else { return }
        self.setSaveState(nil, date: date)
        if self.slots[date]?.page?.syncState == .offline { self.retrySync(date: date) }
      }
      return
    }
    // Reopening wakes the WebView reader immediately if it is waiting offline.
    // An asynchronous close could overtake the new open and drop its listener.
    slots[date]?.open = false
    ensureDateLoaded(date)
  }

  /// The runtime can lose a page this store still counts as open. Opens it again from the
  /// saved copy and repeats the command, which was not applied. An encrypted workspace may have no
  /// saved copy: without the rows the user saw, the command would do nothing, so it fails instead.
  private func runReopening(
    date: String, owner: String, generation: Int, command: RuntimeContract.TodayCommand
  ) async throws -> (changed: Bool, page: TodayPageModel, otherPage: TodayPageModel?) {
    let shown = Set((slots[date]?.rows ?? [:]).keys)
    do {
      return try await service.runCommand(workspaceId, owner, date, command)
    } catch {
      guard loadGeneration == generation, Self.isPageNotOpen(error) else { throw error }
      slots[date]?.open = false
      await ensureLoadedNow(dates: [date])
      guard loadGeneration == generation, slots[date]?.open == true,
            shown.isSubset(of: (slots[date]?.rows ?? [:]).keys) else { throw error }
      return try await service.runCommand(workspaceId, owner, date, command)
    }
  }

  static func isPageNotOpen(_ error: Error) -> Bool {
    error.localizedDescription.contains("today_page_not_open")
  }

  func moveAcross(date: String, targetDate: String, ids: [String], parentId: String? = nil, index: Int? = nil, within: String? = nil, sourceRows: [TodayNodeRow]? = nil) async -> TodayPageModel? {
    guard date != targetDate, !slots.values.contains(where: \.moving) else { return nil }
    let owner = ownerUserId, generation = loadGeneration
    let selected = Set(ids)
    let rows = sourceRows ?? slots[date]?.page?.visible ?? []
    let parents = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
    let roots = rows.filter { row in
      guard row.id != within, selected.contains(row.id) else { return false }
      var parent = row.parentId
      while let id = parent {
        if selected.contains(id), id != within { return false }
        parent = parents[id]?.parentId
      }
      return true
    }.map(\.id)
    guard !roots.isEmpty else { return nil }
    setDates([date, targetDate], for: \.moving)
    defer { if generation == loadGeneration { setDates([], for: \.moving) } }
    await ensureLoadedNow(dates: [targetDate])
    guard generation == loadGeneration, owner == ownerUserId, slots[date]?.open == true, slots[targetDate]?.open == true else { return nil }
    let outcome = await commandOutcome(date: date, command: .moveAcross(.init(ids: roots, targetDate: targetDate, parentId: parentId, index: index, within: within)), notifyFocus: false)
    return outcome?.otherPage
  }

  func getSubtree(date: String, rootId: String) async -> TodaySubtreeModel? {
    guard isPlaintext else { return nil }
    if slots[date]?.open != true {
      await ensureLoadedNow(dates: [date])
    }
    return try? await service.getSubtree(workspaceId, ownerUserId, date, rootId)
  }

  func extract(date: String, ids: [String], includeAncestors: Bool = false) async -> TodayExtractOutput? {
    guard isPlaintext else { return nil }
    if slots[date]?.open != true {
      await ensureLoadedNow(dates: [date])
    }
    return try? await service.extract(workspaceId, ownerUserId, date, ids, includeAncestors)
  }

  private func refreshDatesAndOpenInitial() async {
    let targetOwner = ownerUserId
    let generation = loadGeneration
    let localDates = await service.listLocalDates(accountUserId, workspaceId, targetOwner)
    let remoteDates: [String]
    do {
      remoteDates = try await service.listDates(workspaceId, targetOwner)
    } catch {
      guard ownerUserId == targetOwner, loadGeneration == generation, !Task.isCancelled else { return }
      let code = Self.failureCode(error)
      if error is WorkspaceContentError {
        return
      }
      if SaveState.isTransientNotReady(code) {
        awaitingRuntimeReady = true
        setDates(Set(localDates), for: \.registered)
        rebuildStreamDates()
        onChange?(.structure)
        return
      }
      remoteDates = []
      reportFailure(.datesFailed(code: code), date: anchorDate)
    }
    guard ownerUserId == targetOwner, loadGeneration == generation else { return }
    awaitingRuntimeReady = false
    setDates(Set(localDates).union(remoteDates), for: \.registered)
    rebuildStreamDates()
    onChange?(.structure)
    enqueueLoads(Array(streamDates.prefix(initialStreamLimit)), prioritize: true)
  }

  private func enqueueLoads(_ dates: [String], prioritize: Bool = false) {
    guard isPlaintext else { return }
    var additions: [String] = []
    for date in dates {
      guard slots[date]?.open != true, slots[date]?.load == nil else { continue }
      if let existingIdx = pendingLoadDates.firstIndex(of: date) {
        if prioritize {
          pendingLoadDates.remove(at: existingIdx)
          additions.append(date)
        }
        continue
      }
      if !additions.contains(date) {
        additions.append(date)
      }
    }
    if prioritize {
      pendingLoadDates.insert(contentsOf: additions, at: 0)
    } else {
      pendingLoadDates.append(contentsOf: additions)
    }
    drainLoadQueue()
  }

  private func drainLoadQueue() {
    guard isPlaintext else { return }
    while slots.values.lazy.filter({ $0.load != nil }).count < maxConcurrentLoads, !pendingLoadDates.isEmpty {
      let date = pendingLoadDates.removeFirst()
      guard slots[date]?.open != true, slots[date]?.load == nil else { continue }
      startLoadTask(for: date)
    }
  }

  @discardableResult
  private func startLoadTask(for date: String) -> Task<Void, Never> {
    if let existing = slots[date]?.load {
      return existing
    }
    let targetOwner = ownerUserId
    let generation = loadGeneration
    let task = Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        if self.loadGeneration == generation {
          self.slots[date]?.load = nil
          self.drainLoadQueue()
        }
      }
      @MainActor func current() -> Bool {
        !Task.isCancelled && self.ownerUserId == targetOwner && self.loadGeneration == generation
      }
      let cached = await self.service.readLocalSnapshot(self.accountUserId, self.workspaceId, targetOwner, date)
      guard current() else { return }
      do {
        let model = try await self.service.openPage(self.workspaceId, targetOwner, date, cached)
        guard current() else {
          if self.ownerUserId != targetOwner || self.slots[date]?.open != true && self.slots[date]?.load == nil {
            self.service.closePage(self.workspaceId, targetOwner, date)
          }
          return
        }
        self.slots[date]?.failed = false
        self.slots[date]?.open = true
        self.applyPageUpdate(model, notifyFocus: false)
      } catch {
        guard current() else { return }
        self.slots[date]?.failed = true
        let code = Self.failureCode(error)
        if error is WorkspaceContentError { return }
        if SaveState.isTransientNotReady(code) {
          self.awaitingRuntimeReady = true
          return
        }
        self.reportFailure(.syncFailed(code: code), date: date)
      }
    }
    slots[date, default: .init()].load = task
    return task
  }

  private func ensureLoadedNow(dates: [String]) async {
    let targetOwner = ownerUserId
    let generation = loadGeneration
    for date in dates {
      guard ownerUserId == targetOwner, loadGeneration == generation else { return }
      if slots[date]?.open == true { continue }
      slots[date]?.failed = false
      pendingLoadDates.removeAll { $0 == date }
      let task = startLoadTask(for: date)
      await task.value
    }
  }

  private func applyPageUpdate(_ page: TodayPageModel, notifyFocus: Bool) {
    guard page.workspaceId == workspaceId, page.userId == ownerUserId else { return }
    if let snapshot = page.snapshotBase64, !snapshot.isEmpty {
      service.writeLocalSnapshot(snapshot, accountUserId, workspaceId, ownerUserId, page.date, storeGeneration)
    }

    // Never retain multi-MB snapshotBase64 strings in Swift memory after scheduling SQLite persistence.
    var stored = page
    stored.snapshotBase64 = nil
    stored.focusIntent = nil

    let previous = slots[page.date]?.page
    let contentChanged = previous == nil
      || previous?.visible != stored.visible
      || previous?.isEmpty != stored.isEmpty
      || previous?.canUndo != stored.canUndo
      || previous?.canRedo != stored.canRedo
      || previous?.syncState != stored.syncState

    slots[page.date, default: .init()].page = stored
    // The day header already indicates offline and offers Retry. Preserve
    // actionable write failures even while the connection changes.
    if stored.syncState == .offline || stored.syncState == .live {
      switch slots[page.date]?.saveState {
      case .syncFailed, .retrying: setSaveState(nil, date: page.date)
      default: break
      }
    }
    if previous == nil || previous?.visible != stored.visible {
      var index: [String: TodayNodeRow] = [:]
      index.reserveCapacity(stored.visible.count)
      for row in stored.visible {
        index[row.id] = row
      }
      slots[page.date, default: .init()].rows = index
    }

    var structureChanged = false
    if !stored.isEmpty, slots[page.date]?.registered != true {
      slots[page.date]?.registered = true
      structureChanged = true
    }
    if previous?.isEmpty != stored.isEmpty || previous?.syncState != stored.syncState {
      let oldStream = streamDates
      rebuildStreamDates()
      if oldStream != streamDates {
        structureChanged = true
      }
    }

    if contentChanged || structureChanged {
      onChange?(Change(changedDates: [page.date], structureChanged: structureChanged))
    }
    if notifyFocus, let intent = page.focusIntent {
      onFocusIntent?(page.date, intent)
    }
  }

  /// Builds the vertical date stream: anchorDate on top, followed by earlier non-empty registered dates
  /// paginated up to `streamLimit` so initial open never floods the collection view with empty headers.
  private func rebuildStreamDates() {
    var result: [String] = [anchorDate]
    let candidates = registeredDates
      .filter { $0 < anchorDate }
      .sorted(by: >)
    for date in candidates {
      // Skip registered dates that have been loaded and found to be empty (spec: don't show emptied dates, don't delete doc).
      if let page = slots[date]?.page, page.isEmpty, page.syncState == .live {
        continue
      }
      result.append(date)
    }
    allCandidateDates = result
    streamDates = Array(result.prefix(max(initialStreamLimit, streamLimit)))
  }

  private func loadMembers() {
    membersTask?.cancel()
    guard source === SessionSource.live, !LodyUIVerify.enabled else { return }
    membersTask = Task { @MainActor [weak self] in
      guard let self else { return }
      await WorkspaceMembers.load(userId: self.accountUserId, workspaceId: self.workspaceId) { [weak self] loaded in
        guard let self else { return }
        if self.members != loaded {
          self.members = loaded
          self.onChange?(Change(structureChanged: true, sessionsChanged: true))
        }
      }
    }
  }

  private func installObservers() {
    observers.append(NotificationCenter.default.addObserver(forName: .lodyTodayPageUpdated, object: nil, queue: .main) { [weak self] note in
      guard let payload = note.object as? RuntimeContract.TodayPageSnapshotPayload else { return }
      MainActor.assumeIsolated {
        self?.applyPageUpdate(TodayPageModel(payload), notifyFocus: payload.focusIntent != nil)
      }
    })
    observers.append(NotificationCenter.default.addObserver(forName: .lodyTodayDatesChanged, object: nil, queue: .main) { [weak self] note in
      guard let payload = note.object as? RuntimeContract.TodayDatesChangedEvent else { return }
      MainActor.assumeIsolated {
        guard let self, payload.workspaceId == self.workspaceId, payload.userId == self.ownerUserId else { return }
        let additions = payload.dates.filter { self.slots[$0]?.registered != true }
        guard !additions.isEmpty else { return }
        for date in additions { self.slots[date, default: .init()].registered = true }
        self.setDates([], for: \.failed)
        let oldStream = self.streamDates
        self.rebuildStreamDates()
        if oldStream != self.streamDates {
          self.onChange?(.structure)
        }
      }
    })
    observers.append(NotificationCenter.default.addObserver(forName: .NSCalendarDayChanged, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        let nextToday = TodayDateHelper.localToday()
        guard nextToday != self.localToday else { return }
        let wasAtToday = self.anchorDate == self.localToday
        self.localToday = nextToday
        if wasAtToday {
          self.anchorDate = nextToday
          self.rebuildStreamDates()
          self.onChange?(.structure)
          self.onDayRollover?(nextToday)
          self.ensureDateLoaded(nextToday)
        }
      }
    })
    observers.append(NotificationCenter.default.addObserver(forName: .lodyWorkspaceEncryptionObserved, object: nil, queue: .main) { [weak self] note in
      let observedWorkspaceId = note.object as? String
      MainActor.assumeIsolated {
        guard let self, observedWorkspaceId == self.workspaceId else { return }
        self.reconcileWorkspaceAccess()
      }
    })
    observers.append(NotificationCenter.default.addObserver(forName: .lodyE2EESessionStoreDidChange, object: nil, queue: .main) { [weak self] note in
      let changedWorkspaceId = note.userInfo?["workspaceId"] as? String
      MainActor.assumeIsolated {
        guard let self, changedWorkspaceId == nil || changedWorkspaceId == self.workspaceId else { return }
        self.reconcileWorkspaceAccess()
      }
    })
    observers.append(NotificationCenter.default.addObserver(forName: .lodyDataRuntimeDidSwitchBackendLive, object: nil, queue: .main) { [weak self] note in
      let switchedWorkspaceId = note.userInfo?["workspaceId"] as? String
      MainActor.assumeIsolated {
        guard let self, switchedWorkspaceId == nil || switchedWorkspaceId == self.workspaceId else { return }
        self.reopenOpenPagesForLiveBackend()
      }
    })
    for name in source.changes {
      observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self else { return }
          let state = self.source.state
          if self.awaitingRuntimeReady, self.isPlaintext,
             state.workspaceId == self.workspaceId, !state.loading {
            self.awaitingRuntimeReady = false
            self.setDates([], for: \.failed)
            Task { @MainActor [weak self] in
              await self?.refreshDatesAndOpenInitial()
            }
          }
          let readOnly = StatusViewActions.readOnly(state)
          let unchanged = state.catalogRevision != nil
            && state.catalogRevision == self.sessionSnapshot.revision
            && state.workspaceId == self.sessionSnapshot.workspaceId
            && readOnly == self.sessionSnapshot.readOnly
            && state.pendingSessionIds == self.sessionSnapshot.pendingSessionIds
          guard !unchanged else { return }
          self.sessionSnapshot = TodaySessionSnapshot(state: state)
          self.sessionSnapshotVersion += 1
          self.setDates([], for: \.failed)
          self.onChange?(.sessions)
        }
      })
    }
  }

  private func reopenOpenPagesForLiveBackend() {
    guard isPlaintext else { return }
    if awaitingRuntimeReady {
      awaitingRuntimeReady = false
      setDates([], for: \.failed)
      Task { @MainActor [weak self] in
        await self?.refreshDatesAndOpenInitial()
      }
      return
    }
    let datesToReopen = streamDates.filter { slots[$0]?.open == true || slots[$0]?.load != nil }
    guard !datesToReopen.isEmpty else { return }
    for date in datesToReopen {
      slots[date]?.load?.cancel()
      slots[date]?.load = nil
      slots[date]?.open = false
      slots[date]?.failed = false
    }
    enqueueLoads(datesToReopen, prioritize: true)
  }

  private func reconcileWorkspaceAccess() {
    let wasAllowed = isPlaintext
    let allowed = E2EESessionStore.shared.allowsWorkspaceContent(workspaceId, mode: service.workspaceMode(workspaceId))
    if !allowed {
      guard wasAllowed else { return }
      isPlaintext = false
      dispose()
      rebuildStreamDates()
      onChange?(.structure)
    } else if !wasAllowed {
      start()
    }
  }
}
