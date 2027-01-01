import Litext
import MarkdownParser
import MarkdownView
import UIKit

/// Immutable block identity lets unchanged paragraphs keep both their view and
/// CoreText layout. Source is still parsed as one document (reference links and
/// math can change earlier blocks); only unequal blocks get new render content.
final class ChatMarkdownBlock {
  let node: MarkdownBlockNode
  let content: MarkdownContent
  let features: MarkdownBlockFeatures

  init(node: MarkdownBlockNode, content: MarkdownContent, features: MarkdownBlockFeatures) {
    self.node = node
    self.content = content
    self.features = features
  }
}

/// One view serves measurement and display. A growing tail never assigns a new
/// attributed string to the completed blocks above it.
final class ChatMarkdownView: UIView {
  @MainActor
  private final class Block {
    let label = ChatFadeLabelView()
    let view: FileMarkdownView
    var source: ChatMarkdownBlock?
    var width: CGFloat = 0
    var height: CGFloat = 0
    var topSpacing: CGFloat = 0
    var bottomSpacing: CGFloat = 0
    var settle = false
    var cachedFileActions: [UIAccessibilityCustomAction]?

    init() {
      view = FileMarkdownView(textLabelView: label)
      view.throttleInterval = nil
    }
  }

  var selectionLabels: [TextLabelView] { blocks.map(\.label) }
  var codeSelectionLabels: [TextLabelView] {
    var result: [TextLabelView] = []
    for block in blocks {
      let cached = block.view.cachedCodeLabels
      if !cached.isEmpty { result.append(contentsOf: cached) }
    }
    return result
  }
  var tableSelectionGroups: [TextSelectionGroup] {
    var result: [TextSelectionGroup] = []
    for block in blocks {
      let cached = block.view.cachedTableSelectionGroups
      if !cached.isEmpty { result.append(contentsOf: cached) }
    }
    return result
  }

  func clearSelection() {
    for block in blocks {
      if block.label.selectionRange != nil { block.label.clearSelection() }
      for codeLabel in block.view.cachedCodeLabels where codeLabel.selectionRange != nil {
        codeLabel.clearSelection()
      }
      for group in block.view.cachedTableSelectionGroups where group.hasSelection {
        group.clearSelection()
      }
    }
  }

  private var blocks: [Block] = []
  private var theme: MarkdownTheme?
  private(set) var measuredWidth: CGFloat = 0
  private(set) var measuredHeight: CGFloat = 0
  private var hasUnsettledBlock = false
  private var shineEnabled = false
  private var displayActive = true
  var isAnimating: Bool {
    window != nil && !UIAccessibility.isReduceMotionEnabled && blocks.contains {
      $0.label.isFading || $0.view.layer.animation(forKey: "stream-block") != nil
    }
  }
  var onLink: ((String) -> Void)?
  /// A ```genui surface asked to send a prompt (`lody.sendPrompt`).
  var onGenuiPrompt: ((String) -> Void)?
  /// A ```genui surface asked to open another conversation (`lody.openSession`).
  var onGenuiOpenSession: ((String) -> Void)?
  /// A user interacted with a ```genui surface control.
  var onGenuiInteraction: (() -> Void)?
  var hasGenuiSurface: Bool { blocks.contains { $0.view.hasGenuiAttachment } }
  var onLayoutChange: (() -> Void)?
  var sessionId: String = "" {
    didSet {
      guard sessionId != oldValue else { return }
      for block in blocks { block.view.sessionId = sessionId }
    }
  }
  weak var trackedScrollView: UIScrollView? {
    didSet {
      guard trackedScrollView !== oldValue else { return }
      for block in blocks { block.view.trackedScrollView = trackedScrollView }
    }
  }

  func bindTrackedScrollViewIfNeeded(from anchor: UIView?) {
    guard trackedScrollView == nil else { return }
    var current = anchor
    while let view = current, !(view is UIScrollView) { current = view.superview }
    trackedScrollView = current as? UIScrollView
  }

  // A visible prefix of a long reply does not make its changing block visible.
  var tailFrame: CGRect? { blocks.last?.view.frame }

  func setShine(_ on: Bool) {
    guard shineEnabled != on else { return }
    shineEnabled = on
    for block in blocks { block.label.setShine(on) }
  }

  func setDisplayActive(_ active: Bool) {
    guard displayActive != active else { return }
    displayActive = active
    for block in blocks { block.label.setDisplayActive(active) }
  }

  func update(_ sources: [ChatMarkdownBlock], theme: MarkdownTheme, streaming: Bool, width: CGFloat, animateChanges: Bool = true) {
    let sameTheme = self.theme == theme
    let animate = animateChanges && window != nil && streaming && !UIAccessibility.isReduceMotionEnabled
    self.theme = theme
    while blocks.count > sources.count { blocks.removeLast().view.removeFromSuperview() }
    for (index, source) in sources.enumerated() {
      if index == blocks.count {
        let block = Block()
        block.view.sessionId = sessionId
        block.view.onAttachmentSizeChanged = { [weak self] in
          guard let self else { return }
          self.invalidateMeasuredWidths()
          self.onLayoutChange?()
        }
        block.view.linkHandler = { [weak self] payload, _, _ in
          switch payload {
          case .url(let url): self?.onLink?(url.absoluteString)
          case .string(let string): self?.onLink?(string)
          }
        }
        block.view.trackedScrollView = trackedScrollView
        block.view.onGenuiPrompt = { [weak self] in self?.onGenuiPrompt?($0) }
        block.view.onGenuiOpenSession = { [weak self] in self?.onGenuiOpenSession?($0) }
        block.view.onGenuiInteraction = { [weak self] in self?.onGenuiInteraction?() }
        block.label.setDisplayActive(displayActive)
        block.label.setShine(shineEnabled)
        blocks.append(block)
        addSubview(block.view)
      }
      let block = blocks[index]
      guard block.source !== source || !sameTheme else { continue }
      let isNew = block.source == nil
      // Only newly inserted complete blocks fade as a whole. Long live text
      // keeps its animated tail; code and tables own separate native labels.
      var blockAnimation = isNew && index < sources.count - 1
      if case .codeBlock = source.node { blockAnimation = true }
      if case .table = source.node { blockAnimation = true }
      block.label.prepare(animate: animate && !blockAnimation, reset: isNew)
      // MarkdownView lays out synchronously inside setContentImmediately, adding
      // fresh code/table views at .zero. Completion folds the reply inside a
      // UIView animation block, which would grow them from the top-left corner.
      // MarkdownView shares colors.code between inline and fenced code, and its
      // decoration hook only receives plain text. CodeView's theme is internal.
      var blockTheme = theme
      if !source.features.contains(.codeBlock), blockTheme.colors.body != .secondaryLabel {
        blockTheme.colors.code = .lodyInlineCode
      }
      UIView.performWithoutAnimation {
        block.view.setContentImmediately(source.content, theme: blockTheme, features: source.features)
      }
      if blockAnimation {
        block.label.prepare(animate: false, reset: true)
        block.label.finishAnimation()
      }
      if animate && isNew && blockAnimation {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = 0.18
        fade.preferredFrameRateRange = LodyFrameRate.high
        block.view.layer.add(fade, forKey: "stream-block")
      }
      block.source = source
      block.settle = true
      hasUnsettledBlock = true
      block.cachedFileActions = nil
      block.width = 0
      // CoreText's natural height excludes the final paragraph's spacing.
      // Preserve that spacing between independently measured blocks.
      let text = block.label.attributedText
      block.topSpacing = 0
      block.bottomSpacing = 0
      let string = text.string as NSString
      var end = string.length
      while end > 0 && (string.character(at: end - 1) == 10 || string.character(at: end - 1) == 13) { end -= 1 }
      if end > 0 {
        let first = text.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        let last = text.attribute(.paragraphStyle, at: end - 1, effectiveRange: nil) as? NSParagraphStyle
        block.topSpacing = first?.paragraphSpacingBefore ?? 0
        block.bottomSpacing = (last?.paragraphSpacing ?? 0) + (last?.lineSpacing ?? 0)
      }
    }
    measure(width: width)
  }

  func invalidateMeasuredWidths() {
    for block in blocks {
      block.width = 0
      block.view.markContentLayoutDirty()
    }
    hasUnsettledBlock = true
    if measuredWidth > 0 {
      measure(width: measuredWidth)
    }
  }

  func measure(width: CGFloat) {
    let width = max(1, width)
    if width == measuredWidth && !hasUnsettledBlock { return }
    var y: CGFloat = 0
    for (index, block) in blocks.enumerated() {
      if index > 0 { y += block.topSpacing }
      if block.width != width {
        block.height = block.view.boundingSize(for: width).height
        block.width = width
      }
      let frame = CGRect(x: 0, y: y, width: width, height: block.height)
      if block.settle {
        block.settle = false
        UIView.performWithoutAnimation {
          block.view.frame = frame
          block.view.layoutIfNeeded()
        }
      } else if block.view.frame != frame {
        block.view.frame = frame
      }
      y += block.height
      if index < blocks.count - 1 { y += block.bottomSpacing }
    }
    hasUnsettledBlock = false
    measuredWidth = width
    measuredHeight = ceil(y)
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    if bounds.width != measuredWidth || hasUnsettledBlock { measure(width: bounds.width) }
    for block in blocks {
      block.view.configureTablesIfNeeded()
    }
  }

  override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
    if super.point(inside: point, with: event) { return true }
    return subviews.contains { $0.point(inside: $0.convert(point, from: self), with: event) }
  }

  override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
    guard !isHidden, alpha > 0.01, isUserInteractionEnabled else { return nil }
    for subview in subviews.reversed() {
      if let hit = subview.hitTest(subview.convert(point, from: self), with: event) { return hit }
    }
    return super.hitTest(point, with: event)
  }

  var fileActions: [UIAccessibilityCustomAction] {
    var result: [UIAccessibilityCustomAction] = []
    for block in blocks {
      if let cached = block.cachedFileActions {
        result.append(contentsOf: cached)
      } else if let content = block.source?.content {
        let computed = block.view.fileActions(content)
        block.cachedFileActions = computed
        result.append(contentsOf: computed)
      }
    }
    return result
  }

  var tailLength: Int {
    guard let block = blocks.last else { return 0 }
    if let node = block.source?.node, case let .codeBlock(_, content) = node { return content.utf16.count }
    return block.label.attributedText.length
  }
}
