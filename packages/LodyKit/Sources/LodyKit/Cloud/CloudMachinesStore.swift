import Foundation

/// Live Cloud Machines state and wake/sleep controller for the main iOS app.
/// Never included in `LodyShare`; all Convex state stays plaintext-gated and fail-closed on E2EE.
@MainActor
final class CloudMachinesStore {
  static let shared = CloudMachinesStore()

  static let transitionalPollIntervalSeconds: TimeInterval = 3
  static let transitionalPollCapSeconds: TimeInterval = 90

  typealias ConvexCaller = @MainActor (_ kind: String, _ path: String, _ args: [String: Any]) async throws -> Any
  typealias SleepScheduler = @Sendable (_ seconds: TimeInterval) async -> Void

  private let callConvex: ConvexCaller
  private let authTokenProvider: @MainActor () -> String?
  private let userIdProvider: @MainActor () -> String?
  private let workspaceModeProvider: @MainActor (String) -> WorkspaceContentMode
  private let now: @MainActor () -> TimeInterval
  private let sleepForPoll: SleepScheduler
  private var _coordinator: CloudMachineWakeCoordinator?
  private var coordinator: CloudMachineWakeCoordinator {
    if let existing = _coordinator { return existing }
    let caller = self.callConvex
    let nowProvider = self.now
    let coord = CloudMachineWakeCoordinator(
      now: nowProvider,
      triggerWake: { [weak self] workspaceId, machineId in
        let raw = try await caller("action", "cloudMachines:ensureAwake", [
          "workspaceId": workspaceId,
          "lodyMachineId": machineId,
        ])
        if let dict = raw as? [String: Any] {
          if let machineDict = dict["machine"] as? [String: Any],
             let parsed = CloudMachineSummary.parse(from: machineDict) {
            self?.upsertMachine(parsed)
          }
          return dict["status"] as? String
        }
        return nil
      }
    )
    coord.onChange = { [weak self] in
      guard let self else { return }
      self.postChange(workspaceId: self.activeWorkspaceId)
    }
    _coordinator = coord
    return coord
  }

  private var machinesByWorkspace: [String: [CloudMachineSummary]] = [:]
  private var loadedWorkspaces: Set<String> = []
  private var realOnlineByWorkspace: [String: Set<String>] = [:]
  private var inFlightLoads: [String: Task<[CloudMachineSummary], Never>] = [:]
  private var loadGenerations: [String: Int] = [:]
  private var pollingTasks: [String: Task<Void, Never>] = [:]
  private var pollingTokens: [String: UUID] = [:]
  private var pollingStartedAt: [String: TimeInterval] = [:]
  private var activeWorkspaceId: String?
  private var isForeground: Bool = true

  init(
    callConvex: @escaping ConvexCaller = { kind, path, args in
      try await ConvexCloud.call(kind, path: path, args: args)
    },
    authTokenProvider: @escaping @MainActor () -> String? = { try? AuthKeychain.read() },
    userIdProvider: @escaping @MainActor () -> String? = { AuthSession.shared.snapshot.account?.user.id },
    workspaceModeProvider: @escaping @MainActor (String) -> WorkspaceContentMode = {
      WorkspaceModePins.shared.mode($0)
    },
    now: @escaping @MainActor () -> TimeInterval = { Date().timeIntervalSinceReferenceDate },
    sleepForPoll: @escaping SleepScheduler = { seconds in
      let nanos = UInt64(max(0, seconds) * 1_000_000_000)
      try? await Task.sleep(nanoseconds: nanos)
    }
  ) {
    self.callConvex = callConvex
    self.authTokenProvider = authTokenProvider
    self.userIdProvider = userIdProvider
    self.workspaceModeProvider = workspaceModeProvider
    self.now = now
    self.sleepForPoll = sleepForPoll
  }

  func isWorkspaceAllowed(_ workspaceId: String) -> Bool {
    guard !workspaceId.isEmpty else { return false }
    guard workspaceModeProvider(workspaceId) == .plaintext else { return false }
    guard let token = authTokenProvider(), !token.isEmpty else { return false }
    guard let userId = userIdProvider(), !userId.isEmpty else { return false }
    return true
  }

  func machines(for workspaceId: String) -> [CloudMachineSummary] {
    guard isWorkspaceAllowed(workspaceId) else { return [] }
    return machinesByWorkspace[workspaceId] ?? []
  }

  func machine(workspaceId: String, machineId: String) -> CloudMachineSummary? {
    machines(for: workspaceId).first { $0.lodyMachineId == machineId }
  }

  func readyCloudMachineIds(for workspaceId: String) -> Set<String> {
    Set(machines(for: workspaceId).filter(\.isReadyLifecycle).map(\.lodyMachineId))
  }

  func isCloudMachine(workspaceId: String, machineId: String) -> Bool {
    machine(workspaceId: workspaceId, machineId: machineId) != nil
  }

  func realOnlineMachineIds(for workspaceId: String) -> Set<String> {
    realOnlineByWorkspace[workspaceId] ?? []
  }

  func effectiveOnlineMachineIds(for workspaceId: String, realOnlineIds: Set<String>? = nil) -> Set<String> {
    let base = realOnlineIds ?? realOnlineMachineIds(for: workspaceId)
    return base.union(readyCloudMachineIds(for: workspaceId))
  }

  func wakingMachineIds(for workspaceId: String) -> Set<String> {
    coordinator.wakingMachineIds(for: workspaceId)
  }

  func displayInfoMap(for workspaceId: String, realOnlineIds: Set<String>? = nil) -> [String: CloudMachineDisplayInfo] {
    CloudMachineFormatting.buildDisplayInfo(
      machines: machines(for: workspaceId),
      realOnlineMachineIds: realOnlineIds ?? realOnlineMachineIds(for: workspaceId),
      locallyWakingMachineIds: coordinator.wakingMachineIds(for: workspaceId)
    )
  }

  func displayInfo(
    workspaceId: String,
    machineId: String,
    realOnlineIds: Set<String>? = nil
  ) -> CloudMachineDisplayInfo? {
    displayInfoMap(for: workspaceId, realOnlineIds: realOnlineIds)[machineId]
  }

  func isSleepingOrStopping(
    workspaceId: String,
    machineId: String,
    realOnlineIds: Set<String>? = nil
  ) -> Bool {
    guard let info = displayInfo(workspaceId: workspaceId, machineId: machineId, realOnlineIds: realOnlineIds) else {
      return false
    }
    return info.displayState != .awake
  }

  func setActiveWorkspace(_ workspaceId: String?) {
    let normalized = workspaceId?.isEmpty == false ? workspaceId : nil
    let changed = activeWorkspaceId != normalized
    activeWorkspaceId = normalized

    for id in Array(pollingTasks.keys) where id != normalized {
      stopPolling(workspaceId: id)
    }

    guard let normalized else { return }
    guard isWorkspaceAllowed(normalized) else {
      clearWorkspace(normalized)
      return
    }
    if changed || !loadedWorkspaces.contains(normalized) {
      Task { @MainActor [weak self] in
        await self?.refresh(workspaceId: normalized)
      }
    } else {
      syncTransitionalPolling(for: normalized)
    }
  }

  func updateRealOnlineMachineIds(_ ids: Set<String>, for workspaceId: String) {
    guard !workspaceId.isEmpty else { return }
    let previousIds = realOnlineByWorkspace[workspaceId]
    let prevDisplay = displayInfoMap(for: workspaceId, realOnlineIds: previousIds ?? [])
    realOnlineByWorkspace[workspaceId] = ids
    reconcileAndFlushDeferred(workspaceId: workspaceId)
    syncTransitionalPolling(for: workspaceId)
    let nextDisplay = displayInfoMap(for: workspaceId, realOnlineIds: ids)
    if previousIds != ids || prevDisplay != nextDisplay {
      postChange(workspaceId: workspaceId)
    }
  }

  func handleWorkspaceModeChanged() {
    var removed = false
    for workspaceId in Array(machinesByWorkspace.keys) where workspaceModeProvider(workspaceId) != .plaintext {
      clearWorkspace(workspaceId, notify: false)
      removed = true
    }
    if let activeWorkspaceId, !isWorkspaceAllowed(activeWorkspaceId) {
      clearWorkspace(activeWorkspaceId, notify: false)
      removed = true
    } else if let activeWorkspaceId, isWorkspaceAllowed(activeWorkspaceId), !loadedWorkspaces.contains(activeWorkspaceId) {
      Task { @MainActor [weak self] in
        await self?.refresh(workspaceId: activeWorkspaceId)
      }
    }
    if removed { postChange(workspaceId: nil) }
  }

  func setForeground(_ foreground: Bool) {
    guard isForeground != foreground else { return }
    isForeground = foreground
    if !foreground {
      for id in Array(pollingTasks.keys) {
        stopPolling(workspaceId: id)
      }
      return
    }
    if let activeWorkspaceId, isWorkspaceAllowed(activeWorkspaceId) {
      Task { @MainActor [weak self] in
        await self?.refresh(workspaceId: activeWorkspaceId)
      }
    }
  }

  func clearWorkspace(_ workspaceId: String, notify: Bool = true) {
    loadGenerations[workspaceId] = (loadGenerations[workspaceId] ?? 0) + 1
    inFlightLoads[workspaceId]?.cancel()
    inFlightLoads.removeValue(forKey: workspaceId)
    stopPolling(workspaceId: workspaceId)
    let hadMachines = machinesByWorkspace.removeValue(forKey: workspaceId) != nil
    loadedWorkspaces.remove(workspaceId)
    coordinator.clearWorkspace(workspaceId)
    if hadMachines && notify {
      postChange(workspaceId: workspaceId)
    }
  }

  func reset() {
    for key in Array(loadGenerations.keys) {
      loadGenerations[key] = (loadGenerations[key] ?? 0) + 1
    }
    for task in inFlightLoads.values { task.cancel() }
    for task in pollingTasks.values { task.cancel() }
    inFlightLoads.removeAll()
    pollingTokens.removeAll()
    pollingTasks.removeAll()
    pollingStartedAt.removeAll()
    machinesByWorkspace.removeAll()
    loadedWorkspaces.removeAll()
    realOnlineByWorkspace.removeAll()
    activeWorkspaceId = nil
    coordinator.resetAll()
    postChange(workspaceId: nil)
  }

  @discardableResult
  func refresh(workspaceId: String, force: Bool = false) async -> [CloudMachineSummary] {
    guard isWorkspaceAllowed(workspaceId) else {
      clearWorkspace(workspaceId)
      return []
    }
    if !force, let existing = inFlightLoads[workspaceId] {
      return await existing.value
    }

    let nextGen = (loadGenerations[workspaceId] ?? 0) + 1
    loadGenerations[workspaceId] = nextGen
    if let existing = inFlightLoads[workspaceId] {
      existing.cancel()
    }

    let caller = self.callConvex
    let task = Task<[CloudMachineSummary], Never> { @MainActor [weak self] in
      defer {
        if let self, self.loadGenerations[workspaceId] == nextGen {
          self.inFlightLoads.removeValue(forKey: workspaceId)
        }
      }
      do {
        let raw = try await caller("query", "cloudMachines:listReadyForWorkspace", ["workspaceId": workspaceId])
        guard let self,
              self.loadGenerations[workspaceId] == nextGen,
              self.isWorkspaceAllowed(workspaceId) else {
          return []
        }
        let parsed = CloudMachineSummary.parseList(raw)
        let prevMachines = self.machinesByWorkspace[workspaceId]
        let prevDisplay = self.displayInfoMap(for: workspaceId)
        self.machinesByWorkspace[workspaceId] = parsed
        self.loadedWorkspaces.insert(workspaceId)
        self.reconcileAndFlushDeferred(workspaceId: workspaceId)
        self.syncTransitionalPolling(for: workspaceId)
        let nextDisplay = self.displayInfoMap(for: workspaceId)
        if prevMachines != parsed || prevDisplay != nextDisplay {
          self.postChange(workspaceId: workspaceId)
        }
        return parsed
      } catch {
        return self?.machinesByWorkspace[workspaceId] ?? []
      }
    }
    inFlightLoads[workspaceId] = task
    return await task.value
  }

  @discardableResult
  func ensureAwake(
    workspaceId: String,
    machineId: String,
    reason: CloudMachineWakeReason,
    force: Bool = false
  ) async throws -> CloudMachineWakeOutcome {
    guard !workspaceId.isEmpty, !machineId.isEmpty else {
      return .skipped
    }
    guard isWorkspaceAllowed(workspaceId) else {
      if (reason == .manual || force) && workspaceModeProvider(workspaceId) == .e2ee {
        throw Self.convexError("e2ee_workspace_unsupported")
      }
      return .skipped
    }

    if !loadedWorkspaces.contains(workspaceId) {
      await refresh(workspaceId: workspaceId)
    }

    guard let target = machine(workspaceId: workspaceId, machineId: machineId) else {
      return .skipped
    }

    let outcome = try await coordinator.ensureAwake(
      workspaceId: workspaceId,
      machine: target,
      isRealOnline: realOnlineMachineIds(for: workspaceId).contains(machineId),
      reason: reason,
      force: force
    )

    guard isWorkspaceAllowed(workspaceId) else { return .skipped }

    if outcome.status == .waking || outcome.status == .deferredSend {
      pollingStartedAt[workspaceId] = now()
      syncTransitionalPolling(for: workspaceId)
    }
    return outcome
  }

  func sleep(workspaceId: String, machineId: String) async throws {
    guard !workspaceId.isEmpty, !machineId.isEmpty else { return }
    guard isWorkspaceAllowed(workspaceId) else {
      if workspaceModeProvider(workspaceId) == .e2ee {
        throw Self.convexError("e2ee_workspace_unsupported")
      }
      throw Self.convexError("unauthenticated")
    }
    let raw = try await callConvex("action", "cloudMachines:sleep", [
      "workspaceId": workspaceId,
      "lodyMachineId": machineId,
    ])
    guard isWorkspaceAllowed(workspaceId) else { return }
    if let dict = raw as? [String: Any],
       let machineDict = dict["machine"] as? [String: Any],
       let parsed = CloudMachineSummary.parse(from: machineDict) {
      upsertMachine(parsed)
    }
    pollingStartedAt[workspaceId] = now()
    syncTransitionalPolling(for: workspaceId)
    postChange(workspaceId: workspaceId)
  }

  private func upsertMachine(_ machine: CloudMachineSummary) {
    let workspaceId = machine.workspaceId
    guard isWorkspaceAllowed(workspaceId) else { return }
    var list = machinesByWorkspace[workspaceId] ?? []
    if let idx = list.firstIndex(where: { $0.lodyMachineId == machine.lodyMachineId || $0.id == machine.id }) {
      list[idx] = machine
    } else {
      list.append(machine)
    }
    machinesByWorkspace[workspaceId] = list
    loadedWorkspaces.insert(workspaceId)
    reconcileAndFlushDeferred(workspaceId: workspaceId)
    syncTransitionalPolling(for: workspaceId)
    postChange(workspaceId: workspaceId)
  }

  private func reconcileAndFlushDeferred(workspaceId: String) {
    let realOnline = realOnlineMachineIds(for: workspaceId)
    let deferredMachineIds = coordinator.reconcile(
      workspaceId: workspaceId,
      machines: machines(for: workspaceId),
      realOnlineMachineIds: realOnline
    )
    for machineId in deferredMachineIds {
      Task { @MainActor [weak self] in
        guard let self else { return }
        _ = try? await self.ensureAwake(
          workspaceId: workspaceId,
          machineId: machineId,
          reason: .send,
          force: true
        )
      }
    }
  }

  private func syncTransitionalPolling(for workspaceId: String) {
    guard isForeground,
          activeWorkspaceId == workspaceId,
          isWorkspaceAllowed(workspaceId) else {
      stopPolling(workspaceId: workspaceId)
      return
    }
    let infoMap = displayInfoMap(for: workspaceId)
    let hasTransitional = infoMap.values.contains(where: \.isTransitional)
    guard hasTransitional else {
      stopPolling(workspaceId: workspaceId)
      return
    }
    if pollingTasks[workspaceId] != nil {
      return
    }
    if pollingStartedAt[workspaceId] == nil {
      pollingStartedAt[workspaceId] = now()
    }
    let token = UUID()
    pollingTokens[workspaceId] = token
    pollingTasks[workspaceId] = Task { @MainActor [weak self] in
      while !Task.isCancelled {
        guard let sleepFn = self?.sleepForPoll else { break }
        await sleepFn(Self.transitionalPollIntervalSeconds)
        guard !Task.isCancelled,
              let self,
              self.pollingTokens[workspaceId] == token,
              self.isForeground,
              self.activeWorkspaceId == workspaceId,
              self.isWorkspaceAllowed(workspaceId) else { break }
        let startedAt = self.pollingStartedAt[workspaceId] ?? self.now()
        if self.now() - startedAt >= Self.transitionalPollCapSeconds {
          break
        }
        await self.refresh(workspaceId: workspaceId, force: true)
        guard self.pollingTokens[workspaceId] == token else { break }
        let stillTransitional = self.displayInfoMap(for: workspaceId).values.contains(where: \.isTransitional)
        if !stillTransitional {
          break
        }
      }
      if let self, self.pollingTokens[workspaceId] == token {
        self.stopPolling(workspaceId: workspaceId)
      }
    }
  }

  private func stopPolling(workspaceId: String) {
    pollingTokens.removeValue(forKey: workspaceId)
    pollingTasks[workspaceId]?.cancel()
    pollingTasks.removeValue(forKey: workspaceId)
    pollingStartedAt.removeValue(forKey: workspaceId)
  }

  private func postChange(workspaceId: String?) {
    var userInfo: [AnyHashable: Any] = [:]
    if let workspaceId { userInfo["workspaceId"] = workspaceId }
    NotificationCenter.default.post(name: .lodyCloudMachinesDidChange, object: nil, userInfo: userInfo)
  }

  private static func convexError(_ code: String) -> NSError {
    NSError(domain: "LodyKit.ConvexCloud", code: 400, userInfo: [
      NSLocalizedDescriptionKey: code,
      "code": code,
    ])
  }
}
