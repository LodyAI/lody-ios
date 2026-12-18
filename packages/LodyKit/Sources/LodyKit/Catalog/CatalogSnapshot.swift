import Foundation
import LodyCore

struct AuthCatalogScope {
  let account: AuthAccount?
  let localReady: Bool
  let initialWorkspace: String
  let initialCatalog: String?
}

struct CatalogConnection: Encodable, Equatable, Sendable {
  var state = "syncing"
  var machines = 0
  var syncedAt: Int?
}

struct CatalogPresence: Encodable, Equatable, Sendable {
  static let unknown = RuntimeContract.MachinePresence(state: .unknown, onlineMachineIds: [])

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
  var catalogRevision = 0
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
    let repoFullName: String?
  }

  struct Session: Decodable, Sendable {
    let id: String?
    let latestUserMsgId: String?
    let lastHandledUserMsgId: String?
    let lastFailedUserMsgId: String?

    private enum CodingKeys: String, CodingKey { case id, latestUserMsgId, lastHandledUserMsgId, lastFailedUserMsgId }

    init(from decoder: any Decoder) throws {
      let container = try? decoder.container(keyedBy: CodingKeys.self)
      id = (try? container?.decodeIfPresent(String.self, forKey: .id)) ?? nil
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

  var sessionWatermarks: [String: CatalogSessionWatermarks] {
    Dictionary(sessions.compactMap { session in
      session.id.map {
        (
          $0,
          CatalogSessionWatermarks(
            latestUserMsgId: session.latestUserMsgId,
            lastHandledUserMsgId: session.lastHandledUserMsgId,
            lastFailedUserMsgId: session.lastFailedUserMsgId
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

  private struct UsageEnvelope: Decodable {
    struct Catalog: Decodable {
      var agentUsage: Lossy<[String: AgentUsage]>?
    }
    var catalog: Catalog
  }

  private struct SettingsEnvelope: Decodable {
    var catalog: SettingsCatalog
  }

  private enum CodingKeys: String, CodingKey { case catalog, syncedAt }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    catalog = try container.decode(CatalogDigest.self, forKey: .catalog)
    syncedAt = ((try? container.decodeIfPresent(Double.self, forKey: .syncedAt)) ?? nil).flatMap { Int(exactly: $0.rounded(.towardZero)) }
    settingsCatalog = SettingsCatalog()
    agentUsage = [:]
  }

  private init(
    catalog: CatalogDigest,
    syncedAt: Int?,
    settingsCatalog: SettingsCatalog,
    agentUsage: [String: AgentUsage]
  ) {
    self.catalog = catalog
    self.syncedAt = syncedAt
    self.settingsCatalog = settingsCatalog
    self.agentUsage = agentUsage
  }

  static func decode(_ json: String?) -> SavedCatalogDigest? {
    guard let json else { return nil }
    let data = Data(json.utf8)
    let decoder = JSONDecoder()
    guard let base = try? decoder.decode(SavedCatalogDigest.self, from: data) else { return nil }
    let settings = (try? decoder.decode(SettingsEnvelope.self, from: data))?.catalog ?? SettingsCatalog()
    let usage = (try? decoder.decode(UsageEnvelope.self, from: data))?.catalog.agentUsage?.value ?? [:]
    return SavedCatalogDigest(
      catalog: base.catalog,
      syncedAt: base.syncedAt,
      settingsCatalog: settings,
      agentUsage: usage
    )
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
