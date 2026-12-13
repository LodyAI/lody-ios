import Foundation
import LodyCore

extension Notification.Name {
  static let lodyCloudMachinesDidChange = Notification.Name("LodyCloudMachinesDidChange")
}

enum CloudMachineShape: String, Codable, Equatable, Sendable, CaseIterable {
  case m4 = "m-4"
  case m8 = "m-8"
  case b16 = "b-16"

  var vcpu: Int {
    switch self {
    case .m4: 4
    case .m8: 8
    case .b16: 16
    }
  }

  var memoryGb: Int {
    switch self {
    case .m4: 8
    case .m8: 16
    case .b16: 32
    }
  }
}

enum CloudMachineLifecycleState: String, Codable, Equatable, Sendable {
  case provisioning
  case ready
  case updatingSpec = "updating_spec"
  case error
  case removing
  case removed
}

enum CloudMachinePowerState: String, Codable, Equatable, Sendable {
  case asleep
  case waking
  case awake
  case stopping
  case unknown
}

enum CloudMachineProvisionStage: String, Codable, Equatable, Sendable {
  case creatingVolume = "creating_volume"
  case creatingMachine = "creating_machine"
  case bootingDaemon = "booting_daemon"
  case waitingForOnline = "waiting_for_online"
}

enum CloudMachineDisplayState: String, Codable, Equatable, Sendable {
  case provisioning
  case awake
  case asleep
  case waking
  case updatingSpec = "updating_spec"
  case stopping
  case error
}

struct CloudMachineSummary: Identifiable, Equatable, Sendable {
  let id: String
  let workspaceId: String
  let lodyMachineId: String
  let displayName: String
  let shape: CloudMachineShape
  let appliedShape: CloudMachineShape?
  let lifecycleState: CloudMachineLifecycleState
  let powerState: CloudMachinePowerState
  let provisionStage: CloudMachineProvisionStage?
  let provisionStartedAt: Double?
  let region: String
  let lastWokenAt: Double?
  let lastError: String?
  let createdAt: Double
  let updatedAt: Double

  var isReadyLifecycle: Bool {
    lifecycleState == .ready || lifecycleState == .updatingSpec
  }

  var isReadyForNewChat: Bool {
    isReadyLifecycle
  }

  var isProvisioningLifecycle: Bool {
    lifecycleState == .provisioning
  }

  var isErrorLifecycle: Bool {
    lifecycleState == .error
  }

  static func parse(from dict: [String: Any]) -> CloudMachineSummary? {
    guard let lodyMachineId = nonEmptyString(dict["lodyMachineId"]),
          let workspaceId = nonEmptyString(dict["workspaceId"]),
          let lifecycleRaw = nonEmptyString(dict["lifecycleState"]),
          let lifecycleState = CloudMachineLifecycleState(rawValue: lifecycleRaw),
          let powerRaw = nonEmptyString(dict["powerState"]),
          let powerState = CloudMachinePowerState(rawValue: powerRaw),
          let shapeRaw = nonEmptyString(dict["shape"]),
          let shape = CloudMachineShape(rawValue: shapeRaw) else {
      return nil
    }
    let id = nonEmptyString(dict["id"]) ?? nonEmptyString(dict["_id"]) ?? lodyMachineId
    let displayName = nonEmptyString(dict["displayName"]) ?? lodyMachineId
    let appliedShape = nonEmptyString(dict["appliedShape"]).flatMap(CloudMachineShape.init(rawValue:))
    let provisionStage = nonEmptyString(dict["provisionStage"]).flatMap(CloudMachineProvisionStage.init(rawValue:))
    let provisionStartedAt = finiteDouble(dict["provisionStartedAt"])
    let region = trimmedString(dict["region"]) ?? ""
    let lastWokenAt = finiteDouble(dict["lastWokenAt"])
    let lastError = nonEmptyString(dict["lastError"])
    let createdAt = finiteDouble(dict["createdAt"]) ?? 0
    let updatedAt = finiteDouble(dict["updatedAt"]) ?? 0

    return CloudMachineSummary(
      id: id,
      workspaceId: workspaceId,
      lodyMachineId: lodyMachineId,
      displayName: displayName,
      shape: shape,
      appliedShape: appliedShape,
      lifecycleState: lifecycleState,
      powerState: powerState,
      provisionStage: provisionStage,
      provisionStartedAt: provisionStartedAt,
      region: region,
      lastWokenAt: lastWokenAt,
      lastError: lastError,
      createdAt: createdAt,
      updatedAt: updatedAt
    )
  }

  static func parseList(_ raw: Any) -> [CloudMachineSummary] {
    guard let rows = raw as? [[String: Any]] else { return [] }
    return rows.compactMap(parse(from:))
  }

  private static func trimmedString(_ raw: Any?) -> String? {
    guard let text = raw as? String else { return nil }
    return text.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func nonEmptyString(_ raw: Any?) -> String? {
    guard let text = trimmedString(raw), !text.isEmpty else { return nil }
    return text
  }

  private static func finiteDouble(_ raw: Any?) -> Double? {
    guard !(raw is Bool) else { return nil }
    if let number = raw as? NSNumber {
      let value = number.doubleValue
      return value.isFinite ? value : nil
    }
    return nil
  }
}

struct CloudMachineDisplayInfo: Codable, Equatable, Sendable {
  let machineId: String
  let displayName: String
  let shape: CloudMachineShape
  let region: String
  let lifecycleState: CloudMachineLifecycleState
  let powerState: CloudMachinePowerState
  let displayState: CloudMachineDisplayState
  let provisionStage: CloudMachineProvisionStage?
  let lastError: String?

  var isReadyLifecycle: Bool {
    lifecycleState == .ready || lifecycleState == .updatingSpec
  }

  var isReadyForNewChat: Bool {
    isReadyLifecycle
  }

  var isWakeable: Bool {
    isReadyLifecycle && (displayState == .asleep || displayState == .stopping)
  }

  var isTransitional: Bool {
    displayState == .provisioning || displayState == .waking || displayState == .updatingSpec || displayState == .stopping
  }

  var sanitizedLastError: String? {
    CloudMachineFormatting.lastError(lastError)
  }
}

enum CloudMachineFormatting {
  static func resolveDisplayState(
    lifecycleState: CloudMachineLifecycleState,
    powerState: CloudMachinePowerState,
    isRealOnline: Bool,
    isLocallyWaking: Bool
  ) -> CloudMachineDisplayState {
    if lifecycleState == .error { return .error }
    if lifecycleState == .provisioning { return .provisioning }
    if lifecycleState == .updatingSpec { return .updatingSpec }
    if isLocallyWaking || powerState == .waking { return .waking }
    if powerState == .stopping { return .stopping }
    if powerState == .asleep { return .asleep }
    if isRealOnline { return .awake }
    return .asleep
  }

  static func buildDisplayInfo(
    machines: [CloudMachineSummary],
    realOnlineMachineIds: Set<String>,
    locallyWakingMachineIds: Set<String>
  ) -> [String: CloudMachineDisplayInfo] {
    var result: [String: CloudMachineDisplayInfo] = [:]
    for machine in machines {
      let displayState = resolveDisplayState(
        lifecycleState: machine.lifecycleState,
        powerState: machine.powerState,
        isRealOnline: realOnlineMachineIds.contains(machine.lodyMachineId),
        isLocallyWaking: locallyWakingMachineIds.contains(machine.lodyMachineId)
      )
      result[machine.lodyMachineId] = CloudMachineDisplayInfo(
        machineId: machine.lodyMachineId,
        displayName: machine.displayName,
        shape: machine.shape,
        region: machine.region,
        lifecycleState: machine.lifecycleState,
        powerState: machine.powerState,
        displayState: displayState,
        provisionStage: machine.provisionStage,
        lastError: machine.lastError
      )
    }
    return result
  }

  static func shapeLabel(_ shape: CloudMachineShape) -> String {
    switch shape {
    case .m4: return String(localized: "cloudMachines.shapes.m4", bundle: .lody)
    case .m8: return String(localized: "cloudMachines.shapes.m8", bundle: .lody)
    case .b16: return String(localized: "cloudMachines.shapes.b16", bundle: .lody)
    }
  }

  static func shapeCompactLabel(_ shape: CloudMachineShape) -> String {
    switch shape {
    case .m4: return String(localized: "cloudMachines.shapesCompact.m4", bundle: .lody)
    case .m8: return String(localized: "cloudMachines.shapesCompact.m8", bundle: .lody)
    case .b16: return String(localized: "cloudMachines.shapesCompact.b16", bundle: .lody)
    }
  }

  static func listStatus(for cloud: CloudMachineDisplayInfo) -> String {
    switch cloud.displayState {
    case .awake: return "online"
    case .asleep, .stopping: return "sleeping"
    case .waking: return "waking"
    case .updatingSpec: return "updating"
    case .provisioning: return "provisioning"
    case .error: return "error"
    }
  }

  static func provisionStageLabel(_ stage: CloudMachineProvisionStage?) -> String {
    switch stage {
    case .creatingVolume:
      return String(localized: "cloudMachines.provisionStage.creatingVolume", bundle: .lody)
    case .creatingMachine:
      return String(localized: "cloudMachines.provisionStage.creatingMachine", bundle: .lody)
    case .bootingDaemon:
      return String(localized: "cloudMachines.provisionStage.bootingDaemon", bundle: .lody)
    case .waitingForOnline:
      return String(localized: "cloudMachines.provisionStage.waitingForOnline", bundle: .lody)
    case nil:
      return String(localized: "cloudMachines.provisionStage.preparing", bundle: .lody)
    }
  }

  static func displayStateLabel(_ state: CloudMachineDisplayState) -> String {
    switch state {
    case .provisioning:
      return String(localized: "cloudMachines.powerState.provisioning", bundle: .lody)
    case .awake:
      return String(localized: "cloudMachines.powerState.awake", bundle: .lody)
    case .waking:
      return String(localized: "cloudMachines.powerState.waking", bundle: .lody)
    case .updatingSpec:
      return String(localized: "cloudMachines.powerState.updatingSpec", bundle: .lody)
    case .stopping:
      return String(localized: "cloudMachines.powerState.stopping", bundle: .lody)
    case .asleep:
      return String(localized: "cloudMachines.powerState.asleep", bundle: .lody)
    case .error:
      return String(localized: "cloudMachines.powerState.error", bundle: .lody)
    }
  }

  static func displayStateShortLabel(_ state: CloudMachineDisplayState) -> String {
    switch state {
    case .provisioning:
      return String(localized: "cloudMachines.powerState.provisioning", bundle: .lody)
    case .awake:
      return String(localized: "cloudMachines.powerStateShort.awake", bundle: .lody)
    case .asleep:
      return String(localized: "cloudMachines.powerStateShort.asleep", bundle: .lody)
    case .waking:
      return String(localized: "cloudMachines.powerState.waking", bundle: .lody)
    case .updatingSpec:
      return String(localized: "cloudMachines.powerStateShort.updatingSpec", bundle: .lody)
    case .stopping:
      return String(localized: "cloudMachines.powerState.stopping", bundle: .lody)
    case .error:
      return String(localized: "cloudMachines.powerState.error", bundle: .lody)
    }
  }

  static func badgeLabel() -> String {
    String(localized: "cloudMachines.badgeLabel", bundle: .lody)
  }

  static func sleepingHintLabel() -> String {
    String(localized: "cloudMachines.sleepingHint", bundle: .lody)
  }

  static func wakingIndicatorLabel() -> String {
    String(localized: "cloudMachines.wakingIndicator", bundle: .lody)
  }

  static func updatingSpecIndicatorLabel() -> String {
    String(localized: "cloudMachines.updatingSpecIndicator", bundle: .lody)
  }

  static func wakingAgentConfigHintLabel() -> String {
    String(localized: "cloudMachines.wakingAgentConfigHint", bundle: .lody)
  }

  static func wakeActionLabel() -> String {
    String(localized: "cloudMachines.compute.wakeAction", bundle: .lody)
  }

  static func sleepActionLabel() -> String {
    String(localized: "cloudMachines.compute.sleepAction", bundle: .lody)
  }

  static func regionDisplayLabel(_ region: String) -> String? {
    let trimmed = region.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    return trimmed.uppercased()
  }

  private static let maxSafeLastErrorLength = 240

  static func lastError(_ raw: String?) -> String? {
    guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
      return nil
    }
    if isUnsafeRawError(trimmed) {
      return String(localized: "cloudMachines.compute.errorFallback", bundle: .lody)
    }
    return trimmed
  }

  static func isUnsafeRawError(_ value: String) -> Bool {
    if value.count > maxSafeLastErrorLength { return true }
    if value.hasPrefix("[CONVEX ") { return true }
    if (value.hasPrefix("{") && value.hasSuffix("}")) || (value.hasPrefix("[") && value.hasSuffix("]")) {
      return true
    }
    let patterns = [
      #"^\s*\{.*"[^"]+"\s*:"#,
      #"\n\s+at\s+"#,
      #"\b(?:Uncaught Error:|Server Error|Request ID:)\b"#,
      #"(?i)\b(?:internal provider|tonbo|sandbox[^\n]*\b5\d\d|http\s+5\d\d|status\s+5\d\d|econnrefused|etimedout)\b"#,
    ]
    for pattern in patterns {
      if value.range(of: pattern, options: .regularExpression) != nil {
        return true
      }
    }
    return false
  }

  static func mapOperationError(_ error: Error, fallback: String) -> String {
    let nsError = error as NSError
    let isConvex = nsError.domain == "LodyKit.ConvexCloud"
    let rawCode = (nsError.userInfo["code"] as? String) ?? nsError.localizedDescription
    let code = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)

    if nsError.code == 401 || code == "unauthenticated" || code == "unauthorized" {
      return String(localized: "cloudMachines.errors.sessionRefreshing", bundle: .lody)
    }

    if let mapped = mappedErrorMessage(for: code) {
      return mapped
    }

    if isConvex {
      return fallback
    }
    let message = nsError.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
    if message.isEmpty || isUnsafeRawError(message) {
      return fallback
    }
    return message
  }

  private static func mappedErrorMessage(for code: String) -> String? {
    switch code {
    case "quota_exceeded":
      return String(localized: "cloudMachines.errors.quotaExceeded", bundle: .lody)
    case "machine_busy":
      return String(localized: "cloudMachines.errors.machineBusy", bundle: .lody)
    case "tonbo_machine_cleanup_pending":
      return String(localized: "cloudMachines.errors.cleanupPending", bundle: .lody)
    case "shape_not_allowed":
      return String(localized: "cloudMachines.errors.shapeNotAllowed", bundle: .lody)
    case "grant_not_active":
      return String(localized: "cloudMachines.errors.grantNotActive", bundle: .lody)
    case "not_authorized":
      return String(localized: "cloudMachines.errors.notAuthorized", bundle: .lody)
    case "tonbo_not_configured":
      return String(localized: "cloudMachines.errors.serviceUnavailable", bundle: .lody)
    case "daemon_boot_failed":
      return String(localized: "cloudMachines.errors.daemonBootFailed", bundle: .lody)
    case "e2ee_workspace_unsupported":
      return String(localized: "cloudMachines.errors.e2eeWorkspaceUnsupported", bundle: .lody)
    default:
      return nil
    }
  }
}

func mergeReadyCloudCreationOptions(
  base: CreationOptions,
  offline: CreationOptions,
  readyCloudMachineIds: Set<String>,
  realOnlineMachineIds: Set<String>? = nil
) -> CreationOptions {
  let realOnline: [String]
  if let explicit = realOnlineMachineIds {
    realOnline = Array(explicit).sorted()
  } else if let existing = base.onlineMachineIds {
    realOnline = existing
  } else {
    var seenOnline = Set<String>()
    realOnline = base.agents.compactMap { agent in
      seenOnline.insert(agent.machineId).inserted ? agent.machineId : nil
    }
  }

  guard !readyCloudMachineIds.isEmpty else {
    var unchanged = base
    if unchanged.onlineMachineIds == nil {
      unchanged.onlineMachineIds = realOnline
    }
    return unchanged
  }

  var agents = base.agents
  var seenAgentKeys = Set(agents.map(\.key))
  var addedCloudAgent = false
  for agent in offline.agents where readyCloudMachineIds.contains(agent.machineId) {
    if seenAgentKeys.insert(agent.key).inserted {
      agents.append(agent)
      addedCloudAgent = true
    }
  }

  var capabilities = base.capabilities
  var seenCapKeys = Set(capabilities.map { capabilityKey($0) })
  for capability in offline.capabilities where readyCloudMachineIds.contains(capability.machineId) {
    if seenCapKeys.insert(capabilityKey(capability)).inserted {
      capabilities.append(capability)
    }
  }

  var availability = base.availability
  if addedCloudAgent && (availability == nil || availability == "offline") {
    availability = "online"
  }

  return CreationOptions(
    availability: availability,
    onlineMachineIds: realOnline,
    sessionId: base.sessionId,
    project: base.project ?? offline.project,
    agents: agents,
    capabilities: capabilities
  )
}

private func capabilityKey(_ capability: Capability) -> String {
  "\(capability.machineId)|\(capability.agentConfigId ?? "")|\(capability.cliType)|\(capability.agentType)"
}

enum CloudMachineWakeReason: Equatable, Sendable {
  case send
  case manual
}

enum CloudMachineWakeStatus: String, Equatable, Sendable {
  case skipped
  case awake
  case waking
  case deferredSend = "deferred_send"
  case failed
}

struct CloudMachineWakeOutcome: Equatable, Sendable {
  let status: CloudMachineWakeStatus
  let errorMessage: String?

  static let skipped = CloudMachineWakeOutcome(status: .skipped, errorMessage: nil)
  static let awake = CloudMachineWakeOutcome(status: .awake, errorMessage: nil)
  static let waking = CloudMachineWakeOutcome(status: .waking, errorMessage: nil)
  static let deferredSend = CloudMachineWakeOutcome(status: .deferredSend, errorMessage: nil)
}

@MainActor
final class CloudMachineWakeCoordinator {
  static let defaultCooldownSeconds: TimeInterval = 5
  static let defaultTimeoutSeconds: TimeInterval = 90

  struct ScopeKey: Hashable {
    let workspaceId: String
    let machineId: String
  }

  typealias Trigger = @MainActor (_ workspaceId: String, _ machineId: String) async throws -> String?
  typealias TimeoutScheduler = @MainActor (_ delay: TimeInterval, _ action: @escaping @MainActor () -> Void) -> (() -> Void)

  private let now: @MainActor () -> TimeInterval
  private let cooldownSeconds: TimeInterval
  private let timeoutSeconds: TimeInterval
  private let scheduleTimeout: TimeoutScheduler
  private let triggerWake: Trigger

  var onChange: (() -> Void)?

  private var wakingDeadlines: [ScopeKey: TimeInterval] = [:]
  private var timeoutCancels: [ScopeKey: () -> Void] = [:]
  private var cooldownUntil: [ScopeKey: TimeInterval] = [:]
  private var inFlight: [ScopeKey: Task<(outcome: CloudMachineWakeOutcome, error: Error?), Never>] = [:]
  private var inFlightTokens: [ScopeKey: UUID] = [:]
  private var deferredSendKeys: Set<ScopeKey> = []
  private var lastPowerStates: [ScopeKey: CloudMachinePowerState] = [:]
  private var lastLifecycleStates: [ScopeKey: CloudMachineLifecycleState] = [:]
  private var wakeBaselines: [ScopeKey: Double] = [:]

  init(
    now: @escaping @MainActor () -> TimeInterval = { Date().timeIntervalSinceReferenceDate },
    cooldownSeconds: TimeInterval = CloudMachineWakeCoordinator.defaultCooldownSeconds,
    timeoutSeconds: TimeInterval = CloudMachineWakeCoordinator.defaultTimeoutSeconds,
    scheduleTimeout: TimeoutScheduler? = nil,
    triggerWake: @escaping Trigger
  ) {
    self.now = now
    self.cooldownSeconds = cooldownSeconds
    self.timeoutSeconds = timeoutSeconds
    self.scheduleTimeout = scheduleTimeout ?? { delay, action in
      let task = Task { @MainActor in
        let nanoseconds = UInt64(max(0, delay) * 1_000_000_000)
        try? await Task.sleep(nanoseconds: nanoseconds)
        guard !Task.isCancelled else { return }
        action()
      }
      return { task.cancel() }
    }
    self.triggerWake = triggerWake
  }

  func wakingMachineIds(for workspaceId: String) -> Set<String> {
    purgeExpiredTimeouts()
    return Set(wakingDeadlines.keys.filter { $0.workspaceId == workspaceId }.map(\.machineId))
  }

  func isWaking(workspaceId: String, machineId: String) -> Bool {
    purgeExpiredTimeouts()
    return wakingDeadlines[ScopeKey(workspaceId: workspaceId, machineId: machineId)] != nil
  }

  func clearWorkspace(_ workspaceId: String) {
    var changed = false
    for key in Array(wakingDeadlines.keys) where key.workspaceId == workspaceId {
      wakingDeadlines.removeValue(forKey: key)
      timeoutCancels.removeValue(forKey: key)?()
      changed = true
    }
    for key in Array(cooldownUntil.keys) where key.workspaceId == workspaceId {
      cooldownUntil.removeValue(forKey: key)
    }
    for key in Array(inFlight.keys) where key.workspaceId == workspaceId {
      inFlight[key]?.cancel()
      inFlight.removeValue(forKey: key)
      inFlightTokens.removeValue(forKey: key)
    }
    for key in deferredSendKeys where key.workspaceId == workspaceId {
      deferredSendKeys.remove(key)
    }
    for key in Array(lastPowerStates.keys) where key.workspaceId == workspaceId {
      lastPowerStates.removeValue(forKey: key)
    }
    for key in Array(lastLifecycleStates.keys) where key.workspaceId == workspaceId {
      lastLifecycleStates.removeValue(forKey: key)
    }
    for key in Array(wakeBaselines.keys) where key.workspaceId == workspaceId {
      wakeBaselines.removeValue(forKey: key)
    }
    if changed { onChange?() }
  }

  func resetAll() {
    for cancel in timeoutCancels.values { cancel() }
    for task in inFlight.values { task.cancel() }
    let hadWaking = !wakingDeadlines.isEmpty
    wakingDeadlines.removeAll()
    timeoutCancels.removeAll()
    cooldownUntil.removeAll()
    inFlight.removeAll()
    deferredSendKeys.removeAll()
    lastPowerStates.removeAll()
    lastLifecycleStates.removeAll()
    wakeBaselines.removeAll()
    if hadWaking { onChange?() }
  }

  @discardableResult
  func reconcile(
    workspaceId: String,
    machines: [CloudMachineSummary],
    realOnlineMachineIds: Set<String>
  ) -> [String] {
    var changed = purgeExpiredTimeouts(notify: false)
    var deferredToFlush: [String] = []
    let presentIds = Set(machines.map(\.lodyMachineId))

    for key in Array(wakingDeadlines.keys) where key.workspaceId == workspaceId && !presentIds.contains(key.machineId) {
      wakingDeadlines.removeValue(forKey: key)
      timeoutCancels.removeValue(forKey: key)?()
      wakeBaselines.removeValue(forKey: key)
      deferredSendKeys.remove(key)
      changed = true
    }

    for machine in machines {
      let key = ScopeKey(workspaceId: workspaceId, machineId: machine.lodyMachineId)
      let prevPower = lastPowerStates[key]
      let prevLifecycle = lastLifecycleStates[key]
      lastPowerStates[key] = machine.powerState
      lastLifecycleStates[key] = machine.lifecycleState

      let isRealOnline = realOnlineMachineIds.contains(machine.lodyMachineId)
      if isRealOnline && machine.powerState != .asleep && machine.powerState != .stopping {
        if clearWaking(key, notify: false) {
          changed = true
        }
      }

      if !machine.isReadyLifecycle {
        if clearWaking(key, notify: false) {
          changed = true
        }
        deferredSendKeys.remove(key)
        continue
      }

      if machine.powerState == .asleep || machine.powerState == .stopping {
        let transitionedDown = prevPower != nil && prevPower != .asleep && prevPower != .stopping
        let baseline = wakeBaselines[key]
        let updatedAfterWake = baseline != nil && machine.updatedAt > baseline!
        if transitionedDown || updatedAfterWake {
          cooldownUntil.removeValue(forKey: key)
          if clearWaking(key, notify: false) {
            changed = true
          }
        }
      }

      if machine.lifecycleState == .ready, deferredSendKeys.remove(key) != nil {
        let stillNeedsWake = !isRealOnline || machine.powerState == .asleep || machine.powerState == .stopping
        if stillNeedsWake || prevLifecycle == .updatingSpec {
          deferredToFlush.append(machine.lodyMachineId)
        }
      }
    }

    if changed { onChange?() }
    return deferredToFlush
  }

  func ensureAwake(
    workspaceId: String,
    machine: CloudMachineSummary?,
    isRealOnline: Bool,
    reason: CloudMachineWakeReason,
    force: Bool = false
  ) async throws -> CloudMachineWakeOutcome {
    guard let machine, !workspaceId.isEmpty else {
      return .skipped
    }
    let key = ScopeKey(workspaceId: workspaceId, machineId: machine.lodyMachineId)

    guard machine.isReadyLifecycle else {
      _ = clearWaking(key, notify: true)
      deferredSendKeys.remove(key)
      return .skipped
    }

    if machine.lifecycleState == .updatingSpec {
      if reason == .send {
        deferredSendKeys.insert(key)
        return .deferredSend
      }
      return .skipped
    }

    if isRealOnline && machine.powerState != .asleep && machine.powerState != .stopping {
      _ = clearWaking(key, notify: true)
      deferredSendKeys.remove(key)
      return .awake
    }

    if let running = inFlight[key] {
      let result = await running.value
      if let err = result.error, reason == .manual || force {
        throw err
      }
      return result.outcome
    }

    if !force && reason == .send, let until = cooldownUntil[key], now() < until {
      if isWaking(workspaceId: workspaceId, machineId: machine.lodyMachineId) {
        return .waking
      }
      return .skipped
    }

    let requestStart = now()
    markWaking(key, baselineUpdatedAt: machine.updatedAt, at: requestStart)
    cooldownUntil[key] = requestStart + cooldownSeconds

    let trigger = self.triggerWake
    let token = UUID()
    let task = Task<(outcome: CloudMachineWakeOutcome, error: Error?), Never> { @MainActor [weak self] in
      do {
        let status = try await trigger(workspaceId, machine.lodyMachineId)
        guard let self, self.inFlightTokens[key] == token else {
          return (.skipped, nil)
        }
        if status == "awake" && isRealOnline {
          _ = self.clearWaking(key, notify: true)
          return (.awake, nil)
        }
        return (.waking, nil)
      } catch is CancellationError {
        return (.skipped, nil)
      } catch {
        guard let self else {
          return (CloudMachineWakeOutcome(status: .failed, errorMessage: nil), error)
        }
        if self.inFlightTokens[key] == token {
          self.cooldownUntil.removeValue(forKey: key)
          _ = self.clearWaking(key, notify: true)
        }
        if reason == .manual || force {
          let message = CloudMachineFormatting.mapOperationError(
            error,
            fallback: String(localized: "cloudMachines.compute.wakeFailed", bundle: .lody)
          )
          return (CloudMachineWakeOutcome(status: .failed, errorMessage: message), error)
        }
        return (CloudMachineWakeOutcome(status: .failed, errorMessage: nil), error)
      }
    }
    inFlight[key] = task
    inFlightTokens[key] = token
    let result = await task.value
    if inFlightTokens[key] == token {
      inFlight.removeValue(forKey: key)
      inFlightTokens.removeValue(forKey: key)
    }

    if let err = result.error, reason == .manual || force {
      throw err
    }
    return result.outcome
  }

  private func markWaking(_ key: ScopeKey, baselineUpdatedAt: Double, at currentTime: TimeInterval) {
    timeoutCancels.removeValue(forKey: key)?()
    wakingDeadlines[key] = currentTime + timeoutSeconds
    wakeBaselines[key] = baselineUpdatedAt
    let deadline = currentTime + timeoutSeconds
    timeoutCancels[key] = scheduleTimeout(timeoutSeconds) { [weak self] in
      guard let self else { return }
      if self.wakingDeadlines[key] == deadline {
        _ = self.clearWaking(key, notify: true)
      }
    }
    onChange?()
  }

  private func clearWaking(_ key: ScopeKey, notify: Bool) -> Bool {
    let had = wakingDeadlines.removeValue(forKey: key) != nil
    timeoutCancels.removeValue(forKey: key)?()
    wakeBaselines.removeValue(forKey: key)
    if had && notify { onChange?() }
    return had
  }

  @discardableResult
  private func purgeExpiredTimeouts(notify: Bool = true) -> Bool {
    let currentTime = now()
    var removed = false
    for (key, deadline) in wakingDeadlines where currentTime >= deadline {
      wakingDeadlines.removeValue(forKey: key)
      timeoutCancels.removeValue(forKey: key)?()
      wakeBaselines.removeValue(forKey: key)
      removed = true
    }
    if removed && notify { onChange?() }
    return removed
  }
}
