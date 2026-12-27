import Foundation

// The GenUI component catalog: every tag an agent may emit maps to a host renderer.
// Anything not registered here does not exist for the model — the catalog is the
// contract. Mirrors `GENUI_CATALOG` in Lody's `packages/components/.../genui-catalog.tsx`.

enum GenuiCatalog {
  /// UI and layout components (PascalCase).
  static let components: Set<String> = [
    "Card", "Grid", "Box", "Row", "Column", "Divider", "Spacer",
    "Text", "Span", "List", "List:Item", "Code", "CodeBlock", "Diff", "Link", "Heading",
    "Badge", "Progress", "Alert", "Tabs", "Tabs:Panel", "Accordion", "Accordion:Item",
    "Table", "Table:Row", "Table:Cell",
    "Stat", "Chart", "BarChart", "Timeline",
    "Flow", "Flow:Node", "Flow:Arrow", "Flow:Split",
    "Icon", "Button", "Input", "NumberField", "Textarea",
    "Checkbox", "Switch", "Select", "SegmentedControl", "RadioGroup", "Radio", "Slider",
  ]

  /// Leaf, presentational tags allowed inline in ordinary Markdown.
  static let inlineTags: Set<String> = ["Icon", "Badge"]

  /// Spatial wireframe DSL: `Mock` plus its `Mock:*` layout children.
  static let mockRoot = "Mock"
  static let mockChildren: Set<String> = ["Mock:Col", "Mock:Row", "Mock:Box", "Mock:Cell", "Mock:Lines"]

  /// Confined vector primitives (lowercase SVG + `svg:text` / `svg:tspan`).
  static let svgRoot = "svg"
  static let svgChildren: Set<String> = [
    "defs", "linearGradient", "radialGradient", "stop", "clipPath", "marker",
    "g", "rect", "circle", "ellipse", "line", "polyline", "polygon", "path", "svg:text", "svg:tspan",
  ]

  static func isKnown(_ tag: String) -> Bool {
    tag == "#fragment" || components.contains(tag) || tag == mockRoot || mockChildren.contains(tag)
      || tag == svgRoot || svgChildren.contains(tag)
  }

  // MARK: - SVG attribute whitelist

  /// Paint and geometry attributes only: an unlisted attribute is dropped, never
  /// forwarded, so `href`, `style`, event handlers and embedded HTML have no path
  /// into the renderer.
  static let svgPaint: Set<String> = [
    "color", "fill", "fill-opacity", "fill-rule", "stroke", "stroke-width", "stroke-opacity",
    "stroke-dasharray", "stroke-dashoffset", "stroke-linecap", "stroke-linejoin", "stroke-miterlimit",
    "opacity", "transform", "vector-effect", "clip-path", "marker-start", "marker-mid", "marker-end",
    "cursor", "pointer-events",
  ]

  static let svgText: Set<String> = svgPaint.union([
    "x", "y", "dx", "dy", "rotate", "text-anchor", "dominant-baseline", "font-size", "font-weight", "font-style",
    "font-family", "letter-spacing",
  ])

  static let svgRootAttributes: Set<String> = svgPaint.union([
    "viewBox", "view-box", "preserveAspectRatio", "preserve-aspect-ratio", "width", "height",
    "role", "aria-label", "aria-hidden",
  ])

  static let svgLinearGradient: Set<String> = [
    "id", "x1", "y1", "x2", "y2", "gradientUnits", "gradientTransform", "spreadMethod",
  ]
  static let svgRadialGradient: Set<String> = [
    "id", "cx", "cy", "r", "fx", "fy", "gradientUnits", "gradientTransform", "spreadMethod",
  ]
  static let svgStop: Set<String> = ["offset", "stop-color", "stop-opacity"]
  static let svgClipPath: Set<String> = ["id", "clipPathUnits"]
  static let svgMarker: Set<String> = [
    "id", "viewBox", "refX", "refY", "markerWidth", "markerHeight", "orient", "markerUnits",
  ]

  static let svgRect: Set<String> = svgPaint.union(["x", "y", "width", "height", "rx", "ry"])
  static let svgCircle: Set<String> = svgPaint.union(["cx", "cy", "r"])
  static let svgEllipse: Set<String> = svgPaint.union(["cx", "cy", "rx", "ry"])
  static let svgLine: Set<String> = svgPaint.union(["x1", "y1", "x2", "y2"])
  static let svgPoints: Set<String> = svgPaint.union(["points"])
  static let svgPath: Set<String> = svgPaint.union(["d"])
  static let svgGroup: Set<String> = svgPaint

  static func svgAllowedAttributes(for tag: String) -> Set<String> {
    switch tag {
    case "svg": return svgRootAttributes
    case "defs": return []
    case "linearGradient": return svgLinearGradient
    case "radialGradient": return svgRadialGradient
    case "stop": return svgStop
    case "clipPath": return svgClipPath
    case "marker": return svgMarker
    case "g": return svgGroup
    case "rect": return svgRect
    case "circle": return svgCircle
    case "ellipse": return svgEllipse
    case "line": return svgLine
    case "polyline", "polygon": return svgPoints
    case "path": return svgPath
    case "svg:text", "svg:tspan": return svgText
    default: return []
    }
  }

  // MARK: - Icon vocabulary

  /// Semantic icon colours from the `Icon` `color` prop.
  enum IconColor {
    case neutral, danger, success, warning, accent

    init(_ raw: String) {
      switch raw.lowercased() {
      case "danger", "destructive": self = .danger
      case "success": self = .success
      case "warning": self = .warning
      case "accent", "running": self = .accent
      default: self = .neutral
      }
    }
  }

  /// Semantic badge tones from the `Badge` `tone` prop.
  enum BadgeTone: String {
    case neutral, success, warning, danger, running

    init(raw: String) {
      self = BadgeTone(rawValue: raw.lowercased()) ?? .neutral
    }
  }

  /// Lucide icon names the catalog accepts, mapped to SF Symbols on iOS. The
  /// reference resolves `lucide-react`; iOS keeps the same kebab-case vocabulary and
  /// maps the names a surface actually uses to the closest system glyph. Unknown
  /// names render nothing, as on web.
  static let iconSymbols: [String: String] = [
    "check": "checkmark",
    "x": "xmark",
    "close": "xmark",
    "circle-check": "checkmark.circle",
    "check-circle": "checkmark.circle",
    "circle-x": "xmark.circle",
    "x-circle": "xmark.circle",
    "circle-alert": "exclamationmark.circle",
    "alert-circle": "exclamationmark.circle",
    "triangle-alert": "exclamationmark.triangle",
    "alert-triangle": "exclamationmark.triangle",
    "info": "info.circle",
    "search": "magnifyingglass",
    "copy": "doc.on.doc",
    "download": "arrow.down.circle",
    "upload": "arrow.up.circle",
    "external-link": "arrow.up.right.square",
    "link": "link",
    "settings": "gearshape",
    "trash": "trash",
    "trash-2": "trash",
    "edit": "pencil",
    "pencil": "pencil",
    "plus": "plus",
    "minus": "minus",
    "arrow-right": "arrow.right",
    "arrow-left": "arrow.left",
    "arrow-up": "arrow.up",
    "arrow-down": "arrow.down",
    "chevron-right": "chevron.right",
    "chevron-left": "chevron.left",
    "chevron-up": "chevron.up",
    "chevron-down": "chevron.down",
    "clock": "clock",
    "calendar": "calendar",
    "calendar-days": "calendar",
    "user": "person",
    "users": "person.2",
    "lock": "lock",
    "unlock": "lock.open",
    "eye": "eye",
    "server": "server.rack",
    "database": "cylinder.split.1x2",
    "hard-drive": "internaldrive",
    "cloud": "cloud",
    "globe": "globe",
    "terminal": "terminal",
    "code": "chevron.left.forwardslash.chevron.right",
    "file": "doc",
    "file-text": "doc.text",
    "folder": "folder",
    "image": "photo",
    "play": "play.fill",
    "pause": "pause.fill",
    "stop": "stop.fill",
    "refresh-cw": "arrow.clockwise",
    "refresh-ccw": "arrow.counterclockwise",
    "rotate-cw": "arrow.clockwise",
    "rotate-ccw": "arrow.counterclockwise",
    "star": "star",
    "heart": "heart",
    "zap": "bolt",
    "bolt": "bolt",
    "shield": "shield",
    "shield-check": "checkmark.shield",
    "cpu": "cpu",
    "wifi": "wifi",
    "bell": "bell",
    "mail": "envelope",
    "message-square": "message",
    "filter": "line.3.horizontal.decrease",
    "list": "list.bullet",
    "layout-grid": "square.grid.2x2",
    "grid": "square.grid.2x2",
    "layers": "square.3.layers.3d",
    "package": "shippingbox",
    "git-branch": "arrow.triangle.branch",
    "git-commit": "circle.circle",
    "git-pull-request": "arrow.triangle.pull",
    "key": "key",
    "sun": "sun.max",
    "moon": "moon",
    "circle": "circle",
    "dot": "circle.fill",
    "loader": "arrow.triangle.2.circlepath",
    "loader-circle": "arrow.triangle.2.circlepath",
    "rocket": "paperplane",
    "send": "paperplane",
    "sparkles": "sparkles",
    "sliders-horizontal": "slider.horizontal.3",
    "sliders": "slider.horizontal.3",
    "toggle-left": "switch.2",
    "monitor": "desktopcomputer",
    "smartphone": "iphone",
    "tablet": "ipad",
    "printer": "printer",
    "wrench": "wrench",
    "hammer": "hammer",
    "book": "book",
    "book-open": "book",
    "flag": "flag",
    "tag": "tag",
    "hash": "number",
    "at-sign": "at",
    "dollar-sign": "dollarsign",
    "trending-up": "arrow.up.right",
    "trending-down": "arrow.down.right",
    "activity": "waveform.path.ecg",
    "gauge": "gauge",
    "bar-chart": "chart.bar",
    "chart-bar": "chart.bar",
    "pie-chart": "chart.pie",
    "chart-pie": "chart.pie",
  ]

  /// SF Symbol for a Lucide icon name, folding the deprecated aliases the catalog
  /// mentions (`x-circle` → `circle-x`) the way the reference resolves them.
  static func symbol(for name: String) -> String? {
    let key = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if let direct = iconSymbols[key] { return direct }
    let parts = key.split(separator: "-").map(String.init)
    if parts.count >= 2 {
      let rotated = (Array(parts.dropFirst()) + [parts[0]]).joined(separator: "-")
      if let symbol = iconSymbols[rotated] { return symbol }
      let swapped = ([parts[parts.count - 1]] + Array(parts.dropLast())).joined(separator: "-")
      if let symbol = iconSymbols[swapped] { return symbol }
    }
    return nil
  }
}

/// Property accessors over evaluated element props, applying the catalog defaults.
extension Dictionary where Key == String, Value == GenuiValue {
  func genuiString(_ key: String, default fallback: String = "") -> String {
    if case .string(let value)? = self[key] { return value }
    if case .number(let value)? = self[key] { return GenuiNumberFormat.string(value) }
    return fallback
  }

  func genuiOptionalString(_ key: String) -> String? {
    if case .string(let value)? = self[key] { return value }
    return nil
  }

  func genuiNumber(_ key: String, default fallback: Double = 0) -> Double {
    if case .number(let value)? = self[key] { return value }
    return fallback
  }

  func genuiBool(_ key: String, default fallback: Bool = false) -> Bool {
    switch self[key] {
    case .boolean(let value)?: return value
    case .number(let value)?: return value != 0
    case .string(let value)?: return !value.isEmpty
    case .null?, .undefined?: return false
    default: return fallback
    }
  }

  func genuiFunction(_ key: String) -> GenuiValue? {
    guard let value = self[key], value.asFunction != nil else { return nil }
    return value
  }
}
