import LodyDesignSystem
import UIKit

/// Parent-side list card for `session_settled` notices.
/// Keeps a uniform, non-interactive header with the green settled checkmark,
/// flush-left session rows without repetitive checkmarks, and a centered bottom
/// Show more / Show less footer row when more than 5 targets are present.
final class ChatSettledCardCell: UICollectionViewCell {
  static let verticalMargin: CGFloat = 6
  static let horizontalInset: CGFloat = 14
  static let headerIconSize: CGFloat = 15
  static let headerIconGap: CGFloat = 6
  static let maxExpandedRowsHeight: CGFloat = 360
  private static let bottomInset: CGFloat = 4
  private static let inlineMinTitleWidth: CGFloat = 110
  private static let badgeIconSize: CGFloat = 14
  private static let badgeIconGap: CGFloat = 4
  private static let trailingGap: CGFloat = 8
  private static let footerIconSize: CGFloat = 12
  private static let footerIconGap: CGFloat = 6
  private static let badgeMaxFraction: CGFloat = 0.34
  private static let badgeMaxWidthCap: CGFloat = 124

  private static func pixelAligned(_ value: CGFloat, scale: CGFloat) -> CGFloat {
    round(value * scale) / scale
  }

  private final class TargetRowView: UIControl {
    let divider = UIView()
    let titleLabel = UILabel()
    let deferredLabel = UILabel()
    let badgeImage = UIImageView()
    let badgeEmoji = UILabel()
    let badgeName = UILabel()
    private var item: ChatSettledRowItem?
    var onSelect: ((String) -> Void)?

    override var isHighlighted: Bool {
      didSet {
        let active = isHighlighted && isEnabled
        backgroundColor = active ? LodyUIColor.fillPressed.withAlphaComponent(0.55) : .clear
      }
    }

    override init(frame: CGRect) {
      super.init(frame: frame)
      backgroundColor = .clear
      divider.isUserInteractionEnabled = false
      titleLabel.isUserInteractionEnabled = false
      titleLabel.numberOfLines = 1
      titleLabel.lineBreakMode = .byTruncatingTail
      titleLabel.textColor = LodyUIColor.textPrimary
      deferredLabel.isUserInteractionEnabled = false
      deferredLabel.numberOfLines = 1
      deferredLabel.lineBreakMode = .byTruncatingTail
      deferredLabel.textColor = LodyUIColor.textTertiary
      badgeImage.isUserInteractionEnabled = false
      badgeImage.contentMode = .scaleAspectFit
      badgeImage.tintColor = LodyUIColor.iconSecondary
      badgeEmoji.isUserInteractionEnabled = false
      badgeEmoji.textAlignment = .center
      badgeName.isUserInteractionEnabled = false
      badgeName.numberOfLines = 1
      badgeName.lineBreakMode = .byTruncatingTail
      badgeName.textColor = LodyUIColor.textSecondary
      for subview in [divider, titleLabel, deferredLabel, badgeImage, badgeEmoji, badgeName] {
        addSubview(subview)
      }
      addAction(UIAction { [weak self] _ in
        guard let self, let item = self.item, item.actionable else { return }
        self.onSelect?(item.sessionId)
      }, for: .touchUpInside)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ item: ChatSettledRowItem, showDivider: Bool, rowID: String, traits: UITraitCollection) {
      self.item = item
      isEnabled = item.actionable
      divider.isHidden = !showDivider
      divider.backgroundColor = .lodyLine

      titleLabel.font = ChatSettledCardCell.titleFont(traits)
      titleLabel.text = item.title

      deferredLabel.font = ChatSettledCardCell.deferredFont(traits)
      deferredLabel.text = item.deferred ? ChatSettledPresentation.deferredText() : nil
      deferredLabel.isHidden = !item.deferred

      badgeName.font = ChatSettledCardCell.badgeFont(traits)
      badgeEmoji.font = UIFont.systemFont(ofSize: 12.5)
      if let role = item.roleBadge {
        badgeImage.isHidden = true
        badgeImage.image = nil
        badgeEmoji.isHidden = false
        badgeEmoji.text = role.resolvedEmoji
        badgeName.isHidden = false
        badgeName.text = role.name
      } else if item.hasLiveAgent {
        badgeEmoji.isHidden = true
        badgeEmoji.text = nil
        badgeImage.isHidden = false
        badgeImage.image = ChatSettledCardCell.agentImage(
          cliType: item.cliType,
          agentType: item.agentType,
          traits: traits
        )
        badgeName.isHidden = false
        badgeName.text = LodyAgentIcon.displayName(cliType: item.cliType, agentType: item.agentType)
      } else {
        badgeImage.isHidden = true
        badgeImage.image = nil
        badgeEmoji.isHidden = true
        badgeEmoji.text = nil
        badgeName.isHidden = true
        badgeName.text = nil
      }

      isAccessibilityElement = true
      accessibilityIdentifier = rowID + ":settled-target:" + item.sessionId
      accessibilityTraits = item.actionable ? .button : .staticText
      accessibilityLabel = [
        item.title,
        item.deferred ? ChatSettledPresentation.deferredText() : "",
        badgeName.text ?? "",
      ].filter { !$0.isEmpty }.joined(separator: ", ")
      setNeedsLayout()
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      guard let item else { return }
      let width = bounds.width
      let height = bounds.height
      let scale = max(1, traitCollection.displayScale)
      let hairline = 1 / scale
      divider.frame = CGRect(
        x: ChatSettledCardCell.horizontalInset,
        y: 0,
        width: max(0, width - ChatSettledCardCell.horizontalInset * 2),
        height: hairline
      )

      let leadingX = ChatSettledCardCell.horizontalInset
      let rightEdge = width - ChatSettledCardCell.horizontalInset
      let titleHeight = ceil(titleLabel.font.lineHeight)
      let twoLine = ChatSettledCardCell.usesTwoLineDeferred(item, cardWidth: width, traits: traitCollection)
      let deferredHeight = item.deferred ? ceil(deferredLabel.font.lineHeight) : 0
      let topY: CGFloat
      if twoLine {
        let blockHeight = titleHeight + 3 + deferredHeight
        topY = ChatSettledCardCell.pixelAligned(max(6, (height - blockHeight) / 2), scale: scale)
      } else {
        topY = ChatSettledCardCell.pixelAligned(max(6, (height - titleHeight) / 2), scale: scale)
      }
      let centerY = ChatSettledCardCell.pixelAligned(topY + titleHeight / 2, scale: scale)

      var trailingX = rightEdge

      let hasBadge = !badgeName.isHidden
      if hasBadge {
        let maxBadgeName = max(
          32,
          min(ChatSettledCardCell.badgeMaxWidthCap, width * ChatSettledCardCell.badgeMaxFraction)
            - ChatSettledCardCell.badgeIconSize
            - ChatSettledCardCell.badgeIconGap
        )
        let measuredName = ceil(badgeName.sizeThatFits(CGSize(width: maxBadgeName, height: titleHeight)).width)
        let nameWidth = min(maxBadgeName, measuredName)
        let nameHeight = ceil(badgeName.font.lineHeight)
        let nameX = trailingX - nameWidth
        let nameY = ChatSettledCardCell.pixelAligned(centerY - nameHeight / 2, scale: scale)
        badgeName.frame = CGRect(x: nameX, y: nameY, width: nameWidth, height: nameHeight)
        let badgeCenterY = ChatSettledCardCell.pixelAligned(badgeName.frame.midY, scale: scale)
        let iconX = nameX - ChatSettledCardCell.badgeIconGap - ChatSettledCardCell.badgeIconSize
        badgeImage.bounds = CGRect(x: 0, y: 0, width: ChatSettledCardCell.badgeIconSize, height: ChatSettledCardCell.badgeIconSize)
        badgeImage.center = CGPoint(
          x: ChatSettledCardCell.pixelAligned(iconX + ChatSettledCardCell.badgeIconSize / 2, scale: scale),
          y: badgeCenterY
        )
        let emojiHeight = ceil(badgeEmoji.font.lineHeight)
        badgeEmoji.bounds = CGRect(x: 0, y: 0, width: ChatSettledCardCell.badgeIconSize + 2, height: emojiHeight)
        badgeEmoji.center = CGPoint(
          x: ChatSettledCardCell.pixelAligned(iconX + ChatSettledCardCell.badgeIconSize / 2, scale: scale),
          y: badgeCenterY
        )
        trailingX = iconX - ChatSettledCardCell.trailingGap
      } else {
        badgeImage.frame = .zero
        badgeEmoji.frame = .zero
        badgeName.frame = .zero
      }

      if item.deferred && !twoLine {
        let measuredDeferred = ceil(deferredLabel.sizeThatFits(CGSize(width: width, height: deferredHeight)).width)
        let maxDeferred = max(0, trailingX - leadingX - ChatSettledCardCell.inlineMinTitleWidth - ChatSettledCardCell.trailingGap)
        let deferredWidth = min(measuredDeferred, maxDeferred)
        let deferredX = trailingX - deferredWidth
        deferredLabel.frame = CGRect(
          x: deferredX,
          y: ChatSettledCardCell.pixelAligned(centerY - deferredHeight / 2, scale: scale),
          width: deferredWidth,
          height: deferredHeight
        )
        trailingX = deferredX - ChatSettledCardCell.trailingGap
      } else if item.deferred && twoLine {
        deferredLabel.frame = CGRect(
          x: leadingX,
          y: ChatSettledCardCell.pixelAligned(topY + titleHeight + 3, scale: scale),
          width: max(1, rightEdge - leadingX),
          height: deferredHeight
        )
      } else {
        deferredLabel.frame = .zero
      }

      let titleMaxX = hasBadge || (item.deferred && !twoLine) ? trailingX : rightEdge
      titleLabel.frame = CGRect(
        x: leadingX,
        y: topY,
        width: max(1, titleMaxX - leadingX),
        height: titleHeight
      )
    }
  }

  private final class HeaderView: UIView {
    let iconView = UIImageView()
    let titleLabel = UILabel()

    override init(frame: CGRect) {
      super.init(frame: frame)
      backgroundColor = .clear
      isUserInteractionEnabled = false
      iconView.contentMode = .center
      iconView.tintColor = LodyUIColor.stateDone
      titleLabel.numberOfLines = 1
      titleLabel.lineBreakMode = .byTruncatingTail
      titleLabel.textColor = LodyUIColor.textSecondary
      addSubview(iconView)
      addSubview(titleLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
      super.layoutSubviews()
      let scale = max(1, traitCollection.displayScale)
      let height = bounds.height
      let width = bounds.width
      let leadingX = ChatSettledCardCell.horizontalInset
      let rightEdge = width - ChatSettledCardCell.horizontalInset
      let titleHeight = ceil(titleLabel.font.lineHeight)
      let titleY = ChatSettledCardCell.pixelAligned((height - titleHeight) / 2, scale: scale)
      let centerY = ChatSettledCardCell.pixelAligned(titleY + titleHeight / 2, scale: scale)

      iconView.bounds = CGRect(x: 0, y: 0, width: ChatSettledCardCell.headerIconSize, height: ChatSettledCardCell.headerIconSize)
      iconView.center = CGPoint(
        x: ChatSettledCardCell.pixelAligned(leadingX + ChatSettledCardCell.headerIconSize / 2, scale: scale),
        y: centerY
      )

      let titleX = leadingX + ChatSettledCardCell.headerIconSize + ChatSettledCardCell.headerIconGap
      titleLabel.frame = CGRect(
        x: titleX,
        y: titleY,
        width: max(1, rightEdge - titleX),
        height: titleHeight
      )
    }
  }

  private final class FooterToggleControl: UIControl {
    let divider = UIView()
    let iconView = UIImageView()
    let titleLabel = UILabel()
    var onToggle: (() -> Void)?

    override var isHighlighted: Bool {
      didSet {
        let active = isHighlighted && isEnabled
        backgroundColor = active ? LodyUIColor.fillPressed.withAlphaComponent(0.55) : .clear
      }
    }

    override init(frame: CGRect) {
      super.init(frame: frame)
      backgroundColor = .clear
      divider.isUserInteractionEnabled = false
      iconView.isUserInteractionEnabled = false
      iconView.contentMode = .center
      iconView.tintColor = LodyUIColor.iconSecondary
      titleLabel.isUserInteractionEnabled = false
      titleLabel.numberOfLines = 1
      titleLabel.textColor = LodyUIColor.textSecondary
      for subview in [divider, iconView, titleLabel] {
        addSubview(subview)
      }
      addAction(UIAction { [weak self] _ in self?.onToggle?() }, for: .touchUpInside)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
      super.layoutSubviews()
      let scale = max(1, traitCollection.displayScale)
      let width = bounds.width
      let height = bounds.height
      let hairline = 1 / scale
      divider.frame = CGRect(
        x: ChatSettledCardCell.horizontalInset,
        y: 0,
        width: max(0, width - ChatSettledCardCell.horizontalInset * 2),
        height: hairline
      )

      let labelHeight = ceil(titleLabel.font.lineHeight)
      let maxLabelWidth = max(1, width - ChatSettledCardCell.horizontalInset * 2 - ChatSettledCardCell.footerIconSize - ChatSettledCardCell.footerIconGap)
      let labelWidth = min(maxLabelWidth, ceil(titleLabel.sizeThatFits(CGSize(width: maxLabelWidth, height: labelHeight)).width))
      let totalWidth = ChatSettledCardCell.footerIconSize + ChatSettledCardCell.footerIconGap + labelWidth
      let startX = ChatSettledCardCell.pixelAligned((width - totalWidth) / 2, scale: scale)
      let labelY = ChatSettledCardCell.pixelAligned((height - labelHeight) / 2, scale: scale)
      let centerY = ChatSettledCardCell.pixelAligned(labelY + labelHeight / 2, scale: scale)

      iconView.bounds = CGRect(x: 0, y: 0, width: ChatSettledCardCell.footerIconSize, height: ChatSettledCardCell.footerIconSize)
      iconView.center = CGPoint(
        x: ChatSettledCardCell.pixelAligned(startX + ChatSettledCardCell.footerIconSize / 2, scale: scale),
        y: centerY
      )
      titleLabel.frame = CGRect(
        x: startX + ChatSettledCardCell.footerIconSize + ChatSettledCardCell.footerIconGap,
        y: labelY,
        width: labelWidth,
        height: labelHeight
      )
    }
  }

  private let cardView = UIView()
  private let headerView = HeaderView()
  private let rowsScrollView = UIScrollView()
  private let footerControl = FooterToggleControl()
  private var rowViews: [TargetRowView] = []
  private var row: ChatRow?

  var onToggle: (() -> Void)?
  var onOpenSession: ((String) -> Void)?

  // Layout inspection hooks for unit tests verifying left alignment, vertical centering, and bounded scroll.
  var headerIconFrameInCard: CGRect { headerView.convert(headerView.iconView.frame, to: cardView) }
  var headerTitleFrameInCard: CGRect { headerView.convert(headerView.titleLabel.frame, to: cardView) }
  var footerVisibleForTesting: Bool { !footerControl.isHidden }
  var footerFrameInCard: CGRect { footerControl.frame }
  var footerIconFrameInCard: CGRect { footerControl.convert(footerControl.iconView.frame, to: cardView) }
  var footerTitleFrameInCard: CGRect { footerControl.convert(footerControl.titleLabel.frame, to: cardView) }
  var rowsScrollEnabledForTesting: Bool { rowsScrollView.isScrollEnabled }
  var rowsViewportFrameInCard: CGRect { rowsScrollView.frame }
  var visibleRowTitleFramesInCard: [CGRect] {
    rowViews.filter { !$0.isHidden }.map { $0.convert($0.titleLabel.frame, to: cardView) }
  }
  var visibleRowBadgePairsInCard: [(icon: CGRect, name: CGRect, title: CGRect)] {
    rowViews.filter { !$0.isHidden && !$0.badgeName.isHidden }.map { rowView in
      let iconFrame = rowView.badgeEmoji.isHidden
        ? rowView.convert(rowView.badgeImage.frame, to: cardView)
        : rowView.convert(rowView.badgeEmoji.frame, to: cardView)
      return (
        icon: iconFrame,
        name: rowView.convert(rowView.badgeName.frame, to: cardView),
        title: rowView.convert(rowView.titleLabel.frame, to: cardView)
      )
    }
  }

  override init(frame: CGRect) {
    super.init(frame: frame)
    contentView.backgroundColor = .clear
    contentView.addSubview(cardView)
    cardView.backgroundColor = LodyUIColor.bgRaised
    cardView.layer.cornerRadius = 14
    cardView.layer.cornerCurve = .continuous
    cardView.clipsToBounds = true
    rowsScrollView.backgroundColor = .clear
    rowsScrollView.alwaysBounceVertical = false
    rowsScrollView.showsHorizontalScrollIndicator = false
    rowsScrollView.showsVerticalScrollIndicator = true
    cardView.addSubview(headerView)
    cardView.addSubview(rowsScrollView)
    cardView.addSubview(footerControl)
    footerControl.onToggle = { [weak self] in self?.onToggle?() }
    isAccessibilityElement = false
    updateCardBorder()
    lodyObserveTraitChanges([.userInterfaceStyle, .accessibilityContrast, .preferredContentSizeCategory]) { (cell: ChatSettledCardCell, _) in
      cell.updateCardBorder()
      if let row = cell.row { cell.configure(row) }
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func prepareForReuse() {
    super.prepareForReuse()
    row = nil
    onToggle = nil
    onOpenSession = nil
    rowsScrollView.setContentOffset(.zero, animated: false)
    for view in rowViews {
      view.isHidden = true
      view.onSelect = nil
    }
  }

  func configure(_ row: ChatRow) {
    guard let card = row.settledCard else { return }
    let previousExpanded = self.row?.settledCard?.expanded
    let previousID = self.row?.id
    self.row = row

    let traits = traitCollection
    headerView.iconView.image = UIImage(
      systemName: "checkmark.circle",
      withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .regular)
    )
    headerView.iconView.tintColor = LodyUIColor.stateDone
    headerView.titleLabel.font = Self.headerFont(traits)
    headerView.titleLabel.text = ChatSettledPresentation.countText(card.targets.count)
    headerView.isAccessibilityElement = true
    headerView.accessibilityTraits = .header
    headerView.accessibilityIdentifier = row.id + ":settled-header"
    headerView.accessibilityLabel = headerView.titleLabel.text

    let visible = card.visibleTargets
    while rowViews.count < visible.count {
      let view = TargetRowView()
      rowsScrollView.addSubview(view)
      rowViews.append(view)
    }
    for (index, view) in rowViews.enumerated() {
      if index < visible.count {
        view.isHidden = false
        view.configure(visible[index], showDivider: index > 0, rowID: row.id, traits: traits)
        view.onSelect = { [weak self] sessionId in self?.onOpenSession?(sessionId) }
      } else {
        view.isHidden = true
        view.onSelect = nil
      }
    }

    if previousID != row.id || (previousExpanded == true && !card.expanded) {
      rowsScrollView.setContentOffset(.zero, animated: false)
    }

    footerControl.isHidden = !card.collapsible
    footerControl.isEnabled = card.collapsible
    footerControl.divider.backgroundColor = .lodyLine
    if card.collapsible {
      let toggleText = ChatSettledPresentation.toggleText(expanded: card.expanded)
      footerControl.titleLabel.font = Self.footerFont(traits)
      footerControl.titleLabel.text = toggleText
      footerControl.iconView.image = UIImage(
        systemName: card.expanded ? "chevron.up" : "chevron.down",
        withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
      )
      footerControl.isAccessibilityElement = true
      footerControl.accessibilityTraits = .button
      footerControl.accessibilityIdentifier = row.id + ":settled-footer-toggle"
      footerControl.accessibilityLabel = toggleText
      let stateKey = card.expanded ? "native.list.expanded" : "native.list.collapsed"
      footerControl.accessibilityValue = String(localized: String.LocalizationValue(stateKey), bundle: .lody)
    } else {
      footerControl.isAccessibilityElement = false
      footerControl.accessibilityLabel = nil
      footerControl.accessibilityValue = nil
    }

    cardView.accessibilityIdentifier = row.id
    var elements: [Any] = [headerView]
    elements.append(contentsOf: rowViews.prefix(visible.count).map { $0 as Any })
    if card.collapsible { elements.append(footerControl) }
    cardView.accessibilityElements = elements
    updateCardBorder()
    setNeedsLayout()
  }

  private func updateCardBorder() {
    let scale = max(1, traitCollection.displayScale)
    cardView.layer.borderWidth = 1 / scale
    cardView.layer.borderColor = LodyUIColor.borderSubtle.resolvedColor(with: traitCollection).cgColor
    cardView.backgroundColor = LodyUIColor.bgRaised
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard let card = row?.settledCard else { return }
    cardView.frame = bounds.insetBy(dx: 0, dy: Self.verticalMargin)
    let cardWidth = cardView.bounds.width
    let headerHeight = Self.headerHeight(traits: traitCollection)
    headerView.frame = CGRect(x: 0, y: 0, width: cardWidth, height: headerHeight)

    var contentY: CGFloat = 0
    for (index, item) in card.visibleTargets.enumerated() {
      guard index < rowViews.count else { break }
      let rowHeight = Self.targetRowHeight(item, cardWidth: cardWidth, traits: traitCollection)
      rowViews[index].frame = CGRect(x: 0, y: contentY, width: cardWidth, height: rowHeight)
      contentY += rowHeight
    }

    let bounded = card.expanded && contentY > Self.maxExpandedRowsHeight
    let viewportHeight = bounded ? Self.maxExpandedRowsHeight : contentY
    rowsScrollView.frame = CGRect(x: 0, y: headerHeight, width: cardWidth, height: viewportHeight)
    rowsScrollView.contentSize = CGSize(width: cardWidth, height: contentY)
    rowsScrollView.isScrollEnabled = bounded

    if card.collapsible {
      let footerHeight = Self.footerHeight(traits: traitCollection)
      footerControl.frame = CGRect(x: 0, y: headerHeight + viewportHeight, width: cardWidth, height: footerHeight)
    } else {
      footerControl.frame = .zero
    }
  }

  static func height(_ row: ChatRow, width: CGFloat, traits: UITraitCollection) -> CGFloat {
    guard let card = row.settledCard else { return 0 }
    var rowsHeight: CGFloat = 0
    for item in card.visibleTargets {
      rowsHeight += targetRowHeight(item, cardWidth: width, traits: traits)
    }
    let viewportHeight = (card.expanded && rowsHeight > maxExpandedRowsHeight)
      ? maxExpandedRowsHeight
      : rowsHeight
    let tailHeight = card.collapsible ? footerHeight(traits: traits) : bottomInset
    return verticalMargin * 2 + headerHeight(traits: traits) + viewportHeight + tailHeight
  }

  private static func headerFont(_ traits: UITraitCollection) -> UIFont {
    LodyDesign.font(.footnote, size: 13, compatibleWith: traits)
  }

  private static func footerFont(_ traits: UITraitCollection) -> UIFont {
    LodyDesign.font(.footnote, size: 13, weight: .medium, compatibleWith: traits)
  }

  private static func titleFont(_ traits: UITraitCollection) -> UIFont {
    LodyDesign.font(.subheadline, size: 14.5, compatibleWith: traits)
  }

  private static func deferredFont(_ traits: UITraitCollection) -> UIFont {
    LodyDesign.font(.footnote, size: 12, compatibleWith: traits)
  }

  private static func badgeFont(_ traits: UITraitCollection) -> UIFont {
    LodyDesign.font(.footnote, size: 12.5, compatibleWith: traits)
  }

  private static func headerHeight(traits: UITraitCollection) -> CGFloat {
    max(36, ceil(headerFont(traits).lineHeight) + 16)
  }

  private static func footerHeight(traits: UITraitCollection) -> CGFloat {
    max(44, ceil(footerFont(traits).lineHeight) + 20)
  }

  private static func targetRowHeight(_ item: ChatSettledRowItem, cardWidth: CGFloat, traits: UITraitCollection) -> CGFloat {
    let titleLine = ceil(titleFont(traits).lineHeight)
    if usesTwoLineDeferred(item, cardWidth: cardWidth, traits: traits) {
      let deferredLine = ceil(deferredFont(traits).lineHeight)
      return max(54, titleLine + 3 + deferredLine + 16)
    }
    return max(44, titleLine + 18)
  }

  private static func usesTwoLineDeferred(_ item: ChatSettledRowItem, cardWidth: CGFloat, traits: UITraitCollection) -> Bool {
    guard item.deferred else { return false }
    let availableSpan = max(0, cardWidth - horizontalInset * 2)
    let deferredWidth = ceil((ChatSettledPresentation.deferredText() as NSString).size(withAttributes: [.font: deferredFont(traits)]).width)
    let badgeWidth = trailingBadgeWidth(item, cardWidth: cardWidth, traits: traits)
    var trailing = deferredWidth + trailingGap
    if badgeWidth > 0 { trailing += badgeWidth + trailingGap }
    return (availableSpan - trailing) < inlineMinTitleWidth
  }

  private static func trailingBadgeWidth(_ item: ChatSettledRowItem, cardWidth: CGFloat, traits: UITraitCollection) -> CGFloat {
    let label: String
    if let role = item.roleBadge {
      label = role.name
    } else if item.hasLiveAgent {
      label = LodyAgentIcon.displayName(cliType: item.cliType, agentType: item.agentType)
    } else {
      return 0
    }
    let maxName = max(32, min(badgeMaxWidthCap, cardWidth * badgeMaxFraction) - badgeIconSize - badgeIconGap)
    let measured = ceil((label as NSString).size(withAttributes: [.font: badgeFont(traits)]).width)
    return badgeIconSize + badgeIconGap + min(maxName, measured)
  }

  private static func agentImage(cliType: String?, agentType: String?, traits: UITraitCollection) -> UIImage? {
    switch LodyAgentIcon.mark(cliType: cliType, agentType: agentType) {
    case .asset(let name):
      let image = UIImage(named: name, in: .main, compatibleWith: traits)
        ?? UIImage(named: name, in: .lody, compatibleWith: traits)
      return image?.withRenderingMode(.alwaysTemplate)
    case .terminal:
      return UIImage(systemName: "terminal", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13))
    case .generic:
      return UIImage(systemName: "sparkles", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13))
    }
  }
}
