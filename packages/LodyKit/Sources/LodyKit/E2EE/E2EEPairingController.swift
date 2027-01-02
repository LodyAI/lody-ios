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
  /// The open encrypted workspace, the only one this device can approve another device for.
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

  /// Goes on from a scan to join to the new device's request. It still waits for Approve.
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
    if case .failed(_, canCheckAgain: true) = outcome { return }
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
    case .approved, .declined, .failed: break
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

  func decisionParams(sessionId: String, approve: Bool) -> RuntimeContract.E2eePairApproveParams {
    .init(pairingSessionId: sessionId, pairingCode: activePairingCode ?? generatedCode,
          workspaceId: approverWorkspaceId, approve: approve, autoPairId: approve ? pendingAutoPairId : nil)
  }

  func decideApprover(approve: Bool) {
    guard let sessionId = pairingSessionId, !isBusy else { return }
    let params = decisionParams(sessionId: sessionId, approve: approve)
    isBusy = true
    errorMessage = nil
    stopPolling()
    Task { @MainActor in
      defer { isBusy = false }
      if previewMode {
        status = approve ? "approved" : "rejected"
        finish(approve ? .approved : .declined)
        return
      }
      do {
        let runtime = try DataRuntime.requireCurrent()
        let autoPairIdToComplete = params.autoPairId
        let result = try await runtime.performE2EE(
          RuntimeContract.Calls.E2eePairApprove.self,
          params,
          timeout: RuntimeContract.Calls.E2eePairApprove.timeout
        )
        status = result.status
        finish(approve ? .approved : .declined)
        if approve, let completedId = autoPairIdToComplete {
          pendingAutoPairRequests.removeAll { $0.id == completedId }
          pendingAutoPairId = nil
        }
      } catch {
        attemptFailed(error)
      }
    }
  }

  func copyPairingCode() {
    guard let code = generatedCode else { return }
    UIPasteboard.general.string = code
    copiedCode = true
  }

  /// The workspace that Approve opens for the new device.
  var approvalWorkspaceName: String? {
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

  private var isReviewing: Bool {
    model.mode == .approver && model.sessionMode == .approver && model.outcome == nil
      && model.status == "request_received"
  }

  var body: some View {
    Form {
      if offersAddDevice, !isReviewing {
        Section {
          Picker(String(localized: "e2ee.pairing.modeLabel", bundle: .lody), selection: $model.mode) {
            Text(String(localized: "e2ee.pairing.modeJoin", bundle: .lody))
              .tag(E2EEPairingModel.Mode.requester)
            Text(String(localized: "e2ee.pairing.modeAddDevice", bundle: .lody))
              .tag(E2EEPairingModel.Mode.approver)
          }
          .pickerStyle(.segmented)
          .accessibilityIdentifier("e2ee-pairing-mode-picker")
        }
      }

      if model.isRevoked, model.mode == .requester { revokedSection }
      if model.sessionMode == model.mode {
        if let outcome = model.outcome {
          outcomeSection(outcome)
        } else if model.mode == .requester {
          waitingSection
        } else if isReviewing {
          incomingRequestSection
        }
      }

      if isReviewing {
        EmptyView()
      } else if model.mode == .approver {
        approverSection
      } else if model.outcome != .joined {
        requesterSection
      }

      if let error = model.errorMessage {
        Section {
          Text(error)
            .font(.footnote)
            .foregroundColor(.red)
            .accessibilityIdentifier("e2ee-pairing-error")
        }
      }
    }
    .lodyBottomBar(isActive: isReviewing, ground: Color(uiColor: .systemGroupedBackground)) {
      if isReviewing {
        approvalActions
          .padding(.horizontal, 20)
          .padding(.vertical, 8)
      }
    }
    .onChange(of: isReviewing) { reviewing in
      guard reviewing else { return }
      // The typed code has done its job, and the keyboard would cover the decision.
      UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
    .sheet(isPresented: $model.showScanner) {
      E2EEPairingQRScannerView(
        hint: model.scannerTarget == .approver
          ? String(localized: "e2ee.pairing.scannerHintNewDevice", bundle: .lody)
          : String(localized: "e2ee.pairing.scannerHint", bundle: .lody),
        onScanned: model.scanned,
        onClose: {
          model.showScanner = false
          model.pendingAutoPairId = nil
        }
      )
    }
  }

  private var revokedSection: some View {
    Section {
      Text(String(localized: "e2ee.pairing.revokedBody", bundle: .lody))
        .font(.subheadline)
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
        outcomeLabel("checkmark.circle.fill", String(localized: "e2ee.pairing.approved", bundle: .lody), .systemGreen)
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

  private func outcomeLabel(_ symbol: String, _ text: String, _ color: UIColor) -> some View {
    Label {
      Text(text)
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
        HStack(spacing: 12) {
          ProgressView()
          Text(waitingTitle).font(.headline)
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("e2ee-pairing-waiting")
        if model.requesterGeneratedCode != nil, let safety = model.safetyNumber {
          Text(safety)
            .font(.system(.callout, design: .monospaced))
            .accessibilityIdentifier("e2ee-pairing-safety-number")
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

  private var waitingTitle: String {
    if model.pairingSessionId == nil || model.status == "sending" { return String(localized: "e2ee.pairing.sending", bundle: .lody) }
    if let unfinished = model.unfinished {
      return String.localizedStringWithFormat(String(localized: "e2ee.pairing.stillAdding", bundle: .lody), unfinished)
    }
    if model.status == "awaiting_keys" { return String(localized: "e2ee.pairing.awaitingKeys", bundle: .lody) }
    if model.requesterGeneratedCode != nil { return String(localized: "e2ee.pairing.awaitingApproval", bundle: .lody) }
    return String(localized: "e2ee.pairing.allowOnComputer", bundle: .lody)
  }

  @ViewBuilder
  private var incomingRequestSection: some View {
    Section {
      VStack(alignment: .leading, spacing: 8) {
        Label {
          VStack(alignment: .leading, spacing: 2) {
            Text(model.peerDeviceLabel ?? String(localized: "e2ee.pairing.newDevice", bundle: .lody)).font(.headline)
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
    if let name = model.approvalWorkspaceName {
      Section {
        LabeledContent(String(localized: "common.workspace", bundle: .lody), value: name)
      } footer: {
        Text(String.localizedStringWithFormat(String(localized: "e2ee.pairing.approveScope", bundle: .lody), name))
          .accessibilityIdentifier("e2ee-pairing-approve-scope")
      }
    } else {
      Section {} footer: {
        Text(String(localized: "e2ee.pairing.approveScopeUnnamed", bundle: .lody))
          .accessibilityIdentifier("e2ee-pairing-approve-scope")
      }
    }
  }

  private var approvalActions: some View {
    HStack(spacing: 12) {
      Button {
        model.decideApprover(approve: false)
      } label: {
        Text(String(localized: "e2ee.pairing.declineButton", bundle: .lody))
          // The glass style adds its own padding; together they match the other button.
          .frame(minHeight: 36)
          .padding(.horizontal, 8)
      }
      .lodyGlassButtonStyle()
      .accessibilityIdentifier("e2ee-pairing-decline-button")
      Button {
        model.decideApprover(approve: true)
      } label: {
        Text(String(localized: "e2ee.pairing.approveButton", bundle: .lody))
          .fontWeight(.semibold)
          .frame(maxWidth: .infinity)
      }
      .buttonStyle(LodyFloatingProminentButtonStyle())
      .accessibilityIdentifier("e2ee-pairing-approve-button")
    }
    .disabled(model.isBusy)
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

  @ViewBuilder
  private var requesterSection: some View {
    if !model.isJoining {
      Section(footer: Text(String(localized: "e2ee.pairing.scanComputerFooter", bundle: .lody))) {
        Button { model.scan(.requester) } label: {
          Label(String(localized: "e2ee.pairing.scanComputerButton", bundle: .lody), systemImage: "qrcode.viewfinder")
            .fontWeight(.semibold)
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(LodyProminentButtonStyle())
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
        .accessibilityIdentifier("e2ee-pairing-scan-qr-button")
      }

      Section(
        header: Text(String(localized: "e2ee.pairing.enterCodeHeader", bundle: .lody)),
        footer: Text(String(localized: "e2ee.pairing.enterCodeFooter", bundle: .lody))
      ) {
        TextField(
          String(localized: "e2ee.pairing.codePlaceholder", bundle: .lody),
          text: $model.codeInput
        )
        .font(.system(.callout, design: .monospaced))
        .autocorrectionDisabled()
        .textInputAutocapitalization(.characters)
        .accessibilityIdentifier("e2ee-pairing-code-field")

        Button(action: model.startRequester) {
          Text(String(localized: "e2ee.pairing.continueButton", bundle: .lody))
            .fontWeight(.semibold)
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        .disabled(model.codeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        .accessibilityIdentifier("e2ee-pairing-submit-button")
      }
    }

    if !model.isJoining || model.requesterGeneratedCode != nil { ownCodeSection }
  }

  private var ownCodeSection: some View {
    Section(
      header: Text(String(localized: "e2ee.pairing.requesterShowCodeHeader", bundle: .lody)),
      footer: Text(String(localized: "e2ee.pairing.requesterShowCodeFooter", bundle: .lody))
    ) {
      if let code = model.requesterGeneratedCode {
        if let payload = model.requesterQrPayload, let qrImage = E2EEQRCodeGenerator.image(for: payload) {
          HStack {
            Spacer()
            Image(uiImage: qrImage)
              .interpolation(.none)
              .resizable()
              .frame(width: 200, height: 200)
              .padding(12)
              .background(Color.white)
              .cornerRadius(12)
            Spacer()
          }
          .padding(.vertical, 8)
        }

        Text(code)
          .font(.system(.callout, design: .monospaced))
          .multilineTextAlignment(.center)
          .frame(maxWidth: .infinity)
          .accessibilityIdentifier("e2ee-pairing-requester-code")

        Button(action: model.copyRequesterPairingCode) {
          Label(
            model.copiedRequesterCode
              ? String(localized: "e2ee.pairing.copiedButton", bundle: .lody)
              : String(localized: "e2ee.pairing.copyCodeButton", bundle: .lody),
            systemImage: model.copiedRequesterCode ? "checkmark" : "doc.on.doc"
          )
          .frame(minHeight: 44)
        }
        .accessibilityIdentifier("e2ee-pairing-requester-copy-button")
      } else {
        Button(action: model.startRequesterShowingCode) {
          HStack {
            Spacer()
            if model.isBusy {
              ProgressView().padding(.trailing, 6)
            }
            Text(String(localized: "e2ee.pairing.requesterGenerateButton", bundle: .lody))
              .fontWeight(.semibold)
            Spacer()
          }
          .frame(minHeight: 44)
        }
        .disabled(model.isBusy)
        .accessibilityIdentifier("e2ee-pairing-requester-generate-button")
      }
    }
  }

  @ViewBuilder
  private var approverSection: some View {
    Section(footer: Text(String(localized: "e2ee.pairing.scanNewDeviceFooter", bundle: .lody))) {
      Button { model.scan(.approver) } label: {
        Label(String(localized: "e2ee.pairing.scanNewDeviceButton", bundle: .lody), systemImage: "qrcode.viewfinder")
          .fontWeight(.semibold)
          .frame(maxWidth: .infinity)
      }
      .buttonStyle(LodyProminentButtonStyle())
      .disabled(model.isBusy)
      .listRowInsets(EdgeInsets())
      .listRowBackground(Color.clear)
      .accessibilityIdentifier("e2ee-pairing-approver-scan-button")
    }

    Section(
      header: Text(String(localized: "e2ee.pairing.approverEnterCodeHeader", bundle: .lody)),
      footer: Text(String(localized: "e2ee.pairing.approverEnterCodeFooter", bundle: .lody))
    ) {
      TextField(
        String(localized: "e2ee.pairing.codePlaceholder", bundle: .lody),
        text: $model.approverCodeInput
      )
      .font(.system(.callout, design: .monospaced))
      .autocorrectionDisabled()
      .textInputAutocapitalization(.characters)
      .accessibilityIdentifier("e2ee-pairing-approver-code-field")

      Button(action: { model.startApproverWithCode() }) {
        HStack {
          Spacer()
          if model.isBusy {
            ProgressView().padding(.trailing, 6)
          }
          Text(String(localized: "e2ee.pairing.approverSubmitButton", bundle: .lody))
            .fontWeight(.semibold)
          Spacer()
        }
        .frame(minHeight: 44)
      }
      .disabled(model.approverCodeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.isBusy)
      .accessibilityIdentifier("e2ee-pairing-approver-submit-button")
    }

    Section(
      header: Text(String(localized: "e2ee.pairing.showCodeHeader", bundle: .lody)),
      footer: Text(String(localized: "e2ee.pairing.showCodeFooter", bundle: .lody))
    ) {
      if let code = model.generatedCode {
        if let payload = model.qrPayload, let qrImage = E2EEQRCodeGenerator.image(for: payload) {
          HStack {
            Spacer()
            Image(uiImage: qrImage)
              .interpolation(.none)
              .resizable()
              .frame(width: 200, height: 200)
              .padding(12)
              .background(Color.white)
              .cornerRadius(12)
              .accessibilityIdentifier("e2ee-pairing-qr-image")
            Spacer()
          }
          .padding(.vertical, 8)
        }

        Text(code)
          .font(.system(.callout, design: .monospaced))
          .multilineTextAlignment(.center)
          .frame(maxWidth: .infinity)
          .accessibilityIdentifier("e2ee-pairing-generated-code")

        Button(action: model.copyPairingCode) {
          Label(
            model.copiedCode
              ? String(localized: "e2ee.pairing.copiedButton", bundle: .lody)
              : String(localized: "e2ee.pairing.copyCodeButton", bundle: .lody),
            systemImage: model.copiedCode ? "checkmark" : "doc.on.doc"
          )
          .frame(minHeight: 44)
        }
        .accessibilityIdentifier("e2ee-pairing-copy-button")
      } else {
        Button(action: model.startApprover) {
          HStack {
            Spacer()
            if model.isBusy {
              ProgressView().padding(.trailing, 6)
            }
            Text(String(localized: "e2ee.pairing.generateButton", bundle: .lody))
              .fontWeight(.semibold)
            Spacer()
          }
          .frame(minHeight: 44)
        }
        .disabled(model.isBusy)
        .accessibilityIdentifier("e2ee-pairing-generate-button")
      }
    }

    if !model.pendingAutoPairRequests.isEmpty {
      Section(header: Text(String(localized: "e2ee.pairing.autoPairPendingHeader", bundle: .lody))) {
        ForEach(model.pendingAutoPairRequests, id: \.id) { req in
          VStack(alignment: .leading, spacing: 6) {
            Text(String(localized: "e2ee.pairing.newDevice", bundle: .lody))
              .font(.headline)
            Text(String(req.id.prefix(12)) + "…")
              .font(.system(.caption, design: .monospaced))
              .foregroundColor(.secondary)
            HStack(spacing: 12) {
              Button {
                model.selectAutoPairForCodeApproval(id: req.id)
              } label: {
                Text(String(localized: "e2ee.pairing.autoPairApproveWithCodeButton", bundle: .lody))
                  .font(.footnote.weight(.semibold))
              }
              .disabled(model.isBusy)
              Button(role: .destructive) {
                model.declineAutoPair(id: req.id)
              } label: {
                Text(String(localized: "e2ee.pairing.declineButton", bundle: .lody))
                  .font(.footnote.weight(.semibold))
              }
              .disabled(model.isBusy)
            }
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
  private var offeredScanner = false
  private var joining: AnyCancellable?

  init(
    initialMode: E2EEPairingModel.Mode = .requester,
    workspaceId: String? = nil,
    initialCode: String? = nil,
    scansToJoin: Bool = false,
    previewMode: Bool = false,
    previewRevoked: Bool = false
  ) {
    self.previewMode = previewMode
    self.scansToJoin = scansToJoin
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
  static func presentScanner(workspaceId: String? = nil) {
    let preview = NativeHomeFixture.active
    let code = preview ? nil : LodyApplication.shared.consumePairingCode()
    LodyShell.shared.presentNative(
      E2EEPairingController(workspaceId: workspaceId, initialCode: code, scansToJoin: true, previewMode: preview),
      title: String(localized: "e2ee.pairing.scanToJoin", bundle: .lody)
    )
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemGroupedBackground
    let hosting = UIHostingController(rootView: E2EEPairingView(model: model, offersAddDevice: !scansToJoin))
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
      LodyShell.shared.pushNative(
        E2EERecoveryController(workspaceId: self.model.workspaceId),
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
    if model.codeInput.isEmpty { model.scan(.requester) }
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    model.disappeared()
  }
}

/// The gate's "Rejoin" button still uses this name. A revoked device rejoins through ordinary
/// pairing, where it gets a new identity, or through the recovery page linked from there.
typealias E2EECheckpointReplaceController = E2EEPairingController
