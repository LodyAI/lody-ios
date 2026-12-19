import LodyCore
import UIKit

/// Unified 5-state security gate view built on `LodyEmptyConfiguration` /
/// `LodyEmptyStateView` (iOS 16.4+ compatible). Renders `locked`,
/// `awaiting_approval`, `awaiting_keys`, `revoked`, and `upgrade_required`
/// without obstructing the top workspace-switcher capsule.
@MainActor
final class E2EEGateStateView: UIView {
  private let emptyView: LodyEmptyStateView
  private let observers = NotificationObservers()
  private var state: E2EEWorkspaceState?

  var store = E2EESessionStore.shared
  var onPairDevice: (() -> Void)?
  var onImportRecovery: (() -> Void)?
  var onReplaceCheckpoint: (() -> Void)?
  var onOpenAppStore: (() -> Void)?
  var onRefresh: (() -> Void)?

  static let appStoreURL = URL(string: "https://apps.apple.com/search?term=Lody")!

  init(state: E2EEWorkspaceState) {
    self.emptyView = LodyEmptyStateView(configuration: Self.configuration(for: state, handlers: nil))
    super.init(frame: .zero)
    setup()
    apply(state: state)
  }

  override init(frame: CGRect) {
    self.emptyView = LodyEmptyStateView(configuration: LodyEmptyConfiguration())
    super.init(frame: frame)
    setup()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  private func setup() {
    backgroundColor = .clear
    emptyView.translatesAutoresizingMaskIntoConstraints = false
    addSubview(emptyView)
    NSLayoutConstraint.activate([
      emptyView.topAnchor.constraint(equalTo: topAnchor),
      emptyView.leadingAnchor.constraint(equalTo: leadingAnchor),
      emptyView.trailingAnchor.constraint(equalTo: trailingAnchor),
      emptyView.bottomAnchor.constraint(equalTo: bottomAnchor),
    ])
    observers.observe(.lodyE2EERefreshDidChange) { [weak self] in
      guard let self, let state = self.state else { return }
      self.apply(state: state)
    }
  }

  func apply(state: E2EEWorkspaceState) {
    self.state = state
    accessibilityIdentifier = "e2ee-gate-\(state.kind.rawValue)"
    emptyView.accessibilityIdentifier = "e2ee-gate-empty-\(state.kind.rawValue)"
    emptyView.configuration = Self.configuration(
      for: state, handlers: self,
      refreshing: store.refreshingWorkspaceIds.contains(state.workspaceId)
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
    emptyView.configuration = Self.unlockingConfiguration()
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

  static func configuration(
    for state: E2EEWorkspaceState,
    handlers: E2EEGateStateView?,
    refreshing: Bool = false
  ) -> LodyEmptyConfiguration {
    var config = LodyEmptyConfiguration()
    let rawReason = state.reason ?? ""
    let reason = rawReason.split(separator: ":").first?.lowercased().replacingOccurrences(of: "_", with: "")
    let legacySwitchMessage = "This device needs pairing or Recovery Vault restore after switching engines."
    let incompatible = (state.kind == .error || state.kind == .locked)
      && (reason == "localdataincompatible"
        || reason == "e2eelocaldataincompatible"
        || rawReason == legacySwitchMessage
        || rawReason.lowercased().contains("local_data_incompatible"))
    switch incompatible ? .locked : state.kind {
    case .locked where !incompatible && reason == "sealingheld":
      config.image = UIImage(systemName: "lock.rotation")
      config.text = String(localized: "e2ee.gate.sealingHeld.title", bundle: .lody)
      config.secondaryText = String(localized: "e2ee.gate.sealingHeld.body", bundle: .lody)
      applyRefreshButton(&config, refreshing: refreshing, handlers: handlers)

    case .locked:
      config.image = UIImage(systemName: "lock.fill")
      config.text = String(localized: "e2ee.gate.locked.title", bundle: .lody)
      config.secondaryText = incompatible
        ? String(localized: "e2ee.gate.incompatible", bundle: .lody)
        : String(localized: "e2ee.gate.locked.body", bundle: .lody)
      config.button.title = String(localized: "e2ee.gate.locked.pairButton", bundle: .lody)
      config.buttonAction = { [weak handlers] in handlers?.onPairDevice?() }
      config.secondaryButton.title = String(localized: "e2ee.gate.locked.recoveryButton", bundle: .lody)
      config.secondaryButtonAction = { [weak handlers] in handlers?.onImportRecovery?() }

    case .awaitingApproval:
      config.image = UIImage(systemName: "person.badge.clock.fill")
      config.text = String(localized: "e2ee.gate.awaitingApproval.title", bundle: .lody)
      if let safety = state.safetyNumber, !safety.isEmpty {
        config.secondaryText = String.localizedStringWithFormat(
          String(localized: "e2ee.gate.awaitingApproval.bodyWithSafety", bundle: .lody),
          safety
        )
      } else {
        config.secondaryText = String(localized: "e2ee.gate.awaitingApproval.body", bundle: .lody)
      }
      applyRefreshButton(&config, refreshing: refreshing, handlers: handlers)
      config.secondaryButton.title = String(localized: "e2ee.gate.locked.recoveryButton", bundle: .lody)
      config.secondaryButtonAction = { [weak handlers] in handlers?.onImportRecovery?() }

    case .awaitingKeys:
      config.image = UIImage(systemName: "key.horizontal.fill")
      config.text = String(localized: "e2ee.gate.awaitingKeys.title", bundle: .lody)
      config.secondaryText = String(localized: "e2ee.gate.awaitingKeys.body", bundle: .lody)
      applyRefreshButton(&config, refreshing: refreshing, handlers: handlers)
      config.secondaryButton.title = String(localized: "e2ee.gate.locked.recoveryButton", bundle: .lody)
      config.secondaryButtonAction = { [weak handlers] in handlers?.onImportRecovery?() }

    case .revoked:
      config.image = UIImage(systemName: "exclamationmark.shield.fill")
      config.text = String(localized: "e2ee.gate.revoked.title", bundle: .lody)
      config.secondaryText = String(localized: "e2ee.gate.revoked.body", bundle: .lody)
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
