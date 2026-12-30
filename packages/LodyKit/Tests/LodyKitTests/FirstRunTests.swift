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
      ("maya@gmail.com", "maya@gmail.com", "My Workspace"),
      ("maya@gmail.com", " ", "My Workspace"),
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
    state.catalog.machineNames = ["asleep": "Home PC", "awake": "Office Mac"]
    XCTAssertNil(FirstRunConnectController.connectedMachineId(state))
    state.presence = SettingsMachinePresence(state: "live", onlineMachineIds: ["elsewhere"])
    XCTAssertNil(FirstRunConnectController.connectedMachineId(state))
    state.presence = SettingsMachinePresence(state: "live", onlineMachineIds: ["elsewhere", "awake"])
    XCTAssertEqual(FirstRunConnectController.connectedMachineId(state), "awake")
  }
}
