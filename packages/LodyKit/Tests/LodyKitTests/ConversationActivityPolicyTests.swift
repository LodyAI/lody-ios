import LodyCore
import XCTest

@testable import LodyKit

/// Protected assumption: an encrypted workspace has the same conversation Live Activity as a
/// standard one once unlocked, waiting for the unlock never ends it, and lost access always does.
final class ConversationActivityPolicyTests: XCTestCase {
  private typealias Policy = ConversationActivityPolicy

  private func activity(_ id: String, workspace: String, user: String = "user") -> Policy.ExistingActivity {
    .init(
      id: id, activityId: "lody-conversations:v5:\(workspace):\(user)", workspaceId: workspace, lifecycle: .active
    )
  }

  private func plan(
    _ activities: [Policy.ExistingActivity], access: Policy.ContentAccess, loading: Bool = false
  ) -> Policy.ExistingPlan {
    Policy.planExisting(activities, context: .init(
      supported: true, preferenceEnabled: true, systemAuthorized: true, userId: "user",
      workspaceId: "secret", workspaceMode: .e2ee, contentAccess: access, loading: loading
    ))
  }

  private func access(
    _ kind: RuntimeContract.E2eeWorkspaceStateKind?, reason: String? = nil, requiresRecovery: Bool = false,
    showsContent: Bool = true
  ) -> Policy.ContentAccess {
    Policy.contentAccess(
      mode: .e2ee,
      e2eeState: kind.map {
        E2EEWorkspaceState(workspaceId: "secret", kind: $0, reason: reason, requiresRecovery: requiresRecovery)
      },
      showsEncryptedContent: showsContent
    )
  }

  func testUnlockedEncryptedWorkspaceKeepsOnlyItsOwnActivity() {
    XCTAssertEqual(
      plan([activity("other", workspace: "plain"), activity("own", workspace: "secret")], access: .available),
      .ready(keepId: "own", endImmediately: ["other"], endedSummaryIds: [])
    )
  }

  func testLoadingKeepsTheUsersEncryptedActivityAndEndsAnotherUsers() {
    XCTAssertEqual(
      plan(
        [activity("own", workspace: "secret"), activity("foreign", workspace: "secret", user: "else")],
        access: .available, loading: true
      ),
      .deferReconcile(endImmediately: ["foreign"])
    )
  }

  func testWaitingForUnlockKeepsOwnActivityAndEndsOtherWorkspaces() {
    XCTAssertEqual(
      plan([activity("own", workspace: "secret"), activity("other", workspace: "plain")], access: .pending),
      .deferReconcile(endImmediately: ["other"])
    )
  }

  func testDeniedAccessEndsEverythingEvenWhileLoading() {
    XCTAssertEqual(
      plan([activity("own", workspace: "secret")], access: .denied, loading: true),
      .disabled(endImmediately: ["own"])
    )
  }

  func testAccessFollowsUnlockState() {
    XCTAssertEqual(access(.unlocked), .available)
    XCTAssertEqual(access(nil), .pending)
    XCTAssertEqual(access(.locked), .pending)
    XCTAssertEqual(access(.awaitingKeys), .pending)
    XCTAssertEqual(access(.error, reason: "offline"), .pending)
    XCTAssertEqual(access(.locked, requiresRecovery: true), .denied)
    XCTAssertEqual(access(.revoked), .denied)
    XCTAssertEqual(access(.upgradeRequired), .denied)
    XCTAssertEqual(access(.error, reason: "ledger_rejected"), .denied)
  }

  func testLockScreenSwitchOnlyAffectsEncryptedWorkspaces() {
    XCTAssertEqual(access(.unlocked, showsContent: false), .denied)
    XCTAssertEqual(
      Policy.contentAccess(mode: .plaintext, e2eeState: nil, showsEncryptedContent: false), .available
    )
  }

  func testHidingContentKeepsStatusButNoTitleOrCommand() throws {
    let state = LodyConversationLiveActivityAttributes.ContentState(
      totalCount: 1,
      statusCounts: .init(permission: 1, question: 0, running: 0, unread: 0),
      items: [.init(
        id: "session", status: .permission, statusLabel: "permission", permissionRequestId: "request",
        permissionCommand: "deploy secret-host", agentLogoKind: "codex", agentLogoText: "CO",
        title: "Rotate secret keys", updatedAt: 1, updatedAtLabel: "now"
      )],
      updatedAt: 1
    )
    let hidden = state.hidingContent()
    let json = String(decoding: try JSONEncoder().encode(hidden), as: UTF8.self)
    XCTAssertFalse(json.contains("secret"))
    XCTAssertNil(hidden.items[0].permissionRequestId)
    XCTAssertEqual(hidden.items[0].status, .permission)
    XCTAssertEqual(hidden.statusCounts.permission, 1)
    XCTAssertEqual(hidden.totalCount, 1)
  }
}
