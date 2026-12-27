import Foundation
import LodyCore
import WidgetKit

/// App-owned publication is independent of push permissions and Live Activities.
/// Configured widgets alone cause foreground cloud or computer requests.
@MainActor
final class HomeWidgetCoordinator {
  struct Scope: Equatable {
    let owner: HomeWidgetOwner
    let generation: Int
    let runtimeOwner: String
  }

  struct Catalog: Equatable {
    let cycle: Int
    let revision: Int
    let rustBaselineAt: Date?
  }

  enum Source: Hashable {
    case meta
    case machine(String)
  }

  struct Context {
    let scope: Scope
    let name: String
    let locale: String
    let catalog: Catalog?
    let live: HomeWidgetProjection.LiveSessions
    var ready: Bool { catalog != nil }
    let list: SessionListState
    let usage: [String: AgentUsage]

    init?(account: String?, mode: WorkspaceContentMode, runtimeUser: String, runtimeWorkspace: String?,
          runtimeOwner: String, generation: Int, catalog: Catalog?, list: SessionListState, usage: [String: AgentUsage],
          live: HomeWidgetProjection.LiveSessions = [:]) {
      guard let account, !account.isEmpty, mode == .plaintext, !runtimeOwner.isEmpty,
            list.userId == account, runtimeUser == account, let workspace = list.workspace,
            !workspace.id.isEmpty, runtimeWorkspace == workspace.id else { return nil }
      scope = Scope(owner: .init(userId: account, workspaceId: workspace.id),
                    generation: generation, runtimeOwner: runtimeOwner)
      let name = HomeWidgetProjection.text(workspace.name, limit: 80)
      self.name = name.isEmpty ? "Lody" : name
      locale = Bundle.lody.preferredLocalizations.first ?? "en"
      self.catalog = list.connected && !list.loading ? catalog : nil
      self.live = live
      self.list = list
      self.usage = usage
    }

    func snapshot(_ content: HomeWidgetSnapshot.Content, at now: Date) -> HomeWidgetSnapshot {
      HomeWidgetSnapshot(owner: scope.owner, workspaceName: name, locale: locale, updatedAt: now, content: content)
    }
  }

  private static let queue = DispatchQueue(label: "ai.lody.home-widgets", qos: .utility)
  private let read: () -> Context?
  private let write: (HomeWidgetStore.Update) -> Void
  private let fetchUsage: @MainActor (HomeWidgetOwner) async throws -> Data?
  private let confirmQuery: @MainActor (ProviderTarget) async throws -> Bool
  private let refreshLimits: @MainActor (HomeWidgetOwner, HomeWidgetProjection.RefreshTarget) async throws -> Void
  private let now: () -> Date
  typealias Verify = @MainActor (Scope, Catalog, Source, Bool) async throws -> Bool
  typealias Presence = @MainActor (Scope, String) async throws -> RuntimeContract.SessionLiveStatusResult
  private let verify: Verify
  private let rustStatus: Presence
  private var cycle: Int?
  private var checked: [Source: Date] = [:]
  private(set) var checks: [Source: Task<Void, Never>] = [:]
  private var retry: Task<Void, Never>?
  private var blocked = Set<Source>()
  private var rustLive: HomeWidgetProjection.LiveSessions = [:]
  private(set) var presenceTask: Task<Void, Never>?
  private var presenceCandidates: [String] = []
  private var presenceBaseline: Date?
  private var sampledAt: Date?
  private var presenceTimer: Task<Void, Never>?

  private var scope: Scope?
  private var bound = false
  private var active = false
  private var configurationEpoch = 0
  // Unknown configuration is not a removal. Keep matching snapshots on a
  // WidgetKit discovery error, without starting new work for unknown kinds.
  private var installed: Set<HomeWidgetKind>?
  private var pending: Task<Void, Never>?
  private var heartbeat: Task<Void, Never>?
  private(set) var usageTask: Task<Void, Never>?
  private var requested = Set<HomeWidgetProjection.RefreshTarget>()
  private var rustRefreshes: [HomeWidgetProjection.RefreshTarget: Date] = [:]
  private(set) var quotaRequests: [HomeWidgetProjection.RefreshTarget: Task<Void, Never>] = [:]

  convenience init() {
    self.init(read: {
      let auth = AuthSession.shared.snapshot
      guard auth.localReady, !auth.busy, let runtime = DataRuntime.current else { return nil }
      let list = SessionPublished.state()
      let settings = CatalogSession.published.settings
      guard settings.workspace.userId == list.userId, settings.workspace.workspaceId == list.workspaceId else { return nil }
      return Context(
        account: auth.account?.user.id, mode: list.workspace?.resolvedMode ?? .unknown,
        runtimeUser: runtime.userId, runtimeWorkspace: runtime.workspace,
        runtimeOwner: runtime.owner, generation: runtime.generation,
        catalog: CatalogSession.shared.widgetCatalog, list: list, usage: settings.agentUsage, live: runtime.widgetPresence
      )
    }, write: { update in
      // Scope changes, writes and clears share a FIFO, including sign-out.
      Self.queue.async {
        guard let store = HomeWidgetStore() else { return }
        for kind in store.apply(update) { WidgetCenter.shared.reloadTimelines(ofKind: kind.rawValue) }
      }
    }, fetchUsage: { try await AuthSession.shared.hourlyWidgetUsage($0) }, refreshLimits: { owner, target in
      let request = ProviderOperationRequest(workspaceId: owner.workspaceId, machineId: target.machine,
                                             id: target.config, action: "rate-limits-refresh", cliType: nil, agentType: nil)
      let result = try await ProviderDetailService.cloud.operation(request)
      guard result.action == request.action, result.success else { throw DataRuntime.notReady }
    }, confirmQuery: { target in
      // The Rust catalog can advertise display support without a query flag.
      // Consult the same native projection as the provider page in that case.
      let detail = try await ProviderDetailService.cloud.detail(target)
      return detail.machineId == target.machineId && detail.id == target.id
        && detail.supportsRateLimitsRefresh == true
        && !detail.unavailableActions.contains { $0.action == "rate-limits-refresh" }
    }, verify: { scope, catalog, source, conversations in
      let runtime = try DataRuntime.requireCurrent(workspace: scope.owner.workspaceId, user: scope.owner.userId)
      guard runtime.owner == scope.runtimeOwner, runtime.generation == scope.generation,
            runtime.widgetCatalog?.cycle == catalog.cycle else { return false }
      if runtime.backendKind == .rust {
        // The SDK's requestCatalog pulls the workspace and publishes a new
        // reset baseline. Only that decoded baseline can advance its date.
        guard !runtime.pullingCatalog else { return false }
        _ = try await runtime.perform(RuntimeContract.Calls.RequestCatalog.self, .init())
        return false
      }
      var machine: String?
      if case .machine(let id) = source { machine = id }
      return try await runtime.perform(RuntimeContract.Calls.WidgetCatalog.self,
        .init(workspaceId: scope.owner.workspaceId, revision: catalog.revision,
              machineId: machine, conversations: conversations)).confirmed
    }, rustStatus: { scope, id in
      let runtime = try DataRuntime.requireCurrent(workspace: scope.owner.workspaceId, user: scope.owner.userId)
      guard runtime.owner == scope.runtimeOwner, runtime.generation == scope.generation,
            runtime.backendKind == .rust else { throw DataRuntime.notReady }
      // The pinned SDK can consult the owning computer for a missing status.
      // The WebView instead uses its existing presence subscription.
      return try await runtime.perform(RuntimeContract.Calls.SessionLiveStatus.self,
        .init(workspaceId: scope.owner.workspaceId, sessionId: id), timeout: 2)
    }, now: Date.init)
  }

  init(read: @escaping () -> Context?, write: @escaping (HomeWidgetStore.Update) -> Void,
       fetchUsage: @escaping @MainActor (HomeWidgetOwner) async throws -> Data?,
       refreshLimits: @escaping @MainActor (HomeWidgetOwner, HomeWidgetProjection.RefreshTarget) async throws -> Void,
       confirmQuery: @escaping @MainActor (ProviderTarget) async throws -> Bool = { _ in false },
       verify: @escaping Verify = { _, _, _, _ in false },
       rustStatus: @escaping Presence = { _, _ in throw DataRuntime.notReady },
       now: @escaping () -> Date) {
    self.read = read
    self.write = write
    self.fetchUsage = fetchUsage
    self.refreshLimits = refreshLimits
    self.confirmQuery = confirmQuery
    self.verify = verify
    self.rustStatus = rustStatus
    self.now = now
  }

  func redrawMark() {
    for kind in installed ?? [] { WidgetCenter.shared.reloadTimelines(ofKind: kind.rawValue) }
  }

  func activate() {
    configurationEpoch += 1
    let epoch = configurationEpoch
    WidgetCenter.shared.getCurrentConfigurations { [weak self] result in
      let kinds = try? result.get().compactMap { HomeWidgetKind(rawValue: $0.kind) }
      Task { @MainActor in
        guard let self, self.configurationEpoch == epoch else { return }
        self.activate(installed: kinds.map(Set.init))
      }
    }
  }

  func activate(installed kinds: Set<HomeWidgetKind>?) {
    cancelRequests()
    heartbeat?.cancel()
    active = true
    if let kinds {
      installed = kinds
      if kinds.isEmpty { invalidate(); return }
      for kind in HomeWidgetKind.allCases where !kinds.contains(kind) { write(.clear(kind)) }
    }
    reconcile(force: true)
    guard installed != nil else { return }
    heartbeat = Task { [weak self] in
      while !Task.isCancelled {
        do { try await Task.sleep(for: .seconds(300)) } catch { return }
        guard let self else { return }
        self.reconcile(force: true)
      }
    }
  }

  func background() {
    configurationEpoch += 1
    if pending != nil, let context = read(), context.scope == scope, context.ready {
      publishCatalog(context, requestUpdates: false)
    }
    active = false
    heartbeat?.cancel()
    heartbeat = nil
    cancelRequests()
  }

  func invalidate() {
    cancelRequests()
    if scope != nil || !bound { write(.bind(nil)) }
    bound = true
    scope = nil
  }

  private func cancelRequests() {
    usageTask?.cancel()
    usageTask = nil
    cancelCatalog()
  }

  private func cancelCatalog() {
    pending?.cancel()
    pending = nil
    for task in checks.values { task.cancel() }
    checks.removeAll()
    checked.removeAll()
    blocked.removeAll()
    retry?.cancel()
    retry = nil
    cycle = nil
    presenceTask?.cancel()
    presenceTask = nil
    presenceTimer?.cancel()
    presenceTimer = nil
    presenceBaseline = nil
    sampledAt = nil
    presenceCandidates.removeAll()
    rustLive.removeAll()
    cancelQuotaRequests()
  }

  private func cancelQuotaRequests() {
    for task in quotaRequests.values { task.cancel() }
    quotaRequests.removeAll()
    requested.removeAll()
    rustRefreshes.removeAll()
  }

  func reconcile(force: Bool = false) {
    guard installed?.isEmpty != true else { return }
    guard let context = read() else { invalidate(); return }
    let changed = context.scope != scope
    if changed {
      cancelRequests()
      scope = context.scope
      bound = true
      write(.bind(context.scope.owner))
    }
    guard active, let installed else { return }
    if force {
      requested.removeAll()
      blocked.removeAll()
    }
    if installed.contains(.tokens), changed || force { updateUsage(context.scope) }
    guard !installed.isDisjoint(with: [.conversations, .limits]) else { return }
    guard let catalog = context.catalog else { cancelCatalog(); return }
    if cycle != catalog.cycle {
      cancelCatalog()
      cycle = catalog.cycle
    }
    if changed || force {
      pending?.cancel()
      pending = nil
      publishCatalog(context, requestUpdates: true)
    } else if pending == nil {
      // Anchor the batch to its first change so streaming cannot starve it.
      pending = Task { [weak self] in
        do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
        guard let self else { return }
        self.pending = nil
        guard let latest = self.read(), latest.scope == self.scope, latest.ready else { return }
        self.publishCatalog(latest, requestUpdates: true)
      }
    }
  }

  private func updateUsage(_ expected: Scope) {
    guard usageTask == nil else { return }
    usageTask = Task { [weak self, fetchUsage] in
      defer { if !Task.isCancelled { self?.usageTask = nil } }
      guard !Task.isCancelled, self?.read()?.scope == expected else { return }
      do {
        let data = try await fetchUsage(expected.owner)
        guard !Task.isCancelled, let self, let context = self.read(), context.scope == expected else { return }
        let date = self.now()
        guard let data, let usage = WorkspaceUsage.widgetUsage(data, workspace: expected.owner.workspaceId, now: date) else {
          self.write(.clear(.tokens))
          return
        }
        self.write(.publish(context.snapshot(.tokens(usage), at: date)))
      } catch {
        // Transient errors keep the old server expiry. The next foreground or
        // heartbeat can retry without waiting for another catalog revision.
        if !Task.isCancelled { DiagnosticsStore.shared.record("widget", "usage_unavailable") }
      }
    }
  }

  // A local update can change the displayed rows but must never refresh their
  // expiry. Each relevant stream gets its own clock, retry and cancellation.
  private func confirmation(_ source: Source, _ context: Context, request: Bool) -> Date? {
    guard let catalog = context.catalog, catalog.cycle == cycle else { return nil }
    let date = now()
    if let last = catalog.rustBaselineAt ?? checked[source],
       (0..<300).contains(date.timeIntervalSince(last)) { return last }
    guard request, checks[source] == nil, !blocked.contains(source) else { return nil }
    let expected = context.scope
    let conversations = installed?.contains(.conversations) == true
    checks[source] = Task { [weak self, verify] in
      guard !Task.isCancelled else { return }
      let confirmed = try? await verify(expected, catalog, source, conversations)
      guard !Task.isCancelled, let self else { return }
      self.checks[source] = nil
      guard self.active, let latest = self.read(), latest.scope == expected,
            latest.catalog?.cycle == catalog.cycle, self.cycle == catalog.cycle else { return }
      if confirmed == true {
        self.checked[source] = date
        self.publishCatalog(latest, requestUpdates: true)
      } else if catalog.rustBaselineAt == nil || latest.catalog?.revision == catalog.revision {
        self.retryConfirmation(source)
      }
    }
    return nil
  }

  private func retryConfirmation(_ source: Source) {
    blocked.insert(source)
    guard retry == nil else { return }
    // One retry timer regardless of the number of computers. A persistent
    // failure does not start a fresh request on every catalog publication.
    retry = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(30)) } catch { return }
      guard let self, !Task.isCancelled else { return }
      self.retry = nil
      self.blocked.removeAll()
      self.reconcile()
    }
  }

  private func publishCatalog(_ context: Context, requestUpdates: Bool) {
    guard let installed, let catalog = context.catalog,
          let date = confirmation(.meta, context, request: requestUpdates) else { return }
    if installed.contains(.conversations) {
      if requestUpdates, catalog.rustBaselineAt != nil { sampleRustPresence(context, catalog: catalog) }
      let live = catalog.rustBaselineAt == nil ? context.live : rustLive
      let items = HomeWidgetProjection.conversations(context.list, usage: context.usage, live: live, now: now())
      write(.publish(context.snapshot(.conversations(items), at: date)))
    }
    guard installed.contains(.limits) else { return }
    let limits = HomeWidgetProjection.limits(context.list, usage: context.usage)
    let awaitingMachines = context.list.catalog.pendingMachineCatalogs?.contains {
      context.list.catalog.machineOwners[$0] == context.scope.owner.userId
    } == true
    // A refreshable profile can be missing from the display selection when
    // its computer has never reported a quota. Check both sets independently.
    let machines = Set((limits.origins + limits.targets).map(\.machine))
    let sources = Set(machines.map(Source.machine))
    for key in checks.keys where key != .meta && !sources.contains(key) {
      checks.removeValue(forKey: key)?.cancel()
    }
    checked = checked.filter { $0.key == .meta || sources.contains($0.key) }
    blocked = blocked.filter { $0 == .meta || sources.contains($0) }
    var dates: [String: Date] = [:]
    for machine in machines {
      dates[machine] = confirmation(.machine(machine), context, request: requestUpdates)
    }
    // requestCatalog only guarantees the Meta and workspace pulls in the
    // pinned Rust SDK. Machine pulls are best effort. A reset cannot by itself
    // renew any profile, even when a different profile on that computer succeeds.
    rustRefreshes = rustRefreshes.filter { limits.origins.contains($0.key) || limits.targets.contains($0.key) }
    var oldest = date
    var providers: [WidgetProvider] = []
    for (provider, origin) in zip(limits.providers, limits.origins) {
      let confirmedAt = catalog.rustBaselineAt == nil ? dates[origin.machine] : rustRefreshes[origin]
      guard let confirmedAt, (0..<300).contains(now().timeIntervalSince(confirmedAt)) else { continue }
      providers.append(provider)
      oldest = min(oldest, confirmedAt)
    }
    if !providers.isEmpty || (limits.providers.isEmpty && !awaitingMachines) {
      write(.publish(context.snapshot(.limits(providers), at: oldest)))
    }
    guard requestUpdates else { return }
    // Re-arm on reconnect, foreground or the next refresh interval. Streaming
    // catalog edits must not trigger a request loop, even when a computer fails.
    requested.formIntersection(limits.targets)
    for target in quotaRequests.keys where !limits.targets.contains(target) {
      quotaRequests.removeValue(forKey: target)?.cancel()
    }
    for target in limits.targets where dates[target.machine] != nil && requested.insert(target).inserted && quotaRequests[target] == nil {
      let expected = context.scope
      quotaRequests[target] = Task { [weak self, refreshLimits, confirmQuery] in
        defer { if !Task.isCancelled { self?.quotaRequests[target] = nil } }
        guard self?.canRefresh(target, in: expected) == true else { return }
        do {
          if target.needsConfirmation {
            let profile = ProviderTarget(workspaceId: expected.owner.workspaceId, machineId: target.machine, id: target.config)
            guard try await confirmQuery(profile), self?.canRefresh(target, in: expected) == true else { return }
          }
          guard let started = self?.now() else { return }
          try await refreshLimits(expected.owner, target)
          guard catalog.rustBaselineAt != nil, let self, self.canRefresh(target, in: expected),
                let latest = self.read(), latest.catalog?.cycle == catalog.cycle else { return }
          self.rustRefreshes[target] = started
          self.publishCatalog(latest, requestUpdates: false)
        } catch {
          if !Task.isCancelled { DiagnosticsStore.shared.record("widget", "limits_unavailable") }
        }
      }
    }
  }

  private static func rustCandidate(_ row: SessionItem, in list: SessionListState) -> Bool {
    !row.archived && row.userId == list.userId && (row.awaitingUserSince ?? 0) <= 0
      && list.catalog.machineOwners[row.machineId] == list.userId && list.presence.status(of: row.machineId) == "online"
      && (SessionState(row) == .live || SessionState(row) == .attention)
  }

  // Limit SDK lookups to the display budget. Only positive presence readings
  // merit a recheck before expiry. A stale durable row cannot poll the daemon.
  private func sampleRustPresence(_ context: Context, catalog: Catalog) {
    let list = context.list
    let rows = list.catalog.sessions
    let positions = list.catalog.preparedIndex.value?.activityPositions ?? IndexSet(integersIn: rows.indices)
    var candidates = positions.compactMap { i -> SessionItem? in
      let row = rows[i]
      return Self.rustCandidate(row, in: list) ? row : nil
    }
    candidates.sort { a, b in
      if a.activityAt == b.activityAt { return a.id < b.id }
      return a.activityAt > b.activityAt
    }
    let ids = candidates.prefix(3).map(\.id)
    let date = now()
    let changed = ids != presenceCandidates || catalog.rustBaselineAt != presenceBaseline
    if !changed, let sampledAt, (0..<20).contains(date.timeIntervalSince(sampledAt)) { return }
    let pending = changed ? ids : ids.filter { rustLive[$0] != nil }
    presenceTask?.cancel()
    presenceTimer?.cancel()
    presenceTimer = nil
    presenceCandidates = ids
    presenceBaseline = catalog.rustBaselineAt
    sampledAt = date
    rustLive = rustLive.filter { ids.contains($0.key) }
    guard !pending.isEmpty else { return }
    let expected = context.scope
    presenceTask = Task { [weak self, rustStatus] in
      var live: HomeWidgetProjection.LiveSessions = [:]
      for id in pending {
        guard !Task.isCancelled, let latest = self?.read(), latest.scope == expected,
              latest.catalog?.cycle == catalog.cycle else { return }
        guard let row = latest.list.catalog.session(id), Self.rustCandidate(row, in: latest.list) else { continue }
        if let result = try? await rustStatus(expected, id), result.sessionId == id,
           result.state == .busy, result.source == .presence, let detail = result.detail {
          live[id] = .init(sessionId: id, waiting: detail == .waiting,
                           expiresAt: date.addingTimeInterval(30).timeIntervalSince1970 * 1000)
        }
      }
      guard !Task.isCancelled, let self, self.active,
            let latest = self.read(), latest.scope == expected, latest.catalog?.cycle == catalog.cycle else { return }
      self.rustLive = live
      self.publishCatalog(latest, requestUpdates: false)
      guard !live.isEmpty else { return }
      self.presenceTimer = Task { [weak self] in
        do { try await Task.sleep(for: .seconds(20)) } catch { return }
        guard !Task.isCancelled, let self, self.active, self.scope == expected, self.cycle == catalog.cycle else { return }
        self.sampledAt = nil
        self.reconcile()
      }
    }
  }

  private func canRefresh(_ target: HomeWidgetProjection.RefreshTarget, in expected: Scope) -> Bool {
    guard !Task.isCancelled, active, let latest = read(), latest.scope == expected,
          confirmation(.meta, latest, request: false) != nil,
          confirmation(.machine(target.machine), latest, request: false) != nil else { return false }
    return HomeWidgetProjection.limits(latest.list, usage: latest.usage).targets.contains(target)
  }
}
