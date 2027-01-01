import LodyCore
import SwiftUI
import UIKit

/// The page of a device that cannot open the workspace. A locked device gets the steps to be let in;
/// every other state gets an icon, a title and one explanation. The actions stay at the bottom and
/// the icon at one height, so a change of state moves neither.
@MainActor
final class E2EEGatePageView: UIView {
  private let scroll = UIScrollView()
  private let content = UIStackView()
  private let actions = UIStackView()
  private let others = UIStackView()
  /// Ink glass under the main button on iOS 26. It stays put while the title above it fades.
  private let glass = UIVisualEffectView()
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
    content.axis = .vertical
    for view in [typeCode, secondary] { others.addArrangedSubview(view) }
    others.spacing = 8
    arrangeOthers()
    glass.contentView.addSubview(primary)
    if #available(iOS 26.0, *) { glass.lodySetCorners(.capsule()) }
    for view in [glass, others] { actions.addArrangedSubview(view) }
    actions.axis = .vertical
    actions.spacing = 4
    actions.isLayoutMarginsRelativeArrangement = true
    actions.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 12, leading: 0, bottom: 0, trailing: 0)
    addSubview(scroll)
    scroll.addSubview(content)
    addSubview(actions)
    for view in [scroll, content, actions, primary] { view.translatesAutoresizingMaskIntoConstraints = false }
    LodyScrollEdges.plainControls(scroll)
    LodyScrollEdges.shape(actions, around: scroll, edge: .bottom)

    typeCode.configuration = Self.quiet(E2EEGuide.text("e2ee.open.typeCode"))
    typeCode.accessibilityIdentifier = "e2ee-gate-type-code-button"
    primary.addAction(UIAction { [weak self] _ in self?.primaryAction?() }, for: .primaryActionTriggered)
    typeCode.addAction(UIAction { [weak self] _ in self?.onTypeCode?() }, for: .primaryActionTriggered)
    secondary.addAction(UIAction { [weak self] _ in self?.secondaryAction?() }, for: .primaryActionTriggered)

    // Notices start a fixed share of the page down, whatever their length.
    let lead = UILayoutGuide()
    scroll.addLayoutGuide(lead)
    // What the actions leave free. The page itself scrolls on beneath them.
    let free = UILayoutGuide()
    addLayoutGuide(free)
    stepsTop = content.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 24)
    noticeTop = content.topAnchor.constraint(equalTo: lead.bottomAnchor)

    let safe = safeAreaLayoutGuide
    let width = actions.widthAnchor.constraint(equalTo: safe.widthAnchor, constant: -40)
    // Above the buttons' own widths, which would otherwise set the width of the whole page.
    width.priority = .required - 1
    NSLayoutConstraint.activate([
      scroll.topAnchor.constraint(equalTo: safe.topAnchor),
      scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
      scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
      scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
      free.topAnchor.constraint(equalTo: safe.topAnchor),
      free.bottomAnchor.constraint(equalTo: actions.topAnchor),
      lead.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
      lead.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
      lead.widthAnchor.constraint(equalToConstant: 0),
      lead.heightAnchor.constraint(equalTo: free.heightAnchor, multiplier: 0.18),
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
      primary.topAnchor.constraint(equalTo: glass.topAnchor),
      primary.bottomAnchor.constraint(equalTo: glass.bottomAnchor),
      primary.leadingAnchor.constraint(equalTo: glass.leadingAnchor),
      primary.trailingAnchor.constraint(equalTo: glass.trailingAnchor),
      typeCode.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
      secondary.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func traitCollectionDidChange(_ previous: UITraitCollection?) {
    super.traitCollectionDidChange(previous)
    if previous?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory { arrangeOthers() }
  }

  /// Side by side, or one above the other when large text would break their words.
  private func arrangeOthers() {
    let large = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
    others.axis = large ? .vertical : .horizontal
    others.distribution = large ? .fill : .fillProportionally
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    // The safe area is already part of the scroll view's own inset.
    let covered = bounds.maxY - safeAreaInsets.bottom - actions.frame.minY
    if scroll.contentInset.bottom != covered {
      scroll.contentInset.bottom = covered
      scroll.verticalScrollIndicatorInsets.bottom = covered
    }
    // The edge draws a line, which a page that never passes under the actions does not need.
    scroll.layoutIfNeeded()
    LodyScrollEdges.setEdgesHidden(scroll, bottom: scroll.contentSize.height <= actions.frame.minY - scroll.frame.minY)
  }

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
    setNeedsLayout()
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
    if #available(iOS 26.0, *) {
      filled.background.backgroundColor = .clear
      showGlass(enabled: configuration.buttonEnabled)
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

  private func showGlass(enabled: Bool) {
    guard glass.effect == nil || enabled != primary.isEnabled else { return }
    let effect = LodyGlass.effect(interactive: enabled, tint: enabled ? LodyAccent.color : nil)
    UIView.animate(withDuration: glass.effect == nil ? 0 : 0.3) { self.glass.effect = effect }
  }

  /// Fades a button into and out of its busy state; the stack keeps its size.
  private func set(_ configuration: UIButton.Configuration, on button: UIButton) {
    let wasBusy = button.configuration?.showsActivityIndicator ?? false
    guard wasBusy != configuration.showsActivityIndicator, button.window != nil else {
      button.configuration = configuration
      return
    }
    let fade = CATransition()
    fade.duration = 0.3
    button.layer.add(fade, forKey: "busy")
    // Cleared first, because a reused title label adds its own transition, which shows the old title
    // in a corner of the button.
    UIView.performWithoutAnimation {
      button.configuration = nil
      button.layoutIfNeeded()
      button.configuration = configuration
      button.layoutIfNeeded()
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
