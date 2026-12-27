import ChatKit
import UIKit

enum ChatRowPadding {
  static let content: CGFloat = 6
  static var durationBottom: CGFloat { content / 2 }
  /// "Worked for …" closes the user's turn: it keeps clear of the message above and sits close
  /// to the reply below. This is the room it adds above itself.
  static let durationLead: CGFloat = 12
  /// The text under it only needs the ordinary inset.
  static var textBelowDuration: CGFloat { content }
  /// The process text's distance from the row's bottom edge.
  static let durationTextBottom: CGFloat = 8

  static func top(kind: String, previousKind: String?) -> CGFloat {
    if kind == "text" && previousKind == "duration" { return textBelowDuration }
    return content
  }
}

final class ChatCollectionLayout: UICollectionViewFlowLayout {
  private var inserted: Set<IndexPath> = []

  override func invalidationContext(forBoundsChange newBounds: CGRect) -> UICollectionViewLayoutInvalidationContext {
    let context = super.invalidationContext(forBoundsChange: newBounds)
    let sizeChanged = collectionView.map { $0.bounds.size != newBounds.size } ?? true
    if sizeChanged {
      (context as? UICollectionViewFlowLayoutInvalidationContext)?.invalidateFlowLayoutDelegateMetrics = true
    }
    return context
  }

  override func prepare(forCollectionViewUpdates updateItems: [UICollectionViewUpdateItem]) {
    super.prepare(forCollectionViewUpdates: updateItems)
    inserted = Set(updateItems.compactMap { $0.updateAction == .insert ? $0.indexPathAfterUpdate : nil })
  }

  override func finalizeCollectionViewUpdates() {
    super.finalizeCollectionViewUpdates()
    inserted = []
  }

  // Flow layout starts inserted items at their final frame while existing rows
  // travel from their old ones. When completion folds the process above a reply,
  // new metadata would slide over the answer instead of fading in beneath it.
  override func initialLayoutAttributesForAppearingItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
    let initial = super.initialLayoutAttributesForAppearingItem(at: indexPath)
    guard inserted.contains(indexPath), let attributes = initial?.copy() as? UICollectionViewLayoutAttributes else { return initial }
    var item = indexPath.item - 1
    while item >= 0, inserted.contains(IndexPath(item: item, section: indexPath.section)) { item -= 1 }
    let anchor = IndexPath(item: item, section: indexPath.section)
    guard item >= 0, let before = super.initialLayoutAttributesForAppearingItem(at: anchor),
          let after = layoutAttributesForItem(at: anchor) else { return initial }
    attributes.frame.origin.y += before.frame.minY - after.frame.minY
    return attributes
  }
}

final class ChatMetaCell: UICollectionViewCell {
  private let modelLabel = UILabel()
  let detailsButton = UIButton(type: .system)
  let actionButton = UIButton(type: .system)
  private var row: ChatRow?

  override init(frame: CGRect) {
    super.init(frame: frame)
    clipsToBounds = false
    contentView.clipsToBounds = false
    modelLabel.numberOfLines = 0
    modelLabel.textAlignment = .left
    modelLabel.clipsToBounds = false
    modelLabel.adjustsFontForContentSizeCategory = true
    contentView.addSubview(modelLabel)
    contentView.addSubview(detailsButton)
    actionButton.showsMenuAsPrimaryAction = true
    actionButton.accessibilityLabel = String(localized: "native.chat.message.actions", bundle: .lody)
    contentView.addSubview(actionButton)
    lodyObserveTraitChanges([.userInterfaceStyle, .preferredContentSizeCategory]) {
      (cell: ChatMetaCell, _) in
      cell.apply()
    }
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  func configure(_ row: ChatRow) {
    self.row = row
    actionButton.accessibilityIdentifier = row.id + ":actions"
    apply()
    setNeedsLayout()
  }

  private func apply() {
    guard let row else { return }
    let font = UIFont.preferredFont(forTextStyle: .footnote, compatibleWith: traitCollection)
    let color = UIColor.secondaryLabel.resolvedColor(with: traitCollection)
    let text = Self.displayText(row, detailsEnabled: !detailsButton.isHidden)
    modelLabel.attributedText = Self.attributedText(
      text, image: Self.iconImage(named: row.imageAsset), font: font, color: color
    )
    modelLabel.isHidden = row.text.isEmpty && detailsButton.isHidden
    modelLabel.accessibilityIdentifier = row.id + ":model"
    modelLabel.accessibilityLabel = row.text
    modelLabel.isAccessibilityElement = detailsButton.isHidden
    detailsButton.accessibilityIdentifier = row.id + ":details"
    detailsButton.accessibilityLabel = [String(localized: "message.details.title", bundle: .lody), row.text].filter { !$0.isEmpty }.joined(separator: ", ")
    let symbolSize = max(1, font.pointSize - 2)
    let symbol = UIImage.SymbolConfiguration(pointSize: symbolSize, weight: .regular, scale: .small)
    let glyph = UIImage(systemName: "ellipsis", withConfiguration: symbol)
    var configuration = UIButton.Configuration.plain()
    configuration.image = glyph
    configuration.preferredSymbolConfigurationForImage = symbol
    configuration.baseForegroundColor = color
    configuration.contentInsets = NSDirectionalEdgeInsets(
      top: 0,
      leading: max(0, 44 - ceil(glyph?.size.width ?? symbolSize)),
      bottom: 0,
      trailing: 0
    )
    actionButton.configuration = configuration
    actionButton.tintColor = color
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    modelLabel.frame = CGRect(x: 0, y: 4, width: max(1, bounds.width - 52), height: bounds.height - 8)
    detailsButton.frame = CGRect(x: 0, y: 0, width: max(44, bounds.width - 52), height: max(44, bounds.height))
    actionButton.frame = CGRect(x: bounds.width - 44, y: (bounds.height - 44) / 2, width: 44, height: 44)
  }

  static func iconImage(named asset: String) -> UIImage? {
    guard !asset.isEmpty else { return nil }
    return UIImage(named: asset)?.withRenderingMode(.alwaysTemplate)
  }

  static func attributedText(
    _ text: String,
    image: UIImage?,
    font: UIFont,
    color: UIColor = .secondaryLabel
  ) -> NSAttributedString {
    let attributes: [NSAttributedString.Key: Any] = [
      .font: font,
      .foregroundColor: color,
    ]
    let result = NSMutableAttributedString()
    if let image {
      let size = max(1, font.pointSize - 2)
      let drawn = UIGraphicsImageRenderer(size: CGSize(width: size, height: size)).image { _ in
        image.withTintColor(color, renderingMode: .alwaysOriginal)
          .draw(in: CGRect(origin: .zero, size: CGSize(width: size, height: size)))
      }
      let attachment = NSTextAttachment()
      attachment.image = drawn
      attachment.bounds = CGRect(x: 0, y: (font.capHeight - size) / 2, width: size, height: size)
      result.append(NSAttributedString(attachment: attachment))
      result.append(NSAttributedString(string: " ", attributes: attributes))
    }
    result.append(NSAttributedString(string: text, attributes: attributes))
    return result
  }

  private static func displayText(_ row: ChatRow, detailsEnabled: Bool) -> String {
    guard detailsEnabled else { return row.text }
    let text = row.text.isEmpty ? String(localized: "message.details.title", bundle: .lody) : row.text
    return text + "  ⓘ"
  }

  static func height(for row: ChatRow, width: CGFloat, traits: UITraitCollection, detailsEnabled: Bool) -> CGFloat {
    let font = UIFont.preferredFont(forTextStyle: .footnote, compatibleWith: traits)
    let text = attributedText(displayText(row, detailsEnabled: detailsEnabled), image: iconImage(named: row.imageAsset), font: font)
    let textHeight = text.boundingRect(
      with: CGSize(width: max(1, width - 52), height: .greatestFiniteMagnitude),
      options: [.usesLineFragmentOrigin, .usesFontLeading],
      context: nil
    ).height
    return max(44, ceil(textHeight - min(0, font.descender)) + 8)
  }
}

final class ChatMarkView: UIImageView {
  private(set) var lastReplaceAnimated = false

  func setMark(_ image: UIImage?, animated: Bool) {
    lastReplaceAnimated = animated && image != nil
    if #available(iOS 17.0, *) {
      if let image, animated {
        setSymbolImage(image, contentTransition: .replace.downUp)
        return
      }
      removeAllSymbolEffects(animated: false)
    }
    self.image = image
  }

  func cancelMarkEffects() {
    lastReplaceAnimated = false
    if #available(iOS 17.0, *) { removeAllSymbolEffects(animated: false) }
  }
}

final class ChatCell: UICollectionViewCell, UIContextMenuInteractionDelegate {
  let messageContent = ChatMessageContent(frame: .zero)
  var label: CKTextView { messageContent.label }
  var numericText: ChatNumericTextHost { messageContent.numericText }
  var bubble: UIView { messageContent.bubble }
  let icon = ChatMarkView()
  let processGlyph = LodyStatusGlyphView(kind: .done)
  private(set) var processTitle: ChatFadeLabelView?
  let processDetail = UILabel()
  let processChevron = UIImageView()
  let processTree = CAShapeLayer()
  var row: ChatRow?
  /// A user turn's header and avatar, shown when this bubble opens its turn.
  private let author = ChatAuthorHeader()
  static var avatarSlot: CGFloat { ChatAuthorHeader.avatarSlot }
  static var authorHeader: CGFloat { ChatAuthorHeader.height }
  var onInteraction: (() -> Void)?
  var canEdit: (() -> Bool)?
  var onEdit: (() -> Void)?
  var onInspectAuthor: ((ChatMessageAuthor, UIView) -> Void)? {
    get { author.onInspectAuthor }
    set { author.onInspectAuthor = newValue }
  }
  var onOpenSourceSession: ((String) -> Void)? {
    get { author.onOpenSourceSession }
    set { author.onOpenSourceSession = newValue }
  }

  override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
    get {
      var actions = row?.kind == "duration" ? [] : label.linkActions
      if let row, row.kind == "user" {
        actions.append(UIAccessibilityCustomAction(name: String(localized: "native.chat.copy", bundle: .lody)) { _ in
          UIPasteboard.general.setMessageMarkdown(row.copiedText)
          return true
        })
        if let agentAuthor = row.agentAuthor {
          let viewSenderTitle = ChatAuthorHeader.formatLocalizedField(
            String(localized: "native.chat.messageAuthor.details", bundle: .lody),
            key: "native.chat.messageAuthor.details",
            fallbackPrefix: "View sender",
            value: agentAuthor.displayName
          )
          actions.append(UIAccessibilityCustomAction(name: viewSenderTitle) { [weak self] _ in
            self?.author.inspectAuthor() == true
          })
          if row.authorSourceNavigable {
            let rawOpenSource = String(localized: "native.chat.messageAuthor.source", bundle: .lody)
            let openSourceBase = rawOpenSource == "native.chat.messageAuthor.source" ? "Open source conversation" : rawOpenSource
            let openSourceTitle = row.authorSourceTitle.isEmpty
              ? openSourceBase
              : openSourceBase + ": " + row.authorSourceTitle
            actions.append(UIAccessibilityCustomAction(name: openSourceTitle) { [weak self] _ in
              self?.author.openSourceSession() == true
            })
          }
        }
      }
      if canEdit?() == true {
        actions.append(UIAccessibilityCustomAction(name: String(localized: "native.chat.editAction", bundle: .lody)) { [weak self] _ in
          guard self?.canEdit?() == true else { return false }
          self?.onEdit?()
          return true
        })
      }
      return actions.isEmpty ? nil : actions
    }
    set {}
  }
  var onToggle: (() -> Void)?
  var onActivate: (() -> Void)?
  var expanded = false
  var expandable = false
  private var displayActive = true
  private var markReady = false
  /// The summary's text, to place its chevron right after it.
  private var shownText = NSAttributedString()
  override init(frame: CGRect) {
    super.init(frame: frame)
    bubble.backgroundColor = .lodyUserBubble
    contentView.addSubview(messageContent)
    messageContent.disclosure.addAction(UIAction { [weak self] _ in self?.onToggle?() }, for: .touchUpInside)
    contentView.addSubview(icon)
    icon.contentMode = .center
    processTree.fillColor = nil
    processTree.lineWidth = 1
    processTree.lineCap = .round
    contentView.layer.addSublayer(processTree)
    processDetail.numberOfLines = 1
    processDetail.lineBreakMode = .byTruncatingTail
    processChevron.contentMode = .center
    processChevron.tintColor = .lodyTertiary
    processChevron.image = UIImage(
      systemName: "chevron.right",
      withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
    )
    for view in [processGlyph, processDetail, processChevron] as [UIView] {
      view.isAccessibilityElement = false
      view.isUserInteractionEnabled = false
      view.isHidden = true
      contentView.addSubview(view)
    }
    author.install(in: contentView)
    isAccessibilityElement = true
    contentView.addInteraction(UIContextMenuInteraction(delegate: self))
  }

  private static func containsChipAttributes(in text: NSAttributedString) -> Bool {
    guard text.length > 0 else { return false }
    var found = false
    let full = NSRange(location: 0, length: text.length)
    text.enumerateAttribute(.lodyReferenceChip, in: full) { value, _, stop in
      if value != nil { found = true; stop.pointee = true }
    }
    if found { return true }
    text.enumerateAttribute(.lodyQuoteBar, in: full) { value, _, stop in
      if value != nil { found = true; stop.pointee = true }
    }
    return found
  }

  /// Web's user-turn header: a check once the agent picked the turn up, an open circle before.
  private func applyAuthor(_ row: ChatRow) {
    var shown = row
    if row.kind != "user" { shown.author = "" }
    accessibilityValue = author.apply(shown)
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
  func configure(_ row: ChatRow, text: NSAttributedString, hasChipDecorations: Bool? = nil) {
    if contentView.alpha != 1 { contentView.alpha = 1 }
    let clip = row.kind == "delivery"
    if clipsToBounds != clip { clipsToBounds = clip }
    let sameRow = self.row?.id == row.id
    let previousSymbol = self.row?.symbol ?? ""
    if row.kind != "duration" {
      label.setText(text, animate: row.streaming, reset: !sameRow)
    }
    shownText = text
    self.row = row
    if row.kind == "user" {
      if let hasChipDecorations {
        messageContent.hasChipDecorations = hasChipDecorations
      } else {
        messageContent.hasChipDecorations = !row.references.isEmpty || Self.containsChipAttributes(in: text)
      }
      ChatSendHandoff.hold(id: row.entryID, target: messageContent)
    } else {
      messageContent.hasChipDecorations = false
      if messageContent.isHidden { messageContent.isHidden = false }
    }
    let hideBubble = row.kind != "user"
    if bubble.isHidden != hideBubble { bubble.isHidden = hideBubble }
    applyLeadingMark(for: row, previousSymbol: previousSymbol, sameRow: sameRow)
    applyProcess(row)
    applyAuthor(row)
    accessibilityIdentifier = row.id
    accessibilityLabel = row.kind == "duration"
      ? [row.text, row.detail].filter { !$0.isEmpty }.joined(separator: ", ")
      : text.string.replacingOccurrences(of: "\u{FFFC}", with: "")
    accessibilityTraits = row.actionable ? .button : .staticText
    accessibilityHint = hint(for: row)
    let process = row.kind == "summary"
    let hideLabel = process || row.kind == "duration"
    if label.isHidden != hideLabel { label.isHidden = hideLabel }
    if process {
      let host = numericText
      host.isHidden = false
      host.setDisplayActive(displayActive)
      host.apply(text: text, animated: sameRow, shines: row.running)
    } else if let host = messageContent.numericTextIfLoaded {
      host.isHidden = true
      host.reset()
    }
    label.setShine(!hideLabel && displayActive && row.running)
    setNeedsLayout()
  }

  func setDisplayActive(_ active: Bool) {
    guard displayActive != active else { return }
    displayActive = active
    messageContent.numericTextIfLoaded?.setDisplayActive(active)
    processTitle?.setDisplayActive(active)
    label.setShine(!label.isHidden && active && row?.running == true)
  }

  func updateDuration(_ row: ChatRow) {
    guard self.row?.id == row.id, row.kind == "duration" else { return }
    self.row = row
    applyProcessTitle(row)
    accessibilityLabel = [row.text, row.detail].filter { !$0.isEmpty }.joined(separator: ", ")
    setNeedsLayout()
  }
  override func accessibilityActivate() -> Bool {
    if !contentView.isUserInteractionEnabled {
      onActivate?()
      return true
    }
    if expandable { onToggle?(); return true }
    guard row?.actionable == true else { return super.accessibilityActivate() }
    onActivate?()
    return true
  }

  override func prepareForReuse() {
    super.prepareForReuse()
    displayActive = true
    ChatQuoteHighlightLayer.clear(from: contentView)
    markReady = false
    icon.cancelMarkEffects()
    processTitle?.setShine(false)
    label.setShine(false)
    label.isHidden = false
    if let host = messageContent.numericTextIfLoaded {
      host.setDisplayActive(true)
      host.reset()
      host.isHidden = true
    }
    if processTree.path != nil { processTree.path = nil }
    processChevron.transform = .identity
    label.onLink = nil
    author.onInspectAuthor = nil
    author.onOpenSourceSession = nil
  }

  private func applyProcess(_ row: ChatRow) {
    let rail = row.kind == "duration"
    processGlyph.isHidden = !rail || !row.attention
    processDetail.isHidden = !rail || row.detail.isEmpty
    processChevron.isHidden = !(row.actionable && (rail || row.kind == "summary" || row.kind == "tool_call"))
    icon.isHidden = rail
    // The disclosure turns down when the work or thought is open, with the list's own motion.
    let turn: CGAffineTransform
    if (rail || row.kind == "summary") && row.disclosed {
      turn = CGAffineTransform(rotationAngle: .pi / 2)
    } else {
      turn = .identity
    }
    if processChevron.transform != turn {
      if window != nil && !UIAccessibility.isReduceMotionEnabled {
        UIView.animate(withDuration: 0.28, delay: 0, usingSpringWithDamping: 0.9, initialSpringVelocity: 0, options: [.beginFromCurrentState]) {
          self.processChevron.transform = turn
        }
      } else {
        processChevron.transform = turn
      }
    }
    guard rail else {
      processTitle?.setShine(false)
      processTitle?.isHidden = true
      processTree.path = nil
      return
    }
    processGlyph.kind = Self.glyphKind(row)
    applyProcessTitle(row)
    processDetail.font = Self.detailFont(traitCollection)
    processDetail.textColor = .lodySecondary
    processDetail.text = row.detail
  }

  static func glyphKind(_ row: ChatRow) -> LodyStatusGlyph.Kind {
    if row.attention { return .attention }
    return row.running ? .live : .done
  }

  private func applyProcessTitle(_ row: ChatRow) {
    let title: ChatFadeLabelView
    if let processTitle {
      title = processTitle
    } else {
      title = ChatFadeLabelView()
      title.isAccessibilityElement = false
      title.isUserInteractionEnabled = false
      contentView.addSubview(title)
      processTitle = title
    }
    let paragraph = NSMutableParagraphStyle()
    paragraph.lineBreakMode = .byTruncatingTail
    title.attributedText = NSAttributedString(string: row.text, attributes: [
      .font: LodyDesign.mono(12, compatibleWith: traitCollection),
      .foregroundColor: UIColor.lodySecondary,
      .paragraphStyle: paragraph,
    ])
    if title.isHidden { title.isHidden = false }
    title.setDisplayActive(displayActive)
    title.setShine(row.running)
  }

  private static func detailFont(_ traits: UITraitCollection) -> UIFont {
    LodyDesign.font(.footnote, size: 12.5, compatibleWith: traits)
  }

  private static func processLines(_ row: ChatRow, traits: UITraitCollection) -> (title: CGFloat, detail: CGFloat) {
    let font = LodyDesign.mono(12, compatibleWith: traits)
    let title = ceil(font.lineHeight)
    let detail = row.detail.isEmpty ? 0 : ceil(detailFont(traits).lineHeight) + 2
    return (title, detail)
  }

  static func processHeight(for row: ChatRow, width: CGFloat, traits: UITraitCollection) -> CGFloat {
    let lines = processLines(row, traits: traits)
    if lines.detail == 0 { return max(44, lines.title + 16) + ChatRowPadding.durationLead }
    return max(LodyDesign.Rail.primaryHeight, lines.title + lines.detail + 16) + ChatRowPadding.durationLead
  }

  private static let chevronSlot: CGFloat = 24
  private static var railCenter: CGFloat { LodyDesign.Rail.center - ChatReadingColumn.cellMargin }

  private func layoutProcess(_ row: ChatRow, width: CGFloat) {
    guard let processTitle else { return }
    let height = contentView.bounds.height
    let lines = Self.processLines(row, traits: traitCollection)
    let x = processGlyph.isHidden ? 0 : LodyDesign.Rail.text - ChatReadingColumn.cellMargin
    let textWidth = max(1, width - x - (processChevron.isHidden ? 0 : Self.chevronSlot))
    // Text sits low in the row: the room above parts it from the user's message, and the reply
    // follows close below.
    let top = max(0, floor(height - lines.title - lines.detail - ChatRowPadding.durationTextBottom))
    processTitle.frame = CGRect(x: x, y: top, width: textWidth, height: lines.title)
    processDetail.frame = CGRect(x: x, y: processTitle.frame.maxY + 2, width: textWidth, height: lines.detail - 2)
    let glyph = LodyDesign.Rail.glyph
    processGlyph.frame = CGRect(x: Self.railCenter - glyph / 2, y: processTitle.frame.midY - glyph / 2, width: glyph, height: glyph)
    // The chevron follows the title ("Worked for 2m ›"), as process summaries do.
    let titleUsed = processTitle.attributedText.boundingRect(
      with: CGSize(width: textWidth, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil
    ).width
    processChevron.bounds = CGRect(x: 0, y: 0, width: 16, height: 16)
    processChevron.center = CGPoint(x: min(width - 16, x + ceil(titleUsed) + 2) + 8, y: processTitle.frame.midY)
    if row.treeDown && !processGlyph.isHidden {
      let path = UIBezierPath()
      path.move(to: CGPoint(x: Self.railCenter, y: processGlyph.frame.maxY + 3))
      path.addLine(to: CGPoint(x: Self.railCenter, y: height))
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      processTree.frame = contentView.bounds
      processTree.strokeColor = UIColor.lodyRail.resolvedColor(with: traitCollection).cgColor
      processTree.path = path.cgPath
      CATransaction.commit()
    } else if processTree.path != nil {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      processTree.path = nil
      CATransaction.commit()
    }
  }

  private func applyLeadingMark(for row: ChatRow, previousSymbol: String, sameRow: Bool) {
    let image = row.symbol.isEmpty
      ? nil
      : UIImage(systemName: row.symbol, withConfiguration: Self.iconSymbolConfiguration(for: row))
    let tint = chromeColor(for: row)
    icon.contentMode = row.kind == "tool_call" ? .scaleAspectFit : .center
    let animated = markReady
      && sameRow
      && window != nil
      && !UIAccessibility.isReduceMotionEnabled
      && !previousSymbol.isEmpty
      && !row.symbol.isEmpty
      && previousSymbol != row.symbol
    markReady = true
    if animated, let image {
      icon.setMark(image, animated: true)
      UIView.animate(
        withDuration: 0.22,
        delay: 0,
        options: [.beginFromCurrentState, .curveEaseInOut, .allowUserInteraction]
      ) {
        self.icon.tintColor = tint
      }
      return
    }
    if !sameRow || previousSymbol != row.symbol {
      icon.setMark(image, animated: false)
    }
    icon.tintColor = tint
  }
  private func contextMenu(for row: ChatRow) -> UIMenu {
    var actions = [UIAction(title: String(localized: "native.chat.copy", bundle: .lody), image: UIImage(systemName: "doc.on.doc")) { _ in
      UIPasteboard.general.setMessageMarkdown(row.copiedText)
    }]
    if canEdit?() == true {
      let edit = onEdit
      let canEdit = canEdit
      actions.append(UIAction(title: String(localized: "native.chat.editAction", bundle: .lody), image: UIImage(systemName: "pencil")) { _ in
        guard canEdit?() == true else { return }
        edit?()
      })
    }
    return UIMenu(children: actions)
  }

  func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
    guard let row, row.kind == "user" || row.kind == "text", messageContent.frame.contains(location) else { return nil }
    onInteraction?()
    return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
      self?.contextMenu(for: row)
    }
  }

  func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                             previewForHighlightingMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
    contextPreview()
  }

  func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                             previewForDismissingMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
    contextPreview()
  }

  private func contextPreview() -> UITargetedPreview? {
    let parameters = UIPreviewParameters()
    let bubbled = row?.kind == "user"
    parameters.backgroundColor = .clear
    parameters.visiblePath = UIBezierPath(
      roundedRect: messageContent.bounds,
      cornerRadius: bubbled ? ChatMessageContent.bubbleRadius : 8
    )
    return UITargetedPreview(view: messageContent, parameters: parameters)
  }

  static func messageFont(for row: ChatRow, compatibleWith traits: UITraitCollection) -> UIFont {
    let sizes: [String: CGFloat] = ["user": 17, "summary": 12.5]
    let font = UIFont.dynamic(of: sizes[row.kind] ?? 13, compatibleWith: traits)
    if row.kind == "duration" || row.kind == "summary" {
      return font.withTabularNumbers()
    }
    return font
  }

  /// A process summary row's height: compact, since runs of them stack between paragraphs.
  static let summaryHeight: CGFloat = 32

  static func userBubbleTop(for row: ChatRow) -> CGFloat {
    ChatRowPadding.content + (row.author.isEmpty ? 0 : authorHeader)
  }

  static func rowExtra(for row: ChatRow, previousKind: String? = nil) -> CGFloat {
    if row.kind == "delivery" { return 0 }
    if row.kind == "user" { return userBubbleTop(for: row) + 12 }
    if row.kind == "duration" { return ChatRowPadding.content + ChatRowPadding.durationBottom }
    return ChatRowPadding.top(kind: row.kind, previousKind: previousKind) + ChatRowPadding.content
  }

  static func leading(_ row: ChatRow) -> CGFloat {
    switch row.kind {
    case "text", "user", "duration", "delivery": return 0
    // Inline expanded thoughts align with their disclosure label; sheet rows keep the brain gutter.
    case "thought": return row.symbol.isEmpty ? 0 : 24
    // A process summary starts at the text edge; only a warning mark keeps the rail inset.
    case "summary": return row.symbol.isEmpty ? 0 : LodyDesign.Rail.text - ChatReadingColumn.cellMargin
    default: return 24
    }
  }
  static func iconSymbolConfiguration(for row: ChatRow) -> UIImage.SymbolConfiguration {
    if row.kind == "summary" {
      if row.attention {
        return UIImage.SymbolConfiguration(pointSize: 8, weight: .bold)
      }
      return UIImage.SymbolConfiguration(pointSize: 6)
    }
    if row.kind == "thought" {
      return UIImage.SymbolConfiguration(pointSize: 13, weight: .regular, scale: .small)
    }
    return UIImage.SymbolConfiguration(pointSize: 13)
  }
  static func iconFrame(for row: ChatRow, textY: CGFloat, textHeight: CGFloat) -> CGRect {
    if row.kind == "summary" {
      let size: CGFloat = 8
      return CGRect(x: railCenter - size / 2, y: textY + (textHeight - size) / 2, width: size, height: size)
    }
    if row.kind == "tool_call" {
      let size = toolGlyphSize
      return CGRect(x: 2 + (20 - size) / 2, y: textY + (min(textHeight, 20) - size) / 2, width: size, height: size)
    }
    return CGRect(x: 2, y: textY, width: 20, height: min(textHeight, 20))
  }
  static let toolGlyphSize: CGFloat = 15
  static func textWidth(_ row: ChatRow, width: CGFloat) -> CGFloat {
    if row.kind == "user" { return max(1, width - 26 - avatarSlot) }
    if row.kind == "delivery" { return max(1, width - avatarSlot) }
    if (row.kind == "summary" || row.kind == "tool_call") && row.actionable { return max(1, width - leading(row) - chevronSlot) }
    return max(1, width - leading(row))
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard let row else { return }
    let width = contentView.bounds.width
    if row.kind == "duration" {
      isAccessibilityElement = true
      label.isAccessibilityElement = false
      expandable = false
      messageContent.expandable = false
      messageContent.disclosure.isHidden = true
      accessibilityValue = nil
      messageContent.frame = contentView.bounds
      layoutProcess(row, width: width)
      return
    }
    if row.kind == "user" {
      let textW = width - 26 - Self.avatarSlot
      let size = label.sizeThatFits(CGSize(width: textW, height: .greatestFiniteMagnitude))
      let metrics = ChatMessageContent.collapsedMetrics(label: label, width: textW)
      let collapsedHeight = metrics.limit
      expandable = metrics.expandable
      messageContent.expandable = expandable
      messageContent.expanded = expanded
      isAccessibilityElement = true
      label.isAccessibilityElement = false
      label.accessibilityLabel = row.text
      messageContent.disclosure.accessibilityIdentifier = row.id + ":collapse"
      messageContent.disclosure.isUserInteractionEnabled = expanded
      messageContent.disclosure.isAccessibilityElement = false
      accessibilityTraits = expandable ? .button : .staticText
      if expandable {
        let disclosureKey = expanded ? "native.chat.message.collapse" : "native.chat.message.expand"
        accessibilityValue = String(localized: String.LocalizationValue(disclosureKey), bundle: .lody)
      }
      let height = ChatMessageContent.height(textHeight: size.height, limit: collapsedHeight, expanded: expanded)
      let bubbleWidth = expandable ? width - Self.avatarSlot : size.width + 26
      // Every bubble of a turn leaves the avatar column free; the first also has the header.
      let bubbleRight = width - Self.avatarSlot
      messageContent.frame = CGRect(x: bubbleRight - bubbleWidth, y: Self.userBubbleTop(for: row), width: bubbleWidth, height: height)
      author.layout(width: width, top: ChatRowPadding.content)
      messageContent.setNeedsLayout()
      messageContent.layoutIfNeeded()
    } else {
      isAccessibilityElement = true
      label.isAccessibilityElement = false
      expandable = false
      messageContent.expandable = false
      messageContent.disclosure.isHidden = true
      if label.layer.mask != nil { label.layer.mask = nil }
      accessibilityValue = nil
      messageContent.frame = contentView.bounds
      messageContent.layoutIfNeeded()
      let inset = Self.leading(row)
      let textWidth = Self.textWidth(row, width: width)
      let fitted = label.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height
      let height: CGFloat
      if row.kind == "delivery" {
        height = max(Self.messageFont(for: row, compatibleWith: traitCollection).lineHeight, fitted)
      } else {
        height = fitted
      }
      let y: CGFloat
      if row.kind == "delivery" {
        y = 0
      } else if row.kind == "text" || row.kind == "thought" {
        y = ChatRowPadding.content
      } else {
        y = max(ChatRowPadding.content, (bounds.height - height) / 2)
      }
      label.frame = CGRect(x: inset, y: y, width: textWidth, height: height)
      messageContent.numericTextIfLoaded?.frame = label.frame
      let markHeight = row.kind == "summary"
        ? (label.lineAdvances(width: textWidth).first ?? height)
        : height
      icon.frame = Self.iconFrame(for: row, textY: y, textHeight: markHeight)
      // A process summary's chevron follows its text ("Ran 2 commands ›"), not the row's edge.
      var chevronX = width - 16
      if row.kind == "summary" {
        let used = shownText.boundingRect(
          with: CGSize(width: textWidth, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil
        ).width
        chevronX = min(width - 16, inset + ceil(used) + 2)
      }
      processChevron.bounds = CGRect(x: 0, y: 0, width: 16, height: 16)
      processChevron.center = CGPoint(x: chevronX + 8, y: icon.frame.midY)
    }
  }

  override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
    super.traitCollectionDidChange(previousTraitCollection)
    guard previousTraitCollection?.userInterfaceStyle != traitCollection.userInterfaceStyle else { return }
    bubble.backgroundColor = .lodyUserBubble
  }
}

private func chromeColor(for row: ChatRow) -> UIColor {
  if row.kind == "chat_failed" { return .systemRed }
  // No warning orange in a conversation: a failed or waiting step says so in its own words.
  if row.attention { return .secondaryLabel }
  if row.kind == "changes" || row.kind == "file" || (row.kind == "summary" && row.running) { return .lodyAccent }
  return .secondaryLabel
}

private func hint(for row: ChatRow) -> String? {
  if row.id == row.entryID + ":pending" {
    return row.actionable ? String(localized: "native.chat.row.resend", bundle: .lody) : nil
  }
  switch row.kind {
  case "chat_failed": return String(localized: "native.chat.error.view", bundle: .lody)
  case "file": return String(localized: "native.attachment.preview.hint", bundle: .lody)
  case "duration":
    guard row.actionable else { return nil }
    if row.processStartID == "__work__" {
      return String(localized: String.LocalizationValue(row.disclosed ? "native.chat.message.collapse" : "native.chat.message.expand"), bundle: .lody)
    }
    return String(localized: "native.chat.row.openProcess", bundle: .lody)
  case "summary":
    if row.processStartID == "__thought__" {
      return String(localized: String.LocalizationValue(row.disclosed ? "native.chat.message.collapse" : "native.chat.message.expand"), bundle: .lody)
    }
    return String(localized: "native.chat.row.openProcess", bundle: .lody)
  case "changes": return String(localized: "native.chat.row.openChanges", bundle: .lody)
  default: return nil
  }
}
