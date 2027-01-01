import CryptoKit
import Foundation

/// Runs on LocalStore.queue. All keys, including file parts, go through the
/// workspace vault and are covered by the normal account/workspace deletion.
struct OutboxRows {
  let scope: String
  let database: URL
  let read: (String) throws -> String?
  let exists: (String) throws -> Bool
  let put: (String, String) throws -> Void
  let remove: (String) throws -> Void
  let removePrefix: (String) throws -> Void

  var inputPrefix: String { "pending-input:\(scope):" }
  private var statePrefix: String { "pending-state:\(scope):" }
  private func parts(_ id: String) -> String { "pending-file:\(scope):\(id):" }

  /// Neither the session ID nor the input ID belongs in plaintext SQLite keys.
  private func rowID(_ key: OutboxRecord.Key) throws -> String {
    let data = try JSONEncoder().encode([key.sessionId, key.sendId])
    return Data(SHA256.hash(data: data)).base64EncodedString()
  }

  private func workingDirectory(_ id: String) -> URL {
    OutboxFiles.workingDirectory(database: database, scope: scope)
      .appendingPathComponent(id.replacingOccurrences(of: "/", with: "_"), isDirectory: true)
  }

  func retireCopies(_ key: OutboxRecord.Key) {
    guard let id = try? rowID(key) else { return }
    try? FileManager.default.removeItem(at: workingDirectory(id))
  }

  func contains(_ key: OutboxRecord.Key) throws -> Bool {
    try exists(inputPrefix + rowID(key))
  }

  private struct Body: Codable, Equatable {
    let position: Int64
    let session: [String: OutboxValue]
    let send: [String: OutboxValue]
    var files: [OutboxFiles.File] = []

    init(_ entry: OutboxEntry) {
      position = entry.position
      session = entry.record.session
      send = entry.record.send.filter { !progress.contains($0.key) }
    }
  }

  /// New input fields belong to the durable body by default. Updating a
  /// receipt never re-encodes the message, quotes or original attachments.
  private static let progress: Set<String> = [
    "phase", "reason", "reasonCode", "awaitingTranscript", "rpcAccepted", "acceptedAt",
    "steerDelivery", "steerRequestedAt", "dispatchUnconfirmed", "queueTransferVerified",
    "handoffBlocked", "guide", "route", "queue", "preserveDraft",
  ]

  static func sameInput(_ a: OutboxRecord, _ b: OutboxRecord) -> Bool {
    Body(OutboxEntry(position: 0, record: a)) == Body(OutboxEntry(position: 0, record: b)) &&
      a.isGuide == b.isGuide
  }

  private static func encode<T: Encodable>(_ value: T) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .withoutEscapingSlashes
    let data = try encoder.encode(value)
    guard data.count <= 12 * 1024 * 1024 else { throw OutboxError.inputTooLarge }
    return String(decoding: data, as: UTF8.self)
  }

  func restore(_ key: String, value: String) throws -> OutboxEntry? {
    let id = String(key.dropFirst(inputPrefix.count))
    guard let body = try? JSONDecoder().decode(Body.self, from: Data(value.utf8)),
          body.position <= Int64.max / 2 else { return nil }
    var record = OutboxRecord(session: body.session, send: body.send.filter { !Self.progress.contains($0.key) })
    guard record.hasInput, try rowID(record.key) == id else { return nil }
    if let state = try read(statePrefix + id),
       let send = try? JSONDecoder().decode([String: OutboxValue].self, from: Data(state.utf8)) {
      for (name, value) in send where Self.progress.contains(name) { record.send[name] = value }
    }
    // With no valid progress we can only inspect the original target. Never
    // infer a new send from a session shell or from the absence of a receipt.
    if record.typedPhase == nil {
      record.send["reasonCode"] = .string("missing_progress")
      record.send["preserveDraft"] = .bool(true)
      if record.steerTarget != nil { record.send["guide"] = .bool(true) }
    }
    do {
      if case .array(let attachments)? = record.send["attachments"], !attachments.isEmpty {
        try OutboxFiles.restore(&record, files: body.files, directory: workingDirectory(id)) { try read(parts(id) + $0) }
      }
    } catch {
      if record.typedPhase == .waiting { record = record.with(phase: .failed, reason: "missing_attachment") }
    }
    return OutboxEntry(position: body.position, record: record)
  }

  func apply(_ change: OutboxChange, migrating: Bool = false) throws {
    let previous = change.previous
    if let previous, try !contains(previous.record.key) {
      throw OutboxError.invalidRecord
    }
    if let previous, previous.record.key != change.next?.record.key {
      let id = try rowID(previous.record.key)
      try remove(inputPrefix + id)
      try remove(statePrefix + id)
      try removePrefix(parts(id))
    }
    guard let next = change.next else { return }
    let record = next.record
    guard record.hasInput else { throw OutboxError.invalidRecord }
    let id = try rowID(record.key)
    let input = inputPrefix + id
    let old = previous.flatMap { $0.record.key == record.key ? $0 : nil }
    // Do not overwrite an unreadable row or resurrect an input after a purge.
    if old == nil, try exists(input) { throw OutboxError.invalidRecord }
    var body = Body(next)
    let state = record.send.filter { Self.progress.contains($0.key) }
    let changed = old.map { Body($0) != body } ?? true
    let checkFiles = record.typedPhase == .waiting || record.typedPhase == .creating || record.typedPhase == .sending
    if old?.record.send["attachments"] != record.send["attachments"] {
      if old != nil { try removePrefix(parts(id)) }
      do {
        body.files = try OutboxFiles.save(record) { try put(parts(id) + $0, $1) }
      } catch OutboxError.missingAttachment where migrating {
        // An older release stored only temporary paths. Keep the text even
        // if iOS already reclaimed those files. Restore will block delivery.
        try removePrefix(parts(id))
      }
    } else if case .array(let attachments)? = record.send["attachments"], !attachments.isEmpty,
              changed || checkFiles {
      guard let saved = try read(input) else { throw OutboxError.invalidRecord }
      body.files = try JSONDecoder().decode(Body.self, from: Data(saved.utf8)).files
      if checkFiles { try OutboxFiles.verify(record, files: body.files) }
    }
    if changed { try put(input, Self.encode(body)) }
    try put(statePrefix + id, Self.encode(state))
  }

  /// Called within one transaction, including retirement of the old array.
  /// Retain unrecognized elements for recovery without retrying them on boot.
  func migrate(_ legacy: OutboxRecord.Legacy) throws {
    var invalid = legacy.invalid
    for (index, record) in legacy.records.enumerated() {
      // Reserve negative positions for old inputs, even if a failed upgrade
      // allowed a new independent input to commit before the next launch.
      let entry = OutboxEntry(position: Int64(index - legacy.records.count), record: record)
      if try exists(inputPrefix + rowID(record.key)) {
        // A downgrade may have written a second copy. Never replace newer progress.
        invalid.append(.object(["session": .object(record.session), "send": .object(record.send)]))
        continue
      }
      try apply(.init(previous: nil, next: entry), migrating: true)
    }
    if !invalid.isEmpty { try put("pending-invalid:\(scope):\(UUID())", Self.encode(invalid)) }
  }
}
