import Foundation
import LodyCore

/// Bound to a single runtime generation. Neither presence nor opening a picker wakes a machine.
@MainActor
final class ChatCloudMachines {
  private weak var runtime: DataRuntime?
  let generation: Int
  private let workspace: String
  private var cached: (until: Date, rows: [String: CloudMachine])?
  private var loading: Task<[String: CloudMachine], Error>?
  private var waking = Set<String>()

  init(_ runtime: DataRuntime, workspace: String) {
    self.runtime = runtime
    generation = runtime.generation
    self.workspace = workspace
  }

  private var active: Bool {
    guard let runtime else { return false }
    return DataRuntime.current === runtime && runtime.generation == generation &&
      runtime.workspace == workspace && runtime.modePins.mode(workspace) == .plaintext
  }

  // A slow cloud lookup must not delay the user's online computers.
  func pickerNames() -> [String: String] {
    guard active else { return [:] }
    if (cached?.until ?? .distantPast) <= Date(), loading == nil {
      Task { _ = try? await machines() }
    }
    return cached?.rows.mapValues { $0.displayName ?? $0.lodyMachineId } ?? [:]
  }

  private func machines() async throws -> [String: CloudMachine] {
    guard active else { return [:] }
    if let cached, cached.until > Date() { return cached.rows }
    if let loading { return try await loading.value }
    let task = Task {
      guard active, let credential = try AuthKeychain.read() else { throw DataRuntime.notReady }
      let reply = try await ConvexCloud.callRaw("query", path: "cloudMachines:listReadyForWorkspace",
        args: ["workspaceId": workspace], expectedCredential: credential)
      guard active, reply.ok, let data = reply.valueJSON else { throw DataRuntime.notReady }
      return try CloudMachine.selectable(data, workspace: workspace)
    }
    loading = task
    defer { loading = nil }
    let rows = try await task.value
    let changed = cached.map { $0.rows.keys != rows.keys } ?? !rows.isEmpty
    cached = (Date().addingTimeInterval(15), rows)
    if active && changed { runtime?.cloudChatOptionsChanged() }
    return rows
  }

  /// Delivery and its retry policy stay with the Outbox. A failed wake never replays a turn.
  func wakeForSend(_ id: String?) {
    guard active, let id, !id.isEmpty, waking.insert(id).inserted else { return }
    Task {
      defer { waking.remove(id) }
      for attempt in 0...30 {
        guard active else { return }
        do {
          guard let machine = try await machines()[id] else { return }
          if machine.lifecycleState == "ready" {
            guard active, let credential = try AuthKeychain.read() else { return }
            let reply = try await ConvexCloud.callRaw("action", path: "cloudMachines:ensureAwake",
              args: ["workspaceId": workspace, "lodyMachineId": id], expectedCredential: credential)
            if reply.ok {
              // Creation and its first turn use the same machine.
              try? await Task.sleep(for: .seconds(2))
              return
            }
          }
        } catch {
          if Task.isCancelled { return }
        }
        // A specification change temporarily prevents wake. Allow it to finish first.
        if attempt >= 2 && cached?.rows[id]?.lifecycleState != "updating_spec" { return }
        do { try await Task.sleep(for: .seconds(2)) } catch { return }
        cached?.until = .distantPast
      }
    }
  }
}

extension DataRuntime {
  func chatOptions(workspace: String, projectId: String?) async throws -> CreationOptions {
    let scope = generation
    let machines = chatMachines(in: workspace)
    let names = machines.pickerNames()
    let result = try await creationOptions(.init(workspaceId: workspace, projectId: projectId))
    var options = try JSONDecoder().decode(CreationOptions.self, from: JSONEncoder().encode(result))
    let sleeping = Set(names.keys).subtracting(result.onlineMachineIds ?? [])
    if !sleeping.isEmpty, options.availability != "unknown", generation == scope,
       let full = try? await workspaceCall(RuntimeContract.Calls.CreationOptions.self, timeout: 5, { workspace, _ in
         RuntimeContract.CreationOptionsParams(workspaceId: workspace, projectId: projectId, includeOffline: true)
       }),
       let snapshot = try? JSONDecoder().decode(CreationOptions.self, from: JSONEncoder().encode(full)) {
      options = options.includingCloudAgents(from: snapshot, machines: sleeping)
    }
    guard generation == scope, DataRuntime.current === self else { throw CancellationError() }
    if !names.isEmpty { options.cloudMachineNames = names }
    return options
  }

  func chatMachines(in workspace: String) -> ChatCloudMachines {
    if let chatCloudMachines, chatCloudMachines.generation == generation { return chatCloudMachines }
    let machines = ChatCloudMachines(self, workspace: workspace)
    chatCloudMachines = machines
    return machines
  }
}
