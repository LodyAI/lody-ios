import LodyCore
import XCTest
@testable import LodyKit

@MainActor
final class E2EELostAccessTests: XCTestCase {
  private let id = "ws-acme"
  private var requests: [RuntimeContract.E2eeRecoveryParams] = []
  private var unlocked = false
  private var awaitingKeys = false

  override func setUp() async throws {
    requests = []
    unlocked = false
    awaitingKeys = false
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
      userId: { "me" }, isUnlocked: { [self] _ in unlocked },
      isAwaitingKeys: { [self] _ in awaitingKeys }, requestUnlock: { _ in }, isChecking: { _ in false }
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

  private func restoreWithPassword(_ model: E2EELostAccessModel) async {
    model.choose(.password)
    model.password = "a long enough password"
    await model.submitPassword()
  }

  func testAnUnfinishedRestoreCanBeTriedAgainAndKeepsWhatItReached() async {
    typealias Outcome = RuntimeContract.E2eeRecoveryRestoredWorkspaceOutcome
    let cases: [(first: Outcome, retry: Outcome, standing: E2EELostAccessModel.Standing)] = [
      (.awaitingKeys, .restored, .opened),
      (.awaitingKeys, .failed, .waiting),
      (.awaitingKeys, .notBackedUp, .waiting),
      (.failed, .awaitingKeys, .waiting),
      (.failed, .notBackedUp, .failed),
      (.notBackedUp, .failed, .failed),
    ]
    for (first, retry, standing) in cases {
      requests = []
      let model = await model { [self] _ in
        // A retry leaves out the workspace that the first attempt opened.
        requests.count == 1
          ? .init(ok: false, restoreOutcomes: [
            .init(workspaceId: id, name: "Acme", outcome: first),
            .init(workspaceId: "ws-other", name: "Other", outcome: .restored),
          ])
          : .init(ok: retry == .restored, restoreOutcomes: [.init(workspaceId: id, name: "Acme", outcome: retry)])
      }
      await restoreWithPassword(model)
      model.tryAgain()
      XCTAssertEqual(model.step, .ask)
      model.back()
      XCTAssertEqual(model.step, .restored, "What came back stays in reach")
      model.tryAgain()
      await restoreWithPassword(model)
      XCTAssertEqual(model.step, .restored)
      XCTAssertEqual(model.standing, standing, "\(first) then \(retry)")
      XCTAssertEqual(model.outcomes.first { $0.workspaceId == "ws-other" }?.outcome, .restored)
    }
  }

  func testAnInterruptedAttemptShowsTheWorkspaceThatOpenedMeanwhile() async {
    let model = await model { [self] _ in
      unlocked = true
      return .init(ok: false, errorCode: "timeout")
    }
    await restoreWithPassword(model)
    XCTAssertEqual(model.step, .restored)
    XCTAssertEqual(model.standing, .opened)
    XCTAssertNil(model.error)
  }

  func testAnInterruptedAttemptKeepsThePasswordForARetry() async {
    let model = await model { _ in .init(ok: false, errorCode: "timeout") }
    await restoreWithPassword(model)
    XCTAssertEqual(model.step, .password)
    XCTAssertEqual(model.error, E2EERecoveryMessage.text(code: "timeout"))
    XCTAssertEqual(model.password, "a long enough password")
    await model.submitPassword()
    XCTAssertEqual(requests.count, 2)
  }

  func testARestoreWithoutOutcomesStillWaitsForAMissingKey() async {
    let model = await model()
    awaitingKeys = true
    await restoreWithPassword(model)
    XCTAssertEqual(model.standing, .waiting)
    unlocked = true
    model.sync()
    XCTAssertEqual(model.standing, .opened)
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
