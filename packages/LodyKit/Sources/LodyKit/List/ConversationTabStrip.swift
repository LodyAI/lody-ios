import UIKit
import LodyDesignSystem

/// A single conversation's exact targets. Tabs share a horizontal lane, never a tree level.
final class ConversationTabStrip: UIView, UIScrollViewDelegate {
  struct Item {
    var id: String
    var title: String
    var detail: String = ""
    var status: String = ""
    var cliType: String? = nil
    var agentType: String? = nil
    var glyph: LodyStatusGlyph.Kind = .none
    var current = false
    var enabled = true
    var opensReply = false
    var separateOpen = false
    var openEnabled = true
  }
  let scroll = UIScrollView()
  private let fade = CAGradientLayer()
  private var leadingOverlay: LodyEdgeFade?
  private var trailingOverlay: LodyEdgeFade?
  /// When set (opaque scrolling hosts like `ChatOperationCell`), paints direct horizontal
  /// `LodyEdgeFade` overlays with zero `CALayer.mask` offscreen passes. Translucent surfaces
  /// (e.g. Liquid Glass sheets) leave this `nil` so overflow fades remain alpha-transparent.
  var fadeColor: UIColor? {
    didSet {
      guard fadeColor != oldValue else { return }
      lastFadeState = nil
      updateFades()
    }
  }
  private(set) var buttons: [UIButton] = []
  private(set) var openButtons: [UIButton] = []
  private(set) var contents: [ConversationTreeRow] = []
  private var items: [Item] = []
  private var previousIDs: [String] = []
  private(set) var fadesLeading = false
  private(set) var fadesTrailing = false
  /// Inner room on each side of a row; hosts widen the strip by this much so content stays put.
  var rowPadding: CGFloat = 0
  var onSelect: ((String) -> Void)?
  /// Lifting a row drags its conversation to be referenced on the page below; nil (or a nil
  /// payload) keeps rows tap-only. Set before `configure`.
  var referenceDrag: ((_ id: String) -> SessionReferenceDrag?)?
  /// A row was lifted for a reference drag.
  var onReferenceDragBegin: (() -> Void)?
  var onOpen: ((String) -> Void)?

  private struct FadeState: Equatable {
    let bounds: CGRect
    let leading: Bool
    let trailing: Bool
    let usesOverlay: Bool
  }

  private var lastFadeState: FadeState?

  override init(frame: CGRect) {
    super.init(frame: frame)
    scroll.showsHorizontalScrollIndicator = false
    scroll.showsVerticalScrollIndicator = false
    scroll.alwaysBounceVertical = false
    scroll.isDirectionalLockEnabled = true
    scroll.delegate = self
    addSubview(scroll)
    fade.startPoint = CGPoint(x: 0, y: 0.5)
    fade.endPoint = CGPoint(x: 1, y: 0.5)
  }
  required init?(coder: NSCoder) { fatalError() }

  func configure(_ items: [Item]) {
    let changed = items.map(\.id) != previousIDs
    self.items = items
    previousIDs = items.map(\.id)
    for view in buttons { view.removeFromSuperview() }
    for view in openButtons { view.removeFromSuperview() }
    for view in contents { view.removeFromSuperview() }
    buttons = []; openButtons = []; contents = []
    for item in items {
      let button = UIButton(type: .system)
      button.isEnabled = item.enabled
      button.accessibilityLabel = [item.title, item.status, item.detail].filter { !$0.isEmpty }.joined(separator: ", ")
      button.accessibilityIdentifier = "session-relation-" + item.id
      button.accessibilityTraits = item.current ? [.button, .selected] : [.button]
      if item.opensReply { button.accessibilityHint = String(localized: "session.operation.fullReply", bundle: .lody) }
      button.addAction(UIAction { [weak self] _ in self?.onSelect?(item.id) }, for: .touchUpInside)
      if referenceDrag != nil {
        let drag = UIDragInteraction(delegate: self)
        // Off by default on iPhone.
        drag.isEnabled = true
        button.addInteraction(drag)
      }
      scroll.addSubview(button)
      let content = ConversationTreeRow()
      content.titleLabel.text = item.title
      content.detailLabel.text = item.detail
      content.statusLabel.text = item.glyph == .none ? item.status : ""
      content.isCurrent = item.current
      content.setAgent(cliType: item.cliType, agentType: item.agentType)
      content.glyph.kind = item.glyph
      content.accessibilityElementsHidden = true
      scroll.addSubview(content)
      let open = UIButton(type: .system)
      open.setImage(UIImage(systemName: "arrow.up.right"), for: .normal)
      open.tintColor = .lodyInk
      open.isHidden = !item.separateOpen
      open.isEnabled = item.openEnabled
      open.accessibilityLabel = String(localized: "session.operation.open", bundle: .lody) + ", " + item.title
      open.addAction(UIAction { [weak self] _ in self?.onOpen?(item.id) }, for: .touchUpInside)
      scroll.addSubview(open)
      buttons.append(button); openButtons.append(open); contents.append(content)
    }
    if changed { scroll.contentOffset = .zero }
    setNeedsLayout()
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    scroll.frame = bounds
    var x: CGFloat = 0
    for index in items.indices {
      let item = items[index]
      contents[index].padding = rowPadding
      let width = items.count == 1 ? bounds.width : max(220, min(300, bounds.width * 0.88))
      let openWidth: CGFloat = item.separateOpen ? 44 : 0
      buttons[index].frame = CGRect(x: x, y: 0, width: max(0, width - openWidth), height: bounds.height)
      contents[index].frame = buttons[index].frame
      openButtons[index].frame = CGRect(x: x + width - openWidth, y: 0, width: openWidth, height: bounds.height)
      x += width + max(0, LodySpacing.lg - 2 * rowPadding)
    }
    scroll.contentSize = CGSize(width: max(bounds.width, x - max(0, LodySpacing.lg - 2 * rowPadding)), height: bounds.height)
    let offset = min(max(0, scroll.contentOffset.x), max(0, scroll.contentSize.width - bounds.width))
    if offset != scroll.contentOffset.x && !scroll.isDragging { scroll.contentOffset.x = offset }
    updateFades()
  }

  func scrollViewDidScroll(_ scrollView: UIScrollView) { updateFades() }

  private func updateFades() {
    let nextLeading = scroll.contentOffset.x > 0.5
    let nextTrailing = scroll.contentOffset.x + scroll.bounds.width < scroll.contentSize.width - 0.5
    fadesLeading = nextLeading
    fadesTrailing = nextTrailing
    let usesOverlay = fadeColor != nil
    let nextState = FadeState(bounds: bounds, leading: nextLeading, trailing: nextTrailing, usesOverlay: usesOverlay)
    guard lastFadeState != nextState else { return }
    lastFadeState = nextState
    if let fadeColor {
      if layer.mask != nil { layer.mask = nil }
      let fadeWidth = min(16, bounds.width * 0.15)
      if nextLeading {
        let overlay = leadingOverlay ?? {
          let view = LodyEdgeFade(edge: .leading, color: fadeColor, opacity: 1, fadeHeight: 16, curve: .linear)
          addSubview(view)
          leadingOverlay = view
          return view
        }()
        overlay.color = fadeColor
        overlay.isHidden = false
        overlay.frame = CGRect(x: 0, y: 0, width: fadeWidth, height: bounds.height)
        bringSubviewToFront(overlay)
      } else {
        leadingOverlay?.isHidden = true
      }
      if nextTrailing {
        let overlay = trailingOverlay ?? {
          let view = LodyEdgeFade(edge: .trailing, color: fadeColor, opacity: 1, fadeHeight: 16, curve: .linear)
          addSubview(view)
          trailingOverlay = view
          return view
        }()
        overlay.color = fadeColor
        overlay.isHidden = false
        overlay.frame = CGRect(x: bounds.width - fadeWidth, y: 0, width: fadeWidth, height: bounds.height)
        bringSubviewToFront(overlay)
      } else {
        trailingOverlay?.isHidden = true
      }
      return
    }
    leadingOverlay?.isHidden = true
    trailingOverlay?.isHidden = true
    CATransaction.begin(); CATransaction.setDisableActions(true)
    if !nextLeading && !nextTrailing {
      if layer.mask != nil { layer.mask = nil }
    } else {
      let edge = min(0.15, 16 / max(1, bounds.width))
      fade.frame = bounds
      fade.locations = [0, NSNumber(value: edge), NSNumber(value: 1 - edge), 1]
      fade.colors = [nextLeading ? UIColor.clear.cgColor : UIColor.black.cgColor, UIColor.black.cgColor, UIColor.black.cgColor, nextTrailing ? UIColor.clear.cgColor : UIColor.black.cgColor]
      if layer.mask !== fade { layer.mask = fade }
    }
    CATransaction.commit()
  }
}

extension ConversationTabStrip: UIDragInteractionDelegate {
  func dragInteraction(_ interaction: UIDragInteraction, itemsForBeginning session: UIDragSession) -> [UIDragItem] {
    guard let view = interaction.view, let index = buttons.firstIndex(where: { $0 === view }), items.indices.contains(index),
          let reference = referenceDrag?(items[index].id) else { return [] }
    return [reference.dragItem()]
  }

  func dragInteraction(_ interaction: UIDragInteraction, previewForLifting item: UIDragItem, session: UIDragSession) -> UITargetedDragPreview? {
    guard let view = interaction.view, let index = buttons.firstIndex(where: { $0 === view }), contents.indices.contains(index) else { return nil }
    let parameters = UIDragPreviewParameters()
    parameters.visiblePath = UIBezierPath(roundedRect: contents[index].bounds, cornerRadius: LodyRadius.md)
    parameters.backgroundColor = LodyUIColor.bgRaised
    return UITargetedDragPreview(view: contents[index], parameters: parameters)
  }

  func dragInteraction(_ interaction: UIDragInteraction, sessionIsRestrictedToDraggingApplication session: UIDragSession) -> Bool { true }

  func dragInteraction(_ interaction: UIDragInteraction, sessionWillBegin session: UIDragSession) {
    onReferenceDragBegin?()
  }
}
