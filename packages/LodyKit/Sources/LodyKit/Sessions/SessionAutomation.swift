import Foundation
import LodyCore

extension RuntimeContract.AutomationWait {
  /// Whether the daemon is actively polling this wait (drives periodic refresh and 10s countdown ticks).
  var isPollingActive: Bool {
    state == "waiting" || state == "checking"
  }
}

/// Pure presentation helpers mirroring Web `session-continuation.ts` and `session-auto-delivery.tsx`.
enum SessionAutomationPresentation {
  private static let nowSoonMs: Double = 5_000
  private static let dayMs: Double = 24 * 60 * 60_000

  static let defaultAutoDeliverOptions = RuntimeContract.AutomationAutoDeliverOptions(
    fixCi: true,
    resolveConflicts: true,
    merge: true,
    mergeMethod: .auto
  )

  private enum WaitPhase {
    case waiting
    case matched
    case failed
    case expired
    case cancelled
    case unknown

    init(state: String, continuation: ContinuationState?) {
      let normalized = state == "checking" ? "waiting" : state
      if normalized == "matched", continuation == .failed {
        self = .failed
      } else if normalized == "matched", continuation == .cancelled || continuation == .superseded {
        self = .cancelled
      } else {
        switch normalized {
        case "waiting": self = .waiting
        case "matched": self = .matched
        case "failed": self = .failed
        case "expired": self = .expired
        case "cancelled": self = .cancelled
        default: self = .unknown
        }
      }
    }
  }

  private enum ContinuationState: String {
    case queued
    case running
    case blocked
    case settled
    case failed
    case cancelled
    case superseded
  }

  private static func threadCached<T: AnyObject>(_ key: String, make: () -> T) -> T {
    if let cached = Thread.current.threadDictionary[key] as? T { return cached }
    let created = make()
    Thread.current.threadDictionary[key] = created
    return created
  }

  private static func relativeFormatter() -> RelativeDateTimeFormatter {
    threadCached("lody.automation.relativeDateFormatter") {
      let formatter = RelativeDateTimeFormatter()
      formatter.unitsStyle = .abbreviated
      return formatter
    }
  }

  private static func absoluteFormatter() -> DateFormatter {
    threadCached("lody.automation.absoluteDateFormatter") {
      let formatter = DateFormatter()
      formatter.dateStyle = .short
      formatter.timeStyle = .short
      return formatter
    }
  }

  static func localized(_ key: String) -> String {
    String(localized: String.LocalizationValue(key), bundle: .lody)
  }

  static func shortPrLabel(_ url: String) -> String {
    if let range = url.range(of: #"/([^/]+/[^/]+)/pull/(\d+)"#, options: .regularExpression) {
      let matched = String(url[range]).dropFirst()
      let parts = matched.split(separator: "/")
      if parts.count >= 4 {
        return "\(parts[0])/\(parts[1])#\(parts[3])"
      }
    }
    if let range = url.range(of: #"/([^/]+/[^/]+)/-/merge_requests/(\d+)"#, options: .regularExpression) {
      let matched = String(url[range]).dropFirst()
      let parts = matched.split(separator: "/")
      if parts.count >= 5 {
        return "\(parts[0])/\(parts[1])!\(parts[4])"
      }
    }
    return url
  }

  static func autoDeliveryBlockReasonLabel(_ blockReason: String) -> String? {
    let key = "session.automation.autoDelivery.blockReason.\(blockReason)"
    let translated = localized(key)
    return translated == key ? nil : translated
  }

  static func autoDeliveryStallReasonLabel(_ status: SessionAutoDelivery) -> String {
    let reason = status.reason ?? "request_failed"
    if reason == "request_blocked" {
      if let blockReason = status.blockReason, !blockReason.isEmpty {
        if let translated = autoDeliveryBlockReasonLabel(blockReason) {
          return translated
        }
        let fallback = localized("session.automation.autoDelivery.reason.request_blocked")
        return "\(fallback) (\(blockReason))"
      }
      return localized("session.automation.autoDelivery.reason.request_blocked")
    }
    let key = "session.automation.autoDelivery.reason.\(reason)"
    let translated = localized(key)
    return translated == key ? reason : translated
  }

  static func autoDeliveryStatusLabel(_ status: SessionAutoDelivery) -> String {
    switch status.state {
    case .pr:
      return localized("session.automation.autoDelivery.state.pr")
    case .ci:
      return localized("session.automation.autoDelivery.state.ci")
    case .fix:
      return String(format: localized("session.automation.autoDelivery.state.fix"), status.attempt ?? 1)
    case .conflict:
      return String(format: localized("session.automation.autoDelivery.state.conflict"), status.attempt ?? 1)
    case .merge:
      return localized("session.automation.autoDelivery.state.merge")
    case .ready:
      return localized("session.automation.autoDelivery.state.ready")
    case .merged:
      return localized("session.automation.autoDelivery.state.merged")
    case .stalled:
      return String(format: localized("session.automation.autoDelivery.state.stalled"), autoDeliveryStallReasonLabel(status))
    case .unknown(let raw):
      return raw
    }
  }

  static func autoDeliveryNote(_ status: SessionAutoDelivery, busy: Bool = false) -> ChatAutomationNoteItem {
    let baseTitle = localized("session.automation.autoDelivery.title")
    let title: String
    if let total = status.prTotal, total > 1 {
      title = "\(baseTitle) (\(status.prIndex ?? 1)/\(total))"
    } else {
      title = baseTitle
    }
    let tone: ChatAutomationTone
    let symbol: String
    switch status.state {
    case .stalled:
      tone = .attention
      symbol = "exclamationmark.triangle"
    case .fix, .conflict, .merge:
      tone = .active
      symbol = "paperplane"
    case .merged:
      tone = .calm
      symbol = "checkmark.circle"
    case .pr, .ci, .ready, .unknown:
      tone = .calm
      symbol = "paperplane"
    }
    return ChatAutomationNoteItem(
      id: "auto-delivery",
      kind: .autoDelivery(status),
      tone: tone,
      symbolName: symbol,
      title: title,
      detail: autoDeliveryStatusLabel(status),
      timeText: nil,
      isStoppedNudge: status.isStoppedNudge,
      canCancel: !status.isMerged,
      busy: busy
    )
  }

  static func nextCheckText(atMs: Double, nowMs: Double) -> String {
    let remaining = atMs - nowMs
    if remaining <= nowSoonMs {
      return localized("session.automation.continuation.soon")
    }
    if remaining < dayMs {
      return relativeFormatter().localizedString(fromTimeInterval: remaining / 1000)
    }
    return formatAbsoluteDate(ms: atMs)
  }

  static func formatAbsoluteDate(ms: Double) -> String {
    absoluteFormatter().string(from: Date(timeIntervalSince1970: ms / 1000))
  }

  struct WaitDescriptor: Equatable {
    let tone: ChatAutomationTone
    let symbolName: String
    let title: String
    let detailKey: String
    let detail: String
    let timeText: String?
    let isStoppedNudge: Bool
    let canCancel: Bool
  }

  static func describeWait(
    _ wait: RuntimeContract.AutomationWait,
    nowMs: Double,
    statusUnavailable: Bool
  ) -> WaitDescriptor? {
    let continuation = wait.continuation.flatMap { ContinuationState(rawValue: $0.state) }
    let phase = WaitPhase(state: wait.state, continuation: continuation)
    if phase == .expired || phase == .cancelled { return nil }
    if phase == .matched, continuation == .settled { return nil }

    let trimmedReason = wait.reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let title = trimmedReason.isEmpty ? localized("session.automation.continuation.fallbackTitle") : trimmedReason
    let isStoppedBlock = continuation == .blocked && wait.continuation?.reason == "target_stopped"

    let tone: ChatAutomationTone
    let detailKey: String
    let timeText: String?
    let canCancel: Bool

    switch phase {
    case .failed:
      tone = .attention
      detailKey = "session.automation.continuation.detail.failed"
      timeText = nil
      canCancel = true
    case .unknown:
      tone = .calm
      detailKey = "session.automation.continuation.detail.sourceUnknown"
      timeText = nil
      canCancel = true
    case .waiting:
      tone = .calm
      detailKey = statusUnavailable
        ? "session.automation.continuation.detail.sourceUnknown"
        : "session.automation.continuation.detail.waiting"
      timeText = nextCheckText(atMs: wait.nextCheckAt, nowMs: nowMs)
      canCancel = true
    case .matched:
      timeText = nil
      if isStoppedBlock {
        tone = .attention
        detailKey = "session.automation.continuation.detail.blockedStopped"
        canCancel = true
      } else if statusUnavailable {
        tone = .attention
        detailKey = "session.automation.continuation.detail.blockedUnavailable"
        canCancel = true
      } else {
        switch continuation {
        case .running:
          tone = .active
          detailKey = "session.automation.continuation.detail.running"
          canCancel = false
        case .blocked:
          tone = .attention
          detailKey = "session.automation.continuation.detail.blockedUnavailable"
          canCancel = true
        case .queued:
          tone = .active
          detailKey = "session.automation.continuation.detail.queued"
          canCancel = true
        default:
          tone = .active
          detailKey = "session.automation.continuation.detail.deliveryUnknown"
          canCancel = false
        }
      }
    case .expired, .cancelled:
      return nil
    }

    let symbolName: String
    if detailKey == "session.automation.continuation.detail.deliveryUnknown" {
      symbolName = "clock"
    } else if tone == .attention {
      symbolName = "exclamationmark.triangle"
    } else if tone == .active {
      symbolName = "sun.max"
    } else {
      symbolName = "moon.stars"
    }

    let detail = statusUnavailable
      ? localized("session.automation.continuation.statusUnavailable")
      : localized(detailKey)

    return WaitDescriptor(
      tone: tone,
      symbolName: symbolName,
      title: title,
      detailKey: detailKey,
      detail: detail,
      timeText: timeText,
      isStoppedNudge: !statusUnavailable && isStoppedBlock,
      canCancel: canCancel
    )
  }

  static func notes(
    autoDelivery: SessionAutoDelivery?,
    waits: [RuntimeContract.AutomationWait],
    statusUnavailable: Bool,
    nowMs: Double,
    busy: Bool = false
  ) -> [ChatAutomationNoteItem] {
    var result: [ChatAutomationNoteItem] = []
    if let autoDelivery {
      result.append(autoDeliveryNote(autoDelivery, busy: busy))
    }
    for wait in waits {
      guard let descriptor = describeWait(wait, nowMs: nowMs, statusUnavailable: statusUnavailable) else { continue }
      result.append(ChatAutomationNoteItem(
        id: "wait:\(wait.id)",
        kind: .continuation(wait, statusUnavailable: statusUnavailable),
        tone: descriptor.tone,
        symbolName: descriptor.symbolName,
        title: descriptor.title,
        detail: descriptor.detail,
        timeText: descriptor.timeText,
        isStoppedNudge: descriptor.isStoppedNudge,
        canCancel: descriptor.canCancel,
        busy: busy
      ))
    }
    return result
  }
}

@MainActor
struct SessionAutomationService {
  var call: @MainActor (_ params: RuntimeContract.SessionAutomationParams) async throws -> RuntimeContract.SessionAutomationResult
  var resumeCollaboration: @MainActor (_ workspaceId: String, _ sessionId: String) async throws -> Void

  init(
    call: @escaping @MainActor (_ params: RuntimeContract.SessionAutomationParams) async throws -> RuntimeContract.SessionAutomationResult,
    resumeCollaboration: @escaping @MainActor (_ workspaceId: String, _ sessionId: String) async throws -> Void = { workspaceId, sessionId in
      guard let runtime = DataRuntime.current, runtime.workspace == workspaceId else {
        throw OutboxError.scopeExpired
      }
      _ = try await runtime.perform(
        RuntimeContract.Calls.SetCollaborationStopped.self,
        .init(workspaceId: workspaceId, sessionId: sessionId, stopped: false)
      )
    }
  ) {
    self.call = call
    self.resumeCollaboration = resumeCollaboration
  }

  static var live: SessionAutomationService {
    SessionAutomationService(
      call: { params in
        guard let runtime = DataRuntime.current, runtime.workspace == params.workspaceId else {
          throw OutboxError.scopeExpired
        }
        return try await runtime.perform(RuntimeContract.Calls.SessionAutomation.self, params)
      }
    )
  }
}

/// Manages remote automation wait/settings polling and serialized mutations for one open Session,
/// mirroring Web `useLocalSessionContinuation`.
///
/// Invariants:
/// - **Generation fencing**: every target change increments `generation`, clears cached state,
///   and resets `inFlightMutations = 0; busy = false` so stale polls or mutations from a prior
///   session can never overwrite state or leak `busy = true`. A confirmed write still reaches its
///   own session and still reports a failure, since its sheet has already closed.
/// - **Visibility lifecycle**: `stop()` clears `visible = false` alongside cancelling timers so
///   returning to foreground always triggers a fresh read and resumes polling/countdown ticks.
/// - **Serialized mutations**: all writes (`cancelWait`, `configure`, `resumeCollaboration`)
///   execute strictly in FIFO order; a `configure` choice shows at once and failure restores the
///   last confirmed settings; failed mutations report an error toast and re-sync from
///   the host without auto-replaying.
@MainActor
final class SessionAutomationStore {
  struct Target: Equatable {
    let workspaceId: String
    let machineId: String
    let sessionId: String
    let userId: String
  }

  private enum DeliveryKey: Equatable {
    case none
    case active
    case merged

    init(_ autoDelivery: SessionAutoDelivery?) {
      guard let autoDelivery else { self = .none; return }
      self = autoDelivery.isMerged ? .merged : .active
    }
  }

  private let service: SessionAutomationService
  private let nowMs: @MainActor () -> Double
  private let sleepSeconds: @MainActor (Double) async throws -> Void
  private let showErrorToast: @MainActor (String) -> Void

  private(set) var target: Target?
  private(set) var visible = false
  private(set) var waits: [RuntimeContract.AutomationWait] = []
  private(set) var settings: RuntimeContract.AutomationSettings?
  private(set) var listError = false
  private(set) var settingsUnavailable = false
  private(set) var busy = false
  private var settingsLoaded = false
  /// What the computer last reported, for a choice that fails to go back to.
  private var confirmedSettings: RuntimeContract.AutomationSettings?
  private var pollTask: Task<Void, Never>?
  private var tickTask: Task<Void, Never>?
  private var mutationQueue: Task<Void, Never>?
  private var inFlightMutations = 0
  private var settingsEpoch = 0
  private var generation = 0
  private var lastAutoDeliveryKey: DeliveryKey = .none

  var onChange: (() -> Void)?

  init(
    service: SessionAutomationService = .live,
    nowMs: @escaping @MainActor () -> Double = { Date().timeIntervalSince1970 * 1000 },
    sleepSeconds: @escaping @MainActor (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
    showErrorToast: @escaping @MainActor (String) -> Void = { key in
      LodyToastOverlay.shared.show(message: SessionAutomationPresentation.localized(key), kind: .error)
    }
  ) {
    self.service = service
    self.nowMs = nowMs
    self.sleepSeconds = sleepSeconds
    self.showErrorToast = showErrorToast
  }

  deinit {
    pollTask?.cancel()
    tickTask?.cancel()
  }

  var supported: Bool { target != nil }

  func update(target nextTarget: Target?, visible nextVisible: Bool, autoDelivery: SessionAutoDelivery?) {
    let deliveryKey = DeliveryKey(autoDelivery)
    let deliveryChanged = deliveryKey != lastAutoDeliveryKey
    lastAutoDeliveryKey = deliveryKey

    let targetChanged = nextTarget != target
    let becameVisible = nextVisible && !visible
    target = nextTarget
    visible = nextVisible

    if targetChanged {
      generation += 1
      cancelTimers()
      waits = []
      settings = nil
      listError = false
      settingsUnavailable = false
      settingsLoaded = false
      confirmedSettings = nil
      inFlightMutations = 0
      busy = false
      onChange?()
    }

    guard nextTarget != nil, nextVisible else {
      cancelTimers()
      return
    }

    if targetChanged || becameVisible || deliveryChanged {
      refresh(includeSettings: true)
    }
  }

  func refresh(includeSettings: Bool = true) {
    guard let target, visible else { return }
    pollTask?.cancel()
    let currentGen = generation
    let shouldFetchSettings = includeSettings || !settingsLoaded
    pollTask = Task { @MainActor [weak self] in
      guard let self else { return }
      await self.readOnce(target: target, generation: currentGen, fetchSettings: shouldFetchSettings)
    }
  }

  func stop() {
    visible = false
    cancelTimers()
  }

  private func cancelTimers() {
    pollTask?.cancel()
    pollTask = nil
    tickTask?.cancel()
    tickTask = nil
  }

  func cancelWait(id: String) async -> Bool {
    await runSerializedMutation(refreshAfterSuccess: true) { [self] target in
      let result = try await self.service.call(.init(
        workspaceId: target.workspaceId,
        sessionId: target.sessionId,
        userId: target.userId,
        command: .cancel(.init(id: id))
      ))
      return result.ok
    } onFailure: { [self] current in
      if current { listError = true }
      showErrorToast("session.automation.continuation.cancelUnknown")
    }
  }

  func configure(_ patch: RuntimeContract.AutomationSettings) async -> Bool {
    guard target != nil else { return false }
    // The choice shows at once; the reply confirms it and a failure puts the old one back.
    settings = settings?.applying(patch)
    settingsEpoch += 1
    return await runSerializedMutation(refreshAfterSuccess: false) { [self] target in
      let result = try await self.service.call(.init(
        workspaceId: target.workspaceId,
        sessionId: target.sessionId,
        userId: target.userId,
        command: .configure(.init(settings: patch))
      ))
      guard result.ok else { return false }
      if self.target == target, let updated = result.settings {
        confirmedSettings = updated
        settingsLoaded = true
        // A later choice is still queued; its own reply settles what is shown.
        if inFlightMutations <= 1 {
          settings = updated
          settingsUnavailable = false
        }
      }
      return true
    } onFailure: { [self] current in
      showErrorToast("session.automation.continuation.settingsUnknown")
      guard current, inFlightMutations <= 1 else { return }
      settings = confirmedSettings
      settingsUnavailable = true
    }
  }

  func setAutoDeliver(_ options: RuntimeContract.AutomationAutoDeliverOptions?) async -> Bool {
    if let options {
      return await configure(.init(autoDeliverEnabled: true, autoDeliver: options))
    }
    return await configure(.init(autoDeliverEnabled: false))
  }

  /// Resumes collaboration on a stopped conversation tree (Web `setTreeCollaborationStopped(sessionId, false)`).
  func resumeCollaboration() async -> Bool {
    await runSerializedMutation(refreshAfterSuccess: true) { [self] target in
      try await self.service.resumeCollaboration(target.workspaceId, target.sessionId)
      return true
    } onFailure: { [self] _ in
      showErrorToast("session.relations.controlFailed")
    }
  }

  private func runSerializedMutation(
    refreshAfterSuccess: Bool,
    operation: @escaping @MainActor (Target) async throws -> Bool,
    /// `current` is false once the user has moved to another session.
    onFailure: @escaping @MainActor (_ current: Bool) -> Void
  ) async -> Bool {
    guard let target else { return false }
    let currentGen = generation
    inFlightMutations += 1
    busy = true
    onChange?()

    let previous = mutationQueue
    var outcome = false
    let task = Task { @MainActor [self] in
      await previous?.value
      outcome = (try? await operation(target)) ?? false
      let current = self.generation == currentGen && self.target == target
      if !outcome { onFailure(current) }
      guard current else { return }
      self.inFlightMutations = max(0, self.inFlightMutations - 1)
      if self.inFlightMutations == 0 {
        self.busy = false
      }
      self.onChange?()
      if !outcome || refreshAfterSuccess {
        self.refresh(includeSettings: true)
      }
    }
    mutationQueue = task
    await task.value
    return outcome
  }

  private func readOnce(target: Target, generation currentGen: Int, fetchSettings: Bool) async {
    let epoch = settingsEpoch
    let listTask = Task { @MainActor [service] in
      try await service.call(.init(
        workspaceId: target.workspaceId,
        sessionId: target.sessionId,
        userId: target.userId,
        command: .list(.init())
      ))
    }
    let settingsTask: Task<RuntimeContract.SessionAutomationResult?, Error>? = fetchSettings
      ? Task { @MainActor [service] in
          try await service.call(.init(
            workspaceId: target.workspaceId,
            sessionId: target.sessionId,
            userId: target.userId,
            command: .settings(.init())
          ))
        }
      : nil

    let listResult = try? await listTask.value
    let settingsResult = try? await settingsTask?.value
    guard !Task.isCancelled, self.generation == currentGen, self.target == target, self.visible else { return }

    let loadedWaits = (listResult?.ok == true) ? listResult?.waits : nil
    let loadedSettings = (fetchSettings && settingsResult?.ok == true) ? settingsResult?.settings : nil

    if let loadedWaits {
      waits = loadedWaits
      listError = false
    } else {
      listError = true
    }
    // A choice made since this read began is newer than what the read returned.
    let settingsFresh = epoch == settingsEpoch && inFlightMutations == 0
    if fetchSettings, !settingsFresh {
      // Its own reply settles the settings.
    } else if let loadedSettings {
      confirmedSettings = loadedSettings
      settings = loadedSettings
      settingsLoaded = true
      settingsUnavailable = false
    } else if fetchSettings {
      settingsUnavailable = true
    }
    updateTicker()
    onChange?()

    let settingsFailed = fetchSettings && settingsFresh && loadedSettings == nil
    if loadedWaits == nil || settingsFailed {
      schedulePoll(delaySeconds: 15, target: target, generation: currentGen, includeSettings: settingsFailed || !settingsLoaded)
      return
    }
    let activeWaits = (loadedWaits ?? []).filter(\.isPollingActive)
    guard !activeWaits.isEmpty else { return }
    let now = nowMs()
    let soonestMs = activeWaits.reduce(60_000.0) { currentMin, wait in
      min(currentMin, max(0, wait.nextCheckAt - now))
    }
    let delayMs = max(30_000, min(60_000, soonestMs + 2_000))
    schedulePoll(delaySeconds: delayMs / 1000, target: target, generation: currentGen, includeSettings: false)
  }

  private func schedulePoll(delaySeconds: Double, target: Target, generation currentGen: Int, includeSettings: Bool) {
    pollTask?.cancel()
    pollTask = Task { @MainActor [weak self] in
      guard let self else { return }
      do {
        try await self.sleepSeconds(delaySeconds)
      } catch {
        return
      }
      guard !Task.isCancelled, self.generation == currentGen, self.target == target, self.visible else { return }
      await self.readOnce(target: target, generation: currentGen, fetchSettings: includeSettings)
    }
  }

  private func updateTicker() {
    let hasWaiting = waits.contains(where: \.isPollingActive)
    guard visible && hasWaiting else {
      tickTask?.cancel()
      tickTask = nil
      return
    }
    guard tickTask == nil else { return }
    tickTask = Task { @MainActor [weak self] in
      while !Task.isCancelled {
        guard let self else { break }
        do {
          try await self.sleepSeconds(10)
        } catch {
          break
        }
        guard !Task.isCancelled, self.visible else { break }
        self.onChange?()
      }
      self?.tickTask = nil
    }
  }
}

private extension RuntimeContract.AutomationSettings {
  func applying(_ patch: Self) -> Self {
    var next = self
    if let value = patch.recoverCapacity { next.recoverCapacity = value }
    if let value = patch.archiveAfterMerge { next.archiveAfterMerge = value }
    if let value = patch.compactWhenIdleEnabled { next.compactWhenIdleEnabled = value }
    if let value = patch.compactWhenIdle { next.compactWhenIdle = value }
    if let value = patch.autoDeliverEnabled { next.autoDeliverEnabled = value }
    if let value = patch.autoDeliver { next.autoDeliver = value }
    return next
  }
}
