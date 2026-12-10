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

  func testWorkspaceCreationAvailabilityParsing() {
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

    let model = CreateWorkspaceModel(
      checkAvailability: { blockedAvailability },
      createStandardAction: { name in
        createdStandardNames.append(name)
        return AuthWorkspace(id: "ws-std", name: name, slug: "ws-std", image: nil, contentMode: .plaintext)
      },
      createEncryptedAction: { _, _ in
        RuntimeContract.E2eeCreateWorkspaceResult(
          workspaceId: "ws-e2ee",
          genesisHash: String(repeating: "a", count: 64),
          deviceId: String(repeating: "b", count: 64),
          safetyNumber: "12345 67890",
          recoveryBundleJson: "{\"v\":2}",
          recoveryFileName: "test.lodykey.json"
        )
      },
      onExportRecovery: { _, _, completion in completion(true) },
      onStandardComplete: { _ in },
      onEncryptedComplete: { completedEncrypted.append($0.workspaceId) }
    )
    model.onStepChanged = { stepChanges.append($0) }

    model.workspaceName = "New Team"
    XCTAssertTrue(model.canSubmit)

    await model.loadAvailability()
    XCTAssertTrue(model.isStandardBlockedByLimit)
    XCTAssertFalse(model.canSubmit)

    // Switching to encrypted unblocks creation despite the free standard workspace limit.
    model.kind = .encrypted
    XCTAssertFalse(model.isStandardBlockedByLimit)
    XCTAssertTrue(model.canSubmit)

    model.recoveryPassword = "secret"
    model.confirmPassword = "other"
    XCTAssertTrue(model.passwordMismatch)
    XCTAssertFalse(model.canSubmit)

    model.confirmPassword = "secret"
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

    // Done remains gated until recovery bundle is exported.
    model.finish()
    XCTAssertTrue(completedEncrypted.isEmpty)

    model.exportRecoveryFile()
    XCTAssertTrue(model.recoverySaved)
    model.finish()
    XCTAssertEqual(completedEncrypted, ["ws-e2ee"])
    XCTAssertTrue(createdStandardNames.isEmpty)
  }

  @MainActor
  func testCreateWorkspaceModelMapsStandardServerLimitError() async {
    var standardCompletions = 0
    let model = CreateWorkspaceModel(
      createStandardAction: { _ in
        throw AuthFailure(message: "Forbidden", code: "free_workspace_limit_reached")
      },
      createEncryptedAction: { _, _ in
        fatalError("Unused")
      },
      onExportRecovery: { _, _, _ in },
      onStandardComplete: { _ in standardCompletions += 1 },
      onEncryptedComplete: { _ in }
    )

    model.workspaceName = "Another Workspace"
    model.submit()
    for _ in 0..<20 where model.isSubmitting {
      await Task.yield()
    }
    XCTAssertEqual(model.errorMessage, String(localized: "workspace.create.freeLimitGeneric", bundle: .lody))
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
}
