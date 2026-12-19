import UIKit
import XCTest
@testable import LodyKit

@MainActor
final class ChatSettledTests: XCTestCase {
  func testDecodesSessionSettledAndFiltersInvalidTargets() throws {
    let json = """
    [
      {
        "id": "s1",
        "role": "system",
        "status": "completed",
        "finished": true,
        "items": [
          {
            "itemId": "n1",
            "type": "system_notice",
            "name": "session_settled",
            "meta": {
              "targets": [
                {"sessionId": "child-1", "title": "Snapshot 1", "settledAt": 1797480200000, "deferred": false},
                {"sessionId": "  child-2  ", "title": "Snapshot 2", "settledAt": 1797480201000, "deferred": true},
                {"sessionId": "   ", "title": "Invalid"},
                {"title": "Missing ID"}
              ],
              "sourceTurnId": "turn-9"
            }
          }
        ]
      }
    ]
    """
    let entries = try JSONDecoder().decode([ChatEntry].self, from: Data(json.utf8))
    let rows = ChatTranscript(entries: entries).rows()
    XCTAssertEqual(rows.count, 1)
    let payload = try XCTUnwrap(rows[0].settledPayload)
    XCTAssertEqual(payload.targets.count, 2)
    XCTAssertEqual(payload.targets[0].sessionId, "child-1")
    XCTAssertEqual(payload.targets[0].deferred, false)
    XCTAssertEqual(payload.targets[1].sessionId, "child-2")
    XCTAssertEqual(payload.targets[1].deferred, true)
    XCTAssertEqual(payload.sourceTurnId, "turn-9")
    XCTAssertNil(payload.sourceSession)
  }

  func testMergesConsecutivePureSettledRowsAndCollapsesPastFive() throws {
    let json = """
    [
      {
        "id": "e1", "role": "system", "status": "completed", "finished": true,
        "items": [{"itemId": "i1", "type": "system_notice", "name": "session_settled", "meta": {
          "targets": [
            {"sessionId": "c1", "title": "Fallback 1"},
            {"sessionId": "c2", "title": "Fallback 2"},
            {"sessionId": "c3", "title": "Fallback 3"}
          ]
        }}]
      },
      {
        "id": "e2", "role": "system", "status": "completed", "finished": true,
        "items": [{"itemId": "i2", "type": "system_notice", "name": "session_settled", "meta": {
          "targets": [
            {"sessionId": "c4", "title": "Fallback 4"},
            {"sessionId": "c5", "title": "Fallback 5"},
            {"sessionId": "c6", "title": "Fallback 6", "deferred": true}
          ]
        }}]
      }
    ]
    """
    let entries = try JSONDecoder().decode([ChatEntry].self, from: Data(json.utf8))
    let rawRows = ChatTranscript(entries: entries).rows()

    let collapsed = ChatSettledPresentation.visible(
      rawRows,
      currentSessionID: "parent-1",
      expanded: [],
      titles: ["c1": "Live Title 1", "c6": "Live Title 6"],
      agentTypes: ["c1": "claude", "c6": "codex"],
      cliTypes: ["c1": "builtin", "c6": "builtin"],
      roleBadges: ["c1": ChatSessionRoleBadge(name: "Reviewer", emoji: "\u{1F50D}")]
    )
    XCTAssertEqual(collapsed.count, 1)
    let card = try XCTUnwrap(collapsed[0].settledCard)
    XCTAssertEqual(card.targets.count, 6)
    XCTAssertTrue(card.collapsible)
    XCTAssertFalse(card.expanded)
    XCTAssertEqual(card.visibleTargets.count, 5)
    XCTAssertEqual(card.targets[0].title, "Live Title 1")
    XCTAssertTrue(card.targets[0].actionable)
    XCTAssertEqual(card.targets[0].roleBadge?.name, "Reviewer")
    XCTAssertEqual(card.targets[1].title, "Fallback 2")
    XCTAssertFalse(card.targets[1].actionable)
    XCTAssertFalse(card.targets[1].hasLiveAgent)
    XCTAssertEqual(card.targets[5].title, "Live Title 6")
    XCTAssertTrue(card.targets[5].deferred)
    XCTAssertEqual(card.targets[5].agentType, "codex")

    let expanded = ChatSettledPresentation.visible(
      rawRows,
      currentSessionID: "parent-1",
      expanded: [card.groupKey],
      titles: ["c1": "Live Title 1", "c6": "Live Title 6"],
      agentTypes: ["c1": "claude", "c6": "codex"],
      cliTypes: ["c1": "builtin", "c6": "builtin"]
    )
    XCTAssertEqual(expanded.count, 1)
    let expandedCard = try XCTUnwrap(expanded[0].settledCard)
    XCTAssertTrue(expandedCard.expanded)
    XCTAssertEqual(expandedCard.visibleTargets.count, 6)
  }

  func testDoesNotMergeAcrossOtherCardTypes() throws {
    let json = """
    [
      {
        "id": "e1", "role": "system", "status": "completed", "finished": true,
        "items": [{"itemId": "i1", "type": "system_notice", "name": "session_settled", "meta": {
          "targets": [{"sessionId": "c1", "title": "First"}]
        }}]
      },
      {
        "id": "e2", "role": "assistant", "status": "completed", "finished": true,
        "items": [{"itemId": "t1", "type": "text", "text": "Between cards"}]
      },
      {
        "id": "e3", "role": "system", "status": "completed", "finished": true,
        "items": [{"itemId": "i3", "type": "system_notice", "name": "session_settled", "meta": {
          "targets": [{"sessionId": "c2", "title": "Second"}]
        }}]
      }
    ]
    """
    let entries = try JSONDecoder().decode([ChatEntry].self, from: Data(json.utf8))
    let visible = ChatSettledPresentation.visible(
      ChatTranscript(entries: entries).rows(),
      currentSessionID: "parent-1",
      expanded: [],
      titles: [:],
      agentTypes: [:],
      cliTypes: [:]
    )
    let cards = visible.compactMap(\.settledCard)
    XCTAssertEqual(cards.count, 2)
    XCTAssertEqual(cards[0].targets.map(\.sessionId), ["c1"])
    XCTAssertEqual(cards[1].targets.map(\.sessionId), ["c2"])
  }

  func testChildAndSelfSettledClassification() throws {
    let json = """
    [
      {
        "id": "e1", "role": "system", "status": "completed", "finished": true,
        "items": [{"itemId": "i1", "type": "system_notice", "name": "session_settled", "meta": {
          "targets": [{"sessionId": "child-1"}],
          "sourceSession": {"sessionId": "parent-1", "title": "Fallback Parent"}
        }}]
      },
      {
        "id": "e2", "role": "system", "status": "completed", "finished": true,
        "items": [{"itemId": "i2", "type": "system_notice", "name": "session_settled", "meta": {
          "targets": [{"sessionId": "child-1"}]
        }}]
      }
    ]
    """
    let entries = try JSONDecoder().decode([ChatEntry].self, from: Data(json.utf8))
    let visible = ChatSettledPresentation.visible(
      ChatTranscript(entries: entries).rows(),
      currentSessionID: "child-1",
      expanded: [],
      titles: ["parent-1": "Live Parent Title"],
      agentTypes: [:],
      cliTypes: [:]
    )
    XCTAssertEqual(visible.count, 2)
    XCTAssertEqual(visible[0].kind, "settledNotice")
    let byParent = try XCTUnwrap(visible[0].settledNotice)
    XCTAssertFalse(byParent.isSelfSettled)
    XCTAssertEqual(byParent.sourceSessionId, "parent-1")
    XCTAssertEqual(byParent.sourceTitle, "Live Parent Title")
    XCTAssertTrue(byParent.sourceActionable)

    XCTAssertEqual(visible[1].kind, "settledNotice")
    let selfSettled = try XCTUnwrap(visible[1].settledNotice)
    XCTAssertTrue(selfSettled.isSelfSettled)
    XCTAssertNil(selfSettled.sourceSessionId)
    XCTAssertFalse(selfSettled.sourceActionable)
  }

  func testCardCellMaintainsFlushLeftAlignmentAndVerticalIconCentering() {
    let targets = (1...6).map { index in
      ChatSettledRowItem(
        sessionId: "s\(index)",
        title: "Conversation \(index)",
        deferred: index == 2,
        actionable: true,
        cliType: "builtin",
        agentType: index % 2 == 0 ? "codex" : "claude",
        roleBadge: index == 5 ? ChatSessionRoleBadge(name: "Reviewer", emoji: "\u{1F50D}") : nil,
        hasLiveAgent: true
      )
    }

    for subset in [Array(targets.prefix(2)), targets] {
      let card = ChatSettledCard(groupKey: "e1:i1", targets: subset, expanded: false)
      var row = ChatRow(id: "e1:i1", entryID: "e1", kind: "settledCard", text: "")
      row.settledCard = card

      let width: CGFloat = 361
      let traits = UITraitCollection(preferredContentSizeCategory: .large)
      let height = ChatSettledCardCell.height(row, width: width, traits: traits)
      let cell = ChatSettledCardCell(frame: CGRect(x: 0, y: 0, width: width, height: height))
      cell.configure(row)
      cell.layoutIfNeeded()

      let headerIcon = cell.headerIconFrameInCard
      let headerTitle = cell.headerTitleFrameInCard
      XCTAssertEqual(headerIcon.midY, headerTitle.midY, accuracy: 0.5)

      if card.collapsible {
        XCTAssertTrue(cell.footerVisibleForTesting)
        XCTAssertGreaterThanOrEqual(cell.footerFrameInCard.height, 44)
        let footerIcon = cell.footerIconFrameInCard
        let footerTitle = cell.footerTitleFrameInCard
        XCTAssertEqual(footerIcon.midY, footerTitle.midY, accuracy: 0.5)
        let footerCenter = (footerIcon.minX + footerTitle.maxX) / 2
        XCTAssertEqual(footerCenter, width / 2, accuracy: 1.5)
      } else {
        XCTAssertFalse(cell.footerVisibleForTesting)
      }

      let rowTitles = cell.visibleRowTitleFramesInCard
      XCTAssertEqual(rowTitles.count, card.visibleTargets.count)
      for titleFrame in rowTitles {
        XCTAssertEqual(titleFrame.minX, headerIcon.minX, accuracy: 0.5)
      }

      let badgePairs = cell.visibleRowBadgePairsInCard
      XCTAssertEqual(badgePairs.count, card.visibleTargets.count)
      for pair in badgePairs {
        XCTAssertEqual(pair.icon.midY, pair.name.midY, accuracy: 0.5)
        XCTAssertEqual(pair.name.midY, pair.title.midY, accuracy: 0.5)
      }
    }

    // Expanded long list (>8 rows) caps scroll viewport height and enables bounded vertical scrolling.
    let manyTargets = (1...12).map { index in
      ChatSettledRowItem(
        sessionId: "m\(index)",
        title: "Long batch item \(index)",
        deferred: false,
        actionable: true,
        cliType: "builtin",
        agentType: "claude",
        roleBadge: nil,
        hasLiveAgent: true
      )
    }
    let expandedCard = ChatSettledCard(groupKey: "e1:many", targets: manyTargets, expanded: true)
    var expandedRow = ChatRow(id: "e1:many", entryID: "e1", kind: "settledCard", text: "")
    expandedRow.settledCard = expandedCard
    let width: CGFloat = 361
    let traits = UITraitCollection(preferredContentSizeCategory: .large)
    let height = ChatSettledCardCell.height(expandedRow, width: width, traits: traits)
    let cell = ChatSettledCardCell(frame: CGRect(x: 0, y: 0, width: width, height: height))
    cell.configure(expandedRow)
    cell.layoutIfNeeded()
    XCTAssertTrue(cell.rowsScrollEnabledForTesting)
    XCTAssertEqual(cell.rowsViewportFrameInCard.height, ChatSettledCardCell.maxExpandedRowsHeight, accuracy: 0.5)
    XCTAssertTrue(cell.footerVisibleForTesting)
  }

  func testNoticeCellPreservesDashesAndVerticalCenteringOnLongParentTitle() {
    let notice = ChatSettledNotice(
      sourceSessionId: "parent-long",
      sourceTitle: String(repeating: "Long parent conversation title ", count: 8),
      sourceActionable: true
    )
    var row = ChatRow(id: "e1:i1", entryID: "e1", kind: "settledNotice", text: "Settled by long")
    row.settledNotice = notice

    let width: CGFloat = 361
    let height = ChatSettledNoticeCell.height(traits: UITraitCollection(preferredContentSizeCategory: .large))
    XCTAssertGreaterThanOrEqual(height, 44)
    let cell = ChatSettledNoticeCell(frame: CGRect(x: 0, y: 0, width: width, height: height))
    cell.configure(row)
    cell.layoutIfNeeded()

    XCTAssertGreaterThanOrEqual(cell.leftDashWidthForTesting, 17)
    XCTAssertGreaterThanOrEqual(cell.rightDashWidthForTesting, 17)
    XCTAssertGreaterThanOrEqual(cell.sourceButtonFrameForTesting.height, 44)
    XCTAssertLessThan(cell.sourceButtonFrameForTesting.width, width - 50)
    XCTAssertEqual(cell.iconFrameForTesting.midY, cell.prefixFrameForTesting.midY, accuracy: 0.5)
  }
}
