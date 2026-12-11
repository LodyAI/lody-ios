import CryptoKit
import Foundation
import Security

/// Device-bound Keychain custody for Rust E2EE KEKs with zero raw KEK byte export.
///
/// KEKs are stored in Keychain with:
/// - `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`
/// - `kSecAttrSynchronizable = false`
/// - No per-use biometric prompt
/// - Bound to a non-backed-up 32-byte hex `installation_id` in `Application Support` so
///   app reinstalls detect residual Keychain entries (`installationMismatch`) instead of
///   silently reusing stale device identities.
final class KeychainKekCustody: @unchecked Sendable {
  static let shared = KeychainKekCustody()
  static let versionByte: UInt8 = 0x01
  static let nonceByteCount = 12
  static let tagByteCount = 16
  static let kekByteCount = 32
  static let installationIdByteCount = 32
  static let installationIdHexCount = 64

  struct StoredItem: Equatable, Sendable {
    let kekData: Data
    let installationId: String?
  }

  protocol Backend: Sendable {
    func read(service: String, account: String) throws -> StoredItem?
    func write(service: String, account: String, item: StoredItem) throws
    func delete(service: String, account: String) throws
  }

  enum Status: Equatable, Sendable {
    case present(installationId: String)
    case missing
    case installationMismatch
    case lockedBeforeFirstUnlock
  }

  enum CustodyError: Error, Equatable, Sendable {
    case invalidScope
    case invalidInput
    case kekMissing
    case installationMismatch
    case lockedBeforeFirstUnlock
    case randomFailure
    case cryptoFailure
    case keychainStatus(Int32)

    var code: String {
      switch self {
      case .invalidScope: return "e2ee_custody_invalid_scope"
      case .invalidInput: return "e2ee_custody_invalid_data"
      case .kekMissing: return "e2ee_custody_kek_missing"
      case .installationMismatch: return "e2ee_custody_installation_mismatch"
      case .lockedBeforeFirstUnlock: return "e2ee_custody_locked_before_first_unlock"
      case .randomFailure: return "e2ee_custody_random_failed"
      case .cryptoFailure: return "e2ee_custody_crypto_failed"
      case .keychainStatus: return "e2ee_custody_keychain_error"
      }
    }
  }

  struct SystemBackend: Backend {
    func read(service: String, account: String) throws -> StoredItem? {
      let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: account,
        kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        kSecReturnData as String: true,
        kSecReturnAttributes as String: true,
        kSecMatchLimit as String: kSecMatchLimitOne,
      ]
      var result: CFTypeRef?
      let status = SecItemCopyMatching(query as CFDictionary, &result)
      if status == errSecItemNotFound { return nil }
      if status == errSecInteractionNotAllowed {
        throw CustodyError.lockedBeforeFirstUnlock
      }
      guard status == errSecSuccess,
            let attrs = result as? [String: Any],
            let data = attrs[kSecValueData as String] as? Data else {
        throw CustodyError.keychainStatus(status)
      }
      let generic = attrs[kSecAttrGeneric as String] as? Data
      let installationId = generic.flatMap { String(data: $0, encoding: .utf8) }
      return StoredItem(kekData: data, installationId: installationId)
    }

    func write(service: String, account: String, item: StoredItem) throws {
      let base: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: account,
        kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
      ]
      var values: [String: Any] = [
        kSecValueData as String: item.kekData,
      ]
      if let installationId = item.installationId {
        values[kSecAttrGeneric as String] = Data(installationId.utf8)
      }
      var status = SecItemUpdate(base as CFDictionary, values as CFDictionary)
      if status == errSecItemNotFound {
        var addItem = base.merging(values) { _, value in value }
        addItem[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        addItem[kSecAttrSynchronizable as String] = kCFBooleanFalse as Any
        status = SecItemAdd(addItem as CFDictionary, nil)
      }
      if status == errSecInteractionNotAllowed {
        throw CustodyError.lockedBeforeFirstUnlock
      }
      guard status == errSecSuccess else {
        throw CustodyError.keychainStatus(status)
      }
    }

    func delete(service: String, account: String) throws {
      let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: account,
        kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
      ]
      let status = SecItemDelete(query as CFDictionary)
      if status == errSecInteractionNotAllowed {
        throw CustodyError.lockedBeforeFirstUnlock
      }
      guard status == errSecSuccess || status == errSecItemNotFound else {
        throw CustodyError.keychainStatus(status)
      }
    }
  }

  let service: String
  let installationIdURL: URL
  private let backend: any Backend
  private let lock = NSLock()
  private var cachedKeys: [String: (installationId: String, key: SymmetricKey)] = [:]

  init(
    service: String = "ai.lody.mobile.e2ee.kek-custody" + BackendEnvironment.storageSuffix,
    installationIdURL: URL = StorageProtection.lodySupportDirectory().appendingPathComponent("installation_id"),
    backend: any Backend = SystemBackend()
  ) {
    self.service = service
    self.installationIdURL = installationIdURL
    self.backend = backend
  }

  /// Reports custody readiness without exporting KEK bytes.
  func status(accountId: String) throws -> Status {
    let account = try keychainAccount(for: accountId)
    return try lock.withLock {
      do {
        guard let item = try backend.read(service: service, account: account) else {
          return .missing
        }
        guard item.kekData.count == Self.kekByteCount,
              let fileInstallationId = readExistingInstallationId(),
              item.installationId == fileInstallationId else {
          cachedKeys.removeValue(forKey: account)
          return .installationMismatch
        }
        return .present(installationId: fileInstallationId)
      } catch CustodyError.lockedBeforeFirstUnlock {
        return .lockedBeforeFirstUnlock
      }
    }
  }

  /// Ensures a device-bound KEK exists for `accountId` and returns the installation ID (never KEK bytes).
  @discardableResult
  func ensureKek(accountId: String) throws -> String {
    let account = try keychainAccount(for: accountId)
    return try lock.withLock {
      if let item = try backend.read(service: service, account: account) {
        guard item.kekData.count == Self.kekByteCount,
              let fileInstallationId = readExistingInstallationId(),
              item.installationId == fileInstallationId else {
          cachedKeys.removeValue(forKey: account)
          throw CustodyError.installationMismatch
        }
        cachedKeys[account] = (fileInstallationId, SymmetricKey(data: item.kekData))
        return fileInstallationId
      }

      let installationId = try readOrCreateInstallationId()
      var randomBytes = [UInt8](repeating: 0, count: Self.kekByteCount)
      defer {
        for index in randomBytes.indices {
          randomBytes[index] = 0
        }
      }
      let status = SecRandomCopyBytes(kSecRandomDefault, randomBytes.count, &randomBytes)
      guard status == errSecSuccess else {
        throw CustodyError.randomFailure
      }
      let kekData = Data(randomBytes)
      try backend.write(
        service: service,
        account: account,
        item: StoredItem(kekData: kekData, installationId: installationId)
      )
      cachedKeys[account] = (installationId, SymmetricKey(data: kekData))
      return installationId
    }
  }

  /// Wraps `plaintext` with the account's KEK into `0x01 || nonce[12] || ciphertext || tag[16]`.
  func wrap(accountId: String, aad: Data, plaintext: Data) throws -> Data {
    try wrap(accountId: accountId, aad: aad, plaintext: plaintext, nonce: AES.GCM.Nonce())
  }

  func wrap(accountId: String, aad: Data, plaintext: Data, nonce: AES.GCM.Nonce) throws -> Data {
    let key = try resolveSymmetricKey(accountId: accountId)
    do {
      let sealed = try AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: aad)
      var output = Data(capacity: 1 + Self.nonceByteCount + sealed.ciphertext.count + Self.tagByteCount)
      output.append(Self.versionByte)
      output.append(contentsOf: nonce)
      output.append(sealed.ciphertext)
      output.append(sealed.tag)
      return output
    } catch {
      throw CustodyError.cryptoFailure
    }
  }

  /// Unwraps a local v1 envelope `0x01 || nonce[12] || ciphertext || tag[16]`.
  func unwrap(accountId: String, aad: Data, wrapped: Data) throws -> Data {
    let minBytes = 1 + Self.nonceByteCount + Self.tagByteCount
    guard wrapped.count >= minBytes else {
      throw CustodyError.invalidInput
    }
    let start = wrapped.startIndex
    guard wrapped[start] == Self.versionByte else {
      throw CustodyError.invalidInput
    }
    let nonceStart = wrapped.index(after: start)
    let nonceEnd = wrapped.index(nonceStart, offsetBy: Self.nonceByteCount)
    let tagStart = wrapped.index(wrapped.endIndex, offsetBy: -Self.tagByteCount)
    let key = try resolveSymmetricKey(accountId: accountId)
    do {
      let nonce = try AES.GCM.Nonce(data: wrapped[nonceStart..<nonceEnd])
      let ciphertext = wrapped[nonceEnd..<tagStart]
      let tag = wrapped[tagStart..<wrapped.endIndex]
      let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
      return try AES.GCM.open(box, using: key, authenticating: aad)
    } catch let custodyError as CustodyError {
      throw custodyError
    } catch {
      throw CustodyError.cryptoFailure
    }
  }

  /// Explicitly deletes the KEK for `accountId` (e.g., device reset). Never called on logout.
  func deleteKek(accountId: String) throws {
    let account = try keychainAccount(for: accountId)
    try lock.withLock {
      cachedKeys.removeValue(forKey: account)
      try backend.delete(service: service, account: account)
    }
  }

  /// Drops in-memory cached keys for D3 `lock()` transitions without deleting Keychain custody items.
  func clearMemoryCache() {
    lock.withLock {
      cachedKeys.removeAll()
    }
  }

  func currentInstallationId() -> String? {
    lock.withLock { readExistingInstallationId() }
  }

  // MARK: - Private

  private func resolveSymmetricKey(accountId: String) throws -> SymmetricKey {
    let account = try keychainAccount(for: accountId)
    return try lock.withLock {
      if let cached = cachedKeys[account],
         let fileInstallationId = readExistingInstallationId(),
         cached.installationId == fileInstallationId {
        return cached.key
      }
      guard let item = try backend.read(service: service, account: account) else {
        cachedKeys.removeValue(forKey: account)
        throw CustodyError.kekMissing
      }
      guard item.kekData.count == Self.kekByteCount,
            let fileInstallationId = readExistingInstallationId(),
            item.installationId == fileInstallationId else {
        cachedKeys.removeValue(forKey: account)
        throw CustodyError.installationMismatch
      }
      let key = SymmetricKey(data: item.kekData)
      cachedKeys[account] = (fileInstallationId, key)
      return key
    }
  }

  private func readExistingInstallationId() -> String? {
    guard FileManager.default.fileExists(atPath: installationIdURL.path),
          let data = try? Data(contentsOf: installationIdURL),
          let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
          Self.isValidInstallationId(text) else {
      return nil
    }
    return text
  }

  private func readOrCreateInstallationId() throws -> String {
    if let existing = readExistingInstallationId() {
      return existing
    }
    var bytes = [UInt8](repeating: 0, count: Self.installationIdByteCount)
    let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    guard status == errSecSuccess else {
      throw CustodyError.randomFailure
    }
    let hex = bytes.map { String(format: "%02x", $0) }.joined()
    try StorageProtection.writeProtected(Data(hex.utf8), to: installationIdURL)
    return hex
  }

  private func keychainAccount(for accountId: String) throws -> String {
    guard !accountId.isEmpty,
          accountId.utf8.count <= 512,
          !accountId.contains(where: \.isNewline) else {
      throw CustodyError.invalidScope
    }
    let digest = SHA256.hash(data: Data(accountId.utf8))
      .prefix(16)
      .map { String(format: "%02x", $0) }
      .joined()
    return "kek:\(digest)"
  }

  private static func isValidInstallationId(_ value: String) -> Bool {
    value.count == installationIdHexCount && value.allSatisfy { ch in
      ("0"..."9").contains(ch) || ("a"..."f").contains(ch)
    }
  }
}
