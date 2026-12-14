import Foundation
import LodyCore
import UIKit
import XCTest
@testable import LodyKit

/// Live mention filtering and clean chip/shortcut replacement while a Chinese IME
/// (System Pinyin or WeType / 微信输入法) has active marked text (preedit).
@MainActor
final class MentionMarkedTextTests: XCTestCase {
  private final class InputDelegateSpy: NSObject, UITextInputDelegate {
    var events: [String] = []
    var textWillChangeCount = 0
    var textDidChangeCount = 0
    var selectionWillChangeCount = 0
    var selectionDidChangeCount = 0

    func selectionWillChange(_ textInput: (any UITextInput)?) {
      selectionWillChangeCount += 1
      events.append("selectionWillChange")
    }

    func selectionDidChange(_ textInput: (any UITextInput)?) {
      selectionDidChangeCount += 1
      events.append("selectionDidChange")
    }

    func textWillChange(_ textInput: (any UITextInput)?) {
      textWillChangeCount += 1
      events.append("textWillChange")
    }

    func textDidChange(_ textInput: (any UITextInput)?) {
      textDidChangeCount += 1
      events.append("textDidChange")
    }

    #if canImport(UIKit, _version: "8444.1.105") && !targetEnvironment(macCatalyst)
    @available(iOS 18.4, *)
    func conversationContext(_ context: UIConversationContext?, didChange textInput: (any UITextInput)?) {}
    #endif
  }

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
  private let lodySkill = ChatMentionItem(
    path: "/skills/lody-ios/SKILL.md",
    name: "lody-ios",
    kind: "skill",
    subtitle: "Build and verify Lody iOS",
    insertText: "$lody-ios"
  )
  private let otherSkill = ChatMentionItem(
    path: "/skills/auth/SKILL.md",
    name: "auth-review",
    kind: "skill",
    subtitle: "Review auth",
    insertText: "$auth-review"
  )
  private let reviewShortcut = ChatMentionItem(
    path: "review",
    name: "/shortcut:review",
    kind: "cmd",
    subtitle: "Review",
    insertText: "/shortcut:review",
    revision: "r1"
  )
  private let compactCommand = ChatMentionItem(
    path: "compact",
    name: "compact",
    kind: "cmd",
    subtitle: "Compact this conversation",
    insertText: "/compact"
  )
  private let sessionFile = ChatMentionItem(
    path: "src/session.ts",
    name: "session.ts",
    kind: "file",
    subtitle: "src",
    insertText: "@src/session.ts"
  )
  private let srcDir = ChatMentionItem(
    path: "src",
    name: "src",
    kind: "directory",
    subtitle: ""
  )

  private lazy var catalog: [ChatMentionItem] = [
    neonRole, reviewerRole, reviewShortcut, srcDir, sessionFile, lodySkill, otherSkill, compactCommand,
  ]

  private var window: UIWindow!

  override func tearDown() async throws {
    window?.isHidden = true
    window = nil
  }

  private func makeComposer(restsCollapsed: Bool = false) -> (ChatComposerView, ChatComposerInput, ChatMentionPanel) {
    window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let composer = ChatComposerView(frame: CGRect(x: 0, y: 420, width: 390, height: 320))
    composer.cardStyle = true
    composer.restsCollapsed = restsCollapsed
    composer.setComposerState(#"{"editable":true,"canSend":true}"#)
    composer.setMentionItems(encodeItems(catalog))
    window.addSubview(composer)
    window.makeKeyAndVisible()
    composer.layoutIfNeeded()
    let input = findDescendant(ChatComposerInput.self, in: composer)!
    let panel = findDescendant(ChatMentionPanel.self, in: composer)!
    XCTAssertTrue(input.becomeFirstResponder())
    composer.layoutIfNeeded()
    return (composer, input, panel)
  }

  private func encodeItems(_ items: [ChatMentionItem]) -> String {
    let raw: [[String: Any]] = items.map { item in
      var dict: [String: Any] = [
        "path": item.path,
        "name": item.name,
        "kind": item.kind,
        "subtitle": item.subtitle,
      ]
      if let insertText = item.insertText { dict["insertText"] = insertText }
      if let emoji = item.emoji { dict["emoji"] = emoji }
      if let revision = item.revision { dict["revision"] = revision }
      return dict
    }
    let data = try! JSONSerialization.data(withJSONObject: raw)
    return String(decoding: data, as: UTF8.self)
  }

  private func findDescendant<T: UIView>(_ type: T.Type, in view: UIView) -> T? {
    if let match = view as? T { return match }
    for child in view.subviews {
      if let found = findDescendant(type, in: child) { return found }
    }
    return nil
  }

  private func adjustSelection(_ textView: UITextView, byCharacterOffset offset: Int) {
    guard let current = textView.selectedTextRange?.end,
          let moved = textView.position(from: current, offset: offset),
          let range = textView.textRange(from: moved, to: moved) else {
      XCTFail("Failed to adjust selection by \(offset)")
      return
    }
    textView.selectedTextRange = range
  }

  // MARK: - activeToken / activeRange with markedRange

  func testActiveTokenSupportsChineseIMEMarkedTextAndSeparators() {
    // System Pinyin U+2006 six-per-em space
    let pinyin = ChatMentionPanel.activeToken(
      text: "@ne\u{2006}on",
      selection: NSRange(location: 6, length: 0),
      markedRange: NSRange(location: 1, length: 5)
    )
    XCTAssertEqual(pinyin, ChatMentionPanel.ActiveToken(range: NSRange(location: 0, length: 6), trigger: "@", query: "neon"))

    // WeType apostrophe syllable separator
    let wetype = ChatMentionPanel.activeToken(
      text: "$lo'dy",
      selection: NSRange(location: 6, length: 0),
      markedRange: NSRange(location: 1, length: 5)
    )
    XCTAssertEqual(wetype, ChatMentionPanel.ActiveToken(range: NSRange(location: 0, length: 6), trigger: "$", query: "lody"))

    // Full-width yen trigger with space syllable separator
    let yen = ChatMentionPanel.activeToken(
      text: "￥lo dy",
      selection: NSRange(location: 6, length: 0),
      markedRange: NSRange(location: 1, length: 5)
    )
    XCTAssertEqual(yen, ChatMentionPanel.ActiveToken(range: NSRange(location: 0, length: 6), trigger: "￥", query: "lody"))

    // Slash command with Pinyin syllable separator
    let slash = ChatMentionPanel.activeToken(
      text: "/co\u{2006}mpact",
      selection: NSRange(location: 9, length: 0),
      markedRange: NSRange(location: 1, length: 8)
    )
    XCTAssertEqual(slash, ChatMentionPanel.ActiveToken(range: NSRange(location: 0, length: 9), trigger: "/", query: "compact"))

    // Emoji + Chinese prefix and trailing suffix preserve exact UTF-16 range
    let midText = "😀 请看 @ne\u{2006}on 后文"
    let midToken = ChatMentionPanel.activeToken(
      text: midText,
      selection: NSRange(location: 12, length: 0),
      markedRange: NSRange(location: 7, length: 5)
    )
    XCTAssertEqual(midToken, ChatMentionPanel.ActiveToken(range: NSRange(location: 6, length: 6), trigger: "@", query: "neon"))
    XCTAssertEqual((midText as NSString).substring(with: midToken!.range), "@ne\u{2006}on")

    // Caret or clause selection inside markedRange still covers the full marked span
    let innerSelection = ChatMentionPanel.activeToken(
      text: "@ne\u{2006}on",
      selection: NSRange(location: 3, length: 2),
      markedRange: NSRange(location: 1, length: 5)
    )
    XCTAssertEqual(innerSelection, ChatMentionPanel.ActiveToken(range: NSRange(location: 0, length: 6), trigger: "@", query: "neon"))

    // Trigger inside markedRange itself
    let triggerInMarked = ChatMentionPanel.activeToken(
      text: "你好 @ne\u{2006}on",
      selection: NSRange(location: 9, length: 0),
      markedRange: NSRange(location: 3, length: 6)
    )
    XCTAssertEqual(triggerInMarked, ChatMentionPanel.ActiveToken(range: NSRange(location: 3, length: 6), trigger: "@", query: "neon"))
  }

  func testActiveTokenRejectsNonTriggersAndNormalChineseMarkedText() {
    // Ordinary Chinese Pinyin typing without trigger
    XCTAssertNil(ChatMentionPanel.activeToken(
      text: "ni\u{2006}hao",
      selection: NSRange(location: 6, length: 0),
      markedRange: NSRange(location: 0, length: 6)
    ))
    // Normal Chinese typing after an already-separated mention
    XCTAssertNil(ChatMentionPanel.activeToken(
      text: "@审核员 ni\u{2006}hao",
      selection: NSRange(location: 11, length: 0),
      markedRange: NSRange(location: 5, length: 6)
    ))
    // Embedded @ or $ without leading whitespace
    XCTAssertNil(ChatMentionPanel.activeToken(
      text: "mail@ne\u{2006}on",
      selection: NSRange(location: 10, length: 0),
      markedRange: NSRange(location: 5, length: 5)
    ))
    XCTAssertNil(ChatMentionPanel.activeToken(
      text: "price$lo\u{2006}dy",
      selection: NSRange(location: 11, length: 0),
      markedRange: NSRange(location: 6, length: 5)
    ))
    // Slash not at start of composer or with path separator
    XCTAssertNil(ChatMentionPanel.activeToken(
      text: "read /co\u{2006}mpact",
      selection: NSRange(location: 14, length: 0),
      markedRange: NSRange(location: 6, length: 8)
    ))
    XCTAssertNil(ChatMentionPanel.activeToken(
      text: "/tmp/ne\u{2006}on",
      selection: NSRange(location: 10, length: 0),
      markedRange: NSRange(location: 5, length: 5)
    ))
    // Leading space, trailing space, or newline inside marked text ends the trigger
    XCTAssertNil(ChatMentionPanel.activeToken(
      text: "@ neon",
      selection: NSRange(location: 6, length: 0),
      markedRange: NSRange(location: 1, length: 5)
    ))
    XCTAssertNil(ChatMentionPanel.activeToken(
      text: "@neon ",
      selection: NSRange(location: 6, length: 0),
      markedRange: NSRange(location: 1, length: 5)
    ))
    XCTAssertNil(ChatMentionPanel.activeToken(
      text: "@ne\non",
      selection: NSRange(location: 6, length: 0),
      markedRange: NSRange(location: 1, length: 5)
    ))
    // Non-IME text selection remains rejected
    XCTAssertNil(ChatMentionPanel.activeRange(text: "@auth", selection: NSRange(location: 1, length: 3)))
  }

  // MARK: - Live filtering & replacement in New Session and Existing Session composers

  func testAtNeonLivePreeditFilteringAndCleanReplacementInBothComposerHosts() {
    for restsCollapsed in [false, true] {
      let (_, input, panel) = makeComposer(restsCollapsed: restsCollapsed)
      let spy = InputDelegateSpy()
      input.inputDelegate = spy

      input.insertText("😀 请看 ")
      input.insertText("@")
      XCTAssertTrue(panel.showing, "Panel must open on @ (restsCollapsed=\(restsCollapsed))")

      // Simulate System Pinyin keystrokes with U+2006 syllable separation
      input.setMarkedText("n", selectedRange: NSRange(location: 1, length: 0))
      XCTAssertTrue(panel.showing)
      XCTAssertEqual(panel.query, "n")
      XCTAssertTrue(panel.rows(for: .root).contains(neonRole))

      input.setMarkedText("ne", selectedRange: NSRange(location: 2, length: 0))
      XCTAssertTrue(panel.showing)
      XCTAssertEqual(panel.query, "ne")

      input.setMarkedText("ne\u{2006}on", selectedRange: NSRange(location: 5, length: 0))
      XCTAssertTrue(panel.showing)
      XCTAssertEqual(panel.query, "neon")
      XCTAssertEqual(panel.rows(for: .root), [neonRole])
      XCTAssertNotNil(input.markedTextRange)

      spy.events.removeAll()
      panel.choose(neonRole)

      XCTAssertNil(input.markedTextRange, "Choosing a candidate must clear markedTextRange")
      XCTAssertFalse(input.editor.isComposing(), "Choosing a candidate must clear Lexical composition state")
      XCTAssertFalse(panel.showing, "Panel must close after choosing a candidate")
      XCTAssertEqual(input.text, "😀 请看 🤖 Neon ")
      XCTAssertEqual(input.markdown, "😀 请看 @role:role-neon ")
      XCTAssertEqual(input.selectedRange, NSRange(location: (input.text! as NSString).length, length: 0))
      XCTAssertGreaterThanOrEqual(spy.textWillChangeCount, 1)
      XCTAssertGreaterThanOrEqual(spy.textDidChangeCount, 1)
      XCTAssertGreaterThanOrEqual(spy.selectionWillChangeCount, 1)
      XCTAssertGreaterThanOrEqual(spy.selectionDidChangeCount, 1)

      // Typing immediately after the chip must continue right after the trailing space with no duplicate commit
      input.setMarkedText("ni\u{2006}hao", selectedRange: NSRange(location: 6, length: 0))
      XCTAssertFalse(panel.showing, "Normal Chinese typing after the chip must not open the mention panel")
      input.insertText("你好")
      XCTAssertNil(input.markedTextRange)
      XCTAssertEqual(input.text, "😀 请看 🤖 Neon 你好")
      XCTAssertEqual(input.markdown, "😀 请看 @role:role-neon 你好")

      // First cursor tap back before the chip must stay at target (no #336 jump-to-0 regression)
      let target = ("😀 请看 " as NSString).length
      input.selectedRange = NSRange(location: target, length: 0)
      XCTAssertEqual(input.selectedRange, NSRange(location: target, length: 0))
      input.insertText("先")
      XCTAssertEqual(input.text, "😀 请看 先🤖 Neon 你好")
      XCTAssertEqual(input.markdown, "😀 请看 先@role:role-neon 你好")

      window.isHidden = true
      window = nil
    }
  }

  func testDollarAndYenSkillPreeditFilteringAndWeTypeFlow() {
    for trigger in ["$", "￥", "¥"] {
      let (_, input, panel) = makeComposer(restsCollapsed: trigger != "$")

      // Prefix + suffix mid-text insertion
      input.insertText("前缀 后文")
      let insertAt = ("前缀 " as NSString).length
      input.selectedRange = NSRange(location: insertAt, length: 0)
      input.insertText(trigger)
      XCTAssertTrue(panel.showing)
      XCTAssertEqual(panel.scoped, "skill")

      // WeType Pinyin with apostrophe separator
      input.setMarkedText("lo'dy", selectedRange: NSRange(location: 5, length: 0))
      XCTAssertTrue(panel.showing)
      XCTAssertEqual(panel.scoped, "skill")
      XCTAssertEqual(panel.query, "lody")
      XCTAssertEqual(panel.rows(for: .root), [lodySkill])

      panel.choose(lodySkill)
      XCTAssertNil(input.markedTextRange)
      XCTAssertFalse(panel.showing)
      XCTAssertEqual(input.text, "前缀 $lody-ios 后文")
      XCTAssertEqual(input.markdown, "前缀 $lody-ios 后文")
      let expectedCaret = ("前缀 $lody-ios " as NSString).length
      XCTAssertEqual(input.selectedRange, NSRange(location: expectedCaret, length: 0))

      // Follow up with WeType-style empty marked text clear + paired Chinese brackets + adjustTextPosition(-1)
      input.setMarkedText("ce'shi", selectedRange: NSRange(location: 6, length: 0))
      input.setMarkedText("", selectedRange: NSRange(location: 0, length: 0))
      input.insertText("测试")
      input.insertText("（）")
      adjustSelection(input, byCharacterOffset: -1)
      input.insertText("好")
      XCTAssertEqual(input.text, "前缀 $lody-ios 测试（好）后文")

      window.isHidden = true
      window = nil
    }
  }

  func testSlashCommandAndShortcutPreeditPreservesOrderAndReplacesCleanly() async {
    let (_, input, panel) = makeComposer()
    let shortcutBody = try! JSONDecoder().decode(RuntimeContract.PromptShortcut.self, from: Data(#"""
    {"v":1,"id":"review","workspaceId":"w","ownerUserId":"u","name":"Review","slug":"review","scope":{},
     "revision":"r1","createdAt":1,"updatedAt":1,"prompt":"Review the diff","mentions":[]}
    """#.utf8))
    panel.loadShortcut = { _ in shortcutBody }

    input.insertText("/")
    XCTAssertTrue(panel.showing)
    XCTAssertEqual(panel.scoped, "cmd")
    // Ordering invariant: shortcuts stay ahead of agent commands
    XCTAssertEqual(panel.rows(for: .root).map(\.path), ["review", "compact"])

    // Wait for shortcut warmup while panel is open
    for _ in 0..<50 { await Task.yield() }

    // Filter slash command via Pinyin preedit
    input.setMarkedText("co\u{2006}mp", selectedRange: NSRange(location: 5, length: 0))
    XCTAssertTrue(panel.showing)
    XCTAssertEqual(panel.query, "comp")
    XCTAssertEqual(panel.rows(for: .root), [compactCommand])

    panel.choose(compactCommand)
    XCTAssertNil(input.markedTextRange)
    XCTAssertFalse(panel.showing)
    XCTAssertEqual(input.text, "/compact ")
    XCTAssertEqual(input.selectedRange, NSRange(location: 9, length: 0))

    // Reset and test slash prompt shortcut body insertion during preedit
    input.text = ""
    input.insertText("/")
    for _ in 0..<50 { await Task.yield() }
    input.setMarkedText("re\u{2006}v", selectedRange: NSRange(location: 4, length: 0))
    XCTAssertTrue(panel.showing)
    XCTAssertEqual(panel.rows(for: .root), [reviewShortcut])

    panel.choose(reviewShortcut)
    XCTAssertNil(input.markedTextRange)
    XCTAssertFalse(panel.showing)
    XCTAssertEqual(input.text, "Review the diff ")
    XCTAssertEqual(input.selectedRange, NSRange(location: ("Review the diff " as NSString).length, length: 0))
  }

  func testPushedCategoryLevelSurvivesSetMarkedTextAndFiltersLive() {
    let (_, input, panel) = makeComposer()
    input.insertText("@")
    XCTAssertTrue(panel.showing)

    // Push into the Files category level
    let fileCategory = ChatMentionItem(path: "file", name: "Files", kind: "category", subtitle: "")
    panel.choose(fileCategory)
    RunLoop.main.run(until: Date().addingTimeInterval(0.1))

    // Typing Pinyin marked text must NOT pop the navigation stack back to root
    input.setMarkedText("se\u{2006}s", selectedRange: NSRange(location: 4, length: 0))
    XCTAssertTrue(panel.showing)
    XCTAssertEqual(panel.query, "ses")
    XCTAssertEqual(panel.rows(for: .category("file")), [sessionFile])

    // Verify the panel did not pop back to root (navigation controller still has 2 controllers)
    let backButton = findDescendant(UIButton.self, in: panel)
    XCTAssertEqual(backButton?.accessibilityIdentifier, "mention-back")

    panel.choose(sessionFile)
    XCTAssertNil(input.markedTextRange)
    XCTAssertEqual(input.text, "@src/session.ts ")
  }

  func testNormalChineseWordSelectionWorksWithAndWithoutTrigger() {
    let (_, input, panel) = makeComposer()

    // 1. Ordinary Chinese typing without trigger: panel stays hidden, selection commits normally
    input.setMarkedText("ni\u{2006}hao", selectedRange: NSRange(location: 6, length: 0))
    XCTAssertFalse(panel.showing)
    input.insertText("你好")
    XCTAssertNil(input.markedTextRange)
    XCTAssertEqual(input.text, "你好")

    // 2. Typing @ followed by Pinyin for a Chinese role name, then selecting Chinese from IME bar
    input.insertText(" @")
    XCTAssertTrue(panel.showing)
    input.setMarkedText("shen\u{2006}he", selectedRange: NSRange(location: 7, length: 0))
    // No English item matches "shenhe" -> panel hides cleanly without disturbing IME
    XCTAssertFalse(panel.showing)
    XCTAssertNotNil(input.markedTextRange)

    // User taps Chinese candidate "审核" on the keyboard candidate bar
    input.insertText("审核")
    XCTAssertNil(input.markedTextRange)
    XCTAssertEqual(input.text, "你好 @审核")
    XCTAssertTrue(panel.showing, "Committed Chinese query must immediately match Chinese Agent Roles")
    XCTAssertEqual(panel.rows(for: .root), [reviewerRole])

    panel.choose(reviewerRole)
    XCTAssertEqual(input.text, "你好 🧪 审核员 ")
    XCTAssertEqual(input.markdown, "你好 @role:role-reviewer ")
  }

  func testSameLengthReplacementStillNotifiesInputDelegateWhenMarked() {
    let (_, input, panel) = makeComposer()
    let spy = InputDelegateSpy()
    input.inputDelegate = spy

    // Trigger + marked text "@1234" has UTF-16 length 5; replacement "#123 " ALSO has UTF-16 length 5.
    let issue = ChatMentionItem(path: "issue:123", name: "1234", kind: "issue", subtitle: "#123", insertText: "#123")
    let composer = findSuperview(ChatComposerView.self, of: input)!
    composer.setMentionItems(encodeItems([issue]))

    input.insertText("@")
    input.setMarkedText("1234", selectedRange: NSRange(location: 4, length: 0))
    XCTAssertEqual(input.selectedRange, NSRange(location: 5, length: 0))

    spy.textWillChangeCount = 0
    spy.textDidChangeCount = 0
    spy.selectionWillChangeCount = 0
    spy.selectionDidChangeCount = 0

    panel.choose(issue)

    XCTAssertNil(input.markedTextRange)
    XCTAssertEqual(input.text, "#123 ")
    XCTAssertEqual(input.selectedRange, NSRange(location: 5, length: 0))
    XCTAssertGreaterThanOrEqual(spy.textWillChangeCount, 1)
    XCTAssertGreaterThanOrEqual(spy.textDidChangeCount, 1)
    XCTAssertGreaterThanOrEqual(spy.selectionWillChangeCount, 1)
    XCTAssertGreaterThanOrEqual(spy.selectionDidChangeCount, 1)
  }

  func testDeletingMarkedTextBackToTriggerRestoresRootCategories() {
    let (_, input, panel) = makeComposer()
    input.insertText("@")
    XCTAssertTrue(panel.showing)
    XCTAssertEqual(panel.query, "")

    input.setMarkedText("n", selectedRange: NSRange(location: 1, length: 0))
    XCTAssertTrue(panel.showing)
    XCTAssertEqual(panel.query, "n")

    // IME backspace clears marked text to empty string
    input.setMarkedText("", selectedRange: NSRange(location: 0, length: 0))
    XCTAssertNil(input.markedTextRange)
    XCTAssertEqual(input.text, "@")
    XCTAssertTrue(panel.showing)
    XCTAssertEqual(panel.query, "")

    // Deleting @ hides panel
    input.deleteBackward()
    XCTAssertEqual(input.text, "")
    XCTAssertFalse(panel.showing)
  }

  private func findSuperview<T: UIView>(_ type: T.Type, of view: UIView) -> T? {
    var current = view.superview
    while let candidate = current {
      if let match = candidate as? T { return match }
      current = candidate.superview
    }
    return nil
  }
}
