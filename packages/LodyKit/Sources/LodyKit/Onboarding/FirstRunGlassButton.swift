import LodyDesignSystem
import UIKit

/// A navigation action at the top of a first-run page, matching the system bar buttons that follow it.
/// With a symbol, the title is only its accessibility label.
@MainActor
func firstRunGlassButton(_ title: String, symbol: String? = nil, action: @escaping @MainActor () -> Void) -> UIButton {
  var configuration = UIButton.Configuration.lodyGlass()
  configuration.cornerStyle = .capsule
  configuration.baseForegroundColor = LodyUIColor.textPrimary
  if let symbol {
    configuration.image = UIImage(systemName: symbol)
    configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .body, scale: .large)
    configuration.contentInsets = .zero
  } else {
    configuration.attributedTitle = AttributedString(title, attributes: AttributeContainer([.font: LodyTextStyle.bodyEmphasis.uiFont]))
    configuration.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: LodySpacing.lg, bottom: 0, trailing: LodySpacing.lg)
  }
  let button = UIButton(configuration: configuration, primaryAction: UIAction { _ in action() })
  button.accessibilityLabel = title
  button.translatesAutoresizingMaskIntoConstraints = false
  button.setContentHuggingPriority(.required, for: .horizontal)
  button.setContentCompressionResistancePriority(.required, for: .horizontal)
  button.heightAnchor.constraint(greaterThanOrEqualToConstant: LodySize.touchTarget).isActive = true
  if symbol != nil { button.widthAnchor.constraint(equalTo: button.heightAnchor).isActive = true }
  return button
}
