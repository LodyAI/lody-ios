import Foundation
import LodyCore

/// Visual tone for an in-conversation automation status chip (matches Web `SessionContinuationTone`).
enum ChatAutomationTone: String, Equatable, Sendable {
  case calm
  case active
  case attention
}

/// One visible automation status note rendered at the tail of a conversation transcript.
struct ChatAutomationNoteItem: Equatable, Sendable {
  enum Kind: Equatable, Sendable {
    case autoDelivery(SessionAutoDelivery)
    case continuation(RuntimeContract.AutomationWait, statusUnavailable: Bool)
  }

  let id: String
  let kind: Kind
  let tone: ChatAutomationTone
  let symbolName: String
  let title: String
  let detail: String
  let timeText: String?
  let isStoppedNudge: Bool
  let canCancel: Bool

  init(
    id: String,
    kind: Kind,
    tone: ChatAutomationTone,
    symbolName: String,
    title: String,
    detail: String,
    timeText: String?,
    isStoppedNudge: Bool = false,
    canCancel: Bool = false
  ) {
    self.id = id
    self.kind = kind
    self.tone = tone
    self.symbolName = symbolName
    self.title = title
    self.detail = detail
    self.timeText = timeText
    self.isStoppedNudge = isStoppedNudge
    self.canCancel = canCancel
  }
}

/// Pure presentation helpers mirroring Web `session-continuation.ts` and `session-auto-delivery.tsx`.
enum SessionAutomationPresentation {
  private static let nowSoonMs: Double = 5_000
  private static let minuteMs: Double = 60_000
  private static let hourMs: Double = 60 * 60_000
  private static let dayMs: Double = 24 * 60 * 60_000

  static let defaultAutoDeliverOptions = RuntimeContract.AutomationAutoDeliverOptions(
    fixCi: true,
    resolveConflicts: true,
    merge: true,
    mergeMethod: .auto
  )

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
    case "pr":
      return localized("session.automation.autoDelivery.state.pr")
    case "ci":
      return localized("session.automation.autoDelivery.state.ci")
    case "fix":
      return String(format: localized("session.automation.autoDelivery.state.fix"), status.attempt ?? 1)
    case "conflict":
      return String(format: localized("session.automation.autoDelivery.state.conflict"), status.attempt ?? 1)
    case "merge":
      return localized("session.automation.autoDelivery.state.merge")
    case "ready":
      return localized("session.automation.autoDelivery.state.ready")
    case "merged":
      return localized("session.automation.autoDelivery.state.merged")
    case "stalled":
      return String(format: localized("session.automation.autoDelivery.state.stalled"), autoDeliveryStallReasonLabel(status))
    default:
      return status.state
    }
  }

  static func autoDeliveryNote(_ status: SessionAutoDelivery) -> ChatAutomationNoteItem {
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
    case "stalled":
      tone = .attention
      symbol = "exclamationmark.triangle"
    case "fix", "conflict", "merge":
      tone = .active
      symbol = "paperplane"
    case "merged":
      tone = .calm
      symbol = "checkmark.circle"
    default:
      tone = .calm
      symbol = "paperplane"
    }
    let isStoppedNudge = status.state == "stalled" && status.reason == "stopped"
    return ChatAutomationNoteItem(
      id: "auto-delivery",
      kind: .autoDelivery(status),
      tone: tone,
      symbolName: symbol,
      title: title,
      detail: autoDeliveryStatusLabel(status),
      timeText: nil,
      isStoppedNudge: isStoppedNudge,
      canCancel: status.state != "merged"
    )
  }

  static func nextCheckText(atMs: Double, nowMs: Double) -> String {
    let remaining = atMs - nowMs
    if remaining <= nowSoonMs {
      return localized("session.automation.continuation.soon")
    }
    if remaining < dayMs {
      let formatter = RelativeDateTimeFormatter()
      formatter.unitsStyle = .abbreviated
      return formatter.localizedString(fromTimeInterval: remaining / 1000)
    }
    return formatAbsoluteDate(ms: atMs)
  }

  static func formatAbsoluteDate(ms: Double) -> String {
    let date = Date(timeIntervalSince1970: ms / 1000)
    let formatter = DateFormatter()
    formatter.dateStyle = .short
    formatter.timeStyle = .short
    return formatter.string(from: date)
  }

  struct WaitDescriptor: Equatable {
    let tone: ChatAutomationTone
    let symbolName: String
    let title: String
    let detailKey: String
    let detail: String
    let timeText: String?
    let canCancel: Bool
    let canAskAgent: Bool
  }

  static func describeWait(
    _ wait: RuntimeContract.AutomationWait,
    nowMs: Double,
    statusUnavailable: Bool
  ) -> WaitDescriptor? {
    let rawPhase = wait.state == "checking" ? "waiting" : wait.state
    let continuationState = wait.continuation?.state
    let phase: String
    if rawPhase == "matched" && continuationState == "failed" {
      phase = "failed"
    } else if rawPhase == "matched" && (continuationState == "cancelled" || continuationState == "superseded") {
      phase = "cancelled"
    } else if ["waiting", "matched", "failed", "expired", "cancelled"].contains(rawPhase) {
      phase = rawPhase
    } else {
      phase = "unknown"
    }
    if phase == "expired" || phase == "cancelled" {
      return nil
    }
    if phase == "matched" && continuationState == "settled" {
      return nil
    }

    let trimmedReason = wait.reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let title = trimmedReason.isEmpty ? localized("session.automation.continuation.fallbackTitle") : trimmedReason
    let isStoppedBlock = continuationState == "blocked" && wait.continuation?.reason == "target_stopped"

    let tone: ChatAutomationTone
    let detailKey: String
    let timeText: String?
    let canCancel: Bool
    let canAskAgent: Bool

    switch phase {
    case "failed":
      tone = .attention
      detailKey = "session.automation.continuation.detail.failed"
      timeText = nil
      canCancel = true
      canAskAgent = true
    case "unknown":
      tone = .calm
      detailKey = "session.automation.continuation.detail.sourceUnknown"
      timeText = nil
      canCancel = true
      canAskAgent = false
    case "waiting":
      tone = .calm
      if statusUnavailable {
        detailKey = "session.automation.continuation.detail.sourceUnknown"
      } else {
        detailKey = "session.automation.continuation.detail.waiting"
      }
      timeText = nextCheckText(atMs: wait.nextCheckAt, nowMs: nowMs)
      canCancel = true
      canAskAgent = false
    default:
      // matched
      timeText = nil
      if isStoppedBlock {
        tone = .attention
        detailKey = "session.automation.continuation.detail.blockedStopped"
        canCancel = true
        canAskAgent = false
      } else if statusUnavailable {
        tone = .attention
        detailKey = "session.automation.continuation.detail.blockedUnavailable"
        canCancel = true
        canAskAgent = false
      } else {
        switch continuationState {
        case "running":
          tone = .active
          detailKey = "session.automation.continuation.detail.running"
          canCancel = false
          canAskAgent = false
        case "blocked":
          tone = .attention
          detailKey = "session.automation.continuation.detail.blockedUnavailable"
          canCancel = true
          canAskAgent = false
        case "queued":
          tone = .active
          detailKey = "session.automation.continuation.detail.queued"
          canCancel = true
          canAskAgent = false
        default:
          tone = .active
          detailKey = "session.automation.continuation.detail.deliveryUnknown"
          canCancel = false
          canAskAgent = true
        }
      }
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
      canCancel: canCancel,
      canAskAgent: canAskAgent
    )
  }

  static func notes(
    autoDelivery: SessionAutoDelivery?,
    waits: [RuntimeContract.AutomationWait],
    statusUnavailable: Bool,
    nowMs: Double
  ) -> [ChatAutomationNoteItem] {
    var result: [ChatAutomationNoteItem] = []
    if let autoDelivery {
      result.append(autoDeliveryNote(autoDelivery))
    }
    for wait in waits {
      guard let descriptor = describeWait(wait, nowMs: nowMs, statusUnavailable: statusUnavailable) else { continue }
      let isStoppedNudge = !statusUnavailable
        && wait.continuation?.state == "blocked"
        && wait.continuation?.reason == "target_stopped"
      result.append(ChatAutomationNoteItem(
        id: "wait:\(wait.id)",
        kind: .continuation(wait, statusUnavailable: statusUnavailable),
        tone: descriptor.tone,
        symbolName: descriptor.symbolName,
        title: descriptor.title,
        detail: descriptor.detail,
        timeText: descriptor.timeText,
        isStoppedNudge: isStoppedNudge,
        canCancel: descriptor.canCancel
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
@MainActor
final class SessionAutomationStore {
  struct Target: Equatable {
    let workspaceId: String
    let machineId: String
    let sessionId: String
    let userId: String
  }

  private let service: SessionAutomationService
  private(set) var target: Target?
  private(set) var visible = false
  private(set) var waits: [RuntimeContract.AutomationWait] = []
  private(set) var settings: RuntimeContract.AutomationSettings?
  private(set) var listError = false
  private(set) var settingsUnavailable = false
  private(set) var busy = false
  private var settingsLoaded = false
  private var pollTask: Task<Void, Never>?
  private var tickTask: Task<Void, Never>?
  private var mutationQueue: Task<Void, Never>?
  private var inFlightMutations = 0
  private var generation = 0
  private var lastAutoDeliveryKey = "none"

  var onChange: (() -> Void)?

  init(service: SessionAutomationService = .live) {
    self.service = service
  }

  deinit {
    pollTask?.cancel()
    tickTask?.cancel()
    mutationQueue?.cancel()
  }

  var supported: Bool { target != nil }

  func update(target nextTarget: Target?, visible nextVisible: Bool, autoDelivery: SessionAutoDelivery?) {
    let autoDeliveryKey: String
    if let autoDelivery {
      autoDeliveryKey = autoDelivery.state == "merged" ? "merged" : "active"
    } else {
      autoDeliveryKey = "none"
    }
    let deliveryChanged = autoDeliveryKey != lastAutoDeliveryKey
    lastAutoDeliveryKey = autoDeliveryKey

    let targetChanged = nextTarget != target
    let becameVisible = nextVisible && !visible
    target = nextTarget
    visible = nextVisible

    if targetChanged {
      generation += 1
      pollTask?.cancel()
      pollTask = nil
      tickTask?.cancel()
      tickTask = nil
      waits = []
      settings = nil
      listError = false
      settingsUnavailable = false
      settingsLoaded = false
      onChange?()
    }

    guard nextTarget != nil, nextVisible else {
      pollTask?.cancel()
      pollTask = nil
      tickTask?.cancel()
      tickTask = nil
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
    pollTask?.cancel()
    pollTask = nil
    tickTask?.cancel()
    tickTask = nil
  }

  func cancelWait(id: String) async -> Bool {
    await enqueueMutation(command: .cancel(.init(id: id)), isCancel: true)
  }

  func configure(_ patch: RuntimeContract.AutomationSettings) async -> Bool {
    await enqueueMutation(command: .configure(.init(settings: patch)), isCancel: false)
  }

  func setAutoDeliver(_ options: RuntimeContract.AutomationAutoDeliverOptions?) async -> Bool {
    if let options {
      return await configure(.init(autoDeliverEnabled: true, autoDeliver: options))
    }
    return await configure(.init(autoDeliverEnabled: false))
  }

  private func enqueueMutation(command: RuntimeContract.SessionAutomationCommand, isCancel: Bool) async -> Bool {
    guard let target else { return false }
    let currentGen = generation
    inFlightMutations += 1
    busy = true
    onChange?()

    let previous = mutationQueue
    var outcome = false
    let task = Task { @MainActor [weak self] in
      await previous?.value
      guard let self, self.generation == currentGen, self.target == target else { return }
      do {
        let result = try await self.service.call(.init(
          workspaceId: target.workspaceId,
          sessionId: target.sessionId,
          userId: target.userId,
          command: command
        ))
        guard self.generation == currentGen, self.target == target else { return }
        if result.ok {
          outcome = true
          if let updated = result.settings {
            self.settings = updated
            self.settingsLoaded = true
            self.settingsUnavailable = false
          }
        } else {
          self.markMutationFailure(isCancel: isCancel)
        }
      } catch {
        guard self.generation == currentGen, self.target == target else { return }
        self.markMutationFailure(isCancel: isCancel)
      }
      self.inFlightMutations = max(0, self.inFlightMutations - 1)
      if self.inFlightMutations == 0 {
        self.busy = false
      }
      self.onChange?()
      if !outcome || isCancel {
        self.refresh(includeSettings: true)
      }
    }
    mutationQueue = task
    await task.value
    return outcome
  }

  /// Resumes collaboration on a stopped conversation tree (Web `setTreeCollaborationStopped(sessionId, false)`).
  func resumeCollaboration() async -> Bool {
    guard let target else { return false }
    let currentGen = generation
    inFlightMutations += 1
    busy = true
    onChange?()

    let previous = mutationQueue
    var outcome = false
    let task = Task { @MainActor [weak self] in
      await previous?.value
      guard let self, self.generation == currentGen, self.target == target else { return }
      do {
        try await self.service.resumeCollaboration(target.workspaceId, target.sessionId)
        guard self.generation == currentGen, self.target == target else { return }
        outcome = true
      } catch {
        guard self.generation == currentGen, self.target == target else { return }
        LodyToastOverlay.shared.show(
          message: SessionAutomationPresentation.localized("session.relations.controlFailed"),
          kind: .error
        )
      }
      self.inFlightMutations = max(0, self.inFlightMutations - 1)
      if self.inFlightMutations == 0 {
        self.busy = false
      }
      self.onChange?()
      self.refresh(includeSettings: true)
    }
    mutationQueue = task
    await task.value
    return outcome
  }

  private func markMutationFailure(isCancel: Bool) {
    if isCancel {
      listError = true
    } else {
      settingsUnavailable = true
    }
    let key = isCancel ? "session.automation.continuation.cancelUnknown" : "session.automation.continuation.settingsUnknown"
    LodyToastOverlay.shared.show(message: SessionAutomationPresentation.localized(key), kind: .error)
  }

  private func readOnce(target: Target, generation currentGen: Int, fetchSettings: Bool) async {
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
    if let loadedSettings {
      settings = loadedSettings
      settingsLoaded = true
      settingsUnavailable = false
    } else if fetchSettings {
      settingsUnavailable = true
    }
    updateTicker()
    onChange?()

    let settingsFailed = fetchSettings && loadedSettings == nil
    if loadedWaits == nil || settingsFailed {
      schedulePoll(delaySeconds: 15, target: target, generation: currentGen, includeSettings: settingsFailed || !settingsLoaded)
      return
    }
    let activeWaits = (loadedWaits ?? []).filter { $0.state == "waiting" || $0.state == "checking" }
    guard !activeWaits.isEmpty else { return }
    let nowMs = Date().timeIntervalSince1970 * 1000
    let soonestMs = activeWaits.reduce(60_000.0) { currentMin, wait in
      min(currentMin, max(0, wait.nextCheckAt - nowMs))
    }
    let delayMs = max(30_000, min(60_000, soonestMs + 2_000))
    schedulePoll(delaySeconds: delayMs / 1000, target: target, generation: currentGen, includeSettings: false)
  }

  private func schedulePoll(delaySeconds: Double, target: Target, generation currentGen: Int, includeSettings: Bool) {
    pollTask?.cancel()
    pollTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(delaySeconds))
      guard !Task.isCancelled, let self, self.generation == currentGen, self.target == target, self.visible else { return }
      await self.readOnce(target: target, generation: currentGen, fetchSettings: includeSettings)
    }
  }

  private func updateTicker() {
    let hasWaiting = waits.contains { $0.state == "waiting" || $0.state == "checking" }
    guard visible && hasWaiting else {
      tickTask?.cancel()
      tickTask = nil
      return
    }
    guard tickTask == nil else { return }
    tickTask = Task { @MainActor [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(10))
        guard !Task.isCancelled, let self, self.visible else { break }
        self.onChange?()
      }
      self?.tickTask = nil
    }
  }
}
