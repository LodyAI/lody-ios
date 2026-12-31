import Combine
import LodyDesignSystem
import SwiftUI
import UIKit

@MainActor
final class FirstRunPlayback: ObservableObject {
  @Published var visible = false
  /// Changes when the picture should start over the next time it plays.
  @Published var run = 0
}

/// What Lody does, in three pages that loop. Every page stays built, and its
/// picture holds still while pages move, so Core Animation only shifts finished layers.
@MainActor
final class FirstRunCarousel: UIView, UIGestureRecognizerDelegate {
  /// How long each page stays once it has arrived.
  private static let stays: [Double] = [6.25, 7.5, 8.15]

  private let cards = [
    FirstRunCard(name: "connect", duration: 7.2) { AnyView(FirstRunConnectArt(clock: $0)) },
    FirstRunCard(name: "parallel", duration: 16) { AnyView(FirstRunParallelArt(clock: $0)) },
    FirstRunCard(name: "build", duration: 9) { AnyView(FirstRunBuildArt(clock: $0)) },
  ]
  private let dots = UIPageControl()
  private var page = 0
  private var visible = false
  private var automatic = true
  private var dragging = false
  /// Where the pages were, in pages past the current one, when the finger caught them.
  private var grabbed: CGFloat = 0
  private var slides: [UIViewPropertyAnimator] = []
  private var autoplay: Task<Void, Never>?
  private var subscription: AnyCancellable?
  private var observers: [NSObjectProtocol] = []

  init(playback: FirstRunPlayback) {
    super.init(frame: .zero)
    clipsToBounds = true
    accessibilityIdentifier = "first-run-carousel"
    // The pictures take whatever height the controls around them leave.
    setContentHuggingPriority(UILayoutPriority(1), for: .vertical)
    setContentCompressionResistancePriority(.defaultLow, for: .vertical)
    dots.numberOfPages = cards.count
    dots.pageIndicatorTintColor = LodyUIColor.borderStrong
    dots.currentPageIndicatorTintColor = LodyUIColor.textPrimary
    dots.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      automatic = false
      turn(by: dots.currentPage - page)
    }, for: .valueChanged)
    for view in cards + [dots] {
      view.translatesAutoresizingMaskIntoConstraints = false
      addSubview(view)
    }
    for card in cards {
      NSLayoutConstraint.activate([
        card.topAnchor.constraint(equalTo: topAnchor),
        card.leadingAnchor.constraint(equalTo: leadingAnchor),
        card.trailingAnchor.constraint(equalTo: trailingAnchor),
        card.bottomAnchor.constraint(equalTo: dots.topAnchor),
      ])
    }
    NSLayoutConstraint.activate([
      dots.centerXAnchor.constraint(equalTo: centerXAnchor),
      dots.bottomAnchor.constraint(equalTo: bottomAnchor),
      dots.heightAnchor.constraint(equalToConstant: LodySize.touchTarget),
    ])
    let pan = UIPanGestureRecognizer(target: self, action: #selector(drag(_:)))
    pan.delegate = self
    addGestureRecognizer(pan)
    subscription = playback.$visible.sink { [weak self] visible in
      self?.visible = visible
      self?.update()
    }
    for name in [UIApplication.willResignActiveNotification, UIApplication.didBecomeActiveNotification,
                 UIAccessibility.reduceMotionStatusDidChangeNotification, UIAccessibility.voiceOverStatusDidChangeNotification] {
      observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
        let resigning = note.name == UIApplication.willResignActiveNotification
        MainActor.assumeIsolated { self?.update(foreground: !resigning) }
      })
    }
    arrange(past: 0)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    autoplay?.cancel()
    observers.forEach(NotificationCenter.default.removeObserver)
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    if slides.isEmpty, !dragging { arrange(past: 0) }
  }

  static func text(_ key: String) -> String {
    String(localized: String.LocalizationValue(key), bundle: .lody)
  }

  // MARK: Moving

  private func arrange(past: CGFloat) {
    for (index, card) in cards.enumerated() {
      card.place((CGFloat(index - page) - past).remainder(dividingBy: CGFloat(cards.count)))
      card.accessibilityElementsHidden = index != page
    }
  }

  /// Stops a running slide where it is, so the finger or the next slide continues from there.
  private func catchSlide() {
    guard !slides.isEmpty else { return }
    slides.forEach { $0.stopAnimation(true) }
    slides = []
    cards.forEach { $0.hold() }
  }

  /// `speed` is the finger's, in pages per second towards the following page.
  private func slide(by step: Int, speed: CGFloat = 0) {
    catchSlide()
    let old = page
    page = (page + step + cards.count) % cards.count
    let forward: CGFloat = step < 0 ? -1 : 1
    if step != 0, abs(cards[page].offset) == 1 { cards[page].place(forward) }
    let left = cards[page].offset
    let velocity = abs(left) > 0.01 ? min(12, max(0, speed / left)) : 0
    dots.currentPage = page
    for (index, card) in cards.enumerated() {
      card.accessibilityElementsHidden = index != page
      guard index != page, abs(card.offset) < 1 else { continue }
      let side: CGFloat = card.offset < 0 ? -1 : 1
      slides += card.slide(to: index == old ? -forward : side, velocity: velocity)
    }
    slides += cards[page].slide(to: 0, velocity: velocity)
    // The arriving text is the last thing to move.
    slides.last?.addCompletion { [weak self] _ in self?.landed() }
    update()
  }

  private func landed() {
    slides = []
    for (index, card) in cards.enumerated() where index != page { card.playback.run += 1 }
    update()
  }

  @objc private func drag(_ gesture: UIPanGestureRecognizer) {
    let width = max(bounds.width, 1)
    switch gesture.state {
    case .began:
      automatic = false
      dragging = true
      catchSlide()
      grabbed = -cards[page].offset
      update()
    case .changed:
      arrange(past: min(1, max(-1, grabbed - gesture.translation(in: self).x / width)))
    case .ended, .cancelled, .failed:
      dragging = false
      let speed = gesture.state == .ended ? -gesture.velocity(in: self).x / width : 0
      let past = -cards[page].offset
      turn(by: min(1, max(-1, Int((past + 0.2 * speed).rounded()))), speed: speed)
    default: break
    }
  }

  /// A page change someone asked for, which autoplay is not.
  private func turn(by step: Int, speed: CGFloat = 0) {
    if step != 0 { UISelectionFeedbackGenerator().selectionChanged() }
    slide(by: step, speed: speed)
  }

  override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
    guard let pan = gesture as? UIPanGestureRecognizer else { return true }
    let velocity = pan.velocity(in: self)
    return abs(velocity.x) > abs(velocity.y)
  }

  // MARK: Playing

  private func update(foreground: Bool = UIApplication.shared.applicationState == .active) {
    let playing = visible && foreground && slides.isEmpty && !dragging
      && !UIAccessibility.isReduceMotionEnabled && !UIAccessibility.isVoiceOverRunning
    for (index, card) in cards.enumerated() {
      let plays = playing && index == page
      if card.playback.visible != plays { card.playback.visible = plays }
    }
    autoplay?.cancel()
    guard playing, automatic else { return }
    let stay = Self.stays[page]
    autoplay = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(stay)) } catch { return }
      self?.slide(by: 1)
    }
  }
}
