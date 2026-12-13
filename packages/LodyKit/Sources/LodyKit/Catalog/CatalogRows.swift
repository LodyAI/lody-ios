import Foundation

/// A copy run keeps the row's opaque key, even for a moved or unreadable record.
/// Insertions get new keys. The cache can skip revisions without replaying deltas.
struct CatalogRow: Sendable {
  let id = UUID().uuidString
  let json: String
}

/// The on-disk index has the same ordering and clock as the confirmed rows.
struct CatalogRows<Row: Sendable>: Sendable {
  let metadata: [Row]
  let projects: [Row]
  let sessions: [Row]
  let syncedAt: Int
  let nowMs: Double?

  func map<T>(_ transform: (Row) throws -> T) rethrows -> CatalogRows<T> {
    try CatalogRows<T>(metadata: metadata.map(transform), projects: projects.map(transform),
                       sessions: sessions.map(transform), syncedAt: syncedAt, nowMs: nowMs)
  }

  func saved(json: (Row) throws -> String) rethrows -> String {
    let prefix = try metadata.map(json).joined().dropLast()
    let clock = nowMs.map { #","statusNowMs":\#($0)"# } ?? ""
    let projects = try projects.map(json).joined(separator: ",")
    let sessions = try sessions.map(json).joined(separator: ",")
    return #"{"catalog":\#(prefix),"projects":[\#(projects)],"sessions":[\#(sessions)]},"syncedAt":\#(syncedAt)\#(clock)}"#
  }
}

extension CatalogRows: Codable where Row == String {}
