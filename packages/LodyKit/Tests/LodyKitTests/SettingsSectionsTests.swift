import Foundation
import XCTest
@testable import LodyKit

final class SettingsSectionsTests: XCTestCase {
  private func makeState(workspace: AuthWorkspace?) -> SettingsState {
    let user = AuthUser(id: "settings-test-user", name: "Test User", email: "test@lody.ai", image: nil)
    let workspaces = workspace.map { [$0] } ?? []
    return SettingsState(
      account: AuthAccount(user: user, workspaces: workspaces),
      workspace: workspace
    )
  }

  func testNonEncryptedPlaintextWorkspaceHidesAllE2EEEntries() throws {
    let workspaceId = "ws-plain-\(UUID().uuidString)"
    try WorkspaceModePins.shared.observe(workspaceId, mode: .plaintext)
    let workspace = AuthWorkspace(id: workspaceId, name: "Plain", slug: "plain", image: nil, contentMode: .plaintext)

    let rowIDs = Set(SettingsSections.make(makeState(workspace: workspace), developer: false).flatMap(\.rows).map(\.id))
    XCTAssertFalse(rowIDs.contains("e2ee-create-workspace"))
    XCTAssertEqual(rowIDs.filter { $0.hasPrefix("e2ee-") }, [])
  }

  func testUnknownWorkspaceHidesAllE2EEEntries() {
    let workspaceId = "ws-unknown-\(UUID().uuidString)"
    let workspace = AuthWorkspace(id: workspaceId, name: "Unknown", slug: nil, image: nil)

    let rowIDs = Set(SettingsSections.make(makeState(workspace: workspace), developer: false).flatMap(\.rows).map(\.id))
    XCTAssertFalse(rowIDs.contains("e2ee-create-workspace"))
    XCTAssertEqual(rowIDs.filter { $0.hasPrefix("e2ee-") }, [])
  }

  func testEncryptedWorkspaceHasOneEncryptionEntry() {
    let workspaceId = "ws-e2ee-\(UUID().uuidString)"
    let workspace = AuthWorkspace(id: workspaceId, name: "Encrypted", slug: "e2ee", image: nil, contentMode: .e2ee)

    let rowIDs = Set(SettingsSections.make(makeState(workspace: workspace), developer: false).flatMap(\.rows).map(\.id))
    XCTAssertEqual(rowIDs.filter { $0.hasPrefix("e2ee-") }, ["e2ee-security-settings"])
  }

  func testEmptyWorkspaceStateOffersActionableCreateEntry() {
    let sections = SettingsSections.make(makeState(workspace: nil), developer: false)
    let workspaceSection = sections.first { $0.id == "remote" }
    XCTAssertEqual(workspaceSection?.rows.map(\.id), ["workspace-unavailable", "workspace-create"])
    XCTAssertEqual(workspaceSection?.rows.last?.action, true)
  }
}
