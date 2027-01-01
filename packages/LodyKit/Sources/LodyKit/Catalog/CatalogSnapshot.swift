import Foundation
import LodyCore

struct AuthCatalogScope {
  let account: AuthAccount?
  let localReady: Bool
  let initialWorkspace: String
  let initialCatalog: String?
  let initialCatalogDigest: SavedCatalogDigest?
}

struct CatalogConnection: Encodable, Equatable, Sendable {
  var state = "syncing"
  var machines = 0
  var syncedAt: Int?
}

struct CatalogPresence: Encodable, Equatable, Sendable {
  static let unknown = RuntimeContract.MachinePresence(state: .unknown, onlineMachineIds: [])

  static func resets(on phase: String) -> Bool {
    ["starting", "failed", "stopped", "background"].contains(phase)
  }

  var workspaceId = ""
  var presence = CatalogPresence.unknown
}

struct CatalogSnapshot: Encodable, Sendable {
  var userId = ""
  var workspaceId = ""
  var key = ""
  var loading = false
  var connected = false
  var syncedAt: Int?
  private(set) var catalogRevision = 0
  private(set) var listRevision = 0

  // Cache restores, resets and scope changes always advance both revisions.
  mutating func advance(listChanged: Bool) {
    catalogRevision += 1
    if listChanged { listRevision = catalogRevision }
  }
  var connection = CatalogConnection()
  var presence = CatalogPresence()
  var pendingSessions: [RuntimeContract.JSONValue] = []

  var json: String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .withoutEscapingSlashes
    return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
  }
}

/// Per-session message watermarks projected from `:meta` for Outbox creation and settlement checks.
struct CatalogSessionWatermarks: Equatable, Sendable {
  var latestUserMsgId: String?
  var lastHandledUserMsgId: String?
  var lastFailedUserMsgId: String?
  var archived = false
  var machineId: String?

  func matchesLatest(_ sendId: String) -> Bool {
    !sendId.isEmpty && latestUserMsgId == sendId
  }

  func isSettled(_ sendId: String) -> Bool {
    !sendId.isEmpty && (lastHandledUserMsgId == sendId || lastFailedUserMsgId == sendId)
  }
}

struct CatalogDigest: Decodable, Sendable {
  struct Project: Decodable, Sendable {
    let id: String?
    let machineId: String?
    let name: String?
    let rootPath: String?
    let repoFullName: String?

    private enum CodingKeys: String, CodingKey { case id, machineId, name, rootPath, repoFullName }

    init(from decoder: any Decoder) throws {
      let container = try? decoder.container(keyedBy: CodingKeys.self)
      id = (try? container?.decodeIfPresent(String.self, forKey: .id)) ?? nil
      machineId = (try? container?.decodeIfPresent(String.self, forKey: .machineId)) ?? nil
      name = (try? container?.decodeIfPresent(String.self, forKey: .name)) ?? nil
      rootPath = (try? container?.decodeIfPresent(String.self, forKey: .rootPath)) ?? nil
      repoFullName = (try? container?.decodeIfPresent(String.self, forKey: .repoFullName)) ?? nil
    }
  }

  struct Session: Decodable, Sendable {
    let id: String?
    let machineId: String?
    let projectId: String?
    let archived: Bool?
    let latestUserMsgId: String?
    let lastHandledUserMsgId: String?
    let lastFailedUserMsgId: String?

    private enum CodingKeys: String, CodingKey {
      case id, machineId, projectId, archived, latestUserMsgId, lastHandledUserMsgId, lastFailedUserMsgId
    }

    init(from decoder: any Decoder) throws {
      let container = try? decoder.container(keyedBy: CodingKeys.self)
      id = (try? container?.decodeIfPresent(String.self, forKey: .id)) ?? nil
      projectId = (try? container?.decodeIfPresent(String.self, forKey: .projectId)) ?? nil
      machineId = (try? container?.decodeIfPresent(String.self, forKey: .machineId)) ?? nil
      archived = (try? container?.decodeIfPresent(Bool.self, forKey: .archived)) ?? nil
      latestUserMsgId = (try? container?.decodeIfPresent(String.self, forKey: .latestUserMsgId)) ?? nil
      lastHandledUserMsgId = (try? container?.decodeIfPresent(String.self, forKey: .lastHandledUserMsgId)) ?? nil
      lastFailedUserMsgId = (try? container?.decodeIfPresent(String.self, forKey: .lastFailedUserMsgId)) ?? nil
    }
  }

  struct Opaque: Decodable, Sendable {
    init(from decoder: any Decoder) throws {}
  }

  let projects: [Project]
  let sessions: [Session]
  let machineIds: [Opaque]
  let machineNames: [String: String]
  let machineOs: [String: String]
  let machineOwners: [String: String]
  let agentUsage: [String: AgentUsage]

  private enum CodingKeys: String, CodingKey {
    case projects, sessions, machineIds, machineNames, machineOs, machineOwners, agentUsage
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    projects = try container.decode([Project].self, forKey: .projects)
    sessions = try container.decode([Session].self, forKey: .sessions)
    machineIds = try container.decode([Opaque].self, forKey: .machineIds)
    machineNames = (try? container.decodeIfPresent(Lossy<[String: String]>.self, forKey: .machineNames))?.value ?? [:]
    machineOs = (try? container.decodeIfPresent(Lossy<[String: String]>.self, forKey: .machineOs))?.value ?? [:]
    machineOwners = (try? container.decodeIfPresent(Lossy<[String: String]>.self, forKey: .machineOwners))?.value ?? [:]
    agentUsage = (try? container.decodeIfPresent(Lossy<[String: AgentUsage]>.self, forKey: .agentUsage))?.value ?? [:]
  }

  var settingsCatalog: SettingsCatalog {
    var counts: [String: Int] = [:]
    for session in sessions where session.archived != true {
      guard let projectId = session.projectId, !projectId.isEmpty else { continue }
      counts[projectId, default: 0] += 1
    }
    let settingsProjects = projects.compactMap { project -> SettingsProject? in
      guard let id = project.id,
            let machineId = project.machineId,
            let name = project.name,
            let rootPath = project.rootPath else { return nil }
      return SettingsProject(id: id, machineId: machineId, name: name, rootPath: rootPath)
    }
    return SettingsCatalog(
      projects: settingsProjects,
      machineNames: machineNames,
      machineOs: machineOs,
      machineOwners: machineOwners,
      sessionCounts: counts
    )
  }

  var sessionWatermarks: [String: CatalogSessionWatermarks] {
    Dictionary(sessions.compactMap { session in
      session.id.map {
        (
          $0,
          CatalogSessionWatermarks(
            latestUserMsgId: session.latestUserMsgId,
            lastHandledUserMsgId: session.lastHandledUserMsgId,
            lastFailedUserMsgId: session.lastFailedUserMsgId,
            archived: session.archived == true,
            machineId: session.machineId
          )
        )
      }
    }, uniquingKeysWith: { first, _ in first })
  }

  var repos: [String: String] {
    Dictionary(projects.compactMap { project in
      guard let id = project.id, let repo = project.repoFullName, !repo.isEmpty else { return nil }
      return (id, repo)
    }, uniquingKeysWith: { _, last in last })
  }
}

struct SavedCatalogDigest: Decodable, Sendable {
  let catalog: CatalogDigest
  let syncedAt: Int?
  let settingsCatalog: SettingsCatalog
  let agentUsage: [String: AgentUsage]

  private enum CodingKeys: String, CodingKey { case catalog, syncedAt }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let digest = try container.decode(CatalogDigest.self, forKey: .catalog)
    catalog = digest
    syncedAt = ((try? container.decodeIfPresent(Double.self, forKey: .syncedAt)) ?? nil).flatMap { Int(exactly: $0.rounded(.towardZero)) }
    settingsCatalog = digest.settingsCatalog
    agentUsage = digest.agentUsage
  }

  static func decode(_ json: String?) -> SavedCatalogDigest? {
    guard let json else { return nil }
    return try? JSONDecoder().decode(SavedCatalogDigest.self, from: Data(json.utf8))
  }
}

final class CatalogPublished: @unchecked Sendable {
  struct SettingsProjection: Sendable {
    var workspace: SettingsWorkspace
    var agentUsage: [String: AgentUsage]
  }

  private struct UsageEnvelope: Decodable {
    struct Catalog: Decodable {
      var agentUsage: Lossy<[String: AgentUsage]>?
    }
    var catalog: Catalog
  }

  private let lock = NSLock()
  private var state = CatalogSnapshot().json
  private var catalog: @Sendable () -> String = { "null" }
  private var sessionRaw: (@Sendable (String) -> String?)?
  private var cachedSettings: SettingsProjection?
  private var revision: UInt64 = 0

  var json: String { lock.withLock { state } }
  var raw: String { lock.withLock { catalog }() }

  var settings: SettingsProjection {
    let snapshot: (state: String, catalog: @Sendable () -> String, revision: UInt64)? = lock.withLock {
      if cachedSettings != nil { return nil }
      return (state, catalog, revision)
    }
    guard let snapshot else {
      return lock.withLock {
        cachedSettings ?? SettingsProjection(workspace: SettingsWorkspace(), agentUsage: [:])
      }
    }
    let rawText = snapshot.catalog()
    let workspace = SettingsWorkspace.decode(state: snapshot.state, raw: rawText)
    let usage = (try? JSONDecoder().decode(UsageEnvelope.self, from: Data(rawText.utf8)))?.catalog.agentUsage?.value ?? [:]
    let decoded = SettingsProjection(workspace: workspace, agentUsage: usage)
    lock.withLock {
      if revision == snapshot.revision, cachedSettings == nil {
        cachedSettings = decoded
      }
    }
    return decoded
  }

  func lookupRawSession(_ id: String) -> String?? {
    lock.withLock { sessionRaw }.map { $0(id) }
  }

  func set(
    _ json: String,
    catalog: @escaping @Sendable () -> String,
    sessionRaw: (@Sendable (String) -> String?)? = nil,
    settings: SettingsProjection? = nil
  ) -> Bool {
    lock.withLock {
      let changed = state != json
      state = json
      self.catalog = catalog
      self.sessionRaw = sessionRaw
      cachedSettings = settings
      revision &+= 1
      return changed
    }
  }
}
