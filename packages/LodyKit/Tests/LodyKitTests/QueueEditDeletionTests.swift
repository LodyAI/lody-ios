import UIKit
import XCTest
@testable import LodyKit

@MainActor
final class QueueEditDeletionTests: XCTestCase {
  func testDeletionSerializesWithoutHidingOrUnlockingEditedRow() {
    let state = SessionQueueEditState()
    let other = ChatQueuedDraft(id: "other", text: "first")
    let edited = ChatQueuedDraft(cid: "cid", id: "turn", text: "second")
    state.pendingRemovalQueue.append((other, false))
    state.editingItem = edited
    XCTAssertFalse(state.beginEditDeletion(other))
    XCTAssertTrue(state.beginEditDeletion(edited))
    XCTAssertFalse(state.beginEditDeletion(edited))
    XCTAssertTrue(state.busy)
    XCTAssertEqual(state.editingItem, edited)
    XCTAssertEqual(state.pendingRemovalQueue.map { $0.draft }, [other, edited])
    XCTAssertTrue(state.suppressedKeys.isEmpty)
  }

  func testEditSurvivesFailureAndRestoresOriginalDraftAfterRetry() {
    let composer = ChatComposerView(frame: .zero)
    let item = ChatQueuedDraft(cid: "cid", id: "turn", text: "queued")
    composer.setComposerState(#"{"editable":true,"canSend":false,"canMutateQueue":true,"sending":false,"notice":"","placeholder":"Message"}"#)
    composer.setInitialDraft("original draft")
    composer.setQueue([item])
    composer.beginQueueEdit(item, position: 1)
    composer.replaceSeededDraft("unsaved changes")
    XCTAssertTrue(composer.canDeleteQueueEdit)
    composer.setQueueEditSaving(true)
    XCTAssertFalse(composer.canDeleteQueueEdit)
    composer.setQueueEditSaving(false)
    XCTAssertEqual(composer.draftText, "unsaved changes")
    XCTAssertTrue(composer.canDeleteQueueEdit)
    composer.setQueueEditSaving(true)
    composer.setQueue([])
    XCTAssertEqual(composer.editingQueueCid, "cid")
    composer.finishQueueEdit(restore: true)
    XCTAssertEqual(composer.draftText, "original draft")
    XCTAssertNil(composer.editingQueueCid)
  }

  func testCanDeleteBlocksSteeringPendingLocalAndUnavailableStates() {
    let composer = ChatComposerView(frame: .zero)
    let item = ChatQueuedDraft(cid: "cid", id: "turn", text: "queued")
    composer.setComposerState(#"{"editable":true,"canSend":false,"canMutateQueue":true,"sending":false,"notice":"","placeholder":"Message"}"#)
    composer.setQueue([item])
    composer.beginQueueEdit(item, position: 1)
    XCTAssertTrue(composer.canDeleteQueueEdit)

    composer.setQueue([ChatQueuedDraft(cid: "cid", id: "turn", text: "queued", steering: true)])
    XCTAssertFalse(composer.canDeleteQueueEdit)

    composer.setQueue([ChatQueuedDraft(cid: "cid", id: "turn", text: "queued", isPendingLocal: true)])
    XCTAssertFalse(composer.canDeleteQueueEdit)

    composer.setQueue([item])
    composer.setComposerState(#"{"editable":true,"canSend":false,"canMutateQueue":false,"sending":false,"notice":"","placeholder":"Message"}"#)
    XCTAssertFalse(composer.canDeleteQueueEdit)

    composer.setComposerState(#"{"editable":true,"canSend":false,"canMutateQueue":true,"sending":false,"controlling":true,"notice":"","placeholder":"Message"}"#)
    XCTAssertFalse(composer.canDeleteQueueEdit)
  }
}
