import AuthenticationServices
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

  func testWorkspaceLocksNeverMatchAnotherOrMissingWorkspace() {
    for reason in [WorkspaceLockReason.deviceRevoked, .memberRemoved, .userExplicitLock, .ledgerRejected] {
      let target = E2EELockTarget.workspace(WorkspaceId("a"), reason)
      XCTAssertTrue(target.applies(to: "a"))
      XCTAssertFalse(target.applies(to: "b"))
      XCTAssertFalse(target.applies(to: nil))
    }
    XCTAssertFalse(E2EELockTarget.workspace(WorkspaceId(""), .memberRemoved).applies(to: ""))
  }

  func testConnectionFailuresKeepContentButSecurityRefusalsCloseIt() {
    for code in ["offline", "transport_error", "upstream_unavailable", "network_unavailable",
                 "e2ee_network_offline", "e2ee_cloud_busy", "convex_token_failed", "http_503"] {
      XCTAssertFalse(E2EEWorkspaceState(workspaceId: "ws", kind: .error, reason: code).closesContent, code)
      XCTAssertTrue(RuntimeError.isConnectionFailure(MobileClientError.failed(code: code, message: "")), code)
    }
    XCTAssertFalse(RuntimeError.isConnectionFailure(MobileClientError.failed(
      code: "upstream_unavailable", message: "e2ee workspace is locked")))
    XCTAssertTrue(E2EEWorkspaceState(workspaceId: "ws", kind: .error, reason: "e2ee_ledger_fork").closesContent)
    XCTAssertTrue(E2EEWorkspaceState(workspaceId: "ws", kind: .revoked, reason: "offline").closesContent)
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

  func testPasskeyAcceptsTheVaultPRFInputUnchanged() throws {
    // The protocol constant is 29 bytes. Web passes it to the authenticator as it is.
    let constant = Data("lody-e2ee/vault-v1/prf-input\0".utf8)
    XCTAssertEqual(constant.count, 29)
    XCTAssertEqual(E2EEPasskey.prfInput(base64: constant.base64EncodedString()), constant)
    XCTAssertNil(E2EEPasskey.prfInput(base64: ""))
    XCTAssertNil(E2EEPasskey.prfInput(base64: "not base64!"))
  }

  func testRegistrationRequiresUVFromAuthenticatorData() {
    let prefix = Data([0xa3, 0x63]) + Data("fmtdnonegattStmt".utf8) + Data([0xa0, 0x68])
      + Data("authData".utf8) + Data([0x58, 37]) + Data(repeating: 0, count: 32)
    let verified = prefix + Data([0x05, 0, 0, 0, 1])
    XCTAssertTrue(E2EEPasskey.registrationUserVerified(verified))
    XCTAssertFalse(E2EEPasskey.registrationUserVerified(prefix + Data([0x01, 0, 0, 0, 1])))
    XCTAssertFalse(E2EEPasskey.registrationUserVerified(verified.dropLast()))
    XCTAssertFalse(E2EEPasskey.registrationUserVerified(verified + Data([0])))
    XCTAssertFalse(E2EEPasskey.registrationUserVerified(nil))
  }

  func testPasskeyErrorsSeparateCancellationFromFailure() {
    XCTAssertEqual(E2EEPasskey.errorCode(for: ASAuthorizationError(.canceled)), "e2ee_passkey_cancelled")
    XCTAssertEqual(E2EEPasskey.errorCode(for: ASAuthorizationError(.failed)), "e2ee_passkey_failed")
    XCTAssertEqual(E2EEPasskey.errorCode(for: URLError(.timedOut)), "e2ee_passkey_failed")
    if #available(iOS 18.0, *) {
      XCTAssertEqual(E2EEPasskey.errorCode(for: ASAuthorizationError(.matchedExcludedCredential)), "e2ee_passkey_exists")
    }
  }

  @MainActor
  func testRecoveryErrorsNeverShowAReachableCodeRaw() throws {
    XCTAssertNil(E2EERecoveryMessage.text(code: "e2ee_passkey_cancelled"))
    XCTAssertNil(E2EERecoveryMessage.text(code: "e2ee_recovery_file_cancelled"))
    let codes = [
      "e2ee_recovery_file_failed", "e2ee_recovery_file_unreadable", "e2ee_recovery_file_unproven", "e2ee_recovery_file_exists", "e2ee_cloud_unavailable",
      "e2ee_passkey_busy", "e2ee_passkey_exists", "e2ee_passkey_failed", "e2ee_passkey_invalid_args",
      "e2ee_passkey_invalid_rp", "e2ee_recovery_prf-unavailable", "e2ee_recovery_missing",
      "e2ee_recovery_workspace_not_backed_up", "e2ee_recovery_authentication", "e2ee_recovery_decrypt_failed",
      "e2ee_recovery_invalid_input", "e2ee_recovery_pending", "e2ee_recovery_replacing", "e2ee_recovery_conflict",
      "e2ee_recovery_rollback", "e2ee_recovery_storage", "e2ee_recovery_last_method", "e2ee_recovery_workspace_missing", "e2ee_workspace_locked", "timeout",
    ]
    for code in codes {
      let text = try XCTUnwrap(E2EERecoveryMessage.text(code: code))
      XCTAssertFalse(text.contains(code), code)
      XCTAssertFalse(text.hasPrefix("e2ee."), "missing string for \(code)")
    }
    XCTAssertNotEqual(
      E2EERecoveryMessage.text(code: "e2ee_recovery_missing"),
      E2EERecoveryMessage.text(code: "e2ee_recovery_workspace_not_backed_up")
    )
    // A thrown runtime failure carries its code apart from its "code: detail" description.
    XCTAssertEqual(
      E2EERecoveryMessage.text(for: DataRuntime.failure("timeout", "e2eeRecovery")),
      E2EERecoveryMessage.text(code: "timeout")
    )
  }

  @MainActor
  func testARecoveryFileCountsOnlyWhenTheSavedCopyIsIdentical() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).lody-recovery")
    defer { try? FileManager.default.removeItem(at: url) }
    let file = Data("recovery".utf8)
    XCTAssertFalse(E2EERecoveryFileSaver.holds(file, at: url), "nothing was saved")
    try Data("recover".utf8).write(to: url)
    XCTAssertFalse(E2EERecoveryFileSaver.holds(file, at: url), "cut short")
    try file.write(to: url)
    XCTAssertTrue(E2EERecoveryFileSaver.holds(file, at: url))

    let withoutPage = await E2EERecoveryFileSaver().execute(
      .init(fileName: "a.lody-recovery", dataBase64: file.base64EncodedString())
    )
    XCTAssertEqual(withoutPage, .init(ok: false, errorCode: "e2ee_recovery_file_failed"))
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

  @MainActor
  func testPairingPollStopsOnEveryFinalStatusAndNeverApproves() {
    for status in ["sending", "pending", "awaiting_approval", "awaiting_keys", "approved"] {
      XCTAssertNil(E2EEPairingOutcome.of(.requester, status: status, errorCode: nil), status)
    }
    for status in ["awaiting_requester", "request_received", "approved", "completed"] {
      XCTAssertNil(E2EEPairingOutcome.of(.approver, status: status, errorCode: nil), status)
    }
    XCTAssertEqual(E2EEPairingOutcome.of(.requester, status: "completed", errorCode: nil), .joined)
    XCTAssertEqual(E2EEPairingOutcome.of(.requester, status: "rejected", errorCode: nil), .declined)
    for status in ["locked", "revoked", "error", "upgrade_required", "expired", "cancelled"] {
      guard case .failed(let text, _) = E2EEPairingOutcome.of(.requester, status: status, errorCode: "missing_key") else {
        XCTFail("\(status) kept polling")
        continue
      }
      XCTAssertFalse(text.contains("missing_key"))
      XCTAssertFalse(text.hasPrefix("e2ee."))
    }
  }

  @MainActor
  func testScanningSubmitsAJoinRequestButDoesNotApproveADevice() async {
    let requester = E2EEPairingModel(previewMode: true)
    requester.scan(.requester)
    XCTAssertFalse(requester.scanned("https://example.com"))
    XCTAssertTrue(requester.showScanner, "Another QR code must not close the scanner")
    XCTAssertFalse(requester.isJoining)
    XCTAssertTrue(requester.scanned("lody://pair/7H4K9M2PQ8R5S3T6V1W4X9Y2Z5A8"))
    XCTAssertFalse(requester.showScanner)
    await waitUntilIdle(requester)
    XCTAssertEqual(requester.status, "awaiting_approval")
    XCTAssertTrue(requester.isJoining)

    let approver = E2EEPairingModel(initialMode: .approver, previewMode: true)
    approver.scannerTarget = .approver
    XCTAssertTrue(approver.scanned("lody://pair/7H4K9M2PQ8R5S3T6V1W4X9Y2Z5A8"))
    await waitUntilIdle(approver)
    XCTAssertEqual(approver.status, "request_received")
    XCTAssertNil(approver.outcome)
    let params = approver.decisionParams(sessionId: "lookup", approve: true)
    XCTAssertEqual(params.pairingSessionId, "lookup")
    XCTAssertEqual(params.pairingCode, "7H4K9M2PQ8R5S3T6V1W4X9Y2Z5A8")
    XCTAssertEqual(E2EEPairingQRPayload.payload(for: params.pairingCode), "lody://pair/7H4K9M2PQ8R5S3T6V1W4X9Y2Z5A8")
    approver.decideApprover(approve: true)
    await waitUntilIdle(approver)
    XCTAssertEqual(approver.outcome, .approved)
  }

  @MainActor
  func testScanningANewDevicesCodeGoesOnToItsApproval() async {
    let code = "7H4K9M2PQ8R5S3T6V1W4X9Y2Z5A8"
    var started: [RuntimeContract.E2eePairStartParams] = []
    func scanning(open workspace: String?, scope: String? = nil) async -> E2EEPairingModel {
      started = []
      let model = E2EEPairingModel(workspaceId: scope, previewMode: false)
      model.openEncryptedWorkspace = { workspace }
      model.withdrawUnstarted = { _, _ in XCTFail("Nothing was sent, so nothing is withdrawn") }
      model.performPairStart = { params in
        started.append(params)
        guard params.mode == .approver else { throw DataRuntime.failure("e2ee_pairing_shown_by_new_device", "") }
        return .init(pairingSessionId: "lookup", status: "request_received", deviceLabel: "New Mac")
      }
      model.scan(.requester)
      XCTAssertTrue(model.scanned("lody://pair/\(code)"))
      for _ in 0..<100 where model.isBusy || (workspace != nil && started.count < 2) { await Task.yield() }
      await waitUntilIdle(model)
      return model
    }

    let model = await scanning(open: "ws-open")
    XCTAssertEqual(started.map(\.mode), [.requester, .approver])
    XCTAssertNil(started.first?.workspaceId, "The join still covers every encrypted workspace")
    XCTAssertEqual(started.last?.workspaceId, "ws-open")
    XCTAssertEqual(started.last?.pairingCode, code)
    XCTAssertEqual(model.mode, .approver)
    XCTAssertEqual(model.status, "request_received")
    XCTAssertEqual(model.peerDeviceLabel, "New Mac")
    XCTAssertNil(model.errorMessage)
    XCTAssertNil(model.outcome, "Scanning must not approve the device")
    XCTAssertEqual(model.decisionParams(sessionId: "lookup", approve: true).workspaceId, "ws-open")
    model.closed()

    // Without an open encrypted workspace, or for another one, it says what is needed instead.
    let locked = await scanning(open: nil)
    XCTAssertEqual(started.count, 1)
    XCTAssertEqual(locked.mode, .requester)
    XCTAssertNotNil(locked.errorMessage)
    XCTAssertFalse(locked.isJoining)
    locked.closed()
  }

  @MainActor
  func testAUsedPairingCodeAsksForANewOneInsteadOfARetry() {
    let model = E2EEPairingModel(previewMode: true)
    model.codeInput = "7H4K9M2PQ8R5S3T6V1W4X9Y2Z5A8"
    model.attemptFailed(DataRuntime.failure("timeout", ""))
    XCTAssertNotNil(model.errorMessage)
    XCTAssertFalse(model.codeInput.isEmpty, "A lost connection can be tried again with the same code")
    model.attemptFailed(DataRuntime.failure("e2ee_account_pairing_conflict", ""))
    guard case .failed(let text, canCheckAgain: false)? = model.outcome else { return XCTFail("The used code has no result") }
    XCTAssertFalse(text.contains("conflict"))
    XCTAssertEqual(model.codeInput, "")
    XCTAssertFalse(model.isJoining)
  }

  @MainActor
  func testAChangedRequestCannotBeApprovedAgain() async {
    let model = E2EEPairingModel(initialMode: .approver, previewMode: true)
    model.scannerTarget = .approver
    XCTAssertTrue(model.scanned("lody://pair/7H4K9M2PQ8R5S3T6V1W4X9Y2Z5A8"))
    await waitUntilIdle(model)
    model.attemptFailed(DataRuntime.failure("e2ee_pairing_tampered", ""))
    guard case .failed(let text, canCheckAgain: false)? = model.outcome else { return XCTFail("The request can still be approved") }
    XCTAssertFalse(text.contains("tampered"))
  }

  @MainActor
  func testLeavingAJoinWithdrawsItsRequestOnce() async {
    final class Withdrawn { var ids: [String] = [] }
    let code = "lody://pair/7H4K9M2PQ8R5S3T6V1W4X9Y2Z5A8"
    let withdrawn = Withdrawn()
    let model = E2EEPairingModel(previewMode: true)
    model.withdrawRequest = { withdrawn.ids.append($0) }
    XCTAssertTrue(model.scanned(code))
    await waitUntilIdle(model)
    XCTAssertTrue(model.scanned(code))
    await waitUntilIdle(model)
    XCTAssertEqual(withdrawn.ids, [], "Scanning the same code again goes on with the same request")
    model.startRequesterShowingCode()
    await waitUntilIdle(model)
    XCTAssertEqual(withdrawn.ids, ["preview-m1"])
    model.closed()
    XCTAssertEqual(withdrawn.ids, ["preview-m1", "preview-req-shows"])

    // Closed while the request was still being sent.
    let sending = E2EEPairingModel(previewMode: true)
    sending.withdrawRequest = { withdrawn.ids.append($0) }
    withdrawn.ids = []
    XCTAssertTrue(sending.scanned(code))
    sending.closed()
    await waitUntilIdle(sending)
    XCTAssertEqual(withdrawn.ids, ["preview-m1"])
  }

  @MainActor
  func testClosingAfterPairStartTimeoutWithdrawsRequest() async {
    let qr = "lody://pair/7H4K9M2PQ8R5S3T6V1W4X9Y2Z5A8"
    let expectedCode = "7H4K9M2PQ8R5S3T6V1W4X9Y2Z5A8"
    var withdrawn: [(attemptId: String?, pairingCode: String?)] = []
    var startAttemptIds: [String?] = []

    let model = E2EEPairingModel(previewMode: false)
    model.performPairStart = { params in
      startAttemptIds.append(params.attemptId)
      throw DataRuntime.failure("timeout", "e2eePairStart")
    }
    model.withdrawUnstarted = { attemptId, pairingCode in
      withdrawn.append((attemptId, pairingCode))
    }

    // Timeout leaves the code retryable while the page stays open.
    XCTAssertTrue(model.scanned(qr))
    await waitUntilIdle(model)
    XCTAssertFalse(model.isJoining)
    XCTAssertNotNil(model.errorMessage)
    XCTAssertTrue(withdrawn.isEmpty)

    // Retrying the same code must not withdraw before closing.
    model.startRequester()
    await waitUntilIdle(model)
    XCTAssertTrue(withdrawn.isEmpty)

    // Closing the page after timeout withdraws the latest attempt once.
    model.closed()
    model.closed()
    XCTAssertEqual(withdrawn.count, 1)
    XCTAssertEqual(withdrawn[0].attemptId, startAttemptIds.last ?? nil)
    XCTAssertEqual(withdrawn[0].pairingCode, expectedCode)

    // Timed-out requester-shows attempt also withdraws when closed or replaced.
    withdrawn.removeAll()
    startAttemptIds.removeAll()
    let showing = E2EEPairingModel(previewMode: false)
    showing.performPairStart = { params in
      startAttemptIds.append(params.attemptId)
      throw DataRuntime.failure("timeout", "e2eePairStart")
    }
    showing.withdrawUnstarted = { attemptId, pairingCode in
      withdrawn.append((attemptId, pairingCode))
    }
    showing.startRequesterShowingCode()
    await waitUntilIdle(showing)
    XCTAssertTrue(withdrawn.isEmpty)
    showing.closed()
    XCTAssertEqual(withdrawn.count, 1)
    XCTAssertEqual(withdrawn[0].attemptId, startAttemptIds[0])
    XCTAssertNil(withdrawn[0].pairingCode)

    // Closing while start is still in flight withdraws immediately without duplicating on timeout.
    withdrawn.removeAll()
    startAttemptIds.removeAll()
    let inFlight = E2EEPairingModel(previewMode: false)
    var continuation: CheckedContinuation<RuntimeContract.E2eePairStartResult, Error>?
    inFlight.performPairStart = { params in
      startAttemptIds.append(params.attemptId)
      return try await withCheckedThrowingContinuation { cont in
        continuation = cont
      }
    }
    inFlight.withdrawUnstarted = { attemptId, pairingCode in
      withdrawn.append((attemptId, pairingCode))
    }
    XCTAssertTrue(inFlight.scanned(qr))
    for _ in 0..<20 where continuation == nil { await Task.yield() }
    XCTAssertNotNil(continuation)
    inFlight.closed()
    XCTAssertEqual(withdrawn.count, 1)
    continuation?.resume(throwing: DataRuntime.failure("timeout", "e2eePairStart"))
    await waitUntilIdle(inFlight)
    XCTAssertEqual(withdrawn.count, 1)
  }

  func testOnlyALodyPairingQRCodeIsRead() {
    let code = "7H4K9M2PQ8R5S3T6V1W4X9Y2Z5A8"
    XCTAssertEqual(E2EEPairingQRPayload.code(in: "lody://pair/" + code), code)
    XCTAssertEqual(E2EEPairingQRPayload.code(in: "LODY://PAIR/7h4k-9m2p-q8r5-s3t6-v1w4-x9y2-z5a8\n"), code)
    for other in ["", code, "https://lody.ai/pair/" + code, "lody://session/" + code, "lody://pair/", "lody://pair/7H4K",
                  "lody://pair/" + code + "0", "lody://pair/" + code.replacingOccurrences(of: "7", with: "U")] {
      XCTAssertNil(E2EEPairingQRPayload.code(in: other), other)
    }
  }

  func testScannerExplainsEveryMissingCamera() {
    XCTAssertEqual(E2EEScannerAccess.of(.authorized, hasCamera: true), .allowed)
    XCTAssertEqual(E2EEScannerAccess.of(.notDetermined, hasCamera: true), .asking)
    XCTAssertEqual(E2EEScannerAccess.of(.denied, hasCamera: true), .denied)
    XCTAssertEqual(E2EEScannerAccess.of(.restricted, hasCamera: true), .restricted)
    XCTAssertEqual(E2EEScannerAccess.of(.authorized, hasCamera: false), .unavailable)
    for access in [E2EEScannerAccess.denied, .restricted, .unavailable] {
      XCTAssertFalse((access.message ?? "").isEmpty)
    }
  }

  @MainActor
  func testScanToJoinConsumesPendingCodeOnceWithoutSubmitting() {
    let code = "7H4K9M2PQ8R5S3T6V1W4X9Y2Z5A8"
    E2EESessionStore.shared.receivePendingPairing(code: code)
    let scanner = E2EEPairingController(workspaceId: "ws", scansToJoin: true)
    XCTAssertNil(E2EESessionStore.shared.pendingPairing)
    XCTAssertEqual(scanner.model.codeInput, code)
    XCTAssertEqual(scanner.model.status, "idle")
    XCTAssertNil(scanner.model.pairingSessionId)
    XCTAssertTrue(E2EEPairingController(scansToJoin: true).model.codeInput.isEmpty)
  }

  @MainActor
  func testPreviewLeavesACodeFromASystemLinkAlone() {
    E2EESessionStore.shared.receivePendingPairing(code: "7H4K9M2PQ8R5S3T6V1W4X9Y2Z5A8")
    defer { _ = E2EESessionStore.shared.consumePendingPairing() }
    _ = E2EEPairingController(scansToJoin: true, previewMode: true)
    XCTAssertNotNil(E2EESessionStore.shared.pendingPairing)
  }

  @MainActor
  func testAPairingLinkOnlyFillsTheCode() async throws {
    let model = E2EEPairingModel(initialCode: "7H4K9M2PQ8R5S3T6V1W4X9Y2Z5A8", previewMode: true)
    model.appeared()
    try await Task.sleep(nanoseconds: 50_000_000)
    XCTAssertEqual(model.codeInput, "7H4K9M2PQ8R5S3T6V1W4X9Y2Z5A8")
    XCTAssertEqual(model.status, "idle")
    XCTAssertNil(model.pairingSessionId)
  }

  func testDeviceModelNameMapsSupportedModelsAndFallsBack() {
    XCTAssertEqual(DeviceModelName.marketingName(identifier: "iPhone11,2"), "iPhone XS")
    XCTAssertEqual(DeviceModelName.marketingName(identifier: "iPhone11,8"), "iPhone XR")
    XCTAssertEqual(DeviceModelName.marketingName(identifier: "iPhone12,1"), "iPhone 11")
    XCTAssertEqual(DeviceModelName.marketingName(identifier: "iPhone12,8"), "iPhone SE (2nd generation)")
    XCTAssertEqual(DeviceModelName.marketingName(identifier: "iPhone17,1"), "iPhone 16 Pro")
    XCTAssertEqual(DeviceModelName.marketingName(identifier: "iPad6,11"), "iPad (5th generation)")
    XCTAssertEqual(DeviceModelName.marketingName(identifier: "iPad13,4"), "iPad Pro (11-inch) (3rd generation)")
    XCTAssertEqual(DeviceModelName.marketingName(identifier: "iPad16,5"), "iPad Pro (13-inch) (M4)")
    XCTAssertEqual(DeviceModelName.marketingName(identifier: "iPhone99,1"), "iPhone99,1")
    XCTAssertEqual(DeviceModelName.marketingName(identifier: "iPad99,1"), "iPad99,1")
  }

  @MainActor
  func testMembersOffersRejoinOnlyToARevokedDevice() {
    let team = WorkspaceTeam(members: [], invitations: [])
    func ids(revoked: Bool) -> [String] {
      WorkspaceMembersSections.make(team, userId: "u", encrypted: true, busy: false, revoked: revoked).flatMap(\.rows).map(\.id)
    }
    XCTAssertFalse(ids(revoked: false).contains("e2ee-rejoin"))
    XCTAssertTrue(ids(revoked: true).contains("e2ee-rejoin"))
    XCTAssertTrue(ids(revoked: false).contains("e2ee-security"))

    let lockedFooter = WorkspaceMembersSections.make(team, userId: "u", encrypted: true, busy: false, unlocked: false).first?.footer ?? ""
    let unlockedFooter = WorkspaceMembersSections.make(team, userId: "u", encrypted: true, busy: false, unlocked: true).first?.footer ?? ""
    XCTAssertEqual(lockedFooter, WorkspaceMembersSections.text("encrypted"))
    XCTAssertEqual(unlockedFooter, WorkspaceMembersSections.text("encryptedUnlocked"))
  }

  @MainActor
  func testCanRemoveMemberEnforcesOwnerPolicyAndFailsClosed() {
    let owner = RuntimeContract.E2eeMemberSummary(accountId: "m-owner", role: .owner, deviceCount: 1, revoked: false)
    let admin = RuntimeContract.E2eeMemberSummary(accountId: "m-admin", role: .admin, deviceCount: 1, revoked: false)
    let member = RuntimeContract.E2eeMemberSummary(accountId: "m-member", role: .member, deviceCount: 1, revoked: false)
    let guest = RuntimeContract.E2eeMemberSummary(accountId: "m-guest", role: .guest, deviceCount: 1, revoked: false)
    let revokedMember = RuntimeContract.E2eeMemberSummary(accountId: "m-revoked", role: .member, deviceCount: 0, revoked: true)
    let revokedOwner = RuntimeContract.E2eeMemberSummary(accountId: "m-owner-2", role: .owner, deviceCount: 0, revoked: true)

    XCTAssertFalse(E2EESecuritySettingsModel.canRemoveMember(actor: nil, target: member))
    XCTAssertFalse(E2EESecuritySettingsModel.canRemoveMember(actor: revokedOwner, target: member))
    XCTAssertFalse(E2EESecuritySettingsModel.canRemoveMember(actor: member, target: guest))
    XCTAssertFalse(E2EESecuritySettingsModel.canRemoveMember(actor: guest, target: member))
    XCTAssertFalse(E2EESecuritySettingsModel.canRemoveMember(actor: admin, target: owner))
    XCTAssertFalse(E2EESecuritySettingsModel.canRemoveMember(actor: admin, target: admin))
    XCTAssertFalse(E2EESecuritySettingsModel.canRemoveMember(actor: admin, target: member))
    XCTAssertFalse(E2EESecuritySettingsModel.canRemoveMember(actor: owner, target: owner))
    XCTAssertFalse(E2EESecuritySettingsModel.canRemoveMember(actor: owner, target: revokedMember))
    XCTAssertTrue(E2EESecuritySettingsModel.canRemoveMember(actor: owner, target: admin))
    XCTAssertTrue(E2EESecuritySettingsModel.canRemoveMember(actor: owner, target: member))
    XCTAssertTrue(E2EESecuritySettingsModel.canRemoveMember(actor: owner, target: guest))
  }

  @MainActor
  func testMachineDisplayNameResolvesNameOrShortensId() {
    let uuid = "550e8400-e29b-41d4-a716-446655440000"
    XCTAssertEqual(
      E2EESecuritySettingsModel.machineDisplayName(for: uuid, in: [uuid: "MacBook Pro"]),
      "MacBook Pro"
    )
    XCTAssertEqual(
      E2EESecuritySettingsModel.machineDisplayName(for: uuid, in: [uuid: "   "]),
      "550e8400…"
    )
    XCTAssertEqual(
      E2EESecuritySettingsModel.machineDisplayName(for: uuid, in: [:]),
      "550e8400…"
    )
    XCTAssertEqual(
      E2EESecuritySettingsModel.machineDisplayName(for: "short-id", in: [:]),
      "short-id"
    )
  }

  @MainActor
  func testInviteJoinWaitingTransitionsAndLeave() async {
    var nextEvent = RuntimeContract.E2eeStateEvent(workspaceId: "ws-join", state: .awaitingApproval)
    var closedCount = 0
    var openedWorkspace: String?
    let service = E2EEInviteJoinService(
      join: { _ in
        RuntimeContract.E2eeInviteJoinResult(
          requestId: "req-1",
          workspaceId: "ws-join",
          status: "pending",
          safetyNumber: "12345 67890"
        )
      },
      status: { _ in nextEvent }
    )
    let prefilled = E2EEPendingInvite(workspace: "ws-join", inviteId: "invite-1", offerJson: nil, secret: "sec")
    var shouldOpenWorkspace = false
    let model = E2EEInviteJoinViewModel(pendingInvite: prefilled, service: service, pollIntervalNanoseconds: 0)
    model.openWorkspace = { workspaceId in
      guard shouldOpenWorkspace else { return false }
      openedWorkspace = workspaceId
      return true
    }
    model.closePage = { closedCount += 1 }
    XCTAssertTrue(model.hasPrefilledInvite)

    await model.submit()
    XCTAssertEqual(model.phase, .waiting(requestId: "req-1", workspaceId: "ws-join", safetyNumber: "12345 67890"))

    model.leaveWaiting()
    XCTAssertEqual(closedCount, 1)
    XCTAssertEqual(model.phase, .waiting(requestId: "req-1", workspaceId: "ws-join", safetyNumber: "12345 67890"))

    nextEvent = RuntimeContract.E2eeStateEvent(workspaceId: "ws-join", state: .awaitingKeys)
    await model.refreshStatus()
    XCTAssertEqual(model.phase, .awaitingKeys(workspaceId: "ws-join", safetyNumber: "12345 67890"))

    nextEvent = RuntimeContract.E2eeStateEvent(workspaceId: "ws-join", state: .unlocked)
    await model.refreshStatus()
    XCTAssertEqual(model.phase, .approved(workspaceId: "ws-join"))

    // If workspace list refresh fails or workspace isn't listed yet, stay on .approved with an error.
    await model.openApprovedWorkspace()
    XCTAssertNil(openedWorkspace)
    XCTAssertEqual(model.phase, .approved(workspaceId: "ws-join"))
    XCTAssertNotNil(model.errorMessage)

    shouldOpenWorkspace = true
    await model.openApprovedWorkspace()
    XCTAssertEqual(openedWorkspace, "ws-join")
    XCTAssertNil(model.errorMessage)

    model.resetToForm()
    XCTAssertEqual(model.phase, .form)
    XCTAssertFalse(model.hasPrefilledInvite)
    XCTAssertEqual(model.inviteLinkInput, "")
  }

  @MainActor
  func testInviteJoinRefreshErrorKeepsWaitingAndRevokedResets() async {
    struct ProbeError: Error {}
    let service = E2EEInviteJoinService(
      join: { _ in
        RuntimeContract.E2eeInviteJoinResult(
          requestId: "req-2",
          workspaceId: "ws-join",
          status: "pending",
          safetyNumber: "99999 00000"
        )
      },
      status: { _ in throw ProbeError() }
    )
    let model = E2EEInviteJoinViewModel(pendingInvite: nil, service: service, pollIntervalNanoseconds: 0)
    model.inviteLinkInput = "invite-token"
    await model.submit()
    await model.refreshStatus()
    XCTAssertEqual(model.phase, .waiting(requestId: "req-2", workspaceId: "ws-join", safetyNumber: "99999 00000"))
    XCTAssertNotNil(model.errorMessage)

    model.applyStatusEvent(RuntimeContract.E2eeStateEvent(workspaceId: "ws-join", state: .revoked))
    XCTAssertEqual(model.phase, .revoked(workspaceId: "ws-join"))
    model.resetToForm()
    XCTAssertEqual(model.phase, .form)
    XCTAssertNil(model.errorMessage)
  }

  @MainActor
  func testInviteJoinShowsRejectedAndExpiredStatesFromClaimReason() async {
    let service = E2EEInviteJoinService(
      join: { _ in
        RuntimeContract.E2eeInviteJoinResult(
          requestId: "req-reject",
          workspaceId: "ws-join",
          status: "pending",
          safetyNumber: "11111 22222"
        )
      },
      status: { workspaceId in
        RuntimeContract.E2eeStateEvent(
          workspaceId: workspaceId,
          state: .revoked,
          reason: "member_join_rejected"
        )
      }
    )
    let model = E2EEInviteJoinViewModel(pendingInvite: nil, service: service, pollIntervalNanoseconds: 0)
    model.inviteLinkInput = "invite-token"
    await model.submit()
    await model.refreshStatus()
    XCTAssertEqual(model.phase, .rejected(workspaceId: "ws-join", expired: false))
    XCTAssertNil(model.errorMessage)

    model.resetToForm()
    model.inviteLinkInput = "invite-token-2"
    await model.submit()
    model.applyStatusEvent(
      RuntimeContract.E2eeStateEvent(
        workspaceId: "ws-join",
        state: .revoked,
        reason: "member_join_expired"
      )
    )
    XCTAssertEqual(model.phase, .rejected(workspaceId: "ws-join", expired: true))
  }

  @MainActor
  func testApprovalCreateInviteAlwaysUsesMemberRoleAndSurfacesSeatBillingNotice() async {
    var createdRoles: [RuntimeContract.E2eeInviteCreateParamsRole] = []
    let billedPreview = RuntimeContract.E2eeSeatBillingPreview(
      status: .billed,
      interval: .month,
      unitAmount: 1500,
      proratedAmount: 750,
      seatCount: 3,
      nextSeatCount: 4,
      currency: "USD"
    )
    let service = E2EEApprovalService(
      listPending: { _ in
        .init(
          requests: [
            .init(
              requestId: "req-1",
              accountId: "acc-1",
              memberName: "Alice",
              memberEmail: "alice@example.test",
              macStatus: .verified,
              safetyNumber: "12345 67890",
              createdAt: 1_700_000_000_000,
              expiresAt: 1_700_600_000_000
            )
          ],
          seatPreview: billedPreview
        )
      },
      createInvite: { params in
        createdRoles.append(params.role)
        return .init(
          invitationId: "inv-1",
          inviteUrl: "https://lody.ai/join/inv-1",
          shareSecret: "secret",
          expiresAt: 1_700_600_000_000
        )
      },
      decide: { _ in .init(ok: true, status: "approved") }
    )

    let model = E2EEApprovalViewModel(workspaceId: "ws-approval", service: service)
    await model.load()
    XCTAssertEqual(model.seatPreview, billedPreview)
    XCTAssertNotNil(model.seatBillingNotice)

    await model.createInvite()
    XCTAssertEqual(createdRoles, [.member])

    model.seatPreview = RuntimeContract.E2eeSeatBillingPreview(status: .notBilled)
    XCTAssertNil(model.seatBillingNotice)
  }

  @MainActor
  func testApprovalNamesTheBillThatCarriesTheProratedSeat() {
    let model = E2EEApprovalViewModel(workspaceId: "ws-due", service: .live)
    let invoiceAt = 1_800_000_000_000.0
    model.seatPreview = .init(
      status: .billed, interval: .month, unitAmount: 2000, proratedAmount: 973, invoiceAt: invoiceAt, currency: "usd"
    )
    let date = Date(timeIntervalSince1970: invoiceAt / 1000).formatted(date: .abbreviated, time: .omitted)
    XCTAssertTrue(model.seatDueNotice?.contains("9.73") == true)
    XCTAssertTrue(model.seatDueNotice?.contains(date) == true)

    // Without a date the two intervals end up on different bills.
    model.seatPreview?.invoiceAt = nil
    let monthly = model.seatDueNotice
    model.seatPreview?.interval = .year
    XCTAssertNotNil(monthly)
    XCTAssertNotEqual(model.seatDueNotice, monthly)

    model.seatPreview?.proratedAmount = nil
    XCTAssertNil(model.seatDueNotice)
  }

  @MainActor
  func testApprovalWaitsUntilThePaymentProblemIsSolved() async {
    let request = RuntimeContract.E2eePendingJoinRequest(
      requestId: "req-1",
      accountId: "acc-1",
      macStatus: .verified,
      safetyNumber: "12345 67890",
      createdAt: 1_700_000_000_000,
      expiresAt: 1_700_600_000_000
    )
    struct Refused: Error {}
    var paid = true
    var checked = false
    var decisions: [Bool] = []
    let model = E2EEApprovalViewModel(
      workspaceId: "ws-unpaid",
      service: E2EEApprovalService(
        listPending: { _ in
          .init(
            requests: [request],
            seatPreview: .init(
              status: .billed, interval: .month, unitAmount: 2000,
              paymentAction: paid || checked ? nil : .paymentRequired
            )
          )
        },
        createInvite: { _ in throw Refused() },
        decide: { params in
          decisions.append(params.approve)
          if params.approve && !checked { throw Refused() }
          return .init(ok: true, status: params.approve ? "approved" : "rejected")
        },
        refreshSeat: { _ in checked = true }
      )
    )
    await model.load()
    XCTAssertNil(model.paymentProblem)

    // The invoice became overdue while the page was open: the refusal brings up the reason.
    paid = false
    await model.approveVerified(request)
    XCTAssertEqual(decisions, [true])
    XCTAssertNotNil(model.paymentProblem)

    await model.approveVerified(request)
    XCTAssertEqual(decisions, [true])
    XCTAssertEqual(model.errorMessage, model.paymentProblem)

    await model.checkPayment()
    XCTAssertNil(model.paymentProblem)
    await model.approveVerified(request)
    XCTAssertEqual(decisions, [true, true])
  }

  @MainActor
  func testApprovalRefusesSomeoneWhilePaymentIsBlocked() async {
    let request = RuntimeContract.E2eePendingJoinRequest(
      requestId: "req-1",
      accountId: "acc-1",
      macStatus: .verified,
      safetyNumber: "12345 67890",
      createdAt: 1_700_000_000_000,
      expiresAt: 1_700_600_000_000
    )
    var decisions: [Bool] = []
    let model = E2EEApprovalViewModel(
      workspaceId: "ws-unpaid",
      service: E2EEApprovalService(
        listPending: { _ in
          .init(requests: [request], seatPreview: .init(status: .billed, paymentAction: .methodRequired))
        },
        createInvite: { _ in throw CancellationError() },
        decide: { params in
          decisions.append(params.approve)
          return .init(ok: true, status: "rejected")
        }
      )
    )
    await model.load()
    await model.reject(request)
    XCTAssertEqual(decisions, [false])
    XCTAssertTrue(model.requests.isEmpty)
  }

  @MainActor
  func testApprovalRefreshesSeatPreviewAfterApprovingFirstPendingMember() async {
    let req1 = RuntimeContract.E2eePendingJoinRequest(
      requestId: "req-1",
      accountId: "acc-1",
      memberName: "Alice",
      memberEmail: "alice@example.test",
      macStatus: .verified,
      safetyNumber: "11111 22222",
      createdAt: 1_700_000_000_000,
      expiresAt: 1_700_600_000_000
    )
    let req2 = RuntimeContract.E2eePendingJoinRequest(
      requestId: "req-2",
      accountId: "acc-2",
      memberName: "Bob",
      memberEmail: "bob@example.test",
      macStatus: .verified,
      safetyNumber: "33333 44444",
      createdAt: 1_700_000_100_000,
      expiresAt: 1_700_600_000_000
    )
    var approvedCount = 0
    let service = E2EEApprovalService(
      listPending: { _ in
        if approvedCount == 0 {
          return .init(
            requests: [req1, req2],
            seatPreview: .init(status: .notBilled)
          )
        }
        return .init(
          requests: [req2],
          seatPreview: .init(
            status: .billed,
            interval: .month,
            unitAmount: 1500,
            proratedAmount: 750,
            seatCount: 3,
            nextSeatCount: 4,
            currency: "USD"
          )
        )
      },
      createInvite: { _ in
        .init(
          invitationId: "inv-1",
          inviteUrl: "https://lody.ai/join/inv-1",
          shareSecret: "secret",
          expiresAt: 1_700_600_000_000
        )
      },
      decide: { params in
        if params.approve { approvedCount += 1 }
        return .init(ok: true, status: params.approve ? "approved" : "rejected")
      }
    )

    let model = E2EEApprovalViewModel(workspaceId: "ws-seat-refresh", service: service)
    await model.load()
    XCTAssertEqual(model.requests.count, 2)
    XCTAssertNil(model.seatBillingNotice)

    // Approving #1 consumes the last free seat -> seatPreview refreshes to .billed for #2!
    await model.approveVerified(req1)
    XCTAssertEqual(model.requests.map(\.requestId), ["req-2"])
    XCTAssertEqual(model.seatPreview?.status, .billed)
    XCTAssertNotNil(model.seatBillingNotice)
  }

  @MainActor
  func testANewLinkRefusesTheFailedRequestOnlyOnceItExists() async {
    let request = RuntimeContract.E2eePendingJoinRequest(
      requestId: "req-tampered",
      accountId: "acc-1",
      macStatus: .tampered,
      safetyNumber: "11111 22222",
      createdAt: 1_700_000_000_000,
      expiresAt: 1_700_600_000_000
    )
    var online = false
    var answers = false
    var invited: [String?] = []
    var approvals: [Bool] = []
    let model = E2EEApprovalViewModel(workspaceId: "ws", service: E2EEApprovalService(
      listPending: { _ in .init(requests: [request], seatPreview: .init(status: .notBilled)) },
      createInvite: { params in
        guard online else { throw URLError(.notConnectedToInternet) }
        invited.append(params.email)
        return .init(invitationId: "inv", inviteUrl: "https://lody.ai/join/inv", shareSecret: "s", expiresAt: 1)
      },
      decide: { params in
        guard answers else { throw URLError(.networkConnectionLost) }
        approvals.append(params.approve)
        return .init(ok: true, status: "rejected")
      }
    ))
    await model.load()
    model.emailInput = "someone-else@example.test"

    await model.replaceWithNewLink(request)
    XCTAssertEqual(model.requests.map(\.requestId), ["req-tampered"])
    XCTAssertEqual(approvals, [])
    XCTAssertNotNil(model.errorMessage)

    online = true
    await model.replaceWithNewLink(request)
    XCTAssertEqual(invited, [nil])
    XCTAssertEqual(model.requests.map(\.requestId), ["req-tampered"])
    XCTAssertNotNil(model.errorMessage)

    // Only the refusal is missing now, so trying again makes no second link.
    answers = true
    await model.replaceWithNewLink(request)
    XCTAssertEqual(model.generatedInviteURL, "https://lody.ai/join/inv")
    XCTAssertEqual(invited, [nil])
    XCTAssertEqual(approvals, [false])
    XCTAssertTrue(model.requests.isEmpty)
    XCTAssertEqual(model.emailInput, "someone-else@example.test")
  }

  func testLedgerHistorySparseRowsAndToggleCount() {
    let genesisHash = String(repeating: "a", count: 64)
    let headHash = String(repeating: "f", count: 64)
    let sparse = RuntimeContract.E2eeLedgerHistoryResult(
      workspaceId: "ws-sparse",
      genesisHash: genesisHash,
      headHash: headHash,
      totalLength: 15,
      records: [
        RuntimeContract.E2eeLedgerHistoryRecord(
          index: 0,
          hash: genesisHash,
          operationType: "genesis",
          actorLabel: "Alice",
          fields: []
        ),
        RuntimeContract.E2eeLedgerHistoryRecord(
          index: 13,
          hash: String(repeating: "d", count: 64),
          operationType: "checkpoint",
          actorLabel: "Alice",
          parentPosition: 12,
          fields: []
        ),
        RuntimeContract.E2eeLedgerHistoryRecord(
          index: 14,
          hash: headHash,
          operationType: "admitDevice",
          actorLabel: "Alice",
          deviceId: String(repeating: "2", count: 64),
          fields: []
        ),
      ],
      auditedFullHistory: false,
      stateDigest: String(repeating: "9", count: 64)
    )

    XCTAssertEqual(E2EELedgerHistory.toggleCountText(for: sparse), "3 / 15")
    XCTAssertTrue(E2EELedgerHistory.hasOmittedRecords(sparse))

    let rows = E2EELedgerHistory.rows(for: sparse)
    XCTAssertEqual(rows.count, 4)
    guard case .record(let first) = rows[0] else { return XCTFail("expected genesis record") }
    XCTAssertEqual(first.index, 0)
    guard case .omitted(let fromIdx, let toIdx) = rows[1] else { return XCTFail("expected omitted range") }
    XCTAssertEqual(fromIdx, 1)
    XCTAssertEqual(toIdx, 12)
    XCTAssertEqual(E2EELedgerHistory.omittedRangeLabel(fromIndex: fromIdx, toIndex: toIdx), "2–13")
    guard case .record(let fourteenth) = rows[2] else { return XCTFail("expected record 14") }
    XCTAssertEqual(fourteenth.index, 13)
    guard case .record(let fifteenth) = rows[3] else { return XCTFail("expected record 15") }
    XCTAssertEqual(fifteenth.index, 14)

    // Merging a verified full audit populates all 15 records and switches count to "15"
    let fullRecords = (0..<15).map { idx in
      RuntimeContract.E2eeLedgerHistoryRecord(
        index: idx,
        hash: idx == 0 ? genesisHash : (idx == 14 ? headHash : String(format: "%064x", idx + 1)),
        operationType: idx == 0 ? "genesis" : "publishEpoch",
        actorLabel: "Alice",
        epoch: idx,
        fields: []
      )
    }
    let audited = RuntimeContract.E2eeLedgerHistoryResult(
      workspaceId: "ws-sparse",
      genesisHash: genesisHash,
      headHash: headHash,
      totalLength: 15,
      records: fullRecords,
      auditedFullHistory: true,
      stateDigest: String(repeating: "9", count: 64)
    )
    let mergeResult = E2EELedgerHistory.mergeAudited(current: sparse, audited: audited)
    guard case .merged(let merged) = mergeResult else {
      return XCTFail("expected .merged, got \(mergeResult)")
    }
    XCTAssertEqual(merged.records.count, 15)
    XCTAssertEqual(E2EELedgerHistory.toggleCountText(for: merged), "15")
    XCTAssertFalse(E2EELedgerHistory.hasOmittedRecords(merged))
    XCTAssertEqual(E2EELedgerHistory.rows(for: merged).count, 15)
    // Audited records must override stale local records at the same index
    XCTAssertEqual(merged.records[13].operationType, "publishEpoch")

    // Server advanced to length 16 with current head at index 14 -> .advanced
    var advancedRecords = fullRecords
    let newHead = String(repeating: "e", count: 64)
    advancedRecords.append(
      RuntimeContract.E2eeLedgerHistoryRecord(
        index: 15,
        hash: newHead,
        operationType: "publishEpoch",
        actorLabel: "Alice",
        epoch: 15,
        fields: []
      )
    )
    let advancedAudited = RuntimeContract.E2eeLedgerHistoryResult(
      workspaceId: "ws-sparse",
      genesisHash: genesisHash,
      headHash: newHead,
      totalLength: 16,
      records: advancedRecords,
      auditedFullHistory: true
    )
    guard case .advanced(let advanced) = E2EELedgerHistory.mergeAudited(current: sparse, audited: advancedAudited) else {
      return XCTFail("expected .advanced when audited extends current head")
    }
    XCTAssertEqual(advanced.totalLength, 16)
    XCTAssertEqual(advanced.records.count, 16)
    XCTAssertEqual(
      E2EELedgerHistory.auditStateAfterMerge(result: .advanced(advanced), audited: advancedAudited),
      .verified(total: 16)
    )

    // Stale audit (length 15) arriving after view refreshed to length 16 merges prefix
    // but keeps auditState as .idle (never claims all 16 were verified).
    let refreshedSparse16 = RuntimeContract.E2eeLedgerHistoryResult(
      workspaceId: "ws-sparse",
      genesisHash: genesisHash,
      headHash: newHead,
      totalLength: 16,
      records: [
        sparse.records[0],
        sparse.records[2],
        advancedRecords[15],
      ],
      auditedFullHistory: false
    )
    let staleMerge = E2EELedgerHistory.mergeAudited(current: refreshedSparse16, audited: audited)
    guard case .merged(let mergedPrefix16) = staleMerge else {
      return XCTFail("expected .merged for stale prefix audit")
    }
    XCTAssertEqual(mergedPrefix16.totalLength, 16)
    XCTAssertEqual(mergedPrefix16.records.count, 16)
    XCTAssertEqual(
      E2EELedgerHistory.auditStateAfterMerge(result: staleMerge, audited: audited),
      .idle
    )

    // Mismatched head, state digest, or forked advancement must return .conflict
    var badHead = audited
    badHead.headHash = String(repeating: "0", count: 64)
    XCTAssertEqual(E2EELedgerHistory.mergeAudited(current: sparse, audited: badHead), .conflict)

    var badDigest = audited
    badDigest.stateDigest = String(repeating: "0", count: 64)
    XCTAssertEqual(E2EELedgerHistory.mergeAudited(current: sparse, audited: badDigest), .conflict)

    var forkedAdvanced = advancedAudited
    forkedAdvanced.records[14].hash = String(repeating: "0", count: 64)
    XCTAssertEqual(E2EELedgerHistory.mergeAudited(current: sparse, audited: forkedAdvanced), .conflict)

    // Empty fields: only expiresAt renders noExpiry; other empty fields render "—"
    XCTAssertEqual(
      E2EELedgerHistory.fieldDisplayValue(for: .init(key: "capabilities", value: "")),
      "—"
    )
    XCTAssertNotEqual(
      E2EELedgerHistory.fieldDisplayValue(for: .init(key: "expiresAt", value: "")),
      "—"
    )

    // Audit failure classification separates mismatch from network errors
    XCTAssertEqual(
      E2EELedgerHistory.classifyAuditFailureCode("e2ee_audit_state_conflict"),
      .mismatch(code: "e2ee_audit_state_conflict")
    )
    XCTAssertEqual(
      E2EELedgerHistory.classifyAuditFailureCode("e2ee_audit_fetch_failed"),
      .networkFailed
    )
  }

  @MainActor
  private func waitUntilIdle(_ model: E2EEPairingModel) async {
    for _ in 0..<100 where model.isBusy { await Task.yield() }
    XCTAssertFalse(model.isBusy)
  }
}
