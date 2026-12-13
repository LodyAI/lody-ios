import LodyCore
import XCTest
@testable import LodyKit

@MainActor
final class CloudMachinesTests: XCTestCase {
  private func summary(
    machineId: String = "cloud-1",
    workspaceId: String = "ws-1",
    name: String = "Cloud Box",
    shape: CloudMachineShape = .m4,
    lifecycleState: CloudMachineLifecycleState = .ready,
    powerState: CloudMachinePowerState = .asleep,
    provisionStage: CloudMachineProvisionStage? = nil,
    region: String = "iad",
    lastError: String? = nil,
    updatedAt: Double = 100
  ) -> CloudMachineSummary {
    CloudMachineSummary(
      id: "cm-\(machineId)",
      workspaceId: workspaceId,
      lodyMachineId: machineId,
      displayName: name,
      shape: shape,
      appliedShape: shape,
      lifecycleState: lifecycleState,
      powerState: powerState,
      provisionStage: provisionStage,
      provisionStartedAt: nil,
      region: region,
      lastWokenAt: nil,
      lastError: lastError,
      createdAt: 1,
      updatedAt: updatedAt
    )
  }

  func testParsesCloudMachinePayloadsAndDefaultsMissingRegion() {
    let raw: [[String: Any]] = [
      [
        "_id": "doc-1",
        "workspaceId": "ws-1",
        "lodyMachineId": "cloud-1",
        "displayName": "Box 1",
        "shape": "m-4",
        "lifecycleState": "ready",
        "powerState": "asleep",
        "createdAt": 10,
        "updatedAt": 20,
      ],
      [
        "id": "doc-2",
        "workspaceId": "ws-1",
        "lodyMachineId": "cloud-2",
        "displayName": "Box 2",
        "shape": "b-16",
        "appliedShape": "m-8",
        "lifecycleState": "updating_spec",
        "powerState": "waking",
        "provisionStage": "booting_daemon",
        "region": "sjc",
        "lastWokenAt": 500,
        "lastError": "Transient boot warning",
        "createdAt": 11,
        "updatedAt": 21,
      ],
    ]
    let parsed = CloudMachineSummary.parseList(raw)
    XCTAssertEqual(parsed.count, 2)
    XCTAssertEqual(parsed[0].id, "doc-1")
    XCTAssertEqual(parsed[0].region, "")
    XCTAssertEqual(parsed[0].shape, .m4)
    XCTAssertEqual(parsed[1].id, "doc-2")
    XCTAssertEqual(parsed[1].shape, .b16)
    XCTAssertEqual(parsed[1].appliedShape, .m8)
    XCTAssertEqual(parsed[1].lifecycleState, .updatingSpec)
    XCTAssertEqual(parsed[1].powerState, .waking)
    XCTAssertEqual(parsed[1].provisionStage, .bootingDaemon)
    XCTAssertEqual(parsed[1].region, "sjc")
  }

  func testDisplayStatePrecedenceUsesRealOnlineSeparately() {
    XCTAssertEqual(
      CloudMachineFormatting.resolveDisplayState(
        lifecycleState: .error, powerState: .runningAlias, isRealOnline: true, isLocallyWaking: true
      ),
      .error
    )
    XCTAssertEqual(
      CloudMachineFormatting.resolveDisplayState(
        lifecycleState: .provisioning, powerState: .asleep, isRealOnline: false, isLocallyWaking: false
      ),
      .provisioning
    )
    XCTAssertEqual(
      CloudMachineFormatting.resolveDisplayState(
        lifecycleState: .updatingSpec, powerState: .awake, isRealOnline: true, isLocallyWaking: false
      ),
      .updatingSpec
    )
    XCTAssertEqual(
      CloudMachineFormatting.resolveDisplayState(
        lifecycleState: .ready, powerState: .asleep, isRealOnline: false, isLocallyWaking: true
      ),
      .waking
    )
    XCTAssertEqual(
      CloudMachineFormatting.resolveDisplayState(
        lifecycleState: .ready, powerState: .stopping, isRealOnline: true, isLocallyWaking: false
      ),
      .stopping
    )
    XCTAssertEqual(
      CloudMachineFormatting.resolveDisplayState(
        lifecycleState: .ready, powerState: .asleep, isRealOnline: true, isLocallyWaking: false
      ),
      .asleep
    )
    XCTAssertEqual(
      CloudMachineFormatting.resolveDisplayState(
        lifecycleState: .ready, powerState: .awake, isRealOnline: true, isLocallyWaking: false
      ),
      .awake
    )
    XCTAssertEqual(
      CloudMachineFormatting.resolveDisplayState(
        lifecycleState: .ready, powerState: .awake, isRealOnline: false, isLocallyWaking: false
      ),
      .asleep
    )
  }

  func testMergeReadyCloudCreationOptionsPreservesRealOnlineIdsAndUpgradesOffline() {
    let baseAgent = CreationAgent(
      id: "agent-local", name: "Claude", machineId: "mac-1", machineName: "Mac", cliType: "claude", agentType: "claude"
    )
    let cloudAgent = CreationAgent(
      id: "agent-cloud", name: "Codex", machineId: "cloud-1", machineName: "Cloud Box", cliType: "codex", agentType: "codex"
    )
    let nonReadyAgent = CreationAgent(
      id: "agent-down", name: "Offline", machineId: "linux-down", machineName: "Down", cliType: "codex", agentType: "codex"
    )
    let cloudCap = Capability(
      machineId: "cloud-1", agentConfigId: "agent-cloud", cliType: "codex", agentType: "codex",
      models: [CapabilityChoice(id: "gpt-5", name: "GPT-5")]
    )
    let base = CreationOptions(
      availability: "offline",
      sessionId: "sess-1",
      project: nil,
      agents: [],
      capabilities: []
    )
    let offline = CreationOptions(
      availability: "online",
      sessionId: "sess-1",
      project: CreateProject(id: "proj-1", machineId: "cloud-1", name: "Cloud Proj", rootPath: "/work"),
      agents: [baseAgent, cloudAgent, nonReadyAgent],
      capabilities: [cloudCap]
    )

    let merged = mergeReadyCloudCreationOptions(
      base: base,
      offline: offline,
      readyCloudMachineIds: ["cloud-1"],
      realOnlineMachineIds: []
    )
    XCTAssertEqual(merged.availability, "online")
    XCTAssertEqual(merged.agents.map(\.machineId), ["cloud-1"])
    XCTAssertEqual(merged.capabilities.count, 1)
    XCTAssertEqual(merged.onlineMachineIds, [])
    XCTAssertEqual(merged.project?.id, "proj-1")
  }

  func testWakeCoordinatorCoalescesEnforcesCooldownResetsOnSleepAndHonorsTimeout() async throws {
    var nowSec: TimeInterval = 1_000
    var scheduledTimeouts: [(delay: TimeInterval, fire: @MainActor () -> Void)] = []
    var calls: [String] = []
    var pendingContinue: CheckedContinuation<String?, Error>?

    let coordinator = CloudMachineWakeCoordinator(
      now: { nowSec },
      cooldownSeconds: 5,
      timeoutSeconds: 90,
      scheduleTimeout: { delay, action in
        scheduledTimeouts.append((delay, action))
        return {}
      },
      triggerWake: { _, machineId in
        calls.append("\(machineId)@\(Int(nowSec))")
        if calls.count == 1 {
          return try await withCheckedThrowingContinuation { cont in
            pendingContinue = cont
          }
        }
        return "waking"
      }
    )

    let asleepMachine = summary(powerState: .asleep, updatedAt: 100)
    let firstTask = Task { @MainActor in
      try await coordinator.ensureAwake(
        workspaceId: "ws-1", machine: asleepMachine, isRealOnline: false, reason: .send
      )
    }
    for _ in 0..<200 where pendingContinue == nil {
      try await Task.sleep(nanoseconds: 1_000_000)
    }
    guard let pendingContinue else {
      firstTask.cancel()
      XCTFail("triggerWake continuation was never installed")
      return
    }
    let secondTask = Task { @MainActor in
      try await coordinator.ensureAwake(
        workspaceId: "ws-1", machine: asleepMachine, isRealOnline: false, reason: .send
      )
    }
    await Task.yield()
    try await Task.sleep(nanoseconds: 2_000_000)
    XCTAssertTrue(coordinator.isWaking(workspaceId: "ws-1", machineId: "cloud-1"))
    XCTAssertEqual(calls.count, 1)
    pendingContinue.resume(returning: "waking")
    let r1 = try await firstTask.value
    let r2 = try await secondTask.value
    XCTAssertEqual(r1.status, .waking)
    XCTAssertEqual(r2.status, .waking)

    // Within 5s cooldown, send is skipped without issuing a new trigger.
    nowSec += 3
    let throttled = try await coordinator.ensureAwake(
      workspaceId: "ws-1", machine: asleepMachine, isRealOnline: false, reason: .send
    )
    XCTAssertEqual(calls.count, 1)
    XCTAssertEqual(throttled.status, .waking)

    // Manual wake bypasses cooldown and issues a new request.
    let manual = try await coordinator.ensureAwake(
      workspaceId: "ws-1", machine: asleepMachine, isRealOnline: false, reason: .manual, force: true
    )
    XCTAssertEqual(calls.count, 2)
    XCTAssertEqual(manual.status, .waking)

    // Timeout clears local waking state.
    nowSec += 91
    scheduledTimeouts.last?.fire()
    XCTAssertFalse(coordinator.isWaking(workspaceId: "ws-1", machineId: "cloud-1"))

    // Reconcile transitioning waking -> asleep clears cooldown so next send wakes immediately.
    _ = coordinator.reconcile(
      workspaceId: "ws-1",
      machines: [summary(powerState: .waking, updatedAt: 150)],
      realOnlineMachineIds: []
    )
    _ = coordinator.reconcile(
      workspaceId: "ws-1",
      machines: [summary(powerState: .asleep, updatedAt: 160)],
      realOnlineMachineIds: []
    )
    let immediateAfterSleep = try await coordinator.ensureAwake(
      workspaceId: "ws-1", machine: summary(powerState: .asleep, updatedAt: 160), isRealOnline: false, reason: .send
    )
    XCTAssertEqual(calls.count, 3)
    XCTAssertEqual(immediateAfterSleep.status, .waking)
  }

  func testWakeCoordinatorDefersSendDuringUpdatingSpecAndFlushesOnReady() async throws {
    var wakeCalls = 0
    let coordinator = CloudMachineWakeCoordinator(
      now: { 100 },
      triggerWake: { _, _ in
        wakeCalls += 1
        return "waking"
      }
    )

    let updating = summary(lifecycleState: .updatingSpec, powerState: .asleep)
    let outcome = try await coordinator.ensureAwake(
      workspaceId: "ws-1", machine: updating, isRealOnline: false, reason: .send
    )
    XCTAssertEqual(outcome.status, .deferredSend)
    XCTAssertEqual(wakeCalls, 0)

    let readyStillAsleep = summary(lifecycleState: .ready, powerState: .asleep)
    let toFlush = coordinator.reconcile(
      workspaceId: "ws-1",
      machines: [readyStillAsleep],
      realOnlineMachineIds: []
    )
    XCTAssertEqual(toFlush, ["cloud-1"])
  }

  func testWakeCoordinatorSwallowsSendErrorAndPropagatesManualError() async {
    let coordinator = CloudMachineWakeCoordinator(
      now: { 100 },
      triggerWake: { _, _ in
        throw NSError(domain: "LodyKit.ConvexCloud", code: 400, userInfo: [
          NSLocalizedDescriptionKey: "daemon_boot_failed",
        ])
      }
    )
    let machine = summary(powerState: .asleep)

    let autoResult = try? await coordinator.ensureAwake(
      workspaceId: "ws-1", machine: machine, isRealOnline: false, reason: .send
    )
    XCTAssertEqual(autoResult?.status, .failed)
    XCTAssertFalse(coordinator.isWaking(workspaceId: "ws-1", machineId: "cloud-1"))

    do {
      _ = try await coordinator.ensureAwake(
        workspaceId: "ws-1", machine: machine, isRealOnline: false, reason: .manual, force: true
      )
      XCTFail("Manual wake should rethrow")
    } catch {
      let message = CloudMachineFormatting.mapOperationError(error, fallback: "Fallback")
      XCTAssertFalse(message.isEmpty)
      XCTAssertNotEqual(message, "daemon_boot_failed")
    }
  }

  func testErrorSanitizationBlocksRawConvexAndProviderMessages() {
    XCTAssertNil(CloudMachineFormatting.lastError("   "))
    XCTAssertEqual(CloudMachineFormatting.lastError("Simple user readable notice"), "Simple user readable notice")

    let fallback = String(localized: "cloudMachines.compute.errorFallback", bundle: .lody)
    XCTAssertEqual(CloudMachineFormatting.lastError("[CONVEX A(cloudMachines:wake)] Server Error"), fallback)
    XCTAssertEqual(CloudMachineFormatting.lastError("Internal provider sandbox 502 error"), fallback)
    XCTAssertEqual(CloudMachineFormatting.lastError("{\"error\":\"boom\"}"), fallback)

    let rawConvex = NSError(domain: "LodyKit.ConvexCloud", code: 500, userInfo: [
      NSLocalizedDescriptionKey: "[CONVEX A(cloudMachines:sleep)] Server Error",
    ])
    XCTAssertEqual(CloudMachineFormatting.mapOperationError(rawConvex, fallback: "Safe fallback"), "Safe fallback")

    let quotaError = NSError(domain: "LodyKit.ConvexCloud", code: 400, userInfo: [
      NSLocalizedDescriptionKey: "quota_exceeded",
    ])
    XCTAssertEqual(
      CloudMachineFormatting.mapOperationError(quotaError, fallback: "Safe fallback"),
      String(localized: "cloudMachines.errors.quotaExceeded", bundle: .lody)
    )
  }
}

private extension CloudMachinePowerState {
  static var runningAlias: CloudMachinePowerState { .awake }
}
