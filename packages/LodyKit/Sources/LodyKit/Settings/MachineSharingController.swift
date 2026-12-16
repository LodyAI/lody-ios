import LodyCore
import UIKit

struct MachineSharingService {
  typealias Policy = RuntimeContract.E2eeMachineSharingPolicySummary
  var list: @MainActor (String, String) async throws -> [Policy]
  var update: @MainActor (String, RuntimeContract.E2eeMachineSharingUpdateParams) async throws -> Void

  @MainActor private static func runtime(_ user: String, _ workspace: String) throws -> DataRuntime {
    guard let runtime = DataRuntime.current, runtime.workspace == workspace, runtime.userId == user,
          E2EESessionStore.shared.isUnlocked(workspace) else { throw WorkspaceContentError.blocked }
    return runtime
  }

  static let live = MachineSharingService(
    list: { user, workspace in
      let client = try runtime(user, workspace)
      let generation = client.generation
      let reply = try await client.performE2EE(RuntimeContract.Calls.E2eeMachineSharingList.self,
                                              .init(workspaceId: workspace))
      guard try runtime(user, workspace) === client, client.generation == generation,
            reply.workspaceId == workspace else { throw WorkspaceContentError.blocked }
      return reply.policies
    },
    update: { user, params in
      let client = try runtime(user, params.workspaceId)
      let generation = client.generation
      let reply = try await client.performE2EE(RuntimeContract.Calls.E2eeMachineSharingUpdate.self, params)
      guard try runtime(user, params.workspaceId) === client, client.generation == generation,
            reply.ok else { throw WorkspaceContentError.blocked }
    }
  )

  @MainActor
  func current(user: String, workspace: String, machine: String) async throws -> Policy {
    let matches = try await list(user, workspace).filter { $0.machineId == machine }
    guard matches.count == 1, let policy = matches.first, policy.isOwner, !policy.removed else {
      throw WorkspaceContentError.blocked
    }
    return policy
  }

  @MainActor
  func change(user: String, workspace: String, previous: Policy, share: Bool) async throws {
    let policy = try await current(user: user, workspace: workspace, machine: previous.machineId)
    guard policy == previous else { throw WorkspaceContentError.blocked }
    try await update(user, .init(workspaceId: workspace, machineId: policy.machineId,
                                 sharedWithTeam: share, projects: policy.projects))
  }
}

/// Encrypted settings come from the verified policy, never the plaintext visibility overlay.
@MainActor
final class MachineSharingController: UIViewController {
  private let list = LodyGroupedList(frame: .zero)
  private let service: MachineSharingService
  private let snapshot: MachinesSnapshot
  private let machine: ResolvedMachine
  private var policy: RuntimeContract.E2eeMachineSharingPolicySummary?
  private var busy = false

  init(snapshot: MachinesSnapshot, machine: ResolvedMachine, service: MachineSharingService) {
    self.service = service
    self.snapshot = snapshot
    self.machine = machine
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    list.frame = view.bounds
    list.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    list.setRefreshEnabled(true)
    list.forwarded = { [weak self] name, body in
      guard let self else { return }
      if name == "refresh" { self.refresh(); return }
      guard name == "rowToggle", body["id"] as? String == "encrypted-team",
            let value = body["value"] as? Bool, let policy = self.policy else { return }
      self.refresh(change: (policy, value))
    }
    view.addSubview(list)
    refresh()
  }

  private func refresh(change: (RuntimeContract.E2eeMachineSharingPolicySummary, Bool)? = nil) {
    guard !busy else { return }
    busy = true
    list.setLoading(true)
    Task {
      defer {
        busy = false
        list.setLoading(false)
        list.setRefreshing(false)
        render()
      }
      do {
        if let (previous, value) = change {
          try await service.change(user: snapshot.userId, workspace: snapshot.workspaceId, previous: previous, share: value)
        }
        policy = try await service.current(user: snapshot.userId, workspace: snapshot.workspaceId, machine: machine.id)
      } catch {
        policy = nil
        LodyToastOverlay.shared.show(message: MachinesProjection.text("errorFailed"), kind: .error)
      }
    }
  }

  private func render() {
    guard let policy else {
      list.setSections([], animated: false)
      list.setPlaceholder(MachinesProjection.text("refreshFailed"))
      return
    }
    var row = LodyListRow()
    row.id = "encrypted-team"
    row.image = "person.2"
    row.title = MachinesProjection.text("share")
    row.toggle = policy.sharedWithTeam
    row.action = true
    if policy.needsReSign { row.subtitle = String(localized: "e2ee.security.machineSharingNeedsReSign", bundle: .lody) }
    list.setSections([LodyListSection(rows: [row])], animated: false)
  }
}
