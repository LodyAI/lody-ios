import Foundation
import LodyCore

/// Only the serial catalog decoder touches the baseline. Readers see immutable
/// values after the matching synced event, including across background flushes.
struct CatalogDelta {
  typealias Frame = RuntimeContract.CatalogDeltaEvent
  typealias Run = RuntimeContract.CatalogRun
  enum Failure: Error { case gap }

  struct Update: Sendable {
    let catalog: SessionCatalog
    let settingsCatalog: SettingsCatalog
    let agentUsage: [String: AgentUsage]
    let rows: CatalogRows<CatalogRow>
    let sessionRawById: [String: String]
    let creationOptionsRelevant: Bool
    var syncedAt: Int { rows.syncedAt }
    func saved() -> String { rows.saved(json: \.json) }
  }

  private struct MetadataSettingsExtras: Decodable {
    struct Catalog: Decodable {
      var machineOwners: Lossy<[String: String]>?
      var agentUsage: Lossy<[String: AgentUsage]>?
    }
    var catalog: Catalog
  }

  // Keep the wire slot even for an unreadable record. Later copy offsets
  // refer to the sender's array, while the UI follows the cache's lossy decode.
  private final class Row<Value: Decodable & Sendable>: Sendable {
    let storage: CatalogRow
    let value: Value?

    init(_ json: String, decoder: JSONDecoder) throws {
      storage = CatalogRow(json: json)
      value = try decoder.decode(Lossy<Value>.self, from: Data(json.utf8)).value
    }
  }

  private let decoder = JSONDecoder()
  private var projects = [Row<SessionProject>]()
  private var sessions = [Row<SessionItem>]()
  private var metadata = [CatalogRow]()
  private var sessionRawById: [String: String] = [:]
  private var projection = SessionCatalog()
  private var machineOwners: [String: String] = [:]
  private var agentUsage: [String: AgentUsage] = [:]
  private var sessionCounts: [String: Int] = [:]
  private var revision = 0

  private func apply<T>(_ runs: [Run]?, to old: [T], decode: (String) throws -> T) throws -> [T] {
    guard let runs else { return old }
    var result = [T]()
    var used = IndexSet()
    for run in runs {
      switch run {
      case .insert(let insert):
        guard !insert.rows.isEmpty else { throw Failure.gap }
        for row in insert.rows { result.append(try decode(row)) }
      case .copy(let copy):
        let start = copy.source, count = copy.count
        guard start >= 0, count > 0, start <= old.count, count <= old.count - start else { throw Failure.gap }
        let range = start..<(start + count)
        guard !used.intersects(integersIn: range) else { throw Failure.gap }
        used.insert(integersIn: range)
        result.append(contentsOf: old[range])
      }
    }
    return result
  }

  enum Input: Sendable { case frame(Frame), synced(Int) }
  enum Output: Sendable { case started, committed(Update?), gap, limit }

  private struct Batch {
    let first: Frame
    var count = 0
    var bytes = 0
    var changes: [RuntimeContract.CatalogDeltaEventTable: [Run]] = [:]
  }
  private var batch: Batch?
  private var rejected: Int?

  // All validation and staging is serial. Only a matching synced advances the base.
  mutating func receive(_ input: Input, at time: Int) -> Output? {
    switch input {
    case .frame(let frame):
      if frame.revision == rejected { return nil }
      if frame.index == 0 {
        rejected = nil
        batch = Batch(first: frame)
      }
      guard let first = batch?.first, frame.index == batch?.count, frame.total == first.total,
            frame.total <= 4096, frame.index < frame.total, first.revision == frame.revision,
            first.baseRevision == frame.baseRevision else { batch = nil; return .gap }
      for case .insert(let insert) in frame.runs {
        for row in insert.rows { batch?.bytes += row.utf8.count }
      }
      if (batch?.bytes ?? 0) > 64 * 1024 * 1024 {
        rejected = frame.revision
        batch = nil
        return .limit
      }
      batch?.changes[frame.table, default: []].append(contentsOf: frame.runs)
      batch?.count += 1
      return frame.index == 0 ? .started : nil
    case .synced(let synced):
      if synced == rejected { return nil }
      guard let pending = batch else {
        return revision > 0 && revision == synced ? .committed(nil) : .gap
      }
      batch = nil
      do { return .committed(try commit(pending, synced: synced, at: time)) }
      catch { return .gap }
    }
  }

  private mutating func commit(_ batch: Batch, synced: Int, at time: Int) throws -> Update {
    let first = batch.first, changes = batch.changes
    let reset = first.baseRevision == 0
    guard first.revision == synced, synced > revision, first.total == batch.count,
          reset ? changes.count == 3 : (first.baseRevision == revision && synced - 1 == revision)
    else { throw Failure.gap }
    let rowDecoder = decoder
    let newProjects = try apply(changes[.projects], to: reset ? [] : projects) { try Row<SessionProject>($0, decoder: rowDecoder) }
    let newSessions = try apply(changes[.sessions], to: reset ? [] : sessions) { try Row<SessionItem>($0, decoder: rowDecoder) }
    let newMetadata = try apply(changes[.metadata], to: reset ? [] : metadata, decode: CatalogRow.init)
    var next = projection
    var nextMachineOwners = reset ? [:] : machineOwners
    var nextAgentUsage = reset ? [:] : agentUsage
    if changes[.metadata] != nil {
      let fields = CatalogRows(metadata: newMetadata, projects: [], sessions: [], syncedAt: time, nowMs: nil)
      let metadataData = Data(fields.saved(json: \.json).utf8)
      guard let decoded = SessionCatalog.decode(saved: metadataData) else { throw Failure.gap }
      next = decoded
      let extras = try? rowDecoder.decode(MetadataSettingsExtras.self, from: metadataData).catalog
      nextMachineOwners = extras?.machineOwners?.value ?? [:]
      nextAgentUsage = extras?.agentUsage?.value ?? [:]
    }
    let nowMs = next.statusView == nil ? nil : first.nowMs
    if let nowMs {
      next.statusView?.nowMs = nowMs
      next.statusView?.receivedAt = Double(time)
    }
    next.projects = changes[.projects] == nil ? projection.projects : newProjects.compactMap(\.value)
    next.sessions = changes[.sessions] == nil ? projection.sessions : newSessions.compactMap(\.value)
    var nextSessionCounts = reset ? [:] : sessionCounts
    if reset || changes[.sessions] != nil {
      var rawById: [String: String] = [:]
      rawById.reserveCapacity(newSessions.count)
      var counts: [String: Int] = [:]
      for row in newSessions {
        if let value = row.value {
          if rawById[value.id] == nil {
            rawById[value.id] = row.storage.json
          }
          if !value.archived, !value.projectId.isEmpty {
            counts[value.projectId, default: 0] += 1
          }
        }
      }
      sessionRawById = rawById
      nextSessionCounts = counts
    }
    let settingsCatalog = SettingsCatalog(
      projects: next.projects.map {
        SettingsProject(id: $0.id, machineId: $0.machineId, name: $0.name, rootPath: $0.rootPath)
      },
      machineNames: next.machineNames,
      machineOs: next.machineOs,
      machineOwners: nextMachineOwners,
      sessionCounts: nextSessionCounts
    )
    let creationOptionsMetadataChanged = next.machineIds != projection.machineIds
      || next.machineNames != projection.machineNames
      || next.machineOs != projection.machineOs
      || next.machineCapabilities != projection.machineCapabilities
      || nextMachineOwners != machineOwners
      || nextAgentUsage != agentUsage
    let creationOptionsRelevant = reset
      || next.projects != projection.projects
      || creationOptionsMetadataChanged
    projects = newProjects
    sessions = newSessions
    metadata = newMetadata
    projection = next
    machineOwners = nextMachineOwners
    agentUsage = nextAgentUsage
    sessionCounts = nextSessionCounts
    revision = synced
    let rows = CatalogRows(metadata: newMetadata, projects: newProjects.map(\.storage),
                           sessions: newSessions.map(\.storage), syncedAt: time, nowMs: nowMs)
    return Update(
      catalog: next,
      settingsCatalog: settingsCatalog,
      agentUsage: nextAgentUsage,
      rows: rows,
      sessionRawById: sessionRawById,
      creationOptionsRelevant: creationOptionsRelevant
    )
  }
}

/// One instance per WebView generation. Serial decoding keeps dependent
/// revisions in order even if UIKit is still presenting an earlier snapshot.
final class CatalogDecoder: @unchecked Sendable {
  private let queue = DispatchQueue(label: "ai.lody.mobile.catalog-increments", qos: .userInitiated)
  private var delta = CatalogDelta()

  func submit(_ input: CatalogDelta.Input,
              completion: @escaping @MainActor @Sendable (CatalogDelta.Output) -> Void) {
    queue.async {
      let time = Int(Date().timeIntervalSince1970 * 1000)
      guard let output = self.delta.receive(input, at: time) else { return }
      DispatchQueue.main.async { completion(output) }
    }
  }
}
