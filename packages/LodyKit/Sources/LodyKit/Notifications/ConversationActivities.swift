@preconcurrency import ActivityKit
import Foundation
@preconcurrency import OneSignalLiveActivities

/// Serialize ActivityKit writes while coalescing catalog changes during an in-flight update.
@MainActor
final class ConversationActivities {
  typealias Attributes = LodyConversationLiveActivityAttributes
  /// Live Activities and their Dynamic Island/lock-screen UI require iOS 17;
  /// earlier systems disable the feature entirely so settings can hide it.
  static var supported: Bool {
    if #available(iOS 17.0, *) { return true }
    return false
  }

  private var pending = false
  private var worker: Task<Void, Never>?

  func refresh() {
    pending = true
    guard worker == nil else { return }
    worker = Task {
      while pending {
        pending = false
        await reconcile()
        if pending {
          try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
      }
      worker = nil
    }
  }

  private func reconcile() async {
    let list = SessionPublished.state()
    let workspace = list.workspace
    let activities = Activity<Attributes>.activities
    let activitiesById = Dictionary(uniqueKeysWithValues: activities.map { ($0.id, $0) })
    let context = ConversationActivityPolicy.ReconcileContext(
      supported: Self.supported,
      preferenceEnabled: LodyPreferences.liveActivitiesEnabled,
      systemAuthorized: ActivityAuthorizationInfo().areActivitiesEnabled,
      userId: list.userId,
      workspaceId: list.workspaceId,
      workspaceMode: Self.policyWorkspaceMode(workspace?.resolvedMode),
      loading: list.loading
    )
    let descriptors = activities.map { activity in
      ConversationActivityPolicy.ExistingActivity(
        id: activity.id,
        activityId: activity.attributes.activityId,
        workspaceId: activity.attributes.workspaceId,
        lifecycle: Self.policyLifecycle(activity.activityState),
        workspaceMode: Self.policyWorkspaceMode(WorkspaceModePins.shared.mode(activity.attributes.workspaceId))
      )
    }

    switch ConversationActivityPolicy.planExisting(descriptors, context: context) {
    case .disabled(let endIds), .deferReconcile(let endIds):
      for id in endIds {
        await activitiesById[id]?.end(nil, dismissalPolicy: .immediate)
        if pending { return }
      }
      return
    case .ready(let keepId, let endIds, let endedSummaryIds):
      for id in endIds {
        await activitiesById[id]?.end(nil, dismissalPolicy: .immediate)
        if pending { return }
      }
      guard let workspace else { return }
      let existing = keepId.flatMap { activitiesById[$0] }
      let state = Self.summary(list)
      let activeCount = state.statusCounts.running + state.statusCounts.permission + state.statusCounts.question
      switch ConversationActivityPolicy.endStrategy(
        activeCount: activeCount,
        hasItems: !state.items.isEmpty,
        hasActiveActivity: existing != nil
      ) {
      case .dismissImmediately:
        await existing?.end(nil, dismissalPolicy: .immediate)
        for id in endedSummaryIds {
          await activitiesById[id]?.end(nil, dismissalPolicy: .immediate)
        }
        return
      case .keepCompletedSummary:
        // Keep the completed/unread summary visible on the Lock Screen via `.default` dismissal
        // while ending the active Dynamic Island session when no work is actively running.
        await existing?.end(ActivityContent(state: state, staleDate: nil), dismissalPolicy: .default)
        for id in endedSummaryIds {
          await activitiesById[id]?.end(nil, dismissalPolicy: .immediate)
        }
        return
      case .preserveEndedSummary:
        return
      case .none:
        for id in endedSummaryIds {
          await activitiesById[id]?.end(nil, dismissalPolicy: .immediate)
          if pending { return }
        }
      }

      let nowDate = Date()
      let content = ActivityContent(
        state: state,
        staleDate: nowDate.addingTimeInterval(Attributes.defaultStaleInterval)
      )
      if let existing {
        let old = existing.content.state
        let needsUpdate = old.items != state.items
          || old.statusCounts != state.statusCounts
          || existing.activityState == .stale
          || ConversationActivityPolicy.needsStaleRefresh(staleDate: existing.content.staleDate, now: nowDate)
        if needsUpdate {
          await existing.update(content)
        }
      } else {
        let id = context.expectedActivityId
        let attributes = Attributes(
          activityId: id,
          workspaceId: workspace.id,
          workspaceName: workspace.name,
          onesignal: .create(activityId: id)
        )
        do {
          let created = try Activity.request(attributes: attributes, content: content, pushType: .token)
          PushNotifications.shared.registerLiveActivity(created)
        } catch {
          DiagnosticsStore.shared.record("notification", "activity_start_failed")
        }
      }
    }
  }

  private static func policyWorkspaceMode(_ mode: WorkspaceContentMode?) -> ConversationActivityPolicy.WorkspaceMode {
    switch mode {
    case .plaintext:
      return .plaintext
    case .e2ee:
      return .e2ee
    case .unknown, .none:
      return .unknown
    }
  }

  private static func policyLifecycle(_ state: ActivityState) -> ConversationActivityPolicy.ActivityLifecycle {
    if state == .active { return .active }
    if state == .stale { return .stale }
    if state == .ended { return .ended }
    if state == .dismissed { return .dismissed }
    // Preserve newer pre-active states (e.g. `.pending` on iOS 26+) without breaking older SDKs.
    return .active
  }

  static func summary(_ list: SessionListState) -> Attributes.ContentState {
    var counts = Attributes.ContentState.StatusCounts(permission: 0, question: 0, running: 0, unread: 0)
    let now = Date().timeIntervalSince1970 * 1000
    var rows: [(Int, SessionItem, LodyConversationActivityStatus)] = []
    for session in list.catalog.sessions where !session.archived && session.userId == list.userId {
      switch SessionState(session) {
      case .attention where session.status == "requestPermission":
        counts.permission += 1
        rows.append((1, session, .permission))
      case .attention:
        counts.question += 1
        rows.append((0, session, .question))
      case .live:
        counts.running += 1
        rows.append((2, session, .running))
      default:
        guard SessionRows.isUnread(session) else { continue }
        counts.unread += 1
        rows.append((3, session, .unread))
      }
    }
    func stamp(_ session: SessionItem) -> Double { session.activityAt.isFinite ? session.activityAt : 0 }
    rows.sort {
      if $0.0 != $1.0 { return $0.0 < $1.0 }
      if stamp($0.1) != stamp($1.1) { return stamp($0.1) > stamp($1.1) }
      return $0.1.id < $1.1.id
    }
    let items = rows.prefix(4).map { _, session, status in
      let kind = LodyAgentIcon.liveActivityLogoKind(for: session.agentType)
      return Attributes.ConversationItem(id: session.id, status: status, statusLabel: status.rawValue,
        agentLogoKind: kind, agentLogoText: String(kind.prefix(2)).uppercased(),
        title: String(session.title.prefix(96)), updatedAt: stamp(session),
        updatedAtLabel: LodyRelativeTime.compact(session.activityAt, now: now))
    }
    var state = Attributes.ContentState(totalCount: rows.count, statusCounts: counts, items: items, updatedAt: now)
    while !state.items.isEmpty, (try? JSONEncoder().encode(state).count) ?? Int.max > 4000 {
      state.items.removeLast()
    }
    return state
  }
}
