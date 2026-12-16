import LodyCore
import UIKit
import XCTest
@testable import LodyKit

@MainActor
final class PromptSuggestionsTests: XCTestCase {
  private var window: UIWindow!

  override func tearDown() async throws {
    window?.isHidden = true
    window = nil
  }

  private func makeComposer(
    restsCollapsed: Bool = true,
    focus: Bool = true
  ) -> (ChatComposerView, ChatComposerInput) {
    window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let composer = ChatComposerView(frame: CGRect(x: 0, y: 520, width: 390, height: 220))
    composer.cardStyle = true
    composer.restsCollapsed = restsCollapsed
    composer.setComposerState(#"{"editable":true,"canSend":true}"#)
    window.addSubview(composer)
    window.makeKeyAndVisible()
    composer.layoutIfNeeded()
    let input = findView(ChatComposerInput.self, in: composer)!
    if focus {
      XCTAssertTrue(input.becomeFirstResponder())
      composer.layoutIfNeeded()
    }
    return (composer, input)
  }

  private func findView<T: UIView>(_ type: T.Type, in root: UIView) -> T? {
    if let match = root as? T { return match }
    for child in root.subviews {
      if let found = findView(type, in: child) { return found }
    }
    return nil
  }

  private func findView(identifier: String, in root: UIView) -> UIView? {
    if root.accessibilityIdentifier == identifier { return root }
    for child in root.subviews {
      if let found = findView(identifier: identifier, in: child) { return found }
    }
    return nil
  }

  func testStoreBoundsWorkspaceScopingAnsweredSuppressionAndClearLifecycles() {
    let store = PromptSuggestionsStore()
    let overID = String(repeating: "a", count: PromptSuggestionsStore.maxIDLength + 1)
    let overText = String(repeating: "x", count: PromptSuggestionsStore.maxTextLength + 1)

    store.apply(
      workspaceId: "ws-a",
      entries: [
        .init(machineId: "m1", sessionId: "s1", text: "Run tests"),
        .init(machineId: "m1", sessionId: "s2", text: "Review diff"),
        .init(machineId: "", sessionId: "s3", text: "Blank machine"),
        .init(machineId: overID, sessionId: "s4", text: "Over-length machine"),
        .init(machineId: "m1", sessionId: overID, text: "Over-length session"),
        .init(machineId: "m1", sessionId: "s5", text: "   \n "),
        .init(machineId: "m1", sessionId: "s6", text: overText),
      ]
    )

    XCTAssertEqual(store.suggestion(workspaceId: "ws-a", machineId: "m1", sessionId: "s1")?.rawValue, "Run tests")
    XCTAssertEqual(store.suggestion(workspaceId: "ws-a", machineId: "m1", sessionId: "s2")?.rawValue, "Review diff")
    XCTAssertNil(store.suggestion(workspaceId: "ws-b", machineId: "m1", sessionId: "s1"))
    XCTAssertNil(store.suggestion(workspaceId: "ws-a", machineId: "m1", sessionId: "s5"))
    XCTAssertNil(store.suggestion(workspaceId: "ws-a", machineId: "m1", sessionId: "s6"))

    let shown = store.suggestion(workspaceId: "ws-a", machineId: "m1", sessionId: "s1")!
    store.markAnswered(workspaceId: "ws-a", machineId: "m1", sessionId: "s1", text: shown)
    XCTAssertNil(store.suggestion(workspaceId: "ws-a", machineId: "m1", sessionId: "s1"))
    XCTAssertEqual(store.suggestion(workspaceId: "ws-a", machineId: "m1", sessionId: "s2")?.rawValue, "Review diff")

    // Transient empty snapshot & clearLatest preserve answered suppression.
    store.apply(workspaceId: "ws-a", entries: [])
    store.clearLatest()
    store.apply(workspaceId: "ws-a", entries: [.init(machineId: "m1", sessionId: "s1", text: "Run tests")])
    XCTAssertNil(store.suggestion(workspaceId: "ws-a", machineId: "m1", sessionId: "s1"))

    // Different non-blank upstream suggestion clears answered suppression.
    store.apply(workspaceId: "ws-a", entries: [.init(machineId: "m1", sessionId: "s1", text: "Push branch")])
    XCTAssertEqual(store.suggestion(workspaceId: "ws-a", machineId: "m1", sessionId: "s1")?.rawValue, "Push branch")

    // Logout (`clearAll`) clears answered marks too.
    let pushed = store.suggestion(workspaceId: "ws-a", machineId: "m1", sessionId: "s1")!
    store.markAnswered(workspaceId: "ws-a", machineId: "m1", sessionId: "s1", text: pushed)
    store.clearAll()
    store.apply(workspaceId: "ws-a", entries: [.init(machineId: "m1", sessionId: "s1", text: "Push branch")])
    XCTAssertEqual(store.suggestion(workspaceId: "ws-a", machineId: "m1", sessionId: "s1")?.rawValue, "Push branch")

    // Snapshot entry cap enforces maxEntries (512).
    let oversized = (0 ..< PromptSuggestionsStore.maxEntries + 10).map { index in
      RuntimeContract.PromptSuggestionEntry(machineId: "m1", sessionId: "s-\(index)", text: "Next \(index)")
    }
    store.apply(workspaceId: "ws-a", entries: oversized)
    XCTAssertEqual(store.suggestion(workspaceId: "ws-a", machineId: "m1", sessionId: "s-0")?.rawValue, "Next 0")
    XCTAssertEqual(
      store.suggestion(workspaceId: "ws-a", machineId: "m1", sessionId: "s-\(PromptSuggestionsStore.maxEntries - 1)")?.rawValue,
      "Next \(PromptSuggestionsStore.maxEntries - 1)"
    )
    XCTAssertNil(store.suggestion(workspaceId: "ws-a", machineId: "m1", sessionId: "s-\(PromptSuggestionsStore.maxEntries)"))
  }

  func testComposerPromptSuggestionApplyTypingIMEAndPassthrough() {
    let (composer, input) = makeComposer(restsCollapsed: true, focus: true)
    var sendCount = 0
    composer.onSend = { _ in sendCount += 1 }

    composer.setComposerState(#"{"editable":true,"canSend":true,"sending":false,"notice":"","placeholder":"Reply…","promptSuggestion":"Run unit tests and check lint"}"#)
    composer.layoutIfNeeded()

    let overlay = findView(identifier: "composer-prompt-suggestion", in: composer)!
    let applyButton = findView(identifier: "composer-prompt-suggestion-apply", in: composer) as! UIButton
    let label = findView(identifier: "composer-prompt-suggestion-text", in: composer) as! UILabel

    XCTAssertFalse(overlay.isHidden)
    XCTAssertEqual(label.text, "Run unit tests and check lint")
    XCTAssertEqual(label.numberOfLines, 3)

    // Hit-test over Apply returns Apply button; hit-test over suggestion text passes through.
    let applyCenter = overlay.convert(CGPoint(x: applyButton.bounds.midX, y: applyButton.bounds.midY), from: applyButton)
    XCTAssertTrue(overlay.hitTest(applyCenter, with: nil) === applyButton)
    let textCenter = overlay.convert(CGPoint(x: label.bounds.midX, y: label.bounds.midY), from: label)
    XCTAssertNil(overlay.hitTest(textCenter, with: nil))

    // IME composition hides the hint; clearing marked text restores it.
    input.setMarkedText("ceshi", selectedRange: NSRange(location: 5, length: 0))
    composer.textViewDidChange(input)
    XCTAssertTrue(overlay.isHidden)
    input.setMarkedText("", selectedRange: NSRange(location: 0, length: 0))
    composer.textViewDidChange(input)
    XCTAssertFalse(overlay.isHidden)

    // Accepting writes the full draft, moves caret to end, and never sends.
    composer.applyPromptSuggestion()
    XCTAssertEqual(input.text, "Run unit tests and check lint")
    XCTAssertEqual(input.selectedRange, NSRange(location: ("Run unit tests and check lint" as NSString).length, length: 0))
    XCTAssertEqual(sendCount, 0)
    XCTAssertTrue(overlay.isHidden)

    // Clearing the draft restores the same upstream suggestion.
    input.text = ""
    composer.textViewDidChange(input)
    XCTAssertFalse(overlay.isHidden)

    // Non-editable or sending composer hides the hint.
    composer.setComposerState(#"{"editable":false,"canSend":false,"sending":false,"notice":"","placeholder":"Reply…","promptSuggestion":"Run unit tests and check lint"}"#)
    XCTAssertTrue(overlay.isHidden)
  }
}
