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
}
