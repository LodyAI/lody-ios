import Foundation
import LodyCore
import XCTest
@testable import LodyKit

@MainActor
final class SessionAutomationTests: XCTestCase {
  func testSessionItemDecodesAutoDeliveryAndClassifiesStalledAsAttention() throws {
    let json = """
    {
      "id": "s-1",
      "title": "Fix CI",
      "status": "idle",
      "archived": false,
      "isTabClosed": false,
      "pinned": false,
      "projectId": "github:LodyAI/Lody",
      "createdAt": "2026-12-01T00:00:00Z",
      "autoDelivery": {
        "state": "stalled",
        "reason": "request_blocked",
        "blockReason": "permission_denied",
        "prUrl": "https://github.com/LodyAI/Lody/pull/99",
        "prIndex": 1,
        "prTotal": 2,
        "updatedAt": 1700000000000
      }
    }
    """
    let item = try JSONDecoder().decode(SessionItem.self, from: Data(json.utf8))
    XCTAssertEqual(item.autoDelivery?.state, "stalled")
    XCTAssertEqual(item.autoDelivery?.reason, "request_blocked")
    XCTAssertEqual(item.autoDelivery?.blockReason, "permission_denied")
    XCTAssertEqual(item.autoDelivery?.prIndex, 1)
    XCTAssertEqual(item.autoDelivery?.prTotal, 2)
    XCTAssertEqual(SessionState(item), .attention)

    var running = item
    running.status = "running"
    XCTAssertEqual(SessionState(running), .live)

    var closedTab = item
    closedTab.isTabClosed = true
    XCTAssertEqual(SessionState(closedTab), .idle)

    var archived = item
    archived.archived = true
    XCTAssertEqual(SessionState(archived), .archived)
  }

  func testDescribeWaitCoversActiveBlockedFailedAndHiddenPhases() {
    let nowMs: Double = 1_700_000_000_000

    let waiting = RuntimeContract.AutomationWait(
      id: "w-1",
      sessionId: "s-1",
      reason: "Wait for CI",
      state: "waiting",
      nextCheckAt: nowMs + 45_000
    )
    let waitingDesc = SessionAutomationPresentation.describeWait(waiting, nowMs: nowMs, statusUnavailable: false)
    XCTAssertEqual(waitingDesc?.tone, .calm)
    XCTAssertEqual(waitingDesc?.title, "Wait for CI")
    XCTAssertEqual(waitingDesc?.canCancel, true)
    XCTAssertNotNil(waitingDesc?.timeText)

    let stopped = RuntimeContract.AutomationWait(
      id: "w-2",
      sessionId: "s-1",
      reason: "Deploy ready",
      state: "matched",
      nextCheckAt: nowMs,
      continuation: .init(state: "blocked", reason: "target_stopped")
    )
    let stoppedDesc = SessionAutomationPresentation.describeWait(stopped, nowMs: nowMs, statusUnavailable: false)
    XCTAssertEqual(stoppedDesc?.tone, .attention)
    XCTAssertEqual(stoppedDesc?.detailKey, "session.automation.continuation.detail.blockedStopped")
    XCTAssertEqual(stoppedDesc?.canCancel, true)

    let settled = RuntimeContract.AutomationWait(
      id: "w-3",
      sessionId: "s-1",
      reason: "Done",
      state: "matched",
      nextCheckAt: nowMs,
      continuation: .init(state: "settled")
    )
    XCTAssertNil(SessionAutomationPresentation.describeWait(settled, nowMs: nowMs, statusUnavailable: false))

    let expired = RuntimeContract.AutomationWait(
      id: "w-4",
      sessionId: "s-1",
      reason: "Old",
      state: "expired",
      nextCheckAt: nowMs
    )
    XCTAssertNil(SessionAutomationPresentation.describeWait(expired, nowMs: nowMs, statusUnavailable: false))
  }

  func testAutoDeliveryShortPrLabelAndNoteTone() {
    XCTAssertEqual(
      SessionAutomationPresentation.shortPrLabel("https://github.com/LodyAI/Lody/pull/42"),
      "LodyAI/Lody#42"
    )
    XCTAssertEqual(
      SessionAutomationPresentation.shortPrLabel("https://gitlab.com/org/repo/-/merge_requests/7"),
      "org/repo!7"
    )

    let fixing = SessionAutoDelivery(state: "fix", attempt: 2, prIndex: 1, prTotal: 3, updatedAt: 100)
    let note = SessionAutomationPresentation.autoDeliveryNote(fixing)
    XCTAssertEqual(note.tone, .active)
    XCTAssertTrue(note.title.contains("(1/3)"))

    let stalled = SessionAutoDelivery(state: "stalled", reason: "ci_limit", updatedAt: 100)
    let stalledNote = SessionAutomationPresentation.autoDeliveryNote(stalled)
    XCTAssertEqual(stalledNote.tone, .attention)
  }

  func testStoreLoadsWaitsAndSettingsAndCancelsWait() async {
    var cancelledIds: [String] = []
    let wait = RuntimeContract.AutomationWait(
      id: "w-1",
      sessionId: "s-1",
      reason: "Wait for checks",
      state: "waiting",
      nextCheckAt: Date().timeIntervalSince1970 * 1000 + 60_000
    )
    let service = SessionAutomationService { params in
      switch params.command {
      case .list:
        let active = cancelledIds.contains("w-1") ? [] : [wait]
        return .init(ok: true, waits: active)
      case .settings:
        return .init(ok: true, settings: .init(recoverCapacity: true, archiveAfterMerge: false, compactWhenIdleEnabled: false, autoDeliverEnabled: false))
      case .configure(let cfg):
        return .init(ok: true, settings: cfg.settings)
      case .cancel(let req):
        cancelledIds.append(req.id)
        return .init(ok: true)
      }
    }

    let store = SessionAutomationStore(service: service)
    let loaded = expectation(description: "loaded waits and settings")
    store.onChange = {
      if store.waits.count == 1 && store.settings?.recoverCapacity == true {
        store.onChange = nil
        loaded.fulfill()
      }
    }
    let target = SessionAutomationStore.Target(workspaceId: "ws-1", machineId: "m-1", sessionId: "s-1", userId: "u-1")
    store.update(target: target, visible: true, autoDelivery: nil)
    await fulfillment(of: [loaded], timeout: 2.0)

    let ok = await store.cancelWait(id: "w-1")
    XCTAssertTrue(ok)
    XCTAssertEqual(cancelledIds, ["w-1"])
    store.stop()
  }

  func testStoppedNudgeAndInfoBarAutoDeliverRanking() async {
    let nowMs: Double = 1_700_000_000_000
    let stoppedAuto = SessionAutoDelivery(state: "stalled", reason: "stopped", updatedAt: nowMs)
    let autoNote = SessionAutomationPresentation.autoDeliveryNote(stoppedAuto)
    XCTAssertTrue(autoNote.isStoppedNudge)

    let stoppedWait = RuntimeContract.AutomationWait(
      id: "w-stop",
      sessionId: "s-1",
      reason: "Resume review",
      state: "matched",
      nextCheckAt: nowMs,
      continuation: .init(state: "blocked", reason: "target_stopped")
    )
    let notes = SessionAutomationPresentation.notes(autoDelivery: nil, waits: [stoppedWait], statusUnavailable: false, nowMs: nowMs)
    XCTAssertEqual(notes.first?.isStoppedNudge, true)

    let session = SessionItem(
      id: "s-1",
      title: "Fix CI",
      status: "idle",
      pullRequests: [.init(repository: "LodyAI/Lody", number: 31, status: "open", ci: "f", merge: "c")]
    )
    let bar = SessionInfoBar(session: session, repository: "LodyAI/Lody", busy: false, canAutoDeliver: true)
    XCTAssertEqual(bar.actions, [.fixCi, .merge, .autoDeliver])

    let barWithoutAuto = SessionInfoBar(session: session, repository: "LodyAI/Lody", busy: false, canAutoDeliver: false)
    XCTAssertEqual(barWithoutAuto.actions, [.fixCi, .merge])

    var resumed: [(String, String)] = []
    let service = SessionAutomationService(
      call: { _ in .init(ok: true, waits: []) },
      resumeCollaboration: { ws, sid in resumed.append((ws, sid)) }
    )
    let store = SessionAutomationStore(service: service)
    store.update(target: .init(workspaceId: "ws-1", machineId: "m-1", sessionId: "s-1", userId: "u-1"), visible: true, autoDelivery: nil)
    let ok = await store.resumeCollaboration()
    XCTAssertTrue(ok)
    XCTAssertEqual(resumed.count, 1)
    XCTAssertEqual(resumed.first?.0, "ws-1")
    XCTAssertEqual(resumed.first?.1, "s-1")
    store.stop()
  }
}
