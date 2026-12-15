import UIKit

/// Offline Machines fixtures for UI verification. A cloud machine is always present to prove it stays hidden.
@MainActor
enum MachinesPreview {
  @MainActor
  final class FixtureStore {
    var shouldFailNextLoad: Bool
    var snapshot: MachinesSnapshot
    var policy = MachineSharingService.Policy(
      machineId: "m-studio", ownerMembershipId: "owner", isOwner: true, generation: "1",
      revision: 1, sharedWithTeam: false, projects: ["p1"], signerRevoked: false, needsReSign: false, removed: false
    )
    var credentials: [String: Int] = ["m-studio": 2, "m-build": 1]

    init(scenario: String) {
      shouldFailNextLoad = scenario == "live"
      let encrypted = scenario == "e2ee"
      var machines: [MachineItemRecord] = []
      if scenario != "empty" {
        machines = [
          Self.machine("m-studio", "Studio Mac", os: "darwin", owner: "u-me", online: true,
                       projects: [("p1", "lody-ios", "/Users/leon/lody-ios"), ("p2", "lody-android", "/Users/leon/lody-android")],
                       agents: [("a1", "Claude Code", "claude"), ("a2", "Codex", "codex")]),
          Self.machine("m-build", "Build Box", os: "linux", owner: "u-me", online: false,
                       projects: [("p3", "ci-runner", "/srv/ci-runner")], agents: []),
          Self.machine("m-alice", "Alice MacBook", os: "darwin", owner: "u-alice", online: true,
                       projects: [("p4", "design-kit", "/Users/alice/design-kit")], agents: [("a3", "Claude Code", "claude")]),
          Self.machine("m-ben", "Ben Workstation", os: "win32", owner: "u-ben", online: false, projects: [], agents: []),
          Self.machine("m-cloud-1", "Lody Cloud Machine", os: "linux", owner: "svc_ws_ws-fixture", online: true,
                       projects: [], agents: [("a4", "Lody Agent", "lody")], hostType: "cloud"),
        ]
      }
      if scenario == "many" {
        for index in 1...9 {
          machines.append(Self.machine("m-lab-\(index)", "Lab Runner \(index)", os: "linux", owner: index.isMultiple(of: 2) ? "u-me" : "u-ben",
                                       online: index.isMultiple(of: 3), projects: [], agents: []))
        }
      }
      let visibility: [MachineVisibilityRecord] = encrypted ? [] : [
        MachineVisibilityRecord(machineId: "m-studio", ownerUserId: "u-me", sharedWithTeam: true, updatedAt: 1000),
        MachineVisibilityRecord(machineId: "m-build", ownerUserId: "u-me", sharedWithTeam: false, updatedAt: 1000),
        MachineVisibilityRecord(machineId: "m-alice", ownerUserId: "u-alice", sharedWithTeam: true, updatedAt: 1000),
        MachineVisibilityRecord(machineId: "m-ben", ownerUserId: "u-ben", sharedWithTeam: true, updatedAt: 1000),
      ]
      snapshot = MachinesSnapshot(
        userId: "u-me",
        workspaceId: "ws-fixture",
        encrypted: encrypted,
        presenceState: "live",
        machines: machines,
        overlay: MachineOverlay(
          visibility: visibility,
          memberNames: ["u-me": "Leon", "u-alice": "Alice", "u-ben": "Ben"],
          isWorkspaceAdmin: scenario != "member",
          isMultiMember: true,
          visibilityLoaded: !encrypted
        )
      )
    }

    private static func machine(
      _ id: String, _ name: String, os: String, owner: String, online: Bool,
      projects: [(String, String, String)], agents: [(String, String, String)], hostType: String = "personal"
    ) -> MachineItemRecord {
      MachineItemRecord(
        id: id, name: name, os: os, cliVersion: "0.120.0", ownerUserId: owner, hostType: hostType, online: online,
        projects: projects.map { MachineProjectRef(id: "\(id):local:\($0.0)", localProjectId: $0.0, name: $0.1, rootPath: $0.2) },
        agents: agents.map { MachineAgentRef(id: $0.0, name: $0.1, cliType: $0.2, agentType: $0.2) }
      )
    }

    // The service owns its store for the preview controller's lifetime.
    func service() -> MachinesService {
      MachinesService(
        scope: { (self.snapshot.userId, self.snapshot.workspaceId, self.snapshot.encrypted) },
        load: { _, _, _ in
          try await Task.sleep(nanoseconds: 250_000_000)
          if self.shouldFailNextLoad {
            self.shouldFailNextLoad = false
            throw MachineSettingsError.unavailable
          }
          return self.snapshot
        },
        rename: { _, _, machineId, _, newName in
          guard let index = self.snapshot.machines.firstIndex(where: { $0.id == machineId }) else {
            throw MachineSettingsError.unavailable
          }
          self.snapshot.machines[index].name = newName
        },
        removeOffline: { _, _, machineId, _ in
          self.snapshot.machines.removeAll { $0.id == machineId }
          self.snapshot.overlay.visibility.removeAll { $0.machineId == machineId }
        },
        ping: { _, _, _ in 38 },
        setShared: { _, machineId, shared in
          if let index = self.snapshot.overlay.visibility.firstIndex(where: { $0.machineId == machineId }) {
            self.snapshot.overlay.visibility[index].sharedWithTeam = shared
          }
        },
        credentialCount: { _, machineId in self.credentials[machineId] ?? 0 },
        revokeCredentials: { _, machineId in
          let count = self.credentials[machineId] ?? 0
          self.credentials[machineId] = 0
          return count
        },
        encryptedSharing: MachineSharingService(
          list: { _, _ in [self.policy] },
          update: { _, params in
            guard params.projects == self.policy.projects, params.machineId == self.policy.machineId else {
              throw MachineSettingsError.conflict
            }
            self.policy.sharedWithTeam = params.sharedWithTeam
            self.policy.revision += 1
          }
        )
      )
    }
  }

  static func make(scenario: String = "live") -> UIViewController {
    MachinesController(service: FixtureStore(scenario: scenario).service(), fixedScope: true)
  }
}
