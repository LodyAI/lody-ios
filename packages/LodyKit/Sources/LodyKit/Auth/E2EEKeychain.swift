import CryptoKit
import Foundation
import Security

/// Only a missing generic password is absence. All other read failures propagate.
struct DeviceKeychain {
  let service: String
  let failure: (OSStatus) -> Error

  private func query(_ account: String?) -> [String: Any] {
    var values: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrSynchronizable as String: false,
    ]
    values[kSecAttrAccount as String] = account
    return values
  }

  func read(_ account: String) throws -> (data: Data, metadata: Data?)? {
    var lookup = query(account)
    lookup[kSecReturnData as String] = true
    lookup[kSecReturnAttributes as String] = true
    lookup[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(lookup as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess else { throw failure(status) }
    guard let row = result as? [String: Any], let data = row[kSecValueData as String] as? Data else {
      throw failure(errSecDecode)
    }
    return (data, row[kSecAttrGeneric as String] as? Data)
  }

  func write(_ account: String, data: Data, metadata: Data? = nil) throws {
    let base = query(account)
    var values: [String: Any] = [kSecValueData as String: data]
    values[kSecAttrGeneric as String] = metadata
    var status = SecItemUpdate(base as CFDictionary, values as CFDictionary)
    if status == errSecItemNotFound {
      values[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
      status = SecItemAdd(base.merging(values) { _, value in value } as CFDictionary, nil)
    }
    guard status == errSecSuccess else { throw failure(status) }
  }

  func delete(_ account: String?) throws {
    let status = SecItemDelete(query(account) as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else { throw failure(status) }
  }

  func deleteMatching(_ matches: (String) -> Bool) throws {
    var lookup = query(nil)
    lookup[kSecReturnAttributes as String] = true
    lookup[kSecMatchLimit as String] = kSecMatchLimitAll
    var result: CFTypeRef?
    let status = SecItemCopyMatching(lookup as CFDictionary, &result)
    if status == errSecItemNotFound { return }
    guard status == errSecSuccess else { throw failure(status) }
    guard let rows = result as? [[String: Any]] else { throw failure(errSecDecode) }
    for row in rows {
      guard let account = row[kSecAttrAccount as String] as? String else { throw failure(errSecDecode) }
      if matches(account) { try delete(account) }
    }
  }
}

/// Device-bound Keychain custody for E2EE 0.21 key-encryption keys and sealed slots.
/// Items use `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` and are scoped by
/// `BackendEnvironment.storageSuffix` so nonproduction builds never share production keys.
final class E2EEKeychain: @unchecked Sendable {
  protocol Backend: Sendable {
    func read(service: String, account: String) throws -> Data?
    func write(service: String, account: String, data: Data) throws
    func delete(service: String, account: String) throws
    func deleteMatching(service: String, accountPrefix: String?) throws
  }

  enum CustodyError: Error, Equatable, Sendable {
    case invalidScope
    case invalidData
    case payloadTooLarge
    case randomFailure
    case keychainStatus(Int32)

    var code: String {
      switch self {
      case .invalidScope: return "e2ee_custody_invalid_scope"
      case .invalidData: return "e2ee_custody_invalid_data"
      case .payloadTooLarge: return "e2ee_custody_too_large"
      case .randomFailure: return "e2ee_custody_random_failed"
      case .keychainStatus: return "e2ee_custody_keychain_error"
      }
    }
  }

  struct SystemBackend: Backend {
    private func store(_ service: String) -> DeviceKeychain {
      DeviceKeychain(service: service, failure: CustodyError.keychainStatus)
    }

    func read(service: String, account: String) throws -> Data? {
      try store(service).read(account)?.data
    }

    func write(service: String, account: String, data: Data) throws {
      try store(service).write(account, data: data)
    }

    func delete(service: String, account: String) throws {
      try store(service).delete(account)
    }

    func deleteMatching(service: String, accountPrefix: String?) throws {
      guard let accountPrefix else { return try store(service).delete(nil) }
      try store(service).deleteMatching { $0.hasPrefix(accountPrefix) }
    }
  }

  static let shared = E2EEKeychain()
  static let maxSlotBytes = 256 * 1024
  private static let kekBytes = 32

  let service: String
  private let backend: any Backend
  private let kekLock = NSLock()
  /// Kept after the first read. The Keychain can refuse later, and an unlocked workspace must then still
  /// read and save its drafts, unsent messages and Today pages.
  private var keks: [String: Data] = [:]

  init(
    service: String = "ai.lody.mobile.e2ee" + BackendEnvironment.storageSuffix,
    backend: any Backend = SystemBackend()
  ) {
    self.service = service
    self.backend = backend
  }

  func getOrCreateKek(accountId: String) throws -> String {
    let key = try kekAccount(accountId: accountId)
    kekLock.lock()
    defer { kekLock.unlock() }
    if let existing = try readKek(key) { return existing.base64EncodedString() }
    var bytes = Data(count: Self.kekBytes)
    let status = bytes.withUnsafeMutableBytes { raw -> Int32 in
      guard let baseAddress = raw.baseAddress else { return errSecParam }
      return SecRandomCopyBytes(kSecRandomDefault, Self.kekBytes, baseAddress)
    }
    guard status == errSecSuccess else { throw CustodyError.randomFailure }
    try backend.write(service: service, account: key, data: bytes)
    keks[key] = bytes
    return bytes.base64EncodedString()
  }

  /// Never creates one, so nothing can be sealed or opened after an explicit reset removed the key.
  func existingKek(accountId: String) throws -> Data? {
    let key = try kekAccount(accountId: accountId)
    return try kekLock.withLock { try readKek(key) }
  }

  /// Call with `kekLock` held, so a read cannot bring back a key that sign-out is removing.
  private func readKek(_ key: String) throws -> Data? {
    if let known = keks[key] { return known }
    guard let stored = try backend.read(service: service, account: key), stored.count == Self.kekBytes else { return nil }
    keks[key] = stored
    return stored
  }

  /// Matches pendingCreateSlotName in e2ee-onboarding.ts for the iOS form (no explicit slug).
  static func pendingCreationSlot(name: String) -> String {
    let suffix = digest("lody-ios-pending-create-intent/v1\0\(name)\0")
    return "workspace.create.pending.v1.\(suffix)"
  }

  func readSlot(accountId: String, workspaceId: String?, slot: String) throws -> String? {
    let key = try slotAccount(accountId: accountId, workspaceId: workspaceId, slot: slot)
    guard let data = try backend.read(service: service, account: key) else { return nil }
    return data.base64EncodedString()
  }

  func writeSlot(accountId: String, workspaceId: String?, slot: String, dataBase64: String) throws {
    let key = try slotAccount(accountId: accountId, workspaceId: workspaceId, slot: slot)
    guard let data = Data(base64Encoded: dataBase64) else { throw CustodyError.invalidData }
    guard data.count <= Self.maxSlotBytes else { throw CustodyError.payloadTooLarge }
    try backend.write(service: service, account: key, data: data)
  }

  func deleteSlot(accountId: String, workspaceId: String?, slot: String) throws {
    let key = try slotAccount(accountId: accountId, workspaceId: workspaceId, slot: slot)
    try backend.delete(service: service, account: key)
  }

  func clearScope(accountId: String, workspaceId: String?) throws {
    try validateIdentifier(accountId)
    let acctHash = Self.digest(accountId)
    if let workspaceId {
      try validateIdentifier(workspaceId)
      let prefix = "slot:\(acctHash):w:\(Self.digest(workspaceId)):"
      try backend.deleteMatching(service: service, accountPrefix: prefix)
    } else {
      try backend.deleteMatching(service: service, accountPrefix: "slot:\(acctHash):")
      try kekLock.withLock {
        keks["kek:\(acctHash)"] = nil
        try backend.delete(service: service, account: "kek:\(acctHash)")
      }
    }
  }

  func clearMemoryCache() {
    kekLock.withLock { keks.removeAll() }
  }

  func clearAll() {
    kekLock.withLock {
      keks.removeAll()
      try? backend.deleteMatching(service: service, accountPrefix: nil)
    }
  }

  private func kekAccount(accountId: String) throws -> String {
    try validateIdentifier(accountId)
    return "kek:\(Self.digest(accountId))"
  }

  private func slotAccount(accountId: String, workspaceId: String?, slot: String) throws -> String {
    try validateIdentifier(accountId)
    try validateSlot(slot)
    let acctHash = Self.digest(accountId)
    if let workspaceId {
      try validateIdentifier(workspaceId)
      return "slot:\(acctHash):w:\(Self.digest(workspaceId)):\(slot)"
    }
    return "slot:\(acctHash):a:\(slot)"
  }

  private func validateIdentifier(_ value: String) throws {
    guard !value.isEmpty, value.count <= 200,
          value.allSatisfy({ $0.isASCII && !$0.isWhitespace && !$0.isNewline && $0 != ":" && $0 != "/" }) else {
      throw CustodyError.invalidScope
    }
  }

  private func validateSlot(_ value: String) throws {
    guard !value.isEmpty, value.count <= 128,
          value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == ".") }) else {
      throw CustodyError.invalidScope
    }
  }

  private static func digest(_ value: String) -> String {
    SHA256.hash(data: Data(value.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
  }
}
