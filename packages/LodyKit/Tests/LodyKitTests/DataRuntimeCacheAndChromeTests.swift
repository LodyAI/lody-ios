import Foundation
import LodyCore
import LodyDesignSystem
import SQLite3
import UIKit
import XCTest
@testable import LodyKit

@MainActor
final class DataRuntimeCacheAndChromeTests: XCTestCase {
  func testChatRowLabelsFollowTimeZoneAndAgeAcrossTheAbsoluteDateBoundary() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
    let now = 7 * 86_400_000.0
    let utc = LodyRelativeTime.rowLabels(0, now: now, calendar: calendar)
    XCTAssertEqual(utc.0, utc.1)
    calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: -3600))
    let west = LodyRelativeTime.rowLabels(0, now: now, calendar: calendar)
    XCTAssertNotEqual(utc.0, west.0)
    XCTAssertEqual(west.0, west.1)
    let earlier = LodyRelativeTime.rowLabels(0, now: now - 1, calendar: calendar)
    XCTAssertNotEqual(earlier.0, west.0)
    XCTAssertEqual(earlier.1, west.1)
  }

  private func makeTempStore() -> (store: LocalStore, dir: URL) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lody-cache-tests-\(UUID().uuidString)")
    let store = LocalStore(url: dir.appendingPathComponent("catalog.sqlite"))
    return (store, dir)
  }

  private func sessionKey(userId: String = "user-1", workspace: String = "ws-1", id: String) throws -> String {
    let data = try JSONSerialization.data(withJSONObject: [userId, workspace, id], options: [.withoutEscapingSlashes])
    return "session:" + String(decoding: data, as: UTF8.self)
  }

  private func drainLocalStoreQueue() async {
    await withCheckedContinuation { continuation in
      LocalStore.queue.async { continuation.resume() }
    }
  }

  @MainActor
  private final class CacheWindows {
    private var windows: [() async -> Void] = []

    func schedule(_ flush: @escaping @MainActor () -> Void) -> Task<Void, Never> {
      let (ticks, signal) = AsyncStream<Void>.makeStream()
      let timer = Task { @MainActor in
        for await _ in ticks where !Task.isCancelled { flush() }
      }
      windows.append {
        signal.yield()
        signal.finish()
        await timer.value
      }
      return timer
    }

    func advanceFirst() async {
      guard !windows.isEmpty else { return XCTFail("Missing session cache timer") }
      await windows.removeFirst()()
    }

    func advanceAll() async {
      while !windows.isEmpty { await advanceFirst() }
    }
  }

  private func makeEnvelope(entries: [[String: Any]]) throws -> String {
    let object: [String: Any] = ["v": 1, "entries": entries]
    let data = try JSONSerialization.data(withJSONObject: object)
    return String(decoding: data, as: UTF8.self)
  }

  func testOffscreenReceiptNeedsTheOriginalAccountWorkspaceSessionAndTurn() async throws {
    let (store, dir) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    let ws = "receipt-\(UUID().uuidString)"
    try WorkspaceModePins.shared.observe(ws, mode: .plaintext)
    let key = OutboxStores.key(user: "owner", workspace: ws)
    let box = OutboxStore(key: key, generation: store.generation, persistence: .stored(in: store), awaitingConfirmation: "")
    _ = await box.existingRecord(sessionId: "s1", sendId: "one")
    let pending = OutboxRecord(session: ["id": .string("s1")], send: [
      "id": .string("one"), "text": .string("message"), "choice": .object([:]), "attachments": .array([]),
      "guide": .bool(true), "steerTarget": .string("open"),
    ]).recordingSteer(.confirming)
    try await box.put(pending).value
    let runtime = DataRuntime(localStore: store, cacheOutbox: { _, _, _ in box })
    runtime.workspace = ws
    runtime.userId = "other"
    let json = #"{"sessionId":"s1","steerReceipt":{"inputId":"one","targetId":"open","delivery":"accepted"}}"#
    let event = try JSONDecoder().decode(RuntimeContract.SessionCacheEvent.self, from: Data(json.utf8))
    runtime.receiveSessionCache(event)
    runtime.userId = "owner"
    runtime.workspace = "other"
    runtime.receiveSessionCache(event)
    runtime.workspace = ws
    runtime.receiveSessionCache(.init(sessionId: "s2", steerReceipt: event.steerReceipt))
    XCTAssertEqual(box.snapshot.records, [pending])
    runtime.receiveSessionCache(event)
    await box.flush()
    XCTAssertEqual(try store.readOutbox(key).map(\.record), [pending.recordingSteer(.accepted)])
  }

  func testOnlyCommittedMatchingSessionBodyRetiresTheLocalTurn() async throws {
    let (store, dir) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    let ws = "handoff-\(UUID().uuidString)"
    try WorkspaceModePins.shared.observe(ws, mode: .plaintext)
    let key = OutboxStores.key(user: "user-1", workspace: ws)
    let outbox = OutboxStore(key: key, generation: store.generation,
                             persistence: .stored(in: store), awaitingConfirmation: "checking")
    _ = await outbox.existingRecord(sessionId: "s1", sendId: "guide")
    let turn = OutboxRecord(session: ["id": .string("s1")], send: [
      "id": .string("guide"), "text": .string("send me"), "choice": .object([:]), "attachments": .array([]),
    ]).awaitingTranscriptEntry()
    try await outbox.put(turn).value
    let windows = CacheWindows()
    let runtime = DataRuntime(localStore: store, cacheOutbox: { _, user, workspace in
      OutboxStores.key(user: user, workspace: workspace) == key ? outbox : nil
    }, scheduleSessionWrite: windows.schedule)
    runtime.workspace = ws
    runtime.userId = "user-1"
    runtime.generation = 1

    let response = try makeEnvelope(entries: [
      ["id": "reply", "role": "assistant", "status": "done", "finished": true, "userTurnId": "guide", "items": []],
    ])
    let body = try makeEnvelope(entries: [
      ["id": "guide", "role": "user", "status": "handled", "finished": true,
       "items": [["type": "text", "itemId": "item", "text": "send me"]]],
    ])
    func drainCache() async {
      await withCheckedContinuation { done in
        LocalStore.queue.async { DispatchQueue.main.async { done.resume() } }
      }
    }
    func flush() async {
      runtime.flushPendingSessionWrites()
      await drainCache()
    }
    runtime.receiveSession("s1", session: response, synced: true, work: nil, active: false)
    await flush()
    XCTAssertEqual(outbox.snapshot.records, [turn])
    runtime.receiveSession("s1", session: body, synced: true, work: nil, active: false)
    runtime.generation += 1
    let cachedKey = try sessionKey(workspace: ws, id: "s1")
    let before = await store.readWhenUnlocked(cachedKey)
    XCTAssertEqual(before, response)
    XCTAssertEqual(outbox.snapshot.records, [turn], "A pending envelope cannot replace the only durable copy")
    await flush()
    XCTAssertEqual(outbox.snapshot.records, [turn], "A stale generation never takes ownership")

    // Reject the cache transaction, then present exactly the same history again.
    // A failed write must neither retire the body nor deduplicate the retry.
    var db: OpaquePointer?
    XCTAssertEqual(sqlite3_open(dir.appendingPathComponent("catalog.sqlite").path, &db), SQLITE_OK)
    defer { sqlite3_close(db) }
    XCTAssertEqual(sqlite3_exec(db, """
      CREATE TRIGGER reject_history BEFORE INSERT ON cache WHEN NEW.key LIKE 'session:%'
      BEGIN SELECT RAISE(ABORT, 'disk full'); END;
      """, nil, nil, nil), SQLITE_OK)
    runtime.receiveSession("s1", session: body, synced: true, work: nil, active: false)
    await flush()
    await outbox.flush()
    let unchanged = await store.readWhenUnlocked(cachedKey)
    let retained = try await store.loadOutbox(key).map(\.record)
    XCTAssertEqual(unchanged, response)
    XCTAssertEqual(retained, [turn])
    XCTAssertEqual(outbox.snapshot.records, [turn])
    XCTAssertEqual(sqlite3_exec(db, "DROP TRIGGER reject_history", nil, nil, nil), SQLITE_OK)

    // A -> B -> A before the main actor receives any completions. Reject
    // only the last A, leaving the reply-only B on disk. Comparing JSON
    // alone would let the first completion discard the local message.
    XCTAssertEqual(sqlite3_exec(db, """
      CREATE TABLE history_writes (n INTEGER);
      CREATE TRIGGER reject_last_history BEFORE INSERT ON cache WHEN NEW.key LIKE 'session:%'
      BEGIN
        INSERT INTO history_writes VALUES (1);
        SELECT CASE WHEN (SELECT COUNT(*) FROM history_writes) = 3 THEN RAISE(ABORT, 'disk full') END;
      END;
      """, nil, nil, nil), SQLITE_OK)
    let beforeBurst = runtime.sessionWriteDispatchCount
    for page in [body, response, body] {
      runtime.receiveSession("s1", session: page, synced: true, work: nil, active: false)
      runtime.flushPendingSessionWrites()
    }
    XCTAssertEqual(runtime.sessionWriteDispatchCount, beforeBurst + 3)
    await flush()
    await outbox.flush()
    let lastPage = await store.readWhenUnlocked(cachedKey)
    let stillLocal = try await store.loadOutbox(key).map(\.record)
    XCTAssertEqual(lastPage, response)
    XCTAssertEqual(outbox.snapshot.records, [turn])
    XCTAssertEqual(stillLocal, [turn])
    XCTAssertEqual(sqlite3_exec(db, "DROP TRIGGER reject_last_history", nil, nil, nil), SQLITE_OK)

    // Rust can publish the same synchronized page on every refresh, even
    // without a terminal work event after an offline launch.
    await windows.advanceAll()
    for _ in 0..<4 {
      runtime.receiveSession("s1", session: body, synced: true, work: nil, active: false)
    }
    await windows.advanceFirst()
    await drainCache()
    await outbox.flush()
    let after = await store.readWhenUnlocked(cachedKey)
    let journal = try await store.loadOutbox(key)
    XCTAssertEqual(after, body)
    XCTAssertTrue(outbox.snapshot.records.isEmpty)
    XCTAssertTrue(journal.isEmpty)
  }

  func testPerSessionWriteCoalescingAndImmediateFlushes() async throws {
    let (store, dir) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let ws = "ws-coalesce-\(UUID().uuidString)"
    try WorkspaceModePins.shared.observe(ws, mode: .plaintext)

    let windows = CacheWindows()
    let runtime = DataRuntime(localStore: store, scheduleSessionWrite: windows.schedule)
    runtime.workspace = ws
    runtime.userId = "user-1"
    runtime.generation = 1

    // 1. First initial sync of a session caches immediately without waiting for the timer.
    runtime.receiveSession("s1", session: #"{"v":1,"rev":0}"#, synced: true, work: nil, active: true)
    XCTAssertEqual(runtime.sessionWriteDispatchCount, 1)
    XCTAssertEqual(runtime.pendingSessionWriteCount, 0)
    await drainLocalStoreQueue()
    XCTAssertEqual(try store.read(sessionKey(workspace: ws, id: "s1")), #"{"v":1,"rev":0}"#)

    // 2. A busy stream must persist its latest payload when the first window expires.
    for idx in 1...20 {
      runtime.receiveSession(
        "s1",
        session: #"{"v":1,"rev":\#(idx)}"#,
        synced: true,
        work: ("w1", "receiving"),
        active: true
      )
    }
    XCTAssertEqual(runtime.sessionWriteDispatchCount, 1)
    XCTAssertEqual(runtime.pendingSessionWriteCount, 1)

    await windows.advanceFirst()
    XCTAssertEqual(runtime.sessionWriteDispatchCount, 2)
    XCTAssertEqual(runtime.pendingSessionWriteCount, 0)
    await drainLocalStoreQueue()
    XCTAssertEqual(try store.read(sessionKey(workspace: ws, id: "s1")), #"{"v":1,"rev":20}"#)

    // 3. Session finishing work (completed via sessionCache progress event with nil session) flushes immediately.
    runtime.receiveSession("s1", session: #"{"v":1,"rev":21}"#, synced: true, work: ("w1", "receiving"), active: true)
    XCTAssertEqual(runtime.sessionWriteDispatchCount, 2)
    XCTAssertEqual(runtime.pendingSessionWriteCount, 1)
    runtime.receiveSession("s1", session: nil, synced: nil, work: ("w1", "completed"), active: false)
    XCTAssertEqual(runtime.sessionWriteDispatchCount, 3)
    XCTAssertEqual(runtime.pendingSessionWriteCount, 0)
    await drainLocalStoreQueue()
    XCTAssertEqual(try store.read(sessionKey(workspace: ws, id: "s1")), #"{"v":1,"rev":21}"#)

    // 3b. Transitioning work from active ("receiving") to nil also flushes immediately.
    runtime.receiveSession("s1", session: #"{"v":1,"rev":210}"#, synced: true, work: ("w1b", "receiving"), active: true)
    XCTAssertEqual(runtime.pendingSessionWriteCount, 1)
    runtime.receiveSession("s1", session: #"{"v":1,"rev":211}"#, synced: true, work: nil, active: true)
    XCTAssertEqual(runtime.sessionWriteDispatchCount, 4)
    XCTAssertEqual(runtime.pendingSessionWriteCount, 0)
    await drainLocalStoreQueue()
    XCTAssertEqual(try store.read(sessionKey(workspace: ws, id: "s1")), #"{"v":1,"rev":211}"#)

    // 4. closeSession flushes any pending debounced write immediately.
    runtime.receiveSession("s1", session: #"{"v":1,"rev":22}"#, synced: true, work: ("w2", "receiving"), active: true)
    XCTAssertEqual(runtime.pendingSessionWriteCount, 1)
    runtime.closeSession("s1")
    XCTAssertEqual(runtime.sessionWriteDispatchCount, 5)
    XCTAssertEqual(runtime.pendingSessionWriteCount, 0)
    await drainLocalStoreQueue()
    XCTAssertEqual(try store.read(sessionKey(workspace: ws, id: "s1")), #"{"v":1,"rev":22}"#)

    // 5. didEnterBackgroundNotification flushes pending writes across multiple sessions immediately.
    runtime.receiveSession("s2", session: #"{"v":1,"rev":0}"#, synced: true, work: nil, active: false)
    XCTAssertEqual(runtime.sessionWriteDispatchCount, 6)
    runtime.receiveSession("s1", session: #"{"v":1,"rev":23}"#, synced: true, work: ("w3", "receiving"), active: true)
    runtime.receiveSession("s2", session: #"{"v":1,"rev":1}"#, synced: true, work: ("w4", "receiving"), active: false)
    XCTAssertEqual(runtime.pendingSessionWriteCount, 2)
    NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    XCTAssertEqual(runtime.sessionWriteDispatchCount, 8)
    XCTAssertEqual(runtime.pendingSessionWriteCount, 0)
    await drainLocalStoreQueue()
    XCTAssertEqual(try store.read(sessionKey(workspace: ws, id: "s1")), #"{"v":1,"rev":23}"#)
    XCTAssertEqual(try store.read(sessionKey(workspace: ws, id: "s2")), #"{"v":1,"rev":1}"#)

    // 6. stop() drops pending writes so sign-out / unsubscribe never writes stale data.
    runtime.receiveSession("s1", session: #"{"v":1,"rev":24}"#, synced: true, work: ("w5", "receiving"), active: true)
    XCTAssertEqual(runtime.pendingSessionWriteCount, 1)
    runtime.stop()
    XCTAssertEqual(runtime.pendingSessionWriteCount, 0)
    await windows.advanceAll()
    await drainLocalStoreQueue()
    XCTAssertEqual(runtime.sessionWriteDispatchCount, 8)
    XCTAssertEqual(try store.read(sessionKey(userId: "user-1", workspace: ws, id: "s1")), #"{"v":1,"rev":23}"#)
  }

  func testScopeChangeDropsPendingWritesAndGenerationFence() async throws {
    let (store, dir) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let ws1 = "ws-scope-a-\(UUID().uuidString)"
    let ws2 = "ws-scope-b-\(UUID().uuidString)"
    try WorkspaceModePins.shared.observe(ws1, mode: .plaintext)
    try WorkspaceModePins.shared.observe(ws2, mode: .plaintext)

    let windows = CacheWindows()
    let runtime = DataRuntime(localStore: store, scheduleSessionWrite: windows.schedule)
    runtime.backgroundProbe = true
    runtime.start(workspace: ws1, owner: "owner-1", userId: "user-1")
    runtime.receiveSession("s1", session: #"{"v":1,"rev":1}"#, synced: true, work: nil, active: true)
    await drainLocalStoreQueue()
    XCTAssertEqual(try store.read(sessionKey(userId: "user-1", workspace: ws1, id: "s1")), #"{"v":1,"rev":1}"#)

    runtime.receiveSession("s1", session: #"{"v":1,"rev":2}"#, synced: true, work: nil, active: true)
    XCTAssertEqual(runtime.pendingSessionWriteCount, 1)

    // A runtime restart on the same key must get a new window. The old
    // timer cannot flush the new page early or drop it as a stale write.
    runtime.generation += 1
    runtime.receiveSession("s1", session: #"{"v":1,"rev":3}"#, synced: true, work: nil, active: true)
    await windows.advanceFirst()
    await drainLocalStoreQueue()
    XCTAssertEqual(try store.read(sessionKey(workspace: ws1, id: "s1")), #"{"v":1,"rev":1}"#)
    await windows.advanceFirst()
    await drainLocalStoreQueue()
    XCTAssertEqual(try store.read(sessionKey(workspace: ws1, id: "s1")), #"{"v":1,"rev":3}"#)

    // Switching workspace cancels and drops the pending write for ws1.
    runtime.receiveSession("s1", session: #"{"v":1,"rev":4}"#, synced: true, work: nil, active: true)
    XCTAssertEqual(runtime.pendingSessionWriteCount, 1)
    runtime.start(workspace: ws2, owner: "owner-2", userId: "user-1")
    XCTAssertEqual(runtime.pendingSessionWriteCount, 0)
    await windows.advanceAll()
    await drainLocalStoreQueue()
    XCTAssertEqual(try store.read(sessionKey(workspace: ws1, id: "s1")), #"{"v":1,"rev":3}"#)

    // LocalStore generation fence drops stale writes after clear().
    let staleGen = store.generation
    try store.clear()
    try store.writeSession(#"{"v":1,"rev":99}"#, userId: "user-1", workspace: ws2, id: "s1", generation: staleGen)
    XCTAssertNil(try store.read(sessionKey(userId: "user-1", workspace: ws2, id: "s1")))
    runtime.stop()
  }

  func testHeartbeatTimerDisarmsInBackgroundAndRearmsInForeground() throws {
    let (store, dir) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let ws = "ws-timer-\(UUID().uuidString)"
    try WorkspaceModePins.shared.observe(ws, mode: .plaintext)

    let runtime = DataRuntime(localStore: store, preferredBackend: .webview)
    runtime.backgroundProbe = true
    runtime.start(workspace: ws, owner: "owner-1", userId: "user-1")
    XCTAssertTrue(runtime.isTimerArmed)

    runtime.enterBackground()
    XCTAssertTrue(runtime.backgrounded)
    XCTAssertFalse(runtime.isTimerArmed)

    runtime.resumeFromBackground()
    XCTAssertFalse(runtime.backgrounded)
    XCTAssertTrue(runtime.isTimerArmed)

    runtime.stop()
    XCTAssertFalse(runtime.isTimerArmed)
  }

  func testEnsureTimeoutReleasesOnlyTheLastReservation() async throws {
    let (store, dir) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    let ws = "ws-reserve-\(UUID().uuidString)"
    try WorkspaceModePins.shared.observe(ws, mode: .plaintext)
    let runtime = DataRuntime(localStore: store, preferredBackend: .webview)
    runtime.workspace = ws
    runtime.health.acknowledged(at: 1)
    runtime.contractReady = true
    var messages = [String]()
    runtime.channel = RuntimeChannel(generation: 1, post: { messages.append($0) },
      schedule: { _, timeout in Task { @MainActor in timeout() } })
    defer { runtime.stop() }
    for id in ["last", "shared", "preview"] {
      runtime.reservedSessions.append(id)
      if id == "shared" { runtime.externalReserveCounts[id] = 1 }
      if id == "preview" { runtime.previewReserved.insert(id) }
      do {
        try await runtime.ensureSession(id)
        XCTFail("expected a timeout")
      } catch let failure as RuntimeFailure {
        XCTAssertEqual(failure.code, "timeout")
      }
    }
    for _ in 0..<30 where messages.count < 4 { await Task.yield() }
    XCTAssertEqual(runtime.externalReserveCounts, ["shared": 1])
    XCTAssertEqual(runtime.reservedSessions, ["shared", "preview"])
    let releases = messages.filter { $0.contains("releaseReserve") }
    XCTAssertEqual(releases.count, 1)
    XCTAssertTrue(releases.first?.contains("last") == true)
  }

  func testSinglePassSessionCatalogDecodeExtractsDigestFields() throws {
    let saved = """
    {
      "catalog": {
        "projects": [
          {"id": "p1", "name": "Lody", "repoFullName": "LodyAI/Lody"},
          {"id": "p2", "name": "LocalOnly"}
        ],
        "sessions": [
          {"id": "s1", "title": "First", "latestUserMsgId": "msg-42", "machineId": "host"},
          {"id": "s2", "title": "Second", "archived": true}
        ],
        "machineIds": ["m1", "m2"]
      },
      "syncedAt": 1700000000000
    }
    """
    let decoded = try XCTUnwrap(SessionCatalog.decode(saved: Data(saved.utf8)))
    XCTAssertEqual(decoded.machineIds, ["m1", "m2"])
    XCTAssertEqual(decoded.repos, ["p1": "LodyAI/Lody"])
    XCTAssertEqual(decoded.sessionWatermarks, [
      "s1": CatalogSessionWatermarks(latestUserMsgId: "msg-42", machineId: "host"),
      "s2": CatalogSessionWatermarks(archived: true),
    ])
  }

  func testLocalStoreWriteSessionProseOptimizationAndCorrectness() throws {
    let (store, dir) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    let ws = "ws-prose-\(UUID().uuidString)"
    try WorkspaceModePins.shared.observe(ws, mode: .plaintext)

    let first = try makeEnvelope(entries: [
      [
        "id": "e1",
        "role": "assistant",
        "items": [
          ["itemId": "t1", "type": "text", "text": "Alpha **needle** summary"],
          ["itemId": "th1", "type": "thought", "text": "Internal reasoning step"],
        ],
      ],
    ])
    try store.writeSession(first, userId: "u1", workspace: ws, id: "s1")
    XCTAssertEqual(store.proseIndexMutationCount, 1)

    // Rewriting with identical prose (only non-prose field changed) skips session_prose mutations.
    let sameProseObject: [String: Any] = [
      "v": 1,
      "usage": ["totalTokens": 42],
      "entries": [
        [
          "id": "e1",
          "role": "assistant",
          "items": [
            ["itemId": "t1", "type": "text", "text": "Alpha **needle** summary"],
            ["itemId": "th1", "type": "thought", "text": "Internal reasoning step"],
          ],
        ],
      ],
    ]
    let sameProse = String(decoding: try JSONSerialization.data(withJSONObject: sameProseObject), as: UTF8.self)
    try store.writeSession(sameProse, userId: "u1", workspace: ws, id: "s1")
    XCTAssertEqual(store.proseIndexMutationCount, 1)

    // Appending a new turn updates search index without rewriting earlier rows.
    let appended = try makeEnvelope(entries: [
      [
        "id": "e1",
        "role": "assistant",
        "items": [
          ["itemId": "t1", "type": "text", "text": "Alpha **needle** summary"],
          ["itemId": "th1", "type": "thought", "text": "Internal reasoning step"],
        ],
      ],
      [
        "id": "e2",
        "role": "assistant",
        "items": [
          ["itemId": "p1", "type": "proposed_plan", "markdown": "Second lighthouse plan", "status": "completed"],
        ],
      ],
    ])
    try store.writeSession(appended, userId: "u1", workspace: ws, id: "s1")
    XCTAssertEqual(store.proseIndexMutationCount, 2)

    let hit1 = try store.searchInbox(userID: "u1", workspaceID: ws, query: "needle")["sessions"] as? [[String: Any]] ?? []
    XCTAssertEqual(hit1.count, 1)
    let hit2 = try store.searchInbox(userID: "u1", workspaceID: ws, query: "lighthouse")["sessions"] as? [[String: Any]] ?? []
    XCTAssertEqual(hit2.count, 1)

    // Editing/replacing prose removes old hits and keeps new hits.
    let replaced = try makeEnvelope(entries: [
      [
        "id": "e1",
        "role": "assistant",
        "items": [
          ["itemId": "t1", "type": "text", "text": "Updated **compass** summary"],
        ],
      ],
    ])
    try store.writeSession(replaced, userId: "u1", workspace: ws, id: "s1")
    XCTAssertEqual(store.proseIndexMutationCount, 3)
    XCTAssertTrue((try store.searchInbox(userID: "u1", workspaceID: ws, query: "lighthouse")["sessions"] as? [[String: Any]] ?? []).isEmpty)
    XCTAssertEqual((try store.searchInbox(userID: "u1", workspaceID: ws, query: "compass")["sessions"] as? [[String: Any]] ?? []).count, 1)
  }

  func testInboxChromeNoOpUpdateGuardAndSyncTransitions() throws {
    let wsId = "ws-chrome-\(UUID().uuidString)"
    try WorkspaceModePins.shared.observe(wsId, mode: .plaintext)
    let ws = AuthWorkspace(id: wsId, name: "Workspace", slug: nil, image: nil, contentMode: .plaintext)

    let host = UIViewController()
    _ = UINavigationController(rootViewController: host)
    let content = UIViewController()
    let scrollView = UIScrollView()
    host.addChild(content)
    host.view.addSubview(content.view)
    content.didMove(toParent: host)

    let chrome = InboxChrome()
    chrome.attach(to: host, content: content, scrollView: scrollView)

    let liveModel = InboxChrome.Model(
      accountEmail: "dev@lody.ai",
      workspaces: [ws],
      selected: ws,
      devices: InboxDevices(catalog: SessionCatalog(), presence: .unknown),
      connection: .live
    )

    // First .live update configures workspace once and does NOT rebuild syncPill or layout bar.
    chrome.update(liveModel)
    XCTAssertEqual(chrome.workspaceApplyCount, 1)
    XCTAssertEqual(chrome.syncConfigurationUpdateCount, 0)
    XCTAssertEqual(chrome.syncLayoutPassCount, 0)
    XCTAssertNil(chrome.currentSyncShown)
    XCTAssertFalse(chrome.isWorkspaceCollapsed)
    XCTAssertNil(host.navigationItem.titleView)

    // Repeated identical .live updates are complete no-ops for syncPill and workspace button.
    for _ in 0..<10 {
      chrome.update(liveModel)
    }
    XCTAssertEqual(chrome.workspaceApplyCount, 1)
    XCTAssertEqual(chrome.syncConfigurationUpdateCount, 0)
    XCTAssertEqual(chrome.syncLayoutPassCount, 0)

    // Transition to .syncing updates syncPill and collapses workspace once.
    var syncingModel = liveModel
    syncingModel.connection = .syncing
    chrome.update(syncingModel)
    XCTAssertEqual(chrome.workspaceApplyCount, 2)
    XCTAssertEqual(chrome.syncConfigurationUpdateCount, 1)
    XCTAssertEqual(chrome.syncLayoutPassCount, 1)
    XCTAssertEqual(chrome.currentSyncShown, .syncing)
    XCTAssertTrue(chrome.isWorkspaceCollapsed)
    XCTAssertNotNil(host.navigationItem.titleView)

    // Repeated .syncing updates (even when device summary changes) do not rebuild syncPill or re-layout bar.
    var syncingUpdatedDevices = syncingModel
    let presence = SettingsMachinePresence(state: "live", onlineMachineIds: [])
    syncingUpdatedDevices.devices = InboxDevices(catalog: SessionCatalog(), presence: presence)
    chrome.update(syncingUpdatedDevices)
    chrome.update(syncingUpdatedDevices)
    XCTAssertEqual(chrome.workspaceApplyCount, 3)
    XCTAssertEqual(chrome.syncConfigurationUpdateCount, 1)
    XCTAssertEqual(chrome.syncLayoutPassCount, 1)

    // Transition to .connecting updates syncPill.
    var connectingModel = syncingUpdatedDevices
    connectingModel.connection = .connecting
    chrome.update(connectingModel)
    XCTAssertEqual(chrome.syncConfigurationUpdateCount, 2)
    XCTAssertEqual(chrome.syncLayoutPassCount, 2)
    XCTAssertEqual(chrome.currentSyncShown, .connecting)

    // Transition back to .live shows .recovered briefly, and repeated .live updates during flash stay no-ops.
    var recoveredModel = connectingModel
    recoveredModel.connection = .live
    chrome.update(recoveredModel)
    XCTAssertEqual(chrome.syncConfigurationUpdateCount, 3)
    XCTAssertEqual(chrome.syncLayoutPassCount, 3)
    XCTAssertEqual(chrome.currentSyncShown, .recovered)
    chrome.update(recoveredModel)
    XCTAssertEqual(chrome.syncConfigurationUpdateCount, 3)
    XCTAssertEqual(chrome.syncLayoutPassCount, 3)

    // setDetailTitle uncollapses sync pill while in detail column, and re-collapses when cleared.
    chrome.update(syncingModel)
    XCTAssertTrue(chrome.isWorkspaceCollapsed)
    chrome.setDetailTitle("Schedules")
    XCTAssertFalse(chrome.isWorkspaceCollapsed)
    XCTAssertNil(host.navigationItem.titleView)
    chrome.setDetailTitle(nil)
    XCTAssertTrue(chrome.isWorkspaceCollapsed)
    XCTAssertNotNil(host.navigationItem.titleView)

    // Clearing via update(nil) resets chrome cleanly.
    chrome.update(nil)
    XCTAssertNil(chrome.currentSyncShown)
    XCTAssertFalse(chrome.isWorkspaceCollapsed)
    XCTAssertNil(host.navigationItem.titleView)
    chrome.detach()
  }

  func testChatListViewTopEdgeFadeFollowsPinnedHeadersArchiveAndSearch() {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
    let host = UIViewController()
    let nav = UINavigationController(rootViewController: host)
    let list = ChatListView(frame: window.bounds)
    list.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    host.view.addSubview(list)
    window.rootViewController = nav
    window.makeKeyAndVisible()
    window.layoutIfNeeded()

    func makeRows(prefix: String, count: Int) -> [LodyListRow] {
      (1...count).map { index in
        var row = LodyListRow()
        row.id = "\(prefix)-\(index)"
        row.title = "\(prefix) conversation \(index)"
        return row
      }
    }

    list.setSections([
      LodyListSection(id: "sec-1", header: "Alpha project", rows: makeRows(prefix: "a", count: 14)),
      LodyListSection(id: "sec-2", header: "Beta project", rows: makeRows(prefix: "b", count: 14)),
    ])
    list.layoutIfNeeded()
    list.collection.layoutIfNeeded()

    let topFades = list.subviews.compactMap { $0 as? LodyEdgeFade }
    XCTAssertEqual(topFades.count, 1, "ChatListView must install a single monotonic LodyEdgeFade above its collection view")
    XCTAssertTrue(
      (list.subviews + list.collection.subviews).allSatisfy { !($0 is LodyPinnedLabelBackdrop) && !($0 is UIVisualEffectView) },
      "ChatListView must not use custom blur backdrop views"
    )
    let topFade = topFades[0]
    let collectionIndex = list.subviews.firstIndex { $0 === list.collection }!
    let fadeIndex = list.subviews.firstIndex { $0 === topFade }!
    XCTAssertGreaterThan(fadeIndex, collectionIndex, "topFade sits above collection so it tints UIKit's soft blur monotonically")
    XCTAssertFalse(topFade.isHidden)
    XCTAssertFalse(topFade.isUserInteractionEnabled)
    if #available(iOS 26.0, *) {
      XCTAssertFalse(list.collection.topEdgeEffect.isHidden, "ChatListView keeps UIKit's soft top blur, matching SessionController")
      XCTAssertEqual(list.collection.topEdgeEffect.style, .soft)
      XCTAssertEqual(topFade.fadeOpacity, LodyEdgeFade.opacity, accuracy: 0.001)
    } else {
      XCTAssertEqual(topFade.fadeOpacity, 1, accuracy: 0.001)
    }
    XCTAssertEqual(topFade.color, LodyUIColor.bgBase)
    let slotHeight = list.collection.contentInset.top
    XCTAssertGreaterThanOrEqual(slotHeight, 28, "Pinned top slot extends collection.contentInset.top so topEdgeEffect blurs behind the pinned label")

    // At rest (top == 0): fade stops at adjustedContentInset.top so row 1 stays unfaded.
    list.collection.contentOffset = CGPoint(x: 0, y: -list.collection.adjustedContentInset.top)
    list.collection.layoutIfNeeded()
    XCTAssertEqual(topFade.frame.maxY, list.collection.adjustedContentInset.top, accuracy: 0.5)

    // Scrolled under pinned section header: monotonic fade extends by LodySpacing.xxxl below the pinned slot.
    list.collection.contentOffset = CGPoint(x: 0, y: 180)
    list.collection.layoutIfNeeded()
    let expectedScrolledMaxY = list.collection.adjustedContentInset.top + LodySpacing.xxxl
    XCTAssertEqual(topFade.frame.minY, expectedScrolledMaxY - max(100, expectedScrolledMaxY), accuracy: 0.5)
    XCTAssertEqual(topFade.frame.maxY, expectedScrolledMaxY, accuracy: 0.5)

    // Archived mode updates the fade fill color to match the archived page canvas.
    list.archivedStyle = true
    XCTAssertEqual(topFade.color, LodyUIColor.bgArchived)
    list.archivedStyle = false
    XCTAssertEqual(topFade.color, LodyUIColor.bgBase)

    // Unpinned mode (search): pinned top inset clears and fade tracks only the navigation inset + tail.
    list.pinsGroupLabels = false
    list.collection.layoutIfNeeded()
    XCTAssertEqual(list.collection.contentInset.top, 0, accuracy: 0.5)
    let expectedSearchMaxY = list.collection.adjustedContentInset.top + LodySpacing.xxxl
    XCTAssertEqual(topFade.frame.maxY, expectedSearchMaxY, accuracy: 0.5)
  }

  func testChatListViewLayoutSignatureDetectsHeightChangesAndKeepsInPlaceReconfigureSafe() {
    var base = LodyListRow()
    base.id = "s1"
    base.title = "Refactor cache"
    base.place = "Lody"
    base.branch = "main"
    base.value = "1m"
    base.status = "idle"

    let details: ChatRowDetails = [.project, .pullRequest]
    let sigBase = ChatListSessionCell.LayoutSignature(row: base, details: details, expanded: nil)

    // In-place age/status refresh keeps identical layout geometry.
    var updatedStatus = base
    updatedStatus.value = "2m"
    updatedStatus.status = "running"
    XCTAssertEqual(
      sigBase,
      ChatListSessionCell.LayoutSignature(row: updatedStatus, details: details, expanded: nil)
    )

    // Adding a wrapped snippet, changing nested/lastChild, toggling folded family, or changing details changes LayoutSignature.
    var withSnippet = base
    withSnippet.subtitle = "Matched search line"
    withSnippet.wrapSubtitle = true
    XCTAssertNotEqual(sigBase, ChatListSessionCell.LayoutSignature(row: withSnippet, details: details, expanded: nil))

    var childLast = base
    childLast.parentId = "p1"
    childLast.lastChild = true
    XCTAssertNotEqual(sigBase, ChatListSessionCell.LayoutSignature(row: childLast, details: details, expanded: nil))
    XCTAssertNotEqual(sigBase, ChatListSessionCell.LayoutSignature(row: base, details: details, expanded: false))
    XCTAssertNotEqual(sigBase, ChatListSessionCell.LayoutSignature(row: base, details: [], expanded: nil))

    // Verify ChatListView stays in lockstep across setSections updates with in-place and structural changes.
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
    let list = ChatListView(frame: window.bounds)
    window.addSubview(list)
    window.makeKeyAndVisible()
    list.setSections([LodyListSection(id: "sec-1", header: "Today", rows: [base])])
    list.layoutIfNeeded()
    XCTAssertEqual(list.collection.numberOfItems(inSection: 0), 1)
    // In-place update (same geometry): item count remains 1.
    list.setSections([LodyListSection(id: "sec-1", header: "Today", rows: [updatedStatus])])
    XCTAssertEqual(list.collection.numberOfItems(inSection: 0), 1)
    // Geometry change (wrapped snippet added): falls back to snapshot apply cleanly.
    list.setSections([LodyListSection(id: "sec-1", header: "Today", rows: [withSnippet])])
    XCTAssertEqual(list.collection.numberOfItems(inSection: 0), 1)
  }

  func testIdenticalSessionPayloadSkipsDuplicateDispatch() async throws {
    let (store, dir) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let ws = "ws-dedup-\(UUID().uuidString)"
    try WorkspaceModePins.shared.observe(ws, mode: .plaintext)

    let windows = CacheWindows()
    let runtime = DataRuntime(localStore: store, scheduleSessionWrite: windows.schedule)
    runtime.workspace = ws
    runtime.userId = "user-1"
    runtime.generation = 1

    let payloadA = #"{"v":1,"rev":10,"entries":[]}"#
    runtime.receiveSession("s1", session: payloadA, synced: true, work: nil, active: true)
    XCTAssertEqual(runtime.sessionWriteDispatchCount, 1)
    XCTAssertEqual(runtime.pendingSessionWriteCount, 0)

    // Repeating the exact same payload does not schedule or dispatch another write.
    runtime.receiveSession("s1", session: payloadA, synced: true, work: ("w1", "receiving"), active: true)
    runtime.receiveSession("s1", session: payloadA, synced: true, work: nil, active: true)
    XCTAssertEqual(runtime.sessionWriteDispatchCount, 1)
    XCTAssertEqual(runtime.pendingSessionWriteCount, 0)

    // A changed payload still schedules and flushes cleanly.
    let payloadB = #"{"v":1,"rev":11,"entries":[]}"#
    runtime.receiveSession("s1", session: payloadB, synced: true, work: ("w2", "receiving"), active: true)
    XCTAssertEqual(runtime.pendingSessionWriteCount, 1)
    await windows.advanceFirst()
    XCTAssertEqual(runtime.sessionWriteDispatchCount, 2)
    await drainLocalStoreQueue()
    XCTAssertEqual(try store.read(sessionKey(workspace: ws, id: "s1")), payloadB)

    // After a cache clear, only a fresh page in the new store generation
    // can restore the exact same content for offline use.
    try store.clear()
    XCTAssertNil(try store.read(sessionKey(workspace: ws, id: "s1")))
    runtime.receiveSession("s1", session: payloadB, synced: true, work: nil, active: true)
    await windows.advanceAll()
    await drainLocalStoreQueue()
    XCTAssertEqual(try store.read(sessionKey(workspace: ws, id: "s1")), payloadB)
    runtime.stop()
  }

  func testChatListSessionCellPRIconUpdatesAcrossSingleAndDoubleLineSwitches() {
    let cell = ChatListSessionCell(frame: CGRect(x: 0, y: 0, width: 375, height: 64))
    var row = LodyListRow()
    row.id = "pr-1"
    row.title = "Fix PR badge cache"
    row.place = "Lody"
    row.branch = "main"
    row.prStatus = "open"
    row.prCI = "pass"

    // 1. Single-line mode renders inline PR icon with CI pass.
    cell.configure(
      row: row, details: [.pullRequest], owner: nil, muted: false, current: false,
      pressedColor: .clear, expanded: nil, onToggle: nil, collapseFamily: nil, moveUp: nil, moveDown: nil
    )
    let expectedPass = LodyPullRequestIcon.uiImage(status: "open", ci: "pass", traits: cell.traitCollection)
    XCTAssertTrue(cell.inlinePRView?.image === expectedPass)
    XCTAssertEqual(cell.inlinePRView?.isHidden, false)

    // 2. Switch to double-line mode while CI transitions to fail.
    row.prCI = "fail"
    cell.configure(
      row: row, details: [.project, .pullRequest], owner: nil, muted: false, current: false,
      pressedColor: .clear, expanded: nil, onToggle: nil, collapseFamily: nil, moveUp: nil, moveDown: nil
    )
    let expectedFail = LodyPullRequestIcon.uiImage(status: "open", ci: "fail", traits: cell.traitCollection)
    XCTAssertTrue(cell.detailPRView?.image === expectedFail)
    XCTAssertEqual(cell.detailPRView?.isHidden, false)

    // 3. Switch back to single-line mode with CI still fail: inlinePRView must NOT show stale pass icon.
    cell.configure(
      row: row, details: [.pullRequest], owner: nil, muted: false, current: false,
      pressedColor: .clear, expanded: nil, onToggle: nil, collapseFamily: nil, moveUp: nil, moveDown: nil
    )
    XCTAssertTrue(cell.inlinePRView?.image === expectedFail)
    XCTAssertFalse(cell.inlinePRView?.image === expectedPass)
    XCTAssertEqual(cell.inlinePRView?.isHidden, false)
  }

  func testOpenerStaysPutWhileItsFamilyFoldsAndUnfolds() {
    var row = LodyListRow()
    row.id = "opener"
    row.title = "Opener"
    row.treeParent = true
    row.childCount = 2
    let cell = ChatListSessionCell(frame: CGRect(x: 0, y: 0, width: 375, height: 100))
    func layout(expanded: Bool, height: CGFloat? = nil) -> CGFloat {
      cell.configure(
        row: row, details: [], owner: nil, muted: false, current: false,
        pressedColor: .clear, expanded: expanded, onToggle: {}, collapseFamily: nil, moveUp: nil, moveDown: nil
      )
      cell.frame.size.height = height ?? cell.sizeThatFits(CGSize(width: 375, height: 0)).height
      cell.setNeedsLayout()
      cell.layoutIfNeeded()
      cell.contentView.layoutIfNeeded()
      return cell.titleLabel.convert(cell.titleLabel.bounds, to: cell).minY
    }

    let folded = layout(expanded: false)
    let foldedHeight = cell.frame.height
    let unfolded = layout(expanded: true)
    let unfoldedHeight = cell.frame.height
    XCTAssertGreaterThan(foldedHeight, unfoldedHeight)
    XCTAssertEqual(folded, unfolded)
    // The cell keeps its old height when the change starts; the title must not move with it.
    XCTAssertEqual(layout(expanded: true, height: foldedHeight), unfolded)
    XCTAssertEqual(layout(expanded: false, height: unfoldedHeight), folded)
  }

  func testInboxProjectIndexScrubAndVoiceOverUpdateSelectionHighlightAndValue() {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
    let scroll = UIScrollView(frame: window.bounds)
    scroll.contentSize = CGSize(width: 393, height: 2400)
    let index = InboxProjectIndex(scroll: scroll)
    index.frame = window.bounds
    window.addSubview(scroll)
    window.addSubview(index)
    window.makeKeyAndVisible()

    var selectedIDs: [String] = []
    index.jump = { selectedIDs.append($0) }
    index.update([
      .init(id: "p1", title: "Alpha", symbol: "A", tint: ""),
      .init(id: "p2", title: "Beta", symbol: "B", tint: ""),
      .init(id: "p3", title: "Gamma", symbol: "G", tint: ""),
    ])
    index.refresh(current: "p1")
    index.setScrolling(true)

    let firstY = index.selection.frame.midY
    XCTAssertEqual(index.accessibilityValue, "Alpha")

    // Scrub across fixed geometry: highlight frame and VoiceOver value must advance on each scrub.
    let railFrame = index.rail
    index.begin(at: railFrame.minY + 12 + 24)
    index.scrub(at: railFrame.minY + 12 + 48 + 24)
    let secondY = index.selection.frame.midY
    XCTAssertEqual(selectedIDs.last, "p2")
    XCTAssertEqual(index.accessibilityValue, "Beta")
    XCTAssertGreaterThan(secondY, firstY)

    index.scrub(at: railFrame.maxY)
    let thirdY = index.selection.frame.midY
    XCTAssertEqual(selectedIDs.last, "p3")
    XCTAssertEqual(index.accessibilityValue, "Gamma")
    XCTAssertGreaterThan(thirdY, secondY)
    index.endTouch()

    // VoiceOver decrement/increment must also update selection highlight and accessibilityValue.
    index.accessibilityDecrement()
    XCTAssertEqual(selectedIDs.last, "p2")
    XCTAssertEqual(index.accessibilityValue, "Beta")
    XCTAssertEqual(index.selection.frame.midY, secondY, accuracy: 0.5)

    index.accessibilityIncrement()
    XCTAssertEqual(selectedIDs.last, "p3")
    XCTAssertEqual(index.accessibilityValue, "Gamma")
    XCTAssertEqual(index.selection.frame.midY, thirdY, accuracy: 0.5)
  }

  func testChatListViewWillDisplayReconcilesStalePrefetchedCellAndSharedFoldsDoNotClobber() async throws {
    let keys = ["homeCollapsedGroups", "homeExpandedGroups", "homeFoldedOpeners"]
    let saved = Dictionary(uniqueKeysWithValues: keys.map { ($0, UserDefaults.standard.object(forKey: $0)) })
    defer {
      for (key, value) in saved {
        if let value { UserDefaults.standard.set(value, forKey: key) }
        else { UserDefaults.standard.removeObject(forKey: key) }
      }
    }
    for key in keys { UserDefaults.standard.removeObject(forKey: key) }

    // 1. Two independent ChatListView instances toggling unrelated keys must not overwrite each other.
    let listA = ChatListView(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
    let listB = ChatListView(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
    listA.folds.toggleGroup("later")
    listB.folds.toggleOpener("session-opener-1")
    try await Task.sleep(nanoseconds: 50_000_000)
    XCTAssertFalse(listA.folds.isGroupCollapsed("later"))
    XCTAssertFalse(listB.folds.isGroupCollapsed("later"))
    XCTAssertTrue(listA.folds.isOpenerFolded("session-opener-1"))
    XCTAssertTrue(listB.folds.isOpenerFolded("session-opener-1"))
    XCTAssertEqual(UserDefaults.standard.stringArray(forKey: "homeExpandedGroups"), ["later"])
    XCTAssertEqual(UserDefaults.standard.stringArray(forKey: "homeFoldedOpeners"), ["session-opener-1"])

    // 2. A prefetched cell with a stale boundItemVersion is reconfigured when willDisplay fires.
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
    window.addSubview(listA)
    window.makeKeyAndVisible()

    var row = LodyListRow()
    row.id = "s-prefetch"
    row.title = "Old Title"
    row.place = "Lody"
    row.value = "1m"
    listA.setSections([LodyListSection(id: "sec-1", header: "Today", rows: [row])])
    listA.layoutIfNeeded()

    let indexPath = IndexPath(item: 0, section: 0)
    let prefetchedCell = ChatListSessionCell(frame: CGRect(x: 0, y: 0, width: 393, height: 64))
    prefetchedCell.configure(
      row: row, details: .defaults, owner: nil, muted: false, current: false,
      pressedColor: .clear, expanded: nil, onToggle: nil, collapseFamily: nil, moveUp: nil, moveDown: nil
    )
    prefetchedCell.boundItemVersion = -1

    row.title = "Fresh Title"
    row.value = "2m"
    listA.setSections([LodyListSection(id: "sec-1", header: "Today", rows: [row])])
    listA.collectionView(listA.collection, willDisplay: prefetchedCell, forItemAt: indexPath)
    XCTAssertEqual(prefetchedCell.titleLabel.text, "Fresh Title")
  }

  func testLockedBoundedCacheEvictsFIFOInsteadOfWipingAllEntries() {
    let cache = LockedBoundedCache<String, Int>(limit: 3)
    cache.set(1, for: "a")
    cache.set(2, for: "b")
    cache.set(3, for: "c")
    cache.set(4, for: "d")

    XCTAssertNil(cache.value(for: "a"))
    XCTAssertEqual(cache.value(for: "b"), 2)
    XCTAssertEqual(cache.value(for: "c"), 3)
    XCTAssertEqual(cache.value(for: "d"), 4)
  }

  func testLocalStoreSingleQueryCatalogReadAndSearchInbox() throws {
    let (store, dir) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let ws = "ws-catalog-range-\(UUID().uuidString)"
    try WorkspaceModePins.shared.observe(ws, mode: .plaintext)
    let key = "catalog:user-1:\(ws)"

    let rows = CatalogRows(
      metadata: [CatalogRow(json: #"{"machineIds":["m1"],"machineNames":{"m1":"Mac"}}"#)],
      projects: [
        CatalogRow(json: #"{"id":"p1","name":"Alpha","rootPath":"/tmp/alpha"}"#),
        CatalogRow(json: #"{"id":"p2","name":"Beta","rootPath":"/tmp/beta"}"#),
      ],
      sessions: [
        CatalogRow(json: #"{"id":"s1","title":"Fix sync","projectId":"p1","createdAt":"2026-04-01T12:00:00.000Z"}"#),
        CatalogRow(json: #"{"id":"s2","title":"Other","projectId":"p2","branchName":"feat/alpha","createdAt":"2026-04-02T12:00:00Z"}"#),
      ],
      syncedAt: 1_700_000_000_000,
      nowMs: nil
    )
    try store.writeCatalog(key, rows, generation: store.generation)
    let restored = try XCTUnwrap(store.read(key))
    let catalog = try XCTUnwrap(SessionCatalog.decode(saved: Data(restored.utf8)))
    XCTAssertEqual(catalog.projects.map(\.id), ["p1", "p2"])
    XCTAssertEqual(catalog.sessions.map(\.id), ["s1", "s2"])

    // Verify cached createdAtMs matches and preserves Equatable parity with constructed SessionItem.
    let decodedS1 = try XCTUnwrap(catalog.session("s1"))
    XCTAssertTrue(decodedS1.activityAt.isFinite)
    let constructedS1 = SessionItem(id: "s1", title: "Fix sync", projectId: "p1", createdAt: "2026-04-01T12:00:00.000Z")
    XCTAssertEqual(decodedS1, constructedS1)
    XCTAssertEqual(decodedS1.activityAt, constructedS1.activityAt)

    // Verify searchInbox resolves projects via O(1) dictionary lookup.
    let search = try store.searchInbox(userID: "user-1", workspaceID: ws, query: "Alpha")
    let matchedProjects = search["projectIds"] as? [String] ?? []
    let matchedSessions = (search["sessions"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
    XCTAssertEqual(matchedProjects, ["p1"])
    XCTAssertEqual(Set(matchedSessions), ["s1", "s2"])
  }

  func testCatalogReplacesAndMovesTextAndCompressedRowsInOneTransaction() throws {
    let (store, dir) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }
    let workspace = "ws-reuse-\(UUID().uuidString)"
    try WorkspaceModePins.shared.observe(workspace, mode: .plaintext)
    let key = "catalog:u:\(workspace)"
    let small = CatalogRow(json: #"{"id":"small"}"#)
    let large = CatalogRow(json: #"{"id":"long","title":"\#(String(repeating: "a", count: 16384))"}"#)
    let other = CatalogRow(json: #"{"id":"other"}"#)
    let meta = CatalogRow(json: #"{"machineIds":[]}"#)
    for sessions in [[small, large, other], [large, small], [other], []] {
      let rows = CatalogRows(metadata: [meta], projects: [], sessions: sessions, syncedAt: 123, nowMs: nil)
      try store.writeCatalog(key, rows, generation: store.generation)
      XCTAssertEqual(try store.read(key), rows.saved(json: \.json))
      XCTAssertEqual(try store.keys(withPrefix: "catalog-row:u:\(workspace):").count, sessions.count + 1)
    }
  }

  func testSessionRelationsHasRelationsMatchesTree() {
    let standalone = SessionItem(id: "solo", title: "Solo")
    let root = SessionItem(id: "root", title: "Root")
    let tab = SessionItem(id: "tab", title: "Tab", parentSessionId: "root")
    let opened = SessionItem(id: "opened", title: "Opened", openedBySessionId: "root")
    let sessions = [standalone, root, tab, opened]

    for current in sessions {
      let tree = SessionRelations.tree(sessions: sessions, current: current.id)
      XCTAssertEqual(
        SessionRelations.hasRelations(sessions: sessions, current: current.id),
        tree.hasRelations,
        "hasRelations mismatch for \(current.id)"
      )
    }
    XCTAssertFalse(SessionRelations.hasRelations(sessions: sessions, current: standalone.id))
    XCTAssertTrue(SessionRelations.hasRelations(sessions: sessions, current: root.id))
    XCTAssertTrue(SessionRelations.hasRelations(sessions: sessions, current: opened.id))
  }

  func testCatalogPublishedLookupRawSessionIsO1() {
    final class Counter: @unchecked Sendable {
      private let lock = NSLock()
      private var count = 0
      func increment() { lock.withLock { count += 1 } }
      var value: Int { lock.withLock { count } }
    }
    let published = CatalogPublished()
    let rawInvocations = Counter()
    _ = published.set(
      "{}",
      catalog: {
        rawInvocations.increment()
        return #"{"catalog":{"sessions":[]}}"#
      },
      sessionRaw: { id in id == "s1" ? #"{"id":"s1","title":"Fast"}"# : nil }
    )
    XCTAssertEqual(published.lookupRawSession("s1"), .some(#"{"id":"s1","title":"Fast"}"#))
    XCTAssertEqual(published.lookupRawSession("missing"), .some(nil))
    XCTAssertEqual(rawInvocations.value, 0)
  }

  func testCatalogPublishedSettingsProjectionAvoidsRawSerialization() {
    final class Counter: @unchecked Sendable {
      private let lock = NSLock()
      private var count = 0
      func increment() { lock.withLock { count += 1 } }
      var value: Int { lock.withLock { count } }
    }
    let published = CatalogPublished()
    let rawInvocations = Counter()
    let usage = AgentUsage(
      configs: [AgentUsageConfig(id: "cfg-1", name: "Claude", provider: "claude", eligible: true)],
      quotas: []
    )
    let projection = CatalogPublished.SettingsProjection(
      workspace: SettingsWorkspace(
        userId: "u1",
        workspaceId: "ws1",
        connected: true,
        presence: SettingsMachinePresence(state: "live", onlineMachineIds: ["m1"]),
        catalog: SettingsCatalog(
          projects: [SettingsProject(id: "m1:local:/repo", machineId: "m1", name: "repo", rootPath: "/repo")],
          machineNames: ["m1": "Mac"],
          machineOs: ["m1": "darwin"],
          machineOwners: ["m1": "u1"],
          sessionCounts: ["m1:local:/repo": 3]
        )
      ),
      agentUsage: ["m1": usage]
    )
    _ = published.set(
      #"{"userId":"u1","workspaceId":"ws1","connected":true}"#,
      catalog: {
        rawInvocations.increment()
        return #"{"catalog":{"projects":[],"sessions":[],"machineIds":[]}}"#
      },
      settings: projection
    )
    for _ in 0..<5 {
      let current = published.settings
      XCTAssertEqual(current.workspace.userId, "u1")
      XCTAssertEqual(current.workspace.workspaceId, "ws1")
      XCTAssertEqual(current.workspace.catalog.sessionCounts["m1:local:/repo"], 3)
      XCTAssertEqual(current.agentUsage["m1"]?.configs.first?.name, "Claude")
    }
    XCTAssertEqual(rawInvocations.value, 0)

    // Without pre-seeded settings, CatalogPublished decodes once lazily and caches across reads.
    let fallbackInvocations = Counter()
    _ = published.set(
      #"{"userId":"u2","workspaceId":"ws2","connected":true}"#,
      catalog: {
        fallbackInvocations.increment()
        return #"{"catalog":{"projects":[],"sessions":[],"machineIds":["m2"],"machineNames":{"m2":"Box"},"agentUsage":{"m2":{"configs":[{"id":"c2","name":"Codex","provider":"codex","eligible":true}],"quotas":[]}}}}"#
      }
    )
    XCTAssertEqual(published.settings.workspace.catalog.machineNames["m2"], "Box")
    XCTAssertEqual(published.settings.agentUsage["m2"]?.configs.first?.name, "Codex")
    XCTAssertEqual(fallbackInvocations.value, 1)
  }

  private func commit(
    _ delta: inout CatalogDelta, revision: Int, at time: Int, nowMs: Double? = nil,
    table: RuntimeContract.CatalogDeltaEventTable, runs: [CatalogDelta.Run]
  ) throws -> CatalogDelta.Update {
    _ = delta.receive(.frame(.init(
      revision: revision, baseRevision: revision - 1, nowMs: nowMs, index: 0, total: 1, table: table, runs: runs
    )), at: time)
    guard case .committed(let update?) = delta.receive(.synced(revision), at: time) else {
      throw CatalogDelta.Failure.gap
    }
    return update
  }

  func testCatalogSharedLayoutMatchesSavedRowsAcrossUpdatesAndGaps() throws {
    var delta = CatalogDelta()
    let start = #"{"statusView":{"mine":"#
    let separator = #","team":"#
    let tail = #","sectionsLoaded":false,"parents":{"child":"a"}},"machineIds":["m"]}"#
    let layout = [#"{"focus":["#, #"{"id":"a","tier":"focus","canManage":true},"bad"]}"#]
    let baseline = [start] + layout + [separator] + layout + [tail]
    for (i, table) in [RuntimeContract.CatalogDeltaEventTable.metadata, .projects, .sessions].enumerated() {
      _ = delta.receive(.frame(.init(
        revision: 1, baseRevision: 0, nowMs: 42, index: i, total: 3, table: table,
        runs: i == 0 ? [.insert(.init(rows: baseline))] : []
      )), at: 100)
    }
    guard case .committed(let first?) = delta.receive(.synced(1), at: 100) else {
      return XCTFail("Expected matching layouts")
    }
    XCTAssertEqual(first.rows.metadata.map(\.json), baseline)
    XCTAssertEqual(first.catalog, SessionCatalog.decode(saved: Data(first.saved().utf8)))
    XCTAssertEqual(first.catalog.statusView?.mine.focus.map(\.id), ["a"])
    XCTAssertEqual(first.catalog.statusView?.team.focus.first?.canManage, true)
    XCTAssertEqual(first.catalog.statusView?.parents, ["child": "a"])
    XCTAssertEqual(first.catalog.statusView?.nowMs, 42)
    XCTAssertEqual(first.catalog.statusView?.receivedAt, 100)
    XCTAssertEqual(first.catalog.statusView?.sectionsLoaded, false)

    // A failed revision must not advance the baseline used by a later copy.
    _ = delta.receive(.frame(.init(
      revision: 2, baseRevision: 1, index: 0, total: 1, table: .metadata,
      runs: [.copy(.init(source: 0, count: 6)), .insert(.init(rows: ["!}"]))]
    )), at: 200)
    guard case .gap = delta.receive(.synced(2), at: 200) else { return XCTFail("Invalid tail") }
    let second = try commit(
      &delta, revision: 2, at: 300, nowMs: 43, table: .metadata,
      runs: [
        .copy(.init(source: 0, count: 5)),
        .insert(.init(rows: [layout[1].replacingOccurrences(of: "true", with: "false")])),
        .copy(.init(source: 6, count: 1)),
      ]
    )
    XCTAssertEqual(second.catalog, SessionCatalog.decode(saved: Data(second.saved().utf8)))
    XCTAssertEqual(second.catalog.statusView?.mine.focus.first?.canManage, true)
    XCTAssertEqual(second.catalog.statusView?.team.focus.first?.canManage, false)
    XCTAssertEqual(second.rows.metadata[6].id, first.rows.metadata[6].id)
    XCTAssertNotEqual(second.rows.metadata[5].id, first.rows.metadata[5].id)
    XCTAssertEqual(first.catalog.statusView?.team.focus.first?.canManage, true)
    XCTAssertTrue(second.listChanged)

    // Only the quota changes. The two scopes are *different*, and both
    // must survive a prefix copy with their own permissions and a new clock.
    let usageTail = tail.dropLast() + #","agentUsage":{"m":{"configs":[],"quotas":[]}}}"#
    let third = try commit(
      &delta, revision: 3, at: 400, nowMs: 55, table: .metadata,
      runs: [.copy(.init(source: 0, count: 6)), .insert(.init(rows: [String(usageTail)]))]
    )
    XCTAssertFalse(third.listChanged)
    XCTAssertNotNil(third.agentUsage["m"])
    XCTAssertEqual(third.catalog.statusView?.mine.focus.first?.canManage, true)
    XCTAssertEqual(third.catalog.statusView?.team.focus.first?.canManage, false)
    XCTAssertEqual(third.catalog.statusView?.nowMs, 55)
    XCTAssertEqual(third.catalog.statusView?.receivedAt, 400)
    XCTAssertEqual(third.catalog, SessionCatalog.decode(saved: Data(third.saved().utf8)))
    let changedTail = String(usageTail).replacingOccurrences(of: "false", with: "true")
    let fourth = try commit(
      &delta, revision: 4, at: 500, nowMs: 60, table: .metadata,
      runs: [.copy(.init(source: 0, count: 6)), .insert(.init(rows: [changedTail]))]
    )
    XCTAssertTrue(fourth.listChanged)
    XCTAssertEqual(fourth.catalog.statusView?.sectionsLoaded, true)
    XCTAssertEqual(fourth.catalog, SessionCatalog.decode(saved: Data(fourth.saved().utf8)))
  }

  func testCatalogDeltaProjectsSettingsAndFlagsSessionOnlyUpdates() throws {
    var delta = CatalogDelta()
    let metadataRow = #"{"machineIds":["m1"],"machineNames":{"m1":"Mac"},"machineOs":{"m1":"darwin"},"machineOwners":{"m1":"u1"},"agentUsage":{"m1":{"configs":[{"id":"cfg1","name":"Claude","provider":"claude","eligible":true}],"quotas":[]}}}"#
    let projectRow = #"{"id":"m1:local:/app","machineId":"m1","name":"app","rootPath":"/app"}"#
    let session1 = #"{"id":"s1","title":"One","projectId":"m1:local:/app","archived":false}"#
    let session2 = #"{"id":"s2","title":"Archived","projectId":"m1:local:/app","archived":true}"#

    let baselineFrames: [(RuntimeContract.CatalogDeltaEventTable, [String])] = [
      (.metadata, [metadataRow]),
      (.projects, [projectRow]),
      (.sessions, [session1, session2]),
    ]
    for (index, entry) in baselineFrames.enumerated() {
      _ = delta.receive(.frame(.init(
        revision: 1,
        baseRevision: 0,
        index: index,
        total: baselineFrames.count,
        table: entry.0,
        runs: [.insert(.init(rows: entry.1))]
      )), at: 1_000)
    }
    guard case .committed(let first?) = delta.receive(.synced(1), at: 1_000) else {
      return XCTFail("Expected baseline commit")
    }
    XCTAssertEqual(first.optionsChange, .configuration)
    XCTAssertEqual(first.settingsCatalog.machineNames["m1"], "Mac")
    XCTAssertEqual(first.settingsCatalog.machineOwners["m1"], "u1")
    XCTAssertEqual(first.settingsCatalog.projects.map(\.id), ["m1:local:/app"])
    XCTAssertEqual(first.settingsCatalog.sessionCounts["m1:local:/app"], 1)
    XCTAssertEqual(first.agentUsage["m1"]?.configs.first?.name, "Claude")

    // Session-only incremental update keeps metadata/agentUsage, updates sessionCounts, and does not trigger creationOptionsChanged.
    let session3 = #"{"id":"s3","title":"Two","projectId":"m1:local:/app","archived":false}"#
    let second = try commit(
      &delta, revision: 2, at: 2_000, table: .sessions,
      runs: [.copy(.init(source: 0, count: 2)), .insert(.init(rows: [session3]))]
    )
    XCTAssertEqual(second.sessionWatermarks, second.catalog.sessionWatermarks)
    XCTAssertTrue(second.sessionWatermarks["s2"]?.archived == true)
    XCTAssertEqual(second.optionsChange, .unchanged)
    XCTAssertEqual(second.settingsCatalog.sessionCounts["m1:local:/app"], 2)
    XCTAssertEqual(second.settingsCatalog.machineOwners["m1"], "u1")
    XCTAssertEqual(second.agentUsage["m1"]?.configs.first?.name, "Claude")

    // Metadata update that only changes statusView (e.g. lastMessageAt / unread layout) must NOT trigger creationOptionsChanged.
    let statusViewMetadata = #"{"machineIds":["m1"],"machineNames":{"m1":"Mac"},"machineOs":{"m1":"darwin"},"machineOwners":{"m1":"u1"},"agentUsage":{"m1":{"configs":[{"id":"cfg1","name":"Claude","provider":"claude","eligible":true}],"quotas":[]}},"statusView":{"team":{"pinned":[],"focus":[{"id":"s3","tier":"focus"},{"id":"s1","tier":"focus"}],"later":[],"settled":[]},"mine":{"pinned":[],"focus":[{"id":"s3","tier":"focus"},{"id":"s1","tier":"focus"}],"later":[],"settled":[]},"parents":{}}}"#
    let third = try commit(
      &delta, revision: 3, at: 3_000, table: .metadata,
      runs: [.insert(.init(rows: [statusViewMetadata]))]
    )
    XCTAssertEqual(third.catalog.statusView?.team.focus.map(\.id), ["s3", "s1"])
    XCTAssertEqual(third.sessionWatermarks, second.sessionWatermarks)
    XCTAssertEqual(third.optionsChange, .unchanged)

    // Metadata update that changes machine/agentUsage fields MUST trigger creationOptionsChanged.
    let renamedMachineMetadata = #"{"machineIds":["m1"],"machineNames":{"m1":"Mac Studio"},"machineOs":{"m1":"darwin"},"machineOwners":{"m1":"u1"},"agentUsage":{"m1":{"configs":[{"id":"cfg1","name":"Claude","provider":"claude","eligible":true}],"quotas":[]}}}"#
    let fourth = try commit(
      &delta, revision: 4, at: 4_000, table: .metadata,
      runs: [.insert(.init(rows: [renamedMachineMetadata]))]
    )
    XCTAssertEqual(fourth.optionsChange, .configuration)
    XCTAssertEqual(fourth.catalog.preparedIndex.value?.positions, ["s1": 0, "s2": 1, "s3": 2])
    let quotaOnly = renamedMachineMetadata.replacingOccurrences(
      of: #""quotas":[]"#,
      with: #""quotas":[{"id":"q","provider":"claude","windows":[]}]"#
    )
    let fifth = try commit(
      &delta, revision: 5, at: 5_000, table: .metadata,
      runs: [.insert(.init(rows: [quotaOnly]))]
    )
    XCTAssertEqual(fifth.optionsChange, .usageOnly)
    XCTAssertFalse(fifth.listChanged)
    XCTAssertEqual(fifth.agentUsage["m1"]?.quotas.first?.id, "q")

    // A same-position edit can share positions, but it must read the new
    // content. A subsequent reorder must refresh every position.
    let renamed = session1.replacingOccurrences(of: "One", with: "Renamed")
      .replacingOccurrences(of: "}", with: #","latestUserMsgId":"send-6","status":"running"}"#)
    let sixth = try commit(
      &delta, revision: 6, at: 6_000, table: .sessions,
      runs: [.insert(.init(rows: [renamed])), .copy(.init(source: 1, count: 2))]
    )
    let input = InboxSections.HomeInput(sixth.catalog, layout: nil, filter: HomeChatFilter())
    XCTAssertEqual(input.sessions["s1"]?.title, "Renamed")
    XCTAssertEqual(fifth.catalog.preparedIndex.value?.activityPositions, IndexSet())
    XCTAssertEqual(sixth.catalog.preparedIndex.value?.activityPositions, IndexSet(integer: 0))
    XCTAssertEqual(sixth.sessionRawById["s1"], renamed)
    XCTAssertTrue(sixth.listChanged)
    XCTAssertEqual(sixth.rows.sessions[0].json, renamed)
    XCTAssertEqual(fifth.rows.sessions[0].json, session1)
    XCTAssertEqual(sixth.sessionWatermarks["s1"]?.latestUserMsgId, "send-6")
    XCTAssertEqual(sixth.rows.sessions[1].id, fifth.rows.sessions[1].id)
    XCTAssertNotEqual(sixth.rows.sessions[0].id, fifth.rows.sessions[0].id)
    XCTAssertEqual(fifth.sessionRawById["s1"], session1)
    XCTAssertNil(fifth.sessionWatermarks["s1"]?.latestUserMsgId)
    let seventh = try commit(
      &delta, revision: 7, at: 7_000, table: .sessions,
      runs: [.copy(.init(source: 1, count: 2)), .copy(.init(source: 0, count: 1))]
    )
    XCTAssertEqual(seventh.catalog.preparedIndex.value?.activityPositions, IndexSet(integer: 2))
    XCTAssertEqual(seventh.catalog.preparedIndex.value?.positions, ["s2": 0, "s3": 1, "s1": 2])
    XCTAssertEqual(sixth.catalog.preparedIndex.value?.positions["s1"], 0)
    XCTAssertEqual(fourth.settingsCatalog.machineNames["m1"], "Mac Studio")

    let moved = renamed.replacingOccurrences(of: "m1:local:/app", with: "m1:local:/other")
    let eighth = try commit(
      &delta, revision: 8, at: 8_000, table: .sessions,
      runs: [.copy(.init(source: 0, count: 2)), .insert(.init(rows: [moved]))]
    )
    XCTAssertEqual(eighth.settingsCatalog.sessionCounts, ["m1:local:/app": 1, "m1:local:/other": 1])
    XCTAssertEqual(eighth.sessionWatermarks, eighth.catalog.sessionWatermarks)
    XCTAssertEqual(eighth.sessionRawById["s1"], moved)

    // Single-pass SavedCatalogDigest decodes repos, watermarks, settingsCatalog, and agentUsage.
    let digest = SavedCatalogDigest.decode(fourth.saved())
    XCTAssertEqual(digest?.syncedAt, 4_000)
    XCTAssertEqual(digest?.settingsCatalog.machineNames["m1"], "Mac Studio")
    XCTAssertEqual(digest?.settingsCatalog.machineOwners["m1"], "u1")
    XCTAssertEqual(digest?.settingsCatalog.projects.map(\.id), ["m1:local:/app"])
    XCTAssertEqual(digest?.settingsCatalog.sessionCounts["m1:local:/app"], 2)
    XCTAssertEqual(digest?.agentUsage["m1"]?.configs.first?.name, "Claude")
  }

  func testDirectoryTabsProjectionMatchesRootOpenClosedAndGuardsCycles() {
    let root = SessionItem(id: "root", title: "Root", createdAt: "2026-01-01T00:00:00Z", machineId: "m1")
    let tabOpen = SessionItem(id: "t1", title: "Tab 1", createdAt: "2026-01-02T00:00:00Z", parentSessionId: "root", machineId: "m1")
    let tabNested = SessionItem(id: "t2", title: "Tab 2", createdAt: "2026-01-03T00:00:00Z", parentSessionId: "t1", machineId: "m1")
    let tabClosed = SessionItem(id: "t3", title: "Closed", isTabClosed: true, createdAt: "2026-01-04T00:00:00Z", parentSessionId: "root", machineId: "m1")
    let tabArchived = SessionItem(id: "t4", title: "Archived", archived: true, createdAt: "2026-01-05T00:00:00Z", parentSessionId: "root", machineId: "m1")
    let tabSidePanel = SessionItem(id: "t5", title: "Side", createdAt: "2026-01-06T00:00:00Z", childSessionPlacement: "side-panel", parentSessionId: "root", machineId: "m1")
    let tabOtherMachine = SessionItem(id: "t6", title: "Other", createdAt: "2026-01-07T00:00:00Z", parentSessionId: "root", machineId: "m2")
    let cycleA = SessionItem(id: "ca", title: "Cycle A", parentSessionId: "cb", machineId: "m1")
    let cycleB = SessionItem(id: "cb", title: "Cycle B", parentSessionId: "ca", machineId: "m1")

    let all = [tabNested, tabClosed, tabArchived, tabSidePanel, tabOtherMachine, root, tabOpen, cycleA, cycleB]
    let projection = DirectoryTabs.project(current: tabNested, all: all)
    XCTAssertEqual(projection.rootId, "root")
    XCTAssertEqual(projection.open.map(\.id), ["root", "t1", "t2"])
    XCTAssertEqual(projection.closed.map(\.id), ["t3"])
    XCTAssertEqual(DirectoryTabs.root(tabNested, all: all), "root")
    XCTAssertEqual(DirectoryTabs.root(root, all: all), "root")
    XCTAssertEqual(DirectoryTabs.sessions(current: tabNested, all: all), projection.open)
    XCTAssertEqual(DirectoryTabs.closed(current: tabNested, all: all), projection.closed)
    XCTAssertEqual(DirectoryTabs.root(cycleA, all: all), "ca")
  }

  func testProcessTerminatedQuarantinesCrashingSessionAndKeepsRuntimeAvailable() async throws {
    let (store, dir) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let ws = "ws-quarantine-\(UUID().uuidString)"
    try WorkspaceModePins.shared.observe(ws, mode: .plaintext)

    let runtime = DataRuntime(localStore: store, preferredBackend: .webview)
    runtime.backgroundProbe = true
    runtime.start(workspace: ws, owner: "owner-1", userId: "user-1")
    defer { runtime.stop() }

    var emittedOverflowSessions: [String] = []
    let token = NotificationCenter.default.addObserver(forName: .lodyDataRuntimeEvent, object: runtime, queue: .main) { note in
      guard let sid = note.userInfo?["sessionId"] as? String,
            let payload = note.userInfo?["session"] as? String,
            payload == #"{"v":1,"overflow":true}"# else { return }
      MainActor.assumeIsolated { emittedOverflowSessions.append(sid) }
    }
    defer { NotificationCenter.default.removeObserver(token) }

    // Open s-huge; first crash allows one retry without quarantining.
    runtime.openSession("s-huge")
    runtime.recover("process_terminated")
    XCTAssertFalse(runtime.quarantinedSessions.contains("s-huge"))
    XCTAssertEqual(runtime.phase, "starting")
    XCTAssertTrue(runtime.retainedSessions.isEmpty)

    // Second consecutive crash before s-huge reaches live quarantines only s-huge and rebuilds cleanly.
    runtime.recover("process_terminated")
    XCTAssertTrue(runtime.quarantinedSessions.contains("s-huge"))
    XCTAssertEqual(runtime.phase, "starting")
    XCTAssertEqual(emittedOverflowSessions, ["s-huge"])

    // ensureSession rejects quarantined session immediately with non-retryable session_limit.
    do {
      try await runtime.ensureSession("s-huge")
      XCTFail("Expected quarantined session to reject ensureSession")
    } catch let failure as RuntimeFailure {
      XCTAssertEqual(failure.code, "session_limit")
      XCTAssertFalse(failure.retryable)
    }

    // Re-opening quarantined s-huge emits overflow without crashing; closing clears sessionId.
    runtime.closeSession("s-huge")
    runtime.openSession("s-huge")
    XCTAssertEqual(emittedOverflowSessions, ["s-huge", "s-huge"])
    runtime.closeSession("s-huge")

    // A healthy session that reached live is NOT blamed when an unrelated process_terminated occurs.
    runtime.openSession("s-good")
    runtime.receiveSession("s-good", session: #"{"v":1,"status":"live","entries":[]}"#, synced: true, work: nil, active: true)
    runtime.recover("process_terminated")
    runtime.recover("process_terminated")
    XCTAssertFalse(runtime.quarantinedSessions.contains("s-good"))
  }
}
