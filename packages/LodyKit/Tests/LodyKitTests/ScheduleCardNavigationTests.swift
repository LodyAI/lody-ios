import LodyCore
import UIKit
import XCTest
@testable import LodyKit

@MainActor
final class ScheduleCardNavigationTests: XCTestCase {
  private static let changeNotification = Notification.Name("ScheduleCardNavigationTests.Change")

  override func tearDown() {
    LodyToastOverlay.shared.dismiss()
    UIView.performWithoutAnimation {
      LodyShell.shared.presenter?.presentingViewController?.dismiss(animated: false)
    }
    super.tearDown()
  }

  private func makeItem(
    id: String = "sched-1",
    title: String = "Daily review",
    owner: Bool = true,
    scheduledMessage: Bool = false,
    lastSessionId: String? = nil
  ) -> ScheduleItem {
    ScheduleItem(
      scheduleId: id,
      title: title,
      ownerId: owner ? "u-1" : "u-2",
      isOwner: owner,
      machineId: "m-1",
      machineName: "Studio",
      machineSupported: true,
      agentConfigId: "agent-1",
      agentName: "Agent",
      agentType: "claude",
      enabled: true,
      scheduledMessage: scheduledMessage,
      rule: .init(kind: .daily, hour: 9, minute: 0, timeZone: "Asia/Shanghai"),
      destination: .newSession,
      destinationSessionId: nil,
      state: .init(group: .running, kind: .runsAt, at: 1_800_000_000_000),
      lastRunAt: lastSessionId == nil ? nil : 1_799_990_000_000,
      lastSessionId: lastSessionId,
      createdAt: 1,
      updatedAt: 2
    )
  }

  private func makeSession(
    id: String,
    title: String = "Chat",
    archived: Bool = false,
    parentSessionId: String? = nil,
    childSessionPlacement: String? = nil
  ) throws -> SessionItem {
    var payload: [String: Any] = [
      "id": id,
      "machineId": "m-1",
      "title": title,
      "status": "idle",
      "projectId": "p-1",
      "createdAt": "2026-12-01T00:00:00.000Z",
      "archived": archived,
    ]
    if let parentSessionId { payload["parentSessionId"] = parentSessionId }
    if let childSessionPlacement { payload["childSessionPlacement"] = childSessionPlacement }
    let data = try JSONSerialization.data(withJSONObject: payload)
    return try JSONDecoder().decode(SessionItem.self, from: data)
  }

  private func makeOptions() -> CreationOptions {
    CreationOptions(
      availability: "live",
      sessionId: "opts-1",
      agents: [
        CreationAgent(id: "agent-1", name: "Agent", machineId: "m-1", machineName: "Studio", cliType: "acp", agentType: "claude"),
      ],
      capabilities: []
    )
  }

  private func waitUntil(timeout: TimeInterval = 3, condition: @escaping @MainActor () -> Bool) {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition(), Date() < deadline {
      RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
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

  func testScopedScheduleCacheInvalidatesOnWorkspaceAndAccountChange() {
    var current = SessionListState(userId: "u-1", workspaceId: "ws-a")
    let source = SessionSource(changes: [Self.changeNotification], read: { current }, write: { _, _, _ in })

    let cache = ScheduleCache(scopedTo: source, key: current.key)
    XCTAssertTrue(cache.valid)

    // Same workspace refresh keeps the cache valid.
    NotificationCenter.default.post(name: Self.changeNotification, object: nil)
    XCTAssertTrue(cache.valid)

    // Switching workspace invalidates the cache permanently.
    current = SessionListState(userId: "u-1", workspaceId: "ws-b")
    NotificationCenter.default.post(name: Self.changeNotification, object: nil)
    XCTAssertFalse(cache.valid)

    // Returning to the old workspace does not re-enable an invalidated cache.
    current = SessionListState(userId: "u-1", workspaceId: "ws-a")
    NotificationCenter.default.post(name: Self.changeNotification, object: nil)
    XCTAssertFalse(cache.valid)

    // Empty or mismatched scope keys start invalid.
    XCTAssertFalse(ScheduleCache(scopedTo: source, key: "").valid)
    XCTAssertFalse(ScheduleCache(scopedTo: source, key: "u-2:ws-a").valid)
  }

  func testProposalScheduleChatTargetAllowsArchivedAndRejectsSidePanelOrMissing() throws {
    let active = try makeSession(id: "active-root", archived: false)
    let archived = try makeSession(id: "archived-root", archived: true)
    let archivedTab = try makeSession(id: "archived-tab", archived: true, parentSessionId: "archived-root")
    let sidePanel = try makeSession(id: "side-panel", childSessionPlacement: "side-panel")
    let sidePanelTab = try makeSession(id: "side-panel-tab", parentSessionId: "side-panel")
    let orphanTab = try makeSession(id: "orphan-tab", parentSessionId: "missing-root")
    let catalog = SessionCatalog(sessions: [active, archived, archivedTab, sidePanel, sidePanelTab, orphanTab])

    XCTAssertEqual(SessionController.proposalScheduleChatTarget("active-root", in: catalog), "active-root")
    XCTAssertEqual(SessionController.proposalScheduleChatTarget("archived-root", in: catalog), "archived-root")
    XCTAssertEqual(SessionController.proposalScheduleChatTarget("archived-tab", in: catalog), "archived-tab")
    XCTAssertNil(SessionController.proposalScheduleChatTarget("missing", in: catalog))
    XCTAssertNil(SessionController.proposalScheduleChatTarget("side-panel", in: catalog))
    XCTAssertNil(SessionController.proposalScheduleChatTarget("side-panel-tab", in: catalog))
    XCTAssertNil(SessionController.proposalScheduleChatTarget("orphan-tab", in: catalog))
  }

  func testEditorLoadedByIdHidesSaveWhileLoadingAndSyncsTitleForReopen() throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
    let root = UIViewController()
    LodyShell.shared.start(in: window, content: root)
    window.layoutIfNeeded()

    let item = makeItem(id: "sched-1", title: "Daily review")
    var listContinuation: CheckedContinuation<RuntimeContract.SchedulesResult, Error>?
    let service = ScheduleService(
      list: { _ in
        try await withCheckedThrowingContinuation { listContinuation = $0 }
      },
      detail: { _, _ in
        RuntimeContract.ScheduleDetail(item: item, prompt: "Review PRs", modelId: nil, modeId: nil, project: nil)
      },
      command: { params in .init(scheduleId: params.scheduleId) },
      sessionLiveStatus: { _, sessionId, _ in .init(sessionId: sessionId, state: .idle, source: .rpc) },
      options: { _ in self.makeOptions() }
    )

    let editor = ScheduleEditorController(
      workspaceId: "ws-1", scheduleId: "sched-1", catalog: SessionCatalog(), service: service
    )
    let page = try XCTUnwrap(LodyShell.shared.pushRootNative(editor, title: "Schedules"))
    window.layoutIfNeeded()

    // While the item lookup is still in flight, Save must not appear in the navigation bar.
    waitUntil { listContinuation != nil }
    XCTAssertTrue(page.navigationItem.rightBarButtonItems?.isEmpty ?? true)

    listContinuation?.resume(returning: RuntimeContract.SchedulesResult(
      items: [item], deviceTimeZone: "UTC", machineTimeZones: ["m-1": "Asia/Shanghai"], ownedMachineIds: ["m-1"]
    ))
    waitUntil { page.title == "Daily review" && !(page.navigationItem.rightBarButtonItems?.isEmpty ?? true) }

    XCTAssertEqual(editor.title, "Daily review")
    XCTAssertEqual(page.title, "Daily review")
    XCTAssertEqual(page.navigationItem.title, "Daily review")
    XCTAssertEqual(page.navigationItem.rightBarButtonItems?.count, 1)

    // Reopening the editor after a failed close-and-write preserves the schedule title.
    UIView.performWithoutAnimation {
      LodyShell.shared.reopen(editor, from: page)
      window.layoutIfNeeded()
    }
    waitUntil { window.rootViewController?.presentedViewController is UINavigationController }
    let presentedNav = window.rootViewController?.presentedViewController as? UINavigationController
    XCTAssertEqual(presentedNav?.viewControllers.first?.title, "Daily review")
  }

  func testEditorLoadedByIdHidesSaveWhenUnavailableOrReadOnly() throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
    let root = UIViewController()
    LodyShell.shared.start(in: window, content: root)
    window.layoutIfNeeded()

    let unavailableService = ScheduleService(
      list: { _ in .init(items: [], deviceTimeZone: "UTC", machineTimeZones: [:], ownedMachineIds: []) },
      detail: { _, _ in throw DataRuntime.failure("command_failed", "schedule_not_found") },
      command: { params in .init(scheduleId: params.scheduleId) },
      sessionLiveStatus: { _, sessionId, _ in .init(sessionId: sessionId, state: .idle, source: .rpc) },
      options: { _ in self.makeOptions() }
    )
    let unavailableEditor = ScheduleEditorController(
      workspaceId: "ws-1", scheduleId: "deleted-id", catalog: SessionCatalog(), service: unavailableService
    )
    let unavailablePage = try XCTUnwrap(LodyShell.shared.pushRootNative(unavailableEditor, title: "Schedules"))
    window.layoutIfNeeded()
    waitUntil { self.findView("schedule-retry", in: unavailableEditor.view) != nil }
    XCTAssertTrue(unavailablePage.navigationItem.rightBarButtonItems?.isEmpty ?? true)

    let readOnlyItem = makeItem(id: "sched-ro", title: "Teammate task", owner: false)
    let readOnlyService = ScheduleService(
      list: { _ in .init(items: [readOnlyItem], deviceTimeZone: "UTC", machineTimeZones: ["m-1": "UTC"], ownedMachineIds: []) },
      detail: { _, _ in RuntimeContract.ScheduleDetail(item: readOnlyItem, prompt: "Check", modelId: nil, modeId: nil, project: nil) },
      command: { params in .init(scheduleId: params.scheduleId) },
      sessionLiveStatus: { _, sessionId, _ in .init(sessionId: sessionId, state: .idle, source: .rpc) },
      options: { _ in self.makeOptions() }
    )
    let readOnlyEditor = ScheduleEditorController(
      workspaceId: "ws-1", scheduleId: "sched-ro", catalog: SessionCatalog(), service: readOnlyService
    )
    let readOnlyPage = try XCTUnwrap(LodyShell.shared.pushRootNative(readOnlyEditor, title: "Schedules"))
    window.layoutIfNeeded()
    waitUntil { readOnlyPage.title == "Teammate task" }
    XCTAssertTrue(readOnlyPage.navigationItem.rightBarButtonItems?.isEmpty ?? true)
  }

  func testCloseAndWriteRespectsCanReopenWhenWorkspaceChangesMidFlight() {
    var current = SessionListState(userId: "u-1", workspaceId: "ws-a")
    let source = SessionSource(changes: [Self.changeNotification], read: { current }, write: { _, _, _ in })
    let cache = ScheduleCache(scopedTo: source, key: current.key)

    let form = LodyFormController()
    form.loadViewIfNeeded()
    var writeContinuation: CheckedContinuation<Void, Error>?
    var closed = false

    form.closeAndWrite(
      close: { closed = true },
      canReopen: { [cache] in cache.valid },
      failure: { $0.localizedDescription },
      write: {
        try await withCheckedThrowingContinuation { writeContinuation = $0 }
      }
    )

    XCTAssertTrue(closed)
    XCTAssertTrue(form.writing)
    waitUntil { writeContinuation != nil }

    // Switching workspace invalidates the scoped cache before the write fails.
    current = SessionListState(userId: "u-1", workspaceId: "ws-b")
    NotificationCenter.default.post(name: Self.changeNotification, object: nil)
    XCTAssertFalse(cache.valid)

    writeContinuation?.resume(throwing: DataRuntime.failure("command_failed", "workspace_changed"))
    waitUntil { !form.writing }
    XCTAssertFalse(form.writing)
  }

  func testOpenProposalSchedulePushesDirectlyDeduplicatesAndClosesOnSameArchivedChat() throws {
    let workspaceId = "schedule-card-\(UUID().uuidString)"
    try WorkspaceModePins.shared.observe(workspaceId, mode: .plaintext)
    let archivedSession = try makeSession(id: "sess-archived", title: "Archived thread", archived: true)
    let workspace = AuthWorkspace(id: workspaceId, name: "Plain", slug: "plain", image: nil, contentMode: .plaintext)
    let state = SessionListState(
      userId: "u-1",
      accountEmail: "u@lody.ai",
      workspaceId: workspaceId,
      loading: false,
      connected: true,
      workspaces: [workspace],
      catalog: SessionCatalog(sessions: [archivedSession])
    )
    let source = SessionSource(changes: [Self.changeNotification], read: { state }, write: { _, _, _ in })
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
    let home = HomeController(source: source)
    if #available(iOS 17.0, *) {
      home.traitOverrides.horizontalSizeClass = .compact
    }
    LodyShell.shared.start(in: window, content: home)
    window.layoutIfNeeded()

    UIView.performWithoutAnimation {
      home.openSession(archivedSession.id)
      window.layoutIfNeeded()
    }
    let sessionVC = try XCTUnwrap(allControllers(from: home).compactMap { $0 as? SessionController }.first)
    let item = makeItem(id: "sched-1", title: "Daily review", lastSessionId: archivedSession.id)
    let service = ScheduleService(
      list: { _ in .init(items: [item], deviceTimeZone: "UTC", machineTimeZones: ["m-1": "UTC"], ownedMachineIds: ["m-1"]) },
      detail: { _, _ in RuntimeContract.ScheduleDetail(item: item, prompt: "Review", modelId: nil, modeId: nil, project: nil) },
      command: { params in .init(scheduleId: params.scheduleId) },
      sessionLiveStatus: { _, sessionId, _ in .init(sessionId: sessionId, state: .idle, source: .rpc) },
      options: { _ in self.makeOptions() }
    )

    UIView.performWithoutAnimation {
      sessionVC.openProposalSchedule("sched-1", service: service)
      sessionVC.openProposalSchedule("sched-1", service: service)
      window.layoutIfNeeded()
    }

    let editors = allControllers(from: home).compactMap { $0 as? ScheduleEditorController }
    XCTAssertEqual(editors.count, 1, "Rapid duplicate Open taps should push only one editor")
    XCTAssertTrue(allControllers(from: home).compactMap { $0 as? SchedulesController }.isEmpty, "Must not push a duplicate SchedulesController")
    let editor = try XCTUnwrap(editors.first)

    waitUntil { editor.title == "Daily review" }

    // Tapping Last chat for the originating archived session closes the editor and returns to the chat.
    UIView.performWithoutAnimation {
      editor.openChat?(item)
      window.layoutIfNeeded()
    }
    waitUntil { self.allControllers(from: home).compactMap { $0 as? ScheduleEditorController }.isEmpty }
    XCTAssertNotNil(sessionVC.navigationController, "Originating archived chat should remain active")
  }
}
