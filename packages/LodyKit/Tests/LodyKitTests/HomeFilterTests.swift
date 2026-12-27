import Foundation
import XCTest
import UIKit
import LodyCore
@testable import LodyKit

@MainActor
final class HomeFilterTests: XCTestCase {
  private var suiteName = ""
  private var defaults: UserDefaults!

  override func setUp() {
    super.setUp()
    suiteName = "HomeFilterTests.\(UUID().uuidString)"
    defaults = UserDefaults(suiteName: suiteName)!
  }

  override func tearDown() {
    defaults.removePersistentDomain(forName: suiteName)
    defaults = nil
    super.tearDown()
  }

  func testInboxRevisionDoesNotHidePendingChangesOrWorkspaceSwitches() {
    var state = SessionListState(userId: "u", workspaceId: "a", catalogRevision: 1)
    func input() -> InboxController.RenderInput { .init(state, filter: HomeChatFilter()) }
    let original = input()
    state.connected.toggle()
    state.catalogRevision = 2
    state.listContentRevision = 1
    XCTAssertEqual(input(), original)
    state.listContentRevision = 2
    let changed = input()
    XCTAssertNotEqual(changed, original)
    XCTAssertTrue(changed.canCoalesce(with: original))

    state.pendingSessionIds = ["pending"]
    state.catalog.sessions = [SessionItem(id: "pending", title: "Local", pending: true)]
    let pending = input()
    XCTAssertNil(state.listKey)
    state.catalog.sessions[0].title = "Edited"
    XCTAssertNotEqual(input(), pending)
    XCTAssertFalse(input().canCoalesce(with: changed))
    state.pendingSessionIds = []
    state.catalog.sessions = []
    state.workspaceId = "b"
    XCTAssertNotEqual(input(), changed)
    XCTAssertFalse(input().canCoalesce(with: changed))
  }

  func testHomeFormatsLayoutTimeAndFallsBackForMissingTimestamps() throws {
    let now = 1_800_000_000_000.0
    let catalog = SessionCatalog(sessions: [
      SessionItem(id: "a", lastMessageAt: now - 300_000),
      SessionItem(id: "b", lastMessageAt: now - 600_000)
    ])
    let layout = StatusViewLayout(focus: [
      StatusViewRow(id: "a", tier: .focus, activityAt: now - 60_000),
      StatusViewRow(id: "b", tier: .focus)
    ])
    let rows = InboxSections.home(catalog, grouping: .status, layout: layout, now: now).flatMap(\.rows)
    for (id, stamp) in [("a", now - 60_000), ("b", now - 600_000)] {
      let row = try XCTUnwrap(rows.first { $0.id == id })
      let expected = LodyRelativeTime.rowLabels(stamp, now: now)
      XCTAssertEqual(row.value, expected.0)
      XCTAssertEqual(row.accessibilityValue, expected.1)
    }
  }

  func testInboxPausesPaintingUntilActive() {
    let changed = Notification.Name("HomeRender-\(UUID().uuidString)")
    @MainActor final class Fixture {
      var state = SessionListState(userId: "u", workspaceId: "w", catalog: SessionCatalog(
        sessions: [SessionItem(id: "s", title: "One", userId: "u", lastMessageAt: 100)]
      ))
    }
    let fixture = Fixture()
    let source = SessionSource(changes: [changed], read: { fixture.state }, write: { _, _, _ in })
    let controller = InboxController(source: source)
    controller.loadViewIfNeeded()
    let center = NotificationCenter.default
    center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    var paints = 0
    controller.onRender = { paints += 1 }
    center.post(name: UIApplication.willResignActiveNotification, object: nil)
    fixture.state.catalog.sessions[0].title = "Two"
    center.post(name: changed, object: nil)
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    fixture.state.catalog.sessions[0].title = "Three"
    controller.render()
    center.post(name: changed, object: nil)
    XCTAssertEqual(paints, 0)
    center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    XCTAssertEqual(paints, 1)
  }

  func testIndexUsesCurrentRowsAndInvalidatesOnPendingAndArchive() {
    var item = SessionItem(id: "one", title: "A", userId: "u", lastMessageAt: 100, machineId: "m")
    item.pullRequests = [SessionPullRequest(repository: "a/b", number: 12, status: "open")]
    let tab = SessionItem(id: "tab", title: "T", parentSessionId: "one", machineId: "m")
    var catalog = SessionCatalog(sessions: [item, tab])
    let plain = catalog
    catalog.prepareIndex()
    XCTAssertEqual(plain, catalog)
    let projected = catalog.viewed(["one": 101])
    let input = InboxSections.HomeInput(projected, layout: nil, filter: HomeChatFilter())
    XCTAssertEqual(input.sessions["one"]?.lastViewedMessageAt, 101)
    XCTAssertEqual(input.tabs.map(\.id), ["tab"])
    XCTAssertEqual(projected.preparedIndex.value?.linked, [0])
    XCTAssertEqual(HomeFilterCounts(projected, archived: false).machines, ["m": 1])
    XCTAssertTrue(InboxSections.markAllReadPlan(input, owner: nil).isEmpty)
    item.title = "B"
    XCTAssertTrue(SessionIndex.sameMembership(item, plain.sessions[0]))
    item.pullRequests = []
    XCTAssertFalse(SessionIndex.sameMembership(item, plain.sessions[0]))
    catalog.sessions[0].archived = true
    XCTAssertNil(catalog.preparedIndex.value)
    XCTAssertTrue(HomeFilterCounts(catalog, archived: false).owners.isEmpty)
    catalog.prepareIndex()
    catalog.sessions.append(SessionItem(id: "new", title: "N", pending: true))
    XCTAssertTrue(InboxSections.HomeInput(catalog, layout: nil, filter: HomeChatFilter()).hasPending)
  }

  func testMachineCandidatesOrderOnlineFirstAndOmitZeroSessionOffline() {
    let catalog = SessionCatalog(
      sessions: [
        SessionItem(id: "s1", title: "Alpha", machineId: "m-online-b"),
        SessionItem(id: "s2", title: "Beta", machineId: "m-offline-with-session"),
        // Internal Tab on an otherwise 0-session offline machine must NOT keep that machine in candidates.
        SessionItem(id: "tab-1", title: "Tab", parentSessionId: "s1", machineId: "m-offline-tab-only"),
        // Archived session does not count for open mode.
        SessionItem(id: "arch-1", title: "Archived", archived: true, machineId: "m-offline-archived-only"),
      ],
      machineIds: [
        "m-online-b",
        "m-online-a",
        "m-offline-with-session",
        "m-offline-zero",
        "m-offline-tab-only",
        "m-offline-archived-only",
      ],
      machineNames: [
        "m-online-b": "Zeta Studio",
        "m-online-a": "Alpha MacBook",
        "m-offline-with-session": "Home mini",
        "m-offline-zero": "Old iMac",
        "m-offline-tab-only": "Tab Box",
        "m-offline-archived-only": "Archive Box",
      ],
      machineOs: [
        "m-online-b": "darwin",
        "m-online-a": "darwin",
        "m-offline-with-session": "darwin",
      ]
    )
    let presence = SettingsMachinePresence(
      state: "live",
      onlineMachineIds: ["m-online-b", "m-online-a"]
    )

    let openCandidates = HomeMachineCandidate.list(from: catalog, presence: presence, archived: false)
    XCTAssertEqual(openCandidates.map(\.id), ["m-online-a", "m-online-b", "m-offline-with-session"])
    XCTAssertEqual(openCandidates.map(\.online), [true, true, false])
    XCTAssertEqual(openCandidates.map(\.sessionCount), [0, 1, 1])

    let archivedCandidates = HomeMachineCandidate.list(from: catalog, presence: presence, archived: true)
    XCTAssertEqual(archivedCandidates.map(\.id), ["m-online-a", "m-online-b", "m-offline-archived-only"])

    // Unknown presence keeps machines sorted alphabetically without claiming online/offline state.
    let unknownCandidates = HomeMachineCandidate.list(from: catalog, presence: .unknown, archived: false)
    XCTAssertTrue(unknownCandidates.allSatisfy { $0.online == nil })
    XCTAssertEqual(unknownCandidates.count, 6)
  }

  func testPerWorkspacePersistenceAndAutoPrune() {
    let wsA = "u1:ws-a"
    let wsB = "u1:ws-b"

    HomeFilterStore.setMachineIds(["m1", "m2", "m-removed"], for: wsA, defaults: defaults, notify: false)
    HomeFilterStore.setMachineIds(["m9"], for: wsB, defaults: defaults, notify: false)

    XCTAssertEqual(HomeFilterStore.machineIds(for: wsA, defaults: defaults), ["m1", "m2", "m-removed"])
    XCTAssertEqual(HomeFilterStore.machineIds(for: wsB, defaults: defaults), ["m9"])

    let twoCandidates = [
      HomeMachineCandidate(id: "m1", name: "Mac Studio", os: "darwin", online: true, sessionCount: 3),
      HomeMachineCandidate(id: "m2", name: "Linux Dev", os: "linux", online: true, sessionCount: 2),
    ]

    // While loading / presence not live (`canPrune: false`), keep persisted ids intact.
    let unpruned = HomeFilterStore.pruneMachines(for: wsA, candidates: twoCandidates, canPrune: false, defaults: defaults)
    XCTAssertEqual(unpruned, ["m1", "m2", "m-removed"])

    // Once loaded + live (`canPrune: true`), auto-prune removed machines without touching workspace B.
    let pruned = HomeFilterStore.pruneMachines(for: wsA, candidates: twoCandidates, canPrune: true, defaults: defaults)
    XCTAssertEqual(pruned, ["m1", "m2"])
    XCTAssertEqual(HomeFilterStore.machineIds(for: wsA, defaults: defaults), ["m1", "m2"])
    XCTAssertEqual(HomeFilterStore.machineIds(for: wsB, defaults: defaults), ["m9"])

    // When workspace drops to <= 1 candidate machine, auto-prune clears selection so user is never trapped.
    let singleCandidate = [twoCandidates[0]]
    let cleared = HomeFilterStore.pruneMachines(for: wsA, candidates: singleCandidate, canPrune: true, defaults: defaults)
    XCTAssertTrue(cleared.isEmpty)
    XCTAssertTrue(HomeFilterStore.machineIds(for: wsA, defaults: defaults).isEmpty)
  }

  func testOrthogonalFilteringAcrossStatusTimeProjectAndPinnedHiddenCount() {
    let now = 1_700_000_000_000.0
    let catalog = SessionCatalog(
      projects: [
        SessionProject(id: "p-ios", name: "lody-ios"),
        SessionProject(id: "p-core", name: "lody-core"),
      ],
      sessions: [
        // Pinned: pin-keep matches (m1, alice); pin-hide filtered out (m2, bob).
        SessionItem(id: "pin-keep", title: "Pinned Match", pinned: true, userId: "alice", projectId: "p-ios", lastMessageAt: now - 1_000, machineId: "m1"),
        SessionItem(id: "pin-hide", title: "Pinned Other", pinned: true, userId: "bob", projectId: "p-ios", lastMessageAt: now - 2_000, machineId: "m2"),
        // Focus family 1: parent matches (m1, alice); child-same matches; child-other-machine filtered out.
        SessionItem(id: "f-parent", title: "Parent Match", userId: "alice", projectId: "p-core", lastMessageAt: now - 3_000, machineId: "m1"),
        SessionItem(id: "f-child-match", title: "Child Match", userId: "alice", projectId: "p-core", openedBySessionId: "f-parent", lastMessageAt: now - 4_000, machineId: "m1"),
        SessionItem(id: "f-child-other", title: "Child Other Machine", userId: "alice", projectId: "p-core", openedBySessionId: "f-parent", lastMessageAt: now - 5_000, machineId: "m2"),
        // Focus family 2: parent filtered out (m2, bob); child matches (m1, alice) -> promoted standalone!
        SessionItem(id: "f-hidden-parent", title: "Hidden Parent", userId: "bob", projectId: "p-ios", lastMessageAt: now - 6_000, machineId: "m2"),
        SessionItem(id: "f-promoted-child", title: "Promoted Child", userId: "alice", projectId: "p-ios", openedBySessionId: "f-hidden-parent", lastMessageAt: now - 7_000, machineId: "m1"),
        // Settled
        SessionItem(id: "settled-keep", title: "Settled Match", userId: "alice", projectId: "p-ios", lastMessageAt: now - 8_000, machineId: "m1"),
        SessionItem(id: "settled-hide", title: "Settled Other", userId: "bob", projectId: "p-ios", lastMessageAt: now - 9_000, machineId: "m2"),
      ],
      machineIds: ["m1", "m2"],
      machineNames: ["m1": "Mac Studio", "m2": "MacBook"]
    )

    let layout = StatusViewLayout(
      pinned: [
        StatusViewPinnedSection(
          sectionId: nil,
          name: nil,
          rows: [
            StatusViewRow(id: "pin-keep", tier: .pinned, activityAt: now - 1_000),
            StatusViewRow(id: "pin-hide", tier: .pinned, activityAt: now - 2_000),
          ],
          hiddenCount: 1 // Existing scope hidden count should accumulate with filter hidden count (= 2).
        ),
      ],
      focus: [
        StatusViewRow(
          id: "f-parent",
          tier: .focus,
          children: [
            StatusViewRow(id: "f-child-match", tier: .focus, activityAt: now - 4_000),
            StatusViewRow(id: "f-child-other", tier: .focus, activityAt: now - 5_000),
          ],
          activityAt: now - 3_000
        ),
        StatusViewRow(
          id: "f-hidden-parent",
          tier: .focus,
          children: [
            StatusViewRow(id: "f-promoted-child", tier: .focus, activityAt: now - 7_000),
          ],
          activityAt: now - 6_000
        ),
      ],
      later: [],
      settled: [
        StatusViewRow(id: "settled-keep", tier: .settled, activityAt: now - 8_000),
        StatusViewRow(id: "settled-hide", tier: .settled, activityAt: now - 9_000),
      ]
    )

    let filter = HomeChatFilter(machineIds: ["m1"], ownerIds: ["alice"])

    // 1. Status view
    let statusSections = InboxSections.home(catalog, grouping: .status, layout: layout, now: now, filter: filter)
    let pinnedSection = statusSections.first { $0.id == InboxSections.pinnedId }
    XCTAssertEqual(pinnedSection?.rows.map(\.id), ["pin-keep", InboxSections.hiddenRowPrefix + InboxSections.pinnedId])
    XCTAssertTrue(pinnedSection?.rows.last?.title.contains("2") == true)

    let focusSection = statusSections.first { $0.id == InboxSections.focusId }
    XCTAssertEqual(focusSection?.rows.map(\.id), ["f-parent", "f-child-match", "f-promoted-child"])
    // f-promoted-child must render as a standalone row (empty parentId) because its parent was filtered out.
    XCTAssertEqual(focusSection?.rows.first(where: { $0.id == "f-promoted-child" })?.parentId, "")
    XCTAssertEqual(focusSection?.rows.first(where: { $0.id == "f-child-match" })?.parentId, "f-parent")

    let settledSection = statusSections.first { $0.id == InboxSections.settledId }
    XCTAssertEqual(settledSection?.rows.map(\.id), ["settled-keep"])

    // 2. Time view
    let timeSections = InboxSections.home(catalog, grouping: .time, layout: layout, now: now, filter: filter)
    let todayRows = timeSections.first { $0.id == "today" }?.rows ?? []
    XCTAssertEqual(todayRows.map(\.id), ["f-parent", "f-child-match", "f-promoted-child"])
    XCTAssertEqual(todayRows.first(where: { $0.id == "f-promoted-child" })?.parentId, "")

    // 3. Project view
    let projectSections = InboxSections.home(catalog, grouping: .project, layout: layout, now: now, filter: filter)
    let coreRows = projectSections.first { $0.id == "group:p-core" }?.rows ?? []
    let iosRows = projectSections.first { $0.id == "group:p-ios" }?.rows ?? []
    XCTAssertEqual(coreRows.map(\.id), ["f-parent", "f-child-match"])
    XCTAssertEqual(iosRows.map(\.id), ["f-promoted-child"])
  }

  func testInternalTabAttentionSurvivesMachineAndOwnerFilters() {
    let now = 1_700_000_000_000.0
    let parent = SessionItem(
      id: "conv-1",
      title: "Main conversation",
      status: "idle",
      userId: "alice",
      projectId: "p1",
      lastMessageAt: now - 5_000,
      lastReadAt: now - 5_000,
      machineId: "m1"
    )
    // Internal Tab on the same machine has waiting status and a different/missing userId;
    // its attention must still propagate to `conv-1` under active filters.
    let tab = SessionItem(
      id: "tab-1",
      title: "Worker Tab",
      status: "waiting",
      userId: "bob",
      projectId: "p1",
      parentSessionId: "conv-1",
      lastMessageAt: now - 1_000,
      machineId: "m1"
    )
    let catalog = SessionCatalog(
      projects: [SessionProject(id: "p1", name: "Repo")],
      sessions: [parent, tab],
      machineIds: ["m1", "m2"]
    )
    let filter = HomeChatFilter(machineIds: ["m1"], ownerIds: ["alice"])
    let sections = InboxSections.home(catalog, grouping: .time, now: now, filter: filter)
    let rows = sections.flatMap(\.rows)
    XCTAssertEqual(rows.map(\.id), ["conv-1"])
    XCTAssertEqual(rows.first?.imageTint, "warning")
  }

  func testOwnerCandidatesCurrentUserFirstAndArchivedFiltering() {
    let now = 1_700_000_000_000.0
    let catalog = SessionCatalog(
      sessions: [
        SessionItem(id: "s1", title: "Mine", userId: "u-me", lastMessageAt: now, machineId: "m1"),
        SessionItem(id: "s2", title: "Alice", userId: "u-alice", lastMessageAt: now, machineId: "m2"),
        SessionItem(id: "a1", title: "Archived m1", archived: true, userId: "u-alice", lastMessageAt: now, machineId: "m1"),
        SessionItem(id: "a2", title: "Archived m2", archived: true, userId: "u-bob", lastMessageAt: now, machineId: "m2"),
      ],
      machineIds: ["m1", "m2"]
    )
    let members: [String: WorkspaceMember] = [
      "u-me": WorkspaceMember(id: "u-me", name: "Zixuan", image: nil),
      "u-alice": WorkspaceMember(id: "u-alice", name: "Alice Chen", image: nil),
      "u-bob": WorkspaceMember(id: "u-bob", name: "Bob Lee", image: nil),
    ]

    let candidates = HomeOwnerCandidate.list(from: catalog, members: members, currentUserId: "u-me", archived: false)
    XCTAssertEqual(candidates.map(\.id), ["u-me", "u-alice", "u-bob"])
    XCTAssertEqual(candidates.first?.isMe, true)
    XCTAssertEqual(candidates.map(\.sessionCount), [1, 1, 0])

    let archivedFiltered = InboxSections.archived(
      catalog,
      now: now,
      filter: HomeChatFilter(machineIds: ["m1"], ownerIds: ["u-alice"])
    )
    XCTAssertEqual(archivedFiltered.flatMap(\.rows).map(\.id), ["a1"])
  }

  func testHomeScopeDefaultsToTeamPerWorkspaceAndShowsTeammateTaskInNewWorkspace() {
    let wsA = "u-me:ws-a"
    let wsB = "u-me:ws-b"

    // Default for any unseen workspace is .team.
    XCTAssertEqual(HomeScope.stored(for: wsA, defaults: defaults), .team)
    XCTAssertEqual(HomeScope.stored(for: wsB, defaults: defaults), .team)

    // Choosing .mine in workspace A does not leak into newly joined workspace B.
    HomeScope.store(.mine, for: wsA, defaults: defaults)
    XCTAssertEqual(HomeScope.stored(for: wsA, defaults: defaults), .mine)
    XCTAssertEqual(HomeScope.stored(for: wsB, defaults: defaults), .team)

    // In workspace B, a teammate's first task is visible by default (distinct mine vs team layouts).
    let now = 1_700_000_000_000.0
    let teammateTask = SessionItem(id: "s-team", title: "Teammate Task", userId: "u-alice", lastMessageAt: now, machineId: "m1")
    let mineLayout = StatusViewLayout(focus: [], later: [], settled: [])
    let teamLayout = StatusViewLayout(
      focus: [StatusViewRow(id: "s-team", tier: .focus, activityAt: now)],
      later: [],
      settled: []
    )
    let catalog = SessionCatalog(
      sessions: [teammateTask],
      machineIds: ["m1"],
      statusView: StatusViewLayouts(mine: mineLayout, team: teamLayout, nowMs: now)
    )

    let scopeB = HomeScope.stored(for: wsB, defaults: defaults)
    let ownerB = scopeB == .mine ? "u-me" : nil
    let layoutB = catalog.statusView?.layout(team: scopeB == .team, readOnly: false)
    let sectionsB = InboxSections.home(catalog, grouping: .status, owner: ownerB, layout: layoutB, now: now)
    XCTAssertEqual(sectionsB.flatMap(\.rows).map(\.id), ["s-team"])

    // Returning to workspace A keeps its explicit .mine choice.
    let scopeA = HomeScope.stored(for: wsA, defaults: defaults)
    let ownerA = scopeA == .mine ? "u-me" : nil
    let layoutA = catalog.statusView?.layout(team: scopeA == .team, readOnly: false)
    let sectionsA = InboxSections.home(catalog, grouping: .status, owner: ownerA, layout: layoutA, now: now)
    XCTAssertTrue(sectionsA.flatMap(\.rows).isEmpty)
  }

  func testLaterExtractedBeforeSettledWokenSortingAndProjectFilter() throws {
    let now = 1_800_000_000_000.0
    let catalog = SessionCatalog(
      projects: [SessionProject(id: "p1", name: "Alpha"), SessionProject(id: "p2", name: "Beta")],
      sessions: [
        SessionItem(id: "newer", title: "Newer", projectId: "p1", lastMessageAt: now - 120_000, lastReadAt: now),
        SessionItem(id: "woken", title: "Woken", projectId: "p1", lastMessageAt: now - 600_000, lastReadAt: now - 600_000),
        SessionItem(id: "snoozed", title: "Snoozed", projectId: "p1", lastMessageAt: now - 60_000, snoozedUntil: now + 3_600_000),
        SessionItem(id: "snoozed-child", title: "Child", projectId: "p1", openedBySessionId: "snoozed", lastMessageAt: now - 60_000),
        SessionItem(id: "other-proj", title: "Other", projectId: "p2", lastMessageAt: now - 30_000),
        SessionItem(id: "done", title: "Done", projectId: "p1", lastMessageAt: now - 900_000),
      ]
    )
    let layout = StatusViewLayout(
      pinned: [StatusViewPinnedSection(sectionId: "empty-sec", name: "Empty", rows: [])],
      focus: [
        StatusViewRow(id: "newer", tier: .focus, activityAt: now - 120_000),
        StatusViewRow(id: "woken", tier: .focus, activityAt: now - 600_000, unread: false, woken: true),
        StatusViewRow(id: "other-proj", tier: .focus, activityAt: now - 30_000),
      ],
      later: [
        StatusViewRow(
          id: "snoozed",
          tier: .later,
          children: [StatusViewRow(id: "snoozed-child", tier: .later, snoozedUntil: now + 3_600_000, followsParent: true)],
          activityAt: now - 60_000,
          snoozedUntil: now + 3_600_000
        ),
      ],
      settled: [StatusViewRow(id: "done", tier: .settled, activityAt: now - 900_000)]
    )

    for grouping in [HomeGrouping.time, .project] {
      let sections = InboxSections.home(catalog, grouping: grouping, layout: layout, now: now, clockOffset: 10_000)
      XCTAssertEqual(sections.suffix(2).map(\.id), [InboxSections.laterId, InboxSections.settledId])
      let laterRows = try XCTUnwrap(sections.first { $0.id == InboxSections.laterId }?.rows)
      XCTAssertEqual(laterRows.map(\.id), ["snoozed", "snoozed-child"])
      XCTAssertEqual(laterRows.first?.valueSymbol, "clock")
      XCTAssertNotEqual(laterRows.last?.valueSymbol, "clock")
      // Woken snooze keeps its real activity order, stays read, and carries the amber alarm mark.
      let p1Rows = sections.dropLast(2).flatMap(\.rows).filter { $0.id == "woken" || $0.id == "newer" }
      XCTAssertEqual(p1Rows.map(\.id), ["newer", "woken"])
      XCTAssertFalse(p1Rows.last?.unread == true)
      XCTAssertEqual(p1Rows.last?.valueSymbol, "alarm")
      XCTAssertEqual(p1Rows.last?.valueSymbolTint, "warning")
    }

    let indexed = Dictionary(catalog.sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    let scopedLayout = layout.filtered(projectId: "p1", sessions: indexed)
    XCTAssertTrue(scopedLayout.pinned.isEmpty)
    XCTAssertEqual(scopedLayout.focus.map(\.id), ["newer", "woken"])
    XCTAssertEqual(scopedLayout.later.map(\.id), ["snoozed"])
  }

  func testPreviewCapsAndSettledPlaceholdersAndSectionMenus() throws {
    let now = 1_760_000_000_000.0
    var sessions: [SessionItem] = []
    var pinRows: [StatusViewRow] = []
    for i in 0..<7 {
      let id = "pin-\(i)"
      sessions.append(SessionItem(id: id, title: "Pin \(i)", projectId: "p1", pinned: true, lastMessageAt: now - Double(i) * 1_000))
      pinRows.append(StatusViewRow(id: id, tier: .pinned, activityAt: now - Double(i) * 1_000))
    }
    sessions.append(SessionItem(id: "live-parent", title: "Live Parent", projectId: "p1", lastMessageAt: now))
    sessions.append(SessionItem(id: "done-1", title: "Done 1", projectId: "p1", openedBySessionId: "live-parent", settledAt: now - 40 * 86_400_000))
    sessions.append(SessionItem(id: "done-2", title: "Done 2", projectId: "p1", openedBySessionId: "live-parent", settledAt: now - 2 * 86_400_000))
    let catalog = SessionCatalog(projects: [ProjectSummary(id: "p1", name: "Alpha")], sessions: sessions)
    let layout = StatusViewLayout(
      pinned: [StatusViewPinGroup(sectionId: nil, name: nil, rows: pinRows, hiddenCount: 0)],
      focus: [StatusViewRow(id: "live-parent", tier: .focus, activityAt: now)],
      later: [],
      settled: [
        StatusViewRow(id: "done-1", tier: .settled, activityAt: now - 40 * 86_400_000, placeholderParentId: "live-parent"),
        StatusViewRow(id: "done-2", tier: .settled, activityAt: now - 2 * 86_400_000, placeholderParentId: "live-parent"),
      ]
    )

    let capped = InboxSections.home(catalog, grouping: .status, layout: layout, now: now)
    let pinnedSection = try XCTUnwrap(capped.first { $0.id == InboxSections.pinnedId })
    XCTAssertEqual(pinnedSection.rows.filter { !$0.id.hasPrefix("view:") }.count, InboxSections.previewLimit)
    XCTAssertEqual(pinnedSection.firstHiddenRootId, "pin-5")
    XCTAssertTrue(pinnedSection.rows.contains { $0.id == InboxSections.moreRowPrefix + InboxSections.pinnedId })

    let expanded = InboxSections.home(
      catalog, grouping: .status, layout: layout,
      revealedBySection: [InboxSections.pinnedId: InboxSections.previewLimit], now: now
    )
    let expandedPin = try XCTUnwrap(expanded.first { $0.id == InboxSections.pinnedId })
    XCTAssertEqual(expandedPin.rows.filter { !$0.id.hasPrefix("view:") }.count, 7)
    XCTAssertTrue(expandedPin.rows.contains { $0.id == InboxSections.lessRowPrefix + InboxSections.pinnedId })

    let settled = try XCTUnwrap(capped.first { $0.id == InboxSections.settledId })
    XCTAssertEqual(settled.headerValue, "2")
    XCTAssertEqual(settled.rows.map(\.id), ["placeholder:live-parent", "done-1", "done-2"])
    XCTAssertEqual(settled.rows.first?.placeholderTargetId, "live-parent")

    let readOnly = InboxSections.readOnly(capped)
    let roPinned = try XCTUnwrap(readOnly.first { $0.id == InboxSections.pinnedId })
    XCTAssertEqual(roPinned.headerMenu.map(\.id), [InboxSections.moreSectionActions.markRead])

    // Decision 1: batch archive skips settled parent whose lifecycle reaches an unsettled child.
    let unsafeParent = SessionItem(id: "sp", title: "Settled parent", settledAt: now - 40 * 86_400_000)
    let activeKid = SessionItem(id: "ak", title: "Active kid", openedBySessionId: "sp")
    let leafSettled = SessionItem(id: "ls", title: "Leaf settled", settledAt: now - 40 * 86_400_000)
    let safeTargets = InboxSections.safeBatchArchiveTargets(
      candidates: ["sp", "ls"],
      sessions: [unsafeParent, activeKid, leafSettled]
    )
    XCTAssertEqual(safeTargets, ["ls"])
  }
}
