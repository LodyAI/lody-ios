import LodyDesignSystem
import UIKit

/// Centered dashed-line notice for child-side (`Settled by [Parent]`) and self-settled
/// (`Marked as settled`) `session_settled` system records.
final class ChatSettledNoticeCell: UICollectionViewCell {
  private static let iconSize: CGFloat = 15
  private static let iconGap: CGFloat = 6
  private static let partGap: CGFloat = 4
  private static let dashGap: CGFloat = 10
  private static let minDashWidth: CGFloat = 18

  private final class SourceTitleButton: UIControl {
    let titleLabel = UILabel()
    var onTap: (() -> Void)?

    override var isHighlighted: Bool {
      didSet {
        alpha = (isHighlighted && isEnabled) ? 0.55 : 1
      }
    }

    override init(frame: CGRect) {
      super.init(frame: frame)
      backgroundColor = .clear
      titleLabel.isUserInteractionEnabled = false
      titleLabel.numberOfLines = 1
      titleLabel.lineBreakMode = .byTruncatingTail
      titleLabel.textColor = LodyUIColor.textPrimary
      addSubview(titleLabel)
      addAction(UIAction { [weak self] _ in
        guard let self, self.isEnabled else { return }
        self.onTap?()
      }, for: .touchUpInside)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
      super.layoutSubviews()
      let scale = max(1, traitCollection.displayScale)
      let line = ceil(titleLabel.font.lineHeight)
      let y = round(((bounds.height - line) / 2) * scale) / scale
      titleLabel.frame = CGRect(x: 0, y: y, width: bounds.width, height: line)
    }
  }

  private let leftDash = CAShapeLayer()
  private let rightDash = CAShapeLayer()
  private let iconView = UIImageView()
  private let prefixLabel = UILabel()
  private let sourceButton = SourceTitleButton()
  private let suffixLabel = UILabel()
  private var row: ChatRow?

  var onOpenSession: ((String) -> Void)?

  // Layout inspection hooks for unit tests verifying truncation, dashes, and vertical centering.
  var leftDashWidthForTesting: CGFloat { leftDash.path?.boundingBox.width ?? 0 }
  var rightDashWidthForTesting: CGFloat { rightDash.path?.boundingBox.width ?? 0 }
  var sourceButtonFrameForTesting: CGRect { sourceButton.frame }
  var iconFrameForTesting: CGRect { iconView.frame }
  var prefixFrameForTesting: CGRect { prefixLabel.frame }

  override init(frame: CGRect) {
    super.init(frame: frame)
    contentView.backgroundColor = .clear
    for dash in [leftDash, rightDash] {
      dash.fillColor = nil
      dash.lineWidth = 1
      dash.lineDashPattern = [3, 3]
      contentView.layer.addSublayer(dash)
    }
    iconView.contentMode = .center
    iconView.tintColor = LodyUIColor.stateDone
    iconView.image = UIImage(
      systemName: "checkmark.circle",
      withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .regular)
    )
    iconView.isAccessibilityElement = false

    for label in [prefixLabel, suffixLabel] {
      label.numberOfLines = 1
      label.textColor = LodyUIColor.textSecondary
      label.isAccessibilityElement = false
    }

    sourceButton.onTap = { [weak self] in
      guard let id = self?.row?.settledNotice?.sourceSessionId else { return }
      self?.onOpenSession?(id)
    }

    for subview in [iconView, prefixLabel, sourceButton, suffixLabel] {
      contentView.addSubview(subview)
    }
    lodyObserveTraitChanges([.userInterfaceStyle, .accessibilityContrast, .preferredContentSizeCategory]) { (cell: ChatSettledNoticeCell, _) in
      if let row = cell.row { cell.configure(row) }
      cell.setNeedsLayout()
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func prepareForReuse() {
    super.prepareForReuse()
    row = nil
    onOpenSession = nil
    leftDash.path = nil
    rightDash.path = nil
  }

  func configure(_ row: ChatRow) {
    guard let notice = row.settledNotice else { return }
    self.row = row
    let traits = traitCollection
    let regularFont = Self.regularFont(traits)
    let titleFont = Self.sourceTitleFont(traits)
    prefixLabel.font = regularFont
    suffixLabel.font = regularFont
    sourceButton.titleLabel.font = titleFont

    if notice.isSelfSettled {
      prefixLabel.text = ChatSettledPresentation.selfSettledText()
      prefixLabel.isHidden = false
      sourceButton.titleLabel.text = nil
      sourceButton.isHidden = true
      sourceButton.isEnabled = false
      suffixLabel.text = nil
      suffixLabel.isHidden = true
      isAccessibilityElement = true
      accessibilityTraits = .staticText
      accessibilityLabel = row.text
      accessibilityIdentifier = row.id
      sourceButton.isAccessibilityElement = false
    } else {
      let parts = ChatSettledPresentation.bySourceParts()
      prefixLabel.text = parts.prefix
      prefixLabel.isHidden = parts.prefix.isEmpty
      sourceButton.titleLabel.text = notice.sourceTitle
      sourceButton.isHidden = false
      sourceButton.isEnabled = notice.sourceActionable
      sourceButton.titleLabel.textColor = notice.sourceActionable ? LodyUIColor.textPrimary : LodyUIColor.textSecondary
      suffixLabel.text = parts.suffix
      suffixLabel.isHidden = parts.suffix.isEmpty

      isAccessibilityElement = !notice.sourceActionable
      accessibilityTraits = .staticText
      accessibilityLabel = row.text
      accessibilityIdentifier = row.id
      sourceButton.isAccessibilityElement = notice.sourceActionable
      sourceButton.accessibilityTraits = .button
      sourceButton.accessibilityLabel = row.text
      sourceButton.accessibilityIdentifier = row.id + ":source"
    }

    updateDashColors()
    setNeedsLayout()
  }

  private func updateDashColors() {
    let color = LodyUIColor.borderSubtle.resolvedColor(with: traitCollection).cgColor
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    leftDash.strokeColor = color
    rightDash.strokeColor = color
    CATransaction.commit()
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard let notice = row?.settledNotice else { return }
    let scale = max(1, traitCollection.displayScale)
    let align: (CGFloat) -> CGFloat = { round($0 * scale) / scale }
    let width = contentView.bounds.width
    let height = contentView.bounds.height
    let regularLine = ceil(prefixLabel.font.lineHeight)
    let textY = align((height - regularLine) / 2)
    let centerY = align(textY + regularLine / 2)

    let maxContentWidth = max(40, width - 2 * (Self.minDashWidth + Self.dashGap))
    let totalWidth: CGFloat

    if notice.isSelfSettled {
      let labelNatural = ceil(prefixLabel.sizeThatFits(CGSize(width: maxContentWidth, height: regularLine)).width)
      let labelWidth = min(labelNatural, max(20, maxContentWidth - Self.iconSize - Self.iconGap))
      totalWidth = Self.iconSize + Self.iconGap + labelWidth
      let startX = align((width - totalWidth) / 2)
      iconView.bounds = CGRect(x: 0, y: 0, width: Self.iconSize, height: Self.iconSize)
      iconView.center = CGPoint(x: align(startX + Self.iconSize / 2), y: centerY)
      prefixLabel.frame = CGRect(x: startX + Self.iconSize + Self.iconGap, y: textY, width: labelWidth, height: regularLine)
      sourceButton.frame = .zero
      suffixLabel.frame = .zero
    } else {
      let hasPrefix = !prefixLabel.isHidden
      let hasSuffix = !suffixLabel.isHidden
      let prefixWidth = hasPrefix ? ceil(prefixLabel.sizeThatFits(CGSize(width: width, height: regularLine)).width) : 0
      let suffixWidth = hasSuffix ? ceil(suffixLabel.sizeThatFits(CGSize(width: width, height: regularLine)).width) : 0
      let naturalTitleWidth = ceil(sourceButton.titleLabel.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: regularLine)).width)

      var fixedWidth = Self.iconSize + Self.iconGap
      if hasPrefix { fixedWidth += prefixWidth + Self.partGap }
      if hasSuffix { fixedWidth += Self.partGap + suffixWidth }

      let maxTitleWidth = max(24, maxContentWidth - fixedWidth)
      let titleWidth = min(naturalTitleWidth, maxTitleWidth)
      totalWidth = min(maxContentWidth, fixedWidth + titleWidth)

      var x = align((width - totalWidth) / 2)
      iconView.bounds = CGRect(x: 0, y: 0, width: Self.iconSize, height: Self.iconSize)
      iconView.center = CGPoint(x: align(x + Self.iconSize / 2), y: centerY)
      x += Self.iconSize + Self.iconGap

      if hasPrefix {
        prefixLabel.frame = CGRect(x: x, y: textY, width: prefixWidth, height: regularLine)
        x += prefixWidth + Self.partGap
      } else {
        prefixLabel.frame = .zero
      }

      sourceButton.frame = CGRect(x: x, y: 0, width: titleWidth, height: height)
      x += titleWidth

      if hasSuffix {
        x += Self.partGap
        suffixLabel.frame = CGRect(x: x, y: textY, width: suffixWidth, height: regularLine)
      } else {
        suffixLabel.frame = .zero
      }
    }

    let contentStartX = align((width - totalWidth) / 2)
    let leftEndX = max(0, contentStartX - Self.dashGap)
    let rightStartX = min(width, contentStartX + totalWidth + Self.dashGap)

    let leftPath = UIBezierPath()
    if leftEndX > 1 {
      leftPath.move(to: CGPoint(x: 0, y: centerY))
      leftPath.addLine(to: CGPoint(x: leftEndX, y: centerY))
    }
    let rightPath = UIBezierPath()
    if width - rightStartX > 1 {
      rightPath.move(to: CGPoint(x: rightStartX, y: centerY))
      rightPath.addLine(to: CGPoint(x: width, y: centerY))
    }

    CATransaction.begin()
    CATransaction.setDisableActions(true)
    leftDash.frame = contentView.bounds
    leftDash.path = leftPath.isEmpty ? nil : leftPath.cgPath
    rightDash.frame = contentView.bounds
    rightDash.path = rightPath.isEmpty ? nil : rightPath.cgPath
    CATransaction.commit()
    updateDashColors()
  }

  static func height(traits: UITraitCollection) -> CGFloat {
    max(44, ceil(regularFont(traits).lineHeight) + 20)
  }

  private static func regularFont(_ traits: UITraitCollection) -> UIFont {
    LodyDesign.font(.footnote, size: 13, compatibleWith: traits)
  }

  private static func sourceTitleFont(_ traits: UITraitCollection) -> UIFont {
    LodyDesign.font(.footnote, size: 13, weight: .medium, compatibleWith: traits)
  }
}
