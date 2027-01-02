import LodyDesignSystem
import UIKit

// First-run guide on Chats for an encrypted workspace with no computers and no
// conversations, and the shared Add Machine page.
@MainActor
final class HomeOnboardingView: UIView {
  let scrollView = UIScrollView()
  /// Presents the share sheet; the owner supplies its view controller.
  var share: (([Any], UIView) -> Void)?
  var pairingDismissed: (() -> Void)?
  let pairing: HomeMachinePairing
  private let stack = UIStackView()
  private let commandPill = UIButton(type: .system)
  private lazy var commandShare = Self.iconButton(.share, label: Self.text("home.onboarding.shareCommand"))
  private lazy var commandRow = UIStackView(arrangedSubviews: [commandPill, commandShare])
  private let pairingStatus = HomeOnboardingView.label("", style: .subhead, color: LodyUIColor.textPrimary)
  private let expiry = HomeOnboardingView.label("", style: .footnote, color: LodyUIColor.textSecondary)
  private let signInHint = HomeOnboardingView.label(
    HomeOnboardingView.text("home.onboarding.commandSignIn"), style: .footnote, color: LodyUIColor.textSecondary
  )
  private let platform = UISegmentedControl(items: ["macOS / Linux", "Windows"])
  private let approve = UIButton(type: .system)
  private let generate = UIButton(type: .system)
  private let dismiss = UIButton(type: .system)
  private let linkCopy = UIButton(type: .system)
  private var cards: [UIView] = []
  private var copied: Kind?
  private var reset: DispatchWorkItem?

  private enum Kind { case command, link }

  private var downloadURL: String { Self.text("home.onboarding.downloadUrl") }

  init(frame: CGRect, pairing: HomeMachinePairing) {
    self.pairing = pairing
    super.init(frame: frame)
    backgroundColor = LodyUIColor.bgBase
    scrollView.alwaysBounceVertical = true
    addSubview(scrollView)
    stack.axis = .vertical
    stack.spacing = LodySpacing.lg
    stack.translatesAutoresizingMaskIntoConstraints = false
    scrollView.addSubview(stack)
    let content = scrollView.contentLayoutGuide, viewport = scrollView.frameLayoutGuide
    let width = stack.widthAnchor.constraint(equalTo: viewport.widthAnchor, constant: -LodyLayout.listEdgeX * 2)
    width.priority = .defaultHigh
    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: content.topAnchor, constant: LodySpacing.xxxl),
      stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -LodySpacing.xxl),
      content.widthAnchor.constraint(equalTo: viewport.widthAnchor),
      stack.centerXAnchor.constraint(equalTo: content.centerXAnchor),
      stack.widthAnchor.constraint(lessThanOrEqualToConstant: 420),
      stack.widthAnchor.constraint(lessThanOrEqualTo: viewport.widthAnchor, constant: -LodyLayout.listEdgeX * 2),
      width,
    ])
    stack.addArrangedSubview(header())
    stack.addArrangedSubview(desktopCard())
    stack.addArrangedSubview(commandCard())
    stack.addArrangedSubview(nextSteps())
    pairing.changed = { [weak self] in self?.render() }
    pairing.ticked = { [weak self] in self?.renderExpiry() }
    render()
    // Layer borders hold resolved colours; refresh them when the appearance changes.
    lodyObserveTraitChanges([.userInterfaceStyle, .displayScale]) { (view: HomeOnboardingView, _: UITraitCollection) in view.updateBorders() }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit { reset?.cancel() }

  override func layoutSubviews() {
    super.layoutSubviews()
    scrollView.frame = bounds
  }

  // MARK: Sections

  private func header() -> UIView {
    let badge = UIView()
    badge.backgroundColor = LodyUIColor.fillTertiary
    badge.layer.cornerRadius = LodyRadius.lg
    badge.layer.cornerCurve = .continuous
    let icon = Self.icon(.monitorSmartphone, size: LodyIconSize.lg, tint: LodyUIColor.iconSecondary)
    icon.translatesAutoresizingMaskIntoConstraints = false
    badge.addSubview(icon)
    badge.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      badge.widthAnchor.constraint(equalToConstant: LodySize.controlLg),
      badge.heightAnchor.constraint(equalToConstant: LodySize.controlLg),
      icon.centerXAnchor.constraint(equalTo: badge.centerXAnchor),
      icon.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
    ])
    let title = Self.label(Self.text("home.onboarding.title"), style: .headline, color: LodyUIColor.textPrimary)
    title.accessibilityTraits = .header
    let description = Self.label(Self.text("home.onboarding.description"), style: .bodySmall, color: LodyUIColor.textSecondary)
    for label in [title, description] { label.textAlignment = .center }
    let column = UIStackView(arrangedSubviews: [badge, title, description])
    column.axis = .vertical
    column.alignment = .center
    column.spacing = LodySpacing.sm
    column.setCustomSpacing(LodySpacing.md, after: badge)
    for label in [title, description] { label.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true }
    return column
  }

  private func commandCard() -> UIView {
    commandPill.accessibilityLabel = Self.text("home.onboarding.copyCommand")
    commandPill.accessibilityIdentifier = "home-copy-install-command"
    commandPill.contentHorizontalAlignment = .fill
    commandPill.setContentHuggingPriority(.defaultLow, for: .horizontal)
    Self.setMinimumHeight(commandPill)
    commandPill.addAction(UIAction { [weak self] _ in
      guard let self, let command = self.pairing.command else { return }
      self.copy(command, kind: .command, expiresAt: self.pairing.deadline)
    }, for: .primaryActionTriggered)
    commandShare.addAction(UIAction { [weak self] _ in
      guard let self, let command = self.pairing.command else { return }
      self.share?([command], self.commandShare)
    }, for: .primaryActionTriggered)
    commandRow.spacing = LodySpacing.sm
    pairingStatus.accessibilityIdentifier = "home-machine-pairing-status"
    expiry.accessibilityIdentifier = "home-machine-pairing-expiry"
    signInHint.accessibilityIdentifier = "home-machine-pairing-sign-in"
    for (button, id) in [(generate, "home-machine-pairing-generate"), (dismiss, "home-machine-pairing-dismiss")] {
      button.accessibilityIdentifier = id
      button.contentHorizontalAlignment = .leading
      Self.setMinimumHeight(button)
    }
    generate.addAction(UIAction { [weak self] _ in
      self?.copied = nil
      self?.pairing.generate()
    }, for: .primaryActionTriggered)
    dismiss.addAction(UIAction { [weak self] _ in
      self?.copied = nil
      self?.pairing.dismiss()
      self?.pairingDismissed?()
    }, for: .primaryActionTriggered)
    platform.selectedSegmentIndex = pairing.platform == .shell ? 0 : 1
    platform.accessibilityIdentifier = "home-install-platform"
    Self.setMinimumHeight(platform)
    platform.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      self.copied = nil
      self.pairing.platform = self.platform.selectedSegmentIndex == 0 ? .shell : .windows
    }, for: .valueChanged)
    approve.accessibilityIdentifier = "home-machine-pairing-approve"
    var approveConfiguration = UIButton.Configuration.lodyProminent(font: LodyTextStyle.bodyEmphasis.uiFont)
    approveConfiguration.cornerStyle = .capsule
    approve.configuration = approveConfiguration
    Self.setMinimumHeight(approve)
    approve.addAction(UIAction { [weak self] _ in self?.pairing.approve() }, for: .primaryActionTriggered)
    let content = UIStackView(arrangedSubviews: [platform, commandRow, pairingStatus, approve, expiry, signInHint, generate, dismiss])
    content.axis = .vertical
    content.spacing = LodySpacing.xs
    content.setCustomSpacing(LodySpacing.md, after: pairingStatus)
    content.setCustomSpacing(LodySpacing.sm, after: approve)
    return card(
      icon: .terminal,
      heading: pairing.encrypted ? "home.onboarding.commandEncryptedHeading" : "home.onboarding.commandHeading",
      control: content,
      hints: pairing.encrypted
        ? ["home.onboarding.commandEncryptedStep.run", "home.onboarding.commandEncryptedStep.allow"]
        : ["home.onboarding.commandHint"]
    )
  }

  private func desktopCard() -> UIView {
    let link = UIButton(type: .system)
    link.setTitle(downloadURL, for: .normal)
    link.titleLabel?.font = LodyTextStyle.subhead.uiFont
    link.contentHorizontalAlignment = .leading
    link.accessibilityIdentifier = "home-open-download"
    link.accessibilityTraits.insert(.link)
    link.addAction(UIAction { [weak self] _ in
      guard let self, let url = URL(string: self.downloadURL) else { return }
      UIApplication.shared.open(url)
    }, for: .primaryActionTriggered)
    let send = Self.iconButton(.share, label: Self.text("home.onboarding.shareDownload"))
    linkCopy.accessibilityIdentifier = "home-copy-download"
    send.addAction(UIAction { [weak self, weak send] _ in
      guard let self, let send, let url = URL(string: self.downloadURL) else { return }
      self.share?([url], send)
    }, for: .primaryActionTriggered)
    linkCopy.accessibilityLabel = Self.text("home.onboarding.copyDownload")
    linkCopy.widthAnchor.constraint(equalToConstant: LodySize.touchTarget).isActive = true
    linkCopy.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      self.copy(self.downloadURL, kind: .link)
    }, for: .primaryActionTriggered)
    let row = UIStackView(arrangedSubviews: [link, linkCopy, send])
    row.spacing = LodySpacing.sm
    row.alignment = .fill
    send.heightAnchor.constraint(greaterThanOrEqualToConstant: LodySize.touchTarget).isActive = true
    return card(
      icon: .desktop,
      heading: "home.onboarding.desktopHeading",
      control: row,
      hints: pairing.encrypted
        ? [
          "home.onboarding.desktopEncryptedStep.install", "home.onboarding.desktopEncryptedStep.add",
          "home.onboarding.desktopEncryptedStep.scan",
        ]
        : ["home.onboarding.desktopHint"]
    )
  }

  private func nextSteps() -> UIView {
    let heading = Self.label(Self.text("home.onboarding.nextStepsHeading"), style: .label, color: LodyUIColor.textTertiary)
    heading.accessibilityTraits = .header
    let column = UIStackView(arrangedSubviews: [heading])
    column.axis = .vertical
    column.spacing = LodySpacing.sm
    column.isLayoutMarginsRelativeArrangement = true
    column.directionalLayoutMargins = NSDirectionalEdgeInsets(top: LodySpacing.xs, leading: LodySpacing.xs, bottom: 0, trailing: LodySpacing.xs)
    for (index, key) in ["home.onboarding.nextStep.machine", "home.onboarding.nextStep.agent", "home.onboarding.nextStep.chat"].enumerated() {
      column.addArrangedSubview(Self.numberedRow(index + 1, Self.text(key)))
    }
    return column
  }

  private static func numberedRow(_ number: Int, _ text: String) -> UIView {
    let badgeLabel = Self.label("\(number)", style: .micro, color: LodyUIColor.textSecondary)
    badgeLabel.textAlignment = .center
    badgeLabel.backgroundColor = LodyUIColor.fillTertiary
    badgeLabel.layer.cornerRadius = LodySize.badge / 2
    badgeLabel.layer.masksToBounds = true
    badgeLabel.isAccessibilityElement = false
    badgeLabel.translatesAutoresizingMaskIntoConstraints = false
    let badge = UIView()
    badge.addSubview(badgeLabel)
    NSLayoutConstraint.activate([
      badgeLabel.widthAnchor.constraint(equalToConstant: LodySize.badge),
      badgeLabel.heightAnchor.constraint(equalToConstant: LodySize.badge),
      badgeLabel.topAnchor.constraint(equalTo: badge.topAnchor, constant: 1),
      badgeLabel.leadingAnchor.constraint(equalTo: badge.leadingAnchor),
      badgeLabel.trailingAnchor.constraint(equalTo: badge.trailingAnchor),
      badgeLabel.bottomAnchor.constraint(lessThanOrEqualTo: badge.bottomAnchor),
    ])
    let label = Self.label(text, style: .footnote, color: LodyUIColor.textSecondary)
    label.accessibilityLabel = "\(number). \(text)"
    let row = UIStackView(arrangedSubviews: [badge, label])
    row.spacing = LodySpacing.sm + 2
    row.alignment = .top
    return row
  }

  /// One hint is a caption; several are the steps to follow, in order.
  private func card(icon: LodyIcon, heading: String, control: UIView, hints: [String]) -> UIView {
    let title = UIStackView(arrangedSubviews: [
      Self.icon(icon, size: LodyIconSize.xs, tint: LodyUIColor.iconSecondary),
      Self.label(Self.text(heading), style: .subhead, color: LodyUIColor.textPrimary),
    ])
    title.spacing = LodySpacing.sm
    title.alignment = .center
    (title.arrangedSubviews.last as? UILabel)?.accessibilityTraits = .header
    let steps = UIStackView(arrangedSubviews: hints.enumerated().map { index, key -> UIView in
      hints.count == 1
        ? Self.label(Self.text(key), style: .footnote, color: LodyUIColor.textSecondary)
        : Self.numberedRow(index + 1, Self.text(key))
    })
    steps.axis = .vertical
    steps.spacing = LodySpacing.sm
    let column = UIStackView(arrangedSubviews: [title, control, steps])
    column.axis = .vertical
    column.spacing = LodySpacing.md
    column.isLayoutMarginsRelativeArrangement = true
    column.directionalLayoutMargins = NSDirectionalEdgeInsets(top: LodySpacing.lg, leading: LodySpacing.lg, bottom: LodySpacing.lg, trailing: LodySpacing.lg)
    column.backgroundColor = LodyUIColor.bgRaised
    column.layer.cornerRadius = LodyRadius.xl
    column.layer.cornerCurve = .continuous
    cards.append(column)
    updateBorders()
    return column
  }

  private func updateBorders() {
    let color = LodyUIColor.borderSubtle.resolvedColor(with: traitCollection).cgColor
    for card in cards {
      card.layer.borderWidth = 1 / max(1, traitCollection.displayScale)
      card.layer.borderColor = color
    }
  }

  // MARK: Copy feedback

  private func copy(_ text: String, kind: Kind, expiresAt: Date? = nil) {
    if let expiresAt {
      UIPasteboard.general.setItems([["public.utf8-plain-text": text]], options: [.expirationDate: expiresAt])
    } else {
      UIPasteboard.general.string = text
    }
    UIAccessibility.post(notification: .announcement, argument: Self.text("home.onboarding.copied"))
    copied = kind
    render()
    reset?.cancel()
    let next = DispatchWorkItem { [weak self] in
      self?.copied = nil
      self?.render()
    }
    reset = next
    DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: next)
  }

  private func render() {
    renderPairingState()
    let command = pairing.command
    commandRow.isHidden = command == nil
    platform.isHidden = command == nil
    commandPill.accessibilityValue = command
    linkCopy.configuration = Self.iconConfiguration(copied == .link ? .check : .copy)
    guard let command else {
      commandPill.configuration = nil
      return
    }
    var pill = UIButton.Configuration.plain()
    pill.background.backgroundColor = LodyUIColor.bgSunken
    pill.background.cornerRadius = LodyRadius.lg
    pill.baseForegroundColor = LodyUIColor.textPrimary
    pill.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: LodySpacing.md, bottom: 10, trailing: LodySpacing.md)
    pill.titleAlignment = .leading
    pill.titleLineBreakMode = .byCharWrapping
    let display = pairing.encrypted ? String(command.prefix(70)) + "…" : command
    pill.attributedTitle = AttributedString(display, attributes: AttributeContainer([.font: LodyTextStyle.codeSmall.uiFont]))
    pill.image = Self.image(copied == .command ? .check : .copy, size: LodyIconSize.sm)
    pill.imageColorTransformer = UIConfigurationColorTransformer { _ in LodyUIColor.iconSecondary }
    pill.imagePlacement = .trailing
    pill.imagePadding = LodySpacing.sm
    commandPill.configuration = pill
  }

  private func renderPairingState() {
    let statusKey: String?
    approve.isHidden = true
    switch pairing.state {
    case .closed, .manual: statusKey = nil
    case .failed: statusKey = "e2ee.machineOffer.statusUnusable"
    case .approval:
      statusKey = pairing.approvalRetryError ? "e2ee.machineOffer.statusRetry" : "e2ee.machineOffer.statusPending"
      approve.setTitle(Self.text(pairing.approvalRetryError ? "common.retry" : "e2ee.pairing.approveButton"), for: .normal)
      approve.isHidden = false
    case .approving: statusKey = "e2ee.machineOffer.statusApproving"
    case .creating: statusKey = "home.onboarding.pairing.creating"
    case .waiting: statusKey = "home.onboarding.pairing.waiting"
    case .signingIn: statusKey = "home.onboarding.pairing.claimed"
    case .connected: statusKey = "home.onboarding.pairing.connected"
    case .expired: statusKey = "home.onboarding.pairing.expired"
    }
    let status = statusKey.map(Self.text)
    if case .approval(let claim, _) = pairing.state {
      pairingStatus.attributedText = Self.claimText(claim, status: status)
    } else {
      pairingStatus.attributedText = status.map { Self.line($0, .subhead, LodyUIColor.textPrimary) }
    }
    pairingStatus.isHidden = statusKey == nil
    signInHint.isHidden = pairing.state != .manual
    renderExpiry()
    let canGenerate = [.closed, .manual, .expired, .connected, .failed].contains(pairing.state)
    generate.isHidden = !pairing.supportsPairing || !canGenerate
    generate.setTitle(Self.text(pairing.state == .closed ? "home.onboarding.pairing.open" : "home.onboarding.pairing.generate"), for: .normal)
    dismiss.isHidden = !pairing.supportsPairing || [.closed, .manual].contains(pairing.state)
    dismiss.setTitle(Self.text(canGenerate ? "home.onboarding.pairing.done" : "home.onboarding.pairing.cancel"), for: .normal)
  }

  /// What to recognize first, then the sentence that the Allow button answers.
  private static func claimText(_ claim: MachinePairingService.Request, status: String?) -> NSAttributedString {
    let details = [claim.machineLocation, claim.machineId].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    let lines: [(String?, LodyTextStyle, UIColor)] = [
      (claim.machineName, .subhead, LodyUIColor.textPrimary),
      (details, .footnote, LodyUIColor.textSecondary),
      (claim.confirmationSummary, .codeSmall, LodyUIColor.textPrimary),
      (status, .footnote, LodyUIColor.textSecondary),
    ]
    let text = NSMutableAttributedString()
    for case (let value?, let style, let color) in lines where !value.isEmpty {
      if text.length > 0 { text.append(NSAttributedString(string: "\n")) }
      text.append(line(value, style, color))
    }
    let paragraph = NSMutableParagraphStyle()
    paragraph.paragraphSpacing = LodySpacing.xs
    text.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: text.length))
    return text
  }

  private static func line(_ text: String, _ style: LodyTextStyle, _ color: UIColor) -> NSAttributedString {
    NSAttributedString(string: text, attributes: [.font: style.uiFont, .foregroundColor: color])
  }

  private func renderExpiry() {
    expiry.isHidden = pairing.deadline == nil
    if let deadline = pairing.deadline {
      let seconds = max(0, ceil(deadline.timeIntervalSinceNow))
      let remaining = Duration.seconds(seconds).formatted(.time(pattern: .minuteSecond(padMinuteToLength: 2)))
      expiry.text = String.localizedStringWithFormat(Self.text("home.onboarding.pairing.expiresIn"), remaining)
    }
  }

  // MARK: Helpers

  private static func text(_ key: String) -> String {
    String(localized: String.LocalizationValue(key), bundle: .lody)
  }

  private static func label(_ text: String, style: LodyTextStyle, color: UIColor) -> UILabel {
    let label = UILabel()
    label.text = text
    label.font = style.uiFont
    label.textColor = color
    label.numberOfLines = 0
    label.adjustsFontForContentSizeCategory = true
    return label
  }

  private static func image(_ icon: LodyIcon, size: CGFloat) -> UIImage? {
    guard let source = icon.uiImage else { return nil }
    let box = CGSize(width: size, height: size)
    return UIGraphicsImageRenderer(size: box).image { _ in source.draw(in: CGRect(origin: .zero, size: box)) }
      .withRenderingMode(.alwaysTemplate)
  }

  private static func icon(_ icon: LodyIcon, size: CGFloat, tint: UIColor) -> UIImageView {
    let view = UIImageView(image: image(icon, size: size))
    view.tintColor = tint
    view.contentMode = .center
    view.setContentHuggingPriority(.required, for: .horizontal)
    view.setContentCompressionResistancePriority(.required, for: .horizontal)
    return view
  }

  private static func iconConfiguration(_ icon: LodyIcon) -> UIButton.Configuration {
    var configuration = UIButton.Configuration.plain()
    configuration.image = image(icon, size: LodyIconSize.sm)
    configuration.baseForegroundColor = LodyUIColor.iconSecondary
    configuration.background.backgroundColor = LodyUIColor.bgSunken
    configuration.background.cornerRadius = LodyRadius.lg
    return configuration
  }

  private static func iconButton(_ icon: LodyIcon, label: String) -> UIButton {
    let button = UIButton(configuration: iconConfiguration(icon))
    button.accessibilityLabel = label
    button.widthAnchor.constraint(equalToConstant: LodySize.touchTarget).isActive = true
    setMinimumHeight(button)
    return button
  }

  private static func setMinimumHeight(_ view: UIView) {
    let height = view.heightAnchor.constraint(greaterThanOrEqualToConstant: LodySize.touchTarget)
    height.priority = .defaultHigh
    height.isActive = true
  }
}
