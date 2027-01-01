import Compression
import CryptoKit
import Foundation
import SQLite3

/// Access only on queue. Device inputs and display projections, never credentials or CRDT state.
final class LocalStore: @unchecked Sendable {
  /// Default to `.utility` so background catalog/session cache writes run on efficiency cores;
  /// startup, search, and Outbox writes opt into `.userInitiated` via `asyncInteractive`.
  static let queue = DispatchQueue(label: "ai.lody.mobile.local-store", qos: .utility)
  static let shared: LocalStore = {
    let store = LocalStore()
    store.sealOldRowsWhenNeeded()
    return store
  }()

  static func asyncInteractive(_ block: @escaping @Sendable () -> Void) {
    queue.async(qos: .userInitiated, execute: block)
  }

  private static let lzfseMagic: [UInt8] = [0x4C, 0x5A, 0x46, 0x53] // "LZFS"
  private static let compressionMinBytes = 4096

  private var db: OpaquePointer?
  private let url: URL
  private let vault: WorkspaceCacheVault
  private let generationLock = NSLock()
  private var currentGeneration = 0
  private var nextGeneration = 0
  private var inputGenerations: [String: Int] = [:]
  private var writtenDigests: [String: Data] = [:]
  // The guard lives only as long as the pending write. A new edit may have
  // exactly the same bytes as the submitted text.
  private var draftSubmissions: [String: UUID] = [:]
  private var sealedWorkspaces: Set<String> = []
  private(set) var proseIndexMutationCount = 0
  private(set) var cacheWriteCount = 0

  var generation: Int { generationLock.withLock { currentGeneration } }

  func inputGeneration(_ key: String) -> Int {
    generationLock.withLock { inputGenerations[key] ?? currentGeneration }
  }

  init(url: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Lody\(BackendEnvironment.storageSuffix)/catalog.sqlite"), vault: WorkspaceCacheVault = .shared) {
    self.url = url
    self.vault = vault
  }
  deinit { sqlite3_close(db) }

  private func open() throws {
    if db != nil { return }
    try StorageProtection.ensureProtectedDirectory(at: url.deletingLastPathComponent())
    do {
      guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw failure() }
      try? StorageProtection.protectItem(at: url)
      // WAL + NORMAL avoids full rollback-journal fsyncs stalling serial store writes (e.g. outbox behind catalog).
      _ = sqlite3_exec(db, "PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; PRAGMA busy_timeout = 5000; PRAGMA wal_autocheckpoint = 1000; PRAGMA journal_size_limit = 8388608;", nil, nil, nil)
      for suffix in ["-wal", "-shm"] {
        let sidecar = URL(fileURLWithPath: url.path + suffix)
        if FileManager.default.fileExists(atPath: sidecar.path) {
          try? StorageProtection.protectItem(at: sidecar)
        }
      }
      try execute("CREATE TABLE IF NOT EXISTS cache (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
      try execute("CREATE TABLE IF NOT EXISTS session_prose (user_id TEXT NOT NULL, workspace_id TEXT NOT NULL, session_id TEXT NOT NULL, entry_id TEXT NOT NULL, item_id TEXT NOT NULL, text TEXT NOT NULL, PRIMARY KEY (user_id, workspace_id, session_id, entry_id, item_id))")
      try execute("CREATE TABLE IF NOT EXISTS today_docs (user_id TEXT NOT NULL, workspace_id TEXT NOT NULL, owner_user_id TEXT NOT NULL, date TEXT NOT NULL, snapshot BLOB NOT NULL, updated_at REAL NOT NULL, PRIMARY KEY (user_id, workspace_id, owner_user_id, date))")
    } catch {
      sqlite3_close(db); db = nil
      throw error
    }
  }
  private func failure() -> NSError {
    NSError(domain: "Lody.LocalStore", code: Int(sqlite3_errcode(db)))
  }
  private func execute(_ sql: String, _ values: [String] = []) throws {
    let statement = try prepare(sql, values)
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_DONE else { throw failure() }
  }
  private func prepare(_ sql: String, _ values: [String]) throws -> OpaquePointer {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw failure() }
    for (index, value) in values.enumerated() {
      sqlite3_bind_text(statement, Int32(index + 1), value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    }
    return statement
  }
  private func readableProtection(_ key: String) -> Protection? {
    let protection = Self.protection(forCacheKey: key)
    switch protection {
    case .none: return protection
    case .refused: return nil
    case .sealed(let scope): return vault.isUnlocked(scope.workspaceId) ? protection : nil
    }
  }

  func read(_ key: String) throws -> String? {
    guard let protection = readableProtection(key) else { return nil }
    try open()
    guard let value = try readValue(key, protection) else { return nil }
    guard key.hasPrefix("catalog:"), let index = try CatalogIndex(stored: value) else { return value }
    let prefix = Self.catalogRowPrefix(key)
    let rows = try readValues(prefix: prefix, protection: protection)
    return try index.saved { id in
      guard let row = rows[prefix + id.uuidString] else { throw failure() }
      return row
    }
  }

  private func readValue(_ key: String, _ protection: Protection) throws -> String? {
    let statement = try prepare("SELECT value FROM cache WHERE key = ?", [key])
    defer { sqlite3_finalize(statement) }
    let result = sqlite3_step(statement)
    if result == SQLITE_DONE { return nil }
    guard result == SQLITE_ROW else { throw failure() }
    return decodeCacheValue(statement, key: key, column: 0, protection: protection)
  }

  private func readValues(prefix: String, protection: Protection) throws -> [String: String] {
    let upper = Self.prefixUpperBound(prefix)
    let statement = try prepare("SELECT key, value FROM cache WHERE key >= ? AND key < ?", [prefix, upper])
    defer { sqlite3_finalize(statement) }
    var values: [String: String] = [:]
    while true {
      let result = sqlite3_step(statement)
      if result == SQLITE_DONE { break }
      guard result == SQLITE_ROW else { throw failure() }
      guard let cKey = sqlite3_column_text(statement, 0) else { continue }
      let rowKey = String(cString: cKey)
      if let decoded = decodeCacheValue(statement, key: rowKey, column: 1, protection: protection) {
        values[rowKey] = decoded
      }
    }
    return values
  }

  private func decodeCacheValue(_ statement: OpaquePointer, key: String, column: Int32, protection: Protection) -> String? {
    guard case .sealed(let scope) = protection else { return decodeCacheColumn(statement, index: column) }
    if let blob = Self.blob(statement, index: column), WorkspaceCacheVault.isSealed(blob) {
      guard let opened = vault.open(blob, name: key, userId: scope.userId, workspaceId: scope.workspaceId) else { return nil }
      return String(decoding: Self.decompressCacheBlob(opened) ?? opened, as: UTF8.self)
    }
    // Text the user has not sent may predate sealing; `sealOldRows` replaces the row itself.
    return Self.holdsUserText(key) ? decodeCacheColumn(statement, index: column) : nil
  }

  private static func prefixUpperBound(_ prefix: String) -> String {
    guard prefix.hasSuffix(":") else { return prefix + "\u{FFFF}" }
    return String(prefix.dropLast()) + ";"
  }

  /// Waits while the key's encrypted workspace is locked, so a locked row is never taken for an empty one.
  func readWhenUnlocked(_ key: String) async -> String? {
    let started = generation
    while true {
      var locked: String?
      if case .sealed(let scope) = Self.protection(forCacheKey: key) {
        await vault.waitUntilUnlocked(scope.workspaceId)
        locked = scope.workspaceId
      }
      let saved: String? = await withCheckedContinuation { continuation in
        Self.asyncInteractive { continuation.resume(returning: (try? self.read(key)) ?? nil) }
      }
      guard saved == nil, let locked, !vault.isUnlocked(locked), generation == started else { return saved }
    }
  }

  func keys(withPrefix prefix: String) throws -> [String] {
    try open()
    let statement = try prepare("SELECT key FROM cache WHERE substr(key, 1, length(?1)) = ?1 ORDER BY key", [prefix])
    defer { sqlite3_finalize(statement) }
    var keys: [String] = []
    while true {
      let status = sqlite3_step(statement)
      if status == SQLITE_DONE { return keys }
      guard status == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { throw failure() }
      keys.append(String(cString: text))
    }
  }

  func remove(_ key: String) throws {
    try open()
    try transaction {
      try execute("DELETE FROM cache WHERE key = ?", [key])
      if key.hasPrefix("catalog:") {
        let prefix = Self.catalogRowPrefix(key)
        try execute("DELETE FROM cache WHERE key >= ? AND key < ?", [prefix, Self.prefixUpperBound(prefix)])
      }
    }
    writtenDigests[key] = nil
    draftSubmissions[key] = nil
  }

  /// Seals or removes what an earlier version left readable, at launch and once a workspace is known to be encrypted.
  private func sealOldRowsWhenNeeded() {
    // Startup reads share this queue and go first.
    Self.queue.asyncAfter(deadline: .now() + 2) { [weak self] in try? self?.sealOldRows() }
    NotificationCenter.default.addObserver(forName: .lodyWorkspaceEncryptionObserved, object: nil, queue: nil) { [weak self] note in
      guard let id = note.object as? String else { return }
      Self.queue.async { [weak self] in
        guard let self, !self.sealedWorkspaces.contains(id) else { return }
        try? self.sealOldRows(observed: id)
      }
    }
  }

  private static let compactionKey = "plaintext-compaction"

  /// Text the user has not sent is sealed in place and kept until that works; every other old row can be fetched again.
  func sealOldRows(observed: String? = nil) throws {
    try open()
    var finished = Set([observed].compactMap { $0 }), unfinished: Set<String> = []
    // Workspace mode reads a pin file. Check it once per workspace per sweep,
    // even when a single catalog contributes thousands of records.
    var encrypted: [String: Bool] = [:]
    for key in try keys(withPrefix: "") {
      guard let scope = Self.cacheScope(key) else { continue }
      let id = scope.workspaceId
      if encrypted[id] == nil { encrypted[id] = WorkspaceModePins.shared.mode(id) == .e2ee }
      guard encrypted[id] == true else { continue }
      do {
        try sealOldRow(key, scope)
        finished.insert(scope.workspaceId)
      } catch { unfinished.insert(scope.workspaceId) }
    }
    sealedWorkspaces.formUnion(finished.subtracting(unfinished))
    try compactAfterSealing()
  }

  private func sealOldRow(_ key: String, _ scope: CacheScope) throws {
    var old: String?
    do {
      let statement = try prepare("SELECT value FROM cache WHERE key = ?", [key])
      defer { sqlite3_finalize(statement) }
      guard sqlite3_step(statement) == SQLITE_ROW else { throw failure() }
      if let blob = Self.blob(statement, index: 0), WorkspaceCacheVault.isSealed(blob) { return }
      old = decodeCacheColumn(statement, index: 0)
    }
    var sealed: Data?
    if Self.holdsUserText(key), let old {
      let raw = Data(old.utf8)
      sealed = try vault.seal(
        Self.compressCacheBlobIfSmaller(raw) ?? raw, name: key, userId: scope.userId, workspaceId: scope.workspaceId
      )
    }
    try transaction {
      if let sealed { try writeCacheRow(key: key, text: "", blob: sealed) }
      else { try execute("DELETE FROM cache WHERE key = ?", [key]) }
      if key.hasPrefix("session:") {
        try execute("DELETE FROM session_prose WHERE user_id = ? AND workspace_id = ?", [scope.userId, scope.workspaceId])
      }
      try execute("INSERT OR REPLACE INTO cache VALUES (?, '1')", [Self.compactionKey])
    }
    writtenDigests[key] = nil
  }

  /// Replaced text stays in SQLite's free pages and log until the file is rebuilt. The marker repeats an interrupted rebuild.
  private func compactAfterSealing() throws {
    guard try read(Self.compactionKey) != nil else { return }
    for sql in ["VACUUM", "PRAGMA wal_checkpoint(TRUNCATE)"] {
      guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure() }
    }
    try execute("DELETE FROM cache WHERE key = ?", [Self.compactionKey])
  }

  private struct CacheScope { let userId: String, workspaceId: String }
  /// How a value is stored: as is, sealed for an encrypted workspace, or not at all.
  private enum Protection { case none, sealed(CacheScope), refused }

  private static func protection(_ scope: CacheScope) -> Protection {
    switch WorkspaceModePins.shared.mode(scope.workspaceId) {
    case .plaintext: return .none
    case .e2ee: return .sealed(scope)
    case .unknown: return .refused
    }
  }

  private static func protection(forCacheKey key: String) -> Protection {
    guard let scope = cacheScope(key) else { return .none }
    let result = protection(scope)
    // Unsent messages outlive a failed mode check; Send has its own admission.
    if case .refused = result, key.hasPrefix("pending-sends:") { return .none }
    return result
  }

  private static func blob(_ statement: OpaquePointer, index: Int32) -> Data? {
    guard sqlite3_column_type(statement, index) == SQLITE_BLOB, let bytes = sqlite3_column_blob(statement, index) else { return nil }
    return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, index)))
  }

  private static func isInputRow(_ key: String) -> Bool {
    ["pending-input:", "pending-state:", "pending-file:", "pending-invalid:"].contains { key.hasPrefix($0) }
  }

  private static func holdsUserText(_ key: String) -> Bool {
    isInputRow(key) || ["draft:", "create-draft:v1:", "create:", "pending-sends:"].contains { key.hasPrefix($0) }
  }

  private static func cacheScope(_ key: String) -> CacheScope? {
    // `draft:user:workspace:session`, `remote-settings:user:workspace:kind`, `create:user:workspace`
    if isInputRow(key) || key.hasPrefix("catalog-row:") || key.hasPrefix("draft:") || key.hasPrefix("remote-settings:") || key.hasPrefix("create:") {
      let parts = key.split(separator: ":", maxSplits: 3, omittingEmptySubsequences: false)
      return parts.count >= 3 && !parts[2].isEmpty ? CacheScope(userId: String(parts[1]), workspaceId: String(parts[2])) : nil
    }
    // `settings-snapshot:v1:kind:user:workspace`
    if key.hasPrefix("settings-snapshot:v1:") {
      let parts = key.split(separator: ":", omittingEmptySubsequences: false).suffix(2).map(String.init)
      return parts[1].isEmpty ? nil : CacheScope(userId: parts[0], workspaceId: parts[1])
    }
    if key.hasPrefix("catalog:") || key.hasPrefix("pending-sends:") {
      let parts = key.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
      return parts.count == 3 ? CacheScope(userId: String(parts[1]), workspaceId: String(parts[2])) : nil
    }
    let jsonPrefixes = [
      "session:", "session-views:", "workspace-members:v1:", "creation-options:v1:",
      "creation-roles:v1:", "creation-branches:v1:", "schedules:v1:", "create-draft:v1:",
    ]
    for prefix in jsonPrefixes where key.hasPrefix(prefix) {
      let raw = String(key.dropFirst(prefix.count))
      guard let array = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String],
            array.count >= 2, !array[1].isEmpty else { return nil }
      return CacheScope(userId: array[0], workspaceId: array[1])
    }
    return nil
  }

  func stageDraft(_ draft: OutboxDraft, generation: Int) throws {
    guard try commit(draft.key, draft.text, generation: generation) else { return }
    draftSubmissions[draft.key] = draft.submission
  }

  func write(_ key: String, _ value: String) throws {
    _ = try commit(key, value, generation: nil)
  }

  /// Callers handing off the only local copy need positive proof of a committed row.
  func commit(_ key: String, _ value: String, generation expected: Int?) throws -> Bool {
    guard expected.map({ $0 == generation }) ?? true else { return false }
    let protection = Self.protection(forCacheKey: key)
    if case .refused = protection { return false }
    guard key.utf8.count <= 1024, value.utf8.count <= 12 * 1024 * 1024 else {
      throw NSError(domain: "Lody.LocalStoreLimit", code: 1)
    }
    try open()
    let rawData = Data(value.utf8)
    let digest = Data(SHA256.hash(data: rawData))
    draftSubmissions[key] = nil
    if writtenDigests[key] == digest { return true }
    try transaction {
      try put(key, value, protection, raw: rawData)
      // The prose index is plaintext, so sealed conversations stay out of it.
      if case .none = protection { try indexSession(key, value) }
    }
    writtenDigests[key] = digest
    cacheWriteCount += 1
    return true
  }

  // MARK: - Local input custody

  private func outboxRows(_ key: String) throws -> OutboxRows {
    guard key.hasPrefix("pending-sends:"), let scope = Self.cacheScope(key),
          !scope.userId.isEmpty, !scope.workspaceId.isEmpty, !scope.workspaceId.contains(":") else {
      throw OutboxError.scopeExpired
    }
    let protection = Self.protection(scope)
    switch protection {
    case .none: break
    case .refused: throw OutboxError.scopeExpired
    case .sealed:
      guard vault.isUnlocked(scope.workspaceId) else { throw WorkspaceContentError.blocked }
    }
    try open()
    return OutboxRows(
      scope: "\(scope.userId):\(scope.workspaceId)", database: url,
      read: { try self.readValue($0, protection) },
      exists: { key in
        let query = try self.prepare("SELECT 1 FROM cache WHERE key = ?", [key])
        defer { sqlite3_finalize(query) }
        switch sqlite3_step(query) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw self.failure()
        }
      },
      put: { try self.put($0, $1, protection) },
      remove: { try self.execute("DELETE FROM cache WHERE key = ?", [$0]) },
      removePrefix: { prefix in
        try self.execute("DELETE FROM cache WHERE key >= ? AND key < ?", [prefix, Self.prefixUpperBound(prefix)])
      })
  }

  func loadOutbox(_ key: String) async throws -> [OutboxEntry] {
    guard let scope = Self.cacheScope(key) else { throw OutboxError.scopeExpired }
    let started = inputGeneration(key)
    while inputGeneration(key) == started {
      if case .sealed = Self.protection(scope) { await vault.waitUntilUnlocked(scope.workspaceId) }
      let result: Result<[OutboxEntry], Error> = await withCheckedContinuation { continuation in
        Self.asyncInteractive {
          continuation.resume(returning: Result {
            guard started == self.inputGeneration(key) else { throw OutboxError.scopeExpired }
            return try self.readOutbox(key)
          })
        }
      }
      if case .sealed = Self.protection(scope), !vault.isUnlocked(scope.workspaceId) { continue }
      return try result.get()
    }
    throw OutboxError.scopeExpired
  }

  func readOutbox(_ key: String) throws -> [OutboxEntry] {
    let rows = try outboxRows(key)
    var entries: [OutboxEntry] = []
    if let raw = try rows.read(key), let legacy = OutboxRecord.legacy(raw) {
      do {
        try inputTransaction {
          try rows.migrate(legacy)
          try rows.remove(key)
        }
        writtenDigests[key] = nil
      } catch {
        // Keep the original array readable when the upgrade runs out of
        // space. Editing or retrying one of these turns retries the split.
        for (index, turn) in legacy.records.enumerated() where try !rows.contains(turn.key) {
          let record = turn.typedPhase == .waiting ? turn.failingLocalSave() : turn
          entries.append(.init(position: Int64(index - legacy.records.count), record: record))
        }
      }
    }
    // Decode one body at a time. Unreadable rows stay on disk and cannot
    // be overwritten by unrelated appends.
    let prefix = rows.inputPrefix
    let query = try prepare("SELECT key FROM cache WHERE key >= ? AND key < ?", [prefix, Self.prefixUpperBound(prefix)])
    defer { sqlite3_finalize(query) }
    while true {
      let status = sqlite3_step(query)
      if status == SQLITE_DONE { break }
      guard status == SQLITE_ROW, let text = sqlite3_column_text(query, 0) else { throw failure() }
      let input = String(cString: text)
      if let raw = try rows.read(input), let entry = try rows.restore(input, value: raw) { entries.append(entry) }
    }
    return entries.sorted { $0.position < $1.position }
  }

  /// Projected caches can be rebuilt. An input commit may retire the only
  /// other copy, so sync its WAL before granting dispatch permission.
  private func inputTransaction(_ body: () throws -> Void) throws {
    try execute("PRAGMA synchronous = FULL")
    defer { try? execute("PRAGMA synchronous = NORMAL") }
    try transaction(body)
  }

  func commitOutbox(_ key: String, _ change: OutboxChange, generation expected: Int, clearing draft: OutboxDraft?) throws {
    guard expected == inputGeneration(key) else { throw OutboxError.scopeExpired }
    let rows = try outboxRows(key)
    if let draft {
      guard let input = change.next?.record, let scope = Self.cacheScope(key), let other = Self.cacheScope(draft.key),
            scope.userId == other.userId, scope.workspaceId == other.workspaceId else { throw OutboxError.invalidRecord }
      let sessionDraft = "draft:\(rows.scope):\(input.sessionId)"
      guard draft.key == sessionDraft || draft.key.hasPrefix(sessionDraft + ":typed:") ||
              draft.key.hasPrefix("create-draft:v1:") && input.creation != nil else { throw OutboxError.invalidRecord }
    }
    try inputTransaction {
      if let previous = change.previous, previous.position < 0, try !rows.contains(previous.record.key),
         let raw = try rows.read(key), let legacy = OutboxRecord.legacy(raw) {
        try rows.migrate(legacy)
        try rows.remove(key)
        writtenDigests[key] = nil
      }
      try rows.apply(change)
      if let draft, draftSubmissions[draft.key] == draft.submission, try read(draft.key) == draft.text {
        try rows.remove(draft.key)
      }
    }
    if let previous = change.previous, change.next == nil {
      rows.retireCopies(previous.record.key)
    }
    if let draft, draftSubmissions[draft.key] == draft.submission {
      writtenDigests[draft.key] = nil
      draftSubmissions[draft.key] = nil
    }
  }

  private func put(
    _ key: String, _ value: String, _ protection: Protection, raw: Data? = nil, using statement: OpaquePointer? = nil
  ) throws {
    let raw = raw ?? Data(value.utf8)
    let compressed = Self.compressCacheBlobIfSmaller(raw)
    switch protection {
    case .sealed(let scope):
      let sealed = try vault.seal(compressed ?? raw, name: key, userId: scope.userId, workspaceId: scope.workspaceId)
      try writeCacheRow(key: key, text: "", blob: sealed, using: statement)
    case .none: try writeCacheRow(key: key, text: value, blob: compressed, using: statement)
    case .refused: return
    }
  }

  private static func catalogRowPrefix(_ key: String) -> String {
    "catalog-row:\(key.dropFirst("catalog:".count)):"
  }

  /// Compare against the committed index, not the previous delivery: writes are coalesced.
  func writeCatalog(_ key: String, _ rows: CatalogRows<CatalogRow>, generation expected: Int) throws {
    guard expected == generation, key.hasPrefix("catalog:"), let protection = readableProtection(key) else { return }
    try open()
    try transaction {
      let prefix = Self.catalogRowPrefix(key)
      var obsolete = try CatalogIndex(stored: readValue(key, protection))?.ids ?? []
      // A baseline can replace thousands of rows. Reuse statements only
      // inside this transaction, with the same per-row sealing and bindings.
      let upsert = try prepare(Self.cacheUpsert, [])
      defer { sqlite3_finalize(upsert) }
      var bytes = 0
      let index = try rows.map { row in
        bytes += row.json.utf8.count
        guard bytes <= 64 * 1024 * 1024 else { throw NSError(domain: "Lody.LocalStoreLimit", code: 1) }
        if obsolete.remove(row.id) == nil {
          try put(prefix + row.id.uuidString, row.json, protection, using: upsert)
        }
        return row.id
      }
      if !obsolete.isEmpty {
        let delete = try prepare("DELETE FROM cache WHERE key = ?", [])
        defer { sqlite3_finalize(delete) }
        for id in obsolete {
          let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
          guard sqlite3_bind_text(delete, 1, prefix + id.uuidString, -1, transient) == SQLITE_OK,
                sqlite3_step(delete) == SQLITE_DONE, sqlite3_reset(delete) == SQLITE_OK else { throw failure() }
        }
      }
      try put(key, index.encoded(), protection, using: upsert)
    }
    writtenDigests[key] = nil
  }

  private static let cacheUpsert = "INSERT INTO cache VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value"

  private func writeCacheRow(key: String, text: String, blob: Data?, using prepared: OpaquePointer? = nil) throws {
    let statement = try prepared ?? prepare(Self.cacheUpsert, [])
    defer {
      if prepared == nil { sqlite3_finalize(statement) }
      else { sqlite3_reset(statement) }
    }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    guard sqlite3_bind_text(statement, 1, key, -1, transient) == SQLITE_OK else { throw failure() }
    let bound: Int32
    if let blob {
      bound = blob.withUnsafeBytes { buffer in
        sqlite3_bind_blob(statement, 2, buffer.baseAddress, Int32(blob.count), transient)
      }
    } else {
      bound = sqlite3_bind_text(statement, 2, text, -1, transient)
    }
    guard bound == SQLITE_OK else { throw failure() }
    guard sqlite3_step(statement) == SQLITE_DONE else { throw failure() }
  }

  private func decodeCacheColumn(_ statement: OpaquePointer, index: Int32) -> String? {
    if sqlite3_column_type(statement, index) == SQLITE_BLOB {
      guard let ptr = sqlite3_column_blob(statement, index) else { return nil }
      let count = Int(sqlite3_column_bytes(statement, index))
      guard count > 0 else { return "" }
      let data = Data(bytes: ptr, count: count)
      if let decompressed = Self.decompressCacheBlob(data) {
        return String(decoding: decompressed, as: UTF8.self)
      }
      return String(decoding: data, as: UTF8.self)
    }
    guard let value = sqlite3_column_text(statement, index) else { return nil }
    return String(cString: value)
  }

  private static func compressCacheBlobIfSmaller(_ raw: Data) -> Data? {
    guard raw.count >= compressionMinBytes, raw.count <= Int(UInt32.max) else { return nil }
    let maxOut = raw.count
    var out = Data(count: 8 + maxOut)
    let encodedCount = raw.withUnsafeBytes { src in
      out.withUnsafeMutableBytes { dst -> Int in
        guard let srcBase = src.bindMemory(to: UInt8.self).baseAddress,
              let dstBase = dst.bindMemory(to: UInt8.self).baseAddress else { return 0 }
        return compression_encode_buffer(dstBase + 8, maxOut, srcBase, raw.count, nil, COMPRESSION_LZFSE)
      }
    }
    // Require at least 30% reduction so small/incompressible strings stay plain UTF-8 TEXT.
    guard encodedCount > 0, (8 + encodedCount) < (raw.count * 7) / 10 else { return nil }
    out.replaceSubrange(0..<4, with: lzfseMagic)
    var lengthLE = UInt32(raw.count).littleEndian
    withUnsafeBytes(of: &lengthLE) { out.replaceSubrange(4..<8, with: $0) }
    out.count = 8 + encodedCount
    return out
  }

  private static func decompressCacheBlob(_ blob: Data) -> Data? {
    guard blob.count > 8,
          blob[0] == lzfseMagic[0], blob[1] == lzfseMagic[1],
          blob[2] == lzfseMagic[2], blob[3] == lzfseMagic[3] else { return nil }
    let expected = UInt32(blob[4])
      | (UInt32(blob[5]) << 8)
      | (UInt32(blob[6]) << 16)
      | (UInt32(blob[7]) << 24)
    let expectedCount = Int(expected)
    guard expectedCount > 0, expectedCount <= 12 * 1024 * 1024 else { return nil }
    var out = Data(count: expectedCount)
    let decodedCount = blob.withUnsafeBytes { src in
      out.withUnsafeMutableBytes { dst -> Int in
        guard let srcBase = src.bindMemory(to: UInt8.self).baseAddress,
              let dstBase = dst.bindMemory(to: UInt8.self).baseAddress else { return 0 }
        return compression_decode_buffer(dstBase, expectedCount, srcBase + 8, blob.count - 8, nil, COMPRESSION_LZFSE)
      }
    }
    guard decodedCount == expectedCount else { return nil }
    return out
  }

  func write(_ key: String, _ value: String, generation expected: Int?) throws {
    _ = try commit(key, value, generation: expected)
  }

  private func transaction(_ body: () throws -> Void) throws {
    try execute("BEGIN IMMEDIATE")
    do { try body(); try execute("COMMIT") }
    catch { try? execute("ROLLBACK"); throw error }
  }

  private func indexSession(_ key: String, _ value: String) throws {
    guard key.hasPrefix("session:"),
      let scope = try? JSONSerialization.jsonObject(with: Data(key.dropFirst(8).utf8)) as? [String],
      scope.count == 3, scope.allSatisfy({ !$0.isEmpty }) else { return }
    let extracted = SessionProse.extract(value)
    let existing = try readProseItems(scope: scope)
    guard existing != extracted else { return }
    let rowsToInsert: ArraySlice<SessionProse.Item>
    if !existing.isEmpty && extracted.starts(with: existing) {
      rowsToInsert = extracted[existing.count...]
    } else {
      if !existing.isEmpty {
        try execute("DELETE FROM session_prose WHERE user_id = ? AND workspace_id = ? AND session_id = ?", scope)
      }
      rowsToInsert = extracted[...]
    }
    proseIndexMutationCount += 1
    guard !rowsToInsert.isEmpty else { return }
    try insertProseItems(rowsToInsert, scope: scope)
  }

  private func readProseItems(scope: [String]) throws -> [SessionProse.Item] {
    let statement = try prepare(
      "SELECT entry_id, item_id, text FROM session_prose WHERE user_id = ? AND workspace_id = ? AND session_id = ? ORDER BY rowid",
      scope
    )
    defer { sqlite3_finalize(statement) }
    var items: [SessionProse.Item] = []
    while true {
      let status = sqlite3_step(statement)
      if status == SQLITE_DONE { break }
      guard status == SQLITE_ROW else { throw failure() }
      let entryID = sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? ""
      let itemID = sqlite3_column_text(statement, 1).map { String(cString: $0) } ?? ""
      let text = sqlite3_column_text(statement, 2).map { String(cString: $0) } ?? ""
      items.append(SessionProse.Item(entryID: entryID, itemID: itemID, text: text))
    }
    return items
  }

  private func insertProseItems(_ items: ArraySlice<SessionProse.Item>, scope: [String]) throws {
    let statement = try prepare("INSERT OR REPLACE INTO session_prose VALUES (?, ?, ?, ?, ?, ?)", scope)
    defer { sqlite3_finalize(statement) }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    for item in items {
      sqlite3_reset(statement)
      sqlite3_bind_text(statement, 4, item.entryID, -1, transient)
      sqlite3_bind_text(statement, 5, item.itemID, -1, transient)
      sqlite3_bind_text(statement, 6, item.text, -1, transient)
      guard sqlite3_step(statement) == SQLITE_DONE else { throw failure() }
    }
  }

  private func backfillProse() throws {
    guard try read("session-prose-version") != "1" else { return }
    try transaction {
      let statement = try prepare("SELECT key, value FROM cache WHERE key LIKE 'session:%'", [])
      defer { sqlite3_finalize(statement) }
      while true {
        let status = sqlite3_step(statement)
        if status == SQLITE_DONE { break }
        guard status == SQLITE_ROW else { throw failure() }
        let key = String(cString: sqlite3_column_text(statement, 0))
        guard case .none = Self.protection(forCacheKey: key) else { continue }
        guard let value = decodeCacheColumn(statement, index: 1) else { continue }
        try indexSession(key, value)
      }
      try execute("INSERT OR REPLACE INTO cache VALUES ('session-prose-version', '1')")
    }
  }

  func searchInbox(userID: String, workspaceID: String, query: String) throws -> [String: Any] {
    guard WorkspaceModePins.shared.mode(workspaceID) == .plaintext else {
      return ["projectIds": [String](), "sessions": [[String: Any]]()]
    }
    let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !term.isEmpty else { return ["projectIds": [String](), "sessions": [[String: Any]]()] }
    try open()
    try backfillProse()
    let saved = try read("catalog:\(userID):\(workspaceID)") ?? "{}"
    let object = (try? JSONSerialization.jsonObject(with: Data(saved.utf8))) as? [String: Any]
    let catalog = object?["catalog"] as? [String: Any] ?? [:]
    let projects = catalog["projects"] as? [[String: Any]] ?? []
    let sessions = catalog["sessions"] as? [[String: Any]] ?? []
    func matches(_ value: Any?) -> Bool { (value as? String)?.localizedStandardContains(term) == true }
    let projectIDs = projects.compactMap { project -> String? in
      guard let id = project["id"] as? String, !id.hasSuffix(":unassigned"),
        matches(project["name"]) || matches(project["rootPath"]) else { return nil }
      return id
    }
    var projectsByID: [String: [String: Any]] = [:]
    projectsByID.reserveCapacity(projects.count)
    for project in projects {
      if let id = project["id"] as? String, projectsByID[id] == nil {
        projectsByID[id] = project
      }
    }
    var hits: [String: Any] = [:]
    for session in sessions {
      guard let id = session["id"] as? String else { continue }
      let projectID = session["projectId"] as? String ?? ""
      let project = projectsByID[projectID]
      let name = projectID.hasSuffix(":unassigned") ? String(localized: "inbox.section.chat", bundle: .lody) : project?["name"] as? String
      if [session["title"], name, session["branchName"], project?["rootPath"]].contains(where: matches) {
        hits[id] = NSNull()
      }
    }
    // ponytail: scan cached prose on the store queue; use FTS if measured search latency outgrows this scope.
    let statement = try prepare("SELECT session_id, text FROM session_prose WHERE user_id = ? AND workspace_id = ? ORDER BY rowid", [userID, workspaceID])
    defer { sqlite3_finalize(statement) }
    while true {
      let status = sqlite3_step(statement)
      if status == SQLITE_DONE { break }
      guard status == SQLITE_ROW else { throw failure() }
      let id = String(cString: sqlite3_column_text(statement, 0))
      if hits[id] != nil { continue }
      let body = String(cString: sqlite3_column_text(statement, 1))
      if let snippet = TextSearch.snippet(body, query: term) { hits[id] = snippet }
    }
    return ["projectIds": projectIDs, "sessions": hits.map { ["id": $0.key, "snippet": $0.value] }]
  }
  @discardableResult
  func writeSession(_ session: String, userId: String, workspace: String, id: String, generation expected: Int? = nil) throws -> Bool {
    let data = try JSONSerialization.data(withJSONObject: [userId, workspace, id], options: [.withoutEscapingSlashes])
    let suffix = String(decoding: data, as: UTF8.self)
    return try commit("session:" + suffix, session, generation: expected)
  }
  func startup() throws -> [String: String] {
    let started = ProcessInfo.processInfo.systemUptime
    defer {
      #if DEBUG
      NSLog("LodyLocal startup_ms=%.2f", (ProcessInfo.processInfo.systemUptime - started) * 1000)
      #endif
    }
    guard let account = try read("account"),
      let data = account.data(using: .utf8),
      let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      let user = object["user"] as? [String: Any], let id = user["id"] as? String,
      let workspaces = object["workspaces"] as? [[String: Any]] else { return [:] }
    let selection = try read("workspace:\(id)")
    let selected = selection.flatMap { $0.data(using: .utf8) }.flatMap { try? JSONSerialization.jsonObject(with: $0, options: .fragmentsAllowed) as? String }
    let workspace = (workspaces.first { $0["id"] as? String == selected } ?? workspaces.first)?["id"] as? String ?? ""
    let catalog: String
    if WorkspaceModePins.shared.mode(workspace) == .plaintext {
      // An unreadable display cache must not hide the offline account or workspace.
      catalog = (try? read("catalog:\(id):\(workspace)")) ?? "null"
    } else {
      catalog = "null"
    }
    return ["account": account, "workspace": workspace, "catalog": catalog]
  }
  func readTodaySnapshot(accountUserId: String, workspaceId: String, ownerUserId: String, date: String) throws -> Data? {
    guard !accountUserId.isEmpty, !workspaceId.isEmpty, !ownerUserId.isEmpty, !date.isEmpty else { return nil }
    let protection = Self.protection(CacheScope(userId: accountUserId, workspaceId: workspaceId))
    if case .refused = protection { return nil }
    try open()
    let statement = try prepare(
      "SELECT snapshot FROM today_docs WHERE user_id = ? AND workspace_id = ? AND owner_user_id = ? AND date = ?",
      [accountUserId, workspaceId, ownerUserId, date]
    )
    defer { sqlite3_finalize(statement) }
    let result = sqlite3_step(statement)
    if result == SQLITE_DONE { return nil }
    guard result == SQLITE_ROW else { throw failure() }
    guard let stored = Self.blob(statement, index: 0), !stored.isEmpty else { return nil }
    guard case .sealed = protection else { return stored }
    return vault.open(
      stored, name: Self.todayName(accountUserId, workspaceId, ownerUserId, date), userId: accountUserId, workspaceId: workspaceId
    )
  }

  private static func todayName(_ parts: String...) -> String {
    "today:" + parts.map { "\($0.utf8.count):\($0)" }.joined()
  }

  func writeTodaySnapshot(
    _ snapshot: Data,
    accountUserId: String,
    workspaceId: String,
    ownerUserId: String,
    date: String,
    generation expected: Int?
  ) throws {
    guard expected.map({ $0 == generation }) ?? true else { return }
    guard !accountUserId.isEmpty, !workspaceId.isEmpty, !ownerUserId.isEmpty, !date.isEmpty,
          snapshot.count <= 8 * 1024 * 1024 else { return }
    let stored: Data
    switch Self.protection(CacheScope(userId: accountUserId, workspaceId: workspaceId)) {
    case .refused: return
    case .none: stored = snapshot
    case .sealed:
      stored = try vault.seal(
        snapshot, name: Self.todayName(accountUserId, workspaceId, ownerUserId, date), userId: accountUserId, workspaceId: workspaceId
      )
    }
    try open()
    let sql = """
      INSERT INTO today_docs (user_id, workspace_id, owner_user_id, date, snapshot, updated_at)
      VALUES (?, ?, ?, ?, ?, ?)
      ON CONFLICT(user_id, workspace_id, owner_user_id, date)
      DO UPDATE SET snapshot = excluded.snapshot, updated_at = excluded.updated_at
      """
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw failure() }
    defer { sqlite3_finalize(statement) }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    for (index, value) in [accountUserId, workspaceId, ownerUserId, date].enumerated() {
      sqlite3_bind_text(statement, Int32(index + 1), value, -1, transient)
    }
    _ = stored.withUnsafeBytes { buffer in
      sqlite3_bind_blob(statement, 5, buffer.baseAddress, Int32(stored.count), transient)
    }
    sqlite3_bind_double(statement, 6, Date().timeIntervalSince1970)
    guard sqlite3_step(statement) == SQLITE_DONE else { throw failure() }
  }

  func listCachedTodayDates(accountUserId: String, workspaceId: String, ownerUserId: String) throws -> [String] {
    guard !accountUserId.isEmpty, !workspaceId.isEmpty, !ownerUserId.isEmpty else { return [] }
    switch Self.protection(CacheScope(userId: accountUserId, workspaceId: workspaceId)) {
    case .none: break
    case .refused: return []
    case .sealed: guard vault.isUnlocked(workspaceId) else { return [] }
    }
    try open()
    let statement = try prepare(
      "SELECT date FROM today_docs WHERE user_id = ? AND workspace_id = ? AND owner_user_id = ? ORDER BY date DESC",
      [accountUserId, workspaceId, ownerUserId]
    )
    defer { sqlite3_finalize(statement) }
    var dates: [String] = []
    while true {
      let status = sqlite3_step(statement)
      if status == SQLITE_DONE { break }
      guard status == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { throw failure() }
      dates.append(String(cString: text))
    }
    return dates
  }

  /// Removes every row of one workspace. Keys name it as `:user:workspace` or `["user","workspace"`.
  func removeWorkspace(userId: String, workspaceId: String) throws {
    guard !userId.isEmpty, !workspaceId.isEmpty else { return }
    let scope = [userId, workspaceId]
    generationLock.withLock {
      nextGeneration += 1
      inputGenerations[OutboxStores.key(user: userId, workspace: workspaceId)] = nextGeneration
    }
    let json = try JSONSerialization.data(withJSONObject: scope, options: [.withoutEscapingSlashes])
    try open()
    try transaction {
      try execute(
        "DELETE FROM cache WHERE instr(key || ':', ?) > 0 OR instr(key, ?) > 0",
        [":\(userId):\(workspaceId):", String(decoding: json.dropLast(), as: UTF8.self)]
      )
      try execute("DELETE FROM session_prose WHERE user_id = ? AND workspace_id = ?", scope)
      try execute("DELETE FROM today_docs WHERE user_id = ? AND workspace_id = ?", scope)
    }
    try? FileManager.default.removeItem(at: OutboxFiles.workingDirectory(database: url, scope: "\(userId):\(workspaceId)"))
    writtenDigests.removeAll()
    draftSubmissions = draftSubmissions.filter { key, _ in
      guard let scope = Self.cacheScope(key) else { return false }
      return scope.userId != userId || scope.workspaceId != workspaceId
    }
  }

  func clear() throws {
    generationLock.withLock {
      nextGeneration += 1
      currentGeneration = nextGeneration
      inputGenerations.removeAll()
    }
    try open()
    try transaction {
      try execute("DELETE FROM cache")
      try execute("DELETE FROM session_prose")
      try execute("DELETE FROM today_docs")
    }
    try? FileManager.default.removeItem(at: OutboxFiles.workingDirectory(database: url))
    writtenDigests.removeAll()
    draftSubmissions.removeAll()
    MarkdownPlainText.clearCache()
  }
}
