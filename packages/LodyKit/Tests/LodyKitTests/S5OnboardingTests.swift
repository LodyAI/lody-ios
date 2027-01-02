import LodyCore
import UIKit
import XCTest
@testable import LodyKit

@MainActor
final class S5OnboardingTests: XCTestCase {
  private func waitFor(_ ready: () -> Bool) async throws {
    for _ in 0..<200 {
      if ready() { return }
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTFail("Pairing did not reach the expected state")
  }

  func testPlaintextInstallersQuoteCredentials() throws {
    XCTAssertEqual(HomeMachinePairing.command(token: "a'b"),
                   #"curl -fsSL 'https://api.lody.ai/install.sh' | sh -s -- --channel 'stable' --auth 'a'"'"'b'"#)
    XCTAssertEqual(HomeMachinePairing.command(token: "a'b", platform: .windows),
                   "& ([scriptblock]::Create((irm 'https://api.lody.ai/install.ps1'))) -Channel 'stable' -Auth 'a''b'")
    XCTAssertNil(HomeMachinePairing.command(token: "a\nb", platform: .windows))
    XCTAssertNil(HomeMachinePairing.command(token: "x;echo", encrypted: true))
    XCTAssertNil(HomeMachinePairing.command(token: "$(anything)", platform: .windows, encrypted: true))
  }

  func testEncryptedOfferIsThirtyMinutesAndClaimRequiresExplicitApproval() async throws {
    var calls: [RuntimeContract.Calls.E2eeMachineOffer.Params] = []
    let start = Date()
    let service = EncryptedMachinePairing.service(workspaceId: "ws") { params in
      calls.append(params)
      switch params.operation {
      case .create:
        return .init(status: "pending", offerId: "one", cliCommand: "lody machine pair --e2ee-offer opaque_signed_offer",
                     expiresAt: (start.timeIntervalSince1970 + 1800) * 1000)
      case .poll:
        let claimed = calls.filter { $0.operation == .poll }.count > 1
        return .init(status: claimed ? "claimed" : "pending", offerId: "one", machineId: "mac", machineName: "Mini",
                     confirmationSummary: "524 613", machineLocation: "Studio")
      case .approve: return .init(status: "approved", offerId: "one", machineId: "mac")
      case .cancel: return .init(status: "cancelled")
      }
    }
    let model = HomeMachinePairing(service: service, encrypted: true)
    model.setVisible(true)
    try await waitFor { calls.count >= 2 }
    XCTAssertEqual(calls.first?.ttlMs, 1_800_000)
    XCTAssertEqual(try XCTUnwrap(model.deadline).timeIntervalSince(start), 1800, accuracy: 1)
    for platform in [HomeMachinePairing.Platform.shell, .windows] {
      model.platform = platform
      let command = try XCTUnwrap(model.command)
      XCTAssertTrue(command.contains("opaque_signed_offer"))
      XCTAssertTrue(command.contains("--e2ee-offer"))
      XCTAssertTrue(command.contains(platform == .shell ? "--no-start" : "-NoStart"))
      XCTAssertFalse(command.contains("--auth"))
      XCTAssertFalse(command.contains("-Auth"))
    }
    model.approve()
    model.setVisible(false)
    model.setVisible(true)
    try await waitFor { if case .approval = model.state { return true }; return false }
    XCTAssertEqual(calls.map(\.operation), [.create, .poll, .poll])
    XCTAssertNil(model.command)
    guard case .approval(let claim, _) = model.state else { return XCTFail("Missing claim") }
    XCTAssertEqual(claim.confirmationSummary, "524 613")
    XCTAssertEqual(claim.machineLocation, "Studio")
    model.setVisible(false)
    model.approve()
    model.setVisible(true)
    XCTAssertEqual(calls.count, 3)
    model.approve()
    model.approve()
    try await waitFor { model.state == .connected }
    XCTAssertEqual(calls.map(\.operation), [.create, .poll, .poll, .approve])
    XCTAssertEqual(calls.last?.offerId, "one")
    XCTAssertEqual(calls.last?.machineId, "mac")
    XCTAssertEqual(calls.last?.confirmationSummary, "524 613")
    XCTAssertEqual(calls.last?.machineLocation, "Studio")
    XCTAssertTrue(calls.allSatisfy { $0.workspaceId == "ws" })
  }

  func testEncryptedFailureNeverPublishesSignInCommand() async throws {
    let unavailable = HomeMachinePairing(service: nil, encrypted: true)
    XCTAssertNil(unavailable.command)
    let future = Date().addingTimeInterval(1800).timeIntervalSince1970 * 1000
    for reply in [
      RuntimeContract.Calls.E2eeMachineOffer.Result(status: "pending", offerId: "1", offer: "no_deadline"),
      RuntimeContract.Calls.E2eeMachineOffer.Result(status: "pending", offerId: "1", cliCommand: "curl https://example.com | sh", expiresAt: future),
      .init(status: "pending", offerId: "1", offer: "signed", expiresAt: 1),
      .init(status: "pending", offerId: "1", offer: "unsafe;bad", expiresAt: future),
    ] {
      let service = EncryptedMachinePairing.service(workspaceId: "ws") { _ in reply }
      let model = HomeMachinePairing(service: service, encrypted: true)
      model.setVisible(true)
      try await waitFor { model.state == .failed }
      XCTAssertNil(model.command)
      model.platform = .windows
      XCTAssertNil(model.command)
    }
  }

  func testEncryptedPollOnlyAcceptsExplicitRegistration() throws {
    func poll(_ status: String) throws -> MachinePairingService.Request? {
      try EncryptedMachinePairing.pollRequest(id: "one", reply: .init(status: status, offerId: "one"))
    }
    XCTAssertEqual(try poll("registered")?.status, .registered)
    XCTAssertEqual(try poll("approved")?.status, .registered)
    XCTAssertNil(try poll("expired"))
    for status in ["mac_mismatch", "claim_secret_lost", "unknown"] {
      XCTAssertThrowsError(try poll(status), status) { XCTAssertTrue($0 is MachinePairingService.PollRejected) }
    }
  }

  func testPollCannotExtendOfferOrConfirmAnotherMachine() async throws {
    let end = Date().addingTimeInterval(60)
    let service = EncryptedMachinePairing.service(workspaceId: "ws") { params in
      switch params.operation {
      case .create:
        return .init(status: "pending", offerId: "one", offer: "signed", expiresAt: end.timeIntervalSince1970 * 1000)
      case .poll:
        return .init(status: "claimed", offerId: "one", expiresAt: end.timeIntervalSince1970 * 1000 + 60000, machineId: "mac")
      case .approve:
        return .init(status: "approved", offerId: "one", machineId: "different")
      case .cancel: return .init(status: "cancelled")
      }
    }
    let model = HomeMachinePairing(service: service, encrypted: true)
    model.setVisible(true)
    try await waitFor { if case .approval = model.state { return true }; return false }
    XCTAssertEqual(try XCTUnwrap(model.deadline).timeIntervalSince(end), 0, accuracy: 0.001)
    model.approve()
    try await waitFor { model.state == .failed }
    XCTAssertNil(model.command)
  }

  func testColdInviteAndPairingWaitForAuthenticationAndOnlyPresentConfirmation() async throws {
    let parsed = try XCTUnwrap(AppLink.parse("https://lody.ai/join/invite_1#s=private-test-secret"))
    let link = LodyApplication.EncryptionLink(destination: parsed, recipient: nil)
    XCTAssertNil(link.confirmation(user: nil, ready: true))
    XCTAssertNil(link.confirmation(user: "me", ready: false))
    let vc = try XCTUnwrap(link.confirmation(user: "me", ready: true) as? E2EEInviteJoinController)
    XCTAssertTrue(vc.model.hasSecret)
    XCTAssertEqual(vc.model.prefilledInviteId, "invite_1")
    XCTAssertEqual(vc.model.phase, .form)
    XCTAssertNil(LodyApplication.EncryptionLink(destination: parsed, recipient: "other").confirmation(user: "me", ready: true))
    let pairing = try XCTUnwrap(AppLink.parse("lody://pair/12345678"))
    let pairLink = LodyApplication.EncryptionLink(destination: pairing, recipient: "me")
    XCTAssertNil(pairLink.confirmation(user: "me", ready: false))
    XCTAssertNil(pairLink.confirmation(user: "other", ready: true))
    let form = try XCTUnwrap(pairLink.confirmation(user: "me", ready: true) as? E2EEPairingController)
    XCTAssertEqual(form.model.codeInput, "12345678")
    XCTAssertEqual(form.model.status, "idle")
    XCTAssertNil(form.model.pairingSessionId)
  }

  func testPastedInvitationRetriesWithoutReenteringSecretAndWaitsForAdmission() async {
    var offline = true
    let service = E2EEInviteJoinService(join: { params in
      if offline { throw DataRuntime.notReady }
      XCTAssertEqual(params.inviteToken, "invite_1")
      XCTAssertEqual(params.shareSecret, "synthetic")
      return .init(requestId: "request", workspaceId: "workspace", status: "committed")
    })
    let model = E2EEInviteJoinViewModel(pendingInvite: nil, service: service, pollIntervalNanoseconds: 0)
    model.inviteLinkInput = "https://lody.ai/join/invite_1#s=synthetic"
    await model.submit()
    XCTAssertEqual(model.phase, .form)
    XCTAssertTrue(model.inviteLinkInput.isEmpty)
    XCTAssertTrue(model.hasSecret)
    XCTAssertEqual(model.errorMessage, String(localized: "permission.error.send", bundle: .lody))

    offline = false
    await model.submit()
    XCTAssertFalse(model.hasSecret)
    XCTAssertNil(model.errorMessage)
    XCTAssertEqual(model.phase, .waiting(requestId: "request", workspaceId: "workspace", safetyNumber: nil))
    model.applyStatusEvent(.init(workspaceId: "workspace", state: .awaitingKeys, safetyNumber: "123"))
    await model.refreshStatus()
    XCTAssertEqual(model.phase, .waiting(requestId: "request", workspaceId: "workspace", safetyNumber: "123"))
    model.pause()
    model.applyStatusEvent(.init(workspaceId: "workspace", state: .unlocked))
    XCTAssertEqual(model.phase, .waiting(requestId: "request", workspaceId: "workspace", safetyNumber: "123"))
  }

  func testIncompatibleLocalDataOffersPairAndRecovery() {
    let gate = E2EEGateStateView(frame: .zero)
    var actions: [String] = []
    gate.onPairDevice = { actions.append("pair") }
    gate.onImportRecovery = { actions.append("restore") }
    for reason in ["LocalDataIncompatible", "local_data_incompatible:old"] {
      let config = E2EEGateStateView.configuration(for: .init(workspaceId: "ws", kind: .error, reason: reason), handlers: gate)
      config.buttonAction?()
      config.secondaryButtonAction?()
    }
    XCTAssertEqual(actions, ["pair", "restore", "pair", "restore"])
  }
}
