import XCTest
@testable import LodyKit

// These are the same inputs used by the JS differential tests and the app build.
private let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
  .appendingPathComponent("../../../../apps/ios").standardized

final class UnifiedPatchTests: XCTestCase {
  func testByteParityWithJSDiff() throws {
    struct Input: Decodable { let name, path, old, new: String }
    let fixtures = ios.appendingPathComponent("tests/fixtures")
    let cases = try JSONDecoder().decode([Input].self, from: Data(contentsOf: fixtures.appendingPathComponent("unified-patch.json")))
    let golden = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: fixtures.appendingPathComponent("unified-patch.golden.json")))
    XCTAssertFalse(cases.isEmpty)
    XCTAssertEqual(Set(cases.map(\.name)), Set(golden.keys))
    for item in cases {
      let actual = UnifiedPatch.make(path: item.path, old: item.old, new: item.new)
      XCTAssertEqual(Data(actual.utf8), Data(try XCTUnwrap(golden[item.name]).utf8), item.name)
    }
  }
}

final class InlineDiffTests: XCTestCase {
  func testRepeatedContextAndUnbalancedReplacement() {
    let rows = InlineDiffModel.rows(old: "x\nx\ny\n", new: "x\ncafé\nz\ny\n")
    XCTAssertEqual(rows.map(\.kind), [.context, .delete, .insert, .insert, .context])
    XCTAssertEqual(DiffDocumentModel.pairs(rows[...]).map { [$0.0?.text, $0.1?.text] },
                   [["x", "x"], ["x", "café"], [nil, "z"], ["y", "y"]])
  }

  func testDistantChangesCollapseOnlyTheInterveningContext() throws {
    let source = (1...20).map { "line-\($0)" }
    var changed = source
    changed[1] = "first"
    changed[17] = "last"
    let old = source.joined(separator: "\n"), new = changed.joined(separator: "\n")
    XCTAssertEqual(InlineDiffModel.build(old: old, new: new).hunks.count, 2)
    let rows = InlineDiffModel.rows(old: old, new: new)
    let hidden = DiffDocumentModel.hidden(rows)
    XCTAssertEqual(hidden.count, 1)
    let gap = try XCTUnwrap(hidden.first)
    XCTAssertEqual(rows[gap].map(\.text), Array(source[5...13]))
    XCTAssertTrue(DiffDocumentModel.items(rows, hidden: hidden, style: .unified).contains(.gap(gap)))
  }
}

final class MarkdownRepairTests: XCTestCase {
  func testPartialSyntaxAndLiteralBoundaries() throws {
    let script = try String(contentsOf: ios.appendingPathComponent(".generated/Resources/MarkdownRepair.js"), encoding: .utf8)
    let repair = ChatMarkdownRepair(script: script)
    for (input, output) in [
      ("Stable.\n\nRead **中文 👩🏽‍💻", "Stable.\n\nRead **中文 👩🏽‍💻**"),
      ("Visit [Apple](https://exam", "Visit Apple"),
      ("Read `code", "Read `code`"), ("Read ~~old", "Read ~~old~~"),
    ] {
      XCTAssertEqual(repair.repair(input), output)
    }
    for literal in ["`**literal**`", "```swift\nlet value = \"**literal\"", #"Literal \*asterisk and file_name"#,
                    "Price $20 and $30", "[Apple](https://example.com)", "'); throw Error('not executable'); //"] {
      XCTAssertEqual(repair.repair(literal), literal)
    }
  }

  func testMissingThrowingAndInvalidRepairPreserveSource() {
    for script in ["", "globalThis.repairMarkdown = () => { throw Error() }", "globalThis.repairMarkdown = () => 42"] {
      XCTAssertEqual(ChatMarkdownRepair(script: script).repair("**partial"), "**partial")
    }
  }
}

final class ChatStreamTests: XCTestCase {
  func testCompletionWaitsForFinalCommitAndRenderer() throws {
    let json = #"[{"id":"reply","role":"assistant","status":"running","finished":false,"items":[{"itemId":"a","type":"text","text":"start"}]}]"#
    var entries = try JSONDecoder().decode([ChatEntry].self, from: Data(json.utf8))
    var stream = ChatStream()
    stream.receive(entries, animate: true, at: 0)
    entries[0].items[0].text = "start" + String(repeating: "新", count: 48)
    stream.receive(entries, animate: true, at: 0.1)
    stream.advance(at: 0.148)
    let shown = try XCTUnwrap(stream.presentation.first?.items.first?.text)
    XCTAssertTrue((6..<53).contains(shown.count))
    entries[0].finished = true
    stream.receive(entries, animate: true, at: 0.2)
    stream.advance(at: 0.56)
    XCTAssertFalse(stream.presentation[0].finished)
    stream.advance(at: 0.6, animatingEntries: ["reply"])
    XCTAssertTrue(stream.hasPending)
    XCTAssertFalse(stream.presentation[0].finished)
    stream.advance(at: 0.9)
    XCTAssertFalse(stream.hasPending)
    XCTAssertTrue(stream.presentation[0].finished)
    XCTAssertEqual(stream.presentation[0].items[0].text, entries[0].items[0].text)
  }

  func testDeferredMarkdownKeepsActionsCurrent() {
    let frozen = ChatRow(id: "answer", entryID: "r", kind: "text", text: "prefix", streaming: true)
    let latest = ChatRow(id: "answer", entryID: "r", kind: "text", text: "prefix and tail")
    let action = ChatRow(id: "permission", entryID: "r", kind: "tool_call", text: "Approve", actionable: true)
    let projected = ChatStream.deferringMarkdown([latest, action], previous: [frozen])
    XCTAssertEqual(projected, [frozen, action])
    XCTAssertEqual(ChatStream.deferringMarkdown([latest], previous: projected), [frozen])
  }
}
