import LodyCore
import XCTest
@testable import LodyKit

final class OutboxRecoveryTests: XCTestCase {
  private func record(_ phase: String) -> OutboxRecord {
    OutboxRecord(session: ["id": .string("session")], send: [
      "id": .string("input-\(phase)"), "text": .string("hello"), "phase": .string(phase),
      "choice": .object([:]), "attachments": .array([]), "creation": .string("payload"),
    ])
  }

  func testInterruptedWritesRequireReconciliationAndNeverReplayCreation() {
    let waiting = record("waiting")
    let creating = record("creating")
    let sending = creating.with(phase: "sending", dropCreation: true)
    var malformed = waiting
    malformed.send["attachments"] = nil
    let saved = OutboxRecord.encode([waiting, creating, malformed, sending, record("uploaded")])
    let restored = OutboxRecord.restore(saved, awaitingConfirmation: "confirm")
    XCTAssertEqual(restored, [waiting, creating.with(phase: "unknown", reason: "confirm"),
                              sending.with(phase: "unknown", reason: "confirm"), record("uploaded")])
    XCTAssertEqual(OutboxRecord.restore(OutboxRecord.encode(restored), awaitingConfirmation: "again"), restored)
  }

  func testLegacyReferencesNeedANewTapAndPermanentFailureSurvivesRestart() {
    var legacy = record("waiting")
    legacy.send["literalReferences"] = .bool(true)
    var rejected = record("failed")
    rejected.send["reasonCode"] = .string("project_unavailable")
    let restored = OutboxRecord.restore(OutboxRecord.encode([legacy, rejected]), awaitingConfirmation: "confirm")
    XCTAssertEqual(restored.first, record("waiting").with(phase: "failed", reason: "mention_expansion_failed"))
    XCTAssertEqual(restored.last?.isPermanentCreationFailure, true)
    XCTAssertEqual(restored.last?.creationRejectReason?.isRetryableCreation, false)
  }
}

@MainActor
final class SessionDecisionTests: XCTestCase {
  func testOnlyDefiniteRejectionPermitsAnotherDispatch() async {
    let target = SessionItemTarget(entryId: "failure", itemId: "error", detail: "acp_provider_overloaded")
    for reply in ["{broken", #"{"state":"unknown"}"#, "cancel"] {
      let retry = SessionDecision(.retry)
      var calls: [String] = []
      let request: SessionDecision.Request = { _, id in
        calls.append(id)
        if id == "first" { return #"{"state":"not_sent"}"# }
        if reply == "cancel" { throw CancellationError() }
        return reply
      }
      for id in ["first", "second", "third"] {
        await retry.decide(target: target, enabled: true, entryId: "failure", itemId: "error", id: id, request: request)
      }
      XCTAssertEqual(calls, ["first", "second"])
      XCTAssertEqual(retry.attempt?.phase, "unknown")
      XCTAssertEqual(retry.state(target: nil, enabled: true, answered: [])["enabled"] as? Bool, false)
      XCTAssertTrue(retry.state(target: nil, enabled: true, answered: ["second"]).isEmpty)
    }
  }
}

final class RuntimeWatchdogTests: XCTestCase {
  func testNewGenerationsAndHeartbeatsDoNotResetStartupBudget() {
    var health = RuntimeHealth()
    health.started(at: 0)
    for time in [0.9, 20.9] {
      XCTAssertTrue(health.allowRestart(at: time))
      health.started(at: time)
    }
    health.acknowledged(at: 39)
    XCTAssertTrue(health.timedOut(at: 40))
    XCTAssertFalse(health.allowRestart(at: 40))
  }

  func testNestedSuspensionChargesOnlyForegroundTime() {
    var health = RuntimeHealth()
    health.started(at: 0)
    health.suspend(at: 10)
    health.suspend(at: 20)
    health.resume(at: 110)
    health.started(at: 110)
    health.acknowledged(at: 139)
    XCTAssertFalse(health.timedOut(at: 139))
    XCTAssertTrue(health.timedOut(at: 140))
  }
}

final class LocalStoreCompressionTests: XCTestCase {
  func testLargeUnicodeRowSurvivesReopenAndStaleGenerationCannotReplaceIt() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("catalog.sqlite")
    let store = LocalStore(url: url)
    let stale = store.generation
    try store.clear()
    let text = String(repeating: "large body 👩🏽‍💻 with 中文\n", count: 1024)
    try store.write("large", text)
    let writes = store.cacheWriteCount
    try store.write("large", text)
    XCTAssertEqual(store.cacheWriteCount, writes)
    try store.write("large", "stale", generation: stale)
    XCTAssertEqual(try LocalStore(url: url).read("large"), text)
  }
}
