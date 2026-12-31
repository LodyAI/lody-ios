import LodyCore
import LodyDesignSystem
import UIKit

/// When Home shows the connect page, and what follows once a computer is online.
/// Home drives it, because an iPad can hide the Chats column.
@MainActor
final class FirstRunConnectFlow {
  private let source: SessionSource
  private weak var home: UIViewController?
  private weak var chats: InboxController?
  private var page: LodyPageController?
  /// Account and workspace last seen waiting for a first computer.
  private var waitingKey: String?

  private(set) var showsGuide = false {
    didSet { if oldValue != showsGuide { home?.viewIfLoaded?.setNeedsLayout() } }
  }

  init(source: SessionSource, home: UIViewController, chats: InboxController) {
    self.source = source
    self.home = home
    self.chats = chats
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
      let later = UserDefaults.standard.bool(forKey: Self.laterKey(state.key))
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
    var connectedId: String?
    var prepared = false
    controller.finished = { [weak self, weak controller] id in
      if let self, self.source.state.key == key {
        UserDefaults.standard.set(true, forKey: Self.laterKey(key))
        connectedId = id
        if let id { self.announce(id, on: controller) }
        else { self.update() }
        // Reveal the form under the departing full-screen page, without flashing empty Chats.
        // An iPad sheet must wait until the previous sheet has closed.
        if let id, !regular, self.home?.traitCollection.horizontalSizeClass == .compact {
          UIView.performWithoutAnimation {
            prepared = self.openSession(on: id) { Self.closeConnected(controller) }
          }
          if prepared { return }
        }
        if id != nil { Self.closeConnected(controller); return }
      }
      LodyShell.shared.close(from: controller)
    }
    page.onClose = { [weak self] in
      guard let self else { return }
      self.page = nil
      // Home calls `update` after every closed page, which covers Later.
      guard let connectedId else { return }
      let state = self.source.state
      // The computer may have gone offline since; the form handles that, as it does on a phone.
      guard state.key == key, state.catalog.machineIds.contains(connectedId), state.catalog.sessions.isEmpty else { return }
      if !prepared { _ = self.openSession(on: connectedId) }
    }
  }

  /// Leaves the confirmation on screen long enough to read, and longer if a page opened above it.
  private static func closeConnected(_ controller: FirstRunConnectController?) {
    Task { [weak controller] in
      repeat { try? await Task.sleep(for: .seconds(0.8)) } while controller?.presentedViewController != nil
      LodyShell.shared.close(from: controller)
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
    else { LodyToastOverlay.shared.show(message: message, kind: .success) }
  }

  private static func laterKey(_ key: String) -> String { "lody.firstRun.connectLater.\(key)" }
}
