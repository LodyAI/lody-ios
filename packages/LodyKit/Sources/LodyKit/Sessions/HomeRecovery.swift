import LodyDesignSystem
import SwiftUI
import UIKit

/// Home reads just the backup plan, never a recovery method or the account's security events.
@MainActor
final class HomeRecovery {
  private struct Scope: Equatable, Sendable {
    let userId: String
    let workspaceId: String
    let generation: Int
  }

  private static let createdWorkspace = Notification.Name("LodyCreatedEncryptedWorkspace")

  static func created(userId: String, workspaceId: String, outcome: E2EERecoverySetupModel.Outcome) {
    let scope = Scope(userId: userId, workspaceId: workspaceId, generation: LocalStore.shared.generation)
    NotificationCenter.default.post(name: createdWorkspace, object: scope, userInfo: ["outcome": outcome])
  }

  private let source: SessionSource
  private let preview: @MainActor (SessionListState) -> E2EERecoveryPreview?
  private let observers = NotificationObservers()
  private var scope: Scope?
  private var read: E2EERecoveryModel?
  private weak var sheet: UIViewController?
  private(set) var needed = false
  private var refresh = true
  var changed: (() -> Void)?

  init(
    source: SessionSource,
    preview: @escaping @MainActor (SessionListState) -> E2EERecoveryPreview? = HomeMachinePairingPreview.recovery
  ) {
    self.source = source
    self.preview = preview
    observers.add(NotificationCenter.default.addObserver(forName: Self.createdWorkspace, object: nil, queue: .main) { [weak self] note in
      guard let scope = note.object as? Scope,
            let outcome = note.userInfo?["outcome"] as? E2EERecoverySetupModel.Outcome else { return }
      MainActor.assumeIsolated {
        guard let self, self.scope == scope, self.activeScope(self.source.state) == scope else { return }
        self.finish(outcome)
      }
    })
  }

  private func activeScope(_ state: SessionListState) -> Scope? {
    guard !state.key.isEmpty, state.workspace?.resolvedMode == .e2ee else { return nil }
    if source === SessionSource.live {
      guard !LodyUIVerify.enabled, !NativeHomeFixture.active,
            AuthSession.shared.snapshot.account?.user.id == state.userId,
            E2EESessionStore.shared.isUnlocked(state.workspaceId) else { return nil }
    } else if preview(state) == nil { return nil }
    return Scope(userId: state.userId, workspaceId: state.workspaceId, generation: LocalStore.shared.generation)
  }

  func invalidate() {
    read = nil
    refresh = true
  }

  func update(_ state: SessionListState, visible: Bool) {
    let current = activeScope(state)
    if scope != current {
      scope = current
      invalidate()
      needed = false
      if let sheet { LodyShell.shared.close(from: sheet) }
      sheet = nil
    }
    guard let current else { return }
    if !state.connected { invalidate(); needed = false; return }
    guard visible, !state.loading, refresh, sheet == nil, let model = makeModel(state) else { return }
    refresh = false
    read = model
    model.onPlanRead = { [weak self, weak model] in
      guard let self, let model, read === model, activeScope(source.state) == current else { return }
      read = nil
      needed = model.canOpenWorkspace && model.loadError == nil && model.status == .notBackedUp
      changed?()
    }
    Task { await model.load() }
  }

  private func makeModel(_ state: SessionListState) -> E2EERecoveryModel? {
    guard source === SessionSource.live else { return preview(state)?.makeModel() }
    return .live(workspaceId: state.workspaceId, forSetup: true)
  }

  func open() {
    let state = source.state
    guard needed, sheet == nil, let scope, activeScope(state) == scope,
          let workspace = state.workspace, let model = makeModel(state) else { return }
    let setup = E2EERecoverySetupModel(workspaceName: workspace.name, recovery: model)
    let host = UIHostingController(rootView: E2EERecoverySetupView(model: setup))
    host.view.backgroundColor = .lodyGround
    sheet = host
    setup.presentFiles(from: host, preview: source !== SessionSource.live)
    setup.onFinish = { [weak self, weak host] outcome in
      guard let self, let host, sheet === host else { return }
      sheet = nil
      LodyShell.shared.close(from: host)
      if activeScope(source.state) == scope { finish(outcome) }
    }
    LodyShell.shared.presentNative(host, title: "", detents: [0.9], dismissible: false, headerShown: false)
    Task { await setup.load() }
  }

  private func finish(_ outcome: E2EERecoverySetupModel.Outcome) {
    read = nil
    refresh = outcome == .skipped
    if outcome == .backedUp { needed = false }
    changed?()
  }

  static func button() -> UIButton {
    let button = UIButton(type: .system)
    button.setTitle(String(localized: "e2ee.setup.title", bundle: .lody), for: .normal)
    button.titleLabel?.font = LodyTextStyle.subhead.uiFont
    button.titleLabel?.adjustsFontForContentSizeCategory = true
    button.tintColor = LodyUIColor.accentFg
    button.accessibilityIdentifier = "home-setup-recovery"
    button.isHidden = true
    return button
  }
}
