import UIKit

/// Scroll-revealed project index, following innei-dev/lody-ios. The list keeps its full width.
@MainActor
final class InboxProjectIndex: UIView {
  struct Item: Equatable {
    let id: String
    let title: String
    let symbol: String
    let tint: String
    var image = ""
  }

  var jump: ((String) -> Void)?
  var reduceMotion: () -> Bool = { UIAccessibility.isReduceMotionEnabled }
  private(set) var visibilityAnimator: UIViewPropertyAnimator?
  private var presented = false
  private var animationGeneration = 0
  // Inject scheduling so expiry and stale callbacks can be verified without wall-clock sleeps.
  var scheduleDismiss: (TimeInterval, @escaping () -> Void) -> () -> Void = { delay, action in
    let work = DispatchWorkItem(block: action)
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    return { work.cancel() }
  }
  private struct ScrubState {
    let originY: CGFloat
    let originIndex: Int
    var selectedIndex: Int?
  }

  private struct RailGeometry: Equatable {
    let boundsSize: CGSize
    let insets: UIEdgeInsets
    let contentHeightBucket: Int

    init(boundsSize: CGSize, insets: UIEdgeInsets, contentHeight: CGFloat) {
      self.boundsSize = boundsSize
      self.insets = insets
      self.contentHeightBucket = Int((contentHeight * 2).rounded())
    }
  }

  private enum SelectionCache: Equatable {
    case uninitialized
    case none
    case index(Int)
  }

  private(set) var items: [Item] = []
  private var positions: [String: Int] = [:]
  private(set) var rail = CGRect.zero
  var touching: Bool { scrubState != nil }
  private var scrolling = false
  private var usable = false
  private var current: String?
  private var scrubState: ScrubState?
  private var generation = 0
  private var cancelDismiss: (() -> Void)?
  private let surface = UIView()
  private var cells: [Landmark] = []
  private var needsBinding = false
  private let selection = UIView()
  private let feedback = UISelectionFeedbackGenerator()
  private weak var scroll: UIScrollView?
  private var backgroundObserver: NSObjectProtocol?

  init(scroll: UIScrollView) {
    self.scroll = scroll
    super.init(frame: .zero)
    isAccessibilityElement = true
    accessibilityIdentifier = "project-index"
    accessibilityTraits = .adjustable
    surface.backgroundColor = .secondarySystemBackground
    surface.layer.cornerRadius = 28
    surface.clipsToBounds = true
    surface.isUserInteractionEnabled = false
    addSubview(surface)
    selection.backgroundColor = .tertiarySystemFill
    surface.addSubview(selection)
    backgroundObserver = NotificationCenter.default.addObserver(
      forName: UIApplication.willResignActiveNotification, object: nil, queue: .main
    ) { [weak self] _ in MainActor.assumeIsolated { self?.cancel() } }
    isHidden = true
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    cancelDismiss?()
    if let backgroundObserver { NotificationCenter.default.removeObserver(backgroundObserver) }
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    if window == nil { cancel() }
  }

  override func safeAreaInsetsDidChange() {
    super.safeAreaInsetsDidChange()
    refresh(current: current)
  }

  private final class Landmark: UIView {
    private let label = UILabel()
    private let photo = UIImageView()
    private let dot = UIView()
    private var item: Item?
    private(set) var position = 0

    init() {
      super.init(frame: CGRect(x: 0, y: 0, width: 48, height: 48))
      let glyph = CGRect(x: 12, y: 12, width: 24, height: 24)
      label.frame = glyph
      label.textAlignment = .center
      label.font = .preferredFont(forTextStyle: .caption1)
      label.textColor = .secondaryLabel
      photo.frame = glyph
      photo.contentMode = .scaleAspectFit
      photo.tintColor = .secondaryLabel
      photo.clipsToBounds = true
      photo.layer.cornerRadius = 4
      dot.frame = CGRect(x: glyph.maxX - 3, y: glyph.minY, width: 6, height: 6)
      dot.layer.cornerRadius = 3
      for view in [label, photo, dot] { addSubview(view) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func bind(_ next: Item, at position: Int) {
      self.position = position
      guard item != next else { return }
      let sameImage = item?.image == next.image && item?.symbol == next.symbol
      item = next
      dot.backgroundColor = ["danger": UIColor.systemRed, "warning": .systemOrange, "blue": .systemBlue][next.tint]
      dot.isHidden = next.tint.isEmpty
      label.text = String(next.title.prefix(1)).uppercased()
      guard !sameImage else { return }
      photo.image = nil
      label.isHidden = false
      if !next.symbol.isEmpty {
        photo.image = UIImage(systemName: next.symbol)
        label.isHidden = true
      } else if let url = LodyListPhoto.url(next.image) {
        let source = next.image
        photo.image = LodyListPhoto.image(for: url, shape: .original) { [weak self] image in
          guard let self, self.item?.image == source, self.item?.symbol.isEmpty == true else { return }
          self.photo.image = image
          self.label.isHidden = true
        }
        label.isHidden = photo.image != nil
      }
    }
  }

  func update(_ next: [Item]) {
    guard next != items else { return }
    // A running task can change a folded project's dot during a scrub.
    // Keep the gesture anchored while the committed destinations stay put.
    if !items.elementsEqual(next, by: { $0.id == $1.id }) {
      cancel()
      positions.removeAll(keepingCapacity: !next.isEmpty)
      for (position, item) in next.enumerated() { positions[item.id] = position }
    }
    items = next
    if items.isEmpty {
      cells.forEach { $0.removeFromSuperview() }
      cells.removeAll()
      accessibilityValue = nil
    }
    needsBinding = true
    refresh(current: current)
  }

  private var lastRailGeometry: RailGeometry?
  private var lastSelection: SelectionCache = .uninitialized

  func refresh(current: String?) {
    let previousCurrent = self.current
    if !touching { self.current = current }
    guard let scroll else { return }
    let inset = scroll.adjustedContentInset
    let contentHeight = scroll.contentSize.height
    let nextGeometry = RailGeometry(boundsSize: bounds.size, insets: inset, contentHeight: contentHeight)
    let geometryChanged = needsBinding || lastRailGeometry != nextGeometry
    if !geometryChanged && !usable {
      // Fast path: index is hidden/unusable and neither items nor scroll geometry changed.
      return
    }
    if geometryChanged {
      lastRailGeometry = nextGeometry
      let available = bounds.height - inset.top - inset.bottom - 24
      let pitch: CGFloat = 48
      let padding: CGFloat = 12
      let capacity = max(0, Int((available - 2 * padding) / pitch))
      usable = items.count > 1 && contentHeight > scroll.bounds.height - inset.top - inset.bottom + 1 && capacity >= 2
      guard usable else {
        if presented || !isHidden { cancel() }
        return
      }
      let count = min(items.count, capacity)
      let height = CGFloat(count) * pitch + 2 * padding
      let safe = safeAreaLayoutGuide.layoutFrame
      let trailingX = safe.width > 0 ? safe.maxX : bounds.width
      let nextRail = CGRect(x: trailingX - 64, y: inset.top + 12 + (available - height) / 2, width: 56, height: height)
      if rail != nextRail {
        rail = nextRail
        surface.bounds = CGRect(origin: .zero, size: rail.size)
        surface.center = CGPoint(x: rail.midX, y: rail.midY)
        accessibilityFrame = UIAccessibility.convertToScreenCoordinates(rail, in: self)
      }
      if needsBinding || count != cells.count {
        needsBinding = false
        while cells.count > count { cells.removeLast().removeFromSuperview() }
        while cells.count < count {
          let cell = Landmark()
          cell.frame.origin = CGPoint(x: 4, y: padding + CGFloat(cells.count) * pitch)
          surface.addSubview(cell)
          cells.append(cell)
        }
        // Keep both endpoints and distribute the remaining 48 pt landmarks evenly.
        for (slot, cell) in cells.enumerated() {
          let position = Int((Double(slot) * Double(items.count - 1) / Double(count - 1)).rounded())
          cell.bind(items[position], at: position)
        }
        lastSelection = .uninitialized
      }
    } else if previousCurrent == self.current {
      return
    }
    let selected = self.current.flatMap { positions[$0] }
    let nextSelection: SelectionCache = selected.map { .index($0) } ?? .none
    if nextSelection != lastSelection {
      lastSelection = nextSelection
      if let selected, let cell = cells.first(where: { $0.position == selected }) {
        selection.frame = cell.frame.insetBy(dx: 4, dy: 4)
        selection.layer.cornerRadius = 20
        selection.isHidden = false
      } else {
        selection.isHidden = true
      }
      accessibilityValue = selected.map { items[$0].title }
    }
  }

  override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
    presented && !isHidden && rail.contains(point)
      && (surface.layer.presentation()?.frame ?? surface.frame).contains(point)
  }

  func setScrolling(_ value: Bool) {
    scrolling = value
    if value {
      invalidateDismiss()
      if usable { present(true) }
    } else if !touching && !isHidden { linger() }
  }

  func begin(at y: CGFloat) {
    guard presented, !isHidden, usable else { return }
    invalidateDismiss()
    scroll?.setContentOffset(scroll?.contentOffset ?? .zero, animated: false)
    scrolling = false
    feedback.prepare()
    let localY = y - rail.minY
    guard let cell = cells.min(by: { abs($0.frame.midY - localY) < abs($1.frame.midY - localY) }) else { return }
    let index = cell.position
    scrubState = ScrubState(originY: y, originIndex: index, selectedIndex: nil)
    select(index)
  }

  func scrub(at y: CGFloat) {
    guard let origin = scrubState, !items.isEmpty else { return }
    // Keep the tapped landmark anchored. Crossing into scrub mode must not switch
    // to an unrelated absolute proportional index after a one-point finger drift.
    let delta = y - origin.originY
    let allowance: CGFloat = 8
    guard abs(delta) > allowance else { select(origin.originIndex); return }
    let distance: CGFloat
    let destinations: Int
    if delta < 0 {
      distance = max(1, origin.originY - allowance - rail.minY)
      destinations = -origin.originIndex
    } else {
      distance = max(1, rail.maxY - origin.originY - allowance)
      destinations = items.count - 1 - origin.originIndex
    }
    let progress = min(1, (abs(delta) - allowance) / distance)
    select(origin.originIndex + Int((CGFloat(destinations) * progress).rounded()))
  }

  private func select(_ index: Int) {
    guard index != scrubState?.selectedIndex else { return }
    if scrubState?.selectedIndex != nil { feedback.selectionChanged() }
    scrubState?.selectedIndex = index
    current = items[index].id
    refresh(current: current)
    jump?(items[index].id)
  }

  func endTouch() {
    scrubState = nil
    if !scrolling && !isHidden { linger() }
  }

  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
    if let touch = touches.first { begin(at: touch.location(in: self).y) }
  }
  override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
    if let touch = touches.first { scrub(at: touch.location(in: self).y) }
  }
  override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { endTouch() }
  override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { endTouch() }

  private func invalidateDismiss() {
    generation += 1
    cancelDismiss?()
    cancelDismiss = nil
  }
  private func linger() {
    invalidateDismiss()
    let expected = generation
    cancelDismiss = scheduleDismiss(0.8) { [weak self] in
      guard let self, self.generation == expected, !self.touching, !self.scrolling else { return }
      self.cancelDismiss = nil
      self.present(false)
    }
  }
  func cancel() {
    invalidateDismiss()
    scrubState = nil
    scrolling = false
    present(false, animated: false)
  }

  private func present(_ shown: Bool, animated: Bool = true) {
    guard shown != presented || !animated else { return }
    presented = shown
    isAccessibilityElement = shown
    accessibilityElementsHidden = !shown
    // Disable interaction at the start of exit, while the capsule is still painted.
    isUserInteractionEnabled = shown
    animationGeneration += 1
    let expected = animationGeneration
    let visibleTransform = surface.layer.presentation()?.affineTransform() ?? surface.transform
    let visibleAlpha = surface.layer.presentation().map { CGFloat($0.opacity) } ?? surface.alpha
    visibilityAnimator?.stopAnimation(true)
    visibilityAnimator = nil
    let away = CGAffineTransform(translationX: 12, y: 0)
    guard animated, !reduceMotion(), window != nil else {
      surface.transform = .identity
      surface.alpha = 1
      isHidden = !shown
      return
    }
    surface.transform = isHidden ? away : visibleTransform
    surface.alpha = isHidden ? 0 : visibleAlpha
    isHidden = false
    let animator = UIViewPropertyAnimator(duration: shown ? 0.2 : 0.16, curve: .easeOut) { [weak self] in
      self?.surface.transform = shown ? .identity : away
      self?.surface.alpha = shown ? 1 : 0
    }
    animator.addCompletion { [weak self] _ in
      guard let self, self.animationGeneration == expected else { return }
      self.visibilityAnimator = nil
      self.isHidden = !shown
      self.surface.transform = .identity
      self.surface.alpha = 1
    }
    visibilityAnimator = animator
    animator.startAnimation()
  }

  override func accessibilityIncrement() { adjust(1) }
  override func accessibilityDecrement() { adjust(-1) }
  private func adjust(_ delta: Int) {
    guard presented, !isHidden, !items.isEmpty else { return }
    let index = min(items.count - 1, max(0, (current.flatMap { positions[$0] } ?? 0) + delta))
    current = items[index].id
    refresh(current: current)
    jump?(items[index].id)
    if !scrolling && !touching { linger() }
  }
}
