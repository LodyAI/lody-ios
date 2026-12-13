import UIKit

/// In-conversation automation status row rendered at the tail of the transcript:
/// - Compact one-line chip (mirrors Web `SessionAutomationNoteShell compact={isMobile}`)
/// - Stopped-session Nudge card with inline Resume + Turn off / Cancel buttons (mirrors Web `SessionAutomationNoteNudge`)
final class ChatAutomationCell: UICollectionViewCell {
  private let pill = UIButton(type: .system)
  private let iconView = UIImageView()
  private let titleLabel = UILabel()
  private let detailLabel = UILabel()
  private let timeLabel = UILabel()
  private let chevronView = UIImageView()

  private let nudgeCard = UIView()
  private let nudgeTap = UIButton(type: .system)
  private let nudgeIcon = UIImageView()
  private let nudgeTitle = UILabel()
  private let nudgeReason = UILabel()
  private let resumeButton = UIButton(type: .system)
  private let secondaryButton = UIButton(type: .system)

  private var pillConstraints: [NSLayoutConstraint] = []
  private var nudgeConstraints: [NSLayoutConstraint] = []
  private var activeMode: Bool? // true = nudge, false = pill

  private var note: ChatAutomationNoteItem?
  var onPress: (() -> Void)?
  var onResume: (() -> Void)?
  var onSecondaryAction: (() -> Void)?

  override init(frame: CGRect) {
    super.init(frame: frame)
    contentView.backgroundColor = .clear
    let margin = ChatReadingColumn.cellMargin

    // MARK: Compact chip
    pill.translatesAutoresizingMaskIntoConstraints = false
    pill.layer.cornerCurve = .continuous
    pill.layer.cornerRadius = 10
    pill.addAction(UIAction { [weak self] _ in self?.onPress?() }, for: .touchUpInside)
    contentView.addSubview(pill)

    let stack = UIStackView()
    stack.axis = .horizontal
    stack.alignment = .center
    stack.spacing = 6
    stack.isUserInteractionEnabled = false
    stack.translatesAutoresizingMaskIntoConstraints = false
    pill.addSubview(stack)

    iconView.contentMode = .scaleAspectFit
    iconView.setContentHuggingPriority(.required, for: .horizontal)
    iconView.setContentCompressionResistancePriority(.required, for: .horizontal)

    titleLabel.numberOfLines = 1
    titleLabel.lineBreakMode = .byTruncatingTail
    titleLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
    titleLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)

    detailLabel.numberOfLines = 1
    detailLabel.lineBreakMode = .byTruncatingTail
    detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    detailLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

    timeLabel.numberOfLines = 1
    timeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
    timeLabel.setContentHuggingPriority(.required, for: .horizontal)

    chevronView.image = UIImage(systemName: "chevron.right", withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold))
    chevronView.tintColor = .lodyTertiary
    chevronView.contentMode = .scaleAspectFit
    chevronView.setContentHuggingPriority(.required, for: .horizontal)
    chevronView.setContentCompressionResistancePriority(.required, for: .horizontal)

    for view in [iconView, titleLabel, detailLabel, timeLabel, chevronView] {
      stack.addArrangedSubview(view)
    }

    // MARK: Stopped-session nudge card
    nudgeCard.translatesAutoresizingMaskIntoConstraints = false
    nudgeCard.layer.cornerCurve = .continuous
    nudgeCard.layer.cornerRadius = 12
    nudgeCard.layer.borderWidth = 1
    nudgeCard.isHidden = true
    contentView.addSubview(nudgeCard)

    nudgeTap.translatesAutoresizingMaskIntoConstraints = false
    nudgeTap.addAction(UIAction { [weak self] _ in self?.onPress?() }, for: .touchUpInside)
    nudgeCard.addSubview(nudgeTap)

    nudgeIcon.contentMode = .scaleAspectFit
    nudgeIcon.translatesAutoresizingMaskIntoConstraints = false
    nudgeIcon.setContentHuggingPriority(.required, for: .horizontal)
    nudgeIcon.setContentCompressionResistancePriority(.required, for: .horizontal)

    nudgeTitle.numberOfLines = 2
    nudgeTitle.lineBreakMode = .byTruncatingTail

    nudgeReason.numberOfLines = 2
    nudgeReason.lineBreakMode = .byTruncatingTail

    let textStack = UIStackView(arrangedSubviews: [nudgeTitle, nudgeReason])
    textStack.axis = .vertical
    textStack.spacing = 2
    textStack.isUserInteractionEnabled = false

    let headerRow = UIStackView(arrangedSubviews: [nudgeIcon, textStack])
    headerRow.axis = .horizontal
    headerRow.alignment = .top
    headerRow.spacing = 8
    headerRow.isUserInteractionEnabled = false
    headerRow.translatesAutoresizingMaskIntoConstraints = false
    nudgeCard.addSubview(headerRow)

    resumeButton.addAction(UIAction { [weak self] _ in self?.onResume?() }, for: .touchUpInside)
    secondaryButton.addAction(UIAction { [weak self] _ in self?.onSecondaryAction?() }, for: .touchUpInside)

    let buttonRow = UIStackView(arrangedSubviews: [resumeButton, secondaryButton, UIView()])
    buttonRow.axis = .horizontal
    buttonRow.alignment = .center
    buttonRow.spacing = 8
    buttonRow.translatesAutoresizingMaskIntoConstraints = false
    nudgeCard.addSubview(buttonRow)

    pillConstraints = [
      pill.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: margin),
      pill.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -margin),
      pill.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 4),
      pill.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
      pill.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
      stack.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 12),
      stack.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -10),
      stack.topAnchor.constraint(equalTo: pill.topAnchor, constant: 8),
      stack.bottomAnchor.constraint(equalTo: pill.bottomAnchor, constant: -8),
      iconView.widthAnchor.constraint(equalToConstant: 15),
      iconView.heightAnchor.constraint(equalToConstant: 15),
    ]

    nudgeConstraints = [
      nudgeCard.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: margin),
      nudgeCard.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -margin),
      nudgeCard.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 4),
      nudgeCard.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
      nudgeTap.leadingAnchor.constraint(equalTo: nudgeCard.leadingAnchor),
      nudgeTap.trailingAnchor.constraint(equalTo: nudgeCard.trailingAnchor),
      nudgeTap.topAnchor.constraint(equalTo: nudgeCard.topAnchor),
      nudgeTap.bottomAnchor.constraint(equalTo: buttonRow.topAnchor),
      nudgeIcon.widthAnchor.constraint(equalToConstant: 16),
      nudgeIcon.heightAnchor.constraint(equalToConstant: 16),
      headerRow.leadingAnchor.constraint(equalTo: nudgeCard.leadingAnchor, constant: 12),
      headerRow.trailingAnchor.constraint(equalTo: nudgeCard.trailingAnchor, constant: -12),
      headerRow.topAnchor.constraint(equalTo: nudgeCard.topAnchor, constant: 10),
      buttonRow.leadingAnchor.constraint(equalTo: nudgeCard.leadingAnchor, constant: 36),
      buttonRow.trailingAnchor.constraint(equalTo: nudgeCard.trailingAnchor, constant: -12),
      buttonRow.topAnchor.constraint(equalTo: headerRow.bottomAnchor, constant: 8),
      buttonRow.bottomAnchor.constraint(equalTo: nudgeCard.bottomAnchor, constant: -10),
      resumeButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 36),
      secondaryButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 36),
    ]

    setLayoutMode(isNudge: false)

    lodyObserveTraitChanges([.preferredContentSizeCategory, .userInterfaceStyle]) { (cell: ChatAutomationCell, _) in
      if let note = cell.note { cell.configure(note) }
    }
  }

  required init?(coder: NSCoder) { fatalError() }

  override func prepareForReuse() {
    super.prepareForReuse()
    note = nil
    onPress = nil
    onResume = nil
    onSecondaryAction = nil
  }

  private func setLayoutMode(isNudge: Bool) {
    guard activeMode != isNudge else { return }
    activeMode = isNudge
    if isNudge {
      NSLayoutConstraint.deactivate(pillConstraints)
      NSLayoutConstraint.activate(nudgeConstraints)
      pill.isHidden = true
      nudgeCard.isHidden = false
    } else {
      NSLayoutConstraint.deactivate(nudgeConstraints)
      NSLayoutConstraint.activate(pillConstraints)
      pill.isHidden = false
      nudgeCard.isHidden = true
    }
  }

  func configure(_ note: ChatAutomationNoteItem) {
    self.note = note
    accessibilityIdentifier = "chat-automation-note-\(note.id)"
    let scale = UIFont.dynamicScale(compatibleWith: traitCollection)
    let fontSize = round(13 * scale)
    setLayoutMode(isNudge: note.isStoppedNudge)

    if note.isStoppedNudge {
      nudgeCard.backgroundColor = UIColor.lodyAttention.withAlphaComponent(0.11)
      nudgeCard.layer.borderColor = UIColor.lodyAttention.withAlphaComponent(0.28).resolvedColor(with: traitCollection).cgColor

      let symbolConfig = UIImage.SymbolConfiguration(pointSize: round(14 * scale), weight: .semibold)
      nudgeIcon.image = UIImage(systemName: "exclamationmark.triangle.fill", withConfiguration: symbolConfig)
      nudgeIcon.tintColor = .lodyAttention

      nudgeTitle.font = .systemFont(ofSize: fontSize, weight: .semibold)
      nudgeTitle.textColor = .lodyInk
      nudgeReason.font = .systemFont(ofSize: round(12 * scale), weight: .regular)
      nudgeReason.textColor = .lodySecondary

      nudgeTitle.text = note.detail
      nudgeReason.text = note.title

      // Use `lodyProminent` so the filled Resume button keeps readable contrast in Dark Mode.
      var resumeConfig = UIButton.Configuration.lodyProminent(font: .systemFont(ofSize: round(12 * scale), weight: .semibold))
      resumeConfig.cornerStyle = .capsule
      resumeConfig.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 14, bottom: 8, trailing: 14)
      resumeConfig.title = SessionAutomationPresentation.localized("session.automation.continuation.resume")
      resumeButton.configuration = resumeConfig
      resumeButton.isEnabled = !note.busy

      let secondaryKey: String
      switch note.kind {
      case .autoDelivery:
        secondaryKey = "session.automation.autoDelivery.turnOff"
      case .continuation:
        secondaryKey = "session.automation.continuation.cancel"
      }
      secondaryButton.isHidden = !note.canCancel
      var secondaryConfig = UIButton.Configuration.gray()
      secondaryConfig.cornerStyle = .capsule
      secondaryConfig.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12)
      secondaryConfig.title = SessionAutomationPresentation.localized(secondaryKey)
      secondaryConfig.baseForegroundColor = .lodyInk
      secondaryConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
        var out = incoming
        out.font = .systemFont(ofSize: round(12 * scale), weight: .medium)
        return out
      }
      secondaryButton.configuration = secondaryConfig
      secondaryButton.isEnabled = !note.busy

      nudgeTap.accessibilityLabel = [note.detail, note.title].filter { !$0.isEmpty }.joined(separator: ", ")
      accessibilityElements = note.canCancel ? [nudgeTap, resumeButton, secondaryButton] : [nudgeTap, resumeButton]
      return
    }

    titleLabel.font = .systemFont(ofSize: fontSize, weight: .semibold)
    detailLabel.font = .systemFont(ofSize: fontSize, weight: .regular)
    timeLabel.font = .monospacedDigitSystemFont(ofSize: round(12 * scale), weight: .regular)

    titleLabel.textColor = .lodyInk
    detailLabel.textColor = .lodySecondary
    timeLabel.textColor = .lodyTertiary

    let symbolConfig = UIImage.SymbolConfiguration(pointSize: round(13 * scale), weight: .medium)
    iconView.image = UIImage(systemName: note.symbolName, withConfiguration: symbolConfig)

    switch note.tone {
    case .attention:
      iconView.tintColor = .lodyAttention
      pill.backgroundColor = UIColor.lodyAttention.withAlphaComponent(0.12)
    case .active:
      iconView.tintColor = tintColor
      pill.backgroundColor = tintColor.withAlphaComponent(0.10)
    case .calm:
      iconView.tintColor = .lodySecondary
      pill.backgroundColor = .lodyBand
    }

    titleLabel.text = note.title
    let showDetail = !note.detail.isEmpty
    detailLabel.isHidden = !showDetail
    detailLabel.text = showDetail ? "· \(note.detail)" : nil

    if let timeText = note.timeText, !timeText.isEmpty {
      timeLabel.isHidden = false
      timeLabel.text = "· \(timeText)"
    } else {
      timeLabel.isHidden = true
      timeLabel.text = nil
    }

    let parts = [note.title, note.detail, note.timeText ?? ""].filter { !$0.isEmpty }
    pill.accessibilityLabel = parts.joined(separator: ", ")
    pill.accessibilityTraits = .button
    accessibilityElements = [pill]
  }

  static func height(_ note: ChatAutomationNoteItem, width: CGFloat, traits: UITraitCollection) -> CGFloat {
    let scale = UIFont.dynamicScale(compatibleWith: traits)
    let titleFont = UIFont.systemFont(ofSize: round(13 * scale), weight: .semibold)
    if note.isStoppedNudge {
      let reasonFont = UIFont.systemFont(ofSize: round(12 * scale), weight: .regular)
      let textWidth = max(120, width - ChatReadingColumn.cellMargin * 2 - 48)
      let titleRect = (note.detail as NSString).boundingRect(
        with: CGSize(width: textWidth, height: titleFont.lineHeight * 2 + 2),
        options: [.usesLineFragmentOrigin, .usesFontLeading],
        attributes: [.font: titleFont],
        context: nil
      )
      let reasonRect = (note.title as NSString).boundingRect(
        with: CGSize(width: textWidth, height: reasonFont.lineHeight * 2 + 2),
        options: [.usesLineFragmentOrigin, .usesFontLeading],
        attributes: [.font: reasonFont],
        context: nil
      )
      return max(98, ceil(titleRect.height) + ceil(reasonRect.height) + 70)
    }
    return max(52, ceil(titleFont.lineHeight) + 28)
  }
}
