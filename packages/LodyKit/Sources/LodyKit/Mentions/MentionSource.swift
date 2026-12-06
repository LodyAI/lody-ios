import LodyCore
import Foundation
#if canImport(UIKit)
import UIKit
#endif

typealias MentionCatalog = RuntimeContract.MentionCatalog
typealias MentionItem = RuntimeContract.MentionCatalogItemsItem

struct MentionSource: Codable, Equatable, Hashable, Sendable {
  var workspaceId: String
  var sessionId: String?
  var projectId: String?
  var machineId: String?
  var agentConfigId: String?
  var cliType: String?
  var agentType: String?
}

@MainActor
struct MentionService {
  var load: @MainActor (MentionSource, String) async throws -> MentionCatalog

  static let live = MentionService { source, category in
    if let fixture = MentionFixture.response(payload(source, category)),
       let catalog = try? JSONDecoder().decode(MentionCatalog.self, from: Data(fixture.utf8)) {
      return catalog
    }
    guard let runtime = DataRuntime.current, runtime.workspace == source.workspaceId,
          let kind = RuntimeContract.MentionCatalogParamsCategory(rawValue: category) else {
      throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
    }
    return try await runtime.workspaceCall(RuntimeContract.Calls.MentionCatalog.self) { workspaceId, userId in
      RuntimeContract.MentionCatalogParams(
        workspaceId: workspaceId, userId: userId, category: kind, sessionId: source.sessionId, projectId: source.projectId,
        machineId: source.machineId, agentConfigId: source.agentConfigId, cliType: source.cliType, agentType: source.agentType
      )
    }
  }

  private static func payload(_ source: MentionSource, _ category: String) -> String {
    var object = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(source))) as? [String: Any] ?? [:]
    object["category"] = category
    let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    return String(decoding: data, as: UTF8.self)
  }
}

@MainActor
final class MentionCatalogStore {
  /// Load order: Agent Roles and the commands carrying prompt shortcuts first, as they list first.
  static let categories = ["role", "cmd", "file", "skill", "session", "issue", "pr"]
  /// Eagerly preloaded on composer open. `"file"` is excluded because large repos can return
  /// multi-megabyte path lists over RPC; it loads on demand when the mention panel opens.
  static let preloadCategories = ["role", "cmd", "skill", "session", "issue", "pr"]

  private struct Watcher { weak var owner: AnyObject?; let changed: () -> Void }

  let source: MentionSource
  /// The signed-in account; empty disables the workspace cache (a standalone picker page).
  let userId: String
  var changed: (() -> Void)?
  private let service: MentionService
  private let runtimeWorkspace: @MainActor () -> String?
  private let retries: KeyedAutoRefresh<String>
  private let observers = NotificationObservers()
  private var catalogs: [String: MentionCatalog] = [:]
  private var pending: [String: Task<MentionCatalog, Error>] = [:]
  private var failed: Set<String> = []
  private var watchers: [Watcher] = []
  private var lastRuntimePhase: String?
  /// Agent Roles and prompt shortcuts are workspace-wide, not tied to this composer's computer
  /// or agent, so the last accepted lists show at once while this composer reads its own.
  private var cached: [String: MentionCatalog] = [:]

  init(
    source: MentionSource,
    userId: String = "",
    service: MentionService = .live,
    retrySleep: @escaping AutoRefreshSleep = AutoRefresh.defaultSleep,
    runtimeWorkspace: @escaping @MainActor () -> String? = { DataRuntime.current?.workspace },
    runtimePhase: @escaping @MainActor () -> String? = { DataRuntime.current?.status()["state"] as? String }
  ) {
    self.source = source
    self.userId = userId
    self.service = service
    self.runtimeWorkspace = runtimeWorkspace
    self.lastRuntimePhase = runtimePhase()
    self.retries = KeyedAutoRefresh(policy: .transientRead, sleep: retrySleep)
    for kind in MentionWorkspaceCache.kinds { cached[kind] = MentionWorkspaceCache.memory(kind, userId: userId, workspaceId: source.workspaceId) }
    installRecoveryObservers()
  }

  isolated deinit {
    for task in pending.values { task.cancel() }
  }

  func watch(_ owner: AnyObject, changed: @escaping () -> Void) {
    watchers.append(Watcher(owner: owner, changed: changed))
  }

  private func publish() {
    changed?()
    watchers.removeAll { $0.owner == nil }
    for watcher in watchers { watcher.changed() }
  }

  func isRetrying(_ category: String) -> Bool {
    pending[category] != nil || retries.isScheduled(for: category)
  }

  func catalog(_ category: String) -> MentionCatalog? { shown(category) }

  @discardableResult
  private func restoreFileCacheIfPresent() -> Bool {
    guard catalogs["file"] == nil,
          let cachedFile = MentionFileCache.read(userId: userId, source: source) else { return false }
    catalogs["file"] = cachedFile
    publish()
    return true
  }

  func preload() {
    restoreCache()
    restoreFileCacheIfPresent()
    for category in Self.preloadCategories { Task { _ = try? await load(category) } }
  }

  /// Loads the file mention catalog on demand when the mention panel opens, reusing a short-TTL
  /// in-memory cache so reopening `@` or switching conversations does not re-fetch multi-MiB lists.
  /// Respects active backoff timers and non-retryable failures so reopening `@` never loops.
  func ensureFileCatalogLoaded() {
    guard catalogs["file"] == nil, pending["file"] == nil, !retries.isScheduled(for: "file") else { return }
    if failed.contains("file"), !retries.isRetryable(for: "file") { return }
    if restoreFileCacheIfPresent() { return }
    Task { _ = try? await load("file") }
  }

  /// `"file"` sets `incomplete` deterministically when any repo path fails static validation
  /// (e.g. macOS `Icon\r` or `\`), so retrying it can never resolve the flag.
  private static func shouldAutoRetryIncomplete(_ category: String) -> Bool {
    category != "file"
  }

  func load(_ category: String, refresh: Bool = false) async throws -> MentionCatalog {
    if !refresh, let task = pending[category] { return try await task.value }
    retries.cancel(for: category, resetAttempts: false)
    let task = Task { try await service.load(source, category) }
    pending[category] = task
    do {
      let value = try await task.value
      guard pending[category] == task else { return value }
      pending[category] = nil
      failed.remove(category)
      catalogs[category] = value
      remember(category, value)
      if value.incomplete && Self.shouldAutoRetryIncomplete(category) {
        scheduleAutoRetry(for: category)
      } else {
        retries.clear(for: category)
      }
      publish()
      return value
    } catch {
      guard pending[category] == task else { throw error }
      pending[category] = nil
      failed.insert(category)
      if AutoRefreshClassifier.isRetryable(error) {
        scheduleAutoRetry(for: category)
      } else {
        retries.clear(for: category)
      }
      publish()
      throw error
    }
  }

  private func scheduleAutoRetry(for category: String) {
    retries.schedule(for: category) { [weak self] in
      guard let self else { return }
      Task { _ = try? await self.load(category, refresh: true) }
    }
  }

  private func rearmIncompleteCategories() {
    retries.rearmRetryable(
      keys: Self.categories,
      isActive: { self.pending[$0] != nil || self.retries.isScheduled(for: $0) }
    ) { [weak self] category in
      guard let self else { return }
      Task { _ = try? await self.load(category, refresh: true) }
    }
  }

  private func installRecoveryObservers() {
    let workspaceId = source.workspaceId
    let expectedScope = "\(userId):\(workspaceId)"
    observers.add(NotificationCenter.default.addObserver(forName: .lodyDataRuntimeEvent, object: nil, queue: .main) { [weak self] note in
      let info = note.userInfo
      let optionsChanged = info?["creationOptionsChanged"] as? Bool == true
      // Ignore high-frequency session streaming flushes that repeat state == "live".
      let isSessionUpdate = info?["session"] != nil || info?["sessionId"] != nil
      let state = info?["state"] as? String
      MainActor.assumeIsolated {
        guard let self, self.runtimeWorkspace() == workspaceId else { return }
        if isSessionUpdate {
          if let state { self.lastRuntimePhase = state }
          return
        }
        let becameLive = state == "live" && self.lastRuntimePhase != "live"
        if let state { self.lastRuntimePhase = state }
        guard becameLive || optionsChanged else { return }
        self.rearmIncompleteCategories()
      }
    })
    observers.add(NotificationCenter.default.addObserver(forName: .lodyRolesChanged, object: nil, queue: .main) { [weak self] note in
      guard note.userInfo?["scopeKey"] as? String == expectedScope else { return }
      MainActor.assumeIsolated {
        guard let self else { return }
        self.retries.clear(for: "role")
        Task { _ = try? await self.load("role", refresh: true) }
      }
    })
    #if canImport(UIKit)
    observers.observe(UIApplication.didBecomeActiveNotification) { [weak self] in
      self?.rearmIncompleteCategories()
    }
    #endif
  }

  static func isShortcut(_ item: MentionItem) -> Bool {
    item.kind.rawValue == "cmd" && (item.insertText ?? "").hasPrefix("/shortcut:")
  }

  /// This composer's own read, else the workspace cache. Roles read while presence is not live
  /// come back empty and incomplete, and a shortcut listing can come back incomplete; cached
  /// Roles and shortcuts stay until a complete read replaces them.
  private func shown(_ category: String) -> MentionCatalog? {
    switch category {
    case "role":
      if let live = catalogs["role"], !live.incomplete || !live.items.isEmpty { return live }
      return cached["role"] ?? catalogs["role"]
    case "cmd":
      // A read that could not list every shortcut keeps the cached ones beside the agent's commands.
      guard let live = catalogs["cmd"] else { return cached["shortcut"] }
      guard live.incomplete, let saved = cached["shortcut"] else { return live }
      let listed = Set(live.items.filter(Self.isShortcut).map(\.insertText))
      let missing = saved.items.filter { !listed.contains($0.insertText) }
      return MentionCatalog(items: live.items + missing, truncated: live.truncated, incomplete: true)
    default: return catalogs[category]
    }
  }

  private func remember(_ category: String, _ value: MentionCatalog) {
    let entry: (kind: String, value: MentionCatalog)
    switch category {
    case "role":
      guard !value.incomplete else { return }
      entry = ("role", value)
    case "cmd":
      guard !value.incomplete else { return }
      entry = ("shortcut", MentionCatalog(items: value.items.filter(Self.isShortcut), truncated: false, incomplete: false))
    case "file":
      // File `incomplete` is deterministic (static path validation), so caching it is intentional.
      MentionFileCache.write(value, userId: userId, source: source)
      return
    default: return
    }
    cached[entry.kind] = entry.value
    MentionWorkspaceCache.write(entry.kind, entry.value, userId: userId, workspaceId: source.workspaceId)
  }

  /// A first composer after launch restores the persisted lists; an earlier one already left them in memory.
  private func restoreCache() {
    let missing = MentionWorkspaceCache.kinds.filter { cached[$0] == nil }
    guard !missing.isEmpty else { return }
    let userId = userId, workspaceId = source.workspaceId
    Task { [weak self] in
      for kind in missing {
        guard let value = await MentionWorkspaceCache.read(kind, userId: userId, workspaceId: workspaceId),
              let self, self.cached[kind] == nil else { continue }
        self.cached[kind] = value
        self.publish()
      }
    }
  }

  func composerItemsJSON() -> String {
    // Prompt shortcuts arrive with the agent's commands (`cmd`) but list as their own category.
    let commands = shown("cmd")?.items ?? []
    let rows: [[String: Any]] = ChatMentionItem.categories.filter { category in
      switch category {
      case "file", "skill", "session": return true
      case "shortcut": return commands.contains(where: Self.isShortcut)
      case "cmd": return failed.contains(category) || commands.contains { !Self.isShortcut($0) }
      default: return failed.contains(category) || shown(category)?.items.isEmpty == false
      }
    }.map { category in
      let sourceCategory = category == "shortcut" ? "cmd" : category
      let subtitle = isRetrying(sourceCategory) ? "" : Self.notice(shown(sourceCategory))
      return [
        "path": category, "kind": "category", "subtitle": subtitle,
        "name": String(localized: String.LocalizationValue("native.chat.mention." + (ChatMentionItem.labels[category] ?? category)), bundle: .lody),
      ]
    }
    // Typed matches follow the same category order: Roles, shortcuts, then the rest.
    let rank = { (item: MentionItem) -> Int in
      var category = item.kind.rawValue
      if category == "directory" { category = "file" }
      if Self.isShortcut(item) { category = "shortcut" }
      return ChatMentionItem.categories.firstIndex(of: category) ?? ChatMentionItem.categories.count
    }
    let ordered = Self.categories.compactMap { shown($0) }.flatMap(\.items).enumerated()
      .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
    let items = ordered.compactMap {
      (try? JSONSerialization.jsonObject(with: JSONEncoder().encode($0))) as? [String: Any]
    }
    let data = (try? JSONSerialization.data(withJSONObject: rows + items)) ?? Data("[]".utf8)
    return String(decoding: data, as: UTF8.self)
  }

  static func notice(_ catalog: MentionCatalog?) -> String {
    if catalog?.incomplete == true { return String(localized: "mentions.incomplete", bundle: .lody) }
    if catalog?.truncated == true { return String(localized: "mentions.truncated", bundle: .lody) }
    return ""
  }
}

/// The last accepted Agent Role and prompt shortcut mention lists, per account and workspace:
/// in memory for the next composer, and in a `SettingsSnapshotStore` across launches. Cached
/// rows only display; inserting one still sends a reference the runtime resolves at send.
@MainActor
enum MentionWorkspaceCache {
  static let kinds = ["role", "shortcut"]
  private static var values: [String: MentionCatalog] = [:]

  private static func store(_ kind: String, userId: String, workspaceId: String) -> SettingsSnapshotStore<MentionCatalog> {
    SettingsSnapshotStore(kind: "mention-" + kind, userId: userId, workspaceId: workspaceId)
  }

  static func memory(_ kind: String, userId: String, workspaceId: String) -> MentionCatalog? {
    let store = store(kind, userId: userId, workspaceId: workspaceId)
    return store.valid ? values[store.key] : nil
  }

  static func read(_ kind: String, userId: String, workspaceId: String) async -> MentionCatalog? {
    let store = store(kind, userId: userId, workspaceId: workspaceId)
    guard store.valid else { return nil }
    if let value = values[store.key] { return value }
    guard let value = await store.read() else { return nil }
    // A live read that landed meanwhile wins over the persisted list.
    if values[store.key] == nil { values[store.key] = value }
    return values[store.key]
  }

  static func write(_ kind: String, _ value: MentionCatalog, userId: String, workspaceId: String) {
    let store = store(kind, userId: userId, workspaceId: workspaceId)
    guard store.valid else { return }
    values[store.key] = value
    store.write(value)
  }
}

/// Short-TTL in-memory cache for `@file` mention catalogs, keyed by scope without agent fields so
/// reopening `@` or switching composers on the same project/session does not re-fetch multi-MiB lists.
@MainActor
enum MentionFileCache {
  private struct Key: Hashable {
    let userId: String
    let workspaceId: String
    let sessionId: String?
    let projectId: String?
    let machineId: String?
  }

  private struct Entry {
    let catalog: MentionCatalog
    let storedAt: Date
  }

  static let ttl: TimeInterval = 120
  private static let maxEntries = 8
  private static var entries: [Key: Entry] = [:]

  private static func key(userId: String, source: MentionSource) -> Key {
    Key(
      userId: userId,
      workspaceId: source.workspaceId,
      sessionId: source.sessionId,
      projectId: source.projectId,
      machineId: source.machineId
    )
  }

  static func read(userId: String, source: MentionSource, now: Date = Date()) -> MentionCatalog? {
    guard !userId.isEmpty, !source.workspaceId.isEmpty else { return nil }
    let key = key(userId: userId, source: source)
    guard let entry = entries[key] else { return nil }
    if now.timeIntervalSince(entry.storedAt) > ttl {
      entries.removeValue(forKey: key)
      return nil
    }
    return entry.catalog
  }

  static func write(_ catalog: MentionCatalog, userId: String, source: MentionSource, now: Date = Date()) {
    guard !userId.isEmpty, !source.workspaceId.isEmpty else { return }
    let key = key(userId: userId, source: source)
    entries[key] = Entry(catalog: catalog, storedAt: now)
    if entries.count > maxEntries,
       let oldest = entries.min(by: { $0.value.storedAt < $1.value.storedAt })?.key {
      entries.removeValue(forKey: oldest)
    }
  }

  static func clear() {
    entries.removeAll()
  }
}
