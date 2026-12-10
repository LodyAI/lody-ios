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

  @MainActor
  func testTransportFailuresKeepTheirCategoryWithoutTheAddress() {
    func code(_ error: URLError.Code) -> String? {
      E2EECloud.networkCode(URLError(error, userInfo: [NSLocalizedDescriptionKey: "https://secret.example"]) as NSError)
    }
    XCTAssertEqual(code(.notConnectedToInternet), "e2ee_network_offline")
    XCTAssertEqual(code(.timedOut), "e2ee_network_timeout")
    XCTAssertEqual(code(.cannotFindHost), "e2ee_network_dns")
    XCTAssertEqual(code(.networkConnectionLost), "e2ee_network_connection_lost")
    XCTAssertEqual(code(.secureConnectionFailed), "e2ee_network_tls")
    XCTAssertEqual(code(.badServerResponse), "e2ee_network_failed")
    XCTAssertNil(E2EECloud.networkCode(ConvexCloud.failure(code: 401, message: "unauthenticated")))
  }

  @MainActor
  func testGateShowsCopyInsteadOfErrorCodes() {
    func gate(_ reason: String, refreshing: Bool = false) -> LodyEmptyConfiguration {
      E2EEGateStateView.configuration(
        for: .init(workspaceId: "ws", kind: .error, reason: reason), handlers: nil, refreshing: refreshing
      )
    }
    let offline = gate("e2ee_network_offline")
    XCTAssertEqual(offline.text, gate("e2ee_cloud_unavailable").text)
    XCTAssertNotEqual(offline.text, gate("e2ee_genesis_mismatch").text)
    for reason in ["e2ee_network_offline", "e2ee_cloud_unavailable", "e2ee_genesis_mismatch"] {
      XCTAssertFalse(gate(reason).secondaryText?.contains(reason) ?? true)
    }
    XCTAssertTrue(offline.buttonEnabled)
    XCTAssertFalse(gate("e2ee_network_offline", refreshing: true).buttonEnabled)
    XCTAssertTrue(gate("e2ee_network_offline", refreshing: true).button.showsActivityIndicator)
  }

  @MainActor
  func testRefreshRunsOneAttemptAtATime() async {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = E2EESessionStore(pins: WorkspaceModePins(file: directory.appendingPathComponent("pins.json")))
    store.minimumRefreshNanoseconds = 0
    var attempts = 0
    store.workspaceRefresher = { workspaceId in
      attempts += 1
      XCTAssertEqual(store.refreshingWorkspaceIds, [workspaceId])
      await store.refresh(workspaceId: workspaceId)
    }
    await store.refresh(workspaceId: "ws")
    XCTAssertEqual(attempts, 1)
    XCTAssertTrue(store.refreshingWorkspaceIds.isEmpty)
    await store.refresh(workspaceId: "ws")
    XCTAssertEqual(attempts, 2)
  }
}
