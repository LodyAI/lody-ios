import CoreGraphics
import LodyDesignSystem
import UIKit

// Visual & chart catalog primitives on iOS: `Progress`, `Alert`, `Tabs` / `Tabs:Panel`,
// `Stat`, `BarChart`, `Timeline`, `Flow` / `Flow:Node` / `Flow:Arrow` / `Flow:Split`,
// and interactive `Chart` (`bar`, `line`, `pie`).

enum GenuiSeriesTone {
  case neutral, slate, teal, success, warning, danger, accent

  init(_ raw: String?, default fallback: GenuiSeriesTone = .slate) {
    switch raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "slate": self = .slate
    case "teal": self = .teal
    case "neutral": self = .neutral
    case "success": self = .success
    case "warning": self = .warning
    case "danger", "destructive": self = .danger
    case "accent", "running": self = .accent
    default: self = fallback
    }
  }

  var color: UIColor {
    switch self {
    case .neutral: return .secondaryLabel
    case .slate:
      return UIColor { traits in
        if traits.userInterfaceStyle == .dark {
          return UIColor(red: 0.545, green: 0.616, blue: 0.702, alpha: 1)
        }
        return UIColor(red: 0.439, green: 0.510, blue: 0.600, alpha: 1)
      }
    case .teal:
      return UIColor { traits in
        if traits.userInterfaceStyle == .dark {
          return UIColor(red: 0.220, green: 0.776, blue: 0.690, alpha: 1)
        }
        return UIColor(red: 0.165, green: 0.616, blue: 0.545, alpha: 1)
      }
    case .success: return LodyUIColor.successDefault
    case .warning: return LodyUIColor.warningDefault
    case .danger: return LodyUIColor.dangerDefault
    case .accent: return .lodyAccent
    }
  }
}

private let chartDefaultTones: [GenuiSeriesTone] = [.teal, .slate, .accent, .warning, .danger, .success]

enum GenuiToneSurface {
  static func colors(variant: String, tone: GenuiTone) -> (background: UIColor, border: UIColor?) {
    let accent: UIColor?
    switch tone {
    case .neutral: accent = nil
    case .success: accent = LodyUIColor.successDefault
    case .warning: accent = LodyUIColor.warningDefault
    case .danger: accent = LodyUIColor.dangerDefault
    case .accent: accent = .lodyAccent
    }
    switch variant {
    case "plain":
      return (.clear, nil)
    case "outlined":
      let border = accent?.withAlphaComponent(0.55) ?? LodyUIColor.borderDefault
      return (.lodyOpaqueCard, border)
    case "tinted":
      switch tone {
      case .neutral: return (LodyUIColor.fillTertiary, LodyUIColor.borderDefault)
      case .success: return (LodyUIColor.successSubtle, LodyUIColor.successDefault.withAlphaComponent(0.45))
      case .warning: return (LodyUIColor.warningSubtle, LodyUIColor.warningDefault.withAlphaComponent(0.48))
      case .danger: return (LodyUIColor.dangerSubtle, LodyUIColor.dangerDefault.withAlphaComponent(0.48))
      case .accent: return (LodyUIColor.accentSubtle, UIColor.lodyAccent.withAlphaComponent(0.45))
      }
    default:
      return (LodyUIColor.fillTertiary, nil)
    }
  }
}

private func formatChartNumber(_ value: Double) -> String {
  guard value.isFinite else { return "0" }
  let magnitude = abs(value)
  if magnitude >= 1_000_000_000 {
    return "\(GenuiNumberFormat.string((value / 100_000_000).rounded() / 10))B"
  }
  if magnitude >= 1_000_000 {
    return "\(GenuiNumberFormat.string((value / 100_000).rounded() / 10))M"
  }
  if magnitude >= 10_000 {
    return "\(GenuiNumberFormat.string((value / 100).rounded() / 10))k"
  }
  return GenuiNumberFormat.string((value * 100).rounded() / 100)
}

// MARK: - Progress

@MainActor
final class GenuiProgressView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private let titleLabel = UILabel()
  private let valueLabel = UILabel()
  private let track = UIView()
  private let fill = UIView()
  private var fraction: CGFloat = 0

  override var genuiKind: String { "Progress" }

  init() {
    super.init(frame: .zero)
    titleLabel.font = UIFont.dynamic(of: 12, weight: .medium)
    titleLabel.textColor = .secondaryLabel
    titleLabel.numberOfLines = 1
    valueLabel.font = UIFont.dynamic(of: 12, weight: .medium).withTabularNumbers()
    valueLabel.textColor = .secondaryLabel
    valueLabel.textAlignment = .right
    track.backgroundColor = LodyUIColor.fillSecondary
    track.layer.cornerRadius = 3
    track.clipsToBounds = true
    fill.layer.cornerRadius = 3
    addSubview(titleLabel)
    addSubview(valueLabel)
    addSubview(track)
    track.addSubview(fill)
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    let props = node.props
    let maxVal = max(1, GenuiStyle.finite(props.genuiNumber("max", default: 100), default: 100))
    let rawVal = props["value"]
    let current: Double
    if case .number(let n)? = rawVal, n.isFinite {
      current = max(0, min(maxVal, n))
    } else {
      current = 0
    }
    fraction = CGFloat(current / maxVal)
    let labelText = props.genuiString("label")
    titleLabel.text = labelText
    titleLabel.isHidden = labelText.isEmpty
    let showValue = props.genuiBool("showValue")
    let pct = Int(((current / maxVal) * 100).rounded())
    valueLabel.text = "\(pct)%"
    valueLabel.isHidden = !showValue
    let tone = GenuiTone(props.genuiOptionalString("tone") ?? "accent")
    fill.backgroundColor = GenuiStyle.inkColor(for: tone)
    setNeedsLayout()
  }

  private var hasHeader: Bool { !titleLabel.isHidden || !valueLabel.isHidden }

  override func measure(_ width: CGFloat) -> CGFloat {
    let headerH: CGFloat = hasHeader ? ceil(titleLabel.font.lineHeight) + 6 : 0
    return headerH + 6
  }

  override func naturalWidth() -> CGFloat { 160 }
  override var canShrink: Bool { true }
  override var canGrow: Bool { true }
  override var minimumWidth: CGFloat { 64 }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard bounds.width > 0 else { return }
    var y: CGFloat = 0
    if hasHeader {
      let headerH = ceil(titleLabel.font.lineHeight)
      let valW: CGFloat = valueLabel.isHidden ? 0 : ceil(valueLabel.sizeThatFits(CGSize(width: 80, height: headerH)).width)
      if !titleLabel.isHidden {
        let titleW = max(0, bounds.width - (valW > 0 ? valW + 8 : 0))
        titleLabel.frame = CGRect(x: 0, y: 0, width: titleW, height: headerH)
      }
      if !valueLabel.isHidden {
        valueLabel.frame = CGRect(x: max(0, bounds.width - valW), y: 0, width: valW, height: headerH)
      }
      y = headerH + 6
    }
    track.frame = CGRect(x: 0, y: y, width: bounds.width, height: 6)
    fill.frame = CGRect(x: 0, y: 0, width: bounds.width * fraction, height: 6)
  }
}

// MARK: - Alert

@MainActor
final class GenuiAlertView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private let titleLabel = UILabel()
  private let content = GenuiStackView(axis: .vertical, gap: LodySpacing.xs)
  private var tone: GenuiTone = .neutral
  private let inset: CGFloat = 12

  override var genuiKind: String { "Alert" }

  init() {
    super.init(frame: .zero)
    layer.cornerRadius = LodyRadius.md
    layer.cornerCurve = .continuous
    titleLabel.numberOfLines = 0
    titleLabel.font = UIFont.dynamic(of: 14, weight: .semibold)
    addSubview(titleLabel)
    addSubview(content)
    lodyObserveTraitChanges([.userInterfaceStyle, .accessibilityContrast]) { (view: GenuiAlertView, _) in
      view.applyAppearance()
    }
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    tone = GenuiTone(node.props.genuiOptionalString("tone"))
    let title = node.props.genuiString("title")
    titleLabel.text = title
    titleLabel.isHidden = title.isEmpty
    content.applyChildren(node.children, context: context)
    applyAppearance()
    setNeedsLayout()
  }

  private func applyAppearance() {
    let pair = GenuiToneSurface.colors(variant: "tinted", tone: tone)
    backgroundColor = pair.background
    if let border = pair.border {
      layer.borderWidth = 1
      layer.borderColor = border.resolvedColor(with: traitCollection).cgColor
    } else {
      layer.borderWidth = 0
      layer.borderColor = nil
    }
    titleLabel.textColor = GenuiStyle.inkColor(for: tone)
  }

  private func layoutAlert(width: CGFloat, apply: Bool) -> CGFloat {
    let inner = max(1, width - inset * 2)
    var y = inset
    if !titleLabel.isHidden {
      let h = ceil(titleLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
      if apply { titleLabel.frame = CGRect(x: inset, y: y, width: inner, height: h) }
      y += h
    }
    if !content.children.isEmpty {
      if !titleLabel.isHidden { y += 4 }
      let h = content.measure(inner)
      if apply { content.frame = CGRect(x: inset, y: y, width: inner, height: h) }
      y += h
    } else if apply {
      content.frame = .zero
    }
    return ceil(y + inset)
  }

  override func measure(_ width: CGFloat) -> CGFloat { layoutAlert(width: width, apply: false) }
  override func naturalWidth() -> CGFloat { 220 }
  override var canShrink: Bool { true }
  override var minimumWidth: CGFloat { 100 }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard bounds.width > 0 else { return }
    _ = layoutAlert(width: bounds.width, apply: true)
  }
}

// MARK: - Tabs / Tabs:Panel

@MainActor
final class GenuiTabsView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private struct Panel {
    let value: String
    let label: String
    let children: [GenuiRenderedNode]
  }

  private let segmented = UISegmentedControl()
  private let panelStack = GenuiStackView(axis: .vertical, gap: LodySpacing.sm)
  private var panels: [Panel] = []
  private var selectedValue = ""
  private var controlled = false
  private var onChange: GenuiValue?
  private var context: GenuiRenderContext?

  override var genuiKind: String { "Tabs" }

  init() {
    super.init(frame: .zero)
    segmented.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      let idx = self.segmented.selectedSegmentIndex
      guard idx >= 0, idx < self.panels.count else { return }
      let next = self.panels[idx].value
      if !self.controlled {
        self.selectedValue = next
        self.applyActivePanel()
      }
      self.context?.invoke(self.onChange, arguments: [.string(next)])
    }, for: .valueChanged)
    addSubview(segmented)
    addSubview(panelStack)
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    self.context = context
    let props = node.props
    onChange = props.genuiFunction("onChange") ?? props.genuiFunction("onValueChange")
    var parsed: [Panel] = []
    for child in node.children {
      guard case .element(let tag, let cProps, let cChildren) = child, tag == "Tabs:Panel" else { continue }
      let val = cProps.genuiString("value")
      let lbl = cProps.genuiOptionalString("label") ?? val
      if val.isEmpty && lbl.isEmpty { continue }
      parsed.append(Panel(value: val.isEmpty ? lbl : val, label: lbl.isEmpty ? val : lbl, children: cChildren))
    }
    panels = parsed
    let controlledVal = props.genuiOptionalString("value")
    if let controlledVal, !controlledVal.isEmpty {
      controlled = true
      selectedValue = controlledVal
    } else {
      controlled = false
      let defaultVal = props.genuiOptionalString("defaultValue")
      if selectedValue.isEmpty || !panels.contains(where: { $0.value == selectedValue }) {
        if let defaultVal, panels.contains(where: { $0.value == defaultVal }) {
          selectedValue = defaultVal
        } else {
          selectedValue = panels.first?.value ?? ""
        }
      }
    }
    rebuildSegments()
    applyActivePanel()
    setNeedsLayout()
  }

  private func rebuildSegments() {
    let titles = panels.map(\.label)
    let needsRebuild = segmented.numberOfSegments != titles.count || (0..<titles.count).contains {
      segmented.titleForSegment(at: $0) != titles[$0]
    }
    if needsRebuild {
      segmented.removeAllSegments()
      for (idx, title) in titles.enumerated() {
        segmented.insertSegment(withTitle: title, at: idx, animated: false)
      }
    }
    if let idx = panels.firstIndex(where: { $0.value == selectedValue }) {
      if segmented.selectedSegmentIndex != idx {
        segmented.selectedSegmentIndex = idx
      }
    } else if !panels.isEmpty {
      segmented.selectedSegmentIndex = 0
    }
  }

  private func applyActivePanel() {
    guard let context else { return }
    let active = panels.first(where: { $0.value == selectedValue }) ?? panels.first
    panelStack.applyChildren(active?.children ?? [], context: context)
    setNeedsLayout()
  }

  override func measure(_ width: CGFloat) -> CGFloat {
    guard !panels.isEmpty else { return 0 }
    let segH: CGFloat = 32
    let bodyH = panelStack.measure(width)
    return bodyH > 0 ? segH + LodySpacing.sm + bodyH : segH
  }

  override func naturalWidth() -> CGFloat { 220 }
  override var canShrink: Bool { true }
  override var minimumWidth: CGFloat { 120 }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard bounds.width > 0, !panels.isEmpty else { return }
    let segH: CGFloat = 32
    segmented.frame = CGRect(x: 0, y: 0, width: bounds.width, height: segH)
    let bodyY = segH + LodySpacing.sm
    panelStack.frame = CGRect(x: 0, y: bodyY, width: bounds.width, height: max(0, bounds.height - bodyY))
  }
}

// MARK: - Stat

@MainActor
final class GenuiStatView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private let labelView = UILabel()
  private let valueView = UILabel()
  private let captionView = UILabel()
  private let track = UIView()
  private let fill = UIView()
  private var progressFraction: CGFloat?
  private let inset: CGFloat = 12

  override var genuiKind: String { "Stat" }

  init() {
    super.init(frame: .zero)
    backgroundColor = .lodyOpaqueCard
    layer.cornerRadius = LodyRadius.md
    layer.cornerCurve = .continuous
    layer.borderWidth = 1
    labelView.font = UIFont.dynamic(of: 12, weight: .medium)
    labelView.textColor = .secondaryLabel
    labelView.numberOfLines = 0
    valueView.font = UIFont.dynamic(of: 20, weight: .semibold).withTabularNumbers()
    valueView.numberOfLines = 0
    captionView.font = UIFont.dynamic(of: 12, weight: .regular)
    captionView.textColor = .secondaryLabel
    captionView.numberOfLines = 0
    track.backgroundColor = LodyUIColor.fillSecondary
    track.layer.cornerRadius = 3
    track.clipsToBounds = true
    fill.layer.cornerRadius = 3
    addSubview(labelView)
    addSubview(valueView)
    addSubview(track)
    track.addSubview(fill)
    addSubview(captionView)
    applyBorder()
    lodyObserveTraitChanges([.userInterfaceStyle, .accessibilityContrast]) { (view: GenuiStatView, _) in
      view.applyBorder()
    }
  }

  private func applyBorder() {
    layer.borderColor = LodyUIColor.borderSubtle.resolvedColor(with: traitCollection).cgColor
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    let props = node.props
    let lbl = props.genuiString("label")
    labelView.text = lbl
    labelView.isHidden = lbl.isEmpty
    let val = props.genuiString("value")
    valueView.text = val
    valueView.isHidden = val.isEmpty
    let tone = GenuiTone(props.genuiOptionalString("tone"))
    valueView.textColor = GenuiStyle.inkColor(for: tone)
    let cap = props.genuiString("caption")
    captionView.text = cap
    captionView.isHidden = cap.isEmpty
    if case .number(let p)? = props["progress"], p.isFinite {
      let maxVal = max(1, GenuiStyle.finite(props.genuiNumber("max", default: 100), default: 100))
      progressFraction = CGFloat(max(0, min(1, p / maxVal)))
      let pTone = GenuiTone(props.genuiOptionalString("progressTone") ?? props.genuiOptionalString("tone") ?? "accent")
      fill.backgroundColor = GenuiStyle.inkColor(for: pTone)
      track.isHidden = false
    } else {
      progressFraction = nil
      track.isHidden = true
    }
    setNeedsLayout()
  }

  private func layoutStat(width: CGFloat, apply: Bool) -> CGFloat {
    let inner = max(1, width - inset * 2)
    var y = inset
    if !labelView.isHidden {
      let h = ceil(labelView.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
      if apply { labelView.frame = CGRect(x: inset, y: y, width: inner, height: h) }
      y += h + 4
    }
    if !valueView.isHidden {
      let h = ceil(valueView.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
      if apply { valueView.frame = CGRect(x: inset, y: y, width: inner, height: h) }
      y += h + 4
    }
    if let frac = progressFraction {
      y += 2
      if apply {
        track.frame = CGRect(x: inset, y: y, width: inner, height: 6)
        fill.frame = CGRect(x: 0, y: 0, width: inner * frac, height: 6)
      }
      y += 10
    }
    if !captionView.isHidden {
      let h = ceil(captionView.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
      if apply { captionView.frame = CGRect(x: inset, y: y, width: inner, height: h) }
      y += h
    }
    return ceil(y + inset)
  }

  override func measure(_ width: CGFloat) -> CGFloat { layoutStat(width: width, apply: false) }
  override func naturalWidth() -> CGFloat { 150 }
  override var canShrink: Bool { true }
  override var minimumWidth: CGFloat { 96 }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard bounds.width > 0 else { return }
    _ = layoutStat(width: bounds.width, apply: true)
  }
}

// MARK: - BarChart

@MainActor
final class GenuiBarChartView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private struct Series {
    let label: String
    let tone: GenuiSeriesTone
  }

  private struct Item {
    let label: String
    let values: [Double]
  }

  private let titleLabel = UILabel()
  private let subtitleLabel = UILabel()
  private let captionLabel = UILabel()
  private let canvas = BarChartCanvasView()
  private var series: [Series] = []
  private var items: [Item] = []
  private var maxVal: Double = 1
  private var unit = ""
  private var showValues = true
  private let inset: CGFloat = 14

  override var genuiKind: String { "BarChart" }

  init() {
    super.init(frame: .zero)
    backgroundColor = .lodyInset
    layer.cornerRadius = LodyRadius.lg
    layer.cornerCurve = .continuous
    titleLabel.font = UIFont.dynamic(of: 15, weight: .semibold)
    titleLabel.textColor = .label
    titleLabel.numberOfLines = 0
    subtitleLabel.font = UIFont.dynamic(of: 12, weight: .regular)
    subtitleLabel.textColor = .secondaryLabel
    subtitleLabel.numberOfLines = 0
    captionLabel.font = UIFont.dynamic(of: 12, weight: .regular)
    captionLabel.textColor = .secondaryLabel
    captionLabel.numberOfLines = 0
    addSubview(titleLabel)
    addSubview(subtitleLabel)
    addSubview(canvas)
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
    unit = props.genuiString("unit")
    showValues = props["showValues"] == nil ? true : props.genuiBool("showValues", default: true)

    let rawSeries = props["series"]?.asArray ?? []
    series = rawSeries.enumerated().compactMap { idx, entry in
      guard let obj = entry.asObject else { return nil }
      let label = obj.genuiString("label")
      let tone = GenuiSeriesTone(obj.genuiOptionalString("tone"), default: chartDefaultTones[idx % chartDefaultTones.count])
      return Series(label: label, tone: tone)
    }

    let rawItems = props["items"]?.asArray ?? []
    var parsedItems: [Item] = []
    var computedMax = 0.0
    for entry in rawItems {
      guard let obj = entry.asObject else { continue }
      let label = obj.genuiString("label")
      var vals: [Double] = []
      if let arr = obj["values"]?.asArray {
        vals = arr.map { max(0, GenuiStyle.finite($0.asNumber ?? 0, default: 0)) }
      } else if let v = obj["value"]?.asNumber, v.isFinite {
        vals = [max(0, v)]
      }
      for v in vals { computedMax = max(computedMax, v) }
      parsedItems.append(Item(label: label, values: vals))
    }
    items = parsedItems
    let explicitMax = props["max"]?.asNumber
    if let explicitMax, explicitMax.isFinite, explicitMax > 0 {
      maxVal = explicitMax
    } else {
      maxVal = max(1, computedMax)
    }
    if series.isEmpty {
      let maxCols = max(1, items.map(\.values.count).max() ?? 1)
      series = (0..<maxCols).map { Series(label: "", tone: chartDefaultTones[$0 % chartDefaultTones.count]) }
    }
    canvas.configure(
      items: items.map { ($0.label, $0.values) },
      tones: series.map(\.tone),
      maxVal: maxVal,
      unit: unit,
      showValues: showValues
    )
    setNeedsLayout()
  }

  private func layoutChart(width: CGFloat, apply: Bool) -> CGFloat {
    let inner = max(1, width - inset * 2)
    var y = inset
    if !titleLabel.isHidden {
      let h = ceil(titleLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
      if apply { titleLabel.frame = CGRect(x: inset, y: y, width: inner, height: h) }
      y += h + 2
    }
    if !subtitleLabel.isHidden {
      let h = ceil(subtitleLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
      if apply { subtitleLabel.frame = CGRect(x: inset, y: y, width: inner, height: h) }
      y += h + 6
    } else if !titleLabel.isHidden {
      y += 6
    }
    let chartH = canvas.preferredHeight()
    if apply { canvas.frame = CGRect(x: inset, y: y, width: inner, height: chartH) }
    y += chartH
    if !captionLabel.isHidden {
      y += 8
      let h = ceil(captionLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
      if apply { captionLabel.frame = CGRect(x: inset, y: y, width: inner, height: h) }
      y += h
    }
    return ceil(y + inset)
  }

  override func measure(_ width: CGFloat) -> CGFloat { layoutChart(width: width, apply: false) }
  override func naturalWidth() -> CGFloat { 260 }
  override var canShrink: Bool { true }
  override var minimumWidth: CGFloat { 140 }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard bounds.width > 0 else { return }
    _ = layoutChart(width: bounds.width, apply: true)
  }
}

@MainActor
private final class BarChartCanvasView: UIView {
  private var items: [(label: String, values: [Double])] = []
  private var tones: [GenuiSeriesTone] = []
  private var maxVal: Double = 1
  private var unit = ""
  private var showValues = true

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .clear
    contentMode = .redraw
    lodyObserveTraitChanges([.userInterfaceStyle, .accessibilityContrast]) { (view: BarChartCanvasView, _) in
      view.setNeedsDisplay()
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  func configure(items: [(String, [Double])], tones: [GenuiSeriesTone], maxVal: Double, unit: String, showValues: Bool) {
    self.items = items
    self.tones = tones
    self.maxVal = max(1e-6, maxVal)
    self.unit = unit
    self.showValues = showValues
    setNeedsDisplay()
  }

  func preferredHeight() -> CGFloat {
    guard !items.isEmpty else { return 0 }
    let barCount = max(1, tones.count)
    let rowH = CGFloat(18 + barCount * 14 + max(0, barCount - 1) * 4)
    return CGFloat(items.count) * rowH + CGFloat(max(0, items.count - 1)) * 10
  }

  override func draw(_ rect: CGRect) {
    guard let ctx = UIGraphicsGetCurrentContext(), !items.isEmpty else { return }
    let labelFont = UIFont.dynamic(of: 12, weight: .medium)
    let valFont = UIFont.dynamic(of: 11, weight: .medium).withTabularNumbers()
    let labelColor = UIColor.label.resolvedColor(with: traitCollection)
    let secondaryColor = UIColor.secondaryLabel.resolvedColor(with: traitCollection)
    let trackColor = LodyUIColor.fillSecondary.resolvedColor(with: traitCollection)
    let valColW: CGFloat = showValues ? 52 : 0
    let barAreaW = max(16, bounds.width - valColW - (showValues ? 8 : 0))

    var y: CGFloat = 0
    for item in items {
      (item.label as NSString).draw(
        in: CGRect(x: 0, y: y, width: bounds.width, height: 16),
        withAttributes: [.font: labelFont, .foregroundColor: labelColor]
      )
      y += 18
      for (idx, val) in item.values.enumerated() {
        let frac = CGFloat(max(0, min(1, val / maxVal)))
        let barRect = CGRect(x: 0, y: y + 2, width: barAreaW, height: 10)
        ctx.setFillColor(trackColor.cgColor)
        UIBezierPath(roundedRect: barRect, cornerRadius: 4).fill()
        let tone = idx < tones.count ? tones[idx] : chartDefaultTones[idx % chartDefaultTones.count]
        ctx.setFillColor(tone.color.resolvedColor(with: traitCollection).cgColor)
        let fillW = max(frac > 0 ? 4 : 0, barAreaW * frac)
        UIBezierPath(roundedRect: CGRect(x: 0, y: y + 2, width: fillW, height: 10), cornerRadius: 4).fill()
        if showValues {
          let text = "\(GenuiNumberFormat.string(val))\(unit)"
          let style = NSMutableParagraphStyle()
          style.alignment = .right
          (text as NSString).draw(
            in: CGRect(x: barAreaW + 8, y: y, width: valColW, height: 14),
            withAttributes: [.font: valFont, .foregroundColor: secondaryColor, .paragraphStyle: style]
          )
        }
        y += 14 + (idx + 1 < item.values.count ? 4 : 0)
      }
      y += 10
    }
  }
}

// MARK: - Timeline

@MainActor
final class GenuiTimelineView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private struct RowSpec {
    let label: String
    let subtitle: String
    let startIdx: Int
    let endIdx: Int
    let tone: GenuiSeriesTone
    let badge: String
  }

  private let titleLabel = UILabel()
  private let subtitleLabel = UILabel()
  private let captionLabel = UILabel()
  private let canvas = TimelineCanvasView()
  private let inset: CGFloat = 14

  override var genuiKind: String { "Timeline" }

  init() {
    super.init(frame: .zero)
    backgroundColor = .lodyInset
    layer.cornerRadius = LodyRadius.lg
    layer.cornerCurve = .continuous
    titleLabel.font = UIFont.dynamic(of: 15, weight: .semibold)
    titleLabel.textColor = .label
    titleLabel.numberOfLines = 0
    subtitleLabel.font = UIFont.dynamic(of: 12, weight: .regular)
    subtitleLabel.textColor = .secondaryLabel
    subtitleLabel.numberOfLines = 0
    captionLabel.font = UIFont.dynamic(of: 12, weight: .regular)
    captionLabel.textColor = .secondaryLabel
    captionLabel.numberOfLines = 0
    addSubview(titleLabel)
    addSubview(subtitleLabel)
    addSubview(canvas)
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

    let columns = (props["columns"]?.asArray ?? []).map(\.jsString)
    let colCount = max(1, columns.count)
    func resolveColumn(_ value: GenuiValue?, default fallback: Int) -> Int {
      if case .number(let n)? = value, n.isFinite {
        return max(0, min(colCount - 1, Int(n.rounded())))
      }
      if case .string(let s)? = value, let idx = columns.firstIndex(of: s) {
        return idx
      }
      return fallback
    }

    let rawRows = props["rows"]?.asArray ?? []
    let parsedRows: [(String, String, Int, Int, GenuiSeriesTone, String)] = rawRows.enumerated().compactMap { idx, entry in
      guard let obj = entry.asObject else { return nil }
      let label = obj.genuiString("label")
      let sub = obj.genuiString("subtitle")
      let start = resolveColumn(obj["start"], default: 0)
      let end = max(start, resolveColumn(obj["end"], default: start))
      let tone = GenuiSeriesTone(obj.genuiOptionalString("tone"), default: chartDefaultTones[idx % chartDefaultTones.count])
      let badge = obj.genuiString("badge")
      return (label, sub, start, end, tone, badge)
    }
    canvas.configure(columns: columns, rows: parsedRows)
    setNeedsLayout()
  }

  private func layoutTimeline(width: CGFloat, apply: Bool) -> CGFloat {
    let inner = max(1, width - inset * 2)
    var y = inset
    if !titleLabel.isHidden {
      let h = ceil(titleLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
      if apply { titleLabel.frame = CGRect(x: inset, y: y, width: inner, height: h) }
      y += h + 2
    }
    if !subtitleLabel.isHidden {
      let h = ceil(subtitleLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
      if apply { subtitleLabel.frame = CGRect(x: inset, y: y, width: inner, height: h) }
      y += h + 6
    } else if !titleLabel.isHidden {
      y += 6
    }
    let h = canvas.preferredHeight()
    if apply { canvas.frame = CGRect(x: inset, y: y, width: inner, height: h) }
    y += h
    if !captionLabel.isHidden {
      y += 8
      let ch = ceil(captionLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
      if apply { captionLabel.frame = CGRect(x: inset, y: y, width: inner, height: ch) }
      y += ch
    }
    return ceil(y + inset)
  }

  override func measure(_ width: CGFloat) -> CGFloat { layoutTimeline(width: width, apply: false) }
  override func naturalWidth() -> CGFloat { 260 }
  override var canShrink: Bool { true }
  override var minimumWidth: CGFloat { 160 }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard bounds.width > 0 else { return }
    _ = layoutTimeline(width: bounds.width, apply: true)
  }
}

@MainActor
private final class TimelineCanvasView: UIView {
  private var columns: [String] = []
  private var rows: [(label: String, subtitle: String, start: Int, end: Int, tone: GenuiSeriesTone, badge: String)] = []

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .clear
    contentMode = .redraw
    lodyObserveTraitChanges([.userInterfaceStyle, .accessibilityContrast]) { (view: TimelineCanvasView, _) in
      view.setNeedsDisplay()
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  func configure(columns: [String], rows: [(String, String, Int, Int, GenuiSeriesTone, String)]) {
    self.columns = columns
    self.rows = rows
    setNeedsDisplay()
  }

  func preferredHeight() -> CGFloat {
    guard !rows.isEmpty else { return 0 }
    return 22 + CGFloat(rows.count) * 34
  }

  override func draw(_ rect: CGRect) {
    guard let ctx = UIGraphicsGetCurrentContext(), !rows.isEmpty else { return }
    let colCount = max(1, columns.count)
    let labelW = min(110, bounds.width * 0.34)
    let trackX = labelW + 8
    let trackW = max(40, bounds.width - trackX)
    let colW = trackW / CGFloat(colCount)

    let microFont = UIFont.dynamic(of: 10, weight: .medium)
    let rowFont = UIFont.dynamic(of: 12, weight: .medium)
    let secondary = UIColor.secondaryLabel.resolvedColor(with: traitCollection)
    let primary = UIColor.label.resolvedColor(with: traitCollection)
    let gridColor = LodyUIColor.borderSubtle.resolvedColor(with: traitCollection)

    for (i, col) in columns.enumerated() {
      let cx = trackX + CGFloat(i) * colW
      let style = NSMutableParagraphStyle()
      style.alignment = .center
      (col as NSString).draw(
        in: CGRect(x: cx, y: 0, width: colW, height: 16),
        withAttributes: [.font: microFont, .foregroundColor: secondary, .paragraphStyle: style]
      )
      ctx.setStrokeColor(gridColor.cgColor)
      ctx.setLineWidth(1)
      ctx.move(to: CGPoint(x: cx, y: 18))
      ctx.addLine(to: CGPoint(x: cx, y: bounds.height))
      ctx.strokePath()
    }

    var y: CGFloat = 22
    for row in rows {
      (row.label as NSString).draw(
        in: CGRect(x: 0, y: y + 4, width: labelW, height: 18),
        withAttributes: [.font: rowFont, .foregroundColor: primary]
      )
      let bx = trackX + CGFloat(row.start) * colW + 2
      let bw = max(10, CGFloat(row.end - row.start + 1) * colW - 4)
      let barRect = CGRect(x: bx, y: y + 4, width: bw, height: 20)
      ctx.setFillColor(row.tone.color.resolvedColor(with: traitCollection).cgColor)
      UIBezierPath(roundedRect: barRect, cornerRadius: 5).fill()
      if !row.badge.isEmpty {
        (row.badge as NSString).draw(
          in: barRect.insetBy(dx: 4, dy: 3),
          withAttributes: [.font: microFont, .foregroundColor: UIColor.white]
        )
      }
      y += 34
    }
  }
}

// MARK: - Flow / Flow:Node / Flow:Arrow / Flow:Split

@MainActor
final class GenuiFlowView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private let titleLabel = UILabel()
  private let subtitleLabel = UILabel()
  private let captionLabel = UILabel()
  private let content = GenuiStackView(axis: .vertical, gap: LodySpacing.sm)
  private let inset: CGFloat = 14

  override var genuiKind: String { "Flow" }

  init() {
    super.init(frame: .zero)
    backgroundColor = .lodyInset
    layer.cornerRadius = LodyRadius.lg
    layer.cornerCurve = .continuous
    titleLabel.numberOfLines = 0
    titleLabel.font = UIFont.dynamic(of: 15, weight: .semibold)
    titleLabel.textColor = .label
    subtitleLabel.numberOfLines = 0
    subtitleLabel.font = UIFont.dynamic(of: 13, weight: .regular)
    subtitleLabel.textColor = .secondaryLabel
    captionLabel.numberOfLines = 0
    captionLabel.font = UIFont.dynamic(of: 12, weight: .regular)
    captionLabel.textColor = .secondaryLabel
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
    let gapVal = max(0, GenuiStyle.finite(props.genuiNumber("gap", default: 8), default: 8))
    content.setGap(CGFloat(gapVal))
    content.applyChildren(node.children, context: context)
    setNeedsLayout()
  }

  private func layoutFlow(width: CGFloat, apply: Bool) -> CGFloat {
    let inner = max(1, width - inset * 2)
    var y = inset
    let hasHeader = !titleLabel.isHidden || !subtitleLabel.isHidden
    if !titleLabel.isHidden {
      let h = ceil(titleLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
      if apply { titleLabel.frame = CGRect(x: inset, y: y, width: inner, height: h) }
      y += h
    }
    if !subtitleLabel.isHidden {
      if !titleLabel.isHidden { y += 2 }
      let h = ceil(subtitleLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
      if apply { subtitleLabel.frame = CGRect(x: inset, y: y, width: inner, height: h) }
      y += h
    }
    if !content.children.isEmpty {
      if hasHeader { y += LodySpacing.sm }
      let h = content.measure(inner)
      if apply { content.frame = CGRect(x: inset, y: y, width: inner, height: h) }
      y += h
    } else if apply {
      content.frame = .zero
    }
    if !captionLabel.isHidden {
      y += LodySpacing.sm
      let h = ceil(captionLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
      if apply { captionLabel.frame = CGRect(x: inset, y: y, width: inner, height: h) }
      y += h
    }
    return ceil(y + inset)
  }

  override func measure(_ width: CGFloat) -> CGFloat { layoutFlow(width: width, apply: false) }
  override func naturalWidth() -> CGFloat { 260 }
  override var canShrink: Bool { true }
  override var minimumWidth: CGFloat { 120 }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard bounds.width > 0 else { return }
    _ = layoutFlow(width: bounds.width, apply: true)
  }
}

@MainActor
final class GenuiFlowNodeView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private let titleLabel = UILabel()
  private let subtitleLabel = UILabel()
  private let noteLabel = UILabel()
  private let itemsDivider = UIView()
  private var itemLabels: [UILabel] = []
  private let childStack = GenuiStackView(axis: .vertical, gap: 4)
  private var variant = "subtle"
  private var tone: GenuiTone = .neutral

  override var genuiKind: String { "Flow:Node" }

  init() {
    super.init(frame: .zero)
    layer.cornerRadius = LodyRadius.md
    layer.cornerCurve = .continuous
    titleLabel.numberOfLines = 0
    titleLabel.font = UIFont.dynamic(of: 14, weight: .semibold)
    subtitleLabel.numberOfLines = 0
    subtitleLabel.font = UIFont.dynamic(of: 12, weight: .regular)
    subtitleLabel.textColor = .secondaryLabel
    noteLabel.numberOfLines = 0
    noteLabel.font = UIFont.dynamic(of: 11, weight: .regular)
    noteLabel.textColor = .tertiaryLabel
    itemsDivider.backgroundColor = LodyUIColor.borderSubtle
    addSubview(titleLabel)
    addSubview(subtitleLabel)
    addSubview(noteLabel)
    addSubview(itemsDivider)
    addSubview(childStack)
    lodyObserveTraitChanges([.userInterfaceStyle, .accessibilityContrast]) { (view: GenuiFlowNodeView, _) in
      view.applyAppearance()
    }
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    let props = node.props
    let parsedItems: [String] = (props["items"]?.asArray ?? []).compactMap { entry in
      let s = entry.jsString
      return s.isEmpty ? nil : s
    }
    let rawVariant = props.genuiOptionalString("variant")?.lowercased()
    if rawVariant == "plain" || rawVariant == "subtle" || rawVariant == "outlined" || rawVariant == "tinted" {
      variant = rawVariant ?? "subtle"
    } else {
      variant = parsedItems.isEmpty ? "subtle" : "outlined"
    }
    tone = GenuiTone(props.genuiOptionalString("tone"))

    let rawAlign = props.genuiOptionalString("align")?.lowercased()
    let alignment: NSTextAlignment
    if rawAlign == "start" || rawAlign == "left" {
      alignment = .natural
    } else if rawAlign == "center" {
      alignment = .center
    } else {
      alignment = parsedItems.isEmpty ? .center : .natural
    }

    let title = props.genuiString("title")
    titleLabel.text = title
    titleLabel.isHidden = title.isEmpty
    titleLabel.textAlignment = alignment

    let subtitle = props.genuiString("subtitle")
    subtitleLabel.text = subtitle
    subtitleLabel.isHidden = subtitle.isEmpty
    subtitleLabel.textAlignment = alignment

    let note = props.genuiString("note")
    noteLabel.text = note
    noteLabel.isHidden = note.isEmpty
    noteLabel.textAlignment = alignment

    for old in itemLabels { old.removeFromSuperview() }
    itemLabels = parsedItems.map { text in
      let lbl = UILabel()
      lbl.numberOfLines = 0
      lbl.font = UIFont.dynamic(of: 12, weight: .regular)
      lbl.textColor = .label
      lbl.text = text
      addSubview(lbl)
      return lbl
    }
    itemsDivider.isHidden = itemLabels.isEmpty
    childStack.applyChildren(node.children, context: context)
    applyAppearance()
    setNeedsLayout()
  }

  private func applyAppearance() {
    let pair = GenuiToneSurface.colors(variant: variant, tone: tone)
    backgroundColor = pair.background
    if let border = pair.border {
      layer.borderWidth = 1
      layer.borderColor = border.resolvedColor(with: traitCollection).cgColor
    } else {
      layer.borderWidth = 0
      layer.borderColor = nil
    }
    if tone != .neutral && (variant == "outlined" || variant == "plain") {
      titleLabel.textColor = GenuiStyle.inkColor(for: tone)
    } else {
      titleLabel.textColor = .label
    }
  }

  private func layoutNode(width: CGFloat, apply: Bool) -> CGFloat {
    let padX: CGFloat = 14
    let padY: CGFloat = variant == "plain" ? 6 : 10
    let inner = max(1, width - padX * 2)
    var y = padY
    var hasPrev = false

    func place(_ label: UILabel, gap: CGFloat = 4) {
      guard !label.isHidden else { return }
      if hasPrev { y += gap }
      let h = ceil(label.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
      if apply { label.frame = CGRect(x: padX, y: y, width: inner, height: h) }
      y += h
      hasPrev = true
    }

    place(titleLabel)
    place(subtitleLabel)
    place(noteLabel)

    if !itemLabels.isEmpty {
      if hasPrev { y += 6 }
      if apply { itemsDivider.frame = CGRect(x: padX, y: y, width: inner, height: 1) }
      y += 7
      for lbl in itemLabels {
        let h = ceil(lbl.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
        if apply { lbl.frame = CGRect(x: padX, y: y, width: inner, height: h) }
        y += h + 3
      }
      hasPrev = true
    }

    if !childStack.children.isEmpty {
      if hasPrev { y += 4 }
      let h = childStack.measure(inner)
      if apply { childStack.frame = CGRect(x: padX, y: y, width: inner, height: h) }
      y += h
    } else if apply {
      childStack.frame = .zero
    }
    return ceil(y + padY)
  }

  override func measure(_ width: CGFloat) -> CGFloat { layoutNode(width: width, apply: false) }
  override func naturalWidth() -> CGFloat { 200 }
  override var canShrink: Bool { true }
  override var minimumWidth: CGFloat { 96 }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard bounds.width > 0 else { return }
    _ = layoutNode(width: bounds.width, apply: true)
  }
}

@MainActor
final class GenuiFlowArrowView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private let labelView = UILabel()
  private var tone: GenuiTone = .neutral
  private var isLine = false

  override var genuiKind: String { "Flow:Arrow" }

  init() {
    super.init(frame: .zero)
    contentMode = .redraw
    labelView.font = UIFont.dynamic(of: 11, weight: .regular)
    labelView.textColor = .secondaryLabel
    labelView.textAlignment = .center
    labelView.numberOfLines = 0
    addSubview(labelView)
    lodyObserveTraitChanges([.userInterfaceStyle, .accessibilityContrast]) { (view: GenuiFlowArrowView, _) in
      view.setNeedsDisplay()
    }
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    tone = GenuiTone(node.props.genuiOptionalString("tone"))
    isLine = node.props.genuiOptionalString("variant")?.lowercased() == "line"
    let lbl = node.props.genuiString("label")
    labelView.text = lbl
    labelView.isHidden = lbl.isEmpty
    setNeedsDisplay()
    setNeedsLayout()
  }

  override func measure(_ width: CGFloat) -> CGFloat {
    let arrowH: CGFloat = isLine ? 18 : 22
    guard !labelView.isHidden else { return arrowH }
    let lh = ceil(labelView.sizeThatFits(CGSize(width: max(1, width), height: .greatestFiniteMagnitude)).height)
    return arrowH + 2 + lh
  }

  override func naturalWidth() -> CGFloat { 80 }
  override var canShrink: Bool { true }
  override var minimumWidth: CGFloat { 24 }

  override func layoutSubviews() {
    super.layoutSubviews()
    let arrowH: CGFloat = isLine ? 18 : 22
    if !labelView.isHidden {
      let lh = ceil(labelView.sizeThatFits(CGSize(width: max(1, bounds.width), height: .greatestFiniteMagnitude)).height)
      labelView.frame = CGRect(x: 0, y: arrowH + 2, width: bounds.width, height: lh)
    }
    setNeedsDisplay()
  }

  override func draw(_ rect: CGRect) {
    guard let ctx = UIGraphicsGetCurrentContext(), bounds.width > 0 else { return }
    let arrowH: CGFloat = isLine ? 18 : 22
    let ink: UIColor
    if tone == .neutral {
      ink = .tertiaryLabel
    } else {
      ink = GenuiStyle.inkColor(for: tone)
    }
    ctx.setStrokeColor(ink.resolvedColor(with: traitCollection).cgColor)
    ctx.setLineWidth(1.5)
    ctx.setLineCap(.round)
    let cx = bounds.width / 2
    ctx.move(to: CGPoint(x: cx, y: 2))
    ctx.addLine(to: CGPoint(x: cx, y: arrowH - 3))
    if !isLine {
      let tipY = arrowH - 2
      ctx.move(to: CGPoint(x: cx - 4, y: tipY - 4))
      ctx.addLine(to: CGPoint(x: cx, y: tipY))
      ctx.move(to: CGPoint(x: cx + 4, y: tipY - 4))
      ctx.addLine(to: CGPoint(x: cx, y: tipY))
    }
    ctx.strokePath()
  }
}

@MainActor
final class GenuiFlowSplitView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private let connectorView = FlowSplitConnectorView()
  private var labelViews: [UILabel] = []
  private let grid = GenuiGridView()
  private var cols = 2
  private var gap: CGFloat = 10
  private var showConnector = false
  private var labels: [String] = []

  override var genuiKind: String { "Flow:Split" }

  init() {
    super.init(frame: .zero)
    addSubview(connectorView)
    addSubview(grid)
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    let props = node.props
    let count = max(1, node.children.count)
    let requestedCols = props["cols"]?.asNumber
    if let requestedCols, requestedCols.isFinite {
      cols = max(1, min(4, Int(requestedCols.rounded())))
    } else {
      cols = max(1, min(4, count))
    }
    gap = CGFloat(max(0, GenuiStyle.finite(props.genuiNumber("gap", default: 10), default: 10)))
    labels = (props["labels"]?.asArray ?? []).map(\.jsString)
    let hasLabels = labels.contains { !$0.isEmpty }
    showConnector = (props.genuiBool("connector") || hasLabels) && cols >= 2
    connectorView.isHidden = !showConnector
    connectorView.cols = cols

    for old in labelViews { old.removeFromSuperview() }
    labelViews = []
    if showConnector && hasLabels {
      for i in 0..<cols {
        let lbl = UILabel()
        lbl.font = UIFont.dynamic(of: 11, weight: .regular)
        lbl.textColor = .secondaryLabel
        lbl.textAlignment = .center
        lbl.text = i < labels.count ? labels[i] : ""
        addSubview(lbl)
        labelViews.append(lbl)
      }
    }

    let gridNode = GenuiRenderedNode.element(
      tag: "Grid",
      props: ["cols": .number(Double(cols)), "gap": .number(Double(gap))],
      children: node.children
    )
    grid.apply(gridNode, context: context)
    setNeedsLayout()
  }

  private func layoutSplit(width: CGFloat, apply: Bool) -> CGFloat {
    var y: CGFloat = 0
    if showConnector {
      if apply { connectorView.frame = CGRect(x: 0, y: 0, width: width, height: 20) }
      y += 20
      if !labelViews.isEmpty {
        let colW = max(1, (width - gap * CGFloat(max(0, cols - 1))) / CGFloat(cols))
        var maxLH: CGFloat = 0
        for (i, lbl) in labelViews.enumerated() {
          let lh = ceil(lbl.sizeThatFits(CGSize(width: colW, height: .greatestFiniteMagnitude)).height)
          maxLH = max(maxLH, lh)
          if apply {
            lbl.frame = CGRect(x: CGFloat(i) * (colW + gap), y: y, width: colW, height: lh)
          }
        }
        y += maxLH + 4
      }
    }
    let gridH = grid.measure(width)
    if apply { grid.frame = CGRect(x: 0, y: y, width: width, height: gridH) }
    return ceil(y + gridH)
  }

  override func measure(_ width: CGFloat) -> CGFloat { layoutSplit(width: width, apply: false) }
  override func naturalWidth() -> CGFloat { 240 }
  override var canShrink: Bool { true }
  override var minimumWidth: CGFloat { 120 }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard bounds.width > 0 else { return }
    _ = layoutSplit(width: bounds.width, apply: true)
  }
}

@MainActor
private final class FlowSplitConnectorView: UIView {
  var cols = 2 { didSet { setNeedsDisplay() } }

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .clear
    contentMode = .redraw
    lodyObserveTraitChanges([.userInterfaceStyle, .accessibilityContrast]) { (view: FlowSplitConnectorView, _) in
      view.setNeedsDisplay()
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func draw(_ rect: CGRect) {
    guard let ctx = UIGraphicsGetCurrentContext(), cols >= 2, bounds.width > 0 else { return }
    ctx.setStrokeColor(LodyUIColor.borderStrong.resolvedColor(with: traitCollection).cgColor)
    ctx.setLineWidth(1.5)
    let colW = bounds.width / CGFloat(cols)
    let firstX = colW * 0.5
    let lastX = bounds.width - colW * 0.5
    let midY = bounds.height * 0.45
    ctx.move(to: CGPoint(x: bounds.width / 2, y: 0))
    ctx.addLine(to: CGPoint(x: bounds.width / 2, y: midY))
    ctx.move(to: CGPoint(x: firstX, y: midY))
    ctx.addLine(to: CGPoint(x: lastX, y: midY))
    for i in 0..<cols {
      let x = colW * (CGFloat(i) + 0.5)
      ctx.move(to: CGPoint(x: x, y: midY))
      ctx.addLine(to: CGPoint(x: x, y: bounds.height))
    }
    ctx.strokePath()
  }
}

// MARK: - Chart (`bar` / `line` / `pie`)

@MainActor
final class GenuiChartView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  fileprivate struct SeriesSpec {
    let dataKey: String
    let label: String
    let kind: String
    let tone: GenuiSeriesTone
    let valuePrefix: String
    let valueSuffix: String
  }

  private let titleLabel = UILabel()
  private let subtitleLabel = UILabel()
  private let captionLabel = UILabel()
  private let canvas = ChartPlotCanvasView()
  private var hasCardChrome = false
  private var chartHeight: CGFloat = 190
  private var onSelect: GenuiValue?
  private var context: GenuiRenderContext?

  override var genuiKind: String { "Chart" }

  init() {
    super.init(frame: .zero)
    layer.cornerRadius = LodyRadius.lg
    layer.cornerCurve = .continuous
    titleLabel.font = UIFont.dynamic(of: 15, weight: .semibold)
    titleLabel.textColor = .label
    titleLabel.numberOfLines = 0
    subtitleLabel.font = UIFont.dynamic(of: 12, weight: .regular)
    subtitleLabel.textColor = .secondaryLabel
    subtitleLabel.numberOfLines = 0
    captionLabel.font = UIFont.dynamic(of: 12, weight: .regular)
    captionLabel.textColor = .secondaryLabel
    captionLabel.numberOfLines = 0
    canvas.onSelectIndex = { [weak self] idx in
      guard let self else { return }
      self.context?.invoke(self.onSelect, arguments: [.number(Double(idx))])
    }
    addSubview(titleLabel)
    addSubview(subtitleLabel)
    addSubview(canvas)
    addSubview(captionLabel)
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    self.context = context
    let props = node.props
    onSelect = props.genuiFunction("onSelect")
    let title = props.genuiString("title")
    let subtitle = props.genuiString("subtitle")
    let caption = props.genuiString("caption")
    titleLabel.text = title
    titleLabel.isHidden = title.isEmpty
    subtitleLabel.text = subtitle
    subtitleLabel.isHidden = subtitle.isEmpty
    captionLabel.text = caption
    captionLabel.isHidden = caption.isEmpty
    hasCardChrome = !title.isEmpty || !subtitle.isEmpty || !caption.isEmpty
    backgroundColor = hasCardChrome ? .lodyInset : .clear

    let kindRaw = props.genuiOptionalString("type")?.lowercased() ?? "bar"
    let kind: String
    if kindRaw == "line" || kindRaw == "pie" {
      kind = kindRaw
    } else {
      kind = "bar"
    }
    let xKey = props.genuiOptionalString("xKey") ?? "name"
    let prefix = props.genuiString("valuePrefix")
    let suffix = props.genuiString("valueSuffix")
    let showDots = props["showDots"] == nil ? true : props.genuiBool("showDots", default: true)
    let rawHeight = GenuiStyle.finite(props.genuiNumber("height", default: 190), default: 190)
    chartHeight = CGFloat(max(120, min(360, rawHeight)))
    let controlledSelected: Int?
    if case .number(let idx)? = props["selectedIndex"], idx.isFinite {
      controlledSelected = Int(idx.rounded())
    } else {
      controlledSelected = nil
    }

    let rows: [[String: GenuiValue]] = (props["data"]?.asArray ?? []).compactMap(\.asObject)
    let rawSeries = props["series"]?.asArray ?? []
    var series: [SeriesSpec] = rawSeries.enumerated().compactMap { idx, entry in
      guard let obj = entry.asObject else { return nil }
      let key = obj.genuiOptionalString("dataKey") ?? obj.genuiOptionalString("key") ?? ""
      guard !key.isEmpty else { return nil }
      let label = obj.genuiOptionalString("label") ?? key
      let sKind = obj.genuiOptionalString("type")?.lowercased() ?? (kind == "line" ? "line" : "bar")
      let tone = GenuiSeriesTone(
        obj.genuiOptionalString("tone") ?? obj.genuiOptionalString("color"),
        default: chartDefaultTones[idx % chartDefaultTones.count]
      )
      return SeriesSpec(
        dataKey: key,
        label: label,
        kind: sKind,
        tone: tone,
        valuePrefix: obj.genuiOptionalString("valuePrefix") ?? prefix,
        valueSuffix: obj.genuiOptionalString("valueSuffix") ?? suffix
      )
    }
    if series.isEmpty, let sample = rows.first {
      let keys = sample.keys.sorted().filter { key in
        guard key != xKey else { return false }
        return sample[key]?.asNumber != nil
      }
      series = keys.enumerated().map { idx, key in
        SeriesSpec(
          dataKey: key,
          label: key,
          kind: kind == "line" ? "line" : "bar",
          tone: chartDefaultTones[idx % chartDefaultTones.count],
          valuePrefix: prefix,
          valueSuffix: suffix
        )
      }
    }
    canvas.configure(
      kind: kind,
      xKey: xKey,
      rows: rows,
      series: series,
      showDots: showDots,
      controlledSelected: controlledSelected
    )
    setNeedsLayout()
  }

  private func layoutChart(width: CGFloat, apply: Bool) -> CGFloat {
    let inset: CGFloat = hasCardChrome ? 14 : 0
    let inner = max(1, width - inset * 2)
    var y = inset
    if !titleLabel.isHidden {
      let h = ceil(titleLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
      if apply { titleLabel.frame = CGRect(x: inset, y: y, width: inner, height: h) }
      y += h + 2
    }
    if !subtitleLabel.isHidden {
      let h = ceil(subtitleLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
      if apply { subtitleLabel.frame = CGRect(x: inset, y: y, width: inner, height: h) }
      y += h + 6
    } else if !titleLabel.isHidden {
      y += 6
    }
    let plotH = canvas.preferredHeight(targetHeight: chartHeight)
    if apply { canvas.frame = CGRect(x: inset, y: y, width: inner, height: plotH) }
    y += plotH
    if !captionLabel.isHidden {
      y += 8
      let h = ceil(captionLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
      if apply { captionLabel.frame = CGRect(x: inset, y: y, width: inner, height: h) }
      y += h
    }
    return ceil(y + inset)
  }

  override func measure(_ width: CGFloat) -> CGFloat { layoutChart(width: width, apply: false) }
  override func naturalWidth() -> CGFloat { 260 }
  override var canShrink: Bool { true }
  override var minimumWidth: CGFloat { 150 }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard bounds.width > 0 else { return }
    _ = layoutChart(width: bounds.width, apply: true)
  }
}

@MainActor
private final class ChartPlotCanvasView: UIView {
  private var kind = "bar"
  private var xKey = "name"
  private var rows: [[String: GenuiValue]] = []
  private var series: [GenuiChartView.SeriesSpec] = []
  private var showDots = true
  private var selectedIndex: Int?
  private var controlledSelected: Int?
  var onSelectIndex: ((Int) -> Void)?

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .clear
    contentMode = .redraw
    let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
    addGestureRecognizer(tap)
    lodyObserveTraitChanges([.userInterfaceStyle, .accessibilityContrast]) { (view: ChartPlotCanvasView, _) in
      view.setNeedsDisplay()
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  func configure(
    kind: String,
    xKey: String,
    rows: [[String: GenuiValue]],
    series: [GenuiChartView.SeriesSpec],
    showDots: Bool,
    controlledSelected: Int?
  ) {
    self.kind = kind
    self.xKey = xKey
    self.rows = rows
    self.series = series
    self.showDots = showDots
    self.controlledSelected = controlledSelected
    if let controlledSelected {
      self.selectedIndex = controlledSelected
    }
    setNeedsDisplay()
  }

  func preferredHeight(targetHeight: CGFloat) -> CGFloat {
    if rows.isEmpty || series.isEmpty { return 36 }
    if kind == "pie" {
      return max(140, CGFloat(rows.count) * 24 + 16)
    }
    return targetHeight + 24
  }

  @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
    guard !rows.isEmpty, bounds.width > 0 else { return }
    let pt = gesture.location(in: self)
    if kind == "pie" {
      let side = min(132, bounds.height)
      let cx = side / 2
      let cy = bounds.height / 2
      if pt.x <= side {
        let s0 = series.first
        let vals = rows.map { max(0, $0.genuiNumber(s0?.dataKey ?? "", default: 0)) }
        let total = max(1e-6, vals.reduce(0, +))
        var deg = atan2(Double(pt.y - cy), Double(pt.x - cx)) * 180 / .pi + 90
        if deg < 0 { deg += 360 }
        var acc = 0.0
        for (i, v) in vals.enumerated() {
          let sweep = (v / total) * 360
          if deg >= acc && deg <= acc + sweep {
            selectIndex(i)
            return
          }
          acc += sweep
        }
      }
      return
    }
    let plotX: CGFloat = 42
    let plotW = max(1, bounds.width - plotX)
    guard pt.x >= plotX else { return }
    let idx = max(0, min(rows.count - 1, Int(((pt.x - plotX) / plotW) * CGFloat(rows.count))))
    selectIndex(idx)
  }

  private func selectIndex(_ idx: Int) {
    if controlledSelected == nil {
      selectedIndex = idx
      setNeedsDisplay()
    }
    onSelectIndex?(idx)
  }

  override func draw(_ rect: CGRect) {
    guard let ctx = UIGraphicsGetCurrentContext() else { return }
    let microFont = UIFont.dynamic(of: 10, weight: .regular).withTabularNumbers()
    let bodyFont = UIFont.dynamic(of: 12, weight: .medium)
    let secondary = UIColor.secondaryLabel.resolvedColor(with: traitCollection)
    let primary = UIColor.label.resolvedColor(with: traitCollection)
    let gridColor = LodyUIColor.borderSubtle.resolvedColor(with: traitCollection)

    if rows.isEmpty || series.isEmpty {
      let style = NSMutableParagraphStyle()
      style.alignment = .center
      ("No data" as NSString).draw(
        in: CGRect(x: 0, y: 8, width: bounds.width, height: 20),
        withAttributes: [.font: bodyFont, .foregroundColor: secondary, .paragraphStyle: style]
      )
      return
    }

    if kind == "pie" {
      drawPie(ctx: ctx, bodyFont: bodyFont, microFont: microFont, primary: primary, secondary: secondary)
      return
    }

    let allVals = rows.flatMap { r in series.map { r.genuiNumber($0.dataKey, default: 0) } }
    let minVal = min(0, allVals.min() ?? 0)
    let maxVal = max(1, allVals.max() ?? 1)
    let range = max(1e-6, maxVal - minVal)

    let legendH: CGFloat = 20
    let xAxisH: CGFloat = 18
    let plotX: CGFloat = 44
    let plotY: CGFloat = legendH + 4
    let plotW = max(20, bounds.width - plotX - 4)
    let plotH = max(40, bounds.height - plotY - xAxisH - 4)

    // Legend / active readout
    var lx: CGFloat = 0
    for s in series {
      let dot = CGRect(x: lx, y: 5, width: 8, height: 8)
      ctx.setFillColor(s.tone.color.resolvedColor(with: traitCollection).cgColor)
      ctx.fillEllipse(in: dot)
      lx += 12
      let w = ceil((s.label as NSString).size(withAttributes: [.font: microFont]).width)
      (s.label as NSString).draw(
        in: CGRect(x: lx, y: 2, width: min(w + 2, 100), height: 14),
        withAttributes: [.font: microFont, .foregroundColor: secondary]
      )
      lx += min(w + 2, 100) + 10
    }
    if let sel = selectedIndex, sel >= 0, sel < rows.count {
      let row = rows[sel]
      let readout = series.map { s in
        "\(s.valuePrefix)\(formatChartNumber(row.genuiNumber(s.dataKey, default: 0)))\(s.valueSuffix)"
      }.joined(separator: " · ")
      let text = "\(row.genuiString(xKey)): \(readout)"
      let style = NSMutableParagraphStyle()
      style.alignment = .right
      (text as NSString).draw(
        in: CGRect(x: lx, y: 2, width: max(0, bounds.width - lx), height: 14),
        withAttributes: [.font: microFont, .foregroundColor: primary, .paragraphStyle: style]
      )
    }

    func yOf(_ v: Double) -> CGFloat {
      plotY + plotH * CGFloat(1 - (v - minVal) / range)
    }
    let zeroY = max(plotY, min(plotY + plotH, yOf(0)))

    // Gridlines and Y ticks
    let firstSeries = series[0]
    for t in 0...2 {
      let gy = plotY + plotH * CGFloat(t) / 2
      ctx.setStrokeColor(gridColor.cgColor)
      ctx.setLineWidth(1)
      ctx.move(to: CGPoint(x: plotX, y: gy))
      ctx.addLine(to: CGPoint(x: plotX + plotW, y: gy))
      ctx.strokePath()
      let tickVal = maxVal - range * Double(t) / 2
      let tickStr = "\(firstSeries.valuePrefix)\(formatChartNumber(tickVal))\(firstSeries.valueSuffix)"
      let style = NSMutableParagraphStyle()
      style.alignment = .right
      (tickStr as NSString).draw(
        in: CGRect(x: 0, y: gy - 7, width: plotX - 6, height: 14),
        withAttributes: [.font: microFont, .foregroundColor: secondary, .paragraphStyle: style]
      )
    }

    let slotW = plotW / CGFloat(rows.count)
    if let sel = selectedIndex, sel >= 0, sel < rows.count {
      ctx.setFillColor(primary.withAlphaComponent(0.06).cgColor)
      let hi = CGRect(x: plotX + CGFloat(sel) * slotW + 2, y: plotY, width: max(2, slotW - 4), height: plotH)
      UIBezierPath(roundedRect: hi, cornerRadius: 5).fill()
    }

    let barSeries = series.enumerated().filter { $0.element.kind != "line" }
    if !barSeries.isEmpty {
      let groupW = slotW * 0.72
      let barGap: CGFloat = barSeries.count > 1 ? 3 : 0
      let barW = max(4, (groupW - barGap * CGFloat(barSeries.count - 1)) / CGFloat(barSeries.count))
      for (rIdx, row) in rows.enumerated() {
        let groupStart = plotX + CGFloat(rIdx) * slotW + (slotW - groupW) / 2
        for (bIdx, pair) in barSeries.enumerated() {
          let v = row.genuiNumber(pair.element.dataKey, default: 0)
          let yv = yOf(v)
          let top = min(yv, zeroY)
          let h = max(2, abs(zeroY - yv))
          let bx = groupStart + CGFloat(bIdx) * (barW + barGap)
          ctx.setFillColor(pair.element.tone.color.resolvedColor(with: traitCollection).cgColor)
          UIBezierPath(roundedRect: CGRect(x: bx, y: top, width: barW, height: h), cornerRadius: min(4, barW / 2)).fill()
        }
      }
    }

    let lineSeries = series.filter { $0.kind == "line" }
    for s in lineSeries {
      let color = s.tone.color.resolvedColor(with: traitCollection)
      let pts = rows.enumerated().map { rIdx, row -> CGPoint in
        let x = rows.count == 1 ? plotX + plotW / 2 : plotX + (CGFloat(rIdx) + 0.5) * slotW
        return CGPoint(x: x, y: yOf(row.genuiNumber(s.dataKey, default: 0)))
      }
      ctx.setStrokeColor(color.cgColor)
      ctx.setLineWidth(2.5)
      ctx.setLineCap(.round)
      ctx.setLineJoin(.round)
      for (i, pt) in pts.enumerated() {
        if i == 0 { ctx.move(to: pt) } else { ctx.addLine(to: pt) }
      }
      ctx.strokePath()
      if showDots {
        ctx.setFillColor(color.cgColor)
        for (i, pt) in pts.enumerated() {
          let r: CGFloat = selectedIndex == i ? 4.5 : 3
          ctx.fillEllipse(in: CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2))
        }
      }
    }

    // X labels
    let step = max(1, (rows.count + 5) / 6)
    for (idx, row) in rows.enumerated() where idx % step == 0 || idx == rows.count - 1 {
      let lx = plotX + CGFloat(idx) * slotW
      let style = NSMutableParagraphStyle()
      style.alignment = .center
      (row.genuiString(xKey) as NSString).draw(
        in: CGRect(x: lx, y: plotY + plotH + 4, width: slotW, height: 14),
        withAttributes: [.font: microFont, .foregroundColor: selectedIndex == idx ? primary : secondary, .paragraphStyle: style]
      )
    }
  }

  private func drawPie(
    ctx: CGContext,
    bodyFont: UIFont,
    microFont: UIFont,
    primary: UIColor,
    secondary: UIColor
  ) {
    let s0 = series[0]
    let vals = rows.map { max(0, $0.genuiNumber(s0.dataKey, default: 0)) }
    let total = max(1e-6, vals.reduce(0, +))
    let side = min(132, bounds.height)
    let center = CGPoint(x: side / 2, y: bounds.height / 2)
    let ringW = side * 0.22
    let radius = side / 2 - ringW / 2 - 4

    var startAngle = -CGFloat.pi / 2
    for (idx, v) in vals.enumerated() {
      let sweep = CGFloat((v / total) * Double.pi * 2)
      let tone = GenuiSeriesTone(rows[idx].genuiOptionalString("tone"), default: chartDefaultTones[idx % chartDefaultTones.count])
      if sweep > 0.01 {
        ctx.setStrokeColor(tone.color.resolvedColor(with: traitCollection).cgColor)
        ctx.setLineWidth(selectedIndex == idx ? ringW + 3 : ringW)
        ctx.addArc(center: center, radius: radius, startAngle: startAngle, endAngle: startAngle + max(0.01, sweep - 0.025), clockwise: false)
        ctx.strokePath()
      }
      startAngle += sweep
    }

    let legendX = side + 14
    let legendW = max(40, bounds.width - legendX)
    var ly: CGFloat = 8
    for (idx, row) in rows.enumerated() {
      let tone = GenuiSeriesTone(row.genuiOptionalString("tone"), default: chartDefaultTones[idx % chartDefaultTones.count])
      ctx.setFillColor(tone.color.resolvedColor(with: traitCollection).cgColor)
      ctx.fillEllipse(in: CGRect(x: legendX, y: ly + 5, width: 8, height: 8))
      let v = vals[idx]
      let pct = Int(((v / total) * 100).rounded())
      let valStr = "\(s0.valuePrefix)\(formatChartNumber(v))\(s0.valueSuffix)  \(pct)%"
      let valW = min(legendW * 0.45, ceil((valStr as NSString).size(withAttributes: [.font: microFont]).width) + 4)
      let lblW = max(10, legendW - 14 - valW)
      (row.genuiString(xKey, default: "\(idx + 1)") as NSString).draw(
        in: CGRect(x: legendX + 12, y: ly + 1, width: lblW, height: 18),
        withAttributes: [.font: bodyFont, .foregroundColor: primary]
      )
      let style = NSMutableParagraphStyle()
      style.alignment = .right
      (valStr as NSString).draw(
        in: CGRect(x: bounds.width - valW, y: ly + 2, width: valW, height: 16),
        withAttributes: [.font: microFont, .foregroundColor: secondary, .paragraphStyle: style]
      )
      ly += 24
    }
  }
}
