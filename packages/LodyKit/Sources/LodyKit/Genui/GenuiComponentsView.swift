import LodyDesignSystem
import UIKit

// Structured content and extended control primitives on iOS: `List` / `List:Item`,
// `CodeBlock`, `Diff`, `Link`, `Accordion` / `Accordion:Item`, `Table` / `Table:Row` / `Table:Cell`,
// `NumberField`, `Textarea`, `SegmentedControl`, and `RadioGroup` / `Radio`.

struct GenuiChoiceOption {
  let value: String
  let rawValue: GenuiValue
  let label: String
  let disabled: Bool

  static func parse(from props: [String: GenuiValue]) -> [GenuiChoiceOption] {
    guard let array = (props["options"] ?? props["items"])?.asArray else { return [] }
    return array.map { item in
      if let fields = item.asObject {
        let raw = fields["value"] ?? .string("")
        let valueStr = fields.genuiString("value")
        let label = fields.genuiOptionalString("label") ?? valueStr
        let disabled = fields.genuiBool("disabled")
        return GenuiChoiceOption(value: valueStr, rawValue: raw, label: label, disabled: disabled)
      }
      let text = item.jsString
      return GenuiChoiceOption(value: text, rawValue: item, label: text, disabled: false)
    }
  }
}

// MARK: - List / List:Item

@MainActor
final class GenuiListView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private struct RowEntry {
    let markerLabel: UILabel?
    let content: GenuiStackView
  }

  private var entries: [RowEntry] = []
  private var gap: CGFloat = 6

  override var genuiKind: String { "List" }

  init() {
    super.init(frame: .zero)
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    let marker = node.props.genuiOptionalString("marker")?.lowercased() ?? "bullet"
    gap = CGFloat(max(0, GenuiStyle.finite(node.props.genuiNumber("gap", default: 6), default: 6)))
    for entry in entries {
      entry.markerLabel?.removeFromSuperview()
      entry.content.removeFromSuperview()
    }
    entries = []

    let listItems = node.children.filter { child in
      if case .element("List:Item", _, _) = child { return true }
      return false
    }
    let source = listItems.isEmpty ? node.children : listItems
    for (idx, child) in source.enumerated() {
      let markerLbl: UILabel?
      if marker == "none" {
        markerLbl = nil
      } else {
        let lbl = UILabel()
        lbl.font = GenuiStyle.bodyFont().withTabularNumbers()
        lbl.textColor = .secondaryLabel
        lbl.text = marker == "number" ? "\(idx + 1)." : "•"
        addSubview(lbl)
        markerLbl = lbl
      }
      let stack = GenuiStackView(axis: .vertical, gap: 4)
      if case .element("List:Item", _, let grandChildren) = child {
        stack.applyChildren(grandChildren, context: context)
      } else {
        stack.applyChildren([child], context: context)
      }
      addSubview(stack)
      entries.append(RowEntry(markerLabel: markerLbl, content: stack))
    }
    setNeedsLayout()
  }

  private func layoutList(width: CGFloat, apply: Bool) -> CGFloat {
    var y: CGFloat = 0
    for (idx, entry) in entries.enumerated() {
      if idx > 0 { y += gap }
      let markerW: CGFloat
      if let lbl = entry.markerLabel {
        markerW = max(14, ceil(lbl.sizeThatFits(CGSize(width: 40, height: 30)).width)) + 6
      } else {
        markerW = 0
      }
      let contentW = max(1, width - markerW)
      let contentH = max(entry.content.measure(contentW), 18)
      if apply {
        if let lbl = entry.markerLabel {
          let lh = ceil(lbl.font.lineHeight)
          lbl.frame = CGRect(x: 0, y: y, width: markerW - 6, height: lh)
        }
        entry.content.frame = CGRect(x: markerW, y: y, width: contentW, height: contentH)
      }
      y += contentH
    }
    return ceil(y)
  }

  override func measure(_ width: CGFloat) -> CGFloat { layoutList(width: width, apply: false) }
  override func naturalWidth() -> CGFloat { 220 }
  override var canShrink: Bool { true }
  override var minimumWidth: CGFloat { 80 }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard bounds.width > 0 else { return }
    _ = layoutList(width: bounds.width, apply: true)
  }
}

// MARK: - CodeBlock

@MainActor
final class GenuiCodeBlockView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private let headerLabel = UILabel()
  private let copyButton = UIButton(type: .system)
  private let headerDivider = UIView()
  private let scrollView = UIScrollView()
  private let codeLabel = UILabel()
  private var codeText = ""
  private var hasHeader = false

  override var genuiKind: String { "CodeBlock" }

  init() {
    super.init(frame: .zero)
    backgroundColor = LodyUIColor.fillTertiary
    layer.cornerRadius = LodyRadius.md
    layer.cornerCurve = .continuous
    layer.borderWidth = 1
    clipsToBounds = true
    headerLabel.font = UIFont.dynamic(of: 12, weight: .medium)
    headerLabel.textColor = .secondaryLabel
    copyButton.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      UIPasteboard.general.string = self.codeText
      self.updateCopyTitle(copied: true)
    }, for: .touchUpInside)
    updateCopyTitle(copied: false)
    headerDivider.backgroundColor = LodyUIColor.borderSubtle
    scrollView.showsHorizontalScrollIndicator = true
    scrollView.showsVerticalScrollIndicator = false
    codeLabel.numberOfLines = 0
    codeLabel.font = UIFont.lodySFMono(ofSize: 12.5 * UIFont.dynamicScale(), weight: .regular)
    codeLabel.textColor = .label
    addSubview(headerLabel)
    addSubview(copyButton)
    addSubview(headerDivider)
    addSubview(scrollView)
    scrollView.addSubview(codeLabel)
    applyBorder()
    lodyObserveTraitChanges([.userInterfaceStyle, .accessibilityContrast]) { (view: GenuiCodeBlockView, _) in
      view.applyBorder()
    }
  }

  private func applyBorder() {
    layer.borderColor = LodyUIColor.borderSubtle.resolvedColor(with: traitCollection).cgColor
  }

  private func updateCopyTitle(copied: Bool) {
    var config = UIButton.Configuration.plain()
    config.title = copied ? "Copied" : "Copy"
    config.image = UIImage(
      systemName: copied ? "checkmark" : "doc.on.doc",
      withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .regular)
    )
    config.imagePadding = 4
    config.baseForegroundColor = .secondaryLabel
    config.contentInsets = NSDirectionalEdgeInsets(top: 2, leading: 6, bottom: 2, trailing: 6)
    config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attrs in
      var out = attrs
      out.font = UIFont.dynamic(of: 12, weight: .regular)
      return out
    }
    copyButton.configuration = config
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    let text = node.props.genuiOptionalString("code") ?? node.plainText
    if text != codeText {
      codeText = text
      updateCopyTitle(copied: false)
    }
    codeLabel.text = text
    let title = node.props.genuiOptionalString("title")
    let lang = node.props.genuiOptionalString("language")
    let header: String
    if let title, !title.isEmpty {
      header = title
    } else {
      header = lang ?? ""
    }
    hasHeader = !header.isEmpty
    headerLabel.text = header
    headerLabel.isHidden = !hasHeader
    copyButton.isHidden = !hasHeader
    headerDivider.isHidden = !hasHeader
    setNeedsLayout()
  }

  private func codeSize() -> CGSize {
    let fitted = codeLabel.sizeThatFits(CGSize(width: 4000, height: CGFloat.greatestFiniteMagnitude))
    return CGSize(width: ceil(fitted.width), height: ceil(fitted.height))
  }

  override func measure(_ width: CGFloat) -> CGFloat {
    let headerH: CGFloat = hasHeader ? 33 : 0
    return headerH + codeSize().height + 24
  }

  override func naturalWidth() -> CGFloat { max(160, codeSize().width + 24) }
  override var canShrink: Bool { true }
  override var minimumWidth: CGFloat { 120 }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard bounds.width > 0 else { return }
    var y: CGFloat = 0
    if hasHeader {
      let btnW = ceil(copyButton.sizeThatFits(CGSize(width: 120, height: 32)).width)
      headerLabel.frame = CGRect(x: 12, y: 0, width: max(0, bounds.width - 24 - btnW - 8), height: 32)
      copyButton.frame = CGRect(x: bounds.width - 12 - btnW, y: 0, width: btnW, height: 32)
      headerDivider.frame = CGRect(x: 0, y: 32, width: bounds.width, height: 1)
      y = 33
    }
    let size = codeSize()
    let bodyH = max(0, bounds.height - y)
    scrollView.frame = CGRect(x: 0, y: y, width: bounds.width, height: bodyH)
    let contentW = max(bounds.width, size.width + 24)
    scrollView.contentSize = CGSize(width: contentW, height: max(bodyH, size.height + 24))
    codeLabel.frame = CGRect(x: 12, y: 12, width: max(size.width, bounds.width - 24), height: size.height)
  }
}

// MARK: - Diff

private enum GenuiDiffOpKind { case same, removed, added }
private struct GenuiDiffOp {
  let kind: GenuiDiffOpKind
  let value: String
}

private func computeGenuiLcsDiff(_ a: [String], _ b: [String]) -> [GenuiDiffOp] {
  let m = a.count
  let n = b.count
  if m * n > 40_000 {
    var out: [GenuiDiffOp] = []
    if m > 0 { out.append(GenuiDiffOp(kind: .removed, value: a.joined())) }
    if n > 0 { out.append(GenuiDiffOp(kind: .added, value: b.joined())) }
    return out
  }
  var dp = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1)
  if m > 0 && n > 0 {
    for i in stride(from: m - 1, through: 0, by: -1) {
      for j in stride(from: n - 1, through: 0, by: -1) {
        if a[i] == b[j] {
          dp[i][j] = dp[i + 1][j + 1] + 1
        } else {
          dp[i][j] = max(dp[i + 1][j], dp[i][j + 1])
        }
      }
    }
  }
  var ops: [GenuiDiffOp] = []
  var i = 0
  var j = 0
  while i < m && j < n {
    if a[i] == b[j] {
      ops.append(GenuiDiffOp(kind: .same, value: a[i]))
      i += 1
      j += 1
    } else if dp[i + 1][j] >= dp[i][j + 1] {
      ops.append(GenuiDiffOp(kind: .removed, value: a[i]))
      i += 1
    } else {
      ops.append(GenuiDiffOp(kind: .added, value: b[j]))
      j += 1
    }
  }
  while i < m {
    ops.append(GenuiDiffOp(kind: .removed, value: a[i]))
    i += 1
  }
  while j < n {
    ops.append(GenuiDiffOp(kind: .added, value: b[j]))
    j += 1
  }
  return ops
}

private func splitDiffWordTokens(_ text: String) -> [String] {
  guard !text.isEmpty else { return [] }
  var out: [String] = []
  var current = ""
  var inSpace = text.first?.isWhitespace ?? false
  for ch in text {
    if ch.isWhitespace != inSpace {
      if !current.isEmpty { out.append(current) }
      current = String(ch)
      inSpace = ch.isWhitespace
    } else {
      current.append(ch)
    }
  }
  if !current.isEmpty { out.append(current) }
  return out
}

@MainActor
final class GenuiDiffView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private let titleLabel = UILabel()
  private let headerDivider = UIView()
  private let bodyLabel = UILabel()
  private var hasHeader = false

  override var genuiKind: String { "Diff" }

  init() {
    super.init(frame: .zero)
    backgroundColor = .lodyOpaqueCard
    layer.cornerRadius = LodyRadius.md
    layer.cornerCurve = .continuous
    layer.borderWidth = 1
    clipsToBounds = true
    titleLabel.font = UIFont.dynamic(of: 12, weight: .medium)
    titleLabel.textColor = .secondaryLabel
    headerDivider.backgroundColor = LodyUIColor.borderSubtle
    bodyLabel.numberOfLines = 0
    addSubview(titleLabel)
    addSubview(headerDivider)
    addSubview(bodyLabel)
    applyBorder()
    lodyObserveTraitChanges([.userInterfaceStyle, .accessibilityContrast]) { (view: GenuiDiffView, _) in
      view.applyBorder()
    }
  }

  private func applyBorder() {
    layer.borderColor = LodyUIColor.borderSubtle.resolvedColor(with: traitCollection).cgColor
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    let props = node.props
    let before = props.genuiString("before")
    let after = props.genuiString("after")
    let title = props.genuiString("title")
    hasHeader = !title.isEmpty
    titleLabel.text = title
    titleLabel.isHidden = !hasHeader
    headerDivider.isHidden = !hasHeader

    let mode = props.genuiOptionalString("mode")?.lowercased()
    let isLines = mode == "lines" || before.contains("\n") || after.contains("\n")
    let isMono = props.genuiBool("mono") || isLines
    let font: UIFont = isMono
      ? UIFont.lodySFMono(ofSize: 12.5 * UIFont.dynamicScale(), weight: .regular)
      : GenuiStyle.bodyFont()

    let attr = NSMutableAttributedString()
    if isLines {
      let ops = computeGenuiLcsDiff(before.components(separatedBy: "\n"), after.components(separatedBy: "\n"))
      for (idx, op) in ops.enumerated() {
        let prefix: String
        let fg: UIColor
        let bg: UIColor?
        switch op.kind {
        case .removed:
          prefix = "− "
          fg = .systemRed
          bg = UIColor.systemRed.withAlphaComponent(0.14)
        case .added:
          prefix = "+ "
          fg = .systemGreen
          bg = UIColor.systemGreen.withAlphaComponent(0.14)
        case .same:
          prefix = "  "
          fg = .label
          bg = nil
        }
        var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: fg]
        if let bg { attrs[.backgroundColor] = bg }
        let suffix = idx + 1 < ops.count ? "\n" : ""
        attr.append(NSAttributedString(string: prefix + op.value + suffix, attributes: attrs))
      }
    } else {
      let ops = computeGenuiLcsDiff(splitDiffWordTokens(before), splitDiffWordTokens(after))
      for op in ops {
        switch op.kind {
        case .same:
          attr.append(NSAttributedString(string: op.value, attributes: [.font: font, .foregroundColor: UIColor.label]))
        case .removed:
          attr.append(NSAttributedString(string: op.value, attributes: [
            .font: font,
            .foregroundColor: UIColor.systemRed,
            .backgroundColor: UIColor.systemRed.withAlphaComponent(0.16),
            .strikethroughStyle: NSUnderlineStyle.single.rawValue,
          ]))
        case .added:
          attr.append(NSAttributedString(string: op.value, attributes: [
            .font: font,
            .foregroundColor: UIColor.systemGreen,
            .backgroundColor: UIColor.systemGreen.withAlphaComponent(0.16),
          ]))
        }
      }
    }
    bodyLabel.attributedText = attr
    setNeedsLayout()
  }

  override func measure(_ width: CGFloat) -> CGFloat {
    let headerH: CGFloat = hasHeader ? 33 : 0
    let inner = max(1, width - 24)
    let bodyH = ceil(bodyLabel.sizeThatFits(CGSize(width: inner, height: .greatestFiniteMagnitude)).height)
    return headerH + bodyH + 24
  }

  override func naturalWidth() -> CGFloat { 240 }
  override var canShrink: Bool { true }
  override var minimumWidth: CGFloat { 120 }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard bounds.width > 0 else { return }
    var y: CGFloat = 0
    if hasHeader {
      titleLabel.frame = CGRect(x: 12, y: 0, width: max(0, bounds.width - 24), height: 32)
      headerDivider.frame = CGRect(x: 0, y: 32, width: bounds.width, height: 1)
      y = 33
    }
    bodyLabel.frame = CGRect(x: 12, y: y + 12, width: max(0, bounds.width - 24), height: max(0, bounds.height - y - 24))
  }
}

// MARK: - Link

@MainActor
final class GenuiLinkView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private let button = UIButton(type: .system)
  private var safeURL: URL?

  override var genuiKind: String { "Link" }

  init() {
    super.init(frame: .zero)
    button.contentHorizontalAlignment = .leading
    button.addAction(UIAction { [weak self] _ in
      guard let url = self?.safeURL else { return }
      UIApplication.shared.open(url)
    }, for: .touchUpInside)
    addSubview(button)
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    let rawHref = node.props.genuiString("href").trimmingCharacters(in: .whitespacesAndNewlines)
    if let url = URL(string: rawHref), let scheme = url.scheme?.lowercased(),
      scheme == "http" || scheme == "https" || scheme == "mailto"
    {
      safeURL = url
    } else {
      safeURL = nil
    }
    let title = node.plainText.isEmpty ? rawHref : node.plainText
    var config = UIButton.Configuration.plain()
    config.title = title
    config.contentInsets = .zero
    if safeURL != nil {
      config.baseForegroundColor = LodyUIColor.textLink
      config.image = UIImage(
        systemName: "arrow.up.right.square",
        withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .medium)
      )
      config.imagePlacement = .trailing
      config.imagePadding = 4
    } else {
      config.baseForegroundColor = .label
    }
    config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attrs in
      var out = attrs
      out.font = UIFont.dynamic(of: 14, weight: .medium)
      return out
    }
    button.configuration = config
    button.isEnabled = safeURL != nil
    setNeedsLayout()
  }

  override func measure(_ width: CGFloat) -> CGFloat {
    ceil(button.sizeThatFits(CGSize(width: max(1, width), height: .greatestFiniteMagnitude)).height)
  }

  override func naturalWidth() -> CGFloat {
    ceil(button.sizeThatFits(CGSize(width: 4000, height: CGFloat.greatestFiniteMagnitude)).width)
  }

  override var canShrink: Bool { true }
  override var minimumWidth: CGFloat { 48 }

  override func layoutSubviews() {
    super.layoutSubviews()
    button.frame = bounds
  }
}

// MARK: - Accordion / Accordion:Item

@MainActor
final class GenuiAccordionView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private struct ItemSpec {
    let value: String
    let title: String
    let disabled: Bool
    let children: [GenuiRenderedNode]
  }

  private struct RowView {
    let divider: UIView?
    let trigger: UIButton
    let body: GenuiStackView
  }

  private var items: [ItemSpec] = []
  private var rowViews: [RowView] = []
  private var openSet: Set<String> = []
  private var controlled = false
  private var multiple = false
  private var onChange: GenuiValue?
  private var context: GenuiRenderContext?

  override var genuiKind: String { "Accordion" }

  init() {
    super.init(frame: .zero)
    backgroundColor = .lodyOpaqueCard
    layer.cornerRadius = LodyRadius.md
    layer.cornerCurve = .continuous
    layer.borderWidth = 1
    clipsToBounds = true
    applyBorder()
    lodyObserveTraitChanges([.userInterfaceStyle, .accessibilityContrast]) { (view: GenuiAccordionView, _) in
      view.applyBorder()
    }
  }

  private func applyBorder() {
    layer.borderColor = LodyUIColor.borderSubtle.resolvedColor(with: traitCollection).cgColor
  }

  private static func parseStringSet(_ value: GenuiValue?) -> Set<String>? {
    guard let value else { return nil }
    if let arr = value.asArray {
      return Set(arr.map(\.jsString).filter { !$0.isEmpty })
    }
    if case .string(let s) = value {
      return s.isEmpty ? [] : [s]
    }
    return nil
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    self.context = context
    let props = node.props
    multiple = props.genuiBool("multiple")
    onChange = props.genuiFunction("onChange") ?? props.genuiFunction("onValueChange")
    items = node.children.compactMap { child in
      guard case .element("Accordion:Item", let cProps, let cChildren) = child else { return nil }
      let title = cProps.genuiOptionalString("title") ?? cProps.genuiOptionalString("label") ?? ""
      let val = cProps.genuiOptionalString("value") ?? title
      if val.isEmpty && title.isEmpty { return nil }
      return ItemSpec(
        value: val.isEmpty ? title : val,
        title: title.isEmpty ? val : title,
        disabled: cProps.genuiBool("disabled"),
        children: cChildren
      )
    }
    if let valueProp = props["value"], case .undefined = valueProp {
      controlled = false
    } else if let parsed = GenuiAccordionView.parseStringSet(props["value"]) {
      controlled = true
      openSet = parsed
    } else {
      controlled = false
      if openSet.isEmpty, let def = GenuiAccordionView.parseStringSet(props["defaultValue"]) {
        openSet = def
      }
    }
    rebuildRows(context: context)
    setNeedsLayout()
  }

  private func rebuildRows(context: GenuiRenderContext) {
    for row in rowViews {
      row.divider?.removeFromSuperview()
      row.trigger.removeFromSuperview()
      row.body.removeFromSuperview()
    }
    rowViews = []
    for (idx, item) in items.enumerated() {
      let divider: UIView?
      if idx > 0 {
        let d = UIView()
        d.backgroundColor = LodyUIColor.borderSubtle
        addSubview(d)
        divider = d
      } else {
        divider = nil
      }
      let isOpen = openSet.contains(item.value)
      let button = UIButton(type: .system)
      button.contentHorizontalAlignment = .fill
      button.isEnabled = !item.disabled
      var config = UIButton.Configuration.plain()
      config.title = item.title
      config.image = UIImage(
        systemName: isOpen ? "chevron.down" : "chevron.right",
        withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .medium)
      )
      config.imagePlacement = .trailing
      config.baseForegroundColor = .label
      config.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12)
      config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attrs in
        var out = attrs
        out.font = UIFont.dynamic(of: 14, weight: .medium)
        return out
      }
      button.configuration = config
      let itemVal = item.value
      button.addAction(UIAction { [weak self] _ in
        self?.toggle(itemVal)
      }, for: .touchUpInside)
      addSubview(button)

      let body = GenuiStackView(axis: .vertical, gap: LodySpacing.sm)
      body.isHidden = !isOpen
      if isOpen { body.applyChildren(item.children, context: context) }
      addSubview(body)
      rowViews.append(RowView(divider: divider, trigger: button, body: body))
    }
  }

  private func toggle(_ value: String) {
    var next = openSet
    if multiple {
      if next.contains(value) { next.remove(value) } else { next.insert(value) }
    } else {
      next = next.contains(value) ? [] : [value]
    }
    if !controlled {
      openSet = next
      if let context { rebuildRows(context: context) }
      setNeedsLayout()
      var current: UIView? = superview
      while let view = current {
        if let host = view as? GenuiSurfaceHost {
          host.onContentSizeChange?()
          break
        }
        current = view.superview
      }
    }
    let arg: GenuiValue
    if multiple {
      arg = .array(next.sorted().map { .string($0) })
    } else {
      arg = .string(next.first ?? "")
    }
    context?.invoke(onChange, arguments: [arg])
  }

  private func layoutAccordion(width: CGFloat, apply: Bool) -> CGFloat {
    var y: CGFloat = 0
    for row in rowViews {
      if let d = row.divider {
        if apply { d.frame = CGRect(x: 0, y: y, width: width, height: 1) }
        y += 1
      }
      let th = max(40, ceil(row.trigger.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height))
      if apply { row.trigger.frame = CGRect(x: 0, y: y, width: width, height: th) }
      y += th
      if !row.body.isHidden && !row.body.children.isEmpty {
        let inner = max(1, width - 24)
        let bh = row.body.measure(inner)
        if apply { row.body.frame = CGRect(x: 12, y: y, width: inner, height: bh) }
        y += bh + 12
      } else if apply {
        row.body.frame = .zero
      }
    }
    return ceil(y)
  }

  override func measure(_ width: CGFloat) -> CGFloat { layoutAccordion(width: width, apply: false) }
  override func naturalWidth() -> CGFloat { 240 }
  override var canShrink: Bool { true }
  override var minimumWidth: CGFloat { 120 }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard bounds.width > 0 else { return }
    _ = layoutAccordion(width: bounds.width, apply: true)
  }
}

// MARK: - Table / Table:Row / Table:Cell

@MainActor
final class GenuiTableView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private struct CellSpec {
    let align: NSTextAlignment
    let header: Bool
    let view: GenuiBaseView
  }

  private struct RowEntry {
    let header: Bool
    let selected: Bool
    let onClick: GenuiValue?
    let container: UIView
    let divider: UIView?
    let cells: [CellSpec]
  }

  private let cardBox = UIView()
  private let scrollView = UIScrollView()
  private let captionLabel = UILabel()
  private var rows: [RowEntry] = []
  private var colCount = 0
  private var compact = false
  private var context: GenuiRenderContext?

  override var genuiKind: String { "Table" }

  init() {
    super.init(frame: .zero)
    cardBox.backgroundColor = .lodyOpaqueCard
    cardBox.layer.cornerRadius = LodyRadius.md
    cardBox.layer.cornerCurve = .continuous
    cardBox.layer.borderWidth = 1
    cardBox.clipsToBounds = true
    scrollView.showsHorizontalScrollIndicator = true
    scrollView.showsVerticalScrollIndicator = false
    captionLabel.font = UIFont.dynamic(of: 12, weight: .regular)
    captionLabel.textColor = .secondaryLabel
    captionLabel.numberOfLines = 0
    addSubview(cardBox)
    cardBox.addSubview(scrollView)
    addSubview(captionLabel)
    applyBorder()
    lodyObserveTraitChanges([.userInterfaceStyle, .accessibilityContrast]) { (view: GenuiTableView, _) in
      view.applyBorder()
    }
  }

  private func applyBorder() {
    cardBox.layer.borderColor = LodyUIColor.borderSubtle.resolvedColor(with: traitCollection).cgColor
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    self.context = context
    compact = node.props.genuiBool("compact")
    let cap = node.props.genuiString("caption")
    captionLabel.text = cap
    captionLabel.isHidden = cap.isEmpty

    for row in rows {
      row.divider?.removeFromSuperview()
      row.container.removeFromSuperview()
    }
    rows = []

    let rowNodes = node.children.filter { child in
      if case .element("Table:Row", _, _) = child { return true }
      return false
    }
    let headerNodes = rowNodes.filter { $0.props.genuiBool("header") }
    let bodyNodes = rowNodes.filter { !$0.props.genuiBool("header") }
    let ordered = headerNodes + bodyNodes

    colCount = 0
    for (rIdx, rowNode) in ordered.enumerated() {
      let isHeader = rowNode.props.genuiBool("header")
      let isSelected = rowNode.props.genuiBool("selected")
      let onClick = rowNode.props.genuiFunction("onClick")

      let divider: UIView?
      if rIdx > 0 {
        let d = UIView()
        d.backgroundColor = LodyUIColor.borderSubtle
        scrollView.addSubview(d)
        divider = d
      } else {
        divider = nil
      }

      let container = UIView()
      if isHeader {
        container.backgroundColor = LodyUIColor.fillTertiary
      } else if isSelected {
        container.backgroundColor = LodyUIColor.accentSubtle
      } else {
        container.backgroundColor = .clear
      }
      if !isHeader, let onClick {
        let tap = GenuiClosureTapRecognizer { [weak self] in
          self?.context?.invoke(onClick)
        }
        container.addGestureRecognizer(tap)
      }
      scrollView.addSubview(container)

      var cellSpecs: [CellSpec] = []
      for cellNode in rowNode.children {
        guard case .element("Table:Cell", let cProps, let cChildren) = cellNode else { continue }
        let align = GenuiStyle.textAlignment(cProps.genuiOptionalString("align"))
        let isHeaderCell = isHeader || cProps.genuiBool("header")
        let stack = GenuiStackView(axis: .vertical, gap: 2)
        if cChildren.allSatisfy({ if case .text = $0 { return true }; return false }) {
          let textProps: [String: GenuiValue] = [
            "size": .string("sm"),
            "weight": .string(isHeaderCell ? "semibold" : "normal"),
            "muted": .boolean(isHeaderCell),
            "align": .string(cProps.genuiOptionalString("align") ?? "start"),
          ]
          let wrapped = GenuiRenderedNode.element(tag: "Text", props: textProps, children: cChildren)
          stack.applyChildren([wrapped], context: context)
        } else {
          stack.applyChildren(cChildren, context: context)
        }
        container.addSubview(stack)
        cellSpecs.append(CellSpec(align: align, header: isHeaderCell, view: stack))
      }
      colCount = max(colCount, cellSpecs.count)
      rows.append(RowEntry(header: isHeader, selected: isSelected, onClick: onClick, container: container, divider: divider, cells: cellSpecs))
    }
    setNeedsLayout()
  }

  private func columnWidths(available: CGFloat) -> [CGFloat] {
    guard colCount > 0 else { return [] }
    let padH: CGFloat = compact ? 8 : 10
    var widths = Array(repeating: CGFloat(72), count: colCount)
    for row in rows {
      for (cIdx, cell) in row.cells.enumerated() where cIdx < colCount {
        let w = min(200, max(64, cell.view.naturalWidth() + padH * 2))
        widths[cIdx] = max(widths[cIdx], w)
      }
    }
    let total = widths.reduce(0, +)
    if total < available, total > 0 {
      let scale = available / total
      widths = widths.map { floor($0 * scale) }
    }
    return widths
  }

  private func layoutTable(width: CGFloat, apply: Bool) -> CGFloat {
    guard colCount > 0, !rows.isEmpty else { return 0 }
    let padH: CGFloat = compact ? 8 : 10
    let padV: CGFloat = compact ? 6 : 9
    let cols = columnWidths(available: width)
    let tableW = max(width, cols.reduce(0, +))
    var y: CGFloat = 0

    for row in rows {
      if let d = row.divider {
        if apply { d.frame = CGRect(x: 0, y: y, width: tableW, height: 1) }
        y += 1
      }
      var rowH: CGFloat = 24
      for (cIdx, cell) in row.cells.enumerated() where cIdx < cols.count {
        let innerW = max(1, cols[cIdx] - padH * 2)
        let ch = cell.view.measure(innerW)
        rowH = max(rowH, ch + padV * 2)
      }
      if apply {
        row.container.frame = CGRect(x: 0, y: y, width: tableW, height: rowH)
        var x: CGFloat = 0
        for (cIdx, cell) in row.cells.enumerated() where cIdx < cols.count {
          let cw = cols[cIdx]
          let innerW = max(1, cw - padH * 2)
          let ch = cell.view.measure(innerW)
          cell.view.frame = CGRect(x: x + padH, y: max(padV, (rowH - ch) / 2), width: innerW, height: ch)
          x += cw
        }
      }
      y += rowH
    }
    if apply {
      cardBox.frame = CGRect(x: 0, y: 0, width: width, height: y)
      scrollView.frame = cardBox.bounds
      scrollView.contentSize = CGSize(width: tableW, height: y)
    }
    if !captionLabel.isHidden {
      y += 6
      let ch = ceil(captionLabel.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
      if apply { captionLabel.frame = CGRect(x: 0, y: y, width: width, height: ch) }
      y += ch
    }
    return ceil(y)
  }

  override func measure(_ width: CGFloat) -> CGFloat { layoutTable(width: width, apply: false) }
  override func naturalWidth() -> CGFloat { 260 }
  override var canShrink: Bool { true }
  override var minimumWidth: CGFloat { 140 }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard bounds.width > 0 else { return }
    _ = layoutTable(width: bounds.width, apply: true)
  }
}

// MARK: - NumberField

@MainActor
final class GenuiNumberFieldView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private let titleLabel = UILabel()
  private let container = UIView()
  private let minusButton = UIButton(type: .system)
  private let valueLabel = UILabel()
  private let plusButton = UIButton(type: .system)
  private var current: Double = 0
  private var minVal: Double?
  private var maxVal: Double?
  private var step: Double = 1
  private var onChange: GenuiValue?
  private var context: GenuiRenderContext?

  override var genuiKind: String { "NumberField" }

  init() {
    super.init(frame: .zero)
    titleLabel.font = UIFont.dynamic(of: 12, weight: .medium)
    titleLabel.textColor = .secondaryLabel
    container.backgroundColor = GenuiStyle.controlFill
    container.layer.cornerRadius = LodyRadius.md
    container.layer.cornerCurve = .continuous
    container.layer.borderWidth = 1
    minusButton.setTitle("−", for: .normal)
    minusButton.titleLabel?.font = UIFont.dynamic(of: 16, weight: .semibold)
    minusButton.addAction(UIAction { [weak self] _ in self?.adjust(by: -1) }, for: .touchUpInside)
    plusButton.setTitle("+", for: .normal)
    plusButton.titleLabel?.font = UIFont.dynamic(of: 16, weight: .semibold)
    plusButton.addAction(UIAction { [weak self] _ in self?.adjust(by: 1) }, for: .touchUpInside)
    valueLabel.font = UIFont.dynamic(of: 14, weight: .medium).withTabularNumbers()
    valueLabel.textAlignment = .center
    valueLabel.textColor = .label
    addSubview(titleLabel)
    addSubview(container)
    container.addSubview(minusButton)
    container.addSubview(valueLabel)
    container.addSubview(plusButton)
    applyBorder()
    lodyObserveTraitChanges([.userInterfaceStyle, .accessibilityContrast]) { (view: GenuiNumberFieldView, _) in
      view.applyBorder()
    }
  }

  private func applyBorder() {
    container.layer.borderColor = LodyUIColor.borderDefault.resolvedColor(with: traitCollection).cgColor
  }

  private func adjust(by direction: Double) {
    var next = current + direction * step
    if let minVal { next = max(minVal, next) }
    if let maxVal { next = min(maxVal, next) }
    next = (next * 1000).rounded() / 1000
    current = next
    valueLabel.text = GenuiNumberFormat.string(next)
    context?.invoke(onChange, arguments: [.number(next)])
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    self.context = context
    let props = node.props
    onChange = props.genuiFunction("onChange") ?? props.genuiFunction("onValueChange")
    let label = props.genuiString("label")
    titleLabel.text = label
    titleLabel.isHidden = label.isEmpty
    minVal = props["min"]?.asNumber.flatMap { $0.isFinite ? $0 : nil }
    maxVal = props["max"]?.asNumber.flatMap { $0.isFinite ? $0 : nil }
    let rawStep = GenuiStyle.finite(props.genuiNumber("step", default: 1), default: 1)
    step = rawStep > 0 ? rawStep : 1
    if case .number(let n)? = props["value"], n.isFinite {
      current = n
    } else {
      current = minVal ?? 0
    }
    valueLabel.text = GenuiNumberFormat.string(current)
    let disabled = props.genuiBool("disabled")
    minusButton.isEnabled = !disabled && (minVal == nil || current > (minVal ?? 0))
    plusButton.isEnabled = !disabled && (maxVal == nil || current < (maxVal ?? 0))
    alpha = disabled ? 0.5 : 1
    setNeedsLayout()
  }

  override func measure(_ width: CGFloat) -> CGFloat {
    let labelH: CGFloat = titleLabel.isHidden ? 0 : ceil(titleLabel.font.lineHeight) + 4
    return labelH + 36
  }

  override func naturalWidth() -> CGFloat { 128 }
  override var minimumWidth: CGFloat { 112 }

  override func layoutSubviews() {
    super.layoutSubviews()
    var y: CGFloat = 0
    if !titleLabel.isHidden {
      let lh = ceil(titleLabel.font.lineHeight)
      titleLabel.frame = CGRect(x: 0, y: 0, width: bounds.width, height: lh)
      y = lh + 4
    }
    let w = min(bounds.width, 136)
    container.frame = CGRect(x: 0, y: y, width: w, height: 36)
    minusButton.frame = CGRect(x: 0, y: 0, width: 36, height: 36)
    plusButton.frame = CGRect(x: w - 36, y: 0, width: 36, height: 36)
    valueLabel.frame = CGRect(x: 36, y: 0, width: max(0, w - 72), height: 36)
  }
}

// MARK: - Textarea

@MainActor
final class GenuiTextareaView: GenuiBaseView, UITextViewDelegate {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private let titleLabel = UILabel()
  private let textView = UITextView()
  private let placeholderLabel = UILabel()
  private var rows = 3
  private var onChange: GenuiValue?
  private var context: GenuiRenderContext?

  override var genuiKind: String { "Textarea" }

  init() {
    super.init(frame: .zero)
    titleLabel.font = UIFont.dynamic(of: 12, weight: .medium)
    titleLabel.textColor = .secondaryLabel
    textView.font = LodyTextStyle.callout.uiFont
    textView.textColor = .label
    textView.backgroundColor = GenuiStyle.controlFill
    textView.layer.cornerRadius = LodyRadius.md
    textView.layer.cornerCurve = .continuous
    textView.layer.borderWidth = 1
    textView.textContainerInset = UIEdgeInsets(top: 8, left: 6, bottom: 8, right: 6)
    textView.delegate = self
    placeholderLabel.font = LodyTextStyle.callout.uiFont
    placeholderLabel.textColor = .placeholderText
    placeholderLabel.numberOfLines = 0
    addSubview(titleLabel)
    addSubview(textView)
    textView.addSubview(placeholderLabel)
    applyBorder()
    lodyObserveTraitChanges([.userInterfaceStyle, .accessibilityContrast]) { (view: GenuiTextareaView, _) in
      view.applyBorder()
    }
  }

  private func applyBorder() {
    textView.layer.borderColor = LodyUIColor.borderDefault.resolvedColor(with: traitCollection).cgColor
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    self.context = context
    let props = node.props
    onChange = props.genuiFunction("onChange") ?? props.genuiFunction("onValueChange")
    let label = props.genuiString("label")
    titleLabel.text = label
    titleLabel.isHidden = label.isEmpty
    rows = max(2, min(12, Int(GenuiStyle.finite(props.genuiNumber("rows", default: 3), default: 3).rounded())))
    let value = props.genuiString("value")
    if textView.text != value { textView.text = value }
    let ph = props.genuiString("placeholder")
    placeholderLabel.text = ph
    placeholderLabel.isHidden = !value.isEmpty || ph.isEmpty
    textView.isEditable = !props.genuiBool("disabled")
    alpha = props.genuiBool("disabled") ? 0.5 : 1
    setNeedsLayout()
  }

  func textViewDidChange(_ textView: UITextView) {
    let text = textView.text ?? ""
    placeholderLabel.isHidden = !text.isEmpty || (placeholderLabel.text?.isEmpty ?? true)
    context?.invoke(onChange, arguments: [.string(text)])
  }

  private var fieldHeight: CGFloat {
    CGFloat(rows) * ceil(LodyTextStyle.callout.uiFont.lineHeight) + 18
  }

  override func measure(_ width: CGFloat) -> CGFloat {
    let labelH: CGFloat = titleLabel.isHidden ? 0 : ceil(titleLabel.font.lineHeight) + 4
    return labelH + fieldHeight
  }

  override func naturalWidth() -> CGFloat { 220 }
  override var canShrink: Bool { true }
  override var canGrow: Bool { true }
  override var minimumWidth: CGFloat { 120 }

  override func layoutSubviews() {
    super.layoutSubviews()
    var y: CGFloat = 0
    if !titleLabel.isHidden {
      let lh = ceil(titleLabel.font.lineHeight)
      titleLabel.frame = CGRect(x: 0, y: 0, width: bounds.width, height: lh)
      y = lh + 4
    }
    textView.frame = CGRect(x: 0, y: y, width: bounds.width, height: max(0, bounds.height - y))
    let phW = max(1, textView.bounds.width - 20)
    let phH = ceil(placeholderLabel.sizeThatFits(CGSize(width: phW, height: .greatestFiniteMagnitude)).height)
    placeholderLabel.frame = CGRect(x: 11, y: 8, width: phW, height: phH)
  }
}

// MARK: - SegmentedControl

@MainActor
final class GenuiSegmentedControlView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private let control = UISegmentedControl()
  private var options: [GenuiChoiceOption] = []
  private var isBlock = false
  private var onChange: GenuiValue?
  private var context: GenuiRenderContext?

  override var genuiKind: String { "SegmentedControl" }

  init() {
    super.init(frame: .zero)
    control.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      let idx = self.control.selectedSegmentIndex
      guard idx >= 0, idx < self.options.count else { return }
      let picked = self.options[idx]
      guard !picked.disabled else { return }
      self.context?.invoke(self.onChange, arguments: [picked.rawValue])
    }, for: .valueChanged)
    addSubview(control)
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    self.context = context
    let props = node.props
    onChange = props.genuiFunction("onChange") ?? props.genuiFunction("onValueChange")
    options = GenuiChoiceOption.parse(from: props)
    isBlock = props.genuiBool("block")
    let selected = props.genuiString("value")
    let disabled = props.genuiBool("disabled")

    let titles = options.map(\.label)
    let needsRebuild = control.numberOfSegments != titles.count || (0..<titles.count).contains {
      control.titleForSegment(at: $0) != titles[$0]
    }
    if needsRebuild {
      control.removeAllSegments()
      for (idx, opt) in options.enumerated() {
        control.insertSegment(withTitle: opt.label, at: idx, animated: false)
      }
    }
    for (idx, opt) in options.enumerated() {
      control.setEnabled(!disabled && !opt.disabled, forSegmentAt: idx)
    }
    control.isEnabled = !disabled
    if let idx = options.firstIndex(where: { $0.value == selected }) {
      if control.selectedSegmentIndex != idx { control.selectedSegmentIndex = idx }
    } else {
      control.selectedSegmentIndex = UISegmentedControl.noSegment
    }
    setNeedsLayout()
  }

  override func measure(_ width: CGFloat) -> CGFloat { options.isEmpty ? 0 : 32 }

  override func naturalWidth() -> CGFloat {
    guard !options.isEmpty else { return 0 }
    return ceil(control.sizeThatFits(CGSize(width: 4000, height: 32)).width)
  }

  override var canShrink: Bool { true }
  override var canGrow: Bool { isBlock }
  override var minimumWidth: CGFloat { 96 }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard !options.isEmpty else { return }
    let targetW = isBlock ? bounds.width : min(bounds.width, max(96, naturalWidth()))
    control.frame = CGRect(x: 0, y: 0, width: targetW, height: 32)
  }
}

// MARK: - RadioGroup / Radio

@MainActor
final class GenuiRadioGroupView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private let titleLabel = UILabel()
  private var optionButtons: [UIButton] = []
  private var options: [GenuiChoiceOption] = []
  private var isRow = false
  private var onChange: GenuiValue?
  private var context: GenuiRenderContext?

  override var genuiKind: String { "RadioGroup" }

  init() {
    super.init(frame: .zero)
    titleLabel.font = UIFont.dynamic(of: 12, weight: .medium)
    titleLabel.textColor = .secondaryLabel
    addSubview(titleLabel)
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    self.context = context
    let props = node.props
    onChange = props.genuiFunction("onChange") ?? props.genuiFunction("onValueChange")
    let label = props.genuiString("label")
    titleLabel.text = label
    titleLabel.isHidden = label.isEmpty
    isRow = props.genuiOptionalString("direction")?.lowercased() == "row"
    let current = props.genuiString("value")
    let groupDisabled = props.genuiBool("disabled")

    var parsed = GenuiChoiceOption.parse(from: props)
    for child in node.children {
      guard case .element("Radio", let cProps, _) = child else { continue }
      let valStr = cProps.genuiString("value")
      let raw = cProps["value"] ?? .string(valStr)
      let optLabel = child.plainText.isEmpty ? (cProps.genuiOptionalString("label") ?? valStr) : child.plainText
      parsed.append(GenuiChoiceOption(
        value: valStr,
        rawValue: raw,
        label: optLabel,
        disabled: cProps.genuiBool("disabled")
      ))
    }
    options = parsed

    for old in optionButtons { old.removeFromSuperview() }
    optionButtons = []
    for opt in options {
      let btn = UIButton(type: .system)
      btn.contentHorizontalAlignment = .leading
      let isSelected = opt.value == current
      let isDisabled = groupDisabled || opt.disabled
      var config = UIButton.Configuration.plain()
      config.title = opt.label
      config.image = UIImage(
        systemName: isSelected ? "largecircle.fill.circle" : "circle",
        withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .regular)
      )
      config.imagePadding = 6
      config.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 6)
      config.baseForegroundColor = isSelected ? .lodyAccent : .label
      config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attrs in
        var out = attrs
        out.font = GenuiStyle.bodyFont()
        out.foregroundColor = UIColor.label
        return out
      }
      btn.configuration = config
      btn.isEnabled = !isDisabled
      btn.addAction(UIAction { [weak self] _ in
        self?.context?.invoke(self?.onChange, arguments: [opt.rawValue])
      }, for: .touchUpInside)
      addSubview(btn)
      optionButtons.append(btn)
    }
    setNeedsLayout()
  }

  private func layoutRadios(width: CGFloat, apply: Bool) -> CGFloat {
    var y: CGFloat = 0
    if !titleLabel.isHidden {
      let lh = ceil(titleLabel.font.lineHeight)
      if apply { titleLabel.frame = CGRect(x: 0, y: 0, width: width, height: lh) }
      y += lh + 6
    }
    if isRow {
      var x: CGFloat = 0
      var rowH: CGFloat = 0
      for btn in optionButtons {
        let sz = btn.sizeThatFits(CGSize(width: width, height: 40))
        let bw = min(width, ceil(sz.width))
        let bh = max(28, ceil(sz.height))
        if x > 0 && x + bw > width {
          y += rowH + 6
          x = 0
          rowH = 0
        }
        if apply { btn.frame = CGRect(x: x, y: y, width: bw, height: bh) }
        x += bw + 10
        rowH = max(rowH, bh)
      }
      y += rowH
    } else {
      for (i, btn) in optionButtons.enumerated() {
        if i > 0 { y += 4 }
        let bh = max(28, ceil(btn.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height))
        if apply { btn.frame = CGRect(x: 0, y: y, width: width, height: bh) }
        y += bh
      }
    }
    return ceil(y)
  }

  override func measure(_ width: CGFloat) -> CGFloat { layoutRadios(width: width, apply: false) }
  override func naturalWidth() -> CGFloat { 180 }
  override var canShrink: Bool { true }
  override var minimumWidth: CGFloat { 96 }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard bounds.width > 0 else { return }
    _ = layoutRadios(width: bounds.width, apply: true)
  }
}

@MainActor
final class GenuiStandaloneRadioView: GenuiBaseView {
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private let label = UILabel()
  override var genuiKind: String { "Radio" }

  init() {
    super.init(frame: .zero)
    label.font = GenuiStyle.bodyFont()
    label.textColor = .label
    label.numberOfLines = 0
    addSubview(label)
  }

  override func apply(_ node: GenuiRenderedNode, context: GenuiRenderContext) {
    applyLayoutProps(node.props)
    let fallback = node.props.genuiOptionalString("label") ?? node.props.genuiString("value")
    label.text = node.plainText.isEmpty ? fallback : node.plainText
    setNeedsLayout()
  }

  override func measure(_ width: CGFloat) -> CGFloat {
    ceil(label.sizeThatFits(CGSize(width: max(1, width), height: .greatestFiniteMagnitude)).height)
  }

  override func naturalWidth() -> CGFloat {
    ceil(label.sizeThatFits(CGSize(width: 4000, height: CGFloat.greatestFiniteMagnitude)).width)
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    label.frame = bounds
  }
}

// MARK: - Closure tap helper

@MainActor
final class GenuiClosureTapRecognizer: UITapGestureRecognizer {
  private let handler: () -> Void

  init(_ handler: @escaping () -> Void) {
    self.handler = handler
    super.init(target: nil, action: nil)
    addTarget(self, action: #selector(handleTap))
  }

  @objc private func handleTap() {
    handler()
  }
}
