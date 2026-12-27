import Foundation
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

  struct Context {
    let scope: Scope
    let name: String
    let locale: String
    let ready: Bool
    let list: SessionListState
    let usage: [String: AgentUsage]

    init?(account: String?, mode: WorkspaceContentMode, runtimeUser: String, runtimeWorkspace: String?,
          runtimeOwner: String, generation: Int, synced: Bool, list: SessionListState, usage: [String: AgentUsage]) {
      guard let account, !account.isEmpty, mode == .plaintext, !runtimeOwner.isEmpty,
            list.userId == account, runtimeUser == account, let workspace = list.workspace,
            !workspace.id.isEmpty, runtimeWorkspace == workspace.id else { return nil }
      scope = Scope(owner: .init(userId: account, workspaceId: workspace.id),
                    generation: generation, runtimeOwner: runtimeOwner)
      let name = HomeWidgetProjection.text(workspace.name, limit: 80)
      self.name = name.isEmpty ? "Lody" : name
      locale = Bundle.lody.preferredLocalizations.first ?? "en"
      ready = synced && list.connected && !list.loading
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
        synced: CatalogSession.shared.hasLiveCatalog, list: list, usage: settings.agentUsage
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
      _ = try await ProviderDetailService.cloud.operation(request)
    }, confirmQuery: { target in
      // The Rust catalog can advertise display support without a query flag.
      // Consult the same native projection as the provider page in that case.
      let detail = try await ProviderDetailService.cloud.detail(target)
      return detail.machineId == target.machineId && detail.id == target.id
        && detail.supportsRateLimitsRefresh == true
        && !detail.unavailableActions.contains { $0.action == "rate-limits-refresh" }
    }, now: Date.init)
  }

  init(read: @escaping () -> Context?, write: @escaping (HomeWidgetStore.Update) -> Void,
       fetchUsage: @escaping @MainActor (HomeWidgetOwner) async throws -> Data?,
       refreshLimits: @escaping @MainActor (HomeWidgetOwner, HomeWidgetProjection.RefreshTarget) async throws -> Void,
       confirmQuery: @escaping @MainActor (ProviderTarget) async throws -> Bool = { _ in false },
       now: @escaping () -> Date) {
    self.read = read
    self.write = write
    self.fetchUsage = fetchUsage
    self.refreshLimits = refreshLimits
    self.confirmQuery = confirmQuery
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
    pending?.cancel()
    pending = nil
    usageTask?.cancel()
    usageTask = nil
    cancelQuotaRequests()
  }

  private func cancelQuotaRequests() {
    for task in quotaRequests.values { task.cancel() }
    quotaRequests.removeAll()
    requested.removeAll()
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
    if force { requested.removeAll() }
    if installed.contains(.tokens), changed || force { updateUsage(context.scope) }
    guard !installed.isDisjoint(with: [.conversations, .limits]) else { return }
    guard context.ready else { cancelQuotaRequests(); return }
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

  private func publishCatalog(_ context: Context, requestUpdates: Bool) {
    guard let installed else { return }
    let date = now()
    if installed.contains(.conversations) {
      let items = HomeWidgetProjection.conversations(context.list, usage: context.usage)
      write(.publish(context.snapshot(.conversations(items), at: date)))
    }
    guard installed.contains(.limits) else { return }
    let limits = HomeWidgetProjection.limits(context.list, usage: context.usage)
    let awaitingMachines = context.list.catalog.pendingMachineCatalogs?.contains {
      context.list.catalog.machineOwners[$0] == context.scope.owner.userId
    } == true
    if !limits.providers.isEmpty || !awaitingMachines {
      write(.publish(context.snapshot(.limits(limits.providers), at: date)))
    }
    guard requestUpdates else { return }
    // Re-arm on reconnect, foreground or the next refresh interval. Streaming
    // catalog edits must not trigger a request loop, even when a computer fails.
    requested.formIntersection(limits.targets)
    for target in quotaRequests.keys where !limits.targets.contains(target) {
      quotaRequests.removeValue(forKey: target)?.cancel()
    }
    for target in limits.targets where requested.insert(target).inserted && quotaRequests[target] == nil {
      let expected = context.scope
      quotaRequests[target] = Task { [weak self, refreshLimits, confirmQuery] in
        defer { if !Task.isCancelled { self?.quotaRequests[target] = nil } }
        guard self?.canRefresh(target, in: expected) == true else { return }
        do {
          if target.needsConfirmation {
            let profile = ProviderTarget(workspaceId: expected.owner.workspaceId, machineId: target.machine, id: target.config)
            guard try await confirmQuery(profile), self?.canRefresh(target, in: expected) == true else { return }
          }
          try await refreshLimits(expected.owner, target)
        } catch {
          if !Task.isCancelled { DiagnosticsStore.shared.record("widget", "limits_unavailable") }
        }
      }
    }
  }

  private func canRefresh(_ target: HomeWidgetProjection.RefreshTarget, in expected: Scope) -> Bool {
    guard !Task.isCancelled, active, let latest = read(), latest.scope == expected, latest.ready else { return false }
    return HomeWidgetProjection.limits(latest.list, usage: latest.usage).targets.contains(target)
  }
}
