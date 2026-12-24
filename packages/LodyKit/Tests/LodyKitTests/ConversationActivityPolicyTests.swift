import LodyCore
import XCTest

@testable import LodyKit

/// Protected assumption: an encrypted workspace has the same conversation Live Activity as a
/// standard one once unlocked, waiting for the unlock never ends it, and lost access always does.
final class ConversationActivityPolicyTests: XCTestCase {
  private typealias Policy = ConversationActivityPolicy

  private func activity(
    _ id: String, workspace: String, user: String = "user", access: Policy.ContentAccess = .available
  ) -> Policy.ExistingActivity {
    .init(
      id: id, activityId: "lody-conversations:v5:\(workspace):\(user)", workspaceId: workspace,
      lifecycle: .active, contentAccess: access
    )
  }

  private func plan(
    _ activities: [Policy.ExistingActivity], access: Policy.ContentAccess, loading: Bool = false,
    workspace: String = "secret", mode: Policy.WorkspaceMode = .e2ee
  ) -> Policy.ExistingPlan {
    Policy.planExisting(activities, context: .init(
      supported: true, preferenceEnabled: true, systemAuthorized: true, userId: "user",
      workspaceId: workspace, workspaceMode: mode, contentAccess: access, loading: loading
    ))
  }

  private func access(
    _ kind: RuntimeContract.E2eeWorkspaceStateKind?, reason: String? = nil, requiresRecovery: Bool = false,
    showsContent: Bool = true, synced: Bool = true
  ) -> Policy.ContentAccess {
    Policy.contentAccess(
      mode: .e2ee,
      e2eeState: kind.map {
        E2EEWorkspaceState(workspaceId: "secret", kind: $0, reason: reason, requiresRecovery: requiresRecovery)
      },
      showsEncryptedContent: showsContent, catalogSynced: synced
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
    // A locked workspace stays loading in the WebView runtime until it is unlocked.
    for loading in [false, true] {
      XCTAssertEqual(
        plan(
          [activity("own", workspace: "secret"), activity("other", workspace: "plain")],
          access: .pending, loading: loading
        ),
        .deferReconcile(endImmediately: ["other"])
      )
    }
  }

  func testLostAccessEndsAnActivityWhileAnotherWorkspaceIsLoading() {
    let activities = [
      activity("denied", workspace: "secret", access: .denied), activity("kept", workspace: "previous"),
    ]
    XCTAssertEqual(
      plan(activities, access: .available, loading: true, workspace: "plain", mode: .plaintext),
      .deferReconcile(endImmediately: ["denied"])
    )
    XCTAssertEqual(
      plan(activities, access: .pending, workspace: "new", mode: .unknown),
      .deferReconcile(endImmediately: ["denied"])
    )
  }

  func testLosingTheLastWorkspaceEndsItsActivity() {
    let own = [activity("own", workspace: "secret")]
    XCTAssertEqual(
      plan(own, access: .pending, workspace: "", mode: .unknown), .disabled(endImmediately: ["own"])
    )
    XCTAssertEqual(
      plan(own, access: .pending, loading: true, workspace: "", mode: .unknown), .deferReconcile(endImmediately: [])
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
    XCTAssertEqual(access(.unlocked, synced: false), .pending)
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

  func testWidgetHidesTitlesUnlessTheWorkspaceIsKnownToBeStandard() {
    let hides = { (id: String, show: Bool) in
      SealedNotificationWorkspaces.hidesActivityContent(id, showContent: show, isPlaintext: { $0 == "plain" })
    }
    XCTAssertTrue(hides("never-read", false))
    XCTAssertFalse(hides("plain", false))
    XCTAssertFalse(hides("never-read", true))
  }

  func testHidingContentKeepsWaitingPermissionStatusButNoTitle() throws {
    let state = LodyConversationLiveActivityAttributes.ContentState(
      totalCount: 1,
      statusCounts: .init(permission: 1, question: 0, running: 0, unread: 0),
      items: [.init(
        id: "session", status: .permission, statusLabel: "permission",
        agentLogoKind: "codex", agentLogoText: "CO",
        title: "Rotate secret keys", updatedAt: 1, updatedAtLabel: "now"
      )],
      updatedAt: 1
    )
    let hidden = state.hidingContent()
    let json = String(decoding: try JSONEncoder().encode(hidden), as: UTF8.self)
    XCTAssertFalse(json.contains("secret"))
    XCTAssertEqual(hidden.items[0].status, .permission)
    XCTAssertEqual(hidden.statusCounts.permission, 1)
    XCTAssertEqual(hidden.totalCount, 1)
  }

  /// Protected assumption: Live Activities started by older app versions or push payloads
  /// carrying legacy lock-screen approval keys must still decode cleanly and surface the
  /// waiting-for-approval state.
  func testLegacyPermissionApprovalPayloadDecodesCleanly() throws {
    let legacyJSON = Data("""
      {
        "totalCount": 1,
        "statusCounts": {
          "permission": 1,
          "question": 0,
          "running": 0,
          "unread": 0
        },
        "items": [
          {
            "id": "session-1",
            "status": "permission",
            "statusLabel": "permission",
            "permissionRequestId": "req-123",
            "permissionCommand": "deploy secret-host",
            "permissionResponseState": "sending",
            "agentLogoKind": "codex",
            "agentLogoText": "CO",
            "title": "Deploy service",
            "updatedAt": 1700000000000,
            "updatedAtLabel": "now"
          }
        ],
        "updatedAt": 1700000000000
      }
      """.utf8)

    let decoded = try JSONDecoder().decode(
      LodyConversationLiveActivityAttributes.ContentState.self,
      from: legacyJSON
    )
    XCTAssertEqual(decoded.totalCount, 1)
    XCTAssertEqual(decoded.statusCounts.permission, 1)
    XCTAssertEqual(decoded.items.count, 1)
    XCTAssertEqual(decoded.items[0].id, "session-1")
    XCTAssertEqual(decoded.items[0].status, .permission)
    XCTAssertEqual(decoded.items[0].title, "Deploy service")

    let reencoded = String(decoding: try JSONEncoder().encode(decoded), as: UTF8.self)
    XCTAssertFalse(reencoded.contains("permissionRequestId"))
    XCTAssertFalse(reencoded.contains("permissionCommand"))
    XCTAssertFalse(reencoded.contains("permissionResponseState"))
  }

  /// Protected assumption: a session waiting for approval still appears as `.permission`
  /// in the Live Activity summary with accurate permission counts.
  @MainActor
  func testWaitingPermissionSessionStaysInSummary() {
    var session = SessionItem(id: "s-perm")
    session.userId = "user"
    session.title = "Approve migration"
    session.status = "requestPermission"
    session.agentType = "codex"
    session.lastMessageAt = 1_000
    let list = SessionListState(
      userId: "user",
      workspaceId: "ws-1",
      catalog: SessionCatalog(sessions: [session]),
      syncedAt: 1_000
    )
    let summary = ConversationActivities.summary(list)
    XCTAssertEqual(summary.totalCount, 1)
    XCTAssertEqual(summary.statusCounts.permission, 1)
    XCTAssertEqual(summary.items.first?.id, "s-perm")
    XCTAssertEqual(summary.items.first?.status, .permission)
  }
}
