@testable import LodyKit
import XCTest

final class LoginJellyfishBuildTests: XCTestCase {
  func testUncoversTheWholeBodyAndLeavesNoFrames() {
    let columns = 80, rows = 76
    // A body in the middle of the grid, crown at the top.
    var field = [SIMD4<Float>](repeating: SIMD4(0, 0, 0, 0), count: columns * rows)
    for row in 10 ..< rows - 10 {
      for column in 15 ..< columns - 15 { field[row * columns + column] = SIMD4(0.5, 1, 1, -1 + 4 * Float(row) / Float(rows)) }
    }
    var build = LoginJellyfishBuild(columns: columns, rows: rows)
    var names = Set<String>()
    func advance(to time: Double) {
      field.withUnsafeBufferPointer { build.advance(to: time, pose: time + 3, field: $0) }
      names.formUnion(build.frames.compactMap(\.agent?.name))
    }
    for step in 0 ..< 48 where build.needsAdvance(at: Double(step) / 60) { advance(to: Double(step) / 60) }
    advance(to: 0.85)

    XCTAssertEqual(names, ["Codex", "Claude Code", "Grok"])
    XCTAssertTrue(build.frames.isEmpty)
    XCTAssertTrue(field.indices.allSatisfy { field[$0].z == 0 || build.marks[$0].x < 1 })
  }
}
