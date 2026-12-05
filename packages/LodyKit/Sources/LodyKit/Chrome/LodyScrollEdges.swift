import ObjectiveC
import UIKit

/// Native scroll owners configure their scroll edges here. Every edge is drawn by
/// `LodyEdgeFade`; UIKit's own scroll edge effects stay hidden on every system.
@MainActor
enum LodyScrollEdges {
  static let ownerChanged = Notification.Name("LodyContentScrollViewChanged")

  /// Registers `scrollView` with the owner's bars and gives it default top and
  /// bottom fades unless its edges were already configured.
  static func bind(_ scrollView: UIScrollView, to owner: UIViewController) {
    if LodyScrollEdgeFades.existing(on: scrollView) == nil { navigation(scrollView) }
    guard owner.contentScrollView(for: .top) !== scrollView ||
      owner.contentScrollView(for: .bottom) !== scrollView else { return }
    owner.setContentScrollView(scrollView, for: .top)
    owner.setContentScrollView(scrollView, for: .bottom)
    NotificationCenter.default.post(name: ownerChanged, object: owner)
  }

  static func unbind(_ scrollView: UIScrollView, from owner: UIViewController) {
    var changed = false
    for edge in [NSDirectionalRectEdge.top, .bottom] where owner.contentScrollView(for: edge) === scrollView {
      owner.setContentScrollView(nil, for: edge)
      changed = true
    }
    if changed { NotificationCenter.default.post(name: ownerChanged, object: owner) }
  }

  static func navigation(_ scrollView: UIScrollView) {
    LodyScrollEdgeFades.on(scrollView).show(top: true, bottom: true)
  }

  /// The transcript's host draws both edges: the conversation header fade on top
  /// and the composer fade below.
  static func chat(_ scrollView: UIScrollView) {
    LodyScrollEdgeFades.on(scrollView).show(top: false, bottom: false)
  }

  static func grouped(_ scrollView: UIScrollView) {
    navigation(scrollView)
  }

  static func floatingControls(_ scrollView: UIScrollView) {
    LodyScrollEdgeFades.on(scrollView).show(bottom: true)
  }

  static func setEdgesHidden(_ scrollView: UIScrollView?, top: Bool? = nil, bottom: Bool? = nil) {
    guard let scrollView else { return }
    LodyScrollEdgeFades.on(scrollView).show(top: top.map { !$0 }, bottom: bottom.map { !$0 })
  }

  /// Extends the fade on `edge` of `scrollView` to cover a floating `container`.
  /// Passing `nil` returns the container's previous scroll view to its safe-area edge.
  static func shape(_ container: UIView, around scrollView: UIScrollView?, edge: UIRectEdge) {
    let previous = objc_getAssociatedObject(container, &shapedFadesKey) as? LodyScrollEdgeFades
    let next = scrollView.map { LodyScrollEdgeFades.on($0) }
    if let previous, previous !== next { previous.anchor(edge, to: nil) }
    objc_setAssociatedObject(container, &shapedFadesKey, next, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    next?.anchor(edge, to: container)
  }
}

private var edgeFadesKey: UInt8 = 0
private var shapedFadesKey: UInt8 = 0

/// The top and bottom fades of one scroll view. They live inside the scroll view,
/// pinned to its frame so they stay put while content scrolls underneath.
@MainActor
private final class LodyScrollEdgeFades {
  private weak var scrollView: UIScrollView?
  private let top = LodyEdgeFade(edge: .top)
  private let bottom = LodyEdgeFade()
  private let topSafeEdge: NSLayoutConstraint
  private let bottomSafeEdge: NSLayoutConstraint
  private var topAnchor: (view: UIView, constraint: NSLayoutConstraint)?
  private var bottomAnchor: (view: UIView, constraint: NSLayoutConstraint)?

  static func existing(on scrollView: UIScrollView) -> LodyScrollEdgeFades? {
    objc_getAssociatedObject(scrollView, &edgeFadesKey) as? LodyScrollEdgeFades
  }

  static func on(_ scrollView: UIScrollView) -> LodyScrollEdgeFades {
    if let fades = existing(on: scrollView) { return fades }
    let fades = LodyScrollEdgeFades(scrollView)
    objc_setAssociatedObject(scrollView, &edgeFadesKey, fades, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    return fades
  }

  private init(_ scrollView: UIScrollView) {
    self.scrollView = scrollView
    if #available(iOS 26.0, *) {
      scrollView.topEdgeEffect.isHidden = true
      scrollView.bottomEdgeEffect.isHidden = true
    }
    let frame = scrollView.frameLayoutGuide
    let safe = scrollView.safeAreaLayoutGuide
    for fade in [top, bottom] {
      fade.matchesBackdrop = true
      fade.isHidden = true
      fade.translatesAutoresizingMaskIntoConstraints = false
      // Above cells, pinned headers and the search field, which the scroll view
      // may insert after the fades.
      fade.layer.zPosition = 1000
      scrollView.addSubview(fade)
    }
    // The inner edge (safe area, or an anchored floating control) wins over the
    // outer frame edge, which yields when the fade needs its minimum height.
    // Floating controls replace these safe-area edges while they are anchored.
    topSafeEdge = top.bottomAnchor.constraint(equalTo: safe.topAnchor, constant: LodyEdgeFade.topExtent)
    topSafeEdge.priority = .defaultHigh
    bottomSafeEdge = bottom.topAnchor.constraint(equalTo: safe.bottomAnchor, constant: -LodyEdgeFade.overlap)
    bottomSafeEdge.priority = .defaultHigh
    let topFrameEdge = top.topAnchor.constraint(equalTo: frame.topAnchor)
    topFrameEdge.priority = .defaultLow
    let bottomFrameEdge = bottom.bottomAnchor.constraint(equalTo: frame.bottomAnchor)
    bottomFrameEdge.priority = .defaultLow
    NSLayoutConstraint.activate([
      top.leadingAnchor.constraint(equalTo: frame.leadingAnchor),
      top.trailingAnchor.constraint(equalTo: frame.trailingAnchor),
      // At least the mask's length, extending above the frame when the edge is shallow.
      top.topAnchor.constraint(lessThanOrEqualTo: frame.topAnchor),
      top.heightAnchor.constraint(greaterThanOrEqualToConstant: 100),
      topFrameEdge,
      topSafeEdge,
      bottom.leadingAnchor.constraint(equalTo: frame.leadingAnchor),
      bottom.trailingAnchor.constraint(equalTo: frame.trailingAnchor),
      bottom.bottomAnchor.constraint(greaterThanOrEqualTo: frame.bottomAnchor),
      bottom.heightAnchor.constraint(greaterThanOrEqualToConstant: 100),
      bottomFrameEdge,
      bottomSafeEdge,
    ])
  }

  func show(top showsTop: Bool? = nil, bottom showsBottom: Bool? = nil) {
    if let showsTop { top.isHidden = !showsTop }
    if let showsBottom { bottom.isHidden = !showsBottom }
  }

  /// Ends the fade on `edge` past `container` instead of the safe area.
  func anchor(_ edge: UIRectEdge, to container: UIView?) {
    guard let scrollView else { return }
    let current = edge == .top ? topAnchor : bottomAnchor
    if let current, current.view === container, current.constraint.isActive { return }
    current?.constraint.isActive = false
    var next: (view: UIView, constraint: NSLayoutConstraint)?
    // Constraints need a common ancestor; until the container joins the scroll
    // view's hierarchy the safe-area edge stays in effect.
    if let container, Self.shareAncestor(container, scrollView) {
      let constraint = edge == .top
        ? top.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: LodyEdgeFade.topExtent)
        : bottom.topAnchor.constraint(equalTo: container.topAnchor, constant: -LodyEdgeFade.overlap)
      constraint.isActive = true
      next = (container, constraint)
    }
    if edge == .top { topAnchor = next } else { bottomAnchor = next }
  }

  private static func shareAncestor(_ view: UIView, _ other: UIView) -> Bool {
    var ancestor: UIView? = view
    while let current = ancestor {
      if other.isDescendant(of: current) { return true }
      ancestor = current.superview
    }
    return false
  }
}
