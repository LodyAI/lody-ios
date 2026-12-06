import Foundation
import LodyCore
import XCTest
@testable import LodyKit

final class E2EEFoundationTests: XCTestCase {
  private final class MemoryKeychainBackend: E2EEKeychain.Backend, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]

    func read(service: String, account: String) throws -> Data? {
      lock.withLock { storage["\(service)|\(account)"] }
    }

    func write(service: String, account: String, data: Data) throws {
      lock.withLock { storage["\(service)|\(account)"] = data }
    }

    func delete(service: String, account: String) throws {
      lock.withLock { _ = storage.removeValue(forKey: "\(service)|\(account)") }
    }

    func deleteMatching(service: String, accountPrefix: String?) throws {
      lock.withLock {
        let servicePrefix = "\(service)|"
        let fullPrefix = servicePrefix + (accountPrefix ?? "")
        for key in storage.keys where key.hasPrefix(fullPrefix) {
          storage.removeValue(forKey: key)
        }
      }
    }

    var count: Int { lock.withLock { storage.count } }
  }

  func testKeychainKekIsStableAndScopedPerAccount() throws {
    let backend = MemoryKeychainBackend()
    let keychain = E2EEKeychain(service: "ai.lody.test.e2ee", backend: backend)

    let kek1 = try keychain.getOrCreateKek(accountId: "user-a")
    let kek1Again = try keychain.getOrCreateKek(accountId: "user-a")
    let kek2 = try keychain.getOrCreateKek(accountId: "user-b")

    XCTAssertEqual(kek1, kek1Again)
    XCTAssertEqual(Data(base64Encoded: kek1)?.count, 32)
    XCTAssertNotEqual(kek1, kek2)
  }

  func testKeychainSlotsEnforceScopeIsolationAndLimits() throws {
    let backend = MemoryKeychainBackend()
    let keychain = E2EEKeychain(service: "ai.lody.test.e2ee", backend: backend)
    let payload = Data("sealed-state".utf8).base64EncodedString()

    try keychain.writeSlot(accountId: "user-a", workspaceId: "ws-1", slot: "device.state", dataBase64: payload)
    try keychain.writeSlot(accountId: "user-a", workspaceId: "ws-2", slot: "device.state", dataBase64: payload)

    XCTAssertEqual(try keychain.readSlot(accountId: "user-a", workspaceId: "ws-1", slot: "device.state"), payload)
    XCTAssertNil(try keychain.readSlot(accountId: "user-b", workspaceId: "ws-1", slot: "device.state"))

    try keychain.clearScope(accountId: "user-a", workspaceId: "ws-1")
    XCTAssertNil(try keychain.readSlot(accountId: "user-a", workspaceId: "ws-1", slot: "device.state"))
    XCTAssertEqual(try keychain.readSlot(accountId: "user-a", workspaceId: "ws-2", slot: "device.state"), payload)

    XCTAssertThrowsError(try keychain.writeSlot(accountId: "user:bad", workspaceId: nil, slot: "x", dataBase64: payload))
    XCTAssertThrowsError(try keychain.writeSlot(accountId: "user-a", workspaceId: nil, slot: "../escape", dataBase64: payload))
    let oversized = Data(repeating: 7, count: E2EEKeychain.maxSlotBytes + 1).base64EncodedString()
    XCTAssertThrowsError(try keychain.writeSlot(accountId: "user-a", workspaceId: nil, slot: "big", dataBase64: oversized))

    keychain.clearAll()
    XCTAssertEqual(backend.count, 0)
  }

  @MainActor
  func testE2EECloudAllowlistBlocksNonE2EEAndWrongKindPaths() {
    XCTAssertTrue(E2EECloud.isAllowedConvexCall(kind: "query", path: "e2eeWorkspaces:describe"))
    XCTAssertTrue(E2EECloud.isAllowedConvexCall(kind: "action", path: "e2eeWorkspaces:appendRecord"))
    XCTAssertTrue(E2EECloud.isAllowedConvexCall(kind: "mutation", path: "e2eeMembers:revoke"))
    XCTAssertTrue(E2EECloud.isAllowedConvexCall(kind: "mutation", path: "e2eeAccountPairing:publish"))
    XCTAssertTrue(E2EECloud.isAllowedConvexCall(kind: "mutation", path: "e2eeMachinePairing:complete"))
    XCTAssertTrue(E2EECloud.isAllowedConvexCall(kind: "query", path: "e2eeRecoveryVault:readEntries"))

    // Wrong Convex kind is rejected
    XCTAssertFalse(E2EECloud.isAllowedConvexCall(kind: "mutation", path: "e2eeWorkspaces:describe"))
    XCTAssertFalse(E2EECloud.isAllowedConvexCall(kind: "query", path: "e2eeWorkspaces:appendRecord"))
    // Non-E2EE or arbitrary paths are rejected
    XCTAssertFalse(E2EECloud.isAllowedConvexCall(kind: "query", path: "github:getWorkspaceRepositories"))
    XCTAssertFalse(E2EECloud.isAllowedConvexCall(kind: "action", path: "github:getAccessTokenByRepoNameForClient"))
    XCTAssertFalse(E2EECloud.isAllowedConvexCall(kind: "mutation", path: "admin:deleteEverything"))
  }

  @MainActor
  func testE2EECloudSnapshotURLValidation() {
    let digest = String(repeating: "a", count: 64)
    let manifestURL = E2EECloud.snapshotURL(
      origin: "https://backend.lody.ai",
      workspaceId: "ws_123-abc",
      stateDigest: digest,
      target: .manifest,
      chunkIndex: nil
    )
    XCTAssertEqual(manifestURL?.absoluteString, "https://backend.lody.ai/e2ee/workspaces/ws_123-abc/snapshots/\(digest)/manifest")

    let chunkURL = E2EECloud.snapshotURL(
      origin: "https://backend.lody.ai",
      workspaceId: "ws_123-abc",
      stateDigest: digest,
      target: .chunk,
      chunkIndex: 2
    )
    XCTAssertEqual(chunkURL?.absoluteString, "https://backend.lody.ai/e2ee/workspaces/ws_123-abc/snapshots/\(digest)/chunks/2")

    // Reject path traversal, bad digest, missing/negative chunk index, and non-HTTPS origins
    XCTAssertNil(E2EECloud.snapshotURL(origin: "https://backend.lody.ai", workspaceId: "../evil", stateDigest: digest, target: .manifest, chunkIndex: nil))
    XCTAssertNil(E2EECloud.snapshotURL(origin: "https://backend.lody.ai", workspaceId: "ws_1", stateDigest: "not-hex", target: .manifest, chunkIndex: nil))
    XCTAssertNil(E2EECloud.snapshotURL(origin: "https://backend.lody.ai", workspaceId: "ws_1", stateDigest: digest, target: .chunk, chunkIndex: nil))
    XCTAssertNil(E2EECloud.snapshotURL(origin: "https://backend.lody.ai", workspaceId: "ws_1", stateDigest: digest, target: .chunk, chunkIndex: -1))
    XCTAssertNil(E2EECloud.snapshotURL(origin: "http://backend.lody.ai", workspaceId: "ws_1", stateDigest: digest, target: .manifest, chunkIndex: nil))
  }
}
