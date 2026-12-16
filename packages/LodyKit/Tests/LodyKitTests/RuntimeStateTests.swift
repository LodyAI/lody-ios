import UIKit
import XCTest
@testable import LodyKit

@MainActor
final class RuntimeStateTests: XCTestCase {
  func testAuthRestoresAndClearsAccountWithCredential() async {
    var state = AuthSession.AuthState.starting
    XCTAssertFalse(state.localReady)
    let account = AuthAccount(user: .init(id: "u", name: "User", email: "", image: nil), workspaces: [])
    state.replace(.init(account: account, credential: "token"))
    XCTAssertTrue(state.busy && state.localReady)
    state = .ready(state.session)
    XCTAssertEqual(state.session?.credential, "token")
    XCTAssertFalse(state.busy)
    state.replace(nil)
    XCTAssertNil(state.session)
    typealias Fence = AuthSession.SessionFence
    let initial = Fence(accountId: "u", credential: "token", generation: 1, attempt: 1)
    XCTAssertNotEqual(initial, Fence(accountId: "u", credential: "token", generation: 2, attempt: 1))
    XCTAssertNotEqual(initial, Fence(accountId: "u", credential: "token", generation: 1, attempt: 2))
  }

  func testSuspensionAndSecurityBlockCannotReportReady() async {
    typealias State = RustRuntimeBackend.RustBackendState
    let active = State.active(.retryOffline)
    XCTAssertTrue(active.ready)
    XCTAssertTrue(State.verified(.current).attached)
    XCTAssertFalse(State.verified(.current).ready)
    for state in [State.stopped, .lockedForPairing, .securityBlocked, .suspended(active)] {
      XCTAssertFalse(state.attached)
      XCTAssertNil(state.ledger)
    }
  }

  func testTodayEvictionRetainsMovingPageAndPreservesDateState() async {
    var slot = TodayStore.TodayDateSlot()
    slot.page = .init(workspaceId: "w", userId: "u", date: "2026-12-16", visible: [], isEmpty: true,
                      canUndo: false, canRedo: false, syncState: .offline, revision: 1)
    slot.registered = true
    slot.saveState = .writeFailed(code: "failed")
    slot.moving = true
    slot.evictPage()
    XCTAssertNotNil(slot.page)
    slot.moving = false
    slot.evictPage()
    XCTAssertNil(slot.page)
    XCTAssertTrue(slot.registered)
    XCTAssertEqual(slot.saveState, .writeFailed(code: "failed"))
  }

  private final class TaskManager: BackgroundTaskManaging {
    var events: [String] = []
    var expire: (@Sendable () -> Void)?
    func beginBackgroundTask(withName name: String?, expirationHandler handler: (@Sendable () -> Void)?) -> UIBackgroundTaskIdentifier {
      expire = handler
      return UIBackgroundTaskIdentifier(rawValue: 1)
    }
    func endBackgroundTask(_ identifier: UIBackgroundTaskIdentifier) { events.append("end") }
  }

  func testExpiredDrainFinishesOnceAndIgnoresStaleExpiration() async {
    let manager = TaskManager()
    let lifecycle = RuntimeLifecycleCoordinator(
      backgroundTaskManager: manager, hasInFlightSends: { true }, onBeforeSuspend: {},
      performSuspend: { timeout in
        XCTAssertEqual(timeout, 500)
        manager.events.append("suspend")
      }, performResume: { manager.events.append("resume") }, performTrimMemory: {})
    lifecycle.handleDidEnterBackground()
    let expire = manager.expire
    expire?()
    lifecycle.handleForegroundSignal()
    lifecycle.handleDidEnterBackground()
    expire?()
    XCTAssertEqual(lifecycle.currentState, .draining)
    lifecycle.handleForegroundSignal()
    XCTAssertEqual(manager.events, ["suspend", "end", "resume", "end"])
  }
}
