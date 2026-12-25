import LodyCore
import UIKit
import XCTest
@testable import LodyKit

@MainActor
final class HomeCompactPlaceholderTests: XCTestCase {
  private static let changeNotification = Notification.Name("HomeCompactPlaceholderTests.Change")

  private func makeFixture(sessions: [SessionItem]) throws -> (
    window: UIWindow,
    home: HomeController,
    update: ([SessionItem]) -> Void
  ) {
    let workspaceId = "compact-placeholder-\(UUID().uuidString)"
    try WorkspaceModePins.shared.observe(workspaceId, mode: .plaintext)
    let workspace = AuthWorkspace(id: workspaceId, name: "Plain", slug: "plain", image: nil, contentMode: .plaintext)
    var currentState = SessionListState(
      userId: "u-1",
      accountEmail: "u@lody.ai",
      workspaceId: workspaceId,
      loading: false,
      connected: true,
      workspaces: [workspace],
      catalog: SessionCatalog(sessions: sessions)
    )
    let source = SessionSource(changes: [Self.changeNotification], read: { currentState }, write: { _, _, _ in })
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
    let home = HomeController(source: source)
    if #available(iOS 17.0, *) {
      home.traitOverrides.horizontalSizeClass = .compact
    }
    LodyShell.shared.start(in: window, content: home)
    window.layoutIfNeeded()

    let update: ([SessionItem]) -> Void = { nextSessions in
      currentState = SessionListState(
        userId: "u-1",
        accountEmail: "u@lody.ai",
        workspaceId: workspaceId,
        loading: false,
        connected: true,
        workspaces: [workspace],
        catalog: SessionCatalog(sessions: nextSessions)
      )
      NotificationCenter.default.post(name: Self.changeNotification, object: nil)
    }
    return (window, home, update)
  }

  private func allControllers(from root: UIViewController) -> [UIViewController] {
    [root] + root.children.flatMap(allControllers)
  }

  private func findView(_ id: String, in root: UIView) -> UIView? {
    if root.accessibilityIdentifier == id { return root }
    for child in root.subviews {
      if let hit = findView(id, in: child) { return hit }
    }
    return nil
  }

  private func compactNav(in home: HomeController) -> HomeCompactNavigation? {
    allControllers(from: home).compactMap { $0 as? HomeCompactNavigation }.first
  }

  private func assertReturnedToTabs(
    in window: UIWindow,
    home: HomeController,
    file: StaticString = #filePath,
    line: UInt = #line
  ) {
    XCTAssertNil(findView("ipad-detail-placeholder", in: window), file: file, line: line)
    XCTAssertTrue(compactNav(in: home)?.topViewController is HomeTabsController, file: file, line: line)
  }

  /// Clearing a session while an iOS 26+ inspector panel is open must dismiss both columns
  /// cleanly without letting `split.hide(.inspector)` reveal the empty placeholder, and must
  /// keep `UISplitViewController` in sync for subsequent session + inspector opens.
  func testSessionRemovedWhileInspectorOpenRecoversAndAllowsFollowUpOpen() throws {
    guard #available(iOS 26.0, *) else { return }
    let session = SessionItem(id: "s-inspector", title: "Session", status: "idle")
    let (window, home, update) = try makeFixture(sessions: [session])

    UIView.performWithoutAnimation {
      home.openSession(session.id)
      window.layoutIfNeeded()
    }
    let sessionVC = try XCTUnwrap(allControllers(from: home).compactMap { $0 as? SessionController }.first)
    UIView.performWithoutAnimation {
      XCTAssertTrue(home.showPanel(UIViewController(), title: "Panel", from: sessionVC, push: true, detents: [1]))
      window.layoutIfNeeded()
    }

    UIView.performWithoutAnimation {
      update([])
      window.layoutIfNeeded()
    }
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    window.layoutIfNeeded()
    assertReturnedToTabs(in: window, home: home)

    let next = SessionItem(id: "s-inspector-next", title: "Next", status: "idle")
    UIView.performWithoutAnimation {
      update([next])
      home.openSession(next.id)
      window.layoutIfNeeded()
    }
    XCTAssertTrue(home.isShowingSession(next.id))
    let nextVC = try XCTUnwrap(allControllers(from: home).compactMap { $0 as? SessionController }.first)
    UIView.performWithoutAnimation {
      XCTAssertTrue(home.showPanel(UIViewController(), title: "Panel 2", from: nextVC, push: true, detents: [1]))
      window.layoutIfNeeded()
    }
    XCTAssertNil(findView("ipad-detail-placeholder", in: window))
  }

  /// Clearing a session while a modal sheet is presented above Home must still pop `detailColumn`
  /// off `compactNavigation` (unlike `split.show(.primary)`, which UIKit drops behind modals) and
  /// resync `UISplitViewController` so opening another session afterward succeeds.
  func testSessionRemovedBehindModalRecoversAndAllowsFollowUpOpen() throws {
    let session = SessionItem(id: "s-modal", title: "Session", status: "idle")
    let (window, home, update) = try makeFixture(sessions: [session])

    UIView.performWithoutAnimation {
      home.openSession(session.id)
      window.layoutIfNeeded()
    }
    var modalPage: LodyPageController!
    UIView.performWithoutAnimation {
      modalPage = LodyShell.shared.presentNative(UIViewController(), title: "Error", grabber: true)
      window.layoutIfNeeded()
    }

    UIView.performWithoutAnimation {
      update([])
      window.layoutIfNeeded()
    }
    UIView.performWithoutAnimation {
      LodyShell.shared.close(from: modalPage)
      window.layoutIfNeeded()
    }
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    window.layoutIfNeeded()
    assertReturnedToTabs(in: window, home: home)

    let next = SessionItem(id: "s-modal-next", title: "Next", status: "idle")
    UIView.performWithoutAnimation {
      update([next])
      home.openSession(next.id)
      window.layoutIfNeeded()
    }
    XCTAssertTrue(home.isShowingSession(next.id))
  }

  /// An ancestor modal's in-flight `transitionCoordinator` is inherited by `compactNavigation`;
  /// clearing the session mid-presentation must still pop `detailColumn` instead of deferring forever.
  func testSessionRemovedDuringAnimatedModalPresentationDoesNotTrapPlaceholder() throws {
    let session = SessionItem(id: "s-anim-modal", title: "Session", status: "idle")
    let (window, home, update) = try makeFixture(sessions: [session])

    UIView.performWithoutAnimation {
      home.openSession(session.id)
      window.layoutIfNeeded()
    }
    _ = LodyShell.shared.presentNative(UIViewController(), title: "Error", grabber: true)
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))

    update([])
    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    window.layoutIfNeeded()
    assertReturnedToTabs(in: window, home: home)
  }

  /// When a session is opened over a tab subpage (`LodyPageStackHost`), clearing the session
  /// pops only the split detail column and preserves the underlying subpage.
  func testSessionRemovedOverTabSubpagePreservesSubpage() throws {
    let session = SessionItem(id: "s-subpage", title: "Session", status: "idle")
    let (window, home, update) = try makeFixture(sessions: [session])
    let nav = try XCTUnwrap(compactNav(in: home))
    let tabs = try XCTUnwrap(nav.topViewController as? HomeTabsController)
    let tabNav = try XCTUnwrap(tabs.selectedViewController as? UINavigationController)

    UIView.performWithoutAnimation {
      LodyShell.shared.pushNative(UIViewController(), title: "Subpage", from: tabNav)
      window.layoutIfNeeded()
    }
    let pushedSubpage = try XCTUnwrap(nav.topViewController)
    XCTAssertFalse(pushedSubpage is HomeTabsController)

    UIView.performWithoutAnimation {
      home.openSession(session.id)
      window.layoutIfNeeded()
    }
    XCTAssertTrue(home.isShowingSession(session.id))

    UIView.performWithoutAnimation {
      update([])
      window.layoutIfNeeded()
    }
    XCTAssertNil(findView("ipad-detail-placeholder", in: window))
    XCTAssertTrue(nav.topViewController === pushedSubpage)
  }

  /// Defense in depth: if a nested split host ever presents a bare non-`LodyPageController`
  /// placeholder, `HomeCompactNavigation` must keep its outer bar visible so the user is never trapped.
  func testCompactNavigationShowsBarForBarePlaceholderInNestedHost() {
    let nav = HomeCompactNavigation()
    let root = HomeTabsController()
    let inner = UINavigationController(rootViewController: UIViewController())
    let host = PinnedTodaySplitController(mainNavigation: inner)

    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
    nav.setViewControllers([root], animated: false)
    window.rootViewController = nav
    window.makeKeyAndVisible()
    window.layoutIfNeeded()
    XCTAssertTrue(nav.isNavigationBarHidden)

    nav.pushViewController(host, animated: false)
    window.layoutIfNeeded()
    XCTAssertFalse(nav.isNavigationBarHidden)
  }
}
