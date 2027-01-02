import UIKit

/// Chats of a workspace with no computer: the first-run flow for a plaintext
/// workspace, the pairing guide for an encrypted one.
@MainActor
final class HomeMachinePairingPreview {
  private static let catalogChanged = Notification.Name("HomeMachinePairingPreview.catalogChanged")
  private static weak var current: HomeMachinePairingPreview?
  private var state: SessionListState
  private let backup: E2EERecoveryPreview?
  private var claimed = false

  static func recovery(for state: SessionListState) -> E2EERecoveryPreview? {
    guard let current, current.state.key == state.key else { return nil }
    return current.backup
  }

  static func make(scenario: String) -> UIViewController {
    precondition(LodyUIVerify.enabled)
    let fixture = HomeMachinePairingPreview(scenario: scenario)
    current = fixture
    let source = SessionSource(changes: [catalogChanged], read: { fixture.state }, write: { _, _, _ in })
    return HomeController(source: source, pairingService: { state in
      EncryptedMachinePairing.preview(workspaceId: state.workspaceId) { fixture.claimed }
    })
  }

  static func advance(_ step: String) {
    guard let current else { return }
    switch step {
    case "claim": current.claimed = true
    case "online":
      current.state.catalog.machineIds = ["office-mac"]
      current.state.catalog.machineNames = ["office-mac": "Office Mac"]
      current.state.presence = SettingsMachinePresence(state: "live", onlineMachineIds: ["office-mac"])
      NotificationCenter.default.post(name: catalogChanged, object: nil)
    default: break
    }
  }

  private init(scenario: String) {
    let mode: WorkspaceContentMode = scenario.hasPrefix("encrypted") ? .e2ee : .plaintext
    backup = mode == .e2ee ? E2EERecoveryPreview(scenario == "encrypted-replacing" ? .replacing : .empty) : nil
    // A fresh workspace each time, so an earlier "Later" does not carry over.
    let workspace = AuthWorkspace(id: "machine-pairing-\(UUID().uuidString)", name: "Maya’s workspace", slug: nil, image: nil, contentMode: mode)
    if mode == .plaintext { _ = try! WorkspaceModePins.shared.observe(workspace.id, mode: mode) }
    state = SessionListState(userId: "machine-pairing-preview", workspaceId: workspace.id, workspaces: [workspace])
    state.accountEmail = "maya@gmail.com"
    state.syncedAt = 0
    if scenario == "encrypted-chats" {
      let now = LodyRelativeTime.now()
      let chat = SessionItem(id: "preview-chat", title: "Review the release notes", userId: state.userId, lastMessageAt: now)
      let layout = StatusViewLayout(focus: [.init(id: chat.id, tier: .focus, activityAt: now)])
      state.catalog.sessions = [chat]
      state.catalog.statusView = StatusViewLayouts(mine: layout, team: layout, nowMs: now)
    }
  }
}
