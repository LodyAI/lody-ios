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

  /// Invoke a callback prop (`onClick`, `onChange`, …) evaluated by this surface's
  /// evaluator so budget and state stay shared with the program.
  func invoke(_ prop: GenuiValue?, arguments: [GenuiValue] = []) {
    guard let prop, let function = prop.asFunction, let runtime else { return }
    _ = try? runtime.evaluator.callTopLevel(.function(function), arguments: arguments)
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

  func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {}

  /// Height for a constrained width. Containers recurse into their children.
  func measure(_ width: CGFloat) -> CGFloat { 0 }

  /// Preferred width when laid out in a `Row` without being stretched.
  func naturalWidth() -> CGFloat { 0 }

  var canShrink: Bool { false }
  var canGrow: Bool { false }
  var growWeight: CGFloat { canGrow ? 1 : 0 }
  var minimumWidth: CGFloat { 0 }

  /// Reconcile children against a rendered node list (containers only).
  func applyChildren(_ nodes: [GenuiRenderedNode], context: GenuiRenderContext) {}
}

@MainActor
enum GenuiRenderer {
  static func makeView(for node: GenuiRenderedNode, context: GenuiRenderContext) -> GenuiBaseView {
    switch node {
    case .text:
      return GenuiTextView(kind: "#text")
    case .unknown:
      return GenuiUnknownView()
    case .element(let tag, _, _):
      switch tag {
      case "Card": return GenuiCardView()
      case "Row": return GenuiStackView(axis: .horizontal)
      case "Column": return GenuiStackView(axis: .vertical)
      case "Divider": return GenuiDividerView()
      case "Spacer": return GenuiSpacerView()
      case "Text": return GenuiTextView(kind: "Text")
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
      default: return GenuiUnknownView()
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
    let text: String
    if case .element(_, let props, _) = node {
      text = node.plainText
      label.textColor = props.genuiBool("muted") ? .secondaryLabel : .label
      if case .number(let size)? = props["size"], size.isFinite {
        label.font = GenuiStyle.scaledFont(size: size, weight: .regular)
      } else {
        label.font = GenuiStyle.bodyFont()
      }
    } else {
      text = node.plainText
      label.textColor = .label
      label.font = GenuiStyle.bodyFont()
    }
    if label.text != text { label.text = text }
    setNeedsLayout()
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
  override var minimumWidth: CGFloat { 24 }

  override func layoutSubviews() {
    super.layoutSubviews()
    label.frame = bounds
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
    let text = node.plainText
    let level = Int(GenuiStyle.finite(node.props.genuiNumber("level", default: 3), default: 3))
    label.font = GenuiHeadingView.font(for: level)
    label.textColor = .label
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
  override var minimumWidth: CGFloat { 24 }

  override func layoutSubviews() {
    super.layoutSubviews()
    label.frame = bounds
  }
}

@MainActor
final class GenuiUnknownView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private let label = UILabel()

  override var genuiKind: String { "#unknown" }

  init() {
    super.init(frame: .zero)
    label.numberOfLines = 0
    label.font = LodyTextStyle.callout.uiFont
    label.textColor = .tertiaryLabel
    label.font = label.font.withTrailingItalic()
    addSubview(label)
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    let tag: String
    if case .unknown(let name, _) = node { tag = name } else { tag = "" }
    let text = "<\(tag)>" + node.children.map(\.plainText).joined()
    if label.text != text { label.text = text }
    setNeedsLayout()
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
  override var minimumWidth: CGFloat { 16 }

  override func layoutSubviews() {
    super.layoutSubviews()
    label.frame = bounds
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

  override var genuiKind: String { axis == .horizontal ? "Row" : "Column" }

  init(axis: NSLayoutConstraint.Axis, gap: CGFloat = LodySpacing.sm) {
    self.axis = axis
    self.gap = gap
    super.init(frame: .zero)
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    if case .element(_, let props, _) = node, case .number(let value)? = props["gap"], value.isFinite {
      gap = max(0, min(64, value))
    } else {
      gap = LodySpacing.sm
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
    _ = axis == .vertical ? measureColumn(width: bounds.width, apply: true) : measureRow(width: bounds.width, apply: true)
  }

  override func naturalWidth() -> CGFloat {
    guard axis == .horizontal, !children.isEmpty else { return 0 }
    let total = children.reduce(0) { $0 + max($1.naturalWidth(), $1.minimumWidth) }
    return total + gap * CGFloat(max(0, children.count - 1))
  }

  override var canShrink: Bool { axis == .horizontal }
  override var minimumWidth: CGFloat { axis == .horizontal ? 24 : 0 }

  private func measureColumn(width: CGFloat, apply: Bool) -> CGFloat {
    var y: CGFloat = 0
    for (index, child) in children.enumerated() {
      if index > 0 { y += gap }
      let height = child.measure(max(1, width))
      if apply {
        child.frame = CGRect(x: 0, y: y, width: max(1, width), height: height)
      }
      y += height
    }
    return ceil(y)
  }

  /// Row layout: flex-wrap lines, shrinkable children give up space when a line
  /// overflows, growable children (`Spacer`, `Input`, `Slider`, `Divider`) share what
  /// is left, and every child centres on its line.
  private func measureRow(width: CGFloat, apply: Bool) -> CGFloat {
    guard !children.isEmpty else { return 0 }
    let available = max(1, width)
    let naturals = children.map { max($0.naturalWidth(), $0.minimumWidth) }

    var lines: [[Int]] = []
    var current: [Int] = []
    var currentWidth: CGFloat = 0
    for (index, natural) in naturals.enumerated() {
      let addition = current.isEmpty ? natural : natural + gap
      if !current.isEmpty, currentWidth + addition > available + 0.5 {
        lines.append(current)
        current = [index]
        currentWidth = natural
      } else {
        current.append(index)
        currentWidth += addition
      }
    }
    if !current.isEmpty { lines.append(current) }

    var y: CGFloat = 0
    for (lineIndex, line) in lines.enumerated() {
      if lineIndex > 0 { y += gap }
      var widths: [Int: CGFloat] = [:]
      var total: CGFloat = 0
      for index in line {
        widths[index] = naturals[index]
        total += naturals[index]
      }
      total += gap * CGFloat(max(0, line.count - 1))
      if total > available {
        let excess = total - available
        let shrinkables = line.filter { children[$0].canShrink }
        let capacity = shrinkables.reduce(CGFloat(0)) { partial, index in
          partial + max(0, (widths[index] ?? 0) - children[index].minimumWidth)
        }
        if capacity > 0 {
          let factor = min(1, excess / capacity)
          for index in shrinkables {
            let floor = children[index].minimumWidth
            let width = widths[index] ?? 0
            widths[index] = max(floor, width - max(0, width - floor) * factor)
          }
        }
      } else if total < available {
        let growers = line.filter { children[$0].canGrow }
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
        let height = children[index].measure(max(1, widths[index] ?? naturals[index]))
        heights[index] = height
        lineHeight = max(lineHeight, height)
      }
      var x: CGFloat = 0
      for index in line {
        let childWidth = widths[index] ?? naturals[index]
        let childHeight = heights[index] ?? lineHeight
        if apply {
          children[index].frame = CGRect(
            x: x, y: y + (lineHeight - childHeight) / 2, width: max(1, childWidth), height: childHeight)
        }
        x += childWidth + gap
      }
      y += ceil(lineHeight)
    }
    return ceil(y)
  }
}

// MARK: - Card

@MainActor
final class GenuiCardView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private let content = GenuiStackView(axis: .vertical, gap: LodySpacing.sm)
  private let padding: CGFloat = LodySpacing.md

  override var genuiKind: String { "Card" }

  init() {
    super.init(frame: .zero)
    backgroundColor = .lodyInset
    layer.cornerRadius = LodyRadius.lg
    layer.cornerCurve = .continuous
    addSubview(content)
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    content.applyChildren(node.children, context: context)
    setNeedsLayout()
  }

  override func measure(_ width: CGFloat) -> CGFloat {
    guard !content.children.isEmpty else { return 0 }
    let inner = max(1, width - padding * 2)
    return padding * 2 + content.measure(inner)
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    content.frame = bounds.insetBy(dx: padding, dy: padding)
  }
}

// MARK: - Divider & Spacer

@MainActor
final class GenuiDividerView: GenuiBaseView {
  override var genuiKind: String { "Divider" }

  override func measure(_ width: CGFloat) -> CGFloat { 1 }
  override var canGrow: Bool { true }
  override var minimumWidth: CGFloat { 8 }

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
    let tone = LodyFormBadgeTone(GenuiCatalog.BadgeTone(raw: node.props.genuiString("tone", default: "neutral")))
    pill.update(text: node.plainText, tone: tone)
    setNeedsLayout()
  }

  private func pillSize() -> CGSize {
    guard !pill.isHidden else { return .zero }
    let size = pill.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
    return CGSize(width: ceil(size.width), height: ceil(size.height))
  }

  override func measure(_ width: CGFloat) -> CGFloat { pillSize().height }
  override func naturalWidth() -> CGFloat { pillSize().width }

  override func layoutSubviews() {
    super.layoutSubviews()
    pill.frame = CGRect(origin: .zero, size: pillSize())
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
  private var side: CGFloat = 14

  override var genuiKind: String { "Icon" }

  init() {
    super.init(frame: .zero)
    imageView.contentMode = .left
    imageView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 14, weight: .regular)
    addSubview(imageView)
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    let props = node.props
    let name = props.genuiString("name")
    let requested = props.genuiNumber("size", default: 14)
    let iconSize = CGFloat(max(8, min(64, GenuiStyle.finite(requested, default: 14))))
    let symbol = GenuiCatalog.symbol(for: name)
    side = symbol == nil ? 0 : iconSize
    imageView.isHidden = symbol == nil
    imageView.image = symbol.flatMap { UIImage(systemName: $0) }
    imageView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: iconSize, weight: .regular)
    imageView.tintColor = GenuiIconView.color(for: GenuiCatalog.IconColor(props.genuiString("color")))
    imageView.accessibilityLabel = name.isEmpty ? nil : name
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

  override func measure(_ width: CGFloat) -> CGFloat { side }
  override func naturalWidth() -> CGFloat { side }
  override var minimumWidth: CGFloat { side }

  override func layoutSubviews() {
    super.layoutSubviews()
    imageView.frame = CGRect(x: 0, y: max(0, (bounds.height - side) / 2), width: max(side, bounds.width), height: side)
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
    let natural = button.sizeThatFits(CGSize(width: bounds.width, height: .greatestFiniteMagnitude))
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
  private let height: CGFloat = 36

  override var genuiKind: String { "Input" }

  init() {
    super.init(frame: .zero)
    backgroundColor = .lodyInset
    layer.cornerRadius = LodyRadius.md
    layer.cornerCurve = .continuous
    field.font = LodyTextStyle.callout.uiFont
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

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    self.context = context
    let props = node.props
    onValueChange = props.genuiFunction("onValueChange")
    let value = props.genuiString("value")
    // The state echo of the text the field already shows is skipped so the cursor stays put.
    if field.text != value {
      field.text = value
    }
    field.placeholder = props.genuiString("placeholder")
    field.isEnabled = !props.genuiBool("disabled")
    field.attributedPlaceholder = NSAttributedString(
      string: props.genuiString("placeholder"),
      attributes: [.foregroundColor: UIColor.placeholderText])
    setNeedsLayout()
  }

  func textFieldShouldReturn(_ textField: UITextField) -> Bool {
    textField.resignFirstResponder()
    return true
  }

  override func measure(_ width: CGFloat) -> CGFloat { height }
  override func naturalWidth() -> CGFloat { 160 }
  override var canShrink: Bool { true }
  override var canGrow: Bool { true }
  override var minimumWidth: CGFloat { 88 }

  override func layoutSubviews() {
    super.layoutSubviews()
    field.frame = bounds.insetBy(dx: LodySpacing.md, dy: 0)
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

  override func measure(_ width: CGFloat) -> CGFloat { 24 }
  override func naturalWidth() -> CGFloat { 28 }

  override func layoutSubviews() {
    super.layoutSubviews()
    button.frame = CGRect(x: -10, y: -10, width: 44, height: max(44, bounds.height + 20))
  }

  override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
    bounds.insetBy(dx: min(0, (bounds.width - 44) / 2), dy: min(0, (bounds.height - 44) / 2)).contains(point)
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

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    self.context = context
    let props = node.props
    onCheckedChange = props.genuiFunction("onCheckedChange")
    toggle.setOn(props.genuiBool("checked"), animated: false)
    toggle.isEnabled = !props.genuiBool("disabled")
    toggle.onTintColor = .lodyAccent
    setNeedsLayout()
  }

  override func measure(_ width: CGFloat) -> CGFloat { 31 }
  override func naturalWidth() -> CGFloat { 51 }

  override func layoutSubviews() {
    super.layoutSubviews()
    toggle.frame = CGRect(x: 0, y: max(0, (bounds.height - 31) / 2), width: 51, height: 31)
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
  private let height: CGFloat = 34

  override var genuiKind: String { "Select" }

  init() {
    super.init(frame: .zero)
    button.showsMenuAsPrimaryAction = true
    button.contentHorizontalAlignment = .leading
    addSubview(button)
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    self.context = context
    let props = node.props
    onValueChange = props.genuiFunction("onValueChange")
    selected = props.genuiString("value")
    placeholder = props.genuiString("placeholder", default: "Select")
    options = GenuiSelectView.options(from: props["items"])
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
    return CGSize(width: ceil(fitted.width), height: height)
  }

  override func measure(_ width: CGFloat) -> CGFloat { height }
  override func naturalWidth() -> CGFloat { min(240, max(96, selectSize(width: 4000).width)) }
  override var canShrink: Bool { true }
  override var minimumWidth: CGFloat { 88 }

  override func layoutSubviews() {
    super.layoutSubviews()
    backgroundColor = .lodyInset
    layer.cornerRadius = LodyRadius.md
    layer.cornerCurve = .continuous
    button.frame = bounds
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
  private let height: CGFloat = 32

  override var genuiKind: String { "Slider" }

  init() {
    super.init(frame: .zero)
    slider.minimumTrackTintColor = .lodyAccent
    slider.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      let snapped = self.snapped(self.slider.value)
      self.current = snapped
      self.valueLabel.text = GenuiNumberFormat.string(snapped)
      self.context?.invoke(self.onChange, arguments: [.number(snapped)])
    }, for: .valueChanged)
    valueLabel.font = UIFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
    valueLabel.textColor = .secondaryLabel
    valueLabel.textAlignment = .right
    valueLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
    valueLabel.setContentHuggingPriority(.required, for: .horizontal)
    addSubview(slider)
    addSubview(valueLabel)
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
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

  override func measure(_ width: CGFloat) -> CGFloat { height }
  override func naturalWidth() -> CGFloat { 180 }
  override var canShrink: Bool { true }
  override var canGrow: Bool { true }
  override var minimumWidth: CGFloat { 112 }

  override func layoutSubviews() {
    super.layoutSubviews()
    let labelWidth = min(64, max(28, ceil(valueLabel.sizeThatFits(CGSize(width: 200, height: height)).width)))
    let sliderWidth = max(40, bounds.width - labelWidth - LodySpacing.sm)
    slider.frame = CGRect(x: 0, y: 0, width: sliderWidth, height: height)
    valueLabel.frame = CGRect(x: sliderWidth + LodySpacing.sm, y: 0, width: labelWidth, height: height)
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
  /// Fired when a state write changed the rendered height.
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

  isolated deinit {
    // The state store outlives surfaces; release the observer when this host goes.
    runtime.onChange = nil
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
    onContentSizeChange?()
  }

  override func measure(_ width: CGFloat) -> CGFloat {
    if runtime.isFatal {
      return fallbackView?.measure(width) ?? 0
    }
    return rootStack.measure(width)
  }

  override func layoutSubviews() {
    super.layoutSubviews()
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
    let inset = LodySpacing.md
    label.frame = bounds.insetBy(dx: inset, dy: inset)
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
