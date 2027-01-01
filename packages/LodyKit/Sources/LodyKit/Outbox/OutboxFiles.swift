import CryptoKit
import Foundation

/// The composer and native uploader work with temporary file URLs. Those
/// URLs are only a working copy. The input transaction owns the originals.
enum OutboxFiles {
  struct File: Codable, Equatable {
    let index: Int
    let size: Int
    let digest: Data
    let token: UUID
  }

  // Base64 keeps each part on LocalStore's normal sealed text path, including
  // conversion of an existing plaintext workspace. Bound each row to 1 MiB.
  private static let chunk = 768 * 1024

  // Recreated working copies are scoped to this database. Never trust a
  // message URI as a deletion target when a workspace or account is erased.
  static func workingDirectory(database: URL, scope: String? = nil) -> URL {
    func opaque(_ name: String) -> String {
      SHA256.hash(data: Data(name.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("LodyOutbox-" + opaque(database.path), isDirectory: true)
    guard let scope else { return root }
    return root.appendingPathComponent(opaque(scope), isDirectory: true)
  }

  private static func local(_ record: OutboxRecord) throws -> [(Int, URL)] {
    guard case .array(let values)? = record.send["attachments"], values.count <= 16 else {
      throw OutboxError.missingAttachment
    }
    return try values.enumerated().compactMap { index, value in
      guard let item = value.object else { throw OutboxError.missingAttachment }
      if item["queued"]?.object != nil, record.send["queueSourceId"] != nil || record.send["editRevision"] != nil { return nil }
      guard item["id"]?.string?.isEmpty == false, let uri = item["uri"]?.string, let url = URL(string: uri), url.isFileURL,
            item["name"]?.string?.isEmpty == false, item["kind"] == .string("file") || item["kind"] == .string("image") else {
        throw OutboxError.missingAttachment
      }
      return (index, url)
    }
  }

  private static func scan(_ url: URL, part: (Int, Data) throws -> Void) throws -> (Int, Data) {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path + "/"
    let source = url.resolvingSymlinksInPath()
    guard source.path.hasPrefix(root),
          let info = try? source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
          info.isRegularFile == true, let size = info.fileSize, size > 0, size <= SessionAttachments.maxAttachmentBytes,
          let input = try? FileHandle(forReadingFrom: source) else { throw OutboxError.missingAttachment }
    defer { try? input.close() }
    var digest = SHA256()
    for offset in stride(from: 0, to: size, by: chunk) {
      let length = min(chunk, size - offset)
      guard let data = try? input.read(upToCount: length), data.count == length else { throw OutboxError.missingAttachment }
      digest.update(data: data)
      try part(offset / chunk, data)
    }
    return (size, Data(digest.finalize()))
  }

  static func save(_ record: OutboxRecord, write: (String, String) throws -> Void) throws -> [File] {
    try local(record).map { index, url in
      let (size, digest) = try scan(url) { part, data in
        try write("\(index):\(part)", data.base64EncodedString())
      }
      return File(index: index, size: size, digest: digest, token: UUID())
    }
  }

  private static func matches(_ url: URL, _ file: File) -> Bool {
    guard let (size, digest) = try? scan(url, part: { _, _ in }) else { return false }
    return size == file.size && digest == file.digest
  }

  static func verify(_ record: OutboxRecord, files: [File]) throws {
    let sources = try local(record)
    guard sources.count == files.count else { throw OutboxError.missingAttachment }
    for (source, file) in zip(sources, files) {
      guard source.0 == file.index, matches(source.1, file) else { throw OutboxError.missingAttachment }
    }
  }

  static func restore(_ record: inout OutboxRecord, files: [File], directory: URL, read: (String) throws -> String?) throws {
    let sources = try local(record)
    guard case .array(var items)? = record.send["attachments"], sources.count == files.count else {
      throw OutboxError.missingAttachment
    }
    for ((index, url), file) in zip(sources, files) {
      guard index == file.index, file.size > 0, file.size <= SessionAttachments.maxAttachmentBytes,
            var item = items[index].object else { throw OutboxError.missingAttachment }
      if matches(url, file) { continue }
      // Never write through a path decoded from a stored message.
      try StorageProtection.ensureProtectedDirectory(at: directory)
      let copy = directory.appendingPathComponent(file.token.uuidString).appendingPathExtension(url.pathExtension)
      if !matches(copy, file) {
        try materialize(file, at: copy, read: read)
      }
      item["uri"] = .string(copy.absoluteString)
      items[index] = .object(item)
    }
    record.send["attachments"] = .array(items)
  }

  private static func materialize(_ file: File, at url: URL, read: (String) throws -> String?) throws {
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: temp) }
    try StorageProtection.writeProtected(Data(), to: temp, protectParentDirectory: false)
    let output = try FileHandle(forWritingTo: temp)
    defer { try? output.close() }
    var digest = SHA256()
    for offset in stride(from: 0, to: file.size, by: chunk) {
      guard let raw = try read("\(file.index):\(offset / chunk)"), let part = Data(base64Encoded: raw),
            part.count == min(chunk, file.size - offset) else { throw OutboxError.missingAttachment }
      digest.update(data: part)
      try output.write(contentsOf: part)
    }
    guard Data(digest.finalize()) == file.digest else { throw OutboxError.missingAttachment }
    if FileManager.default.fileExists(atPath: url.path) {
      _ = try FileManager.default.replaceItemAt(url, withItemAt: temp, options: .usingNewMetadataOnly)
    } else {
      try FileManager.default.moveItem(at: temp, to: url)
    }
  }
}
