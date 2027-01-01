import Foundation
import XCTest
@testable import LodyKit

final class WorkspaceModeTests: XCTestCase {
  func testModeQueriesKeepEncryptedWorkspacesAndFailClosedForUnknown() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("pins.json")
    var api = AuthAPI()
    api.modePins = WorkspaceModePins(file: file)
    api.transport = Self.transport(listedEncryption: true, failUnknown: true)
    let account = try await api.account(token: "synthetic-session")
    XCTAssertEqual(account.workspaces.map(\.contentMode), [.e2ee, .unknown, .plaintext])
    XCTAssertEqual(AuthAccount.decode(account.json)?.workspaces.map(\.contentMode), [.e2ee, .unknown, .plaintext])
    api.modePins = WorkspaceModePins(file: file)
    api.transport = Self.transport(listedEncryption: false, failUnknown: false)
    let refreshed = try await api.account(token: "synthetic-session")
    XCTAssertEqual(refreshed.workspaces.map(\.contentMode), [.e2ee, .plaintext, .plaintext])
  }

  @MainActor
  func testForegroundAndNetworkRecoveryReadWithoutASubscriptionFrame() async {
    let fence = AuthSession.SessionFence(accountId: "a", credential: "session", generation: 1, attempt: 1)
    let first = MembershipRefresh(fence: fence)
    var iterator = first.requests.makeAsyncIterator()
    let foreground: Void? = await iterator.next()
    XCTAssertNotNil(foreground)
    first.pathChanged(reachable: true)
    first.pathChanged(reachable: true)
    first.stop()
    let extra: Void? = await iterator.next()
    XCTAssertNil(extra, "A healthy path does not re-read the list")

    let resumed = MembershipRefresh(fence: fence)
    var resumedIterator = resumed.requests.makeAsyncIterator()
    let resume: Void? = await resumedIterator.next()
    XCTAssertNotNil(resume)
    resumed.pathChanged(reachable: false)
    resumed.pathChanged(reachable: true)
    let recovery: Void? = await resumedIterator.next()
    XCTAssertNotNil(recovery)
    resumed.invalidate()
    resumed.invalidate()
    resumed.stop()
    var pending = 0
    while await resumedIterator.next() != nil { pending += 1 }
    XCTAssertEqual(pending, 1)
  }

  @MainActor
  func testLateMembershipResponsesAreDiscardedAcrossForegroundAndAccountChanges() async {
    let fence = AuthSession.SessionFence(accountId: "a", credential: "session", generation: 1, attempt: 1)
    let old = MembershipRefresh(fence: fence)
    let current = MembershipRefresh(fence: fence)
    defer { old.stop(); current.stop() }
    XCTAssertTrue(current.isCurrent(current, fence: fence))
    XCTAssertFalse(old.isCurrent(nil, fence: fence))
    XCTAssertFalse(old.isCurrent(current, fence: fence))
    XCTAssertFalse(current.isCurrent(current, fence: .init(accountId: "b", credential: "other", generation: 2, attempt: 2)))
    XCTAssertFalse(current.isCurrent(current, fence: .init(accountId: "a", credential: "session", generation: 1, attempt: 2)))
    let task = Task { @MainActor in current.isCurrent(current, fence: fence) }
    task.cancel()
    let accepted = await task.value
    XCTAssertFalse(accepted)
  }

  func testSelfHostMembershipUsesAuthenticatedWSSOnlyOnLoopback() throws {
    typealias Socket = LoopbackMembershipSocket
    XCTAssertEqual(Socket.endpoint("https://127.0.0.1:15330")?.absoluteString, "wss://127.0.0.1:15330/api/1.33.1/sync")
    for other in ["https://convex.lody.ai", "https://localhost.example", "http://localhost", "https://user@localhost"] {
      XCTAssertNil(Socket.endpoint(other))
    }
    XCTAssertThrowsError(try Socket.handshake(token: ""))
    let messages = try Socket.handshake(token: "synthetic").map {
      try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
    }
    XCTAssertEqual(messages.compactMap { $0["type"] as? String }, ["Connect", "Authenticate", "ModifyQuerySet"])
    XCTAssertEqual(messages[1]["tokenType"] as? String, "User")
    XCTAssertEqual(messages[1]["value"] as? String, "synthetic")
    let queries = try XCTUnwrap(messages[2]["modifications"] as? [[String: Any]])
    XCTAssertEqual(queries.compactMap { $0["udfPath"] as? String }, ["auth:getMyWorkspaceMembershipFingerprint", "e2eeMembers:workspaces"])
    XCTAssertEqual(queries.compactMap { $0["queryId"] as? Int }, [0, 1])
  }

  func testSelfHostOnlyQueryChangesInvalidateMembership() throws {
    func invalidates(_ text: String) throws -> Bool {
      try LoopbackMembershipSocket.invalidates(Data(text.utf8))
    }
    XCTAssertFalse(try invalidates(#"{"type":"Ping"}"#))
    XCTAssertFalse(try invalidates(#"{"type":"Transition","modifications":[]}"#))
    XCTAssertTrue(try invalidates(#"{"type":"Transition","endVersion":{"identity":1,"querySet":1},"modifications":[{"type":"QueryUpdated","queryId":1,"value":[]}]}"#))
    XCTAssertTrue(try invalidates(#"{"type":"Transition","endVersion":{"identity":1,"querySet":1},"modifications":[{"type":"QueryUpdated","queryId":0,"value":""}]}"#))
    for frame in [
      #"{"type":"AuthError"}"#,
      #"{"type":"Transition","endVersion":{"identity":0,"querySet":1},"modifications":[{"type":"QueryUpdated","queryId":1,"value":[]}]}"#,
      #"{"type":"Transition","endVersion":{"identity":1,"querySet":1},"modifications":[{"type":"QueryUpdated","queryId":0,"value":null}]}"#,
      #"{"type":"Transition","endVersion":{"identity":1,"querySet":1},"modifications":[{"type":"QueryFailed","queryId":1}]}"#,
    ] { XCTAssertThrowsError(try invalidates(frame)) }
  }

  func testForegroundDirectoryRequiresBothMembershipSourcesForEncryptedRemoval() async throws {
    let secret = AuthWorkspace(id: "secret", name: "Private", slug: nil, image: nil, contentMode: .e2ee)
    for failure in ["organizations", "token", "malformed", "none"] {
      var api = AuthAPI()
      api.transport = { request in
        XCTAssertEqual(request.url?.scheme, "https")
        if request.url?.path == "/api/query" {
          XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-jwt")
          let reply = failure == "malformed" ? #"{"status":"success","value":[{}]}"# : #"{"status":"success","value":[]}"#
          return (Data(reply.utf8), 200)
        }
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic")
        if request.url?.path.hasSuffix("/convex/token") == true {
          return (Data(#"{"token":"synthetic-jwt"}"#.utf8), failure == "token" ? 401 : 200)
        }
        return (Data("[]".utf8), failure == "organizations" ? 503 : 200)
      }
      do {
        let rows = try await api.joinedWorkspaces(token: "synthetic", previous: [secret]).rows
        XCTAssertNotEqual(failure, "organizations")
        XCTAssertEqual(rows, failure == "none" ? [] : [secret])
      } catch {
        XCTAssertEqual(failure, "organizations")
      }
    }
  }

  @MainActor
  func testLongOutageDoesNotExhaustReconnectsAndSuccessResetsBackoff() {
    let retry = MembershipReconnect()
    XCTAssertEqual((0..<9).map { _ in retry.nextDelay() }, [1, 2, 4, 8, 16, 32, 60, 60, 60].map { .seconds($0) })
    retry.connected()
    XCTAssertEqual(retry.nextDelay(), .seconds(1))
  }

  func testMembershipSignalKeepsEmptyAccountAndCoalescesUpdatesDuringARead() async throws {
    let watch = WorkspaceMembershipWatch { "synthetic" }
    var iterator = watch.changes.makeAsyncIterator()
    watch.onUpdate(value: #""""#)
    let initial: Void? = try await iterator.next()
    XCTAssertNotNil(initial)
    watch.onUpdate(value: #""renamed""#)
    watch.onUpdate(value: #""new logo""#)
    let latest: Void? = try await iterator.next()
    XCTAssertNotNil(latest)
    watch.onUpdate(value: "null")
    watch.onError(message: "unavailable", value: nil)
    do {
      _ = try await iterator.next()
      XCTFail("An unauthenticated response must not invalidate the workspace list")
    } catch WorkspaceMembershipWatch.Failure.unavailable {}
  }

  func testJoinedWorkspacesRefreshesMetadataAndMembershipWithoutRecheckingKnownPlaintext() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    var api = AuthAPI()
    api.modePins = WorkspaceModePins(file: directory.appendingPathComponent("pins.json"))
    try api.modePins.observe("known", mode: .plaintext)
    let previous = ["known", "left"].map {
      AuthWorkspace(id: $0, name: "Old", slug: nil, image: nil, contentMode: .plaintext)
    }
    api.transport = { request in
      switch request.url?.path {
      case "/api/auth/organization/list":
        return (Data(#"[{"id":"known","name":"Renamed","slug":"new","logo":"https://example.org/icon"},{"id":"known","name":"Duplicate"},{"id":"joined","name":"New"}]"#.utf8), 200)
      case "/api/auth/convex/token": return (Data(#"{"token":"test"}"#.utf8), 200)
      default:
        let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
        if body["path"] as? String == "e2eeMembers:workspaces" {
          return (Data(#"{"status":"success","value":[{"id":"encrypted","name":"Secret","logo":"https://example.org/secret"}]}"#.utf8), 200)
        }
        XCTAssertEqual((body["args"] as? [[String: String]])?.first?["workspaceId"], "joined")
        return (Data(#"{"status":"success","value":{"workspaceId":"joined","admission":"legacy-unclassified"}}"#.utf8), 200)
      }
    }
    let rows = try await api.joinedWorkspaces(token: "test", previous: previous).rows
    XCTAssertEqual(rows.map(\.id), ["known", "joined", "encrypted"])
    XCTAssertEqual(rows.first?.name, "Renamed")
    XCTAssertEqual(rows.first?.slug, "new")
    XCTAssertEqual(rows.map(\.image), ["https://example.org/icon", nil, "https://example.org/secret"])
    XCTAssertEqual(rows.map(\.contentMode), [.plaintext, .plaintext, .e2ee])
  }

  func testOnlyCompleteMembershipReadConfirmsEncryptedRemoval() async throws {
    let prior = AuthWorkspace(id: "previous", name: "workspace", slug: nil, image: nil, contentMode: .e2ee)
    for status in [503, 200] {
      var api = AuthAPI()
      api.transport = { request in
        if request.url?.path.hasSuffix("convex/token") == true { return (Data(#"{"token":"test"}"#.utf8), 200) }
        return (Data(#"{"status":"success","value":[]}"#.utf8), status)
      }
      let result = try await api.workspaceModes(token: "test", workspaces: [], previous: [prior])
      XCTAssertEqual(result.rows, status == 200 ? [] : [prior])
      XCTAssertEqual(result.complete, status == 200)
      // Without a known encrypted workspace, only `complete` tells a failed read from having none.
      let fresh = try await api.workspaceModes(token: "test", workspaces: [])
      XCTAssertEqual(fresh.rows, [])
      XCTAssertEqual(fresh.complete, status == 200)
    }
    let saved = AuthAccount.decode(#"{"user":{"id":"u","name":"User","email":""},"workspaces":[]}"#)
    XCTAssertNotNil(saved)
    XCTAssertNil(saved?.workspacesComplete, "An account saved by an older version is not a confirmation")
  }

  func testFailedReadCannotConfirmAListItJustEmptied() {
    let plain = AuthWorkspace(id: "plain", name: "Plain", slug: nil, image: nil, contentMode: .plaintext)
    let user = AuthUser(id: "u", name: "User", email: "", image: nil)
    let joined = AuthAccount(user: user, workspaces: [plain], workspacesComplete: true)
    XCTAssertEqual(joined.refreshed([], complete: false).workspacesComplete, false)
    XCTAssertEqual(joined.refreshed([], complete: true).workspacesComplete, true)
    let empty = AuthAccount(user: user, workspaces: [], workspacesComplete: true)
    XCTAssertEqual(empty.refreshed([], complete: false).workspacesComplete, true, "Already confirmed empty")
    let unread = AuthAccount(user: user, workspaces: [], workspacesComplete: false)
    XCTAssertEqual(unread.refreshed([], complete: false).workspacesComplete, false)
  }

  func testLegacyAdmissionAndPartialDescriptors() async throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("pins.json")
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    var api = AuthAPI(); api.modePins = WorkspaceModePins(file: file)
    try api.modePins.observe("secret", mode: .e2ee)
    try api.modePins.observe("crypto", mode: .plaintext)
    api.transport = { request in
      if request.url?.path.hasSuffix("convex/token") == true { return (Data("{\"token\":\"jwt\"}".utf8), 200) }
      let query = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
      if query["path"] as? String == "e2eeMembers:workspaces" {
        return (try JSONSerialization.data(withJSONObject: ["status": "success", "value": []]), 200)
      }
      let id = (query["args"] as! [[String: String]])[0]["workspaceId"]!
      XCTAssertNotEqual(id, "secret", "Pinned encryption skips remote classification")
      var value: [String: Any] = ["workspaceId": id, "admission": "legacy-unclassified"]
      switch id {
      case "genesis": value["genesisHash"] = NSNull()
      case "crypto": value["cryptoOrgId"] = "untrusted"
      case "mode": value["contentMode"] = "plaintext"
      case "version": value["contentModeVersion"] = 1
      default: break
      }
      return (try JSONSerialization.data(withJSONObject: ["status": "success", "value": value]), 200)
    }
    let rows = try await api.workspaceModes(token: "fixture", workspaces: ["legacy", "genesis", "crypto", "mode", "version", "secret"].map { AuthWorkspace(id: $0, name: $0, slug: nil, image: nil) }).rows
    XCTAssertEqual(rows.map(\.contentMode), [.plaintext, .unknown, .unknown, .unknown, .unknown, .e2ee])
  }

  func testPlaintextCacheWriteFailureKeepsOnlineAdmission() async throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("pins.json")
    let pins = WorkspaceModePins(file: file, write: { _, _ in throw CocoaError(.fileWriteOutOfSpace) })
    var api = AuthAPI(); api.modePins = pins
    api.transport = Self.transport(listedEncryption: false, failUnknown: false)
    let account = try await api.account(token: "fixture")
    XCTAssertTrue(account.workspaces.allSatisfy { $0.contentMode == .plaintext })
    XCTAssertEqual(pins.mode("plain"), .plaintext)
    XCTAssertEqual(WorkspaceModePins(file: file).mode("plain"), .unknown)
    XCTAssertThrowsError(try pins.observe("secret", mode: .e2ee))
    XCTAssertEqual(try pins.observe("secret", mode: .plaintext), .e2ee)
  }

  func testQueriesRunFourAtOnceAndShareOneToken() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    var api = AuthAPI(); api.modePins = WorkspaceModePins(file: directory.appendingPathComponent("pins.json"))
    let gate = ModeQueryGate()
    api.transport = { request in
      XCTAssertGreaterThan(request.timeoutInterval, 0)
      XCTAssertLessThanOrEqual(request.timeoutInterval, 6)
      if request.url?.path.hasSuffix("convex/token") == true {
        await gate.token(); return (Data("{\"token\":\"jwt\"}".utf8), 200)
      }
      let query = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
      if query["path"] as? String == "e2eeMembers:workspaces" {
        return (try JSONSerialization.data(withJSONObject: ["status": "success", "value": []]), 200)
      }
      await gate.enter()
      let id = (query["args"] as! [[String: String]])[0]["workspaceId"]!
      await gate.leave()
      return (try JSONSerialization.data(withJSONObject: ["status": "success", "value": ["workspaceId": id, "admission": "legacy-unclassified"]]), 200)
    }
    let snapshot = api
    let work = Task { try await snapshot.workspaceModes(token: "fixture", workspaces: (1...8).map { AuthWorkspace(id: "w\($0)", name: "Work", slug: nil, image: nil) }) }
    await gate.full()
    await gate.release()
    let rows = try await work.value.rows
    XCTAssertTrue(rows.allSatisfy { $0.contentMode == .plaintext })
    let counts = await gate.counts()
    XCTAssertEqual(counts.0, 4); XCTAssertEqual(counts.1, 1)
  }

  private static func transport(listedEncryption: Bool, failUnknown: Bool) -> AuthAPI.Transport {
    { request in
      let body: Any
      switch request.url?.path {
      case "/api/auth/get-session": body = ["user": ["id": "fixture", "email": "fixture@example.test"]]
      case "/api/auth/organization/list": body = [
        ["id": "secret", "name": "Secret", "contentMode": listedEncryption ? "e2ee" : "plaintext"],
        ["id": "unknown", "name": "Unknown"], ["id": "plain", "name": "Plain"]
      ]
      case "/api/auth/convex/token": body = ["token": "synthetic-jwt"]
      default:
        let query = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
        if query["path"] as? String == "e2eeMembers:workspaces" {
          body = ["status": "success", "value": []]
        } else {
          let id = (query["args"] as! [[String: String]])[0]["workspaceId"]!
          if id == "unknown", failUnknown { return (Data("{}".utf8), 503) }
          body = ["status": "success", "value": ["workspaceId": id, "contentMode": "plaintext", "contentModeVersion": 1]]
        }
      }
      return (try JSONSerialization.data(withJSONObject: body), 200)
    }
  }

  func testWorkspaceAdmissionSurvivesRestartAndRejectsDowngrade() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("pins.json")
    let pins = WorkspaceModePins(file: file)
    XCTAssertEqual(pins.mode("new"), .unknown)
    XCTAssertFalse(pins.allowsRuntime("new"))
    XCTAssertFalse(pins.allowsPlaintextOnlyFeature("new"))
    let genesis = String(repeating: "a", count: 64)
    try pins.observe("secret", mode: .e2ee, genesis: genesis)
    XCTAssertTrue(pins.allowsRuntime("secret"))
    XCTAssertFalse(pins.allowsPlaintextOnlyFeature("secret"))
    XCTAssertEqual(pins.genesisHash("secret"), genesis)
    let reopened = WorkspaceModePins(file: file)
    XCTAssertEqual(reopened.mode("secret"), .e2ee)
    XCTAssertTrue(reopened.allowsRuntime("secret"))
    XCTAssertFalse(reopened.allowsPlaintextOnlyFeature("secret"))
    XCTAssertEqual(reopened.genesisHash("secret"), genesis)
    XCTAssertEqual(try reopened.observe("secret", mode: .plaintext), .e2ee)
    XCTAssertEqual(try reopened.observe("plain", mode: .plaintext), .plaintext)
    XCTAssertTrue(reopened.allowsRuntime("plain"))
    XCTAssertTrue(reopened.allowsPlaintextOnlyFeature("plain"))
    XCTAssertEqual(WorkspaceModePins(file: file).mode("plain"), .plaintext)
    try Data("corrupt".utf8).write(to: file)
    XCTAssertEqual(WorkspaceModePins(file: file).mode("plain"), .unknown)
    XCTAssertFalse(WorkspaceModePins(file: file).allowsRuntime("plain"))
    XCTAssertThrowsError(try WorkspaceModePins(file: file).observe("plain", mode: .plaintext))
  }

  @MainActor
  func testE2EESessionStoreTracksStatesAndClearsOnLogout() {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let pins = WorkspaceModePins(file: directory.appendingPathComponent("pins.json"))
    let store = E2EESessionStore(pins: pins)
    XCTAssertFalse(store.isUnlocked("ws_e2ee"))

    let genesis = String(repeating: "b", count: 64)
    store.apply(.init(
      workspaceId: "ws_e2ee",
      state: .awaitingApproval,
      genesisHash: genesis,
      epoch: 1,
      deviceId: "dev_1",
      safetyNumber: "12345 67890",
      reason: "pending_device"
    ))
    XCTAssertEqual(store.state(for: "ws_e2ee")?.kind, .awaitingApproval)
    XCTAssertEqual(store.state(for: "ws_e2ee")?.safetyNumber, "12345 67890")
    XCTAssertFalse(store.isUnlocked("ws_e2ee"))
    XCTAssertEqual(pins.mode("ws_e2ee"), .e2ee)
    XCTAssertEqual(pins.genesisHash("ws_e2ee"), genesis)

    store.requestUnlock(workspaceId: "ws_e2ee")
    XCTAssertEqual(store.pendingUnlockWorkspaceId, "ws_e2ee")

    store.apply(.init(workspaceId: "ws_e2ee", state: .unlocked, genesisHash: genesis, epoch: 2))
    XCTAssertTrue(store.isUnlocked("ws_e2ee"))
    XCTAssertEqual(store.unlockedWorkspaceIds, ["ws_e2ee"])
    XCTAssertNil(store.pendingUnlockWorkspaceId)

    store.receivePendingInvite(workspace: "ws_e2ee", inviteId: "inv_1", offerJson: "{}", secret: "super-secret")
    store.receivePendingPairing(code: "0123-4567-89AB-CDEF-GHJK-MNPR-STVW")
    XCTAssertFalse(String(describing: store.pendingInvite!).contains("super-secret"))
    XCTAssertFalse(String(describing: store.pendingInvite!).contains("inv_1"))
    XCTAssertFalse(String(reflecting: store.pendingInvite!).contains("inv_1"))
    XCTAssertFalse(String(describing: store.pendingPairing!).contains("0123"))

    store.clearAll()
    XCTAssertTrue(store.states.isEmpty)
    XCTAssertNil(store.pendingInvite)
    XCTAssertNil(store.pendingPairing)
    XCTAssertNil(store.pendingUnlockWorkspaceId)
  }

  func testWorkspaceModePinsCachesReadsAndFailsClosedOnCorruptFreshLoad() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("pins.json")
    let genesis = String(repeating: "a", count: 64)
    let pins = WorkspaceModePins(file: file)

    try pins.observe("ws-e2ee", mode: .e2ee, genesis: genesis)
    try pins.observe("ws-plain", mode: .plaintext)

    // Subsequent reads hit the in-memory cache cleanly.
    XCTAssertEqual(pins.mode("ws-e2ee"), .e2ee)
    XCTAssertEqual(pins.genesisHash("ws-e2ee"), genesis)
    XCTAssertEqual(pins.mode("ws-plain"), .plaintext)
    XCTAssertEqual(pins.mode("ws-missing"), .unknown)

    // Corrupting the file on disk still causes durable e2ee observe writes to fail without overwriting the corrupt file,
    // and causes a fresh instance to fail closed (never caching corrupt reads).
    let corruptPayload = Data("not-valid-json".utf8)
    try corruptPayload.write(to: file, options: .atomic)
    XCTAssertThrowsError(try pins.observe("ws-e2ee-2", mode: .e2ee))
    XCTAssertEqual(try Data(contentsOf: file), corruptPayload)
    let fresh = WorkspaceModePins(file: file)
    XCTAssertEqual(fresh.mode("ws-e2ee"), .unknown)
    XCTAssertNil(fresh.genesisHash("ws-e2ee"))
    XCTAssertEqual(fresh.mode("ws-plain"), .unknown)
  }
}

private actor ModeQueryGate {
  private var active = 0, peak = 0, tokens = 0
  private var opened = false
  private var waits: [CheckedContinuation<Void, Never>] = []
  private var ready: CheckedContinuation<Void, Never>?
  func token() { tokens += 1 }
  func enter() async {
    active += 1; peak = max(peak, active)
    if active == 4 { ready?.resume(); ready = nil }
    if !opened { await withCheckedContinuation { waits.append($0) } }
  }
  func leave() { active -= 1 }
  func full() async { if active >= 4 { return }; await withCheckedContinuation { ready = $0 } }
  func release() { opened = true; let pending = waits; waits = []; pending.forEach { $0.resume() } }
  func counts() -> (Int, Int) { (peak, tokens) }
}
