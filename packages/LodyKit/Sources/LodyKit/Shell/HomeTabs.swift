import LodyDesignSystem
import UIKit

/// iPhone Home's top-level destinations. iPad keeps the split view and hosts the same bar in the list column.
enum HomeTab: String, CaseIterable, Sendable {
  case chats
  case today
  case pullRequests
  case schedules
  case settings

  /// Chats is Home's primary destination and always stays pinned to the bottom bar.
  var isRequiredPinned: Bool { self == .chats }

  var icon: LodyIcon {
    switch self {
    case .chats: .sessions
    case .today: .calendarDays
    case .pullRequests: .pullRequest
    case .schedules: .clock
    case .settings: .settings
    }
  }

  var title: String {
    switch self {
    case .chats: String(localized: "home.tab.chats", bundle: .lody)
    case .today: String(localized: "today.title", bundle: .lody)
    case .pullRequests: String(localized: "prs.title", bundle: .lody)
    case .schedules: String(localized: "schedules.title", bundle: .lody)
    case .settings: String(localized: "tabs.settings", bundle: .lody)
    }
  }
}

/// Hosts compact Home's destination navigation stacks beneath a customizable Linear-style floating
/// Liquid Glass bottom bar (`HomeBottomBar`), expandable navigation menu (`HomeNavigationMenuPanel`),
/// and Customize sheet (`HomeBarCustomizeController`).
@MainActor
final class HomeTabsController: UIViewController {
  var onSelect: (HomeTab) -> Void = { _ in }
  var onCreate: () -> Void = {}
  var onDebug: () -> Void = {}
  var workspaceHeader: HomeMenuWorkspace = .fallback
  private(set) var selectedTab: HomeTab = .chats
  var selectedViewController: UIViewController? { tabControllers[selectedTab] }

  let bottomBar = HomeBottomBar(style: .compact)

  private let contentContainer = UIView()
  private var tabControllers: [HomeTab: UINavigationController] = [:]
  private var activeController: UINavigationController?
  private var barBottomConstraint: NSLayoutConstraint?
  private var layoutObserver: NSObjectProtocol?
  private var scrollEdgeObserver: NSObjectProtocol?

  private static let contentGap: CGFloat = 12
  private static let homeIndicatorBarOffset: CGFloat = 22
  private static let minimumBarOffset: CGFloat = 16

  isolated deinit {
    if let layoutObserver { NotificationCenter.default.removeObserver(layoutObserver) }
    if let scrollEdgeObserver { NotificationCenter.default.removeObserver(scrollEdgeObserver) }
  }

  override var childForStatusBarStyle: UIViewController? { activeController }
  override var childForStatusBarHidden: UIViewController? { activeController }

  #if compiler(>=6.4)
  @available(iOS 27.1, *)
  override var childForPreferredVerticalBarBehavior: UIViewController? { activeController }
  #endif

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .lodyBackground

    contentContainer.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(contentContainer)

    bottomBar.translatesAutoresizingMaskIntoConstraints = false
    bottomBar.onSelect = { [weak self] destination in
      self?.handleUserSelection(destination)
    }
    bottomBar.onOpenMenu = { [weak self] in
      self?.openNavigationMenu()
    }
    bottomBar.onCreate = { [weak self] in
      self?.onCreate()
    }
    bottomBar.onDebug = { [weak self] in
      self?.onDebug()
    }
    view.addSubview(bottomBar)

    let barBottom = bottomBar.bottomAnchor.constraint(
      equalTo: view.bottomAnchor,
      constant: -Self.homeIndicatorBarOffset
    )
    barBottomConstraint = barBottom

    NSLayoutConstraint.activate([
      contentContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      contentContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      contentContainer.topAnchor.constraint(equalTo: view.topAnchor),
      contentContainer.bottomAnchor.constraint(equalTo: view.bottomAnchor),

      bottomBar.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
      bottomBar.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
      barBottom,
    ])

    layoutObserver = NotificationCenter.default.addObserver(
      forName: .lodyHomeBarLayoutDidChange,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.bottomBar.barLayout = HomeBarPreferences.load()
      }
    }

    scrollEdgeObserver = NotificationCenter.default.addObserver(
      forName: LodyScrollEdges.ownerChanged,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.syncActiveScrollEdge()
      }
    }
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    updateBottomBarPlacement()
    if view.subviews.last !== bottomBar {
      view.bringSubviewToFront(bottomBar)
    }
  }

  override func viewSafeAreaInsetsDidChange() {
    super.viewSafeAreaInsetsDidChange()
    updateBottomBarPlacement()
  }

  func install(navigation: @escaping (HomeTab) -> UINavigationController) {
    loadViewIfNeeded()
    bottomBar.barLayout = HomeBarPreferences.load()
    for destination in HomeTab.allCases {
      tabControllers[destination] = navigation(destination)
    }
    updateBottomBarPlacement()
    show(selectedTab)
  }

  func detachAll() {
    if let current = activeController {
      current.willMove(toParent: nil)
      current.view.removeFromSuperview()
      current.removeFromParent()
      activeController = nil
    }
    for controller in tabControllers.values {
      controller.additionalSafeAreaInsets.bottom = 0
    }
    bottomBar.attachScrollEdge(to: nil)
  }

  func show(_ destination: HomeTab) {
    loadViewIfNeeded()
    selectedTab = destination
    bottomBar.selectedDestination = destination

    guard let next = tabControllers[destination] else { return }
    if activeController !== next {
      if let previous = activeController {
        previous.willMove(toParent: nil)
        previous.view.removeFromSuperview()
        previous.removeFromParent()
      }
      if next.parent !== self {
        if next.parent != nil {
          next.willMove(toParent: nil)
          next.view.removeFromSuperview()
          next.removeFromParent()
        }
        addChild(next)
      }
      next.view.translatesAutoresizingMaskIntoConstraints = true
      next.view.frame = contentContainer.bounds
      next.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      contentContainer.addSubview(next.view)
      next.didMove(toParent: self)
      activeController = next
      setNeedsStatusBarAppearanceUpdate()
      #if compiler(>=6.4)
      if #available(iOS 27.1, *) {
        setNeedsUpdateOfVerticalBarConfiguration()
      }
      #endif
    }
    updateBottomBarPlacement()
    syncActiveScrollEdge()
  }

  private func handleUserSelection(_ destination: HomeTab) {
    if destination == selectedTab {
      tabControllers[destination]?.popToRootViewController(animated: !UIAccessibility.isReduceMotionEnabled)
    } else {
      show(destination)
      onSelect(destination)
    }
  }

  func openNavigationMenu() {
    guard presentedViewController == nil else { return }
    let panel = HomeNavigationMenuPanel(
      workspace: workspaceHeader,
      layout: bottomBar.barLayout,
      selected: selectedTab,
      onSelect: { [weak self] destination in
        self?.handleUserSelection(destination)
      },
      onCustomize: { [weak self] in
        guard let self else { return }
        HomeBarCustomizeController.present(from: self)
      },
      onDebug: { [weak self] in
        self?.onDebug()
      }
    )
    panel.configureAnchoredPresentation(
      from: bottomBar.pillAnchorView,
      avoiding: bottomBar.createAnchorView
    ) { [weak self] expanded, animated in
      self?.bottomBar.setMenuExpanded(expanded, animated: animated)
    }
    present(panel, animated: true)
  }

  private func updateBottomBarPlacement() {
    let safeBottom = view.safeAreaInsets.bottom
    let bottomOffset: CGFloat = safeBottom >= 20
      ? Self.homeIndicatorBarOffset
      : max(safeBottom + 8, Self.minimumBarOffset)
    if let barBottomConstraint, abs(barBottomConstraint.constant - (-bottomOffset)) > 0.5 {
      barBottomConstraint.constant = -bottomOffset
    }
    let barClearance = max(0, bottomOffset + bottomBar.style.height + Self.contentGap - safeBottom)
    for controller in tabControllers.values where abs(controller.additionalSafeAreaInsets.bottom - barClearance) > 0.5 {
      controller.additionalSafeAreaInsets.bottom = barClearance
    }
  }

  private func syncActiveScrollEdge() {
    let scrollView = activeController.flatMap(Self.scrollView(in:))
    bottomBar.attachScrollEdge(to: scrollView)
  }

  private static func scrollView(in controller: UIViewController) -> UIScrollView? {
    if let scroll = controller.contentScrollView(for: .bottom) { return scroll }
    if let nav = controller as? UINavigationController, let top = nav.topViewController {
      return scrollView(in: top)
    }
    for child in controller.children {
      if let scroll = scrollView(in: child) { return scroll }
    }
    return nil
  }
}

/// The split view needs a navigation host to push its detail on compact width.
/// The tabs already own navigation bars; hide the outer bar whenever they return.
@MainActor
final class HomeCompactNavigation: UINavigationController, UINavigationControllerDelegate {
  var onReturnToTabs: (() -> Void)?

  override func viewDidLoad() {
    super.viewDidLoad()
    delegate = self
    PageHeaderPopGestureDelegate.install(on: self)
  }

  func navigationController(_ navigationController: UINavigationController, didShow viewController: UIViewController, animated: Bool) {
    if viewController is HomeTabsController { onReturnToTabs?() }
    PageHeaderPopGestureDelegate.install(on: self)
    navigationController.setNeedsStatusBarAppearanceUpdate()
    #if compiler(>=6.4)
    if #available(iOS 27.1, *) {
      navigationController.setNeedsUpdateOfVerticalBarConfiguration()
    }
    #endif
  }

  func navigationController(_ navigationController: UINavigationController, willShow viewController: UIViewController, animated: Bool) {
    var current: UIViewController? = viewController
    var hostsNestedNavigation = false
    while let candidate = current {
      if let host = candidate as? LodyNestedNavigationHost {
        hostsNestedNavigation = true
        current = host.hostedNavigation.topViewController
      } else if let nav = candidate as? UINavigationController {
        current = nav.topViewController
      } else {
        break
      }
    }
    let hideBar = viewController is HomeTabsController
      || hostsNestedNavigation
      || (current as? LodyPageController)?.ownsHeader == true
    setNavigationBarHidden(hideBar, animated: animated)
    navigationController.setNeedsStatusBarAppearanceUpdate()
    #if compiler(>=6.4)
    if #available(iOS 27.1, *) {
      navigationController.setNeedsUpdateOfVerticalBarConfiguration()
    }
    #endif
  }
}
