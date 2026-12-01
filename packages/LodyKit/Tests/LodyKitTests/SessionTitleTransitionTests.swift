import UIKit
import XCTest
@testable import LodyKit

@MainActor
final class SessionTitleTransitionTests: XCTestCase {
  func testPolicyRejectsMismatchedSessionOrTitleAndAcceptsContainedTabWithMatchingTitle() {
    XCTAssertTrue(SessionTitleTransitionPolicy.titlesMatch(source: "Fix mobile transition", destination: "Fix mobile transition"))
    XCTAssertFalse(SessionTitleTransitionPolicy.titlesMatch(source: "", destination: ""))
    XCTAssertFalse(SessionTitleTransitionPolicy.titlesMatch(source: "Root title", destination: "Tab title"))

    XCTAssertTrue(SessionTitleTransitionPolicy.sessionMatches(
      armedSessionId: "session-root",
      destinationSessionId: "session-root",
      parentSessionId: nil
    ))
    XCTAssertTrue(SessionTitleTransitionPolicy.sessionMatches(
      armedSessionId: "session-root",
      destinationSessionId: "session-tab-1",
      parentSessionId: "session-root"
    ))
    XCTAssertFalse(SessionTitleTransitionPolicy.sessionMatches(
      armedSessionId: "session-root",
      destinationSessionId: "session-other",
      parentSessionId: "session-other-root"
    ))
  }

  func testPolicyRejectsOffscreenZeroOrRotatedFrames() {
    let container = CGRect(x: 0, y: 0, width: 393, height: 852)
    XCTAssertTrue(SessionTitleTransitionPolicy.isValidFrame(CGRect(x: 20, y: 240, width: 260, height: 22), in: container))
    XCTAssertFalse(SessionTitleTransitionPolicy.isValidFrame(.zero, in: container))
    XCTAssertFalse(SessionTitleTransitionPolicy.isValidFrame(CGRect(x: 20, y: -40, width: 260, height: 22), in: container))
    XCTAssertFalse(SessionTitleTransitionPolicy.isValidFrame(CGRect(x: 20, y: 900, width: 260, height: 22), in: container))

    XCTAssertTrue(SessionTitleTransitionPolicy.containerSizesMatch(CGSize(width: 393, height: 852), CGSize(width: 393, height: 852)))
    XCTAssertFalse(SessionTitleTransitionPolicy.containerSizesMatch(CGSize(width: 393, height: 852), CGSize(width: 852, height: 393)))
  }

  func testTitleButtonKeepsTitleHostHiddenAcrossHighlightAndLayoutDuringTransition() {
    let button = ChatNavigationTitleButton(frame: CGRect(x: 0, y: 0, width: 240, height: 44))
    ChatNavigationTitle.configureButton(button, title: "Transition check", subtitle: "", machine: "MacBook Pro", machineState: "online")
    button.layoutIfNeeded()
    XCTAssertEqual(button.titleHost.alpha, 1, accuracy: 0.001)
    XCTAssertFalse(button.captionLabel.isHidden)

    button.isTitleHiddenForTransition = true
    button.isHighlighted = true
    button.layoutIfNeeded()
    XCTAssertEqual(button.titleHost.alpha, 0, accuracy: 0.001)
    XCTAssertEqual(button.captionLabel.alpha, 0.4, accuracy: 0.001)

    button.isHighlighted = false
    button.layoutIfNeeded()
    XCTAssertEqual(button.titleHost.alpha, 0, accuracy: 0.001)
    XCTAssertEqual(button.captionLabel.alpha, 1, accuracy: 0.001)

    button.isTitleHiddenForTransition = false
    XCTAssertEqual(button.titleHost.alpha, 1, accuracy: 0.001)
  }

  func testChatListViewPopulatesVisibleTitleAnchorForRenderedRow() {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
    let host = UIViewController()
    let list = ChatListView(frame: window.bounds)
    list.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    host.view.addSubview(list)
    window.rootViewController = host
    window.makeKeyAndVisible()

    let row = LodyListRow(id: "sess-1", title: "Title flight row", value: "2m")
    list.setSections([LodyListSection(id: "focus", header: "Focus", rows: [row])])
    window.layoutIfNeeded()
    XCTAssertTrue(Self.waitUntil {
      window.layoutIfNeeded()
      return list.visibleTitleAnchor(for: "sess-1") != nil
    }, "Timed out waiting for ChatListView row title anchor")

    let anchor = list.visibleTitleAnchor(for: "sess-1")
    XCTAssertNotNil(anchor)
    XCTAssertEqual(anchor?.title, "Title flight row")
    let rect = anchor?.view.map { $0.convert($0.bounds, to: window) } ?? .zero
    XCTAssertGreaterThan(rect.width, 40)
    XCTAssertGreaterThan(rect.height, 14)
    XCTAssertNil(list.visibleTitleAnchor(for: "missing-session"))
  }

  func testCompactHomePushAndPopFlyTitleBetweenRowAndConversationHeader() throws {
    let suffix = UUID().uuidString
    let workspaceId = "ws-\(suffix)"
    try WorkspaceModePins.shared.observe(workspaceId, mode: .plaintext)
    let session = SessionItem(
      id: "sess-\(suffix)",
      title: "Fly to header",
      status: "idle",
      archived: false,
      pinned: false,
      userId: "user-1",
      projectId: "proj-1",
      machineId: "mac-1",
      cliType: "claude",
      agentType: "claude"
    )
    let catalog = SessionCatalog(
      projects: [SessionProject(id: "proj-1", name: "Lody", rootPath: "/tmp/lody")],
      sessions: [session],
      machineIds: ["mac-1"],
      machineNames: ["mac-1": "MacBook Pro"]
    )
    let workspace = AuthWorkspace(id: workspaceId, name: "Workspace", slug: "ws", image: nil, contentMode: .plaintext)
    let state = SessionListState(
      userId: "user-1",
      accountEmail: "tester@example.test",
      workspaceId: workspaceId,
      loading: false,
      connected: true,
      presence: .unknown,
      workspaces: [workspace],
      catalog: catalog
    )
    let source = SessionSource(
      changes: [],
      read: { state },
      raw: { id in id == session.id ? "{\"id\":\"\(id)\"}" : nil },
      write: { _, _, _ in }
    )

    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
    let home = HomeController(source: source)
    LodyShell.shared.start(in: window, content: home)
    window.layoutIfNeeded()

    var events: [(kind: String, from: CGRect, to: CGRect)] = []
    SessionTitleTransition.onFlightStarted = { kind, from, to in
      events.append((kind, from, to))
    }
    defer {
      SessionTitleTransition.onFlightStarted = nil
      SessionTitleTransition.disarm()
    }

    guard let chatList = Self.findChatList(in: home.view) else {
      XCTFail("Missing ChatListView in compact Home")
      return
    }
    XCTAssertTrue(Self.waitUntil {
      window.layoutIfNeeded()
      return chatList.visibleTitleAnchor(for: session.id) != nil && !chatList.collection.indexPathsForVisibleItems.isEmpty
    }, "Timed out waiting for visible session row in compact Home")

    guard let rowPath = chatList.collection.indexPathsForVisibleItems.first(where: { _ in
      chatList.visibleTitleAnchor(for: session.id) != nil
    }) else {
      XCTFail("Expected visible row anchor for session")
      return
    }

    chatList.collectionView(chatList.collection, didSelectItemAt: rowPath)

    // Wait for the push flight AND for UIKit's navigation transition coordinator + completion cleanup to settle before popping.
    let rootController = window.rootViewController ?? home
    XCTAssertTrue(Self.waitUntil {
      events.contains(where: { $0.kind == "push" })
        && Self.hasNoActiveTransition(in: rootController)
        && chatList.visibleTitleAnchor(for: session.id)?.isHidden == false
        && Self.backButton(in: window) != nil
    }, "Expected push title flight and settled conversation BackButton; got \(events)")

    let pushEvent = events.first { $0.kind == "push" }
    XCTAssertNotNil(pushEvent, "Expected push title flight to fire on compact Home row tap; got \(events)")
    if let pushEvent {
      // List row sits below the conversation header; title must travel upward and inward past the back button.
      XCTAssertGreaterThan(pushEvent.from.minY, pushEvent.to.minY)
      XCTAssertGreaterThan(pushEvent.to.minX, pushEvent.from.minX)
    }

    guard let backButton = Self.backButton(in: window) else {
      XCTFail("Missing conversation BackButton after push")
      return
    }
    backButton.sendActions(for: .touchUpInside)

    XCTAssertTrue(Self.waitUntil {
      events.contains(where: { $0.kind == "pop" })
        && Self.hasNoActiveTransition(in: rootController)
        && chatList.visibleTitleAnchor(for: session.id)?.isHidden == false
    }, "Expected pop title flight to fire and restore anchor on return to Home; got \(events)")

    let popEvent = events.first { $0.kind == "pop" }
    XCTAssertNotNil(popEvent, "Expected pop title flight to fire on return to Home; got \(events)")
    if let popEvent {
      // Returning to list moves the title downward from header back to its row.
      XCTAssertLessThan(popEvent.from.minY, popEvent.to.minY)
      XCTAssertLessThan(popEvent.to.minX, popEvent.from.minX)
    }
  }

  private static func waitUntil(timeout: TimeInterval = 10, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
      if Date() >= deadline { return false }
      RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
    return true
  }

  private static func hasNoActiveTransition(in controller: UIViewController) -> Bool {
    if controller.transitionCoordinator != nil { return false }
    return controller.children.allSatisfy(hasNoActiveTransition(in:))
  }

  private static func backButton(in window: UIWindow) -> UIButton? {
    descendants(window).compactMap { $0 as? UIButton }.first {
      $0.accessibilityIdentifier == "BackButton" && !$0.isHidden && $0.window != nil
    }
  }

  private static func descendants(_ view: UIView) -> [UIView] {
    [view] + view.subviews.flatMap(descendants)
  }

  private static func findChatList(in view: UIView) -> ChatListView? {
    descendants(view).compactMap { $0 as? ChatListView }.first
  }
}
