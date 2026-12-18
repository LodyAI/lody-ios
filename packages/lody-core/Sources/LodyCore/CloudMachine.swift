import Foundation

/// Availability for chat is independent of the daemon's presence heartbeat.
public struct CloudMachine: Decodable, Sendable {
  public let workspaceId: String
  public let lodyMachineId: String
  public let lifecycleState: String
  public let displayName: String?

  public static func selectable(_ data: Data, workspace: String) throws -> [String: CloudMachine] {
    let rows = try JSONDecoder().decode([CloudMachine].self, from: data)
    var result = [String: CloudMachine]()
    for row in rows where row.workspaceId == workspace && !row.lodyMachineId.isEmpty {
      if row.lifecycleState == "ready" || row.lifecycleState == "updating_spec" {
        result[row.lodyMachineId] = row
      }
    }
    return result
  }
}

extension CreationOptions {
  public func includingCloudAgents(from snapshot: CreationOptions, machines: Set<String>) -> Self {
    guard availability != "unknown", project?.id == snapshot.project?.id else { return self }
    var merged = self
    var keys = Set(agents.map(\.key))
    let additions = snapshot.agents.filter { machines.contains($0.machineId) && keys.insert($0.key).inserted }
    guard !additions.isEmpty else { return self }
    merged.agents += additions
    let addedMachines = Set(additions.map(\.machineId))
    for item in snapshot.capabilities where addedMachines.contains(item.machineId) {
      if !merged.capabilities.contains(where: {
        $0.machineId == item.machineId && $0.agentConfigId == item.agentConfigId &&
          $0.cliType == item.cliType && $0.agentType == item.agentType
      }) { merged.capabilities.append(item) }
    }
    if availability == "offline" { merged.availability = "online" }
    return merged
  }
}
