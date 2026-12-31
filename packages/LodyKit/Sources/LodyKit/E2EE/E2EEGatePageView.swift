import LodyCore
import SwiftUI
import UIKit

/// The page of a device that cannot open the workspace. A locked device gets the steps to be let in;
/// every other state gets an icon, a title and one explanation. The actions stay at the bottom and
/// the icon at one height, so a change of state moves neither.
@MainActor
final class E2EEGatePageView: UIView {
  private let content = UIStackView()
  private let primary = UIButton(type: .system)
  private let typeCode = UIButton(type: .system)
  private let secondary = UIButton(type: .system)
  private var stepsTop: NSLayoutConstraint!
  private var noticeTop: NSLayoutConstraint!
  private var shown: [String] = []
  private var primaryAction: (@MainActor () -> Void)?
  private var secondaryAction: (@MainActor () -> Void)?

  var onTypeCode: (() -> Void)?

  override init(frame: CGRect) {
    super.init(frame: frame)
    let scroll = UIScrollView()
    content.axis = .vertical
    let others = UIStackView(arrangedSubviews: [typeCode, secondary])
    others.distribution = .fillProportionally
    others.spacing = 8
    let actions = UIStackView(arrangedSubviews: [primary, others])
    actions.axis = .vertical
    actions.spacing = 4
    addSubview(scroll)
    scroll.addSubview(content)
    addSubview(actions)
    for view in [scroll, content, actions] { view.translatesAutoresizingMaskIntoConstraints = false }

    typeCode.configuration = Self.quiet(E2EEGuide.text("e2ee.open.typeCode"))
    typeCode.accessibilityIdentifier = "e2ee-gate-type-code-button"
    primary.addAction(UIAction { [weak self] _ in self?.primaryAction?() }, for: .primaryActionTriggered)
    typeCode.addAction(UIAction { [weak self] _ in self?.onTypeCode?() }, for: .primaryActionTriggered)
    secondary.addAction(UIAction { [weak self] _ in self?.secondaryAction?() }, for: .primaryActionTriggered)

    // Notices start a fixed share of the page down, whatever their length.
    let lead = UILayoutGuide()
    scroll.addLayoutGuide(lead)
    stepsTop = content.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 24)
    noticeTop = content.topAnchor.constraint(equalTo: lead.bottomAnchor)

    let safe = safeAreaLayoutGuide
    let width = actions.widthAnchor.constraint(equalTo: safe.widthAnchor, constant: -40)
    width.priority = .defaultHigh
    NSLayoutConstraint.activate([
      scroll.topAnchor.constraint(equalTo: safe.topAnchor),
      scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
      scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
      scroll.bottomAnchor.constraint(equalTo: actions.topAnchor, constant: -12),
      lead.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
      lead.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
      lead.widthAnchor.constraint(equalToConstant: 0),
      lead.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor, multiplier: 0.18),
      stepsTop,
      content.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -12),
      scroll.contentLayoutGuide.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
      content.centerXAnchor.constraint(equalTo: scroll.contentLayoutGuide.centerXAnchor),
      content.widthAnchor.constraint(equalTo: actions.widthAnchor),
      actions.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
      actions.widthAnchor.constraint(lessThanOrEqualToConstant: 420),
      width,
      actions.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -12),
      primary.heightAnchor.constraint(greaterThanOrEqualToConstant: 50),
      typeCode.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
      secondary.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// `configuration` supplies the body and both actions.
  func showSteps(title: String, steps: [E2EEGuide.Step], configuration: LodyEmptyConfiguration) {
    setActions(
      configuration, symbol: "qrcode.viewfinder", primaryId: "e2ee-gate-scan-button",
      secondaryId: "e2ee-gate-recovery-button"
    )
    typeCode.isHidden = false
    let body = configuration.secondaryText ?? ""
    guard replaceContent([title, body] + steps.flatMap { [$0.title, $0.detail ?? ""] }) else { return }
    noticeTop.isActive = false
    stepsTop.isActive = true
    content.spacing = 16
    let heading = Self.label(title, .title2, .label, bold: true)
    heading.accessibilityTraits = .header
    let explanation = Self.label(body, .body, .secondaryLabel)
    content.addArrangedSubview(heading)
    content.addArrangedSubview(explanation)
    content.setCustomSpacing(8, after: heading)
    content.setCustomSpacing(28, after: explanation)
    for (index, step) in steps.enumerated() { content.addArrangedSubview(Self.row(index + 1, step)) }
  }

  func showNotice(
    _ configuration: LodyEmptyConfiguration, secondaryId: String, safetyCode: (caption: String, code: String)? = nil
  ) {
    setActions(configuration, symbol: nil, primaryId: "e2ee-gate-primary-button", secondaryId: secondaryId)
    typeCode.isHidden = true
    let title = configuration.text ?? "", body = configuration.secondaryText ?? ""
    guard replaceContent([title, body, safetyCode?.caption ?? "", safetyCode?.code ?? ""]) else { return }
    stepsTop.isActive = false
    noticeTop.isActive = true
    content.spacing = 8
    let icon = UIImageView(image: configuration.image)
    icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 44)
    icon.tintColor = .secondaryLabel
    icon.contentMode = .center
    icon.heightAnchor.constraint(equalToConstant: 64).isActive = true
    let heading = Self.label(title, .title2, .label, bold: true)
    heading.accessibilityTraits = .header
    let explanation = Self.label(body, .body, .secondaryLabel)
    for view in [icon, heading, explanation] { content.addArrangedSubview(view) }
    content.setCustomSpacing(12, after: icon)
    for label in [heading, explanation] { label.textAlignment = .center }
    guard let safetyCode else { return }
    let caption = Self.label(safetyCode.caption, .subheadline, .secondaryLabel)
    caption.textAlignment = .center
    let box = UIHostingConfiguration {
      E2EESafetyCodeView(code: safetyCode.code).accessibilityIdentifier("e2ee-gate-safety-code")
    }.margins(.all, 0).makeContentView()
    box.backgroundColor = .clear
    content.setCustomSpacing(28, after: explanation)
    content.setCustomSpacing(12, after: caption)
    content.addArrangedSubview(caption)
    content.addArrangedSubview(box)
  }

  /// Brings new content in once the gate has faded out what was there. The buttons stay.
  func enterContent() {
    content.alpha = 0
    if !UIAccessibility.isReduceMotionEnabled { content.transform = CGAffineTransform(translationX: 0, y: 8) }
    UIView.animate(withDuration: 0.22, delay: 0.07, options: [.curveEaseOut, .allowUserInteraction]) {
      self.content.alpha = 1
      self.content.transform = .identity
    }
  }

  /// False when the page already shows this, so a refresh only touches the buttons.
  private func replaceContent(_ next: [String]) -> Bool {
    guard next != shown else { return false }
    shown = next
    content.arrangedSubviews.forEach { $0.removeFromSuperview() }
    return true
  }

  private func setActions(
    _ configuration: LodyEmptyConfiguration, symbol: String?, primaryId: String, secondaryId: String
  ) {
    let font = UIFont.preferredFont(forTextStyle: .headline)
    var filled = UIButton.Configuration.lodyProminent(font: font)
    filled.title = configuration.button.title
    filled.image = symbol.flatMap { UIImage(systemName: $0) }
    filled.showsActivityIndicator = configuration.button.showsActivityIndicator
    filled.imagePadding = 8
    filled.background.cornerRadius = 12
    if !configuration.buttonEnabled {
      filled.background.backgroundColor = .tertiarySystemFill
      filled.activityIndicatorColorTransformer = UIConfigurationColorTransformer { _ in .secondaryLabel }
      filled.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
        var attributes = attributes
        attributes.uiKit.font = font
        attributes.uiKit.foregroundColor = .secondaryLabel
        return attributes
      }
    }
    set(filled, on: primary)
    primary.isEnabled = configuration.buttonEnabled
    primary.accessibilityIdentifier = primaryId
    primaryAction = configuration.buttonAction

    // Without a second action its row stays, so the main button keeps its place.
    let title = configuration.secondaryButton.title ?? ""
    var plain = Self.quiet(title.isEmpty ? " " : title)
    plain.showsActivityIndicator = configuration.secondaryButton.showsActivityIndicator
    plain.imagePadding = 8
    set(plain, on: secondary)
    secondary.alpha = title.isEmpty ? 0 : 1
    secondary.isEnabled = !title.isEmpty && configuration.secondaryButtonEnabled
    secondary.accessibilityElementsHidden = title.isEmpty
    secondary.accessibilityIdentifier = secondaryId
    secondaryAction = configuration.secondaryButtonAction
  }

  /// Fades a button into and out of its busy state; the stack keeps its size.
  private func set(_ configuration: UIButton.Configuration, on button: UIButton) {
    let wasBusy = button.configuration?.showsActivityIndicator ?? false
    guard wasBusy != configuration.showsActivityIndicator, button.window != nil else {
      button.configuration = configuration
      return
    }
    UIView.transition(with: button, duration: 0.3, options: [.transitionCrossDissolve, .allowUserInteraction]) {
      button.configuration = configuration
    }
  }

  private static func quiet(_ title: String) -> UIButton.Configuration {
    var plain = UIButton.Configuration.plain()
    plain.title = title
    plain.titleAlignment = .center
    plain.baseForegroundColor = .secondaryLabel
    return plain
  }

  private static func row(_ number: Int, _ step: E2EEGuide.Step) -> UIView {
    let badge = label("\(number)", .footnote, .secondaryLabel, bold: true)
    badge.adjustsFontForContentSizeCategory = false
    badge.font = .systemFont(ofSize: 13, weight: .semibold)
    badge.textAlignment = .center
    badge.backgroundColor = .tertiarySystemFill
    badge.layer.cornerRadius = 12
    badge.layer.masksToBounds = true
    badge.isAccessibilityElement = false
    let title = label(step.title, .headline, .label)
    title.accessibilityLabel = "\(number). \(step.title)"
    let texts = UIStackView(arrangedSubviews: [title])
    texts.axis = .vertical
    texts.spacing = 2
    if let detail = step.detail { texts.addArrangedSubview(label(detail, .subheadline, .secondaryLabel)) }
    let row = UIView()
    for view in [badge, texts] {
      view.translatesAutoresizingMaskIntoConstraints = false
      row.addSubview(view)
    }
    NSLayoutConstraint.activate([
      badge.widthAnchor.constraint(equalToConstant: 24),
      badge.heightAnchor.constraint(equalToConstant: 24),
      badge.leadingAnchor.constraint(equalTo: row.leadingAnchor),
      badge.topAnchor.constraint(greaterThanOrEqualTo: row.topAnchor),
      badge.centerYAnchor.constraint(equalTo: title.topAnchor, constant: title.font.lineHeight / 2),
      badge.bottomAnchor.constraint(lessThanOrEqualTo: row.bottomAnchor),
      texts.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 10),
      texts.trailingAnchor.constraint(equalTo: row.trailingAnchor),
      texts.topAnchor.constraint(greaterThanOrEqualTo: row.topAnchor),
      texts.bottomAnchor.constraint(equalTo: row.bottomAnchor),
    ])
    let top = texts.topAnchor.constraint(equalTo: row.topAnchor)
    top.priority = .defaultHigh
    top.isActive = true
    return row
  }

  private static func label(_ text: String, _ style: UIFont.TextStyle, _ color: UIColor, bold: Bool = false) -> UILabel {
    let label = UILabel()
    let font = UIFont.preferredFont(forTextStyle: style)
    label.text = text
    label.font = bold ? font.fontDescriptor.withSymbolicTraits(.traitBold).map { UIFont(descriptor: $0, size: 0) } ?? font : font
    label.textColor = color
    label.numberOfLines = 0
    label.adjustsFontForContentSizeCategory = true
    return label
  }
}
