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
  func testAnEncryptedWorkspaceOpensAfterRecoveryIsSetUpOrPutOff() async {
    let blocked = WorkspaceCreationAvailability(canCreateFree: false, current: 2, limit: 2, hasPendingWorkspace: false)
    let standardOnly = CreateWorkspaceModel(
      createStandardAction: { _, _ in throw CancellationError() },
      onStandardComplete: { _ in }
    )
    standardOnly.kind = .encrypted
    XCTAssertEqual(standardOnly.kind, .standard)

    var outcome: E2EERecoverySetupModel.Outcome?
    let model = CreateWorkspaceModel(
      initialKind: .encrypted,
      allowEncrypted: true,
      checkAvailability: { blocked },
      createStandardAction: { _, _ in throw CancellationError() },
      createEncryptedAction: { params in
        XCTAssertEqual(params, .init(name: "New Team"))
        return Self.encryptedWorkspace
      },
      makeRecovery: { _, name in
        E2EERecoverySetupModel(workspaceName: name, recovery: E2EERecoveryPreview(.empty).makeModel())
      },
      onStandardComplete: { _ in XCTFail() },
      onEncryptedComplete: { id, result in
        XCTAssertEqual(id, Self.encryptedWorkspace.workspaceId)
        outcome = result
      }
    )
    model.workspaceName = " New Team "
    await model.loadAvailability()
    XCTAssertTrue(model.isBlockedByLimit)
    model.submit()
    XCTAssertFalse(model.isSubmitting)

    model.availability = .init(canCreateFree: true, current: 1, limit: 2, hasPendingWorkspace: false)
    XCTAssertNil(model.recovery)
    XCTAssertNil(outcome)
    model.submit()
    await settle(model)
    XCTAssertEqual(model.step, .recovery)
    XCTAssertNil(outcome)

    // Creating the last free workspace does not stop its recovery.
    model.availability = blocked
    model.recovery?.skip()
    XCTAssertEqual(outcome, .skipped)
  }

  @MainActor
  func testRecoverySetupBacksUpTheNewWorkspace() async throws {
    let setup = E2EERecoverySetupModel(workspaceName: "New Team", recovery: E2EERecoveryPreview(.empty).makeModel())
    var outcomes: [E2EERecoverySetupModel.Outcome] = []
    setup.onFinish = { outcomes.append($0) }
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
    await setup.load()
    setup.skip()
    XCTAssertEqual(outcomes, [.backedUp])
  }

  @MainActor
  func testRecoverySetupOpensTheBackupTheAccountHas() async throws {
    let setup = E2EERecoverySetupModel(workspaceName: "New Team", recovery: E2EERecoveryPreview(.existing).makeModel())
    await setup.load()
    XCTAssertEqual(setup.action?.draft.opensBackup, true)
    XCTAssertEqual(setup.methods, [.password], "Only the ways that backup has are offered")
    let original = try XCTUnwrap(setup.action)
    original.draft.openPassword = "not the right one"
    setup.openReplacement()
    let replacement = try XCTUnwrap(setup.action)
    XCTAssertEqual(replacement.draft.action, .replace)
    XCTAssertFalse(replacement.draft.compromised)
    XCTAssertTrue(replacement.draft.openPassword.isEmpty)
    setup.back()
    XCTAssertEqual(setup.action?.draft.action, .backUp)
    XCTAssertEqual(setup.action?.draft.openPassword, "")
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
        createStandardAction: { _, _ in
          attempts.append(.standard)
          throw URLError(.notConnectedToInternet)
        },
        createEncryptedAction: { params in
          XCTAssertNil(params.resumeOnly)
          attempts.append(.encrypted)
          throw URLError(.notConnectedToInternet)
        },
        onStandardComplete: { _ in XCTFail() },
        onEncryptedComplete: { _, _ in XCTFail() }
      )
      model.workspaceName = "New Team"
      for current in [nil, 1] {
        availability = current.map { .init(canCreateFree: true, current: $0, limit: 2, hasPendingWorkspace: false) }
        await model.loadAvailability()
        XCTAssertTrue(model.canSubmit)
        model.submit()
        XCTAssertFalse(model.canSubmit)
        await settle(model)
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
      handles: .init(
        accountId: "account",
        isAvailable: { _ in true },
        hasPending: { E2EEKeychain.pendingCreationSlot(name: $0, handle: $1) == slot }
      ),
      createStandardAction: { _, _ in fatalError("No standard submission expected") },
      createEncryptedAction: { params in
        requests.append(params)
        if requests.count == 1 { throw URLError(.notConnectedToInternet) }
        throw DataRuntime.failure("free_workspace_limit_reached", "Limit reached")
      },
      onStandardComplete: { _ in XCTFail() },
      onEncryptedComplete: { _, _ in XCTFail() }
    )
    model.workspaceName = "Another Team"
    await model.resolveHandle()
    XCTAssertFalse(model.canSubmit, "A pending billing workspace does not identify a retry")
    model.workspaceName = "  Acme Encrypted "
    await model.resolveHandle()
    XCTAssertTrue(model.canSubmit)
    model.kind = .standard
    await model.resolveHandle()
    XCTAssertFalse(model.canSubmit)
    model.kind = .encrypted
    model.workspaceName = "New Team"
    XCTAssertFalse(model.canSubmit, "The answer for another name does not count")
    model.workspaceName = "Acme Encrypted"
    await model.resolveHandle()
    model.submit()
    await settle(model)
    // The saved request named no handle, so the retry names none either.
    XCTAssertEqual(requests, [.init(name: "Acme Encrypted", resumeOnly: true)])
    XCTAssertTrue(model.canSubmit)

    // If the runtime can no longer recover the original request, stay on the quota notice.
    model.submit()
    await settle(model)
    XCTAssertTrue(model.isBlockedByLimit)
    XCTAssertFalse(model.canSubmit)
    XCTAssertNil(model.errorMessage)
  }

  func testHandleSuggestionsAndRules() {
    let suggestions = WorkspaceHandle.suggestions(name: "  Équipe & Co.  ", accountId: "account")
    XCTAssertEqual(suggestions.first, "equipe-co")
    XCTAssertEqual(suggestions.count, 2)
    XCTAssertEqual(suggestions, WorkspaceHandle.suggestions(name: "Équipe & Co.", accountId: "account"))
    XCTAssertNotEqual(suggestions[1], WorkspaceHandle.suggestions(name: "Équipe & Co.", accountId: "other")[1])
    XCTAssertEqual(WorkspaceHandle.suggestions(name: "设计团队", accountId: "account").first, "workspace")
    XCTAssertTrue(WorkspaceHandle.suggestions(name: " ", accountId: "account").isEmpty)
    for handle in WorkspaceHandle.suggestions(name: String(repeating: "a", count: 39) + " b", accountId: "account") {
      XCTAssertNotEqual(WorkspaceHandle.problem(handle), .invalidLength)
    }

    XCTAssertEqual(WorkspaceHandle.typed("-Acme--Team-"), "acme-team-")
    XCTAssertEqual(WorkspaceHandle.problem("ab"), .invalidLength)
    XCTAssertEqual(WorkspaceHandle.problem("acme_team"), .invalidChars)
    XCTAssertEqual(WorkspaceHandle.problem("acme-"), .invalidTrailing)
    XCTAssertEqual(WorkspaceHandle.problem("docs"), .unavailable, "The site uses it itself")
    XCTAssertNil(WorkspaceHandle.problem("abc"))
  }

  @MainActor
  func testATakenSuggestionGivesWayAndATypedHandleStays() async {
    var available: [String: Bool] = ["design-team": false, "mine": false]
    var sent: [String?] = []
    let model = CreateWorkspaceModel(
      handles: .init(accountId: "account", isAvailable: { available[$0] }),
      createStandardAction: { _, handle in
        sent.append(handle)
        throw URLError(.notConnectedToInternet)
      },
      onStandardComplete: { _ in }
    )
    let second = WorkspaceHandle.suggestions(name: "Design Team", accountId: "account")[1]
    available[second] = true
    model.workspaceName = "Design Team"
    XCTAssertEqual(model.handleState, .checking)
    XCTAssertFalse(model.canSubmit)
    await model.resolveHandle()
    XCTAssertEqual(model.handle, second)
    XCTAssertEqual(model.handleState, .free)
    model.submit()
    await settle(model)
    XCTAssertEqual(sent, [second])

    model.typedHandle = "mine"
    await model.resolveHandle()
    XCTAssertEqual(model.handle, "mine")
    XCTAssertEqual(model.handleState, .refused(.unavailable))
    XCTAssertFalse(model.canSubmit)

    // Offline, the server decides.
    model.typedHandle = "not-checked"
    await model.resolveHandle()
    XCTAssertEqual(model.handleState, .unknown)
    XCTAssertTrue(model.canSubmit)
  }

  @MainActor
  func testAHandleTheServiceRefusesIsNotSentAgain() async {
    var sent: [String?] = []
    let model = CreateWorkspaceModel(
      initialKind: .encrypted,
      allowEncrypted: true,
      handles: .init(accountId: "account", isAvailable: { _ in nil }),
      createStandardAction: { _, _ in fatalError("No standard submission expected") },
      createEncryptedAction: { params in
        sent.append(params.slug)
        guard sent.count == 2 else { throw DataRuntime.failure("workspace_slug_taken", "Taken") }
        return Self.encryptedWorkspace
      },
      onStandardComplete: { _ in XCTFail() }
    )
    model.workspaceName = "Design Team"
    model.typedHandle = "mine"
    await model.resolveHandle()
    model.submit()
    await settle(model)
    XCTAssertEqual(model.handleState, .refused(.unavailable), "A typed handle stays and says what is wrong")
    XCTAssertFalse(model.canSubmit)

    // Nobody chose a suggestion, so the next one is tried at once.
    sent = []
    model.typedHandle = nil
    await model.resolveHandle()
    model.submit()
    await settle(model)
    XCTAssertEqual(sent, WorkspaceHandle.suggestions(name: "Design Team", accountId: "account"))
    XCTAssertNil(model.errorMessage)
  }

  @MainActor
  func testAnUnsavedRecoveryFileKeepsTheSetupOpen() async throws {
    var made = false
    let plan = { (backedUp: Bool) in
      RuntimeContract.E2eeRecoveryVaultPlan(
        hasVault: backedUp, replacing: false, hasPassword: false, hasFile: backedUp, passkeyCount: 0, passkeySupported: false,
        workspaces: [.init(workspaceId: "ws", name: "New Team", covered: backedUp, backedUp: backedUp)]
      )
    }
    let recovery = E2EERecoveryModel(workspaceId: "ws", canOpen: { true }) { params in
      guard params.operation == .vaultSetup else { return .init(ok: true, vaultPlan: plan(made)) }
      made = true
      return .init(ok: false, recoveryFileB64: "AA==", fileName: "a.lodyrecovery", errorCode: "e2ee_recovery_file_cancelled")
    }
    let setup = E2EERecoverySetupModel(workspaceName: "New Team", recovery: recovery)
    setup.onFinish = { _ in XCTFail("The file is the only way into that backup") }
    await setup.load()
    setup.pick(.file)
    let action = try XCTUnwrap(setup.action)
    await action.submit()
    await setup.load()
    XCTAssertEqual(recovery.status, .backedUp)
    setup.openReplacement()
    XCTAssertTrue(setup.action === action)
    XCTAssertTrue(action.hasPendingSaveFile)
  }

  @MainActor
  func testCreateWorkspaceModelMapsStandardServerLimitError() async {
    let model = CreateWorkspaceModel(
      createStandardAction: { _, _ in
        throw AuthFailure(message: "Forbidden", code: "free_workspace_limit_reached")
      },
      onStandardComplete: { _ in XCTFail() }
    )

    // A page closed while it waits still has to report the refusal.
    var reported: [String] = []
    model.onStandardFailed = { reported.append($0) }
    model.workspaceName = "Another Workspace"
    model.submit()
    await settle(model)
    XCTAssertEqual(model.errorMessage, String(localized: "workspace.create.freeLimitGeneric", bundle: .lody))
    XCTAssertEqual(reported, [String(localized: "workspace.create.freeLimitGeneric", bundle: .lody)])
  }

  private static let encryptedWorkspace = RuntimeContract.E2eeCreateWorkspaceResult(
    workspaceId: "ws-e2ee",
    genesisHash: String(repeating: "a", count: 64),
    deviceId: String(repeating: "b", count: 64),
    safetyNumber: "12345 67890"
  )

  @MainActor
  private func settle(_ model: CreateWorkspaceModel) async {
    for _ in 0..<50 where model.isSubmitting { await Task.yield() }
    XCTAssertFalse(model.isSubmitting)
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
