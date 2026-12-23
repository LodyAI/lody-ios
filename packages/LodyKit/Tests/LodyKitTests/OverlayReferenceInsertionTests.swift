import Foundation
import LodyCore
import UIKit
import XCTest
@testable import LodyKit

/// References chosen from the composer `+` overlay's @ category pages: the same chips as the @
/// panel, written at the caret with no trigger to replace.
@MainActor
final class OverlayReferenceInsertionTests: XCTestCase {
  private let role = ChatMentionItem(path: "role-reviewer", name: "Reviewer", kind: "role", subtitle: "Review changes",
                                     insertText: "@role:role-reviewer", emoji: "🧐")
  private let skill = ChatMentionItem(path: "/skills/auth/SKILL.md", name: "auth-review", kind: "skill", subtitle: "Review authentication",
                                      insertText: "$auth-review")
  private let shortcut = ChatMentionItem(path: "review", name: "/shortcut:review", kind: "cmd", subtitle: "Review",
                                         insertText: "/shortcut:review", revision: "r1")
  private let command = ChatMentionItem(path: "compact", name: "compact", kind: "cmd", subtitle: "Compact", insertText: "/compact")
  private let session = ChatMentionItem(path: "s1", name: "Follow up", kind: "session", subtitle: "Lody iOS", insertText: "@session:s1")
  private var window: UIWindow!

  override func tearDown() async throws {
    window?.isHidden = true
    window = nil
  }

  private func composer() -> (ChatComposerInput, ChatMentionPanel) {
    window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let editor = ChatComposerInput.makeEditorView()
    editor.frame = CGRect(x: 0, y: 400, width: 390, height: 120)
    let input = editor.textView as! ChatComposerInput
    let panel = ChatMentionPanel(frame: CGRect(x: 0, y: 120, width: 390, height: 280))
    window.addSubview(editor)
    window.addSubview(panel)
    window.makeKeyAndVisible()
    XCTAssertTrue(input.becomeFirstResponder())
    return (input, panel)
  }

  func testCategoriesFollowTheAtPanelRoot() {
    XCTAssertEqual(ChatAttachmentMenu.references(in: nil), [])
    XCTAssertEqual(ChatAttachmentMenu.references(in: []), ["skill"])
    XCTAssertEqual(ChatAttachmentMenu.references(in: [session, command, role]), ["role", "skill", "session"])
    XCTAssertEqual(ChatAttachmentMenu.references(in: [shortcut, skill]), ["shortcut", "skill"])
  }

  func testCategoryPageListsOnlyItsKind() {
    let catalog = [role, skill, shortcut, command, session]
    XCTAssertEqual(ChatMentionPanel.rows(for: .category("shortcut"), catalog: catalog, query: "", scoped: nil), [shortcut])
    XCTAssertEqual(ChatMentionPanel.rows(for: .category("role"), catalog: catalog, query: "", scoped: nil), [role])
  }

  func testChipGoesInAtTheCaretAfterASpace() {
    let (input, panel) = composer()
    input.insertText("ask")
    panel.insertAtCaret(skill, in: input, items: [skill])
    XCTAssertEqual(input.markdown, "ask $auth-review ")
    XCTAssertEqual(input.selectedRange, NSRange(location: (input.text! as NSString).length, length: 0))
  }

  func testRoleChipReadsAsItsLabelAndSendsItsToken() {
    let (input, panel) = composer()
    input.insertText("please ")
    panel.insertAtCaret(role, in: input, items: [role])
    XCTAssertEqual(input.markdown, "please @role:role-reviewer ")
    XCTAssertFalse(input.text!.contains("@role:"))
  }

  func testShortcutWithoutItsBodyGoesInAsItsChip() async {
    let (input, panel) = composer()
    // The body is not read ahead (the overlay has no warm-up): the chip goes in, and a failed read keeps it.
    panel.loadShortcut = { _ in throw CancellationError() }
    input.insertText("then")
    panel.insertAtCaret(shortcut, in: input, items: [shortcut])
    XCTAssertEqual(input.text, "then Review ")
    XCTAssertEqual(input.markdown, "then /shortcut:review ")
    for _ in 0..<20 { await Task.yield() }
    XCTAssertEqual(input.markdown, "then /shortcut:review ")
  }
}
