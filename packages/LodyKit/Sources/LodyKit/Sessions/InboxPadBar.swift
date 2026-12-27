import LodyDesignSystem
import UIKit

// Regular width has no compact tab host, so the list column carries the same customizable
// Linear-style floating Liquid Glass bar (`HomeBottomBar` in `.pad` style): pinned destinations
// plus the expandable `↕` menu leading, and the circular create action trailing.
// Chats keeps the list column; Today, Pull Requests and Schedules fill the detail column; Settings
// opens its sheet (long-press opens Debug).
// Search lives in the navigation bar, as on iPhone. UIKit retires the primary column's
// toolbar while the split hides or shows it, so this row lives inside the column and slides with it.
@MainActor
final class InboxPadBar: UIView {
  static let height: CGFloat = HomeBottomBar.Style.pad.height
  static let bottomSpacing: CGFloat = LodySpacing.sm
  static let minimumBottomInset: CGFloat = LodySpacing.lg
  static let contentGap: CGFloat = 10

  var select: ((HomeTab) -> Void)?
  var openSettings: (() -> Void)?
  var openDebug: (() -> Void)?
  var create: (() -> Void)?
  weak var presenter: UIViewController?
  var workspaceHeader: HomeMenuWorkspace = .fallback
  /// The page this bar belongs to: its tab reads as selected and the create action follows it.
  var destination: HomeTab = .chats {
    didSet {
      if destination != oldValue { bar.selectedDestination = destination }
    }
  }

  let bar = HomeBottomBar(style: .pad)
  private var layoutObserver: NSObjectProtocol?

  override init(frame: CGRect) {
    super.init(frame: frame)
    bar.translatesAutoresizingMaskIntoConstraints = false
    bar.onSelect = { [weak self] tab in self?.pressed(tab) }
    bar.onOpenMenu = { [weak self] in self?.openNavigationMenu() }
    bar.onCreate = { [weak self] in self?.create?() }
    bar.onDebug = { [weak self] in self?.openDebug?() }
    addSubview(bar)
    NSLayoutConstraint.activate([
      heightAnchor.constraint(equalToConstant: Self.height),
      bar.leadingAnchor.constraint(equalTo: leadingAnchor),
      bar.trailingAnchor.constraint(equalTo: trailingAnchor),
      bar.topAnchor.constraint(equalTo: topAnchor),
      bar.bottomAnchor.constraint(equalTo: bottomAnchor),
    ])

    layoutObserver = NotificationCenter.default.addObserver(
      forName: .lodyHomeBarLayoutDidChange,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.bar.barLayout = HomeBarPreferences.load()
      }
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    if let layoutObserver { NotificationCenter.default.removeObserver(layoutObserver) }
  }

  // Only the controls take touches; the list stays scrollable between them.
  override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
    bar.point(inside: bar.convert(point, from: self), with: event)
  }

  func attachScrollEdge(to scrollView: UIScrollView) {
    LodyScrollEdges.floatingControls(scrollView)
    LodyScrollEdges.shape(self, around: scrollView, edge: .bottom)
  }

  func openNavigationMenu() {
    guard let host = presenter ?? findPresentingController(), host.presentedViewController == nil else { return }
    let panel = HomeNavigationMenuPanel(
      workspace: workspaceHeader,
      layout: bar.barLayout,
      selected: destination,
      onSelect: { [weak self] tab in
        self?.pressed(tab)
      },
      onCustomize: { [weak host] in
        guard let host else { return }
        HomeBarCustomizeController.present(from: host)
      },
      onDebug: { [weak self] in
        self?.openDebug?()
      }
    )
    panel.configureAnchoredPresentation(
      from: bar.pillAnchorView,
      avoiding: bar.createAnchorView
    ) { [weak self] expanded, animated in
      self?.bar.setMenuExpanded(expanded, animated: animated)
    }
    host.present(panel, animated: true)
  }

  private func pressed(_ tab: HomeTab) {
    if tab == .settings { openSettings?() } else { select?(tab) }
  }

  private func findPresentingController() -> UIViewController? {
    var responder: UIResponder? = next
    while let current = responder {
      if let controller = current as? UIViewController { return controller }
      responder = current.next
    }
    return nil
  }
}
