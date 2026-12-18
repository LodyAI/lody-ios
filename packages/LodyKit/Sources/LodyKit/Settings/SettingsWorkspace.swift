import Foundation
import LodyCore

struct SettingsMachinePresence: Decodable, Equatable, Sendable {
  var state = "unknown"
  var onlineMachineIds: [String] = []
  var machineResources: [String: RuntimeContract.MachineResources]? = nil

  static let unknown = SettingsMachinePresence()

  init(
    state: String = "unknown",
    onlineMachineIds: [String] = [],
    machineResources: [String: RuntimeContract.MachineResources]? = nil
  ) {
    self.state = state
    self.onlineMachineIds = onlineMachineIds
    self.machineResources = machineResources
  }

  init(_ wire: RuntimeContract.MachinePresence) {
    self.init(
      state: wire.state.rawValue,
      onlineMachineIds: wire.onlineMachineIds,
      machineResources: wire.machineResources
    )
  }

  func status(of machine: String) -> String {
    guard state == "live" else { return "unknown" }
    return onlineMachineIds.contains(machine) ? "online" : "offline"
  }

  func resources(of machine: String) -> RuntimeContract.MachineResources? {
    guard state == "live", onlineMachineIds.contains(machine) else { return nil }
    return machineResources?[machine]
  }
}

struct SettingsProject: Decodable, Equatable, Sendable {
  var id: String
  var machineId: String
  var name: String
  var rootPath: String
}

struct SettingsCatalog: Decodable, Equatable, Sendable {
  var projects: [SettingsProject] = []
  var machineNames: [String: String] = [:]
  var machineOs: [String: String] = [:]
  var machineOwners: [String: String] = [:]
  var sessionCounts: [String: Int] = [:]

  init(
    projects: [SettingsProject] = [],
    machineNames: [String: String] = [:],
    machineOs: [String: String] = [:],
    machineOwners: [String: String] = [:],
    sessionCounts: [String: Int] = [:]
  ) {
    // Machine catalog entries carry a root path. A session can reference a local project
    // after its folder was removed, which supplies only an ID and a display label.
    self.projects = projects.filter { $0.id.hasPrefix("\($0.machineId):local:") && !$0.rootPath.isEmpty }
    self.machineNames = machineNames
    self.machineOs = machineOs
    self.machineOwners = machineOwners
    self.sessionCounts = sessionCounts
  }

  private enum CodingKeys: String, CodingKey { case projects, sessions, machineIds, machineNames, machineOs, machineOwners }
  private struct Opaque: Decodable {
    init(from decoder: any Decoder) throws {}
  }
  private struct SessionRef: Decodable {
    var projectId: String?
    var archived: Bool?
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let sessions = (try? container.decode([SessionRef].self, forKey: .sessions)) ?? []
    var counts: [String: Int] = [:]
    for session in sessions where session.archived != true {
      guard let projectId = session.projectId, !projectId.isEmpty else { continue }
      counts[projectId, default: 0] += 1
    }
    _ = try container.decode([Opaque].self, forKey: .machineIds)
    self.init(
      projects: try container.decode([SettingsProject].self, forKey: .projects),
      machineNames: (try? container.decodeIfPresent([String: String].self, forKey: .machineNames)) ?? [:],
      machineOs: (try? container.decodeIfPresent([String: String].self, forKey: .machineOs)) ?? [:],
      machineOwners: (try? container.decodeIfPresent([String: String].self, forKey: .machineOwners)) ?? [:],
      sessionCounts: counts
    )
  }
}

struct SettingsWorkspace: Equatable, Sendable {
  var userId = ""
  var workspaceId = ""
  var connected = true
  var presence = SettingsMachinePresence.unknown
  var catalog = SettingsCatalog()

  var key: String { userId.isEmpty || workspaceId.isEmpty ? "" : "\(userId):\(workspaceId)" }

  static func decode(state: String, raw: String) -> SettingsWorkspace {
    struct Scoped: Decodable {
      var workspaceId = ""
      var presence = SettingsMachinePresence.unknown
    }
    struct State: Decodable {
      var userId = ""
      var workspaceId = ""
      var connected = false
      var presence: Scoped?
    }
    struct Saved: Decodable { var catalog: SettingsCatalog }
    guard let parsed = try? JSONDecoder().decode(State.self, from: Data(state.utf8)) else { return SettingsWorkspace() }
    var workspace = SettingsWorkspace(userId: parsed.userId, workspaceId: parsed.workspaceId, connected: parsed.connected)
    if let scoped = parsed.presence, scoped.workspaceId == parsed.workspaceId { workspace.presence = scoped.presence }
    workspace.catalog = (try? JSONDecoder().decode(Saved.self, from: Data(raw.utf8)))?.catalog ?? SettingsCatalog()
    return workspace
  }
}

enum SettingsText {
  static func statusHeader(_ section: inout LodyListSection, name: String, status: String) {
    guard status != "unknown" else {
      section.header = name
      return
    }
    section.header = "\(name) · \(String(localized: String.LocalizationValue("devices." + status), bundle: .lody))"
    section.headerStatus = status
  }

  static func option(_ id: String, _ title: String, symbol: String = "", selected: Bool) -> LodyListAction {
    var action = LodyListAction()
    action.id = id
    action.title = title
    action.symbol = symbol
    action.selected = selected
    return action
  }

  static func footer(_ id: String, _ text: String) -> LodyListSection {
    var section = LodyListSection()
    section.id = id
    section.footer = text
    return section
  }
}
