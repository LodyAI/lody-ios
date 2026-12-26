import Foundation

/// Owns optimistic Home status and archive holds until the catalog reads them back, a write fails,
/// scope/workspace changes, a newer command supersedes the row, or an acknowledged write times out.
@MainActor
final class HomeHoldStore {
  enum HoldState: Equatable, Sendable {
    case pending, acknowledged, failed
  }

  enum Scope: Equatable, Sendable {
    case workspace(String)
    case homeScope(String, HomeScope)
  }

  private enum Payload {
    case status(StatusViewHold)
    case archive(ArchiveHold)

    var sessionId: String {
      switch self {
      case .status(let hold): hold.sessionId
      case .archive(let hold): hold.sessionId
      }
    }

    var isStatus: Bool {
      if case .status = self { return true }
      return false
    }
  }

  private struct Entry {
    let generation: Int
    let scope: Scope
    var state: HoldState = .pending
    var payload: Payload
    var timeoutTask: Task<Void, Never>?
  }

  private struct ProjectedKey: Equatable {
    let workspaceKey: String
    let scope: HomeScope
  }

  private let source: SessionSource
  private let performStatus: @MainActor (StatusViewCommand) async -> Int?
  private let onChange: @MainActor () -> Void
  private let timeout: Duration
  private var entries: [Entry] = []
  private var generation = 0
  private var cachedScope: ProjectedKey?
  private(set) var shownLayout: StatusViewLayout?
  private var pinnedOverrides: [String: Bool] = [:]

  init(
    source: SessionSource,
    timeout: Duration = .seconds(5),
    performStatus: @escaping @MainActor (StatusViewCommand) async -> Int?,
    onChange: @escaping @MainActor () -> Void
  ) {
    self.source = source
    self.timeout = timeout
    self.performStatus = performStatus
    self.onChange = onChange
  }

  isolated deinit {
    for entry in entries { entry.timeoutTask?.cancel() }
  }

  func layout(in workspaceKey: String, scope: HomeScope) -> StatusViewLayout? {
    guard cachedScope == ProjectedKey(workspaceKey: workspaceKey, scope: scope) else { return nil }
    return shownLayout
  }

  func pinned(of id: String, in workspaceKey: String, scope: HomeScope) -> Bool? {
    guard cachedScope == ProjectedKey(workspaceKey: workspaceKey, scope: scope) else { return nil }
    return pinnedOverrides[id]
  }

  func archived(of id: String, in workspaceKey: String) -> Bool? {
    let targetWorkspace = Scope.workspace(workspaceKey)
    for entry in entries.reversed() where entry.state != .failed && entry.scope == targetWorkspace {
      guard case let .archive(hold) = entry.payload, hold.ids.contains(id) else { continue }
      return hold.archived
    }
    return nil
  }

  /// Prunes released, failed, and out-of-scope holds first, then applies surviving archive and status
  /// holds to both `catalog` and `publishedLayout`, caching `shownLayout` and `pinnedOverrides`.
  @discardableResult
  func project(
    catalog: inout SessionCatalog,
    publishedLayout: StatusViewLayout?,
    workspaceKey: String,
    scope: HomeScope
  ) -> StatusViewLayout? {
    let targetWorkspace = Scope.workspace(workspaceKey)
    let targetHome = Scope.homeScope(workspaceKey, scope)
    removeEntries { entry in
      if entry.state == .failed { return true }
      switch entry.payload {
      case .archive(let hold):
        return entry.scope != targetWorkspace || hold.released(by: catalog)
      case .status(let hold):
        guard entry.scope == targetHome, let publishedLayout else { return true }
        return hold.released(by: publishedLayout, catalog: catalog, acknowledged: entry.state == .acknowledged)
      }
    }
    var layout = publishedLayout
    var overrides: [String: Bool] = [:]
    for entry in entries {
      switch entry.payload {
      case .archive(let hold):
        hold.apply(to: &catalog)
        layout = layout.map { hold.apply(to: $0) }
      case .status(let hold):
        hold.apply(to: &catalog)
        layout = layout.map { hold.apply(to: $0) }
        if let (ids, pinned) = hold.pinnedOverrides {
          for id in ids { overrides[id] = pinned }
        }
      }
    }
    cachedScope = ProjectedKey(workspaceKey: workspaceKey, scope: scope)
    shownLayout = layout
    pinnedOverrides = overrides
    return layout
  }

  /// Drops, Move to section, Move to top, Settle, Later, Move to Focus, Pin/Unpin, and accessibility
  /// moves: the list shows the target tier/order synchronously and keeps it until catalog read-back,
  /// failure, or a detached 5s safety timeout (never delaying `Task<Int?, Never>` completion / Undo).
  @discardableResult
  func run(_ command: StatusViewCommand) -> Task<Int?, Never> {
    let state = source.state
    let homeScope = HomeScope.stored(for: state.key)
    guard let published = state.catalog.statusView?.layout(
      team: homeScope == .team,
      readOnly: StatusViewActions.readOnly(state)
    ) else {
      return Task { [performStatus] in await performStatus(command) }
    }
    let openedIds = Self.openedIds(for: command, in: published, catalog: state.catalog)
    guard var hold = StatusViewHold(command, base: published, openedIds: openedIds) else {
      return Task { [performStatus] in await performStatus(command) }
    }
    let workspaceId = state.workspaceId
    let workspaceKey = state.key
    let scope = Scope.homeScope(workspaceKey, homeScope)
    var scratch = state.catalog
    let previousShown = project(
      catalog: &scratch,
      publishedLayout: published,
      workspaceKey: workspaceKey,
      scope: homeScope
    ) ?? published
    // Drag drops to the same slot are no-ops; Undo and explicit status/pin toggles always write.
    if case .move = hold.kind, hold.landed(in: previousShown, catalog: scratch) {
      onChange()
      return Task { 0 }
    }
    generation += 1
    let entryGeneration = generation
    removeEntries { entry in
      if !isCurrent(entry.scope, workspaceKey: workspaceKey, homeScope: homeScope) { return true }
      return entry.payload.isStatus && entry.payload.sessionId == hold.sessionId
    }
    for index in entries.indices {
      guard case .status(var existing) = entries[index].payload else { continue }
      hold.concurrentMoves.insert(existing.sessionId)
      existing.concurrentMoves.insert(hold.sessionId)
      entries[index].payload = .status(existing)
    }
    entries.append(Entry(generation: entryGeneration, scope: scope, payload: .status(hold)))
    onChange()
    return Task { [weak self, performStatus] in
      let writes = await performStatus(command)
      guard let self else { return writes }
      if let writes, writes > 0 {
        self.acknowledge(generation: entryGeneration)
      } else {
        if writes == 0, self.source.state.workspaceId == workspaceId {
          LodyToastOverlay.shared.show(message: String(localized: "home.status.toast.refused", bundle: .lody), kind: .neutral)
        }
        self.fail(generation: entryGeneration)
      }
      return writes
    }
  }

  @discardableResult
  func archive(_ id: String, archived: Bool) -> Task<Void, Never> {
    let state = source.state
    let workspace = state.workspaceId
    guard !workspace.isEmpty, !StatusViewActions.readOnly(state) else { return Task {} }
    let workspaceKey = state.key
    let scope = Scope.workspace(workspaceKey)
    generation += 1
    let entryGeneration = generation
    let hold = ArchiveHold(sessionId: id, archived: archived, catalog: state.catalog)
    removeEntries { entry in
      if !isCurrent(entry.scope, workspaceKey: workspaceKey, homeScope: HomeScope.stored(for: workspaceKey)) { return true }
      return !entry.payload.isStatus && entry.payload.sessionId == id
    }
    entries.append(Entry(generation: entryGeneration, scope: scope, payload: .archive(hold)))
    onChange()
    return Task { [weak self] in
      guard let self else { return }
      do {
        try await self.source.write(workspace, id, .archive(archived))
        if self.source.state.workspaceId == workspace {
          SessionActions.toast(archived ? "archived" : "unarchived", kind: .neutral)
        }
        self.acknowledge(generation: entryGeneration)
      } catch {
        if self.source.state.workspaceId == workspace {
          SessionActions.toast(archived ? "archiveFailed" : "unarchiveFailed", kind: .error)
        }
        self.fail(generation: entryGeneration)
      }
    }
  }

  private func acknowledge(generation target: Int) {
    guard let index = entries.firstIndex(where: { $0.generation == target }) else { return }
    let state = source.state
    guard isCurrent(entries[index].scope, workspaceKey: state.key, homeScope: HomeScope.stored(for: state.key)) else {
      removeEntries { $0.generation == target }
      onChange()
      return
    }
    entries[index].state = .acknowledged
    entries[index].timeoutTask?.cancel()
    let timeout = self.timeout
    entries[index].timeoutTask = Task { [weak self] in
      try? await Task.sleep(for: timeout)
      guard !Task.isCancelled, let self else { return }
      self.fail(generation: target)
    }
    onChange()
  }

  private func fail(generation target: Int) {
    guard let index = entries.firstIndex(where: { $0.generation == target }) else { return }
    entries[index].timeoutTask?.cancel()
    entries[index].timeoutTask = nil
    entries[index].state = .failed
    onChange()
  }

  private func removeEntries(where predicate: (Entry) -> Bool) {
    var kept: [Entry] = []
    kept.reserveCapacity(entries.count)
    for entry in entries {
      if predicate(entry) {
        entry.timeoutTask?.cancel()
      } else {
        kept.append(entry)
      }
    }
    entries = kept
  }

  private func isCurrent(_ scope: Scope, workspaceKey: String, homeScope: HomeScope) -> Bool {
    switch scope {
    case .workspace(let key): key == workspaceKey
    case .homeScope(let key, let savedScope): key == workspaceKey && savedScope == homeScope
    }
  }

  private static func openedIds(
    for command: StatusViewCommand,
    in layout: StatusViewLayout,
    catalog: SessionCatalog
  ) -> [String] {
    switch command {
    case let .settle(sessionId, true), let .snooze(sessionId, _, true):
      return layout.index[sessionId]?.children.map(\.id) ?? []
    case let .moveToFocus(sessionId, true):
      return catalog.activeOpenedDescendants(of: sessionId)
    default:
      return []
    }
  }
}
