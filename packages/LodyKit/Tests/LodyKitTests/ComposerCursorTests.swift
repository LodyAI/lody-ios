import UIKit
import XCTest
@testable import LodyKit

@MainActor
final class ComposerCursorTests: XCTestCase {
  private var window: UIWindow!

  override func tearDown() async throws {
    window?.isHidden = true
    window = nil
  }

  private func makeComposer(cardStyle: Bool = true) -> (ChatComposerView, ChatComposerInput) {
    window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let composer = ChatComposerView(frame: CGRect(x: 0, y: 520, width: 390, height: 220))
    composer.cardStyle = cardStyle
    composer.setComposerState(#"{"editable":true,"canSend":true}"#)
    window.addSubview(composer)
    window.makeKeyAndVisible()
    composer.layoutIfNeeded()
    let input = findInput(in: composer)!
    XCTAssertTrue(input.becomeFirstResponder())
    return (composer, input)
  }

  private func findInput(in view: UIView) -> ChatComposerInput? {
    if let input = view as? ChatComposerInput { return input }
    for child in view.subviews {
      if let found = findInput(in: child) { return found }
    }
    return nil
  }

  private final class KeyboardSelection: NSObject, UITextInputDelegate {
    var correction: NSRange?

    func selectionDidChange(_ textInput: UITextInput?) {
      correction = (textInput as? UITextView)?.selectedRange
    }
    func selectionWillChange(_ textInput: UITextInput?) {}
    func textWillChange(_ textInput: UITextInput?) {}
    func textDidChange(_ textInput: UITextInput?) {}
    #if canImport(UIKit, _version: "8444.1.105") && !targetEnvironment(macCatalyst)
    @available(iOS 18.4, *)
    func conversationContext(_ context: UIConversationContext?, didChange textInput: UITextInput?) {}
    #endif
  }

  func testKeyboardGetsCaretCorrectionForMarkdownButNotOrdinaryTyping() {
    let (_, input) = makeComposer()
    let systemKeyboard = input.inputDelegate
    let keyboard = KeyboardSelection()
    input.inputDelegate = keyboard
    defer { input.inputDelegate = systemKeyboard }

    input.insertText("#")
    XCTAssertEqual(input.selectedRange, NSRange(location: 1, length: 0))
    XCTAssertNil(keyboard.correction)

    // The heading shortcut consumes both characters. The keyboard would otherwise expect offset 2.
    input.insertText(" ")
    XCTAssertEqual(keyboard.correction, NSRange(location: 0, length: 0))
    keyboard.correction = nil
    input.insertText("标题")
    input.deleteBackward()
    XCTAssertEqual(input.text, "标")
    XCTAssertEqual(input.selectedRange, NSRange(location: 1, length: 0))
    XCTAssertNil(keyboard.correction)
  }

  func testFirstCursorMoveAfterIMEMarkedTextClearAndInsertStaysAtTarget() {
    let (_, input) = makeComposer()

    // Chinese IME starts composition at 0, clears marked text, then commits candidate + predictive continuations.
    input.setMarkedText("xiandi", selectedRange: NSRange(location: 6, length: 0))
    input.setMarkedText("", selectedRange: NSRange(location: 0, length: 0))
    let first = "先帝创业未半而中道崩殂，"
    let second = "今天下三分，益州疲弊。\n此诚危急存亡之秋也。"
    input.insertText(first)
    input.insertText(second)

    let firstTarget = (first as NSString).length
    input.selectedRange = NSRange(location: firstTarget, length: 0)
    XCTAssertEqual(input.selectedRange, NSRange(location: firstTarget, length: 0))
    input.insertText("！")
    XCTAssertEqual(input.text, first + "！" + second)

    let secondTarget = firstTarget + 7
    input.selectedRange = NSRange(location: secondTarget, length: 0)
    XCTAssertEqual(input.selectedRange, NSRange(location: secondTarget, length: 0))
    input.insertText("？")
    XCTAssertEqual(input.text, first + "！" + "今天下三分，" + "？" + "益州疲弊。\n此诚危急存亡之秋也。")
  }

  func testFirstCursorMoveAfterUIKitReplaceAndReferenceChipStaysAtTarget() {
    let (_, input) = makeComposer()
    let prefix = "😀 米 "
    let suffix = "后文"
    input.insertText(prefix)
    input.textStorage.replaceCharacters(in: input.selectedRange, with: "@" + suffix)
    let triggerRange = NSRange(location: (prefix as NSString).length, length: 1)
    input.insertReference("@role:review", label: "审核员", replacing: triggerRange)
    XCTAssertEqual(input.text, prefix + "审核员 " + suffix)

    let beforeChip = (prefix as NSString).length
    input.selectedRange = NSRange(location: beforeChip, length: 0)
    XCTAssertEqual(input.selectedRange, NSRange(location: beforeChip, length: 0))
    input.insertText("中")
    XCTAssertEqual(input.text, prefix + "中审核员 " + suffix)
    XCTAssertEqual(input.markdown, prefix + "中@role:review " + suffix)
  }

  func testFirstCursorMoveInRestoredMultilineDraftAfterFocusStaysAtTarget() {
    let (sourceComposer, sourceInput) = makeComposer()
    var savedDraft = ""
    sourceComposer.onDraftChange = { savedDraft = $0 }
    sourceInput.insertText("第一行内容\n第二行测试文本\n第三行结尾")
    sourceComposer.textViewDidEndEditing(sourceInput)
    XCTAssertFalse(savedDraft.isEmpty)

    window.isHidden = true
    window = nil

    window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let restored = ChatComposerView(frame: CGRect(x: 0, y: 520, width: 390, height: 220))
    restored.cardStyle = true
    restored.setComposerState(#"{"editable":true,"canSend":true}"#)
    restored.setStoredDraft(savedDraft)
    window.addSubview(restored)
    window.makeKeyAndVisible()
    restored.layoutIfNeeded()
    let input = findInput(in: restored)!
    XCTAssertTrue(input.becomeFirstResponder())

    let target = 8 // After "第一行内容\n第二"
    input.selectedRange = NSRange(location: target, length: 0)
    XCTAssertEqual(input.selectedRange, NSRange(location: target, length: 0))
    input.insertText("★")
    XCTAssertEqual(input.text, "第一行内容\n第二★行测试文本\n第三行结尾")
  }

  private func adjustSelection(_ textView: UITextView, byCharacterOffset offset: Int) {
    guard let current = textView.selectedTextRange?.end,
      let moved = textView.position(from: current, offset: offset),
      let range = textView.textRange(from: moved, to: moved)
    else {
      XCTFail("Failed to adjust selection by \(offset)")
      return
    }
    textView.selectedTextRange = range
  }

  func testPairedPunctuationAndQuotesStayInsidePairAfterIMECommitAndMidText() {
    let (_, input) = makeComposer()
    let baseline = UITextView(frame: CGRect(x: 0, y: 0, width: 320, height: 120))
    window.addSubview(baseline)

    // Matches the WeType recording: IME marked text -> empty marked text clear -> commit ->
    // paired Chinese/English brackets and quotes with UITextDocumentProxy.adjustTextPosition(-1).
    for tv in [baseline, input] as [UITextView] {
      tv.setMarkedText("wwxbuurufa", selectedRange: NSRange(location: 10, length: 0))
      tv.setMarkedText("", selectedRange: NSRange(location: 0, length: 0))
      tv.insertText("微信输入法兼容")

      tv.insertText("（）")
      adjustSelection(tv, byCharacterOffset: -1)
      XCTAssertEqual(tv.selectedRange, NSRange(location: 8, length: 0))
      tv.insertText("哈")
      XCTAssertEqual(tv.text, "微信输入法兼容（哈）")

      adjustSelection(tv, byCharacterOffset: 1)
      tv.insertText("“”")
      adjustSelection(tv, byCharacterOffset: -1)
      XCTAssertEqual(tv.selectedRange, NSRange(location: 11, length: 0))
      tv.insertText("测")
      XCTAssertEqual(tv.text, "微信输入法兼容（哈）“测”")

      // Mid-text paired ASCII brackets and quotes
      tv.selectedRange = NSRange(location: 4, length: 0)
      tv.insertText("()")
      adjustSelection(tv, byCharacterOffset: -1)
      XCTAssertEqual(tv.selectedRange, NSRange(location: 5, length: 0))
      tv.insertText("a")
      XCTAssertEqual(tv.text, "微信输入(a)法兼容（哈）“测”")

      tv.selectedRange = NSRange(location: 7, length: 0)
      tv.insertText("\"\"")
      adjustSelection(tv, byCharacterOffset: -1)
      XCTAssertEqual(tv.selectedRange, NSRange(location: 8, length: 0))
      tv.insertText("b")
      XCTAssertEqual(tv.text, "微信输入(a)\"b\"法兼容（哈）“测”")
    }

    XCTAssertEqual(input.text, baseline.text)
    XCTAssertEqual(input.selectedRange, baseline.selectedRange)
  }

  func testUITextInputReplacePairedQuotesAndSynchronousCaretBackstepMatchesUITextView() {
    let (_, input) = makeComposer()
    let baseline = UITextView(frame: CGRect(x: 0, y: 0, width: 320, height: 120))
    window.addSubview(baseline)

    for tv in [baseline, input] as [UITextView] {
      tv.insertText("前缀后缀")
      let start = tv.position(from: tv.beginningOfDocument, offset: 2)!
      let range = tv.textRange(from: start, to: start)!
      tv.replace(range, withText: "“”")
      adjustSelection(tv, byCharacterOffset: -1)
      tv.insertText("中")
    }

    XCTAssertEqual(baseline.text, "前缀“中”后缀")
    XCTAssertEqual(input.text, baseline.text)
    XCTAssertEqual(input.selectedRange, baseline.selectedRange)
  }

  func testCoordinatedAttributedRewriteInComposerWithMentionsDoesNotCrashTextKit2Layout() {
    let (composer, input) = makeComposer()
    composer.setMentionItems(#"[{"path":"README.md","name":"README.md","kind":"file","insertText":"@README.md"}]"#)

    input.insertText("这是一段在真实对话输入框中输入的较长草稿内容，接下来会被 Apple Intelligence Writing Tools 改写变短。\n第二行也会一起被替换。")
    composer.layoutIfNeeded()

    let shortened = NSAttributedString(string: "改写后的简短内容")
    input.textStorage.beginEditing()
    input.textStorage.replaceCharacters(in: NSRange(location: 0, length: input.textStorage.length), with: shortened)
    input.textStorage.endEditing()
    composer.layoutIfNeeded()

    XCTAssertEqual(input.text, "改写后的简短内容")
    XCTAssertEqual(input.selectedRange, NSRange(location: (shortened.string as NSString).length, length: 0))

    // Continuing to type after the rewrite works normally without stale selection interception.
    input.insertText("！")
    XCTAssertEqual(input.text, "改写后的简短内容！")
  }
}
