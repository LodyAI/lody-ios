import LodyCore
import UIKit

/// Unified 5-state security gate view (iOS 16.4+ compatible). `E2EEGatePageView`
/// renders `locked`, `awaiting_approval`, `awaiting_keys`, `revoked`, and
/// `upgrade_required` without obstructing the top workspace-switcher capsule;
/// `LodyEmptyStateView` renders the wait before the first report.
@MainActor
final class E2EEGateStateView: UIView {
  private let emptyView = LodyEmptyStateView()
  private let page = E2EEGatePageView()
  private let observers = NotificationObservers()
  private var state: E2EEWorkspaceState?
  private var shown: (workspaceId: String, content: [String])?

  var store = E2EESessionStore.shared
  /// Only the preview names its workspace itself.
  var workspaceName: String?
  var onPairDevice: (() -> Void)?
  var onImportRecovery: (() -> Void)?
  var onReplaceCheckpoint: (() -> Void)?
  var onOpenAppStore: (() -> Void)?
  var onRefresh: (() -> Void)?

  static let appStoreURL = URL(string: "https://apps.apple.com/search?term=Lody")!

  init(state: E2EEWorkspaceState) {
    super.init(frame: .zero)
    setup()
    apply(state: state)
  }

  override init(frame: CGRect) {
    super.init(frame: frame)
    setup()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  private func setup() {
    backgroundColor = .clear
    emptyView.translatesAutoresizingMaskIntoConstraints = false
    page.translatesAutoresizingMaskIntoConstraints = false
    page.isHidden = true
    for view in [emptyView, page] {
      addSubview(view)
      NSLayoutConstraint.activate([
        view.topAnchor.constraint(equalTo: topAnchor),
        view.leadingAnchor.constraint(equalTo: leadingAnchor),
        view.trailingAnchor.constraint(equalTo: trailingAnchor),
        view.bottomAnchor.constraint(equalTo: bottomAnchor),
      ])
    }
    observers.observe(.lodyE2EERefreshDidChange) { [weak self] in
      guard let self, let state = self.state else { return }
      self.apply(state: state)
    }
  }

  func apply(state: E2EEWorkspaceState) {
    self.state = state
    accessibilityIdentifier = "e2ee-gate-\(state.kind.rawValue)"
    page.accessibilityIdentifier = "e2ee-gate-empty-\(state.kind.rawValue)"
    let configuration = Self.configuration(
      for: state, handlers: self,
      refreshing: store.refreshingWorkspaceIds.contains(state.workspaceId)
    )
    // Only what the page shows: the safety code is on it while the request waits for approval.
    let safetyNumber = state.kind == .awaitingApproval ? state.safetyNumber : nil
    let content = [configuration.text ?? "", configuration.secondaryText ?? "", safetyNumber ?? ""]
    show(content, workspaceId: state.workspaceId) { self.render(state, configuration) }
  }

  /// Fades to other content for the same workspace while the gate is on screen. The owner
  /// applies the state on every render, so the same content updates in place.
  private func show(_ content: [String], workspaceId: String, update: @escaping () -> Void) {
    let changes = shown?.workspaceId == workspaceId && shown?.content != content
    shown = (workspaceId, content)
    guard changes, window != nil, !isHidden, let old = snapshotView(afterScreenUpdates: false) else {
      update()
      return
    }
    UIView.performWithoutAnimation {
      update()
      layoutIfNeeded()
    }
    old.isUserInteractionEnabled = false
    old.accessibilityElementsHidden = true
    addSubview(old)
    UIView.animate(withDuration: 0.1, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
      old.alpha = 0
    } completion: { _ in
      old.removeFromSuperview()
    }
    if page.isHidden {
      emptyView.alpha = 0
      UIView.animate(withDuration: 0.22, delay: 0.07, options: [.curveEaseOut, .allowUserInteraction]) {
        self.emptyView.alpha = 1
      }
    } else {
      page.enterContent()
    }
  }

  private func render(_ state: E2EEWorkspaceState, _ configuration: LodyEmptyConfiguration) {
    emptyView.isHidden = true
    page.isHidden = configuration.text == nil
    guard configuration.text != nil else { return }
    let workspace = workspaceName ?? E2EEGuide.workspace(state.workspaceId)
    if Self.offersPairing(state) {
      page.showSteps(
        title: E2EEGuide.text("e2ee.open.title", workspace),
        steps: E2EEGuide.findCodeSteps(workspace: workspace),
        configuration: configuration
      )
      return
    }
    var safetyCode: (caption: String, code: String)?
    if state.kind == .awaitingApproval, let code = state.safetyNumber, !code.isEmpty {
      safetyCode = (E2EEGuide.text("e2ee.safetyNumber.readOut", workspace), code)
    }
    page.showNotice(
      configuration,
      secondaryId: state.kind == .upgradeRequired ? "e2ee-gate-refresh-button" : "e2ee-gate-recovery-button",
      safetyCode: safetyCode
    )
  }

  /// The runtime has not reported yet: it is still unlocking, or it stopped before it could.
  func applyUnreported(workspaceId: String, running: Bool) {
    guard running else {
      apply(state: E2EEWorkspaceState(workspaceId: workspaceId, kind: .error, reason: "e2ee_cloud_unavailable"))
      return
    }
    state = nil
    accessibilityIdentifier = "e2ee-gate-unlocking"
    emptyView.accessibilityIdentifier = "e2ee-gate-empty-unlocking"
    show(["unlocking"], workspaceId: workspaceId) {
      self.page.isHidden = true
      self.emptyView.isHidden = false
      self.emptyView.configuration = Self.unlockingConfiguration()
    }
  }

  static func unlockingConfiguration() -> LodyEmptyConfiguration {
    var config = LodyEmptyConfiguration()
    config.loading = true
    config.text = String(localized: "e2ee.gate.unlocking.title", bundle: .lody)
    return config
  }

  /// One line for places that cannot show the gate itself.
  static func statusTitle(workspaceId: String) -> String {
    let state = E2EESessionStore.shared.state(for: workspaceId)
    return state.map { configuration(for: $0, handlers: nil) }?.text ?? unlockingConfiguration().text ?? ""
  }

  /// This device's keys no longer open the workspace, so it is let in again like a locked one.
  private static func isIncompatible(_ state: E2EEWorkspaceState) -> Bool {
    let rawReason = state.reason ?? ""
    let reason = reasonCode(state)
    let legacySwitchMessage = "This device needs pairing or Recovery Vault restore after switching engines."
    return (state.kind == .error || state.kind == .locked)
      && (reason == "localdataincompatible"
        || reason == "e2eelocaldataincompatible"
        || rawReason == legacySwitchMessage
        || rawReason.lowercased().contains("local_data_incompatible"))
  }

  private static func reasonCode(_ state: E2EEWorkspaceState) -> String? {
    (state.reason ?? "").split(separator: ":").first?.lowercased().replacingOccurrences(of: "_", with: "")
  }

  /// Whether the way forward is another device, so the page shows how to find its code.
  private static func offersPairing(_ state: E2EEWorkspaceState) -> Bool {
    isIncompatible(state) || (state.kind == .locked && reasonCode(state) != "sealingheld")
  }

  static func configuration(
    for state: E2EEWorkspaceState,
    handlers: E2EEGateStateView?,
    refreshing: Bool = false
  ) -> LodyEmptyConfiguration {
    var config = LodyEmptyConfiguration()
    let workspace = handlers?.workspaceName ?? E2EEGuide.workspace(state.workspaceId)
    let incompatible = isIncompatible(state)
    switch incompatible ? .locked : state.kind {
    case .locked where !incompatible && reasonCode(state) == "sealingheld":
      config.image = UIImage(systemName: "lock.rotation")
      config.text = String(localized: "e2ee.gate.sealingHeld.title", bundle: .lody)
      config.secondaryText = String(localized: "e2ee.gate.sealingHeld.body", bundle: .lody)
      applyRefreshButton(&config, refreshing: refreshing, handlers: handlers)

    case .locked:
      config.image = UIImage(systemName: "lock.fill")
      config.text = String(localized: "e2ee.gate.locked.title", bundle: .lody)
      config.secondaryText = incompatible
        ? String(localized: "e2ee.gate.incompatible", bundle: .lody)
        : E2EEGuide.text("e2ee.gate.locked.body", workspace)
      config.button.title = String(localized: "e2ee.gate.locked.pairButton", bundle: .lody)
      config.buttonAction = { [weak handlers] in handlers?.onPairDevice?() }
      config.secondaryButton.title = String(localized: "e2ee.gate.locked.recoveryButton", bundle: .lody)
      config.secondaryButtonAction = { [weak handlers] in handlers?.onImportRecovery?() }

    case .awaitingApproval:
      config.image = UIImage(systemName: "person.badge.clock.fill")
      config.text = String(localized: "e2ee.gate.awaitingApproval.title", bundle: .lody)
      config.secondaryText = E2EEGuide.text("e2ee.gate.awaitingApproval.body", workspace)
      applyRefreshButton(&config, refreshing: refreshing, handlers: handlers)
      config.secondaryButton.title = String(localized: "e2ee.gate.locked.recoveryButton", bundle: .lody)
      config.secondaryButtonAction = { [weak handlers] in handlers?.onImportRecovery?() }

    case .awaitingKeys:
      config.image = UIImage(systemName: "key.horizontal.fill")
      config.text = E2EEGuide.text("e2ee.gate.awaitingKeys.title", workspace)
      config.secondaryText = E2EEGuide.text("e2ee.gate.awaitingKeys.body", workspace)
      applyRefreshButton(&config, refreshing: refreshing, handlers: handlers)
      config.secondaryButton.title = String(localized: "e2ee.gate.locked.recoveryButton", bundle: .lody)
      config.secondaryButtonAction = { [weak handlers] in handlers?.onImportRecovery?() }

    case .revoked:
      config.image = UIImage(systemName: "exclamationmark.shield.fill")
      config.text = String(localized: "e2ee.gate.revoked.title", bundle: .lody)
      config.secondaryText = E2EEGuide.text("e2ee.gate.revoked.body", workspace)
      config.button.title = String(localized: "e2ee.gate.revoked.replaceButton", bundle: .lody)
      config.buttonAction = { [weak handlers] in handlers?.onReplaceCheckpoint?() }
      config.secondaryButton.title = String(localized: "e2ee.gate.locked.recoveryButton", bundle: .lody)
      config.secondaryButtonAction = { [weak handlers] in handlers?.onImportRecovery?() }

    case .upgradeRequired:
      config.image = UIImage(systemName: "arrow.up.circle.fill")
      config.text = String(localized: "e2ee.gate.upgrade.title", bundle: .lody)
      config.secondaryText = String(localized: "e2ee.gate.upgrade.body", bundle: .lody)
      config.button.title = String(localized: "e2ee.gate.upgrade.openStoreButton", bundle: .lody)
      config.buttonAction = { [weak handlers] in handlers?.onOpenAppStore?() }
      config.secondaryButton.title = refreshing
        ? String(localized: "e2ee.gate.refreshing", bundle: .lody)
        : String(localized: "e2ee.gate.refreshButton", bundle: .lody)
      config.secondaryButton.showsActivityIndicator = refreshing
      config.secondaryButton.imagePadding = 8
      config.secondaryButtonEnabled = !refreshing
      config.secondaryButtonAction = { [weak handlers] in handlers?.onRefresh?() }

    case .error:
      // The reason is a code for diagnostics, never copy.
      if state.isConnectionFailure {
        config.image = UIImage(systemName: "wifi.exclamationmark")
        config.text = String(localized: "e2ee.gate.connection.title", bundle: .lody)
        config.secondaryText = String(localized: "e2ee.gate.error.body", bundle: .lody)
      } else {
        config.image = UIImage(systemName: "exclamationmark.triangle.fill")
        config.text = String(localized: "e2ee.gate.error.title", bundle: .lody)
        config.secondaryText = String(localized: "e2ee.gate.failure.body", bundle: .lody)
      }
      applyRefreshButton(&config, refreshing: refreshing, handlers: handlers)

    case .plaintext, .unlocked:
      break
    }
    return config
  }

  private static func applyRefreshButton(
    _ config: inout LodyEmptyConfiguration, refreshing: Bool, handlers: E2EEGateStateView?
  ) {
    config.button.title = refreshing
      ? String(localized: "e2ee.gate.refreshing", bundle: .lody)
      : String(localized: "e2ee.gate.refreshButton", bundle: .lody)
    config.button.showsActivityIndicator = refreshing
    config.button.imagePadding = 8
    config.buttonEnabled = !refreshing
    config.buttonAction = { [weak handlers] in handlers?.onRefresh?() }
  }

  /// Wires default native shell actions for a live workspace gate.
  func wireDefaultNavigation(workspaceId: String, from presenter: UIViewController) {
    onPairDevice = { E2EEPairingController.presentScanner(workspaceId: workspaceId) }
    onImportRecovery = { [weak presenter] in
      guard let presenter else { return }
      LodyShell.shared.pushNative(
        E2EERecoveryController(workspaceId: workspaceId),
        title: String(localized: "e2ee.recovery.title", bundle: .lody),
        from: presenter
      )
    }
    onReplaceCheckpoint = { [weak presenter] in
      guard let presenter else { return }
      LodyShell.shared.pushNative(
        E2EECheckpointReplaceController(workspaceId: workspaceId),
        title: String(localized: "e2ee.gate.revoked.replaceButton", bundle: .lody),
        from: presenter
      )
    }
    onOpenAppStore = {
      UIApplication.shared.open(Self.appStoreURL)
    }
    onRefresh = {
      E2EESessionStore.shared.requestUnlock(workspaceId: workspaceId)
    }
  }
}

/// Offline Debug / UI-verification preview controller exercising every non-unlocked
/// E2EE gate state (`locked`, `awaiting_approval`, `awaiting_keys`, `revoked`,
/// `upgrade_required`, `error` without a connection, and still unlocking) while keeping a top bar switcher visible.
@MainActor
final class E2EEGatePreviewController: UIViewController {
  private static let workspaceId = "ws-e2ee-preview"
  private let initialKind: RuntimeContract.E2eeWorkspaceStateKind
  private let segmented = UISegmentedControl(items: ["Locked", "Approval", "Keys", "Revoked", "Upgrade", "Offline", "Unlocking"])
  private let gateView = E2EEGateStateView()
  private let kinds: [RuntimeContract.E2eeWorkspaceStateKind] = [
    .locked, .awaitingApproval, .awaitingKeys, .revoked, .upgradeRequired, .error,
  ]

  init(scenario: String = "locked") {
    switch scenario {
    case "awaiting_approval": self.initialKind = .awaitingApproval
    case "awaiting_keys": self.initialKind = .awaitingKeys
    case "revoked": self.initialKind = .revoked
    case "upgrade_required": self.initialKind = .upgradeRequired
    case "error": self.initialKind = .error
    default: self.initialKind = .locked
    }
    super.init(nibName: nil, bundle: nil)
    title = String(localized: "e2ee.gate.previewTitle", bundle: .lody)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemBackground
    segmented.translatesAutoresizingMaskIntoConstraints = false
    segmented.accessibilityIdentifier = "e2ee-gate-preview-picker"
    segmented.selectedSegmentIndex = kinds.firstIndex(of: initialKind) ?? 0
    segmented.addTarget(self, action: #selector(didChangeSegment), for: .valueChanged)

    gateView.translatesAutoresizingMaskIntoConstraints = false
    gateView.workspaceName = "Acme"
    gateView.wireDefaultNavigation(workspaceId: Self.workspaceId, from: self)
    // Production refresh path with an attempt that changes nothing.
    let store = E2EESessionStore(pins: .shared)
    store.minimumRefreshNanoseconds = 3_000_000_000
    store.workspaceRefresher = { _ in }
    gateView.store = store
    gateView.onRefresh = { store.requestUnlock(workspaceId: Self.workspaceId) }

    view.addSubview(segmented)
    view.addSubview(gateView)
    NSLayoutConstraint.activate([
      segmented.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
      segmented.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
      segmented.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
      gateView.topAnchor.constraint(equalTo: segmented.bottomAnchor, constant: 12),
      gateView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      gateView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      gateView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])
    renderSelected()
  }

  @objc private func didChangeSegment() {
    renderSelected()
  }

  private func renderSelected() {
    guard segmented.selectedSegmentIndex < kinds.count else {
      gateView.applyUnreported(workspaceId: Self.workspaceId, running: true)
      return
    }
    let idx = max(0, segmented.selectedSegmentIndex)
    let kind = kinds[idx]
    gateView.apply(
      state: E2EEWorkspaceState(
        workspaceId: "ws-e2ee-preview",
        kind: kind,
        genesisHash: String(repeating: "a1b2c3d4", count: 8),
        epoch: 3,
        deviceId: String(repeating: "e5f60718", count: 8),
        safetyNumber: "48291 03745 91824 65012 37489 10293",
        reason: kind == .error ? "e2ee_network_offline" : nil,
        requiresRecovery: kind == .locked
      )
    )
  }
}
