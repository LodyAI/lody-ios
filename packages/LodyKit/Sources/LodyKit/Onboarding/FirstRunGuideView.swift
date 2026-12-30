import LodyDesignSystem
import SwiftUI
import UIKit

/// Chats of a workspace with no computer, after "Later": the same pictures, and
/// a way back to the connect page.
@MainActor
final class FirstRunGuideView: UIView {
  let playback = FirstRunPlayback()

  init(frame: CGRect, connect: @escaping @MainActor () -> Void) {
    super.init(frame: frame)
    backgroundColor = LodyUIColor.bgBase
    accessibilityIdentifier = "first-run-guide"
    let carousel = firstRunCarouselView(playback)
    let button = firstRunPrimaryButton(String(localized: "home.onboarding.pairing.open", bundle: .lody), action: connect)
    button.accessibilityIdentifier = "first-run-guide-connect"
    for child in [carousel, button] {
      child.translatesAutoresizingMaskIntoConstraints = false
      addSubview(child)
    }
    NSLayoutConstraint.activate([
      carousel.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor),
      carousel.leadingAnchor.constraint(equalTo: leadingAnchor),
      carousel.trailingAnchor.constraint(equalTo: trailingAnchor),
      button.topAnchor.constraint(equalTo: carousel.bottomAnchor, constant: LodySpacing.md),
      button.leadingAnchor.constraint(equalTo: leadingAnchor, constant: LodySpacing.xxl),
      button.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -LodySpacing.xxl),
      button.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -LodySpacing.lg),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }
}

@MainActor
func firstRunCarouselView(_ playback: FirstRunPlayback) -> UIView {
  let view = FirstRunCarousel(playback: playback)
  // The pictures take whatever height the controls around them leave.
  view.setContentHuggingPriority(UILayoutPriority(1), for: .vertical)
  view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
  return view
}

@MainActor
func firstRunPrimaryButton(_ title: String, action: @escaping @MainActor () -> Void) -> UIButton {
  var configuration = UIButton.Configuration.lodyProminent(font: LodyTextStyle.bodyEmphasis.uiFont)
  configuration.title = title
  configuration.cornerStyle = .capsule
  configuration.imagePadding = LodySpacing.sm
  let button = UIButton(configuration: configuration, primaryAction: UIAction { _ in
    UIImpactFeedbackGenerator(style: .light).impactOccurred()
    action()
  })
  // The system's disabled fill keeps the white title, which then cannot be read.
  button.configurationUpdateHandler = { button in
    let enabled = button.isEnabled
    let pressed = enabled && button.isHighlighted && !UIAccessibility.isReduceMotionEnabled
    UIView.animate(withDuration: LodyMotion.fast, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut]) {
      button.transform = pressed ? CGAffineTransform(scaleX: 0.985, y: 0.985) : .identity
    }
    button.configuration?.background.backgroundColor = enabled ? nil : LodyUIColor.fillDisabled
    button.configuration?.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
      var attributes = attributes
      attributes.font = LodyTextStyle.bodyEmphasis.uiFont
      attributes.foregroundColor = enabled ? LodyAccent.foregroundColor : LodyUIColor.textTertiary
      return attributes
    }
  }
  button.heightAnchor.constraint(greaterThanOrEqualToConstant: LodySize.controlLg).isActive = true
  return button
}
