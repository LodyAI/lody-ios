import Litext
import MarkdownParser
import UIKit
import XCTest
@testable import LodyKit

@MainActor
final class ChatMarkdownStoreTests: XCTestCase {
  func testStreamingBlocksSplitMultiItemListsAndPreserveSingleItems() {
    let source = """
    Intro paragraph.

    - first bullet
    - second bullet
    - third bullet

    3. third item
    4. fourth item

    - [ ] todo one
    - [x] todo two

    - lone bullet
    """
    let parsed = MarkdownParser().parse(source)
    let split = ChatParseCache.streamingBlocks(from: parsed.document)

    // 1 paragraph + 3 bullets + 2 numbered + 2 tasks + 1 lone bullet = 9 blocks
    XCTAssertEqual(split.count, 9)

    if case let .numberedList(_, start0, items0) = split[4],
       case let .numberedList(_, start1, items1) = split[5] {
      XCTAssertEqual(start0, 3)
      XCTAssertEqual(items0.count, 1)
      XCTAssertEqual(start1, 4)
      XCTAssertEqual(items1.count, 1)
    } else {
      XCTFail("Expected split numberedList blocks at indices 4 and 5")
    }

    if case let .bulletedList(_, items) = split[8] {
      XCTAssertEqual(items.count, 1)
    } else {
      XCTFail("Expected single-item bulleted list to pass through untouched")
    }
  }

  func testMarkdownBlockFeaturesSinglePassDetectsCodeMermaidTableAndSpecialMarkers() {
    let source = """
    ```mermaid
    graph TD
      A --> B
    ```

    | Col A | Col B |
    | --- | --- |
    | `foo` | bar |
    """
    let parsed = MarkdownParser().parse(source)
    let features = MarkdownBlockFeatures.scan(parsed.document)
    XCTAssertTrue(features.contains(.codeBlock))
    XCTAssertTrue(features.contains(.mermaid))
    XCTAssertTrue(features.contains(.table))
    XCTAssertFalse(features.contains(.specialMarker))

    let rewritten = FileMarkdownView.rewriteDocument(MarkdownParser().parse("See `Sources/App.swift`").document)
    let rewrittenFeatures = MarkdownBlockFeatures.scan(rewritten)
    XCTAssertTrue(rewrittenFeatures.contains(.specialMarker))
    XCTAssertFalse(rewrittenFeatures.contains(.codeBlock))
  }

  func testStoreReusesStreamingBlockViewsAndMergesOnCompletion() {
    let store = ChatMarkdownStore(traits: .current)
    let rowID = "a1:t1"

    let streamingV1 = store.view(
      id: rowID,
      text: "First paragraph.\n\n- item 1\n- item 2",
      secondary: false,
      streaming: true,
      width: 320
    )
    XCTAssertEqual(streamingV1.subviews.count, 3)
    let firstParagraphView = streamingV1.subviews[0]
    let firstBulletView = streamingV1.subviews[1]

    // Appending a new bullet reuses the existing paragraph and first bullet views in place.
    let streamingV2 = store.view(
      id: rowID,
      text: "First paragraph.\n\n- item 1\n- item 2\n- item 3",
      secondary: false,
      streaming: true,
      width: 320
    )
    XCTAssertTrue(streamingV2 === streamingV1)
    XCTAssertEqual(streamingV2.subviews.count, 4)
    XCTAssertTrue(streamingV2.subviews[0] === firstParagraphView)
    XCTAssertTrue(streamingV2.subviews[1] === firstBulletView)

    // Completing collapses the message into one single-block view for unified native text selection.
    let completed = store.view(
      id: rowID,
      text: "First paragraph.\n\n- item 1\n- item 2\n- item 3",
      secondary: false,
      streaming: false,
      width: 320
    )
    XCTAssertTrue(completed === streamingV1)
    XCTAssertEqual(completed.subviews.count, 1)
  }

  func testStreamingReplySelectsAcrossBlocksAndClearsOnReuse() throws {
    let store = ChatMarkdownStore(traits: .current)
    let reply = store.view(
      id: "reply", text: "First paragraph.\n\nSecond paragraph.", secondary: false, streaming: true, width: 320
    )
    reply.frame = CGRect(x: 0, y: 0, width: 320, height: reply.measuredHeight)
    reply.layoutIfNeeded()
    let group = TextSelectionGroup(labels: reply.selectionLabels)
    XCTAssertEqual(group.labels.count, 2)
    let first = try XCTUnwrap(group.labels.first)
    XCTAssertNotNil(first.hitTest(CGPoint(x: 4, y: 4), with: nil))
    group.selectAll()
    let text = try XCTUnwrap(group.selectedPlainText())
    XCTAssertTrue(text.contains("First paragraph."))
    XCTAssertTrue(text.contains("Second paragraph."))
    reply.clearSelection()
    XCTAssertFalse(group.hasSelection)
  }

  func testStoreNeverEvictsAttachedViewAndResetsOnSessionChange() {
    let store = ChatMarkdownStore(traits: .current)
    let host = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
    let attached = store.view(id: "pinned", text: "Attached visible row", secondary: false, streaming: false, width: 320)
    host.addSubview(attached)

    // Populate beyond the 128-entry offscreen pool limit.
    for index in 0..<140 {
      _ = store.view(id: "offscreen-\(index)", text: "Row \(index)", secondary: false, streaming: false, width: 320)
    }

    // The attached view must still be returned identically without creating a second copy.
    let fetched = store.view(id: "pinned", text: "Attached visible row", secondary: false, streaming: false, width: 320)
    XCTAssertTrue(fetched === attached)

    // Invalidate height keeps the same view instance and recomputes cleanly.
    store.invalidateHeight(id: "pinned")
    let remeasured = store.view(id: "pinned", text: "Attached visible row", secondary: false, streaming: false, width: 320)
    XCTAssertTrue(remeasured === attached)

    // Switching sessions clears the pool so stale inline-media views are never reused across sessions.
    store.sessionId = "session-2"
    let afterSwitch = store.view(id: "pinned", text: "Attached visible row", secondary: false, streaming: false, width: 320)
    XCTAssertFalse(afterSwitch === attached)
  }
}
