import Foundation
import LodyCore
import UIKit

@MainActor
protocol TodayHostedController: AnyObject {
  func teardownForGateDisable()
}

/// Application-wide coordinator for Today entry points, deep links, add-to-Today, and immediate gate teardown.
@MainActor
final class TodayCoordinator {
  static let shared = TodayCoordinator()

  private var controllers: [WeakTodayHost] = []

  func register(_ controller: TodayHostedController) {
    controllers.removeAll { $0.value == nil || $0.value === controller }
    controllers.append(WeakTodayHost(controller))
  }

  func unregister(_ controller: TodayHostedController) {
    controllers.removeAll { $0.value == nil || $0.value === controller }
  }

  /// Immediately unmounts every open Today view stack and disposes all Today Loro stream subscriptions.
  func teardownAll() {
    DataRuntime.current?.todayCloseAll()
    let active = controllers.compactMap(\.value)
    controllers.removeAll()
    for controller in active {
      controller.teardownForGateDisable()
    }
  }

  func openStream(
    workspaceId: String,
    accountUserId: String,
    ownerUserId: String,
    anchorDate: String?,
    source: SessionSource = .live,
    service: TodayService = .live,
    from presenter: UIViewController?
  ) {
    guard LodyPreferences.todayFeatureEnabled || LodyUIVerify.enabled else { return }
    let store = TodayStore(
      workspaceId: workspaceId,
      accountUserId: accountUserId,
      ownerUserId: ownerUserId,
      anchorDate: anchorDate ?? TodayDateHelper.localToday(),
      source: source,
      service: service
    )
    let controller = TodayStreamController(store: store)
    if let presenter {
      LodyShell.shared.pushNative(controller, title: String(localized: "today.title", bundle: .lody), from: presenter)
    } else {
      LodyShell.shared.pushRootNative(controller, title: String(localized: "today.title", bundle: .lody))
    }
  }

  func openDeepLink(workspaceId: String, ownerUserId: String, date: String) {
    guard LodyPreferences.todayFeatureEnabled else { return }
    let state = SessionSource.live.state
    guard !state.userId.isEmpty else { return }
    if state.workspaceId != workspaceId {
      guard state.workspaces.contains(where: { $0.id == workspaceId }) else { return }
      CatalogSession.shared.selectWorkspace(workspaceId)
    }
    guard WorkspaceModePins.shared.mode(workspaceId) == .plaintext else {
      openStream(workspaceId: workspaceId, accountUserId: state.userId, ownerUserId: ownerUserId, anchorDate: date, from: nil)
      return
    }
    openStream(workspaceId: workspaceId, accountUserId: state.userId, ownerUserId: ownerUserId, anchorDate: date, from: nil)
  }

  func appendSessionToToday(
    sessionId: String,
    workspaceId: String,
    accountUserId: String,
    source: SessionSource = .live,
    service: TodayService = .live,
    from presenter: UIViewController?
  ) {
    guard LodyPreferences.todayFeatureEnabled else { return }
    guard service.workspaceMode(workspaceId) == .plaintext else {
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
      } catch {
        LodyToastOverlay.shared.show(message: String(localized: "today.toast.addFailed", bundle: .lody), kind: .error)
      }
    }
  }
}

private final class WeakTodayHost {
  weak var value: TodayHostedController?
  init(_ value: TodayHostedController) { self.value = value }
}

/// Manages Today pages, lazy loading/release, local snapshot caching, member switching, and live runtime updates.
@MainActor
final class TodayStore {
  let workspaceId: String
  let accountUserId: String
  let source: SessionSource
  let service: TodayService
  let storeGeneration: Int

  private(set) var ownerUserId: String
  private(set) var anchorDate: String
  private(set) var localToday: String
  private(set) var registeredDates: Set<String> = []
  private(set) var streamDates: [String] = []
  private(set) var pages: [String: TodayPageModel] = [:]
  private(set) var members: [String: WorkspaceMember] = [:]
  private(set) var isPlaintext: Bool
  private(set) var pinnedDates: Set<String> = []

  var onChange: (() -> Void)?
  var onFocusIntent: ((String, TodayFocusTarget) -> Void)?
  var onDayRollover: ((String) -> Void)?

  private var openDates: Set<String> = []
  private var loadingDates: Set<String> = []
  private var observers: [NSObjectProtocol] = []
  private var membersTask: Task<Void, Never>?
  private var initialLoadCount = 5
  private let maxRetainedPages = 12

  var isViewingOtherMember: Bool { ownerUserId != accountUserId }
  var isAnchoredAtToday: Bool { anchorDate == localToday }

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
    self.isPlaintext = service.workspaceMode(workspaceId) == .plaintext
    installObservers()
  }

  isolated deinit {
    membersTask?.cancel()
    observers.forEach(NotificationCenter.default.removeObserver)
  }

  func start() {
    isPlaintext = service.workspaceMode(workspaceId) == .plaintext
    guard isPlaintext else {
      onChange?()
      return
    }
    loadMembers()
    rebuildStreamDates()
    Task { @MainActor [weak self] in
      await self?.refreshDatesAndOpenInitial()
    }
  }

  func dispose() {
    membersTask?.cancel()
    for date in openDates {
      service.closePage(workspaceId, ownerUserId, date)
    }
    openDates.removeAll()
    loadingDates.removeAll()
  }

  func pinDate(_ date: String, pinned: Bool) {
    if pinned { pinnedDates.insert(date) }
    else { pinnedDates.remove(date) }
  }

  func switchOwner(to nextOwnerUserId: String) {
    guard nextOwnerUserId != ownerUserId else { return }
    for date in openDates {
      service.closePage(workspaceId, ownerUserId, date)
    }
    openDates.removeAll()
    loadingDates.removeAll()
    pages.removeAll()
    registeredDates.removeAll()
    ownerUserId = nextOwnerUserId
    anchorDate = TodayDateHelper.localToday()
    localToday = anchorDate
    rebuildStreamDates()
    onChange?()
    Task { @MainActor [weak self] in
      await self?.refreshDatesAndOpenInitial()
    }
  }

  func jumpToDate(_ date: String) {
    guard AppLink.validTodayDate(date) != nil else { return }
    anchorDate = date
    rebuildStreamDates()
    onChange?()
    Task { @MainActor [weak self] in
      await self?.ensureLoaded(dates: Array(self?.streamDates.prefix(3) ?? []))
    }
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
    guard isPlaintext, !openDates.contains(date), !loadingDates.contains(date) else { return }
    Task { @MainActor [weak self] in
      await self?.ensureLoaded(dates: [date])
    }
  }

  /// Lazily loads nearby dates around the visible date and releases distant dates (never releasing pinned dates).
  func updateVisibleWindow(visibleDates: Set<String>) {
    guard isPlaintext, !visibleDates.isEmpty else { return }
    let indices = visibleDates.compactMap { streamDates.firstIndex(of: $0) }
    guard let minIdx = indices.min(), let maxIdx = indices.max() else { return }
    let loadStart = max(0, minIdx - 1)
    let loadEnd = min(streamDates.count - 1, maxIdx + 3)
    if loadStart <= loadEnd {
      let toLoad = (loadStart...loadEnd).map { streamDates[$0] }.filter { !openDates.contains($0) && !loadingDates.contains($0) }
      if !toLoad.isEmpty {
        Task { @MainActor [weak self] in
          await self?.ensureLoaded(dates: toLoad)
        }
      }
    }
    if openDates.count > maxRetainedPages {
      let keepStart = max(0, minIdx - 4)
      let keepEnd = min(streamDates.count - 1, maxIdx + 6)
      let keepSet = Set((keepStart...keepEnd).map { streamDates[$0] })
      for date in openDates where date != anchorDate && !keepSet.contains(date) && !pinnedDates.contains(date) {
        service.closePage(workspaceId, ownerUserId, date)
        openDates.remove(date)
      }
    }
  }

  func runCommand(date: String, command: RuntimeContract.TodayCommand) async -> TodayPageModel? {
    guard isPlaintext else { return nil }
    if !openDates.contains(date) {
      await ensureLoaded(dates: [date])
    }
    do {
      let result = try await service.runCommand(workspaceId, ownerUserId, date, command)
      applyPageUpdate(result.page, notifyFocus: true)
      return result.page
    } catch {
      return nil
    }
  }

  func getSubtree(date: String, rootId: String) async -> TodaySubtreeModel? {
    guard isPlaintext else { return nil }
    if !openDates.contains(date) {
      await ensureLoaded(dates: [date])
    }
    return try? await service.getSubtree(workspaceId, ownerUserId, date, rootId)
  }

  func extract(date: String, ids: [String], includeAncestors: Bool = false) async -> TodayExtractOutput? {
    guard isPlaintext else { return nil }
    if !openDates.contains(date) {
      await ensureLoaded(dates: [date])
    }
    return try? await service.extract(workspaceId, ownerUserId, date, ids, includeAncestors)
  }

  private func refreshDatesAndOpenInitial() async {
    let targetOwner = ownerUserId
    let localDates = await service.listLocalDates(accountUserId, workspaceId, targetOwner)
    let remoteDates = (try? await service.listDates(workspaceId, targetOwner)) ?? []
    guard ownerUserId == targetOwner else { return }
    registeredDates = Set(localDates).union(remoteDates)
    rebuildStreamDates()
    onChange?()
    await ensureLoaded(dates: Array(streamDates.prefix(initialLoadCount)))
  }

  private func ensureLoaded(dates: [String]) async {
    let targetOwner = ownerUserId
    for date in dates {
      guard ownerUserId == targetOwner else { return }
      guard !openDates.contains(date), !loadingDates.contains(date) else { continue }
      loadingDates.insert(date)
      let cached = await service.readLocalSnapshot(accountUserId, workspaceId, targetOwner, date)
      do {
        let model = try await service.openPage(workspaceId, targetOwner, date, cached)
        loadingDates.remove(date)
        guard ownerUserId == targetOwner else {
          service.closePage(workspaceId, targetOwner, date)
          return
        }
        openDates.insert(date)
        applyPageUpdate(model, notifyFocus: false)
      } catch {
        loadingDates.remove(date)
      }
    }
  }

  private func applyPageUpdate(_ page: TodayPageModel, notifyFocus: Bool) {
    guard page.workspaceId == workspaceId, page.userId == ownerUserId else { return }
    let previousEmpty = pages[page.date]?.isEmpty
    pages[page.date] = page
    if !page.isEmpty {
      registeredDates.insert(page.date)
    }
    if let snapshot = page.snapshotBase64, !snapshot.isEmpty {
      service.writeLocalSnapshot(snapshot, accountUserId, workspaceId, ownerUserId, page.date, storeGeneration)
    }
    if previousEmpty != page.isEmpty {
      rebuildStreamDates()
    }
    onChange?()
    if notifyFocus, let intent = page.focusIntent {
      onFocusIntent?(page.date, intent)
    }
  }

  /// Builds the vertical date stream: anchorDate on top, followed by earlier non-empty registered dates.
  /// Future dates never enter the automatic stream unless explicitly jumped to as anchorDate.
  private func rebuildStreamDates() {
    var result: [String] = [anchorDate]
    let candidates = registeredDates
      .filter { $0 < anchorDate }
      .sorted(by: >)
    for date in candidates {
      // Skip registered dates that have been loaded and found to be empty (spec: don't show emptied dates, don't delete doc).
      if let page = pages[date], page.isEmpty, page.syncState == .live {
        continue
      }
      result.append(date)
    }
    streamDates = result
  }

  private func loadMembers() {
    membersTask?.cancel()
    guard source === SessionSource.live, !LodyUIVerify.enabled else { return }
    membersTask = Task { @MainActor [weak self] in
      guard let self else { return }
      await WorkspaceMembers.load(userId: self.accountUserId, workspaceId: self.workspaceId) { [weak self] loaded in
        guard let self else { return }
        self.members = loaded
        self.onChange?()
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
        self.registeredDates.formUnion(payload.dates)
        self.rebuildStreamDates()
        self.onChange?()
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
          self.onChange?()
          self.onDayRollover?(nextToday)
          self.ensureDateLoaded(nextToday)
        }
      }
    })
    observers.append(NotificationCenter.default.addObserver(forName: .lodyWorkspaceEncryptionObserved, object: nil, queue: .main) { [weak self] note in
      let observedWorkspaceId = note.object as? String
      MainActor.assumeIsolated {
        guard let self, observedWorkspaceId == self.workspaceId else { return }
        self.isPlaintext = false
        self.dispose()
        self.onChange?()
      }
    })
    for name in source.changes {
      observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.onChange?() }
      })
    }
  }
}
