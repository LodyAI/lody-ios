/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

@testable import Lexical
import XCTest

final class TextViewTests: XCTestCase {

  func testInitialise() throws {
    let view = LexicalView(editorConfig: EditorConfig(theme: Theme(), plugins: []), featureFlags: FeatureFlags())
    let textView = view.textView
    XCTAssertTrue(textView.textStorage is TextStorage)
    XCTAssertNotNil(textView.textLayoutManager)
    XCTAssertNotNil(textView.editor)
  }

  func testGetNativeSelection() throws {
    let view = LexicalView(editorConfig: EditorConfig(theme: Theme(), plugins: []), featureFlags: FeatureFlags())
    let editor = view.editor
    let textView = view.textView

    // Note that modifying the text view like this will break the reconciler. That's OK in this test
    // as it doesn't run the reconciler!

    textView.text = "Hello world"
    textView.isUpdatingNativeSelection = true // disable the selection feeding back to Lexical -- in this case we _just_ want a native selection
    textView.selectedRange = NSRange(location: 1, length: 4)
    textView.isUpdatingNativeSelection = false
    XCTAssertEqual(textView.selectedRange.location, 1, "Selection range should be 1")
    XCTAssertEqual(textView.selectedRange.length, 4, "Selection length should be 4")

    let selection = editor.getNativeSelection()
    guard let range = selection.range else {
      XCTFail("selection should have range")
      return
    }
    XCTAssertEqual(range.location, 1, "Fetched native selection range should be 1")
    XCTAssertEqual(range.length, 4, "Fetched native selection length should be 4")
    XCTAssertNotNil(selection.opaqueRange)
  }

  func testMoveNativeSelection() throws {
    let view = LexicalView(editorConfig: EditorConfig(theme: Theme(), plugins: []), featureFlags: FeatureFlags())
    let editor = view.editor
    let textView = view.textView

    textView.text = "Hello world"
    textView.isUpdatingNativeSelection = true
    textView.selectedRange = NSRange(location: 1, length: 4)
    textView.isUpdatingNativeSelection = false

    let selection = editor.getNativeSelection()
    guard let range = selection.range else {
      XCTFail("selection should have range")
      return
    }
    XCTAssertEqual(range.location, 1)
    XCTAssertEqual(range.length, 4)

    editor.moveNativeSelection(type: .extend, direction: .backward, granularity: .character)

    let modifiedSelection = editor.getNativeSelection()
    guard let modifiedRange = modifiedSelection.range else {
      XCTFail("selection should have range")
      return
    }
    XCTAssertEqual(modifiedRange.location, 0)
    XCTAssertEqual(modifiedRange.length, 5)
  }

  func testUpdateNativeSelection() throws {
    let view = LexicalView(editorConfig: EditorConfig(theme: Theme(), plugins: []), featureFlags: FeatureFlags())
    let textView = view.textView

    try textView.editor.update {
      createExampleNodeTree()
    }

    try textView.editor.getEditorState().read {
      let selection = RangeSelection(
        anchor: Point(key: "1", offset: 1, type: .text),
        focus: Point(key: "2", offset: 3, type: .text),
        format: TextFormat())

      try textView.updateNativeSelection(from: selection)
      XCTAssertEqual(textView.selectedRange.location, 1)
      XCTAssertEqual(textView.selectedRange.length, 8)

      let selection2 = RangeSelection(
        anchor: Point(key: "7", offset: 0, type: .element),
        focus: Point(key: "7", offset: 1, type: .element),
        format: TextFormat())

      try textView.updateNativeSelection(from: selection2)
      XCTAssertEqual(textView.selectedRange.location, 52)
      XCTAssertEqual(textView.selectedRange.length, 11)
    }
  }

  func testInsertTextUITextInputMethodWithNewLine() throws {
    let view = LexicalView(editorConfig: EditorConfig(theme: Theme(), plugins: []), featureFlags: FeatureFlags())
    let textView = view.textView

    try textView.editor.update {
      guard let rootNode = getActiveEditorState()?.getRootNode(), let paragraphNode = rootNode.getFirstChild() as? ParagraphNode else {
        XCTFail("No root node")
        return
      }
      let textNode = TextNode()
      try textNode.setText("Hello world")
      try paragraphNode.append([textNode])
      let anchor = createPoint(key: "1", offset: 11, type: .text)
      let focus = createPoint(key: "1", offset: 11, type: .text)
      textView.editor.getEditorState().selection = RangeSelection(anchor: anchor, focus: focus, format: TextFormat())
    }

    textView.selectedRange = NSRange(location: 11, length: 0)

    textView.insertText("\n")
    XCTAssertEqual(textView.text, "Hello world\n", "Should have inserted character in non-controlled mode")
    if let newParagraphNode = getNodeByKey(key: "2") as? ParagraphNode {
      XCTAssertEqual(newParagraphNode.key, "2")
      XCTAssertEqual(newParagraphNode.parent, kRootNodeKey)
      XCTAssertEqual(newParagraphNode.getChildren(), [])
    }

    textView.insertText("Hey")
    XCTAssertEqual(textView.text, "Hello world\nHey", "Should have inserted character in controller mode")
    if let newTextNode = getNodeByKey(key: "3") as? TextNode {
      XCTAssertEqual(newTextNode.key, "3")
      XCTAssertEqual(newTextNode.parent, "2")
      XCTAssertEqual(newTextNode.getTextPart(), "Hey")
    }

    guard let selection = textView.editor.getEditorState().selection as? RangeSelection else {
      XCTFail("Expected range selection")
      return
    }
    XCTAssertEqual(selection.anchor.key, "3")
    XCTAssertEqual(selection.focus.key, "3")
    XCTAssertEqual(selection.anchor.offset, 3)
    XCTAssertEqual(selection.focus.offset, 3)
    XCTAssertEqual(selection.anchor.type, .text)
  }

  // Test disabled due to iOS 16 UIPasteboard restrictions. I can't figure out a workaround right now. @amyworrall
  //  func testCut() throws {
  //    let view = LexicalView(editorConfig: EditorConfig(theme: Theme(), plugins: []), featureFlags: FeatureFlags())
  //    let textView = view.textView
  //
  //    textView.insertText("Hello world")
  //    let anchor = createPoint(key: "1", offset: 6, type: .text)
  //    let focus = createPoint(key: "1", offset: 11, type: .text)
  //    textView.editor.getEditorState().selection = RangeSelection(anchor: anchor, focus: focus, format: TextFormat())
  //
  //    textView.cut(nil)
  //
  //    try textView.editor.update {
  //      let itemSet = UIPasteboard.general.itemSet(withPasteboardTypes: ["x-lexical-nodes"])
  //      guard let data = UIPasteboard.general.data(forPasteboardType: "x-lexical-nodes", inItemSet: itemSet)?.last else {
  //        print("No data on pasteboard")
  //        return
  //      }
  //
  //      let json = try JSONDecoder().decode(SerializedNodeArray.self, from: data)
  //      if let node = json.nodeArray.first as? TextNode {
  //        let text = node.getText_dangerousPropertyAccess()
  //        XCTAssertEqual(String(describing: text), "world")
  //      } else {
  //        XCTFail("First (only) node in nodeArray was not TextNode")
  //      }
  //    }
  //  }

  // Test disabled due to iOS 16 UIPasteboard restrictions. I can't figure out a workaround right now. @amyworrall
  //  func testCopy() throws {
  //    let view = LexicalView(editorConfig: EditorConfig(theme: Theme(), plugins: []), featureFlags: FeatureFlags())
  //    let textView = view.textView
  //
  //    textView.insertText("Hello world")
  //    let anchor = createPoint(key: "1", offset: 6, type: .text)
  //    let focus = createPoint(key: "1", offset: 11, type: .text)
  //    textView.editor.getEditorState().selection = RangeSelection(anchor: anchor, focus: focus, format: TextFormat())
  //
  //    textView.copy(nil)
  //
  //    try textView.editor.update {
  //      let itemSet = UIPasteboard.general.itemSet(withPasteboardTypes: ["x-lexical-nodes"])
  //      guard let data = UIPasteboard.general.data(forPasteboardType: "x-lexical-nodes", inItemSet: itemSet)?.last else {
  //        print("No data on pasteboard")
  //        return
  //      }
  //
  //      let json = try JSONDecoder().decode(SerializedNodeArray.self, from: data)
  //      if let node = json.nodeArray.first as? TextNode {
  //        let text = node.getText_dangerousPropertyAccess()
  //        XCTAssertEqual(String(describing: text), "world")
  //      } else {
  //        XCTFail("First (only) node in nodeArray was not TextNode")
  //      }
  //    }
  //  }

  func testInsertPlainText() throws {
    let view = LexicalView(editorConfig: EditorConfig(theme: Theme(), plugins: []), featureFlags: FeatureFlags())
    let textView = view.textView

    textView.insertText("Hello world")
    let anchor = createPoint(key: "1", offset: 11, type: .text)
    let focus = createPoint(key: "1", offset: 11, type: .text)
    textView.editor.getEditorState().selection = RangeSelection(anchor: anchor, focus: focus, format: TextFormat())

    guard let selection = textView.editor.getEditorState().selection as? RangeSelection else {
      XCTFail("Need selection")
      return
    }

    try textView.editor.update {
      let text = "Text\nText"

      try insertPlainText(selection: selection, text: text)
    }

    try textView.editor.update {
      let nodemap = textView.editor.getEditorState().nodeMap
      print(nodemap)
      XCTAssertTrue((nodemap["0"] as? ParagraphNode)?.children.count == 1)
      XCTAssertTrue((nodemap["1"] as? TextNode)?.getTextPart() == "Hello worldText")
      XCTAssertTrue((nodemap["3"] as? TextNode)?.getTextPart() == "Text")
      XCTAssertTrue((nodemap["4"] as? ParagraphNode)?.children.count == 1)
    }
  }

  func testInsertPlainTextWithinternalNewlines() throws {
    let view = LexicalView(editorConfig: EditorConfig(theme: Theme(), plugins: []), featureFlags: FeatureFlags())
    let textView = view.textView

    textView.insertText("Hello world")
    let anchor = createPoint(key: "1", offset: 11, type: .text)
    let focus = createPoint(key: "1", offset: 11, type: .text)
    textView.editor.getEditorState().selection = RangeSelection(anchor: anchor, focus: focus, format: TextFormat())

    guard let selection = textView.editor.getEditorState().selection as? RangeSelection else {
      XCTFail("Need selection")
      return
    }

    try textView.editor.update {
      let text = "Text\n\n\n\nText"

      try insertPlainText(selection: selection, text: text)
    }

    try textView.editor.update {
      let nodemap = textView.editor.getEditorState().nodeMap
      print(nodemap)
      XCTAssertTrue((nodemap["0"] as? ParagraphNode)?.children.count == 1)
      XCTAssertTrue((nodemap["1"] as? TextNode)?.getTextPart() == "Hello worldText")
      XCTAssertTrue((nodemap["4"] as? ParagraphNode)?.children.isEmpty ?? false)
      XCTAssertTrue((nodemap["6"] as? ParagraphNode)?.children.isEmpty ?? false)
      XCTAssertTrue((nodemap["8"] as? ParagraphNode)?.children.isEmpty ?? false)
      XCTAssertTrue((nodemap["10"] as? ParagraphNode)?.children.count == 1)
      XCTAssertTrue((nodemap["9"] as? TextNode)?.getTextPart() == "Text")
    }
  }

  func testInsertRTF() throws {
    let view = LexicalView(editorConfig: EditorConfig(theme: Theme(), plugins: []), featureFlags: FeatureFlags())
    let textView = view.textView

    textView.insertText("Hello world")
    let anchor = createPoint(key: "1", offset: 11, type: .text)
    let focus = createPoint(key: "1", offset: 11, type: .text)
    textView.editor.getEditorState().selection = RangeSelection(anchor: anchor, focus: focus, format: TextFormat())

    guard let selection = textView.editor.getEditorState().selection as? RangeSelection else {
      XCTFail("Need selection")
      return
    }

    try textView.editor.update {
      let text = NSMutableAttributedString(string: "Test\nText")
      text.addAttribute(.underlineStyle, value: NSUnderlineStyle.single, range: NSRange(location: 0, length: text.length))

      try insertRTF(selection: selection, attributedString: text)
    }

    try textView.editor.update {
      let nodemap = textView.editor.getEditorState().nodeMap
      print(nodemap)
      XCTAssertTrue((nodemap["0"] as? ParagraphNode)?.children.count == 2)
      XCTAssertTrue((nodemap["1"] as? TextNode)?.getTextPart() == "Hello world")
      XCTAssertTrue((nodemap["2"] as? TextNode)?.getTextPart() == "Test")
      XCTAssertTrue((nodemap["2"] as? TextNode)?.format.underline ?? false)
      XCTAssertTrue((nodemap["3"] as? TextNode)?.getTextPart() == "Text")
      XCTAssertTrue((nodemap["3"] as? TextNode)?.format.underline ?? false)
      XCTAssertTrue((nodemap["4"] as? ParagraphNode)?.children.count == 1)
    }
  }

  func testShowPlaceholderTextWithPlaceholderLabel() {
    let view = LexicalView(editorConfig: EditorConfig(theme: Theme(), plugins: []), featureFlags: FeatureFlags())
    let textView = view.textView
    textView.setPlaceholderText("Enter Text", textColor: .lightGray, font: .systemFont(ofSize: 8))

    if let label = textView.subviews.first(where: { $0 is UILabel }) as? UILabel {
      XCTAssertTrue(!label.isHidden)
    }
  }

  func testShowPlaceholderTextWithPlaceholderLabelHidden() {
    let view = LexicalView(editorConfig: EditorConfig(theme: Theme(), plugins: []), featureFlags: FeatureFlags())
    let textView = view.textView

    textView.setPlaceholderText("Enter Text", textColor: .lightGray, font: .systemFont(ofSize: 8))
    textView.insertText("hello")
    textView.showPlaceholderText()

    if let label = textView.subviews.first(where: { $0 is UILabel }) as? UILabel {
      XCTAssertTrue(label.isHidden, "\(label)")
    }
  }

  func testShowPlaceholderLabelOnDeletion() throws {
    let view = LexicalView(editorConfig: EditorConfig(theme: Theme(), plugins: []), featureFlags: FeatureFlags())
    let textView = view.textView
    textView.setPlaceholderText("Aa", textColor: .lightGray, font: .systemFont(ofSize: 8))

    textView.insertText("H")
    textView.showPlaceholderText()
    if let label = textView.subviews.first(where: { $0 is UILabel }) as? UILabel {
      XCTAssertTrue(label.isHidden)
    }

    try textView.editor.update {
      try onDeleteBackwardsFromUITextView(editor: textView.editor)
    }
    if let label = textView.subviews.first(where: { $0 is UILabel }) as? UILabel {
      XCTAssertTrue(!label.isHidden)
    }
  }

  func testBasicInsertStrategy() throws {
    let view = LexicalView(editorConfig: EditorConfig(theme: Theme(), plugins: []), featureFlags: FeatureFlags())
    let textView = view.textView
    textView.insertText("hello")
    textView.insertText("\n")
    textView.insertText("world")
    let nodeMap = textView.editor.getEditorState().nodeMap

    guard let selection = textView.editor.getEditorState().selection as? RangeSelection else {
      XCTFail("Need selection")
      return
    }

    try textView.editor.update {
      let nodes = nodeMap.compactMap({ $0.value }).filter({ isElementNode(node: $0) })
      _ = try insertGeneratedNodes(editor: textView.editor, nodes: nodes, selection: selection)
      XCTAssertTrue(nodes.count == 3)
      XCTAssertTrue((nodeMap["0"] as? ParagraphNode)?.children.count == 1)
    }
  }

  func testInsertEllipsis() throws {
    // iOS handles an ellipsis autocorrection by calling replaceCharacters(in:with:) on the text storage twice, each
    // time replacing one of the previous dots with empty string, then finally calling insertText on the text view
    // to insert the ellipsis. Let's simulate this.

    let view = LexicalView(editorConfig: EditorConfig(theme: Theme(), plugins: []), featureFlags: FeatureFlags())
    let textView = view.textView
    guard let textStorage = textView.textStorage as? TextStorage else {
      XCTFail()
      return
    }

    textView.insertText("He..")
    textStorage.replaceCharacters(in: NSRange(location: 3, length: 1), with: NSAttributedString(string: ""))
    textStorage.replaceCharacters(in: NSRange(location: 2, length: 1), with: NSAttributedString(string: ""))
    textView.insertText("…")
    XCTAssertEqual(textView.text, "He…")
  }

  func testFirstCursorMoveAfterEmptyMarkedTextAndInsertDoesNotJumpToStart() throws {
    let view = LexicalView(editorConfig: EditorConfig(theme: Theme(), plugins: []), featureFlags: FeatureFlags())
    let textView = view.textView

    // Simulate a Chinese IME starting marked composition at offset 0, clearing it with empty marked text,
    // then committing the candidate and inserting predictive continuations via insertText.
    textView.setMarkedText("xiandi", selectedRange: NSRange(location: 6, length: 0))
    XCTAssertNotNil(textView.markedTextRange)
    textView.setMarkedText("", selectedRange: NSRange(location: 0, length: 0))
    XCTAssertNil(textView.markedTextRange)
    XCTAssertEqual(textView.text, "")
    XCTAssertNil(textView.interceptNextSelectionChangeAndReplaceWithRange)

    let first = "先帝创业未半而中道崩殂，"
    let second = "今天下三分，益州疲弊，此诚危急存亡之秋也。"
    textView.insertText(first)
    textView.insertText(second)
    XCTAssertEqual(textView.text, first + second)

    // First cursor move into the middle must stay at the target offset instead of snapping to 0.
    let target = (first as NSString).length
    textView.selectedRange = NSRange(location: target, length: 0)
    XCTAssertEqual(textView.selectedRange, NSRange(location: target, length: 0))

    textView.insertText("！")
    XCTAssertEqual(textView.text, first + "！" + second)

    // Subsequent cursor move also lands accurately.
    let secondTarget = target + 4
    textView.selectedRange = NSRange(location: secondTarget, length: 0)
    XCTAssertEqual(textView.selectedRange, NSRange(location: secondTarget, length: 0))
    textView.insertText("？")
    XCTAssertEqual(textView.text, first + "！" + "今天下" + "？" + "三分，益州疲弊，此诚危急存亡之秋也。")
  }

  func testFirstCursorMoveAfterMidSentenceEmptyMarkedTextDoesNotSnapBack() throws {
    let view = LexicalView(editorConfig: EditorConfig(theme: Theme(), plugins: []), featureFlags: FeatureFlags())
    let textView = view.textView

    textView.insertText("前缀")
    textView.setMarkedText("ceshi", selectedRange: NSRange(location: 5, length: 0))
    textView.setMarkedText("", selectedRange: NSRange(location: 0, length: 0))
    textView.insertText("测试内容后续文本")

    let target = 5
    textView.selectedRange = NSRange(location: target, length: 0)
    XCTAssertEqual(textView.selectedRange, NSRange(location: target, length: 0))
    textView.insertText("X")
    XCTAssertEqual(textView.text, "前缀测试内X容后续文本")
  }

  func testReplaceCharactersSynchronousOverrideStillInterceptsAndExpiresAfterTurn() throws {
    let view = LexicalView(editorConfig: EditorConfig(theme: Theme(), plugins: []), featureFlags: FeatureFlags())
    let textView = view.textView
    guard let textStorage = textView.textStorage as? TextStorage else {
      XCTFail()
      return
    }

    textView.insertText("helo world")
    // Synchronous UIKit autocomplete override in the same turn still restores the post-replacement caret.
    textStorage.replaceCharacters(in: NSRange(location: 0, length: 4), with: "hello")
    textView.selectedRange = NSRange(location: 0, length: 0)
    XCTAssertEqual(textView.selectedRange, NSRange(location: 5, length: 0))

    // If UIKit does not emit a synchronous override, the pending interception expires after the current turn
    // so a later tap moves the caret on the very first attempt.
    textStorage.replaceCharacters(in: NSRange(location: 6, length: 5), with: "there")
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    XCTAssertNil(textView.interceptNextSelectionChangeAndReplaceWithRange)
    textView.selectedRange = NSRange(location: 2, length: 0)
    XCTAssertEqual(textView.selectedRange, NSRange(location: 2, length: 0))
    textView.insertText("!")
    XCTAssertEqual(textView.text, "he!llo there")
  }

  func testInsertTextAfterReplaceCharactersClearsPendingSelectionInterception() throws {
    let view = LexicalView(editorConfig: EditorConfig(theme: Theme(), plugins: []), featureFlags: FeatureFlags())
    let textView = view.textView
    guard let textStorage = textView.textStorage as? TextStorage else {
      XCTFail()
      return
    }

    textView.insertText("He..")
    textStorage.replaceCharacters(in: NSRange(location: 3, length: 1), with: NSAttributedString(string: ""))
    textStorage.replaceCharacters(in: NSRange(location: 2, length: 1), with: NSAttributedString(string: ""))
    textView.insertText("… more text")
    XCTAssertNil(textView.interceptNextSelectionChangeAndReplaceWithRange)

    // Even synchronously in the same runloop turn, moving the caret must not snap back to offset 2.
    textView.selectedRange = NSRange(location: 7, length: 0)
    XCTAssertEqual(textView.selectedRange, NSRange(location: 7, length: 0))
    textView.insertText("!")
    XCTAssertEqual(textView.text, "He… mor!e text")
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

  func testPairedPunctuationAdjustTextPositionMatchesStandardUITextView() throws {
    let lexicalView = LexicalView(editorConfig: EditorConfig(theme: Theme(), plugins: []), featureFlags: FeatureFlags())
    let lexical = lexicalView.textView
    let baseline = UITextView()

    // Mirrors WeType / third-party Chinese IME flow: marked text -> empty marked text clear -> commit ->
    // paired brackets/quotes via insertText + UITextDocumentProxy.adjustTextPosition(-1).
    for tv in [baseline, lexical] as [UITextView] {
      tv.setMarkedText("wwxbuurufa", selectedRange: NSRange(location: 10, length: 0))
      tv.setMarkedText("", selectedRange: NSRange(location: 0, length: 0))
      tv.insertText("微信输入法兼容")

      // Chinese parentheses at end
      tv.insertText("（）")
      adjustSelection(tv, byCharacterOffset: -1)
      XCTAssertEqual(tv.selectedRange, NSRange(location: 8, length: 0))
      tv.insertText("哈")
      XCTAssertEqual(tv.text, "微信输入法兼容（哈）")
      XCTAssertEqual(tv.selectedRange, NSRange(location: 9, length: 0))

      // Chinese double quotes at end
      adjustSelection(tv, byCharacterOffset: 1)
      tv.insertText("“”")
      adjustSelection(tv, byCharacterOffset: -1)
      XCTAssertEqual(tv.selectedRange, NSRange(location: 11, length: 0))
      tv.insertText("测")
      XCTAssertEqual(tv.text, "微信输入法兼容（哈）“测”")

      // English parentheses & double quotes in the middle of existing text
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

    XCTAssertEqual(lexical.text, baseline.text)
    XCTAssertEqual(lexical.selectedRange, baseline.selectedRange)
  }

  func testDirectInsertCommitFromMarkedTextAndPairedPunctuation() throws {
    let view = LexicalView(editorConfig: EditorConfig(theme: Theme(), plugins: []), featureFlags: FeatureFlags())
    let textView = view.textView

    // Keyboard commits marked text directly via insertText without calling setMarkedText("", ...) first.
    textView.setMarkedText("weixin", selectedRange: NSRange(location: 6, length: 0))
    XCTAssertNotNil(textView.markedTextRange)
    textView.insertText("微信")
    XCTAssertEqual(textView.text, "微信")
    XCTAssertNil(textView.markedTextRange)

    textView.insertText("（）")
    adjustSelection(textView, byCharacterOffset: -1)
    XCTAssertEqual(textView.selectedRange, NSRange(location: 3, length: 0))
    textView.insertText("好")
    XCTAssertEqual(textView.text, "微信（好）")
  }

  func testUITextInputReplaceWithPairedQuotesAndSynchronousCaretBackstep() throws {
    let view = LexicalView(editorConfig: EditorConfig(theme: Theme(), plugins: []), featureFlags: FeatureFlags())
    let textView = view.textView
    let baseline = UITextView()

    for tv in [baseline, textView] as [UITextView] {
      tv.insertText("前缀后缀")
      let start = tv.position(from: tv.beginningOfDocument, offset: 2)!
      let range = tv.textRange(from: start, to: start)!
      tv.replace(range, withText: "“”")
      adjustSelection(tv, byCharacterOffset: -1)
      tv.insertText("中")
    }

    XCTAssertEqual(baseline.text, "前缀“中”后缀")
    XCTAssertEqual(textView.text, baseline.text)
    XCTAssertEqual(textView.selectedRange, baseline.selectedRange)
  }

  func testSetMarkedTextDoesNotEmitIntermediateNonZeroSelectionToExternalDelegate() throws {
    final class DelegateSpy: NSObject, UITextViewDelegate {
      var selectionSnapshots: [(range: NSRange, hasMarkedText: Bool)] = []
      var changeSnapshots: [(text: String, range: NSRange, hasMarkedText: Bool)] = []

      func textViewDidChangeSelection(_ textView: UITextView) {
        selectionSnapshots.append((textView.selectedRange, textView.markedTextRange != nil))
      }

      func textViewDidChange(_ textView: UITextView) {
        changeSnapshots.append((textView.text ?? "", textView.selectedRange, textView.markedTextRange != nil))
      }
    }

    let view = LexicalView(editorConfig: EditorConfig(theme: Theme(), plugins: []), featureFlags: FeatureFlags())
    let textView = view.textView
    let spy = DelegateSpy()
    textView.delegate = spy

    textView.insertText("@")
    spy.selectionSnapshots.removeAll()
    spy.changeSnapshots.removeAll()

    textView.setMarkedText("ne\u{2006}on", selectedRange: NSRange(location: 5, length: 0))

    XCTAssertTrue(
      spy.selectionSnapshots.allSatisfy { !($0.range.length > 0 && !$0.hasMarkedText) },
      "Reconciler temporary selection must not leak to externalDelegate during setMarkedText: \(spy.selectionSnapshots)"
    )
    XCTAssertGreaterThanOrEqual(spy.changeSnapshots.count, 1)
    XCTAssertTrue(
      spy.changeSnapshots.allSatisfy { $0.text == "@ne\u{2006}on" && $0.range == NSRange(location: 6, length: 0) && $0.hasMarkedText },
      "Every textViewDidChange snapshot during setMarkedText must reflect the final marked state: \(spy.changeSnapshots)"
    )

    textView.unmarkText()
    XCTAssertNil(textView.markedTextRange)
    XCTAssertFalse(textView.editor.isComposing())
    XCTAssertNil(textView.interceptNextSelectionChangeAndReplaceWithRange)
  }

  func testPerformProgrammaticUpdateValidatesBoundsAndClearsMarkedTextInOnePass() throws {
    let view = LexicalView(editorConfig: EditorConfig(theme: Theme(), plugins: []), featureFlags: FeatureFlags())
    let textView = view.textView
    textView.insertText("前缀 @")
    textView.setMarkedText("ne\u{2006}on", selectedRange: NSRange(location: 5, length: 0))
    XCTAssertNotNil(textView.markedTextRange)

    // Out-of-bounds range must fail before touching active IME marked text.
    let rejected = textView.performProgrammaticUpdate(replacing: NSRange(location: 0, length: 99)) { selection in
      try selection.insertText("bad")
    }
    XCTAssertFalse(rejected)
    XCTAssertNotNil(textView.markedTextRange)
    XCTAssertEqual(textView.text, "前缀 @ne\u{2006}on")

    // Valid range clears marked text and applies replacement in a single reconcile pass.
    let applied = textView.performProgrammaticUpdate(replacing: NSRange(location: 3, length: 6)) { selection in
      try selection.insertText("Neon ")
    }
    XCTAssertTrue(applied)
    XCTAssertNil(textView.markedTextRange)
    XCTAssertFalse(textView.editor.isComposing())
    XCTAssertEqual(textView.text, "前缀 Neon ")
    XCTAssertEqual(textView.selectedRange, NSRange(location: 8, length: 0))
  }
}
