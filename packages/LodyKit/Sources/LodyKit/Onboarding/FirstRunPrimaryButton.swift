import LodyDesignSystem
import SwiftUI
import UIKit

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
