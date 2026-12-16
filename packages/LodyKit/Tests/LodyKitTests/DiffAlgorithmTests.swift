import XCTest
@testable import LodyKit

final class DiffAlgorithmTests: XCTestCase {
  func testRepeatedLinesKeepTheFirstMatchAndPairUnequalReplacementRuns() {
    let rows = InlineDiffModel.rows(old: "x\nx\ny\n", new: "x\nB\nC\ny\n")
    XCTAssertEqual(rows.map(\.kind), [.context, .delete, .insert, .insert, .context])
    let pairs = DiffDocumentModel.pairs(rows[...])
    XCTAssertEqual(pairs.map { $0.0?.text }, ["x", "x", nil, "y"])
    XCTAssertEqual(pairs.map { $0.1?.text }, ["x", "B", "C", "y"])
  }

  func testDistantEditsCollapseExactlyTheUnchangedMiddle() throws {
    let lines = (1...20).map { "line-\($0)" }
    var edited = lines
    edited[1] = "second"
    edited[17] = "eighteenth"
    let old = lines.joined(separator: "\n")
    let new = edited.joined(separator: "\n")
    XCTAssertEqual(InlineDiffModel.build(old: old, new: new).hunks.count, 2)
    let rows = InlineDiffModel.rows(old: old, new: new)
    let hidden = DiffDocumentModel.hidden(rows)
    XCTAssertEqual(hidden.count, 1)
    let gap = try XCTUnwrap(hidden.first)
    XCTAssertEqual(rows[gap].map(\.text), Array(lines[5..<14]))
    XCTAssertTrue(DiffDocumentModel.items(rows, hidden: hidden, style: .unified).contains(.gap(gap)))
    XCTAssertEqual(DiffDocumentModel.items(rows, hidden: [], style: .unified).count, rows.count)
  }

  func testNormalizedRangesUseUTF16Offsets() {
    let source = DiffDocumentModel.normalized("🦀\r\nb\rlast")
    XCTAssertEqual(DiffDocumentModel.lineRanges(source), [
      NSRange(location: 0, length: 2), NSRange(location: 3, length: 1), NSRange(location: 5, length: 4),
    ])
  }

  func testUnifiedPatchMatchesJSDiffByteForByte() throws {
    struct Input: Decodable { let name, path, old, new: String }
    func fixture(_ name: String) throws -> Data {
      let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"))
      return try Data(contentsOf: url)
    }
    let inputs = try JSONDecoder().decode([Input].self, from: fixture("unified-patch"))
    let golden = try JSONDecoder().decode([String: String].self, from: fixture("unified-patch.golden"))
    XCTAssertFalse(inputs.isEmpty)
    XCTAssertEqual(Set(inputs.map(\.name)), Set(golden.keys))
    for item in inputs {
      let patch = UnifiedPatch.make(path: item.path, old: item.old, new: item.new)
      let expected = try XCTUnwrap(golden[item.name])
      XCTAssertEqual(Data(patch.utf8), Data(expected.utf8), item.name)
    }
  }
}
