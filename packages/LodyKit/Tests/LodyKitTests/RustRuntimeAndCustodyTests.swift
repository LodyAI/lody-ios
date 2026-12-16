import CryptoKit
import Foundation
import LodyCore
import LodyRuntime
import Security
import UIKit
import XCTest
@testable import LodyKit

@MainActor
final class RustRuntimeAndCustodyTests: XCTestCase {
  // MARK: - Helpers

  private final class MockCustodyBackend: KeychainKekCustody.Backend, @unchecked Sendable {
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

  private final class MockBackgroundTaskManager: BackgroundTaskManaging, @unchecked Sendable {
    private let lock = NSLock()
    private var nextId = 100
    var beganNames: [String?] = []
    var endedIds: [UIBackgroundTaskIdentifier] = []
    private var handlers: [UIBackgroundTaskIdentifier: @Sendable () -> Void] = [:]

    func beginBackgroundTask(
      withName name: String?,
      expirationHandler handler: (@Sendable () -> Void)?
    ) -> UIBackgroundTaskIdentifier {
      lock.withLock {
        nextId += 1
        let id = UIBackgroundTaskIdentifier(rawValue: nextId)
        beganNames.append(name)
        if let handler {
          handlers[id] = handler
        }
        return id
      }
    }

    func endBackgroundTask(_ identifier: UIBackgroundTaskIdentifier) {
      lock.withLock {
        endedIds.append(identifier)
        handlers.removeValue(forKey: identifier)
      }
    }

    func triggerExpiration(for id: UIBackgroundTaskIdentifier) {
      let handler = lock.withLock { handlers[id] }
      handler?()
    }

    var latestId: UIBackgroundTaskIdentifier? {
      lock.withLock { handlers.keys.max(by: { $0.rawValue < $1.rawValue }) }
    }
  }

  private final class MockMobileLodyClient: MobileLodyClientProtocol, @unchecked Sendable {
    private let lock = NSLock()
    var started = false
    var active = false
    var currentStatus: MobileClientStatus = .stopped
    var suspendDrainTimeouts: [UInt64] = []
    var resumeCount = 0
    var trimMemoryCount = 0
    var executedCommands: [String] = []
    var commandActions: [String] {
      lock.withLock {
        executedCommands.compactMap { json in
          let root = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
          return (root?["command"] as? [String: Any])?["action"] as? String
        }
      }
    }
    var verifiedPlaintextWorkspaces: [String] = []
    var openedTodayPages: [(workspaceId: String, userId: String, date: String)] = []
    var todayCommands: [MobileTodayCommand] = []
    var closedTodayPages: [(workspaceId: String, userId: String, date: String)] = []
    var closedAllTodayCount = 0
    var kekBridge: (any MobileKekCustodyBridge)?
    var authBridge: (any MobileAuthBridge)?
    var passkeyBridge: (any MobilePasskeyBridge)?
    var eventListener: (any MobileEventListener)?
    var todayListener: (any MobileTodayEventListener)?
    private var calls: [(method: String, params: String)] = []
    var runtimeCalls: [(method: String, params: String)] { lock.withLock { calls } }
    var runtimeReplies: [String: String] = [:]
    var unsupportedMethods: Set<String> = []
    var jsonReplyProvider: ((String) throws -> String)?
    var providesKeys = false
    private var exports = 0

    func exportNotificationKeys(workspaceId: String, count: UInt32?) throws -> [(epoch: UInt32, key: Data)] {
      guard providesKeys else { return [] }
      guard count == 3 else { throw WorkspaceContentError.blocked }
      return lock.withLock {
        exports += 1
        return [(UInt32(exports), Data(repeating: 42, count: 32))]
      }
    }

    func e2eeAttachmentToken(workspaceId: String) throws -> String {
      "grant-" + workspaceId
    }

    func start(
      authBridge: any MobileAuthBridge,
      kekCustody: (any MobileKekCustodyBridge)?,
      passkeyBridge: (any MobilePasskeyBridge)?,
      eventListener: any MobileEventListener
    ) throws {
      lock.withLock {
        self.authBridge = authBridge
        self.kekBridge = kekCustody
        self.passkeyBridge = passkeyBridge
        self.eventListener = eventListener
        self.started = true
        self.active = true
        self.currentStatus = .ready(activeWorkspace: nil)
      }
      eventListener.onClientEvent(event: MobileClientEvent(
        seq: 1,
        timestampMs: 1000,
        kind: .status(status: .ready(activeWorkspace: nil))
      ))
    }

    func setActive(active: Bool) throws {
      lock.withLock { self.active = active }
    }

    func suspend(drainTimeoutMs: UInt64) throws {
      lock.withLock {
        suspendDrainTimeouts.append(drainTimeoutMs)
        currentStatus = .suspended
        active = false
      }
    }

    func resume() throws {
      lock.withLock {
        resumeCount += 1
        currentStatus = .ready(activeWorkspace: nil)
        active = true
      }
    }

    func trimMemory() throws {
      lock.withLock { trimMemoryCount += 1 }
    }

    func stop() throws {
      lock.withLock {
        started = false
        active = false
        currentStatus = .stopped
      }
    }

    func runtimeCall(method: String, paramsJson: String) throws -> String {
      try lock.withLock {
        calls.append((method, paramsJson))
        if unsupportedMethods.contains(method) {
          throw MobileClientError.failed(code: "unsupported_method", message: method)
        }
        return runtimeReplies[method] ?? "{}"
      }
    }

    func executeJson(commandJson: String) throws -> String {
      let customProvider = lock.withLock { () -> ((String) throws -> String)? in
        executedCommands.append(commandJson)
        return jsonReplyProvider
      }
      if let customProvider {
        return try customProvider(commandJson)
      }
      return "{\"schemaVersion\":1,\"reply\":{\"kind\":\"json\",\"schema_version\":1,\"data\":{\"ok\":true,\"status\":\"ok\"}}}"
    }

    func setTodayEventListener(listener: (any MobileTodayEventListener)?) {
      lock.withLock { todayListener = listener }
    }

    func todayListDates(workspaceId: String, userId: String) throws -> MobileTodayListDatesResult {
      MobileTodayListDatesResult(workspaceId: workspaceId, userId: userId, dates: ["2026-12-11"])
    }

    func todayOpenPage(
      workspaceId: String,
      userId: String,
      date: String,
      cachedSnapshotBase64: String?
    ) throws -> MobileTodayPageSnapshotPayload {
      _ = cachedSnapshotBase64
      lock.withLock { openedTodayPages.append((workspaceId, userId, date)) }
      return MobileTodayPageSnapshotPayload(
        workspaceId: workspaceId,
        userId: userId,
        date: date,
        visible: [],
        isEmpty: true,
        canUndo: false,
        canRedo: false,
        syncState: .live,
        revision: 1,
        focusIntent: nil,
        snapshotBase64: nil
      )
    }

    func todayClosePage(workspaceId: String, userId: String, date: String) throws {
      lock.withLock { closedTodayPages.append((workspaceId, userId, date)) }
    }

    func todayCloseAll() throws {
      lock.withLock { closedAllTodayCount += 1 }
    }

    func todayGetSubtree(
      workspaceId: String,
      userId: String,
      date: String,
      rootId: String
    ) throws -> MobileTodaySubtreePayload {
      MobileTodaySubtreePayload(
        workspaceId: workspaceId,
        userId: userId,
        date: date,
        rootId: rootId,
        exists: true,
        root: nil,
        breadcrumbs: [],
        visible: [],
        isEmpty: true,
        canUndo: false,
        canRedo: false,
        syncState: .live,
        revision: 1
      )
    }

    func todayCommand(
      workspaceId: String,
      userId: String,
      date: String,
      command: MobileTodayCommand
    ) throws -> MobileTodayCommandResult {
      let listener = lock.withLock { () -> (any MobileTodayEventListener)? in
        todayCommands.append(command)
        return todayListener
      }
      let page = MobileTodayPageSnapshotPayload(
        workspaceId: workspaceId,
        userId: userId,
        date: date,
        visible: [
          MobileTodayRow(
            id: "row-1",
            parentId: nil,
            depth: 0,
            text: "Mock row",
            mentions: [],
            collapsed: false,
            hasChildren: false,
            descendantCount: 0,
            todo: .todo
          )
        ],
        isEmpty: false,
        canUndo: true,
        canRedo: false,
        syncState: .live,
        revision: 2,
        focusIntent: nil,
        snapshotBase64: nil
      )
      listener?.onTodayEvent(event: .todayPageUpdated(payload: page))
      return MobileTodayCommandResult(changed: true, page: page, otherPage: nil)
    }

    func todayExtract(
      workspaceId: String,
      userId: String,
      date: String,
      ids: [String],
      includeAncestors: Bool
    ) throws -> MobileTodayExtractResult {
      _ = (workspaceId, userId, date, ids, includeAncestors)
      return MobileTodayExtractResult(fragmentsJson: "[]", markdown: "- Mock", markdownWithAncestors: nil)
    }

    func todayAppendSession(
      workspaceId: String,
      userId: String,
      date: String,
      sessionId: String,
      cachedSnapshotBase64: String?
    ) throws -> MobileTodayAppendSessionResult {
      _ = (workspaceId, userId, date, sessionId, cachedSnapshotBase64)
      return MobileTodayAppendSessionResult(nodeId: "sess-node-1", snapshotBase64: nil)
    }

    func openExternalDoc(workspaceId: String, docId: String) throws -> MobileOpenedDoc {
      MobileOpenedDoc(handleId: "h1", workspaceId: workspaceId, docId: docId, snapshotBytes: Data())
    }

    func applyExternalDocUpdate(handleId: String, updateBytes: Data) throws {}
    func closeExternalDoc(handleId: String) throws {}
    func status() -> MobileClientStatus { lock.withLock { currentStatus } }
    func isActive() -> Bool { lock.withLock { active } }
    func serverId() -> String { "lody-cloud" }
    func officialCloudServerId() -> String { "lody-cloud" }
    func baseDataDir() -> String { "/tmp" }
    func verifyPlaintextWorkspace(workspaceId: String) throws {
      lock.withLock { verifiedPlaintextWorkspaces.append(workspaceId) }
    }
  }

  private func hexToData(_ hex: String) throws -> Data {
    let chars = Array(hex)
    XCTAssertEqual(chars.count % 2, 0)
    var data = Data(capacity: chars.count / 2)
    var idx = 0
    while idx < chars.count {
      let byteString = String(chars[idx...(idx + 1)])
      guard let byte = UInt8(byteString, radix: 16) else {
        throw XCTSkip("Invalid hex byte \(byteString)")
      }
      data.append(byte)
      idx += 2
    }
    return data
  }

  private func makeTempDirectory() -> URL {
    FileManager.default.temporaryDirectory
      .appendingPathComponent("lody-rust-tests-\(UUID().uuidString)", isDirectory: true)
  }

  // MARK: - 1. Golden Vector & KeychainKekCustody Tests

  func testRustCacheWorksWithoutLegacyKeyAndSurvivesEngineSwitches() throws {
    let dir = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let backend = MockCustodyBackend()
    let custody = KeychainKekCustody(installationIdURL: dir.appendingPathComponent("installation_id"), backend: backend)
    let legacy = E2EEKeychain(backend: EncryptedLocalStoreTests.MemoryKeychain())
    let workspace = UUID().uuidString
    try WorkspaceModePins.shared.observe(workspace, mode: .e2ee)
    let vault = WorkspaceCacheVault(keychain: legacy)
    let store = LocalStore(url: dir.appendingPathComponent("local.sqlite"), vault: vault)
    let row = "catalog:alice:\(workspace)"
    let key: WorkspaceCacheVault.CacheKey = { try custody.cacheKey(accountId: $0, workspaceId: $1, create: $2) }
    vault.configureRust(writes: true, key: key)
    vault.setUnlocked([workspace])
    try store.write(row, "private")
    XCTAssertNil(try legacy.existingKek(accountId: "alice"))
    XCTAssertEqual(try store.read(row), "private")
    vault.setUnlocked([])
    XCTAssertNil(try store.read(row))
    vault.setUnlocked([workspace])
    let sealed = try vault.seal(Data("row".utf8), name: "a", userId: "alice", workspaceId: workspace)
    XCTAssertNil(vault.open(sealed, name: "b", userId: "alice", workspaceId: workspace))
    XCTAssertNil(vault.open(sealed, name: "a", userId: "bob", workspaceId: workspace))
    XCTAssertEqual(backend.items.count, 1)
    custody.clearMemoryCache()
    backend.lockedBeforeFirstUnlock = true
    XCTAssertThrowsError(try store.write(row, "overwrite"))
    backend.lockedBeforeFirstUnlock = false
    vault.configureRust(writes: false, key: key)
    XCTAssertEqual(try store.read(row), "private")
    _ = try legacy.getOrCreateKek(accountId: "alice")
    try store.write(row, "legacy")
    vault.configureRust(writes: true, key: key)
    XCTAssertEqual(try store.read(row), "legacy")
  }

  func testWorkspaceCleanupErasesSealedRowsCacheKeyAndNamespace() async throws {
    let dir = makeTempDirectory()
    defer { do { try FileManager.default.removeItem(at: dir) } catch { XCTFail("\(error)") } }
    let custody = KeychainKekCustody(installationIdURL: dir.appendingPathComponent("installation_id"),
                                     backend: MockCustodyBackend())
    let workspace = UUID().uuidString
    try WorkspaceModePins.shared.observe(workspace, mode: .e2ee)
    let vault = WorkspaceCacheVault(keychain: E2EEKeychain(backend: EncryptedLocalStoreTests.MemoryKeychain()))
    vault.configureRust(writes: true) { try custody.cacheKey(accountId: $0, workspaceId: $1, create: $2) }
    vault.setUnlocked([workspace])
    let store = LocalStore(url: dir.appendingPathComponent("cache.sqlite"), vault: vault)
    let row = "catalog:alice:\(workspace)"
    try store.write(row, "private")
    XCTAssertEqual(try store.read(row), "private")
    let path = dir.appendingPathComponent("repo/namespaces")
    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
    let file = path.appendingPathComponent("ns_" + workspace.utf8.map { String(format: "%02x", $0) }.joined() + ".sqlite3")
    try Data([1]).write(to: file)
    try custody.ensureKek(accountId: "alice", namespace: KeychainKekCustody.cacheNamespace, keyId: "other")
    await RuntimeStorageCleanup.removeWorkspaceStorage(accountId: "alice", workspaceId: workspace,
                                                      localStore: store, root: dir, custody: custody)
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    XCTAssertNil(try store.read(row))
    XCTAssertEqual(try custody.status(accountId: "alice", namespace: KeychainKekCustody.cacheNamespace, keyId: workspace), .missing)
    XCTAssertNoThrow(try custody.cacheKey(accountId: "alice", workspaceId: "other", create: false))
  }

  func testWorkspaceRemovalAndSignOutRetainIdentity() throws {
    let dir = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let backend = MockCustodyBackend()
    let custody = KeychainKekCustody(installationIdURL: dir.appendingPathComponent("installation_id"), backend: backend)
    let legacy = E2EEKeychain(backend: EncryptedLocalStoreTests.MemoryKeychain())
    let original = try legacy.getOrCreateKek(accountId: "alice")
    try legacy.writeSlot(accountId: "alice", workspaceId: "other", slot: "device", dataBase64: original)
    try custody.ensureKek(accountId: "alice", namespace: "other", keyId: "device")
    let namespaces = dir.appendingPathComponent("repo/namespaces")
    let identity = dir.appendingPathComponent("e2ee.sqlite3")
    try FileManager.default.createDirectory(at: namespaces, withIntermediateDirectories: true)
    try Data([42]).write(to: identity)
    let files = ["ns_7773.sqlite3", "ns_7773.sqlite3-wal", "ns_7773.sqlite3-shm", "ns_7773.search_1.sqlite3",
                 "ns_777331.sqlite3"]
    for name in files { try Data([42]).write(to: namespaces.appendingPathComponent(name)) }
    try RuntimeStorageCleanup.removeRustWorkspace("ws", root: dir)
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: namespaces.path), ["ns_777331.sqlite3"])
    try RuntimeStorageCleanup.clearSessionCaches(root: dir, legacy: legacy, custody: custody)
    XCTAssertFalse(FileManager.default.fileExists(atPath: namespaces.path))
    XCTAssertEqual(try Data(contentsOf: identity), Data([42]))
    XCTAssertEqual(try legacy.existingKek(accountId: "alice")?.base64EncodedString(), original)
    XCTAssertEqual(try legacy.readSlot(accountId: "alice", workspaceId: "other", slot: "device"), original)
    XCTAssertEqual(backend.deleteCallCount, 0)
    guard case .present = try custody.status(accountId: "alice", namespace: "other", keyId: "device") else {
      return XCTFail("Lost device identity")
    }
  }

  func testKeychainKekCustodyMatchesClientCustodyGoldenVectors() throws {
    let dir = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    let vectorJSON = Self.goldenClientCustodyVectorJSON
    let parsed = try JSONSerialization.jsonObject(with: Data(vectorJSON.utf8)) as! [String: Any]
    let kekHex = parsed["kekHex"] as! String
    let binding = parsed["binding"] as! [String: Any]
    let accountId = binding["accountId"] as! String
    let installationId = binding["installationId"] as! String
    let vectors = parsed["vectors"] as! [[String: Any]]

    let installURL = dir.appendingPathComponent("installation_id")
    try StorageProtection.writeProtected(Data(installationId.utf8), to: installURL)

    let backend = MockCustodyBackend()
    let custody = KeychainKekCustody(
      service: "ai.lody.test.kek-custody",
      installationIdURL: installURL,
      backend: backend
    )

    // Seed Keychain backend with the vector's KEK bound to `installationId`.
    let digest = SHA256.hash(data: Data(accountId.utf8))
      .prefix(16)
      .map { String(format: "%02x", $0) }
      .joined()
    try backend.write(
      service: custody.service,
      account: "kek:\(digest)",
      item: .init(kekData: try hexToData(kekHex), installationId: installationId)
    )

    XCTAssertEqual(try custody.status(accountId: accountId), .present(installationId: installationId))
    XCTAssertEqual(try custody.ensureKek(accountId: accountId), installationId)

    for vector in vectors {
      let purpose = vector["purpose"] as! String
      let nonce = try AES.GCM.Nonce(data: try hexToData(vector["nonceHex"] as! String))
      let plaintext = try hexToData(vector["plaintextHex"] as! String)
      let aad = try hexToData(vector["aadHex"] as! String)
      let expectedBlob = try hexToData(vector["blobHex"] as! String)

      let wrapped = try custody.wrap(accountId: accountId, aad: aad, plaintext: plaintext, nonce: nonce)
      XCTAssertEqual(wrapped, expectedBlob, "wrap mismatch for \(purpose)")

      let unwrapped = try custody.unwrap(accountId: accountId, aad: aad, wrapped: expectedBlob)
      XCTAssertEqual(unwrapped, plaintext, "unwrap mismatch for \(purpose)")

      // Wrong AAD must fail authentication.
      XCTAssertThrowsError(try custody.unwrap(accountId: accountId, aad: Data("wrong-aad".utf8), wrapped: expectedBlob))
    }

    // Random-nonce wrap/unwrap round-trip produces distinct blobs with v1 0x01 header.
    let samplePlaintext = Data("e2ee-secret-seed".utf8)
    let sampleAad = Data("aad-v1".utf8)
    let randomWrap1 = try custody.wrap(accountId: accountId, aad: sampleAad, plaintext: samplePlaintext)
    let randomWrap2 = try custody.wrap(accountId: accountId, aad: sampleAad, plaintext: samplePlaintext)
    XCTAssertEqual(randomWrap1.first, 0x01)
    XCTAssertNotEqual(randomWrap1, randomWrap2)
    XCTAssertEqual(try custody.unwrap(accountId: accountId, aad: sampleAad, wrapped: randomWrap1), samplePlaintext)
    XCTAssertEqual(try custody.unwrap(accountId: accountId, aad: sampleAad, wrapped: randomWrap2), samplePlaintext)
  }

  func testScopedReinstallPurgesOnlyOrphansAndDoesNotRekeyCorruptOrLockedSlots() throws {
    let dir = makeTempDirectory()
    defer { do { try FileManager.default.removeItem(at: dir) } catch { XCTFail("\(error)") } }
    let url = dir.appendingPathComponent("installation_id")
    let backend = MockCustodyBackend()
    let custody = KeychainKekCustody(installationIdURL: url, backend: backend)
    let original = try custody.ensureKek(accountId: "legacy")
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
    XCTAssertEqual(try custody.status(accountId: "legacy"), .installationMismatch)
    XCTAssertEqual(try custody.status(accountId: "two", namespace: "other", keyId: "slot"), .missing)
    XCTAssertThrowsError(try bridge.unwrapKek(namespace: "device", keyId: "slot", wrappedKek: old))
    XCTAssertEqual(try bridge.unwrapKek(namespace: "device", keyId: "slot", wrappedKek: new), seed)
  }

  func testKeychainKekCustodyDetectsInstallationMismatchOnReinstall() throws {
    let dir = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    let installURL = dir.appendingPathComponent("installation_id")
    let backend = MockCustodyBackend()
    let custody = KeychainKekCustody(
      service: "ai.lody.test.kek-custody",
      installationIdURL: installURL,
      backend: backend
    )

    let firstInstallId = try custody.ensureKek(accountId: "user-reinstall")
    XCTAssertEqual(firstInstallId.count, 64)
    XCTAssertTrue(try StorageProtection.isExcludedFromBackup(at: installURL))

    let wrapped = try custody.wrap(accountId: "user-reinstall", aad: Data("aad".utf8), plaintext: Data("seed".utf8))
    XCTAssertEqual(try custody.unwrap(accountId: "user-reinstall", aad: Data("aad".utf8), wrapped: wrapped), Data("seed".utf8))

    // Simulate app uninstall + reinstall: Application Support is wiped (`installation_id` gone),
    // while Keychain still holds the old KEK.
    try FileManager.default.removeItem(at: installURL)
    custody.clearMemoryCache()

    XCTAssertEqual(try custody.status(accountId: "user-reinstall"), .installationMismatch)
    XCTAssertThrowsError(try custody.ensureKek(accountId: "user-reinstall")) { error in
      XCTAssertEqual(error as? KeychainKekCustody.CustodyError, .installationMismatch)
    }
    XCTAssertThrowsError(try custody.wrap(accountId: "user-reinstall", aad: Data("aad".utf8), plaintext: Data("seed".utf8))) { error in
      XCTAssertEqual(error as? KeychainKekCustody.CustodyError, .installationMismatch)
    }
    XCTAssertThrowsError(try custody.unwrap(accountId: "user-reinstall", aad: Data("aad".utf8), wrapped: wrapped)) { error in
      XCTAssertEqual(error as? KeychainKekCustody.CustodyError, .installationMismatch)
    }

    // Explicit deleteKek resets the stale entry so a fresh KEK can be provisioned.
    try custody.deleteKek(accountId: "user-reinstall")
    XCTAssertEqual(try custody.status(accountId: "user-reinstall"), .missing)
    let secondInstallId = try custody.ensureKek(accountId: "user-reinstall")
    XCTAssertNotEqual(secondInstallId, firstInstallId)
    XCTAssertEqual(try custody.status(accountId: "user-reinstall"), .present(installationId: secondInstallId))
  }

  func testKeychainKekCustodyReturnsLockedBeforeFirstUnlockWithoutDeletingKey() throws {
    let dir = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    let installURL = dir.appendingPathComponent("installation_id")
    let backend = MockCustodyBackend()
    let custody = KeychainKekCustody(
      service: "ai.lody.test.kek-custody",
      installationIdURL: installURL,
      backend: backend
    )

    let installId = try custody.ensureKek(accountId: "user-bfu")
    let wrapped = try custody.wrap(accountId: "user-bfu", aad: Data("aad".utf8), plaintext: Data("seed".utf8))
    custody.clearMemoryCache()

    backend.lockedBeforeFirstUnlock = true
    XCTAssertEqual(try custody.status(accountId: "user-bfu"), .lockedBeforeFirstUnlock)
    XCTAssertThrowsError(try custody.ensureKek(accountId: "user-bfu")) { error in
      XCTAssertEqual(error as? KeychainKekCustody.CustodyError, .lockedBeforeFirstUnlock)
    }
    XCTAssertThrowsError(try custody.wrap(accountId: "user-bfu", aad: Data("aad".utf8), plaintext: Data("seed".utf8))) { error in
      XCTAssertEqual(error as? KeychainKekCustody.CustodyError, .lockedBeforeFirstUnlock)
    }
    XCTAssertThrowsError(try custody.unwrap(accountId: "user-bfu", aad: Data("aad".utf8), wrapped: wrapped)) { error in
      XCTAssertEqual(error as? KeychainKekCustody.CustodyError, .lockedBeforeFirstUnlock)
    }
    XCTAssertEqual(backend.deleteCallCount, 0, "LockedBeforeFirstUnlock must never delete Keychain keys")
    XCTAssertEqual(backend.items.count, 1)

    // Once device unlocks, the preserved key works again.
    backend.lockedBeforeFirstUnlock = false
    XCTAssertEqual(try custody.status(accountId: "user-bfu"), .present(installationId: installId))
    XCTAssertEqual(try custody.unwrap(accountId: "user-bfu", aad: Data("aad".utf8), wrapped: wrapped), Data("seed".utf8))
  }

  // MARK: - 2. E2EEPasskey 18.4+ Gate Tests

  func testPasskeyPRFGateRequiresIOS184AndRejectsEarlierVersions() async {
    XCTAssertFalse(E2EEPasskey.supportsPRF(osVersion: .init(majorVersion: 17, minorVersion: 5, patchVersion: 0)))
    XCTAssertFalse(E2EEPasskey.supportsPRF(osVersion: .init(majorVersion: 18, minorVersion: 0, patchVersion: 0)))
    XCTAssertFalse(E2EEPasskey.supportsPRF(osVersion: .init(majorVersion: 18, minorVersion: 3, patchVersion: 2)))
    XCTAssertTrue(E2EEPasskey.supportsPRF(osVersion: .init(majorVersion: 18, minorVersion: 4, patchVersion: 0)))
    XCTAssertTrue(E2EEPasskey.supportsPRF(osVersion: .init(majorVersion: 18, minorVersion: 5, patchVersion: 0)))
    XCTAssertTrue(E2EEPasskey.supportsPRF(osVersion: .init(majorVersion: 26, minorVersion: 0, patchVersion: 0)))

    let passkeyPre184 = E2EEPasskey(prfSupportedOverride: { false })
    let availableResult = await passkeyPre184.execute(.available(.init()))
    XCTAssertEqual(availableResult.ok, true)
    XCTAssertEqual(availableResult.available, false)

    let prfBase64 = Data("lody-e2ee/vault-v1/prf-input\0".utf8).base64EncodedString()
    let registerResult = await passkeyPre184.execute(.register(.init(
      rpId: E2EEPasskey.allowedRpId,
      userHandleBase64: Data("uid".utf8).base64EncodedString(),
      userName: "user@lody.ai",
      prfInputBase64: prfBase64,
      excludeCredentialIds: []
    )))
    XCTAssertEqual(registerResult.ok, false)
    XCTAssertEqual(registerResult.errorCode, "e2ee_recovery_prf-unavailable")

    let authResult = await passkeyPre184.execute(.authenticate(.init(
      rpId: E2EEPasskey.allowedRpId,
      prfInputBase64: prfBase64,
      allowCredentialIds: []
    )))
    XCTAssertEqual(authResult.ok, false)
    XCTAssertEqual(authResult.errorCode, "e2ee_recovery_prf-unavailable")
  }

  private func waitForBridge(_ condition: @MainActor () -> Bool,
                             file: StaticString = #filePath, line: UInt = #line) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    while !condition() && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(5))
    }
    XCTAssertTrue(condition(), file: file, line: line)
  }

  private func startCatalogRuntime(in dir: URL, client: MockMobileLodyClient) throws -> DataRuntime {
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    try pins.observe("ws", mode: .plaintext)
    let runtime = DataRuntime(
      localStore: LocalStore(url: dir.appendingPathComponent("catalog.sqlite")),
      preferredBackend: .rust, rustClientFactory: { _ in client }, modePins: pins
    )
    runtime.start(workspace: "ws", owner: "owner", userId: "user")
    let listener = try XCTUnwrap(client.eventListener)
    listener.onClientEvent(event: .init(seq: 2, timestampMs: 0, kind: .catalog(event:
      .workspaceAttached(workspaceId: "ws", securityMode: .plaintext))))
    listener.onClientEvent(event: .init(seq: 3, timestampMs: 0, kind: .status(status: .ready(activeWorkspace: "ws"))))
    return runtime
  }

  private func sendRuntimeEvent(_ listener: any MobileEventListener, seq: UInt64,
                                method: String, payload: some Encodable, workspace: String = "ws") throws {
    let json = String(decoding: try JSONEncoder().encode(payload), as: UTF8.self)
    let event = """
    {"v":\(RuntimeContract.version),"gen":1,"kind":"event","workspaceId":"\(workspace)","method":"\(method)","payload":\(json)}
    """
    listener.onClientEvent(event: .init(seq: seq, timestampMs: 0, kind: .runtime(eventJson: event)))
  }

  func testRustRuntimeEventsCommitCatalogOnlyOnSyncedAndRecoverGaps() async throws {
    let dir = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let client = MockMobileLodyClient()
    let runtime = try startCatalogRuntime(in: dir, client: client)
    defer { runtime.stop() }
    let listener = try XCTUnwrap(client.eventListener)
    var catalogs: [SessionCatalog] = []
    var machines: [RuntimeContract.MachinePresence] = []
    runtime.onCatalogUpdate = { owner, state, update in
      guard let update else { return }
      XCTAssertEqual(owner, "owner")
      XCTAssertEqual(state, "live")
      catalogs.append(update.catalog)
    }
    runtime.onMachinePresence = { owner, presence in
      XCTAssertEqual(owner, "owner")
      if let presence { machines.append(presence) }
    }
    try await waitForBridge { client.runtimeCalls.count == 1 }
    let rows: [(RuntimeContract.CatalogDeltaEventTable, String)] = [
      (.projects, #"{"id":"p","name":"Project"}"#),
      (.sessions, #"{"id":"s","title":"Session","projectId":"p","machineId":"m"}"#),
      (.metadata, #"{"machineIds":["m"]}"#),
    ]
    for (index, row) in rows.enumerated() {
      let frame = RuntimeContract.CatalogDeltaEvent(
        revision: 1, baseRevision: 0, index: index, total: rows.count,
        table: row.0, runs: [.insert(.init(rows: [row.1]))])
      try sendRuntimeEvent(listener, seq: UInt64(4 + index), method: "catalogDelta", payload: frame)
    }
    let presence = RuntimeContract.MachinePresence(state: .live, onlineMachineIds: ["m"])
    try sendRuntimeEvent(listener, seq: 7, method: "machinePresence", payload: presence)
    try await waitForBridge { machines == [presence] }
    XCTAssertTrue(catalogs.isEmpty)
    try sendRuntimeEvent(listener, seq: 8, method: "synced", payload: RuntimeContract.SyncedEvent(revision: 1, streams: 1))
    try await waitForBridge { catalogs.count == 1 }
    XCTAssertEqual(catalogs, [SessionCatalog(
      projects: [.init(id: "p", name: "Project")],
      sessions: [.init(id: "s", title: "Session", projectId: "p", machineId: "m")], machineIds: ["m"])])
    XCTAssertEqual(runtime.phase, "live")
    try sendRuntimeEvent(listener, seq: 9, method: "syncError",
                         payload: RuntimeContract.SyncErrorEvent(reason: .networkOrAuth, stream: "metadata"))
    try await waitForBridge { runtime.phase == "offline" }
    XCTAssertEqual(runtime.status()["state"] as? String, "offline")

    // A missing revision needs a fresh baseline, even without a WebView channel.
    try sendRuntimeEvent(listener, seq: 10, method: "synced", payload: RuntimeContract.SyncedEvent(revision: 3, streams: 1))
    try await waitForBridge { client.runtimeCalls.count == 2 }
    XCTAssertEqual(client.runtimeCalls.map(\.method), ["requestCatalog", "requestCatalog"])
    XCTAssertEqual(runtime.phase, "syncing")
    XCTAssertEqual(catalogs.count, 1)
    XCTAssertNil(runtime.channel)
  }

  func testNewWorkspaceStateCannotUnlockCurrentCatalogOrChangeItsScope() async throws {
    let dir = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let client = MockMobileLodyClient()
    let runtime = try startCatalogRuntime(in: dir, client: client)
    defer { runtime.stop() }
    let backend = try XCTUnwrap(runtime.activeBackend as? RustRuntimeBackend)
    let listener = try XCTUnwrap(client.eventListener)
    try await waitForBridge { client.runtimeCalls.count == 1 }
    let event = RuntimeContract.E2eeStateEvent(workspaceId: "new", state: .unlocked)
    try sendRuntimeEvent(listener, seq: 4, method: "e2eeStateChanged", payload: event, workspace: "new")
    try sendRuntimeEvent(listener, seq: 5, method: "e2eeStateChanged", payload: event, workspace: "ws")
    try await waitForBridge { backend.errorCount == 1 }
    XCTAssertEqual(backend.lastErrorCode, "runtime_scope_mismatch")
    XCTAssertEqual(backend.workspace, "ws")
    XCTAssertFalse(E2EESessionStore.shared.isUnlocked("new"))
  }

  func testRustRuntimeReportsMalformedEventsAndRejectsOtherWorkspaces() async throws {
    let dir = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let client = MockMobileLodyClient()
    let runtime = try startCatalogRuntime(in: dir, client: client)
    defer { runtime.stop() }
    let backend = try XCTUnwrap(runtime.activeBackend as? RustRuntimeBackend)
    let listener = try XCTUnwrap(client.eventListener)
    try await waitForBridge { client.runtimeCalls.count == 1 }
    XCTAssertEqual(backend.errorCount, 0)
    listener.onClientEvent(event: .init(seq: 4, timestampMs: 0, kind: .runtime(eventJson: "{")))
    try await waitForBridge { backend.errorCount == 1 }
    XCTAssertEqual(backend.lastErrorOperation, "runtime_event")
    XCTAssertEqual(backend.lastErrorCode, "invalid_runtime_event")
    runtime.onMachinePresence = { _, _ in XCTFail("Foreign workspace presence") }
    try sendRuntimeEvent(listener, seq: 5, method: "machinePresence",
                         payload: RuntimeContract.MachinePresence(state: .live, onlineMachineIds: ["foreign"]),
                         workspace: "other")
    try await waitForBridge { backend.errorCount == 2 }
    XCTAssertEqual(backend.lastErrorCode, "runtime_scope_mismatch")
  }

  func testRustRuntimeCatalogCallsUseRawParamsAndPreserveUnsupportedMethod() async throws {
    let before = DataRuntimeDiagnostics.webViewInstantiationCount
    let dir = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let client = MockMobileLodyClient()
    client.unsupportedMethods = ["requestCatalog", "markSessionUnread"]
    let runtime = try startCatalogRuntime(in: dir, client: client)
    defer { runtime.stop() }
    let backend = try XCTUnwrap(runtime.activeBackend as? RustRuntimeBackend)
    try await waitForBridge { backend.lastErrorOperation == "request_catalog" }
    XCTAssertEqual(backend.lastErrorCode, "unsupported_method")
    XCTAssertEqual(runtime.phase, "live")
    let listener = try XCTUnwrap(client.eventListener)
    listener.onClientEvent(event: .init(seq: 4, timestampMs: 0, kind: .status(status: .ready(activeWorkspace: nil))))
    _ = try await runtime.workspaceCall(RuntimeContract.Calls.RenameSession.self) { ws, _ in
      .init(workspaceId: ws, sessionId: "s", title: "New title")
    }
    _ = try await runtime.workspaceCall(RuntimeContract.Calls.ArchiveSession.self) { ws, _ in
      .init(workspaceId: ws, sessionId: "s", archived: true)
    }
    _ = try await runtime.workspaceCall(RuntimeContract.Calls.PinSession.self) { ws, _ in
      .init(workspaceId: ws, sessionId: "s", pinned: true)
    }
    do {
      _ = try await runtime.perform(RuntimeContract.Calls.MarkSessionUnread.self, .init(workspaceId: "ws", sessionId: "s"))
      XCTFail("Expected unsupported_method")
    } catch {
      XCTAssertEqual((error as NSError).userInfo[DataRuntime.failureCodeKey] as? String, "unsupported_method")
    }
    let calls = client.runtimeCalls
    XCTAssertEqual(calls.map(\.method), ["requestCatalog", "renameSession", "archiveSession", "pinSession", "markSessionUnread"])
    let params = try calls.map { try JSONDecoder().decode(RuntimeContract.JSONValue.self, from: Data($0.params.utf8)) }
    let target: [String: RuntimeContract.JSONValue] = ["workspaceId": .string("ws"), "sessionId": .string("s")]
    XCTAssertEqual(params, [
      .object([:]), .object(target.merging(["title": .string("New title")]) { _, new in new }),
      .object(target.merging(["archived": .bool(true)]) { _, new in new }),
      .object(target.merging(["pinned": .bool(true)]) { _, new in new }), .object(target),
    ])
    XCTAssertNil(runtime.channel)
    XCTAssertNil(runtime.webView)
    XCTAssertEqual(DataRuntimeDiagnostics.webViewInstantiationCount, before)
    if DataRuntimeDiagnostics.webViewForbidden {
      XCTAssertEqual(DataRuntimeDiagnostics.webViewInstantiationCount, 0)
    }
  }

  func testRustSessionEventsReachLiveFeedAndRestoreHistoryWithoutWebView() async throws {
    let before = DataRuntimeDiagnostics.webViewInstantiationCount
    let dir = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let client = MockMobileLodyClient()
    let runtime = try startCatalogRuntime(in: dir, client: client)
    let previous = DataRuntime.current
    DataRuntime.current = runtime
    defer { DataRuntime.current = previous; runtime.stop() }
    let listener = try XCTUnwrap(client.eventListener)
    try await waitForBridge { client.runtimeCalls.count == 1 }

    var updates: [SessionRuntimeEvent] = []
    let cancel = SessionFeedService.live.watch("s") { event in
      if event.sessionId == "s" { updates.append(event) }
    }
    defer { cancel() }
    try await waitForBridge { client.runtimeCalls.last?.method == "openSession" }
    let transcript = """
    {"v":1,"revision":7,"status":"idle","entries":[
      {"id":"u","role":"user","text":"Hello"},
      {"id":"a","role":"assistant","userTurnId":"u","finished":true,"items":[{"type":"text","text":"Hi"}]}
    ]}
    """
    try sendRuntimeEvent(listener, seq: 4, method: "sessionSubscriptions",
      payload: RuntimeContract.SessionSubscriptionsEvent(ids: ["s", "other"], reserved: ["other"]))
    try sendRuntimeEvent(listener, seq: 5, method: "session",
      payload: RuntimeContract.SessionEvent(sessionId: "s", session: transcript, synced: true,
        historyStart: 8, historyAnchorId: "u"))
    let preview = #"{"v":1,"revision":4,"entries":[]}"#
    try sendRuntimeEvent(listener, seq: 6, method: "sessionCache",
      payload: RuntimeContract.SessionCacheEvent(sessionId: "other", session: preview, synced: true))
    try await waitForBridge {
      runtime.cachedPreviewJSON(userId: "user", workspaceId: "ws", sessionId: "other") == preview
    }
    XCTAssertEqual(runtime.reservedSessions, ["other"])
    let snapshot = try XCTUnwrap(runtime.sessionSnapshot)
    XCTAssertEqual(snapshot.generation, runtime.generation)
    XCTAssertEqual(snapshot.json, transcript)
    let facts = try XCTUnwrap(SessionEnvelope.prepare(snapshot.json)).transcript
    XCTAssertEqual(facts.entryIds, ["u", "a"])
    XCTAssertEqual(facts.replied, ["u"])
    XCTAssertEqual(updates.map(\.session), [transcript])
    XCTAssertEqual(updates.first?.generation, runtime.generation)
    runtime.reconnectSession("s")
    try await waitForBridge { client.runtimeCalls.count == 3 }
    let open = try XCTUnwrap(client.runtimeCalls.last)
    XCTAssertEqual(open.method, "openSession")
    let reopened = try JSONDecoder().decode(RuntimeContract.OpenSessionParams.self, from: Data(open.params.utf8))
    XCTAssertEqual(reopened, .init(sessionId: "s", historyStart: 8, historyAnchorId: "u"))

    runtime.start(workspace: "ws", owner: "owner", userId: "user")
    let next = try XCTUnwrap(client.eventListener)
    next.onClientEvent(event: .init(seq: 2, timestampMs: 0, kind: .catalog(event:
      .workspaceAttached(workspaceId: "ws", securityMode: .plaintext))))
    next.onClientEvent(event: .init(seq: 3, timestampMs: 0, kind: .status(status: .ready(activeWorkspace: "ws"))))
    try await waitForBridge { client.runtimeCalls.contains { $0.method == "restoreSessions" } }
    let restore = try XCTUnwrap(client.runtimeCalls.first { $0.method == "restoreSessions" })
    let restored = try JSONDecoder().decode(RuntimeContract.RestoreSessionsParams.self, from: Data(restore.params.utf8))
    XCTAssertEqual(restored, .init(ids: ["s", "other"], current: "s", reserved: ["other"], historyStart: 8, historyAnchorId: "u"))
    XCTAssertNil(runtime.channel)
    XCTAssertNil(runtime.webView)
    XCTAssertEqual(DataRuntimeDiagnostics.webViewInstantiationCount, before)
  }

  func testRustSessionCallsUseContractMethodsAndRawParamsWithoutWebView() async throws {
    let before = DataRuntimeDiagnostics.webViewInstantiationCount
    let dir = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let client = MockMobileLodyClient()
    client.runtimeReplies = [
      "sendTurn": #"{"state":"queued","id":"turn"}"#,
      "controlTurn": #"{"state":"stopped"}"#,
      "respondPermission": #"{"state":"accepted"}"#,
      "checkTurnQuota": #"{"state":"not_sent","reason":"free_session_turn_limit_reached"}"#,
      "createSession": #"{"state":"rejected","reason":"machine_not_ready"}"#,
    ]
    let runtime = try startCatalogRuntime(in: dir, client: client)
    defer { runtime.stop() }
    try await waitForBridge { client.runtimeCalls.count == 1 }
    runtime.openSession("s")
    try await waitForBridge { client.runtimeCalls.last?.method == "openSession" }
    try await runtime.ensureSession("s")
    XCTAssertEqual(runtime.externalReserveCounts["s"], 1)
    runtime.loadOlderSession("s")
    try await waitForBridge { client.runtimeCalls.last?.method == "loadOlderSession" }
    let send: String = try await withCheckedThrowingContinuation {
      runtime.sendTurn(#"{"sessionId":"s","id":"turn","machineId":"m","text":"Hello","modelId":null}"#, sink: .continuation($0))
    }
    XCTAssertEqual(DataRuntime.scope(send)?["state"] as? String, "queued")
    let control: String = try await withCheckedThrowingContinuation {
      runtime.controlTurn(#"{"sessionId":"s","machineId":"m","turnId":"turn","action":"stop"}"#, sink: .continuation($0))
    }
    XCTAssertEqual(DataRuntime.scope(control)?["state"] as? String, "stopped")
    let permission = RuntimeContract.RespondPermissionParams(
      sessionId: "s", entryId: "e", itemId: "i", requestId: "r", optionId: "allow")
    let response = try await runtime.perform(RuntimeContract.Calls.RespondPermission.self, permission)
    XCTAssertEqual(response.state, .accepted)
    let quota: String = try await withCheckedThrowingContinuation {
      runtime.sendTurn(#"{"sessionId":"s","machineId":"m","text":"File","attachments":[{"id":"file"}]}"#, sink: .continuation($0))
    }
    XCTAssertEqual(DataRuntime.scope(quota)?["reason"] as? String, "free_session_turn_limit_reached")
    let creation: String = try await withCheckedThrowingContinuation {
      runtime.createSession(#"{"workspaceId":"ws","sessionId":"new","machineId":"m","userId":"user","title":"New","agentConfigId":"cfg"}"#, sink: .continuation($0))
    }
    XCTAssertEqual(DataRuntime.scope(creation)?["reason"] as? String, "machine_not_ready")
    runtime.closeSession("s")
    try await waitForBridge { client.runtimeCalls.last?.method == "closeSession" }
    let calls = client.runtimeCalls
    XCTAssertEqual(calls.map(\.method), ["requestCatalog", "openSession", "ensureSession", "loadOlderSession",
      "sendTurn", "controlTurn", "respondPermission", "checkTurnQuota", "createSession", "closeSession"])
    func params(_ method: String) throws -> Data {
      Data(try XCTUnwrap(calls.first { $0.method == method }).params.utf8)
    }
    let decoder = JSONDecoder()
    for method in ["openSession", "ensureSession", "loadOlderSession"] {
      XCTAssertEqual(try decoder.decode([String: String].self, from: params(method)), ["sessionId": "s"])
    }
    XCTAssertEqual(try decoder.decode([String: String].self, from: params("closeSession")), [:])
    let sent = try decoder.decode(RuntimeContract.SendTurnParams.self, from: params("sendTurn"))
    XCTAssertEqual(sent.sessionId, "s")
    XCTAssertEqual(sent.id, "turn")
    XCTAssertEqual(sent.text, "Hello")
    XCTAssertEqual(sent.modelId, .init(value: nil))
    XCTAssertEqual(try decoder.decode(RuntimeContract.ControlTurnParams.self, from: params("controlTurn")),
      .init(action: .stop, sessionId: "s", machineId: "m", turnId: "turn"))
    XCTAssertEqual(try decoder.decode(RuntimeContract.RespondPermissionParams.self, from: params("respondPermission")), permission)
    XCTAssertFalse(client.executedCommands.contains { $0.contains(#""domain":"session""#) })
    runtime.openSession("first")
    runtime.closeSession("first")
    runtime.openSession("second")
    try await waitForBridge { client.runtimeCalls.count == calls.count + 3 }
    XCTAssertEqual(client.runtimeCalls.suffix(3).map(\.method), ["openSession", "closeSession", "openSession"])
    XCTAssertNil(runtime.webView)
    XCTAssertNil(runtime.channel)
    XCTAssertEqual(DataRuntimeDiagnostics.webViewInstantiationCount, before)
    if DataRuntimeDiagnostics.webViewForbidden { XCTAssertEqual(before, 0) }
  }

  func testWebViewCallsKeepHandshakeDeadlineAndErrorMapping() async throws {
    let dir = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    try pins.observe("ws", mode: .plaintext)
    let runtime = DataRuntime(localStore: LocalStore(url: dir.appendingPathComponent("legacy.sqlite")),
      preferredBackend: .webview, modePins: pins)
    runtime.workspace = "ws"
    runtime.health.acknowledged(at: 1)
    var timeouts: [Double] = []
    runtime.channel = RuntimeChannel(generation: 1, post: { _ in }, schedule: { seconds, expire in
      timeouts.append(seconds)
      expire()
    })
    XCTAssertFalse(runtime.sessionCallsReady)
    runtime.contractReady = true
    XCTAssertTrue(runtime.sessionCallsReady)
    do {
      _ = try await runtime.perform(RuntimeContract.Calls.Schedules.self, .init(workspaceId: "ws"), timeout: 7)
      XCTFail("Expected channel timeout")
    } catch {
      XCTAssertEqual((error as NSError).userInfo[DataRuntime.failureCodeKey] as? String, "send_timeout")
      XCTAssertEqual((error as NSError).userInfo[DataRuntime.runtimeCodeKey] as? String, "timeout")
    }
    runtime.workspace = nil
    do {
      _ = try await runtime.performE2EE(RuntimeContract.Calls.E2eeStatus.self, .init(workspaceId: "ws"))
      XCTFail("Expected pairing timeout without an active workspace")
    } catch {
      XCTAssertEqual((error as NSError).userInfo[DataRuntime.failureCodeKey] as? String, "timeout")
    }
    XCTAssertEqual(timeouts, [7, 30])
    runtime.channel = nil
    XCTAssertFalse(runtime.sessionCallsReady)
  }

  func testRustContentAndWorkspaceCallsReachNativeClientWithoutWebView() async throws {
    let before = DataRuntimeDiagnostics.webViewInstantiationCount
    let dir = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let client = MockMobileLodyClient()
    client.runtimeReplies = [
      "readFile": #"{"status":"ok","path":"doc","kind":"text","text":"body","bytes":4}"#,
      "readFileChunk": #"{"status":"ok","path":"doc","revision":"rev","sizeBytes":4,"offset":0,"data":"Ym9keQ=="}"#,
      "fileDiff": #"{"status":"unavailable","path":"doc","base":"current","reason":"missing"}"#,
      "creationOptions": #"{"sessionId":"new","agents":[],"capabilities":[]}"#,
      "machineSettings": #"{"machines":[],"presenceState":"live"}"#,
      "projectSettings": #"{"outcome":"worktree","shell":"bash","setup":{},"cleanup":{}}"#,
      "remoteSettings": #"{"settings":[]}"#,
      "schedules": #"{"items":[],"deviceTimeZone":"UTC","machineTimeZones":{},"ownedMachineIds":[]}"#,
      "sessionLiveStatus": #"{"sessionId":"s","state":"idle","source":"presence"}"#,
      "promptShortcuts": #"{"action":"list","entries":[]}"#,
      "mentionCatalog": #"{"items":[],"truncated":false,"incomplete":false}"#,
    ]
    let runtime = try startCatalogRuntime(in: dir, client: client)
    let previous = DataRuntime.current
    DataRuntime.current = runtime
    defer {
      runtime.closeSession("s")
      runtime.stop()
      DataRuntime.current = previous
    }
    try await waitForBridge { client.runtimeCalls.count == 1 }
    runtime.openSession("s")
    try await waitForBridge { client.runtimeCalls.last?.method == "openSession" }

    let content = try await runtime.readFile(#"{"sessionId":"s","path":"doc"}"#)
    XCTAssertNotNil(DataRuntime.scope(content)?["handle"])
    XCTAssertNil(DataRuntime.scope(content)?["text"])
    let chunk = try await runtime.readFileChunk(sessionId: "s", path: "doc", offset: 0)
    XCTAssertEqual(chunk, .ok(.init(path: "doc", revision: "rev", sizeBytes: 4, offset: 0, data: "Ym9keQ==")))
    let diff = try await runtime.perform(RuntimeContract.Calls.FileDiff.self, .init(sessionId: "s", path: "doc"))
    XCTAssertEqual(diff, .unavailable(.init(base: .current, path: "doc", reason: "missing")))
    let options: String = try await withCheckedThrowingContinuation {
      runtime.creationOptions(#"{"workspaceId":"ws"}"#, sink: .continuation($0))
    }
    XCTAssertEqual(DataRuntime.scope(options)?["sessionId"] as? String, "new")
    let machines = try await runtime.workspaceCall(RuntimeContract.Calls.MachineSettings.self) {
      .list(.init(workspaceId: $0, userId: $1))
    }
    XCTAssertEqual(machines.presenceState, .live)
    _ = try await runtime.workspaceCall(RuntimeContract.Calls.ProjectSettings.self) {
      .getWorktree(.init(workspaceId: $0, userId: $1, machineId: "m", localProjectId: "p"))
    }
    _ = try await DataRuntime.settingsCall(RuntimeContract.Calls.RemoteSettings.self,
      ["workspaceId": "ws", "kind": "machine"], as: RuntimeContract.RemoteSettingsResult.self)
    let schedules = try await runtime.workspaceCall(RuntimeContract.Calls.Schedules.self) { ws, _ in .init(workspaceId: ws) }
    XCTAssertEqual(schedules.deviceTimeZone, "UTC")
    let status = try await runtime.workspaceCall(RuntimeContract.Calls.SessionLiveStatus.self) { ws, _ in
      .init(workspaceId: ws, sessionId: "s")
    }
    XCTAssertEqual(status.state, .idle)
    _ = try await runtime.workspaceCall(RuntimeContract.Calls.PromptShortcuts.self) {
      .list(.init(workspaceId: $0, userId: $1))
    }
    _ = try await runtime.workspaceCall(RuntimeContract.Calls.MentionCatalog.self) {
      .init(workspaceId: $0, userId: $1, category: .file, sessionId: "s")
    }
    let dates = try await runtime.todayListDates(userId: "user")
    XCTAssertEqual(dates.dates, ["2026-12-11"])
    let calls = client.runtimeCalls
    XCTAssertEqual(calls.map(\.method), ["requestCatalog", "openSession", "readFile", "readFileChunk", "fileDiff",
      "creationOptions", "machineSettings", "projectSettings", "remoteSettings", "schedules", "sessionLiveStatus",
      "promptShortcuts", "mentionCatalog"])
    for call in calls where ["machineSettings", "projectSettings", "remoteSettings", "promptShortcuts", "mentionCatalog"].contains(call.method) {
      XCTAssertEqual(DataRuntime.scope(call.params)?["workspaceId"] as? String, "ws")
      XCTAssertEqual(DataRuntime.scope(call.params)?["userId"] as? String, "user")
    }
    XCTAssertNil(runtime.channel)
    XCTAssertNil(runtime.webView)
    XCTAssertEqual(DataRuntimeDiagnostics.webViewInstantiationCount, before)
    if DataRuntimeDiagnostics.webViewForbidden { XCTAssertEqual(before, 0) }
  }

  func testRustSessionErrorsPreserveCodeAndRollBackReserve() async throws {
    let dir = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let client = MockMobileLodyClient()
    client.unsupportedMethods = ["ensureSession", "sendTurn", "controlTurn", "respondPermission", "itemDetail", "sessionLiveStatus"]
    let runtime = try startCatalogRuntime(in: dir, client: client)
    defer { runtime.stop() }
    try await waitForBridge { client.runtimeCalls.count == 1 }
    runtime.openSession("s")
    try await waitForBridge { client.runtimeCalls.last?.method == "openSession" }
    do {
      try await runtime.ensureSession("s")
      XCTFail("Expected ensure failure")
    } catch let failure as RuntimeFailure {
      XCTAssertEqual(failure.code, "unsupported_method")
    }
    XCTAssertNil(runtime.externalReserveCounts["s"])
    func expectUnsupported(_ method: String, _ work: @MainActor () async throws -> Void) async {
      do {
        try await work()
        XCTFail("Expected unsupported_method for \(method)")
      } catch {
        XCTAssertEqual((error as NSError).userInfo[DataRuntime.failureCodeKey] as? String, "unsupported_method")
      }
      XCTAssertEqual(client.runtimeCalls.last?.method, method)
    }
    await expectUnsupported("sendTurn") {
      let _: String = try await withCheckedThrowingContinuation {
        runtime.sendTurn(#"{"sessionId":"s","machineId":"m","text":"Hello"}"#, sink: .continuation($0))
      }
    }
    await expectUnsupported("controlTurn") {
      let _: String = try await withCheckedThrowingContinuation {
        runtime.controlTurn(#"{"sessionId":"s","machineId":"m","turnId":"t","action":"stop"}"#, sink: .continuation($0))
      }
    }
    await expectUnsupported("respondPermission") {
      _ = try await runtime.perform(RuntimeContract.Calls.RespondPermission.self,
        .init(sessionId: "s", entryId: "e", itemId: "i", requestId: "r", optionId: "allow"))
    }
    await expectUnsupported("itemDetail") {
      _ = try await runtime.perform(RuntimeContract.Calls.ItemDetail.self, .init(sessionId: "s", entryId: "e", itemId: "i"))
    }
    await expectUnsupported("sessionLiveStatus") {
      _ = try await runtime.perform(RuntimeContract.Calls.SessionLiveStatus.self, .init(workspaceId: "ws", sessionId: "s"))
    }
    XCTAssertNil(runtime.channel)
    XCTAssertNil(runtime.webView)
  }

  func testRustRuntimeRejectsAttachmentWithMismatchedSecurityMode() async throws {
    let dir = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let client = MockMobileLodyClient()
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    try pins.observe("ws", mode: .e2ee, genesis: String(repeating: "a", count: 64))
    let runtime = DataRuntime(
      localStore: LocalStore(url: dir.appendingPathComponent("catalog.sqlite")),
      preferredBackend: .rust, rustClientFactory: { _ in client }, modePins: pins
    )
    runtime.start(workspace: "ws", owner: "owner", userId: "user")
    defer { runtime.stop() }
    let backend = try XCTUnwrap(runtime.activeBackend as? RustRuntimeBackend)
    let listener = try XCTUnwrap(client.eventListener)
    listener.onClientEvent(event: .init(seq: 2, timestampMs: 0, kind: .catalog(event:
      .workspaceAttached(workspaceId: "ws", securityMode: .plaintext))))
    listener.onClientEvent(event: .init(seq: 3, timestampMs: 0, kind: .status(status: .ready(activeWorkspace: "ws"))))
    try sendRuntimeEvent(listener, seq: 4, method: "machinePresence",
                         payload: RuntimeContract.MachinePresence(state: .live, onlineMachineIds: ["m"]))
    try await waitForBridge { backend.errorCount == 2 }
    XCTAssertEqual(backend.lastErrorCode, "runtime_scope_mismatch")
    XCTAssertEqual(runtime.phase, "failed")
    XCTAssertTrue(client.runtimeCalls.isEmpty)
  }

  func testRustStartupPinsBeforeActivationAndNeverBuildsWebView() async throws {
    let before = DataRuntimeDiagnostics.webViewInstantiationCount
    let dir = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    try pins.observe("plain", mode: .plaintext)
    let mock = MockMobileLodyClient()
    var configs: [MobileClientConfig] = []
    let backend = RustRuntimeBackend(
      rustRepoURL: dir.appendingPathComponent("repo"), modePins: pins,
      clientFactory: { configs.append($0); return mock }
    )
    let runtime = DataRuntime(localStore: LocalStore(url: dir.appendingPathComponent("test.sqlite")),
                              backend: backend, modePins: pins)
    defer { runtime.stop() }
    runtime.start(workspace: "plain", owner: "one", userId: "user")
    let config = try XCTUnwrap(configs.first)
    XCTAssertEqual(config.controlApiUrl, BackendEnvironment.convex)
    XCTAssertEqual(config.authIssuerUrl, BackendEnvironment.site)
    XCTAssertEqual(config.streamsSyncUrl, BackendEnvironment.worker)
    XCTAssertEqual(config.userId, "user")
    XCTAssertNil(config.initialWorkspaceId)
    XCTAssertEqual(config.instanceId, UserDefaults.standard.string(forKey: "lody.push.installation.v1"))
    XCTAssertNotNil(UUID(uuidString: config.instanceId))
    XCTAssertNil(MobileClientConfig(serverId: "", baseDataDir: dir.path, streamsSyncUrl: " ").streamsSyncUrl)
    XCTAssertEqual(mock.verifiedPlaintextWorkspaces, ["plain"])
    let stale = try XCTUnwrap(mock.eventListener)
    let hash = String(repeating: "b", count: 64)
    runtime.start(workspace: "plain", owner: "two", userId: "user", genesisHash: hash)
    XCTAssertEqual(configs.last?.instanceId, config.instanceId)
    XCTAssertEqual(pins.genesisHash("plain"), hash)
    XCTAssertEqual(mock.verifiedPlaintextWorkspaces, ["plain"])
    let command = try XCTUnwrap(mock.executedCommands.first)
    let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(command.utf8)) as? [String: Any])
    let pin = try XCTUnwrap(root["command"] as? [String: Any])
    XCTAssertEqual(pin["action"] as? String, "pin_security_mode")
    XCTAssertEqual(pin["payload"] as? [String: String], ["mode": "encrypted", "genesis_hash": hash])
    stale.onClientEvent(event: .init(seq: 2, timestampMs: 0, kind: .status(status: .ready(activeWorkspace: "plain"))))
    await Task.yield()
    XCTAssertEqual(backend.phase, "syncing")
    runtime.recover("debug_process_loss")
    let listener = try XCTUnwrap(mock.eventListener)
    listener.onClientEvent(event: .init(seq: 2, timestampMs: 0, kind: .catalog(event:
      .workspaceAttached(workspaceId: "plain", securityMode: .encrypted(genesisHash: hash)))))
    listener.onClientEvent(event: .init(seq: 3, timestampMs: 0, kind: .status(status: .ready(activeWorkspace: "plain"))))
    let readyDeadline = ContinuousClock.now + .seconds(2)
    while backend.phase != "live", ContinuousClock.now < readyDeadline { await Task.yield() }
    XCTAssertEqual(backend.phase, "live")
    listener.onClientEvent(event: .init(seq: 4, timestampMs: 0, kind: .status(status: .degraded(reason: "token_expired"))))
    let degradedDeadline = ContinuousClock.now + .seconds(2)
    while backend.phase != "offline", ContinuousClock.now < degradedDeadline { await Task.yield() }
    XCTAssertEqual(backend.phase, "offline")
    XCTAssertEqual(backend.lastErrorCode, "token_expired")
    XCTAssertEqual(runtime.backendKind, .rust)
    XCTAssertEqual(DataRuntimeDiagnostics.webViewInstantiationCount, before)
  }

  func testViewerAndGuestKeepSyncAndScopedAttachmentRefresh() async throws {
    let dir = makeTempDirectory()
    defer { do { try FileManager.default.removeItem(at: dir) } catch { XCTFail("\(error)") } }
    for role in ["viewer", "guest"] {
      let id = UUID().uuidString
      let hash = String(repeating: "d", count: 64)
      let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
      try pins.observe(id, mode: .e2ee, genesis: hash)
      WorkspaceMembers.learn(["u": .init(id: "u", name: "", image: nil, role: role)], userId: "u", workspaceId: id)
      XCTAssertEqual(WorkspaceMembers.readOnly(userId: "u", workspaceId: id), true)
      let client = MockMobileLodyClient()
      let runtime = DataRuntime(localStore: LocalStore(url: dir.appendingPathComponent("local.sqlite")),
        preferredBackend: .rust, rustClientFactory: { config in
          XCTAssertFalse(config.readOnlyOffline)
          return client
        }, modePins: pins)
      defer { runtime.stop(); E2EESessionStore.shared.clearWorkspace(id) }
      runtime.start(workspace: id, owner: "owner", userId: "u")
      let listener = try XCTUnwrap(client.eventListener)
      try sendRuntimeEvent(listener, seq: 2, method: "e2eeStateChanged",
        payload: RuntimeContract.E2eeStateEvent(workspaceId: id, state: .unlocked, genesisHash: hash), workspace: id)
      try await waitForBridge { E2EESessionStore.shared.isUnlocked(id) && client.commandActions.contains("set_active") }
      let token = await E2EESessionStore.shared.resolveAttachmentToken(for: id, forceRefresh: true)
      XCTAssertEqual(token, "grant-" + id)
      let wrong = await runtime.refreshE2EEAttachmentToken(for: "other")
      XCTAssertNil(wrong)
      let expiry = Date().addingTimeInterval(600)
      runtime.cachedE2EEAttachmentToken = (id, "cached", expiry)
      E2EESessionStore.shared.setAttachmentToken(workspaceId: id, token: "cached", expiresAt: expiry)
      XCTAssertEqual(E2EESessionStore.shared.attachmentToken(for: id), "cached")
      runtime.lockE2EE(.workspace(WorkspaceId(id), .userExplicitLock))
      XCTAssertNil(runtime.cachedE2EEAttachmentToken)
      XCTAssertNil(E2EESessionStore.shared.attachmentToken(for: id))
      let locked = await runtime.refreshE2EEAttachmentToken(for: id)
      XCTAssertNil(locked)
    }
  }

  func testLedgerOfflineStillAttachesAndForegroundRetriesOnlyLedger() async throws {
    let dir = makeTempDirectory()
    defer { do { try FileManager.default.removeItem(at: dir) } catch { XCTFail("\(error)") } }
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    let hash = String(repeating: "e", count: 64)
    try pins.observe("ws", mode: .e2ee, genesis: hash)
    let client = MockMobileLodyClient()
    client.jsonReplyProvider = { json in
      if json.contains("sync_ledger") { throw MobileClientError.failed(code: "upstream_unavailable", message: "") }
      return "{}"
    }
    let backend = RustRuntimeBackend(rustRepoURL: dir, modePins: pins, clientFactory: { _ in client },
                                     replaceKeys: { _, _, _ in })
    defer { backend.stop(owner: nil) }
    backend.start(workspace: "ws", owner: "one", userId: "u", genesisHash: nil)
    try await waitForBridge { client.commandActions.contains("set_active") }
    let listener = try XCTUnwrap(client.eventListener)
    listener.onClientEvent(event: .init(seq: 2, timestampMs: 0, kind: .catalog(event:
      .workspaceAttached(workspaceId: "ws", securityMode: .encrypted(genesisHash: hash)))))
    listener.onClientEvent(event: .init(seq: 3, timestampMs: 0, kind: .status(status: .ready(activeWorkspace: "ws"))))
    try await waitForBridge { backend.phase == "live" }
    XCTAssertTrue(backend.needsLedgerSync)
    XCTAssertEqual(backend.lockCallCount, 0)
    client.jsonReplyProvider = nil
    backend.suspend(drainTimeoutMs: 0)
    backend.resume()
    try await waitForBridge { !backend.needsLedgerSync }
    XCTAssertEqual(client.commandActions, ["pin_security_mode", "unlock", "sync_ledger", "set_active", "sync_ledger"])
  }

  func testNotificationKeysReplacedOnUnlockAndEpochAndRemovedOnRevocation() async throws {
    let dir = makeTempDirectory()
    defer { do { try FileManager.default.removeItem(at: dir) } catch { XCTFail("\(error)") } }
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    let hash = String(repeating: "b", count: 64)
    try pins.observe("ws", mode: .e2ee, genesis: hash)
    let client = MockMobileLodyClient()
    client.providesKeys = true
    var epochs: [UInt32] = []
    var removed: [String] = []
    let backend = RustRuntimeBackend(rustRepoURL: dir, modePins: pins, clientFactory: { _ in client },
      replaceKeys: { id, genesis, keys in
        XCTAssertEqual(id, "ws")
        XCTAssertEqual(genesis, hash)
        XCTAssertEqual(keys.first?.key, Data(repeating: 42, count: 32))
        epochs += keys.map(\.epoch)
      }, removeKeys: { removed.append($0) })
    defer { backend.stop(owner: nil) }
    backend.start(workspace: "ws", owner: "one", userId: "u", genesisHash: nil)
    try await waitForBridge { epochs == [1] }
    let listener = try XCTUnwrap(client.eventListener)
    try sendRuntimeEvent(listener, seq: 2, method: "e2eeStateChanged",
      payload: RuntimeContract.E2eeStateEvent(workspaceId: "ws", state: .unlocked, genesisHash: hash, epoch: 2))
    try await waitForBridge { epochs == [1, 2] }
    try sendRuntimeEvent(listener, seq: 3, method: "e2eeStateChanged",
      payload: RuntimeContract.E2eeStateEvent(workspaceId: "ws", state: .revoked))
    try await waitForBridge { removed == ["ws"] }
  }

  func testRevocationDiscardsGrantOwnerButAllowsPairingOnAFreshLockedClient() async throws {
    let dir = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let id = UUID().uuidString
    let hash = String(repeating: "b", count: 64)
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    try pins.observe(id, mode: .e2ee, genesis: hash)
    let old = MockMobileLodyClient(), fresh = MockMobileLodyClient()
    fresh.runtimeReplies["e2eePairStart"] = #"{"pairingSessionId":"p","status":"pending","pairingCode":"123456"}"#
    var clients = [old, fresh]
    let runtime = DataRuntime(localStore: LocalStore(url: dir.appendingPathComponent("local.sqlite")),
      preferredBackend: .rust, rustClientFactory: { _ in clients.removeFirst() }, modePins: pins)
    defer { runtime.stop(); E2EESessionStore.shared.clearWorkspace(id) }
    runtime.start(workspace: id, owner: "owner", userId: "u")
    let stale = try XCTUnwrap(old.eventListener)
    try await waitForBridge { old.commandActions.contains("set_active") }
    try sendRuntimeEvent(stale, seq: 2, method: "e2eeStateChanged",
      payload: RuntimeContract.E2eeStateEvent(workspaceId: id, state: .revoked), workspace: id)
    try await waitForBridge { E2EESessionStore.shared.state(for: id)?.kind == .revoked }
    XCTAssertFalse(old.started)
    XCTAssertTrue(old.commandActions.contains("lock"))
    _ = try await runtime.performE2EE(RuntimeContract.Calls.E2eePairStart.self,
      .init(mode: .requester, workspaceId: id, deviceLabel: "iPhone"))
    XCTAssertEqual(fresh.commandActions, ["pin_security_mode"])
    try sendRuntimeEvent(stale, seq: 3, method: "e2eeStateChanged",
      payload: RuntimeContract.E2eeStateEvent(workspaceId: id, state: .unlocked, genesisHash: hash), workspace: id)
    await Task.yield()
    XCTAssertFalse(E2EESessionStore.shared.isUnlocked(id))
    let token = await runtime.refreshE2EEAttachmentToken(for: id)
    XCTAssertNil(token)
  }

  func testBackgroundRevocationDoesNotLockForeground() async throws {
    let dir = makeTempDirectory()
    defer { do { try FileManager.default.removeItem(at: dir) } catch { XCTFail("\(error)") } }
    let client = MockMobileLodyClient()
    let runtime = try startCatalogRuntime(in: dir, client: client)
    let other = UUID().uuidString
    defer { runtime.stop(); E2EESessionStore.shared.clearWorkspace(other) }
    let backend = try XCTUnwrap(runtime.activeBackend as? RustRuntimeBackend)
    let expiry = Date().addingTimeInterval(600)
    E2EESessionStore.shared.apply(.init(workspaceId: other, state: .unlocked))
    E2EESessionStore.shared.setAttachmentToken(workspaceId: other, token: "cached", expiresAt: expiry)
    runtime.cachedE2EEAttachmentToken = (other, "cached", expiry)
    try sendRuntimeEvent(try XCTUnwrap(client.eventListener), seq: 4, method: "e2eeStateChanged",
      payload: RuntimeContract.E2eeStateEvent(workspaceId: other, state: .revoked), workspace: other)
    try await waitForBridge { E2EESessionStore.shared.state(for: other)?.kind == .revoked }
    XCTAssertNil(runtime.cachedE2EEAttachmentToken)
    E2EESessionStore.shared.apply(.init(workspaceId: other, state: .unlocked))
    XCTAssertNil(E2EESessionStore.shared.attachmentToken(for: other))
    XCTAssertEqual(backend.lockCallCount, 0)
    XCTAssertEqual(backend.phase, "live")
    XCTAssertEqual(runtime.workspace, "ws")
    runtime.lockE2EE(.workspace(WorkspaceId("ws"), .memberRemoved))
    XCTAssertEqual(backend.lockCallCount, 1)
  }

  func testEncryptedStartUnlocksAndVerifiesLedgerBeforeActivation() async throws {
    let dir = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    try pins.observe("ws", mode: .e2ee, genesis: String(repeating: "b", count: 64))
    for refuse in [false, true] {
      let client = MockMobileLodyClient()
      let backend = RustRuntimeBackend(
        rustRepoURL: dir.appendingPathComponent("repo"), modePins: pins, clientFactory: { _ in client }
      )
      defer { backend.stop(owner: nil) }
      if refuse {
        client.jsonReplyProvider = { json in
          if json.contains("\"unlock\"") {
            throw MobileClientError.failed(code: "unauthorized", message: "locked")
          }
          return "{}"
        }
      }
      backend.start(workspace: "ws", owner: "one", userId: "user", genesisHash: nil)
      if refuse {
        try await waitForBridge { backend.errorCount == 1 }
        XCTAssertEqual(client.commandActions, ["pin_security_mode", "unlock"])
      } else {
        try await waitForBridge { client.commandActions.contains("set_active") }
        XCTAssertEqual(client.commandActions, ["pin_security_mode", "unlock", "sync_ledger", "set_active"])
      }
      XCTAssertTrue(client.verifiedPlaintextWorkspaces.isEmpty)
    }
  }

  func testRustRejectsMissingOrConflictingEncryptedGenesis() throws {
    let dir = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    try pins.observe("encrypted", mode: .e2ee)
    let backend = RustRuntimeBackend(
      rustRepoURL: dir.appendingPathComponent("repo"), modePins: pins,
      clientFactory: { _ in XCTFail("Unverified workspace must stay closed"); return MockMobileLodyClient() }
    )
    backend.start(workspace: "encrypted", owner: "one", userId: "user", genesisHash: nil)
    XCTAssertEqual(backend.lastErrorCode, "genesis_missing")
    try pins.observe("encrypted", mode: .e2ee, genesis: "known")
    backend.start(workspace: "encrypted", owner: "two", userId: "user", genesisHash: "different")
    XCTAssertEqual(backend.lastErrorCode, "genesis_mismatch")
    XCTAssertEqual(backend.phase, "failed")
    XCTAssertFalse(backend.isStarted)
  }

  // MARK: - 3. Anti-0xdead10cc Background Suspend, Expiration, Resume, Memory Warning

  func testLifecycleWillResignActiveDoesNotSuspendAndNormalBackgroundSuspendsImmediately() throws {
    let bgManager = MockBackgroundTaskManager()
    let mockClient = MockMobileLodyClient()
    let dir = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    let ws = "ws-rust-lifecycle-\(UUID().uuidString)"
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    try pins.observe(ws, mode: .plaintext)

    let custody = KeychainKekCustody(
      service: "ai.lody.test.lifecycle",
      installationIdURL: dir.appendingPathComponent("installation_id"),
      backend: MockCustodyBackend()
    )
    let rustBackend = RustRuntimeBackend(
      rustRepoURL: dir.appendingPathComponent("rust-repo", isDirectory: true),
      kekCustody: custody,
      modePins: pins,
      clientFactory: { _ in mockClient },
      authTokenProvider: { _ in "tok" }
    )
    let store = LocalStore(url: dir.appendingPathComponent("catalog.sqlite"))
    let runtime = DataRuntime(
      localStore: store,
      backend: rustBackend,
      modePins: pins,
      backgroundTaskManager: bgManager,
      hasInFlightSends: { false }
    )

    runtime.start(workspace: ws, owner: "owner-1", userId: "user-1")
    XCTAssertEqual(runtime.backendKind, .rust)
    XCTAssertTrue(mockClient.started)

    // willResignActive must NEVER trigger suspend().
    runtime.willResignActive()
    XCTAssertEqual(mockClient.suspendDrainTimeouts, [])
    XCTAssertTrue(bgManager.beganNames.isEmpty)

    // didEnterBackground with no in-flight sends requests "lody-repo-suspend", suspends with 4000ms, and ends task.
    runtime.enterBackground()
    XCTAssertEqual(bgManager.beganNames, [RuntimeLifecycleCoordinator.suspendTaskName])
    XCTAssertEqual(mockClient.suspendDrainTimeouts, [4_000])
    XCTAssertEqual(bgManager.endedIds.count, 1)
    XCTAssertEqual(rustBackend.lockCallCount, 0, "Normal background must NOT call E2eeRuntime::lock()")

    // Foreground signals serialize resume().
    runtime.resumeFromBackground()
    runtime.resumeFromBackground()
    XCTAssertEqual(mockClient.resumeCount, 1)

    // Memory warning triggers trimMemory() and clears ContentStore memory cache.
    let contentHandle = ContentStore.shared.put(StoredContent(
      data: Data("temp-preview".utf8),
      kind: "text",
      path: "README.md",
      session: "s-mem",
      mimeType: "text/plain"
    ))
    XCTAssertNotNil(ContentStore.shared.get(contentHandle))
    runtime.handleMemoryWarning()
    XCTAssertEqual(mockClient.trimMemoryCount, 1)
    XCTAssertNil(ContentStore.shared.get(contentHandle))

    runtime.stop()
  }

  func testHostKekCustodyBridgeRoundTripAndErrorMappingAndDeveloperToggle() throws {
    let dir = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    let backend = MockCustodyBackend()
    let custody = KeychainKekCustody(
      service: "ai.lody.test.bridge",
      installationIdURL: dir.appendingPathComponent("installation_id"),
      backend: backend
    )
    let bridge = HostKekCustodyBridge(accountId: "user-bridge", custody: custody)

    let secretKek = Data((0..<32).map { UInt8($0) })
    let wrapped = try bridge.wrapKek(namespace: "e2ee", keyId: "device-seed", plaintextKek: secretKek)
    XCTAssertEqual(wrapped.first, 0x01)
    let unwrapped = try bridge.unwrapKek(namespace: "e2ee", keyId: "device-seed", wrappedKek: wrapped)
    XCTAssertEqual(unwrapped, secretKek)

    // Cross-namespace / cross-keyId AAD binding rejects unwrap.
    XCTAssertThrowsError(try bridge.unwrapKek(namespace: "other", keyId: "device-seed", wrappedKek: wrapped))
    XCTAssertThrowsError(try bridge.unwrapKek(namespace: "e2ee", keyId: "other-key", wrappedKek: wrapped))

    // LockedBeforeFirstUnlock maps cleanly without deleting Keychain key.
    custody.clearMemoryCache()
    backend.lockedBeforeFirstUnlock = true
    XCTAssertThrowsError(try bridge.unwrapKek(namespace: "e2ee", keyId: "device-seed", wrappedKek: wrapped)) { error in
      XCTAssertEqual(
        error as? MobileClientError,
        .failed(code: "e2ee_custody_locked_before_first_unlock", message: "e2ee_custody_locked_before_first_unlock")
      )
    }
    backend.lockedBeforeFirstUnlock = false

    // Developer Mode + Rust Runtime switch enables RustRuntimeBackend when explicitly turned on.
    let prevDev = LodyPreferences.developerModeEnabled
    let prevRust = LodyPreferences.rustRuntimeExperimentEnabled
    let prevFallback = LodyPreferences.legacyWebViewFallbackExperimentEnabled
    defer {
      LodyPreferences.saveDeveloperMode(prevDev)
      LodyPreferences.saveRustRuntimeExperiment(prevRust)
      LodyPreferences.saveLegacyWebViewFallbackExperiment(prevFallback)
    }
    LodyPreferences.saveLegacyWebViewFallbackExperiment(false)
    LodyPreferences.saveDeveloperMode(true)
    LodyPreferences.saveRustRuntimeExperiment(true)
    XCTAssertTrue(LodyPreferences.rustRuntimeEnabled)
    let switchedRuntime = DataRuntime(localStore: LocalStore(url: dir.appendingPathComponent("switched.sqlite")))
    XCTAssertEqual(switchedRuntime.backendKind, MobileLodyClientFactory.isRustLinked ? .rust : .webview)
  }

  func testScopedCustodyKeyRotationAndMultiWorkspaceIsolation() throws {
    let dir = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    let backend = MockCustodyBackend()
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
    XCTAssertEqual(backend.items.count, 2)
    for storageKey in backend.items.keys {
      let accountKey = storageKey.components(separatedBy: "|").last ?? ""
      XCTAssertFalse(accountKey.contains("@"), "Keychain account key must hash raw scope characters: \(accountKey)")
    }

    // Workspace A rotates to newKeyIdA and deletes oldKeyIdA.
    let wrappedANew = try bridge.wrapKek(namespace: nsA, keyId: newKeyIdA, plaintextKek: kekANew)
    XCTAssertEqual(backend.items.count, 3)
    try bridge.deleteKek(namespace: nsA, keyId: oldKeyIdA)
    XCTAssertEqual(backend.items.count, 2)

    // oldKeyIdA is gone, while newKeyIdA and Workspace B both unwrap cleanly.
    XCTAssertThrowsError(try bridge.unwrapKek(namespace: nsA, keyId: oldKeyIdA, wrappedKek: wrappedAOld)) { error in
      XCTAssertEqual(error as? MobileClientError, .failed(code: "e2ee_custody_kek_missing", message: "e2ee_custody_kek_missing"))
    }
    XCTAssertEqual(try bridge.unwrapKek(namespace: nsA, keyId: newKeyIdA, wrappedKek: wrappedANew), kekANew)
    XCTAssertEqual(try bridge.unwrapKek(namespace: nsB, keyId: keyIdB, wrappedKek: wrappedB), kekB)

    // Deleting all of Workspace A's scoped keys leaves Workspace B unaffected.
    try bridge.deleteKek(namespace: nsA, keyId: newKeyIdA)
    XCTAssertThrowsError(try bridge.unwrapKek(namespace: nsA, keyId: newKeyIdA, wrappedKek: wrappedANew))
    XCTAssertEqual(try bridge.unwrapKek(namespace: nsB, keyId: keyIdB, wrappedKek: wrappedB), kekB)

    // Locked-before-first-unlock returns non-destructive error on deleteKek and unwrapKek.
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

    // Backward-compatible read-only fallback: legacy account-level item serves pre-migration wraps,
    // and scoped deleteKek(namespace, keyId) NEVER deletes the legacy account-level item.
    _ = try custody.ensureKek(accountId: accountId)
    let legacyAadB = Data("lody-mobile-custody/v1\0e2ee:legacy-b\0legacy-key-b".utf8)
    let legacyWrappedB = try custody.wrap(accountId: accountId, aad: legacyAadB, plaintext: kekB)
    try bridge.deleteKek(namespace: "e2ee:legacy-a", keyId: "legacy-old-a")
    XCTAssertEqual(try bridge.unwrapKek(namespace: "e2ee:legacy-b", keyId: "legacy-key-b", wrappedKek: legacyWrappedB), kekB)

    // Explicit account-level reset removes both legacy and remaining scoped items.
    try custody.deleteKek(accountId: accountId)
    XCTAssertTrue(backend.items.isEmpty)
  }

  func testLifecycleExpirationHandlerCancelsDrainAndForcesSuspendWith500Ms() async throws {
    let bgManager = MockBackgroundTaskManager()
    let mockClient = MockMobileLodyClient()
    let dir = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    let ws = "ws-rust-expire-\(UUID().uuidString)"
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    try pins.observe(ws, mode: .plaintext)

    let custody = KeychainKekCustody(
      service: "ai.lody.test.expire",
      installationIdURL: dir.appendingPathComponent("installation_id"),
      backend: MockCustodyBackend()
    )
    let rustBackend = RustRuntimeBackend(
      rustRepoURL: dir.appendingPathComponent("rust-repo", isDirectory: true),
      kekCustody: custody,
      modePins: pins,
      clientFactory: { _ in mockClient },
      authTokenProvider: { _ in "tok" }
    )
    let store = LocalStore(url: dir.appendingPathComponent("catalog.sqlite"))
    let runtime = DataRuntime(
      localStore: store,
      backend: rustBackend,
      modePins: pins,
      backgroundTaskManager: bgManager,
      sendDrainTimeoutNanoseconds: 12_000_000_000,
      hasInFlightSends: { true }
    )

    runtime.start(workspace: ws, owner: "owner-1", userId: "user-1")
    runtime.enterBackground()

    // While waiting up to 12s for in-flight send, suspend hasn't fired yet and background task is still open.
    XCTAssertEqual(bgManager.beganNames, [RuntimeLifecycleCoordinator.suspendTaskName])
    XCTAssertEqual(mockClient.suspendDrainTimeouts, [])
    XCTAssertEqual(bgManager.endedIds.count, 0)

    let taskId = try XCTUnwrap(bgManager.latestId)
    bgManager.triggerExpiration(for: taskId)

    // expirationHandler must synchronously force suspend(drainTimeoutMs: 500) and endBackgroundTask.
    XCTAssertEqual(mockClient.suspendDrainTimeouts, [500])
    XCTAssertEqual(bgManager.endedIds, [taskId])

    // Wait briefly to confirm the cancelled 12s drain task never calls suspend/endBackgroundTask a second time.
    try await Task.sleep(nanoseconds: 100_000_000)
    XCTAssertEqual(mockClient.suspendDrainTimeouts, [500])
    XCTAssertEqual(bgManager.endedIds, [taskId])
    runtime.stop()
  }

  func testLifecycleWaitsForInFlightSendDrainThenSuspendsWith4000Ms() async throws {
    let bgManager = MockBackgroundTaskManager()
    let mockClient = MockMobileLodyClient()
    let dir = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    let ws = "ws-rust-drain-\(UUID().uuidString)"
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    try pins.observe(ws, mode: .plaintext)

    var sendActive = true
    let rustBackend = RustRuntimeBackend(
      rustRepoURL: dir.appendingPathComponent("rust-repo", isDirectory: true),
      kekCustody: KeychainKekCustody(
        service: "ai.lody.test.drain",
        installationIdURL: dir.appendingPathComponent("installation_id"),
        backend: MockCustodyBackend()
      ),
      modePins: pins,
      clientFactory: { _ in mockClient },
      authTokenProvider: { _ in "tok" }
    )
    let runtime = DataRuntime(
      localStore: LocalStore(url: dir.appendingPathComponent("catalog.sqlite")),
      backend: rustBackend,
      modePins: pins,
      backgroundTaskManager: bgManager,
      sendDrainTimeoutNanoseconds: 2_000_000_000,
      hasInFlightSends: { sendActive }
    )

    runtime.start(workspace: ws, owner: "owner-1", userId: "user-1")
    runtime.enterBackground()
    XCTAssertEqual(mockClient.suspendDrainTimeouts, [])

    sendActive = false
    runtime.notifySendFinished()

    let deadline = ContinuousClock.now + .seconds(2)
    while mockClient.suspendDrainTimeouts.isEmpty && ContinuousClock.now < deadline {
      try await Task.sleep(nanoseconds: 20_000_000)
    }

    XCTAssertEqual(mockClient.suspendDrainTimeouts, [4_000])
    XCTAssertEqual(bgManager.endedIds.count, 1)
    runtime.stop()
  }

  func testLifecycleRapidForegroundReturnFromDrainingRestoresBackgroundedAndWatchdog() async throws {
    let dir = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    // 1. WebView path: entering background while sends are in flight enters `draining` and disarms timer.
    // Returning to foreground before drain completes must clear `backgrounded` and rearm watchdog without suspend/resume.
    let webBgManager = MockBackgroundTaskManager()
    let webWs = "ws-web-drain-fg-\(UUID().uuidString)"
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    try WorkspaceModePins.shared.observe(webWs, mode: .plaintext)
    try pins.observe(webWs, mode: .plaintext)

    let webRuntime = DataRuntime(
      localStore: LocalStore(url: dir.appendingPathComponent("web-drain.sqlite")),
      preferredBackend: .webview,
      modePins: pins,
      backgroundTaskManager: webBgManager,
      sendDrainTimeoutNanoseconds: 120_000_000,
      hasInFlightSends: { true }
    )
    webRuntime.backgroundProbe = true
    let webViewsBefore = DataRuntimeDiagnostics.webViewInstantiationCount
    webRuntime.start(workspace: webWs, owner: "owner-web", userId: "user-1")
    XCTAssertEqual(DataRuntimeDiagnostics.webViewInstantiationCount, webViewsBefore + 1)
    XCTAssertTrue(webRuntime.isTimerArmed)
    XCTAssertEqual(webRuntime.lifecycleCoordinator.currentState, .foreground)

    webRuntime.enterBackground()
    XCTAssertTrue(webRuntime.backgrounded)
    XCTAssertFalse(webRuntime.isTimerArmed)
    XCTAssertEqual(webRuntime.lifecycleCoordinator.currentState, .draining)
    XCTAssertEqual(webRuntime.lifecycleCoordinator.suspendCount, 0)
    XCTAssertEqual(webBgManager.beganNames, [RuntimeLifecycleCoordinator.suspendTaskName])

    webRuntime.resumeFromBackground()
    XCTAssertFalse(webRuntime.backgrounded)
    XCTAssertTrue(webRuntime.isTimerArmed)
    XCTAssertEqual(webRuntime.lifecycleCoordinator.currentState, .foreground)
    XCTAssertEqual(webRuntime.lifecycleCoordinator.drainRestoreCount, 1)
    XCTAssertEqual(webRuntime.lifecycleCoordinator.resumeCount, 0)
    XCTAssertEqual(webBgManager.endedIds.count, 1)

    // Cancelled drain task must never fire late suspend after returning to foreground.
    try await Task.sleep(nanoseconds: 200_000_000)
    XCTAssertFalse(webRuntime.backgrounded)
    XCTAssertTrue(webRuntime.isTimerArmed)
    XCTAssertEqual(webRuntime.lifecycleCoordinator.suspendCount, 0)
    webRuntime.stop()

    // 2. Rust path: returning from `draining` restores `backgrounded = false` without calling physical resume().
    let rustBgManager = MockBackgroundTaskManager()
    let mockClient = MockMobileLodyClient()
    let rustWs = "ws-rust-drain-fg-\(UUID().uuidString)"
    try pins.observe(rustWs, mode: .plaintext)

    let rustBackend = RustRuntimeBackend(
      rustRepoURL: dir.appendingPathComponent("rust-repo", isDirectory: true),
      kekCustody: KeychainKekCustody(
        service: "ai.lody.test.drain-fg",
        installationIdURL: dir.appendingPathComponent("installation_id"),
        backend: MockCustodyBackend()
      ),
      modePins: pins,
      clientFactory: { _ in mockClient },
      authTokenProvider: { _ in "tok" }
    )
    let rustRuntime = DataRuntime(
      localStore: LocalStore(url: dir.appendingPathComponent("rust-drain.sqlite")),
      backend: rustBackend,
      modePins: pins,
      backgroundTaskManager: rustBgManager,
      sendDrainTimeoutNanoseconds: 120_000_000,
      hasInFlightSends: { true }
    )

    rustRuntime.start(workspace: rustWs, owner: "owner-rust", userId: "user-1")
    rustRuntime.enterBackground()
    XCTAssertTrue(rustRuntime.backgrounded)
    XCTAssertEqual(rustRuntime.lifecycleCoordinator.currentState, .draining)
    XCTAssertEqual(mockClient.suspendDrainTimeouts, [])

    rustRuntime.resumeFromBackground()
    XCTAssertFalse(rustRuntime.backgrounded)
    XCTAssertEqual(rustRuntime.lifecycleCoordinator.currentState, .foreground)
    XCTAssertEqual(rustRuntime.lifecycleCoordinator.drainRestoreCount, 1)
    XCTAssertEqual(mockClient.resumeCount, 0, "Returning from draining must not invoke redundant physical resume()")
    XCTAssertEqual(rustBgManager.endedIds.count, 1)

    try await Task.sleep(nanoseconds: 200_000_000)
    XCTAssertEqual(mockClient.suspendDrainTimeouts, [])
    XCTAssertFalse(rustRuntime.backgrounded)
    rustRuntime.stop()
  }

  func testStaleOwnerStopDoesNotResetNewOwnerLifecycleOrState() throws {
    let bgManager = MockBackgroundTaskManager()
    let mockClient = MockMobileLodyClient()
    let dir = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    let ws1 = "ws-owner-1-\(UUID().uuidString)"
    let ws2 = "ws-owner-2-\(UUID().uuidString)"
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    try pins.observe(ws1, mode: .plaintext)
    try pins.observe(ws2, mode: .plaintext)

    let rustBackend = RustRuntimeBackend(
      rustRepoURL: dir.appendingPathComponent("rust-repo", isDirectory: true),
      kekCustody: KeychainKekCustody(
        service: "ai.lody.test.stale-owner",
        installationIdURL: dir.appendingPathComponent("installation_id"),
        backend: MockCustodyBackend()
      ),
      modePins: pins,
      clientFactory: { _ in mockClient },
      authTokenProvider: { _ in "tok" }
    )
    let runtime = DataRuntime(
      localStore: LocalStore(url: dir.appendingPathComponent("stale-owner.sqlite")),
      backend: rustBackend,
      modePins: pins,
      backgroundTaskManager: bgManager,
      sendDrainTimeoutNanoseconds: 5_000_000_000,
      hasInFlightSends: { true }
    )

    runtime.start(workspace: ws1, owner: "owner-1", userId: "user-1")
    let firstGeneration = runtime.generation
    runtime.start(workspace: ws2, owner: "owner-2", userId: "user-1")
    XCTAssertGreaterThan(runtime.generation, firstGeneration)

    runtime.enterBackground()
    XCTAssertTrue(runtime.backgrounded)
    XCTAssertEqual(runtime.lifecycleCoordinator.currentState, .draining)
    XCTAssertTrue(runtime.lifecycleCoordinator.hasActiveSuspendTask)

    // Old owner calling stop() must NOT reset the new owner's lifecycle, backend, or background state.
    runtime.stop(owner: "owner-1")
    runtime.lifecycleCoordinator.resetForStop(owner: "owner-1", generation: firstGeneration)
    XCTAssertEqual(runtime.workspace, ws2)
    XCTAssertEqual(runtime.owner, "owner-2")
    XCTAssertTrue(runtime.backgrounded)
    XCTAssertEqual(runtime.lifecycleCoordinator.currentState, .draining)
    XCTAssertTrue(runtime.lifecycleCoordinator.hasActiveSuspendTask)
    XCTAssertTrue(mockClient.started)

    // New owner cleanly restores from draining and later stops.
    runtime.resumeFromBackground()
    XCTAssertFalse(runtime.backgrounded)
    XCTAssertEqual(runtime.lifecycleCoordinator.currentState, .foreground)

    runtime.stop(owner: "owner-2")
    XCTAssertNil(runtime.workspace)
    XCTAssertFalse(mockClient.started)
  }

  // MARK: - 4. Backup Exclusion, Private Dir, Pins, D3 Lock, D4 Info.plist

  func testStorageDirectoriesArePrivateAndExcludedFromBackup() throws {
    let dir = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    // Default rustRepoDirectory must stay in Application Support/Lody<suffix>/rust-repo/, never App Group.
    let defaultRustDir = StorageProtection.rustRepoDirectory()
    XCTAssertTrue(defaultRustDir.path.contains("/Application Support/Lody"))
    XCTAssertTrue(defaultRustDir.path.hasSuffix("/rust-repo"))
    XCTAssertFalse(defaultRustDir.path.contains("group.ai.lody.mobile"))

    // rust-repo/, LocalStore, and WorkspaceModePins set isExcludedFromBackup = true.
    let rustRepo = dir.appendingPathComponent("Lody/rust-repo", isDirectory: true)
    try StorageProtection.ensureProtectedDirectory(at: rustRepo)
    XCTAssertTrue(try StorageProtection.isExcludedFromBackup(at: rustRepo))

    let localStoreURL = dir.appendingPathComponent("Lody/catalog.sqlite")
    let localStore = LocalStore(url: localStoreURL)
    try localStore.write("k", "v")
    XCTAssertTrue(try StorageProtection.isExcludedFromBackup(at: localStoreURL.deletingLastPathComponent()))
    XCTAssertTrue(try StorageProtection.isExcludedFromBackup(at: localStoreURL))

    let pinsURL = dir.appendingPathComponent("workspace-modes.json")
    let pins = WorkspaceModePins(file: pinsURL)
    try pins.observe("ws-e2ee-1", mode: .e2ee, genesis: String(repeating: "a", count: 64))
    try pins.observe("ws-plain-1", mode: .plaintext)
    XCTAssertTrue(try StorageProtection.isExcludedFromBackup(at: pinsURL))

    // WorkspaceModePins survives LocalStore.clear() and distinguishes allowsRuntime vs allowsPlaintextOnlyFeature.
    try localStore.clear()
    XCTAssertTrue(pins.allowsRuntime("ws-e2ee-1"))
    XCTAssertFalse(pins.allowsPlaintextOnlyFeature("ws-e2ee-1"))
    XCTAssertTrue(pins.allowsRuntime("ws-plain-1"))
    XCTAssertTrue(pins.allowsPlaintextOnlyFeature("ws-plain-1"))
    XCTAssertFalse(pins.allowsRuntime("ws-unknown-1"))
    XCTAssertFalse(pins.allowsPlaintextOnlyFeature("ws-unknown-1"))
  }

  func testDataRuntimeDefaultsToWebViewAndD3LockNeverDeletesKeychainKek() async throws {
    let dir = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    // Release safety guard: default backend MUST stay WebView even if LodyMobileUniffi is linked,
    // unless explicitly opted in via LODY_USE_RUST_RUNTIME or Developer Mode's Rust toggle.
    let prevDev = LodyPreferences.developerModeEnabled
    let prevRust = LodyPreferences.rustRuntimeExperimentEnabled
    let prevFallback = LodyPreferences.legacyWebViewFallbackExperimentEnabled
    defer {
      LodyPreferences.saveDeveloperMode(prevDev)
      LodyPreferences.saveRustRuntimeExperiment(prevRust)
      LodyPreferences.saveLegacyWebViewFallbackExperiment(prevFallback)
    }
    LodyPreferences.saveDeveloperMode(false)
    LodyPreferences.saveRustRuntimeExperiment(false)
    LodyPreferences.saveLegacyWebViewFallbackExperiment(false)

    XCTAssertEqual(DataRuntime.resolvedDefaultBackendKind(environment: [:]), .webview)
    let defaultRuntime = DataRuntime(localStore: LocalStore(url: dir.appendingPathComponent("default.sqlite")))
    XCTAssertEqual(defaultRuntime.backendKind, .webview)

    let enabled: DataRuntimeBackendKind = MobileLodyClientFactory.isRustLinked ? .rust : .webview
    XCTAssertEqual(DataRuntime.resolvedDefaultBackendKind(environment: ["LODY_USE_RUST_RUNTIME": "1"]), enabled)
    XCTAssertEqual(DataRuntime(localStore: .shared, preferredBackend: .rust).backendKind, enabled)
    XCTAssertEqual(DataRuntime.resolvedDefaultBackendKind(environment: ["LODY_USE_RUST_RUNTIME": "true"]), enabled)

    LodyPreferences.saveDeveloperMode(true)
    LodyPreferences.saveRustRuntimeExperiment(true)
    XCTAssertEqual(DataRuntime.resolvedDefaultBackendKind(environment: [:]), enabled)
    XCTAssertEqual(
      DataRuntime.resolvedDefaultBackendKind(environment: ["LODY_USE_RUST_RUNTIME": "0"]),
      .webview
    )
    let devSections = SettingsSections.make(
      SettingsState(account: nil, workspace: nil),
      developer: true
    )
    let devRowIds = Set(devSections.flatMap(\.rows).map(\.id))
    XCTAssertEqual(devRowIds.contains("rust-runtime"), MobileLodyClientFactory.isRustLinked)
    XCTAssertFalse(devRowIds.contains("legacy-webview-runtime"))

    // D3 = 3A: lockE2EE sends lock command and clears memory cache, NEVER deleting Keychain KEK.
    let backend = MockCustodyBackend()
    let custody = KeychainKekCustody(
      service: "ai.lody.test.d3",
      installationIdURL: dir.appendingPathComponent("installation_id"),
      backend: backend
    )
    _ = try custody.ensureKek(accountId: "user-d3")
    XCTAssertEqual(backend.items.count, 1)

    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    try pins.observe("ws-d3", mode: .e2ee, genesis: String(repeating: "c", count: 64))

    let mockClient = MockMobileLodyClient()
    let rustBackend = RustRuntimeBackend(
      rustRepoURL: dir.appendingPathComponent("rust-repo", isDirectory: true),
      kekCustody: custody,
      modePins: pins,
      clientFactory: { _ in mockClient },
      authTokenProvider: { _ in "tok" }
    )
    let rustRuntime = DataRuntime(
      localStore: LocalStore(url: dir.appendingPathComponent("rust.sqlite")),
      backend: rustBackend,
      modePins: pins
    )
    rustRuntime.start(workspace: "ws-d3", owner: "owner-1", userId: "user-d3")

    let id = WorkspaceId("ws-d3")
    let targets: [E2EELockTarget] = [
      .allWorkspaces(.logout), .allWorkspaces(.accountSwitch), .workspace(id, .deviceRevoked),
      .workspace(id, .memberRemoved), .workspace(id, .userExplicitLock), .workspace(id, .ledgerRejected),
    ]
    for target in targets {
      rustRuntime.lockE2EE(target)
      XCTAssertEqual(rustBackend.lastLockTarget, target)
    }
    XCTAssertEqual(backend.deleteCallCount, 0, "Logout / lock must NEVER call deleteKek")
    XCTAssertEqual(backend.items.count, 1)
    rustRuntime.stop()
  }

  func testInfoPlistKeepsBGTaskSchedulerPermittedIdentifiersEmpty() throws {
    let infoPlistURL = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent() // LodyKitTests
      .deletingLastPathComponent() // Tests
      .deletingLastPathComponent() // LodyKit
      .deletingLastPathComponent() // packages
      .deletingLastPathComponent() // repo root
      .appendingPathComponent("apps/ios/App/Info.plist")
    let data = try Data(contentsOf: infoPlistURL)
    let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    let identifiers = try XCTUnwrap(plist["BGTaskSchedulerPermittedIdentifiers"] as? [String])
    XCTAssertTrue(identifiers.isEmpty, "D4 = 4A requires BGTaskSchedulerPermittedIdentifiers to remain empty")
  }

  func testRustRuntimeAll22E2eeCommandsAndMobileE2eeStateMapping() async throws {
    let before = DataRuntimeDiagnostics.webViewInstantiationCount
    let dir = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    let ws = "ws-e2ee-rust-\(UUID().uuidString)"
    let genesis = String(repeating: "b", count: 64)
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    try pins.observe(ws, mode: .e2ee, genesis: genesis)

    let mockClient = MockMobileLodyClient()
    let methods = RuntimeContract.runtimeMethods.filter { $0.hasPrefix("e2ee") }
    for method in methods {
      let replyData: [String: Any]
      switch method {
      case RuntimeContract.Calls.E2eeStatus.method, RuntimeContract.Calls.E2eeRefresh.method:
        replyData = ["workspaceId": ws, "state": "unlocked", "genesisHash": genesis, "epoch": 3]
      case RuntimeContract.Calls.E2eeCreateWorkspace.method:
        replyData = [
          "workspaceId": ws,
          "genesisHash": genesis,
          "deviceId": "dev-1",
          "safetyNumber": "12345 67890",
        ]
      case RuntimeContract.Calls.E2eePairStart.method:
        replyData = ["pairingSessionId": "ps-1", "status": "pending", "pairingCode": "123456"]
      case RuntimeContract.Calls.E2eePairApprove.method, RuntimeContract.Calls.E2eeInviteDecide.method:
        replyData = ["ok": true, "status": "approved"]
      case RuntimeContract.Calls.E2eePairPoll.method:
        replyData = ["pairingSessionId": "ps-1", "status": "completed", "completedWorkspaceId": ws]
      case RuntimeContract.Calls.E2eePairListPending.method, RuntimeContract.Calls.E2eeInviteListPending.method:
        replyData = ["requests": []]
      case RuntimeContract.Calls.E2eeAutoPair.method:
        replyData = ["ok": true, "state": "pending"]
      case RuntimeContract.Calls.E2eeInviteCreate.method:
        replyData = [
          "invitationId": "inv-1",
          "inviteUrl": "https://lody.ai/invite/inv-1",
          "shareSecret": "sec-1",
          "expiresAt": 9999999,
        ]
      case RuntimeContract.Calls.E2eeInviteJoin.method:
        replyData = ["requestId": "req-1", "workspaceId": ws, "status": "joined"]
      case RuntimeContract.Calls.E2eeInviteRevoke.method:
        replyData = ["ok": true, "revoked": true]
      case RuntimeContract.Calls.E2eeMemberRetire.method:
        replyData = ["ok": true, "state": "retired"]
      case RuntimeContract.Calls.E2eeReplaceCheckpoint.method:
        replyData = ["ok": true, "state": "unlocked", "epoch": 3]
      case RuntimeContract.Calls.E2eeManageList.method:
        replyData = [
          "workspaceId": ws,
          "genesisHash": genesis,
          "epoch": 3,
          "ownDeviceId": "dev-1",
          "safetyNumber": "12345 67890",
          "devices": [],
          "members": [],
        ]
      case RuntimeContract.Calls.E2eeManageAction.method:
        replyData = ["ok": true, "epoch": 4, "status": "done"]
      case RuntimeContract.Calls.E2eeMachineSharingList.method:
        replyData = ["workspaceId": ws, "policies": []]
      case RuntimeContract.Calls.E2eeMachineSharingUpdate.method:
        replyData = ["ok": true, "status": "updated"]
      case RuntimeContract.Calls.E2eeMachineOffer.method:
        replyData = ["offerId": "off-1", "status": "offered"]
      case RuntimeContract.Calls.E2eeRecovery.method:
        replyData = ["ok": true]
      default:
        XCTFail("Missing typed E2EE coverage for \(method)")
        continue
      }
      let encoded = try JSONSerialization.data(withJSONObject: replyData)
      mockClient.runtimeReplies[method] = String(decoding: encoded, as: UTF8.self)
    }

    let custody = KeychainKekCustody(
      service: "ai.lody.test.e2ee-cmds",
      installationIdURL: dir.appendingPathComponent("installation_id"),
      backend: MockCustodyBackend()
    )
    let rustBackend = RustRuntimeBackend(
      rustRepoURL: dir.appendingPathComponent("rust-repo", isDirectory: true),
      kekCustody: custody,
      modePins: pins,
      clientFactory: { _ in mockClient },
      authTokenProvider: { _ in "tok" }
    )
    let runtime = DataRuntime(
      localStore: LocalStore(url: dir.appendingPathComponent("e2ee.sqlite")),
      backend: rustBackend,
      modePins: pins
    )
    runtime.start(workspace: ws, owner: "owner-1", userId: "user-1", genesisHash: genesis)
    XCTAssertNil(runtime.webView, "Rust E2EE path must run with 0-WebView")
    let priorRuntime = DataRuntime.current
    DataRuntime.current = runtime
    defer { DataRuntime.current = priorRuntime }
    XCTAssertTrue(CreateWorkspaceController.encryptionAvailable)

    // Exercise all 22 RustE2eeCommand enum actions directly through RustRuntimeBackend.
    for action in RustE2eeCommand.allCases {
      _ = try await rustBackend.performE2EECommand(action, workspaceId: ws, payload: ["test": true])
    }
    let recordedActions = Set(mockClient.executedCommands.compactMap { json -> String? in
      guard let obj = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
            let cmd = obj["command"] as? [String: Any] else { return nil }
      return cmd["action"] as? String
    })
    for expected in RustE2eeCommand.allCases {
      XCTAssertTrue(recordedActions.contains(expected.rawValue), "Missing E2EE command dispatch for \(expected.rawValue)")
    }

    // Exercise typed E2EE RuntimeContract calls across the 9 E2EE pages via DataRuntime.performE2EE / perform.
    let typedStart = mockClient.executedCommands.count
    let status = try await runtime.performE2EE(RuntimeContract.Calls.E2eeStatus.self, .init(workspaceId: ws))
    XCTAssertEqual(status.state, .unlocked)
    _ = try await runtime.performE2EE(RuntimeContract.Calls.E2eeRefresh.self, .init(workspaceId: ws))
    _ = try await runtime.performE2EE(
      RuntimeContract.Calls.E2eeCreateWorkspace.self,
      .init(name: "Encrypted")
    )
    _ = try await runtime.performE2EE(
      RuntimeContract.Calls.E2eePairStart.self,
      .init(mode: .requester, workspaceId: ws, deviceLabel: "iPhone")
    )
    _ = try await runtime.performE2EE(RuntimeContract.Calls.E2eePairListPending.self, .init())
    _ = try await runtime.performE2EE(
      RuntimeContract.Calls.E2eePairApprove.self,
      .init(pairingSessionId: "ps-1", workspaceId: ws, approve: true)
    )
    _ = try await runtime.performE2EE(
      RuntimeContract.Calls.E2eePairPoll.self,
      .init(pairingSessionId: "ps-1", workspaceId: ws)
    )
    _ = try await runtime.performE2EE(RuntimeContract.Calls.E2eeAutoPair.self, .init(operation: .announce, workspaceId: ws))
    _ = try await runtime.perform(RuntimeContract.Calls.E2eeInviteCreate.self, .init(workspaceId: ws, role: .member))
    _ = try await runtime.perform(RuntimeContract.Calls.E2eeInviteJoin.self, .init(workspaceId: ws, inviteToken: "INV-1"))
    _ = try await runtime.perform(RuntimeContract.Calls.E2eeInviteDecide.self, .init(workspaceId: ws, requestId: "req-1", approve: true))
    _ = try await runtime.performE2EE(RuntimeContract.Calls.E2eeInviteListPending.self, .init(workspaceId: ws))
    _ = try await runtime.performE2EE(RuntimeContract.Calls.E2eeInviteRevoke.self, .init(workspaceId: ws, token: "inv-1"))
    _ = try await runtime.performE2EE(RuntimeContract.Calls.E2eeManageList.self, .init(workspaceId: ws))
    _ = try await runtime.performE2EE(RuntimeContract.Calls.E2eeManageAction.self, .init(workspaceId: ws, action: .rotateEpoch))
    _ = try await runtime.performE2EE(RuntimeContract.Calls.E2eeMemberRetire.self, .init(workspaceId: ws, token: "tok-1"))
    _ = try await runtime.performE2EE(RuntimeContract.Calls.E2eeReplaceCheckpoint.self, .init(workspaceId: ws))
    _ = try await runtime.performE2EE(RuntimeContract.Calls.E2eeMachineSharingList.self, .init(workspaceId: ws))
    _ = try await runtime.performE2EE(
      RuntimeContract.Calls.E2eeMachineSharingUpdate.self,
      .init(workspaceId: ws, machineId: "mac-1", sharedWithTeam: true)
    )
    _ = try await runtime.performE2EE(
      RuntimeContract.Calls.E2eeMachineOffer.self,
      .init(operation: .create, workspaceId: ws)
    )
    _ = try await runtime.performE2EE(RuntimeContract.Calls.E2eeRecovery.self, .init(operation: .vaultPlan, workspaceId: ws))
    let calls = mockClient.runtimeCalls.filter { $0.method.hasPrefix("e2ee") }
    XCTAssertEqual(mockClient.executedCommands.count, typedStart)
    XCTAssertEqual(calls.map(\.method), [
      "e2eeStatus", "e2eeRefresh", "e2eeCreateWorkspace", "e2eePairStart", "e2eePairListPending",
      "e2eePairApprove", "e2eePairPoll", "e2eeAutoPair", "e2eeInviteCreate", "e2eeInviteJoin",
      "e2eeInviteDecide", "e2eeInviteListPending", "e2eeInviteRevoke", "e2eeManageList",
      "e2eeManageAction", "e2eeMemberRetire", "e2eeReplaceCheckpoint", "e2eeMachineSharingList",
      "e2eeMachineSharingUpdate", "e2eeMachineOffer", "e2eeRecovery",
    ])
    XCTAssertEqual(Set(calls.map(\.method)), Set(methods))
    let join = try XCTUnwrap(calls.first { $0.method == "e2eeInviteJoin" })
    XCTAssertEqual(DataRuntime.scope(join.params)?["inviteToken"] as? String, "INV-1")
    _ = try await runtime.performE2EE(RuntimeContract.Calls.E2eePairApprove.self,
      .init(pairingSessionId: "ps-1", workspaceId: ws, approve: false))
    let decline = try XCTUnwrap(mockClient.runtimeCalls.last)
    XCTAssertEqual(decline.method, "e2eePairApprove")
    XCTAssertEqual(DataRuntime.scope(decline.params)?["approve"] as? Bool, false)
    XCTAssertNil(runtime.channel)
    XCTAssertNil(runtime.webView)
    XCTAssertEqual(DataRuntimeDiagnostics.webViewInstantiationCount, before)
    if DataRuntimeDiagnostics.webViewForbidden { XCTAssertEqual(before, 0) }

    // Verify all MobileE2eeState variants and pinRejected canonical prefixes map cleanly.
    XCTAssertEqual(MobileE2eeState.locked(workspaceId: ws).toRuntimeEvent().state, .locked)
    XCTAssertEqual(MobileE2eeState.unlocked(workspaceId: ws, genesisHash: genesis).toRuntimeEvent().state, .unlocked)
    XCTAssertEqual(MobileE2eeState.pairing(workspaceId: ws, lookupId: "L1").toRuntimeEvent().state, .awaitingApproval)
    XCTAssertEqual(MobileE2eeState.pendingApproval(workspaceId: ws, requestId: "R1").toRuntimeEvent().state, .awaitingApproval)
    XCTAssertEqual(MobileE2eeState.upgradeBlocked(workspaceId: ws, requiredAtMs: 123, reason: "old").toRuntimeEvent().state, .upgradeRequired)
    XCTAssertEqual(MobileE2eeState.pinRejected(workspaceId: ws, reason: "upgrade_required:v2").toRuntimeEvent().state, .upgradeRequired)
    XCTAssertEqual(MobileE2eeState.pinRejected(workspaceId: ws, reason: "pending_wipe:done").toRuntimeEvent().state, .revoked)
    XCTAssertEqual(MobileE2eeState.pinRejected(workspaceId: ws, reason: "revoked:d1").toRuntimeEvent().state, .revoked)
    XCTAssertEqual(MobileE2eeState.pinRejected(workspaceId: ws, reason: "sealing_held:epoch").toRuntimeEvent().state, .locked)
    XCTAssertEqual(MobileE2eeState.pinRejected(workspaceId: ws, reason: "awaiting_keys:sync").toRuntimeEvent().state, .awaitingKeys)
    XCTAssertEqual(MobileE2eeState.pinRejected(workspaceId: ws, reason: "awaiting_approval:wait").toRuntimeEvent().state, .awaitingApproval)
    XCTAssertEqual(MobileE2eeState.pinRejected(workspaceId: ws, reason: "other_error").toRuntimeEvent().state, .error)
    runtime.stop()
    XCTAssertFalse(CreateWorkspaceController.encryptionAvailable)
  }

  func testHostPasskeyBridgeEnforces18_4GateAndMainThreadSafety() async throws {
    let blockedOS = HostPasskeyBridge(
      prfSupported: { false },
      registerHandler: { _, _, _ in Data([1]) },
      assertHandler: { _, _, _ in Data([2]) }
    )
    XCTAssertThrowsError(try blockedOS.createCredential(challenge: Data([1]), rpId: "lody.ai", userId: "u")) { err in
      XCTAssertEqual(err as? MobileClientError, .failed(code: "capability_unavailable", message: "e2ee_recovery_prf-unavailable"))
    }

    let valid = HostPasskeyBridge(
      prfSupported: { true },
      registerHandler: { challenge, _, _ in challenge + Data([0xAA]) },
      assertHandler: { challenge, _, _ in challenge + Data([0xBB]) }
    )
    XCTAssertThrowsError(try valid.createCredential(challenge: Data([1]), rpId: "evil.example", userId: "u")) { err in
      XCTAssertEqual(err as? MobileClientError, .failed(code: "invalid_input", message: "e2ee_passkey_invalid_rp"))
    }
    XCTAssertThrowsError(try valid.createCredential(challenge: Data([1]), rpId: "lody.ai", userId: "u")) { err in
      XCTAssertEqual(err as? MobileClientError, .failed(code: "conflict", message: "passkey_bridge_requires_background_thread"))
    }

    let regOut = try await Task.detached {
      try valid.createCredential(challenge: Data([9]), rpId: "lody.ai", userId: "u")
    }.value
    XCTAssertEqual(regOut, Data([9, 0xAA]))
    let assertOut = try await Task.detached {
      try valid.getAssertion(challenge: Data([7]), rpId: "lody.ai", allowCredentialIds: [Data([1])])
    }.value
    XCTAssertEqual(assertOut, Data([7, 0xBB]))
  }

  #if canImport(LodyMobileUniffi)
  func testRealUniffiClientTodayCustodyAndE2eeFfiRoundTrip() async throws {
    let dir = makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    let webViewsBefore = DataRuntimeDiagnostics.webViewInstantiationCount
    let ws = "ws-real-ffi-\(UUID().uuidString)"
    let user = "user-real-ffi"
    let date = "2026-12-11"
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    try pins.observe(ws, mode: .plaintext)

    let custodyBackend = MockCustodyBackend()
    let custody = KeychainKekCustody(
      service: "ai.lody.test.real-ffi",
      installationIdURL: dir.appendingPathComponent("installation_id"),
      backend: custodyBackend
    )

    let runtime = DataRuntime(
      localStore: LocalStore(url: dir.appendingPathComponent("ffi-catalog.sqlite")),
      preferredBackend: .rust,
      modePins: pins
    )
    let rustBackend = try XCTUnwrap(runtime.activeBackend as? RustRuntimeBackend)

    var receivedDatesEvents: [RuntimeContract.TodayDatesChangedEvent] = []
    let token = NotificationCenter.default.addObserver(forName: .lodyTodayDatesChanged, object: nil, queue: .main) { note in
      if let payload = note.object as? RuntimeContract.TodayDatesChangedEvent {
        MainActor.assumeIsolated { receivedDatesEvents.append(payload) }
      }
    }
    defer { NotificationCenter.default.removeObserver(token) }

    runtime.start(workspace: ws, owner: "ffi-owner", userId: user)
    XCTAssertEqual(DataRuntimeDiagnostics.webViewInstantiationCount, webViewsBefore)
    XCTAssertTrue(rustBackend.isStarted)
    defer { runtime.stop() }
    let deadline = ContinuousClock.now + .seconds(10)
    while ["starting", "syncing"].contains(rustBackend.phase), ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTAssertEqual(rustBackend.phase, "live", rustBackend.reason)
    XCTAssertEqual(DataRuntimeDiagnostics.webViewInstantiationCount, webViewsBefore)
    XCTAssertNil(runtime.webView, "Real Rust backend cutover must never allocate WKWebView")
    XCTAssertEqual(runtime.backendKind, .rust)

    let hello = try await runtime.perform(RuntimeContract.Calls.Hello.self,
      .init(protocol: RuntimeContract.version, gen: runtime.generation, catalogDeltas: true))
    XCTAssertEqual(hello.protocol, RuntimeContract.version)
    XCTAssertTrue(hello.methods.contains("ping"))
    if !hello.methods.contains("requestCatalog") {
      try await waitForBridge { rustBackend.lastErrorOperation == "request_catalog" }
      XCTAssertEqual(rustBackend.lastErrorCode, "unsupported_method")
      XCTAssertEqual(runtime.phase, "live")
    }
    let client = try XCTUnwrap(rustBackend.activeClient)
    for method in ["hello", "ping"] {
      let response = try await rustBackend.runClientBlocking {
        try client.runtimeCall(method: method, paramsJson: "{}")
      }
      let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any])
      XCTAssertEqual(payload["engine"] as? String, "rust", method)
    }
    do {
      _ = try await rustBackend.runClientBlocking {
        try client.runtimeCall(method: "unimplementedTestMethod", paramsJson: "{}")
      }
      XCTFail("Expected unsupported_method from UniFFI")
    } catch MobileClientError.failed(let code, _) {
      XCTAssertEqual(code, "unsupported_method")
    }

    // Real KeychainKekCustody FFI callback verification via HostKekCustodyBridge.
    let kekBridge = HostKekCustodyBridge(accountId: user, custody: custody)
    let rawKek = Data(repeating: 0x42, count: 32)
    let wrapped = try kekBridge.wrapKek(namespace: "e2ee", keyId: "k1", plaintextKek: rawKek)
    XCTAssertEqual(try kekBridge.unwrapKek(namespace: "e2ee", keyId: "k1", wrappedKek: wrapped), rawKek)
    try kekBridge.deleteKek(namespace: "e2ee", keyId: "k1")

    // Real Rust TodayOutlineEngine round-trip via UniFFI 0.32.2 + DataRuntime 0-WebView.
    let opened = try await runtime.todayOpenPage(userId: user, date: date)
    XCTAssertEqual(opened.date, date)
    let added = try await runtime.todayCommand(userId: user, date: date, command: .insertFirst(.init(text: "Hello real Rust Today")))
    XCTAssertTrue(added.changed)
    let firstId = try XCTUnwrap(added.page.visible.first?.id)
    let edited = try await runtime.todayCommand(
      userId: user,
      date: date,
      command: .editText(.init(nodeId: firstId, text: "Updated via real UniFFI", mentions: [], caretOffset: 23))
    )
    XCTAssertEqual(edited.page.visible.first?.text, "Updated via real UniFFI")
    let todoResult = try await runtime.todayCommand(userId: user, date: date, command: .cycleTodo(.init(ids: [firstId])))
    XCTAssertEqual(todoResult.page.visible.first?.todo, .todo)

    let childAdded = try await runtime.todayCommand(
      userId: user,
      date: date,
      command: .split(.init(nodeId: firstId, offset: 7, intoChildren: true))
    )
    XCTAssertEqual(childAdded.page.visible.count, 2)
    let secondId = try XCTUnwrap(childAdded.page.visible.last?.id)
    _ = try await runtime.todayCommand(userId: user, date: date, command: .indent(.init(ids: [secondId])))
    let outdented = try await runtime.todayCommand(userId: user, date: date, command: .outdent(.init(ids: [secondId])))
    XCTAssertTrue(outdented.changed)

    let subtree = try await runtime.todayGetSubtree(userId: user, date: date, rootId: firstId)
    XCTAssertTrue(subtree.exists)
    let extracted = try await runtime.todayExtract(userId: user, date: date, ids: [firstId], includeAncestors: false)
    XCTAssertFalse(extracted.markdown.isEmpty)
    let appended = try await runtime.todayAppendSession(userId: user, date: date, sessionId: "sess-ffi-1")
    XCTAssertFalse(appended.nodeId.isEmpty)
    let dates = try await runtime.todayListDates(userId: user)
    XCTAssertTrue(dates.dates.contains(date))

    // Give MainActor event loop a moment to deliver async MobileTodayEventListener callback.
    try await Task.sleep(nanoseconds: 100_000_000)
    XCTAssertTrue(
      receivedDatesEvents.contains(where: { $0.dates.contains(date) }),
      "Real Rust MobileTodayEventListener should project TodayDatesChanged notifications"
    )

    // Verify real Rust execute_json E2EE command reaches lody-mobile-uniffi parser & dispatcher.
    do {
      _ = try await rustBackend.performE2EECommand(.getState, workspaceId: ws)
    } catch let nsErr as NSError {
      // At Lody commit 9dc991c2 without attached LodyClientPort, Rust explicitly returns capability_unavailable.
      let code = nsErr.userInfo[DataRuntime.failureCodeKey] as? String
      XCTAssertTrue(code == "capability_unavailable" || code == "command_failed", "Unexpected FFI error code: \(nsErr)")
    }

    runtime.todayClosePage(userId: user, date: date)
    runtime.todayCloseAll()
    try await Task.sleep(nanoseconds: 50_000_000)
  }
  #endif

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
