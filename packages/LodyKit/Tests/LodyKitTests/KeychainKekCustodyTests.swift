import CryptoKit
import Foundation
import XCTest
@testable import LodyKit

final class MemoryKekBackend: KeychainKekCustody.Backend, @unchecked Sendable {
  private let lock = NSLock()
  var items: [String: KeychainKekCustody.StoredItem] = [:]
  var lockedBeforeFirstUnlock = false
  var deleteCallCount = 0

  func read(service: String, account: String) throws -> KeychainKekCustody.StoredItem? {
    try lock.withLock {
      if lockedBeforeFirstUnlock {
        throw KeychainKekCustody.CustodyError.lockedBeforeFirstUnlock
      }
      return items["\(service)|\(account)"]
    }
  }

  func write(service: String, account: String, item: KeychainKekCustody.StoredItem) throws {
    try lock.withLock {
      if lockedBeforeFirstUnlock {
        throw KeychainKekCustody.CustodyError.lockedBeforeFirstUnlock
      }
      items["\(service)|\(account)"] = item
    }
  }

  func delete(service: String, account: String) throws {
    try lock.withLock {
      if lockedBeforeFirstUnlock {
        throw KeychainKekCustody.CustodyError.lockedBeforeFirstUnlock
      }
      deleteCallCount += 1
      items.removeValue(forKey: "\(service)|\(account)")
    }
  }

  func deleteScopedItems(service: String, accountPrefix: String) throws {
    try lock.withLock {
      if lockedBeforeFirstUnlock {
        throw KeychainKekCustody.CustodyError.lockedBeforeFirstUnlock
      }
      let prefix = "\(service)|\(accountPrefix)"
      let matchingKeys = items.keys.filter { $0.hasPrefix(prefix) && $0.split(separator: ":").count == 3 }
      deleteCallCount += matchingKeys.count
      for key in matchingKeys {
        items.removeValue(forKey: key)
      }
    }
  }
}

@MainActor
final class KeychainKekCustodyTests: XCTestCase {
  private func makeTempDirectory() -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    addTeardownBlock {
      if FileManager.default.fileExists(atPath: dir.path) { try FileManager.default.removeItem(at: dir) }
    }
    return dir
  }

  private func hexToData(_ hex: String) throws -> Data {
    Data(try XCTUnwrap(SealedNotification.hexBytes(hex)))
  }

  func testKeychainKekCustodyMatchesClientCustodyGoldenVectors() throws {
    let dir = makeTempDirectory()

    let vectorJSON = Self.goldenClientCustodyVectorJSON
    let parsed = try JSONSerialization.jsonObject(with: Data(vectorJSON.utf8)) as! [String: Any]
    let kekHex = parsed["kekHex"] as! String
    let binding = parsed["binding"] as! [String: Any]
    let accountId = binding["accountId"] as! String
    let installationId = binding["installationId"] as! String
    let vectors = parsed["vectors"] as! [[String: Any]]

    let installURL = dir.appendingPathComponent("installation_id")
    try StorageProtection.writeProtected(Data(installationId.utf8), to: installURL)

    let backend = MemoryKekBackend()
    let custody = KeychainKekCustody(
      service: "ai.lody.test.kek-custody",
      installationIdURL: installURL,
      backend: backend
    )

    try custody.ensureKek(accountId: accountId, namespace: "test", keyId: "slot")
    let slot = try XCTUnwrap(backend.items.keys.first)
    backend.items[slot] = .init(kekData: try hexToData(kekHex), installationId: installationId)
    custody.clearMemoryCache()
    XCTAssertEqual(try custody.status(accountId: accountId, namespace: "test", keyId: "slot"), .present(installationId: installationId))
    XCTAssertEqual(try custody.ensureKek(accountId: accountId, namespace: "test", keyId: "slot"), installationId)

    for vector in vectors {
      let purpose = vector["purpose"] as! String
      let nonce = try AES.GCM.Nonce(data: try hexToData(vector["nonceHex"] as! String))
      let plaintext = try hexToData(vector["plaintextHex"] as! String)
      let aad = try hexToData(vector["aadHex"] as! String)
      let expectedBlob = try hexToData(vector["blobHex"] as! String)

      let wrapped = try custody.wrap(accountId: accountId, namespace: "test", keyId: "slot", aad: aad, plaintext: plaintext, nonce: nonce)
      XCTAssertEqual(wrapped, expectedBlob, "wrap mismatch for \(purpose)")

      let unwrapped = try custody.unwrap(accountId: accountId, namespace: "test", keyId: "slot", aad: aad, wrapped: expectedBlob)
      XCTAssertEqual(unwrapped, plaintext, "unwrap mismatch for \(purpose)")

      // Wrong AAD must fail authentication.
      XCTAssertThrowsError(try custody.unwrap(accountId: accountId, namespace: "test", keyId: "slot", aad: Data("wrong-aad".utf8), wrapped: expectedBlob))
    }

    let samplePlaintext = Data("e2ee-secret-seed".utf8)
    let sampleAad = Data("aad-v1".utf8)
    let randomWrap1 = try custody.wrap(accountId: accountId, namespace: "test", keyId: "slot", aad: sampleAad, plaintext: samplePlaintext)
    let randomWrap2 = try custody.wrap(accountId: accountId, namespace: "test", keyId: "slot", aad: sampleAad, plaintext: samplePlaintext)
    XCTAssertEqual(randomWrap1.first, 0x01)
    XCTAssertNotEqual(randomWrap1, randomWrap2)
    XCTAssertEqual(try custody.unwrap(accountId: accountId, namespace: "test", keyId: "slot", aad: sampleAad, wrapped: randomWrap1), samplePlaintext)
    XCTAssertEqual(try custody.unwrap(accountId: accountId, namespace: "test", keyId: "slot", aad: sampleAad, wrapped: randomWrap2), samplePlaintext)
  }

  func testScopedReinstallPurgesOnlyOrphansAndDoesNotRekeyCorruptOrLockedSlots() throws {
    let dir = makeTempDirectory()
    let url = dir.appendingPathComponent("installation_id")
    let backend = MemoryKekBackend()
    let custody = KeychainKekCustody(installationIdURL: url, backend: backend)
    let original = String(repeating: "b", count: 64)
    try StorageProtection.writeProtected(Data(original.utf8), to: url)
    let legacy = try seedLegacySlot(custody, backend, "legacy")
    let bridge = HostKekCustodyBridge(accountId: "one", custody: custody)
    let seed = Data(repeating: 4, count: 32)
    let old = try bridge.wrapKek(namespace: "device", keyId: "slot", plaintextKek: seed)
    try custody.ensureKek(accountId: "two", namespace: "other", keyId: "slot")
    try Data("damaged".utf8).write(to: url)
    XCTAssertThrowsError(try bridge.wrapKek(namespace: "device", keyId: "slot", plaintextKek: seed))
    try Data(String(repeating: "a", count: 64).utf8).write(to: url)
    XCTAssertThrowsError(try bridge.wrapKek(namespace: "device", keyId: "slot", plaintextKek: seed))
    try FileManager.default.removeItem(at: url)
    backend.lockedBeforeFirstUnlock = true
    XCTAssertThrowsError(try bridge.wrapKek(namespace: "device", keyId: "slot", plaintextKek: seed))
    backend.lockedBeforeFirstUnlock = false
    XCTAssertEqual(backend.deleteCallCount, 0)
    let new = try bridge.wrapKek(namespace: "device", keyId: "slot", plaintextKek: seed)
    XCTAssertNotEqual(custody.currentInstallationId(), original)
    XCTAssertEqual(backend.deleteCallCount, 2)
    XCTAssertNotNil(try backend.read(service: custody.service, account: legacy))
    XCTAssertEqual(try custody.status(accountId: "two", namespace: "other", keyId: "slot"), .missing)
    XCTAssertThrowsError(try bridge.unwrapKek(namespace: "device", keyId: "slot", wrappedKek: old))
    XCTAssertEqual(try bridge.unwrapKek(namespace: "device", keyId: "slot", wrappedKek: new), seed)
  }

  func testKeychainKekCustodyReturnsLockedBeforeFirstUnlockWithoutDeletingKey() throws {
    let dir = makeTempDirectory()

    let installURL = dir.appendingPathComponent("installation_id")
    let backend = MemoryKekBackend()
    let custody = KeychainKekCustody(
      service: "ai.lody.test.kek-custody",
      installationIdURL: installURL,
      backend: backend
    )

    let installId = try custody.ensureKek(accountId: "user-bfu", namespace: "test", keyId: "slot")
    let wrapped = try custody.wrap(accountId: "user-bfu", namespace: "test", keyId: "slot", aad: Data("aad".utf8), plaintext: Data("seed".utf8))
    custody.clearMemoryCache()

    backend.lockedBeforeFirstUnlock = true
    XCTAssertEqual(try custody.status(accountId: "user-bfu", namespace: "test", keyId: "slot"), .lockedBeforeFirstUnlock)
    XCTAssertThrowsError(try custody.ensureKek(accountId: "user-bfu", namespace: "test", keyId: "slot")) { error in
      XCTAssertEqual(error as? KeychainKekCustody.CustodyError, .lockedBeforeFirstUnlock)
    }
    XCTAssertThrowsError(try custody.wrap(accountId: "user-bfu", namespace: "test", keyId: "slot", aad: Data("aad".utf8), plaintext: Data("seed".utf8))) { error in
      XCTAssertEqual(error as? KeychainKekCustody.CustodyError, .lockedBeforeFirstUnlock)
    }
    XCTAssertThrowsError(try custody.unwrap(accountId: "user-bfu", namespace: "test", keyId: "slot", aad: Data("aad".utf8), wrapped: wrapped)) { error in
      XCTAssertEqual(error as? KeychainKekCustody.CustodyError, .lockedBeforeFirstUnlock)
    }
    XCTAssertEqual(backend.deleteCallCount, 0, "LockedBeforeFirstUnlock must never delete Keychain keys")
    XCTAssertEqual(backend.items.count, 1)

    backend.lockedBeforeFirstUnlock = false
    XCTAssertEqual(try custody.status(accountId: "user-bfu", namespace: "test", keyId: "slot"), .present(installationId: installId))
    XCTAssertEqual(try custody.unwrap(accountId: "user-bfu", namespace: "test", keyId: "slot", aad: Data("aad".utf8), wrapped: wrapped), Data("seed".utf8))
  }

  func testKeychainKekCustodyDetectsInstallationMismatchOnReinstall() throws {
    let dir = makeTempDirectory()

    let installURL = dir.appendingPathComponent("installation_id")
    let backend = MemoryKekBackend()
    let custody = KeychainKekCustody(
      service: "ai.lody.test.kek-custody",
      installationIdURL: installURL,
      backend: backend
    )

    let firstInstallId = try custody.ensureKek(accountId: "user-reinstall", namespace: "test", keyId: "slot")
    XCTAssertEqual(firstInstallId.count, 64)
    XCTAssertTrue(try StorageProtection.isExcludedFromBackup(at: installURL))

    let wrapped = try custody.wrap(accountId: "user-reinstall", namespace: "test", keyId: "slot", aad: Data("aad".utf8), plaintext: Data("seed".utf8))
    XCTAssertEqual(try custody.unwrap(accountId: "user-reinstall", namespace: "test", keyId: "slot", aad: Data("aad".utf8), wrapped: wrapped), Data("seed".utf8))

    // Simulate app uninstall + reinstall: Application Support is wiped (`installation_id` gone),
    // while Keychain still holds the old KEK.
    try FileManager.default.removeItem(at: installURL)
    custody.clearMemoryCache()

    XCTAssertEqual(try custody.status(accountId: "user-reinstall", namespace: "test", keyId: "slot"), .installationMismatch)
    XCTAssertThrowsError(try custody.wrap(accountId: "user-reinstall", namespace: "test", keyId: "slot", aad: Data("aad".utf8), plaintext: Data("seed".utf8))) { error in
      XCTAssertEqual(error as? KeychainKekCustody.CustodyError, .installationMismatch)
    }
    XCTAssertThrowsError(try custody.unwrap(accountId: "user-reinstall", namespace: "test", keyId: "slot", aad: Data("aad".utf8), wrapped: wrapped)) { error in
      XCTAssertEqual(error as? KeychainKekCustody.CustodyError, .installationMismatch)
    }

    // Explicit deleteKek resets the stale entry so a fresh KEK can be provisioned.
    try custody.deleteKek(accountId: "user-reinstall", namespace: "test", keyId: "slot")
    XCTAssertEqual(try custody.status(accountId: "user-reinstall", namespace: "test", keyId: "slot"), .missing)
    let secondInstallId = try custody.ensureKek(accountId: "user-reinstall", namespace: "test", keyId: "slot")
    XCTAssertNotEqual(secondInstallId, firstInstallId)
    XCTAssertEqual(try custody.status(accountId: "user-reinstall", namespace: "test", keyId: "slot"), .present(installationId: secondInstallId))
  }

  func testScopedCustodyKeyRotationAndMultiWorkspaceIsolation() throws {
    let dir = makeTempDirectory()

    let backend = MemoryKekBackend()
    let custody = KeychainKekCustody(
      service: "ai.lody.test.scoped-rotation",
      installationIdURL: dir.appendingPathComponent("installation_id"),
      backend: backend
    )
    let accountId = "user-shared@lody.ai"
    let bridge = HostKekCustodyBridge(accountId: accountId, custody: custody)

    let nsA = "e2ee:ws-a"
    let nsB = "e2ee@ws:b"
    let oldKeyIdA = "epoch-1:old"
    let newKeyIdA = "epoch-2:new"
    let keyIdB = "epoch-1"

    let kekAOld = Data(repeating: 0x11, count: 32)
    let kekANew = Data(repeating: 0x22, count: 32)
    let kekB = Data(repeating: 0x33, count: 32)

    let wrappedAOld = try bridge.wrapKek(namespace: nsA, keyId: oldKeyIdA, plaintextKek: kekAOld)
    let wrappedB = try bridge.wrapKek(namespace: nsB, keyId: keyIdB, plaintextKek: kekB)
    XCTAssertThrowsError(try bridge.unwrapKek(namespace: nsB, keyId: keyIdB, wrappedKek: wrappedAOld))
    XCTAssertEqual(backend.items.count, 2)
    for storageKey in backend.items.keys {
      let accountKey = storageKey.components(separatedBy: "|").last ?? ""
      XCTAssertFalse(accountKey.contains("@"), "Keychain account key must hash raw scope characters: \(accountKey)")
    }

    let wrappedANew = try bridge.wrapKek(namespace: nsA, keyId: newKeyIdA, plaintextKek: kekANew)
    XCTAssertEqual(backend.items.count, 3)
    try bridge.deleteKek(namespace: nsA, keyId: oldKeyIdA)
    XCTAssertEqual(backend.items.count, 2)

    XCTAssertThrowsError(try bridge.unwrapKek(namespace: nsA, keyId: oldKeyIdA, wrappedKek: wrappedAOld)) { error in
      XCTAssertEqual(error as? MobileClientError, .failed(code: "e2ee_custody_kek_missing", message: "e2ee_custody_kek_missing"))
    }
    XCTAssertEqual(try bridge.unwrapKek(namespace: nsA, keyId: newKeyIdA, wrappedKek: wrappedANew), kekANew)
    XCTAssertEqual(try bridge.unwrapKek(namespace: nsB, keyId: keyIdB, wrappedKek: wrappedB), kekB)

    try bridge.deleteKek(namespace: nsA, keyId: newKeyIdA)
    XCTAssertThrowsError(try bridge.unwrapKek(namespace: nsA, keyId: newKeyIdA, wrappedKek: wrappedANew))
    XCTAssertEqual(try bridge.unwrapKek(namespace: nsB, keyId: keyIdB, wrappedKek: wrappedB), kekB)

    let deleteCountBeforeLock = backend.deleteCallCount
    custody.clearMemoryCache()
    backend.lockedBeforeFirstUnlock = true
    XCTAssertThrowsError(try bridge.deleteKek(namespace: nsB, keyId: keyIdB)) { error in
      XCTAssertEqual(
        error as? MobileClientError,
        .failed(code: "e2ee_custody_locked_before_first_unlock", message: "e2ee_custody_locked_before_first_unlock")
      )
    }
    XCTAssertThrowsError(try bridge.unwrapKek(namespace: nsB, keyId: keyIdB, wrappedKek: wrappedB)) { error in
      XCTAssertEqual(
        error as? MobileClientError,
        .failed(code: "e2ee_custody_locked_before_first_unlock", message: "e2ee_custody_locked_before_first_unlock")
      )
    }
    XCTAssertEqual(backend.deleteCallCount, deleteCountBeforeLock)
    backend.lockedBeforeFirstUnlock = false
    XCTAssertEqual(try bridge.unwrapKek(namespace: nsB, keyId: keyIdB, wrappedKek: wrappedB), kekB)

    let legacy = try seedLegacySlot(custody, backend, accountId)
    let legacyAadB = Data("lody-mobile-custody/v1\0e2ee:legacy-b\0legacy-key-b".utf8)
    let box = try AES.GCM.seal(kekB, using: SymmetricKey(data: Data(repeating: 42, count: 32)), authenticating: legacyAadB)
    let legacyWrappedB = Data([1]) + (try XCTUnwrap(box.combined))
    try bridge.deleteKek(namespace: "e2ee:legacy-a", keyId: "legacy-old-a")
    XCTAssertEqual(try bridge.unwrapKek(namespace: "e2ee:legacy-b", keyId: "legacy-key-b", wrappedKek: legacyWrappedB), kekB)

    XCTAssertNotNil(try backend.read(service: custody.service, account: legacy))
  }

  func testInstallationIdPermissionDeniedMapsToLockedBeforeFirstUnlock() throws {
    let dir = makeTempDirectory()
    let installURL = dir.appendingPathComponent("installation_id")
    let backend = MemoryKekBackend()
    let custody = KeychainKekCustody(
      service: "ai.lody.test.bfu-file",
      installationIdURL: installURL,
      backend: backend
    )
    let installId = try custody.ensureKek(accountId: "user-bfu-file", namespace: "ws-1", keyId: "e2ee-dek-v1")
    let wrapped = try custody.wrap(
      accountId: "user-bfu-file", namespace: "ws-1", keyId: "e2ee-dek-v1",
      aad: Data("aad".utf8), plaintext: Data("seed".utf8)
    )
    custody.clearMemoryCache()

    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: installURL.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: installURL.path) }

    XCTAssertThrowsError(try custody.ensureKek(accountId: "user-bfu-file", namespace: "ws-1", keyId: "e2ee-dek-v1")) { error in
      XCTAssertEqual(error as? KeychainKekCustody.CustodyError, .lockedBeforeFirstUnlock)
    }
    XCTAssertEqual(try custody.status(accountId: "user-bfu-file", namespace: "ws-1", keyId: "e2ee-dek-v1"), .lockedBeforeFirstUnlock)
    XCTAssertThrowsError(try custody.wrap(
      accountId: "user-bfu-file", namespace: "ws-1", keyId: "e2ee-dek-v1",
      aad: Data("aad".utf8), plaintext: Data("seed".utf8)
    )) { error in
      XCTAssertEqual(error as? KeychainKekCustody.CustodyError, .lockedBeforeFirstUnlock)
    }
    XCTAssertThrowsError(try custody.unwrap(
      accountId: "user-bfu-file", namespace: "ws-1", keyId: "e2ee-dek-v1",
      aad: Data("aad".utf8), wrapped: wrapped
    )) { error in
      XCTAssertEqual(error as? KeychainKekCustody.CustodyError, .lockedBeforeFirstUnlock)
    }
    XCTAssertEqual(backend.deleteCallCount, 0)

    let bridge = HostKekCustodyBridge(accountId: "user-bfu-file", custody: custody)
    XCTAssertThrowsError(try bridge.wrapKek(namespace: "ws-1", keyId: "e2ee-dek-v1", plaintextKek: Data(repeating: 7, count: 32))) { error in
      XCTAssertEqual(
        error as? MobileClientError,
        .failed(code: "e2ee_custody_locked_before_first_unlock", message: "e2ee_custody_locked_before_first_unlock")
      )
    }

    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: installURL.path)
    XCTAssertEqual(try custody.status(accountId: "user-bfu-file", namespace: "ws-1", keyId: "e2ee-dek-v1"), .present(installationId: installId))
  }

  private func seedLegacySlot(_ custody: KeychainKekCustody, _ backend: MemoryKekBackend, _ id: String) throws -> String {
    let digest = SHA256.hash(data: Data(id.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    let account = "kek:\(digest)"
    try backend.write(service: custody.service, account: account,
      item: .init(kekData: Data(repeating: 42, count: 32), installationId: try XCTUnwrap(custody.currentInstallationId())))
    return account
  }

  private static let goldenClientCustodyVectorJSON = #"""
  {
    "source": "Independent minimal canonical CBOR encoder; node:crypto/OpenSSL AES-256-GCM. Public synthetic inputs only. Cross-checked by pinned @ipld/dag-cbor, WebCrypto and noble AES-GCM.",
    "version": 1,
    "domainUtf8Hex": "6c6f64792d653265652f636c69656e742d637573746f64792f763100",
    "kekHex": "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f",
    "binding": {
      "accountId": "fixture-account/用户",
      "workspaceId": "fixture-workspace",
      "genesisHex": "202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f",
      "deviceHex": "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a",
      "installationId": "404142434445464748494a4b4c4d4e4f505152535455565758595a5b5c5d5e5f"
    },
    "vectors": [
      {
        "purpose": "signature-seed",
        "nonceHex": "606162636465666768696a6b",
        "plaintextHex": "a0a1a2a3a4a5a6a7a8a9aaabacadaeafb0b1b2b3b4b5b6b7b8b9babbbcbdbebf",
        "aadHex": "88781c6c6f64792d653265652f636c69656e742d637573746f64792f7631000176666978747572652d6163636f756e742fe794a8e688b771666978747572652d776f726b73706163655820202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f5820d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a7840343034313432343334343435343634373438343934613462346334643465346635303531353235333534353535363537353835393561356235633564356535666e7369676e61747572652d73656564",
        "ciphertextHex": "4a7a39f61fe525c8d4bf5380de206fec96c43b3a30d1846e1b183ad7c04f49b7",
        "tagHex": "ab840f0ede9b62777c8e71a8aaa6ad21",
        "blobHex": "01606162636465666768696a6b4a7a39f61fe525c8d4bf5380de206fec96c43b3a30d1846e1b183ad7c04f49b7ab840f0ede9b62777c8e71a8aaa6ad21"
      },
      {
        "purpose": "transport-private-key",
        "nonceHex": "6c6d6e6f7071727374757677",
        "plaintextHex": "a1a2a3a4a5a6a7a8a9aaabacadaeafb0b1b2b3b4b5b6b7b8b9babbbcbdbebfc0",
        "aadHex": "88781c6c6f64792d653265652f636c69656e742d637573746f64792f7631000176666978747572652d6163636f756e742fe794a8e688b771666978747572652d776f726b73706163655820202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f5820d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a784034303431343234333434343534363437343834393461346234633464346534663530353135323533353435353536353735383539356135623563356435653566757472616e73706f72742d707269766174652d6b6579",
        "ciphertextHex": "784068c8e52426b3f8f71bbb8744025a32354de4c05c5f2d31fb571e2bc948f4",
        "tagHex": "824a9336db457b04f0a0221cebcb9b09",
        "blobHex": "016c6d6e6f7071727374757677784068c8e52426b3f8f71bbb8744025a32354de4c05c5f2d31fb571e2bc948f4824a9336db457b04f0a0221cebcb9b09"
      },
      {
        "purpose": "encryption-private-key",
        "nonceHex": "78797a7b7c7d7e7f80818283",
        "plaintextHex": "a2a3a4a5a6a7a8a9aaabacadaeafb0b1b2b3b4b5b6b7b8b9babbbcbdbebfc0c1",
        "aadHex": "88781c6c6f64792d653265652f636c69656e742d637573746f64792f7631000176666978747572652d6163636f756e742fe794a8e688b771666978747572652d776f726b73706163655820202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f5820d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a78403430343134323433343434353436343734383439346134623463346434653466353035313532353335343535353635373538353935613562356335643565356676656e6372797074696f6e2d707269766174652d6b6579",
        "ciphertextHex": "b3f54b7b3a815d39835be51d1bbe90e7753098dd22562b0e9996bae8271bfc8c",
        "tagHex": "7faa788a191944ccda88924604b50312",
        "blobHex": "0178797a7b7c7d7e7f80818283b3f54b7b3a815d39835be51d1bbe90e7753098dd22562b0e9996bae8271bfc8c7faa788a191944ccda88924604b50312"
      },
      {
        "purpose": "device-credential",
        "nonceHex": "8485868788898a8b8c8d8e8f",
        "plaintextHex": "a3a4a5a6a7a8a9aaabacadaeafb0b1b2b3b4b5b6b7b8b9babbbcbdbebfc0c1c2",
        "aadHex": "88781c6c6f64792d653265652f636c69656e742d637573746f64792f7631000176666978747572652d6163636f756e742fe794a8e688b771666978747572652d776f726b73706163655820202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f5820d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a784034303431343234333434343534363437343834393461346234633464346534663530353135323533353435353536353735383539356135623563356435653566716465766963652d63726564656e7469616c",
        "ciphertextHex": "497630698f70605f1ee8fa569c2b9298865ef6e9151a915c20a6f64f082c4bb8",
        "tagHex": "68285f19e502902c5308cce873b445ed",
        "blobHex": "018485868788898a8b8c8d8e8f497630698f70605f1ee8fa569c2b9298865ef6e9151a915c20a6f64f082c4bb868285f19e502902c5308cce873b445ed"
      },
      {
        "purpose": "installed-epoch-key",
        "nonceHex": "909192939495969798999a9b",
        "plaintextHex": "a4a5a6a7a8a9aaabacadaeafb0b1b2b3b4b5b6b7b8b9babbbcbdbebfc0c1c2c3",
        "aadHex": "88781c6c6f64792d653265652f636c69656e742d637573746f64792f7631000176666978747572652d6163636f756e742fe794a8e688b771666978747572652d776f726b73706163655820202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f5820d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a78403430343134323433343434353436343734383439346134623463346434653466353035313532353335343535353635373538353935613562356335643565356673696e7374616c6c65642d65706f63682d6b6579",
        "ciphertextHex": "526f539890305454e351ee8cdac85deddeac03bb9a0724b830a4fe492e732877",
        "tagHex": "19d9069fe5579dd7d889458c149368a4",
        "blobHex": "01909192939495969798999a9b526f539890305454e351ee8cdac85deddeac03bb9a0724b830a4fe492e73287719d9069fe5579dd7d889458c149368a4"
      },
      {
        "purpose": "rotation-candidate",
        "nonceHex": "9c9d9e9fa0a1a2a3a4a5a6a7",
        "plaintextHex": "a5a6a7a8a9aaabacadaeafb0b1b2b3b4b5b6b7b8b9babbbcbdbebfc0c1c2c3c4",
        "aadHex": "88781c6c6f64792d653265652f636c69656e742d637573746f64792f7631000176666978747572652d6163636f756e742fe794a8e688b771666978747572652d776f726b73706163655820202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f5820d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a78403430343134323433343434353436343734383439346134623463346434653466353035313532353335343535353635373538353935613562356335643565356672726f746174696f6e2d63616e646964617465",
        "ciphertextHex": "ab1e9fa472723b032b8bd7712787dabb2289e789cb83fb7453ce9a101adee1fd",
        "tagHex": "d91eb6e98767f3a5f83accab0ae1f901",
        "blobHex": "019c9d9e9fa0a1a2a3a4a5a6a7ab1e9fa472723b032b8bd7712787dabb2289e789cb83fb7453ce9a101adee1fdd91eb6e98767f3a5f83accab0ae1f901"
      }
    ]
  }
  """#
}
