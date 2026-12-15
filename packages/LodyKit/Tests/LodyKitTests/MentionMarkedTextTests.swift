import Foundation
import UIKit
import XCTest
@testable import LodyKit

/// Unit and narrow composer-boundary tests for live mention filtering and chip replacement
/// during Chinese IME preedit (`markedTextRange != nil`).
@MainActor
final class MentionMarkedTextTests: XCTestCase {
  private let neonRole = ChatMentionItem(
    path: "role-neon",
    name: "Neon",
    kind: "role",
    subtitle: "iOS engineer",
    insertText: "@role:role-neon",
    emoji: "🤖"
  )
  private let reviewerRole = ChatMentionItem(
    path: "role-reviewer",
    name: "审核员",
    kind: "role",
    subtitle: "代码审核",
    insertText: "@role:role-reviewer",
    emoji: "🧪"
  )

  private var window: UIWindow!

  override func tearDown() async throws {
    window?.isHidden = true
    window = nil
  }

  private func makeHarness(items: [ChatMentionItem]) -> (ChatComposerInput, ChatMentionPanel) {
    window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let editor = ChatComposerInput.makeEditorView()
    editor.frame = CGRect(x: 0, y: 400, width: 390, height: 120)
    let input = editor.textView as! ChatComposerInput
    let panel = ChatMentionPanel(frame: CGRect(x: 0, y: 120, width: 390, height: 280))
    window.addSubview(editor)
    window.addSubview(panel)
    window.makeKeyAndVisible()
    XCTAssertTrue(input.becomeFirstResponder())
    panel.onChange = { panel.update(input: input, items: items) }
    return (input, panel)
  }

  // MARK: - Pure activeMention unit tests

  func testActiveMentionParsesChineseIMEMarkedTextSeparatorsAndScope() {
    let cases: [(String, NSRange, NSRange, ChatMentionPanel.ActiveMention)] = [
      // System Pinyin U+2006 syllable separator
      ("@ne\u{2006}on", NSRange(location: 6, length: 0), NSRange(location: 1, length: 5),
       .init(range: NSRange(location: 0, length: 6), trigger: .at, scope: nil, query: "neon")),
      // WeType apostrophe syllable separator
      ("$lo'dy", NSRange(location: 6, length: 0), NSRange(location: 1, length: 5),
       .init(range: NSRange(location: 0, length: 6), trigger: .skill, scope: "skill", query: "lody")),
      // Full-width yen trigger with inline space separator
      ("￥lo dy", NSRange(location: 6, length: 0), NSRange(location: 1, length: 5),
       .init(range: NSRange(location: 0, length: 6), trigger: .skill, scope: "skill", query: "lody")),
      // Slash command with U+2006 separator
      ("/co\u{2006}mpact", NSRange(location: 9, length: 0), NSRange(location: 1, length: 8),
       .init(range: NSRange(location: 0, length: 9), trigger: .slash, scope: "cmd", query: "compact")),
      // @namespace: scoping resolved inside pure parser during preedit
      ("@role:ne\u{2006}on", NSRange(location: 11, length: 0), NSRange(location: 6, length: 5),
       .init(range: NSRange(location: 0, length: 11), trigger: .at, scope: "role", query: "neon")),
      // Surrogate-pair emoji + Chinese prefix and trailing suffix preserve exact UTF-16 range
      ("😀 请看 @ne\u{2006}on 后文", NSRange(location: 12, length: 0), NSRange(location: 7, length: 5),
       .init(range: NSRange(location: 6, length: 6), trigger: .at, scope: nil, query: "neon")),
      // Clause selection inside markedRange still covers the entire marked span
      ("@ne\u{2006}on", NSRange(location: 3, length: 2), NSRange(location: 1, length: 5),
       .init(range: NSRange(location: 0, length: 6), trigger: .at, scope: nil, query: "neon")),
      // Trigger character inside markedRange itself
      ("你好 @ne\u{2006}on", NSRange(location: 9, length: 0), NSRange(location: 3, length: 6),
       .init(range: NSRange(location: 3, length: 6), trigger: .at, scope: nil, query: "neon")),
    ]
    for (text, selection, marked, expected) in cases {
      XCTAssertEqual(
        ChatMentionPanel.activeMention(text: text, selection: selection, markedRange: marked),
        expected,
        "Mismatch for \(text.debugDescription)"
      )
    }
  }

  func testActiveMentionRejectsNonTriggersAndNormalChineseMarkedText() {
    let rejected: [(String, NSRange, NSRange?)] = [
      ("ni\u{2006}hao", NSRange(location: 6, length: 0), NSRange(location: 0, length: 6)),
      ("@审核员 ni\u{2006}hao", NSRange(location: 11, length: 0), NSRange(location: 5, length: 6)),
      ("mail@ne\u{2006}on", NSRange(location: 10, length: 0), NSRange(location: 5, length: 5)),
      ("price$lo\u{2006}dy", NSRange(location: 11, length: 0), NSRange(location: 6, length: 5)),
      ("read /co\u{2006}mpact", NSRange(location: 14, length: 0), NSRange(location: 6, length: 8)),
      ("/tmp/ne\u{2006}on", NSRange(location: 10, length: 0), NSRange(location: 5, length: 5)),
      ("@ neon", NSRange(location: 6, length: 0), NSRange(location: 1, length: 5)),
      ("@neon ", NSRange(location: 6, length: 0), NSRange(location: 1, length: 5)),
      ("@ne\non", NSRange(location: 6, length: 0), NSRange(location: 1, length: 5)),
      ("@auth", NSRange(location: 1, length: 3), nil),
    ]
    for (text, selection, marked) in rejected {
      XCTAssertNil(
        ChatMentionPanel.activeMention(text: text, selection: selection, markedRange: marked),
        "Expected nil for \(text.debugDescription)"
      )
    }
  }

  // MARK: - Narrow composer-input / mention-panel IME boundary tests

  func testChooseDuringMarkedTextReplacesMidTextEmojiRangeAndContinuesIME() {
    let items = [neonRole, reviewerRole]
    let (input, panel) = makeHarness(items: items)

    input.insertText("😀 请看 后文")
    input.selectedRange = NSRange(location: ("😀 请看 " as NSString).length, length: 0)
    input.insertText("@")
    input.setMarkedText("ne\u{2006}on", selectedRange: NSRange(location: 5, length: 0))
    panel.update(input: input, items: items)

    XCTAssertTrue(panel.showing)
    XCTAssertEqual(panel.query, "neon")
    XCTAssertEqual(panel.rows(for: .root), [neonRole])

    panel.choose(neonRole)

    XCTAssertNil(input.markedTextRange)
    XCTAssertFalse(input.editor.isComposing())
    XCTAssertFalse(panel.showing)
    XCTAssertNil(panel.activeMention)
    XCTAssertEqual(input.text, "😀 请看 🤖 Neon 后文")
    XCTAssertEqual(input.markdown, "😀 请看 @role:role-neon 后文")
    XCTAssertEqual(input.selectedRange, NSRange(location: ("😀 请看 🤖 Neon " as NSString).length, length: 0))

    // Subsequent Chinese IME input continues cleanly right after the chip's trailing space.
    input.setMarkedText("ni\u{2006}hao", selectedRange: NSRange(location: 6, length: 0))
    panel.update(input: input, items: items)
    XCTAssertFalse(panel.showing)
    input.insertText("你好")
    XCTAssertNil(input.markedTextRange)
    XCTAssertEqual(input.text, "😀 请看 🤖 Neon 你好后文")
    XCTAssertEqual(input.markdown, "😀 请看 @role:role-neon 你好后文")
  }

  func testUnmatchedPinyinHidesPanelWithoutClearingMarkedTextThenMatchesCommittedChinese() {
    let items = [neonRole, reviewerRole]
    let (input, panel) = makeHarness(items: items)

    input.insertText("你好 @")
    panel.update(input: input, items: items)
    XCTAssertTrue(panel.showing)

    input.setMarkedText("shen\u{2006}he", selectedRange: NSRange(location: 7, length: 0))
    panel.update(input: input, items: items)
    XCTAssertFalse(panel.showing)
    XCTAssertNotNil(input.markedTextRange, "Hiding on zero matches must not disrupt active IME marked text")

    input.insertText("审核")
    panel.update(input: input, items: items)
    XCTAssertNil(input.markedTextRange)
    XCTAssertEqual(input.text, "你好 @审核")
    XCTAssertTrue(panel.showing)
    XCTAssertEqual(panel.rows(for: .root), [reviewerRole])

    panel.choose(reviewerRole)
    XCTAssertEqual(input.text, "你好 🧪 审核员 ")
    XCTAssertEqual(input.markdown, "你好 @role:role-reviewer ")
  }
}
