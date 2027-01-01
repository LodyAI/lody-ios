import LodyDesignSystem
import SwiftUI
import UIKit

/// One page of the carousel. Its picture and its two lines of text are separate
/// layers, so a page change only moves them and never lays them out again.
@MainActor
final class FirstRunCard: UIView {
  let playback: FirstRunPlayback
  /// Picture, heading, text: the order in which they arrive.
  let parts: [UIView]
  /// Distance from the centre in pages: -1 has left, 1 is still to come.
  private(set) var offset: CGFloat = 0

  init(name: String, duration: Double, picture: @escaping (FirstRunTimeline) -> AnyView) {
    let playback = FirstRunPlayback()
    self.playback = playback
    let art = UIHostingConfiguration {
      FirstRunStage(playback: playback, duration: duration, picture: picture)
    }.margins(.all, 0).makeContentView()
    let title = UIHostingConfiguration {
      Text(FirstRunCarousel.text("firstRun.\(name).title"))
        .lodyTextStyle(.largeTitle)
        .minimumScaleFactor(0.83)
        .foregroundStyle(LodyColor.textPrimary)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .accessibilityAddTraits(.isHeader)
    }.margins(.all, 0).makeContentView()
    let body = UIHostingConfiguration {
      Text(FirstRunCarousel.text("firstRun.\(name).body"))
        .lodyTextStyle(.body)
        .foregroundStyle(LodyColor.textSecondary)
        .multilineTextAlignment(.center)
        .frame(maxWidth: 264)
        .frame(maxWidth: .infinity)
    }.margins(.all, 0).makeContentView()
    parts = [art, title, body]
    super.init(frame: .zero)
    for part in parts {
      part.translatesAutoresizingMaskIntoConstraints = false
      addSubview(part)
    }
    art.setContentHuggingPriority(UILayoutPriority(1), for: .vertical)
    art.setContentCompressionResistancePriority(UILayoutPriority(1), for: .vertical)
    for text in [title, body] {
      text.setContentHuggingPriority(.required, for: .vertical)
      text.setContentCompressionResistancePriority(.required, for: .vertical)
    }
    // The text keeps its room, and the picture takes what is left.
    let text = UILayoutGuide()
    addLayoutGuide(text)
    let resting = text.heightAnchor.constraint(equalToConstant: 96)
    resting.priority = .defaultHigh
    NSLayoutConstraint.activate([
      art.topAnchor.constraint(equalTo: topAnchor),
      art.leadingAnchor.constraint(equalTo: leadingAnchor),
      art.trailingAnchor.constraint(equalTo: trailingAnchor),
      art.bottomAnchor.constraint(equalTo: text.topAnchor),
      text.bottomAnchor.constraint(equalTo: bottomAnchor),
      resting,
      title.topAnchor.constraint(equalTo: text.topAnchor),
      title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: LodySpacing.lg),
      title.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -LodySpacing.lg),
      body.topAnchor.constraint(equalTo: title.bottomAnchor, constant: LodySpacing.md),
      body.leadingAnchor.constraint(equalTo: title.leadingAnchor),
      body.trailingAnchor.constraint(equalTo: title.trailingAnchor),
      body.bottomAnchor.constraint(lessThanOrEqualTo: text.bottomAnchor),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func place(_ next: CGFloat) {
    offset = min(1, max(-1, next))
    parts.forEach(apply)
  }

  /// Slides to a resting place. Every part leaves at once, because a pause after the
  /// finger lifts reads as a stutter; the text only takes longer to settle.
  func slide(to next: CGFloat, velocity: CGFloat) -> [UIViewPropertyAnimator] {
    offset = next
    let still = UIAccessibility.isReduceMotionEnabled
    return parts.enumerated().map { index, part in
      let spring = UISpringTimingParameters(dampingRatio: 1, initialVelocity: CGVector(dx: velocity, dy: velocity))
      let animator = UIViewPropertyAnimator(duration: still ? LodyMotion.base : 0.31 + 0.05 * Double(index), timingParameters: spring)
      animator.addAnimations { self.apply(part) }
      animator.startAnimation()
      return animator
    }
  }

  /// Takes over from a slide that was stopped part of the way.
  func hold() {
    guard bounds.width > 0, !UIAccessibility.isReduceMotionEnabled else { return }
    place(parts[0].transform.tx / bounds.width)
  }

  private func apply(_ part: UIView) {
    let still = UIAccessibility.isReduceMotionEnabled
    part.transform = still ? .identity : CGAffineTransform(translationX: offset * bounds.width, y: 0)
    part.alpha = 1 - abs(offset)
  }
}
