import XCTest
import LodyCore

final class CloudMachineTests: XCTestCase {
  func testOnlyReadyMachinesInTheRequestedWorkspaceAreSelectable() throws {
    let data = Data("""
    [{"workspaceId":"w","lodyMachineId":"cloud","lifecycleState":"ready","powerState":"asleep"},
     {"workspaceId":"w","lodyMachineId":"changing","lifecycleState":"updating_spec"},
     {"workspaceId":"w","lodyMachineId":"broken","lifecycleState":"error"},
     {"workspaceId":"w","lodyMachineId":"deleted","lifecycleState":"removing"},
     {"workspaceId":"other","lodyMachineId":"other","lifecycleState":"ready"}]
    """.utf8)
    XCTAssertEqual(Set(try CloudMachine.selectable(data, workspace: "w").keys), ["cloud", "changing"])
  }

  func testMergeKeepsLiveSelectionAndExcludesOfflineComputers() {
    func agent(_ id: String) -> CreationAgent {
      .init(id: "config", name: "agent", machineId: id, machineName: id, cliType: "builtin", agentType: "codex")
    }
    let all = CreationOptions(sessionId: "snapshot", agents: [agent("cloud"), agent("local")],
      capabilities: ["cloud", "local"].map { Capability(machineId: $0, agentConfigId: "config", cliType: "builtin", agentType: "codex") })
    var base = CreationOptions(availability: "offline", sessionId: "new", agents: [], capabilities: [])
    let merged = base.includingCloudAgents(from: all, machines: ["cloud"])
    XCTAssertEqual(merged.agents.map(\.machineId), ["cloud"])
    XCTAssertEqual(merged.capabilities.map(\.machineId), ["cloud"])
    XCTAssertEqual(merged.sessionId, "new")
    XCTAssertEqual(merged.availability, "online")
    XCTAssertEqual(merged.includingCloudAgents(from: all, machines: ["cloud"]), merged)
    base.availability = "unknown"
    XCTAssertEqual(base.includingCloudAgents(from: all, machines: ["cloud"]), base)
    base.availability = "online"
    base.agents = [agent("live")]
    XCTAssertEqual(base.includingCloudAgents(from: all, machines: ["cloud"]).agents.map(\.machineId), ["live", "cloud"])
  }
}
