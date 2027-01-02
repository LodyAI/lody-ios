import UIKit

// Every size class renders the same `ChatListView` (the mobile design-system list); the
// iPad / iPhone Duo split only adds the highlight of the conversation shown beside it.
@MainActor
final class SessionListView: UIView {
  let chats = ChatListView(frame: .zero)
  private let retry = UIButton(type: .system)
  private var retryAction: (() -> Void)?
  private var onboarding: HomeOnboardingView?
  private var firstRunGuide: LodyEmptyStateView?
  private var onboardingVisible = false
  private var appActive = UIApplication.shared.applicationState == .active
  /// Presents the first-run guide's share sheet.
  var shareOnboarding: (([Any], UIView) -> Void)?
  var onboardingDismissed: (() -> Void)?
  var setupRecovery: (() -> Void)?
  var forwarded: ((String, [String: Any]) -> Void)?
  var selectedSessionId: String {
    get { chats.selectedRowId }
    set { chats.selectedRowId = newValue }
  }

  override init(frame: CGRect) {
    super.init(frame: frame)
    chats.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    chats.forwarded = { [weak self] name, body in self?.forwarded?(name, body) }
    addSubview(chats)
    retry.setTitle(String(localized: "workspace.mode.retry", bundle: .lody), for: .normal)
    retry.accessibilityIdentifier = "workspace-mode-retry"
    retry.isHidden = true
    retry.addAction(UIAction { [weak self] _ in self?.retryAction?() }, for: .primaryActionTriggered)
    addSubview(retry)
  }

  required init?(coder: NSCoder) { fatalError() }
  convenience init() { self.init(frame: .zero) }

  override func layoutSubviews() {
    super.layoutSubviews()
    chats.frame = bounds
    retry.frame = CGRect(x: 20, y: bounds.midY + 60, width: max(0, bounds.width - 40), height: 44)
    onboarding?.frame = bounds
    firstRunGuide?.frame = bounds
  }

  /// The visible scroll view: the first-run guide while it stands in for the empty chats.
  var scrollView: UIScrollView { onboarding?.scrollView ?? chats.collection }

  func setOnboardingVisible(_ visible: Bool) {
    onboardingVisible = visible
    onboarding?.pairing.setVisible(visible && appActive)
  }

  func setAppActive(_ active: Bool) {
    appActive = active
    // Keep the command out of the app switcher's background snapshot.
    onboarding?.isHidden = !active
    onboarding?.pairing.setVisible(onboardingVisible && active)
  }

  /// Replaces the empty Chats list with the first-run guide; returns whether the scroll view changed.
  @discardableResult
  func setOnboarding(_ pairing: HomeMachinePairing?, needsRecovery: Bool, addDevice: @escaping () -> Void) -> Bool {
    defer { onboarding?.recoveryButton.isHidden = !needsRecovery }
    guard pairing !== onboarding?.pairing else { return false }
    onboarding?.pairing.setVisible(false)
    onboarding?.removeFromSuperview()
    onboarding = nil
    if let pairing {
      let guide = HomeOnboardingView(frame: bounds, pairing: pairing, addDevice: addDevice)
      guide.recoveryButton.addAction(UIAction { [weak self] _ in self?.setupRecovery?() }, for: .primaryActionTriggered)
      guide.share = { [weak self] items, source in self?.shareOnboarding?(items, source) }
      guide.pairingDismissed = { [weak self] in self?.onboardingDismissed?() }
      addSubview(guide)
      onboarding = guide
      setAppActive(appActive)
    }
    chats.isHidden = pairing != nil || firstRunGuide != nil
    return true
  }

  /// Replaces the empty Chats list of a plaintext workspace with a way to connect a computer.
  func setFirstRunGuide(_ connect: (@MainActor () -> Void)?) {
    guard (connect != nil) != (firstRunGuide != nil) else { return }
    firstRunGuide?.removeFromSuperview()
    firstRunGuide = connect.map { LodyEmptyStateView(configuration: firstRunEmptyChats(connect: $0)) }
    if let firstRunGuide {
      firstRunGuide.frame = bounds
      addSubview(firstRunGuide)
    }
    chats.isHidden = firstRunGuide != nil || onboarding != nil
  }
  func setRetry(_ action: (() -> Void)?) {
    retryAction = action
    retry.isHidden = action == nil || chats.hasRows
  }
  func deselectOnReturn(animated: Bool, coordinator: UIViewControllerTransitionCoordinator?) {
    guard !chats.selectingArchive else { return }
    chats.collection.deselectOnReturn(animated: animated, coordinator: coordinator)
  }
  func clearSelection() { chats.collection.clearSelection(animated: true) }
  func setPlaceholder(_ value: String) { chats.setPlaceholder(value) }
  func setSections(_ value: [LodyListSection]) {
    chats.setSections(value)
    setRetry(retryAction)
  }
}
