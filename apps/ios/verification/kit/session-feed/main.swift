import Foundation

// The production feed owns its subscription; these stubs only remove app I/O.
final class LocalStore: @unchecked Sendable {
  static let shared = LocalStore()
  static let queue = DispatchQueue(label: "fixture-cache")
  func read(_ key: String) throws -> String? { nil }
}
@MainActor final class DataRuntime {
  static var current: DataRuntime?
  func reconnectSession(_ id: String, recoverRestartLimit: Bool = false) { preconditionFailure("Unexpected live runtime") }
  func watchSession(_ id: String) { preconditionFailure("Unexpected live runtime") }
  func unwatchSession(_ id: String) { preconditionFailure("Unexpected live runtime") }
}
@MainActor final class DiagnosticsStore {
  static let shared = DiagnosticsStore()
  static func correlation(_ value: String) -> String { value }
  func record(_ category: String, _ event: String, fields: [String: String]) {}
}
final class SleepGate: @unchecked Sendable {
  private let lock = NSLock()
  private var recorded: [Duration] = []
  private var waiters: [CheckedContinuation<Void, Error>] = []
  private var sleepingSignals: [CheckedContinuation<Void, Never>] = []
  private var pendingSleeps = 0

  var delays: [Duration] {
    lock.lock(); defer { lock.unlock() }
    return recorded
  }

  var waitingCount: Int {
    lock.lock(); defer { lock.unlock() }
    return waiters.count
  }

  func sleep(_ duration: Duration) async throws {
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        lock.lock()
        recorded.append(duration)
        pendingSleeps += 1
        let signals = sleepingSignals
        sleepingSignals.removeAll()
        waiters.append(continuation)
        lock.unlock()
        for signal in signals { signal.resume() }
      }
    } onCancel: {
      lock.lock()
      let pending = waiters
      waiters.removeAll()
      lock.unlock()
      for waiter in pending { waiter.resume(throwing: CancellationError()) }
    }
  }

  func waitUntilSleeping() async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      lock.lock()
      if pendingSleeps > 0 {
        pendingSleeps -= 1
        lock.unlock()
        continuation.resume()
      } else {
        sleepingSignals.append(continuation)
        lock.unlock()
      }
    }
  }

  func releaseNext() {
    lock.lock()
    let waiter = waiters.isEmpty ? nil : waiters.removeFirst()
    lock.unlock()
    waiter?.resume()
  }
}
@MainActor final class Fixture {
  var receive: ((SessionRuntimeEvent) -> Void)?
  var watched = 0
  var unwatched = 0
  var reconnects: [Bool] = []
  nonisolated static func envelope(_ revision: Int, _ text: String, syncing: Bool = false) -> String {
    let state = syncing ? #""status":"syncing","controlReady":true,"sendReady":false"# : #""status":"live""#
    return #"{"v":1,\#(state),"revision":\#(revision),"composer":{"modelId":"gpt-5","effort":"medium"},"composerTurnKey":"turn:t1","usage":{"context":{"used":84000,"size":200000},"isContextCompacting":false},"preview":{"label":"localhost:5173","active":true},"entries":[{"id":"reply","role":"assistant","finished":true,"items":[{"type":"text","text":"\#(text)"}]}]}"#
  }
  var service: SessionFeedService {
    .init(
      watch: { _, receive in self.watched += 1; self.receive = receive; return { self.unwatched += 1 } },
      reconnect: { _, recover in self.reconnects.append(recover) },
      cached: { _, _, _ in Self.envelope(0, "cached") }
    )
  }
  func send(_ generation: Int, _ revision: Int, _ text: String, syncing: Bool = false) {
    receive?(.init(generation: generation, state: "live", sessionId: "session", session: Self.envelope(revision, text, syncing: syncing)))
  }
}
@main struct FeedCheck {
  @MainActor static func wait(_ test: () -> Bool) async throws {
    for _ in 0..<1000 {
      if test() { return }
      try await Task.sleep(for: .milliseconds(2))
    }
    preconditionFailure("Feed did not reach its expected state")
  }
  @MainActor static func main() async throws {
    let fixture = Fixture()
    let gate = SleepGate()
    let feed = SessionFeed(
      sessionId: "session",
      userId: "user",
      workspaceId: "workspace",
      service: fixture.service,
      retrySleep: { try await gate.sleep($0) }
    )
    var changes = 0
    feed.changed = { changes += 1 }
    feed.start(); feed.start()
    try await wait { feed.state.entriesJSON.contains("cached") }
    precondition(fixture.watched == 1 && feed.state.status == "syncing")
    precondition(!feed.state.sendReady && !feed.state.controlReady)
    precondition(!feed.state.isLiveUpdate, "Cached content must establish a static baseline")
    precondition(feed.state.composerLoaded && feed.state.composerTurnKey == "turn:t1" && feed.state.composerJSON?.contains("medium") == true, "Cached reopen must restore composer projection immediately")
    fixture.send(1, 3, "live")
    try await wait { feed.state.status == "live" }
    precondition(feed.state.preview?.label == "localhost:5173")
    let usage = try JSONSerialization.jsonObject(with: Data(feed.state.usageJSON!.utf8)) as! [String: Any]
    precondition((usage["context"] as? [String: Int]) == ["used": 84000, "size": 200000])
    precondition(!feed.state.isLiveUpdate, "The first live snapshot must replace the cache without replay")
    fixture.send(0, 100, "stale-generation")
    fixture.send(1, 2, "stale-revision")
    fixture.send(1, 4, "accepted")
    try await wait { feed.state.revision == 4 }
    precondition(feed.state.entriesJSON.contains("accepted"))
    precondition(feed.state.isLiveUpdate, "Subsequent live revisions may animate their appended text")
    fixture.send(2, 0, "new-runtime")
    try await wait { feed.generation == 2 }
    precondition(feed.state.entriesJSON.contains("new-runtime"))
    precondition(!feed.state.isLiveUpdate, "A replaced runtime restores a fresh baseline")
    feed.reconnect(); precondition(fixture.reconnects == [false])
    fixture.send(2, 1, "caught-up")
    try await wait { feed.state.revision == 1 }
    precondition(!feed.state.isLiveUpdate, "Reconnect catch-up must not replay missed text")
    fixture.send(2, 2, "resumed")
    try await wait { feed.state.revision == 2 }
    precondition(feed.state.isLiveUpdate, "Live animation resumes after catch-up")
    fixture.receive?(.init(generation: 2, state: "background"))
    try await wait { feed.state.status == "background" }
    fixture.send(2, 3, "foreground")
    try await wait { feed.state.revision == 3 }
    precondition(!feed.state.isLiveUpdate, "Foreground restoration must not replay suspended content")
    fixture.send(2, 4, "readable-history", syncing: true)
    try await wait { feed.state.revision == 4 }
    precondition(feed.state.status == "syncing" && feed.state.controlReady && !feed.state.sendReady)
    precondition(feed.state.entriesJSON.contains("readable-history") && !feed.state.isLiveUpdate)

    // Auto-reconnect: offline while active schedules backed-off reconnects with recoverRestartLimit == false and resets on live.
    feed.setAutoReconnectActive(true)
    fixture.receive?(.init(generation: 2, state: "offline", reason: "network"))
    try await wait { feed.state.status == "offline" }
    await gate.waitUntilSleeping()
    precondition(gate.delays == [.seconds(1)])
    gate.releaseNext()
    try await wait { fixture.reconnects.count == 2 }
    precondition(fixture.reconnects.last == false, "Automatic reconnect must not bypass restart_limit")
    await gate.waitUntilSleeping()
    precondition(gate.delays == [.seconds(1), .seconds(2)])
    // Deactivating cancels pending reconnects without firing another attempt.
    feed.setAutoReconnectActive(false)
    try await wait { gate.waitingCount == 0 }
    precondition(fixture.reconnects.count == 2)
    // Live resets the backoff schedule back to 1s.
    fixture.send(2, 5, "back-online")
    try await wait { feed.state.status == "live" }
    feed.setAutoReconnectActive(true)
    fixture.receive?(.init(generation: 2, state: "offline", reason: "network"))
    try await wait { feed.state.status == "offline" }
    await gate.waitUntilSleeping()
    precondition(gate.delays.last == .seconds(1), "Backoff must reset after returning to live")
    feed.setAutoReconnectActive(false)
    try await wait { gate.waitingCount == 0 }

    // Watchdog / failure-containment fencing: restart_limit, protocol_mismatch, and unsubscribe never auto-loop.
    feed.setAutoReconnectActive(true)
    fixture.receive?(.init(generation: 2, state: "failed", reason: "restart_limit"))
    try await wait { feed.state.status == "failed" }
    let reconnectsAfterRestartLimit = fixture.reconnects.count
    let delaysAfterRestartLimit = gate.delays.count
    try await Task.sleep(for: .milliseconds(20))
    precondition(
      fixture.reconnects.count == reconnectsAfterRestartLimit && gate.delays.count == delaysAfterRestartLimit,
      "restart_limit must never schedule automatic backoff reconnects"
    )
    // Foreground revisit triggers exactly ONE bounded recovery with recoverRestartLimit == true and does not loop.
    feed.setAutoReconnectActive(false)
    feed.setAutoReconnectActive(true)
    precondition(fixture.reconnects.count == reconnectsAfterRestartLimit + 1)
    precondition(fixture.reconnects.last == true, "Foreground recovery may request one restart_limit recovery")
    try await Task.sleep(for: .milliseconds(20))
    precondition(gate.delays.count == delaysAfterRestartLimit, "restart_limit recovery must not schedule a follow-up backoff loop")

    // protocol_mismatch and unsubscribe never auto-retry and never re-arm on foreground.
    let changesBeforeMismatch = changes
    fixture.receive?(.init(generation: 2, state: "failed", reason: "protocol_mismatch"))
    try await wait { changes > changesBeforeMismatch && feed.state.status == "failed" }
    let reconnectsAfterMismatch = fixture.reconnects.count
    feed.setAutoReconnectActive(false)
    feed.setAutoReconnectActive(true)
    precondition(fixture.reconnects.count == reconnectsAfterMismatch, "protocol_mismatch must never auto-reconnect")

    fixture.receive?(.init(generation: 2, state: "stopped", reason: "unsubscribe"))
    try await wait { feed.state.status == "stopped" }
    let reconnectsAfterStop = fixture.reconnects.count
    feed.setAutoReconnectActive(false)
    feed.setAutoReconnectActive(true)
    precondition(fixture.reconnects.count == reconnectsAfterStop, "unsubscribe stop must never auto-reconnect")

    fixture.receive?(.init(generation: 2, state: "background"))
    try await wait { feed.state.status == "background" }
    precondition(!feed.state.controlReady && !feed.state.sendReady)
    fixture.send(2, 6, "after-close")
    let finalReconnectCount = fixture.reconnects.count
    feed.finish(); feed.finish(); feed.reconnect()
    try await Task.sleep(for: .milliseconds(50))
    precondition(fixture.unwatched == 1 && fixture.reconnects.count == finalReconnectCount && !feed.watching)
    precondition(!feed.state.entriesJSON.contains("after-close"))
    print("PASS: cache before live, one subscription, generation/revision ordering, watchdog-fenced auto-reconnect and cancellation")
  }
}
