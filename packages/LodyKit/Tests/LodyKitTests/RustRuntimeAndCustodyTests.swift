import CryptoKit
import Foundation
import LodyCore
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
    var verifiedPlaintextWorkspaces: [String] = []
    var kekBridge: (any MobileKekCustodyBridge)?
    var authBridge: (any MobileAuthBridge)?
    var passkeyBridge: (any MobilePasskeyBridge)?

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

    func executeJson(commandJson: String) throws -> String {
      lock.withLock {
        executedCommands.append(commandJson)
        return "{\"schemaVersion\":1,\"ok\":true}"
      }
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
    defer {
      LodyPreferences.saveDeveloperMode(prevDev)
      LodyPreferences.saveRustRuntimeExperiment(prevRust)
    }
    LodyPreferences.saveDeveloperMode(true)
    LodyPreferences.saveRustRuntimeExperiment(true)
    XCTAssertTrue(LodyPreferences.rustRuntimeEnabled)
    let switchedRuntime = DataRuntime(localStore: LocalStore(url: dir.appendingPathComponent("switched.sqlite")))
    XCTAssertEqual(switchedRuntime.backendKind, .rust)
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

    // Default preference keeps WebViewRuntimeBackend active (D1).
    let prevDev = LodyPreferences.developerModeEnabled
    let prevRust = LodyPreferences.rustRuntimeExperimentEnabled
    defer {
      LodyPreferences.saveDeveloperMode(prevDev)
      LodyPreferences.saveRustRuntimeExperiment(prevRust)
    }
    LodyPreferences.saveDeveloperMode(false)
    LodyPreferences.saveRustRuntimeExperiment(false)
    let defaultRuntime = DataRuntime(localStore: LocalStore(url: dir.appendingPathComponent("default.sqlite")))
    XCTAssertEqual(defaultRuntime.backendKind, .webview)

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

    for reason in [E2EELockReason.logout, .accountSwitch, .deviceRevoked, .memberRemoved, .userExplicitLock] {
      rustRuntime.lockE2EE(reason: reason)
      XCTAssertEqual(rustBackend.lastLockReason, reason)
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
