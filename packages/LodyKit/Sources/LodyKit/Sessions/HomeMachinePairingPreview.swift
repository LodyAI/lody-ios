import UIKit

@MainActor
final class HomeMachinePairingPreview {
  private enum Step: String { case pending, expire, claim, register }
  private static let catalogChanged = Notification.Name("HomeMachinePairingPreview.catalogChanged")
  private static weak var current: HomeMachinePairingPreview?
  private var state: SessionListState
  private let fails: Bool
  private var attempts = 0
  private var starts: [String: Date] = [:]
  private var cancelled: Set<String> = []
  private var step: Step = .pending

  static func make(scenario: String) -> UIViewController {
    precondition(LodyUIVerify.enabled)
    let fixture = HomeMachinePairingPreview(scenario: scenario)
    current = fixture
    let source = SessionSource(changes: [catalogChanged], read: { fixture.state }, write: { _, _, _ in })
    return HomeController(source: source, pairingService: { _ in fixture.service() })
  }

  static func advance(_ step: String) {
    guard let current else { return }
    if step == "switch-account-back" {
      let original = current.state.userId
      current.state.userId = "other-pairing-preview"
      NotificationCenter.default.post(name: catalogChanged, object: nil)
      current.state.userId = original
      NotificationCenter.default.post(name: catalogChanged, object: nil)
    } else if let next = Step(rawValue: step) {
      current.step = next
    }
  }

  private init(scenario: String) {
    fails = scenario == "failure"
    let mode: WorkspaceContentMode = scenario == "encrypted" ? .e2ee : .plaintext
    let workspace = AuthWorkspace(id: "machine-pairing-\(scenario)", name: "Example", slug: nil, image: nil,
                                  contentMode: mode)
    if mode == .plaintext { _ = try! WorkspaceModePins.shared.observe(workspace.id, mode: mode) }
    state = SessionListState(userId: "machine-pairing-preview", workspaceId: workspace.id, workspaces: [workspace])
  }

  private func service() -> MachinePairingService {
    if state.workspace?.resolvedMode == .e2ee {
      return EncryptedMachinePairing.preview(workspaceId: state.workspaceId) { self.step == .claim }
    }
    precondition(state.workspace?.resolvedMode == .plaintext)
    return MachinePairingService(
      create: {
        if self.fails { throw URLError(.notConnectedToInternet) }
        self.attempts += 1
        if self.attempts == 2 && !self.cancelled.contains("1") { throw URLError(.badServerResponse) }
        self.step = .pending
        let id = String(self.attempts)
        self.starts[id] = Date()
        return .init(request: self.request(id, .pending), token: "example-token-\(id)'fixture")
      },
      status: { id in
        if self.cancelled.contains(id) { return self.request(id, .cancelled) }
        switch self.step {
        case .pending, .expire: return self.request(id, .pending)
        case .claim:
          if self.state.catalog.machineIds.isEmpty {
            self.state.catalog.machineIds = ["example-server"]
            NotificationCenter.default.post(name: Self.catalogChanged, object: nil)
          }
          return self.request(id, .claimed)
        case .register: return self.request(id, .registered)
        }
      },
      cancel: { id in self.cancelled.insert(id) }
    )
  }

  private func request(_ id: String, _ status: MachinePairingService.Request.Status) -> MachinePairingService.Request {
    .init(id: id, status: status, expiresAt: step == .expire ? Date() : starts[id]!.addingTimeInterval(1800))
  }
}
