import LodyDesignSystem
import Litext
import UIKit

// Native renderer for a ```genui surface. Evaluated catalog elements become UIKit
// views styled with the Lody design system (LodyTextStyle, LodyColor / LodyUIColor,
// LodyRadius, LodySpacing). Views are reconciled by position and tag so a state
// write updates values in place: a text field keeps focus and a slider keeps its
// drag while derived numbers re-evaluate around them.

@MainActor
final class GenuiRenderContext {
  weak var runtime: GenuiSurfaceRuntime?
  /// Fired when a user interacts with a control so the transcript pauses bottom-follow.
  var onInteraction: (() -> Void)?

  /// Invoke a callback prop (`onClick`, `onChange`, …) through the surface's runtime,
  /// so budget and state stay shared with the program.
  func invoke(_ prop: GenuiValue?, arguments: [GenuiValue] = []) {
    onInteraction?()
    guard let prop, let function = prop.asFunction, let runtime else { return }
    runtime.invoke(function, arguments: arguments)
  }
}

enum GenuiAlign {
  case start, center, end, stretch

  init(_ raw: String?, default fallback: GenuiAlign) {
    switch raw?.lowercased() {
    case "start", "flex-start": self = .start
    case "center": self = .center
    case "end", "flex-end": self = .end
    case "stretch": self = .stretch
    default: self = fallback
    }
  }
}

enum GenuiJustify {
  case start, center, end, between

  init(_ raw: String?) {
    switch raw?.lowercased() {
    case "center": self = .center
    case "end", "flex-end": self = .end
    case "between", "space-between": self = .between
    default: self = .start
    }
  }
}

enum GenuiTone {
  case neutral, success, warning, danger, accent

  init(_ raw: String?) {
    switch raw?.lowercased() {
    case "success": self = .success
    case "warning": self = .warning
    case "danger", "destructive": self = .danger
    case "accent", "running": self = .accent
    default: self = .neutral
    }
  }
}

// MARK: - Node view protocol

@MainActor
class GenuiBaseView: UIView {
  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .clear
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  /// Identity compared during reconciliation; equal kinds reuse the view instance.
  var genuiKind: String { "" }

  /// Optional explicit `flex` weight for horizontal layout (`Row`).
  var explicitFlex: CGFloat?

  /// Column span when laid out inside a `Grid` (1…6).
  var gridSpan: Int = 1

  func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
  }

  func applyLayoutProps(_ props: [String: GenuiValue]) {
    if case .number(let flex)? = props["flex"], flex.isFinite, flex > 0 {
      explicitFlex = CGFloat(min(flex, 24))
    } else {
      explicitFlex = nil
    }
    if case .number(let span)? = props["span"], span.isFinite, span > 1 {
      gridSpan = max(1, min(6, Int(span.rounded())))
    } else {
      gridSpan = 1
    }
  }

  /// Height for a constrained width. Containers recurse into their children.
  func measure(_ width: CGFloat) -> CGFloat { 0 }

  /// Preferred width when laid out in a `Row` without being stretched.
  func naturalWidth() -> CGFloat { 0 }

  var canShrink: Bool { false }
  var canGrow: Bool { false }
  /// Whether a `Row` should shrink this item down to `minimumWidth` before wrapping later
  /// siblings onto a new line (prose, vertical columns, and flex-grow controls). Fixed controls
  /// (`Select`) and nested horizontal `Row`s wrap onto a new line instead of crushing or splitting.
  var prefersShrinkBeforeWrap: Bool { canGrow }
  var hasExplicitFlex: Bool { (explicitFlex ?? 0) > 0 }
  var growWeight: CGFloat {
    if let explicitFlex, explicitFlex > 0 { return explicitFlex }
    return canGrow ? 1 : 0
  }
  var minimumWidth: CGFloat { 0 }

  /// Reconcile children against a rendered node list (containers only).
  func applyChildren(_ nodes: [GenuiRenderedNode], context: GenuiRenderContext) {}

  /// Synchronously lays out this view and its `GenuiBaseView` descendants when it has a width.
  /// Needed when `Litext` embeds and sizes `GenuiSurfaceHost` inside `layoutSubviews()` offscreen
  /// (`window == nil`), where Core Animation drops the sublayer layout-dirty propagation.
  func layoutSubtreeIfNeeded() {
    guard bounds.width > 0 else { return }
    setNeedsLayout()
    layoutIfNeeded()
    for subview in subviews {
      if let child = subview as? GenuiBaseView {
        child.layoutSubtreeIfNeeded()
      }
    }
  }
}

@MainActor
enum GenuiRenderer {
  static func makeView(for node: GenuiRenderedNode, context: GenuiRenderContext) -> GenuiBaseView {
    switch node {
    case .text:
      return GenuiTextView(kind: "#text")
    case .unknown(let tag, _):
      return GenuiUnknownView(tag: tag)
    case .element(let tag, _, _):
      switch tag {
      case "Card": return GenuiCardView()
      case "Grid": return GenuiGridView()
      case "Box": return GenuiBoxView()
      case "Row": return GenuiStackView(axis: .horizontal)
      case "Column": return GenuiStackView(axis: .vertical)
      case "Divider": return GenuiDividerView()
      case "Spacer": return GenuiSpacerView()
      case "Text": return GenuiTextView(kind: "Text")
      case "Code": return GenuiCodeView()
      case "Heading": return GenuiHeadingView()
      case "Badge": return GenuiBadgeView()
      case "Icon": return GenuiIconView()
      case "Button": return GenuiButtonView()
      case "Input": return GenuiInputView()
      case "Checkbox": return GenuiCheckboxView()
      case "Switch": return GenuiSwitchView()
      case "Select": return GenuiSelectView()
      case "Slider": return GenuiSliderView()
      case "Mock": return GenuiMockView()
      case "svg": return GenuiSVGView()
      default: return GenuiUnknownView(tag: tag)
      }
    }
  }

  /// Convert evaluated children and reconcile them into a container.
  static func apply(_ nodes: [GenuiRenderedNode], to container: GenuiBaseView, context: GenuiRenderContext) {
    container.applyChildren(nodes, context: context)
  }
}

// MARK: - Shared helpers

enum GenuiStyle {
  static func finite(_ value: Double, default fallback: Double) -> Double {
    value.isFinite ? value : fallback
  }

  /// Body copy inside a card: `LodyTextStyle.callout` (15 / 20), matching the
  /// "dense paragraphs in cards" role of the type scale.
  static func bodyFont() -> UIFont { LodyTextStyle.callout.uiFont }

  static func scaledFont(size: CGFloat, weight: UIFont.Weight) -> UIFont {
    let clamped = max(8, min(72, size))
    return UIFont.systemFont(ofSize: clamped * UIFont.dynamicScale(), weight: weight)
  }

  static func textAlignment(_ raw: String?) -> NSTextAlignment {
    switch raw?.lowercased() {
    case "center": return .center
    case "end", "right": return .right
    case "start", "left": return .natural
    default: return .natural
    }
  }

  static func fontWeight(_ value: GenuiValue?) -> UIFont.Weight {
    switch value {
    case .string(let raw)?:
      switch raw.lowercased() {
      case "medium": return .medium
      case "semibold": return .semibold
      case "bold": return .bold
      default: return .regular
      }
    case .number(let n)? where n.isFinite:
      if n >= 700 { return .bold }
      if n >= 600 { return .semibold }
      if n >= 500 { return .medium }
      return .regular
    default:
      return .regular
    }
  }

  static func inkColor(for tone: GenuiTone, muted: Bool = false) -> UIColor {
    if muted { return .secondaryLabel }
    switch tone {
    case .neutral: return .label
    case .success: return LodyUIColor.successDefault
    case .warning: return LodyUIColor.warningDefault
    case .danger: return LodyUIColor.dangerDefault
    case .accent: return .lodyAccent
    }
  }

  /// Field surface distinct from both `.lodyInset` cards and the reading canvas.
  static let controlFill = UIColor { traits in
    if traits.userInterfaceStyle == .dark {
      return LodyUIColor.bgSunken.resolvedColor(with: traits)
    }
    return .white
  }

  static func clampedFloor(natural: CGFloat, preferred: CGFloat) -> CGFloat {
    guard natural > 0 else { return 0 }
    return min(natural, preferred)
  }
}

// MARK: - Text

@MainActor
final class GenuiTextView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private let label = UILabel()
  private let kind: String

  override var genuiKind: String { kind }

  init(kind: String) {
    self.kind = kind
    super.init(frame: .zero)
    label.numberOfLines = 0
    label.lineBreakMode = .byWordWrapping
    label.adjustsFontForContentSizeCategory = true
    addSubview(label)
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    let weight: UIFont.Weight
    let baseFont: UIFont
    let baseColor: UIColor
    let alignment: NSTextAlignment
    let tabular: Bool
    if case .element(_, let props, _) = node {
      weight = GenuiStyle.fontWeight(props["weight"])
      let rawTone = props.genuiOptionalString("tone")
      let muted = props.genuiBool("muted") || rawTone?.lowercased() == "muted"
      baseColor = GenuiStyle.inkColor(for: GenuiTone(rawTone), muted: muted)
      alignment = GenuiStyle.textAlignment(props.genuiOptionalString("align"))
      tabular = props.genuiBool("tabular")
      if case .number(let size)? = props["size"], size.isFinite {
        baseFont = GenuiStyle.scaledFont(size: size, weight: weight)
      } else if weight != .regular {
        baseFont = UIFont.dynamic(of: 15, weight: weight)
      } else {
        baseFont = GenuiStyle.bodyFont()
      }
    } else {
      weight = .regular
      baseFont = GenuiStyle.bodyFont()
      baseColor = .label
      alignment = .natural
      tabular = false
    }
    let resolvedFont = tabular ? baseFont.withTabularNumbers() : baseFont
    label.textAlignment = alignment

    let hasInlineElements = node.children.contains { child in
      if case .element = child { return true }
      if case .unknown = child { return true }
      return false
    }
    if hasInlineElements {
      let attributed = buildAttributed(
        nodes: node.children,
        baseFont: resolvedFont,
        baseColor: baseColor,
        alignment: alignment
      )
      label.attributedText = attributed
    } else {
      let text = node.plainText
      label.attributedText = nil
      label.font = resolvedFont
      label.textColor = baseColor
      if label.text != text { label.text = text }
    }
    setNeedsLayout()
  }

  private func buildAttributed(
    nodes: [GenuiRenderedNode],
    baseFont: UIFont,
    baseColor: UIColor,
    alignment: NSTextAlignment
  ) -> NSAttributedString {
    let result = NSMutableAttributedString()
    let baseAttributes: [NSAttributedString.Key: Any] = [.font: baseFont, .foregroundColor: baseColor]
    for child in nodes {
      appendInline(child, to: result, baseFont: baseFont, baseColor: baseColor, baseAttributes: baseAttributes)
    }
    if alignment != .natural, result.length > 0 {
      let style = NSMutableParagraphStyle()
      style.alignment = alignment
      result.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: result.length))
    }
    return result
  }

  private func appendInline(
    _ node: GenuiRenderedNode,
    to output: NSMutableAttributedString,
    baseFont: UIFont,
    baseColor: UIColor,
    baseAttributes: [NSAttributedString.Key: Any]
  ) {
    switch node {
    case .text(let text):
      output.append(NSAttributedString(string: text, attributes: baseAttributes))
    case .unknown(let tag, let children):
      let text = "<\(tag)>" + children.map(\.plainText).joined()
      output.append(NSAttributedString(
        string: text,
        attributes: [.font: baseFont.withTrailingItalic(), .foregroundColor: UIColor.tertiaryLabel]
      ))
    case .element(let tag, let props, let children):
      switch tag {
      case "Code":
        let text = node.plainText
        let mono = UIFont.lodySFMono(ofSize: max(10, baseFont.pointSize * 0.9), weight: .regular)
        output.append(NSAttributedString(
          string: " \(text) ",
          attributes: [
            .font: mono,
            .foregroundColor: UIColor.label,
            .backgroundColor: LodyUIColor.codeInlineBg,
          ]
        ))
      case "Badge":
        let text = node.plainText
        let tone = LodyFormBadgeTone(GenuiCatalog.BadgeTone(raw: props.genuiString("tone", default: "neutral")))
        let font = UIFont.dynamic(of: 12, weight: .medium)
        output.append(NSAttributedString(
          string: " \(text) ",
          attributes: [
            .font: font,
            .foregroundColor: tone.foreground,
            .backgroundColor: tone.background,
          ]
        ))
      case "Icon":
        let name = props.genuiString("name")
        let requested = props.genuiNumber("size", default: Double(baseFont.pointSize))
        let iconSize = CGFloat(max(8, min(40, GenuiStyle.finite(requested, default: Double(baseFont.pointSize)))))
        if let symbol = GenuiCatalog.symbol(for: name),
           let image = UIImage(
             systemName: symbol,
             withConfiguration: UIImage.SymbolConfiguration(pointSize: iconSize, weight: .regular)
           ) {
          let tint = GenuiIconView.color(for: GenuiCatalog.IconColor(props.genuiString("color")))
          let attachment = NSTextAttachment()
          attachment.image = image.withTintColor(tint, renderingMode: .alwaysOriginal)
          let yOffset = (baseFont.capHeight - image.size.height) / 2
          attachment.bounds = CGRect(x: 0, y: yOffset, width: image.size.width, height: image.size.height)
          output.append(NSAttributedString(attachment: attachment))
        }
      case "Text":
        let nestedWeight = GenuiStyle.fontWeight(props["weight"])
        let rawTone = props.genuiOptionalString("tone")
        let muted = props.genuiBool("muted") || rawTone?.lowercased() == "muted"
        let nestedColor = (muted || rawTone != nil)
          ? GenuiStyle.inkColor(for: GenuiTone(rawTone), muted: muted)
          : baseColor
        let nestedFont: UIFont
        if case .number(let size)? = props["size"], size.isFinite {
          nestedFont = GenuiStyle.scaledFont(size: size, weight: nestedWeight)
        } else if nestedWeight != .regular {
          nestedFont = UIFont.systemFont(ofSize: baseFont.pointSize, weight: nestedWeight)
        } else {
          nestedFont = baseFont
        }
        let resolved = props.genuiBool("tabular") ? nestedFont.withTabularNumbers() : nestedFont
        let attrs: [NSAttributedString.Key: Any] = [.font: resolved, .foregroundColor: nestedColor]
        for child in children {
          appendInline(child, to: output, baseFont: resolved, baseColor: nestedColor, baseAttributes: attrs)
        }
      default:
        let text = node.plainText
        if !text.isEmpty {
          output.append(NSAttributedString(string: text, attributes: baseAttributes))
        }
      }
    }
  }

  private var hasContent: Bool {
    if let attributed = label.attributedText, attributed.length > 0 { return true }
    return !label.text.isNilOrEmpty
  }

  override func measure(_ width: CGFloat) -> CGFloat {
    guard hasContent else { return 0 }
    return ceil(label.sizeThatFits(CGSize(width: max(1, width), height: .greatestFiniteMagnitude)).height)
  }

  override func naturalWidth() -> CGFloat {
    guard hasContent else { return 0 }
    return ceil(label.sizeThatFits(CGSize(width: 4000, height: CGFloat.greatestFiniteMagnitude)).width)
  }

  override var canShrink: Bool { true }
  override var prefersShrinkBeforeWrap: Bool { true }
  override var minimumWidth: CGFloat { GenuiStyle.clampedFloor(natural: naturalWidth(), preferred: 72) }

  override func layoutSubviews() {
    super.layoutSubviews()
    label.frame = bounds
  }
}

@MainActor
final class GenuiCodeView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private let label = UILabel()
  private let insetX: CGFloat = 6
  private let insetY: CGFloat = 2

  override var genuiKind: String { "Code" }

  init() {
    super.init(frame: .zero)
    backgroundColor = LodyUIColor.codeInlineBg
    layer.cornerRadius = LodyRadius.xs
    layer.cornerCurve = .continuous
    label.numberOfLines = 0
    label.lineBreakMode = .byCharWrapping
    label.font = UIFont.lodySFMono(ofSize: 13 * UIFont.dynamicScale(), weight: .regular)
    label.textColor = .label
    addSubview(label)
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    let text = node.plainText
    if label.text != text { label.text = text }
    isHidden = text.isEmpty
    setNeedsLayout()
  }

  override func measure(_ width: CGFloat) -> CGFloat {
    guard !label.text.isNilOrEmpty else { return 0 }
    let inner = max(1, width - insetX * 2)
    return ceil(label.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height) + insetY * 2
  }

  override func naturalWidth() -> CGFloat {
    guard !label.text.isNilOrEmpty else { return 0 }
    return ceil(label.sizeThatFits(CGSize(width: 4000, height: CGFloat.greatestFiniteMagnitude)).width) + insetX * 2
  }

  override var canShrink: Bool { true }
  override var prefersShrinkBeforeWrap: Bool { true }
  override var minimumWidth: CGFloat { GenuiStyle.clampedFloor(natural: naturalWidth(), preferred: 56) }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard bounds.width > 0 else { return }
    label.frame = CGRect(
      x: insetX,
      y: insetY,
      width: max(0, bounds.width - insetX * 2),
      height: max(0, bounds.height - insetY * 2)
    )
  }
}

@MainActor
final class GenuiHeadingView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private let label = UILabel()

  override var genuiKind: String { "Heading" }

  init() {
    super.init(frame: .zero)
    label.numberOfLines = 0
    label.adjustsFontForContentSizeCategory = true
    addSubview(label)
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    let text = node.plainText
    let level = Int(GenuiStyle.finite(node.props.genuiNumber("level", default: 3), default: 3))
    label.font = GenuiHeadingView.font(for: level)
    label.textColor = .label
    label.textAlignment = GenuiStyle.textAlignment(node.props.genuiOptionalString("align"))
    if label.text != text { label.text = text }
    setNeedsLayout()
  }

  /// Heading scale follows the reference's semibold hierarchy on the Lody type scale.
  private static func font(for level: Int) -> UIFont {
    switch level {
    case 1: return UIFont.dynamic(of: 22, weight: .semibold)
    case 2: return UIFont.dynamic(of: 19, weight: .semibold)
    case 3: return UIFont.dynamic(of: 17, weight: .semibold)
    case 4: return UIFont.dynamic(of: 15, weight: .semibold)
    case 5: return UIFont.dynamic(of: 13, weight: .semibold)
    default: return UIFont.dynamic(of: 12, weight: .semibold)
    }
  }

  override func measure(_ width: CGFloat) -> CGFloat {
    guard !label.text.isNilOrEmpty else { return 0 }
    return ceil(label.sizeThatFits(CGSize(width: max(1, width), height: .greatestFiniteMagnitude)).height)
  }

  override func naturalWidth() -> CGFloat {
    guard !label.text.isNilOrEmpty else { return 0 }
    return ceil(label.sizeThatFits(CGSize(width: 4000, height: CGFloat.greatestFiniteMagnitude)).width)
  }

  override var canShrink: Bool { true }
  override var prefersShrinkBeforeWrap: Bool { true }
  override var minimumWidth: CGFloat { GenuiStyle.clampedFloor(natural: naturalWidth(), preferred: 72) }

  override func layoutSubviews() {
    super.layoutSubviews()
    label.frame = bounds
  }
}

@MainActor
final class GenuiUnknownView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private let tagName: String
  private let label = UILabel()
  private let childStack = GenuiStackView(axis: .vertical, gap: LodySpacing.sm)
  private var hasChildViews = false

  override var genuiKind: String { "#unknown:\(tagName)" }

  init(tag: String = "") {
    self.tagName = tag
    super.init(frame: .zero)
    label.numberOfLines = 0
    label.font = LodyTextStyle.callout.uiFont.withTrailingItalic()
    label.textColor = .tertiaryLabel
    addSubview(label)
    addSubview(childStack)
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    let resolvedTag: String
    if case .unknown(let name, _) = node { resolvedTag = name } else { resolvedTag = tagName }
    let hasElementChildren = node.children.contains { child in
      if case .element = child { return true }
      if case .unknown = child { return true }
      return false
    }
    hasChildViews = hasElementChildren
    if hasElementChildren {
      label.text = "<\(resolvedTag)>"
      childStack.isHidden = false
      childStack.applyChildren(node.children, context: context)
    } else {
      label.text = "<\(resolvedTag)>" + node.children.map(\.plainText).joined()
      childStack.isHidden = true
      childStack.applyChildren([], context: context)
    }
    setNeedsLayout()
  }

  override func measure(_ width: CGFloat) -> CGFloat {
    let labelHeight = label.text.isNilOrEmpty
      ? 0
      : ceil(label.sizeThatFits(CGSize(width: max(1, width), height: .greatestFiniteMagnitude)).height)
    guard hasChildViews else { return labelHeight }
    let childHeight = childStack.measure(width)
    if labelHeight > 0 && childHeight > 0 {
      return labelHeight + LodySpacing.xs + childHeight
    }
    return labelHeight + childHeight
  }

  override func naturalWidth() -> CGFloat {
    let labelWidth = label.text.isNilOrEmpty
      ? 0
      : ceil(label.sizeThatFits(CGSize(width: 4000, height: CGFloat.greatestFiniteMagnitude)).width)
    guard hasChildViews else { return labelWidth }
    return max(labelWidth, childStack.naturalWidth())
  }

  override var canShrink: Bool { true }
  override var prefersShrinkBeforeWrap: Bool { true }
  override var minimumWidth: CGFloat { GenuiStyle.clampedFloor(natural: naturalWidth(), preferred: 72) }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard bounds.width > 0 else { return }
    let labelHeight = label.text.isNilOrEmpty
      ? 0
      : ceil(label.sizeThatFits(CGSize(width: max(1, bounds.width), height: .greatestFiniteMagnitude)).height)
    label.frame = CGRect(x: 0, y: 0, width: bounds.width, height: labelHeight)
    if hasChildViews {
      let top = labelHeight > 0 ? labelHeight + LodySpacing.xs : 0
      childStack.frame = CGRect(x: 0, y: top, width: bounds.width, height: max(0, bounds.height - top))
    }
  }
}

private extension UIFont {
  /// Italic variant for the unknown-tag placeholder, matching web's `font-style: italic`.
  func withTrailingItalic() -> UIFont {
    guard let descriptor = fontDescriptor.withSymbolicTraits(.traitItalic) else { return self }
    return UIFont(descriptor: descriptor, size: pointSize)
  }
}

private extension Optional where Wrapped == String {
  var isNilOrEmpty: Bool {
    guard let value = self else { return true }
    return value.isEmpty
  }
}

// MARK: - Stack (Row / Column)

@MainActor
final class GenuiStackView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private let axis: NSLayoutConstraint.Axis
  private(set) var children: [GenuiBaseView] = []
  private var gap: CGFloat
  private var align: GenuiAlign
  private var justify: GenuiJustify = .start
  private var wraps = true

  override var genuiKind: String { axis == .horizontal ? "Row" : "Column" }

  init(axis: NSLayoutConstraint.Axis, gap: CGFloat = LodySpacing.sm) {
    self.axis = axis
    self.gap = gap
    self.align = axis == .vertical ? .stretch : .center
    super.init(frame: .zero)
  }

  func setCrossAlign(_ align: GenuiAlign) {
    self.align = align
    setNeedsLayout()
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    if case .element(_, let props, _) = node {
      if case .number(let value)? = props["gap"], value.isFinite {
        gap = max(0, min(64, value))
      } else {
        gap = LodySpacing.sm
      }
      align = GenuiAlign(props.genuiOptionalString("align"), default: axis == .vertical ? .stretch : .center)
      justify = GenuiJustify(props.genuiOptionalString("justify"))
      if let wrapProp = props["wrap"]?.asBool {
        wraps = wrapProp
      } else {
        wraps = true
      }
    } else {
      gap = LodySpacing.sm
      align = axis == .vertical ? .stretch : .center
      justify = .start
      wraps = true
    }
    applyChildren(node.children, context: context)
  }

  override func applyChildren(_ nodes: [GenuiRenderedNode], context: GenuiRenderContext) {
    var next: [GenuiBaseView] = []
    for (index, node) in nodes.enumerated() {
      if index < children.count, children[index].genuiKind == node.kindKey {
        let view = children[index]
        view.apply(node, context: context)
        next.append(view)
      } else {
        let view = GenuiRenderer.makeView(for: node, context: context)
        view.apply(node, context: context)
        addSubview(view)
        next.append(view)
      }
    }
    for view in children where !next.contains(where: { $0 === view }) {
      view.removeFromSuperview()
    }
    children = next
    setNeedsLayout()
  }

  override func measure(_ width: CGFloat) -> CGFloat {
    axis == .vertical ? measureColumn(width: width, apply: false) : measureRow(width: width, apply: false)
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard bounds.width > 0 else { return }
    _ = axis == .vertical ? measureColumn(width: bounds.width, apply: true) : measureRow(width: bounds.width, apply: true)
  }

  override func naturalWidth() -> CGFloat {
    guard !children.isEmpty else { return 0 }
    if axis == .vertical {
      return children.map { max($0.naturalWidth(), $0.minimumWidth) }.max() ?? 0
    }
    let total = children.reduce(CGFloat(0)) { $0 + max($1.naturalWidth(), $1.minimumWidth) }
    return total + gap * CGFloat(max(0, children.count - 1))
  }

  override var canShrink: Bool { true }
  override var prefersShrinkBeforeWrap: Bool { axis == .vertical }

  override var minimumWidth: CGFloat {
    let natural = naturalWidth()
    if axis == .vertical {
      let childFloor = children.map(\.minimumWidth).max() ?? 24
      return GenuiStyle.clampedFloor(natural: natural, preferred: max(72, childFloor))
    }
    let horizontalFloor = children.reduce(CGFloat(0)) { $0 + max(0, $1.minimumWidth) }
      + gap * CGFloat(max(0, children.count - 1))
    return GenuiStyle.clampedFloor(natural: natural, preferred: max(72, horizontalFloor))
  }

  private func measureColumn(width: CGFloat, apply: Bool) -> CGFloat {
    let available = max(1, width)
    var y: CGFloat = 0
    for (index, child) in children.enumerated() {
      if index > 0 { y += gap }
      let childWidth: CGFloat
      if align == .stretch {
        childWidth = available
      } else {
        let natural = child.naturalWidth()
        childWidth = natural > 0 ? min(available, natural) : available
      }
      let height = child.measure(max(1, childWidth))
      if apply {
        let x: CGFloat
        switch align {
        case .center: x = max(0, (available - childWidth) / 2)
        case .end: x = max(0, available - childWidth)
        case .start, .stretch: x = 0
        }
        child.frame = CGRect(x: x, y: y, width: max(0, childWidth), height: height)
      }
      y += height
    }
    return ceil(y)
  }

  /// Row layout: shrinkable children share a line down to their readable floor before
  /// wrapping; `wrap={false}` keeps one line; explicit `flex` divides space proportionally;
  /// unshrinkable overflows are always clamped so nothing escapes the container; `align`
  /// and `justify` position every item on its line.
  private func measureRow(width: CGFloat, apply: Bool) -> CGFloat {
    guard !children.isEmpty else { return 0 }
    let available = max(1, width)
    let naturals = children.map { max($0.naturalWidth(), $0.minimumWidth) }
    let prefs: [CGFloat] = children.enumerated().map { index, child in
      if child.hasExplicitFlex {
        return max(0, child.minimumWidth)
      }
      return naturals[index]
    }
    let floors: [CGFloat] = children.enumerated().map { index, child in
      if child.canShrink || child.hasExplicitFlex {
        return min(prefs[index], max(0, child.minimumWidth))
      }
      return min(prefs[index], available)
    }
    let breakFloors: [CGFloat] = children.enumerated().map { index, child in
      if child.prefersShrinkBeforeWrap || child.hasExplicitFlex {
        return min(prefs[index], max(0, child.minimumWidth))
      }
      return min(prefs[index], available)
    }

    let lines: [[Int]]
    if !wraps {
      lines = [Array(children.indices)]
    } else {
      var built: [[Int]] = []
      var current: [Int] = []
      var currentPref: CGFloat = 0
      var currentMin: CGFloat = 0
      var currentShrinkable = false
      for index in children.indices {
        let gapAdd: CGFloat = current.isEmpty ? 0 : gap
        let nextPref = currentPref + gapAdd + prefs[index]
        let nextMin = currentMin + gapAdd + breakFloors[index]
        let itemShrinkable = children[index].prefersShrinkBeforeWrap || children[index].hasExplicitFlex
        let nextShrinkable = currentShrinkable || itemShrinkable
        let fits = current.isEmpty
          || nextPref <= available + 0.5
          || (nextShrinkable && nextMin <= available + 0.5)
        if fits {
          current.append(index)
          currentPref = nextPref
          currentMin = nextMin
          currentShrinkable = nextShrinkable
        } else {
          built.append(current)
          current = [index]
          currentPref = prefs[index]
          currentMin = breakFloors[index]
          currentShrinkable = itemShrinkable
        }
      }
      if !current.isEmpty { built.append(current) }
      lines = built
    }

    var y: CGFloat = 0
    for (lineIndex, line) in lines.enumerated() {
      if lineIndex > 0 { y += gap }
      let totalGap = gap * CGFloat(max(0, line.count - 1))
      var widths: [Int: CGFloat] = [:]
      var hasFlexItem = false
      var fixedBaseTotal: CGFloat = totalGap
      for index in line {
        if children[index].hasExplicitFlex {
          widths[index] = 0
          hasFlexItem = true
        } else {
          widths[index] = naturals[index]
          fixedBaseTotal += naturals[index]
        }
      }

      if hasFlexItem && fixedBaseTotal > available {
        // Not enough room for zero-basis growth: seed flex items at their readable floor so
        // they participate in cooperative shrinking instead of collapsing to 0 pt.
        for index in line where children[index].hasExplicitFlex {
          widths[index] = floors[index]
        }
      }

      var total = line.reduce(totalGap) { $0 + (widths[$1] ?? 0) }
      if total > available {
        let excess = total - available
        let shrinkables = line.filter { children[$0].canShrink || children[$0].hasExplicitFlex }
        let capacity = shrinkables.reduce(CGFloat(0)) { partial, index in
          partial + max(0, (widths[index] ?? 0) - floors[index])
        }
        if capacity > 0 {
          let factor = min(1, excess / capacity)
          for index in shrinkables {
            let floor = floors[index]
            let currentWidth = widths[index] ?? 0
            widths[index] = max(floor, currentWidth - max(0, currentWidth - floor) * factor)
          }
        }
        // Hard clamp so oversized unshrinkable controls (or `wrap={false}`) never overflow.
        total = line.reduce(totalGap) { $0 + (widths[$1] ?? 0) }
        if total > available {
          let contentBudget = max(1, available - totalGap)
          let contentSum = line.reduce(CGFloat(0)) { $0 + (widths[$1] ?? 0) }
          if contentSum > contentBudget {
            let ratio = contentBudget / contentSum
            for index in line {
              widths[index] = (widths[index] ?? 0) * ratio
            }
          }
        }
      } else if total < available {
        let growers = line.filter { children[$0].hasExplicitFlex || children[$0].canGrow }
        if !growers.isEmpty {
          let free = available - total
          let weightTotal = growers.reduce(CGFloat(0)) { $0 + max(0.0001, children[$1].growWeight) }
          for index in growers {
            let share = free * max(0.0001, children[index].growWeight) / weightTotal
            widths[index] = (widths[index] ?? 0) + share
          }
        }
      }

      var heights: [Int: CGFloat] = [:]
      var lineHeight: CGFloat = 0
      for index in line {
        let childWidth = widths[index] ?? naturals[index]
        let height = children[index].measure(max(1, childWidth))
        heights[index] = height
        lineHeight = max(lineHeight, height)
      }

      let usedWidth = line.reduce(totalGap) { $0 + (widths[$1] ?? 0) }
      let remaining = max(0, available - usedWidth)
      let startX: CGFloat
      let stepGap: CGFloat
      switch justify {
      case .center:
        startX = remaining / 2
        stepGap = gap
      case .end:
        startX = remaining
        stepGap = gap
      case .between:
        startX = 0
        if line.count > 1 {
          stepGap = gap + remaining / CGFloat(line.count - 1)
        } else {
          stepGap = gap
        }
      case .start:
        startX = 0
        stepGap = gap
      }

      var x = startX
      for index in line {
        let childWidth = widths[index] ?? naturals[index]
        let measuredHeight = heights[index] ?? lineHeight
        let childY: CGFloat
        let childHeight: CGFloat
        switch align {
        case .start:
          childY = y
          childHeight = measuredHeight
        case .end:
          childY = y + max(0, lineHeight - measuredHeight)
          childHeight = measuredHeight
        case .stretch:
          childY = y
          childHeight = lineHeight
        case .center:
          childY = y + max(0, (lineHeight - measuredHeight) / 2)
          childHeight = measuredHeight
        }
        if apply {
          children[index].frame = CGRect(x: x, y: childY, width: max(0, childWidth), height: childHeight)
        }
        x += childWidth + stepGap
      }
      y += ceil(lineHeight)
    }
    return ceil(y)
  }
}

// MARK: - Grid

@MainActor
final class GenuiGridView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private(set) var children: [GenuiBaseView] = []
  private var columns = 2
  private var gap: CGFloat = LodySpacing.md
  private var align: GenuiAlign = .stretch

  override var genuiKind: String { "Grid" }

  init() {
    super.init(frame: .zero)
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    if case .element(_, let props, _) = node {
      let rawCols = GenuiStyle.finite(props.genuiNumber("cols", default: 2), default: 2)
      columns = max(1, min(6, Int(rawCols.rounded())))
      if case .number(let rawGap)? = props["gap"], rawGap.isFinite {
        gap = max(0, min(64, rawGap))
      } else {
        gap = LodySpacing.md
      }
      align = GenuiAlign(props.genuiOptionalString("align"), default: .stretch)
    }
    applyChildren(node.children, context: context)
  }

  override func applyChildren(_ nodes: [GenuiRenderedNode], context: GenuiRenderContext) {
    var next: [GenuiBaseView] = []
    for (index, node) in nodes.enumerated() {
      if index < children.count, children[index].genuiKind == node.kindKey {
        let view = children[index]
        view.apply(node, context: context)
        next.append(view)
      } else {
        let view = GenuiRenderer.makeView(for: node, context: context)
        view.apply(node, context: context)
        addSubview(view)
        next.append(view)
      }
    }
    for view in children where !next.contains(where: { $0 === view }) {
      view.removeFromSuperview()
    }
    children = next
    setNeedsLayout()
  }

  private func effectiveColumns(for width: CGFloat) -> Int {
    guard columns > 2, width > 0 else { return columns }
    let fitting = Int(floor((width + gap) / 88))
    return max(1, min(columns, fitting))
  }

  private func layoutGrid(width: CGFloat, apply: Bool) -> CGFloat {
    guard !children.isEmpty else { return 0 }
    let available = max(1, width)
    let cols = effectiveColumns(for: available)
    let colWidth = max(1, (available - gap * CGFloat(max(0, cols - 1))) / CGFloat(cols))

    struct Cell {
      let index: Int
      let col: Int
      let span: Int
      let width: CGFloat
      let height: CGFloat
    }

    var rows: [[Cell]] = []
    var currentRow: [Cell] = []
    var cursor = 0
    for (index, child) in children.enumerated() {
      let span = max(1, min(cols, child.gridSpan))
      if cursor + span > cols, !currentRow.isEmpty {
        rows.append(currentRow)
        currentRow = []
        cursor = 0
      }
      let cellWidth = colWidth * CGFloat(span) + gap * CGFloat(span - 1)
      let cellHeight = child.measure(max(1, cellWidth))
      currentRow.append(Cell(index: index, col: cursor, span: span, width: cellWidth, height: cellHeight))
      cursor += span
      if cursor >= cols {
        rows.append(currentRow)
        currentRow = []
        cursor = 0
      }
    }
    if !currentRow.isEmpty { rows.append(currentRow) }

    var y: CGFloat = 0
    for (rowIndex, row) in rows.enumerated() {
      if rowIndex > 0 { y += gap }
      let rowHeight = ceil(row.map(\.height).max() ?? 0)
      if apply {
        for cell in row {
          let x = CGFloat(cell.col) * (colWidth + gap)
          let childY: CGFloat
          let childHeight: CGFloat
          switch align {
          case .start:
            childY = y
            childHeight = cell.height
          case .center:
            childY = y + max(0, (rowHeight - cell.height) / 2)
            childHeight = cell.height
          case .end:
            childY = y + max(0, rowHeight - cell.height)
            childHeight = cell.height
          case .stretch:
            childY = y
            childHeight = rowHeight
          }
          children[cell.index].frame = CGRect(x: x, y: childY, width: cell.width, height: childHeight)
        }
      }
      y += rowHeight
    }
    return ceil(y)
  }

  override func measure(_ width: CGFloat) -> CGFloat {
    layoutGrid(width: width, apply: false)
  }

  override func naturalWidth() -> CGFloat {
    guard !children.isEmpty else { return 0 }
    let widestCell = children.map { max($0.naturalWidth(), $0.minimumWidth) }.max() ?? 0
    return widestCell * CGFloat(columns) + gap * CGFloat(max(0, columns - 1))
  }

  override var canShrink: Bool { true }
  override var minimumWidth: CGFloat { GenuiStyle.clampedFloor(natural: naturalWidth(), preferred: 120) }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard bounds.width > 0 else { return }
    _ = layoutGrid(width: bounds.width, apply: true)
  }
}

// MARK: - Box

@MainActor
final class GenuiBoxView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private let content = GenuiStackView(axis: .vertical, gap: LodySpacing.sm)
  private var inset: CGFloat = LodySpacing.md
  private var variant = "subtle"
  private var tone: GenuiTone = .neutral

  override var genuiKind: String { "Box" }

  init() {
    super.init(frame: .zero)
    layer.cornerRadius = LodyRadius.md
    layer.cornerCurve = .continuous
    addSubview(content)
    lodyObserveTraitChanges([.userInterfaceStyle, .accessibilityContrast]) { (view: GenuiBoxView, _) in
      view.applySurfaceAppearance()
    }
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    let props = node.props
    let rawVariant = props.genuiString("variant", default: "subtle").lowercased()
    if rawVariant == "outlined" || rawVariant == "tinted" || rawVariant == "subtle" {
      variant = rawVariant
    } else {
      variant = "subtle"
    }
    tone = GenuiTone(props.genuiOptionalString("tone"))
    if case .number(let value)? = props["padding"], value.isFinite {
      inset = CGFloat(max(0, min(48, value)))
    } else {
      inset = LodySpacing.md
    }
    content.setCrossAlign(GenuiAlign(props.genuiOptionalString("align"), default: .stretch))
    content.applyChildren(node.children, context: context)
    applySurfaceAppearance()
    setNeedsLayout()
  }

  private func applySurfaceAppearance() {
    let borderColor: UIColor?
    switch variant {
    case "outlined":
      backgroundColor = .lodyOpaqueCard
      switch tone {
      case .neutral: borderColor = LodyUIColor.borderDefault
      case .success: borderColor = LodyUIColor.successDefault.withAlphaComponent(0.55)
      case .warning: borderColor = LodyUIColor.warningDefault.withAlphaComponent(0.55)
      case .danger: borderColor = LodyUIColor.dangerDefault.withAlphaComponent(0.6)
      case .accent: borderColor = UIColor.lodyAccent.withAlphaComponent(0.55)
      }
    case "tinted":
      switch tone {
      case .neutral:
        backgroundColor = LodyUIColor.fillTertiary
        borderColor = LodyUIColor.borderSubtle
      case .success:
        backgroundColor = LodyUIColor.successSubtle
        borderColor = LodyUIColor.successDefault.withAlphaComponent(0.45)
      case .warning:
        backgroundColor = LodyUIColor.warningSubtle
        borderColor = LodyUIColor.warningDefault.withAlphaComponent(0.48)
      case .danger:
        backgroundColor = LodyUIColor.dangerSubtle
        borderColor = LodyUIColor.dangerDefault.withAlphaComponent(0.48)
      case .accent:
        backgroundColor = LodyUIColor.accentSubtle
        borderColor = UIColor.lodyAccent.withAlphaComponent(0.45)
      }
    default:
      backgroundColor = LodyUIColor.fillTertiary
      borderColor = nil
    }
    if let borderColor {
      layer.borderWidth = 1
      layer.borderColor = borderColor.resolvedColor(with: traitCollection).cgColor
    } else {
      layer.borderWidth = 0
      layer.borderColor = nil
    }
  }

  override func measure(_ width: CGFloat) -> CGFloat {
    guard !content.children.isEmpty else { return 0 }
    let inner = max(1, width - inset * 2)
    return inset * 2 + content.measure(inner)
  }

  override func naturalWidth() -> CGFloat {
    guard !content.children.isEmpty else { return 0 }
    return inset * 2 + content.naturalWidth()
  }

  override var canShrink: Bool { true }
  override var minimumWidth: CGFloat { GenuiStyle.clampedFloor(natural: naturalWidth(), preferred: 96) }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard bounds.width > 0 else { return }
    content.frame = CGRect(
      x: inset,
      y: inset,
      width: max(0, bounds.width - inset * 2),
      height: max(0, bounds.height - inset * 2)
    )
  }
}

// MARK: - Card

@MainActor
final class GenuiCardView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private let titleLabel = UILabel()
  private let subtitleLabel = UILabel()
  private let content = GenuiStackView(axis: .vertical, gap: LodySpacing.sm)
  private let captionLabel = UILabel()
  private var inset: CGFloat = LodySpacing.md

  override var genuiKind: String { "Card" }

  init() {
    super.init(frame: .zero)
    backgroundColor = .lodyInset
    layer.cornerRadius = LodyRadius.lg
    layer.cornerCurve = .continuous
    titleLabel.numberOfLines = 0
    titleLabel.font = UIFont.dynamic(of: 15, weight: .semibold)
    titleLabel.textColor = .label
    titleLabel.adjustsFontForContentSizeCategory = true
    subtitleLabel.numberOfLines = 0
    subtitleLabel.font = UIFont.dynamic(of: 13, weight: .regular)
    subtitleLabel.textColor = .secondaryLabel
    subtitleLabel.adjustsFontForContentSizeCategory = true
    captionLabel.numberOfLines = 0
    captionLabel.font = UIFont.dynamic(of: 12, weight: .regular)
    captionLabel.textColor = .secondaryLabel
    captionLabel.adjustsFontForContentSizeCategory = true
    addSubview(titleLabel)
    addSubview(subtitleLabel)
    addSubview(content)
    addSubview(captionLabel)
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    let props = node.props
    let title = props.genuiString("title")
    let subtitle = props.genuiString("subtitle")
    let caption = props.genuiString("caption")
    titleLabel.text = title
    titleLabel.isHidden = title.isEmpty
    subtitleLabel.text = subtitle
    subtitleLabel.isHidden = subtitle.isEmpty
    captionLabel.text = caption
    captionLabel.isHidden = caption.isEmpty
    if case .number(let value)? = props["padding"], value.isFinite {
      inset = CGFloat(max(0, min(48, value)))
    } else {
      inset = LodySpacing.md
    }
    content.applyChildren(node.children, context: context)
    setNeedsLayout()
  }

  private var hasAnyContent: Bool {
    !titleLabel.isHidden || !subtitleLabel.isHidden || !content.children.isEmpty || !captionLabel.isHidden
  }

  private func layoutCard(width: CGFloat, apply: Bool) -> CGFloat {
    guard hasAnyContent else { return 0 }
    let inner = max(1, width - inset * 2)
    var y = inset
    let hasHeader = !titleLabel.isHidden || !subtitleLabel.isHidden
    if !titleLabel.isHidden {
      let height = ceil(titleLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
      if apply { titleLabel.frame = CGRect(x: inset, y: y, width: inner, height: height) }
      y += height
    }
    if !subtitleLabel.isHidden {
      if !titleLabel.isHidden { y += LodySpacing.xxs }
      let height = ceil(subtitleLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
      if apply { subtitleLabel.frame = CGRect(x: inset, y: y, width: inner, height: height) }
      y += height
    }
    if !content.children.isEmpty {
      if hasHeader { y += LodySpacing.sm }
      let height = content.measure(inner)
      if apply { content.frame = CGRect(x: inset, y: y, width: inner, height: height) }
      y += height
    } else if apply {
      content.frame = .zero
    }
    if !captionLabel.isHidden {
      if hasHeader || !content.children.isEmpty { y += LodySpacing.sm }
      let height = ceil(captionLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
      if apply { captionLabel.frame = CGRect(x: inset, y: y, width: inner, height: height) }
      y += height
    }
    return ceil(y + inset)
  }

  override func measure(_ width: CGFloat) -> CGFloat {
    layoutCard(width: width, apply: false)
  }

  override func naturalWidth() -> CGFloat {
    guard hasAnyContent else { return 0 }
    var widest = content.naturalWidth()
    if !titleLabel.isHidden {
      widest = max(widest, ceil(titleLabel.sizeThatFits(CGSize(width: 4000, height: CGFloat.greatestFiniteMagnitude)).width))
    }
    if !subtitleLabel.isHidden {
      widest = max(widest, ceil(subtitleLabel.sizeThatFits(CGSize(width: 4000, height: CGFloat.greatestFiniteMagnitude)).width))
    }
    if !captionLabel.isHidden {
      widest = max(widest, ceil(captionLabel.sizeThatFits(CGSize(width: 4000, height: CGFloat.greatestFiniteMagnitude)).width))
    }
    return inset * 2 + widest
  }

  override var canShrink: Bool { true }
  override var minimumWidth: CGFloat { GenuiStyle.clampedFloor(natural: naturalWidth(), preferred: 96) }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard bounds.width > 0 else { return }
    _ = layoutCard(width: bounds.width, apply: true)
  }
}

// MARK: - Divider & Spacer

@MainActor
final class GenuiDividerView: GenuiBaseView {
  override var genuiKind: String { "Divider" }

  override func measure(_ width: CGFloat) -> CGFloat { 1 }
  override func naturalWidth() -> CGFloat { 1 }
  override var minimumWidth: CGFloat { 1 }

  override func layoutSubviews() {
    super.layoutSubviews()
    backgroundColor = .separator
  }
}

@MainActor
final class GenuiSpacerView: GenuiBaseView {
  private var size: CGFloat = 0

  override var genuiKind: String { "Spacer" }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    let value = node.props.genuiNumber("size", default: 0)
    size = CGFloat(max(0, min(400, GenuiStyle.finite(value, default: 0))))
  }

  override func measure(_ width: CGFloat) -> CGFloat { size }
  override func naturalWidth() -> CGFloat { size }
  override var canGrow: Bool { true }
  override var minimumWidth: CGFloat { size }
}

// MARK: - Badge & Icon

@MainActor
final class GenuiBadgeView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private let pill = LodyFormPill()

  override var genuiKind: String { "Badge" }

  init() {
    super.init(frame: .zero)
    addSubview(pill)
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    let tone = LodyFormBadgeTone(GenuiCatalog.BadgeTone(raw: node.props.genuiString("tone", default: "neutral")))
    pill.update(text: node.plainText, tone: tone)
    setNeedsLayout()
  }

  private func pillSize(maxWidth: CGFloat? = nil) -> CGSize {
    guard !pill.isHidden else { return .zero }
    let size = pill.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
    let naturalWidth = ceil(size.width)
    let resolvedWidth = maxWidth.map { min($0, naturalWidth) } ?? naturalWidth
    return CGSize(width: max(0, resolvedWidth), height: ceil(size.height))
  }

  override func measure(_ width: CGFloat) -> CGFloat { pillSize(maxWidth: width).height }
  override func naturalWidth() -> CGFloat { pillSize().width }

  override func layoutSubviews() {
    super.layoutSubviews()
    let fitted = pillSize(maxWidth: bounds.width)
    pill.frame = CGRect(origin: .zero, size: fitted)
    pill.layoutIfNeeded()
  }
}

extension LodyFormBadgeTone {
  /// Maps the catalog's badge tones onto the design system's pill tones.
  init(_ tone: GenuiCatalog.BadgeTone) {
    switch tone {
    case .neutral: self = .neutral
    case .success: self = .success
    case .warning: self = .warning
    case .danger: self = .destructive
    case .running: self = .accent
    }
  }
}

@MainActor
final class GenuiIconView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private let imageView = UIImageView()
  private var symbolSize: CGSize = .zero

  override var genuiKind: String { "Icon" }

  init() {
    super.init(frame: .zero)
    imageView.contentMode = .scaleAspectFit
    imageView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 14, weight: .regular)
    addSubview(imageView)
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    let props = node.props
    let name = props.genuiString("name")
    let requested = props.genuiNumber("size", default: 14)
    let iconSize = CGFloat(max(8, min(64, GenuiStyle.finite(requested, default: 14))))
    let symbol = GenuiCatalog.symbol(for: name)
    let configuration = UIImage.SymbolConfiguration(pointSize: iconSize, weight: .regular)
    let image = symbol.flatMap { UIImage(systemName: $0, withConfiguration: configuration) }
    imageView.isHidden = image == nil
    imageView.image = image
    imageView.preferredSymbolConfiguration = configuration
    imageView.tintColor = GenuiIconView.color(for: GenuiCatalog.IconColor(props.genuiString("color")))
    imageView.accessibilityLabel = name.isEmpty ? nil : name
    if let image {
      symbolSize = CGSize(width: max(iconSize, ceil(image.size.width)), height: max(iconSize, ceil(image.size.height)))
    } else {
      symbolSize = .zero
    }
    setNeedsLayout()
  }

  static func color(for tone: GenuiCatalog.IconColor) -> UIColor {
    switch tone {
    case .neutral: return .lodySecondary
    case .danger: return .systemRed
    case .success: return .systemGreen
    case .warning: return .systemOrange
    case .accent: return .lodyAccent
    }
  }

  override func measure(_ width: CGFloat) -> CGFloat { symbolSize.height }
  override func naturalWidth() -> CGFloat { symbolSize.width }
  override var minimumWidth: CGFloat { symbolSize.width }

  override func layoutSubviews() {
    super.layoutSubviews()
    let width = min(bounds.width, symbolSize.width)
    let height = min(bounds.height, symbolSize.height)
    imageView.frame = CGRect(x: 0, y: max(0, (bounds.height - height) / 2), width: width, height: height)
  }
}

// MARK: - Button

@MainActor
final class GenuiButtonView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private let button = UIButton(type: .system)
  private var onClick: GenuiValue?

  override var genuiKind: String { "Button" }

  init() {
    super.init(frame: .zero)
    button.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      self.context?.invoke(self.onClick)
    }, for: .touchUpInside)
    addSubview(button)
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    self.context = context
    let props = node.props
    onClick = props.genuiFunction("onClick")
    let title = node.plainText
    let variant = props.genuiString("variant", default: "secondary").lowercased()
    let size = props.genuiString("size", default: "medium").lowercased()
    let disabled = props.genuiBool("disabled")

    var configuration: UIButton.Configuration
    let (font, insets) = GenuiButtonView.metrics(for: size)
    switch variant {
    case "primary":
      configuration = .lodyProminent(font: font)
    case "destructive":
      configuration = .filled()
      configuration.baseBackgroundColor = LodyUIColor.dangerSolid
      configuration.baseForegroundColor = LodyUIColor.textOnDanger
      configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
        var attributes = attributes
        attributes.font = font
        attributes.foregroundColor = LodyUIColor.textOnDanger
        return attributes
      }
    case "ghost":
      configuration = .plain()
      configuration.baseForegroundColor = .label
      configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
        var attributes = attributes
        attributes.font = font
        return attributes
      }
    case "link":
      configuration = .plain()
      configuration.baseForegroundColor = LodyUIColor.textLink
      configuration.contentInsets = insets
      configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
        var attributes = attributes
        attributes.font = font
        return attributes
      }
    default:
      configuration = .gray()
      configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
        var attributes = attributes
        attributes.font = font
        return attributes
      }
    }
    configuration.title = title
    configuration.titleLineBreakMode = .byWordWrapping
    configuration.cornerStyle = .fixed
    configuration.background.cornerRadius = variant == "link" ? 0 : LodyRadius.md
    if variant != "link" { configuration.contentInsets = insets }
    button.configuration = configuration
    button.isEnabled = !disabled
    button.accessibilityLabel = title
    setNeedsLayout()
  }

  private var context: GenuiRenderContext?

  private static func metrics(for size: String) -> (UIFont, NSDirectionalEdgeInsets) {
    switch size {
    case "mini":
      return (UIFont.dynamic(of: 12, weight: .medium), NSDirectionalEdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8))
    case "small":
      return (UIFont.dynamic(of: 13, weight: .medium), NSDirectionalEdgeInsets(top: 6, leading: 10, bottom: 6, trailing: 10))
    case "large":
      return (UIFont.dynamic(of: 17, weight: .semibold), NSDirectionalEdgeInsets(top: 12, leading: 18, bottom: 12, trailing: 18))
    default:
      return (UIFont.dynamic(of: 15, weight: .medium), NSDirectionalEdgeInsets(top: 8, leading: 14, bottom: 8, trailing: 14))
    }
  }

  private func buttonSize(width: CGFloat) -> CGSize {
    let fitted = button.sizeThatFits(CGSize(width: max(1, width), height: .greatestFiniteMagnitude))
    return CGSize(width: ceil(fitted.width), height: ceil(fitted.height))
  }

  override func measure(_ width: CGFloat) -> CGFloat { buttonSize(width: width).height }
  override func naturalWidth() -> CGFloat { buttonSize(width: 4000).width }
  override var canShrink: Bool { false }

  override func layoutSubviews() {
    super.layoutSubviews()
    let natural = button.sizeThatFits(CGSize(width: max(1, bounds.width), height: .greatestFiniteMagnitude))
    button.frame = CGRect(x: 0, y: 0, width: min(bounds.width, ceil(natural.width)), height: bounds.height)
  }

  /// Keeps the 44 pt minimum touch target around a short visual button.
  override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
    bounds.insetBy(dx: min(0, (bounds.width - 44) / 2), dy: min(0, (bounds.height - 44) / 2)).contains(point)
  }
}

// MARK: - Input

@MainActor
final class GenuiInputView: GenuiBaseView, UITextFieldDelegate {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private let field = UITextField()
  private var onValueChange: GenuiValue?
  private var context: GenuiRenderContext?

  override var genuiKind: String { "Input" }

  init() {
    super.init(frame: .zero)
    backgroundColor = GenuiStyle.controlFill
    layer.cornerRadius = LodyRadius.md
    layer.cornerCurve = .continuous
    layer.borderWidth = 1
    applyBorderColor()
    lodyObserveTraitChanges([.userInterfaceStyle, .accessibilityContrast]) { (view: GenuiInputView, _) in
      view.applyBorderColor()
    }
    field.font = LodyTextStyle.callout.uiFont
    field.adjustsFontForContentSizeCategory = true
    field.textColor = .label
    field.tintColor = .lodyAccent
    field.borderStyle = .none
    field.clearButtonMode = .whileEditing
    field.returnKeyType = .done
    field.delegate = self
    field.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      self.context?.invoke(self.onValueChange, arguments: [.string(self.field.text ?? "")])
    }, for: .editingChanged)
    addSubview(field)
  }

  private func applyBorderColor() {
    layer.borderColor = LodyUIColor.borderDefault.resolvedColor(with: traitCollection).cgColor
  }

  private var fieldHeight: CGFloat {
    max(36, ceil(LodyTextStyle.callout.uiFont.lineHeight) + 16)
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    self.context = context
    let props = node.props
    onValueChange = props.genuiFunction("onValueChange")
    let value = props.genuiString("value")
    // The state echo of the text the field already shows is skipped so the cursor stays put.
    if field.text != value {
      field.text = value
    }
    let placeholder = props.genuiString("placeholder")
    field.placeholder = placeholder
    field.isEnabled = !props.genuiBool("disabled")
    field.accessibilityLabel = placeholder.isEmpty ? "Input" : placeholder
    field.attributedPlaceholder = NSAttributedString(
      string: placeholder,
      attributes: [.foregroundColor: UIColor.placeholderText])
    setNeedsLayout()
  }

  func textFieldShouldReturn(_ textField: UITextField) -> Bool {
    textField.resignFirstResponder()
    return true
  }

  override func measure(_ width: CGFloat) -> CGFloat { fieldHeight }
  override func naturalWidth() -> CGFloat { 160 }
  override var canShrink: Bool { true }
  override var canGrow: Bool { true }
  override var minimumWidth: CGFloat { 88 }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard bounds.width > 0 else { return }
    field.frame = CGRect(
      x: LodySpacing.md,
      y: 0,
      width: max(0, bounds.width - LodySpacing.md * 2),
      height: bounds.height
    )
  }
}

// MARK: - Checkbox & Switch

@MainActor
final class GenuiCheckboxView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private let button = UIButton(type: .system)
  private var onCheckedChange: GenuiValue?
  private var context: GenuiRenderContext?
  private var checked = false
  private let glyphSide: CGFloat = 24

  override var genuiKind: String { "Checkbox" }

  init() {
    super.init(frame: .zero)
    button.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      self.context?.invoke(self.onCheckedChange, arguments: [.boolean(!self.checked)])
    }, for: .touchUpInside)
    addSubview(button)
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    self.context = context
    let props = node.props
    onCheckedChange = props.genuiFunction("onCheckedChange")
    checked = props.genuiBool("checked")
    button.isEnabled = !props.genuiBool("disabled")
    let symbol = checked ? "checkmark.square.fill" : "square"
    let configuration = UIImage.SymbolConfiguration(pointSize: 20, weight: .regular)
    button.setImage(UIImage(systemName: symbol, withConfiguration: configuration), for: .normal)
    button.tintColor = checked ? .lodyAccent : .secondaryLabel
    button.accessibilityLabel = "Checkbox"
    button.accessibilityValue = checked ? "checked" : "unchecked"
    setNeedsLayout()
  }

  override func measure(_ width: CGFloat) -> CGFloat { glyphSide }
  override func naturalWidth() -> CGFloat { glyphSide }
  override var minimumWidth: CGFloat { glyphSide }

  private var hitRect: CGRect {
    let centerX = glyphSide / 2
    let centerY = bounds.height / 2
    return CGRect(x: centerX - 22, y: centerY - 22, width: 44, height: 44)
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    button.frame = CGRect(x: 0, y: max(0, (bounds.height - glyphSide) / 2), width: glyphSide, height: glyphSide)
  }

  override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
    hitRect.contains(point)
  }

  override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
    guard !isHidden, alpha > 0.01, isUserInteractionEnabled, button.isEnabled else { return nil }
    return hitRect.contains(point) ? button : nil
  }
}

@MainActor
final class GenuiSwitchView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private let toggle = UISwitch()
  private var onCheckedChange: GenuiValue?
  private var context: GenuiRenderContext?

  override var genuiKind: String { "Switch" }

  init() {
    super.init(frame: .zero)
    toggle.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      self.context?.invoke(self.onCheckedChange, arguments: [.boolean(self.toggle.isOn)])
    }, for: .valueChanged)
    addSubview(toggle)
  }

  private var toggleSize: CGSize {
    let intrinsic = toggle.intrinsicContentSize
    let fitted = toggle.sizeThatFits(.zero)
    let width = max(intrinsic.width > 0 ? ceil(intrinsic.width) : 0, ceil(fitted.width))
    let height = max(intrinsic.height > 0 ? ceil(intrinsic.height) : 0, ceil(fitted.height))
    return CGSize(width: max(51, width), height: max(28, height))
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    self.context = context
    let props = node.props
    onCheckedChange = props.genuiFunction("onCheckedChange")
    toggle.setOn(props.genuiBool("checked"), animated: false)
    toggle.isEnabled = !props.genuiBool("disabled")
    setNeedsLayout()
  }

  override func measure(_ width: CGFloat) -> CGFloat { toggleSize.height }
  override func naturalWidth() -> CGFloat { toggleSize.width }
  override var minimumWidth: CGFloat { toggleSize.width }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard bounds.width > 0 else { return }
    let size = toggleSize
    toggle.frame = CGRect(x: 0, y: max(0, (bounds.height - size.height) / 2), width: size.width, height: size.height)
  }
}

// MARK: - Select

@MainActor
final class GenuiSelectView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private let button = UIButton(type: .system)
  private var onValueChange: GenuiValue?
  private var context: GenuiRenderContext?
  private var options: [(value: String, label: String)] = []
  private var selected = ""
  private var placeholder = ""

  override var genuiKind: String { "Select" }

  init() {
    super.init(frame: .zero)
    backgroundColor = GenuiStyle.controlFill
    layer.cornerRadius = LodyRadius.md
    layer.cornerCurve = .continuous
    layer.borderWidth = 1
    applyBorderColor()
    lodyObserveTraitChanges([.userInterfaceStyle, .accessibilityContrast]) { (view: GenuiSelectView, _) in
      view.applyBorderColor()
    }
    button.showsMenuAsPrimaryAction = true
    button.contentHorizontalAlignment = .leading
    addSubview(button)
  }

  private func applyBorderColor() {
    layer.borderColor = LodyUIColor.borderDefault.resolvedColor(with: traitCollection).cgColor
  }

  private var controlHeight: CGFloat {
    max(36, ceil(UIFont.dynamic(of: 14, weight: .regular).lineHeight) + 14)
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    self.context = context
    let props = node.props
    onValueChange = props.genuiFunction("onValueChange")
    selected = props.genuiString("value")
    placeholder = props.genuiString("placeholder", default: "Select")
    options = GenuiSelectView.options(from: props["items"])
    button.isEnabled = !props.genuiBool("disabled")
    rebuildMenu()
    setNeedsLayout()
  }

  private static func options(from value: GenuiValue?) -> [(value: String, label: String)] {
    guard let items = value?.asArray else { return [] }
    return items.map { item in
      if let fields = item.asObject {
        let value = fields["value"]?.jsString ?? ""
        let label = fields["label"]?.jsString ?? value
        return (value, label)
      }
      let text = item.jsString
      return (text, text)
    }
  }

  private func rebuildMenu() {
    let actions = options.map { option in
      UIAction(
        title: option.label,
        state: option.value == selected ? .on : .off,
        handler: { [weak self] _ in
          guard let self else { return }
          self.selected = option.value
          self.rebuildMenu()
          self.context?.invoke(self.onValueChange, arguments: [.string(option.value)])
        })
    }
    button.menu = UIMenu(children: actions)
    let title = options.first(where: { $0.value == selected })?.label ?? placeholder
    var configuration = UIButton.Configuration.plain()
    configuration.title = title
    configuration.image = UIImage(
      systemName: "chevron.up.chevron.down",
      withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .semibold))
    configuration.imagePlacement = .trailing
    configuration.imagePadding = 6
    configuration.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 10, bottom: 6, trailing: 8)
    configuration.baseForegroundColor = options.contains(where: { $0.value == selected }) ? .label : .secondaryLabel
    configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
      var attributes = attributes
      attributes.font = UIFont.dynamic(of: 14, weight: .regular)
      return attributes
    }
    configuration.titleLineBreakMode = .byTruncatingTail
    button.configuration = configuration
    button.accessibilityLabel = placeholder
    button.accessibilityValue = title
  }

  private func selectSize(width: CGFloat) -> CGSize {
    let fitted = button.sizeThatFits(CGSize(width: max(1, width), height: .greatestFiniteMagnitude))
    return CGSize(width: ceil(fitted.width), height: controlHeight)
  }

  override func measure(_ width: CGFloat) -> CGFloat { controlHeight }
  override func naturalWidth() -> CGFloat { min(240, max(96, selectSize(width: 4000).width)) }
  override var canShrink: Bool { true }
  override var minimumWidth: CGFloat { 88 }

  override func layoutSubviews() {
    super.layoutSubviews()
    button.frame = bounds
  }

  override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
    bounds.insetBy(dx: min(0, (bounds.width - 44) / 2), dy: min(0, (bounds.height - 44) / 2)).contains(point)
  }
}

// MARK: - Slider

@MainActor
final class GenuiSliderView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private let slider = UISlider()
  private let valueLabel = UILabel()
  private var onChange: GenuiValue?
  private var context: GenuiRenderContext?
  private var minimum = 0.0
  private var maximum = 100.0
  private var step = 1.0
  private var current = 0.0

  override var genuiKind: String { "Slider" }

  init() {
    super.init(frame: .zero)
    slider.minimumTrackTintColor = .lodyAccent
    slider.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      let snapped = self.snapped(self.slider.value)
      self.current = snapped
      self.valueLabel.text = GenuiNumberFormat.string(snapped)
      self.setNeedsLayout()
      self.context?.invoke(self.onChange, arguments: [.number(snapped)])
    }, for: .valueChanged)
    valueLabel.font = LodyTextStyle.footnote.uiFont.withTabularNumbers()
    valueLabel.textColor = .secondaryLabel
    valueLabel.textAlignment = .right
    valueLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
    valueLabel.setContentHuggingPriority(.required, for: .horizontal)
    addSubview(slider)
    addSubview(valueLabel)
  }

  private var controlHeight: CGFloat {
    let sliderHeight = ceil(slider.sizeThatFits(.zero).height)
    let labelHeight = ceil(valueLabel.font.lineHeight) + 8
    return max(34, max(sliderHeight, labelHeight))
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    self.context = context
    let props = node.props
    onChange = props.genuiFunction("onChange")
    minimum = GenuiStyle.finite(props.genuiNumber("min", default: 0), default: 0)
    maximum = GenuiStyle.finite(props.genuiNumber("max", default: 100), default: 100)
    if maximum <= minimum { maximum = minimum + 1 }
    let requestedStep = GenuiStyle.finite(props.genuiNumber("step", default: 1), default: 1)
    step = requestedStep > 0 ? requestedStep : 1
    current = min(maximum, max(minimum, GenuiStyle.finite(props.genuiNumber("value", default: minimum), default: minimum)))
    slider.minimumValue = Float(minimum)
    slider.maximumValue = Float(maximum)
    slider.isEnabled = !props.genuiBool("disabled")
    if !slider.isTracking {
      slider.value = Float(current)
    }
    valueLabel.font = LodyTextStyle.footnote.uiFont.withTabularNumbers()
    valueLabel.text = GenuiNumberFormat.string(current)
    slider.accessibilityLabel = "Slider"
    slider.accessibilityValue = valueLabel.text
    setNeedsLayout()
  }

  private func snapped(_ raw: Float) -> Double {
    let value = Double(raw)
    let steps = ((value - minimum) / step).rounded()
    let snapped = min(maximum, max(minimum, minimum + steps * step))
    return (snapped * 1000).rounded() / 1000
  }

  override func measure(_ width: CGFloat) -> CGFloat { controlHeight }
  override func naturalWidth() -> CGFloat { 180 }
  override var canShrink: Bool { true }
  override var canGrow: Bool { true }
  override var minimumWidth: CGFloat { 112 }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard bounds.width > 0 else { return }
    let height = bounds.height > 0 ? bounds.height : controlHeight
    let rawLabelWidth = ceil(valueLabel.sizeThatFits(CGSize(width: 200, height: height)).width)
    let maxLabelWidth = max(24, min(64, bounds.width * 0.4))
    let labelWidth = min(maxLabelWidth, max(24, rawLabelWidth))
    let sliderWidth = max(0, bounds.width - labelWidth - LodySpacing.sm)
    slider.frame = CGRect(x: 0, y: 0, width: sliderWidth, height: height)
    valueLabel.frame = CGRect(x: sliderWidth + LodySpacing.sm, y: 0, width: max(0, bounds.width - sliderWidth - LodySpacing.sm), height: height)
  }
}

// MARK: - Surface host

@MainActor
final class GenuiSurfaceHost: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  let runtime: GenuiSurfaceRuntime
  private let context: GenuiRenderContext
  private let rootStack = GenuiStackView(axis: .vertical, gap: LodySpacing.sm)
  private var fallbackView: GenuiFallbackView?
  private var isRefreshing = false
  private var lastMeasuredWidth: CGFloat = 0
  private var lastMeasuredHeight: CGFloat = -1
  private var lastFatalState = false
  /// Fired only when a state write actually changed the rendered height or fatal mode.
  var onContentSizeChange: (() -> Void)?

  override var genuiKind: String { "#surface" }

  init(runtime: GenuiSurfaceRuntime, context: GenuiRenderContext) {
    self.runtime = runtime
    self.context = context
    super.init(frame: .zero)
    context.runtime = runtime
    addSubview(rootStack)
    runtime.onChange = { [weak self] in self?.refresh() }
    refresh()
  }

  func update(source: String, streaming: Bool) {
    if runtime.update(source: source, streaming: streaming) {
      refresh()
    }
  }

  func refresh() {
    guard !isRefreshing else { return }
    isRefreshing = true
    defer { isRefreshing = false }
    let values = runtime.render()
    if runtime.isFatal {
      rootStack.isHidden = true
      rootStack.applyChildren([], context: context)
      let fallback = fallbackView ?? GenuiFallbackView()
      fallbackView = fallback
      fallback.source = runtime.source
      if fallback.superview == nil { addSubview(fallback) }
      fallback.isHidden = false
    } else {
      fallbackView?.isHidden = true
      rootStack.isHidden = false
      let nodes = GenuiRenderedTree.nodes(from: values)
      rootStack.applyChildren(nodes, context: context)
    }
    setNeedsLayout()

    let fatalChanged = runtime.isFatal != lastFatalState
    lastFatalState = runtime.isFatal
    let activeWidth = bounds.width > 0 ? bounds.width : lastMeasuredWidth
    if activeWidth > 0 {
      let previousHeight = lastMeasuredHeight
      let nextHeight = computeHeight(activeWidth)
      let heightChanged = previousHeight < 0 || abs(nextHeight - previousHeight) > 0.5
      if fatalChanged || heightChanged {
        lastMeasuredWidth = activeWidth
        lastMeasuredHeight = nextHeight
        onContentSizeChange?()
      } else {
        // Height did not change: lay out the subtree in place without invalidating
        // CoreText or the hosting UICollectionView.
        layoutSubtreeIfNeeded()
      }
    } else if fatalChanged {
      onContentSizeChange?()
    }
  }

  private func computeHeight(_ width: CGFloat) -> CGFloat {
    if runtime.isFatal {
      return fallbackView?.measure(width) ?? 0
    }
    return rootStack.measure(width)
  }

  override func measure(_ width: CGFloat) -> CGFloat {
    let height = computeHeight(width)
    if width > 0 {
      lastMeasuredWidth = width
      lastMeasuredHeight = height
    }
    return height
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    guard window != nil, bounds.width > 0 else { return }
    setNeedsLayout()
    rootStack.setNeedsLayout()
    fallbackView?.setNeedsLayout()
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard bounds.width > 0 else { return }
    lastMeasuredWidth = bounds.width
    if runtime.isFatal {
      fallbackView?.frame = bounds
    } else {
      rootStack.frame = bounds
    }
  }
}

/// The fenced code block a settled surface falls back to when it cannot mount at
/// all: monospaced source on the inset code fill, matching chat code blocks.
@MainActor
final class GenuiFallbackView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private let label = UILabel()
  var source: String = "" {
    didSet { label.text = source }
  }

  override var genuiKind: String { "#fallback" }

  init() {
    super.init(frame: .zero)
    backgroundColor = .lodyInset
    layer.cornerRadius = LodyRadius.md
    layer.cornerCurve = .continuous
    label.numberOfLines = 0
    label.font = LodyTextStyle.code.uiFont
    label.textColor = .label
    addSubview(label)
  }

  override func measure(_ width: CGFloat) -> CGFloat {
    let inset = LodySpacing.md
    let available = max(1, width - inset * 2)
    let height = label.sizeThatFits(CGSize(width: available, height: .greatestFiniteMagnitude)).height
    return ceil(height) + inset * 2
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard bounds.width > 0 else { return }
    let inset = LodySpacing.md
    label.frame = CGRect(
      x: inset,
      y: inset,
      width: max(0, bounds.width - inset * 2),
      height: max(0, bounds.height - inset * 2)
    )
  }
}

// MARK: - TextLabel attachment

/// Embeds a live surface inside a Markdown paragraph as a run-delegate attachment,
/// the same way Mermaid diagrams and inline media are embedded.
@MainActor
final class GenuiSurfaceAttachment: TextLabel.Attachment {
  private weak var label: TextLabelView?
  private let host: GenuiSurfaceHost
  let source: String

  init(label: TextLabelView, host: GenuiSurfaceHost, source: String) {
    self.label = label
    self.host = host
    self.source = source
    super.init()
    descent = 0
    view = host
    host.onContentSizeChange = { [weak self] in
      self?.contentSizeChanged()
    }
  }

  override var size: CGSize {
    get {
      let available = GenuiSurfaceAttachment.availableWidth(for: self, in: label, fallback: 300)
      return CGSize(width: ceil(available), height: ceil(host.measure(available)))
    }
    set {}
  }

  override func attributedStringRepresentation() -> NSAttributedString {
    NSAttributedString(string: source)
  }

  private func contentSizeChanged() {
    guard let label else { return }
    label.reloadTextLayout()
    guard let markdown = GenuiSurfaceAttachment.markdown(from: host) else { return }
    markdown.onAttachmentSizeChanged?()
  }

  private static func markdown(from view: UIView) -> FileMarkdownView? {
    var current: UIView? = view.superview
    while let node = current {
      if let markdown = node as? FileMarkdownView { return markdown }
      current = node.superview
    }
    return nil
  }

  /// Wrapping width available to an attachment, mirroring `MarkdownInlineMedia`.
  static func availableWidth(for attachment: TextLabel.Attachment, in label: TextLabelView?, fallback: CGFloat) -> CGFloat {
    var indent: CGFloat = 0
    if let text = label?.attributedText {
      text.enumerateAttribute(.litextAttachment, in: NSRange(location: 0, length: text.length)) { value, range, _ in
        guard let candidate = value as? TextLabel.Attachment, candidate === attachment,
          let style = text.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle
        else { return }
        indent = max(style.headIndent, style.firstLineHeadIndent) + max(0, -style.tailIndent)
      }
    }
    let preferred = label?.preferredMaxLayoutWidth ?? 0
    let base = preferred > 0 ? preferred : fallback
    return max(1, base - indent)
  }
}
