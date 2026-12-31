import LodyCore
import XCTest
@testable import LodyKit

@MainActor
final class FirstRunTests: XCTestCase {
  func testWorkspaceNameComesFromTheCompanyThenThePerson() {
    let maya = "Maya Chen"
    for (email, name, expected) in [
      ("maya@acme.dev", maya, "Acme"),
      ("maya@mail.acme.co.uk", maya, "Acme"),
      ("maya@blue-sky.com", maya, "Blue Sky"),
      ("maya@gmail.com", maya, "Maya’s workspace"),
      ("maya@yahoo.co.jp", maya, "Maya’s workspace"),
      ("x7f2@privaterelay.appleid.com", maya, "Maya’s workspace"),
      ("1+maya@users.noreply.github.com", maya, "Maya’s workspace"),
      ("maya@gmail.com", "maya@gmail.com", "Maya’s workspace"),
      ("maya.chen+test@gmail.com", " ", "Maya’s workspace"),
      ("MAYA88@gmail.com", "", "Maya’s workspace"),
      ("j.smith@gmail.com", "", "Smith’s workspace"),
      ("lee@gmail.com", maya, "Maya’s workspace"),
      ("123456@qq.com", "", "My Workspace"),
      ("qwerty@privaterelay.appleid.com", "", "My Workspace"),
      ("1+maya@users.noreply.github.com", "", "My Workspace"),
      ("", "", "My Workspace"),
    ] {
      XCTAssertEqual(WorkspaceNameSuggestion.make(email: email, name: name), expected, email)
    }
  }

  func testSignInHintNamesWhatThePersonUsed() {
    let hint = FirstRunConnectController.signInHint
    XCTAssertEqual(hint("maya@acme.dev", .github), "Sign in there with GitHub as maya@acme.dev")
    XCTAssertEqual(hint("maya@acme.dev", nil), "Sign in there as maya@acme.dev")
    XCTAssertEqual(hint("x7f2@privaterelay.appleid.com", .apple), "Sign in there with Apple")
  }

  func testOnlyARegisteredOnlineComputerCountsAsConnected() {
    var state = SessionListState(userId: "user", workspaceId: "workspace", workspaces: [])
    state.catalog.machineIds = ["asleep", "awake"]
    XCTAssertNil(FirstRunConnectController.connectedMachineId(state))
    state.presence = SettingsMachinePresence(state: "live", onlineMachineIds: ["elsewhere"])
    XCTAssertNil(FirstRunConnectController.connectedMachineId(state))
    state.presence = SettingsMachinePresence(state: "live", onlineMachineIds: ["elsewhere", "awake"])
    XCTAssertEqual(FirstRunConnectController.connectedMachineId(state), "awake")
  }

  func testSignInAndNamingHandOverWithoutShowingChats() {
    UIView.setAnimationsEnabled(false)
    defer { UIView.setAnimationsEnabled(true) }
    // created, conversations found by the first sync, replaced before it, replaced after it
    let cases: [(Bool, [SessionItem], Bool, Bool)] = [
      (true, [], true, true), (false, [], false, true), (false, [SessionItem(id: "sent")], false, false),
    ]
    for (created, sessions, before, after) in cases {
      let workspace = AuthWorkspace(id: "first-run-\(UUID().uuidString)", name: "Maya", slug: nil, image: nil, contentMode: .plaintext)
      _ = try? WorkspaceModePins.shared.observe(workspace.id, mode: .plaintext)
      var state = SessionListState(userId: "user", workspaceId: workspace.id, loading: true, workspaces: [workspace])
      let source = SessionSource(changes: [], read: { state }, write: { _, _, _ in })
      let home = UIViewController()
      let chats = InboxController(source: source)
      let flow = FirstRunConnectFlow(source: source, home: home, chats: chats)
      let spec = ShellPageSpec(title: "", style: "overFullScreen", animation: "slide", dismissible: false, headerShown: false, headerVariant: "transparent")
      let page = LodyPageController(spec: spec, inSheet: true, content: UIViewController())
      let container = UINavigationController(rootViewController: page)
      // The flow holds both weakly.
      withExtendedLifetime((home, chats)) {
        flow.leave(page, created: created)
        XCTAssertEqual(container.viewControllers.first !== page, before)
        state.loading = false
        state.catalog.sessions = sessions
        flow.update()
        XCTAssertEqual(container.viewControllers.first !== page, after)
        // The app shows sign-in again only once it knows the replaced page is gone.
        let nextTurn = expectation(description: "next main-queue turn")
        DispatchQueue.main.async { nextTurn.fulfill() }
        wait(for: [nextTurn], timeout: 5)
        if after { XCTAssertTrue(page.closed) }
      }
    }
  }

  func testAnExistingConversationKeepsTheConnectPageFromOpeningANewSession() {
    for (sessions, expected) in [([], "awake"), ([SessionItem(id: "sent")], nil)] as [([SessionItem], String?)] {
      var state = SessionListState(userId: "user", workspaceId: "workspace", workspaces: [])
      let changed = Notification.Name("FirstRunTests.\(UUID().uuidString)")
      let controller = FirstRunConnectController(source: SessionSource(changes: [changed], read: { state }, write: { _, _, _ in }))
      var results: [String?] = []
      controller.finished = { results.append($0) }
      controller.loadViewIfNeeded()
      controller.viewDidAppear(false)
      XCTAssertTrue(results.isEmpty)
      state.catalog.machineIds = ["awake"]
      state.presence = SettingsMachinePresence(state: "live", onlineMachineIds: ["awake"])
      state.catalog.sessions = sessions
      NotificationCenter.default.post(name: changed, object: nil)
      XCTAssertEqual(results, [expected])
    }
  }
}
