import CoreGraphics
import Foundation

/// The sign-in jellyfish's entrance. Detection frames sweep from the crown to the tentacles and
/// uncover the cells they close around; everything holds for a tick and cuts, nothing eases.
/// All positions are in character cells.
struct LoginJellyfishBuild {
  struct Frame {
    var x: Int, y: Int
    let width: Int, height: Int
    let end: Double
    /// 0 plain, 1 solid blue, 2 scrambled, 3 double-size characters.
    let treatment: Float
    /// Dotted back to the frame before it.
    let linked: Bool
    var agent: Agent?
  }

  /// A named frame that stays on one point of the body.
  struct Agent {
    let name: String
    let x: Double, y: Double
    let size: Int
    let start: Double, end: Double
  }

  /// The frames are gone by 0.8 s; the last faint dots behind the body arrive by 1 s.
  static let duration = 1.0
  static let tick = 1.0 / 30
  /// Frames have reached the tips by now; the few cells they missed fill in.
  private static let sweep = 0.67
  private static let hidden: Float = 1e5
  /// Each burst of slicing is weaker than the first, so the body settles.
  private static let bursts: [(time: Range<Double>, force: Double)] = [
    (0.08 ..< 0.19, 0.6), (0.25 ..< 0.35, 0.54), (0.42 ..< 0.54, 0.6), (0.62 ..< 0.68, 0.42), (0.78 ..< 0.81, 0.24),
  ]

  private let columns: Int, rows: Int
  private(set) var frames: [Frame] = []
  /// Per cell, as `jellyfishGlyphs` reads them.
  private(set) var marks: [SIMD4<Float>]
  /// Sideways shift of each row, in cells.
  private var shift: [Int]
  private(set) var time = 0.0
  private var lastTick = -1
  private var uncovered: [Float]
  private var waiting = [
    Agent(name: "Codex", x: -0.15, y: 0.62, size: 8, start: 0.04, end: 0.72),
    Agent(name: "Claude Code", x: 0.05, y: -0.45, size: 7, start: 0.18, end: 0.75),
    Agent(name: "Grok", x: 0.2, y: -1.95, size: 6, start: 0.34, end: 0.79),
  ]
  /// Seeded, so every sign-in page builds the same way.
  private var seed: UInt64 = 0x9E37_79B9_7F4A_7C15

  init(columns: Int, rows: Int) {
    self.columns = columns
    self.rows = rows
    uncovered = Array(repeating: Self.hidden, count: columns * rows)
    marks = Array(repeating: SIMD4(Self.hidden, 0, 0, 0), count: columns * rows)
    shift = Array(repeating: 0, count: rows)
  }

  static func force(at time: Double) -> Double {
    bursts.first { $0.time.contains(time) }?.force ?? 0
  }

  func needsAdvance(at time: Double) -> Bool { Int(time / Self.tick) != lastTick }

  /// `field` is `jellyfishField`'s output for the pose at `pose`.
  mutating func advance(to now: Double, pose: Double, field: UnsafeBufferPointer<SIMD4<Float>>) {
    lastTick = Int(now / Self.tick)
    time = now
    frames.removeAll { $0.end <= now }
    if lastTick.isMultiple(of: 2) { slice(Self.force(at: now)) }

    let body = field.indices.filter { field[$0].z > 0.5 }
    var missing = body.filter { uncovered[$0] == Self.hidden }
    if now < Self.sweep {
      let front = -0.9 + 3.7 * now / (Self.sweep * 0.88)
      for _ in 0 ..< (lastTick < 2 ? 1 : 2 + lastTick % 2) {
        guard let frame = detect(in: missing.isEmpty || roll() > 0.92 ? body : missing, front: front, field: field) else { continue }
        frames.append(frame)
        uncover(frame)
      }
    }
    while let agent = waiting.first, agent.start <= now {
      frames.append(Frame(x: 0, y: 0, width: agent.size, height: agent.size, end: agent.end, treatment: 0, linked: true, agent: agent))
      waiting.removeFirst()
    }
    for index in frames.indices {
      guard let agent = frames[index].agent else { continue }
      let point = place(agent, pose: pose)
      frames[index].x = Int(point.x) - agent.size / 2
      frames[index].y = Int(point.y) - agent.size / 2
      uncover(frames[index])
    }
    if now >= Self.sweep {
      missing.removeAll { uncovered[$0] != Self.hidden }
      for cell in missing { uncovered[cell] = Float(now + roll() * 0.05) }
    }
    mark()
  }

  func shift(of frame: Frame) -> Int { shift[min(rows - 1, max(0, frame.y + frame.height / 2))] }

  /// Cuts the body into bands and pushes some of them sideways.
  private mutating func slice(_ force: Double) {
    shift = Array(repeating: 0, count: rows)
    var row = 0
    while row < rows {
      let end = min(rows, row + 3 + Int(roll() * 9))
      if roll() < 0.5 * force {
        let offset = Int((roll() - 0.5) * 26 * force)
        for index in row ..< end { shift[index] = offset }
      }
      row = end
    }
  }

  private mutating func detect(in cells: [Int], front: Double, field: UnsafeBufferPointer<SIMD4<Float>>) -> Frame? {
    guard !cells.isEmpty else { return nil }
    // Of a few candidates, take the one nearest the sweep's front.
    var pick = cells[0], best = Double.infinity
    for _ in 0 ..< 10 {
      let cell = cells[Int(roll() * Double(cells.count))]
      let ahead = Double(field[cell].w) - front
      let score = (ahead > 0 ? ahead * 2 : ahead * -0.45) + roll() * 0.35
      if score < best { best = score; pick = cell }
    }
    let width = [4, 5, 7, 8, 10][Int(roll() * 5)] + (front > 0.6 ? 2 : 0)
    let height = max(3, width - Int(roll() * 3))
    let left = max(0, pick % columns - width / 2), top = max(0, pick / columns - height / 2)
    // Close the frame around the body it found.
    var x = columns ..< columns, y = rows ..< rows
    for row in top ..< min(rows, top + height) {
      for column in left ..< min(columns, left + width) where field[row * columns + column].z > 0.5 {
        x = min(x.lowerBound, column) ..< (x.isEmpty ? column + 1 : max(x.upperBound, column + 1))
        y = min(y.lowerBound, row) ..< row + 1
      }
    }
    guard x.count > 1, y.count > 1 else { return nil }
    let treatment: Float
    switch roll() {
    case ..<0.22: treatment = 1
    case ..<0.34: treatment = 2
    case ..<0.39: treatment = 3
    default: treatment = 0
    }
    return Frame(x: x.lowerBound, y: y.lowerBound, width: x.count, height: y.count,
                 end: time + 0.06 + 0.07 * roll(), treatment: treatment, linked: roll() < 0.6)
  }

  private mutating func uncover(_ frame: Frame) {
    forEachCell(of: frame, shiftedBy: 0) { if uncovered[$0] == Self.hidden { uncovered[$0] = Float(time) } }
  }

  private mutating func mark() {
    for cell in marks.indices { marks[cell] = SIMD4(uncovered[cell], Float(shift[cell / columns]), 0, 0) }
    // A frame and what it holds move together.
    for frame in frames {
      let offset = shift(of: frame)
      forEachCell(of: frame, shiftedBy: offset) {
        marks[$0].y = Float(offset)
        if frame.treatment > 0 { marks[$0].z = frame.treatment }
      }
    }
  }

  private func forEachCell(of frame: Frame, shiftedBy offset: Int, _ body: (Int) -> Void) {
    for row in max(0, frame.y) ..< max(0, min(rows, frame.y + frame.height)) {
      let left = max(0, frame.x + offset)
      for column in left ..< max(left, min(columns, frame.x + offset + frame.width)) { body(row * columns + column) }
    }
  }

  /// Where a point of the body is drawn: the shader's `swim` and tail bend, undone.
  private func place(_ agent: Agent, pose t: Double) -> CGPoint {
    func smooth(_ from: Double, _ to: Double, _ value: Double) -> Double {
      let k = min(1, max(0, (value - from) / (to - from)))
      return k * k * (3 - 2 * k)
    }
    let phase = ((t - 0.35) / 2.6).truncatingRemainder(dividingBy: 1)
    let tail = max(0, -agent.y)
    let x = agent.x + (0.07 + 0.03 * sin(t * 1.2 - tail)) * tail * tail
    let y = agent.y + 0.16 * smooth(0, 0.3, phase) * (1 - smooth(0.3, 1, phase))
    let angle = 0.72 + 0.05 * sin(t * 0.6)
    let scale = 1.7 / 7.4 / 1.24 * Double(rows)
    return CGPoint(x: Double(columns) / 2 + (cos(angle) * x - sin(angle) * y - 0.6) * scale,
                   y: Double(rows) / 2 - (sin(angle) * x + cos(angle) * y - 0.2 + 0.95) * scale)
  }

  private mutating func roll() -> Double {
    seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
    return Double(seed >> 33) / Double(1 << 31)
  }
}
