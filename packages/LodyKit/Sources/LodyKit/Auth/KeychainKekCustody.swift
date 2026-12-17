import CryptoKit
import Foundation
import Security

/// Device-bound Keychain custody for Rust E2EE KEKs with zero raw KEK byte export.
///
/// R46/R31. Quarantine damaged pins. Only confirmed marker absence during
/// provisioning permits scoped orphan cleanup. A locked or unreadable Keychain
/// must never trigger a reset. Sign-out and deletion go through RuntimeStorageCleanup
/// to preserve rustRepoDir/e2ee.sqlite3. After an await, callers must recheck
/// account, workspace and generation before writing Keychain or WorkspaceCacheVault.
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
    func deleteScopedItems(service: String, accountPrefix: String) throws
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
    private func store(_ service: String) -> DeviceKeychain {
      DeviceKeychain(service: service) { status in
        status == errSecInteractionNotAllowed ? CustodyError.lockedBeforeFirstUnlock : CustodyError.keychainStatus(status)
      }
    }

    func read(service: String, account: String) throws -> StoredItem? {
      guard let item = try store(service).read(account) else { return nil }
      return StoredItem(kekData: item.data, installationId: item.metadata.flatMap { String(data: $0, encoding: .utf8) })
    }

    func write(service: String, account: String, item: StoredItem) throws {
      try store(service).write(account, data: item.kekData, metadata: item.installationId.map { Data($0.utf8) })
    }

    func delete(service: String, account: String) throws {
      try store(service).delete(account)
    }

    func deleteScopedItems(service: String, accountPrefix: String) throws {
      try store(service).deleteMatching { $0.hasPrefix(accountPrefix) && $0.split(separator: ":").count == 3 }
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

  /// Reports scoped custody readiness for `(accountId, namespace, keyId)` without exporting KEK bytes.
  func status(accountId: String, namespace: String, keyId: String) throws -> Status {
    let account = try keychainAccount(for: accountId, namespace: namespace, keyId: keyId)
    return try status(forAccountKey: account)
  }

  /// Ensures a device-bound KEK exists for `(accountId, namespace, keyId)` and returns the installation ID.
  @discardableResult
  func ensureKek(accountId: String, namespace: String, keyId: String) throws -> String {
    let account = try keychainAccount(for: accountId, namespace: namespace, keyId: keyId)
    return try ensureKek(forAccountKey: account)
  }

  func wrap(
    accountId: String, namespace: String, keyId: String,
    aad: Data, plaintext: Data, nonce: AES.GCM.Nonce = AES.GCM.Nonce()
  ) throws -> Data {
    let account = try keychainAccount(for: accountId, namespace: namespace, keyId: keyId)
    let key = try lock.withLock {
      guard let resolved = try resolveStoredKey(forAccountKey: account) else {
        throw CustodyError.kekMissing
      }
      return resolved
    }
    return try seal(plaintext: plaintext, using: key, aad: aad, nonce: nonce)
  }

  /// Unwraps a local v1 envelope for `(accountId, namespace, keyId)`, falling back read-only
  /// to the legacy account-level Keychain item only if the scoped item does not exist.
  func unwrap(
    accountId: String,
    namespace: String,
    keyId: String,
    aad: Data,
    wrapped: Data
  ) throws -> Data {
    let key = try resolveSymmetricKey(accountId: accountId, namespace: namespace, keyId: keyId)
    return try open(wrapped: wrapped, using: key, aad: aad)
  }

  /// Deletes only the scoped KEK for `(accountId, namespace, keyId)`, never touching the legacy
  /// account-level item or any other namespace/keyId scope.
  func deleteKek(accountId: String, namespace: String, keyId: String) throws {
    let account = try keychainAccount(for: accountId, namespace: namespace, keyId: keyId)
    try lock.withLock {
      try backend.delete(service: service, account: account)
      cachedKeys.removeValue(forKey: account)
    }
  }

  // A separate cache slot survives device-key rewraps. Never expose a KEK or
  // create a replacement for a locked or mismatched installation.
  static let cacheNamespace = "ios-workspace-cache-v2"

  func cacheKey(accountId: String, workspaceId: String, create: Bool) throws -> SymmetricKey {
    let account = try keychainAccount(for: accountId, namespace: Self.cacheNamespace, keyId: workspaceId)
    var key: SymmetricKey?
    do {
      key = try lock.withLock { try resolveStoredKey(forAccountKey: account) }
    } catch CustodyError.installationMismatch where create {
      // Provisioning below distinguishes a missing marker from a mismatch.
      key = nil
    }
    if key == nil, create {
      _ = try ensureKek(forAccountKey: account)
      key = try lock.withLock { try resolveStoredKey(forAccountKey: account) }
    }
    guard let key else { throw CustodyError.kekMissing }
    return HKDF<SHA256>.deriveKey(
      inputKeyMaterial: key, info: Data("lody-ios-local-store-v2".utf8), outputByteCount: 32
    )
  }

  /// Drops in-memory cached keys for D3 `lock()` transitions without deleting Keychain custody items.
  func clearMemoryCache() {
    lock.withLock {
      cachedKeys.removeAll()
    }
  }

  func currentInstallationId() -> String? {
    lock.withLock { try? readExistingInstallationId() }
  }

  // MARK: - Private

  private func status(forAccountKey account: String) throws -> Status {
    try lock.withLock {
      do {
        guard let item = try backend.read(service: service, account: account) else {
          return .missing
        }
        guard item.kekData.count == Self.kekByteCount,
              let fileInstallationId = try readExistingInstallationId(),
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

  private func ensureKek(forAccountKey account: String) throws -> String {
    try lock.withLock {
      let item = try backend.read(service: service, account: account)
      let installationId: String
      do {
        let data = try readInstallationIdData()
        guard let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              Self.isValidInstallationId(text) else { throw CustodyError.installationMismatch }
        if let item {
          guard item.kekData.count == Self.kekByteCount, item.installationId == text else {
            cachedKeys.removeValue(forKey: account)
            throw CustodyError.installationMismatch
          }
          cachedKeys[account] = (text, SymmetricKey(data: item.kekData))
          return text
        }
        installationId = text
      } catch CocoaError.fileReadNoSuchFile {
        // Only confirmed absence on a provisioning path permits orphan cleanup.
        // Preserve legacy account slots and never replace an unreadable marker.
        guard item == nil || account.split(separator: ":").count == 3 else {
          throw CustodyError.installationMismatch
        }
        try backend.deleteScopedItems(service: service, accountPrefix: "kek:")
        cachedKeys.removeAll()
        installationId = try createInstallationId()
      }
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

  private func seal(
    plaintext: Data,
    using key: SymmetricKey,
    aad: Data,
    nonce: AES.GCM.Nonce
  ) throws -> Data {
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

  private func open(wrapped: Data, using key: SymmetricKey, aad: Data) throws -> Data {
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

  private func resolveSymmetricKey(
    accountId: String,
    namespace: String,
    keyId: String
  ) throws -> SymmetricKey {
    let scopedAccount = try keychainAccount(for: accountId, namespace: namespace, keyId: keyId)
    let legacyAccount = try keychainAccount(for: accountId)
    return try lock.withLock {
      if let scopedKey = try resolveStoredKey(forAccountKey: scopedAccount) {
        return scopedKey
      }
      // Read-only fallback for pre-migration envelopes wrapped under the legacy account item.
      if let legacyKey = try resolveStoredKey(forAccountKey: legacyAccount) {
        return legacyKey
      }
      throw CustodyError.kekMissing
    }
  }

  private func resolveStoredKey(forAccountKey account: String) throws -> SymmetricKey? {
    if let cached = cachedKeys[account],
       let fileInstallationId = try readExistingInstallationId(),
       cached.installationId == fileInstallationId {
      return cached.key
    }
    guard let item = try backend.read(service: service, account: account) else {
      cachedKeys.removeValue(forKey: account)
      return nil
    }
    guard item.kekData.count == Self.kekByteCount,
          let fileInstallationId = try readExistingInstallationId(),
          item.installationId == fileInstallationId else {
      cachedKeys.removeValue(forKey: account)
      throw CustodyError.installationMismatch
    }
    let key = SymmetricKey(data: item.kekData)
    cachedKeys[account] = (fileInstallationId, key)
    return key
  }

  private static func isBeforeFirstUnlockFileError(_ error: Error) -> Bool {
    if let cocoa = error as? CocoaError {
      if cocoa.code == .fileReadNoPermission {
        return true
      }
      if let underlying = cocoa.userInfo[NSUnderlyingErrorKey] as? Error,
         isBeforeFirstUnlockFileError(underlying) {
        return true
      }
    }
    let nsError = error as NSError
    if nsError.domain == NSCocoaErrorDomain && nsError.code == CocoaError.fileReadNoPermission.rawValue {
      return true
    }
    if nsError.domain == NSPOSIXErrorDomain && (nsError.code == EPERM || nsError.code == EACCES) {
      return true
    }
    if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
      return isBeforeFirstUnlockFileError(underlying)
    }
    return false
  }

  private func readInstallationIdData() throws -> Data {
    do {
      return try Data(contentsOf: installationIdURL)
    } catch {
      if Self.isBeforeFirstUnlockFileError(error) {
        throw CustodyError.lockedBeforeFirstUnlock
      }
      throw error
    }
  }

  private func readExistingInstallationId() throws -> String? {
    do {
      let data = try readInstallationIdData()
      guard let text = String(data: data, encoding: .utf8)?
              .trimmingCharacters(in: .whitespacesAndNewlines),
            Self.isValidInstallationId(text) else {
        return nil
      }
      return text
    } catch CustodyError.lockedBeforeFirstUnlock {
      throw CustodyError.lockedBeforeFirstUnlock
    } catch {
      return nil
    }
  }

  private func createInstallationId() throws -> String {
    var bytes = [UInt8](repeating: 0, count: Self.installationIdByteCount)
    let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    guard status == errSecSuccess else {
      throw CustodyError.randomFailure
    }
    let hex = bytes.map { String(format: "%02x", $0) }.joined()
    try StorageProtection.writeProtected(Data(hex.utf8), to: installationIdURL)
    return hex
  }

  private func validateScopeComponent(_ value: String) throws {
    guard !value.isEmpty,
          value.utf8.count <= 512,
          !value.contains(where: \.isNewline) else {
      throw CustodyError.invalidScope
    }
  }

  private func accountDigest(for accountId: String) throws -> String {
    try validateScopeComponent(accountId)
    return SHA256.hash(data: Data(accountId.utf8))
      .prefix(16)
      .map { String(format: "%02x", $0) }
      .joined()
  }

  private func scopeDigest(namespace: String, keyId: String) throws -> String {
    try validateScopeComponent(namespace)
    try validateScopeComponent(keyId)
    let namespaceBytes = Data(namespace.utf8)
    let keyIdBytes = Data(keyId.utf8)
    var payload = Data("lody-kek-scope/v1".utf8)
    var namespaceLength = UInt32(namespaceBytes.count).bigEndian
    withUnsafeBytes(of: &namespaceLength) { payload.append(contentsOf: $0) }
    payload.append(namespaceBytes)
    var keyIdLength = UInt32(keyIdBytes.count).bigEndian
    withUnsafeBytes(of: &keyIdLength) { payload.append(contentsOf: $0) }
    payload.append(keyIdBytes)
    return SHA256.hash(data: payload)
      .map { String(format: "%02x", $0) }
      .joined()
  }

  private func keychainAccount(for accountId: String) throws -> String {
    "kek:\(try accountDigest(for: accountId))"
  }

  private func keychainAccount(for accountId: String, namespace: String, keyId: String) throws -> String {
    let acct = try accountDigest(for: accountId)
    let scope = try scopeDigest(namespace: namespace, keyId: keyId)
    return "kek:\(acct):\(scope)"
  }

  private static func isValidInstallationId(_ value: String) -> Bool {
    value.count == installationIdHexCount && value.allSatisfy { ch in
      ("0"..."9").contains(ch) || ("a"..."f").contains(ch)
    }
  }
}
