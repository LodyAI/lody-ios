import LodyCore
import LodyDesignSystem
import UIKit

/// When Home shows the connect page, and what follows once a computer is online.
/// Home drives it, because an iPad can hide the Chats column.
@MainActor
final class FirstRunConnectFlow {
  private let source: SessionSource
  private let defaults: UserDefaults
  private weak var home: UIViewController?
  private weak var chats: InboxController?
  private var page: LodyPageController? {
    didSet { detailPlayback?.visible = page == nil }
  }
  // Keep the idle detail in place behind an iPad sheet without running both illustrations.
  weak var detailPlayback: FirstRunPlayback? {
    didSet { detailPlayback?.visible = page == nil }
  }
  /// Account and workspace last seen waiting for a first computer.
  private var waitingKey: String?

  private(set) var showsGuide = false {
    didSet { if oldValue != showsGuide { home?.viewIfLoaded?.setNeedsLayout() } }
  }

  init(source: SessionSource, home: UIViewController, chats: InboxController, defaults: UserDefaults = .standard) {
    self.source = source
    self.home = home
    self.chats = chats
    self.defaults = defaults
  }

  /// Opens the page by itself until "Later", then only from the button on Chats.
  /// Call again when the catalog changes, Chats appears or a page closes.
  func update() {
    let state = source.state
    guard !state.key.isEmpty, state.workspace?.resolvedMode == .plaintext else {
      waitingKey = nil
      showsGuide = false
      return
    }
    if waitingKey != state.key { waitingKey = nil }
    if state.catalog.machineIds.isEmpty, state.catalog.sessions.isEmpty {
      if !state.loading, state.connected { waitingKey = state.key }
      let later = defaults.bool(forKey: Self.laterKey(state.key))
      showsGuide = waitingKey != nil && later
      if !state.loading, state.connected, !later { present() }
    } else {
      showsGuide = false
      if page == nil, waitingKey != nil, let id = FirstRunConnectController.connectedMachineId(state) { announce(id) }
    }
  }

  func present() {
    guard page == nil, let home, home.viewIfLoaded?.window != nil,
          let top = LodyShell.shared.presenter, home.view.isDescendant(of: top.view) else { return }
    let regular = home.traitCollection.horizontalSizeClass == .regular
    // On a phone another tab or a pushed page may cover Chats.
    guard regular || chats?.viewIfLoaded?.window != nil else { return }
    let key = source.state.key
    let controller = FirstRunConnectController(source: source)
    // Keep the root navigation view attached so the first session can lay out before dismissal.
    let page = LodyShell.shared.presentNative(controller, title: "", dismissible: false,
      style: regular ? "formSheet" : "overFullScreen", headerShown: false)
    self.page = page
    if !regular { chats?.list.setOnboardingVisible(false) }
    var connectedId: String?
    var prepared = false
    controller.finished = { [weak self, weak controller] id in
      if let self, self.source.state.key == key {
        self.defaults.set(true, forKey: Self.laterKey(key))
        connectedId = id
        if let id { self.announce(id, on: controller) }
        else { self.update() }
        // Reveal the form under the departing full-screen page, without flashing empty Chats.
        // An iPad sheet must wait until the previous sheet has closed.
        if let id, !regular, self.home?.traitCollection.horizontalSizeClass == .compact {
          UIView.performWithoutAnimation {
            prepared = self.openSession(on: id) { [weak controller] in
              LodyShell.shared.close(from: controller)
            }
          }
          if prepared { return }
        }
      }
      LodyShell.shared.close(from: controller)
    }
    page.onClose = { [weak self] in
      guard let self else { return }
      self.page = nil
      if let chats = self.chats, chats.viewIfLoaded?.window != nil {
        chats.list.setOnboardingVisible(true)
      }
      // A computer might have come online while Later was dismissing the page.
      guard let connectedId else { self.update(); return }
      let state = self.source.state
      guard state.key == key, state.catalog.machineIds.contains(connectedId),
            state.presence.onlineMachineIds.contains(connectedId) else { return }
      if !prepared { _ = self.openSession(on: connectedId) }
    }
  }

  private func openSession(on machineId: String, onFormReady: (@MainActor () -> Void)? = nil) -> Bool {
    // The computer can be online before its agents arrive. Keep the same target while they load.
    let request = CreateNavigationRequest(
      workspaceId: source.state.workspaceId, context: "chat", initialSelection: ShareSelectionSnapshot(machineId: machineId),
      onFormReady: onFormReady
    )
    return (try? SessionNavigation.openCreate(request)) != nil
  }

  private func announce(_ machineId: String, on controller: FirstRunConnectController? = nil) {
    let state = source.state
    guard waitingKey == state.key else { return }
    waitingKey = nil
    let machine = state.catalog.machineNames[machineId] ?? machineId
    let message = String.localizedStringWithFormat(String(localized: "firstRun.connect.connected", bundle: .lody), machine)
    if let controller { controller.showConnected(message) }
    else { LodyToastOverlay.shared.show(message: message, kind: .success, topInset: LodySize.touchTarget) }
  }

  private static func laterKey(_ key: String) -> String { "lody.firstRun.connectLater.\(key)" }
}
