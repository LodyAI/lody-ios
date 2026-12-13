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

  func testCloudMachinesAreResolvedWithWakeMetadataAndCannotDeleteOrShare() {
    let cloudInfo = CloudMachineDisplayInfo(
      machineId: "cloud-host",
      displayName: "Cloud Box",
      shape: .m4,
      region: "iad",
      lifecycleState: .ready,
      powerState: .asleep,
      displayState: .asleep,
      provisionStage: nil,
      lastError: nil
    )
    let provisioningInfo = CloudMachineDisplayInfo(
      machineId: "cloud-prov",
      displayName: "Provisioning Box",
      shape: .m8,
      region: "sjc",
      lifecycleState: .provisioning,
      powerState: .waking,
      displayState: .provisioning,
      provisionStage: .bootingDaemon,
      lastError: nil
    )
    let snap = snapshot([
      item("own", owner: "u1", online: true),
      item("cloud-host", owner: "u2", online: false, os: "linux", hostType: "cloud"),
      item("cloud-owner", owner: "svc_ws_ws1", online: false, os: "linux"),
    ])
    let resolved = MachinesProjection.resolve(snap, cloudMachines: [
      "cloud-host": cloudInfo,
      "cloud-prov": provisioningInfo,
    ])
    XCTAssertEqual(Set(resolved.map(\.id)), Set(["own", "cloud-host", "cloud-owner", "cloud-prov"]))
    let own = resolved.first { $0.id == "own" }!
    let cloudHost = resolved.first { $0.id == "cloud-host" }!
    let cloudOwner = resolved.first { $0.id == "cloud-owner" }!
    let cloudProv = resolved.first { $0.id == "cloud-prov" }!
    XCTAssertFalse(own.isCloud)
    XCTAssertTrue(cloudHost.isCloud)
    XCTAssertTrue(cloudOwner.isCloud)
    XCTAssertTrue(cloudProv.isCloud)
    XCTAssertEqual(cloudHost.symbol, "cloud")
    XCTAssertEqual(cloudHost.cloud?.displayState, .asleep)
    XCTAssertFalse(cloudHost.access.canDeleteOffline)
    XCTAssertFalse(MachinesProjection.sharingApplies(cloudHost, snapshot: snap))
    XCTAssertEqual(cloudProv.cloud?.provisionStage, .bootingDaemon)

    let encryptedSnap = snapshot([
      item("cloud-host", owner: "u2", online: false, os: "linux", hostType: "cloud"),
    ], encrypted: true)
    let encryptedResolved = MachinesProjection.resolve(encryptedSnap, cloudMachines: ["cloud-host": cloudInfo])
    XCTAssertTrue(encryptedResolved.isEmpty)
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
    XCTAssertFalse(MachinesProjection.sharingApplies(MachinesProjection.resolve(encrypted)[0], snapshot: encrypted))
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
