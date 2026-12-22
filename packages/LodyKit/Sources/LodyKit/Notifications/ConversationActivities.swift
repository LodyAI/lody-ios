@preconcurrency import ActivityKit
import Foundation
@preconcurrency import OneSignalLiveActivities

/// Serialize ActivityKit writes while coalescing catalog changes, avoiding redundant updates
/// during streaming, and preserving remote-push / AppIntent state across foreground/background handoff.
@MainActor
final class ConversationActivities {
  typealias Attributes = LodyConversationLiveActivityAttributes
  /// Live Activities and their Dynamic Island/lock-screen UI require iOS 17;
  /// earlier systems disable the feature entirely so settings can hide it.
  static var supported: Bool {
    if #available(iOS 17.0, *) { return true }
    return false
  }

  private static let postResumeSyncGraceInterval: TimeInterval = 10

  private struct FastSkipKey: Equatable {
    let userId: String
    let workspaceId: String
    let workspaceMode: ConversationActivityPolicy.WorkspaceMode
    let contentAccess: ConversationActivityPolicy.ContentAccess
    let loading: Bool
    let connected: Bool
    let catalogRevision: Int?
    let pendingSessionIds: [String]
    let preferenceEnabled: Bool
    let inBackground: Bool
    let activityIds: [String]
    let activityStates: [ConversationActivityPolicy.ActivityLifecycle]
    let activityAccess: [ConversationActivityPolicy.ContentAccess]
    let activityUpdatedAts: [Double]
  }

  private var pending = false
  private var pendingRedraw = false
  private var pendingBackgroundFlush = false
  private var backgroundLease: ActivityBackgroundLease?
  private var worker: Task<Void, Never>?
  private var sleepTask: Task<Void, Never>?
  private var deferredTask: Task<Void, Never>?
  private var hasDeferredUpdate = false
  private var lastUpdateAt: Date?
  private var inBackground = false
  private var resumeCatalogRevision: Int?
  private var resumedAt: Date?
  private var sawLoadingAfterResume = false
  private var waitingForPostResumeCatalogSync = false
  private var lastSkippedKey: FastSkipKey?

  func refresh() {
    scheduleReconcile(flushingForBackground: false)
  }

  /// Re-renders live activities with their current content so the mark follows the app icon.
  /// Runs on the serialized worker after reconcile so it never replays content over a newer write.
  func redrawMark() {
    pendingRedraw = true
    scheduleReconcile(flushingForBackground: false)
  }

  func handleDidBecomeActive() {
    inBackground = false
    lastSkippedKey = nil
    let list = SessionPublished.state()
    if !Activity<Attributes>.activities.isEmpty {
      resumeCatalogRevision = list.catalogRevision
      resumedAt = Date()
      sawLoadingAfterResume = list.loading
      waitingForPostResumeCatalogSync = true
    } else {
      clearPostResumeSyncWait()
    }
    scheduleReconcile(flushingForBackground: false)
  }

  func handleDidEnterBackground() {
    inBackground = true
    lastSkippedKey = nil
    guard hasDeferredUpdate || pending else { return }
    deferredTask?.cancel()
    deferredTask = nil
    hasDeferredUpdate = false
    if backgroundLease == nil {
      backgroundLease = ActivityBackgroundLease(name: "Flush Live Activity before background")
    }
    // Wake the serialized worker immediately if it is between coalesce iterations.
    sleepTask?.cancel()
    scheduleReconcile(flushingForBackground: true)
  }

  private func clearPostResumeSyncWait() {
    resumeCatalogRevision = nil
    resumedAt = nil
    sawLoadingAfterResume = false
    waitingForPostResumeCatalogSync = false
  }

  private func scheduleReconcile(flushingForBackground: Bool) {
    pending = true
    if flushingForBackground {
      pendingBackgroundFlush = true
    }
    guard worker == nil else { return }
    worker = Task { [weak self] in
      guard let self else { return }
      while self.pending {
        self.pending = false
        let flush = self.pendingBackgroundFlush
        self.pendingBackgroundFlush = false
        await self.reconcile(flushingForBackground: flush)
        if self.pendingRedraw {
          self.pendingRedraw = false
          for activity in Activity<Attributes>.activities where activity.activityState == .active || activity.activityState == .stale {
            // ActivityKit may drop an update whose content is unchanged, so nudge the stale date.
            let content = activity.content
            await activity.update(ActivityContent(
              state: content.state,
              staleDate: content.staleDate?.addingTimeInterval(1),
              relevanceScore: content.relevanceScore
            ))
          }
        }
        if self.pending && !self.pendingBackgroundFlush {
          let sleeper = Task<Void, Never> {
            _ = try? await Task.sleep(nanoseconds: 1_000_000_000)
          }
          self.sleepTask = sleeper
          await sleeper.value
          self.sleepTask = nil
        }
      }
      self.backgroundLease?.end()
      self.backgroundLease = nil
      self.worker = nil
    }
  }

  private func scheduleDeferredFlush(after delay: TimeInterval) {
    hasDeferredUpdate = true
    guard deferredTask == nil else { return }
    let nanos = UInt64(max(0.5, delay) * 1_000_000_000)
    deferredTask = Task { [weak self] in
      do {
        try await Task.sleep(nanoseconds: nanos)
      } catch {
        return
      }
      guard let self else { return }
      self.deferredTask = nil
      self.hasDeferredUpdate = false
      self.lastSkippedKey = nil
      self.scheduleReconcile(flushingForBackground: false)
    }
  }

  private func cancelDeferredFlush() {
    deferredTask?.cancel()
    deferredTask = nil
    hasDeferredUpdate = false
  }

  private func reconcile(flushingForBackground: Bool) async {
    // Before the saved session is read, no account looks the same as signed out.
    // `LodyApplication` refreshes again once it is known.
    guard AuthSession.shared.snapshot.localReady else { return }
    let list = SessionPublished.state()
    let nowDate = Date()
    if waitingForPostResumeCatalogSync {
      if list.loading {
        sawLoadingAfterResume = true
      }
      let revisionChanged = list.catalogRevision != resumeCatalogRevision
      let loadingSettled = sawLoadingAfterResume && !list.loading
      let graceElapsed = resumedAt.map { nowDate.timeIntervalSince($0) >= Self.postResumeSyncGraceInterval } ?? true
      if revisionChanged || loadingSettled || graceElapsed || !list.pendingSessionIds.isEmpty {
        clearPostResumeSyncWait()
      }
    }

    let workspace = list.workspace
    let activities = Activity<Attributes>.activities
    let workspaceMode = Self.policyWorkspaceMode(workspace?.resolvedMode)
    let contentAccess = ConversationActivityPolicy.contentAccess(
      mode: workspaceMode,
      e2eeState: E2EESessionStore.shared.state(for: list.workspaceId),
      showsEncryptedContent: SealedNotificationPreference.showContent,
      catalogSynced: list.syncedAt != nil
    )
    let activityAccess = activities.map { activity in
      ConversationActivityPolicy.contentAccess(
        mode: Self.policyWorkspaceMode(WorkspaceModePins.shared.mode(activity.attributes.workspaceId)),
        e2eeState: E2EESessionStore.shared.state(for: activity.attributes.workspaceId),
        showsEncryptedContent: SealedNotificationPreference.showContent
      )
    }
    let preferenceEnabled = LodyPreferences.liveActivitiesEnabled
    let lifecycles = activities.map { Self.policyLifecycle($0.activityState) }

    let anyStaleRefreshDue = activities.contains { activity in
      let lifecycle = Self.policyLifecycle(activity.activityState)
      guard lifecycle == .active || lifecycle == .stale else { return false }
      return lifecycle == .stale
        || ConversationActivityPolicy.needsStaleRefresh(staleDate: activity.content.staleDate, now: nowDate)
    }
    let skipKey = FastSkipKey(
      userId: list.userId,
      workspaceId: list.workspaceId,
      workspaceMode: workspaceMode,
      contentAccess: contentAccess,
      loading: list.loading,
      connected: list.connected,
      catalogRevision: list.catalogRevision,
      pendingSessionIds: list.pendingSessionIds,
      preferenceEnabled: preferenceEnabled,
      inBackground: inBackground,
      activityIds: activities.map(\.id),
      activityStates: lifecycles,
      activityAccess: activityAccess,
      activityUpdatedAts: activities.map { $0.content.state.updatedAt }
    )
    if !flushingForBackground, !hasDeferredUpdate, !anyStaleRefreshDue, lastSkippedKey == skipKey {
      return
    }

    let activitiesById = Dictionary(uniqueKeysWithValues: activities.map { ($0.id, $0) })
    let context = ConversationActivityPolicy.ReconcileContext(
      supported: Self.supported,
      preferenceEnabled: preferenceEnabled,
      systemAuthorized: ActivityAuthorizationInfo().areActivitiesEnabled,
      userId: list.userId,
      workspaceId: list.workspaceId,
      workspaceMode: workspaceMode,
      contentAccess: contentAccess,
      loading: list.loading
    )
    let descriptors = activities.indices.map { index in
      ConversationActivityPolicy.ExistingActivity(
        id: activities[index].id,
        activityId: activities[index].attributes.activityId,
        workspaceId: activities[index].attributes.workspaceId,
        lifecycle: lifecycles[index],
        contentAccess: activityAccess[index]
      )
    }

    switch ConversationActivityPolicy.planExisting(descriptors, context: context) {
    case .disabled(let endIds), .deferReconcile(let endIds):
      cancelDeferredFlush()
      lastSkippedKey = nil
      for id in endIds {
        await activitiesById[id]?.end(nil, dismissalPolicy: .immediate)
        if pending { return }
      }
      if endIds.isEmpty {
        lastSkippedKey = skipKey
      }
      return
    case .ready(let keepId, let endIds, let endedSummaryIds):
      for id in endIds {
        await activitiesById[id]?.end(nil, dismissalPolicy: .immediate)
        if pending { return }
      }
      guard let workspace else { return }
      let existing = keepId.flatMap { activitiesById[$0] }
      let nowMs = nowDate.timeIntervalSince1970 * 1000

      // When an existing activity is live, avoid clobbering a fresher remote push or
      // AppIntent update with offline or pre-resume cached catalog data.
      if let existing, existing.activityState != .stale {
        let catalogStale = ConversationActivityPolicy.isCatalogStaleRelativeToExisting(
          existingUpdatedAtMs: existing.content.state.updatedAt,
          catalogSyncedAtMs: list.syncedAt.map(Double.init),
          connected: list.connected,
          nowMs: nowMs,
          waitingForPostResumeCatalogSync: waitingForPostResumeCatalogSync
        )
        if catalogStale {
          lastSkippedKey = skipKey
          return
        }
      }

      let existingSnapshot = existing.map { Self.snapshot($0.content.state) }
      let state = Self.summary(
        list,
        existingItems: existingSnapshot?.items ?? [],
        now: nowMs
      )
      let activeCount = state.statusCounts.running + state.statusCounts.permission + state.statusCounts.question
      switch ConversationActivityPolicy.endStrategy(
        activeCount: activeCount,
        hasItems: !state.items.isEmpty,
        hasActiveActivity: existing != nil
      ) {
      case .dismissImmediately:
        cancelDeferredFlush()
        lastSkippedKey = nil
        await existing?.end(nil, dismissalPolicy: .immediate)
        for id in endedSummaryIds {
          await activitiesById[id]?.end(nil, dismissalPolicy: .immediate)
        }
        return
      case .keepCompletedSummary:
        cancelDeferredFlush()
        lastSkippedKey = nil
        let bounded = Self.boundingPayloadSize(state)
        // Keep the completed/unread summary visible on the Lock Screen via `.default` dismissal
        // while ending the active Dynamic Island session when no work is actively running.
        await existing?.end(ActivityContent(state: bounded, staleDate: nil), dismissalPolicy: .default)
        for id in endedSummaryIds {
          await activitiesById[id]?.end(nil, dismissalPolicy: .immediate)
        }
        return
      case .preserveEndedSummary:
        cancelDeferredFlush()
        lastSkippedKey = skipKey
        return
      case .none:
        for id in endedSummaryIds {
          await activitiesById[id]?.end(nil, dismissalPolicy: .immediate)
          if pending { return }
        }
      }

      if let existing, let existingSnapshot {
        let nextSnapshot = Self.snapshot(state)
        let decision = ConversationActivityPolicy.decideUpdate(
          existing: existingSnapshot,
          next: nextSnapshot,
          existingLifecycle: Self.policyLifecycle(existing.activityState),
          staleDate: existing.content.staleDate,
          now: nowDate,
          lastUpdateAt: lastUpdateAt,
          inBackground: inBackground,
          flushingForBackground: flushingForBackground
        )
        switch decision {
        case .skip:
          lastSkippedKey = skipKey
          return
        case .deferUpdate(let delay):
          scheduleDeferredFlush(after: delay)
          return
        case .updateNow:
          cancelDeferredFlush()
          lastSkippedKey = nil
          let bounded = Self.boundingPayloadSize(state)
          let content = ActivityContent(
            state: bounded,
            staleDate: nowDate.addingTimeInterval(Attributes.defaultStaleInterval)
          )
          await existing.update(content)
          lastUpdateAt = nowDate
        }
      } else {
        // Avoid starting a brand-new host Live Activity while already backgrounded;
        // APNs push-to-start owns background starts.
        guard !inBackground else {
          lastSkippedKey = skipKey
          return
        }
        cancelDeferredFlush()
        lastSkippedKey = nil
        let bounded = Self.boundingPayloadSize(state)
        let content = ActivityContent(
          state: bounded,
          staleDate: nowDate.addingTimeInterval(Attributes.defaultStaleInterval)
        )
        let id = context.expectedActivityId
        let attributes = Attributes(
          activityId: id,
          workspaceId: workspace.id,
          workspaceName: workspace.name,
          onesignal: .create(activityId: id)
        )
        do {
          let created = try Activity.request(attributes: attributes, content: content, pushType: .token)
          lastUpdateAt = nowDate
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

  private static func snapshot(_ state: Attributes.ContentState) -> ConversationActivityPolicy.ContentSnapshot {
    ConversationActivityPolicy.ContentSnapshot(
      totalCount: state.totalCount,
      statusCounts: ConversationActivityPolicy.StatusCountsSnapshot(
        permission: state.statusCounts.permission,
        question: state.statusCounts.question,
        running: state.statusCounts.running,
        unread: state.statusCounts.unread
      ),
      items: state.items.map { item in
        ConversationActivityPolicy.ItemSnapshot(
          id: item.id,
          status: item.status.rawValue,
          agentLogoKind: item.agentLogoKind,
          agentLogoText: item.agentLogoText,
          title: item.title,
          permissionRequestId: item.permissionRequestId,
          permissionCommand: item.permissionCommand,
          permissionResponseState: item.permissionResponseState?.rawValue,
          updatedAt: item.updatedAt
        )
      },
      updatedAt: state.updatedAt
    )
  }

  static func summary(_ list: SessionListState) -> Attributes.ContentState {
    boundingPayloadSize(summary(list, existingItems: [], now: Date().timeIntervalSince1970 * 1000))
  }

  private static func summary(
    _ list: SessionListState,
    existingItems: [ConversationActivityPolicy.ItemSnapshot],
    now: Double
  ) -> Attributes.ContentState {
    var counts = Attributes.ContentState.StatusCounts(permission: 0, question: 0, running: 0, unread: 0)
    var candidates: [ConversationActivityPolicy.CandidateRow] = []
    var sessionsById: [String: (SessionItem, LodyConversationActivityStatus)] = [:]

    func stamp(_ session: SessionItem) -> Double { session.activityAt.isFinite ? session.activityAt : 0 }

    for session in list.catalog.sessions where !session.archived && session.userId == list.userId {
      let priority: Int
      let status: LodyConversationActivityStatus
      switch SessionState(session) {
      case .attention where session.status == "requestPermission":
        counts.permission += 1
        priority = 1
        status = .permission
      case .attention:
        counts.question += 1
        priority = 0
        status = .question
      case .live:
        counts.running += 1
        priority = 2
        status = .running
      default:
        guard SessionRows.isUnread(session) else { continue }
        counts.unread += 1
        priority = 3
        status = .unread
      }
      candidates.append(
        ConversationActivityPolicy.CandidateRow(
          id: session.id,
          status: status.rawValue,
          priority: priority,
          activityAt: stamp(session)
        )
      )
      sessionsById[session.id] = (session, status)
    }

    let ordered = ConversationActivityPolicy.stabilizeOrder(
      candidates: candidates,
      existingItems: existingItems,
      limit: 4
    )
    let rawSnapshots: [ConversationActivityPolicy.ItemSnapshot] = ordered.compactMap { row in
      guard let (session, status) = sessionsById[row.id] else { return nil }
      let kind = LodyAgentIcon.liveActivityLogoKind(for: session.agentType)
      return ConversationActivityPolicy.ItemSnapshot(
        id: session.id,
        status: status.rawValue,
        agentLogoKind: kind,
        agentLogoText: String(kind.prefix(2)).uppercased(),
        title: String(session.title.prefix(96)),
        updatedAt: stamp(session)
      )
    }
    let mergedSnapshots = ConversationActivityPolicy.preservingPermissionMetadata(
      into: rawSnapshots,
      from: existingItems
    )
    let items: [Attributes.ConversationItem] = mergedSnapshots.compactMap { snap in
      guard let (session, status) = sessionsById[snap.id] else { return nil }
      let responseState = snap.permissionResponseState.flatMap(LodyPermissionResponseState.init(rawValue:))
      return Attributes.ConversationItem(
        id: snap.id,
        status: status,
        statusLabel: status.rawValue,
        permissionRequestId: snap.permissionRequestId,
        permissionCommand: snap.permissionCommand,
        permissionResponseState: responseState,
        agentLogoKind: snap.agentLogoKind,
        agentLogoText: snap.agentLogoText,
        title: snap.title,
        updatedAt: snap.updatedAt,
        updatedAtLabel: LodyRelativeTime.compact(session.activityAt, now: now)
      )
    }
    let anchorUpdatedAt = list.syncedAt.map(Double.init) ?? now
    return Attributes.ContentState(
      totalCount: candidates.count,
      statusCounts: counts,
      items: items,
      updatedAt: anchorUpdatedAt
    )
  }

  private static func boundingPayloadSize(_ state: Attributes.ContentState) -> Attributes.ContentState {
    var bounded = state
    while !bounded.items.isEmpty, (try? JSONEncoder().encode(bounded).count) ?? Int.max > 4000 {
      bounded.items.removeLast()
    }
    return bounded
  }
}
