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
    let sessionWatermarks: [String: CatalogSessionWatermarks]
    let listChanged: Bool
    let creationOptionsRelevant: Bool
    let shareOptionsRelevant: Bool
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
  private var storedSessions = [CatalogRow]()
  private var metadata = [CatalogRow]()
  private var sessionRawById: [String: String] = [:]
  private var sessionWatermarks: [String: CatalogSessionWatermarks] = [:]
  private var projection = SessionCatalog()
  private var machineOwners: [String: String] = [:]
  private var agentUsage: [String: AgentUsage] = [:]
  private var sessionCounts: [String: Int] = [:]
  private var revision = 0

  // These ranges refer only to the last committed metadata in this decoder.
  // Each scope is validated as a complete JSON object before we can reuse it.
  private struct Layouts {
    let mine: Range<Int>
    let team: Range<Int>
    let personal: StatusViewLayout
    let workspace: StatusViewLayout
  }
  private var layouts: Layouts?

  private func readLayouts(
    _ rows: [CatalogRow], runs: [Run], reset: Bool
  ) -> (value: Layouts, reused: Int)? {
    let old = reset ? nil : layouts
    // A machine update usually copies the entire layout prefix in one run.
    if let old, case .copy(let copy) = runs.first,
       copy.source == 0, copy.count >= old.team.upperBound {
      return (old, 2)
    }
    guard rows.first?.json == #"{"statusView":{"mine":"#,
          let split = rows.firstIndex(where: { $0.json == #","team":"# }), split > 1 else { return nil }
    let mine = 1..<split
    let start = split + 1
    // The runtime separates layout fragments from the remaining status options.
    // Unrecognized encoders use the ordinary whole-metadata decoder.
    guard let end = rows[start...].firstIndex(where: {
      $0.json.hasPrefix(#","sectionsLoaded":"#) || $0.json.hasPrefix(#","parents":"#) || $0.json == "}"
    }), end > start else { return nil }
    let team = start..<end
    func same(_ range: Range<Int>, _ base: [CatalogRow], _ previous: Range<Int>) -> Bool {
      range.count == previous.count && zip(rows[range], base[previous]).allSatisfy {
        $0.id == $1.id || $0.json.utf8.elementsEqual($1.json.utf8)
      }
    }
    func decode(_ range: Range<Int>) -> StatusViewLayout? {
      guard rows[range.lowerBound].json.hasPrefix("{"), rows[range.upperBound - 1].json.hasSuffix("}") else { return nil }
      let bytes = Data(rows[range].map(\.json).joined().utf8)
      return try? decoder.decode(StatusViewLayout.self, from: bytes)
    }
    var reused = 0
    let personal: StatusViewLayout
    if let old, same(mine, metadata, old.mine) {
      personal = old.personal
      reused += 1
    } else if let decoded = decode(mine) {
      personal = decoded
    } else { return nil }
    let workspace: StatusViewLayout
    if let old, same(team, metadata, old.team) {
      workspace = old.workspace
      reused += 1
    } else if same(team, rows, mine) {
      workspace = personal
    } else if let decoded = decode(team) {
      workspace = decoded
    } else { return nil }
    return (Layouts(mine: mine, team: team, personal: personal, workspace: workspace), reused)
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
  private func replacements(_ runs: [Run], in rows: [Row<SessionItem>]) -> [(Int, SessionItem)]? {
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
          let previous = projection.sessions[offset]
          guard previous.projectId == value.projectId,
                SessionIndex.sameMembership(previous, value) else { return nil }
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
    var nextMachineOwners = reset ? [:] : machineOwners
    var nextAgentUsage = reset ? [:] : agentUsage
    var nextLayouts = layouts
    var reusedScopes = 0
    #if DEBUG
    var sessionFlags = 0
    #endif
    var listChanged = reset || changes[.projects] != nil
    if let runs = changes[.metadata] {
      // Keep the confirmed wire rows and their opaque cache keys untouched.
      let parsed = readLayouts(newMetadata, runs: runs, reset: reset)
      nextLayouts = parsed?.value
      reusedScopes = parsed?.reused ?? 0
      let fragments: [String]
      if let nextLayouts {
        fragments = [#"{"statusView":{"mine":{},"team":{}"#] + newMetadata[nextLayouts.team.upperBound...].map(\.json)
      } else {
        fragments = newMetadata.map(\.json)
      }
      let fields = CatalogRows(metadata: fragments, projects: [], sessions: [], syncedAt: time, nowMs: nil)
      let metadataData = Data(fields.saved { $0 }.utf8)
      guard var decoded = SessionCatalog.decode(saved: metadataData) else { throw Failure.gap }
      if let nextLayouts {
        decoded.statusView?.mine = nextLayouts.personal
        decoded.statusView?.team = nextLayouts.workspace
      }
      // Clock and quota changes still reach settings, storage and the server
      // clock. They do not change any rows or permissions in the two lists.
      if !listChanged {
        var before = projection
        before.sessions = []
        before.projects = []
        var after = decoded
        before.statusView?.nowMs = 0
        before.statusView?.receivedAt = nil
        after.statusView?.nowMs = 0
        after.statusView?.receivedAt = nil
        listChanged = before != after
      }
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
    var nextSessionCounts = reset ? [:] : sessionCounts
    if !reset, let runs = changes[.sessions], let edits = replacements(runs, in: newSessions) {
      // Mutate only after all rows passed validation. Previously published
      // arrays and dictionaries retain their own copy-on-write snapshots.
      var index = projection.preparedIndex.value
      var values = projection.sessions
      for (i, value) in edits {
        #if DEBUG
        let old = values[i]
        if old.lastMessageAt != value.lastMessageAt { sessionFlags |= 256 }
        if old.status != value.status { sessionFlags |= 512 }
        if old.lastReadAt != value.lastReadAt || old.lastRunningSeen != value.lastRunningSeen { sessionFlags |= 1024 }
        if old.diff != value.diff || old.pullRequests != value.pullRequests { sessionFlags |= 2048 }
        #endif
        if values[i] != value {
          listChanged = true
          index?.updateActivity(at: i, for: value)
          values[i] = value
        }
        storedSessions[i] = newSessions[i].storage
        sessionRawById[value.id] = newSessions[i].storage.json
        sessionWatermarks[value.id] = value.outboxWatermarks
      }
      next.sessions = values
      next.prepareIndex(reusing: index)
    } else if reset || changes[.sessions] != nil {
      listChanged = true
      storedSessions = newSessions.map(\.storage)
      next.sessions = newSessions.compactMap(\.value)
      // Row references come only from this decoder's confirmed base. An edit
      // to a title/message need not rebuild the index. Reorder, lossy rows or
      // membership changes take the full path.
      var index = projection.preparedIndex.value
      var reusable = !reset && newSessions.count == sessions.count &&
        next.sessions.count == newSessions.count && projection.sessions.count == sessions.count
      var rawById: [String: String] = [:]
      rawById.reserveCapacity(newSessions.count)
      var watermarks: [String: CatalogSessionWatermarks] = [:]
      watermarks.reserveCapacity(newSessions.count)
      var counts: [String: Int] = [:]
      for (i, row) in newSessions.enumerated() {
        if let value = row.value {
          if reusable && row !== sessions[i] {
            reusable = SessionIndex.sameMembership(projection.sessions[i], value)
            if reusable { index?.updateActivity(at: i, for: value) }
          }
          if rawById[value.id] == nil {
            rawById[value.id] = row.storage.json
            watermarks[value.id] = value.outboxWatermarks
          }
          if !value.archived, !value.projectId.isEmpty {
            counts[value.projectId, default: 0] += 1
          }
        }
      }
      next.prepareIndex(reusing: reusable ? index : nil)
      sessionRawById = rawById
      sessionWatermarks = watermarks
      nextSessionCounts = counts
    } else {
      next.sessions = projection.sessions
      next.prepareIndex(reusing: projection.preparedIndex.value)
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
    let shareOptionsRelevant = reset
      || next.projects != projection.projects
      || creationOptionsMetadataChanged
      || nextAgentUsage.mapValues(\.configs) != agentUsage.mapValues(\.configs)
    let creationOptionsRelevant = shareOptionsRelevant || nextAgentUsage != agentUsage
    #if DEBUG
    if CommandLine.arguments.contains("--trace-roost") {
      // Numeric categories only. No workspace, row id or content.
      var flags = sessionFlags
      if reset { flags |= 1 }
      if changes[.sessions] != nil { flags |= 2 }
      if changes[.projects] != nil { flags |= 4 }
      if changes[.metadata] != nil { flags |= 8 }
      if nextAgentUsage != agentUsage { flags |= 16 }
      if listChanged { flags |= 32 }
      flags |= reusedScopes << 6
      print("RH live \(Int(Date().timeIntervalSince1970 * 1000)) 0 catalog_commit - \(flags)")
    }
    #endif
    layouts = nextLayouts
    projects = newProjects
    sessions = newSessions
    metadata = newMetadata
    projection = next
    machineOwners = nextMachineOwners
    agentUsage = nextAgentUsage
    sessionCounts = nextSessionCounts
    revision = synced
    let rows = CatalogRows(metadata: newMetadata, projects: newProjects.map(\.storage),
                           sessions: storedSessions, syncedAt: time, nowMs: nowMs)
    return Update(
      catalog: next,
      settingsCatalog: settingsCatalog,
      agentUsage: nextAgentUsage,
      rows: rows,
      sessionRawById: sessionRawById,
      sessionWatermarks: sessionWatermarks,
      listChanged: listChanged,
      creationOptionsRelevant: creationOptionsRelevant,
      shareOptionsRelevant: shareOptionsRelevant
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
