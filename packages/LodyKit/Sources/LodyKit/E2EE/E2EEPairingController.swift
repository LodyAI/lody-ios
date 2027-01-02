import Combine
import LodyCore
import SwiftUI
import UIKit

/// How a pairing attempt ended. While it is `nil` the attempt is still running or waits for a decision.
enum E2EEPairingOutcome: Equatable {
  case joined
  /// Joined, except for the approved workspaces named here.
  case partlyJoined(unfinished: String)
  case approved
  /// Approved, except for the chosen workspaces named here. Allow can be tried again for them.
  case partlyApproved(unfinished: String)
  case declined
  case failed(String, canCheckAgain: Bool)

  /// Reads a poll reply. Only `completed` means this device has joined the workspace, and a poll
  /// never approves: `approved` is set by the person's own tap.
  static func of(_ mode: E2EEPairingModel.Mode, status: String, errorCode: String?) -> E2EEPairingOutcome? {
    switch status {
    case "completed" where mode == .requester:
      return .joined
    case "rejected", "declined":
      guard let errorCode else { return .declined }
      return .failed(E2EEPairingMessage.text(code: errorCode), canCheckAgain: false)
    case "expired", "cancelled":
      return .failed(E2EEPairingMessage.text(code: "e2ee_pairing_expired"), canCheckAgain: false)
    case "locked", "revoked", "upgrade_required", "error":
      return .failed(String(localized: "e2ee.pairing.error.cannotOpen", bundle: .lody), canCheckAgain: mode == .requester)
    default:
      return nil
    }
  }
}

/// Turns pairing error codes into text that says what to do next.
enum E2EEPairingMessage {
  static func text(for error: Error) -> String {
    text(code: (error as NSError).userInfo[DataRuntime.failureCodeKey] as? String)
  }

  /// The code itself was turned down, unlike a lost connection or a device that may not approve.
  static func refusesCode(_ code: String?) -> Bool {
    switch code {
    case "e2ee_account_pairing_conflict", "e2ee_pairing_tampered", "e2ee_pairing_expired", "e2ee_pairing_session_missing",
         "e2ee_pairing_workspace_not_in_request", "e2ee_account_mismatch":
      return true
    case let code?:
      return code.hasPrefix("e2ee_pairing_code_")
    case nil:
      return false
    }
  }

  static func text(code: String?) -> String {
    switch code {
    case "e2ee_pairing_expired", "e2ee_pairing_session_missing":
      return String(localized: "e2ee.pairing.error.expired", bundle: .lody)
    case "e2ee_pairing_workspace_not_in_request", "e2ee_account_mismatch", "e2ee_no_encrypted_workspaces",
         "e2ee_membership_not_found":
      return String(localized: "e2ee.pairing.error.otherWorkspace", bundle: .lody)
    case "e2ee_workspace_locked", "e2ee_workspace_required", "e2ee_approver_unauthorized", "e2ee_device_revoked",
         "e2ee_device_not_admitted":
      return String(localized: "e2ee.pairing.error.cannotApprove", bundle: .lody)
    case "e2ee_pairing_tampered":
      return String(localized: "e2ee.pairing.error.requestChanged", bundle: .lody)
    case "e2ee_account_pairing_conflict":
      return String(localized: "e2ee.pairing.error.codeUsed", bundle: .lody)
    case "e2ee_pairing_already_joined":
      return String(localized: "e2ee.pairing.error.alreadyJoined", bundle: .lody)
    case "e2ee_pairing_shown_by_new_device":
      return String(localized: "e2ee.pairing.error.needsApproval", bundle: .lody)
    case "timeout":
      return String(localized: "e2ee.recovery.error.timeout", bundle: .lody)
    case nil, "e2ee_cloud_failed", "e2ee_cloud_unavailable", "e2ee_cloud_busy", "convex_unavailable", "not_ready",
         "runtime_replaced":
      return String(localized: "e2ee.pairing.error.connection", bundle: .lody)
    case let code? where code.hasPrefix("e2ee_pairing_code_"):
      return String(localized: "e2ee.pairing.error.invalidCode", bundle: .lody)
    case let code?:
      return String(format: String(localized: "e2ee.recovery.error.unknown", bundle: .lody), code)
    }
  }
}

@MainActor
final class E2EEPairingModel: ObservableObject {
  enum Mode: String, CaseIterable {
    case requester
    case approver
  }

  @Published var mode: Mode {
    didSet { if mode != oldValue { updatePendingRefresh() } }
  }
  @Published var workspaceId: String?
  @Published var codeInput = ""
  @Published var approverCodeInput = ""
  @Published var pairingSessionId: String?
  @Published var generatedCode: String?
  @Published var qrPayload: String?
  @Published var requesterGeneratedCode: String?
  @Published var requesterQrPayload: String?
  @Published var copiedRequesterCode = false
  @Published var status = "idle"
  /// The side that owns `status`, `safetyNumber` and `outcome`; the other tab must not show them.
  @Published private(set) var sessionMode: Mode?
  @Published private(set) var outcome: E2EEPairingOutcome?
  @Published private(set) var isRevoked: Bool
  /// Approved workspaces that are still being added after another one was.
  @Published private(set) var unfinished: String?
  @Published var safetyNumber: String?
  @Published var peerDeviceLabel: String?
  @Published var isBusy = false
  @Published var errorMessage: String?
  /// Counts codes that were refused, so the page gives feedback once for each.
  @Published private(set) var refusedCodes = 0
  @Published var showScanner = false {
    didSet {
      if !showScanner { pendingAutoPairId = nil }
    }
  }
  @Published var scannerTarget: Mode = .requester
  @Published var copiedCode = false
  @Published var pendingAutoPairRequests: [RuntimeContract.E2eeAutoPairRecord] = []
  @Published var pendingManualPairRequests: [RuntimeContract.E2eeAccountPairingPendingSummary] = []
  @Published var pendingAutoPairId: String?

  struct OfferedWorkspace: Equatable, Identifiable {
    let id: String
    let name: String
  }
  /// The requested workspaces this device can let the other one into, once its request arrived.
  @Published private(set) var offered: [OfferedWorkspace]?
  @Published private(set) var chosen: Set<String> = []
  /// How many more it asks for that this device cannot open.
  @Published private(set) var otherWorkspaceCount = 0

  /// A join request was sent, or is being sent, and has no answer yet.
  var isJoining: Bool {
    sessionMode == .requester && outcome == nil && (isBusy || pairingSessionId != nil)
  }

  struct PairingWithdrawal: Equatable {
    var pairingSessionId: String?
    var attemptId: String?
    var pairingCode: String?
  }

  var openRecovery: () -> Void = {}
  var openWorkspace: (String) -> Void = { _ in }
  var withdrawRequest: @MainActor (String) -> Void
  var withdrawUnstarted: @MainActor (_ attemptId: String?, _ pairingCode: String?) -> Void
  var performPairStart: @MainActor (RuntimeContract.E2eePairStartParams) async throws -> RuntimeContract.E2eePairStartResult
  var performPairApprove: @MainActor (RuntimeContract.E2eePairApproveParams) async throws -> RuntimeContract.E2eePairApproveResult
  /// The open encrypted workspace, whose session approves another device.
  var openEncryptedWorkspace: @MainActor () -> String? = {
    let id = SessionSource.live.state.workspaceId
    return E2EESessionStore.shared.isUnlocked(id) ? id : nil
  }

  private let previewMode: Bool
  private var isVisible = false
  private var isClosed = false
  private var replacedWithdrawal: PairingWithdrawal?
  private var activeAttempt: (id: String, pairingCode: String?)?
  private var activePairingCode: String?
  private var inFlightWithdrawnAttemptId: String?
  private var joinedWorkspaceId: String?
  private var newDeviceCode: String?
  /// Set when a scan to join turned into an approval; `workspaceId` keeps the scope of the join.
  private var approvalWorkspaceId: String?
  private var approverWorkspaceId: String? { workspaceId ?? approvalWorkspaceId }
  private var pollTask: Task<Void, Never>?
  private var pendingTask: Task<Void, Never>?

  init(
    initialMode: Mode = .requester, workspaceId: String? = nil, initialCode: String? = nil, previewMode: Bool = false,
    isRevoked: Bool = false
  ) {
    self.isRevoked = isRevoked
    self.mode = initialMode
    self.workspaceId = workspaceId
    self.previewMode = previewMode
    withdrawRequest = { _ in }
    withdrawUnstarted = { _, _ in }
    performPairStart = { params in
      let runtime = try DataRuntime.requireCurrent()
      return try await runtime.performE2EE(
        RuntimeContract.Calls.E2eePairStart.self,
        params,
        timeout: RuntimeContract.Calls.E2eePairStart.timeout
      )
    }
    performPairApprove = { params in
      if previewMode { return .init(ok: true, status: params.approve ? "approved" : "rejected") }
      return try await DataRuntime.requireCurrent().performE2EE(
        RuntimeContract.Calls.E2eePairApprove.self,
        params,
        // Each more workspace is opened, read and signed on its own.
        timeout: RuntimeContract.Calls.E2eePairApprove.timeout + 30 * Double(max(0, (params.workspaceIds?.count ?? 1) - 1))
      )
    }
    withdrawRequest = { [weak self] sessionId in
      if !previewMode {
        Self.withdraw(pairingSessionId: sessionId, onCompleted: { [weak self] in
          guard let self, self.pairingSessionId == sessionId else { return }
          self.finish(.joined)
        })
      }
    }
    withdrawUnstarted = { [weak self] attemptId, pairingCode in
      if !previewMode {
        Self.withdraw(attemptId: attemptId, pairingCode: pairingCode, onCompleted: { [weak self] in
          guard let self, self.pairingSessionId == nil, self.outcome == nil else { return }
          self.finish(.joined)
        })
      }
    }
    if let initialCode, !initialCode.isEmpty {
      self.codeInput = initialCode
    }
    if previewMode && initialMode == .approver {
      let sample = "7H4K-9M2P-Q8R5-S3T6-V1W4-X9Y2-Z5A8"
      self.generatedCode = sample
      self.qrPayload = "lody://pair/7H4K9M2PQ8R5S3T6V1W4X9Y2Z5A8"
      self.pairingSessionId = "preview-pair-session"
      self.status = "awaiting_requester"
    }
  }

  deinit {
    pollTask?.cancel()
    pendingTask?.cancel()
  }

  func appeared() {
    isVisible = true
    refreshRevoked()
    updatePendingRefresh()
    if pollTask == nil, !isBusy, sessionMode != nil, outcome == nil, status != "request_received" { startPollLoop() }
  }

  func disappeared() {
    isVisible = false
    stopPolling()
    updatePendingRefresh()
  }

  /// The page is gone for good, so the computer must not go on offering to allow this device.
  func closed() {
    isClosed = true
    stopPolling()
    guard let target = openWithdrawal else { return }
    if isBusy, target.pairingSessionId == nil, let attemptId = target.attemptId {
      inFlightWithdrawnAttemptId = attemptId
      if !previewMode { withdrawUnstarted(attemptId, target.pairingCode) }
    } else {
      activeAttempt = nil
      activePairingCode = nil
      performWithdrawal(target)
    }
  }

  /// A join request this device sent and could still finish or time out while unconfirmed.
  private var openWithdrawal: PairingWithdrawal? {
    guard sessionMode == .requester else { return nil }
    switch outcome {
    case nil, .failed(_, canCheckAgain: true)?:
      if let pairingSessionId { return PairingWithdrawal(pairingSessionId: pairingSessionId) }
      if let activeAttempt {
        return PairingWithdrawal(attemptId: activeAttempt.id, pairingCode: activeAttempt.pairingCode)
      }
      return nil
    default: return nil
    }
  }

  private func performWithdrawal(_ target: PairingWithdrawal) {
    if let id = target.pairingSessionId {
      withdrawRequest(id)
    } else if target.attemptId != nil || target.pairingCode != nil {
      withdrawUnstarted(target.attemptId, target.pairingCode)
    }
  }

  private static func withdraw(
    pairingSessionId: String? = nil,
    attemptId: String? = nil,
    pairingCode: String? = nil,
    onCompleted: (@MainActor () -> Void)? = nil
  ) {
    Task { @MainActor in
      if let reply = try? await DataRuntime.current?.performE2EE(
        RuntimeContract.Calls.E2eePairApprove.self,
        RuntimeContract.E2eePairApproveParams(
          pairingSessionId: pairingSessionId,
          pairingCode: pairingCode,
          attemptId: attemptId,
          approve: false
        ),
        timeout: RuntimeContract.Calls.E2eePairApprove.timeout
      ), reply.ok, reply.status == "completed" {
        onCompleted?()
      }
    }
  }

  func openJoinedWorkspace() {
    if let joinedWorkspaceId { openWorkspace(joinedWorkspaceId) }
  }

  private func refreshRevoked() {
    guard !previewMode, let workspaceId else { return }
    isRevoked = E2EESessionStore.shared.state(for: workspaceId)?.kind == .revoked
  }

  func scan(_ target: Mode, autoPairId: String? = nil) {
    pendingAutoPairId = target == .approver ? autoPairId : nil
    scannerTarget = target
    showScanner = true
  }

  /// Scanning sends the join request, or looks up the new device's request. It never approves one.
  /// Returns false for any other QR code, and the scanner stays open.
  func scanned(_ payload: String) -> Bool {
    guard let code = E2EEPairingQRPayload.code(in: payload) else { return false }
    let selectedAutoPairId = scannerTarget == .approver ? pendingAutoPairId : nil
    showScanner = false
    if scannerTarget == .approver {
      approverCodeInput = code
      startApproverWithCode(autoPairId: selectedAutoPairId)
    } else {
      pendingAutoPairId = nil
      codeInput = code
      startRequester()
    }
    return true
  }

  func checkAgain() {
    outcome = nil
    startPollLoop()
  }

  private static func normalizedPairingCode(_ raw: String?) -> String? {
    guard let raw else { return nil }
    if let extracted = E2EEPairingQRPayload.code(in: raw) { return extracted }
    let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      .replacingOccurrences(of: "-", with: "")
      .uppercased()
    return cleaned.isEmpty ? nil : cleaned
  }

  private func sameAttempt(_ previous: PairingWithdrawal, mode: Mode, pairingCode: String?) -> Bool {
    guard mode == .requester, let newCode = Self.normalizedPairingCode(pairingCode) else { return false }
    let previousCode = Self.normalizedPairingCode(previous.pairingCode ?? activePairingCode)
    return previousCode != nil && previousCode == newCode
  }

  /// A new attempt replaces the old one, so a late reply for another device cannot be shown.
  private func begin(_ mode: Mode, pairingCode: String? = nil) {
    stopPolling()
    if let previous = openWithdrawal, !sameAttempt(previous, mode: mode, pairingCode: pairingCode) {
      replacedWithdrawal = previous
    } else {
      replacedWithdrawal = nil
    }
    inFlightWithdrawnAttemptId = nil
    isBusy = true
    errorMessage = nil
    outcome = nil
    unfinished = nil
    sessionMode = mode
    pairingSessionId = nil
    pendingAutoPairId = nil
    safetyNumber = nil
    peerDeviceLabel = nil
    offered = nil
    status = "idle"
    if mode == .requester {
      activeAttempt = (UUID().uuidString, pairingCode)
      activePairingCode = pairingCode
      requesterGeneratedCode = nil
      requesterQrPayload = nil
    } else {
      activeAttempt = nil
      activePairingCode = nil
      generatedCode = nil
      qrPayload = nil
    }
  }

  /// The new attempt has its answer. Scanning the same code again goes on with the same request.
  private func started() {
    isBusy = false
    if let replaced = replacedWithdrawal,
       replaced.pairingSessionId == nil || replaced.pairingSessionId != pairingSessionId {
      performWithdrawal(replaced)
    }
    replacedWithdrawal = nil
    if isClosed {
      if let pairingSessionId {
        if inFlightWithdrawnAttemptId == nil || previewMode {
          withdrawRequest(pairingSessionId)
        }
      } else if let attempt = activeAttempt, attempt.id != inFlightWithdrawnAttemptId {
        withdrawUnstarted(attempt.id, attempt.pairingCode)
      }
      activeAttempt = nil
      activePairingCode = nil
    }
    let code = newDeviceCode
    newDeviceCode = nil
    if let code, !isClosed { reviewNewDevice(code) }
  }

  /// Goes on from a scan to join to the new device's request. It still waits for Allow.
  private func reviewNewDevice(_ code: String) {
    guard let open = openEncryptedWorkspace(), workspaceId == nil || workspaceId == open else { return }
    approvalWorkspaceId = open
    errorMessage = nil
    codeInput = ""
    mode = .approver
    approverCodeInput = code
    startApproverWithCode()
  }

  /// Some failures end the attempt: the code was used, or the request is gone or was replaced.
  /// Trying again cannot work then, so the page drops the code and asks for a new one.
  func attemptFailed(_ error: Error) {
    let code = (error as NSError).userInfo[DataRuntime.failureCodeKey] as? String
    let text = E2EEPairingMessage.text(code: code)
    if E2EEPairingMessage.refusesCode(code) { refusedCodes += 1 }
    switch code {
    case "e2ee_account_pairing_conflict", "e2ee_pairing_tampered", "e2ee_pairing_expired", "e2ee_pairing_session_missing":
      activeAttempt = nil
      activePairingCode = nil
      finish(.failed(text, canCheckAgain: false))
    case let c? where c.hasPrefix("e2ee_pairing_code_"):
      activeAttempt = nil
      activePairingCode = nil
      errorMessage = text
    case "e2ee_pairing_shown_by_new_device":
      // The code asks to join, so it can only be approved; `started` goes on with that.
      newDeviceCode = Self.normalizedPairingCode(activePairingCode)
      activeAttempt = nil
      activePairingCode = nil
      errorMessage = text
    case "not_ready", "e2ee_unauthenticated", "e2ee_no_encrypted_workspaces", "e2ee_membership_not_found",
         "e2ee_pairing_already_joined", "e2ee_pairing_cancelled":
      activeAttempt = nil
      activePairingCode = nil
      errorMessage = text
    default:
      errorMessage = text
    }
  }

  private func finish(_ outcome: E2EEPairingOutcome) {
    stopPolling()
    self.outcome = outcome
    unfinished = nil
    switch outcome {
    case .failed(_, canCheckAgain: true), .partlyApproved: return
    default: break
    }
    activePairingCode = nil
    pendingAutoPairId = nil
    codeInput = ""
    approverCodeInput = ""
    generatedCode = nil
    qrPayload = nil
    requesterGeneratedCode = nil
    requesterQrPayload = nil
    switch outcome {
    case .joined, .partlyJoined: isRevoked = false
    case .approved, .partlyApproved, .declined, .failed: break
    }
  }

  func stopPolling() {
    pollTask?.cancel()
    pollTask = nil
  }

  /// New requests can arrive at any time, so they reload while the approving side is on screen.
  private func updatePendingRefresh() {
    pendingTask?.cancel()
    pendingTask = nil
    guard !previewMode, isVisible, mode == .approver else { return }
    pendingTask = Task { @MainActor [weak self] in
      while !Task.isCancelled {
        await self?.loadPending()
        try? await Task.sleep(nanoseconds: 5_000_000_000)
      }
    }
  }

  private func loadPending() async {
    guard let runtime = DataRuntime.current else { return }
    if let result = try? await runtime.performE2EE(
      RuntimeContract.Calls.E2eeAutoPair.self,
      RuntimeContract.E2eeAutoPairParams(
        operation: .pending,
        workspaceId: approverWorkspaceId
      )
    ), result.ok, let records = result.records, !Task.isCancelled {
      pendingAutoPairRequests = records
    }
    if let pendingManual = try? await runtime.performE2EE(
      RuntimeContract.Calls.E2eePairListPending.self,
      RuntimeContract.E2eePairListPendingParams()
    ), !Task.isCancelled {
      pendingManualPairRequests = pendingManual.requests.filter { $0.status == .pending }
    }
  }

  func selectAutoPairForCodeApproval(id: String) {
    scan(.approver, autoPairId: id)
  }

  func declineAutoPair(id: String) {
    guard !isBusy else { return }
    isBusy = true
    errorMessage = nil
    Task { @MainActor in
      defer { isBusy = false }
      if previewMode {
        pendingAutoPairRequests.removeAll { $0.id == id }
        if pendingAutoPairId == id { pendingAutoPairId = nil }
        return
      }
      do {
        let runtime = try DataRuntime.requireCurrent()
        let result = try await runtime.performE2EE(
          RuntimeContract.Calls.E2eeAutoPair.self,
          RuntimeContract.E2eeAutoPairParams(
            operation: .respond,
            id: id,
            workspaceId: approverWorkspaceId,
            terminal: .declined
          )
        )
        if result.ok {
          pendingAutoPairRequests.removeAll { $0.id == id }
          if pendingAutoPairId == id { pendingAutoPairId = nil }
        } else {
          errorMessage = E2EEPairingMessage.text(code: result.errorCode)
        }
      } catch {
        errorMessage = E2EEPairingMessage.text(for: error)
      }
    }
  }

  func startRequester() {
    let trimmed = E2EEPairingQRPayload.code(in: codeInput) ?? codeInput.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !isBusy else { return }
    begin(.requester, pairingCode: trimmed)
    let attemptId = activeAttempt?.id
    Task { @MainActor in
      defer { started() }
      if previewMode {
        pairingSessionId = "preview-m1"
        activeAttempt = nil
        safetyNumber = "48291 03745 91824 65012 37489 10293"
        status = "awaiting_approval"
        startPollLoop()
        return
      }
      do {
        let result = try await performPairStart(
          RuntimeContract.E2eePairStartParams(
            mode: .requester,
            workspaceId: workspaceId,
            pairingCode: trimmed,
            attemptId: attemptId
          )
        )
        pairingSessionId = result.pairingSessionId
        activeAttempt = nil
        safetyNumber = result.safetyNumber
        status = result.status
        startPollLoop()
      } catch {
        attemptFailed(error)
      }
    }
  }

  func startRequesterShowingCode() {
    guard !isBusy else { return }
    begin(.requester)
    let attemptId = activeAttempt?.id
    copiedRequesterCode = false
    Task { @MainActor in
      defer { started() }
      if previewMode {
        requesterGeneratedCode = "7H4K-9M2P-Q8R5-S3T6-V1W4-X9Y2-Z5A8"
        requesterQrPayload = "lody://pair/7H4K9M2PQ8R5S3T6V1W4X9Y2Z5A8"
        pairingSessionId = "preview-req-shows"
        activeAttempt = nil
        safetyNumber = "48291 03745 91824 65012 37489 10293"
        status = "awaiting_approval"
        startPollLoop()
        return
      }
      do {
        let result = try await performPairStart(
          RuntimeContract.E2eePairStartParams(
            mode: .requester,
            workspaceId: workspaceId,
            pairingCode: nil,
            attemptId: attemptId
          )
        )
        pairingSessionId = result.pairingSessionId
        activeAttempt = nil
        requesterGeneratedCode = result.pairingCode ?? result.qrPayload.flatMap(E2EEPairingQRPayload.code)
        requesterQrPayload = E2EEPairingQRPayload.payload(for: requesterGeneratedCode)
        safetyNumber = result.safetyNumber
        status = result.status
        startPollLoop()
      } catch {
        attemptFailed(error)
      }
    }
  }

  func startApproverWithCode(autoPairId: String? = nil) {
    let trimmed = E2EEPairingQRPayload.code(in: approverCodeInput) ?? approverCodeInput.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !isBusy else { return }
    begin(.approver)
    pendingAutoPairId = autoPairId
    activePairingCode = trimmed
    Task { @MainActor in
      defer { started() }
      if previewMode {
        pairingSessionId = "preview-approver-code"
        safetyNumber = "48291 03745 91824 65012 37489 10293"
        peerDeviceLabel = "Web Browser"
        offer([.init(id: "acme", name: "Acme"), .init(id: "studio", name: "Studio"), .init(id: "lab", name: "Lab")])
        status = "request_received"
        return
      }
      do {
        let result = try await performPairStart(
          RuntimeContract.E2eePairStartParams(
            mode: .approver,
            workspaceId: approverWorkspaceId,
            pairingCode: trimmed
          )
        )
        pairingSessionId = result.pairingSessionId
        safetyNumber = result.safetyNumber
        peerDeviceLabel = result.deviceLabel
        offer(result.approvableWorkspaceIds, others: result.otherWorkspaceCount)
        status = result.status
        if result.status != "request_received" {
          startPollLoop()
        }
      } catch {
        attemptFailed(error)
      }
    }
  }

  func copyRequesterPairingCode() {
    guard let code = requesterGeneratedCode else { return }
    UIPasteboard.general.string = code
    copiedRequesterCode = true
  }

  func startApprover() {
    guard !isBusy else { return }
    begin(.approver)
    pendingAutoPairId = nil
    Task { @MainActor in
      defer { started() }
      if previewMode {
        let sample = "7H4K-9M2P-Q8R5-S3T6-V1W4-X9Y2-Z5A8"
        generatedCode = sample
        qrPayload = "lody://pair/7H4K9M2PQ8R5S3T6V1W4X9Y2Z5A8"
        pairingSessionId = "preview-m2"
        status = "awaiting_requester"
        return
      }
      do {
        let runtime = try DataRuntime.requireCurrent()
        let result = try await runtime.performE2EE(
          RuntimeContract.Calls.E2eePairStart.self,
          RuntimeContract.E2eePairStartParams(mode: .approver, workspaceId: approverWorkspaceId),
          timeout: RuntimeContract.Calls.E2eePairStart.timeout
        )
        pairingSessionId = result.pairingSessionId
        generatedCode = result.pairingCode ?? result.qrPayload.flatMap(E2EEPairingQRPayload.code)
        qrPayload = E2EEPairingQRPayload.payload(for: generatedCode)
        status = result.status
        startPollLoop()
      } catch {
        errorMessage = E2EEPairingMessage.text(for: error)
      }
    }
  }

  /// Everything the request asks for starts chosen, as on the computer.
  private func offer(_ workspaces: [OfferedWorkspace], others: Int = 0) {
    offered = workspaces
    chosen = Set(workspaces.map(\.id))
    otherWorkspaceCount = others
  }

  private func offer(_ ids: [String]?, others: Int?) {
    guard let ids else { return }
    let known = AuthSession.shared.snapshot.account?.workspaces ?? []
    offer(ids.map { id in .init(id: id, name: known.first { $0.id == id }?.name ?? id) }, others: others ?? 0)
  }

  func toggle(_ workspaceId: String) {
    chosen.formSymmetricDifference([workspaceId])
  }

  /// The chosen workspaces by name, in the order they are listed.
  var chosenNames: [String] {
    (offered ?? []).filter { chosen.contains($0.id) }.map(\.name)
  }

  func decisionParams(sessionId: String, approve: Bool) -> RuntimeContract.E2eePairApproveParams {
    let workspaceIds = approve ? offered?.map(\.id).filter(chosen.contains) : nil
    return .init(pairingSessionId: sessionId, pairingCode: activePairingCode ?? generatedCode,
                 workspaceId: approverWorkspaceId, workspaceIds: workspaceIds, approve: approve,
                 autoPairId: approve ? pendingAutoPairId : nil)
  }

  func decideApprover(approve: Bool) {
    guard let sessionId = pairingSessionId, !isBusy else { return }
    let params = decisionParams(sessionId: sessionId, approve: approve)
    isBusy = true
    errorMessage = nil
    stopPolling()
    Task { @MainActor in
      defer { isBusy = false }
      do {
        let result = try await performPairApprove(params)
        status = result.status
        let failed = Set(result.unapprovedWorkspaceIds ?? [])
        if approve, !failed.isEmpty {
          chosen = failed
          finish(.partlyApproved(unfinished: ListFormatter.localizedString(byJoining: chosenNames)))
          return
        }
        finish(approve ? .approved : .declined)
        if approve, let completedId = params.autoPairId {
          pendingAutoPairRequests.removeAll { $0.id == completedId }
          pendingAutoPairId = nil
        }
      } catch {
        attemptFailed(error)
        // Some of it may be signed already, so only the same choice can be tried again.
        if approve, outcome == nil {
          finish(.partlyApproved(unfinished: ListFormatter.localizedString(byJoining: unconfirmedNames)))
        }
      }
    }
  }

  private var unconfirmedNames: [String] {
    chosenNames.isEmpty ? [approvalWorkspaceName ?? E2EEGuide.named(nil)] : chosenNames
  }

  func copyPairingCode() {
    guard let code = generatedCode else { return }
    UIPasteboard.general.string = code
    copiedCode = true
  }

  /// The open workspace, which the steps to add a device name.
  var approvalWorkspaceName: String? {
    if previewMode { return "Acme" }
    guard let id = approverWorkspaceId else { return nil }
    return AuthSession.shared.snapshot.account?.workspaces.first { $0.id == id }?.name
  }

  private func names(of workspaceIds: [String]) -> String? {
    guard !workspaceIds.isEmpty else { return nil }
    let workspaces = AuthSession.shared.snapshot.account?.workspaces ?? []
    return ListFormatter.localizedString(byJoining: workspaceIds.map { id in
      workspaces.first { $0.id == id }?.name ?? id
    })
  }

  private func startPollLoop() {
    stopPolling()
    guard isVisible || previewMode, let sessionId = pairingSessionId, let mode = sessionMode else { return }
    if previewMode, mode == .approver { return }
    pollTask = Task { @MainActor [weak self] in
      while !Task.isCancelled {
        // The preview waits longer, so verification can see the waiting state.
        try? await Task.sleep(nanoseconds: self?.previewMode == true ? 5_000_000_000 : 2_000_000_000)
        guard let self, !Task.isCancelled else { return }
        if self.previewMode {
          self.finish(.joined)
          return
        }
        // Keep polling on transient network errors.
        guard let runtime = DataRuntime.current, let reply = try? await runtime.performE2EE(
          RuntimeContract.Calls.E2eePairPoll.self,
          RuntimeContract.E2eePairPollParams(
            pairingSessionId: sessionId,
            workspaceId: mode == .approver ? self.approverWorkspaceId : self.workspaceId
          )
        ) else { continue }
        guard !Task.isCancelled else { return }
        self.status = reply.status
        if let sn = reply.safetyNumber { self.safetyNumber = sn }
        if let label = reply.deviceLabel { self.peerDeviceLabel = label }
        self.offer(reply.approvableWorkspaceIds, others: reply.otherWorkspaceCount)
        let unfinished = self.names(of: reply.unfinishedWorkspaceIds ?? [])
        if let outcome = E2EEPairingOutcome.of(mode, status: reply.status, errorCode: reply.errorCode) {
          self.joinedWorkspaceId = reply.completedWorkspaceId ?? self.workspaceId
          if outcome == .joined, let unfinished {
            self.finish(.partlyJoined(unfinished: unfinished))
          } else {
            self.finish(outcome)
            if outcome == .joined { self.openJoinedWorkspace() }
          }
          return
        }
        self.unfinished = unfinished
        if reply.status == "request_received" {
          self.stopPolling()
          return
        }
      }
    }
  }
}

private struct E2EEPairingView: View {
  @ObservedObject var model: E2EEPairingModel
  /// Off where this device has no access yet, so it cannot add another one.
  let offersAddDevice: Bool
  @State var codeOpen: Bool
  @State private var showTextCode = false
  @FocusState private var codeFocused: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var isReviewing: Bool {
    model.mode == .approver && model.sessionMode == .approver && model.outcome == nil
      && model.status == "request_received"
  }

  /// What replaces the whole page. Rows of a list would fade through each other for half a second.
  private enum Page {
    case form, entering, waiting, reviewing, joined
  }

  private var page: Page {
    if isReviewing { return .reviewing }
    if model.mode == .requester, model.outcome == .joined { return .joined }
    if codeOpen { return .entering }
    return model.mode == .requester && model.isJoining ? .waiting : .form
  }

  /// Everything that adds or removes a row within a page. Typed text is not part of it, so typing
  /// and polls that change nothing never animate. Neither is the mode: a segmented control answers
  /// at once.
  private struct Rows: Equatable {
    var outcome: E2EEPairingOutcome?
    var error: String?
    var revoked: Bool
    var busy: Bool
    var awaitsAnswer: Bool
    var showsCode: Bool
    var showsSafetyCode: Bool
    var requests: [String]
    var chosen: Set<String>
  }

  private var rows: Rows {
    let shownCode = model.mode == .approver ? model.generatedCode : model.requesterGeneratedCode
    let requests = model.pendingAutoPairRequests.map(\.id) + model.pendingManualPairRequests.map(\.requestId)
    return Rows(
      outcome: model.outcome,
      error: model.errorMessage,
      revoked: model.isRevoked,
      busy: model.isBusy,
      awaitsAnswer: awaitsAnswer,
      showsCode: shownCode != nil,
      showsSafetyCode: model.safetyNumber != nil,
      requests: requests,
      chosen: model.chosen
    )
  }

  var body: some View {
    ZStack {
      form
        // A list moves its other rows to make room, so Reduce Motion changes them at once.
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: rows)
        .id(page)
        .modifier(E2EEStateTransition())
    }
    .animation(.smooth(duration: 0.3), value: page)
    .onChange(of: page) { next in
      if next == .entering {
        codeFocused = true
        return
      }
      if next == .reviewing { codeOpen = false }
      // Asked to while its field is still here, the keyboard slides away. Later it just vanishes.
      UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
    .onChange(of: model.outcome) { outcome in
      if outcome != nil { codeOpen = false }
      switch outcome {
      case .approved?, .partlyJoined?:
        UINotificationFeedbackGenerator().notificationOccurred(.success)
      case .partlyApproved?:
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
      case .joined?, .declined?, .failed?, nil:
        // Joining opens the workspace, and the toast shown with it already gives this feedback.
        break
      }
    }
    .onChange(of: model.refusedCodes) { _ in
      UINotificationFeedbackGenerator().notificationOccurred(.error)
    }
    .onAppear { codeFocused = codeOpen }
    .onChange(of: model.mode) { _ in
      showTextCode = false
      codeOpen = false
    }
    .onChange(of: model.pairingSessionId) { session in
      showTextCode = false
      if session != nil { codeOpen = false }
    }
    .sheet(isPresented: $model.showScanner, onDismiss: { codeFocused = codeOpen }) {
      E2EEPairingQRScannerView(
        hint: model.scannerTarget == .approver
          ? String(localized: "e2ee.pairing.scannerHintNewDevice", bundle: .lody)
          : String(localized: "e2ee.pairing.scannerHint", bundle: .lody),
        onScanned: model.scanned,
        onClose: closeScanner,
        onTypeCode: {
          codeOpen = true
          closeScanner()
        }
      )
    }
  }

  private var form: some View {
    Form {
      Group {
        if offersAddDevice, !isReviewing, page != .entering {
          Section {
            Picker(String(localized: "e2ee.pairing.modeLabel", bundle: .lody), selection: $model.mode) {
              Text(String(localized: "e2ee.pairing.modeJoin", bundle: .lody))
                .tag(E2EEPairingModel.Mode.requester)
              Text(String(localized: "e2ee.pairing.modeAddDevice", bundle: .lody))
                .tag(E2EEPairingModel.Mode.approver)
            }
            .pickerStyle(.segmented)
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            .accessibilityIdentifier("e2ee-pairing-mode-picker")
          }
        }

        if page != .entering {
          if model.isRevoked, model.mode == .requester { revokedSection }
          if model.sessionMode == model.mode, let outcome = model.outcome { outcomeSection(outcome) }
          errorSection
        }
        if isReviewing {
          incomingRequestSection
        } else if page == .entering {
          codeEntry
        } else if page == .waiting {
          if let code = model.requesterGeneratedCode {
            Section {
              generatedCode(
                code, payload: model.requesterQrPayload, copied: model.copiedRequesterCode, codeId: "e2ee-pairing-requester-code",
                copyId: "e2ee-pairing-requester-copy-button", copy: model.copyRequesterPairingCode
              )
            } footer: {
              Text(String(localized: "e2ee.pairing.requesterShowCodeFooter", bundle: .lody))
            }
          }
          waitingSection
        } else if page == .form {
          pairingMethods
          if model.mode == .approver { pendingRequests }
        }
      }
      .listRowSeparator(.hidden)
    }
    .lodyBottomBar(ground: Color(uiColor: .systemGroupedBackground)) {
      if isReviewing {
        VStack(spacing: 12) {
          if model.offered?.isEmpty != true {
            Text(String(localized: "e2ee.pairing.scope.access", bundle: .lody))
              .font(.footnote)
              .foregroundStyle(.secondary)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
          approvalActions
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
      }
    }
  }

  private func closeScanner() {
    model.showScanner = false
    model.pendingAutoPairId = nil
  }

  @ViewBuilder
  private var errorSection: some View {
    if let error = model.errorMessage {
      Section {
        Label {
          Text(error)
        } icon: {
          Image(systemName: "exclamationmark.triangle").foregroundColor(.red)
        }
        .font(.subheadline)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("e2ee-pairing-error")
      }
    }
  }

  private var revokedSection: some View {
    Section {
      Label {
        Text(String(localized: "e2ee.pairing.revokedBody", bundle: .lody))
      } icon: {
        Image(systemName: "exclamationmark.shield").foregroundColor(.orange)
      }
      .font(.subheadline)
      .accessibilityElement(children: .combine)
      .accessibilityIdentifier("e2ee-pairing-revoked")
      Button(action: model.openRecovery) {
        Text(String(localized: "e2ee.pairing.revokedRecoveryButton", bundle: .lody))
          .frame(minHeight: 44)
      }
      .accessibilityIdentifier("e2ee-pairing-recovery-button")
    }
  }

  @ViewBuilder
  private func outcomeSection(_ outcome: E2EEPairingOutcome) -> some View {
    Section {
      switch outcome {
      case .joined:
        outcomeLabel("checkmark.circle.fill", String(localized: "e2ee.pairing.joined", bundle: .lody), .systemGreen)
      case .partlyJoined(let unfinished):
        outcomeLabel(
          "exclamationmark.triangle",
          String.localizedStringWithFormat(String(localized: "e2ee.pairing.partlyJoined", bundle: .lody), unfinished),
          .systemOrange
        )
        Button(action: model.openJoinedWorkspace) {
          Text(String(localized: "e2ee.pairing.openJoinedButton", bundle: .lody))
            .frame(minHeight: 44)
        }
        .accessibilityIdentifier("e2ee-pairing-open-joined-button")
      case .approved:
        outcomeLabel("checkmark.circle.fill", approvedText, .systemGreen)
      case .partlyApproved(let unfinished):
        outcomeLabel(
          "exclamationmark.triangle", E2EEGuide.text("e2ee.pairing.partlyApproved", unfinished, newDevice), .systemOrange
        )
        Button { model.decideApprover(approve: true) } label: {
          E2EEBusyLabel(title: String(localized: "e2ee.pairing.tryAgain", bundle: .lody), busy: model.isBusy)
            .fontWeight(.semibold)
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(LodyProminentButtonStyle())
        .disabled(model.isBusy)
        .accessibilityIdentifier("e2ee-pairing-try-again-button")
      case .declined where model.mode == .requester:
        outcomeLabel(
          "xmark.circle", String(localized: "e2ee.pairing.notApproved", bundle: .lody), .secondaryLabel,
          detail: String(localized: "e2ee.pairing.notApprovedHelp", bundle: .lody)
        )
      case .declined:
        outcomeLabel("xmark.circle", String(localized: "e2ee.pairing.declined", bundle: .lody), .secondaryLabel)
      case .failed(let message, let canCheckAgain):
        outcomeLabel("exclamationmark.triangle", message, .systemRed)
        if canCheckAgain {
          Button(action: model.checkAgain) {
            Text(String(localized: "e2ee.pairing.checkAgainButton", bundle: .lody))
              .frame(minHeight: 44)
          }
        }
      }
    }
  }

  private var newDevice: String {
    model.peerDeviceLabel ?? String(localized: "e2ee.pairing.newDevice", bundle: .lody)
  }

  private var approvedText: String {
    guard model.chosenNames.count > 1 else { return String(localized: "e2ee.pairing.approved", bundle: .lody) }
    return E2EEGuide.text(
      "e2ee.pairing.approvedSeveral", newDevice, ListFormatter.localizedString(byJoining: model.chosenNames)
    )
  }

  private func outcomeLabel(_ symbol: String, _ text: String, _ color: UIColor, detail: String? = nil) -> some View {
    Label {
      VStack(alignment: .leading, spacing: 4) {
        Text(text).font(detail == nil ? .body : .headline)
        if let detail {
          Text(detail).font(.subheadline).foregroundColor(.secondary)
        }
      }
    } icon: {
      Image(systemName: symbol).foregroundColor(Color(uiColor: color))
    }
    .frame(minHeight: 44)
    .accessibilityElement(children: .combine)
    .accessibilityIdentifier("e2ee-pairing-outcome")
  }

  @ViewBuilder
  private var waitingSection: some View {
    if model.isJoining {
      Section(footer: Text(String(localized: "e2ee.pairing.waitingFooter", bundle: .lody))) {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
          ProgressView()
          VStack(alignment: .leading, spacing: 4) {
            Text(waitingTitle).font(.headline)
            if let waitingDetail {
              Text(waitingDetail).font(.subheadline).foregroundColor(.secondary)
            }
          }
          .id(waitingTitle)
          .transition(.e2eeSwap)
        }
        .frame(minHeight: 44)
        .animation(.smooth(duration: 0.3), value: waitingTitle)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("e2ee-pairing-waiting")
        if model.requesterGeneratedCode != nil, let safety = model.safetyNumber {
          safetyCode(safety)
        }
        if awaitsAnswer {
          DisclosureGroup {
            VStack(alignment: .leading, spacing: 10) {
              Text(String(localized: "e2ee.pairing.noRequest.look", bundle: .lody))
              if let email = E2EEGuide.email {
                Text(E2EEGuide.text("e2ee.pairing.noRequest.settings", email))
              }
              Text(String(localized: "e2ee.pairing.noRequest.last", bundle: .lody))
            }
            .font(.subheadline)
            .foregroundColor(.secondary)
          } label: {
            disclosureLabel("e2ee.pairing.noRequest")
          }
        }
        if !model.isBusy {
          Button { model.scan(.requester) } label: {
            Text(String(localized: "e2ee.pairing.scanAgainButton", bundle: .lody))
              .frame(minHeight: 44)
          }
          .accessibilityIdentifier("e2ee-pairing-scan-again-button")
        }
      }
    }
  }

  private func safetyCode(_ code: String) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(String(localized: "e2ee.pairing.sameCode", bundle: .lody))
        .font(.footnote)
        .foregroundColor(.secondary)
      E2EESafetyCodeView(code: code)
        .accessibilityIdentifier("e2ee-pairing-safety-number")
    }
  }

  private func disclosureLabel(_ key: String) -> some View {
    Text(E2EEGuide.text(key)).foregroundColor(.primary).frame(minHeight: 44).accessibilityIdentifier(key)
  }

  /// The request reached the other device and waits for a person there.
  private var awaitsAnswer: Bool {
    model.pairingSessionId != nil && model.unfinished == nil && !["sending", "awaiting_keys"].contains(model.status)
  }

  private var waitingTitle: String {
    if model.pairingSessionId == nil || model.status == "sending" { return String(localized: "e2ee.pairing.sending", bundle: .lody) }
    if let unfinished = model.unfinished {
      return String.localizedStringWithFormat(String(localized: "e2ee.pairing.stillAdding", bundle: .lody), unfinished)
    }
    if model.status == "awaiting_keys" { return String(localized: "e2ee.pairing.awaitingKeys", bundle: .lody) }
    return String(localized: "e2ee.pairing.awaitingApproval", bundle: .lody)
  }

  private var waitingDetail: String? {
    if awaitsAnswer {
      guard let id = model.workspaceId else { return String(localized: "e2ee.pairing.allowAll", bundle: .lody) }
      return E2EEGuide.text("e2ee.pairing.allowOne", E2EEGuide.workspace(id))
    }
    guard model.status == "awaiting_keys", model.unfinished == nil else { return nil }
    return String(localized: "e2ee.pairing.awaitingKeysHelp", bundle: .lody)
  }

  @ViewBuilder
  private var incomingRequestSection: some View {
    Section {
      VStack(alignment: .leading, spacing: 8) {
        Label {
          VStack(alignment: .leading, spacing: 2) {
            Text(newDevice).font(.headline)
            if model.peerDeviceLabel != nil {
              Text(String(localized: "e2ee.pairing.deviceClaimCaption", bundle: .lody))
                .font(.caption)
                .foregroundColor(.secondary)
            }
          }
        } icon: {
          Image(systemName: "laptopcomputer.and.iphone").foregroundColor(.secondary)
        }
        if let safety = model.safetyNumber, !safety.isEmpty {
          safetyCode(safety)
        }
      }
      .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
    } header: {
      VStack(alignment: .leading, spacing: 4) {
        Text(String(localized: "e2ee.pairing.incomingRequestHeader", bundle: .lody))
          .font(.title3.weight(.semibold))
          .foregroundStyle(Color(uiColor: .label))
          .accessibilityAddTraits(.isHeader)
        Text(String(localized: "e2ee.pairing.incomingTrust", bundle: .lody))
          .font(.subheadline)
      }
      .textCase(nil)
    }
    Section {
      if let offered = model.offered, offered.count != 1 {
        workspaceChoices(offered)
          .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
      } else if let name = model.offered?.first?.name ?? model.approvalWorkspaceName {
        LabeledContent(String(localized: "common.workspace", bundle: .lody), value: name)
          .accessibilityIdentifier("e2ee-pairing-approve-scope")
      }
    } header: {
      if let offered = model.offered, offered.count > 1 {
        Text(E2EEGuide.text("e2ee.pairing.scope.selected", model.chosen.count, offered.count))
          .monospacedDigit()
          .textCase(nil)
      }
    } footer: {
      if model.otherWorkspaceCount > 0, model.offered?.isEmpty == false {
        Text(E2EEGuide.text("e2ee.pairing.scope.others", model.otherWorkspaceCount))
      }
    }
  }

  private var approvalActions: some View {
    HStack(spacing: 12) {
      Button {
        model.decideApprover(approve: false)
      } label: {
        Text(String(localized: "e2ee.pairing.declineButton", bundle: .lody))
          .frame(minHeight: 44)
          .padding(.horizontal, 8)
      }
      .lodyGlassButtonStyle()
      .accessibilityIdentifier("e2ee-pairing-decline-button")
      if model.offered?.isEmpty != true {
        Button {
          model.decideApprover(approve: true)
        } label: {
          Text(allowTitle)
            .fontWeight(.semibold)
            .monospacedDigit()
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(LodyFloatingProminentButtonStyle())
        .disabled(model.offered != nil && model.chosen.isEmpty)
        .accessibilityIdentifier("e2ee-pairing-approve-button")
      }
    }
    .disabled(model.isBusy)
  }

  /// Names what the button does once there is a choice, as on the computer.
  private var allowTitle: String {
    guard let offered = model.offered, offered.count > 1, !model.chosen.isEmpty else {
      return String(localized: "e2ee.pairing.approveButton", bundle: .lody)
    }
    guard model.chosen.count == 1, let name = model.chosenNames.first else {
      return E2EEGuide.text("e2ee.pairing.allowSeveral", model.chosen.count)
    }
    return E2EEGuide.text("e2ee.pairing.allowNamed", name)
  }

  @ViewBuilder
  private func workspaceChoices(_ offered: [E2EEPairingModel.OfferedWorkspace]) -> some View {
    if offered.isEmpty {
      Text(String(localized: "e2ee.pairing.scope.none", bundle: .lody))
        .font(.subheadline)
        .foregroundColor(.secondary)
        .accessibilityIdentifier("e2ee-pairing-approve-scope")
    } else {
      VStack(alignment: .leading, spacing: 0) {
        ForEach(offered) { workspace in
          let isChosen = model.chosen.contains(workspace.id)
          Button { model.toggle(workspace.id) } label: {
            HStack(spacing: 12) {
              Image(systemName: isChosen ? "checkmark.circle.fill" : "circle")
                .foregroundColor(isChosen ? .accentColor : .secondary)
                .modifier(E2EESymbolReplace())
                .accessibilityHidden(true)
              Text(workspace.name).foregroundColor(.primary)
              Spacer(minLength: 0)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .disabled(model.isBusy)
          .accessibilityAddTraits(isChosen ? .isSelected : [])
          .accessibilityIdentifier("e2ee-pairing-workspace-\(workspace.id)")
        }
      }
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("e2ee-pairing-approve-scope")
    }
  }

  @ViewBuilder
  private var codeEntry: some View {
    let adding = model.mode == .approver
    let code = adding ? $model.approverCodeInput : $model.codeInput
    let canSubmit = !model.isBusy && !code.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    let submit = {
      if adding { model.startApproverWithCode() } else { model.startRequester() }
    }
    Section {
      VStack(alignment: .leading, spacing: 12) {
        HStack(spacing: 4) {
          Button { codeOpen = false } label: {
            Image(systemName: "chevron.backward")
              .frame(width: 44, height: 44)
              .contentShape(Rectangle())
          }
          .accessibilityLabel(String(localized: "common.back", bundle: .lody))
          .buttonStyle(.plain)
          .disabled(model.isBusy)
          Text(String(localized: "e2ee.pairing.enterCodeHeader", bundle: .lody))
            .font(.title3.weight(.semibold))
            .accessibilityAddTraits(.isHeader)
        }
        .padding(.leading, -12)
        if let error = model.errorMessage {
          Text(error)
            .font(.subheadline)
            .foregroundStyle(.red)
            .accessibilityIdentifier("e2ee-pairing-error")
        } else {
          Text(String(localized: "e2ee.pairing.enterCodeFooter", bundle: .lody))
            .font(.subheadline)
            .foregroundColor(.secondary)
        }
        TextField(String(localized: "e2ee.pairing.codePlaceholder", bundle: .lody), text: code)
          .font(.system(.callout, design: .monospaced))
          .autocorrectionDisabled()
          .textInputAutocapitalization(.characters)
          .submitLabel(.continue)
          .onSubmit { if canSubmit { submit() } }
          .onChange(of: code.wrappedValue) { _ in model.errorMessage = nil }
          .focused($codeFocused)
          .padding(.horizontal, 12)
          .frame(minHeight: 44)
          .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
          .accessibilityIdentifier(adding ? "e2ee-pairing-approver-code-field" : "e2ee-pairing-code-field")
        Button(action: submit) {
          E2EEBusyLabel(title: String(localized: "e2ee.pairing.continueButton", bundle: .lody), busy: model.isBusy)
            .fontWeight(.semibold)
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(LodyProminentButtonStyle(minHeight: 50, cornerRadius: 12))
        .disabled(!canSubmit)
        .accessibilityIdentifier(adding ? "e2ee-pairing-approver-submit-button" : "e2ee-pairing-submit-button")
      }
      .padding(.bottom, 6)
    } footer: {
      Text(String(localized: "e2ee.pairing.add.neverUse", bundle: .lody))
    }
    if !adding {
      Section {
        DisclosureGroup {
          E2EEStepsView(steps: E2EEGuide.findCodeSteps(workspace: E2EEGuide.workspace(model.workspaceId), typing: true))
        } label: {
          disclosureLabel("e2ee.pairing.noCode")
        }
      }
    }
  }

  @ViewBuilder
  private func generatedCode(
    _ code: String, payload: String?, copied: Bool, codeId: String, copyId: String, copy: @escaping @MainActor () -> Void
  ) -> some View {
    let image = payload.flatMap { E2EEQRCodeGenerator.image(for: $0) }
    VStack(spacing: 8) {
      Group {
        if let image, !showTextCode {
          Image(uiImage: image)
            .interpolation(.none)
            .resizable()
            .frame(width: 200, height: 200)
            .padding(12)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 12))
            .accessibilityIdentifier("e2ee-pairing-qr-image")
        } else {
          VStack(spacing: 16) {
            Text(code.replacingOccurrences(of: "-", with: " "))
              .font(.system(.title3, design: .monospaced).weight(.medium))
              .lineSpacing(6)
              .multilineTextAlignment(.center)
              .frame(maxWidth: 248)
              .accessibilityLabel(code)
              .accessibilityIdentifier(codeId)
            Button(action: copy) {
              E2EECopyLabel(title: String(localized: "e2ee.pairing.copyCodeButton", bundle: .lody), copied: copied)
                .frame(minHeight: 44)
            }
            .accessibilityIdentifier(copyId)
          }
        }
      }
      .frame(maxWidth: .infinity, minHeight: image == nil ? 0 : 224)
      if image != nil {
        Button { showTextCode.toggle() } label: {
          Text(E2EEGuide.text(showTextCode ? "e2ee.pairing.showQr" : "e2ee.pairing.showText"))
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        .accessibilityIdentifier("e2ee-pairing-switch-code")
      }
    }
    .buttonStyle(.borderless)
    .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: showTextCode)
  }

  @ViewBuilder
  private var pairingMethods: some View {
    let adding = model.mode == .approver
    let workspace = adding ? E2EEGuide.named(model.approvalWorkspaceName) : E2EEGuide.workspace(model.workspaceId)
    let showingCode = adding && model.generatedCode != nil && model.outcome == nil
    if showingCode, let code = model.generatedCode {
      Section {
        generatedCode(
          code, payload: model.qrPayload, copied: model.copiedCode, codeId: "e2ee-pairing-generated-code",
          copyId: "e2ee-pairing-copy-button", copy: model.copyPairingCode
        )
      } footer: {
        Text(String(localized: "e2ee.pairing.showCodeFooter", bundle: .lody))
      }
    }
    Section {
      Button { model.scan(model.mode) } label: {
        Label(String(localized: "e2ee.gate.locked.pairButton", bundle: .lody), systemImage: "qrcode.viewfinder")
          .frame(minHeight: 44)
      }
      .disabled(model.isBusy)
      .accessibilityIdentifier(adding ? "e2ee-pairing-approver-scan-button" : "e2ee-pairing-scan-qr-button")
      Button { codeOpen = true } label: {
        Label(String(localized: "e2ee.pairing.enterCodeHeader", bundle: .lody), systemImage: "keyboard")
          .frame(minHeight: 44)
      }
      .disabled(model.isBusy)
      .accessibilityIdentifier("e2ee.pairing.enterCodeHeader")
    } header: {
      let title = adding ? E2EEGuide.text("e2ee.pairing.addTitle") : E2EEGuide.text("e2ee.open.title", workspace)
      Text(showingCode ? E2EEGuide.text("e2ee.pairing.otherWays") : title)
        .textCase(nil)
    } footer: {
      Text(String(localized: "e2ee.pairing.add.neverUse", bundle: .lody))
    }
    if !showingCode {
      Section {
        DisclosureGroup {
          let steps = adding ? E2EEGuide.addDeviceSteps(workspace: workspace) : E2EEGuide.findCodeSteps(workspace: workspace)
          E2EEStepsView(steps: steps)
        } label: {
          disclosureLabel("e2ee.pairing.noCode")
        }
        Button {
          if adding { model.startApprover() } else { model.startRequesterShowingCode() }
        } label: {
          let title = E2EEGuide.text(adding ? "e2ee.pairing.showCodeHeader" : "e2ee.pairing.requesterShowCodeHeader")
          Label(title, systemImage: "qrcode").frame(minHeight: 44)
        }
        .disabled(model.isBusy)
        .accessibilityIdentifier(adding ? "e2ee-pairing-generate-button" : "e2ee-pairing-requester-generate-button")
      }
    }
  }

  @ViewBuilder
  private var pendingRequests: some View {
    if !model.pendingAutoPairRequests.isEmpty {
      Section(header: Text(String(localized: "e2ee.pairing.autoPairPendingHeader", bundle: .lody))) {
        ForEach(model.pendingAutoPairRequests, id: \.id) { req in
          VStack(alignment: .leading, spacing: 6) {
            Text(E2EEGuide.workspace(req.workspaceId, startsSentence: true))
              .font(.headline)
            Text(E2EEGuide.text("e2ee.pairing.expires", Date(timeIntervalSince1970: TimeInterval(req.expiresAt) / 1000)
              .formatted(date: .omitted, time: .shortened)))
              .font(.subheadline)
              .foregroundColor(.secondary)
            HStack(spacing: 20) {
              Button {
                model.selectAutoPairForCodeApproval(id: req.id)
              } label: {
                Text(String(localized: "e2ee.gate.locked.pairButton", bundle: .lody))
                  .fontWeight(.semibold)
                  .frame(minHeight: 44)
              }
              .disabled(model.isBusy)
              Button(role: .destructive) {
                model.declineAutoPair(id: req.id)
              } label: {
                Text(String(localized: "e2ee.pairing.declineButton", bundle: .lody))
                  .frame(minHeight: 44)
              }
              .disabled(model.isBusy)
            }
            .font(.subheadline)
            .buttonStyle(.borderless)
          }
          .padding(.vertical, 4)
        }
      }
    }

    if !model.pendingManualPairRequests.isEmpty {
      Section(header: Text(String(localized: "e2ee.pairing.manualPendingHeader", bundle: .lody))) {
        ForEach(model.pendingManualPairRequests, id: \.requestId) { req in
          VStack(alignment: .leading, spacing: 4) {
            Text(String(localized: "e2ee.pairing.newDevice", bundle: .lody))
              .font(.headline)
            if req.requestedAt > 0 {
              Text(Date(timeIntervalSince1970: TimeInterval(req.requestedAt) / 1000)
                .formatted(date: .abbreviated, time: .shortened))
                .font(.caption)
                .foregroundColor(.secondary)
            }
            if let location = req.approximateLocation, !location.isEmpty {
              Text(location)
                .font(.caption)
                .foregroundColor(.secondary)
            }
          }
          .padding(.vertical, 2)
        }
      }
    }
  }
}

/// Native controller hosting bidirectional E2EE 0.21 28-character Crockford & QR device pairing.
@MainActor
final class E2EEPairingController: UIViewController {
  let model: E2EEPairingModel
  private var hostingController: UIHostingController<E2EEPairingView>?
  private let previewMode: Bool
  /// Opened to scan: the scanner comes up first and only joining is offered, until the scanned code
  /// turns out to be a new device's own.
  private let scansToJoin: Bool
  private let typesCode: Bool
  private var offeredScanner = false
  private var joining: AnyCancellable?

  init(
    initialMode: E2EEPairingModel.Mode = .requester,
    workspaceId: String? = nil,
    initialCode: String? = nil,
    scansToJoin: Bool = false,
    typesCode: Bool = false,
    previewMode: Bool = false,
    previewRevoked: Bool = false
  ) {
    self.previewMode = previewMode
    self.scansToJoin = scansToJoin
    self.typesCode = typesCode
    // A link only prefills the manual form. Never pass it to the auto-submit QR path.
    let pendingCode = initialCode ?? (previewMode ? nil : E2EESessionStore.shared.consumePendingPairing()?.code)
    self.model = E2EEPairingModel(
      initialMode: initialMode,
      workspaceId: workspaceId,
      initialCode: pendingCode,
      previewMode: previewMode,
      isRevoked: previewRevoked
    )
    super.init(nibName: nil, bundle: nil)
    title = String(localized: "e2ee.pairing.title", bundle: .lody)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit { model.closed() }

  /// Without a workspace the request covers every encrypted workspace this device cannot open yet.
  /// `typing` opens the same page on the code field instead of the camera.
  static func presentScanner(workspaceId: String? = nil, typing: Bool = false) {
    let preview = NativeHomeFixture.active
    let code = preview ? nil : LodyApplication.shared.consumePairingCode()
    LodyShell.shared.presentNative(
      E2EEPairingController(
        workspaceId: workspaceId, initialCode: code, scansToJoin: true, typesCode: typing || code != nil,
        previewMode: preview
      ),
      title: String(localized: "e2ee.pairing.title", bundle: .lody)
    )
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemGroupedBackground
    let hosting = UIHostingController(rootView: E2EEPairingView(
      model: model, offersAddDevice: !scansToJoin, codeOpen: model.mode == .requester && (typesCode || !model.codeInput.isEmpty)
    ))
    hosting.view.backgroundColor = .clear
    hosting.view.translatesAutoresizingMaskIntoConstraints = false
    addChild(hosting)
    view.addSubview(hosting.view)
    NSLayoutConstraint.activate([
      hosting.view.topAnchor.constraint(equalTo: view.topAnchor),
      hosting.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      hosting.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      hosting.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])
    hosting.didMove(toParent: self)
    hostingController = hosting
    model.openRecovery = { [weak self] in
      guard let self else { return }
      if let workspaceId = self.model.workspaceId {
        return E2EELostAccessController.present(workspaceId: workspaceId, replacing: self)
      }
      LodyShell.shared.pushNative(
        E2EERecoveryController(),
        title: String(localized: "e2ee.recovery.title", bundle: .lody),
        from: self
      )
    }
    guard !previewMode else { return }
    model.openWorkspace = { [weak self] id in
      CatalogSession.shared.selectWorkspace(id)
      LodyToastOverlay.shared.show(message: String(localized: "e2ee.pairing.joined", bundle: .lody), kind: .success)
      LodyShell.shared.close(from: self)
    }
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    model.appeared()
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    guard scansToJoin, !offeredScanner else { return }
    offeredScanner = true
    // Only an open page finishes joining, so a stray swipe must not close it; the close button still does.
    joining = model.objectWillChange.receive(on: RunLoop.main).sink { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.navigationController?.isModalInPresentation = self.model.isJoining
      }
    }
    if model.codeInput.isEmpty, !typesCode { model.scan(.requester) }
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    model.disappeared()
  }
}

/// The gate's "Rejoin" button still uses this name. A revoked device rejoins through ordinary
/// pairing, where it gets a new identity, or through the recovery page linked from there.
typealias E2EECheckpointReplaceController = E2EEPairingController
