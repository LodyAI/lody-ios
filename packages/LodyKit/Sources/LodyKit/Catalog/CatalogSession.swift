import Foundation
import LodyCore
#if canImport(UIKit)
import UIKit
#endif

@MainActor
final class CatalogSession {
  static let shared = CatalogSession()
  nonisolated static let published = CatalogPublished()

  private final class Watch {
    let owner: String
    let key: String
    let workspaceId: String
    let mode: WorkspaceContentMode
    let generation: Int
    var received = false
    var confirmedGeneration: Int?
    var saveErrorShown = false
    var state = "syncing"
    var machines = 0
    var syncedAt: Int?
    var persistedOnce = false
    var readLocal = false
    var pendingRows: CatalogRows<CatalogRow>?
    var persistTask: Task<Void, Never>?

    func cancelPersist() {
      persistTask?.cancel()
      persistTask = nil
      pendingRows = nil
    }

    init(owner: String, key: String, workspaceId: String, mode: WorkspaceContentMode, generation: Int) {
      self.owner = owner
      self.key = key
      self.workspaceId = workspaceId
      self.mode = mode
      self.generation = generation
    }
  }

  private struct Trigger: Equatable {
    let userId: String
    let key: String
    let refresh: Int
    let localReady: Bool
    let mode: WorkspaceContentMode
  }

  private weak var runtime: DataRuntime?
  private var observer: NSObjectProtocol?
  private var modeObserver: NSObjectProtocol?
  private var e2eeObserver: NSObjectProtocol?
  private var closeObserver: NSObjectProtocol?
  private var lifecycleObservers: [NSObjectProtocol] = []
  private var choice = (user: "", workspace: "")
  private var trigger: Trigger?
  private var refreshes = 0
  private var owners = 0
  private var watch: Watch?
  private var snapshot = CatalogSnapshot()
  private var raw: @Sendable () -> String = { "null" }
  private var sessionRaw: (@Sendable (String) -> String?)?
  private var sessionWatermarks: [String: CatalogSessionWatermarks] = [:]
  private var settingsCatalog = SettingsCatalog()
  private var agentUsage: [String: AgentUsage] = [:]

  func attach(_ runtime: DataRuntime) {
    if self.runtime !== runtime {
      self.runtime?.onCatalogUpdate = nil
      self.runtime?.onMachinePresence = nil
      self.runtime = runtime
      runtime.onCatalogUpdate = { [weak self] owner, phase, update in
        self?.receive(owner: owner, phase: phase, update: update)
      }
      runtime.onMachinePresence = { [weak self] owner, presence in
        self?.receive(owner: owner, presence: presence)
      }
      trigger = nil
    }
    if observer == nil {
      observer = NotificationCenter.default.addObserver(forName: .lodyAuthDidChange, object: nil, queue: nil) { _ in
        MainActor.assumeIsolated { CatalogSession.shared.reconcile() }
      }
    }
    if modeObserver == nil {
      modeObserver = NotificationCenter.default.addObserver(forName: .lodyWorkspaceEncryptionObserved, object: nil, queue: .main) { _ in
        MainActor.assumeIsolated { CatalogSession.shared.reconcile() }
      }
    }
    if e2eeObserver == nil {
      e2eeObserver = NotificationCenter.default.addObserver(forName: .lodyE2EESessionStoreDidChange, object: nil, queue: .main) { _ in
        MainActor.assumeIsolated { CatalogSession.shared.readLocalIfAllowed() }
      }
    }
    if closeObserver == nil {
      closeObserver = NotificationCenter.default.addObserver(forName: .lodyE2EEWorkspaceDidClose, object: nil, queue: .main) { note in
        guard let id = note.userInfo?["workspaceId"] as? String else { return }
        MainActor.assumeIsolated { CatalogSession.shared.closeContent(id) }
      }
    }
    #if canImport(UIKit)
    if lifecycleObservers.isEmpty {
      lifecycleObservers = [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification].map { name in
        NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
          MainActor.assumeIsolated { CatalogSession.shared.flushPendingPersist() }
        }
      }
    }
    #endif
    reconcile()
  }

  func selectWorkspace(_ id: String) {
    guard let account = AuthSession.shared.catalogScope.account else { return }
    let switching = snapshot.workspaceId != id && choice.workspace != id
    if switching {
      LodyToastOverlay.shared.dismiss()
    }
    if let selected = account.workspaces.first(where: { $0.id == id }), selected.resolvedMode == .unknown {
      Task { await AuthSession.shared.refreshWorkspaceModes() }
    }
    choice = (account.user.id, id)
    let key = "workspace:\(account.user.id)"
    let generation = LocalStore.shared.generation
    let value = (try? JSONSerialization.data(withJSONObject: id, options: [.fragmentsAllowed, .withoutEscapingSlashes]))
      .map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
    LocalStore.queue.async {
      do { try LocalStore.shared.write(key, value, generation: generation) } catch {
        DispatchQueue.main.async {
          MainActor.assumeIsolated { CatalogSession.shared.toast("catalog.toast.workspaceSaveFailed") }
        }
      }
    }
    reconcile()
  }

  /// Disk restores and a live transport without a confirmed catalog must
  /// never move a Home Screen snapshot's expiry forward.
  var hasLiveCatalog: Bool {
    guard let watch, let runtime, watch.owner == runtime.owner,
          watch.confirmedGeneration == runtime.generation else { return false }
    return snapshot.connected && !snapshot.loading && snapshot.connection.state == "live"
  }

  func refresh() {
    refreshes += 1
    reconcile()
  }

  private func reconcile() {
    guard let runtime else { return }
    let scope = AuthSession.shared.catalogScope
    let account = scope.account
    let userId = account?.user.id ?? ""
    let workspaceId = !userId.isEmpty && choice.user == userId ? choice.workspace : scope.initialWorkspace
    let selected = account?.workspaces.first { $0.id == workspaceId } ?? account?.workspaces.first
    let key = selected.map { "catalog:\(userId):\($0.id)" } ?? ""
    let next = Trigger(userId: userId, key: key, refresh: refreshes, localReady: scope.localReady, mode: selected?.resolvedMode ?? .unknown)
    guard trigger != next else { return }
    trigger = next
    let previous = watch
    watch = nil
    previous?.cancelPersist()
    if let previous { runtime.stop(owner: previous.owner) }
    snapshot.userId = userId
    snapshot.workspaceId = selected?.id ?? ""
    snapshot.presence = CatalogPresence(workspaceId: selected?.id ?? "")
    guard let account, let selected else {
      setCatalog("null", watermarks: [:])
      snapshot.key = ""
      snapshot.loading = false
      snapshot.connected = false
      snapshot.syncedAt = nil
      if scope.localReady { snapshot.connection = CatalogConnection(state: "offline", machines: 0) }
      publish()
      return
    }
    let resolvedMode = selected.resolvedMode
    guard resolvedMode == .plaintext || resolvedMode == .e2ee else {
      setCatalog("null", watermarks: [:])
      snapshot.key = key
      snapshot.loading = false
      snapshot.connected = false
      snapshot.syncedAt = nil
      snapshot.connection = CatalogConnection(state: "offline", machines: 0)
      publish()
      return
    }
    let allowsPlaintextCache = resolvedMode == .plaintext && WorkspaceModePins.shared.allowsPlaintextOnlyFeature(selected.id)
    let allowsCache = Self.allowsCache(selected.id, mode: resolvedMode)
    owners += 1
    let watch = Watch(owner: "catalog-\(owners)", key: key, workspaceId: selected.id, mode: resolvedMode, generation: LocalStore.shared.generation)
    self.watch = watch
    let seed = allowsPlaintextCache && selected.id == scope.initialWorkspace ? scope.initialCatalogDigest : nil
    watch.syncedAt = seed?.syncedAt
    watch.machines = seed?.catalog.machineIds.count ?? 0
    runtime.knownRepos = seed?.catalog.repos ?? [:]
    if snapshot.key != key || !allowsCache {
      let initialRaw = seed == nil ? "null" : (scope.initialCatalog ?? "null")
      setCatalog(
        initialRaw,
        watermarks: seed?.catalog.sessionWatermarks ?? [:],
        settingsCatalog: seed?.settingsCatalog ?? SettingsCatalog(),
        agentUsage: seed?.agentUsage ?? [:]
      )
      snapshot.syncedAt = watch.syncedAt
    }
    snapshot.key = key
    snapshot.loading = true
    snapshot.connected = true
    snapshot.connection = CatalogConnection(state: watch.state, machines: watch.machines, syncedAt: watch.syncedAt)
    runtime.start(
      workspace: selected.id,
      owner: watch.owner,
      userId: account.user.id,
      genesisHash: selected.genesisHash
    )
    publish()
    readLocalIfAllowed()
  }

  private static func allowsCache(_ workspaceId: String, mode: WorkspaceContentMode) -> Bool {
    WorkspaceModePins.shared.mode(workspaceId) == mode
      && E2EESessionStore.shared.allowsWorkspaceContent(workspaceId, mode: mode)
  }

  /// A standard workspace reads its saved list at once, an encrypted one as soon as it is unlocked.
  private func readLocalIfAllowed() {
    guard let watch, !watch.readLocal, !watch.received, Self.allowsCache(watch.workspaceId, mode: watch.mode) else { return }
    watch.readLocal = true
    readLocal(key: watch.key, owner: watch.owner)
  }

  /// Drops the list from memory. A later unlock reads the saved copy again.
  private func closeContent(_ workspaceId: String) {
    guard let watch, watch.workspaceId == workspaceId else { return }
    watch.cancelPersist()
    runtime?.resetCatalogDecoder()
    watch.received = false
    watch.confirmedGeneration = nil
    watch.readLocal = false
    watch.machines = 0
    watch.syncedAt = nil
    runtime?.knownRepos = [:]
    setCatalog("null", watermarks: [:])
    snapshot.syncedAt = nil
    snapshot.presence = CatalogPresence(workspaceId: workspaceId)
    snapshot.connection = CatalogConnection(state: watch.state, machines: 0)
    publish()
  }

  private func readLocal(key: String, owner: String) {
    LocalStore.queue.async {
      let raw = (try? LocalStore.shared.read(key)) ?? nil
      let saved = SavedCatalogDigest.decode(raw)
      DispatchQueue.main.async {
        MainActor.assumeIsolated { CatalogSession.shared.restore(owner: owner, raw: raw, saved: saved) }
      }
    }
  }

  private func restore(owner: String, raw: String?, saved: SavedCatalogDigest?) {
    guard let watch, watch.owner == owner, !watch.received, Self.allowsCache(watch.workspaceId, mode: watch.mode), let raw, let saved else { return }
    runtime?.knownRepos = saved.catalog.repos
    watch.syncedAt = saved.syncedAt
    watch.machines = saved.catalog.machineIds.count
    let newer = saved.syncedAt.map { (snapshot.syncedAt ?? 0) > $0 } ?? false
    if snapshot.key != watch.key || !newer {
      setCatalog(
        raw,
        watermarks: saved.catalog.sessionWatermarks,
        settingsCatalog: saved.settingsCatalog,
        agentUsage: saved.agentUsage
      )
      snapshot.syncedAt = saved.syncedAt
      snapshot.loading = watch.state == "syncing"
      snapshot.connected = watch.state != "offline"
    }
    snapshot.connection = CatalogConnection(state: watch.state, machines: watch.machines, syncedAt: watch.syncedAt)
    publish()
  }

  private func receive(owner: String, phase: String, update: CatalogDelta.Update?) {
    guard let watch, watch.owner == owner else { return }
    if let update {
      let catalog = update.catalog
      runtime?.knownRepos = catalog.repos
      watch.received = true
      watch.confirmedGeneration = runtime?.generation
      watch.syncedAt = update.syncedAt
      watch.machines = catalog.machineIds.count
      let rawById = update.sessionRawById
      setCatalog(
        update.saved,
        watermarks: update.sessionWatermarks,
        sessionRaw: { rawById[$0] },
        settingsCatalog: update.settingsCatalog,
        agentUsage: update.agentUsage, listChanged: update.listChanged
      )
      SessionPublished.seed(
        userId: snapshot.userId, workspaceId: watch.workspaceId,
        revision: snapshot.catalogRevision, catalog: catalog
      )
      persist(update.rows, watch: watch)
    }
    if CatalogPresence.resets(on: phase) {
      snapshot.presence = CatalogPresence(workspaceId: watch.workspaceId)
    }
    // Rust can accept calls before its first synced revision. Publishing an empty,
    // loaded catalog here would start pairing even for a populated workspace.
    let awaitingBaseline = phase == "live" && runtime?.backendKind == .rust && !watch.received
    let loading = awaitingBaseline || ["starting", "syncing", "background"].contains(phase)
    let connected = !["offline", "failed", "stopped"].contains(phase)
    if !connected { watch.state = "offline" }
    else if loading { watch.state = "syncing" }
    else { watch.state = "live" }
    snapshot.loading = loading
    snapshot.connected = connected
    snapshot.syncedAt = watch.syncedAt ?? snapshot.syncedAt
    snapshot.connection = CatalogConnection(state: watch.state, machines: watch.machines, syncedAt: watch.syncedAt)
    publish()
  }

  private func receive(owner: String, presence: RuntimeContract.MachinePresence?) {
    guard let watch, watch.owner == owner else { return }
    snapshot.presence = CatalogPresence(workspaceId: watch.workspaceId, presence: presence ?? CatalogPresence.unknown)
    publish()
  }

  private func persist(_ rows: CatalogRows<CatalogRow>, watch: Watch) {
    guard Self.allowsCache(watch.workspaceId, mode: watch.mode) else { return }
    // Coalesce confirmed revisions in the foreground and flush on app resign/background.
    watch.pendingRows = rows
    guard watch.persistTask == nil else { return }
    let delay: Duration = watch.persistedOnce ? .seconds(60) : .seconds(2)
    watch.persistTask = Task { @MainActor [weak self, weak watch] in
      do { try await Task.sleep(for: delay) } catch { return }
      guard let self, self.watch === watch else { return }
      self.flushPendingPersist()
    }
  }

  func flushPendingPersist() {
    guard let watch, let rows = watch.pendingRows else { return }
    watch.cancelPersist()
    guard Self.allowsCache(watch.workspaceId, mode: watch.mode) else { return }
    watch.persistedOnce = true
    LocalStore.queue.async { [key = watch.key, generation = watch.generation, owner = watch.owner] in
      do { try LocalStore.shared.writeCatalog(key, rows, generation: generation) } catch {
        DispatchQueue.main.async {
          MainActor.assumeIsolated { CatalogSession.shared.saveFailed(owner: owner) }
        }
      }
    }
  }

  private func saveFailed(owner: String) {
    guard let watch, watch.owner == owner, !watch.saveErrorShown else { return }
    watch.saveErrorShown = true
    toast("catalog.toast.localSaveFailed")
  }

  private func toast(_ key: String) {
    LodyToastOverlay.shared.show(message: String(localized: String.LocalizationValue(key), bundle: .lody), kind: .error)
  }

  private func setCatalog(
    _ value: String,
    watermarks: [String: CatalogSessionWatermarks],
    settingsCatalog: SettingsCatalog = SettingsCatalog(),
    agentUsage: [String: AgentUsage] = [:]
  ) {
    setCatalog(
      { value },
      watermarks: watermarks,
      sessionRaw: nil,
      settingsCatalog: settingsCatalog,
      agentUsage: agentUsage
    )
  }

  private func setCatalog(
    _ value: @escaping @Sendable () -> String,
    watermarks: [String: CatalogSessionWatermarks],
    sessionRaw: (@Sendable (String) -> String?)? = nil,
    settingsCatalog: SettingsCatalog = SettingsCatalog(),
    agentUsage: [String: AgentUsage] = [:],
    listChanged: Bool = true
  ) {
    raw = value
    self.sessionRaw = sessionRaw
    sessionWatermarks = watermarks
    self.settingsCatalog = settingsCatalog
    self.agentUsage = agentUsage
    snapshot.advance(listChanged: listChanged)
  }

  func outboxChanged() {
    publish()
  }

  private func publish() {
    let outbox = OutboxSession.shared
    let allowPending = OutboxSession.allowsSend(snapshot.workspaceId)
    snapshot.pendingSessions = allowPending ? outbox.pendingSessions(user: snapshot.userId, workspace: snapshot.workspaceId, excluding: sessionWatermarks.keys) : []
    let workspacePresence: SettingsMachinePresence = snapshot.presence.workspaceId == snapshot.workspaceId
      ? SettingsMachinePresence(snapshot.presence.presence)
      : .unknown
    let publishedSettings = CatalogPublished.SettingsProjection(
      workspace: SettingsWorkspace(
        userId: snapshot.userId,
        workspaceId: snapshot.workspaceId,
        connected: snapshot.connected,
        presence: workspacePresence,
        catalog: settingsCatalog
      ),
      agentUsage: agentUsage
    )
    guard Self.published.set(snapshot.json, catalog: raw, sessionRaw: sessionRaw, settings: publishedSettings) else { return }
    NotificationCenter.default.post(name: .lodyCatalogDidChange, object: nil)
    outbox.catalogChanged(snapshot, sessionWatermarks: sessionWatermarks)
  }
}

extension Notification.Name {
  static let lodyCatalogDidChange = Notification.Name("LodyCatalogDidChange")
}
