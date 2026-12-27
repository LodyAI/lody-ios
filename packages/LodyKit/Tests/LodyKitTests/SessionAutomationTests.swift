import Foundation
import LodyCore
import XCTest
@testable import LodyKit

@MainActor
final class SessionAutomationTests: XCTestCase {
  func testSessionItemDecodesAutoDeliveryStatesAndAttentionPrecedence() throws {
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
    XCTAssertEqual(item.autoDelivery?.state, .stalled)
    XCTAssertEqual(item.autoDelivery?.isStalled, true)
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

    // Unknown forward-compatible state decodes without throwing and does not trigger attention.
    let unknownJSON = json.replacingOccurrences(of: "\"stalled\"", with: "\"future_state\"")
    let future = try JSONDecoder().decode(SessionItem.self, from: Data(unknownJSON.utf8))
    XCTAssertEqual(future.autoDelivery?.state, .unknown("future_state"))
    XCTAssertEqual(SessionState(future), .idle)
  }

  func testDescribeWaitStateMachineFiltersTerminalAndGatesStoppedNudge() {
    let nowMs: Double = 1_700_000_000_000

    let stopped = RuntimeContract.AutomationWait(
      id: "w-stop",
      sessionId: "s-1",
      reason: "Deploy ready",
      state: "matched",
      nextCheckAt: nowMs,
      continuation: .init(state: "blocked", reason: "target_stopped")
    )
    let stoppedDesc = SessionAutomationPresentation.describeWait(stopped, nowMs: nowMs, statusUnavailable: false)
    XCTAssertEqual(stoppedDesc?.tone, .attention)
    XCTAssertEqual(stoppedDesc?.detailKey, "session.automation.continuation.detail.blockedStopped")
    XCTAssertEqual(stoppedDesc?.isStoppedNudge, true)
    XCTAssertEqual(stoppedDesc?.canCancel, true)

    // When list status is stale/unavailable, suppress the actionable stopped nudge.
    let staleStopped = SessionAutomationPresentation.describeWait(stopped, nowMs: nowMs, statusUnavailable: true)
    XCTAssertEqual(staleStopped?.isStoppedNudge, false)

    // Running continuations cannot be cancelled.
    let running = RuntimeContract.AutomationWait(
      id: "w-run",
      sessionId: "s-1",
      reason: "Applying fix",
      state: "matched",
      nextCheckAt: nowMs,
      continuation: .init(state: "running")
    )
    let runningDesc = SessionAutomationPresentation.describeWait(running, nowMs: nowMs, statusUnavailable: false)
    XCTAssertEqual(runningDesc?.tone, .active)
    XCTAssertEqual(runningDesc?.canCancel, false)

    // Terminal states are hidden from the transcript.
    let settled = RuntimeContract.AutomationWait(
      id: "w-settled",
      sessionId: "s-1",
      reason: "Done",
      state: "matched",
      nextCheckAt: nowMs,
      continuation: .init(state: "settled")
    )
    let superseded = RuntimeContract.AutomationWait(
      id: "w-sup",
      sessionId: "s-1",
      reason: "Superseded",
      state: "matched",
      nextCheckAt: nowMs,
      continuation: .init(state: "superseded")
    )
    let expired = RuntimeContract.AutomationWait(
      id: "w-exp",
      sessionId: "s-1",
      reason: "Old",
      state: "expired",
      nextCheckAt: nowMs
    )
    XCTAssertNil(SessionAutomationPresentation.describeWait(settled, nowMs: nowMs, statusUnavailable: false))
    XCTAssertNil(SessionAutomationPresentation.describeWait(superseded, nowMs: nowMs, statusUnavailable: false))
    XCTAssertNil(SessionAutomationPresentation.describeWait(expired, nowMs: nowMs, statusUnavailable: false))
  }

  func testStoreResumesPollingAfterBackgroundStopAndFencesTargetSwitches() async {
    let targetA = SessionAutomationStore.Target(workspaceId: "ws-1", machineId: "m-1", sessionId: "s-a", userId: "u-1")
    let targetB = SessionAutomationStore.Target(workspaceId: "ws-1", machineId: "m-1", sessionId: "s-b", userId: "u-1")
    var listCalls: [String] = []
    var cancelContinuation: CheckedContinuation<RuntimeContract.SessionAutomationResult, Error>?
    var sleepDelays: [Double] = []
    var toasts: [String] = []

    let waitA = RuntimeContract.AutomationWait(
      id: "w-a",
      sessionId: "s-a",
      reason: "CI",
      state: "waiting",
      nextCheckAt: 1_700_000_045_000
    )

    let cancelEntered = expectation(description: "cancel entered")
    var pollScheduled: XCTestExpectation?

    let service = SessionAutomationService(
      call: { params in
        switch params.command {
        case .list:
          listCalls.append(params.sessionId)
          return .init(ok: true, waits: params.sessionId == "s-a" ? [waitA] : [])
        case .settings:
          return .init(ok: true, settings: .init(recoverCapacity: true, archiveAfterMerge: false, compactWhenIdleEnabled: false, autoDeliverEnabled: false))
        case .cancel:
          return try await withCheckedThrowingContinuation { cont in
            cancelContinuation = cont
            cancelEntered.fulfill()
          }
        case .configure:
          return .init(ok: false, error: "failed")
        }
      },
      resumeCollaboration: { _, _ in }
    )

    let store = SessionAutomationStore(
      service: service,
      nowMs: { 1_700_000_000_000 },
      sleepSeconds: { delay in
        sleepDelays.append(delay)
        if delay == 47, let pending = pollScheduled {
          pollScheduled = nil
          pending.fulfill()
        }
        try await Task.sleep(for: .seconds(600))
      },
      showErrorToast: { toasts.append($0) }
    )

    // 1. Foreground load -> background stop() clears visible -> foreground update re-fetches.
    let firstLoad = expectation(description: "initial load")
    let firstPoll = expectation(description: "first poll scheduled")
    pollScheduled = firstPoll
    store.onChange = {
      if store.waits.count == 1 && store.settings?.recoverCapacity == true {
        store.onChange = nil
        firstLoad.fulfill()
      }
    }
    store.update(target: targetA, visible: true, autoDelivery: nil)
    await fulfillment(of: [firstLoad, firstPoll], timeout: 5.0)
    XCTAssertEqual(listCalls, ["s-a"])
    XCTAssertTrue(sleepDelays.contains(47))

    store.stop()
    XCTAssertFalse(store.visible)

    let resumedLoad = expectation(description: "re-fetch after stop")
    store.onChange = {
      if listCalls.count == 2 {
        store.onChange = nil
        resumedLoad.fulfill()
      }
    }
    store.update(target: targetA, visible: true, autoDelivery: nil)
    await fulfillment(of: [resumedLoad], timeout: 5.0)
    XCTAssertEqual(listCalls, ["s-a", "s-a"])

    // 2. Switching target mid-mutation resets busy immediately; the late failure is reported without
    // touching the new session.
    let mutationTask = Task { await store.cancelWait(id: "w-a") }
    await fulfillment(of: [cancelEntered], timeout: 5.0)
    XCTAssertTrue(store.busy)

    store.update(target: targetB, visible: true, autoDelivery: nil)
    XCTAssertFalse(store.busy)
    XCTAssertTrue(store.waits.isEmpty)

    cancelContinuation?.resume(returning: .init(ok: false, error: "late_failure"))
    let oldOutcome = await mutationTask.value
    XCTAssertFalse(oldOutcome)
    XCTAssertFalse(store.busy)
    XCTAssertFalse(store.listError)
    XCTAssertEqual(toasts, ["session.automation.continuation.cancelUnknown"])
    toasts.removeAll()

    // 3. Failed mutation surfaces error toast and marks settingsUnavailable without replaying.
    let failedConfigure = await store.configure(.init(recoverCapacity: false))
    XCTAssertFalse(failedConfigure)
    XCTAssertTrue(store.settingsUnavailable)
    XCTAssertEqual(toasts, ["session.automation.continuation.settingsUnknown"])
    store.stop()
  }

  func testConfigureShowsTheChoiceAtOnceAndRestoresTheConfirmedOneOnFailure() async {
    let targetA = SessionAutomationStore.Target(workspaceId: "ws-1", machineId: "m-1", sessionId: "s-a", userId: "u-1")
    let targetB = SessionAutomationStore.Target(workspaceId: "ws-1", machineId: "m-1", sessionId: "s-b", userId: "u-1")
    var replies: [CheckedContinuation<RuntimeContract.SessionAutomationResult, Error>] = []
    var configured: [String] = []
    var toasts: [String] = []
    var entered = expectation(description: "first configure sent")
    let store = SessionAutomationStore(
      service: SessionAutomationService(
        call: { params in
          switch params.command {
          case .configure:
            configured.append(params.sessionId)
            return try await withCheckedThrowingContinuation { cont in
              replies.append(cont)
              entered.fulfill()
            }
          case .settings: return .init(ok: true, settings: .init(recoverCapacity: false, autoDeliverEnabled: false))
          default: return .init(ok: true, waits: [])
          }
        },
        resumeCollaboration: { _, _ in }
      ),
      sleepSeconds: { _ in try await Task.sleep(for: .seconds(600)) },
      showErrorToast: { toasts.append($0) }
    )
    let loaded = expectation(description: "settings loaded")
    store.onChange = {
      guard store.settings != nil else { return }
      store.onChange = nil
      loaded.fulfill()
    }
    store.update(target: targetA, visible: true, autoDelivery: nil)
    await fulfillment(of: [loaded], timeout: 5.0)

    let failing = Task { await store.setAutoDeliver(SessionAutomationPresentation.defaultAutoDeliverOptions) }
    await fulfillment(of: [entered], timeout: 5.0)
    XCTAssertEqual(store.settings?.autoDeliverEnabled, true, "shown before the computer answers")
    replies.removeFirst().resume(returning: .init(ok: false, error: "offline"))
    let failed = await failing.value
    XCTAssertFalse(failed)
    XCTAssertEqual(store.settings?.autoDeliverEnabled, false)
    XCTAssertEqual(toasts, ["session.automation.continuation.settingsUnknown"])

    // A second choice queued behind the first still reaches its own session after a switch.
    entered = expectation(description: "second configure sent")
    let first = Task { await store.configure(.init(recoverCapacity: true)) }
    await fulfillment(of: [entered], timeout: 5.0)
    let queued = Task { await store.configure(.init(archiveAfterMerge: true)) }
    while store.settings?.archiveAfterMerge != true { await Task.yield() }
    entered = expectation(description: "queued configure sent")
    store.update(target: targetB, visible: true, autoDelivery: nil)
    replies.removeFirst().resume(returning: .init(ok: true, settings: .init(recoverCapacity: true)))
    await fulfillment(of: [entered], timeout: 5.0)
    replies.removeFirst().resume(returning: .init(ok: true, settings: .init(recoverCapacity: true)))
    _ = await first.value
    _ = await queued.value
    XCTAssertEqual(configured, ["s-a", "s-a", "s-a"])
    XCTAssertNotEqual(store.settings?.recoverCapacity, true, "the other session keeps its own settings")
    store.stop()
  }

  func testInfoBarAutoDeliverRanking() {
    let session = SessionItem(
      id: "s-1",
      title: "Fix CI",
      status: "idle",
      pullRequests: [.init(repository: "LodyAI/Lody", number: 31, status: "open", ci: "f", merge: "c")]
    )
    XCTAssertEqual(
      SessionInfoBar(session: session, repository: "LodyAI/Lody", busy: false, canAutoDeliver: true).actions,
      [.fixCi, .merge, .autoDeliver]
    )
    XCTAssertEqual(
      SessionInfoBar(session: session, repository: "LodyAI/Lody", busy: false, canAutoDeliver: false).actions,
      [.fixCi, .merge]
    )
  }

  /// GitHub merge queue (catalog `merge == "q"`): Queued only while open, merged/closed win, and
  /// the bar never offers Merge for a PR that GitHub will merge on its own.
  func testMergeQueuedPullRequestDisplaysQueuedAndHidesMerge() throws {
    let json = """
    {
      "id": "s-1", "title": "Ship", "status": "idle", "archived": false, "isTabClosed": false,
      "pinned": false, "projectId": "github:LodyAI/Lody", "createdAt": "2026-12-01T00:00:00Z",
      "pullRequests": [
        { "repository": "LodyAI/Lody", "number": 30, "status": "merged", "merge": "q" },
        { "repository": "LodyAI/Lody", "number": 31, "status": "open", "ci": "s", "merge": "q" }
      ]
    }
    """
    let session = try JSONDecoder().decode(SessionItem.self, from: Data(json.utf8))
    XCTAssertEqual(session.pullRequests.map(\.displayStatus), ["merged", "queued"])
    XCTAssertEqual(SessionInfoBar(session: session, repository: "LodyAI/Lody", busy: false).actions, [])

    // An unknown merge code from a newer computer stays Open.
    var unknown = session
    unknown.pullRequests[1].merge = "z"
    XCTAssertEqual(unknown.pullRequests[1].displayStatus, "open")

    // Once GitHub acknowledges a merge the confirmed status wins over the catalog's queue mark.
    var updates = SessionPullRequestUpdates()
    updates.confirm(session.pullRequests[1], merged: true)
    XCTAssertEqual(updates.apply(session).pullRequests[1].displayStatus, "merged")
  }

  /// An open PR page follows the catalog's lifecycle over GitHub's REST `open`: Open -> Queued ->
  /// Open flips its state and toolbar each time, Queued -> Merged or Closed never shows Open or
  /// Merge again, and repeated frames with the same state do not re-render.
  func testPullRequestPageFollowsTheCatalogLifecycle() throws {
    func session(_ status: String, merge: String?) -> SessionItem {
      SessionItem(id: "s-1", title: "Ship", status: "idle",
                  pullRequests: [.init(repository: "LodyAI/Lody", number: 31, status: status, ci: "s", merge: merge)])
    }
    // GitHub's read from when the page opened: still open, clean.
    let snapshot = try JSONDecoder().decode(PullRequestSnapshot.self, from: Data("""
    {"state": "open", "author": "a", "repository": "LodyAI/Lody", "number": 31, "title": "t", "body": "",
     "headRef": "feat", "baseRef": "main", "headSha": "abc", "additions": 1, "deletions": 0, "changedFiles": 1,
     "commits": 1, "checks": [], "comments": [], "mergeState": "c"}
    """.utf8))

    for ending in ["merged", "closed"] {
      let watch = PullRequestQueueWatch(repository: "lodyai/lody", number: 31, session: session("open", merge: "c"))
      var renders = 0
      watch.changed = { renders += 1 }
      func shown() -> String { PullRequestController.displayState(snapshot.state, synced: watch.status) }
      func write() -> String? { PullRequestController.writeAction(snapshot, synced: watch.status, writing: nil) }

      XCTAssertEqual(shown(), "open")
      XCTAssertEqual(write(), "merge")
      watch.update(session("open", merge: "q"))
      XCTAssertEqual(renders, 1)
      XCTAssertEqual(shown(), "queued")
      XCTAssertNil(write())
      watch.update(session("open", merge: "q"))
      XCTAssertEqual(renders, 1)
      watch.update(session("open", merge: "c"))
      XCTAssertEqual(renders, 2)
      XCTAssertEqual(shown(), "open")
      XCTAssertEqual(write(), "merge")

      // Queued again, then the queue lands it (or it is closed) while GitHub's read still says open.
      watch.update(session("open", merge: "q"))
      watch.update(session(ending, merge: nil))
      XCTAssertEqual(renders, 4)
      XCTAssertEqual(shown(), ending)
      XCTAssertNil(write())
    }
  }

  /// The merge confirmation re-resolves its PR from the latest synced catalog: queued or no longer
  /// open sends nothing.
  func testMergeConfirmationRechecksTheLatestSyncedPullRequest() {
    let confirmed = SessionPullRequest(repository: "LodyAI/Lody", number: 31, status: "open", ci: "s", merge: "c")
    XCTAssertEqual(PullRequestQueue.mergeTarget(confirmed, synced: [confirmed]), confirmed)
    var queued = confirmed
    queued.merge = "q"
    queued.repository = "lodyai/lody"
    XCTAssertNil(PullRequestQueue.mergeTarget(confirmed, synced: [queued]))
    var merged = confirmed
    merged.status = "merged"
    XCTAssertNil(PullRequestQueue.mergeTarget(confirmed, synced: [merged]))
    var closed = confirmed
    closed.status = "closed"
    XCTAssertNil(PullRequestQueue.mergeTarget(confirmed, synced: [closed]))
  }
}
