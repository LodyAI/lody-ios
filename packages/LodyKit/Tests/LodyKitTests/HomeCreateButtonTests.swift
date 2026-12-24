import Foundation
import UIKit
import XCTest
@testable import LodyKit

@MainActor
final class HomeCreateButtonTests: XCTestCase {
  private static func descendants(_ view: UIView) -> [UIView] {
    [view] + view.subviews.flatMap(descendants)
  }

  private func makeWindow(size: CGSize) -> UIWindow {
    let window = UIWindow(frame: CGRect(origin: .zero, size: size))
    window.makeKeyAndVisible()
    return window
  }

  private func compactCreateButton(in controller: UIViewController) -> UIButton? {
    Self.descendants(controller.view).compactMap { $0 as? UIButton }.first {
      $0.accessibilityIdentifier == "home-new-session"
    }
  }

  private func padCreateButton(in view: UIView) -> UIButton? {
    Self.descendants(view).compactMap { $0 as? UIButton }.first {
      $0.accessibilityIdentifier == "home-create"
    }
  }

  private func latestToastMessage() -> String? {
    guard let window = LodyToastOverlay.shared.hostedWindow else { return nil }
    return Self.descendants(window)
      .compactMap { $0 as? LodyToastPillView }
      .last { $0.isUserInteractionEnabled && $0.alpha > 0.01 }?
      .message
  }

  func testCompactCreateButtonStaysEnabledAcrossAllWorkspaceAndConnectionStates() throws {
    let suffix = UUID().uuidString
    let unknownID = "verify-unknown-\(suffix)"
    let e2eeID = "verify-e2ee-\(suffix)"
    let plainID = "verify-plain-\(suffix)"
    try WorkspaceModePins.shared.observe(plainID, mode: .plaintext)

    let unknownWorkspace = AuthWorkspace(id: unknownID, name: "Unknown", slug: nil, image: nil)
    let e2eeWorkspace = AuthWorkspace(id: e2eeID, name: "Encrypted", slug: nil, image: nil, contentMode: .e2ee)
    let plainWorkspace = AuthWorkspace(id: plainID, name: "Plain", slug: nil, image: nil, contentMode: .plaintext)

    let changed = Notification.Name("HomeCreateButtonTests.\(suffix)")
    var state = SessionListState()
    let source = SessionSource(
      changes: [changed],
      read: { state },
      write: { _, _, _ in }
    )

    let window = makeWindow(size: CGSize(width: 393, height: 852))
    let home = HomeController(source: source)
    LodyShell.shared.start(in: window, content: home)
    window.layoutIfNeeded()

    // When fewer than 5 destination tabs exist on iOS 27+, the create action is the prominent UITab;
    // otherwise (all 5 compact tab slots occupied, or iOS < 27) it stays the floating UIButton so
    // compact UITabBar never overflows trailing destinations into a system More tab.
    func assertCreateEnabled(_ context: String) {
      if #available(iOS 18.0, *), let tabController = Self.findTabBarController(in: home) {
        XCTAssertLessThanOrEqual(
          tabController.tabs.count,
          5,
          "Compact tab bar must never exceed 5 tabs (would trigger More overflow): \(context)"
        )
      }
      if HomeTabsController.usesProminentCreateTab, #available(iOS 27.0, *) {
        if let tabController = Self.findTabBarController(in: home) {
          let createTab = tabController.tab(forIdentifier: "home-new-session")
          XCTAssertEqual(createTab?.isEnabled, true, "iOS 27 create tab must stay enabled: \(context)")
        } else {
          XCTFail("Missing HomeTabsController: \(context)")
        }
      } else {
        guard let button = compactCreateButton(in: home) else {
          XCTFail("Missing floating create button: \(context)")
          return
        }
        XCTAssertTrue(button.isEnabled, "Floating create button must stay enabled (not gray): \(context)")
      }
    }

    // 1. Cold start / pre-hydration: signed out / workspace nil.
    assertCreateEnabled("cold launch before auth hydration (workspace == nil)")

    // 2. Signed in, workspace mode .unknown (offline/timeout/uncached describe).
    state = SessionListState(
      userId: "user-1",
      accountEmail: "tester@example.test",
      workspaceId: unknownID,
      loading: true,
      connected: false,
      presence: .unknown,
      workspaces: [unknownWorkspace, e2eeWorkspace, plainWorkspace]
    )
    NotificationCenter.default.post(name: changed, object: nil)
    window.layoutIfNeeded()
    assertCreateEnabled("unknown workspace encryption mode")

    // 3. Signed in, encrypted workspace (.e2ee).
    state.workspaceId = e2eeID
    state.loading = false
    state.connected = false
    NotificationCenter.default.post(name: changed, object: nil)
    window.layoutIfNeeded()
    assertCreateEnabled("e2ee workspace")

    // 4. Plaintext workspace while syncing, offline, and with no online machines.
    state.workspaceId = plainID
    state.loading = true
    state.connected = false
    state.presence = SettingsMachinePresence(state: "live", onlineMachineIds: [])
    NotificationCenter.default.post(name: changed, object: nil)
    window.layoutIfNeeded()
    assertCreateEnabled("plaintext syncing + offline + no online machines")

    // 5. Normal live plaintext workspace.
    state.loading = false
    state.connected = true
    state.presence = SettingsMachinePresence(state: "live", onlineMachineIds: ["m1"])
    NotificationCenter.default.post(name: changed, object: nil)
    window.layoutIfNeeded()
    assertCreateEnabled("plaintext live normal")
  }

  func testPadCreateButtonStaysEnabledAcrossAllWorkspaceStates() throws {
    let suffix = UUID().uuidString
    let unknownID = "verify-pad-unknown-\(suffix)"
    let e2eeID = "verify-pad-e2ee-\(suffix)"
    let plainID = "verify-pad-plain-\(suffix)"
    try WorkspaceModePins.shared.observe(plainID, mode: .plaintext)

    let unknownWorkspace = AuthWorkspace(id: unknownID, name: "Unknown", slug: nil, image: nil)
    let e2eeWorkspace = AuthWorkspace(id: e2eeID, name: "Encrypted", slug: nil, image: nil, contentMode: .e2ee)
    let plainWorkspace = AuthWorkspace(id: plainID, name: "Plain", slug: nil, image: nil, contentMode: .plaintext)

    let host = UIViewController()
    let content = UIViewController()
    let scroll = UIScrollView()
    let nav = UINavigationController(rootViewController: host)
    let window = makeWindow(size: CGSize(width: 1024, height: 768))
    if #available(iOS 17.0, *) {
      host.traitOverrides.horizontalSizeClass = .regular
    }
    window.rootViewController = nav
    window.layoutIfNeeded()

    let chrome = InboxChrome()
    chrome.attach(to: host, content: content, scrollView: scroll)

    for (label, selected) in [
      ("unknown", unknownWorkspace),
      ("e2ee", e2eeWorkspace),
      ("plaintext", plainWorkspace),
    ] {
      chrome.update(InboxChrome.Model(
        accountEmail: "tester@example.test",
        workspaces: [unknownWorkspace, e2eeWorkspace, plainWorkspace],
        selected: selected,
        devices: InboxDevices(catalog: SessionCatalog(), presence: .unknown),
        connection: .connecting
      ))
      window.layoutIfNeeded()
      let button = padCreateButton(in: host.view)
      XCTAssertNotNil(button, "Expected InboxPadBar create button in \(label)")
      XCTAssertTrue(button?.isEnabled == true, "iPad create button must stay enabled (not gray) in \(label)")
    }
  }

  func testPadBarKeepsBottomClearanceAndUpdatesContentSafeArea() throws {
    let suffix = UUID().uuidString
    let plainID = "verify-pad-inset-\(suffix)"
    try WorkspaceModePins.shared.observe(plainID, mode: .plaintext)
    let workspace = AuthWorkspace(id: plainID, name: "Plain", slug: nil, image: nil, contentMode: .plaintext)

    let host = UIViewController()
    let content = UIViewController()
    host.addChild(content)
    content.view.frame = host.view.bounds
    content.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    host.view.addSubview(content.view)
    content.didMove(toParent: host)
    let scroll = UIScrollView()
    let nav = UINavigationController(rootViewController: host)
    let window = makeWindow(size: CGSize(width: 320, height: 768))
    if #available(iOS 17.0, *) {
      host.traitOverrides.horizontalSizeClass = .regular
    }
    window.rootViewController = nav
    window.layoutIfNeeded()

    let chrome = InboxChrome()
    chrome.attach(to: host, content: content, scrollView: scroll)
    chrome.update(InboxChrome.Model(
      accountEmail: "tester@example.test",
      workspaces: [workspace],
      selected: workspace,
      devices: InboxDevices(catalog: SessionCatalog(), presence: .unknown),
      connection: .live
    ))
    window.layoutIfNeeded()
    chrome.layout()

    guard let padBar = Self.descendants(host.view).first(where: { $0 is InboxPadBar }) else {
      XCTFail("Expected InboxPadBar in regular width")
      return
    }

    // Windowed iPad / zero bottom safe area: keep at least minimumBottomInset (16 pt) from bottom edge.
    let baseBottomInset = host.view.safeAreaInsets.bottom
    let expectedZeroBottom = max(baseBottomInset + InboxPadBar.bottomSpacing, InboxPadBar.minimumBottomInset)
    let barFrameZero = padBar.convert(padBar.bounds, to: host.view)
    XCTAssertEqual(host.view.bounds.maxY - barFrameZero.maxY, expectedZeroBottom, accuracy: 0.5)
    let expectedClearanceZero = max(InboxPadBar.bottomSpacing, InboxPadBar.minimumBottomInset - baseBottomInset)
    XCTAssertEqual(
      content.additionalSafeAreaInsets.bottom,
      InboxPadBar.height + expectedClearanceZero + InboxPadBar.contentGap,
      accuracy: 0.5
    )

    // Full-screen iPad with Home Indicator (20 pt bottom safe area): float bottomSpacing (8 pt) above safe area.
    host.additionalSafeAreaInsets.bottom = 20
    window.layoutIfNeeded()
    chrome.layout()
    let safeBottom = host.view.safeAreaInsets.bottom
    let expectedSafeBottom = max(safeBottom + InboxPadBar.bottomSpacing, InboxPadBar.minimumBottomInset)
    let barFrameSafe = padBar.convert(padBar.bounds, to: host.view)
    XCTAssertEqual(host.view.bounds.maxY - barFrameSafe.maxY, expectedSafeBottom, accuracy: 0.5)
    let expectedClearanceSafe = max(InboxPadBar.bottomSpacing, InboxPadBar.minimumBottomInset - safeBottom)
    XCTAssertEqual(
      content.additionalSafeAreaInsets.bottom,
      InboxPadBar.height + expectedClearanceSafe + InboxPadBar.contentGap,
      accuracy: 0.5
    )

    // Hiding the bar in the detail column resets content additionalSafeAreaInsets.bottom.
    chrome.setDetailTitle("Schedules")
    XCTAssertEqual(content.additionalSafeAreaInsets.bottom, 0, accuracy: 0.5)
  }

  func testTapEnforcesWorkspaceBoundariesAndPreventsDuplicateCreateNavigation() throws {
    let suffix = UUID().uuidString
    let unknownID = "verify-tap-unknown-\(suffix)"
    let e2eeID = "verify-tap-e2ee-\(suffix)"
    let plainID = "verify-tap-plain-\(suffix)"
    try WorkspaceModePins.shared.observe(plainID, mode: .plaintext)

    let unknownWorkspace = AuthWorkspace(id: unknownID, name: "Unknown", slug: nil, image: nil)
    let e2eeWorkspace = AuthWorkspace(id: e2eeID, name: "Encrypted", slug: nil, image: nil, contentMode: .e2ee)
    let plainWorkspace = AuthWorkspace(id: plainID, name: "Plain", slug: nil, image: nil, contentMode: .plaintext)

    let changed = Notification.Name("HomeCreateTapTests.\(suffix)")
    var state = SessionListState()
    let source = SessionSource(
      changes: [changed],
      read: { state },
      write: { _, _, _ in }
    )

    let window = makeWindow(size: CGSize(width: 393, height: 852))
    let home = HomeController(source: source)
    LodyShell.shared.start(in: window, content: home)
    window.layoutIfNeeded()
    guard let rootNav = window.rootViewController as? UINavigationController else {
      XCTFail("Missing root navigation controller")
      return
    }

    let inbox = Self.findInboxController(in: home)
    XCTAssertNotNil(inbox, "Missing InboxController")

    // Signed out / workspace == nil -> stays on Home, shows signInFirst toast.
    LodyToastOverlay.shared.dismiss()
    inbox?.newSession()
    XCTAssertEqual(rootNav.viewControllers.count, 1, "Signed-out tap must not push CreateSession")
    XCTAssertEqual(latestToastMessage(), String(localized: "tabs.toast.signInFirst", bundle: .lody))

    // Unknown workspace -> stays on Home, shows unknown-mode feedback, never opens plaintext creation.
    state = SessionListState(
      userId: "user-1",
      accountEmail: "tester@example.test",
      workspaceId: unknownID,
      workspaces: [unknownWorkspace, e2eeWorkspace, plainWorkspace]
    )
    NotificationCenter.default.post(name: changed, object: nil)
    LodyToastOverlay.shared.dismiss()
    inbox?.newSession()
    XCTAssertEqual(rootNav.viewControllers.count, 1, "Unknown workspace tap must not open CreateSession")
    XCTAssertEqual(latestToastMessage(), String(localized: "workspace.mode.unknown", bundle: .lody))
    XCTAssertThrowsError(try SessionNavigation.handle("create", ["workspaceId": unknownID]))

    // E2EE workspace (state not reported yet) -> stays on Home, says it is unlocking, never opens plaintext creation.
    state.workspaceId = e2eeID
    NotificationCenter.default.post(name: changed, object: nil)
    LodyToastOverlay.shared.dismiss()
    inbox?.newSession()
    XCTAssertEqual(rootNav.viewControllers.count, 1, "E2EE workspace tap must not open CreateSession")
    XCTAssertEqual(latestToastMessage(), String(localized: "e2ee.gate.unlocking.title", bundle: .lody))
    XCTAssertThrowsError(try SessionNavigation.handle("create", ["workspaceId": e2eeID]))

    // Plaintext workspace (even while syncing/offline/no machines) -> opens standard CreateSession once.
    state.workspaceId = plainID
    state.loading = true
    state.connected = false
    state.presence = SettingsMachinePresence(state: "live", onlineMachineIds: [])
    NotificationCenter.default.post(name: changed, object: nil)

    let first = try SessionNavigation.handle("create", ["workspaceId": plainID])
    XCTAssertNotNil(first, "Plaintext create must open CreateSessionHostController")
    first?.loadViewIfNeeded()
    let second = try SessionNavigation.handle("create", ["workspaceId": plainID])
    XCTAssertTrue(first === second, "Duplicate create tap while open must reuse active page instead of stacking")
    let createPages = rootNav.viewControllers.filter { page in
      page.loadViewIfNeeded()
      return page.children.contains { $0 is CreateSessionHostController }
    }
    XCTAssertEqual(createPages.count, 1, "Root navigation must hold only one CreateSession page")

    // After closing, tapping again opens a fresh CreateSession page.
    first?.markClosed()
    rootNav.popToRootViewController(animated: false)
    let third = try SessionNavigation.handle("create", ["workspaceId": plainID])
    XCTAssertNotNil(third)
    XCTAssertFalse(first === third, "After closing, create must open a new page")
    third?.markClosed()
    rootNav.popToRootViewController(animated: false)
  }

  func testSchedulesNewScheduleEnforcesWorkspaceBoundaries() throws {
    let suffix = UUID().uuidString
    let unknownID = "verify-sched-unknown-\(suffix)"
    let e2eeID = "verify-sched-e2ee-\(suffix)"
    let plainID = "verify-sched-plain-\(suffix)"
    try WorkspaceModePins.shared.observe(plainID, mode: .plaintext)

    let unknownWorkspace = AuthWorkspace(id: unknownID, name: "Unknown", slug: nil, image: nil)
    let e2eeWorkspace = AuthWorkspace(id: e2eeID, name: "Encrypted", slug: nil, image: nil, contentMode: .e2ee)
    let plainWorkspace = AuthWorkspace(id: plainID, name: "Plain", slug: nil, image: nil, contentMode: .plaintext)

    let changed = Notification.Name("HomeCreateScheduleTests.\(suffix)")
    var state = SessionListState(
      userId: "user-1",
      accountEmail: "tester@example.test",
      workspaceId: unknownID,
      workspaces: [unknownWorkspace, e2eeWorkspace, plainWorkspace]
    )
    let source = SessionSource(changes: [changed], read: { state }, write: { _, _, _ in })
    let schedules = SchedulesController(source: source, service: ScheduleFixture.shared.service)
    let nav = UINavigationController(rootViewController: schedules)
    let window = makeWindow(size: CGSize(width: 393, height: 852))
    window.rootViewController = nav
    window.layoutIfNeeded()

    LodyToastOverlay.shared.dismiss()
    schedules.newSchedule()
    XCTAssertEqual(nav.viewControllers.count, 1, "Unknown workspace must not open schedule editor")
    XCTAssertEqual(latestToastMessage(), String(localized: "workspace.mode.unknown", bundle: .lody))

    state.workspaceId = e2eeID
    LodyToastOverlay.shared.dismiss()
    schedules.newSchedule()
    XCTAssertEqual(nav.viewControllers.count, 1, "E2EE workspace must not open schedule editor")
    XCTAssertEqual(latestToastMessage(), String(localized: "e2ee.gate.unlocking.title", bundle: .lody))
  }

  func testStatusViewRowNaNActivityAtEqualityIsReflexive() {
    let nanRow = StatusViewRow(id: "s1", tier: .focus, activityAt: .nan, canManage: true)
    XCTAssertEqual(nanRow, nanRow)
    let finiteRow = StatusViewRow(id: "s1", tier: .focus, activityAt: 1_700_000_000_000, canManage: true)
    XCTAssertNotEqual(nanRow, finiteRow)

    let layout = StatusViewLayout(focus: [nanRow])
    let catalog = SessionCatalog(statusView: StatusViewLayouts(mine: layout, team: layout, nowMs: 1_700_000_000_000))
    XCTAssertEqual(catalog, catalog)
  }

  func testArchivedSearchIgnoresNonArchivedAndStatusViewUpdatesWithoutBlanking() async throws {
    let suffix = UUID().uuidString
    let workspaceId = "verify-archived-search-\(suffix)"
    try WorkspaceModePins.shared.observe(workspaceId, mode: .plaintext)
    let workspace = AuthWorkspace(id: workspaceId, name: "Plain", slug: nil, image: nil, contentMode: .plaintext)
    let changed = Notification.Name("HomeArchivedSearchTests.\(suffix)")

    let archivedOne = SessionItem(
      id: "arch-1", title: "Alpha archive one", status: "completed", archived: true,
      userId: "user-1", projectId: "proj-1", lastMessageAt: 1_700_000_000_000
    )
    let archivedTwo = SessionItem(
      id: "arch-2", title: "Alpha archive two", status: "completed", archived: true,
      userId: "user-1", projectId: "proj-1", lastMessageAt: 1_700_000_050_000
    )
    let activeOne = SessionItem(
      id: "active-1", title: "Live work", status: "running", archived: false,
      userId: "user-1", projectId: "proj-1", lastMessageAt: 1_700_000_100_000
    )
    let nanRow = StatusViewRow(id: activeOne.id, tier: .focus, activityAt: .nan, canManage: true)
    let baseLayout = StatusViewLayout(focus: [nanRow])

    var state = SessionListState(
      userId: "user-1",
      accountEmail: "tester@example.test",
      workspaceId: workspaceId,
      workspaces: [workspace],
      catalog: SessionCatalog(
        projects: [SessionProject(id: "proj-1", name: "Lody", rootPath: "/tmp/lody")],
        sessions: [archivedOne, activeOne],
        machineIds: ["m1"],
        statusView: StatusViewLayouts(mine: baseLayout, team: baseLayout, nowMs: 1_700_000_100_000)
      )
    )
    let source = SessionSource(changes: [changed], read: { state }, write: { _, _, _ in })

    let box = SearchCallBox()
    let inbox = InboxController(source: source, searchDebounce: .zero) { _, _, _ in
      await box.next()
    }
    let window = makeWindow(size: CGSize(width: 393, height: 852))
    let nav = UINavigationController(rootViewController: inbox)
    window.rootViewController = nav
    window.layoutIfNeeded()

    let previousArchive = HomeArchive.shown
    HomeArchive.set(true)
    defer { HomeArchive.set(previousArchive) }

    inbox.setQuery("Alpha")
    await box.waitForStart(call: 1)
    let loadingText = String(localized: "search.placeholder.loading", bundle: .lody)
    let placeholderLabel = Self.descendants(inbox.list).compactMap { $0 as? UILabel }.first { $0.text == loadingText }
    XCTAssertNotNil(placeholderLabel, "Initial search before first result should show loading placeholder")
    XCTAssertEqual(placeholderLabel?.isHidden, false)

    let collection = try XCTUnwrap(inbox.list.scrollView as? UICollectionView)
    // Completing the search continuation only makes the main-actor render runnable.
    // Wait via `onRender` continuation for the collection to apply it before inspecting its rows.
    func waitForRows(_ count: Int) async {
      window.layoutIfNeeded()
      if collection.numberOfSections > 0, collection.numberOfItems(inSection: 0) == count { return }
      await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
        var resumed = false
        inbox.onRender = {
          window.layoutIfNeeded()
          if !resumed, collection.numberOfSections > 0, collection.numberOfItems(inSection: 0) == count {
            resumed = true
            inbox.onRender = nil
            done.resume()
          }
        }
      }
    }
    await box.complete(call: 1, hits: InboxSearchHits(sessions: [(archivedOne.id, nil)]))
    await waitForRows(1)
    XCTAssertEqual(collection.numberOfSections, 1)
    XCTAssertEqual(collection.numberOfItems(inSection: 0), 1)
    XCTAssertEqual(placeholderLabel?.isHidden, true)
    let callsAfterFirst = await box.startedCount()
    XCTAssertEqual(callsAfterFirst, 1)

    // Live updates to active (non-archived) sessions and statusView.nowMs must not re-run archived search or wipe rows.
    for tick in 1...4 {
      var updatedActive = activeOne
      updatedActive.lastMessageAt = 1_700_000_100_000 + Double(tick) * 1_000
      updatedActive.title = "Live work \(tick)"
      let extraActive = SessionItem(
        id: "active-extra-\(tick)", title: "Alpha live \(tick)", status: "running", archived: false,
        userId: "user-1", projectId: "proj-1", lastMessageAt: 1_700_000_200_000 + Double(tick) * 1_000
      )
      let nextLayout = StatusViewLayout(focus: [
        nanRow,
        StatusViewRow(id: extraActive.id, tier: .focus, activityAt: extraActive.lastMessageAt ?? .nan, canManage: true),
      ])
      state.catalog.sessions = [archivedOne, updatedActive, extraActive]
      state.catalog.statusView = StatusViewLayouts(
        mine: nextLayout, team: nextLayout, nowMs: 1_700_000_200_000 + Double(tick) * 1_000
      )
      NotificationCenter.default.post(name: changed, object: nil)
      await Task.yield()
      window.layoutIfNeeded()
      XCTAssertEqual(collection.numberOfItems(inSection: 0), 1, "Archived search result must stay rendered on live tick \(tick)")
      XCTAssertEqual(placeholderLabel?.isHidden, true, "Loading placeholder must not flash on live tick \(tick)")
    }
    let callsAfterLiveUpdates = await box.startedCount()
    XCTAssertEqual(callsAfterLiveUpdates, 1, "Live non-archived/statusView updates must not re-trigger archived search")

    // When an archived session actually changes, re-search runs in the background while keeping current hits visible.
    state.catalog.sessions = [archivedOne, archivedTwo, activeOne]
    NotificationCenter.default.post(name: changed, object: nil)
    await box.waitForStart(call: 2)
    window.layoutIfNeeded()
    XCTAssertEqual(collection.numberOfItems(inSection: 0), 1, "Existing hit must stay visible while refreshed search is in flight")
    XCTAssertEqual(placeholderLabel?.isHidden, true, "Refreshing an existing query must not flash loading placeholder")

    await box.complete(call: 2, hits: InboxSearchHits(sessions: [(archivedOne.id, nil), (archivedTwo.id, nil)]))
    await waitForRows(2)
    XCTAssertEqual(collection.numberOfItems(inSection: 0), 2, "Refreshed search should append the new archived hit")
    XCTAssertEqual(placeholderLabel?.isHidden, true)
  }

  func testMoreNewCurrentDirectoryDraftTabSurvivesCatalogUpdatesUntilParentDeleted() throws {
    let suffix = UUID().uuidString
    let workspaceId = "verify-draft-tab-\(suffix)"
    try WorkspaceModePins.shared.observe(workspaceId, mode: .plaintext)
    let workspace = AuthWorkspace(id: workspaceId, name: "Plain", slug: "plain", image: nil, contentMode: .plaintext)
    let changed = Notification.Name("HomeDraftTabTests.\(suffix)")

    let rootSession = SessionItem(
      id: "root-\(suffix)",
      title: "Root conversation",
      status: "idle",
      archived: false,
      userId: "user-1",
      agentConfigId: "cfg-1",
      projectId: "proj-1",
      machineId: "m1",
      cliType: "claude-code",
      agentType: "claude"
    )
    let siblingConversation = SessionItem(
      id: "other-\(suffix)",
      title: "Other conversation",
      status: "running",
      archived: false,
      userId: "user-1",
      projectId: "proj-1",
      machineId: "m1"
    )

    var state = SessionListState(
      userId: "user-1",
      accountEmail: "tester@example.test",
      workspaceId: workspaceId,
      loading: false,
      connected: true,
      presence: SettingsMachinePresence(state: "live", onlineMachineIds: ["m1"]),
      workspaces: [workspace],
      catalog: SessionCatalog(
        projects: [SessionProject(id: "proj-1", name: "Lody", rootPath: "/tmp/lody")],
        sessions: [rootSession, siblingConversation],
        machineIds: ["m1"],
        machineNames: ["m1": "Studio"]
      )
    )
    let source = SessionSource(changes: [changed], read: { state }, write: { _, _, _ in })

    let window = makeWindow(size: CGSize(width: 393, height: 852))
    let home = HomeController(source: source)
    LodyShell.shared.start(in: window, content: home)
    window.layoutIfNeeded()

    UIView.performWithoutAnimation {
      home.openSession(rootSession.id)
      window.layoutIfNeeded()
    }
    let openedRoot = try XCTUnwrap(Self.findSessionController(in: home))
    XCTAssertEqual(openedRoot.sessionId, rootSession.id)
    XCTAssertNotNil(openedRoot.view.window)

    let newTabTitle = String(localized: "session.tabs.new", bundle: .lody)
    let newTabAction = try XCTUnwrap(
      openedRoot.moreMenuElements().first { $0.title == newTabTitle } as? UIAction,
      "Expected New session action in conversation More menu"
    )
    XCTAssertFalse(newTabAction.attributes.contains(.disabled))
    UIView.performWithoutAnimation {
      openedRoot.createTab()
      window.layoutIfNeeded()
    }

    let draftController = try XCTUnwrap(Self.findSessionController(in: home))
    XCTAssertNotEqual(draftController.sessionId, rootSession.id)
    XCTAssertTrue(draftController.isDraftTab)
    XCTAssertEqual(draftController.draftTab?.parentSessionId, rootSession.id)
    XCTAssertNotNil(draftController.view.window, "Draft Tab conversation page must be visible after tapping More -> New session")

    // Simulate background presence, view-watermark and catalog updates while the draft Tab is unsent.
    state.presence = SettingsMachinePresence(state: "live", onlineMachineIds: [])
    NotificationCenter.default.post(name: changed, object: nil)
    window.layoutIfNeeded()
    XCTAssertTrue(Self.findSessionController(in: home) === draftController, "Presence update must not pop unsent draft Tab back to list")
    XCTAssertNotNil(draftController.view.window)

    state.loading = true
    NotificationCenter.default.post(name: changed, object: nil)
    state.loading = false
    state.catalog.sessions = [rootSession]
    NotificationCenter.default.post(name: changed, object: nil)
    window.layoutIfNeeded()
    XCTAssertTrue(Self.findSessionController(in: home) === draftController, "Unrelated catalog updates and resyncs must keep unsent draft Tab open")
    XCTAssertTrue(draftController.isDraftTab)
    XCTAssertNotNil(draftController.view.window)

    // Deleting the parent root conversation clears the orphaned draft Tab and returns to the list.
    state.catalog.sessions = []
    NotificationCenter.default.post(name: changed, object: nil)
    window.layoutIfNeeded()
    XCTAssertNil(Self.findSessionController(in: home), "Deleting the root conversation must clear its unsent draft Tab")
  }

  func testActiveChildSurvivesSettledParentInEveryGrouping() {
    let layout = StatusViewLayout(
      focus: [StatusViewRow(id: "child", tier: .focus, canManage: true)],
      settled: [StatusViewRow(id: "parent", tier: .settled, canManage: true)]
    )
    let catalog = SessionCatalog(sessions: [
      SessionItem(id: "parent"), SessionItem(id: "child", openedBySessionId: "parent")
    ])
    for grouping in [HomeGrouping.time, .project, .status] {
      let sections = InboxSections.home(catalog, grouping: grouping, layout: layout)
      let active = sections.dropLast().flatMap(\.rows).filter { $0.id == "child" }
      XCTAssertEqual(active.count, 1)
      XCTAssertEqual(active.first?.actions.first?.id, InboxSections.statusActions.settle)
      XCTAssertEqual(sections.last?.id, InboxSections.settledId)
      XCTAssertEqual(sections.last?.rows.map(\.id), ["parent"])
      XCTAssertEqual(sections.last?.rows.first?.actions.first?.id, "archive")
    }
  }

  func testStatusViewHoldCoversSettleSnoozeMoveToFocusAndSetPinned() throws {
    let opener = StatusViewRow(
      id: "opener",
      tier: .focus,
      children: [
        StatusViewRow(id: "child-1", tier: .focus, canManage: true, canPrefer: true),
        StatusViewRow(id: "child-2", tier: .focus, canManage: true, canPrefer: true),
      ],
      activityAt: 2_000,
      idle: true,
      canManage: true,
      canPrefer: true
    )
    let woken = StatusViewRow(id: "woken", tier: .focus, activityAt: 5_000, woken: true, canManage: true)
    let existingLaterEarly = StatusViewRow(id: "later-early", tier: .later, snoozedUntil: 1_500, canManage: true)
    let existingLaterLate = StatusViewRow(id: "later-late", tier: .later, snoozedUntil: 3_500, canManage: true)
    let existingSettled = StatusViewRow(id: "settled-old", tier: .settled, activityAt: 1_000, canManage: true)
    let base = StatusViewLayout(
      focus: [woken, opener],
      later: [existingLaterEarly, existingLaterLate],
      settled: [existingSettled]
    )

    // 1. Settle root only: root moves to front of Settled, un-targeted children promote to Focus.
    let settleHold = try XCTUnwrap(StatusViewHold(.settle(sessionId: "opener", includeOpened: false), base: base))
    let heldSettle = settleHold.apply(to: base)
    XCTAssertEqual(heldSettle.settled.map(\.id), ["opener", "settled-old"])
    XCTAssertEqual(heldSettle.settled.first?.tier, .settled)
    XCTAssertEqual(heldSettle.settled.first?.idle, false)
    XCTAssertEqual(heldSettle.settled.first?.children.map(\.id), [])
    XCTAssertEqual(heldSettle.focus.map(\.id), ["woken", "child-1", "child-2"])

    // Hold releases only once published layout puts opener in settled (or moves it when acknowledged).
    XCTAssertFalse(settleHold.released(by: base))
    XCTAssertFalse(settleHold.released(by: base, acknowledged: true))
    var unrelated = base
    unrelated.settled.insert(StatusViewRow(id: "extra", tier: .settled), at: 0)
    XCTAssertFalse(settleHold.released(by: unrelated, acknowledged: true))
    XCTAssertTrue(settleHold.released(by: heldSettle, acknowledged: true))

    // 2. Settle including opened children keeps descendants nested under settled root and clears pinned flag & override.
    let settleWithChildren = try XCTUnwrap(StatusViewHold(.settle(sessionId: "opener", includeOpened: true), base: base))
    let heldWithChildren = settleWithChildren.apply(to: base)
    XCTAssertEqual(heldWithChildren.settled.first?.id, "opener")
    XCTAssertEqual(heldWithChildren.settled.first?.children.map(\.id), ["child-1", "child-2"])
    XCTAssertEqual(heldWithChildren.focus.map(\.id), ["woken"])
    XCTAssertEqual(settleWithChildren.pinnedOverride(for: "opener"), false)
    XCTAssertEqual(settleWithChildren.pinnedOverride(for: "child-1"), false)
    XCTAssertEqual(settleWithChildren.pinnedOverride(for: "child-2"), false)
    XCTAssertNil(settleWithChildren.pinnedOverride(for: "woken"))

    var catalog = SessionCatalog(sessions: [
      SessionItem(id: "opener", pinned: true),
      SessionItem(id: "child-1", pinned: true),
    ])
    settleWithChildren.apply(to: &catalog)
    XCTAssertEqual(catalog.session("opener")?.pinned, false)
    XCTAssertEqual(catalog.session("child-1")?.pinned, false)

    // 3. Snooze places row in ascending `snoozedUntil` order and checks timestamp before releasing re-snoozes.
    let snoozeHold = try XCTUnwrap(StatusViewHold(.snooze(sessionId: "opener", until: 2_500, includeOpened: false), base: base))
    let heldSnooze = snoozeHold.apply(to: base)
    XCTAssertEqual(heldSnooze.later.map(\.id), ["later-early", "opener", "later-late"])
    XCTAssertEqual(heldSnooze.later[1].snoozedUntil, 2_500)
    XCTAssertEqual(heldSnooze.focus.map(\.id), ["woken", "child-1", "child-2"])
    XCTAssertTrue(snoozeHold.released(by: heldSnooze))
    XCTAssertEqual(snoozeHold.pinnedOverride(for: "opener"), false)

    // Re-snoozing from `heldSnooze` (2_500) to 4_000 is not yet landed in `heldSnooze`.
    let resnooze = try XCTUnwrap(StatusViewHold(.snooze(sessionId: "opener", until: 4_000, includeOpened: false), base: heldSnooze))
    XCTAssertFalse(resnooze.landed(in: heldSnooze))

    // 4. MoveToFocus clears `.woken` and moves row to the front of Focus.
    let focusHold = try XCTUnwrap(StatusViewHold(.moveToFocus(sessionId: "settled-old", includeOpened: false), base: base))
    let heldFocus = focusHold.apply(to: base)
    XCTAssertEqual(heldFocus.focus.first?.id, "settled-old")
    XCTAssertEqual(heldFocus.settled.map(\.id), [])
    XCTAssertTrue(focusHold.released(by: heldFocus))

    let unwakeHold = try XCTUnwrap(StatusViewHold(.moveToFocus(sessionId: "woken", includeOpened: false), base: base))
    XCTAssertFalse(unwakeHold.landed(in: base))
    let heldUnwake = unwakeHold.apply(to: base)
    XCTAssertEqual(heldUnwake.focus.first?.woken, false)
    XCTAssertTrue(unwakeHold.released(by: heldUnwake))

    // 5. SetPinned toggles pinned placement in layout and `pinned` in SessionCatalog.
    let pinHold = try XCTUnwrap(StatusViewHold(.setPinned(sessionId: "opener", pinned: true), base: base))
    let pinnedLayout = pinHold.apply(to: base)
    XCTAssertEqual(pinnedLayout.pinned.first?.sectionId, nil)
    XCTAssertEqual(pinnedLayout.pinned.first?.rows.map(\.id), ["opener"])
    XCTAssertEqual(pinnedLayout.focus.map(\.id), ["woken", "child-1", "child-2"])
    XCTAssertTrue(pinHold.released(by: pinnedLayout))
    XCTAssertEqual(pinHold.pinnedOverride(for: "opener"), true)

    var pinCatalog = SessionCatalog(sessions: [SessionItem(id: "opener", pinned: false)])
    pinHold.apply(to: &pinCatalog)
    XCTAssertEqual(pinCatalog.session("opener")?.pinned, true)

    let unpinHold = try XCTUnwrap(StatusViewHold(.setPinned(sessionId: "opener", pinned: false), base: pinnedLayout))
    let unpinnedLayout = unpinHold.apply(to: pinnedLayout)
    XCTAssertEqual(unpinnedLayout.pinned.first?.rows.map(\.id), [])
    XCTAssertEqual(unpinnedLayout.focus.first?.id, "opener")
    XCTAssertTrue(unpinHold.released(by: unpinnedLayout))
    XCTAssertEqual(unpinHold.pinnedOverride(for: "opener"), false)

    // 6. Unpinning an independently pinned child nested under a pinned parent stays held until catalog confirms.
    let nestedPinnedLayout = StatusViewLayout(
      pinned: [
        StatusViewPinnedSection(rows: [
          StatusViewRow(
            id: "opener",
            tier: .pinned,
            children: [StatusViewRow(id: "child-1", tier: .pinned, canManage: true, canPrefer: true)],
            canManage: true,
            canPrefer: true
          ),
        ]),
      ]
    )
    let unpinNestedHold = try XCTUnwrap(StatusViewHold(.setPinned(sessionId: "child-1", pinned: false), base: nestedPinnedLayout))
    let stillPinnedCatalog = SessionCatalog(sessions: [
      SessionItem(id: "opener", pinned: true),
      SessionItem(id: "child-1", pinned: true, openedBySessionId: "opener"),
    ])
    XCTAssertFalse(unpinNestedHold.released(by: nestedPinnedLayout, catalog: stillPinnedCatalog, acknowledged: true))
    let confirmedUnpinnedCatalog = SessionCatalog(sessions: [
      SessionItem(id: "opener", pinned: true),
      SessionItem(id: "child-1", pinned: false, openedBySessionId: "opener"),
    ])
    XCTAssertFalse(unpinNestedHold.released(by: nestedPinnedLayout, catalog: confirmedUnpinnedCatalog))
    XCTAssertTrue(unpinNestedHold.released(by: unpinNestedHold.apply(to: nestedPinnedLayout), catalog: confirmedUnpinnedCatalog))

    var named = nestedPinnedLayout
    named.pinned[0].sectionId = "work"
    let pinChild = try XCTUnwrap(StatusViewHold(.setPinned(sessionId: "child-1", pinned: true), base: named))
    XCTAssertFalse(pinChild.released(by: named, catalog: stillPinnedCatalog, acknowledged: true))
    let moved = pinChild.apply(to: named)
    XCTAssertEqual(moved.root(of: "opener")?.area, .pinned("work"))
    XCTAssertTrue(pinChild.released(by: moved, catalog: stillPinnedCatalog))
  }

  func testFollowingChildMovesWithItsParentAndHasNoPlaceOfItsOwn() throws {
    let child = StatusViewRow(id: "child", tier: .focus, canManage: true, canPrefer: true, followsParent: true)
    let parent = StatusViewRow(id: "parent", tier: .focus, children: [child], canManage: true, canPrefer: true)
    let done = StatusViewRow(
      id: "done", tier: .settled, canManage: true, canPrefer: true, followsParent: true, placeholderParentId: "parent"
    )
    let base = StatusViewLayout(
      pinned: [.init(sectionId: "work", name: "Work")],
      focus: [parent, StatusViewRow(id: "other", tier: .focus, canManage: true, canPrefer: true)],
      settled: [done]
    )
    func held(_ command: StatusViewCommand, on layout: StatusViewLayout, opened: [String] = []) throws -> StatusViewLayout {
      try XCTUnwrap(StatusViewHold(command, base: layout, openedIds: opened)).apply(to: layout)
    }

    // Moving the parent to a section keeps the child under it: the reported bug.
    let sectioned = try held(.move(sessionId: "parent", to: .pinned("work"), beforeId: nil), on: base)
    XCTAssertEqual(sectioned.rows(in: .pinned("work")).map(\.id), ["parent"])
    XCTAssertEqual(sectioned.rows(in: .pinned("work")).first?.children.map(\.id), ["child"])
    XCTAssertEqual(sectioned.index["child"]?.tier, .pinned)
    XCTAssertEqual(sectioned.focus.map(\.id), ["other"])

    let later = try held(.snooze(sessionId: "parent", until: 9_000, includeOpened: false), on: sectioned)
    XCTAssertEqual(later.later.first?.children.map(\.id), ["child"])
    XCTAssertEqual(later.index["child"]?.snoozedUntil, 9_000)

    // A settled parent leaves its open child in Focus.
    let settled = try held(.settle(sessionId: "parent", includeOpened: false), on: sectioned)
    XCTAssertEqual(settled.focus.map(\.id), ["child", "other"])
    XCTAssertEqual(settled.index["child"]?.followsParent, false)

    // A restored settled child returns to its parent, wherever that is.
    let restoring = try XCTUnwrap(StatusViewHold(.moveToFocus(sessionId: "done", includeOpened: false), base: later))
    let restored = restoring.apply(to: later)
    XCTAssertEqual(restored.later.first?.children.map(\.id), ["child", "done"])
    XCTAssertTrue(restoring.released(by: restored))
    XCTAssertFalse(restoring.released(by: later))

    for area in [StatusViewArea.focus, .pinned(nil)] {
      XCTAssertNil(StatusViewPlanning.drop(child, into: area, beforeId: nil))
      XCTAssertNil(StatusViewPlanning.drop(done, into: area, beforeId: nil))
    }
    // Undo of a settled child only takes it out of Settled, even where its parent is in Later or pinned.
    for source in [later, sectioned] {
      let row = try XCTUnwrap(source.index["child"])
      let undo = StatusViewPlanning.undo([row], now: 1_000, pins: ["child": (.pinned("work"), nil)])
      XCTAssertEqual(undo, [.moveToFocus(sessionId: "child", includeOpened: false)])
    }

    let catalog = SessionCatalog(sessions: [
      SessionItem(id: "parent"), SessionItem(id: "child", pinned: true, openedBySessionId: "parent"),
      SessionItem(id: "done", openedBySessionId: "parent"), SessionItem(id: "other"),
    ])
    for grouping in [HomeGrouping.time, .project, .status] {
      let rows = InboxSections.home(catalog, grouping: grouping, layout: base, settledExpanded: true).flatMap(\.rows)
      let row = try XCTUnwrap(rows.first { $0.id == "child" })
      XCTAssertEqual(row.actions.map(\.id), [InboxSections.statusActions.settle])
      XCTAssertTrue(row.leadingActions.isEmpty)
      let restorable = try XCTUnwrap(rows.first { $0.id == "done" })
      XCTAssertEqual(restorable.actions.map(\.id), ["archive", InboxSections.statusActions.focus])
    }
  }

  func testArchiveHoldOptimisticallyUpdatesCatalogAndLayout() {
    let root = SessionItem(id: "root", title: "Root")
    let tab = SessionItem(id: "tab", title: "Tab", parentSessionId: "root")
    let opened = SessionItem(id: "opened", title: "Opened", openedBySessionId: "root")
    let other = SessionItem(id: "other", title: "Other")
    let catalog = SessionCatalog(sessions: [root, tab, opened, other])
    let layout = StatusViewLayout(
      focus: [
        StatusViewRow(
          id: "root",
          tier: .focus,
          children: [
            StatusViewRow(id: "opened", tier: .focus),
            StatusViewRow(id: "nonTargeted", tier: .focus),
          ]
        ),
        StatusViewRow(id: "other", tier: .focus),
      ]
    )

    let hold = ArchiveHold(sessionId: "root", archived: true, catalog: catalog)
    XCTAssertEqual(hold.ids, ["root", "tab", "opened"])
    XCTAssertFalse(hold.released(by: catalog))

    var optimisticCatalog = catalog
    hold.apply(to: &optimisticCatalog)
    XCTAssertEqual(optimisticCatalog.session("root")?.archived, true)
    XCTAssertEqual(optimisticCatalog.session("tab")?.archived, true)
    XCTAssertEqual(optimisticCatalog.session("opened")?.archived, true)
    XCTAssertEqual(optimisticCatalog.session("other")?.archived, false)

    let optimisticLayout = hold.apply(to: layout)
    XCTAssertEqual(optimisticLayout.focus.map(\.id), ["nonTargeted", "other"])
    XCTAssertTrue(hold.released(by: optimisticCatalog))

    let unarchiveHold = ArchiveHold(sessionId: "root", archived: false, catalog: optimisticCatalog)
    var unarchivedCatalog = optimisticCatalog
    unarchiveHold.apply(to: &unarchivedCatalog)
    XCTAssertEqual(unarchivedCatalog.session("root")?.archived, false)
    XCTAssertEqual(unarchivedCatalog.session("tab")?.archived, false)
    XCTAssertEqual(unarchivedCatalog.session("opened")?.archived, false)
  }

  func testInboxControllerAppliesAndRollsBackOptimisticSettleAndArchive() async throws {
    let suffix = UUID().uuidString
    let workspaceId = "ws-opt-\(suffix)"
    let otherWorkspaceId = "ws-other-\(suffix)"
    try WorkspaceModePins.shared.observe(workspaceId, mode: .plaintext)
    try WorkspaceModePins.shared.observe(otherWorkspaceId, mode: .plaintext)

    let changed = Notification.Name("TestInboxOptimistic-\(suffix)")
    let previousGrouping = HomeGrouping.stored
    let previousScope = HomeScope.stored
    let previousArchive = HomeArchive.shown
    HomeGrouping.store(.status)
    HomeScope.store(.mine)
    HomeArchive.set(false)
    defer {
      HomeGrouping.store(previousGrouping)
      HomeScope.store(previousScope)
      HomeArchive.set(previousArchive)
    }

    let s1 = SessionItem(id: "s1", title: "Alpha", status: "idle", userId: "user-1", projectId: "proj-1", lastMessageAt: 1_700_000_200_000)
    let s2 = SessionItem(id: "s2", title: "Beta", status: "idle", userId: "user-1", projectId: "proj-1", lastMessageAt: 1_700_000_100_000)
    let baseLayout = StatusViewLayout(
      focus: [
        StatusViewRow(id: "s1", tier: .focus, activityAt: 1_700_000_200_000, canManage: true, canPrefer: true),
        StatusViewRow(id: "s2", tier: .focus, activityAt: 1_700_000_100_000, canManage: true, canPrefer: true),
      ],
      later: [],
      settled: []
    )
    var state = SessionListState(
      userId: "user-1",
      accountEmail: "tester@example.test",
      workspaceId: workspaceId,
      workspaces: [
        AuthWorkspace(id: workspaceId, name: "Plain", slug: nil, image: nil, contentMode: .plaintext),
        AuthWorkspace(id: otherWorkspaceId, name: "Other", slug: nil, image: nil, contentMode: .plaintext),
      ],
      catalog: SessionCatalog(
        projects: [SessionProject(id: "proj-1", name: "Lody", rootPath: "/tmp/lody")],
        sessions: [s1, s2],
        machineIds: ["m1"],
        statusView: StatusViewLayouts(mine: baseLayout, team: baseLayout, nowMs: 1_700_000_300_000)
      )
    )

    let gate = CommandGateBox()
    let source = SessionSource(
      changes: [changed],
      read: { state },
      write: { _, _, _ in _ = try await gate.wait() },
      statusCommand: { _, _, _ in try await gate.wait() }
    )

    let inbox = InboxController(source: source, searchDebounce: .zero) { _, _, _ in InboxSearchHits() }
    let window = makeWindow(size: CGSize(width: 393, height: 852))
    LodyShell.shared.start(in: window, content: inbox)
    window.layoutIfNeeded()

    let collection = try XCTUnwrap(inbox.list.scrollView as? UICollectionView)
    XCTAssertEqual(collection.numberOfItems(inSection: 0), 2)

    func waitForItems(_ count: Int) async {
      window.layoutIfNeeded()
      if collection.numberOfSections > 0, collection.numberOfItems(inSection: 0) == count { return }
      await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
        var resumed = false
        inbox.onRender = {
          window.layoutIfNeeded()
          if !resumed, collection.numberOfSections > 0, collection.numberOfItems(inSection: 0) == count {
            resumed = true
            inbox.onRender = nil
            done.resume()
          }
        }
      }
    }

    // 1. Trigger Settle via rowAction: row leaves Focus synchronously before statusCommand finishes.
    inbox.list.chats.forwarded?("rowAction", ["id": "s1", "actionId": InboxSections.statusActions.settle])
    window.layoutIfNeeded()
    XCTAssertEqual(collection.numberOfItems(inSection: 0), 1, "Optimistic settle must remove s1 from Focus synchronously")

    await gate.failNext()
    await waitForItems(2)
    XCTAssertEqual(collection.numberOfItems(inSection: 0), 2, "Failed statusCommand must roll back optimistic settle")

    // 2. Trigger Archive via rowAction: row leaves Focus synchronously before write finishes, and rolls back on throw.
    inbox.list.chats.forwarded?("rowAction", ["id": "s1", "actionId": "archive"])
    window.layoutIfNeeded()
    XCTAssertEqual(collection.numberOfItems(inSection: 0), 1, "Optimistic archive must remove s1 from Focus synchronously")

    await gate.failNext()
    await waitForItems(2)
    XCTAssertEqual(collection.numberOfItems(inSection: 0), 2, "Failed archive write must roll back optimistic removal")

    // 3. P1 Bug #1 regression: run() returns write count immediately upon RPC completion without waiting for the 5s safety timer.
    LodyToastOverlay.shared.dismiss()
    let started = ContinuousClock.now
    let settleTask = inbox.holds.run(.settle(sessionId: "s1", includeOpened: false))
    window.layoutIfNeeded()
    XCTAssertEqual(collection.numberOfItems(inSection: 0), 1)
    await gate.waitForWaiter()
    await gate.succeedNext(1)
    let writes = await settleTask.value
    XCTAssertEqual(writes, 1)
    XCTAssertLessThan(ContinuousClock.now - started, .seconds(2), "Status command task must resolve immediately, not wait 5s")

    // 4. Bug #7 regression: switching workspaces cancels holds and suppresses late archive toasts from the old workspace.
    let archiveTask = inbox.holds.archive("s2", archived: true)
    await gate.waitForWaiter()
    state.workspaceId = otherWorkspaceId
    NotificationCenter.default.post(name: changed, object: nil)
    window.layoutIfNeeded()
    LodyToastOverlay.shared.dismiss()
    await gate.failNext()
    await archiveTask.value
    XCTAssertNil(latestToastMessage(), "Late archive failure in old workspace must not show a stale toast in the active workspace")

    // 5. Astra P2 #4 regression: rapid unarchive after optimistic archive (before catalog confirms) sends archive(false).
    state.workspaceId = workspaceId
    NotificationCenter.default.post(name: changed, object: nil)
    window.layoutIfNeeded()
    let quickArchiveTask = inbox.holds.archive("s1", archived: true)
    await gate.waitForWaiter()
    XCTAssertEqual(inbox.holds.archived(of: "s1", in: state.key), true)
    var writtenArchivedValues: [Bool] = []
    let unarchiveDone = expectation(description: "SessionActions dispatches archive(false) using archivedState")
    let standaloneSource = SessionSource(
      changes: [changed],
      read: { state },
      write: { _, _, action in
        if case let .archive(value) = action {
          writtenArchivedValues.append(value)
          unarchiveDone.fulfill()
        }
      },
      statusCommand: { _, _, _ in 1 }
    )
    let standaloneActions = SessionActions(source: standaloneSource)
    standaloneActions.archivedState = { id in inbox.holds.archived(of: id, in: state.key) }
    standaloneActions.perform("archive", row: "s1", from: inbox)
    await fulfillment(of: [unarchiveDone], timeout: 2.0)
    XCTAssertEqual(writtenArchivedValues, [false], "Unarchiving while an optimistic archive hold is active must send archive(false), not invert stale raw false into true")
    await gate.succeedNext(1)
    await quickArchiveTask.value
  }

  func testHomeHoldStorePrunesBeforeApplyAndDetachesSafetyTimeout() async throws {
    let suffix = UUID().uuidString
    let workspaceId = "ws-store-\(suffix)"
    let changed = Notification.Name("TestHoldStore-\(suffix)")
    let s1 = SessionItem(id: "s1", title: "Alpha", pinned: false)
    let child = SessionItem(id: "child", title: "Child", pinned: true, openedBySessionId: "s1")
    let base = StatusViewLayout(
      focus: [StatusViewRow(id: "s1", tier: .focus, children: [StatusViewRow(id: "child", tier: .focus)], canManage: true, canPrefer: true)],
      settled: []
    )
    let state = SessionListState(
      userId: "user-1",
      workspaceId: workspaceId,
      catalog: SessionCatalog(
        sessions: [s1, child],
        statusView: StatusViewLayouts(mine: base, team: base, nowMs: 1_000)
      )
    )
    let gate = CommandGateBox()
    let source = SessionSource(
      changes: [changed],
      read: { state },
      write: { _, _, _ in },
      statusCommand: { _, _, _ in try await gate.wait() }
    )
    let timeoutExpired = expectation(description: "Detached safety timeout fires when read-back never arrives")
    var renderCount = 0
    let store = HomeHoldStore(
      source: source,
      timeout: .milliseconds(30),
      performStatus: { command in try? await source.statusCommand(workspaceId, command, .mine) },
      onChange: {
        renderCount += 1
        if renderCount == 3 { timeoutExpired.fulfill() }
      }
    )

    // Write succeeds immediately even while safety timeout is armed, then detached timer expires when catalog never reads back.
    let task = store.run(.setPinned(sessionId: "s1", pinned: true))
    await gate.waitForWaiter()
    await gate.succeedNext(1)
    let writes = await task.value
    XCTAssertEqual(writes, 1)
    await fulfillment(of: [timeoutExpired], timeout: 2.0)

    // Prune-before-apply: projecting after timeout must prune the failed hold before touching catalog.
    var postTimeoutCatalog = state.catalog
    let projectedAfterTimeout = store.project(
      catalog: &postTimeoutCatalog, publishedLayout: base, workspaceKey: state.key, scope: .mine
    )
    XCTAssertEqual(postTimeoutCatalog.session("s1")?.pinned, false)
    XCTAssertEqual(projectedAfterTimeout?.focus.map(\.id), ["s1"])
    XCTAssertNil(store.pinned(of: "s1", in: state.key, scope: .mine))

    // Settle with includeOpened: true caches pinnedOverride(for:) for opened child too (Bug #3).
    let settleTask = store.run(.settle(sessionId: "s1", includeOpened: true))
    var settledCatalog = state.catalog
    let settledLayout = store.project(
      catalog: &settledCatalog, publishedLayout: base, workspaceKey: state.key, scope: .mine
    )
    XCTAssertEqual(settledLayout?.settled.first?.id, "s1")
    XCTAssertEqual(store.pinned(of: "child", in: state.key, scope: .mine), false)
    await gate.waitForWaiter()
    await gate.succeedNext(1)
    _ = await settleTask.value

    // Astra P2 #3: Undo (`moveToFocus`) on a waiting-permission child already rendered in Focus still sends its write.
    let undoTask = store.run(.moveToFocus(sessionId: "s1", includeOpened: false))
    await gate.waitForWaiter()
    await gate.succeedNext(1)
    let undoWrites = await undoTask.value
    XCTAssertEqual(undoWrites, 1)

    // Astra P2 #2: Unpinning an independently pinned nested child runs even when layout looks non-pinned-root.
    var bothPinnedCatalog = state.catalog
    bothPinnedCatalog.sessions[0].pinned = true
    bothPinnedCatalog.sessions[1].pinned = true
    let nestedPinnedLayout = StatusViewLayout(
      pinned: [
        StatusViewPinnedSection(rows: [
          StatusViewRow(
            id: "s1",
            tier: .focus,
            children: [StatusViewRow(id: "child", tier: .focus, canManage: true, canPrefer: true)],
            canManage: true,
            canPrefer: true
          ),
        ]),
      ]
    )
    var storePinnedState = bothPinnedCatalog
    let nestedState = SessionListState(userId: "user-1", workspaceId: workspaceId, catalog: storePinnedState)
    let nestedSource = SessionSource(
      changes: [changed],
      read: { nestedState },
      write: { _, _, _ in },
      statusCommand: { _, _, _ in try await gate.wait() }
    )
    let nestedStore = HomeHoldStore(
      source: nestedSource,
      performStatus: { command in try? await nestedSource.statusCommand(workspaceId, command, .mine) },
      onChange: {}
    )
    let unpinNestedTask = nestedStore.run(.setPinned(sessionId: "child", pinned: false))
    _ = nestedStore.project(catalog: &storePinnedState, publishedLayout: nestedPinnedLayout, workspaceKey: nestedState.key, scope: .mine)
    XCTAssertEqual(nestedStore.pinned(of: "child", in: nestedState.key, scope: .mine), false)
    await gate.waitForWaiter()
    await gate.succeedNext(1)
    let unpinWrites = await unpinNestedTask.value
    XCTAssertEqual(unpinWrites, 1)
  }

  func testFoldingAFamilyMovesOnlyTheRowsBelowIt() throws {
    let window = makeWindow(size: CGSize(width: 393, height: 852))
    let list = ChatListView(frame: window.bounds)
    window.addSubview(list)
    list.pinsGroupLabels = false
    func row(_ id: String, parent: String = "", children: Int = 0, last: Bool = false) -> LodyListRow {
      var row = LodyListRow()
      row.id = id
      row.title = id
      row.parentId = parent
      row.treeParent = children > 0
      row.childCount = children
      row.lastChild = last
      return row
    }
    let lone = "fold-lone-\(UUID().uuidString)", many = "fold-many-\(UUID().uuidString)"
    UIView.performWithoutAnimation {
      list.setSections([LodyListSection(id: "focus", header: "Focus", headerValue: "4", rows: [
        row(lone, children: 1), row("lone-1", parent: lone, last: true),
        row(many, children: 3), row("many-1", parent: many), row("many-2", parent: many), row("many-3", parent: many, last: true),
        row("below"),
      ])])
      window.layoutIfNeeded()
    }
    func cell(_ id: String) throws -> UICollectionViewCell {
      try XCTUnwrap(list.collection.visibleCells.first { ($0 as? ChatListSessionCell)?.titleLabel.text == id }, id)
    }
    func slide(_ id: String) throws -> CGFloat? {
      (try cell(id).layer.animation(forKey: ChatListFoldMotion.key) as? CABasicAnimation)?.fromValue as? CGFloat
    }

    // A lone child never folds, even where an earlier version stored it as folded.
    let manyTop = try cell(many).frame.minY
    list.toggleOpener(lone)
    XCTAssertEqual(try cell("lone-1").frame.minY, try cell(lone).frame.maxY, accuracy: 0.5)
    XCTAssertEqual(try cell(many).frame.minY, manyTop, accuracy: 0.5)
    XCTAssertNil(try slide(many))
    list.toggleOpener(lone)
    XCTAssertEqual(try cell(many).frame.minY, manyTop, accuracy: 0.5)

    // Several children: the opener stays, and the rows below move by exactly the hidden rows.
    let belowTop = try cell("below").frame.minY
    list.toggleOpener(many)
    let folded = try belowTop - cell("below").frame.minY
    XCTAssertEqual(folded, 80, accuracy: 0.5)
    XCTAssertEqual(try cell(many).frame.minY, manyTop, accuracy: 0.5)
    XCTAssertNil(try slide(many))
    XCTAssertEqual(try XCTUnwrap(slide("below")), folded, accuracy: 0.5)

    // Wait for the fold to land, so the next one starts from rest.
    let landed = expectation(description: "fold landed")
    CATransaction.begin()
    CATransaction.setCompletionBlock { landed.fulfill() }
    list.layer.add({ let wait = CABasicAnimation(keyPath: "opacity"); wait.fromValue = 1; wait.toValue = 1; wait.duration = 0.5; return wait }(), forKey: "wait")
    CATransaction.commit()
    wait(for: [landed], timeout: 10)

    list.toggleOpener(many)
    XCTAssertEqual(try cell("below").frame.minY, belowTop, accuracy: 0.5)
    XCTAssertNil(try slide(many))
    XCTAssertNil(try slide("many-1"))
    for id in ["many-2", "many-3", "below"] {
      XCTAssertEqual(try XCTUnwrap(slide(id), id), -folded, accuracy: 0.5, id)
    }
  }

  func testChatListViewPreservesCellInstancesAcrossHeaderUpdatesAndCrossSectionMoves() throws {
    let window = makeWindow(size: CGSize(width: 393, height: 852))
    let list = ChatListView(frame: window.bounds)
    window.addSubview(list)
    list.pinsGroupLabels = false

    func makeRow(_ id: String, title: String, actions: [LodyListAction] = []) -> LodyListRow {
      var row = LodyListRow()
      row.id = id
      row.title = title
      row.actions = actions
      row.action = true
      row.navigates = true
      return row
    }

    var settleAction = LodyListAction()
    settleAction.id = InboxSections.statusActions.settle
    settleAction.title = "Settle"
    var focusAction = LodyListAction()
    focusAction.id = InboxSections.statusActions.focus
    focusAction.title = "Focus"

    var focusSection = LodyListSection(id: "focus", header: "Focus", headerValue: "2", rows: [
      makeRow("s1", title: "One", actions: [settleAction]),
      makeRow("s2", title: "Two", actions: [settleAction]),
    ])
    focusSection.keepsEmpty = true
    let pinnedSection = LodyListSection(id: "pinned", header: "Pinned", headerValue: "1", rows: [
      makeRow("p1", title: "Pinned One"),
    ])

    UIView.performWithoutAnimation {
      list.setSections([pinnedSection, focusSection])
      window.layoutIfNeeded()
    }

    let cellS1Before = try XCTUnwrap(list.collection.cellForItem(at: IndexPath(item: 0, section: 1)))
    let cellS2Before = try XCTUnwrap(list.collection.cellForItem(at: IndexPath(item: 1, section: 1)))
    let headerFocusBefore = list.collection.supplementaryView(
      forElementKind: UICollectionView.elementKindSectionHeader,
      at: IndexPath(item: 0, section: 1)
    )

    // Choice 2A: same-section swipe action change on s1 reloads (`prepareForReuse` clears cell state),
    // while header-only update preserves s2 and the header view in place.
    cellS1Before.isHighlighted = true
    cellS2Before.isHighlighted = true
    focusSection.headerValue = "99"
    focusSection.rows[0].actions = [focusAction]
    UIView.performWithoutAnimation {
      list.setSections([pinnedSection, focusSection])
      window.layoutIfNeeded()
    }

    let cellS1AfterActionChange = try XCTUnwrap(list.collection.cellForItem(at: IndexPath(item: 0, section: 1)))
    let cellS2AfterHeader = try XCTUnwrap(list.collection.cellForItem(at: IndexPath(item: 1, section: 1)))
    XCTAssertFalse(cellS1AfterActionChange.isHighlighted, "Same-section swipe action change must run reloadItems/prepareForReuse to discard previous swipe state")
    XCTAssertTrue(cellS2Before === cellS2AfterHeader, "Header update must preserve existing cell instance for s2")
    XCTAssertTrue(cellS2AfterHeader.isHighlighted, "Header update must not run prepareForReuse on s2")
    let headerFocusUnwrapped = try XCTUnwrap(headerFocusBefore)
    let headerFocusAfter = try XCTUnwrap(list.collection.supplementaryView(
      forElementKind: UICollectionView.elementKindSectionHeader,
      at: IndexPath(item: 0, section: 1)
    ))
    XCTAssertTrue(headerFocusUnwrapped === headerFocusAfter, "Header count update must reconfigure header in-place without section reload")

    // Moving session `s1` across sections from Focus to Pinned (even with swipe action changes)
    // uses `reconfigureItems` so the cell instance moves cleanly without prepareForReuse,
    // while same-section action change on s2 reloads cleanly in the same snapshot.
    cellS1AfterActionChange.isHighlighted = true
    cellS2AfterHeader.isHighlighted = true
    var pinnedAfterMove = pinnedSection
    pinnedAfterMove.headerValue = "2"
    pinnedAfterMove.rows.append(makeRow("s1", title: "One", actions: [settleAction]))
    var focusAfterMove = focusSection
    focusAfterMove.headerValue = "1"
    focusAfterMove.rows = [makeRow("s2", title: "Two", actions: [focusAction])]

    UIView.performWithoutAnimation {
      list.setSections([pinnedAfterMove, focusAfterMove])
      window.layoutIfNeeded()
    }

    XCTAssertEqual(list.collection.numberOfItems(inSection: 0), 2)
    XCTAssertEqual(list.collection.numberOfItems(inSection: 1), 1)
    let movedCell = try XCTUnwrap(list.collection.cellForItem(at: IndexPath(item: 1, section: 0)))
    let replacedSameSectionCell = try XCTUnwrap(list.collection.cellForItem(at: IndexPath(item: 0, section: 1)))
    XCTAssertTrue(cellS1AfterActionChange === movedCell, "Cross-section move must preserve existing cell instance via reconfigureItems")
    XCTAssertTrue(movedCell.isHighlighted, "Cross-section move must use reconfigureItems without prepareForReuse")
    XCTAssertFalse(replacedSameSectionCell.isHighlighted, "Same-section swipe action change must run reloadItems/prepareForReuse")
  }

  private static func findSessionController(in controller: UIViewController) -> SessionController? {
    if let session = controller as? SessionController { return session }
    for child in controller.children {
      if let found = findSessionController(in: child) { return found }
    }
    return nil
  }

  private static func findTabBarController(in controller: UIViewController) -> UITabBarController? {
    if let tab = controller as? UITabBarController { return tab }
    for child in controller.children {
      if let found = findTabBarController(in: child) { return found }
    }
    return nil
  }

  private static func findInboxController(in controller: UIViewController) -> InboxController? {
    if let inbox = controller as? InboxController { return inbox }
    for child in controller.children {
      if let found = findInboxController(in: child) { return found }
    }
    return nil
  }
}

private actor SearchCallBox {
  private var started = 0
  private var startWaiters: [Int: [CheckedContinuation<Void, Never>]] = [:]
  private var resultContinuations: [Int: CheckedContinuation<InboxSearchHits, Never>] = [:]
  private var prefilledResults: [Int: InboxSearchHits] = [:]

  func next() async -> InboxSearchHits {
    started += 1
    let call = started
    for waiter in startWaiters.removeValue(forKey: call) ?? [] {
      waiter.resume()
    }
    if let ready = prefilledResults.removeValue(forKey: call) {
      return ready
    }
    return await withCheckedContinuation { continuation in
      resultContinuations[call] = continuation
    }
  }

  func waitForStart(call: Int) async {
    if started >= call { return }
    await withCheckedContinuation { continuation in
      startWaiters[call, default: []].append(continuation)
    }
  }

  func complete(call: Int, hits: InboxSearchHits) {
    if let continuation = resultContinuations.removeValue(forKey: call) {
      continuation.resume(returning: hits)
    } else {
      prefilledResults[call] = hits
    }
  }

  func startedCount() -> Int { started }
}

private actor CommandGateBox {
  private struct DummyError: Error {}
  private enum Outcome { case success(Int), failure }
  private var waiters: [CheckedContinuation<Int, Error>] = []
  private var waiterSignals: [CheckedContinuation<Void, Never>] = []
  private var pending: [Outcome] = []

  func wait() async throws -> Int {
    if !pending.isEmpty {
      switch pending.removeFirst() {
      case .success(let value): return value
      case .failure: throw DummyError()
      }
    }
    return try await withCheckedThrowingContinuation { continuation in
      waiters.append(continuation)
      for signal in waiterSignals { signal.resume() }
      waiterSignals.removeAll()
    }
  }

  func waitForWaiter() async {
    if !waiters.isEmpty { return }
    await withCheckedContinuation { continuation in
      waiterSignals.append(continuation)
    }
  }

  func succeedNext(_ value: Int = 1) {
    if !waiters.isEmpty {
      waiters.removeFirst().resume(returning: value)
    } else {
      pending.append(.success(value))
    }
  }

  func failNext() {
    if !waiters.isEmpty {
      waiters.removeFirst().resume(throwing: DummyError())
    } else {
      pending.append(.failure)
    }
  }
}
