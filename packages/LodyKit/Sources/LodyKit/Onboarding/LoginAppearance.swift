import LodyDesignSystem
import UIKit

@MainActor
enum LoginPalette {
  static let page = LodyUIColor.bgBase
  static let label = LodyUIColor.textPrimary
  static let secondaryLabel = LodyUIColor.textSecondary
  static let tertiaryLabel = LodyUIColor.textPlaceholder
  static let separator = LodyUIColor.borderSubtle
  static let pressedFill = LodyUIColor.fillSelected
  static let danger = UIColor.systemRed
  static let dangerFill = UIColor.systemRed.withAlphaComponent(0.06)
  static let dangerEdge = UIColor.systemRed.withAlphaComponent(0.3)
  static let mutedCircle = LodyUIColor.fillSecondary
}

@MainActor
enum LoginType {
  static func font(_ size: CGFloat, _ weight: UIFont.Weight, style: UIFont.TextStyle) -> UIFont {
    UIFontMetrics(forTextStyle: style).scaledFont(for: .systemFont(ofSize: size, weight: weight))
  }

  static var description: UIFont { font(15, .regular, style: .subheadline) }
  static var control: UIFont { font(15, .medium, style: .body) }
  static var fieldLabel: UIFont { font(14, .regular, style: .footnote) }
  static var field: UIFont { font(16, .regular, style: .body) }
  static var small: UIFont { font(13, .regular, style: .footnote) }
  static var smallStrong: UIFont { font(13, .medium, style: .footnote) }
  static var legal: UIFont { font(13, .regular, style: .footnote) }
}

/// An empty title makes an icon-only button; its caller sets the accessibility label.
@MainActor
final class LoginButton: UIButton {
  enum Variant { case primary, secondary, ghost }

  static let height: CGFloat = 44

  let variant: Variant
  private let mark = UIImageView()
  private let title = UILabel()
  private let trailing = UIStackView()
  private let spinner = UIActivityIndicatorView(style: .medium)
  private let row = UIStackView()

  init(_ variant: Variant, title text: String, image: UIImage? = nil, centered: Bool = false) {
    self.variant = variant
    super.init(frame: .zero)
    translatesAutoresizingMaskIntoConstraints = false
    layer.cornerRadius = LodyRadius.lg
    layer.cornerCurve = .continuous
    heightAnchor.constraint(greaterThanOrEqualToConstant: variant == .primary ? LodySize.controlLg : Self.height).isActive = true
    mark.image = image
    // A symbol keeps its own size, which already matches the drawn marks.
    mark.contentMode = text.isEmpty && image?.isSymbolImage == true ? .center : .scaleAspectFit
    mark.isHidden = image == nil
    mark.setContentHuggingPriority(.required, for: .horizontal)
    let side: CGFloat = text.isEmpty ? 22 : 18
    NSLayoutConstraint.activate([mark.widthAnchor.constraint(equalToConstant: side), mark.heightAnchor.constraint(equalToConstant: side)])
    title.text = text
    title.isHidden = text.isEmpty
    title.font = LoginType.control
    title.adjustsFontForContentSizeCategory = true
    title.lineBreakMode = .byTruncatingTail
    title.textAlignment = centered ? .center : .natural
    trailing.axis = .horizontal
    trailing.spacing = 6
    trailing.alignment = .center
    trailing.setContentHuggingPriority(.required, for: .horizontal)
    trailing.setContentCompressionResistancePriority(.required, for: .horizontal)
    trailing.isHidden = true
    spinner.hidesWhenStopped = true
    row.axis = .horizontal
    row.alignment = .center
    row.spacing = 10
    row.isUserInteractionEnabled = false
    row.translatesAutoresizingMaskIntoConstraints = false
    if centered {
      // Spinner, label and trailing mark sit together in the middle.
      row.spacing = 8
      [spinner, mark, title, trailing].forEach(row.addArrangedSubview)
    } else {
      [mark, title, trailing].forEach(row.addArrangedSubview)
      title.setContentHuggingPriority(.defaultLow, for: .horizontal)
    }
    addSubview(row)
    var constraints = [
      row.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 8),
      row.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -8),
      row.centerYAnchor.constraint(equalTo: centerYAnchor),
    ]
    if centered {
      constraints += [
        row.centerXAnchor.constraint(equalTo: centerXAnchor),
        row.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 14),
      ]
    } else {
      constraints += [
        row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
        row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
      ]
    }
    NSLayoutConstraint.activate(constraints)
    accessibilityLabel = text
    lodyObserveTraitChanges([.userInterfaceStyle]) { (view: LoginButton, _: UITraitCollection) in view.paint() }
    paint()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  var titleText: String {
    get { title.text ?? "" }
    set {
      title.text = newValue
      accessibilityLabel = newValue
    }
  }

  /// A trailing view after the label: an arrow.
  func setTrailing(_ view: UIView?) {
    trailing.arrangedSubviews.forEach { $0.removeFromSuperview() }
    if let view { trailing.addArrangedSubview(view) }
    trailing.isHidden = view == nil
    paint()
  }

  /// An icon-only button swaps its mark for the spinner; a titled one shows both.
  func setWorking(_ working: Bool) {
    if working { spinner.startAnimating() } else { spinner.stopAnimating() }
    if title.isHidden { mark.isHidden = working }
  }

  /// Marks the method used last time with an ink edge.
  var isLastUsed = false { didSet { paint() } }

  override var isHighlighted: Bool {
    didSet {
      paint()
      guard variant == .secondary, oldValue != isHighlighted else { return }
      let pressed = isHighlighted && !UIAccessibility.isReduceMotionEnabled
      UIView.animate(withDuration: LodyMotion.fast, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut]) {
        self.transform = pressed ? CGAffineTransform(scaleX: 0.95, y: 0.95) : .identity
      }
    }
  }
  override var isEnabled: Bool { didSet { paint() } }

  override func layoutSubviews() {
    super.layoutSubviews()
    if variant == .primary { layer.cornerRadius = bounds.height / 2 }
  }

  private func paint() {
    let ink: UIColor
    switch variant {
    case .primary:
      backgroundColor = LoginPalette.label.withAlphaComponent(isHighlighted ? 0.86 : 1)
      ink = LoginPalette.page
    case .secondary:
      backgroundColor = isHighlighted ? LoginPalette.pressedFill : .clear
      layer.borderWidth = isLastUsed ? LodyStroke.strong : LodyStroke.default
      layer.borderColor = (isLastUsed ? LoginPalette.label : LoginPalette.separator).resolvedColor(with: traitCollection).cgColor
      ink = LoginPalette.label
    case .ghost:
      backgroundColor = isHighlighted ? LoginPalette.pressedFill : .clear
      ink = isHighlighted ? LoginPalette.label : LoginPalette.secondaryLabel
    }
    title.textColor = ink
    mark.tintColor = ink
    spinner.color = ink
    trailing.arrangedSubviews.compactMap { $0 as? UIImageView }.forEach { $0.tintColor = ink.withAlphaComponent(0.8) }
    alpha = isEnabled ? 1 : 0.5
  }
}

/// A small label above an outlined field.
@MainActor
final class LoginField: UIView {
  let field = LoginTextField()
  private let label = UILabel()

  init(label text: String) {
    super.init(frame: .zero)
    let stack = UIStackView(arrangedSubviews: [label, field])
    stack.axis = .vertical
    stack.spacing = LodySpacing.sm
    stack.translatesAutoresizingMaskIntoConstraints = false
    addSubview(stack)
    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: topAnchor),
      stack.leadingAnchor.constraint(equalTo: leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: trailingAnchor),
      stack.bottomAnchor.constraint(equalTo: bottomAnchor),
    ])
    label.text = text
    label.font = LoginType.fieldLabel
    label.adjustsFontForContentSizeCategory = true
    label.textColor = LoginPalette.secondaryLabel
    label.isAccessibilityElement = false
    field.accessibilityLabel = text
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }
}

@MainActor
final class LoginTextField: UITextField {
  init() {
    super.init(frame: .zero)
    font = LoginType.field
    adjustsFontForContentSizeCategory = true
    textColor = LoginPalette.label
    tintColor = LoginPalette.label
    layer.cornerRadius = LodyRadius.lg
    layer.cornerCurve = .continuous
    layer.borderWidth = LodyStroke.default
    autocapitalizationType = .none
    autocorrectionType = .no
    spellCheckingType = .no
    clearButtonMode = .never
    heightAnchor.constraint(greaterThanOrEqualToConstant: LodySize.controlLg).isActive = true
    lodyObserveTraitChanges([.userInterfaceStyle]) { (view: LoginTextField, _: UITraitCollection) in view.paintEdge() }
    paintEdge()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var placeholder: String? {
    didSet {
      attributedPlaceholder = placeholder.map {
        NSAttributedString(string: $0, attributes: [.foregroundColor: LoginPalette.tertiaryLabel])
      }
    }
  }

  override func becomeFirstResponder() -> Bool {
    let became = super.becomeFirstResponder()
    paintEdge()
    return became
  }

  override func resignFirstResponder() -> Bool {
    let resigned = super.resignFirstResponder()
    paintEdge()
    return resigned
  }

  private func paintEdge() {
    let color = isFirstResponder ? LoginPalette.label : LoginPalette.separator
    layer.borderColor = color.resolvedColor(with: traitCollection).cgColor
  }

  override func textRect(forBounds bounds: CGRect) -> CGRect { inset(bounds) }
  override func editingRect(forBounds bounds: CGRect) -> CGRect { inset(bounds) }
  override func placeholderRect(forBounds bounds: CGRect) -> CGRect { inset(bounds) }

  override func rightViewRect(forBounds bounds: CGRect) -> CGRect {
    CGRect(x: bounds.width - 44, y: 0, width: 44, height: bounds.height)
  }

  private func inset(_ bounds: CGRect) -> CGRect {
    bounds.inset(by: UIEdgeInsets(top: 0, left: 16, bottom: 0, right: rightView == nil ? 16 : 44))
  }
}

/// An inline text action, as web's underlined text buttons: at least 44 pt tall.
@MainActor
func loginTextButton(_ text: String, strong: Bool, action: @escaping @MainActor () -> Void) -> UIButton {
  var configuration = UIButton.Configuration.plain()
  configuration.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4)
  configuration.attributedTitle = AttributedString(text, attributes: AttributeContainer([
    .font: strong ? LoginType.smallStrong : LoginType.small,
  ]))
  configuration.baseForegroundColor = strong ? LoginPalette.label : LoginPalette.secondaryLabel
  let button = UIButton(configuration: configuration)
  button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
  button.addAction(UIAction { _ in action() }, for: .touchUpInside)
  return button
}
