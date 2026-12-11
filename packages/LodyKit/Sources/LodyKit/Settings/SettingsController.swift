import UIKit

@MainActor
class SettingsController: UIViewController {
  let list = LodyGroupedList(frame: .zero)
  let source: SettingsSource
  private var state = SettingsState()
  private var lastRenderKey: RenderKey?
  private var observers: [NSObjectProtocol] = []

  private struct RenderKey: Equatable {
    var account: AuthAccount?
    var workspace: AuthWorkspace?
    var workspaceMode: WorkspaceContentMode?
    var offline: Bool
    var hasSynced: Bool
    var developer: Bool
    var developerModeEnabled: Bool
    var roostHistoryEnabled: Bool
  }

  init(source: SettingsSource = .live) {
    self.source = source
    super.init(nibName: nil, bundle: nil)
    title = String(localized: "tabs.settings", bundle: .lody)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit { observers.forEach(NotificationCenter.default.removeObserver) }

  override func viewDidLoad() {
    super.viewDidLoad()
    list.frame = view.bounds
    list.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    list.setPlaceholder("")
    // The main page shares the Chats list's design language; inner pages keep the flat settings rows.
    list.setChatStyle(true)
    list.forwarded = { [weak self] name, body in
      guard let self, let id = body["id"] as? String else { return }
      if name == "rowToggle", let value = body["value"] as? Bool {
        switch id {
        case "developer-mode": LodyPreferences.saveDeveloperMode(value)
        case "roost-history": LodyPreferences.saveRoostHistoryExperiment(value)
        default: return
        }
        // Render now so the switch keeps the requested value instead of flicking back until the change notification.
        self.render()
      } else if name == "rowPress" {
        self.open(id)
      }
    }
    view.addSubview(list)
    for name in source.changes + [UIApplication.didBecomeActiveNotification, .lodyPreferencesDidChange] {
      observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.render() }
      })
    }
    render()
  }

  func render() {
    state = source.state
    #if DEBUG
      let developer = true
    #else
      let developer = LodyUIVerify.enabled
    #endif
    let workspace = state.account == nil ? nil : state.workspace
    let key = RenderKey(
      account: state.account,
      workspace: workspace,
      workspaceMode: workspace?.resolvedMode,
      offline: state.connection.state == "offline",
      hasSynced: state.connection.syncedAt != nil,
      developer: developer,
      developerModeEnabled: LodyPreferences.developerModeEnabled,
      roostHistoryEnabled: LodyPreferences.roostHistoryExperimentEnabled
    )
    guard key != lastRenderKey else { return }
    lastRenderKey = key
    list.setSections(SettingsSections.make(state, developer: developer), animated: false)
  }

  private func open(_ id: String) {
    let workspace = state.account == nil ? nil : state.workspace
    let native = [
      "preferences": "preferences", "about": "about",
    ]
    let workspacePages = [
      "agent-roles": "agent-roles", "prompt-shortcuts": "prompt-shortcuts", "project-visibility": "project-visibility",
      "github-settings": "github-settings", "ai-usage": "ai-usage",
    ]
    let remote = ["remote-agent": "agent"]
    if let page = native[id] {
      push(page, title: title(id))
    } else if let page = workspacePages[id], workspace != nil {
      push(page, title: title(id), params: state.scope)
    } else if let kind = remote[id], workspace != nil {
      push("\(kind)-settings", title: text("remote.\(kind)"), params: state.scope)
    } else if id == "workspace-general", let workspace {
      let target = WorkspaceEditorTarget(
        workspaceId: workspace.id,
        name: workspace.name,
        image: workspace.image,
        encrypted: workspace.resolvedMode == .e2ee,
        color: .lodyAccent
      )
      LodyShell.shared.presentNative(
        WorkspaceEditorController(target: target), title: text("workspace.general"), detents: [0.68]
      )
    } else if id == "workspace-create", state.account != nil {
      CreateWorkspaceController.present()
    } else if id == "workspace-members", let workspace {
      LodyShell.shared.pushNative(WorkspaceMembersController(workspaceId: workspace.id), title: String(localized: "workspace.members.title", bundle: .lody), from: self)
    } else if id == "workspace-machines", workspace != nil {
      LodyShell.shared.pushNative(MachinesController(), title: MachinesProjection.text("title"), from: self)
    } else if id == "e2ee-security-settings", let workspace, workspace.resolvedMode == .e2ee {
      LodyShell.shared.pushNative(
        E2EESecuritySettingsController(workspaceId: workspace.id), title: String(localized: "e2ee.security.title", bundle: .lody), from: self
      )
    } else if id == "e2ee-recovery", let workspace, workspace.resolvedMode == .e2ee {
      LodyShell.shared.pushNative(
        E2EERecoveryController(workspaceId: workspace.id), title: String(localized: "e2ee.recovery.title", bundle: .lody), from: self
      )
    } else if id == "e2ee-pairing", let workspace, workspace.resolvedMode == .e2ee {
      LodyShell.shared.pushNative(
        E2EEPairingController(workspaceId: workspace.id), title: String(localized: "e2ee.pairing.title", bundle: .lody), from: self
      )
    } else if id == "e2ee-machine-offer", let workspace, workspace.resolvedMode == .e2ee {
      LodyShell.shared.pushNative(
        E2EEMachineOfferController(workspaceId: workspace.id), title: String(localized: "e2ee.machineOffer.title", bundle: .lody), from: self
      )
    } else if id == "account", state.account != nil {
      LodyShell.shared.pushNative(AccountController(source: source), title: String(localized: "account.title", bundle: .lody), from: self)
    } else if id == "diagnostics" {
      push("diagnostics", title: String(localized: "diagnostics.title", bundle: .lody))
    } else if id == "connection", workspace != nil, state.connection.state == "offline" {
      source.refresh()
    } else if id == "debug-open" {
      let sheet = navigationController
      sheet?.presentingViewController?.dismiss(animated: true) {
        LodyShell.shared.openPage("debug", from: nil)
      }
    }
  }

  private func push(_ page: String, title: String, params: [String: Any] = [:]) {
    LodyShell.shared.pushNative(page, title: title, params: params, from: self)
  }

  private func title(_ id: String) -> String {
    let keys = [
      "preferences": "preferences.title", "about": "section.about",
      "agent-roles": "roles.title", "prompt-shortcuts": "shortcuts.title", "project-visibility": "projects.title",
      "github-settings": "github.title", "ai-usage": "aiUsage.title",
    ]
    return keys[id].map(text) ?? ""
  }

  private func text(_ key: String) -> String { SettingsSections.text(key) }
}
