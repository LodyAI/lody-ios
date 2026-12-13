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
    let syncedAt: Int
    let saved: @Sendable () -> String
  }

  // Keep the wire slot even for an unreadable record. Later copy offsets
  // refer to the sender's array, while the UI follows the cache's lossy decode.
  private final class Row<Value: Decodable & Sendable>: Sendable {
    let json: String
    let value: Value?

    init(_ json: String) throws {
      self.json = json
      value = try JSONDecoder().decode(Lossy<Value>.self, from: Data(json.utf8)).value
    }
  }

  private var projects = [Row<SessionProject>]()
  private var sessions = [Row<SessionItem>]()
  private var metadata = [String]()
  private var projection = SessionCatalog()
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
    let newProjects = try apply(changes[.projects], to: reset ? [] : projects, decode: Row<SessionProject>.init)
    let newSessions = try apply(changes[.sessions], to: reset ? [] : sessions, decode: Row<SessionItem>.init)
    let newMetadata = try apply(changes[.metadata], to: reset ? [] : metadata) { $0 }
    var next = projection
    if changes[.metadata] != nil {
      let meta = newMetadata.joined()
      guard meta.last == "}", let decoded = SessionCatalog.decode(saved:
        Data(#"{"catalog":\#(meta.dropLast()),"projects":[],"sessions":[]},"syncedAt":\#(time)}"#.utf8)
      ) else { throw Failure.gap }
      next = decoded
      next.projects = projection.projects
      next.sessions = projection.sessions
    }
    let nowMs = next.statusView == nil ? nil : first.nowMs
    if let nowMs {
      next.statusView?.nowMs = nowMs
      next.statusView?.receivedAt = Double(time)
    }
    if changes[.projects] != nil { next.projects = newProjects.compactMap(\.value) }
    if changes[.sessions] != nil { next.sessions = newSessions.compactMap(\.value) }
    projects = newProjects
    sessions = newSessions
    metadata = newMetadata
    projection = next
    revision = synced
    // Preserve fields used by settings and offline restore without encoding
    // the whole list on every incoming update.
    return Update(catalog: next, syncedAt: time) {
      let prefix = newMetadata.joined().dropLast()
      let clock = nowMs.map { #","statusNowMs":\#($0)"# } ?? ""
      let projects = newProjects.lazy.map(\.json).joined(separator: ",")
      let sessions = newSessions.lazy.map(\.json).joined(separator: ",")
      return #"{"catalog":\#(prefix),"projects":[\#(projects)],"sessions":[\#(sessions)]},"syncedAt":\#(time)\#(clock)}"#
    }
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
