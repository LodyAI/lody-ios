import LodyCore
import XCTest
@testable import LodyKit

final class CreateMachineOverviewTests: XCTestCase {
  func testTelemetryFormatsCpuMemoryDiskUsedPercentAndThresholds() {
    let normal = CreateMachineOverview.telemetryMetrics(
      RuntimeContract.MachineResources(cp: 384, cc: 16, mu: 392, mt: 640, df: 1420, dt: 5000)
    )
    XCTAssertEqual(normal.map(\.kind), [.cpu, .memory, .disk])
    XCTAssertEqual(normal[0].value, "24%")
    XCTAssertEqual(normal[0].tone, .normal)
    XCTAssertEqual(normal[1].value, "61%")
    XCTAssertEqual(normal[1].tone, .normal)
    XCTAssertEqual(normal[2].value, "72%")
    XCTAssertEqual(normal[2].tone, .normal)

    let stressed = CreateMachineOverview.telemetryMetrics(
      RuntimeContract.MachineResources(cp: 720, cc: 8, mu: 155, mt: 160, df: 40, dt: 1000)
    )
    XCTAssertEqual(stressed[0].value, "90%")
    XCTAssertEqual(stressed[0].tone, .warning)
    XCTAssertEqual(stressed[1].value, "97%")
    XCTAssertEqual(stressed[1].tone, .critical)
    XCTAssertEqual(stressed[2].value, "96%")
    XCTAssertEqual(stressed[2].tone, .critical)

    let noDisk = CreateMachineOverview.telemetryMetrics(
      RuntimeContract.MachineResources(cp: 100, cc: 4, mu: 20, mt: 80)
    )
    XCTAssertEqual(noDisk.map(\.kind), [.cpu, .memory])
  }

  func testSleepingCloudIsAvailableForChatWithoutLiveHardwareMetrics() throws {
    let presence = SettingsMachinePresence(state: "live", onlineMachineIds: [],
      machineResources: ["vm": RuntimeContract.MachineResources(cp: 100, cc: 4, mu: 20, mt: 80)])
    let overview = try XCTUnwrap(CreateMachineOverview.make(machineId: "vm", machineName: "VM",
      os: "linux", presence: presence, agentUsage: nil, activeAgentConfigId: nil, cloud: true))
    XCTAssertEqual(overview.status, .online)
    XCTAssertEqual(overview.symbol, "cloud")
    XCTAssertTrue(overview.metrics.isEmpty)
    XCTAssertEqual(presence.status(of: "vm"), "offline")
  }

  func testMachineThatReportedNothingYetShowsNoOverview() {
    for online in [["mac"], []] {
      let presence = SettingsMachinePresence(state: "live", onlineMachineIds: online)
      XCTAssertNil(CreateMachineOverview.make(machineId: "mac", machineName: "Office Mac", os: nil,
        presence: presence, agentUsage: nil, activeAgentConfigId: nil))
      XCTAssertEqual(CreateMachineOverview.make(machineId: "mac", machineName: "Office Mac", os: "darwin",
        presence: presence, agentUsage: nil, activeAgentConfigId: nil)?.osLabel, "macOS")
    }
  }

  func testOfflineMachineOmitsStaleResourcesButKeepsStatusAndUsedQuotas() {
    let presence = SettingsMachinePresence(
      state: "live",
      onlineMachineIds: [],
      machineResources: [
        "mac": RuntimeContract.MachineResources(cp: 400, cc: 8, mu: 120, mt: 320),
      ]
    )
    let usage = AgentUsage(
      configs: [
        AgentUsageConfig(id: "c1", name: "Claude", provider: "claude", eligible: true, rateLimitsAvailable: true),
      ],
      quotas: [
        AgentQuota(id: "claude", provider: "claude", agentConfigId: "c1", name: nil, windows: [
          UsageWindow(label: nil, usedPercent: 30, duration: 18_000, resetsAt: nil),
        ]),
      ]
    )
    let overview = CreateMachineOverview.make(
      machineId: "mac",
      machineName: "My Mac Studio",
      os: "darwin",
      presence: presence,
      agentUsage: usage,
      activeAgentConfigId: "c1"
    )
    XCTAssertEqual(overview?.status, .offline)
    XCTAssertEqual(overview?.symbol, "macstudio")
    XCTAssertEqual(overview?.osLabel, "macOS")
    XCTAssertTrue(overview?.metrics.isEmpty == true)
    XCTAssertNil(overview?.hardwareSpec)
    XCTAssertEqual(overview?.agentQuotas.count, 1)
    XCTAssertEqual(overview?.agentQuotas.first?.primaryWindows.first?.usedPercent, 30)
  }

  func testAntigravityPrioritizesGeminiModelsWindowsOverOtherModelGroups() {
    let usage = AgentUsage(
      configs: [
        AgentUsageConfig(id: "ag-1", name: "Antigravity", provider: "antigravity", eligible: true, rateLimitsAvailable: true),
      ],
      quotas: [
        AgentQuota(id: "antigravity-acp", provider: "antigravity", agentConfigId: "ag-1", name: nil, windows: [
          UsageWindow(label: "Gemini Models", usedPercent: 3, duration: 604_800, resetsAt: 6_000),
          UsageWindow(label: "Gemini Models", usedPercent: 13, duration: 18_000, resetsAt: 2_000),
          UsageWindow(label: "Claude and GPT models", usedPercent: 50, duration: 604_800, resetsAt: 5_000),
          UsageWindow(label: "Claude and GPT models", usedPercent: 0, duration: 18_000, resetsAt: nil),
        ]),
      ]
    )
    let items = CreateMachineOverview.agentQuotaItems(usage: usage, activeAgentConfigId: "ag-1")
    XCTAssertEqual(items.count, 1)
    XCTAssertEqual(items[0].primaryWindows.map(\.shortLabel), ["5h", "7d"])
    XCTAssertEqual(items[0].primaryWindows.map(\.usedPercent), [13, 3])
    XCTAssertEqual(items[0].primaryWindows.map(\.rawLabel), ["Gemini Models", "Gemini Models"])
    XCTAssertEqual(items[0].extraWindowCount, 2)
    XCTAssertEqual(items[0].allWindows.count, 4)
  }

  func testAgentQuotasFilterIneligibleAndSelectTwoHighestUsedOrderedByDuration() {
    let usage = AgentUsage(
      configs: [
        AgentUsageConfig(id: "a1", name: "Work Codex", provider: "codex", eligible: true, rateLimitsAvailable: true),
        AgentUsageConfig(id: "a2", name: "Personal Codex", provider: "codex", eligible: true, rateLimitsAvailable: true),
        AgentUsageConfig(id: "a3", name: "API Key Claude", provider: "claude", eligible: false, rateLimitsAvailable: true),
        AgentUsageConfig(id: "a4", name: "No Limit", provider: "grok", eligible: true, rateLimitsAvailable: false),
      ],
      quotas: [
        AgentQuota(id: "codex", provider: "codex", agentConfigId: "a1", name: nil, windows: [
          UsageWindow(label: nil, usedPercent: 85, duration: 18_000, resetsAt: 1_000),
          UsageWindow(label: nil, usedPercent: 40, duration: 604_800, resetsAt: 2_000),
        ]),
        AgentQuota(id: "codex_bengalfox", provider: "codex", agentConfigId: "a1", name: "Codex Spark", windows: [
          UsageWindow(label: nil, usedPercent: 10, duration: 18_000, resetsAt: 3_000),
        ]),
        AgentQuota(id: "codex", provider: "codex", agentConfigId: "a2", name: nil, windows: [
          UsageWindow(label: nil, usedPercent: 96, duration: 18_000, resetsAt: 4_000),
        ]),
        AgentQuota(id: "claude", provider: "claude", agentConfigId: "a3", name: nil, windows: [
          UsageWindow(label: nil, usedPercent: 20, duration: 18_000, resetsAt: nil),
        ]),
      ]
    )

    let items = CreateMachineOverview.agentQuotaItems(usage: usage, activeAgentConfigId: "a1")
    XCTAssertEqual(items.map(\.id), ["a2", "a1"])
    XCTAssertEqual(items[0].disambiguator, "Personal Codex")
    XCTAssertEqual(items[0].primaryWindows.first?.tone, .critical)
    XCTAssertEqual(items[0].primaryWindows.first?.usedPercent, 96)
    XCTAssertFalse(items[0].active)

    XCTAssertEqual(items[1].disambiguator, "Work Codex")
    XCTAssertTrue(items[1].active)
    XCTAssertEqual(items[1].primaryWindows.map(\.shortLabel), ["5h", "7d"])
    XCTAssertEqual(items[1].primaryWindows.map(\.usedPercent), [85, 40])
    XCTAssertEqual(items[1].primaryWindows[0].tone, .warning)
    XCTAssertEqual(items[1].extraWindowCount, 1)
    XCTAssertEqual(items[1].allWindows.count, 3)
  }
}
