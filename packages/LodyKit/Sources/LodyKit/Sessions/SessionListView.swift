import UIKit

// Every size class renders the same `ChatListView` (the mobile design-system list); the
// iPad / iPhone Duo split only adds the highlight of the conversation shown beside it.
@MainActor
final class SessionListView: UIView {
  private let list = ChatListView(frame: .zero)
  private let retry = UIButton(type: .system)
  private var retryAction: (() -> Void)?
  private var hasRows = false
  private var onboarding: HomeOnboardingView?
  private var onboardingVisible = false
  private var appActive = UIApplication.shared.applicationState == .active
  /// Presents the first-run guide's share sheet.
  var shareOnboarding: (([Any], UIView) -> Void)?
  var onboardingDismissed: (() -> Void)?
  var forwarded: ((String, [String: Any]) -> Void)?
  var selectedSessionId: String {
    get { list.selectedRowId }
    set { list.selectedRowId = newValue }
  }

  override init(frame: CGRect) {
    super.init(frame: frame)
    list.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    list.forwarded = { [weak self] name, body in self?.forwarded?(name, body) }
    addSubview(list)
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
    list.frame = bounds
    retry.frame = CGRect(x: 20, y: bounds.midY + 60, width: max(0, bounds.width - 40), height: 44)
    onboarding?.frame = bounds
  }

  /// The visible scroll view: the first-run guide while it stands in for the empty list.
  var scrollView: UIScrollView { onboarding?.scrollView ?? list.collection }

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
  func setOnboarding(_ pairing: HomeMachinePairing?) -> Bool {
    guard pairing !== onboarding?.pairing else { return false }
    onboarding?.pairing.setVisible(false)
    onboarding?.removeFromSuperview()
    onboarding = nil
    if let pairing {
      let guide = HomeOnboardingView(frame: bounds, pairing: pairing)
      guide.share = { [weak self] items, source in self?.shareOnboarding?(items, source) }
      guide.pairingDismissed = { [weak self] in self?.onboardingDismissed?() }
      addSubview(guide)
      onboarding = guide
      setAppActive(appActive)
    }
    list.isHidden = pairing != nil
    return true
  }
  func setRetry(_ action: (() -> Void)?) {
    retryAction = action
    retry.isHidden = action == nil || hasRows
  }
  func setOwners(_ value: [String: WorkspaceMember]) { list.owners = value }
  /// Status view menus, handle drag-and-drop and accessibility moves; nil outside Home.
  func setStatusHooks(_ value: ChatListStatusHooks?) { list.status = value }
  /// Provides a conversation tail preview view controller for long-press context menus.
  func setPreviewControllerProvider(_ value: ((_ row: LodyListRow, _ width: CGFloat) -> UIViewController?)?) {
    list.previewControllerProvider = value
  }
  /// Toggles explicit handle-based reorder mode on the Home list.
  func setReordering(_ value: Bool) { list.isReordering = value }
  var archiveSelection: ChatListView { list }
  func deselectOnReturn(animated: Bool, coordinator: UIViewControllerTransitionCoordinator?) {
    guard !list.selectingArchive else { return }
    list.collection.deselectOnReturn(animated: animated, coordinator: coordinator)
  }
  func clearSelection() { list.collection.clearSelection(animated: true) }
  /// Archived mode: darker, greyer page and grey rows.
  func setArchivedStyle(_ value: Bool) { list.archivedStyle = value }
  var collapsedProjects: Set<String> { list.collapsedProjects }
  var onProjectFoldChanged: (() -> Void)? {
    get { list.onProjectFoldChanged }
    set { list.onProjectFoldChanged = newValue }
  }
  func setProjectIndexEnabled(_ value: Bool) { list.projectIndexEnabled = value }
  /// Home pins and collapses group labels; search labels stay in the flow.
  func setPinsGroupLabels(_ value: Bool) { list.pinsGroupLabels = value }
  func setPlaceholder(_ value: String) { list.setPlaceholder(value) }
  func setSections(_ value: [LodyListSection]) {
    hasRows = value.contains { !$0.rows.isEmpty || $0.foldedProject != nil }
    list.setSections(value)
    setRetry(retryAction)
  }
}
