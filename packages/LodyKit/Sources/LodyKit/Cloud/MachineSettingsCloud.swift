import Foundation
import LodyCore
import UIKit

@MainActor
enum MachineSettingsCloud {
  static func live() -> MachinesService {
    MachinesService(
      scope: {
        let workspace = SettingsWorkspace.current
        guard !workspace.userId.isEmpty, !workspace.workspaceId.isEmpty else { return nil }
        let encrypted = AuthSession.shared.snapshot.account?.workspaces
          .first(where: { $0.id == workspace.workspaceId })?.resolvedMode == .e2ee
        return (workspace.userId, workspace.workspaceId, encrypted)
      },
      load: { userId, workspaceId, encrypted in
        try await loadSnapshot(userId: userId, workspaceId: workspaceId, encrypted: encrypted)
      },
      rename: { userId, workspaceId, machineId, expectedName, newName in
        guard let runtime = DataRuntime.current, runtime.workspace == workspaceId else {
          throw MachineSettingsError.unavailable
        }
        do {
          _ = try await runtime.perform(
            RuntimeContract.Calls.MachineSettings.self,
            .rename(.init(
              workspaceId: workspaceId, userId: userId,
              machineId: machineId, expectedName: expectedName, name: newName
            )),
            timeout: 35
          )
        } catch {
          throw mapRuntimeError(error)
        }
      },
      removeOffline: { userId, workspaceId, machineId, allowAdmin in
        guard let runtime = DataRuntime.current, runtime.workspace == workspaceId else {
          throw MachineSettingsError.unavailable
        }
        do {
          _ = try await runtime.perform(
            RuntimeContract.Calls.MachineSettings.self,
            .remove(.init(
              workspaceId: workspaceId, userId: userId,
              machineId: machineId, allowAdmin: allowAdmin
            )),
            timeout: 35
          )
        } catch {
          throw mapRuntimeError(error)
        }
      },
      ping: { userId, workspaceId, machineId in
        guard let runtime = DataRuntime.current, runtime.workspace == workspaceId else {
          throw MachineSettingsError.unavailable
        }
        do {
          let result = try await runtime.perform(
            RuntimeContract.Calls.MachineSettings.self,
            .ping(.init(workspaceId: workspaceId, userId: userId, machineId: machineId)),
            timeout: 35
          )
          guard let ms = result.latencyMs else { throw MachineSettingsError.unavailable }
          return ms
        } catch {
          throw mapRuntimeError(error)
        }
      },
      setShared: { workspaceId, machineId, shared in
        try await setMachineShared(workspaceId: workspaceId, machineId: machineId, shared: shared)
      },
      credentialCount: { workspaceId, machineId in
        try await readCredentialCount(workspaceId: workspaceId, machineId: machineId)
      },
      revokeCredentials: { workspaceId, machineId in
        try await revokeMachineCredentials(workspaceId: workspaceId, machineId: machineId)
      }
    )
  }

  private static func loadSnapshot(userId: String, workspaceId: String, encrypted: Bool) async throws -> MachinesSnapshot {
    guard let runtime = DataRuntime.current, runtime.workspace == workspaceId else {
      throw MachineSettingsError.unavailable
    }
    let runtimeResult: RuntimeContract.MachineSettingsResult
    do {
      runtimeResult = try await runtime.perform(
        RuntimeContract.Calls.MachineSettings.self,
        .list(.init(workspaceId: workspaceId, userId: userId)),
        timeout: 35
      )
    } catch {
      throw mapRuntimeError(error)
    }

    let items = runtimeResult.machines.map { item in
      MachineItemRecord(
        id: item.id,
        name: item.name,
        os: item.os,
        cliVersion: item.cliVersion,
        ownerUserId: item.ownerUserId,
        hostType: item.hostType.rawValue,
        online: item.online,
        projects: item.projects.map {
          MachineProjectRef(id: $0.id, localProjectId: $0.localProjectId, name: $0.name, rootPath: $0.rootPath)
        },
        agents: item.agents.map {
          MachineAgentRef(id: $0.id, name: $0.name, cliType: $0.cliType, agentType: $0.agentType)
        }
      )
    }

    var overlay = MachineOverlay()
    if let org = await fetchOrganizationInfo(workspaceId: workspaceId, userId: userId) {
      overlay.memberNames = org.memberNames
      overlay.isWorkspaceAdmin = org.isAdmin
      overlay.isMultiMember = org.memberCount > 1
    }

    if !encrypted {
      if let rows = try? await convex("query", path: "machines:listVisibleMachines", args: ["workspaceId": workspaceId]) as? [[String: Any]] {
        overlay.visibility = parseVisibility(rows)
        overlay.visibilityLoaded = true
      }
    }

    return MachinesSnapshot(
      userId: userId,
      workspaceId: workspaceId,
      encrypted: encrypted,
      presenceState: runtimeResult.presenceState.rawValue,
      machines: items,
      overlay: overlay
    )
  }

  private static func setMachineShared(workspaceId: String, machineId: String, shared: Bool) async throws {
    _ = try await convex("mutation", path: "machines:setMachineSharedWithTeam", args: [
      "workspaceId": workspaceId, "machineId": machineId, "sharedWithTeam": shared,
    ])
    guard let rows = try await convex("query", path: "machines:listVisibleMachines", args: ["workspaceId": workspaceId]) as? [[String: Any]] else {
      throw MachineSettingsError.unavailable
    }
    let parsed = parseVisibility(rows)
    guard parsed.contains(where: { $0.machineId == machineId && $0.sharedWithTeam == shared }) else {
      throw MachineSettingsError.unavailable
    }
  }

  private static func readCredentialCount(workspaceId: String, machineId: String) async throws -> Int {
    guard let raw = try await convex("query", path: "machineCredentials:getMachineCredentialState", args: [
      "workspaceId": workspaceId, "machineId": machineId,
    ]) as? [String: Any] else { return 0 }
    if let count = raw["revocableCount"] as? Int { return max(0, count) }
    if let count = raw["revocableCount"] as? Double { return max(0, Int(count)) }
    return 0
  }

  private static func revokeMachineCredentials(workspaceId: String, machineId: String) async throws -> Int {
    guard let raw = try await convex("mutation", path: "machineCredentials:revokeMachineCredentials", args: [
      "workspaceId": workspaceId, "machineId": machineId,
    ]) as? [String: Any] else { throw MachineSettingsError.unavailable }
    if let count = raw["revokedCount"] as? Int { return max(0, count) }
    if let count = raw["revokedCount"] as? Double { return max(0, Int(count)) }
    return 1
  }

  private static func fetchOrganizationInfo(
    workspaceId: String, userId: String
  ) async -> (memberNames: [String: String], isAdmin: Bool, memberCount: Int)? {
    guard let token = try? AuthKeychain.read(), !token.isEmpty else { return nil }
    var components = URLComponents(string: "\(BackendEnvironment.site)/api/auth/organization/get-full-organization")
    components?.queryItems = [URLQueryItem(name: "organizationId", value: workspaceId)]
    guard let url = components?.url?.absoluteString,
          let org = try? await GitHubCloud.request(url, token: token) as? [String: Any],
          org["id"] as? String == workspaceId,
          let members = org["members"] as? [[String: Any]] else { return nil }
    var names: [String: String] = [:]
    var isAdmin = false
    for member in members {
      guard let uid = member["userId"] as? String, !uid.isEmpty else { continue }
      let user = member["user"] as? [String: Any]
      let name = (user?["name"] as? String)?.trimmingCharacters(in: .whitespaces)
      let email = (user?["email"] as? String)?.trimmingCharacters(in: .whitespaces)
      if let name, !name.isEmpty { names[uid] = name }
      else if let email, !email.isEmpty { names[uid] = email }
      if uid == userId, let role = member["role"] as? String {
        let parts = Set(role.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
        isAdmin = !parts.isDisjoint(with: ["owner", "admin"])
      }
    }
    return (names, isAdmin, members.count)
  }

  private static func convex(_ kind: String, path: String, args: [String: Any]) async throws -> Any {
    guard let token = try AuthKeychain.read(), !token.isEmpty else { throw MachineSettingsError.unavailable }
    let value = try await GitHubCloud.call(kind, path: path, args: args)
    guard try AuthKeychain.read() == token else { throw MachineSettingsError.unavailable }
    return value
  }

  private static func parseVisibility(_ rows: [[String: Any]]) -> [MachineVisibilityRecord] {
    rows.compactMap { row in
      guard let id = row["machineId"] as? String, !id.isEmpty,
            let owner = row["ownerUserId"] as? String, !owner.isEmpty,
            let shared = row["sharedWithTeam"] as? Bool else { return nil }
      let updated = (row["updatedAt"] as? Double) ?? 0
      return MachineVisibilityRecord(machineId: id, ownerUserId: owner, sharedWithTeam: shared, updatedAt: updated)
    }
  }

  private static func mapRuntimeError(_ error: Error) -> MachineSettingsError {
    let raw = String(describing: error)
    if raw.contains("machine_read_only") { return .readOnly }
    if raw.contains("machine_conflict") { return .conflict }
    if raw.contains("machine_online") { return .onlineBlocked }
    if raw.contains("timeout") { return .timeout }
    return .unavailable
  }
}
