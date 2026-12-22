import Foundation

/// Pure lifecycle, semantic diff, push-race, and coalescing policy for the conversation
/// Live Activity, shared by production reconciliation and deterministic native verification.
enum ConversationActivityPolicy {
  /// Proactively refresh an active Live Activity's `staleDate` once less than this
  /// much lifetime remains, so returning to the app renews it before iOS marks it stale.
  static let staleRefreshThreshold: TimeInterval = 900

  /// Minimum foreground spacing for non-urgent updates (e.g., title refinement, unread-only
  /// changes while another session stays running, or proactive staleDate renewal).
  static let foregroundCoalesceInterval: TimeInterval = 15

  /// Clock-skew margin when checking whether an existing remote push or AppIntent update
  /// is fresher than the local catalog's last synced timestamp.
  static let remotePushFreshnessToleranceMs: Double = 5_000

  /// Maximum distance from local wall clock for `existing.updatedAt` to be treated as
  /// comparable to local `syncedAt` without being fooled by a mis-set device clock.
  static let remotePushMaxClockSkewWindowMs: Double = 30_000

  enum ActivityLifecycle: Equatable, Sendable {
    case active
    case stale
    case ended
    case dismissed
  }

  enum WorkspaceMode: Equatable, Sendable {
    case plaintext
    case e2ee
    case unknown
  }

  /// Whether the selected workspace's conversations may be shown outside the app.
  enum ContentAccess: Equatable, Sendable {
    case available
    /// Waiting for an unlock: keep what is shown, start and change nothing.
    case pending
    case denied
  }

  struct ExistingActivity: Equatable, Sendable {
    let id: String
    let activityId: String
    let workspaceId: String
    let lifecycle: ActivityLifecycle
    /// Access to the activity's own workspace, which may not be the selected one.
    let contentAccess: ContentAccess

    func belongsTo(userId: String) -> Bool {
      guard !userId.isEmpty else { return false }
      return activityId == "lody-conversations:v5:\(workspaceId):\(userId)"
    }
  }

  struct ReconcileContext: Equatable, Sendable {
    let supported: Bool
    let preferenceEnabled: Bool
    let systemAuthorized: Bool
    let userId: String
    let workspaceId: String
    let workspaceMode: WorkspaceMode
    let contentAccess: ContentAccess
    let loading: Bool

    var expectedActivityId: String {
      "lody-conversations:v5:\(workspaceId):\(userId)"
    }
  }

  enum ExistingPlan: Equatable, Sendable {
    case disabled(endImmediately: [String])
    case deferReconcile(endImmediately: [String])
    case ready(keepId: String?, endImmediately: [String], endedSummaryIds: [String])
  }

  enum EndStrategy: Equatable, Sendable {
    case none
    case keepCompletedSummary
    case preserveEndedSummary
    case dismissImmediately
  }

  struct StatusCountsSnapshot: Equatable, Sendable {
    let permission: Int
    let question: Int
    let running: Int
    let unread: Int
  }

  struct ItemSnapshot: Equatable, Sendable {
    let id: String
    let status: String
    let agentLogoKind: String
    let agentLogoText: String
    let title: String
    let permissionRequestId: String?
    let permissionCommand: String?
    let permissionResponseState: String?
    let updatedAt: Double

    init(
      id: String,
      status: String,
      agentLogoKind: String,
      agentLogoText: String,
      title: String,
      permissionRequestId: String? = nil,
      permissionCommand: String? = nil,
      permissionResponseState: String? = nil,
      updatedAt: Double = 0
    ) {
      self.id = id
      self.status = status
      self.agentLogoKind = agentLogoKind
      self.agentLogoText = agentLogoText
      self.title = title
      self.permissionRequestId = permissionRequestId
      self.permissionCommand = permissionCommand
      self.permissionResponseState = permissionResponseState
      self.updatedAt = updatedAt
    }
  }

  struct ContentSnapshot: Equatable, Sendable {
    let totalCount: Int
    let statusCounts: StatusCountsSnapshot
    let items: [ItemSnapshot]
    let updatedAt: Double

    init(
      totalCount: Int,
      statusCounts: StatusCountsSnapshot,
      items: [ItemSnapshot],
      updatedAt: Double = 0
    ) {
      self.totalCount = totalCount
      self.statusCounts = statusCounts
      self.items = items
      self.updatedAt = updatedAt
    }
  }

  struct CandidateRow: Equatable, Sendable {
    let id: String
    let status: String
    let priority: Int
    let activityAt: Double
  }

  enum ChangeUrgency: Equatable, Sendable {
    case none
    case nonUrgent
    case urgent
  }

  enum UpdateDecision: Equatable, Sendable {
    case skip
    case updateNow
    case deferUpdate(after: TimeInterval)
  }

  private static let knownRenderedLogoKinds: Set<String> = [
    "codex", "claude", "kimi", "deepseek", "antigravity", "devin",
    "grok", "pi", "bub", "dimcode", "sorbet", "glm", "mimo", "minimax",
  ]

  static func normalizeAgentLogoKind(_ kind: String) -> String {
    switch kind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "claude-p", "claude-code":
      return "claude"
    case "antigravity-acp":
      return "antigravity"
    case "kimi-code":
      return "kimi"
    case "grok-build":
      return "grok"
    case "pi-acp":
      return "pi"
    case "minimax-code":
      return "minimax"
    case "glm-acp-agent":
      return "glm"
    case let value:
      return value
    }
  }

  /// An encrypted workspace shows its activity once unlocked. It follows the same rules as its
  /// notifications: `clearsNotifications` and the lock-screen content switch remove it, while a
  /// cold start, a temporary lock or a lost connection leaves the current activity alone. After
  /// the unlock, a list that has never synced is still empty and must not replace it either.
  static func contentAccess(
    mode: WorkspaceMode,
    e2eeState: E2EEWorkspaceState?,
    showsEncryptedContent: Bool,
    catalogSynced: Bool = true
  ) -> ContentAccess {
    switch mode {
    case .plaintext:
      return .available
    case .unknown:
      return .pending
    case .e2ee:
      guard showsEncryptedContent else { return .denied }
      guard let e2eeState else { return .pending }
      if e2eeState.isUnlocked { return catalogSynced ? .available : .pending }
      return e2eeState.clearsNotifications ? .denied : .pending
    }
  }

  static func planExisting(
    _ activities: [ExistingActivity],
    context: ReconcileContext
  ) -> ExistingPlan {
    let globallyAllowed = context.supported
      && context.preferenceEnabled
      && context.systemAuthorized
      && !context.userId.isEmpty
      && context.contentAccess != .denied
    guard globallyAllowed else {
      return .disabled(endImmediately: activities.map(\.id))
    }

    // The account's last workspace is gone.
    if context.workspaceId.isEmpty && !context.loading {
      return .disabled(endImmediately: activities.map(\.id))
    }

    // While catalog scoping, workspace mode resolution or an unlock is still in flight, never tear
    // down the selected workspace's activity; still fence other users and lost access immediately.
    // A locked workspace can stay loading for good, so it does not keep another workspace's activity.
    let awaitsUnlock = context.workspaceMode == .e2ee && context.contentAccess == .pending
    if context.loading || context.workspaceMode == .unknown || awaitsUnlock {
      let forbidden = activities.filter { activity in
        !activity.belongsTo(userId: context.userId)
          || activity.contentAccess == .denied
          || (awaitsUnlock && activity.activityId != context.expectedActivityId)
      }
      return .deferReconcile(endImmediately: forbidden.map(\.id))
    }

    var keepId: String?
    var endImmediately: [String] = []
    var endedSummaryIds: [String] = []

    for activity in activities {
      guard activity.activityId == context.expectedActivityId else {
        endImmediately.append(activity.id)
        continue
      }
      switch activity.lifecycle {
      case .active, .stale:
        if keepId == nil {
          keepId = activity.id
        } else {
          endImmediately.append(activity.id)
        }
      case .ended:
        endedSummaryIds.append(activity.id)
      case .dismissed:
        break
      }
    }

    return .ready(
      keepId: keepId,
      endImmediately: endImmediately,
      endedSummaryIds: endedSummaryIds
    )
  }

  static func needsStaleRefresh(
    staleDate: Date?,
    now: Date,
    threshold: TimeInterval = staleRefreshThreshold
  ) -> Bool {
    guard let staleDate else { return true }
    return staleDate.timeIntervalSince(now) <= threshold
  }

  static func endStrategy(
    activeCount: Int,
    hasItems: Bool,
    hasActiveActivity: Bool
  ) -> EndStrategy {
    if activeCount > 0 && hasItems {
      return .none
    }
    if hasItems {
      return hasActiveActivity ? .keepCompletedSummary : .preserveEndedSummary
    }
    return .dismissImmediately
  }

  /// Stabilize same-status ordering against existing displayed items so parallel streaming
  /// sessions do not swap rows `[A, B] <-> [B, A]` every time `lastMessageAt` advances.
  /// Higher-priority transitions (e.g. `.question` / `.permission`) still jump immediately.
  static func stabilizeOrder(
    candidates: [CandidateRow],
    existingItems: [ItemSnapshot],
    limit: Int = 4
  ) -> [CandidateRow] {
    guard limit > 0, !candidates.isEmpty else { return [] }
    var existingRank: [String: (status: String, index: Int)] = [:]
    for (index, item) in existingItems.enumerated() where existingRank[item.id] == nil {
      existingRank[item.id] = (item.status, index)
    }

    let sorted = candidates.sorted { lhs, rhs in
      if lhs.priority != rhs.priority {
        return lhs.priority < rhs.priority
      }
      let lhsExisting = existingRank[lhs.id]
      let rhsExisting = existingRank[rhs.id]
      let lhsPinned = lhsExisting?.status == lhs.status ? lhsExisting?.index : nil
      let rhsPinned = rhsExisting?.status == rhs.status ? rhsExisting?.index : nil
      switch (lhsPinned, rhsPinned) {
      case let (leftIndex?, rightIndex?):
        if leftIndex != rightIndex { return leftIndex < rightIndex }
      case (_?, nil):
        return true
      case (nil, _?):
        return false
      case (nil, nil):
        break
      }
      if lhs.activityAt != rhs.activityAt {
        return lhs.activityAt > rhs.activityAt
      }
      return lhs.id < rhs.id
    }
    return Array(sorted.prefix(limit))
  }

  /// Preserve remote-push / AppIntent permission fields (`permissionRequestId`,
  /// `permissionCommand`, `permissionResponseState`) while the session remains in
  /// `permission` status, so host reconciliation never clobbers an interactive permission card.
  static func preservingPermissionMetadata(
    into items: [ItemSnapshot],
    from existingItems: [ItemSnapshot]
  ) -> [ItemSnapshot] {
    guard !existingItems.isEmpty else { return items }
    var existingPermissionById: [String: ItemSnapshot] = [:]
    for item in existingItems where item.status == "permission" {
      existingPermissionById[item.id] = item
    }
    guard !existingPermissionById.isEmpty else { return items }
    return items.map { item in
      guard item.status == "permission", let existing = existingPermissionById[item.id] else {
        return item
      }
      return ItemSnapshot(
        id: item.id,
        status: item.status,
        agentLogoKind: item.agentLogoKind,
        agentLogoText: item.agentLogoText,
        title: item.title,
        permissionRequestId: item.permissionRequestId ?? existing.permissionRequestId,
        permissionCommand: item.permissionCommand ?? existing.permissionCommand,
        permissionResponseState: item.permissionResponseState ?? existing.permissionResponseState,
        updatedAt: item.updatedAt
      )
    }
  }

  /// Avoid reverting a Live Activity that was freshly updated by an `apsd` push or
  /// interactive AppIntent while the host's local catalog is offline or lagging behind.
  static func isCatalogStaleRelativeToExisting(
    existingUpdatedAtMs: Double,
    catalogSyncedAtMs: Double?,
    connected: Bool,
    nowMs: Double,
    waitingForPostResumeCatalogSync: Bool
  ) -> Bool {
    if !connected {
      return true
    }
    guard let catalogSyncedAtMs, catalogSyncedAtMs.isFinite else {
      return true
    }
    if waitingForPostResumeCatalogSync {
      return true
    }
    guard existingUpdatedAtMs.isFinite, existingUpdatedAtMs > 0 else {
      return false
    }
    // Only compare against `catalogSyncedAtMs` when `existingUpdatedAtMs` is near local wall
    // clock so an offset device clock cannot permanently freeze reconciliation.
    let withinClockWindow = abs(existingUpdatedAtMs - nowMs) <= remotePushMaxClockSkewWindowMs
    guard withinClockWindow else {
      return false
    }
    return existingUpdatedAtMs > catalogSyncedAtMs + remotePushFreshnessToleranceMs
  }

  /// Compare only the visually meaningful projection of two Live Activity states.
  /// Excludes `updatedAt`, `updatedAtLabel`, unused `statusLabel`, `onesignal` metadata,
  /// unused `agentLogoText` for known icons, and CLI `"agent"` fallback icon differences.
  static func classifyChange(
    existing: ContentSnapshot,
    next: ContentSnapshot
  ) -> ChangeUrgency {
    let counts = existing.statusCounts
    let nextCounts = next.statusCounts
    if counts.permission != nextCounts.permission
      || counts.question != nextCounts.question
      || counts.running != nextCounts.running
    {
      return .urgent
    }

    let existingUrgent = existing.items.filter { isUrgentStatus($0.status) }
    let nextUrgent = next.items.filter { isUrgentStatus($0.status) }
    if existingUrgent.count != nextUrgent.count {
      return .urgent
    }
    for (old, new) in zip(existingUrgent, nextUrgent) {
      if old.id != new.id
        || old.status != new.status
        || old.permissionRequestId != new.permissionRequestId
        || old.permissionCommand != new.permissionCommand
        || old.permissionResponseState != new.permissionResponseState
      {
        return .urgent
      }
    }

    if existing.totalCount != next.totalCount || counts.unread != nextCounts.unread {
      return .nonUrgent
    }
    if existing.items.count != next.items.count {
      return .nonUrgent
    }
    for (old, new) in zip(existing.items, next.items) {
      if old.id != new.id || old.status != new.status || old.title != new.title {
        return .nonUrgent
      }
      if !iconsSemanticallyEqual(existing: old, next: new) {
        return .nonUrgent
      }
    }
    return .none
  }

  static func decideUpdate(
    existing: ContentSnapshot,
    next: ContentSnapshot,
    existingLifecycle: ActivityLifecycle,
    staleDate: Date?,
    now: Date,
    lastUpdateAt: Date?,
    inBackground: Bool,
    flushingForBackground: Bool,
    coalesceInterval: TimeInterval = foregroundCoalesceInterval
  ) -> UpdateDecision {
    let urgency = classifyChange(existing: existing, next: next)
    let isStale = existingLifecycle == .stale
    let needsStale = needsStaleRefresh(staleDate: staleDate, now: now)

    if urgency == .none && !isStale && !needsStale {
      return .skip
    }
    if urgency == .urgent || isStale {
      return .updateNow
    }
    if flushingForBackground {
      return .updateNow
    }
    if inBackground {
      return .skip
    }
    if let lastUpdateAt {
      let elapsed = now.timeIntervalSince(lastUpdateAt)
      if elapsed < coalesceInterval {
        return .deferUpdate(after: max(0.5, coalesceInterval - elapsed))
      }
    }
    return .updateNow
  }

  private static func isUrgentStatus(_ status: String) -> Bool {
    status == "permission" || status == "question" || status == "running"
  }

  private static func iconsSemanticallyEqual(
    existing: ItemSnapshot,
    next: ItemSnapshot
  ) -> Bool {
    let oldKind = normalizeAgentLogoKind(existing.agentLogoKind)
    let newKind = normalizeAgentLogoKind(next.agentLogoKind)
    if oldKind == newKind {
      if knownRenderedLogoKinds.contains(newKind) {
        return true
      }
      return existing.agentLogoText == next.agentLogoText
    }
    // Upstream CLI pushes map non-enumerated agent brands (e.g. antigravity/kimi/pi/grok)
    // to the generic "agent" kind. Do not trigger a host update purely to fight that push;
    // the richer brand icon will land automatically on the next meaningful state change.
    if oldKind == "agent" && knownRenderedLogoKinds.contains(newKind) {
      return true
    }
    return false
  }
}
