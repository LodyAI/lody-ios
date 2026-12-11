import UIKit

@MainActor
final class HomeMachinePairingPreview {
  private static let catalogChanged = Notification.Name("HomeMachinePairingPreview.catalogChanged")
  private var state: SessionListState
  private let fails: Bool
  private var attempts = 0
  private var starts: [String: Date] = [:]
  private var cancelled: Set<String> = []

  static func make(scenario: String) -> UIViewController {
    precondition(LodyUIVerify.enabled)
    let fixture = HomeMachinePairingPreview(scenario: scenario)
    let source = SessionSource(changes: [catalogChanged], read: { fixture.state }, write: { _, _, _ in })
    return HomeController(source: source, pairingService: { _ in fixture.service() })
  }

  private init(scenario: String) {
    fails = scenario == "failure"
    let mode: WorkspaceContentMode = scenario == "encrypted" ? .e2ee : .plaintext
    let workspace = AuthWorkspace(id: "machine-pairing-\(scenario)", name: "Example workspace", slug: nil, image: nil,
                                  contentMode: mode)
    if mode == .plaintext { _ = try! WorkspaceModePins.shared.observe(workspace.id, mode: mode) }
    state = SessionListState(userId: "machine-pairing-preview", workspaceId: workspace.id, workspaces: [workspace])
  }

  private func service() -> MachinePairingService {
    precondition(state.workspace?.resolvedMode == .plaintext)
    return MachinePairingService(
      create: {
        if self.fails { throw URLError(.notConnectedToInternet) }
        self.attempts += 1
        if self.attempts == 2 && !self.cancelled.contains("1") { throw URLError(.badServerResponse) }
        let id = String(self.attempts)
        self.starts[id] = Date()
        return .init(request: self.request(id, .pending), token: "example-token-\(id)'fixture")
      },
      status: { id in
        if self.cancelled.contains(id) { return self.request(id, .cancelled) }
        if id == "3", let start = self.starts[id] {
          let elapsed = Date().timeIntervalSince(start)
          if elapsed >= 16 { return self.request(id, .registered) }
          if elapsed >= 8 {
            if self.state.catalog.machineIds.isEmpty {
              self.state.catalog.machineIds = ["example-server"]
              NotificationCenter.default.post(name: Self.catalogChanged, object: nil)
            }
            return self.request(id, .claimed)
          }
        }
        return self.request(id, .pending)
      },
      cancel: { id in self.cancelled.insert(id) }
    )
  }

  private func request(_ id: String, _ status: MachinePairingService.Request.Status) -> MachinePairingService.Request {
    .init(id: id, status: status, expiresAt: starts[id]!.addingTimeInterval(id == "2" ? 12 : 1800))
  }
}
