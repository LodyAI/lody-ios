import LodyCore
import Foundation

struct ShareCatalog: Codable, Equatable {
  var userId: String
  var workspaceId: String
  var projects: [CreateProject]
  var machineIds: [String]?
  var machineNames: [String: String]?
  var machineOs: [String: String]?

  var knownMachineIds: Set<String> {
    Set((machineIds ?? []) + Array((machineNames ?? [:]).keys)).filter { !$0.isEmpty }
  }
}

struct ShareAttachment: Codable, Equatable {
  var id: String
  var name: String
  var uri: String
  var kind: String
}

/// Typed delivery mode for a Share inbox entry. Making `.send` carry its `CreateSessionDraft`
/// ensures an invalid "confirmed send with no draft" state is unrepresentable in memory while
/// preserving backward-compatible on-disk JSON (`intent`, `draft`, `selection`).
enum ShareDelivery: Equatable {
  case send(CreateSessionDraft)
  case edit(ShareSelectionSnapshot?)
}

struct ShareManifest: Codable, Equatable {
  var id: String
  var createdAt: Double
  var userId: String
  var workspaceId: String
  var projectId: String?
  var context: String
  var text: String
  var attachments: [ShareAttachment]
  var delivery: ShareDelivery
  var displayText: String?
  var referencesJSON: String?

  private enum CodingKeys: String, CodingKey {
    case id, createdAt, userId, workspaceId, projectId, context, text, attachments
    case draft, intent, selection, displayText, referencesJSON
  }

  private enum WireIntent: String, Codable {
    case send
    case edit
  }

  init(
    id: String,
    createdAt: Double,
    userId: String,
    workspaceId: String,
    projectId: String?,
    context: String,
    text: String,
    attachments: [ShareAttachment],
    delivery: ShareDelivery,
    displayText: String? = nil,
    referencesJSON: String? = nil
  ) {
    self.id = id
    self.createdAt = createdAt
    self.userId = userId
    self.workspaceId = workspaceId
    self.projectId = projectId
    self.context = context
    self.text = text
    self.attachments = attachments
    self.delivery = delivery
    self.displayText = displayText
    self.referencesJSON = referencesJSON
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decode(String.self, forKey: .id)
    createdAt = try container.decode(Double.self, forKey: .createdAt)
    userId = try container.decode(String.self, forKey: .userId)
    workspaceId = try container.decode(String.self, forKey: .workspaceId)
    projectId = try container.decodeIfPresent(String.self, forKey: .projectId)
    context = try container.decode(String.self, forKey: .context)
    text = try container.decode(String.self, forKey: .text)
    attachments = try container.decode([ShareAttachment].self, forKey: .attachments)
    displayText = try container.decodeIfPresent(String.self, forKey: .displayText)
    referencesJSON = try container.decodeIfPresent(String.self, forKey: .referencesJSON)
    let draft = try container.decodeIfPresent(CreateSessionDraft.self, forKey: .draft)
    let wireIntent = try container.decodeIfPresent(WireIntent.self, forKey: .intent)
    let selection = try container.decodeIfPresent(ShareSelectionSnapshot.self, forKey: .selection)
    if wireIntent != .edit, let draft {
      delivery = .send(draft)
    } else {
      delivery = .edit(selection ?? draft.map(ShareSelectionSnapshot.init(draft:)))
    }
  }

  func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(id, forKey: .id)
    try container.encode(createdAt, forKey: .createdAt)
    try container.encode(userId, forKey: .userId)
    try container.encode(workspaceId, forKey: .workspaceId)
    try container.encodeIfPresent(projectId, forKey: .projectId)
    try container.encode(context, forKey: .context)
    try container.encode(text, forKey: .text)
    try container.encode(attachments, forKey: .attachments)
    try container.encodeIfPresent(displayText, forKey: .displayText)
    try container.encodeIfPresent(referencesJSON, forKey: .referencesJSON)
    switch delivery {
    case .send(let draft):
      try container.encode(WireIntent.send, forKey: .intent)
      try container.encode(draft, forKey: .draft)
      try container.encode(ShareSelectionSnapshot(draft: draft), forKey: .selection)
    case .edit(let selection):
      try container.encode(WireIntent.edit, forKey: .intent)
      try container.encodeIfPresent(selection, forKey: .selection)
    }
  }
}

// Never holds credentials or grants.
enum ShareStore {
  static let group = "group.ai.lody.mobile"
  static let limits = (total: 16, images: 8, files: 8, textBytes: 64 * 1024)
  // Set once by the native check before any access.
  nonisolated(unsafe) private static var override: URL?

  static var root: URL? {
    override ?? FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)?
      .appendingPathComponent("Library/LodyShare\(BackendEnvironment.storageSuffix)", isDirectory: true)
  }

  static func useRoot(_ url: URL?) { override = url }

  private static func url(_ path: String) -> URL? { root?.appendingPathComponent(path) }

  static func isEntry(_ id: String) -> Bool { UUID(uuidString: id) != nil }

  private static func fileName(_ name: String) -> String {
    let last = (name as NSString).lastPathComponent
    return last.isEmpty || last == ".." ? "attachment" : last
  }

  private static func write(_ data: Data, to path: String) throws {
    guard let file = url(path) else { throw CocoaError(.fileNoSuchFile) }
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: file, options: .atomic)
  }

  private static func read<Value: Decodable>(_ type: Value.Type, _ path: String) -> Value? {
    guard let file = url(path), let data = try? Data(contentsOf: file) else { return nil }
    return try? JSONDecoder().decode(type, from: data)
  }

  static func optionsPath(_ target: String) -> String {
    let safe = target.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "invalid"
    return "options/\(safe).json"
  }

  // The extension assigns its own fresh id on Send. The id allocated by an
  // options query is not a change to the offline picker. Remember only the
  // last successful write, including merges from the in-app creation page.
  @MainActor private static var lastOptions: (target: String, value: CreationOptions)?

  static func sameOptions(_ lhs: CreationOptions, _ rhs: CreationOptions) -> Bool {
    var normalized = lhs
    normalized.sessionId = rhs.sessionId
    return normalized == rhs
  }

  @MainActor private static func saveOptions(_ value: CreationOptions, target: String) throws {
    let path = optionsPath(target)
    if let previous = lastOptions, previous.target == target,
       sameOptions(previous.value, value), let file = url(path),
       FileManager.default.fileExists(atPath: file.path) { return }
    try write(Data(CreateJSON.encode(value).utf8), to: path)
    lastOptions = (target, value)
  }

  @MainActor static func writeCatalog(_ json: String) throws {
    guard let catalog = CreateJSON.decode(ShareCatalog.self, json) else { throw CocoaError(.coderReadCorrupt) }
    let previous = self.catalog()
    if previous?.userId != catalog.userId || previous?.workspaceId != catalog.workspaceId {
      lastOptions = nil
      for path in ["options", "branches", "prefs.json", "roles.json", "groups.json"] {
        if let stale = url(path) { try? FileManager.default.removeItem(at: stale) }
      }
    }
    try write(Data(CreateJSON.encode(catalog).utf8), to: "catalog.json")
  }

  /// Writes cached creation options into the App Group snapshot.
  /// Pass `merge: true` when incoming options come from an online-only refresh (such as in-app
  /// creation) so currently offline known machines in `ShareCatalog` are preserved rather than wiped.
  @MainActor static func writeOptions(_ incoming: CreationOptions, target: String, merge: Bool = false) throws {
    guard merge, let existing = options(target) else {
      try saveOptions(incoming, target: target)
      return
    }
    let knownMachines = catalog()?.knownMachineIds
    let incomingMachines = Set(incoming.agents.map(\.machineId))
    var agents = incoming.agents
    for agent in existing.agents where !incomingMachines.contains(agent.machineId) {
      if let knownMachines, !knownMachines.contains(agent.machineId) { continue }
      agents.append(agent)
    }
    var capabilities = incoming.capabilities
    for cap in existing.capabilities where !incomingMachines.contains(cap.machineId) {
      if let knownMachines, !knownMachines.contains(cap.machineId) { continue }
      capabilities.append(cap)
    }
    var merged = incoming
    merged.agents = agents
    merged.capabilities = capabilities
    try saveOptions(merged, target: target)
  }

  static func writeRoles(_ roles: [RuntimeContract.AgentRoleItem], userId: String, workspaceId: String) throws {
    guard let catalog = catalog(), catalog.userId == userId, catalog.workspaceId == workspaceId else { return }
    try write(Data(CreateJSON.encode(roles).utf8), to: "roles.json")
  }

  static func roles() -> [RuntimeContract.AgentRoleItem]? { read([RuntimeContract.AgentRoleItem].self, "roles.json") }

  static func writeProjectGroups(_ groups: [RuntimeContract.ProjectGroupItem], userId: String, workspaceId: String) throws {
    guard let catalog = catalog(), catalog.userId == userId, catalog.workspaceId == workspaceId else { return }
    try write(Data(CreateJSON.encode(groups).utf8), to: "groups.json")
  }

  static func projectGroups() -> [RuntimeContract.ProjectGroupItem]? { read([RuntimeContract.ProjectGroupItem].self, "groups.json") }

  private static func branchesPath(_ repo: String) -> String {
    "branches/" + (repo.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "invalid") + ".json"
  }

  static func writeBranches(_ branches: CreateBranches, repo: String, userId: String, workspaceId: String) throws {
    guard let catalog = catalog(), catalog.userId == userId, catalog.workspaceId == workspaceId else { return }
    try write(Data(CreateJSON.encode(branches).utf8), to: branchesPath(repo))
  }

  static func branches(_ repo: String) -> CreateBranches? { read(CreateBranches.self, branchesPath(repo)) }

  static func writePrefs(_ prefs: CreatePrefs) throws {
    try write(Data(CreateJSON.encode(prefs).utf8), to: "prefs.json")
  }

  static func catalog() -> ShareCatalog? { read(ShareCatalog.self, "catalog.json") }
  static func prefs() -> CreatePrefs? { read(CreatePrefs.self, "prefs.json") }
  static func options(_ target: String) -> CreationOptions? { read(CreationOptions.self, optionsPath(target)) }

  @MainActor static func clearCatalog() {
    lastOptions = nil
    for path in ["catalog.json", "options", "branches", "prefs.json", "roles.json", "groups.json"] {
      if let file = url(path) { try? FileManager.default.removeItem(at: file) }
    }
  }

  static func clear() {
    guard let root else { return }
    try? FileManager.default.removeItem(at: root)
  }

  // The manifest is written last, so a partial inbox entry is never drained.
  static func enqueue(_ manifest: ShareManifest, files: [URL]) throws {
    guard isEntry(manifest.id), let entry = url("inbox/\(manifest.id)") else { throw CocoaError(.fileNoSuchFile) }
    let folder = entry.appendingPathComponent("files", isDirectory: true)
    do {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      var stored = manifest
      stored.attachments = try zip(manifest.attachments, files).map { attachment, source in
        let name = UUID().uuidString + "-" + fileName(attachment.name)
        try FileManager.default.copyItem(at: source, to: folder.appendingPathComponent(name))
        var copy = attachment
        copy.uri = name
        return copy
      }
      try write(Data(CreateJSON.encode(stored).utf8), to: "inbox/\(manifest.id)/manifest.json")
    } catch {
      try? FileManager.default.removeItem(at: entry)
      throw error
    }
  }

  static func pending() -> [ShareManifest] {
    guard let inbox = url("inbox"),
      let ids = try? FileManager.default.contentsOfDirectory(atPath: inbox.path) else { return [] }
    return ids.compactMap { read(ShareManifest.self, "inbox/\($0)/manifest.json") }.sorted { $0.createdAt < $1.createdAt }
  }

  // Copies attachments into this process's temporary directory, where uploads are allowed.
  static func adopt(_ id: String) throws -> ShareManifest {
    guard isEntry(id), var manifest = read(ShareManifest.self, "inbox/\(id)/manifest.json"),
      let folder = url("inbox/\(id)/files") else { throw CocoaError(.fileNoSuchFile) }
    var copied: [URL] = []
    do {
      manifest.attachments = try manifest.attachments.map { attachment in
        let destination = FileManager.default.temporaryDirectory
          .appendingPathComponent(UUID().uuidString + "-" + fileName(attachment.name))
        try FileManager.default.copyItem(at: folder.appendingPathComponent(fileName(attachment.uri)), to: destination)
        copied.append(destination)
        var copy = attachment
        copy.uri = destination.absoluteString
        return copy
      }
      return manifest
    } catch {
      for url in copied { try? FileManager.default.removeItem(at: url) }
      throw error
    }
  }

  /// Adopts an inbox entry into temporary storage for the duration of `body`.
  /// Return `true` from `body` once ownership of the temp files transfers (to Outbox or an open
  /// form); returning `false` or throwing automatically deletes the adopted temp copies.
  @discardableResult
  static func withAdopted(
    _ id: String,
    isolation: isolated (any Actor)? = #isolation,
    body: (ShareManifest) async throws -> Bool
  ) async throws -> Bool {
    let adopted = try adopt(id)
    do {
      let keepFiles = try await body(adopted)
      if !keepFiles { cleanupAdopted(adopted.attachments) }
      return keepFiles
    } catch {
      cleanupAdopted(adopted.attachments)
      throw error
    }
  }

  static func cleanupAdopted(_ attachments: [ShareAttachment]) {
    let tempRoot = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path + "/"
    for attachment in attachments {
      guard let url = URL(string: attachment.uri), url.isFileURL,
            url.resolvingSymlinksInPath().path.hasPrefix(tempRoot) else { continue }
      try? FileManager.default.removeItem(at: url)
    }
  }

  static func remove(_ id: String) {
    guard isEntry(id), let entry = url("inbox/\(id)") else { return }
    try? FileManager.default.removeItem(at: entry)
  }
}
