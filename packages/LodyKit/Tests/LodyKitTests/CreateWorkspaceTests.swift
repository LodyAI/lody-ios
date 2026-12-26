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
  func testCreateWorkspaceModelStandardLimitAndEncryptedFlow() async {
    let blockedAvailability = WorkspaceCreationAvailability(
      canCreateFree: false,
      current: 2,
      limit: 2,
      hasPendingWorkspace: false
    )
    var createdStandardNames: [String] = []
    var completedEncrypted: [String] = []
    var stepChanges: [CreateWorkspaceModel.Step] = []
    var exportResult = RuntimeContract.E2eeSaveFileResult(ok: true)

    let defaultModel = CreateWorkspaceModel(
      createStandardAction: { name in
        AuthWorkspace(id: "ws-default", name: name, slug: "ws-default", image: nil, contentMode: .plaintext)
      },
      createEncryptedAction: { _ in fatalError("Encrypted creation disabled by default") },
      onExportRecovery: { _, _, _ in },
      onStandardComplete: { _ in },
      onEncryptedComplete: { _ in }
    )
    XCTAssertFalse(defaultModel.allowEncrypted)
    XCTAssertTrue(defaultModel.requiresRecoveryPassword)
    defaultModel.kind = .encrypted
    XCTAssertEqual(defaultModel.kind, .standard)

    let model = CreateWorkspaceModel(
      requiresRecoveryPassword: true,
      allowEncrypted: true,
      checkAvailability: { blockedAvailability },
      createStandardAction: { name in
        createdStandardNames.append(name)
        return AuthWorkspace(id: "ws-std", name: name, slug: "ws-std", image: nil, contentMode: .plaintext)
      },
      createEncryptedAction: { params in
        XCTAssertEqual(params.recoveryPassword, "secret-passphrase")
        XCTAssertNil(params.resumeOnly)
        return RuntimeContract.E2eeCreateWorkspaceResult(
          workspaceId: "ws-e2ee",
          genesisHash: String(repeating: "a", count: 64),
          deviceId: String(repeating: "b", count: 64),
          safetyNumber: "12345 67890",
          recoveryBundleJson: "{\"v\":2}",
          recoveryFileName: "test.lodykey.json"
        )
      },
      onExportRecovery: { _, _, completion in completion(exportResult) },
      onStandardComplete: { _ in },
      onEncryptedComplete: { completedEncrypted.append($0.workspaceId) }
    )
    model.onStepChanged = { stepChanges.append($0) }

    model.workspaceName = "New Team"
    XCTAssertTrue(model.canSubmit)

    await model.loadAvailability()
    XCTAssertTrue(model.isBlockedByLimit)
    XCTAssertFalse(model.canSubmit)
    model.submit()
    XCTAssertFalse(model.isSubmitting)

    model.kind = .encrypted
    model.recoveryPassword = "secret-passphrase"
    model.confirmPassword = model.recoveryPassword
    XCTAssertTrue(model.isBlockedByLimit)
    XCTAssertFalse(model.canSubmit)
    model.submit()
    XCTAssertFalse(model.isSubmitting)
    XCTAssertEqual(model.step, .form)

    model.availability = .init(canCreateFree: true, current: 1, limit: 2, hasPendingWorkspace: false)
    XCTAssertFalse(model.isBlockedByLimit)
    XCTAssertTrue(model.canSubmit)
    model.recoveryPassword = ""
    model.confirmPassword = ""
    XCTAssertFalse(model.canSubmit, "Without a password no recovery file can be unlocked")
    model.recoveryPassword = "  "
    model.confirmPassword = "  "
    XCTAssertFalse(model.canSubmit)

    // Short passwords (< 12 NFC scalars) are rejected.
    model.recoveryPassword = "secret"
    model.confirmPassword = "secret"
    XCTAssertTrue(model.passwordTooShort)
    XCTAssertFalse(model.canSubmit)

    model.recoveryPassword = "  secret-passphrase  "
    model.confirmPassword = "other-passphrase"
    XCTAssertFalse(model.passwordTooShort)
    XCTAssertTrue(model.passwordMismatch)
    XCTAssertFalse(model.canSubmit)

    model.confirmPassword = "secret-passphrase"
    XCTAssertFalse(model.passwordMismatch)
    XCTAssertTrue(model.canSubmit)

    model.submit()
    for _ in 0..<20 where model.step == .form {
      await Task.yield()
    }
    guard case .recovery(let result) = model.step else {
      return XCTFail("Expected encrypted submission to transition to recovery step")
    }
    XCTAssertEqual(result.workspaceId, "ws-e2ee")
    XCTAssertEqual(stepChanges.count, 1)
    XCTAssertTrue(model.recoveryPassword.isEmpty)
    XCTAssertTrue(model.confirmPassword.isEmpty)

    // Creating the last workspace must not prevent saving its recovery file.
    model.availability = blockedAvailability
    // Done remains gated until recovery bundle is exported and verified.
    model.finish()
    XCTAssertTrue(completedEncrypted.isEmpty)

    exportResult = .init(ok: false, errorCode: "e2ee_recovery_file_unreadable")
    model.exportRecoveryFile()
    XCTAssertFalse(model.recoverySaved)
    XCTAssertNotNil(model.errorMessage)

    exportResult = .init(ok: false, errorCode: "e2ee_recovery_file_cancelled")
    model.exportRecoveryFile()
    XCTAssertFalse(model.recoverySaved)
    XCTAssertNil(model.errorMessage)

    exportResult = .init(ok: true)
    model.exportRecoveryFile()
    XCTAssertTrue(model.recoverySaved)
    XCTAssertNil(model.errorMessage)
    model.finish()
    XCTAssertEqual(completedEncrypted, ["ws-e2ee"])
    XCTAssertTrue(createdStandardNames.isEmpty)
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
        onExportRecovery: { _, _, _ in },
        onStandardComplete: { _ in XCTFail() },
        onEncryptedComplete: { _ in XCTFail() }
      )
      model.workspaceName = "New Team"
      model.recoveryPassword = "secret-passphrase"
      model.confirmPassword = model.recoveryPassword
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
      onExportRecovery: { _, _, _ in },
      onStandardComplete: { _ in XCTFail() },
      onEncryptedComplete: { _ in XCTFail() }
    )
    model.workspaceName = "Another Team"
    model.recoveryPassword = "secret-passphrase"
    model.confirmPassword = model.recoveryPassword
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
    XCTAssertEqual(requests, [.init(name: "Acme Encrypted", recoveryPassword: "secret-passphrase", resumeOnly: true)])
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
      onExportRecovery: { _, _, _ in },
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
