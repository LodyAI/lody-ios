import Foundation
import XCTest
@testable import LodyKit

final class MachinesSettingsTests: XCTestCase {
  private func item(_ id: String, owner: String, online: Bool, os: String = "darwin", hostType: String = "personal") -> MachineItemRecord {
    MachineItemRecord(
      id: id, name: id.capitalized, os: os, cliVersion: "0.120.0",
      ownerUserId: owner, hostType: hostType, online: online, projects: [], agents: []
    )
  }

  private func snapshot(_ machines: [MachineItemRecord], visibility: [MachineVisibilityRecord] = [],
                        encrypted: Bool = false, admin: Bool = false, multiMember: Bool = true) -> MachinesSnapshot {
    MachinesSnapshot(
      userId: "u1", workspaceId: "ws1", encrypted: encrypted, presenceState: "live", machines: machines,
      overlay: MachineOverlay(
        visibility: visibility, memberNames: ["u1": "Leon", "u2": "Alice"],
        isWorkspaceAdmin: admin, isMultiMember: multiMember, visibilityLoaded: !encrypted
      )
    )
  }

  func testPermissionsOwnerAndAdminOnly() {
    let ownOnline = MachineAccess.resolve(machine: item("a", owner: "u1", online: true), visibility: nil,
                                          currentUserId: "u1", isWorkspaceAdmin: false, isOnline: true)
    XCTAssertTrue(ownOnline.isOwn)
    XCTAssertFalse(ownOnline.canDeleteOffline)

    let ownOffline = MachineAccess.resolve(machine: item("b", owner: "u1", online: false), visibility: nil,
                                           currentUserId: "u1", isWorkspaceAdmin: false, isOnline: false)
    XCTAssertTrue(ownOffline.canDeleteOffline)

    let teammate = item("c", owner: "u2", online: false)
    XCTAssertFalse(MachineAccess.resolve(machine: teammate, visibility: nil, currentUserId: "u1",
                                         isWorkspaceAdmin: false, isOnline: false).canDeleteOffline)
    XCTAssertTrue(MachineAccess.resolve(machine: teammate, visibility: nil, currentUserId: "u1",
                                        isWorkspaceAdmin: true, isOnline: false).canDeleteOffline)

    // Visibility ownership wins over a stale :meta owner.
    let reassigned = MachineAccess.resolve(
      machine: item("d", owner: "u2", online: false),
      visibility: MachineVisibilityRecord(machineId: "d", ownerUserId: "u1", sharedWithTeam: false, updatedAt: 1),
      currentUserId: "u1", isWorkspaceAdmin: false, isOnline: false
    )
    XCTAssertTrue(reassigned.isOwn)
  }

  func testCloudMachinesAreHidden() {
    let resolved = MachinesProjection.resolve(snapshot([
      item("own", owner: "u1", online: true),
      item("cloud-host", owner: "u2", online: true, os: "linux", hostType: "cloud"),
      item("cloud-owner", owner: "svc_ws_ws1", online: false, os: "linux"),
    ]))
    XCTAssertEqual(resolved.map(\.id), ["own"])
  }

  func testGroupsMineThenTeamOnlineFirst() {
    let resolved = MachinesProjection.resolve(snapshot([
      item("zeta", owner: "u1", online: true),
      item("alpha", owner: "u1", online: false),
      item("beta", owner: "u2", online: false),
      item("gamma", owner: "u2", online: true),
    ]))
    let groups = MachinesProjection.groups(resolved, presenceState: "live")
    XCTAssertEqual(groups.mine.map(\.id), ["zeta", "alpha"])
    XCTAssertEqual(groups.team.map(\.id), ["gamma", "beta"])
    XCTAssertEqual(groups.team.first?.detailLine, "Alice · macOS · v0.120.0")
    XCTAssertEqual(groups.mine.first?.detailLine, "macOS · v0.120.0")
    XCTAssertNil(resolved[0].online(presenceState: "unknown"))

    XCTAssertEqual(MachinesProjection.filter(resolved, query: "alice").map(\.id).sorted(), ["beta", "gamma"])
    XCTAssertEqual(MachinesProjection.filter(resolved, query: "ZET").map(\.id), ["zeta"])
  }

  func testPrivateMarkOnlyForOwnUnsharedInPlaintextTeams() {
    let machines = [item("own", owner: "u1", online: true), item("mate", owner: "u2", online: true)]
    let visibility = [
      MachineVisibilityRecord(machineId: "own", ownerUserId: "u1", sharedWithTeam: false, updatedAt: 1),
      MachineVisibilityRecord(machineId: "mate", ownerUserId: "u2", sharedWithTeam: false, updatedAt: 1),
    ]
    let team = snapshot(machines, visibility: visibility)
    let resolved = MachinesProjection.resolve(team)
    XCTAssertTrue(MachinesProjection.showsPrivateMark(resolved[0], snapshot: team))
    XCTAssertFalse(MachinesProjection.showsPrivateMark(resolved[1], snapshot: team))

    let solo = snapshot(machines, visibility: visibility, multiMember: false)
    XCTAssertFalse(MachinesProjection.sharingApplies(MachinesProjection.resolve(solo)[0], snapshot: solo))

    let encrypted = snapshot(machines, encrypted: true)
    let encryptedMachines = MachinesProjection.resolve(encrypted)
    XCTAssertFalse(MachinesProjection.sharingApplies(encryptedMachines[0], snapshot: encrypted))
    XCTAssertTrue(MachinesProjection.encryptedSharingApplies(encryptedMachines[0], snapshot: encrypted))
    XCTAssertFalse(MachinesProjection.encryptedSharingApplies(encryptedMachines[1], snapshot: encrypted))
    XCTAssertFalse(MachinesProjection.encryptedSharingApplies(resolved[0], snapshot: team))
  }

  @MainActor
  func testEncryptedSharingPreservesProjectScopeAndChecksFreshOwnership() async throws {
    let fixture = MachinesPreview.FixtureStore(scenario: "e2ee")
    let service = fixture.service().encryptedSharing
    let original = fixture.policy
    try await service.change(user: "u-me", workspace: "ws-fixture", previous: original, share: true)
    XCTAssertTrue(fixture.policy.sharedWithTeam)
    XCTAssertEqual(fixture.policy.projects, ["p1"])
    for state in ["stale", "not-owner", "removed"] {
      fixture.policy = original
      switch state {
      case "stale": fixture.policy.revision += 1
      case "not-owner": fixture.policy.isOwner = false
      default: fixture.policy.removed = true
      }
      do {
        try await service.change(user: "u-me", workspace: "ws-fixture", previous: original, share: true)
        XCTFail(state)
      } catch { XCTAssertFalse(fixture.policy.sharedWithTeam) }
    }
  }

  func testSettingsHomeIncludesWorkspaceMachinesEntry() {
    let workspace = AuthWorkspace(id: "ws-1", name: "Team", slug: "team", image: nil, contentMode: .plaintext)
    let state = SettingsState(
      account: AuthAccount(user: AuthUser(id: "u1", name: "Leon", email: "leon@lody.ai", image: nil), workspaces: [workspace]),
      workspace: workspace
    )
    let ids = SettingsSections.make(state, developer: false).flatMap(\.rows).map(\.id)
    XCTAssertTrue(ids.contains("workspace-machines"))
  }
}
