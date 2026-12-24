import Foundation
import XCTest
@testable import LodyKit

/// Dragging a conversation onto a conversation page references it (web `session-mention-drag.ts`).
@MainActor
final class SessionReferenceDragTests: XCTestCase {
  private let state = SessionListState(userId: "u1", workspaceId: "w1")

  func testPayloadOnlyForListedConversations() {
    XCTAssertEqual(
      SessionReferenceDrag(SessionItem(id: "s1", title: "Fix login"), state: state),
      SessionReferenceDrag(scope: "u1:w1", sessionId: "s1", title: "Fix login")
    )
    XCTAssertNil(SessionReferenceDrag(nil, state: state), "a draft Tab is not in the catalog")
    XCTAssertNil(SessionReferenceDrag(SessionItem(id: "s1", archived: true), state: state))
    var pending = state
    pending.pendingSessionIds = ["s1"]
    XCTAssertNil(SessionReferenceDrag(SessionItem(id: "s1"), state: pending), "an Outbox creation has no conversation yet")
    XCTAssertNil(SessionReferenceDrag(SessionItem(id: "s1"), state: SessionListState()), "no account or workspace")
  }

  func testDragCardNamesTheProjectOrChat() {
    var state = self.state
    state.catalog.projects = [SessionProject(id: "p1", name: "lody-ios")]
    XCTAssertEqual(SessionReferenceDrag(SessionItem(id: "s1", projectId: "p1"), state: state)?.detail, "lody-ios")
    XCTAssertEqual(
      SessionReferenceDrag(SessionItem(id: "s2", projectId: "m1:unassigned"), state: state)?.detail,
      String(localized: "inbox.section.chat", bundle: .lody)
    )
    XCTAssertEqual(SessionReferenceDrag(SessionItem(id: "s3", projectId: "gone"), state: state)?.detail, "")
  }

  func testChipMatchesTheMentionPanel() {
    let drag = SessionReferenceDrag(scope: "u1:w1", sessionId: "s1", title: "Fix [login]")
    XCTAssertEqual(drag.token, "@session:s1")
    XCTAssertEqual(drag.segment, .reference(display: "@Fix [login]", wire: "@session:s1", copy: "[@Fix [login\\]](lody://session/s1)"))
    let untitled = SessionReferenceDrag(scope: "u1:w1", sessionId: "s2", title: "  ")
    guard case let .reference(display, wire, _) = untitled.segment else { return XCTFail("not a chip") }
    XCTAssertEqual(display, "@" + String(localized: "session.operation.untitled", bundle: .lody))
    XCTAssertEqual(wire, "@session:s2")
  }

  func testPayloadSurvivesItsProvider() async {
    let drag = SessionReferenceDrag(scope: "u1:w1", sessionId: "s1", title: "Fix login")
    let provider = drag.itemProvider()
    XCTAssertEqual(provider.registeredTypeIdentifiers, [SessionReferenceDrag.typeIdentifier])
    XCTAssertFalse(provider.hasItemConformingToTypeIdentifier("public.text"), "text would paste into the prompt")
    let data: Data? = await withCheckedContinuation { continuation in
      _ = provider.loadDataRepresentation(forTypeIdentifier: SessionReferenceDrag.typeIdentifier) { data, _ in
        continuation.resume(returning: data)
      }
    }
    XCTAssertEqual(data.flatMap { try? JSONDecoder().decode(SessionReferenceDrag.self, from: $0) }, drag)
  }

  func testVerdicts() {
    let drag = SessionReferenceDrag(scope: "u1:w1", sessionId: "s2", title: "Other")
    let target = SessionItem(id: "s2")
    func verdict(
      _ drag: SessionReferenceDrag = drag, scope: String = "u1:w1", current: String = "s1", editable: Bool = true,
      referenced: Set<String> = [], target: SessionItem? = target, pending: [String] = []
    ) -> SessionReferenceDropVerdict {
      .of(drag, scope: scope, current: current, editable: editable, referenced: referenced, target: target, pendingIds: pending)
    }
    XCTAssertEqual(verdict(), .accept)
    XCTAssertEqual(verdict(referenced: ["@session:s3", "@role:r1"]), .accept)
    XCTAssertEqual(verdict(editable: false), .readOnly)
    XCTAssertEqual(verdict(scope: "u1:w2"), .otherWorkspace)
    XCTAssertEqual(verdict(scope: ""), .otherWorkspace)
    XCTAssertEqual(verdict(current: "s2"), .current)
    XCTAssertEqual(verdict(referenced: ["@session:s2"]), .duplicate)
    XCTAssertEqual(verdict(target: nil), .unavailable, "deleted since the drag began")
    XCTAssertEqual(verdict(target: SessionItem(id: "s2", archived: true)), .unavailable)
    XCTAssertEqual(verdict(pending: ["s2"]), .unavailable)
    // A Tab may reference its own conversation.
    XCTAssertEqual(verdict(current: "tab-1"), .accept)
  }

  func testSeveralConversationsKeepAcceptedOnesOnce() {
    let a = SessionReferenceDrag(scope: "u1:w1", sessionId: "a", title: "A")
    let b = SessionReferenceDrag(scope: "u1:w1", sessionId: "b", title: "B")
    let c = SessionReferenceDrag(scope: "u1:w1", sessionId: "c", title: "C")
    let refusing: [String: SessionReferenceDropVerdict] = ["b": .duplicate, "c": .current]
    let mixed = SessionReferenceDropVerdict.resolve([a, b, a, c]) { refusing[$0.sessionId] ?? .accept }
    XCTAssertEqual(mixed.accepted, [a])
    XCTAssertEqual(mixed.verdict, .accept)
    let refused = SessionReferenceDropVerdict.resolve([b, c]) { refusing[$0.sessionId] ?? .accept }
    XCTAssertEqual(refused.accepted, [])
    XCTAssertEqual(refused.verdict, .duplicate, "the first refusal explains the drop")
    XCTAssertEqual(SessionReferenceDropVerdict.resolve([]) { _ in .accept }.verdict, .unavailable)
  }
}
