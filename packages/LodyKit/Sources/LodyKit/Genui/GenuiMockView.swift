import LodyDesignSystem
import UIKit

// `Mock`: a greyscale wireframe computed from a nested `Mock:Col` / `Mock:Row` /
// `Mock:Box` / `Mock:Cell` / `Mock:Lines` tree. The model declares containment and
// proportions; this renderer runs the same flex-measure/layout pass as the web
// catalog and draws the resulting rectangles and labels with Core Graphics.

@MainActor
final class GenuiMockView: GenuiBaseView {
  private enum Direction {
    case col, row, cell, box, lines
  }

  private struct Node {
    let direction: Direction
    let props: [String: GenuiValue]
    let children: [Node]
  }

  private struct Rect {
    let x: CGFloat
    let y: CGFloat
    let width: CGFloat
    let height: CGFloat
    let tone: String
    let radius: CGFloat
  }

  private struct Label {
    let x: CGFloat
    let y: CGFloat
    let size: CGFloat
    let weight: CGFloat
    let text: String
    let clipIndex: Int
  }

  private var canvasWidth: CGFloat = 480
  private var canvasHeight: CGFloat = 132
  private var hasExplicitWidth = false
  private var hasExplicitHeight = false
  private var padding: CGFloat = 4
  private var rects: [Rect] = []
  private var labels: [Label] = []

  override var genuiKind: String { "Mock" }

  override init(frame: CGRect) {
    super.init(frame: frame)
    contentMode = .redraw
    lodyObserveTraitChanges([.userInterfaceStyle, .accessibilityContrast]) { (view: GenuiMockView, _) in
      view.setNeedsDisplay()
    }
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    let props = node.props
    let pad = CGFloat(max(0, GenuiStyle.finite(props.genuiNumber("pad", default: 4), default: 4)))
    let gap = CGFloat(max(0, GenuiStyle.finite(props.genuiNumber("gap", default: 2), default: 2)))
    padding = pad

    var roots = node.children.compactMap { GenuiMockView.node(from: $0) }
    if roots.count > 1 {
      roots = [
        Node(direction: .col, props: ["pad": .number(0), "gap": .number(Double(gap))], children: roots)
      ]
    }

    let explicitWidth = props.genuiNumber("w", default: 0)
    let explicitHeight = props.genuiNumber("h", default: 0)
    hasExplicitWidth = explicitWidth.isFinite && explicitWidth > 0
    hasExplicitHeight = explicitHeight.isFinite && explicitHeight > 0
    let W: CGFloat = hasExplicitWidth ? CGFloat(explicitWidth) : 480
    let H: CGFloat
    if hasExplicitHeight {
      H = CGFloat(explicitHeight)
    } else if let first = roots.first {
      H = ceil(pad * 2 + GenuiMockView.measureHeight(first))
    } else {
      H = 132
    }
    canvasWidth = min(max(W, 40), 1200)
    canvasHeight = min(max(H, 20), 2400)
    rects = []
    labels = []
    let autoHeight = !hasExplicitHeight
    for root in roots {
      GenuiMockView.layout(
        root,
        x: pad,
        y: pad,
        width: canvasWidth - pad * 2,
        height: canvasHeight - pad * 2,
        autoHeight: autoHeight,
        rects: &rects,
        labels: &labels
      )
    }
    setNeedsDisplay()
    setNeedsLayout()
  }

  // MARK: - Model

  private static func node(from rendered: GenuiRenderedNode) -> Node? {
    guard case .element(let tag, let props, let children) = rendered else { return nil }
    let direction: Direction
    switch tag {
    case "Mock:Row": direction = .row
    case "Mock:Box": direction = .box
    case "Mock:Cell": direction = .cell
    case "Mock:Lines": direction = .lines
    case "Mock:Col": direction = .col
    default: return nil
    }
    return Node(direction: direction, props: props, children: children.compactMap { node(from: $0) })
  }

  private static func number(_ props: [String: GenuiValue], _ key: String, _ fallback: Double = 0) -> Double {
    let value = props.genuiNumber(key, default: fallback)
    return value.isFinite ? value : fallback
  }

  private static func string(_ props: [String: GenuiValue], _ key: String, _ fallback: String = "") -> String {
    props.genuiOptionalString(key) ?? fallback
  }

  private static func measureHeight(_ node: Node) -> CGFloat {
    let p = node.props
    let explicit = number(p, "h", 0)
    if explicit > 0 { return CGFloat(explicit) }
    switch node.direction {
    case .box:
      if !string(p, "hint").isEmpty { return 62 }
      if !string(p, "sub").isEmpty { return 46 }
      return 30
    case .cell:
      return 28
    case .lines:
      let inset = CGFloat(number(p, "pad", 6))
      let bar = CGFloat(number(p, "size", 7))
      let count = max(1, CGFloat(number(p, "count", 3)))
      return inset * 2 + count * bar + max(0, count - 1) * 6
    case .row:
      let inset = CGFloat(number(p, "pad", 1))
      let tallest = node.children.map(measureHeight).max() ?? 0
      return inset * 2 + max(28, tallest)
    case .col:
      let inset = CGFloat(number(p, "pad", 1))
      guard !node.children.isEmpty else { return 28 }
      let childGap = CGFloat(number(p, "gap", 1))
      let heights = node.children.map(measureHeight)
      let usesFlex = node.children.contains { child in
        number(child.props, "h", 0) <= 0 && child.props["flex"] != nil
      }
      var content: CGFloat = 0
      if usesFlex {
        var fixedSum: CGFloat = 0
        var flexTotal: CGFloat = 0
        var unit: CGFloat = 0
        for (index, child) in node.children.enumerated() {
          let fixed = CGFloat(number(child.props, "h", 0))
          if fixed > 0 {
            fixedSum += fixed
          } else {
            let flex = max(0, CGFloat(number(child.props, "flex", 1)))
            flexTotal += flex
            if flex > 0 { unit = max(unit, heights[index] / flex) }
          }
        }
        content = fixedSum + unit * flexTotal
      } else {
        content = heights.reduce(0, +)
      }
      return inset * 2 + content + childGap * CGFloat(max(0, node.children.count - 1))
    }
  }

  private static func layout(
    _ node: Node,
    x: CGFloat,
    y: CGFloat,
    width: CGFloat,
    height: CGFloat,
    autoHeight: Bool,
    rects: inout [Rect],
    labels: inout [Label]
  ) {
    let p = node.props
    let childGap = CGFloat(number(p, "gap", 1))
    let inset = CGFloat(number(p, "pad", 1))

    switch node.direction {
    case .col, .row:
      let kids = node.children
      guard !kids.isEmpty else { return }
      let innerX = x + inset
      let innerY = y + inset
      let innerW = max(0, width - inset * 2)
      let innerH = max(0, height - inset * 2)
      let isColumn = node.direction == .col
      let inner = isColumn ? innerH : innerW
      let available = max(0, inner - childGap * CGFloat(max(0, kids.count - 1)))
      let mainKey = isColumn ? "h" : "w"
      let total = kids.reduce(CGFloat(0)) { $0 + max(0, CGFloat(number($1.props, mainKey, 0))) }
      let intrinsicWeights = autoHeight && isColumn
        && !kids.contains { number($0.props, "h", 0) <= 0 && $0.props["flex"] != nil }
      func weight(of child: Node) -> CGFloat {
        if number(child.props, mainKey, 0) > 0 { return 0 }
        if intrinsicWeights { return measureHeight(child) }
        return max(0, CGFloat(number(child.props, "flex", 1)))
      }
      let flexSum = kids.reduce(CGFloat(0)) { $0 + weight(of: $1) }
      let normalizeFixed = (kids.count > 1 && flexSum == 0 && total > 0) || total > available
      let free = max(0, available - total)
      var cursor = isColumn ? innerY : innerX
      for child in kids {
        let fixed = max(0, CGFloat(number(child.props, mainKey, 0)))
        let share: CGFloat
        if normalizeFixed {
          share = total > 0 ? available * (fixed / total) : 0
        } else if fixed > 0 {
          share = fixed
        } else {
          share = free * (weight(of: child) / max(1, flexSum))
        }
        if isColumn {
          layout(
            child,
            x: innerX,
            y: cursor,
            width: innerW,
            height: share,
            autoHeight: autoHeight,
            rects: &rects,
            labels: &labels
          )
          cursor += share + childGap
        } else {
          layout(
            child,
            x: cursor,
            y: innerY,
            width: share,
            height: innerH,
            autoHeight: autoHeight,
            rects: &rects,
            labels: &labels
          )
          cursor += share + childGap
        }
      }
    case .lines:
      let count = max(1, Int(number(p, "count", Double(floor((height + 6) / 16)))))
      let inset = CGFloat(number(p, "pad", 6))
      let bar = CGFloat(number(p, "size", 7))
      let gap = count > 1 ? min(10, (height - inset * 2 - bar) / CGFloat(count - 1) - bar) : 0
      var lineY = y + inset
      for index in 0..<count {
        let full = width - inset * 2
        let short = index == count - 1 && (p["lastShort"]?.asBool ?? true) != false
        rects.append(Rect(x: x + inset, y: lineY, width: max(8, full) * (short ? 0.62 : 1), height: bar,
          tone: "soft", radius: min(3, bar / 2)))
        lineY += bar + gap
      }
    case .cell:
      let clipIndex = rects.count
      rects.append(Rect(x: x, y: y, width: width, height: height, tone: string(p, "tone", "mid"),
        radius: min(4, min(width / 2, height / 2))))
      let text = string(p, "label")
      if !text.isEmpty {
        let size: CGFloat = height >= 26 ? 10 : 8
        labels.append(Label(
          x: x + width / 2,
          y: y + height / 2 + size * 0.35,
          size: size,
          weight: 500,
          text: text,
          clipIndex: clipIndex
        ))
      }
    case .box:
      let clipIndex = rects.count
      rects.append(Rect(x: x, y: y, width: width, height: height, tone: string(p, "tone", "mid"),
        radius: min(4, min(width / 2, height / 2))))
      let label = string(p, "label")
      let sub = string(p, "sub")
      let hint = string(p, "hint")
      guard !label.isEmpty || !sub.isEmpty || !hint.isEmpty else { return }
      let room = max(0, height - 6)
      let size: CGFloat
      if room >= 30 {
        size = 12
      } else if room >= 18 {
        size = 10
      } else {
        size = 8
      }
      var lines: [(text: String, size: CGFloat, weight: CGFloat, need: CGFloat)] = []
      if !label.isEmpty { lines.append((label, size, 600, size * 1.7)) }
      if !sub.isEmpty { lines.append((sub, 9, 400, 15)) }
      if !hint.isEmpty { lines.append((hint, 8, 400, 13)) }
      var used: CGFloat = 0
      var visible: [(text: String, size: CGFloat, weight: CGFloat)] = []
      for line in lines {
        used += line.need
        if used <= room { visible.append((line.text, line.size, line.weight)) }
      }
      let slots = visible.map { $0.size * 1.4 }
      let blockHeight = slots.reduce(0, +)
      var textY = y + height / 2 - blockHeight / 2
      for (index, line) in visible.enumerated() {
        labels.append(Label(
          x: x + width / 2,
          y: round((textY + slots[index] / 2 + line.size * 0.35) * 10) / 10,
          size: line.size,
          weight: line.weight,
          text: line.text,
          clipIndex: clipIndex
        ))
        textY += slots[index]
      }
    }
  }

  // MARK: - Drawing

  override func measure(_ width: CGFloat) -> CGFloat {
    guard canvasWidth > 0 else { return 0 }
    let targetWidth = hasExplicitWidth ? min(width, canvasWidth) : width
    return ceil(targetWidth * canvasHeight / canvasWidth)
  }

  override func naturalWidth() -> CGFloat { canvasWidth }
  override var canShrink: Bool { true }
  override var minimumWidth: CGFloat { hasExplicitWidth ? min(canvasWidth, 80) : 80 }

  override func layoutSubviews() {
    super.layoutSubviews()
    setNeedsDisplay()
  }

  private static let baseGray: UIColor = UIColor { traits in
    traits.userInterfaceStyle == .dark
      ? UIColor(white: 0.70, alpha: 1)
      : UIColor(red: 0.392, green: 0.455, blue: 0.545, alpha: 1)
  }

  override func draw(_ rect: CGRect) {
    guard let context = UIGraphicsGetCurrentContext(), bounds.width > 0, bounds.height > 0, canvasWidth > 0 else { return }
    let targetWidth = hasExplicitWidth ? min(bounds.width, canvasWidth) : bounds.width
    let scale = min(targetWidth / canvasWidth, bounds.height / canvasHeight)
    context.saveGState()
    context.scaleBy(x: scale, y: scale)
    let base = GenuiMockView.baseGray.resolvedColor(with: traitCollection)
    let labelInk = UIColor.label.resolvedColor(with: traitCollection)

    // Outer frame.
    let frame = CGRect(x: padding, y: padding, width: canvasWidth - padding * 2, height: canvasHeight - padding * 2)
    let framePath = UIBezierPath(roundedRect: frame, cornerRadius: 5)
    context.setStrokeColor(base.withAlphaComponent(0.5).cgColor)
    context.setLineWidth(1)
    context.addPath(framePath.cgPath)
    context.strokePath()

    for item in rects {
      let (opacity, dashed) = GenuiMockView.tone(item.tone)
      let box = UIBezierPath(
        roundedRect: CGRect(x: item.x, y: item.y, width: max(0, item.width), height: max(0, item.height)),
        cornerRadius: item.radius)
      context.setFillColor(base.withAlphaComponent(opacity).cgColor)
      context.addPath(box.cgPath)
      context.fillPath()
      if dashed {
        context.saveGState()
        context.setStrokeColor(base.withAlphaComponent(opacity).cgColor)
        context.setLineWidth(1)
        context.setLineDash(phase: 0, lengths: [4, 3])
        context.addPath(box.cgPath)
        context.strokePath()
        context.restoreGState()
      }
    }

    for item in labels {
      guard item.clipIndex >= 0, item.clipIndex < rects.count else { continue }
      let box = rects[item.clipIndex]
      guard box.width > 2, box.height > 2 else { continue }
      let weight: UIFont.Weight
      if item.weight >= 600 {
        weight = .semibold
      } else if item.weight >= 500 {
        weight = .medium
      } else {
        weight = .regular
      }
      let font = UIFont.systemFont(ofSize: item.size, weight: weight)
      let text = NSAttributedString(string: item.text, attributes: [.font: font, .foregroundColor: labelInk])
      let size = text.size()
      let origin = CGPoint(x: item.x - size.width / 2, y: item.y - font.ascender)
      let clipRect = CGRect(
        x: box.x + min(2, box.width / 4),
        y: box.y,
        width: max(0, box.width - min(4, box.width / 2)),
        height: max(0, box.height)
      )
      context.saveGState()
      context.clip(to: clipRect)
      text.draw(at: origin)
      context.restoreGState()
    }
    context.restoreGState()
  }

  private static func tone(_ name: String) -> (opacity: CGFloat, dashed: Bool) {
    switch name {
    case "deep": return (0.5, false)
    case "mid": return (0.3, false)
    case "band": return (0.16, false)
    case "soft": return (0.09, false)
    case "faint": return (0.05, true)
    default: return (0.3, false)
    }
  }
}
