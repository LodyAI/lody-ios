import LodyDesignSystem
import UIKit

@MainActor
final class PullRequestOverviewHeaderView: UICollectionReusableView {
  static let reuseId = "PullRequestOverviewHeaderView"

  private let iconView = UIImageView()
  private let titleLabel = UILabel()
  private let countLabel = UILabel()
  private let separator = UIView()

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = LodyUIColor.bgBase

    iconView.contentMode = .scaleAspectFit
    iconView.tintColor = LodyUIColor.iconSecondary
    iconView.translatesAutoresizingMaskIntoConstraints = false

    titleLabel.font = LodyTextStyle.subhead.uiFont
    titleLabel.textColor = LodyUIColor.textPrimary
    titleLabel.adjustsFontForContentSizeCategory = true
    titleLabel.lineBreakMode = .byTruncatingMiddle
    titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    countLabel.font = LodyTextStyle.caption.uiFont
    countLabel.textColor = LodyUIColor.textSecondary
    countLabel.adjustsFontForContentSizeCategory = true
    countLabel.setContentHuggingPriority(.required, for: .horizontal)
    countLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

    let row = UIStackView(arrangedSubviews: [iconView, titleLabel, countLabel])
    row.axis = .horizontal
    row.alignment = .center
    row.spacing = LodySpacing.sm
    row.translatesAutoresizingMaskIntoConstraints = false
    addSubview(row)

    separator.backgroundColor = LodyUIColor.borderSubtle
    separator.translatesAutoresizingMaskIntoConstraints = false
    addSubview(separator)

    NSLayoutConstraint.activate([
      iconView.widthAnchor.constraint(equalToConstant: LodyIconSize.sm),
      iconView.heightAnchor.constraint(equalToConstant: LodyIconSize.sm),
      row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: LodyLayout.listEdgeX),
      row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -LodyLayout.listEdgeX),
      row.topAnchor.constraint(equalTo: topAnchor, constant: LodySpacing.sm),
      row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -LodySpacing.sm),
      separator.leadingAnchor.constraint(equalTo: leadingAnchor, constant: LodyLayout.listEdgeX),
      separator.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -LodyLayout.listEdgeX),
      separator.bottomAnchor.constraint(equalTo: bottomAnchor),
      separator.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func configure(group: PullRequestOverviewGroup) {
    let icon: LodyIcon = group.provider == .gitlab ? .gitlab : .github
    iconView.image = icon.uiImage?.withRenderingMode(.alwaysTemplate)
    titleLabel.text = group.repoFullName

    var parts: [String] = []
    if group.openCount > 0 {
      parts.append(String.localizedStringWithFormat(
        String(localized: "prs.repo.openCount", bundle: .lody),
        group.openCount
      ))
    } else {
      parts.append(String(group.items.count))
    }
    if group.attentionCount > 0 {
      parts.append(String.localizedStringWithFormat(
        String(localized: "prs.repo.attentionCount", bundle: .lody),
        group.attentionCount
      ))
      countLabel.textColor = LodyUIColor.warningOnSubtle
    } else {
      countLabel.textColor = LodyUIColor.textSecondary
    }
    countLabel.text = parts.joined(separator: " · ")
    accessibilityIdentifier = "prs-section:\(group.repoKey)"
  }
}

@MainActor
final class PullRequestOverviewCell: UICollectionViewListCell {
  struct Actions {
    var onOpenSession: (String) -> Void
    var onShowAllSessions: (PullRequestOverviewItem) -> Void
    var onStartConversation: (PullRequestOverviewItem) -> Void
    var onArchiveSessions: (PullRequestOverviewItem) -> Void
  }

  private let iconView = UIImageView()
  private let titleLabel = UILabel()
  private let timeLabel = UILabel()
  private let metaLabel = UILabel()
  private let badgesStack = UIStackView()
  private let actionRow = UIStackView()
  private let separator = UIView()

  private var currentItem: PullRequestOverviewItem?
  private var currentActions: Actions?
  private var lastIconKey = ""

  override init(frame: CGRect) {
    super.init(frame: frame)
    setupViews()
    lodyObserveTraitChanges([.userInterfaceStyle, .displayScale]) { (cell: PullRequestOverviewCell, _: UITraitCollection) in
      cell.refreshIcon()
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  private func setupViews() {
    configurationUpdateHandler = { cell, state in
      var background = UIBackgroundConfiguration.clear()
      if state.isHighlighted || state.isSelected {
        background.backgroundColor = LodyUIColor.fillPressed
      } else {
        background.backgroundColor = .clear
      }
      cell.backgroundConfiguration = background
    }

    // LodyPullRequestIcon.uiImage uses an 18-unit canvas for a 16-unit box so CI badges overhang cleanly.
    iconView.contentMode = .topLeft
    iconView.clipsToBounds = false
    iconView.translatesAutoresizingMaskIntoConstraints = false

    titleLabel.font = LodyTextStyle.bodyEmphasis.uiFont
    titleLabel.textColor = LodyUIColor.textPrimary
    titleLabel.numberOfLines = 2
    titleLabel.adjustsFontForContentSizeCategory = true
    titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    timeLabel.font = LodyTextStyle.footnote.uiFont
    timeLabel.textColor = LodyUIColor.textTertiary
    timeLabel.adjustsFontForContentSizeCategory = true
    timeLabel.setContentHuggingPriority(.required, for: .horizontal)
    timeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

    let titleRow = UIStackView(arrangedSubviews: [titleLabel, timeLabel])
    titleRow.axis = .horizontal
    titleRow.alignment = .firstBaseline
    titleRow.spacing = LodySpacing.sm

    metaLabel.font = LodyTextStyle.footnote.uiFont
    metaLabel.textColor = LodyUIColor.textSecondary
    metaLabel.numberOfLines = 1
    metaLabel.lineBreakMode = .byTruncatingTail
    metaLabel.adjustsFontForContentSizeCategory = true

    badgesStack.axis = .horizontal
    badgesStack.alignment = .center
    badgesStack.spacing = LodySpacing.xs
    badgesStack.distribution = .fill

    actionRow.axis = .horizontal
    actionRow.alignment = .center
    actionRow.spacing = LodySpacing.sm
    actionRow.distribution = .fill

    let contentStack = UIStackView(arrangedSubviews: [titleRow, metaLabel, badgesStack, actionRow])
    contentStack.axis = .vertical
    contentStack.alignment = .fill
    contentStack.spacing = 6
    contentStack.translatesAutoresizingMaskIntoConstraints = false

    contentView.addSubview(iconView)
    contentView.addSubview(contentStack)

    separator.backgroundColor = LodyUIColor.borderSubtle
    separator.translatesAutoresizingMaskIntoConstraints = false
    contentView.addSubview(separator)

    NSLayoutConstraint.activate([
      iconView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: LodyLayout.listEdgeX),
      iconView.topAnchor.constraint(equalTo: contentView.topAnchor, constant: LodySpacing.md + 2),
      iconView.widthAnchor.constraint(equalToConstant: 20),
      iconView.heightAnchor.constraint(equalToConstant: 20),

      contentStack.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: LodySpacing.md),
      contentStack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -LodyLayout.listEdgeX),
      contentStack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: LodySpacing.md),
      contentStack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -LodySpacing.md),

      separator.leadingAnchor.constraint(equalTo: contentStack.leadingAnchor),
      separator.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -LodyLayout.listEdgeX),
      separator.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
      separator.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale),
    ])
  }

  func configure(
    item: PullRequestOverviewItem,
    showRepoName: Bool,
    nowMs: Double,
    archiving: Bool,
    actions: Actions
  ) {
    currentItem = item
    currentActions = actions
    refreshIcon()

    titleLabel.text = item.title
    if item.updatedAtMs > 0 {
      timeLabel.text = LodyRelativeTime.compact(item.updatedAtMs, now: nowMs)
      timeLabel.isHidden = false
    } else {
      timeLabel.text = nil
      timeLabel.isHidden = true
    }

    metaLabel.attributedText = buildMetaLine(item: item, showRepoName: showRepoName)
    rebuildBadges(for: item)
    rebuildActions(for: item, archiving: archiving)

    accessibilityIdentifier = "prs-row:\(item.key)"
    accessibilityLabel = "\(item.title), \(item.formattedNumber), \(item.repoFullName)"
  }

  private func refreshIcon() {
    guard let item = currentItem else { return }
    let key = "\(item.displayStatus.rawValue)|\(item.ci ?? "")|\(traitCollection.userInterfaceStyle.rawValue)|\(Int(round(traitCollection.displayScale * 10)))"
    guard key != lastIconKey else { return }
    lastIconKey = key
    iconView.image = LodyPullRequestIcon.uiImage(
      status: item.displayStatus.rawValue,
      ci: item.ci,
      size: 18,
      traits: traitCollection
    )
  }

  private func buildMetaLine(item: PullRequestOverviewItem, showRepoName: Bool) -> NSAttributedString {
    let baseAttrs: [NSAttributedString.Key: Any] = [
      .font: LodyTextStyle.footnote.uiFont,
      .foregroundColor: LodyUIColor.textSecondary,
    ]
    let out = NSMutableAttributedString()

    func appendPart(_ text: String, color: UIColor? = nil, mono: Bool = false) {
      if out.length > 0 {
        out.append(NSAttributedString(string: " · ", attributes: baseAttrs))
      }
      var attrs = baseAttrs
      if let color { attrs[.foregroundColor] = color }
      if mono { attrs[.font] = LodyTextStyle.codeSmall.uiFont }
      out.append(NSAttributedString(string: text, attributes: attrs))
    }

    appendPart(item.formattedNumber, mono: true)
    if showRepoName {
      appendPart(item.repoFullName)
    }
    if let head = item.headRefName, !head.isEmpty {
      if let base = item.baseRefName, !base.isEmpty {
        appendPart("\(head) → \(base)", mono: true)
      } else {
        appendPart(head, mono: true)
      }
    }
    if let author = item.authorLogin, !author.isEmpty {
      appendPart("@\(author)")
    }
    if let add = item.additions, let del = item.deletions {
      if out.length > 0 {
        out.append(NSAttributedString(string: " · ", attributes: baseAttrs))
      }
      out.append(NSAttributedString(string: "+\(add)", attributes: [
        .font: LodyTextStyle.codeSmall.uiFont,
        .foregroundColor: LodyUIColor.diffAddedText,
      ]))
      out.append(NSAttributedString(string: " ", attributes: baseAttrs))
      out.append(NSAttributedString(string: "−\(del)", attributes: [
        .font: LodyTextStyle.codeSmall.uiFont,
        .foregroundColor: LodyUIColor.diffRemovedText,
      ]))
    }
    if let comments = item.commentCount, comments > 0 {
      appendPart(String.localizedStringWithFormat(
        String(localized: "prs.meta.comments", bundle: .lody),
        comments
      ))
    }
    return out
  }

  private func rebuildBadges(for item: PullRequestOverviewItem) {
    for sub in badgesStack.arrangedSubviews {
      badgesStack.removeArrangedSubview(sub)
      sub.removeFromSuperview()
    }

    var specs: [(text: String, bg: UIColor, fg: UIColor)] = []
    if item.settledButUnmerged {
      let label = item.allLinkedArchived
        ? String(localized: "prs.badge.archivedUnmerged", bundle: .lody)
        : String(localized: "prs.badge.settledUnmerged", bundle: .lody)
      specs.append((label, LodyUIColor.warningSubtle, LodyUIColor.warningOnSubtle))
    }
    if item.displayStatus.isOpenLike {
      if item.merge == "d" {
        specs.append((
          String(localized: "prs.badge.conflicts", bundle: .lody),
          LodyUIColor.dangerSubtle,
          LodyUIColor.dangerOnSubtle
        ))
      }
      if item.reviewDecision == .changesRequested {
        specs.append((
          String(localized: "prs.badge.changesRequested", bundle: .lody),
          LodyUIColor.dangerSubtle,
          LodyUIColor.dangerOnSubtle
        ))
      } else if item.reviewDecision == .approved {
        specs.append((
          String(localized: "prs.badge.approved", bundle: .lody),
          LodyUIColor.successSubtle,
          LodyUIColor.successOnSubtle
        ))
      }
      if item.displayStatus == .queued {
        specs.append((
          String(localized: "prs.badge.queued", bundle: .lody),
          LodyUIColor.warningSubtle,
          LodyUIColor.warningOnSubtle
        ))
      } else if item.displayStatus == .draft {
        specs.append((
          String(localized: "prs.badge.draft", bundle: .lody),
          LodyUIColor.fillSecondary,
          LodyUIColor.textSecondary
        ))
      } else if item.merge == "c" && (item.ci == nil || item.ci == "s") {
        specs.append((
          String(localized: "prs.badge.ready", bundle: .lody),
          LodyUIColor.successSubtle,
          LodyUIColor.successOnSubtle
        ))
      }
      if item.ci == "f" || item.ci == "e" {
        specs.append((
          String(localized: "prs.badge.ciFailed", bundle: .lody),
          LodyUIColor.dangerSubtle,
          LodyUIColor.dangerOnSubtle
        ))
      } else if item.ci == "p" {
        specs.append((
          String(localized: "prs.badge.ciPending", bundle: .lody),
          LodyUIColor.warningSubtle,
          LodyUIColor.warningOnSubtle
        ))
      }
    }

    let capped = Array(specs.prefix(3))
    badgesStack.isHidden = capped.isEmpty
    guard !capped.isEmpty else { return }

    for spec in capped {
      badgesStack.addArrangedSubview(makeBadge(text: spec.text, background: spec.bg, foreground: spec.fg))
    }
    let spacer = UIView()
    spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
    badgesStack.addArrangedSubview(spacer)
  }

  private func makeBadge(text: String, background: UIColor, foreground: UIColor) -> UIView {
    let container = UIView()
    container.backgroundColor = background
    container.layer.cornerRadius = LodyRadius.sm
    container.layer.cornerCurve = .continuous

    let label = UILabel()
    label.text = text
    label.font = LodyTextStyle.caption.uiFont
    label.textColor = foreground
    label.adjustsFontForContentSizeCategory = true
    label.translatesAutoresizingMaskIntoConstraints = false
    container.addSubview(label)

    NSLayoutConstraint.activate([
      label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 6),
      label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -6),
      label.topAnchor.constraint(equalTo: container.topAnchor, constant: 2),
      label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -2),
    ])
    return container
  }

  private func rebuildActions(for item: PullRequestOverviewItem, archiving: Bool) {
    for sub in actionRow.arrangedSubviews {
      actionRow.removeArrangedSubview(sub)
      sub.removeFromSuperview()
    }

    if let primary = item.primarySession {
      let chip = makeSessionChip(session: primary)
      actionRow.addArrangedSubview(chip)
      let extraCount = item.linkedSessions.count - 1
      if extraCount > 0 {
        let moreButton = makeCapsuleButton(
          title: "+\(extraCount)",
          symbol: nil,
          foreground: LodyUIColor.textSecondary,
          background: LodyUIColor.fillSecondary,
          enabled: true
        ) { [weak self] in
          guard let self, let current = self.currentItem else { return }
          self.currentActions?.onShowAllSessions(current)
        }
        actionRow.addArrangedSubview(moreButton)
      }
    } else {
      let startButton = makeCapsuleButton(
        title: String(localized: "prs.action.startConversation", bundle: .lody),
        symbol: "plus.bubble",
        foreground: LodyUIColor.accentFg,
        background: LodyUIColor.accentSubtle,
        enabled: true
      ) { [weak self] in
        guard let self, let current = self.currentItem else { return }
        self.currentActions?.onStartConversation(current)
      }
      actionRow.addArrangedSubview(startButton)
    }

    if item.mergedWithActiveSessions {
      let titleKey = archiving ? "prs.action.archiving" : "prs.action.archiveChats"
      let archiveButton = makeCapsuleButton(
        title: String(localized: String.LocalizationValue(titleKey), bundle: .lody),
        symbol: "archivebox",
        foreground: LodyUIColor.textSecondary,
        background: LodyUIColor.fillSecondary,
        enabled: !archiving
      ) { [weak self] in
        guard let self, let current = self.currentItem else { return }
        self.currentActions?.onArchiveSessions(current)
      }
      actionRow.addArrangedSubview(archiveButton)
    }

    let spacer = UIView()
    spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
    actionRow.addArrangedSubview(spacer)
  }

  private func makeSessionChip(session: PullRequestOverviewLinkedSession) -> UIButton {
    var config = UIButton.Configuration.filled()
    config.baseBackgroundColor = LodyUIColor.fillSecondary
    config.baseForegroundColor = session.isArchived ? LodyUIColor.textTertiary : LodyUIColor.textPrimary
    config.cornerStyle = .capsule
    config.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 9, bottom: 5, trailing: 9)
    config.imagePadding = 6
    config.titleLineBreakMode = .byTruncatingTail
    config.title = session.title
    config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
      var out = incoming
      out.font = LodyTextStyle.caption.uiFont
      return out
    }
    let dotColor = Self.sessionDotColor(for: session.state)
    let dotConfig = UIImage.SymbolConfiguration(pointSize: 7, weight: .bold)
    config.image = UIImage(systemName: "circle.fill", withConfiguration: dotConfig)?
      .withTintColor(dotColor, renderingMode: .alwaysOriginal)

    let button = UIButton(configuration: config)
    button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    button.addAction(UIAction { [weak self] _ in
      self?.currentActions?.onOpenSession(session.sessionId)
    }, for: .primaryActionTriggered)
    return button
  }

  private func makeCapsuleButton(
    title: String,
    symbol: String?,
    foreground: UIColor,
    background: UIColor,
    enabled: Bool,
    action: @escaping () -> Void
  ) -> UIButton {
    var config = UIButton.Configuration.filled()
    config.baseBackgroundColor = background
    config.baseForegroundColor = foreground
    config.cornerStyle = .capsule
    config.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 9, bottom: 5, trailing: 9)
    config.imagePadding = 4
    config.title = title
    config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
      var out = incoming
      out.font = LodyTextStyle.caption.uiFont
      return out
    }
    if let symbol {
      let symConfig = UIImage.SymbolConfiguration(pointSize: 11, weight: .medium)
      config.image = UIImage(systemName: symbol, withConfiguration: symConfig)
    }
    let button = UIButton(configuration: config)
    button.isEnabled = enabled
    button.setContentHuggingPriority(.required, for: .horizontal)
    button.setContentCompressionResistancePriority(.required, for: .horizontal)
    button.addAction(UIAction { _ in action() }, for: .primaryActionTriggered)
    return button
  }

  private static func sessionDotColor(for state: PullRequestOverviewSessionState) -> UIColor {
    switch state {
    case .waiting: return LodyUIColor.stateWaiting
    case .working: return LodyUIColor.stateRunning
    case .failed: return LodyUIColor.stateFailed
    case .unread: return LodyUIColor.accentDefault
    case .focus: return LodyUIColor.stateDone
    case .later: return LodyUIColor.textSecondary
    case .settled: return LodyUIColor.stateIdle
    case .archived: return LodyUIColor.textTertiary
    }
  }
}
