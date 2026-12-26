import CoreGraphics
import UIKit

// The SVG family: a fixed element set behind a paint/geometry attribute whitelist
// (`GenuiCatalog.svgAllowedAttributes`). An unlisted attribute is never read, so
// `href`, `style`, event handlers, embedded HTML (`foreignObject`) and animation
// elements have no path into the renderer. Shapes and paths draw with Core Graphics
// in the element's viewBox coordinates.

@MainActor
final class GenuiSVGView: GenuiBaseView {
  private struct Paint {
    var fill: PaintColor = .current
    var fillOpacity: CGFloat = 1
    var stroke: PaintColor? = nil
    var strokeWidth: CGFloat = 1
    var strokeOpacity: CGFloat = 1
    var dash: [CGFloat]? = nil
    var dashOffset: CGFloat = 0
    var lineCap: CGLineCap = .butt
    var lineJoin: CGLineJoin = .miter
    var opacity: CGFloat = 1
  }

  private enum PaintColor {
    case current
    case none
    case color(UIColor)
    case ref(String)
  }

  private struct GradientStop {
    let offset: CGFloat
    let color: UIColor
  }

  private enum GradientDef {
    case linear(x1: CGFloat, y1: CGFloat, x2: CGFloat, y2: CGFloat, stops: [GradientStop], userSpace: Bool)
    case radial(cx: CGFloat, cy: CGFloat, r: CGFloat, stops: [GradientStop], userSpace: Bool)
  }

  private var gradients: [String: GradientDef] = [:]

  private var viewBox = CGRect(x: 0, y: 0, width: 300, height: 150)
  private var explicitWidth: CGFloat?
  private var explicitHeight: CGFloat?
  private var rootNode: GenuiRenderedNode?

  override var genuiKind: String { "svg" }

  override init(frame: CGRect) {
    super.init(frame: frame)
    contentMode = .redraw
    clipsToBounds = true
    lodyObserveTraitChanges([.userInterfaceStyle, .accessibilityContrast]) { (view: GenuiSVGView, _) in
      view.setNeedsDisplay()
    }
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    rootNode = node
    let props = node.props
    explicitWidth = GenuiSVGView.explicitPixelLength(props, "width")
    explicitHeight = GenuiSVGView.explicitPixelLength(props, "height")
    if let raw = GenuiSVGView.attribute(props, "viewBox") ?? GenuiSVGView.attribute(props, "view-box"),
      let box = GenuiSVGView.parseViewBox(raw),
      box.width > 0, box.height > 0
    {
      viewBox = box
    } else {
      let width = explicitWidth ?? 300
      let height = explicitHeight ?? 150
      viewBox = CGRect(x: 0, y: 0, width: max(1, width), height: max(1, height))
    }
    setNeedsDisplay()
    setNeedsLayout()
  }

  private static func explicitPixelLength(_ props: [String: GenuiValue], _ name: String) -> CGFloat? {
    guard let raw = attribute(props, name)?.trimmingCharacters(in: .whitespacesAndNewlines),
      !raw.isEmpty, !raw.hasSuffix("%"),
      let value = parseLeadingNumber(raw), value.isFinite, value > 0
    else { return nil }
    return CGFloat(min(value, 4096))
  }

  override func measure(_ width: CGFloat) -> CGFloat {
    guard viewBox.width > 0, viewBox.height > 0 else { return 0 }
    let targetWidth = explicitWidth.map { min(width, $0) } ?? width
    if let explicitWidth, let explicitHeight, explicitWidth > 0 {
      return ceil(targetWidth * explicitHeight / explicitWidth)
    }
    return ceil(targetWidth * viewBox.height / viewBox.width)
  }

  override func naturalWidth() -> CGFloat {
    explicitWidth ?? viewBox.width
  }

  override var canShrink: Bool { true }
  override var minimumWidth: CGFloat {
    if let explicitWidth { return min(explicitWidth, 80) }
    return min(viewBox.width, 80)
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    setNeedsDisplay()
  }

  // MARK: - Attribute parsing

  private static func attribute(_ props: [String: GenuiValue], _ name: String) -> String? {
    guard let value = props[name] else { return nil }
    switch value {
    case .string(let text): return text
    case .number(let number): return GenuiNumberFormat.string(number)
    case .boolean(let flag): return flag ? "true" : "false"
    default: return nil
    }
  }

  private static func number(_ props: [String: GenuiValue], _ name: String, default fallback: CGFloat = 0) -> CGFloat {
    guard let raw = attribute(props, name)?.trimmingCharacters(in: .whitespacesAndNewlines),
      let value = parseLeadingNumber(raw)
    else { return fallback }
    return CGFloat(value.isFinite ? value : Double(fallback))
  }

  private static func length(_ props: [String: GenuiValue], _ name: String, default fallback: CGFloat) -> CGFloat {
    number(props, name, default: fallback)
  }

  private static func parseLeadingNumber(_ raw: String) -> Double? {
    var digits = ""
    var seenDot = false
    var index = raw.startIndex
    while index < raw.endIndex {
      let character = raw[index]
      if character == "-" || character == "+" {
        if digits.isEmpty { digits.append(character); index = raw.index(after: index); continue }
        break
      }
      if character.isNumber {
        digits.append(character)
      } else if character == ".", !seenDot {
        seenDot = true
        digits.append(character)
      } else if character == "e" || character == "E" {
        digits.append(character)
        let next = raw.index(after: index)
        if next < raw.endIndex, raw[next] == "+" || raw[next] == "-" {
          digits.append(raw[next])
          index = next
        }
      } else {
        break
      }
      index = raw.index(after: index)
    }
    return Double(digits)
  }

  private static func parseViewBox(_ raw: String) -> CGRect? {
    let parts = raw.split(whereSeparator: { $0.isWhitespace || $0 == "," }).compactMap { Double($0) }
    guard parts.count == 4 else { return nil }
    return CGRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
  }

  private static func parseColor(_ raw: String) -> PaintColor {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.hasPrefix("url(#"), trimmed.hasSuffix(")") {
      let id = String(trimmed.dropFirst(5).dropLast())
      if !id.isEmpty { return .ref(id) }
    }
    let value = trimmed.lowercased()
    if value == "none" || value == "transparent" { return .none }
    if value == "currentcolor" || value.isEmpty { return .current }
    switch value {
    case "black": return .color(.black)
    case "white": return .color(.white)
    case "red": return .color(.systemRed)
    case "green": return .color(.systemGreen)
    case "blue": return .color(.systemBlue)
    case "orange": return .color(.systemOrange)
    case "yellow": return .color(.systemYellow)
    case "purple": return .color(.systemPurple)
    case "gray", "grey": return .color(.systemGray)
    default: break
    }
    if value.hasPrefix("#") {
      let hex = String(value.dropFirst())
      var number: UInt64 = 0
      guard Scanner(string: hex).scanHexInt64(&number) else { return .current }
      switch hex.count {
      case 3:
        let r = CGFloat((number >> 8) & 0xF) / 15
        let g = CGFloat((number >> 4) & 0xF) / 15
        let b = CGFloat(number & 0xF) / 15
        return .color(UIColor(red: r, green: g, blue: b, alpha: 1))
      case 6:
        return .color(UIColor(
          red: CGFloat((number >> 16) & 0xFF) / 255,
          green: CGFloat((number >> 8) & 0xFF) / 255,
          blue: CGFloat(number & 0xFF) / 255,
          alpha: 1))
      case 8:
        return .color(UIColor(
          red: CGFloat((number >> 24) & 0xFF) / 255,
          green: CGFloat((number >> 16) & 0xFF) / 255,
          blue: CGFloat((number >> 8) & 0xFF) / 255,
          alpha: CGFloat(number & 0xFF) / 255))
      default:
        return .current
      }
    }
    if value.hasPrefix("rgb") {
      let numbers = value
        .replacingOccurrences(of: "rgba(", with: "")
        .replacingOccurrences(of: "rgb(", with: "")
        .replacingOccurrences(of: ")", with: "")
        .replacingOccurrences(of: "/", with: " ")
        .split(whereSeparator: { $0 == "," || $0 == " " })
        .compactMap { parseLeadingNumber(String($0)) }
      if numbers.count >= 3 {
        return .color(UIColor(
          red: CGFloat(numbers[0]) / 255, green: CGFloat(numbers[1]) / 255, blue: CGFloat(numbers[2]) / 255,
          alpha: numbers.count > 3 ? CGFloat(numbers[3]) : 1))
      }
    }
    if value.hasPrefix("hsl") {
      let numbers = value
        .replacingOccurrences(of: "hsla(", with: "")
        .replacingOccurrences(of: "hsl(", with: "")
        .replacingOccurrences(of: ")", with: "")
        .replacingOccurrences(of: "/", with: " ")
        .split(whereSeparator: { $0 == "," || $0 == " " })
        .compactMap { parseLeadingNumber(String($0)) }
      if numbers.count >= 3 {
        let h = ((numbers[0].truncatingRemainder(dividingBy: 360)) + 360).truncatingRemainder(dividingBy: 360) / 360
        let s = max(0, min(1, numbers[1] / 100))
        let l = max(0, min(1, numbers[2] / 100))
        let a = numbers.count > 3 ? max(0, min(1, numbers[3])) : 1
        let c = (1 - abs(2 * l - 1)) * s
        let x = c * (1 - abs((h * 6).truncatingRemainder(dividingBy: 2) - 1))
        let m = l - c / 2
        let (r1, g1, b1): (Double, Double, Double)
        switch h * 6 {
        case 0..<1: (r1, g1, b1) = (c, x, 0)
        case 1..<2: (r1, g1, b1) = (x, c, 0)
        case 2..<3: (r1, g1, b1) = (0, c, x)
        case 3..<4: (r1, g1, b1) = (0, x, c)
        case 4..<5: (r1, g1, b1) = (x, 0, c)
        default: (r1, g1, b1) = (c, 0, x)
        }
        return .color(UIColor(red: CGFloat(r1 + m), green: CGFloat(g1 + m), blue: CGFloat(b1 + m), alpha: CGFloat(a)))
      }
    }
    return .current
  }

  private static func resolvePaint(_ props: [String: GenuiValue], inherited: Paint) -> Paint {
    var paint = inherited
    if let fill = attribute(props, "fill") { paint.fill = parseColor(fill) }
    if let stroke = attribute(props, "stroke") { paint.stroke = parseColor(stroke) }
    if props["fill-opacity"] != nil { paint.fillOpacity = clampOpacity(number(props, "fill-opacity", default: 1)) }
    if props["stroke-opacity"] != nil { paint.strokeOpacity = clampOpacity(number(props, "stroke-opacity", default: 1)) }
    if props["stroke-width"] != nil { paint.strokeWidth = max(0, number(props, "stroke-width", default: 1)) }
    if props["opacity"] != nil { paint.opacity = clampOpacity(number(props, "opacity", default: 1)) }
    if props["stroke-dashoffset"] != nil { paint.dashOffset = number(props, "stroke-dashoffset", default: 0) }
    if let dash = attribute(props, "stroke-dasharray") {
      let values = dash.split(whereSeparator: { $0 == "," || $0 == " " }).compactMap { parseLeadingNumber(String($0)) }
      paint.dash = values.isEmpty ? nil : values.map { CGFloat($0) }
    }
    if let cap = attribute(props, "stroke-linecap") {
      switch cap.lowercased() {
      case "round": paint.lineCap = .round
      case "square": paint.lineCap = .square
      default: paint.lineCap = .butt
      }
    }
    if let join = attribute(props, "stroke-linejoin") {
      switch join.lowercased() {
      case "round": paint.lineJoin = .round
      case "bevel": paint.lineJoin = .bevel
      default: paint.lineJoin = .miter
      }
    }
    return paint
  }

  private static func clampOpacity(_ value: CGFloat) -> CGFloat {
    max(0, min(1, value.isFinite ? value : 1))
  }

  // MARK: - Drawing

  override func draw(_ rect: CGRect) {
    guard let context = UIGraphicsGetCurrentContext(), let root = rootNode, bounds.width > 0, bounds.height > 0,
      viewBox.width > 0, viewBox.height > 0
    else { return }
    let targetWidth = explicitWidth.map { min(bounds.width, $0) } ?? bounds.width
    let scale = min(targetWidth / viewBox.width, bounds.height / viewBox.height)
    let offsetX: CGFloat
    if explicitWidth != nil {
      offsetX = 0
    } else {
      offsetX = (bounds.width - viewBox.width * scale) / 2
    }
    context.saveGState()
    context.translateBy(x: offsetX, y: 0)
    context.scaleBy(x: scale, y: scale)
    context.translateBy(x: -viewBox.minX, y: -viewBox.minY)
    var paint = Paint()
    gradients = GenuiSVGView.collectGradients(root)
    // The catalog root sets `fill="currentColor"` so a drawing follows label ink and dark mode.
    if case .element(_, let props, let children) = root {
      paint = GenuiSVGView.resolvePaint(props, inherited: paint)
      for child in children {
        drawNode(child, inherited: paint, context: context)
      }
    }
    context.restoreGState()
  }

  private static func parseFractionOrNumber(_ raw: String?, default fallback: CGFloat) -> CGFloat {
    guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
      return fallback
    }
    if trimmed.hasSuffix("%") {
      guard let n = parseLeadingNumber(String(trimmed.dropLast())), n.isFinite else { return fallback }
      return CGFloat(n / 100.0)
    }
    guard let n = parseLeadingNumber(trimmed), n.isFinite else { return fallback }
    return CGFloat(n)
  }

  private static func collectGradients(_ root: GenuiRenderedNode) -> [String: GradientDef] {
    var result: [String: GradientDef] = [:]
    func walk(_ node: GenuiRenderedNode) {
      guard case .element(let tag, let props, let children) = node else { return }
      if tag == "linearGradient" || tag == "radialGradient" {
        guard let id = attribute(props, "id")?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
          return
        }
        var stops: [GradientStop] = []
        for child in children {
          guard case .element("stop", let sp, _) = child else { continue }
          let offset = max(0, min(1, parseFractionOrNumber(attribute(sp, "offset"), default: 0)))
          let rawColor = attribute(sp, "stop-color") ?? "#000000"
          let stopOpacity = clampOpacity(number(sp, "stop-opacity", default: 1))
          let resolvedColor: UIColor
          switch parseColor(rawColor) {
          case .color(let c): resolvedColor = c.withAlphaComponent(stopOpacity)
          case .none: resolvedColor = .clear
          default: resolvedColor = UIColor.label.withAlphaComponent(stopOpacity)
          }
          stops.append(GradientStop(offset: offset, color: resolvedColor))
        }
        stops.sort { $0.offset < $1.offset }
        guard !stops.isEmpty else { return }
        let userSpace = attribute(props, "gradientUnits") == "userSpaceOnUse"
        if tag == "linearGradient" {
          result[id] = .linear(
            x1: parseFractionOrNumber(attribute(props, "x1"), default: 0),
            y1: parseFractionOrNumber(attribute(props, "y1"), default: 0),
            x2: parseFractionOrNumber(attribute(props, "x2"), default: 1),
            y2: parseFractionOrNumber(attribute(props, "y2"), default: 0),
            stops: stops,
            userSpace: userSpace
          )
        } else {
          result[id] = .radial(
            cx: parseFractionOrNumber(attribute(props, "cx"), default: 0.5),
            cy: parseFractionOrNumber(attribute(props, "cy"), default: 0.5),
            r: max(0.001, parseFractionOrNumber(attribute(props, "r"), default: 0.5)),
            stops: stops,
            userSpace: userSpace
          )
        }
      } else if tag == "defs" || tag == "svg" || tag == "g" {
        for child in children { walk(child) }
      }
    }
    walk(root)
    return result
  }

  private func drawNode(_ node: GenuiRenderedNode, inherited: Paint, context: CGContext) {
    guard case .element(let tag, let props, let children) = node else { return }
    if tag == "defs" || tag == "linearGradient" || tag == "radialGradient" || tag == "stop" || tag == "clipPath"
      || tag == "marker"
    {
      return
    }
    var paint = GenuiSVGView.resolvePaint(props, inherited: inherited)
    paint.opacity = inherited.opacity * GenuiSVGView.clampOpacity(props.genuiNumber("opacity", default: 1))

    var transform = CGAffineTransform.identity
    if let raw = GenuiSVGView.attribute(props, "transform"), let parsed = GenuiSVGView.parseTransform(raw) {
      transform = parsed
    }
    let hasTransform = !transform.isIdentity
    if hasTransform {
      context.saveGState()
      context.concatenate(transform)
    }
    defer {
      if hasTransform { context.restoreGState() }
    }

    switch tag {
    case "g":
      for child in children {
        drawNode(child, inherited: paint, context: context)
      }
    case "rect":
      let x = GenuiSVGView.number(props, "x")
      let y = GenuiSVGView.number(props, "y")
      let width = GenuiSVGView.number(props, "width")
      let height = GenuiSVGView.number(props, "height")
      let rx = min(GenuiSVGView.number(props, "rx"), width / 2)
      let ryValue = props["ry"] != nil ? min(GenuiSVGView.number(props, "ry"), height / 2) : rx
      guard width > 0, height > 0 else { return }
      let box = CGRect(x: x, y: y, width: width, height: height)
      let path: UIBezierPath
      if rx > 0 || ryValue > 0 {
        let radius = min(rx, ryValue, min(width, height) / 2)
        path = UIBezierPath(roundedRect: box, cornerRadius: radius)
      } else {
        path = UIBezierPath(rect: box)
      }
      paintPath(path, paint: paint, context: context)
    case "circle":
      let r = GenuiSVGView.number(props, "r")
      guard r > 0 else { return }
      let center = CGPoint(x: GenuiSVGView.number(props, "cx"), y: GenuiSVGView.number(props, "cy"))
      paintPath(UIBezierPath(ovalIn: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)),
        paint: paint, context: context)
    case "ellipse":
      let rx = GenuiSVGView.number(props, "rx")
      let ry = GenuiSVGView.number(props, "ry")
      guard rx > 0, ry > 0 else { return }
      let center = CGPoint(x: GenuiSVGView.number(props, "cx"), y: GenuiSVGView.number(props, "cy"))
      paintPath(UIBezierPath(ovalIn: CGRect(x: center.x - rx, y: center.y - ry, width: rx * 2, height: ry * 2)),
        paint: paint, context: context)
    case "line":
      let path = UIBezierPath()
      path.move(to: CGPoint(x: GenuiSVGView.number(props, "x1"), y: GenuiSVGView.number(props, "y1")))
      path.addLine(to: CGPoint(x: GenuiSVGView.number(props, "x2"), y: GenuiSVGView.number(props, "y2")))
      var strokePaint = paint
      strokePaint.fill = .none
      if strokePaint.stroke == nil { strokePaint.stroke = .current }
      paintPath(path, paint: strokePaint, context: context)
    case "polyline", "polygon":
      guard let points = GenuiSVGView.parsePoints(GenuiSVGView.attribute(props, "points") ?? ""), points.count >= 2 else {
        return
      }
      let path = UIBezierPath()
      path.move(to: points[0])
      for point in points.dropFirst() { path.addLine(to: point) }
      if tag == "polygon" {
        path.close()
      } else {
        var strokePaint = paint
        strokePaint.fill = .none
        if strokePaint.stroke == nil { strokePaint.stroke = .current }
        paintPath(path, paint: strokePaint, context: context)
        return
      }
      paintPath(path, paint: paint, context: context)
    case "path":
      guard let raw = GenuiSVGView.attribute(props, "d"), let path = GenuiSVGView.path(from: raw) else { return }
      paintPath(path, paint: paint, context: context)
    case "svg:text", "svg:tspan":
      drawText(children, props: props, paint: paint, context: context)
    default:
      break
    }
  }

  private func paintPath(_ path: UIBezierPath, paint: Paint, context: CGContext) {
    let fillOpacity = paint.opacity * paint.fillOpacity
    let strokeColor = paint.stroke.flatMap { resolve($0, opacity: paint.opacity * paint.strokeOpacity) }
    let fillColor = resolve(paint.fill, opacity: fillOpacity)
    let fillGradientId: String?
    if case .ref(let id) = paint.fill {
      fillGradientId = id
    } else {
      fillGradientId = nil
    }
    let hasGradientFill = fillGradientId.flatMap { gradients[$0] } != nil
    let fills = fillColor != nil || hasGradientFill
    let strokes = strokeColor != nil && paint.strokeWidth > 0
    guard fills || strokes else { return }
    context.saveGState()
    if let id = fillGradientId, let gradDef = gradients[id] {
      context.saveGState()
      context.addPath(path.cgPath)
      context.clip()
      drawGradient(gradDef, in: path.bounds, opacity: fillOpacity, context: context)
      context.restoreGState()
    } else if let fillColor {
      context.setFillColor(fillColor.cgColor)
      context.addPath(path.cgPath)
      context.fillPath()
    }
    if let strokeColor, strokes {
      context.setStrokeColor(strokeColor.cgColor)
      context.setLineWidth(paint.strokeWidth)
      context.setLineCap(paint.lineCap)
      context.setLineJoin(paint.lineJoin)
      context.setLineDash(phase: paint.dashOffset, lengths: paint.dash ?? [])
      context.setMiterLimit(4)
      context.addPath(path.cgPath)
      context.strokePath()
    }
    context.restoreGState()
  }

  private func drawGradient(_ def: GradientDef, in bounds: CGRect, opacity: CGFloat, context: CGContext) {
    let stops: [GradientStop]
    switch def {
    case .linear(_, _, _, _, let s, _), .radial(_, _, _, let s, _):
      stops = s
    }
    let colors = stops.map { $0.color.withAlphaComponent($0.color.cgColor.alpha * opacity).cgColor } as CFArray
    let locations = stops.map { $0.offset }
    guard let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: locations) else {
      return
    }
    let w = max(1, bounds.width)
    let h = max(1, bounds.height)
    switch def {
    case .linear(let x1, let y1, let x2, let y2, _, let userSpace):
      let start = userSpace ? CGPoint(x: x1, y: y1) : CGPoint(x: bounds.minX + x1 * w, y: bounds.minY + y1 * h)
      let end = userSpace ? CGPoint(x: x2, y: y2) : CGPoint(x: bounds.minX + x2 * w, y: bounds.minY + y2 * h)
      context.drawLinearGradient(gradient, start: start, end: end, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    case .radial(let cx, let cy, let r, _, let userSpace):
      let center = userSpace ? CGPoint(x: cx, y: cy) : CGPoint(x: bounds.minX + cx * w, y: bounds.minY + cy * h)
      let radius = max(0.5, userSpace ? r : r * max(w, h))
      context.drawRadialGradient(
        gradient,
        startCenter: center,
        startRadius: 0,
        endCenter: center,
        endRadius: radius,
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
      )
    }
  }

  private func resolve(_ value: PaintColor, opacity: CGFloat) -> UIColor? {
    switch value {
    case .none, .ref: return nil
    case .current: return UIColor.label.resolvedColor(with: traitCollection).withAlphaComponent(opacity)
    case .color(let color): return color.resolvedColor(with: traitCollection).withAlphaComponent(opacity)
    }
  }

  private func drawText(
    _ children: [GenuiRenderedNode], props: [String: GenuiValue], paint: Paint, context: CGContext
  ) {
    let baseX = GenuiSVGView.number(props, "x") + GenuiSVGView.number(props, "dx")
    let baseY = GenuiSVGView.number(props, "y") + GenuiSVGView.number(props, "dy")
    let baseAnchor = (GenuiSVGView.attribute(props, "text-anchor") ?? "start").lowercased()
    let hasTspans = children.contains { child in
      if case .element(let tag, _, _) = child, tag == "svg:tspan" { return true }
      return false
    }
    guard hasTspans else {
      let text = children.map(\.plainText).joined()
      drawTextRun(text, x: baseX, y: baseY, anchor: baseAnchor, props: props, paint: paint, context: context)
      return
    }
    var cursorX = baseX
    var cursorY = baseY
    for child in children {
      switch child {
      case .element(let tag, let spanProps, let spanChildren) where tag == "svg:tspan":
        let text = spanChildren.map(\.plainText).joined()
        var merged = props
        for (k, v) in spanProps { merged[k] = v }
        let spanPaint = GenuiSVGView.resolvePaint(spanProps, inherited: paint)
        let x = spanProps["x"] != nil
          ? GenuiSVGView.number(spanProps, "x") + GenuiSVGView.number(spanProps, "dx")
          : cursorX + GenuiSVGView.number(spanProps, "dx")
        let y = spanProps["y"] != nil
          ? GenuiSVGView.number(spanProps, "y") + GenuiSVGView.number(spanProps, "dy")
          : cursorY + GenuiSVGView.number(spanProps, "dy")
        let anchor = (GenuiSVGView.attribute(spanProps, "text-anchor") ?? baseAnchor).lowercased()
        let advance = drawTextRun(text, x: x, y: y, anchor: anchor, props: merged, paint: spanPaint, context: context)
        cursorX = x + advance
        cursorY = y
      default:
        let text = child.plainText
        let advance = drawTextRun(text, x: cursorX, y: cursorY, anchor: baseAnchor, props: props, paint: paint, context: context)
        cursorX += advance
      }
    }
  }

  @discardableResult
  private func drawTextRun(
    _ text: String,
    x rawX: CGFloat,
    y: CGFloat,
    anchor: String,
    props: [String: GenuiValue],
    paint: Paint,
    context: CGContext
  ) -> CGFloat {
    guard !text.isEmpty else { return 0 }
    let fontSize = max(1, GenuiSVGView.number(props, "font-size", default: 16))
    let weightValue = GenuiSVGView.attribute(props, "font-weight") ?? "400"
    let weight: UIFont.Weight
    if weightValue == "bold" || (Int(weightValue) ?? 400) >= 600 {
      weight = .semibold
    } else if (Int(weightValue) ?? 400) >= 500 {
      weight = .medium
    } else {
      weight = .regular
    }
    let fontSizeNumber = CGFloat(max(1, min(200, fontSize)))
    let font = UIFont.systemFont(ofSize: fontSizeNumber, weight: weight)
    let color: UIColor
    switch paint.fill {
    case .none: color = UIColor.label.resolvedColor(with: traitCollection)
    default: color = resolve(paint.fill, opacity: paint.opacity * paint.fillOpacity) ?? .label
    }
    let attributed = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
    let size = attributed.size()
    var x = rawX
    switch anchor {
    case "middle": x -= size.width / 2
    case "end": x -= size.width
    default: break
    }
    UIGraphicsPushContext(context)
    attributed.draw(at: CGPoint(x: x, y: y - font.ascender))
    UIGraphicsPopContext()
    return size.width
  }

  // MARK: - Geometry parsing

  private static func parsePoints(_ raw: String) -> [CGPoint]? {
    let values = raw.split(whereSeparator: { $0.isWhitespace || $0 == "," }).compactMap { Double($0) }
    guard values.count >= 4 else { return nil }
    var points: [CGPoint] = []
    var index = 0
    while index + 1 < values.count {
      points.append(CGPoint(x: values[index], y: values[index + 1]))
      index += 2
    }
    return points
  }

  private static func parseTransform(_ raw: String) -> CGAffineTransform? {
    var result = CGAffineTransform.identity
    let characters = Array(raw)
    var index = 0
    func skipSeparators() {
      while index < characters.count, characters[index].isWhitespace || characters[index] == "," { index += 1 }
    }
    while true {
      skipSeparators()
      guard index < characters.count else { break }
      var name = ""
      while index < characters.count, characters[index].isLetter { name.append(characters[index]); index += 1 }
      guard !name.isEmpty else { return nil }
      skipSeparators()
      guard index < characters.count, characters[index] == "(" else { return nil }
      index += 1
      var body = ""
      while index < characters.count, characters[index] != ")" {
        body.append(characters[index])
        index += 1
      }
      guard index < characters.count else { return nil }
      index += 1
      let values = body.split(whereSeparator: { $0.isWhitespace || $0 == "," }).compactMap { Double($0) }
      let transform: CGAffineTransform
      switch name {
      case "translate":
        transform = CGAffineTransform(translationX: values.first ?? 0, y: values.count > 1 ? values[1] : 0)
      case "scale":
        let sx = values.first ?? 1
        let sy = values.count > 1 ? values[1] : sx
        transform = CGAffineTransform(scaleX: sx, y: sy)
      case "rotate":
        let angle = (values.first ?? 0) * .pi / 180
        if values.count >= 3 {
          let cx = values[1], cy = values[2]
          transform = CGAffineTransform(translationX: cx, y: cy)
            .rotated(by: angle)
            .translatedBy(x: -cx, y: -cy)
        } else {
          transform = CGAffineTransform(rotationAngle: angle)
        }
      case "matrix":
        guard values.count == 6 else { return nil }
        transform = CGAffineTransform(a: values[0], b: values[1], c: values[2], d: values[3], tx: values[4], ty: values[5])
      case "skewX":
        transform = CGAffineTransform(a: 1, b: 0, c: tan((values.first ?? 0) * .pi / 180), d: 1, tx: 0, ty: 0)
      default:
        transform = .identity
      }
      result = transform.concatenating(result)
    }
    return result
  }

  /// Parses an SVG path `d` attribute into a CGPath: M/L/H/V/C/S/Q/T/A/Z in both
  /// absolute and relative forms. Arcs convert to cubic segments per the SVG spec.
  private static func path(from raw: String) -> UIBezierPath? {
    let path = UIBezierPath()
    let characters = Array(raw)
    var index = 0
    var current = CGPoint.zero
    var subpathStart = CGPoint.zero
    var lastControl: CGPoint?
    var lastCommand: Character = " "

    func skipSeparators() {
      while index < characters.count,
        characters[index].isWhitespace || characters[index] == ","
      { index += 1 }
    }
    func readNumber() -> CGFloat? {
      skipSeparators()
      let start = index
      if index < characters.count, characters[index] == "+" || characters[index] == "-" { index += 1 }
      var seenDot = false
      while index < characters.count {
        let character = characters[index]
        if character.isNumber {
          index += 1
        } else if character == ".", !seenDot {
          seenDot = true
          index += 1
        } else if character == "e" || character == "E" {
          index += 1
          if index < characters.count, characters[index] == "+" || characters[index] == "-" { index += 1 }
        } else {
          break
        }
      }
      guard index > start, let value = Double(String(characters[start..<index])) else { return nil }
      return CGFloat(value)
    }
    func readFlag() -> Bool? {
      skipSeparators()
      guard index < characters.count else { return nil }
      let character = characters[index]
      guard character == "0" || character == "1" else { return nil }
      index += 1
      return character == "1"
    }

    while true {
      skipSeparators()
      guard index < characters.count else { break }
      let character = characters[index]
      let isCommand = character.isLetter
      let command: Character
      if isCommand {
        command = character
        index += 1
      } else {
        guard lastCommand != " " else { return nil }
        command = lastCommand
      }
      let relative = command.isLowercase
      let upper = Character(command.uppercased())
      switch upper {
      case "M":
        guard let x = readNumber(), let y = readNumber() else { return nil }
        let point = relative ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
        path.move(to: point)
        current = point
        subpathStart = point
        lastCommand = "L"
        lastControl = nil
      case "L":
        guard let x = readNumber(), let y = readNumber() else { return nil }
        let point = relative ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
        path.addLine(to: point)
        current = point
        lastCommand = command == "L" || command == "l" ? command : upper
        lastControl = nil
      case "H":
        guard let x = readNumber() else { return nil }
        let point = CGPoint(x: relative ? current.x + x : x, y: current.y)
        path.addLine(to: point)
        current = point
        lastControl = nil
      case "V":
        guard let y = readNumber() else { return nil }
        let point = CGPoint(x: current.x, y: relative ? current.y + y : y)
        path.addLine(to: point)
        current = point
        lastControl = nil
      case "C":
        guard let x1 = readNumber(), let y1 = readNumber(), let x2 = readNumber(), let y2 = readNumber(),
          let x = readNumber(), let y = readNumber()
        else { return nil }
        let base = relative ? current : .zero
        let c1 = CGPoint(x: base.x + x1, y: base.y + y1)
        let c2 = CGPoint(x: base.x + x2, y: base.y + y2)
        let end = CGPoint(x: base.x + x, y: base.y + y)
        path.addCurve(to: end, controlPoint1: c1, controlPoint2: c2)
        lastControl = c2
        current = end
      case "S":
        guard let x2 = readNumber(), let y2 = readNumber(), let x = readNumber(), let y = readNumber() else { return nil }
        let base = relative ? current : .zero
        let reflected = lastControl.map { CGPoint(x: 2 * current.x - $0.x, y: 2 * current.y - $0.y) } ?? current
        let c2 = CGPoint(x: base.x + x2, y: base.y + y2)
        let end = CGPoint(x: base.x + x, y: base.y + y)
        path.addCurve(to: end, controlPoint1: reflected, controlPoint2: c2)
        lastControl = c2
        current = end
      case "Q":
        guard let qx = readNumber(), let qy = readNumber(), let x = readNumber(), let y = readNumber() else { return nil }
        let base = relative ? current : .zero
        let control = CGPoint(x: base.x + qx, y: base.y + qy)
        let end = CGPoint(x: base.x + x, y: base.y + y)
        path.addQuadCurve(to: end, controlPoint: control)
        lastControl = control
        current = end
      case "T":
        guard let x = readNumber(), let y = readNumber() else { return nil }
        let base = relative ? current : .zero
        let reflected = lastControl.map { CGPoint(x: 2 * current.x - $0.x, y: 2 * current.y - $0.y) } ?? current
        let end = CGPoint(x: base.x + x, y: base.y + y)
        path.addQuadCurve(to: end, controlPoint: reflected)
        lastControl = reflected
        current = end
      case "A":
        guard let rx = readNumber(), let ry = readNumber(), let rotation = readNumber(),
          let largeArc = readFlag(), let sweep = readFlag(), let x = readNumber(), let y = readNumber()
        else { return nil }
        let end = relative ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
        appendArc(path, from: current, to: end, rx: rx, ry: ry, rotation: rotation, largeArc: largeArc, sweep: sweep)
        current = end
        lastControl = nil
      case "Z":
        path.close()
        current = subpathStart
        lastControl = nil
        lastCommand = " "
        continue
      default:
        return nil
      }
      // Subsequent coordinate pairs after M are implicit L commands.
      if upper == "M" {
        lastCommand = relative ? "l" : "L"
      } else if isCommand {
        lastCommand = command
      }
    }
    return path
  }

  /// Endpoint-to-center arc conversion (SVG 1.1 F.6.5) into cubic Bézier segments.
  private static func appendArc(
    _ path: UIBezierPath, from start: CGPoint, to end: CGPoint, rx rawRX: CGFloat, ry rawRY: CGFloat,
    rotation: CGFloat, largeArc: Bool, sweep: Bool
  ) {
    var rx = abs(rawRX)
    var ry = abs(rawRY)
    guard rx > 0, ry > 0, start != end else {
      path.addLine(to: end)
      return
    }
    let phi = rotation * .pi / 180
    let cosPhi = cos(phi)
    let sinPhi = sin(phi)
    let dx = (start.x - end.x) / 2
    let dy = (start.y - end.y) / 2
    let x1p = cosPhi * dx + sinPhi * dy
    let y1p = -sinPhi * dx + cosPhi * dy
    let lambda = (x1p * x1p) / (rx * rx) + (y1p * y1p) / (ry * ry)
    if lambda > 1 {
      let scale = lambda.squareRoot()
      rx *= scale
      ry *= scale
    }
    let numerator = rx * rx * ry * ry - rx * rx * y1p * y1p - ry * ry * x1p * x1p
    let denominator = rx * rx * y1p * y1p + ry * ry * x1p * x1p
    let coefficient = sqrt(max(0, numerator / max(denominator, 0.000_001))) * (largeArc == sweep ? -1 : 1)
    let cxp = coefficient * rx * y1p / ry
    let cyp = -coefficient * ry * x1p / rx
    let cx = cosPhi * cxp - sinPhi * cyp + (start.x + end.x) / 2
    let cy = sinPhi * cxp + cosPhi * cyp + (start.y + end.y) / 2
    func angle(_ ux: CGFloat, _ uy: CGFloat, _ vx: CGFloat, _ vy: CGFloat) -> CGFloat {
      let dot = ux * vx + uy * vy
      let length = sqrt((ux * ux + uy * uy) * (vx * vx + vy * vy))
      let value = max(-1, min(1, dot / max(length, 0.000_001)))
      let sign: CGFloat = (ux * vy - uy * vx) < 0 ? -1 : 1
      return sign * acos(value)
    }
    let startAngle = angle(1, 0, (x1p - cxp) / rx, (y1p - cyp) / ry)
    var delta = angle((x1p - cxp) / rx, (y1p - cyp) / ry, (-x1p - cxp) / rx, (-y1p - cyp) / ry)
    if !sweep, delta > 0 { delta -= 2 * .pi }
    if sweep, delta < 0 { delta += 2 * .pi }
    let segments = max(1, Int(ceil(abs(delta) / (.pi / 2))))
    let step = delta / CGFloat(segments)
    var theta = startAngle
    for _ in 0..<segments {
      let next = theta + step
      let alpha = sin(step) * (sqrt(4 + 3 * tan(step / 2) * tan(step / 2)) - 1) / 3
      func point(_ t: CGFloat) -> CGPoint {
        let x = rx * cos(t)
        let y = ry * sin(t)
        return CGPoint(x: cosPhi * x - sinPhi * y + cx, y: sinPhi * x + cosPhi * y + cy)
      }
      func derivative(_ t: CGFloat) -> CGPoint {
        let x = -rx * sin(t)
        let y = ry * cos(t)
        return CGPoint(x: cosPhi * x - sinPhi * y, y: sinPhi * x + cosPhi * y)
      }
      let p1 = point(theta)
      let p2 = point(next)
      let d1 = derivative(theta)
      let d2 = derivative(next)
      let control1 = CGPoint(x: p1.x + alpha * d1.x, y: p1.y + alpha * d1.y)
      let control2 = CGPoint(x: p2.x - alpha * d2.x, y: p2.y - alpha * d2.y)
      path.addCurve(to: p2, controlPoint1: control1, controlPoint2: control2)
      theta = next
    }
  }
}
