import UIKit
import XCTest
@testable import LodyKit

@MainActor
private final class InlineCompletionDataSource: UICollectionViewDiffableDataSource<String, String> {
  var depth = 0
  var nestedApply = false
  var onFirstCompletion: (() -> Void)?
  var onSecondCompletion: (() -> Void)?
  var applications = 0

  override func apply(
    _ snapshot: NSDiffableDataSourceSnapshot<String, String>,
    animatingDifferences: Bool = true,
    completion: (() -> Void)? = nil
  ) {
    depth += 1
    nestedApply = nestedApply || depth > 1
    applications += 1
    let application = applications
    // UIKit permits an inline completion. Force that timing while still applying
    // the real snapshot to UIKit, so the regression does not depend on scheduling.
    super.apply(snapshot, animatingDifferences: false)
    if application == 1 { onFirstCompletion?() }
    completion?()
    if application == 2 { onSecondCompletion?() }
    depth -= 1
  }
}

@MainActor
private final class SpyCollectionLayout: UICollectionViewFlowLayout {
  var invalidationCount = 0

  override func invalidateLayout() {
    invalidationCount += 1
    super.invalidateLayout()
  }

  override func invalidateLayout(with context: UICollectionViewLayoutInvalidationContext) {
    invalidationCount += 1
    super.invalidateLayout(with: context)
  }
}

@MainActor
final class ChatSnapshotReentrancyTests: XCTestCase {
  func testQueueMenuSurvivesPresenceRefreshButCannotSteerAnotherRevisionOrTurn() throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let queue = ChatQueueView()
    queue.frame = CGRect(x: 12, y: 680, width: 366, height: 80)
    window.addSubview(queue)
    var selected: [String] = []
    queue.onAction = { if case .steer(let draft) = $0 { selected.append(draft.cid) } }
    let title = String(localized: "native.chat.composer.steer", bundle: .lody)
    func steer(_ source: UIButton) -> UIAction? {
      source.menu?.children.first { $0.title == title } as? UIAction
    }
    func button(in view: UIView) -> UIButton? {
      if view.accessibilityIdentifier == "draft:queue-more" { return view as? UIButton }
      for child in view.subviews {
        if let found = button(in: child) { return found }
      }
      return nil
    }
    func refresh(_ available: Bool, revision: String = "edited", turn: String = "running") throws -> UIButton {
      let draft = ChatQueuedDraft(cid: revision, id: "draft", text: "edited remotely")
      UIView.performWithoutAnimation {
        queue.render([draft], canMutate: true, running: true, canSteerNow: available,
                     steeringID: "", interruptTurnID: turn, editingCid: nil)
        queue.layoutIfNeeded()
      }
      return try XCTUnwrap(button(in: queue))
    }

    let source = try refresh(true)
    let initial = try XCTUnwrap(steer(source))
    let offline = try refresh(false)
    XCTAssertTrue(source === offline && source.window === window)
    XCTAssertNil(steer(offline))
    source.sendAction(initial)
    XCTAssertTrue(selected.isEmpty)
    let online = try refresh(true)
    XCTAssertTrue(online === source)
    let action = try XCTUnwrap(steer(online))
    online.sendAction(action)
    XCTAssertEqual(selected, ["edited"])

    let replacement = try refresh(true, revision: "replacement")
    online.sendAction(action)
    let replaced = try XCTUnwrap(steer(replacement))
    let next = try refresh(true, revision: "replacement", turn: "next")
    replacement.sendAction(replaced)
    XCTAssertEqual(selected, ["edited"])
    next.sendAction(try XCTUnwrap(steer(next)))
    XCTAssertEqual(selected, ["edited", "replacement"])

    // A pending local copy may outlive an edit on another device. Only the
    // authoritative row owns a menu, even when both carry the same message ID.
    let edited = ChatQueuedDraft(cid: "qr1:edited", id: "draft", text: "new body")
    let local = ChatQueuedDraft(id: "draft", text: "old body", canSteer: false, isPendingLocal: true)
    for available in [true, false, true] {
      queue.render([edited, local], canMutate: true, running: true, canSteerNow: available,
                   steeringID: "", interruptTurnID: "next", editingCid: nil)
      let menu = try XCTUnwrap(button(in: queue))
      if available {
        menu.sendAction(try XCTUnwrap(steer(menu)))
      } else {
        XCTAssertNil(steer(menu))
      }
    }
    XCTAssertEqual(selected, ["edited", "replacement", "qr1:edited", "qr1:edited"])
  }

  func testInlineSnapshotCompletionDefersReentrantUpdate() async throws {
    let view = LodyChatView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    view.collection.register(UICollectionViewCell.self, forCellWithReuseIdentifier: "test")
    let source = InlineCompletionDataSource(collectionView: view.collection) { collection, index, _ in
      collection.dequeueReusableCell(withReuseIdentifier: "test", for: index)
    }
    view.dataSource = source
    let first = try entries("first")
    let latest = try entries("latest")
    view.transcript.entries = first
    let completed = expectation(description: "queued snapshot committed")
    var enteredCompletion = false
    source.onFirstCompletion = {
      enteredCompletion = true
      XCTAssertTrue(view.applying)
      view.transcript.entries = latest
      view.applyRows()
      XCTAssertTrue(view.needsApply)
    }
    source.onSecondCompletion = { completed.fulfill() }
    view.applyRows()
    XCTAssertTrue(enteredCompletion, "The test must inject its update inside the first apply")
    await fulfillment(of: [completed], timeout: 5)
    XCTAssertFalse(source.nestedApply, "A completion must not start another snapshot before apply returns")
    let actual = source.snapshot().itemIdentifiers.compactMap { view.rows[$0]?.text }
    XCTAssertTrue(actual.contains("latest"), "The queued snapshot must contain the newest transcript")
    XCTAssertFalse(actual.contains("first"))
  }

  private func entries(_ text: String) throws -> [ChatEntry] {
    let json = """
    [{"id":"message","role":"user","status":"completed","finished":true,
      "items":[{"itemId":"text","type":"text","text":"\(text)"}]}]
    """
    return try JSONDecoder().decode([ChatEntry].self, from: Data(json.utf8))
  }

  func testLiveStatusEnvelopeParsingAndLabelsCoverIntermediateStages() async throws {
    let envelope = SessionEnvelope.prepare("""
    {"v":1,"status":"live","revision":4,"liveStatus":{"type":"initializing","stage":"resuming","detail":"Resuming agent session"},"entries":[]}
    """)
    XCTAssertEqual(
      envelope?.liveStatus,
      SessionLiveStatus(type: "initializing", stage: "resuming", detail: "Resuming agent session")
    )
    XCTAssertEqual(
      SessionLiveStatusLabel.text(for: envelope?.liveStatus),
      String(localized: "native.chat.liveStatus.resuming", bundle: .lody)
    )
    XCTAssertEqual(
      SessionLiveStatusLabel.text(for: SessionLiveStatus(type: "initializing", stage: "acp", detail: "Starting agent process")),
      String(localized: "native.chat.liveStatus.startingAgent", bundle: .lody)
    )
    XCTAssertEqual(
      SessionLiveStatusLabel.text(for: SessionLiveStatus(type: "initializing", stage: "git-clone", detail: "Cloning repository")),
      String(localized: "native.chat.liveStatus.cloningRepo", bundle: .lody)
    )
    XCTAssertEqual(
      SessionLiveStatusLabel.text(for: SessionLiveStatus(type: "initializing", stage: "git-clone", detail: "Preparing worktree")),
      String(localized: "native.chat.liveStatus.preparingWorktree", bundle: .lody)
    )
    XCTAssertEqual(
      SessionLiveStatusLabel.text(for: SessionLiveStatus(
        type: "initializing",
        stage: "git-clone",
        detail: #"lody-project-prep:{"step":"member","done":1,"total":3,"path":"apps/web"}"#
      )),
      String.localizedStringWithFormat(
        String(localized: "native.chat.liveStatus.projectPrep.member", bundle: .lody),
        1, 3, "apps/web"
      )
    )
    XCTAssertEqual(
      SessionLiveStatusLabel.text(for: SessionLiveStatus(type: "initializing", stage: "managed-runtime", detail: "Downloading Codex runtime 42%")),
      "Downloading Codex runtime 42%"
    )
    XCTAssertEqual(
      SessionLiveStatusLabel.text(for: SessionLiveStatus(type: "running", phase: "finalizing")),
      String(localized: "native.chat.liveStatus.finalizing", bundle: .lody)
    )
    XCTAssertNil(SessionLiveStatusLabel.text(for: SessionLiveStatus(type: "running")))
    XCTAssertEqual(ChatOverlay.slot(connection: "connecting"), .connecting)
    XCTAssertEqual(ChatOverlay.slot(connection: "connecting", liveStatus: "Resuming session…"), .progress("Resuming session…"))

    let view = LodyChatView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    view.collection.register(UICollectionViewCell.self, forCellWithReuseIdentifier: "test")
    let source = InlineCompletionDataSource(collectionView: view.collection) { collection, index, _ in
      collection.dequeueReusableCell(withReuseIdentifier: "test", for: index)
    }
    let cleared = expectation(description: "live status row cleared")
    source.onSecondCompletion = { cleared.fulfill() }
    view.dataSource = source
    view.transcript.entries = try entries("continue please")
    view.setLiveStatusLabel("Starting agent process…")
    XCTAssertEqual(view.rows["__live_status__:duration"]?.text, "Starting agent process…")
    view.setLiveStatusLabel(nil)
    await fulfillment(of: [cleared], timeout: 5)
    XCTAssertNil(view.rows["__live_status__:duration"])
  }

  func testUnfinishedHistoryRetainsContentButOnlyTicksWithPresence() throws {
    let transcript = ChatTranscript(entries: try runningTurnEntries(finished: false, endedAt: nil))
    let stale = transcript.rows(hasLivePrompt: false)
    XCTAssertFalse(stale.contains { $0.kind == "duration" && $0.running })
    XCTAssertTrue(stale.contains { $0.id == "a1:t1" })
    XCTAssertTrue(transcript.rows(hasLivePrompt: true).contains { $0.kind == "duration" && $0.running })
    XCTAssertFalse(transcript.rows(hasLivePrompt: false).contains { $0.kind == "duration" && $0.running })
  }

  func testConnectionStatusLeavesRoomForTheLastPendingAction() async throws {
    for failed in [false, true] {
      let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
      let view = LodyChatView(frame: window.bounds)
      window.addSubview(view)
      window.makeKeyAndVisible()
      defer { window.isHidden = true }
      await waitForApplyToSettle(view)
      view.transcript.entries = try (0..<18).map { index in
        try JSONDecoder().decode(ChatEntry.self, from: Data(
          #"{"id":"p\#(index)","role":"user","status":"handled","finished":true,"items":[{"type":"text","itemId":"t","text":"earlier"}]}"#.utf8))
      }
      func connection(_ value: String) {
        view.setComposerState(#"{"editable":true,"canSend":false,"sending":false,"notice":"","placeholder":"Message","connection":"\#(value)"}"#)
        view.layoutIfNeeded()
        view.collection.layoutIfNeeded()
      }
      let phase = failed ? "failed" : "waiting"
      view.setPendingSendJSON(#"{"id":"outbox","text":"local","attachments":[],"phase":"\#(phase)","failed":\#(failed),"status":"Waiting"}"#)
      await waitForApplyToSettle(view)
      connection("")
      let normal = view.collection.contentInset.bottom
      let originalTail = view.bottomOffset
      view.collection.setContentOffset(CGPoint(x: 0, y: originalTail), animated: false)
      view.collection.layoutIfNeeded()
      connection("connecting")
      XCTAssertEqual(view.overlay.slot, .connecting)
      XCTAssertFalse(view.overlay.crowded)
      XCTAssertGreaterThan(view.collection.contentSize.height, view.collection.bounds.height)
      let id = failed ? "outbox:pending" : "outbox:delivery"
      XCTAssertEqual(view.rows[id]?.entryID, "outbox")
      if failed { XCTAssertEqual(view.rows[id]?.pendingAction, .retry) }
      let path = try XCTUnwrap(view.dataSource.indexPath(for: id))
      let frame = try XCTUnwrap(view.collection.layoutAttributesForItem(at: path)).frame
      func checkTransition() {
        let action = view.collection.convert(frame, to: view)
        if action.intersects(view.overlay.frame) {
          XCTAssertTrue(view.overlay.isHidden, "Connection status covered an Outbox row in motion")
        }
      }
      // Check the old tail before the display link can move the list.
      checkTransition()
      let tail = view.bottomOffset
      XCTAssertGreaterThan(tail, originalTail)
      for offset in [(tail + originalTail) / 2, tail] {
        view.collection.setContentOffset(CGPoint(x: 0, y: offset), animated: false)
        view.collection.layoutIfNeeded()
        checkTransition()
      }
      let row = view.collection.convert(frame, to: view)
      XCTAssertLessThanOrEqual(row.maxY, view.overlay.frame.minY + 1)
      XCTAssertFalse(view.overlay.isHidden)
      // A brief live feed can be followed by another failed reconnect.
      // Repeated status changes must not move the user's retry target.
      for value in ["", "connecting", "", "paused", ""] {
        connection(value)
        XCTAssertEqual(view.bottomOffset, tail, accuracy: 1)
        XCTAssertEqual(view.collection.convert(frame, to: view).minY, row.minY, accuracy: 1)
      }
      view.collection.setContentOffset(CGPoint(x: 0, y: originalTail), animated: false)
      view.collection.layoutIfNeeded()
      checkTransition()
      view.collection.setContentOffset(CGPoint(x: 0, y: tail), animated: false)
      view.setPendingSendJSON(#"{"id":"next","text":"next","attachments":[],"phase":"waiting","status":"Waiting"}"#)
      await waitForApplyToSettle(view)
      view.layoutIfNeeded()
      XCTAssertNotNil(view.rows["next:delivery"])
      XCTAssertEqual(view.collection.contentInset.bottom, normal, accuracy: 1)
      view.setPendingSendJSON("[]")
      await waitForApplyToSettle(view)
      view.layoutIfNeeded()
      XCTAssertEqual(view.collection.contentInset.bottom, normal, accuracy: 1)
    }
  }

  func testCellProviderNeverReturnsNilWhenRowIsMissingOrRetiring() async throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let view = LodyChatView(frame: window.bounds)
    window.addSubview(view)
    window.makeKeyAndVisible()
    await waitForApplyToSettle(view)
    view.transcript.entries = try runningTurnEntries(finished: false, endedAt: nil)
    view.applyRows()
    await waitForApplyToSettle(view)
    view.layoutIfNeeded()
    view.collection.layoutIfNeeded()

    let existingPath = try XCTUnwrap(view.dataSource.indexPath(for: "a1:t1"))
    let outgoingRow = try XCTUnwrap(view.rows["a1:t1"])

    // Simulate UIKit querying an outgoing row after `rows` dropped it while `retiringRows` still holds it.
    view.retiringRows = ["a1:t1": outgoingRow]
    view.rows.removeValue(forKey: "a1:t1")
    let retiringCell = view.dataSource.collectionView(view.collection, cellForItemAt: existingPath)
    XCTAssertTrue(retiringCell is ChatMarkdownCell)

    // Even when a row is absent from both `rows` and `retiringRows`, cellProvider must return a valid fallback cell.
    view.retiringRows.removeAll()
    let fallbackCell = view.dataSource.collectionView(view.collection, cellForItemAt: existingPath)
    XCTAssertEqual(fallbackCell.reuseIdentifier, "fallback")
  }

  func testUserRowGainingAttachmentsReloadsInsteadOfReconfiguringAcrossCellRegistrations() async throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let view = LodyChatView(frame: window.bounds)
    window.addSubview(view)
    window.makeKeyAndVisible()
    await waitForApplyToSettle(view)

    let textOnlyJSON = """
    [{"id":"u1","role":"user","status":"completed","finished":true,
      "items":[{"itemId":"t1","type":"text","text":"hello"}]}]
    """
    view.transcript.entries = try JSONDecoder().decode([ChatEntry].self, from: Data(textOnlyJSON.utf8))
    view.applyRows()
    await waitForApplyToSettle(view)
    view.collection.layoutIfNeeded()
    let initialPath = try XCTUnwrap(view.dataSource.indexPath(for: "u1:user"))
    XCTAssertTrue(view.collection.cellForItem(at: initialPath) is ChatCell)

    // The same row ID (`u1:user`) switches from `"user"` (`ChatCell`) to `"attachments"` (`ChatMessageAttachmentsCell`).
    let withImageJSON = """
    [{"id":"u1","role":"user","status":"completed","finished":true,
      "items":[
        {"itemId":"img1","type":"image","image":{"id":"i1","fileName":"photo.png","width":100,"height":100}},
        {"itemId":"t1","type":"text","text":"hello"}
      ]}]
    """
    view.transcript.entries = try JSONDecoder().decode([ChatEntry].self, from: Data(withImageJSON.utf8))
    view.applyRows()
    await waitForApplyToSettle(view)
    view.collection.layoutIfNeeded()
    let updatedPath = try XCTUnwrap(view.dataSource.indexPath(for: "u1:user"))
    XCTAssertTrue(view.collection.cellForItem(at: updatedPath) is ChatMessageAttachmentsCell)
    XCTAssertNotNil(view.dataSource.indexPath(for: "u1:user-text"))
  }

  func testBulkSyncAndLiveFoldCompletionSurviveSectionChangeAndAttachmentContextUpdate() async throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let view = LodyChatView(frame: window.bounds)
    window.addSubview(view)
    window.makeKeyAndVisible()
    await waitForApplyToSettle(view)

    // Initial cached frame: running assistant turn with a duration row in section `u1:duration`.
    view.transcript.entries = try runningTurnEntries(finished: false, endedAt: nil)
    view.applyRows()
    await waitForApplyToSettle(view)
    XCTAssertEqual(view.dataSource.snapshot().sectionIdentifier(containingItem: "a1:t1"), "u1:duration")

    // Attachment context updates must refresh through diffable data source without breaking subsequent applies.
    view.setAttachmentContext(#"{"workspaceId":"ws-1","sessionId":"s-1"}"#)

    // Initial non-animated bulk sync completes the turn without `endedAt`, removing `u1:duration`
    // and moving `a1:t1` from section `u1:duration` to section `a1`.
    view.snapshotEntries = ["u1", "a1"]
    view.transcript.entries = try runningTurnEntries(finished: true, endedAt: nil)
    view.applyRows()
    await waitForApplyToSettle(view)
    XCTAssertTrue(view.retiringRows.isEmpty)
    XCTAssertEqual(view.dataSource.snapshot().sectionIdentifier(containingItem: "a1:t1"), "a1")
    XCTAssertNil(view.dataSource.indexPath(for: "u1:duration"))

    // Live animated fold completion (`catchingUpEntries` empty, `folding == true`) with section move.
    view.transcript.entries = try runningTurnEntries(finished: false, endedAt: nil)
    view.applyRows()
    await waitForApplyToSettle(view)
    XCTAssertEqual(view.dataSource.snapshot().sectionIdentifier(containingItem: "a1:t1"), "u1:duration")

    view.transcript.entries = try runningTurnEntries(finished: true, endedAt: nil)
    view.applyRows()
    await waitForApplyToSettle(view)
    XCTAssertTrue(view.retiringRows.isEmpty)
    XCTAssertEqual(view.dataSource.snapshot().sectionIdentifier(containingItem: "a1:t1"), "a1")
    XCTAssertNil(view.dataSource.indexPath(for: "u1:duration"))

    // Live animated fold completion with `endedAt` keeps section `u1:duration` and absorbs `a1:process`.
    view.transcript.entries = try runningTurnEntries(finished: false, endedAt: nil)
    view.applyRows()
    await waitForApplyToSettle(view)
    view.transcript.entries = try runningTurnEntries(finished: true, endedAt: 1700000005000)
    view.applyRows()
    await waitForApplyToSettle(view)
    XCTAssertTrue(view.retiringRows.isEmpty)
    XCTAssertEqual(view.dataSource.snapshot().sectionIdentifier(containingItem: "a1:t1"), "u1:duration")
    XCTAssertNil(view.dataSource.indexPath(for: "a1:process"))
  }

  func testUnreadEntryAnchorsLastNonQueuedUserTurnAtTopAndRetargetsOnFirstLiveSync() async throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let view = LodyChatView(frame: window.bounds)
    window.addSubview(view)
    window.makeKeyAndVisible()
    view.layoutIfNeeded()
    await waitForApplyToSettle(view)

    let longReply = (1...40).map { "Paragraph \($0): detailed agent output for scrolling verification." }.joined(separator: "\n\n")
    let cachedEntries = try multiTurnEntries(turns: [
      ("u1", "First question", "First answer\n\n" + longReply),
      ("u2", "Second question", "Second answer\n\n" + longReply),
    ], trailingQueuedUser: ("u-queued", "Queued follow-up"))

    view.anchorUnreadLastUser = true
    view.entriesSynchronized = false
    view.transcript.entries = cachedEntries
    view.applyRows()
    await waitForApplyToSettle(view)

    XCTAssertFalse(view.followsBottom)
    XCTAssertTrue(view.trackingPausedByGesture)
    XCTAssertEqual(view.unreadAnchoredEntryID, "u2")
    let u2Path = try XCTUnwrap(view.dataSource.indexPath(for: "u2:user"))
    let u2Frame = try XCTUnwrap(view.collection.layoutAttributesForItem(at: u2Path)?.frame)
    let expectedU2Y = min(
      view.bottomOffset,
      max(-view.collection.adjustedContentInset.top, u2Frame.minY - view.collection.adjustedContentInset.top - ChatReadingColumn.sectionTop)
    )
    XCTAssertEqual(view.collection.contentOffset.y, expectedU2Y, accuracy: 2.0)
    XCTAssertLessThan(view.collection.contentOffset.y, view.bottomOffset - 100)

    // First live sync brings a newer unread turn (`u3`): re-anchor once while the reader has not interacted.
    let liveEntries = try multiTurnEntries(turns: [
      ("u1", "First question", "First answer\n\n" + longReply),
      ("u2", "Second question", "Second answer\n\n" + longReply),
      ("u3", "Latest unread question", "Latest unread answer\n\n" + longReply),
    ], trailingQueuedUser: nil)
    view.entriesSynchronized = true
    view.transcript.entries = liveEntries
    view.applyRows()
    await waitForApplyToSettle(view)

    XCTAssertFalse(view.followsBottom)
    XCTAssertFalse(view.anchorUnreadLastUser)
    let u3Path = try XCTUnwrap(view.dataSource.indexPath(for: "u3:user"))
    let u3Frame = try XCTUnwrap(view.collection.layoutAttributesForItem(at: u3Path)?.frame)
    let expectedU3Y = min(
      view.bottomOffset,
      max(-view.collection.adjustedContentInset.top, u3Frame.minY - view.collection.adjustedContentInset.top - ChatReadingColumn.sectionTop)
    )
    XCTAssertEqual(view.collection.contentOffset.y, expectedU3Y, accuracy: 2.0)
  }

  func testUnreadEntryDoesNotHijackAfterUserInteractionBeforeLiveSync() async throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let view = LodyChatView(frame: window.bounds)
    window.addSubview(view)
    window.makeKeyAndVisible()
    view.layoutIfNeeded()
    await waitForApplyToSettle(view)

    let longReply = (1...35).map { "Line \($0) of long assistant output." }.joined(separator: "\n\n")
    let cachedEntries = try multiTurnEntries(turns: [
      ("u1", "First question", longReply),
      ("u2", "Second question", longReply),
    ], trailingQueuedUser: nil)

    view.anchorUnreadLastUser = true
    view.entriesSynchronized = false
    view.transcript.entries = cachedEntries
    view.applyRows()
    await waitForApplyToSettle(view)

    // User drags away before live sync finishes.
    view.pauseTracking()
    let readerOffset = max(-view.collection.adjustedContentInset.top, view.collection.contentOffset.y - 250)
    view.collection.setContentOffset(CGPoint(x: 0, y: readerOffset), animated: false)

    let liveEntries = try multiTurnEntries(turns: [
      ("u1", "First question", longReply),
      ("u2", "Second question", longReply),
      ("u3", "Newer question", longReply),
    ], trailingQueuedUser: nil)
    view.entriesSynchronized = true
    view.transcript.entries = liveEntries
    view.applyRows()
    await waitForApplyToSettle(view)

    XCTAssertEqual(view.collection.contentOffset.y, readerOffset, accuracy: 2.0)
  }

  func testMultipleAssistantEntriesAfterOneUserTurnKeepUniqueDurationRowIDs() async throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let view = LodyChatView(frame: window.bounds)
    window.addSubview(view)
    window.makeKeyAndVisible()
    await waitForApplyToSettle(view)

    // First assistant reply is linked to u1; second is an autonomous/goal turn with no userTurnId;
    // third explicitly repeats userTurnId = u1. All three must get distinct duration row/section IDs.
    let json = """
    [
      {"id":"u1","role":"user","status":"handled","finished":true,"startedAt":1700000000000,
       "items":[{"itemId":"ut1","type":"text","text":"work on PR #3812"}]},
      {"id":"a1","role":"assistant","status":"completed","finished":true,"userTurnId":"u1",
       "startedAt":1700000001000,"endedAt":1700000005000,
       "items":[{"itemId":"t1","type":"text","text":"First reply."}]},
      {"id":"a2","role":"assistant","status":"running","finished":false,
       "startedAt":1700000060000,
       "items":[{"itemId":"t2","type":"text","text":"Goal continuation running…"}]},
      {"id":"a3","role":"assistant","status":"completed","finished":true,"userTurnId":"u1",
       "startedAt":1700000070000,"endedAt":1700000075000,
       "items":[{"itemId":"t3","type":"text","text":"Second reply for u1."}]},
      {"id":"a4","role":"assistant","status":"running","finished":false,"userTurnId":"u1","holdOpen":true,
       "startedAt":1700000062000,
       "items":[{"itemId":"t4","type":"text","text":"Held-open continuation for u1."}]}
    ]
    """
    let decoded = try PreparedChatEntries.decode(json)
    let now = 1700000068000.0
    let rows = ChatTranscript(entries: decoded).rows(now: now)
    XCTAssertEqual(Set(rows.map(\.id)).count, rows.count)

    // The autonomous reply owns its own clock while it is the latest assistant.
    let earlier = ChatTranscript(entries: Array(decoded.prefix(3))).rows(now: now)
    XCTAssertEqual(earlier.first { $0.id == "a2:duration" }?.workDurationMs, 8_000)
    // Once superseded, a2 retains its text but must not tick alongside a4.
    let durationRows = rows.filter { $0.kind == "duration" }
    XCTAssertEqual(durationRows.map(\.id), ["u1:duration", "a3:duration", "a4:duration"])
    XCTAssertEqual(durationRows.map(\.workDurationMs), [5_000, 5_000, 6_000])
    XCTAssertEqual(durationRows.filter(\.running).map(\.entryID), ["a4"])

    view.transcript.entries = decoded
    view.applyRows()
    await waitForApplyToSettle(view)
    XCTAssertNil(view.displayError)
    XCTAssertTrue(view.empty.isHidden)
    XCTAssertNotNil(view.dataSource.indexPath(for: "u1:duration"))
    XCTAssertNil(view.dataSource.indexPath(for: "a2:duration"))
    XCTAssertNotNil(view.dataSource.indexPath(for: "a3:duration"))
    XCTAssertNotNil(view.dataSource.indexPath(for: "a4:duration"))
    XCTAssertNotNil(view.dataSource.indexPath(for: "a2:t2"))
    XCTAssertNotNil(view.dataSource.indexPath(for: "a4:t4"))
  }

  func testTranscriptDecodeErrorHidesEmptyPromptAndRecoversOnValidSnapshot() async throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let view = LodyChatView(frame: window.bounds)
    window.addSubview(view)
    window.makeKeyAndVisible()
    await waitForApplyToSettle(view)

    view.setEmptyText("What would you like to do next?")
    view.setEntries("not valid json", animate: false)
    view.scheduleUpdate()
    let failed = expectation(description: "decode failure surfaced")
    func pollFailure() {
      if view.displayError != nil { failed.fulfill() }
      else { DispatchQueue.main.async(execute: pollFailure) }
    }
    DispatchQueue.main.async(execute: pollFailure)
    await fulfillment(of: [failed], timeout: 5)

    XCTAssertEqual(view.displayError, String(localized: "native.chat.error.transcript", bundle: .lody))
    XCTAssertTrue(view.empty.isHidden, "Empty welcome prompt must stay hidden when displayError is shown")

    let validJSON = """
    [{"id":"u1","role":"user","status":"handled","finished":true,
      "items":[{"itemId":"t1","type":"text","text":"recovered"}]}]
    """
    view.setEntries(validJSON, animate: false)
    view.scheduleUpdate()
    let recovered = expectation(description: "recovered after valid snapshot")
    func pollRecovered() {
      if view.displayError == nil && view.dataSource.indexPath(for: "u1:user") != nil {
        recovered.fulfill()
      } else {
        DispatchQueue.main.async(execute: pollRecovered)
      }
    }
    DispatchQueue.main.async(execute: pollRecovered)
    await fulfillment(of: [recovered], timeout: 5)
    XCTAssertNil(view.displayError)
    XCTAssertTrue(view.empty.isHidden)
  }

  func testStreamingProseAboveTrailingProposalCardPinsCardWithoutJitter() async throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let view = LodyChatView(frame: window.bounds)
    window.addSubview(view)
    window.makeKeyAndVisible()
    view.layoutIfNeeded()

    func makeEntries(prose: String) throws -> [ChatEntry] {
      let raw: [[String: Any]] = [
        [
          "id": "u1",
          "role": "user",
          "status": "completed",
          "finished": true,
          "startedAt": 1700000000000.0,
          "items": [["itemId": "ut1", "type": "text", "text": "Create a schedule and write a long story."]],
        ],
        [
          "id": "a1",
          "role": "assistant",
          "status": "running",
          "finished": false,
          "userTurnId": "u1",
          "startedAt": 1700000001000.0,
          "items": [["itemId": "t1", "type": "text", "text": prose]],
        ],
        [
          "id": "sys1",
          "role": "system",
          "status": "completed",
          "finished": true,
          "startedAt": 1700000002000.0,
          "items": [[
            "itemId": "prop1",
            "type": "system_notice",
            "name": "schedule_proposal",
            "proposal": [
              "kind": "schedule",
              "action": "create",
              "title": "Every minute hello",
              "prompt": "Reply only with hello.",
              "destination": "current",
              "rule": ["kind": "minutes", "every": 1],
            ],
          ]],
        ],
      ]
      let data = try JSONSerialization.data(withJSONObject: raw)
      return try JSONDecoder().decode([ChatEntry].self, from: data)
    }

    // Start with >1024 UTF-16 chars so rowHeights smoothing is bypassed, matching the long-story streaming case.
    var prose = (1...24).map { "Initial paragraph \($0) with enough narrative detail to overflow the viewport cleanly." }.joined(separator: "\n\n")
    XCTAssertGreaterThan(prose.utf16.count, 1024)
    view.transcript.entries = try makeEntries(prose: prose)
    view.applyRows()
    await waitForApplyToSettle(view)

    let proposalRowID = try XCTUnwrap(
      view.dataSource.snapshot().itemIdentifiers.first(where: { view.rows[$0]?.kind == "proposal" }),
      "Expected trailing proposal card row"
    )
    func cardScreenMinY() throws -> CGFloat {
      let index = try XCTUnwrap(view.dataSource.indexPath(for: proposalRowID))
      let frame = try XCTUnwrap(view.collection.layoutAttributesForItem(at: index)?.frame)
      return frame.minY - view.collection.contentOffset.y
    }

    let restingY = try cardScreenMinY()
    XCTAssertTrue(view.followsBottom)
    XCTAssertTrue(view.pinTrailingCardToBottom)
    XCTAssertEqual(view.collection.contentOffset.y, view.bottomOffset, accuracy: 0.5)

    // Append multiple multi-paragraph bursts and verify the trailing proposal card never drops or bounces.
    for burst in 1...6 {
      prose += "\n\nBurst \(burst) first paragraph.\n\nBurst \(burst) second paragraph with additional lines to trigger a sudden height jump."
      view.transcript.entries = try makeEntries(prose: prose)
      view.applyRows()
      await waitForApplyToSettle(view)
      XCTAssertEqual(view.collection.contentOffset.y, view.bottomOffset, accuracy: 0.5, "Burst \(burst) must stay synchronously pinned to bottomOffset")
      let currentY = try cardScreenMinY()
      XCTAssertEqual(currentY, restingY, accuracy: 0.5, "Burst \(burst) must keep trailing proposal card stationary on screen")
    }

    // Pausing follow preserves reading position instead of snapping back to the card.
    view.pauseTracking()
    let pausedOffset = max(-view.collection.adjustedContentInset.top, view.bottomOffset - 300)
    view.collection.setContentOffset(CGPoint(x: 0, y: pausedOffset), animated: false)
    prose += "\n\nMore streaming prose while user reads history."
    view.transcript.entries = try makeEntries(prose: prose)
    view.applyRows()
    await waitForApplyToSettle(view)
    XCTAssertFalse(view.followsBottom)
    XCTAssertFalse(view.pinTrailingCardToBottom)
    XCTAssertLessThan(view.collection.contentOffset.y, view.bottomOffset - 100)
  }

  func testIncrementalStreamingFastPathSkipsSnapshotAndInvalidatesOnlyOnHeightChange() async throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let view = LodyChatView(frame: window.bounds)
    let spyLayout = SpyCollectionLayout()
    spyLayout.minimumLineSpacing = 0
    spyLayout.minimumInteritemSpacing = 0
    spyLayout.sectionInset = UIEdgeInsets(
      top: ChatReadingColumn.sectionTop,
      left: ChatReadingColumn.cellMargin,
      bottom: ChatReadingColumn.sectionBottom,
      right: ChatReadingColumn.cellMargin
    )
    view.collection.collectionViewLayout = spyLayout
    let spySource = InlineCompletionDataSource(collectionView: view.collection) { [weak view] collection, index, id in
      guard let view, let row = view.rows[id] else {
        return collection.dequeueReusableCell(withReuseIdentifier: "fallback", for: index)
      }
      if row.kind == "text" {
        let cell = collection.dequeueReusableCell(withReuseIdentifier: "markdown", for: index) as! ChatMarkdownCell
        let width = ChatCell.textWidth(row, width: view.transcriptItemWidth)
        cell.configure(
          row,
          markdown: view.store.view(id: id, text: row.text, secondary: false, streaming: row.streaming, width: width)
        )
        return cell
      }
      return collection.dequeueReusableCell(withReuseIdentifier: "fallback", for: index)
    }
    view.dataSource = spySource
    window.addSubview(view)
    window.makeKeyAndVisible()
    view.layoutIfNeeded()
    await waitForApplyToSettle(view)

    func streamingEntries(_ text: String) throws -> [ChatEntry] {
      let raw: [[String: Any]] = [
        [
          "id": "u1", "role": "user", "status": "completed", "finished": true,
          "startedAt": 1700000000000.0,
          "items": [["itemId": "ut1", "type": "text", "text": "Stream test"]],
        ],
        [
          "id": "a1", "role": "assistant", "status": "running", "finished": false,
          "userTurnId": "u1", "startedAt": 1700000001000.0,
          "items": [["itemId": "t1", "type": "text", "text": text]],
        ],
      ]
      return try JSONDecoder().decode([ChatEntry].self, from: JSONSerialization.data(withJSONObject: raw))
    }

    // Initial commit goes through diffable snapshot apply once.
    let initialText = String(repeating: "Word ", count: 220) + "A"
    XCTAssertGreaterThan(initialText.utf16.count, 1024)
    view.transcript.entries = try streamingEntries(initialText)
    view.applyRows()
    await waitForApplyToSettle(view)
    view.collection.layoutIfNeeded()
    let applyCountAfterInitial = spySource.applications

    // Same-line token append: zero snapshot applies AND zero layout invalidations.
    spyLayout.invalidationCount = 0
    view.transcript.entries = try streamingEntries(initialText + "B")
    view.applyRows()
    await waitForApplyToSettle(view)
    XCTAssertEqual(spySource.applications, applyCountAfterInitial, "Streaming fast path must bypass dataSource.apply")
    XCTAssertEqual(spyLayout.invalidationCount, 0, "Unchanged row height must skip invalidateLayout")

    // Multi-paragraph growth: still zero snapshot applies, but layout invalidates to reflect new height.
    spyLayout.invalidationCount = 0
    view.transcript.entries = try streamingEntries(initialText + "B\n\nSecond paragraph.\n\nThird paragraph.")
    view.applyRows()
    await waitForApplyToSettle(view)
    XCTAssertEqual(spySource.applications, applyCountAfterInitial, "Height growth in place still bypasses dataSource.apply")
    XCTAssertGreaterThan(spyLayout.invalidationCount, 0, "Growing row height must invalidate collection layout")
  }

  func testFinishedEntryCacheScopesExpandedThoughtsPerTurn() throws {
    let json = """
    [
      {"id":"u1","role":"user","status":"completed","finished":true,"startedAt":1700000000000,
       "items":[{"itemId":"ut1","type":"text","text":"First"}]},
      {"id":"a1","role":"assistant","status":"completed","finished":true,"userTurnId":"u1",
       "startedAt":1700000001000,"endedAt":1700000005000,
       "items":[
         {"itemId":"th1","type":"thought","text":"First thought"},
         {"itemId":"t1","type":"text","text":"First answer"}
       ]},
      {"id":"u2","role":"user","status":"completed","finished":true,"startedAt":1700000010000,
       "items":[{"itemId":"ut2","type":"text","text":"Second"}]},
      {"id":"a2","role":"assistant","status":"completed","finished":true,"userTurnId":"u2",
       "startedAt":1700000011000,"endedAt":1700000015000,
       "items":[
         {"itemId":"th2","type":"thought","text":"Second thought"},
         {"itemId":"t2","type":"text","text":"Second answer"}
       ]}
    ]
    """
    let decoded = try PreparedChatEntries.decode(json)
    var transcript = ChatTranscript(entries: decoded, expandedWork: ["a1", "a2"])
    let collapsed = transcript.rows(now: 1700000020000)
    XCTAssertFalse(collapsed.contains { $0.id == "a1:th1" })
    XCTAssertFalse(collapsed.contains { $0.id == "a2:th2" })

    // Expanding thought on turn a1 must reveal a1:th1 while leaving a2's rows identical.
    transcript.expandedThoughts.insert("a1:process")
    let expandedA1 = transcript.rows(now: 1700000020000)
    XCTAssertTrue(expandedA1.contains { $0.id == "a1:th1" })
    XCTAssertFalse(expandedA1.contains { $0.id == "a2:th2" })
    XCTAssertEqual(
      collapsed.filter { $0.entryID == "a2" },
      expandedA1.filter { $0.entryID == "a2" }
    )
  }

  func testChatMetaTimeHandlesExtremeFiniteAndInvalidTimestampsWithoutCrashing() throws {
    let validNow = 1_700_000_020_000.0
    let validEnded = 1_700_000_000_000.0
    XCTAssertFalse(ChatMetaTime.label(validEnded, now: validNow).isEmpty)
    XCTAssertEqual(ChatMetaTime.label(nil, now: validNow), "")
    XCTAssertEqual(ChatMetaTime.label(0, now: validNow), "")
    XCTAssertEqual(ChatMetaTime.label(-1000, now: validNow), "")
    XCTAssertEqual(ChatMetaTime.label(.nan, now: validNow), "")
    XCTAssertEqual(ChatMetaTime.label(.infinity, now: validNow), "")
    XCTAssertEqual(ChatMetaTime.label(1e23, now: validNow), "")
    XCTAssertEqual(ChatMetaTime.label(.greatestFiniteMagnitude, now: validNow), "")
    XCTAssertEqual(ChatMetaTime.label(validEnded, now: 1e23), "")

    let malformedJSON = """
    [
      {"id":"u1","role":"user","status":"completed","finished":true,"startedAt":1700000000000,
       "items":[{"itemId":"ut1","type":"text","text":"Hi"}]},
      {"id":"a1","role":"assistant","status":"completed","finished":true,"userTurnId":"u1",
       "startedAt":1700000001000,"endedAt":1e23,
       "items":[{"itemId":"t1","type":"text","text":"Reply"}]}
    ]
    """
    let decoded = try PreparedChatEntries.decode(malformedJSON)
    let transcript = ChatTranscript(entries: decoded)
    let rows = transcript.rows(now: validNow)
    XCTAssertTrue(rows.contains { $0.id == "a1:t1" })
  }

  func testDurationFastPathUpdatesSubtitleAndChevronWhenNonClockFieldsChange() async throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let view = LodyChatView(frame: window.bounds)
    window.addSubview(view)
    window.makeKeyAndVisible()
    await waitForApplyToSettle(view)

    let initialJSON = """
    [
      {"id":"u1","role":"user","status":"handled","finished":true,"startedAt":1700000000000,
       "items":[{"itemId":"ut1","type":"text","text":"Run checks"}]},
      {"id":"a1","role":"assistant","status":"running","finished":false,"userTurnId":"u1",
       "startedAt":1700000001000,
       "items":[{"itemId":"t1","type":"text","text":"Working..."}]}
    ]
    """
    view.transcript.entries = try PreparedChatEntries.decode(initialJSON)
    view.applyRows()
    await waitForApplyToSettle(view)
    view.layoutIfNeeded()
    view.collection.layoutIfNeeded()

    let durationID = "u1:duration"
    let indexPath = try XCTUnwrap(view.dataSource.indexPath(for: durationID))
    let cell = try XCTUnwrap(view.collection.cellForItem(at: indexPath) as? ChatCell)
    XCTAssertTrue(cell.processDetail.isHidden)

    // Clock-only change helper must accept text/workDurationMs changes and reject detail/actionable changes.
    let baseRow = try XCTUnwrap(view.rows[durationID])
    var clockOnly = baseRow
    clockOnly.text = "Working for 5s"
    clockOnly.workDurationMs = 5_000
    XCTAssertTrue(LodyChatView.isDurationClockOnlyChange(old: baseRow, new: clockOnly))
    var detailChanged = clockOnly
    detailChanged.detail = "Running unit tests"
    XCTAssertFalse(LodyChatView.isDurationClockOnlyChange(old: baseRow, new: detailChanged))

    // Changing liveStatusLabel keeps exact row order and updates only the duration row's detail.
    view.setLiveStatusLabel("Reading App.swift")
    await waitForApplyToSettle(view)
    XCTAssertFalse(cell.processDetail.isHidden)
    XCTAssertEqual(cell.processDetail.text, "Reading App.swift")

    // Changing detail again while row order stays fixed must update the displayed subtitle.
    view.setLiveStatusLabel("Running swift test")
    await waitForApplyToSettle(view)
    XCTAssertFalse(cell.processDetail.isHidden)
    XCTAssertEqual(cell.processDetail.text, "Running swift test")
  }

  func testLegacyUserMentionWithoutStructuredReferencesRetainsChipDecorations() async throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let view = LodyChatView(frame: window.bounds)
    window.addSubview(view)
    window.makeKeyAndVisible()
    await waitForApplyToSettle(view)

    let legacyJSON = """
    [{"id":"u1","role":"user","status":"completed","finished":true,
      "items":[{"itemId":"t1","type":"text","text":"Please inspect @Sources/App.swift and #123"}]}]
    """
    view.transcript.entries = try PreparedChatEntries.decode(legacyJSON)
    view.applyRows()
    await waitForApplyToSettle(view)
    view.layoutIfNeeded()
    view.collection.layoutIfNeeded()

    let row = try XCTUnwrap(view.rows["u1:user"])
    XCTAssertTrue(row.references.isEmpty)
    XCTAssertTrue(view.decoratedText(for: row).hasChipDecorations)

    let path = try XCTUnwrap(view.dataSource.indexPath(for: "u1:user"))
    let cell = try XCTUnwrap(view.collection.cellForItem(at: path) as? ChatCell)
    XCTAssertTrue(cell.messageContent.hasChipDecorations)
  }

  func testRefreshTextRenderingRebindsMarkdownSelectionGroupsToNewLabels() async throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let view = LodyChatView(frame: window.bounds)
    window.addSubview(view)
    window.makeKeyAndVisible()
    await waitForApplyToSettle(view)

    let json = """
    [
      {"id":"u1","role":"user","status":"completed","finished":true,"startedAt":1700000000000,
       "items":[{"itemId":"ut1","type":"text","text":"Explain cache"}]},
      {"id":"a1","role":"assistant","status":"completed","finished":true,"userTurnId":"u1",
       "startedAt":1700000001000,"endedAt":1700000005000,
       "items":[{"itemId":"t1","type":"text","text":"First paragraph.\\n\\nSecond paragraph."}]}
    ]
    """
    view.transcript.entries = try PreparedChatEntries.decode(json)
    view.applyRows()
    await waitForApplyToSettle(view)
    view.layoutIfNeeded()
    view.collection.layoutIfNeeded()

    let path = try XCTUnwrap(view.dataSource.indexPath(for: "a1:t1"))
    let cell = try XCTUnwrap(view.collection.cellForItem(at: path) as? ChatMarkdownCell)
    let oldLabels = cell.selectionLabels
    XCTAssertFalse(oldLabels.isEmpty)
    let initialGroup = try XCTUnwrap(view.markdownSelections["a1:t1"])
    XCTAssertTrue(initialGroup.labels.elementsEqual(oldLabels, by: ===))

    // Changing mentionRepository calls refreshTextRendering(), clearing ChatMarkdownStore's view pool
    // and reconfiguring visible cells with freshly built ChatMarkdownView/TextLabel instances.
    view.mentionRepository = "LodyAI/lody-ios"
    view.collection.layoutIfNeeded()

    let updatedCell = try XCTUnwrap(view.collection.cellForItem(at: path) as? ChatMarkdownCell)
    let newLabels = updatedCell.selectionLabels
    XCTAssertFalse(newLabels.isEmpty)
    XCTAssertFalse(oldLabels.elementsEqual(newLabels, by: ===))
    let reboundGroup = try XCTUnwrap(view.markdownSelections["a1:t1"])
    XCTAssertTrue(reboundGroup.labels.elementsEqual(newLabels, by: ===))
  }

  private func multiTurnEntries(
    turns: [(id: String, prompt: String, reply: String)],
    trailingQueuedUser: (id: String, prompt: String)?
  ) throws -> [ChatEntry] {
    var raw: [[String: Any]] = []
    var ts: Double = 1700000000000
    for turn in turns {
      raw.append([
        "id": turn.id,
        "role": "user",
        "status": "completed",
        "finished": true,
        "startedAt": ts,
        "items": [["itemId": "\(turn.id)-t", "type": "text", "text": turn.prompt]],
      ])
      ts += 1000
      raw.append([
        "id": "a-\(turn.id)",
        "role": "assistant",
        "status": "completed",
        "finished": true,
        "userTurnId": turn.id,
        "startedAt": ts,
        "endedAt": ts + 1000,
        "items": [["itemId": "a-\(turn.id)-t", "type": "text", "text": turn.reply]],
      ])
      ts += 2000
    }
    if let queued = trailingQueuedUser {
      raw.append([
        "id": queued.id,
        "role": "user",
        "status": "queued",
        "sendStatus": "queued",
        "finished": false,
        "startedAt": ts,
        "items": [["itemId": "\(queued.id)-t", "type": "text", "text": queued.prompt]],
      ])
    }
    let data = try JSONSerialization.data(withJSONObject: raw)
    return try JSONDecoder().decode([ChatEntry].self, from: data)
  }

  private func runningTurnEntries(finished: Bool, endedAt: Double?) throws -> [ChatEntry] {
    let ended = endedAt.map { ",\"endedAt\":\($0)" } ?? ""
    let json = """
    [
      {"id":"u1","role":"user","status":"completed","finished":true,"startedAt":1700000000000,
       "items":[{"itemId":"ut1","type":"text","text":"help"}]},
      {"id":"a1","role":"assistant","status":"\(finished ? "completed" : "running")","finished":\(finished),"userTurnId":"u1","startedAt":1700000001000\(ended),
       "items":[
         {"itemId":"tool1","type":"tool_call","kind":"read","title":"Read file","status":"completed"},
         {"itemId":"t1","type":"text","text":"Done."}
       ]}
    ]
    """
    return try JSONDecoder().decode([ChatEntry].self, from: Data(json.utf8))
  }

  func testCollapsingThoughtGroupWhileStreamingTailIsDeferredHidesBothThoughtsAndTools() async throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let view = LodyChatView(frame: window.bounds)
    window.addSubview(view)
    window.makeKeyAndVisible()
    await waitForApplyToSettle(view)

    let longParagraph = String(repeating: "Checking repository state across branches. ", count: 25)
    let json = """
    [
      {"id":"u1","role":"user","status":"handled","finished":true,"startedAt":1700000000000,
       "items":[{"itemId":"ut1","type":"text","text":"Fix robots.txt"}]},
      {"id":"a1","role":"assistant","status":"running","finished":false,"userTurnId":"u1",
       "startedAt":1700000001000,
       "items":[
         {"itemId":"th1","type":"thought","text":"\(longParagraph)"},
         {"itemId":"tc1","type":"tool_call","kind":"execute","title":"git status -s","status":"completed"},
         {"itemId":"th2","type":"thought","text":"\(longParagraph)"},
         {"itemId":"tc2","type":"tool_call","kind":"read","title":"robots.txt","path":"robots.txt","status":"completed"},
         {"itemId":"th3","type":"thought","text":"\(longParagraph)"}
       ]}
    ]
    """
    view.transcript.entries = try PreparedChatEntries.decode(json)
    view.expandedThoughts.insert("a1:process")
    view.applyRows()
    await waitForApplyToSettle(view)
    view.layoutIfNeeded()
    view.collection.layoutIfNeeded()

    // Scroll to the top so the streaming thought tail (a1:th3) moves offscreen and defers the entry.
    view.pauseTracking()
    view.collection.setContentOffset(CGPoint(x: 0, y: -view.collection.adjustedContentInset.top), animated: false)
    view.updateDeferredStreams()
    XCTAssertNotNil(view.deferredRows["a1"], "Expected offscreen streaming thought tail to defer entry a1")

    // Tap the summary disclosure to collapse the group.
    let summaryIndexPath = try XCTUnwrap(view.dataSource.indexPath(for: "a1:process"))
    view.collectionView(view.collection, didSelectItemAt: summaryIndexPath)
    await waitForApplyToSettle(view)

    let collapsedIDs = view.dataSource.snapshot().itemIdentifiers
    XCTAssertFalse(view.expandedThoughts.contains("a1:process"))
    XCTAssertEqual(view.rows["a1:process"]?.disclosed, false)
    XCTAssertNil(view.deferredRows["a1"])
    XCTAssertFalse(collapsedIDs.contains("a1:th1"), "Collapsed group must hide thought rows")
    XCTAssertFalse(collapsedIDs.contains("a1:tc1"), "Collapsed group must hide tool rows")
    XCTAssertFalse(collapsedIDs.contains("a1:th2"), "Collapsed group must hide all thought rows")
    XCTAssertFalse(collapsedIDs.contains("a1:tc2"), "Collapsed group must hide all tool rows")
    XCTAssertFalse(collapsedIDs.contains("a1:th3"), "Collapsed group must hide streaming thought tail")

    // Re-expand the group and verify thoughts and tools return in exact interleaved order.
    let reopenIndexPath = try XCTUnwrap(view.dataSource.indexPath(for: "a1:process"))
    view.collectionView(view.collection, didSelectItemAt: reopenIndexPath)
    await waitForApplyToSettle(view)

    let reopenedIDs = view.dataSource.snapshot().itemIdentifiers.filter { $0.hasPrefix("a1:") }
    XCTAssertEqual(reopenedIDs, ["a1:process", "a1:th1", "a1:tc1", "a1:th2", "a1:tc2", "a1:th3"])
  }

  func testExpandingThoughtGroupWhileLaterStreamingTextIsDeferredShowsThoughtsAndToolsInOrder() async throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let view = LodyChatView(frame: window.bounds)
    window.addSubview(view)
    window.makeKeyAndVisible()
    await waitForApplyToSettle(view)

    let tallAnswer = Array(repeating: "Detailed explanation paragraph for scrolling offscreen.", count: 40).joined(separator: "\\n\\n")
    let json = """
    [
      {"id":"u1","role":"user","status":"handled","finished":true,"startedAt":1700000000000,
       "items":[{"itemId":"ut1","type":"text","text":"Explain changes"}]},
      {"id":"a1","role":"assistant","status":"running","finished":false,"userTurnId":"u1",
       "startedAt":1700000001000,
       "items":[
         {"itemId":"th1","type":"thought","text":"Inspecting configuration files"},
         {"itemId":"tc1","type":"tool_call","kind":"read","title":"robots.txt","path":"robots.txt","status":"completed"},
         {"itemId":"t1","type":"text","text":"\(tallAnswer)"}
       ]}
    ]
    """
    view.transcript.entries = try PreparedChatEntries.decode(json)
    view.applyRows()
    await waitForApplyToSettle(view)
    view.layoutIfNeeded()
    view.collection.layoutIfNeeded()

    // Scroll to the top so the streaming text tail (a1:t1) is offscreen and defers entry a1.
    view.pauseTracking()
    view.collection.setContentOffset(CGPoint(x: 0, y: -view.collection.adjustedContentInset.top), animated: false)
    view.updateDeferredStreams()
    XCTAssertNotNil(view.deferredRows["a1"], "Expected offscreen streaming text tail to defer entry a1")

    // Tap the collapsed thought+tool summary while entry a1 is deferred.
    let summaryIndexPath = try XCTUnwrap(view.dataSource.indexPath(for: "a1:process"))
    view.collectionView(view.collection, didSelectItemAt: summaryIndexPath)
    await waitForApplyToSettle(view)

    let ids = view.dataSource.snapshot().itemIdentifiers.filter { $0.hasPrefix("a1:") }
    XCTAssertEqual(ids, ["a1:process", "a1:th1", "a1:tc1", "a1:t1"])
  }

  func testTurnFinishingAndFoldingDeferredStreamingThoughtShowsFinalAnswerWithoutStaleThoughts() async throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let view = LodyChatView(frame: window.bounds)
    window.addSubview(view)
    window.makeKeyAndVisible()
    await waitForApplyToSettle(view)

    let longParagraph = String(repeating: "Inspecting repository files across worktrees. ", count: 25)
    let runningJSON = """
    [
      {"id":"u1","role":"user","status":"handled","finished":true,"startedAt":1700000000000,
       "items":[{"itemId":"ut1","type":"text","text":"Check status"}]},
      {"id":"a1","role":"assistant","status":"running","finished":false,"userTurnId":"u1",
       "startedAt":1700000001000,
       "items":[
         {"itemId":"th1","type":"thought","text":"\(longParagraph)"},
         {"itemId":"tc1","type":"tool_call","kind":"execute","title":"git status","status":"completed"},
         {"itemId":"th2","type":"thought","text":"\(longParagraph)"},
         {"itemId":"tc2","type":"tool_call","kind":"read","title":"robots.txt","path":"robots.txt","status":"completed"},
         {"itemId":"th3","type":"thought","text":"\(longParagraph)"}
       ]}
    ]
    """
    view.transcript.entries = try PreparedChatEntries.decode(runningJSON)
    view.expandedThoughts.insert("a1:process")
    view.applyRows()
    await waitForApplyToSettle(view)
    view.layoutIfNeeded()
    view.collection.layoutIfNeeded()

    view.pauseTracking()
    view.collection.setContentOffset(CGPoint(x: 0, y: -view.collection.adjustedContentInset.top), animated: false)
    view.updateDeferredStreams()
    XCTAssertNotNil(view.deferredRows["a1"], "Expected offscreen streaming thought tail to defer entry a1")

    // Turn finishes with a final answer while a1 is deferred (expandedWork is not pinned).
    let finishedJSON = """
    [
      {"id":"u1","role":"user","status":"handled","finished":true,"startedAt":1700000000000,
       "items":[{"itemId":"ut1","type":"text","text":"Check status"}]},
      {"id":"a1","role":"assistant","status":"completed","finished":true,"userTurnId":"u1",
       "startedAt":1700000001000,"endedAt":1700000010000,
       "items":[
         {"itemId":"th1","type":"thought","text":"\(longParagraph)"},
         {"itemId":"tc1","type":"tool_call","kind":"execute","title":"git status","status":"completed"},
         {"itemId":"th2","type":"thought","text":"\(longParagraph)"},
         {"itemId":"tc2","type":"tool_call","kind":"read","title":"robots.txt","path":"robots.txt","status":"completed"},
         {"itemId":"th3","type":"thought","text":"\(longParagraph)"},
         {"itemId":"ans1","type":"text","text":"All clean."}
       ]}
    ]
    """
    view.transcript.entries = try PreparedChatEntries.decode(finishedJSON)
    view.applyRows()
    await waitForApplyToSettle(view)

    let ids = view.dataSource.snapshot().itemIdentifiers
    XCTAssertNil(view.deferredRows["a1"])
    XCTAssertTrue(ids.contains("a1:ans1"), "Final answer must appear once folded thoughts disappear; got ids=\(ids) error=\(String(describing: view.displayError))")
    XCTAssertFalse(ids.contains("a1:th1"), "Folded thought must not linger after completion")
    XCTAssertFalse(ids.contains("a1:th3"), "Folded streaming thought must not linger after completion")
  }

  private func waitForApplyToSettle(_ view: LodyChatView) async {
    let settled = expectation(description: "apply settled")
    func check() {
      if !view.applying && !view.needsApply && !view.needsTextRefresh {
        settled.fulfill()
      } else {
        DispatchQueue.main.async(execute: check)
      }
    }
    DispatchQueue.main.async(execute: check)
    await fulfillment(of: [settled], timeout: 5)
  }
}
