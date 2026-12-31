import Foundation
import UIKit
import XCTest
@testable import LodyKit

@MainActor
final class HomeMarkAllReadTests: XCTestCase {
  func testAttachedConversationStaysQuietAcrossLayoutAndTabUpdates() throws {
    func decode(_ fields: String) throws -> SessionItem {
      let data = Data(#"{"id":"child","lastMessageAt":30,"lastReadAt":10,\#(fields)}"#.utf8)
      return try JSONDecoder().decode(SessionItem.self, from: data)
    }
    let child = try decode(#""openedBySessionId":"parent","unreadMessageAt":20"#)
    let standalone = try decode(#""openedBySessionId":"parent","parentConversationId":null"#)
    let reparented = try decode(#""parentConversationId":"new-parent""#)
    let tab = SessionItem(id: "tab", parentSessionId: child.id, lastMessageAt: 40)
    XCTAssertTrue(SessionRows.isUnread(standalone))
    XCTAssertFalse(SessionRows.isUnread(reparented))
    XCTAssertFalse(SessionRows.isUnread(child))
    XCTAssertTrue(SessionRows.isUnread(tab))
    XCTAssertEqual(SessionRows.conversationAttention([child, tab])[child.id]?.emphasis, false)
    let source = StatusViewRow(id: child.id, tier: .focus, activityAt: 30, unread: true)
    XCTAssertFalse(InboxSections.decorate(SessionRows.row(child), source, child, now: 50).unread)
    let catalog = SessionCatalog(sessions: [child, tab])
    let input = InboxSections.HomeInput(catalog, layout: StatusViewLayout(focus: [source]), filter: HomeChatFilter())
    XCTAssertTrue(InboxSections.markAllReadPlan(input, owner: nil).receipts.isEmpty)
  }

  func testPlanCoversOwnUnreadChildTabsBeforeParentAndExcludesClosedAndSidePanel() {
    let catalog = SessionCatalog(
      sessions: [
        // Conversation 1: both parent and open internal Tab are unread.
        SessionItem(id: "c1", title: "Parent 1", lastMessageAt: 200, lastReadAt: 100, machineId: "m1"),
        SessionItem(id: "c1-tab-open", title: "Open Tab", parentSessionId: "c1", lastMessageAt: 250, lastReadAt: 100, machineId: "m1"),
        // Closed tab and side-panel tab must be ignored.
        SessionItem(id: "c1-tab-closed", title: "Closed Tab", isTabClosed: true, parentSessionId: "c1", lastMessageAt: 300, lastReadAt: 100, machineId: "m1"),
        SessionItem(id: "c1-side-panel", title: "Side Panel", childSessionPlacement: "side-panel", parentSessionId: "c1", lastMessageAt: 310, lastReadAt: 100, machineId: "m1"),
        // Conversation 2: parent is already read, but its open internal Tab is unread.
        SessionItem(id: "c2", title: "Parent 2", lastMessageAt: 200, lastReadAt: 200, machineId: "m1"),
        SessionItem(id: "c2-tab-open", title: "Open Tab 2", parentSessionId: "c2", lastMessageAt: 260, lastReadAt: 150, machineId: "m1"),
        // Conversation 3: already read.
        SessionItem(id: "c3", title: "Read", lastMessageAt: 100, lastReadAt: 100, machineId: "m1"),
        // Conversation 4: archived unread must be excluded.
        SessionItem(id: "c4", title: "Archived", archived: true, lastMessageAt: 500, lastReadAt: 100, machineId: "m1"),
        // Conversation 5: pending local creation must be excluded.
        SessionItem(id: "c5", title: "Pending", lastMessageAt: 600, machineId: "m1", pending: true),
      ]
    )

    let plan = InboxSections.markAllReadPlan(catalog)
    XCTAssertEqual(plan.conversationCount, 2)
    XCTAssertEqual(
      plan.receipts,
      [
        InboxSections.MarkAllReadPlan.Receipt(sessionId: "c1-tab-open", lastReadAt: 250),
        InboxSections.MarkAllReadPlan.Receipt(sessionId: "c1", lastReadAt: 200),
        InboxSections.MarkAllReadPlan.Receipt(sessionId: "c2-tab-open", lastReadAt: 260),
      ]
    )
  }

  func testPlanIncludesWokenSnoozeAndRespectsLocalViewedWatermark() {
    let base = SessionCatalog(
      sessions: [
        // Woken snooze: own message already read at 200, snooze woke at 500.
        SessionItem(id: "woken", title: "Woken", lastMessageAt: 150, lastReadAt: 200, machineId: "m1"),
        // Unread remotely, but already viewed locally at 300.
        SessionItem(id: "viewed-msg", title: "Viewed", lastMessageAt: 300, lastReadAt: 100, machineId: "m1"),
        // Woken snooze already viewed locally at 500.
        SessionItem(id: "viewed-woke", title: "Viewed Woken", lastMessageAt: 150, lastReadAt: 200, machineId: "m1"),
      ]
    )
    let viewedCatalog = base.viewed(["viewed-msg": 300, "viewed-woke": 500])
    let layout = StatusViewLayout(
      focus: [
        StatusViewRow(id: "woken", tier: .focus, activityAt: 500, unread: true, woken: true),
        StatusViewRow(id: "viewed-msg", tier: .focus, activityAt: 300, unread: true),
        StatusViewRow(id: "viewed-woke", tier: .focus, activityAt: 500, unread: true, woken: true),
      ]
    )

    let plan = InboxSections.markAllReadPlan(viewedCatalog, layout: layout)
    XCTAssertEqual(plan.conversationCount, 1)
    XCTAssertEqual(plan.receipts, [InboxSections.MarkAllReadPlan.Receipt(sessionId: "woken", lastReadAt: 500)])
  }

  func testStatusPlanKeepsNestedOrderAndFirstOccurrenceAndSkipsPendingRows() {
    let catalog = SessionCatalog(sessions: [
      SessionItem(id: "child", title: "Child", lastMessageAt: 100, machineId: "m"),
      SessionItem(id: "root", title: "Root", lastMessageAt: 120, machineId: "m"),
      SessionItem(id: "tab", title: "Tab", parentSessionId: "child", lastMessageAt: 130, machineId: "m"),
      SessionItem(id: "new", title: "Pending", lastMessageAt: 140, machineId: "m", pending: true),
    ])
    let child = StatusViewRow(id: "child", tier: .focus)
    let layout = StatusViewLayout(
      focus: [StatusViewRow(id: "root", tier: .focus, children: [child])],
      settled: [StatusViewRow(id: "child", tier: .settled, activityAt: 200, unread: true)]
    )
    let input = InboxSections.HomeInput(catalog, layout: layout, filter: HomeChatFilter())
    XCTAssertTrue(input.hasPending)
    let plan = InboxSections.markAllReadPlan(input, owner: nil)
    XCTAssertEqual(plan.conversationCount, 2)
    XCTAssertEqual(plan.receipts.map(\.sessionId), ["root", "tab", "child"])
    XCTAssertEqual(plan.receipts.map(\.lastReadAt), [120, 130, 100])
  }

  func testPlanHonorsScopeAndFilters() {
    let catalog = SessionCatalog(
      sessions: [
        SessionItem(id: "mine-m1", title: "Mine M1", userId: "alice", lastMessageAt: 200, lastReadAt: 100, machineId: "m1"),
        SessionItem(id: "mine-m2", title: "Mine M2", userId: "alice", lastMessageAt: 210, lastReadAt: 100, machineId: "m2"),
        SessionItem(id: "bob-m1", title: "Bob M1", userId: "bob", lastMessageAt: 220, lastReadAt: 100, machineId: "m1"),
      ]
    )

    let minePlan = InboxSections.markAllReadPlan(catalog, owner: "alice")
    XCTAssertEqual(minePlan.conversationCount, 2)
    XCTAssertEqual(Set(minePlan.receipts.map(\.sessionId)), ["mine-m1", "mine-m2"])

    let filteredPlan = InboxSections.markAllReadPlan(
      catalog,
      owner: nil,
      filter: HomeChatFilter(machineIds: ["m1"], ownerIds: ["bob"])
    )
    XCTAssertEqual(filteredPlan.conversationCount, 1)
    XCTAssertEqual(filteredPlan.receipts, [InboxSections.MarkAllReadPlan.Receipt(sessionId: "bob-m1", lastReadAt: 220)])
  }

  func testInboxChromeMenuPlacesMarkAllReadAboveArchivedAndReflectsEnabledState() {
    let chrome = InboxChrome()
    chrome.canMarkAllRead = false
    var triggered = 0
    chrome.markAllRead = { triggered += 1 }

    // View menu preserves the inline archive/mark-all-read section right after Row details.
    XCTAssertGreaterThanOrEqual(chrome.viewMenu().children.count, 5)
    XCTAssertTrue(chrome.viewMenu().children[4] is UIMenu)

    let disabledActions = chrome.archiveAndReadActions()
    XCTAssertEqual(disabledActions.count, 2)
    XCTAssertEqual(disabledActions[0].title, String(localized: "home.view.markAllRead", bundle: .lody))
    XCTAssertTrue(disabledActions[0].attributes.contains(.disabled))
    XCTAssertEqual(disabledActions[1].title, String(localized: "home.view.archived", bundle: .lody))

    chrome.canMarkAllRead = true
    let enabledActions = chrome.archiveAndReadActions()
    XCTAssertEqual(enabledActions.count, 2)
    XCTAssertEqual(enabledActions[0].title, String(localized: "home.view.markAllRead", bundle: .lody))
    XCTAssertFalse(enabledActions[0].attributes.contains(.disabled))
    XCTAssertEqual(enabledActions[1].title, String(localized: "home.view.archived", bundle: .lody))
    XCTAssertEqual(triggered, 0)
  }

  func testPerformMarkAllReadWritesSequentiallyAndStopsOnScopeChange() async {
    var currentState = SessionListState(
      userId: "u1",
      workspaceId: "ws1",
      catalog: SessionCatalog(sessions: [
        SessionItem(id: "c1", title: "One", lastMessageAt: 200, lastReadAt: 100, machineId: "m1"),
        SessionItem(id: "c1-tab", title: "Tab", parentSessionId: "c1", lastMessageAt: 250, lastReadAt: 100, machineId: "m1"),
        SessionItem(id: "c2", title: "Two", lastMessageAt: 300, lastReadAt: 100, machineId: "m1"),
      ])
    )
    var written: [(String, String, Double?)] = []
    let source = SessionSource(
      changes: [],
      read: { currentState },
      write: { workspaceId, sessionId, write in
        if case .read(let at, let seenFailed) = write {
          XCTAssertNil(seenFailed)
          written.append((workspaceId, sessionId, at))
          if sessionId == "c1" {
            // Switch workspace mid-sweep; remaining receipts must be skipped.
            currentState.workspaceId = "ws2"
          }
        }
      }
    )

    let controller = InboxController(source: source)
    let plan = InboxSections.markAllReadPlan(currentState.catalog)
    XCTAssertEqual(plan.receipts.map(\.sessionId), ["c1-tab", "c1", "c2"])

    controller.performMarkAllRead(plan, in: currentState)
    for _ in 0..<20 where written.count < 2 {
      await Task.yield()
      try? await Task.sleep(for: .milliseconds(10))
    }

    XCTAssertEqual(written.map(\.1), ["c1-tab", "c1"])
    XCTAssertEqual(written.map(\.2), [250, 200])
  }
}
