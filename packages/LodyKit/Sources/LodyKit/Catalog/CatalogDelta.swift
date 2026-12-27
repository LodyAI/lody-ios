import Foundation
import LodyCore

/// Only the serial catalog decoder touches the baseline. Readers see immutable
/// values after the matching synced event, including across background flushes.
struct CatalogDelta {
  typealias Frame = RuntimeContract.CatalogDeltaEvent
  typealias Run = RuntimeContract.CatalogRun
  enum Failure: Error { case gap }

  enum OptionsChange: Sendable { case unchanged, usageOnly, configuration }

  struct Update: Sendable {
    let isBaseline: Bool
    let catalog: SessionCatalog
    let settingsCatalog: SettingsCatalog
    let agentUsage: [String: AgentUsage]
    let rows: CatalogRows<CatalogRow>
    let sessionRawById: [String: String]
    let sessionWatermarks: [String: CatalogSessionWatermarks]
    let listChanged: Bool
    let optionsChange: OptionsChange
    var syncedAt: Int { rows.syncedAt }
    func saved() -> String { rows.saved(json: \.json) }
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
  private var storedSessions = [CatalogRow]()
  private var metadata = [CatalogRow]()
  private var sessionRawById: [String: String] = [:]
  private var sessionWatermarks: [String: CatalogSessionWatermarks] = [:]
  private var projection = SessionCatalog()
  private var agentUsage: [String: AgentUsage] = [:]
  private var revision = 0

  private var layouts: Layouts?

  // A layout and its exact wire fragments belong to one confirmed revision.
  // Keep the ranges with the values so a scope cannot reuse another scope's
  // permissions just because their session IDs match.
  private struct Layouts {
    struct Scope {
      let range: Range<Int>
      let layout: StatusViewLayout
    }
    let mine: Scope
    let team: Scope

    init?(_ rows: [CatalogRow], previous: Layouts?, base: [CatalogRow], runs: [Run], decoder: JSONDecoder) {
      if let previous, case .copy(let copy) = runs.first,
         copy.source == 0, copy.count >= previous.team.range.upperBound {
        self = previous
        return
      }
      guard rows.first?.json == #"{"statusView":{"mine":"#,
            let split = rows.firstIndex(where: { $0.json == #","team":"# }), split > 1,
            let end = rows[(split + 1)...].firstIndex(where: {
              $0.json.hasPrefix(#","sectionsLoaded":"#) || $0.json.hasPrefix(#","parents":"#) || $0.json == "}"
            }), end > split + 1 else { return nil }

      func read(_ range: Range<Int>, previous: Scope?, shared: Scope? = nil) -> Scope? {
        let fragments = rows[range]
        func matches(_ source: [CatalogRow], _ scope: Scope) -> Bool {
          fragments.elementsEqual(source[scope.range]) {
            $0.id == $1.id || $0.json.utf8.elementsEqual($1.json.utf8)
          }
        }
        if let previous, matches(base, previous) { return Scope(range: range, layout: previous.layout) }
        if let shared, matches(rows, shared) { return Scope(range: range, layout: shared.layout) }
        guard fragments.first?.json.hasPrefix("{") == true, fragments.last?.json.hasSuffix("}") == true,
              let layout = try? decoder.decode(StatusViewLayout.self, from: Data(fragments.map(\.json).joined().utf8))
        else { return nil }
        return Scope(range: range, layout: layout)
      }
      guard let mine = read(1..<split, previous: previous?.mine),
            let team = read((split + 1)..<end, previous: previous?.team, shared: mine) else { return nil }
      self.mine = mine
      self.team = team
    }
  }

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

  // Copy offsets have already been validated by apply. Only re-use the
  // confirmed projection for in-place edits of unambiguous, decoded rows.
  private func replacements(_ runs: [Run]?, in rows: [Row<SessionItem>]) -> [(Int, SessionItem)]? {
    guard let runs else { return [] }
    guard rows.count == sessions.count, projection.sessions.count == rows.count,
          sessionRawById.count == rows.count else { return nil }
    var offset = 0
    var edited: [(Int, SessionItem)] = []
    for run in runs {
      switch run {
      case .copy(let copy):
        guard copy.source == offset else { return nil }
        offset += copy.count
      case .insert(let insert):
        for _ in insert.rows {
          guard let value = rows[offset].value else { return nil }
          edited.append((offset, value))
          offset += 1
        }
      }
    }
    return edited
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
    var nextAgentUsage = reset ? [:] : agentUsage
    var nextLayouts = layouts
    var listChanged = reset || changes[.projects] != nil
    if let runs = changes[.metadata] {
      // Keep the confirmed wire rows and their opaque cache keys untouched.
      nextLayouts = Layouts(newMetadata, previous: reset ? nil : layouts, base: metadata, runs: runs, decoder: decoder)
      let fragments: [String]
      if let nextLayouts {
        fragments = [#"{"statusView":{"mine":{},"team":{}"#] + newMetadata[nextLayouts.team.range.upperBound...].map(\.json)
      } else {
        fragments = newMetadata.map(\.json)
      }
      let fields = CatalogRows(metadata: fragments, projects: [], sessions: [], syncedAt: time, nowMs: nil)
      let metadataData = Data(fields.saved { $0 }.utf8)
      guard let decoded = SessionCatalog.decodeWithUsage(saved: metadataData) else { throw Failure.gap }
      next = decoded.catalog
      nextAgentUsage = decoded.usage
      if let nextLayouts {
        next.statusView?.mine = nextLayouts.mine.layout
        next.statusView?.team = nextLayouts.team.layout
      }
      listChanged = listChanged || projection.listMetadata != next.listMetadata
    }
    let nowMs = next.statusView == nil ? nil : first.nowMs
    if let nowMs {
      next.statusView?.nowMs = nowMs
      next.statusView?.receivedAt = Double(time)
    }
    next.projects = changes[.projects] == nil ? projection.projects : newProjects.compactMap(\.value)
    // Only validated in-place edits can reuse an index. Ambiguous IDs,
    // malformed rows and membership changes all use the same full rebuild.
    if !reset, let edits = replacements(changes[.sessions], in: newSessions),
       let reuse = next.reuseSessions(from: projection, edits: edits) {
      listChanged = listChanged || reuse == .updated
      for (i, value) in edits {
        storedSessions[i] = newSessions[i].storage
        sessionRawById[value.id] = newSessions[i].storage.json
        sessionWatermarks[value.id] = value.outboxWatermarks
      }
    } else {
      listChanged = true
      storedSessions = newSessions.map(\.storage)
      next.sessions = newSessions.compactMap(\.value)
      next.prepareIndex()
      var rawById: [String: String] = [:]
      rawById.reserveCapacity(newSessions.count)
      var watermarks: [String: CatalogSessionWatermarks] = [:]
      watermarks.reserveCapacity(newSessions.count)
      for row in newSessions {
        guard let value = row.value, rawById[value.id] == nil else { continue }
        rawById[value.id] = row.storage.json
        watermarks[value.id] = value.outboxWatermarks
      }
      sessionRawById = rawById
      sessionWatermarks = watermarks
    }
    let settingsCatalog = SettingsCatalog(
      projects: next.projects.map {
        SettingsProject(id: $0.id, machineId: $0.machineId, name: $0.name, rootPath: $0.rootPath)
      },
      machineNames: next.machineNames,
      machineOs: next.machineOs,
      machineOwners: next.machineOwners,
      sessionCounts: next.preparedIndex.value?.sessionCounts ?? [:]
    )
    let creationOptionsMetadataChanged = next.machineIds != projection.machineIds
      || next.machineNames != projection.machineNames
      || next.machineOs != projection.machineOs
      || next.machineCapabilities != projection.machineCapabilities
      || next.machineOwners != projection.machineOwners
    let shareOptionsRelevant = reset
      || next.projects != projection.projects
      || creationOptionsMetadataChanged
      || nextAgentUsage.mapValues(\.configs) != agentUsage.mapValues(\.configs)
    let optionsChange: OptionsChange
    if shareOptionsRelevant { optionsChange = .configuration }
    else if nextAgentUsage != agentUsage { optionsChange = .usageOnly }
    else { optionsChange = .unchanged }
    layouts = nextLayouts
    projects = newProjects
    sessions = newSessions
    metadata = newMetadata
    projection = next
    agentUsage = nextAgentUsage
    revision = synced
    let rows = CatalogRows(metadata: newMetadata, projects: newProjects.map(\.storage),
                           sessions: storedSessions, syncedAt: time, nowMs: nowMs)
    return Update(
      isBaseline: reset,
      catalog: next,
      settingsCatalog: settingsCatalog,
      agentUsage: nextAgentUsage,
      rows: rows,
      sessionRawById: sessionRawById,
      sessionWatermarks: sessionWatermarks,
      listChanged: listChanged,
      optionsChange: optionsChange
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
