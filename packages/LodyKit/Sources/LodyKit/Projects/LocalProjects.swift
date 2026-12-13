import Foundation
import LodyCore

typealias DirectoryListing = RuntimeContract.LocalProjectsResultDirectory
typealias DirectoryMachine = RuntimeContract.LocalProjectsResultMachinesMachinesItem
typealias DirectoryRoots = RuntimeContract.LocalProjectsResultRoots
typealias LocalProjectAddResult = RuntimeContract.LocalProjectsResultProject

@MainActor
struct DirectoryService {
  var workspaceId: String? = nil
  var machines: () async throws -> [DirectoryMachine]
  var roots: (_ machineId: String) async throws -> DirectoryRoots
  var browse: (_ machineId: String, _ path: String?, _ cursor: String?) async throws -> DirectoryListing
  var createDirectory: (_ machineId: String, _ parentPath: String, _ name: String) async throws -> String
  var add: (_ machineId: String, _ path: String) async throws -> LocalProjectAddResult
  var cancel: () -> Void

  static func live(workspaceId: String) -> DirectoryService {
    let browserId = "directory-\(Int(Date().timeIntervalSince1970 * 1000))-\(UUID().uuidString)"
    func perform(
      _ build: (_ userId: String) -> RuntimeContract.LocalProjectsParams
    ) async throws -> RuntimeContract.LocalProjectsResult {
      guard let runtime = DataRuntime.current, runtime.workspace == workspaceId else {
        throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
      }
      return try await runtime.perform(RuntimeContract.Calls.LocalProjects.self, build(runtime.userId), timeout: 45)
    }
    return DirectoryService(
      workspaceId: workspaceId,
      machines: {
        guard case .machines(let value) = try await perform({
          .machines(.init(workspaceId: workspaceId, browserId: browserId, userId: $0))
        }) else { throw DataRuntime.failure("command_failed", "invalid_result") }
        return value.machines
      },
      roots: { machineId in
        Self.triggerCloudWakeIfNeeded(workspaceId: workspaceId, machineId: machineId)
        guard case .roots(let value) = try await perform({
          .roots(.init(workspaceId: workspaceId, browserId: browserId, userId: $0, machineId: machineId))
        }) else { throw DataRuntime.failure("command_failed", "invalid_result") }
        return value
      },
      browse: { machineId, path, cursor in
        Self.triggerCloudWakeIfNeeded(workspaceId: workspaceId, machineId: machineId)
        guard case .directory(let value) = try await perform({
          .browse(.init(workspaceId: workspaceId, browserId: browserId, userId: $0, machineId: machineId, path: path, cursor: cursor))
        }) else { throw DataRuntime.failure("command_failed", "invalid_result") }
        return value
      },
      createDirectory: { machineId, parentPath, name in
        Self.triggerCloudWakeIfNeeded(workspaceId: workspaceId, machineId: machineId)
        guard case .directoryCreated(let value) = try await perform({
          .createDirectory(.init(workspaceId: workspaceId, browserId: browserId, userId: $0, machineId: machineId, path: parentPath, name: name))
        }) else { throw DataRuntime.failure("command_failed", "invalid_result") }
        return value.path
      },
      add: { machineId, path in
        Self.triggerCloudWakeIfNeeded(workspaceId: workspaceId, machineId: machineId)
        guard case .project(let value) = try await perform({
          .add(.init(workspaceId: workspaceId, browserId: browserId, userId: $0, machineId: machineId, path: path))
        }) else { throw DataRuntime.failure("command_failed", "invalid_result") }
        return value
      },
      cancel: {
        Task {
          _ = try? await perform {
            .cancel(.init(workspaceId: workspaceId, browserId: browserId, userId: $0))
          }
        }
      }
    )
  }

  private static func triggerCloudWakeIfNeeded(workspaceId: String, machineId: String) {
    guard !workspaceId.isEmpty, !machineId.isEmpty else { return }
    Task { @MainActor in
      _ = try? await CloudMachinesStore.shared.ensureAwake(
        workspaceId: workspaceId,
        machineId: machineId,
        reason: .send
      )
    }
  }
}
