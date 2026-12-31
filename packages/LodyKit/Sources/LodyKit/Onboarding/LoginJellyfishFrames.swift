import UIKit

/// Draws the entrance's detection frames, their links and agent names on the jellyfish's own grid.
@MainActor
final class LoginJellyfishFrames: UIView {
  private var build: LoginJellyfishBuild?
  private var cell: CGFloat = 0

  override init(frame: CGRect) {
    super.init(frame: frame)
    isOpaque = false
    backgroundColor = .clear
    isUserInteractionEnabled = false
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func show(_ build: LoginJellyfishBuild, cell: CGFloat) {
    self.build = build
    self.cell = cell
    setNeedsDisplay()
  }

  override func draw(_ rect: CGRect) {
    guard let build, let context = UIGraphicsGetCurrentContext() else { return }
    drawLinks(build, in: context)
    for frame in build.frames where frame.agent == nil {
      let box = self.box(frame, in: build)
      stroke(box, width: 0.7, in: context) { context.addRect($0) }
    }
    // Names stay legible above the other frames.
    for frame in build.frames {
      guard let agent = frame.agent else { continue }
      // Cut out for one tick on the way in and out.
      let left = Int(((frame.end - build.time) / LoginJellyfishBuild.tick).rounded())
      let shown = Int((build.time - agent.start) / LoginJellyfishBuild.tick)
      if left == 2 || shown == 1 { continue }
      let box = self.box(frame, in: build)
      stroke(box, width: 1.4, in: context) { addCorners(of: $0, to: context) }
      draw(agent.name, above: box, in: context)
    }
  }

  private func box(_ frame: LoginJellyfishBuild.Frame, in build: LoginJellyfishBuild) -> CGRect {
    CGRect(x: CGFloat(frame.x + build.shift(of: frame)) * cell, y: CGFloat(frame.y) * cell,
           width: CGFloat(frame.width) * cell, height: CGFloat(frame.height) * cell)
  }

  /// A page-coloured edge under the ink keeps the line readable over the dark crown.
  private func stroke(_ box: CGRect, width: CGFloat, in context: CGContext, path: (CGRect) -> Void) {
    for (color, width) in [(LoginPalette.page, width + 1.6), (LoginPalette.label, width)] {
      context.setStrokeColor(color.resolvedColor(with: traitCollection).cgColor)
      context.setLineWidth(width)
      path(box)
      context.strokePath()
    }
  }

  private func addCorners(of box: CGRect, to context: CGContext) {
    let arm = cell * 2
    for (x, y, across, down) in [(box.minX, box.minY, arm, arm), (box.maxX, box.minY, -arm, arm),
                                 (box.maxX, box.maxY, -arm, -arm), (box.minX, box.maxY, arm, -arm)] {
      context.move(to: CGPoint(x: x + across, y: y))
      context.addLine(to: CGPoint(x: x, y: y))
      context.addLine(to: CGPoint(x: x, y: y + down))
    }
  }

  private func drawLinks(_ build: LoginJellyfishBuild, in context: CGContext) {
    context.setFillColor(LoginPalette.label.resolvedColor(with: traitCollection).withAlphaComponent(0.7).cgColor)
    for (from, to) in zip(build.frames, build.frames.dropFirst()) where to.linked {
      let x = from.x + from.width / 2, y = from.y + from.height / 2
      let across = to.x + to.width / 2 - x, down = to.y + to.height / 2 - y
      let steps = max(abs(across), abs(down))
      guard steps > 1, steps < 34 else { continue }
      for step in 0 ... steps {
        let dot = CGPoint(x: (CGFloat(x + across * step / steps) + 0.5) * cell, y: (CGFloat(y + down * step / steps) + 0.5) * cell)
        context.fill(CGRect(x: dot.x - 0.7, y: dot.y - 0.7, width: 1.4, height: 1.4))
      }
    }
  }

  /// Set like the body's dense cells: page on ink, one character per cell.
  private func draw(_ name: String, above box: CGRect, in context: CGContext) {
    let origin = CGPoint(x: box.minX, y: box.minY - cell * 3)
    context.setFillColor(LoginPalette.label.resolvedColor(with: traitCollection).cgColor)
    context.fill(CGRect(x: origin.x, y: origin.y, width: CGFloat(name.count + 1) * cell, height: cell * 2))
    let font = UIFont.monospacedSystemFont(ofSize: cell * 1.66, weight: .semibold)
    for (index, character) in name.enumerated() {
      NSAttributedString(string: String(character), attributes: [.font: font, .foregroundColor: LoginPalette.page])
        .draw(at: CGPoint(x: origin.x + (CGFloat(index) + 0.5) * cell, y: origin.y + (cell * 2 - font.lineHeight) / 2))
    }
  }
}
