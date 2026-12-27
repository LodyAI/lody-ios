import Foundation
import UIKit
import XCTest
@testable import LodyKit

/// Dragging a conversation onto a conversation page references it (web `session-mention-drag.ts`).
@MainActor
final class SessionReferenceDragTests: XCTestCase {
  private let state = SessionListState(userId: "u1", workspaceId: "w1")
  private var window: UIWindow?

  override func tearDown() async throws {
    window?.isHidden = true
    window = nil
  }

  private func makeWindow() -> UIWindow {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    window.makeKeyAndVisible()
    self.window = window
    return window
  }

  private func makeEditableComposer(in window: UIWindow) -> ChatComposerView {
    let composer = ChatComposerView(frame: CGRect(x: 0, y: 520, width: 390, height: 220))
    composer.cardStyle = true
    composer.setComposerState(#"{"editable":true,"canSend":true}"#)
    window.addSubview(composer)
    composer.layoutIfNeeded()
    return composer
  }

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

  func testComposerRelayPreservesTextDropDelegate() {
    let window = makeWindow()
    let sourceView = LodyComposerView(frame: CGRect(x: 0, y: 500, width: 390, height: 120))
    sourceView.composerRelay = true
    sourceView.onRelayReady = { [weak sourceView] _ in sourceView?.removeFromSuperview() }
    window.addSubview(sourceView)
    sourceView.layoutIfNeeded()

    let pendingId = "relay-drop-\(UUID().uuidString.lowercased())"
    let prepared = sourceView.composer.prepareSend?([
      "id": pendingId, "text": "Hello", "queue": false, "guide": false,
      "startedAt": 1000.0, "attachments": [] as [[String: Any]],
    ])
    XCTAssertEqual(prepared, true)

    let chat = LodyChatView(frame: window.bounds)
    chat.hasAppeared = true
    window.addSubview(chat)
    chat.layoutIfNeeded()

    let oldComposer = chat.composer
    let target = SessionReferenceDropTarget(host: chat)
    target.attach(to: oldComposer.input)
    XCTAssertTrue(oldComposer.input.textDropDelegate === target)

    let pendingJSON = #"{"id":"\#(pendingId)","text":"Hello","attachments":[],"status":"Sending"}"#
    chat.setPendingSendJSON(pendingJSON)
    chat.layoutIfNeeded()

    XCTAssertTrue(chat.composer === sourceView.composer, "LodyChatView should adopt the relayed composer")
    XCTAssertTrue(chat.composer.input.textDropDelegate === target, "adopted composer must keep SessionReferenceDropTarget as textDropDelegate")
    XCTAssertNil(oldComposer.input.textDropDelegate, "retired composer must release textDropDelegate")
  }

  func testDropOverlayHandlesZeroAndNarrowBoundsWithoutNonFiniteGeometry() {
    let host = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let overlay = SessionReferenceDropOverlay(frame: .zero)
    host.addSubview(overlay)

    for rect in [
      CGRect.zero,
      CGRect(x: 0, y: 0, width: 20, height: 20),
      CGRect(x: 0, y: 0, width: 320, height: 20),
      CGRect(x: 0, y: 0, width: 20, height: 200),
    ] {
      overlay.frame = rect
      overlay.setNeedsLayout()
      overlay.layoutIfNeeded()
      XCTAssertTrue(overlay.pill.isHidden, "overlay pill must hide when inset rect is empty/null for \(rect)")
      XCTAssertNil(overlay.outline.path, "outline path must clear when inset rect is empty/null for \(rect)")
      XCTAssertTrue(overlay.pill.frame.origin.x.isFinite && overlay.pill.frame.origin.y.isFinite)
    }

    for rect in [
      CGRect(x: 0, y: 0, width: 40, height: 60),
      CGRect(x: 0, y: 0, width: 390, height: 600),
    ] {
      overlay.frame = rect
      overlay.setNeedsLayout()
      overlay.layoutIfNeeded()
      XCTAssertFalse(overlay.pill.isHidden, "overlay pill should show for valid bounds \(rect)")
      XCTAssertNotNil(overlay.outline.path)
      XCTAssertTrue(
        overlay.pill.frame.origin.x.isFinite && overlay.pill.frame.origin.y.isFinite
          && overlay.pill.frame.width.isFinite && overlay.pill.frame.height.isFinite
          && overlay.pill.frame.width >= 0 && overlay.pill.frame.height >= 0
      )
    }
  }

  func testInsertDroppedReferencesSpacesAfterEmojiAndRespectsChipBoundaries() {
    let window = makeWindow()
    let composer = makeEditableComposer(in: window)
    let first = SessionReferenceDrag(scope: "u1:w1", sessionId: "s1", title: "Alpha")
    let second = SessionReferenceDrag(scope: "u1:w1", sessionId: "s2", title: "Beta")

    composer.input.text = "Check 😀"
    XCTAssertTrue(composer.insertDroppedReferences([first.segment], at: nil))
    XCTAssertEqual(composer.input.text, "Check 😀 @Alpha ", "a non-BMP emoji before the drop still gets a separating space")
    XCTAssertTrue(composer.input.referenceWireTokens.contains("@session:s1"))

    // Dropping directly inside the existing chip snaps to its edge instead of splitting the token.
    composer.input.text = ""
    XCTAssertTrue(composer.insertDroppedReferences([first.segment], at: nil))
    XCTAssertEqual(composer.input.text, "@Alpha ")
    // Place the caret inside @Alpha (offset 2 -> snaps to leading edge 0) while input is focused.
    XCTAssertTrue(composer.input.becomeFirstResponder())
    composer.input.selectedRange = NSRange(location: 2, length: 0)
    XCTAssertTrue(composer.insertDroppedReferences([second.segment], at: nil))
    XCTAssertEqual(composer.input.referenceWireTokens, ["@session:s1", "@session:s2"])
    XCTAssertEqual(composer.input.markdown, "@session:s2 @session:s1 ")
  }

  func testReferenceWireTokensDetectsPastedSessionLinkAsDuplicate() {
    let window = makeWindow()
    let composer = makeEditableComposer(in: window)
    let pasted = ChatExpandedReferenceParser.parse("See [@Fix login](lody://session/s1)")
    XCTAssertNotNil(pasted)
    if let pasted {
      composer.input.insertSegments(pasted, replacing: NSRange(location: 0, length: 0))
    }
    XCTAssertEqual(ChatComposerInput.canonicalSessionToken(from: "[@Fix login](lody://session/s1)"), "@session:s1")
    XCTAssertTrue(composer.input.referenceWireTokens.contains("@session:s1"))

    let drag = SessionReferenceDrag(scope: "u1:w1", sessionId: "s1", title: "Fix login")
    let verdict = SessionReferenceDropVerdict.of(
      drag, scope: "u1:w1", current: "s0", editable: true,
      referenced: composer.input.referenceWireTokens, target: SessionItem(id: "s1"), pendingIds: []
    )
    XCTAssertEqual(verdict, .duplicate)
  }

  func testTabsOverlayClosesSynchronouslyWhenSteppedAsideAndDragEnds() {
    let window = makeWindow()
    let host = UIViewController()
    window.rootViewController = host
    host.loadViewIfNeeded()
    host.view.frame = window.bounds
    host.view.layoutIfNeeded()

    let drag = SessionReferenceDrag(scope: "u1:w1", sessionId: "s2", title: "Other")
    let panel = ChatTabsPanel(
      state: ChatTabsState(
        tabs: [
          ChatTabItem(id: "s1", title: "Current", attention: nil, current: true),
          ChatTabItem(id: "s2", title: "Other", attention: nil, current: false, reference: drag),
        ],
        closed: []
      ),
      onSelect: { _ in }, onClose: { _ in }, onRestore: { _ in }
    )
    let overlay = ChatTabsOverlay.present(panel, tabs: 2, in: host)
    XCTAssertTrue(ChatTabsOverlay.shown(in: host.view) === overlay)
    XCTAssertEqual(host.children.count, 1)

    overlay.stepAsideForDrop()
    XCTAssertFalse(overlay.isUserInteractionEnabled)
    XCTAssertTrue(ChatTabsOverlay.shown(in: host.view) === overlay)

    let dummySession = FakeDragSession(items: [drag.dragItem()], location: .zero)
    let dummyInteraction = UIDragInteraction(delegate: overlay)
    overlay.dragInteraction(dummyInteraction, session: dummySession, didEndWith: .cancel)

    XCTAssertNil(overlay.superview, "a stepped-aside Tabs overlay must remove itself when its drag ends anywhere")
    XCTAssertEqual(host.children.count, 0, "the hosted SwiftUI Tabs controller must detach when the drag ends")
    XCTAssertNil(ChatTabsOverlay.shown(in: host.view))

    // Idempotent second close must not crash or re-detach.
    var doneCount = 0
    overlay.close { doneCount += 1 }
    XCTAssertEqual(doneCount, 1)
  }

  func testDropTargetNestedSurfacesPreventFlickerAndDuplicateEndAndRejectUnsupportedNonReferenceDrops() {
    let window = makeWindow()
    let host = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let composer = makeEditableComposer(in: window)
    composer.frame = CGRect(x: 0, y: 600, width: 390, height: 180)
    host.addSubview(composer)
    window.addSubview(host)
    host.layoutIfNeeded()

    let target = SessionReferenceDropTarget(host: host)
    target.verdict = { _ in .accept }
    target.area = { UIEdgeInsets(top: 56, left: 0, bottom: 64, right: 0) }
    var endCount = 0
    target.onEnd = { endCount += 1 }
    target.attach(to: composer.input)

    let drag = SessionReferenceDrag(scope: "u1:w1", sessionId: "s2", title: "Other")
    let localDrag = FakeDragSession(items: [drag.dragItem()], location: CGPoint(x: 100, y: 300))
    let dropSession = FakeDropSession(items: [drag.dragItem()], localDragSession: localDrag, location: CGPoint(x: 100, y: 300))
    let dropInteraction = UIDropInteraction(delegate: target)

    // Enter host -> enter input -> exit host: overlay stays visible without hiding.
    target.dropInteraction(dropInteraction, sessionDidEnter: dropSession)
    let overlay = host.subviews.compactMap { $0 as? SessionReferenceDropOverlay }.first
    XCTAssertNotNil(overlay)
    XCTAssertEqual(overlay?.showing, true)

    dropSession.point = CGPoint(x: 100, y: 650)
    target.textDroppableView(composer.input, dropSessionDidEnter: dropSession)
    target.dropInteraction(dropInteraction, sessionDidExit: dropSession)
    XCTAssertEqual(overlay?.showing, true, "exiting host while hovering nested input must not hide the drop overlay")

    // Ending on both nested surfaces notifies onEnd exactly once.
    target.textDroppableView(composer.input, dropSessionDidEnd: dropSession)
    target.dropInteraction(dropInteraction, sessionDidEnd: dropSession)
    XCTAssertEqual(endCount, 1)

    // Non-reference unsupported payloads (an empty provider such as a status-only list drag, or a
    // directory) should be cancelled rather than proposed as .copy.
    let emptyDrop = FakeDropSession(items: [UIDragItem(itemProvider: NSItemProvider())], localDragSession: nil, location: CGPoint(x: 100, y: 650))
    let emptyRequest = FakeTextDropRequest(dropSession: emptyDrop, isSameView: false)
    XCTAssertEqual(target.textDroppableView(composer.input, proposalForDrop: emptyRequest).operation, .cancel)

    let folderProvider = NSItemProvider()
    folderProvider.registerDataRepresentation(forTypeIdentifier: "public.folder", visibility: .ownProcess) { done in
      done(Data(), nil)
      return nil
    }
    let folderDrop = FakeDropSession(items: [UIDragItem(itemProvider: folderProvider)], localDragSession: nil, location: CGPoint(x: 100, y: 650))
    let folderRequest = FakeTextDropRequest(dropSession: folderDrop, isSameView: false)
    XCTAssertEqual(target.textDroppableView(composer.input, proposalForDrop: folderRequest).operation, .cancel)

    // Non-reference plain text should still propose .copy (and .move within the same view).
    let textDrop = FakeDropSession(items: [UIDragItem(itemProvider: NSItemProvider(object: "Hello" as NSString))], localDragSession: nil, location: CGPoint(x: 100, y: 650))
    let externalTextRequest = FakeTextDropRequest(dropSession: textDrop, isSameView: false)
    let sameViewRequest = FakeTextDropRequest(dropSession: textDrop, isSameView: true)
    XCTAssertEqual(target.textDroppableView(composer.input, proposalForDrop: externalTextRequest).operation, .copy)
    XCTAssertEqual(target.textDroppableView(composer.input, proposalForDrop: sameViewRequest).operation, .move)
  }
}

private final class FakeDragSession: NSObject, UIDragSession {
  var items: [UIDragItem]
  var point: CGPoint
  var localContext: Any?
  var allowsMoveOperation = true
  var isRestrictedToDraggingApplication = true

  init(items: [UIDragItem], location: CGPoint) {
    self.items = items
    self.point = location
  }

  func location(in view: UIView) -> CGPoint { point }
  func hasItemsConforming(toTypeIdentifiers typeIdentifiers: [String]) -> Bool {
    items.contains { item in typeIdentifiers.contains { item.itemProvider.hasItemConformingToTypeIdentifier($0) } }
  }
  func canLoadObjects(ofClass aClass: any NSItemProviderReading.Type) -> Bool {
    items.contains { $0.itemProvider.canLoadObject(ofClass: aClass) }
  }
}

private final class FakeDropSession: NSObject, UIDropSession {
  var items: [UIDragItem]
  var localDragSession: (any UIDragSession)?
  var point: CGPoint
  var allowsMoveOperation = true
  var isRestrictedToDraggingApplication = true
  var progressIndicatorStyle: UIDropSessionProgressIndicatorStyle = .default
  let progress = Progress(totalUnitCount: 1)

  init(items: [UIDragItem], localDragSession: (any UIDragSession)?, location: CGPoint) {
    self.items = items
    self.localDragSession = localDragSession
    self.point = location
  }

  func location(in view: UIView) -> CGPoint { point }
  func hasItemsConforming(toTypeIdentifiers typeIdentifiers: [String]) -> Bool {
    items.contains { item in typeIdentifiers.contains { item.itemProvider.hasItemConformingToTypeIdentifier($0) } }
  }
  func canLoadObjects(ofClass aClass: any NSItemProviderReading.Type) -> Bool {
    items.contains { $0.itemProvider.canLoadObject(ofClass: aClass) }
  }
  func loadObjects(ofClass aClass: any NSItemProviderReading.Type, completion: @escaping ([any NSItemProviderReading]) -> Void) -> Progress {
    completion([])
    return progress
  }
}

private final class FakeTextDropRequest: NSObject, UITextDropRequest {
  let dropPosition = UITextPosition()
  let suggestedProposal: UITextDropProposal
  let isSameView: Bool
  let dropSession: any UIDropSession

  init(dropSession: any UIDropSession, isSameView: Bool) {
    self.dropSession = dropSession
    self.isSameView = isSameView
    self.suggestedProposal = UITextDropProposal(operation: isSameView ? .move : .copy)
  }
}
