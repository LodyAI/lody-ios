import LodyCore
import XCTest
@testable import LodyKit

@MainActor
final class E2EELostAccessTests: XCTestCase {
  private let id = "ws-acme"
  private var requests: [RuntimeContract.E2eeRecoveryParams] = []
  private var unlocked = false

  override func setUp() async throws {
    requests = []
    unlocked = false
  }

  private func member(_ userId: String, _ role: String) -> WorkspaceTeamMember {
    .init(id: "m-\(userId)", userId: userId, name: userId, email: "", image: nil, role: role)
  }

  private func model(
    team: [WorkspaceTeamMember]? = nil,
    restore: @escaping @MainActor (RuntimeContract.E2eeRecoveryParams) -> RuntimeContract.E2eeRecoveryResult = { _ in .init(ok: true) }
  ) async -> E2EELostAccessModel {
    let model = E2EELostAccessModel(workspaceId: id, workspace: "Acme", service: .init(
      perform: { [self] params in
        guard params.operation == .vaultRestore else {
          return .init(ok: true, vaultPlan: .init(
            hasVault: true, replacing: false, hasPassword: true, hasFile: false, passkeyCount: 1, passkeySupported: true, workspaces: []
          ))
        }
        requests.append(params)
        return restore(params)
      },
      team: { _ in
        guard let team else { throw URLError(.notConnectedToInternet) }
        return WorkspaceTeam(members: team, invitations: [])
      },
      userId: { "me" }, isUnlocked: { [self] _ in unlocked }, requestUnlock: { _ in }, isChecking: { _ in false }
    ))
    await model.load()
    return model
  }

  func testThePasswordOpensEveryWorkspaceOfTheBackup() async {
    let model = await model { [id] _ in
      .init(ok: true, restoreOutcomes: [
        .init(workspaceId: id, name: "Acme", outcome: .restored),
        .init(workspaceId: "ws-other", name: "Other", outcome: .notBackedUp),
      ])
    }
    XCTAssertEqual(model.methods, [.passkey, .password, .file], "A file saved at creation works without the backup")
    model.choose(.password)
    model.password = "too short"
    await model.submitPassword()
    XCTAssertTrue(requests.isEmpty)
    XCTAssertNotNil(model.error)

    model.password = "correct horse battery"
    XCTAssertNil(model.error)
    await model.submitPassword()
    XCTAssertEqual(requests, [.init(operation: .vaultRestore, workspaceId: id, password: "correct horse battery", method: .password, includeOthers: true)])
    XCTAssertEqual(model.step, .restored)
    XCTAssertEqual(model.standing, .opened)
    XCTAssertEqual(model.outcomes.count, 2)
    XCTAssertEqual(model.password, "")
    XCTAssertFalse(model.canGoBack)
  }

  func testAWrongPasswordStaysOnItsPage() async {
    let model = await model { _ in .init(ok: false, errorCode: "e2ee_recovery_authentication") }
    model.choose(.password)
    model.password = "not the right one"
    await model.submitPassword()
    XCTAssertEqual(model.step, .password)
    XCTAssertEqual(model.error, E2EEGuide.text("e2ee.away.typed.wrong"))
    XCTAssertEqual(model.password, "not the right one")
    model.back()
    XCTAssertEqual(model.step, .ask)
    XCTAssertNil(model.error)
  }

  func testAWorkspaceTheBackupLacksLeadsToThePeopleWhoCanHelp() async {
    for (role, others, step) in [
      ("owner", [], E2EELostAccessModel.Step.locked),
      ("owner", [member("ada", "member")], .help),
      ("member", [member("ada", "owner")], .help),
    ] {
      let model = await model(team: [member("me", role)] + others) { _ in
        .init(ok: false, errorCode: "e2ee_recovery_workspace_not_backed_up")
      }
      model.choose(.password)
      model.password = "correct horse battery"
      await model.submitPassword()
      XCTAssertEqual(model.standing, .notIncluded)
      model.showHelp()
      XCTAssertEqual(model.step, step)
      model.back()
      XCTAssertEqual(model.step, .restored)
    }
  }

  func testAnUnknownRoleNeverOffersDeletion() async {
    let model = await model()
    model.showHelp()
    XCTAssertEqual(model.step, .help)
    XCTAssertNil(model.me)
  }

  func testAnotherDeviceMayLetThisPhoneInMeanwhile() async {
    let model = await model()
    model.choose(.password)
    unlocked = true
    model.sync()
    XCTAssertEqual(model.step, .restored)
    XCTAssertEqual(model.standing, .opened)
    XCTAssertFalse(model.canGoBack)
  }
}
