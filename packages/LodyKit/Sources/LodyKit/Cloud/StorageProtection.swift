import CryptoKit
import Foundation

/// Shared file protection and backup-exclusion helpers for Lody private storage.
/// All app-private databases, Rust repo directories, and custody metadata stay inside
/// `Application Support` (never the shared App Group container) with
/// `isExcludedFromBackup = true` and `completeUntilFirstUserAuthentication`.
enum StorageProtection {
  static func appSupportRoot(fileManager: FileManager = .default) -> URL {
    fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
  }

  static func lodySupportDirectory(fileManager: FileManager = .default) -> URL {
    appSupportRoot(fileManager: fileManager)
      .appendingPathComponent("Lody\(BackendEnvironment.storageSuffix)", isDirectory: true)
  }

  static func rustRepoDirectory(fileManager: FileManager = .default) -> URL {
    lodySupportDirectory(fileManager: fileManager)
      .appendingPathComponent("rust-repo", isDirectory: true)
  }

  static func rustRepoAccountKey(for accountId: String) -> String {
    let digest = SHA256.hash(data: Data(accountId.utf8))
    return digest.map { String(format: "%02x", $0) }.joined()
  }

  static func rustRepoDirectory(
    accountId: String,
    root: URL? = nil,
    fileManager: FileManager = .default
  ) -> URL {
    let base = root ?? rustRepoDirectory(fileManager: fileManager)
    return base
      .appendingPathComponent("accounts", isDirectory: true)
      .appendingPathComponent(rustRepoAccountKey(for: accountId), isDirectory: true)
  }

  static func ensureProtectedDirectory(
    at url: URL,
    fileManager: FileManager = .default
  ) throws {
    try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
    try protectItem(at: url, fileManager: fileManager)
  }

  static func protectItem(
    at url: URL,
    fileManager: FileManager = .default
  ) throws {
    var target = url
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try target.setResourceValues(values)
    #if os(iOS)
    try fileManager.setAttributes(
      [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
      ofItemAtPath: url.path
    )
    #endif
  }

  static func writeProtected(
    _ data: Data,
    to url: URL,
    protectParentDirectory: Bool = true,
    fileManager: FileManager = .default
  ) throws {
    let parent = url.deletingLastPathComponent()
    if protectParentDirectory {
      try ensureProtectedDirectory(at: parent, fileManager: fileManager)
    } else {
      try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
    }
    #if os(iOS)
    try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    #else
    try data.write(to: url, options: .atomic)
    #endif
    try protectItem(at: url, fileManager: fileManager)
  }

  static func isExcludedFromBackup(at url: URL) throws -> Bool {
    let values = try url.resourceValues(forKeys: [.isExcludedFromBackupKey])
    return values.isExcludedFromBackup == true
  }
}
