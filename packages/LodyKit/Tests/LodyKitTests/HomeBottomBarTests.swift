import Foundation
import UIKit
import XCTest
@testable import LodyKit

@MainActor
final class HomeBottomBarTests: XCTestCase {
  private static func descendants(_ view: UIView) -> [UIView] {
    [view] + view.subviews.flatMap(descendants)
  }

  private func makeIsolatedDefaults() -> UserDefaults {
    let suite = "ai.lody.tests.homeBar.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    addTeardownBlock {
      defaults.removePersistentDomain(forName: suite)
    }
    return defaults
  }

  func testDefaultLayoutCollapsesTodayPullRequestsAndSchedules() {
    let defaults = makeIsolatedDefaults()
    let layout = HomeBarPreferences.load(from: defaults)
    XCTAssertEqual(layout.pinned, [.chats, .settings])
    XCTAssertEqual(layout.collapsed, [.today, .pullRequests, .schedules])
    XCTAssertTrue(layout.isDefault)
  }

  func testPinUnpinAndReorderPersistence() {
    let defaults = makeIsolatedDefaults()
    var layout = HomeBarPreferences.load(from: defaults)

    // Pinning Today inserts it before trailing Settings.
    layout.setPinned(.today, true)
    XCTAssertEqual(layout.pinned, [.chats, .today, .settings])
    XCTAssertEqual(layout.collapsed, [.pullRequests, .schedules])

    // Pinning Pull Requests and Schedules puts all tabs on the bar.
    layout.setPinned(.pullRequests, true)
    layout.setPinned(.schedules, true)
    XCTAssertEqual(layout.pinned, [.chats, .today, .pullRequests, .schedules, .settings])
    XCTAssertTrue(layout.collapsed.isEmpty)

    // Chats is required pinned and cannot be unpinned.
    layout.setPinned(.chats, false)
    XCTAssertTrue(layout.isPinned(.chats))

    // Unpinning Settings moves it to collapsed.
    layout.setPinned(.settings, false)
    XCTAssertFalse(layout.isPinned(.settings))
    XCTAssertEqual(layout.collapsed, [.settings])

    HomeBarPreferences.store(layout, to: defaults)
    let reloaded = HomeBarPreferences.load(from: defaults)
    XCTAssertEqual(reloaded, layout)

    let reset = HomeBarPreferences.reset(in: defaults)
    XCTAssertEqual(reset, .default)
    XCTAssertEqual(HomeBarPreferences.load(from: defaults), .default)
  }

  func testNormalizationRecoversCorruptOrMissingChats() {
    let normalized = HomeBarLayout.normalized(
      pinned: [.today, .today],
      collapsed: [.chats, .schedules]
    )
    XCTAssertEqual(normalized.pinned.first, .chats)
    XCTAssertTrue(normalized.pinned.contains(.today))
    XCTAssertEqual(Set(normalized.pinned + normalized.collapsed), Set(HomeTab.allCases))
    XCTAssertEqual(normalized.pinned.count + normalized.collapsed.count, HomeTab.allCases.count)
  }

  func testCompactBottomBarAlignsPillAndCreateOnSameRowWithoutOverlap() {
    HomeBarPreferences.reset()
    defer { HomeBarPreferences.reset() }

    let bar = HomeBottomBar(style: .compact, layout: .default)
    bar.frame = CGRect(x: 0, y: 0, width: 393, height: HomeBottomBar.Style.compact.height)
    bar.layoutIfNeeded()

    let pillFrame = bar.pillAnchorView.convert(bar.pillAnchorView.bounds, to: bar)
    let createFrame = bar.createAnchorView.convert(bar.createAnchorView.bounds, to: bar)

    XCTAssertEqual(pillFrame.midY, createFrame.midY, accuracy: 0.5, "Pill and create button must align horizontally")
    XCTAssertEqual(pillFrame.height, createFrame.height, accuracy: 0.5, "Pill and create button must share height")
    XCTAssertLessThanOrEqual(pillFrame.maxX + HomeBottomBar.Style.compact.gap - 0.5, createFrame.minX)

    // Even with all 5 destinations pinned, slots + More + create fit cleanly on 375pt width without overlap.
    bar.barLayout = HomeBarLayout(pinned: HomeTab.allCases, collapsed: [])
    bar.frame = CGRect(x: 0, y: 0, width: 375, height: HomeBottomBar.Style.compact.height)
    bar.layoutIfNeeded()
    let widePill = bar.pillAnchorView.convert(bar.pillAnchorView.bounds, to: bar)
    let narrowCreate = bar.createAnchorView.convert(bar.createAnchorView.bounds, to: bar)
    XCTAssertLessThanOrEqual(widePill.maxX + HomeBottomBar.Style.compact.gap - 0.5, narrowCreate.minX)
  }

  func testCollapsedSelectionHighlightsMoreSlotWithDestinationAccessibility() {
    let bar = HomeBottomBar(style: .compact, layout: .default)
    bar.frame = CGRect(x: 0, y: 0, width: 393, height: HomeBottomBar.Style.compact.height)
    bar.layoutIfNeeded()

    let more = Self.descendants(bar).compactMap { $0 as? UIControl }.first {
      $0.accessibilityIdentifier == "home-tab-more"
    }
    XCTAssertNotNil(more)
    XCTAssertFalse(more?.accessibilityTraits.contains(.selected) ?? true)

    bar.selectedDestination = .today
    bar.layoutIfNeeded()
    XCTAssertTrue(more?.accessibilityTraits.contains(.selected) ?? false)
    XCTAssertTrue(more?.accessibilityLabel?.contains(HomeTab.today.title) ?? false)

    // Pinning Today updates the bar live so Today gets its own slot and More returns to neutral.
    var pinned = bar.barLayout
    pinned.setPinned(.today, true)
    bar.barLayout = pinned
    bar.layoutIfNeeded()

    let todaySlot = Self.descendants(bar).compactMap { $0 as? UIControl }.first {
      $0.accessibilityIdentifier == "home-tab-today"
    }
    XCTAssertNotNil(todaySlot)
    XCTAssertTrue(todaySlot?.accessibilityTraits.contains(.selected) ?? false)
    XCTAssertFalse(more?.accessibilityTraits.contains(.selected) ?? true)
  }

  func testMenuPanelFrameExpandsUpwardWithoutCoveringCreateButton() {
    let container = CGRect(x: 0, y: 0, width: 393, height: 852)
    let pill = CGRect(x: 16, y: 776, width: 218, height: 54)
    let create = CGRect(x: 323, y: 776, width: 54, height: 54)
    let frame = HomeNavigationMenuPanel.panelFrame(
      in: container,
      preferredSize: CGSize(width: 268, height: 320),
      pillRect: pill,
      createRect: create,
      safeArea: UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0),
      rtl: false
    )

    XCTAssertEqual(frame.minX, pill.minX, accuracy: 0.5)
    XCTAssertEqual(frame.maxY, pill.maxY, accuracy: 0.5)
    XCTAssertLessThanOrEqual(frame.maxX, create.minX - 9.5, "Menu card must leave the trailing compose button visible")
    XCTAssertGreaterThanOrEqual(frame.minY, 59)
  }
}
