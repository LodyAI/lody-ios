import Foundation
import LodyCore
import UIKit
import XCTest
@testable import LodyKit

final class CreateWorkspaceTests: XCTestCase {
  func testMakeWorkspaceSlugNormalizesAndFallsBack() {
    XCTAssertEqual(
      AuthAPI.makeWorkspaceSlug(name: "  Acme Team!  ", randomSuffix: { "1234abcd" }),
      "acme-team-1234abcd"
    )
    XCTAssertEqual(
      AuthAPI.makeWorkspaceSlug(name: "---", randomSuffix: { "deadbeef" }),
      "workspace-deadbeef"
    )
    let longName = String(repeating: "a", count: 60)
    let slug = AuthAPI.makeWorkspaceSlug(name: longName, randomSuffix: { "cafebabe" })
    XCTAssertEqual(slug, "\(String(repeating: "a", count: 40))-cafebabe")
  }

  func testAuthAPICreateWorkspaceCallsOrganizationCreateAndPropagatesLimitCode() async throws {
    final class Capture: @unchecked Sendable {
      var lastPath: String?
      var lastMethod: String?
      var lastBody: [String: Any]?
    }
    let capture = Capture()
    var api = AuthAPI()
    api.transport = { request in
      capture.lastPath = request.url?.path
      capture.lastMethod = request.httpMethod
      if let body = request.httpBody {
        capture.lastBody = try JSONSerialization.jsonObject(with: body) as? [String: Any]
      }
      let payload: [String: Any] = [
        "id": "org_123",
        "name": "Design Team",
        "slug": "design-team-1234",
      ]
      return (try JSONSerialization.data(withJSONObject: payload), 200)
    }

    let created = try await api.createWorkspace(token: "tok", name: "  Design Team  ", slug: "design-team-1234")
    XCTAssertEqual(capture.lastPath, "/api/auth/organization/create")
    XCTAssertEqual(capture.lastMethod, "POST")
    XCTAssertEqual(capture.lastBody?["name"] as? String, "Design Team")
    XCTAssertEqual(capture.lastBody?["slug"] as? String, "design-team-1234")
    XCTAssertEqual(created.id, "org_123")
    XCTAssertEqual(created.name, "Design Team")
    XCTAssertEqual(created.slug, "design-team-1234")

    do {
      _ = try await api.createWorkspace(token: "tok", name: "   ")
      XCTFail("Empty workspace name should fail")
    } catch {}

    api.transport = { _ in
      let err: [String: Any] = ["code": "free_workspace_limit_reached", "message": "Limit reached"]
      return (try JSONSerialization.data(withJSONObject: err), 403)
    }
    do {
      _ = try await api.createWorkspace(token: "tok", name: "Overflow")
      XCTFail("Expected server limit failure")
    } catch let failure as AuthFailure {
      XCTAssertEqual(failure.code, "free_workspace_limit_reached")
    }
  }

  func testWorkspaceCreationAvailabilityParsing() throws {
    for current in [1, 2] {
      let json = try JSONSerialization.data(withJSONObject: [
        "canCreateFree": current < 2, "current": current, "limit": 2,
      ])
      let value = try JSONSerialization.jsonObject(with: json)
      XCTAssertEqual(
        WorkspaceCreationAvailability.parse(value),
        .init(canCreateFree: current < 2, current: current, limit: 2, hasPendingWorkspace: false)
      )
    }
    let blocked = WorkspaceCreationAvailability.parse([
      "canCreateFree": false,
      "current": 2,
      "limit": 2,
      "pendingWorkspace": ["workspaceId": "ws_pending", "workspaceSlug": "pending"],
    ])
    XCTAssertEqual(
      blocked,
      WorkspaceCreationAvailability(canCreateFree: false, current: 2, limit: 2, hasPendingWorkspace: true)
    )
    XCTAssertNil(WorkspaceCreationAvailability.parse(["canCreateFree": true]))
    XCTAssertNil(WorkspaceCreationAvailability.parse(["canCreateFree": false, "current": true, "limit": 2]))
  }

  @MainActor
  func testAnEncryptedWorkspaceOpensAfterRecoveryIsSetUpOrPutOff() async throws {
    let blocked = WorkspaceCreationAvailability(canCreateFree: false, current: 2, limit: 2, hasPendingWorkspace: false)
    let standardOnly = CreateWorkspaceModel(
      createStandardAction: { _ in throw CancellationError() },
      createEncryptedAction: { _ in fatalError("Encrypted creation disabled by default") },
      onStandardComplete: { _ in },
      onEncryptedComplete: { _ in }
    )
    standardOnly.kind = .encrypted
    XCTAssertEqual(standardOnly.kind, .standard)

    var opened: [String] = []
    let model = CreateWorkspaceModel(
      initialKind: .encrypted,
      allowEncrypted: true,
      checkAvailability: { blocked },
      createStandardAction: { _ in throw CancellationError() },
      createEncryptedAction: { params in
        XCTAssertEqual(params, .init(name: "New Team"))
        return .init(
          workspaceId: "ws-e2ee",
          genesisHash: String(repeating: "a", count: 64),
          deviceId: String(repeating: "b", count: 64),
          safetyNumber: "12345 67890"
        )
      },
      makeRecovery: { _, name in
        E2EERecoverySetupModel(workspaceName: name, recovery: E2EERecoveryPreview(.empty).makeModel())
      },
      onStandardComplete: { _ in XCTFail() },
      onEncryptedComplete: { opened.append($0) }
    )
    model.workspaceName = " New Team "
    await model.loadAvailability()
    XCTAssertTrue(model.isBlockedByLimit)
    model.submit()
    XCTAssertFalse(model.isSubmitting)

    model.availability = .init(canCreateFree: true, current: 1, limit: 2, hasPendingWorkspace: false)
    model.submit()
    for _ in 0..<50 where model.isSubmitting { await Task.yield() }
    XCTAssertEqual(model.step, .recovery)
    XCTAssertEqual(opened, [])

    // Creating the last free workspace does not stop its recovery.
    model.availability = blocked
    try XCTUnwrap(model.recovery).skip()
    XCTAssertEqual(opened, ["ws-e2ee"])
  }

  @MainActor
  func testRecoverySetupBacksUpTheNewWorkspace() async throws {
    let setup = E2EERecoverySetupModel(workspaceName: "New Team", recovery: E2EERecoveryPreview(.empty).makeModel())
    let done = expectation(description: "backed up")
    setup.onFinish = { outcome in
      XCTAssertEqual(outcome, .backedUp)
      done.fulfill()
    }
    await setup.load()
    XCTAssertEqual(setup.methods, [.passkey, .password, .file])
    XCTAssertEqual(setup.method, .passkey)

    setup.pick(.password)
    let action = try XCTUnwrap(setup.action)
    XCTAssertEqual(setup.method, .password)
    action.draft.newPassword = "secret-passphrase"
    action.draft.confirmPassword = "secret-passphrasE"
    XCTAssertFalse(action.canSubmit)
    action.draft.confirmPassword = "secret-passphrase"
    await action.submit()
    await fulfillment(of: [done], timeout: 5)
  }

  @MainActor
  func testRecoverySetupOpensTheBackupTheAccountHas() async {
    let setup = E2EERecoverySetupModel(workspaceName: "New Team", recovery: E2EERecoveryPreview(.existing).makeModel())
    await setup.load()
    XCTAssertEqual(setup.action?.draft.opensBackup, true)
    XCTAssertEqual(setup.methods, [.password], "Only the ways that backup has are offered")
  }

  /// The reply was lost after the service made the backup.
  @MainActor
  func testAFailedAttemptThatMadeTheBackupIsContinuedByOpeningIt() async throws {
    var made = false
    var operations: [RuntimeContract.E2eeRecoveryParams] = []
    let recovery = E2EERecoveryModel(workspaceId: "ws", canOpen: { true }) { params in
      if params.operation == .vaultPlan {
        return .init(ok: true, vaultPlan: Self.plan(hasVault: made, hasPassword: made, backedUp: operations.count == 2))
      }
      operations.append(params)
      made = true
      if operations.count == 1 { throw URLError(.networkConnectionLost) }
      return .init(ok: true)
    }
    let setup = E2EERecoverySetupModel(workspaceName: "New Team", recovery: recovery)
    let done = expectation(description: "backed up")
    setup.onFinish = { outcome in
      XCTAssertEqual(outcome, .backedUp)
      done.fulfill()
    }
    await setup.load()
    setup.pick(.password)
    let first = try XCTUnwrap(setup.action)
    first.draft.newPassword = "secret-passphrase"
    first.draft.confirmPassword = "secret-passphrase"
    await first.submit()
    await setup.load()

    let second = try XCTUnwrap(setup.action)
    XCTAssertTrue(second.draft.opensBackup)
    XCTAssertEqual(setup.method, .password)
    XCTAssertNotNil(second.error, "The page still says why the first attempt failed")
    second.draft.openPassword = "secret-passphrase"
    await second.submit()
    await fulfillment(of: [done], timeout: 5)
    XCTAssertEqual(operations.map(\.password), ["secret-passphrase", "secret-passphrase"])
  }

  @MainActor
  func testTheRustRuntimeOffersNoFileAndCannotAddToABackup() async {
    let first = E2EERecoverySetupModel(workspaceName: "New Team", recovery: E2EERecoveryPreview(.empty).makeModel(backend: .rust))
    await first.load()
    XCTAssertEqual(first.methods, [.passkey, .password])
    first.pick(.file)
    XCTAssertEqual(first.method, .passkey)

    let later = E2EERecoverySetupModel(workspaceName: "New Team", recovery: E2EERecoveryPreview(.existing).makeModel(backend: .rust))
    await later.load()
    XCTAssertTrue(later.cannotAdd)
  }

  private static func plan(
    hasVault: Bool, hasPassword: Bool, backedUp: Bool
  ) -> RuntimeContract.E2eeRecoveryVaultPlan {
    .init(
      hasVault: hasVault, replacing: false, hasPassword: hasPassword, hasFile: false, passkeyCount: 0, passkeySupported: false,
      workspaces: [.init(workspaceId: "ws", name: "New Team", covered: backedUp, backedUp: backedUp)]
    )
  }

  @MainActor
  func testUnknownAndAvailableQuotaAllowBothKindsAndOfflineRetry() async {
    for kind in WorkspaceCreationKind.allCases {
      var attempts: [WorkspaceCreationKind] = []
      var availability: WorkspaceCreationAvailability?
      let model = CreateWorkspaceModel(
        initialKind: kind,
        allowEncrypted: true,
        checkAvailability: { availability },
        createStandardAction: { _ in
          attempts.append(.standard)
          throw URLError(.notConnectedToInternet)
        },
        createEncryptedAction: { params in
          XCTAssertNil(params.resumeOnly)
          attempts.append(.encrypted)
          throw URLError(.notConnectedToInternet)
        },
        onStandardComplete: { _ in XCTFail() },
        onEncryptedComplete: { _ in XCTFail() }
      )
      model.workspaceName = "New Team"
      for current in [nil, 1] {
        availability = current.map { .init(canCreateFree: true, current: $0, limit: 2, hasPendingWorkspace: false) }
        await model.loadAvailability()
        XCTAssertTrue(model.canSubmit)
        model.submit()
        XCTAssertFalse(model.canSubmit)
        for _ in 0..<20 where model.isSubmitting { await Task.yield() }
        XCTAssertNotNil(model.errorMessage)
        XCTAssertTrue(model.canSubmit)
      }
      XCTAssertEqual(attempts, [kind, kind])
    }
  }

  @MainActor
  func testFullQuotaOnlyAllowsMatchingEncryptedRetry() async {
    // Same slot as the lost-response case in e2ee-members.test.mjs.
    let slot = "workspace.create.pending.v1.7658f1f2e24c347d748944891d712aff"
    var requests: [RuntimeContract.E2eeCreateWorkspaceParams] = []
    let model = CreateWorkspaceModel(
      initialKind: .encrypted,
      allowEncrypted: true,
      initialAvailability: .init(canCreateFree: false, current: 2, limit: 2, hasPendingWorkspace: true),
      hasPendingCreation: { $0 == slot },
      createStandardAction: { _ in fatalError("No standard submission expected") },
      createEncryptedAction: { params in
        requests.append(params)
        if requests.count == 1 { throw URLError(.notConnectedToInternet) }
        throw DataRuntime.failure("free_workspace_limit_reached", "Limit reached")
      },
      onStandardComplete: { _ in XCTFail() },
      onEncryptedComplete: { _ in XCTFail() }
    )
    model.workspaceName = "Another Team"
    await model.checkPendingCreation()
    XCTAssertFalse(model.canSubmit, "A pending billing workspace does not identify a retry")
    model.workspaceName = "  Acme Encrypted "
    await model.checkPendingCreation()
    XCTAssertTrue(model.canSubmit)
    model.kind = .standard
    XCTAssertFalse(model.canSubmit)
    model.kind = .encrypted
    model.workspaceName = "New Team"
    XCTAssertFalse(model.canSubmit)
    model.submit()
    XCTAssertFalse(model.isSubmitting)
    model.workspaceName = "Acme Encrypted"
    model.submit()
    for _ in 0..<20 where model.isSubmitting { await Task.yield() }
    XCTAssertEqual(requests, [.init(name: "Acme Encrypted", resumeOnly: true)])
    XCTAssertTrue(model.canSubmit)

    // If the runtime can no longer recover the original request, stay on the quota notice.
    model.submit()
    for _ in 0..<20 where model.isSubmitting { await Task.yield() }
    XCTAssertTrue(model.isBlockedByLimit)
    XCTAssertFalse(model.canSubmit)
    XCTAssertNil(model.errorMessage)
  }

  @MainActor
  func testCreateWorkspaceModelMapsStandardServerLimitError() async {
    var standardCompletions = 0
    let model = CreateWorkspaceModel(
      createStandardAction: { _ in
        throw AuthFailure(message: "Forbidden", code: "free_workspace_limit_reached")
      },
      createEncryptedAction: { _ in
        fatalError("Unused")
      },
      onStandardComplete: { _ in standardCompletions += 1 },
      onEncryptedComplete: { _ in }
    )

    // A page closed while it waits still has to report the refusal.
    var reported: [String] = []
    model.onStandardFailed = { reported.append($0) }
    model.workspaceName = "Another Workspace"
    model.submit()
    for _ in 0..<20 where model.isSubmitting {
      await Task.yield()
    }
    XCTAssertEqual(model.errorMessage, String(localized: "workspace.create.freeLimitGeneric", bundle: .lody))
    XCTAssertEqual(reported, [String(localized: "workspace.create.freeLimitGeneric", bundle: .lody)])
    XCTAssertEqual(standardCompletions, 0)
  }

  @MainActor
  func testWorkspaceSwitcherPanelWithCreateActionShowsFooterRow() {
    let items = [
      LodyMenuItem(id: "w1", title: "Alpha", selected: true, monogram: "A"),
      LodyMenuItem(id: "w2", title: "Beta", monogram: "B"),
    ]
    let withoutCreate = WorkspaceSwitcherPanel(items: items, accountEmail: "u@lody.ai", maxWidth: 280) { _ in }
    withoutCreate.view.frame = CGRect(origin: .zero, size: withoutCreate.preferredContentSize)
    withoutCreate.view.layoutIfNeeded()

    let withCreate = WorkspaceSwitcherPanel(
      items: items,
      accountEmail: "u@lody.ai",
      maxWidth: 280,
      onCreateWorkspace: {}
    ) { _ in }
    withCreate.view.frame = CGRect(origin: .zero, size: withCreate.preferredContentSize)
    withCreate.view.layoutIfNeeded()

    func allControls(_ root: UIView) -> [UIControl] {
      root.subviews.flatMap { child -> [UIControl] in
        (child as? UIControl).map { [$0] } ?? allControls(child)
      }
    }

    let createRow = allControls(withCreate.view).first { $0.accessibilityIdentifier == "workspace-create-row" }
    XCTAssertNotNil(createRow)
    XCTAssertGreaterThanOrEqual(createRow?.frame.height ?? 0, 44)
    XCTAssertGreaterThan(withCreate.preferredContentSize.height, withoutCreate.preferredContentSize.height)
    XCTAssertFalse(allControls(withCreate.view).contains { $0.accessibilityIdentifier == "workspace-scan-row" })

    let withScan = WorkspaceSwitcherPanel(
      items: items,
      accountEmail: "u@lody.ai",
      maxWidth: 280,
      onCreateWorkspace: {},
      onScanToJoin: {}
    ) { _ in }
    withScan.view.frame = CGRect(origin: .zero, size: withScan.preferredContentSize)
    withScan.view.layoutIfNeeded()
    let scanRow = allControls(withScan.view).first { $0.accessibilityIdentifier == "workspace-scan-row" }
    XCTAssertGreaterThanOrEqual(scanRow?.frame.height ?? 0, 44)
    XCTAssertGreaterThan(withScan.preferredContentSize.height, withCreate.preferredContentSize.height)
  }

  func testAuthAPIDeleteWorkspaceCallsOrganizationDeleteAndValidatesId() async throws {
    final class Capture: @unchecked Sendable {
      var lastPath: String?
      var lastMethod: String?
      var lastAuth: String?
      var lastBody: [String: Any]?
    }
    let capture = Capture()
    var api = AuthAPI()
    api.transport = { request in
      capture.lastPath = request.url?.path
      capture.lastMethod = request.httpMethod
      capture.lastAuth = request.value(forHTTPHeaderField: "Authorization")
      if let body = request.httpBody {
        capture.lastBody = try JSONSerialization.jsonObject(with: body) as? [String: Any]
      }
      return (Data("{\"id\":\"org_123\"}".utf8), 200)
    }

    try await api.deleteWorkspace(token: "tok-del", workspaceId: "org_123")
    XCTAssertEqual(capture.lastPath, "/api/auth/organization/delete")
    XCTAssertEqual(capture.lastMethod, "POST")
    XCTAssertEqual(capture.lastAuth, "Bearer tok-del")
    XCTAssertEqual(capture.lastBody?["organizationId"] as? String, "org_123")

    do {
      try await api.deleteWorkspace(token: "tok-del", workspaceId: "../bad")
      XCTFail("Invalid workspace ID should be rejected")
    } catch {}

    api.transport = { _ in
      let err: [String: Any] = ["code": "workspace_deletion_in_progress", "message": "Busy"]
      return (try JSONSerialization.data(withJSONObject: err), 409)
    }
    do {
      try await api.deleteWorkspace(token: "tok-del", workspaceId: "org_123")
      XCTFail("Expected server error")
    } catch let failure as AuthFailure {
      XCTAssertEqual(failure.code, "workspace_deletion_in_progress")
    }
  }

  func testDeleteBillingGuardRulesMatchWeb() {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    // Free workspace and non-renewing gift: no guard.
    XCTAssertNil(WorkspaceDeleteBillingGuard.parse(["effectivePlanTier": "free", "cancelAtPeriodEnd": false], now: now))
    XCTAssertNil(WorkspaceDeleteBillingGuard.parse([
      "effectivePlanTier": "plus",
      "entitlementSource": "stripe_gift",
      "autoRenewAfterGift": false,
      "cancelAtPeriodEnd": false,
    ], now: now))
    // Missing/malformed tier fails open.
    XCTAssertNil(WorkspaceDeleteBillingGuard.parse(["cancelAtPeriodEnd": false], now: now))
    // Active paid subscription and renewing gift without cancelAtPeriodEnd: blocked.
    XCTAssertEqual(
      WorkspaceDeleteBillingGuard.parse([
        "effectivePlanTier": "plus",
        "entitlementSource": "stripe_subscription",
        "autoRenewAfterGift": false,
        "cancelAtPeriodEnd": false,
      ], now: now),
      .activeSubscription
    )
    XCTAssertEqual(
      WorkspaceDeleteBillingGuard.parse([
        "effectivePlanTier": "plus",
        "entitlementSource": "stripe_gift",
        "autoRenewAfterGift": true,
        "cancelAtPeriodEnd": false,
      ], now: now),
      .activeSubscription
    )
    // Cancel-scheduled subscription prefers future giftEndsAt, else currentPeriodEnd, and ignores Bool-bridged numbers.
    let futureGiftMs = (now.timeIntervalSince1970 + 86_400) * 1000
    let periodEndMs = (now.timeIntervalSince1970 + 3600) * 1000
    XCTAssertEqual(
      WorkspaceDeleteBillingGuard.parse([
        "effectivePlanTier": "plus",
        "entitlementSource": "stripe_gift",
        "autoRenewAfterGift": true,
        "cancelAtPeriodEnd": true,
        "giftEndsAt": futureGiftMs,
        "currentPeriodEnd": periodEndMs,
      ], now: now),
      .cancelScheduled(endDate: Date(timeIntervalSince1970: futureGiftMs / 1000))
    )
    XCTAssertEqual(
      WorkspaceDeleteBillingGuard.parse([
        "effectivePlanTier": "plus",
        "cancelAtPeriodEnd": true,
        "giftEndsAt": (now.timeIntervalSince1970 - 10) * 1000,
        "currentPeriodEnd": periodEndMs,
      ], now: now),
      .cancelScheduled(endDate: Date(timeIntervalSince1970: periodEndMs / 1000))
    )
    XCTAssertEqual(
      WorkspaceDeleteBillingGuard.parse([
        "effectivePlanTier": "plus",
        "cancelAtPeriodEnd": true,
        "giftEndsAt": true,
        "currentPeriodEnd": false,
      ], now: now),
      .cancelScheduled(endDate: nil)
    )
  }

  @MainActor
  func testWorkspaceRoleDeletePolicyAndErrorMappingInvariants() {
    XCTAssertEqual(WorkspaceRole(rawRole: "owner,admin"), .owner)
    XCTAssertEqual(WorkspaceRole(rawRole: " admin "), .admin)
    XCTAssertEqual(WorkspaceRole(rawRole: "member"), .member)

    XCTAssertTrue(WorkspaceRole.owner.canEditWorkspace)
    XCTAssertTrue(WorkspaceRole.owner.canDeleteWorkspace)
    XCTAssertTrue(WorkspaceRole.admin.canEditWorkspace)
    XCTAssertFalse(WorkspaceRole.admin.canDeleteWorkspace)
    XCTAssertFalse(WorkspaceRole.member.canEditWorkspace)
    XCTAssertFalse(WorkspaceRole.member.canDeleteWorkspace)

    let endDate = Date(timeIntervalSince1970: 1_893_456_000)
    XCTAssertEqual(WorkspaceDeletePolicy.resolve(role: .member, billingGuard: nil), .forbidden)
    XCTAssertEqual(WorkspaceDeletePolicy.resolve(role: .admin, billingGuard: .activeSubscription), .forbidden)
    XCTAssertEqual(WorkspaceDeletePolicy.resolve(role: .owner, billingGuard: .activeSubscription), .blockedActiveSubscription)
    XCTAssertEqual(
      WorkspaceDeletePolicy.resolve(role: .owner, billingGuard: .cancelScheduled(endDate: endDate)),
      .allowed(cancelScheduledEnd: endDate)
    )
    XCTAssertEqual(
      WorkspaceDeletePolicy.resolve(role: .owner, billingGuard: nil),
      .allowed(cancelScheduledEnd: nil)
    )

    XCTAssertEqual(
      DeleteWorkspaceConfirmController.mapError(AuthFailure(message: "Busy", code: "workspace_deletion_in_progress")),
      String(localized: "e2ee.security.deleteInProgressError", bundle: .lody)
    )
    XCTAssertEqual(
      DeleteWorkspaceConfirmController.mapError(AuthFailure(message: "Paid", code: "active_subscription")),
      String(localized: "workspace.delete.blockedMessage", bundle: .lody)
    )
    // Unrelated errors containing the word "subscription" must not be misclassified as billing blocks.
    XCTAssertEqual(
      DeleteWorkspaceConfirmController.mapError(AuthFailure(message: "realtime_subscription_dropped", code: "realtime_subscription_dropped")),
      "realtime_subscription_dropped"
    )
  }
}
