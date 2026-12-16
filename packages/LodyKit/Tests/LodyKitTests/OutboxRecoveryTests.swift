import XCTest
import LodyCore
@testable import LodyKit

final class OutboxRecoveryTests: XCTestCase {
  private let draft = OutboxRecord(session: ["id": .string("s")], send: [
    "id": .string("turn"), "text": .string("@role:reviewer"), "phase": .string("waiting"),
    "choice": .object([:]), "attachments": .array([.object(["id": .string("doc")])]),
  ])

  func testColdRestoreNeverReplaysAmbiguousWritesOrExpandsLegacyReferences() {
    var legacy = draft
    legacy.send["literalReferences"] = .bool(true)
    var invalid = draft
    invalid.send["attachments"] = nil
    let raw = OutboxRecord.encode([
      legacy, invalid, draft.with(phase: "creating"), legacy.with(phase: "sending"), draft,
    ])
    XCTAssertEqual(OutboxRecord.restore(raw, awaitingConfirmation: "confirm"), [
      draft.with(phase: "failed", reason: "mention_expansion_failed"),
      draft.with(phase: "unknown", reason: "confirm"),
      draft.with(phase: "unknown", reason: "confirm"),
      draft,
    ])
  }

  func testOnlyExplicitlyUnwrittenCreationFailuresCanRetry() {
    typealias Reason = RuntimeContract.CreateSessionRejectReason
    for reason in [Reason.metadataNotReady, .machineNotReady, .connectionSwitched] {
      XCTAssertTrue(reason.isRetryableCreation)
      XCTAssertFalse(reason.isPermanentCreationTarget)
    }
    for reason in [Reason.machineUnavailable, .agentUnavailable, .projectUnavailable,
                   .projectGroupUnavailable, .branchRequired] {
      var failed = draft.with(phase: "failed")
      failed.send["reasonCode"] = .string(reason.rawValue)
      let raw = OutboxRecord.encode([failed])
      XCTAssertEqual(OutboxRecord.restore(raw, awaitingConfirmation: "").first?.isPermanentCreationFailure, true)
      XCTAssertFalse(reason.isRetryableCreation)
    }
  }

  func testDurableHandoffDoesNotImplyAcknowledgementOrRunningAgent() {
    let pending = ChatPendingSend(id: "turn", text: "Hi", attachments: [], status: "Waiting",
                                  phase: "accepted", rpcAccepted: false)
    let rows = pending.rows(entries: [])
    XCTAssertEqual(rows.first { $0.kind == "user" }?.readState, "sent")
    XCTAssertFalse(rows.contains { $0.kind == "duration" })
    XCTAssertTrue(rows.contains { $0.kind == "delivery" && !$0.actionable && !$0.attention })
    let unknown = ChatPendingSend(id: "turn", text: "Hi", attachments: [], status: "Waiting",
                                  queue: true, phase: "unknown")
    XCTAssertTrue(unknown.rows(entries: []).contains { $0.kind == "delivery" && $0.actionable && $0.attention })
  }
}
