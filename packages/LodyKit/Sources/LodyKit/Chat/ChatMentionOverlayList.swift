#if !LODY_SHARE_EXTENSION
import AnchoredOverlayKit
import UIKit

/// Pushed second level of the composer `+` overlay: one @ category (Agent Roles, prompt
/// shortcuts, skills or conversations) in the overlay kit's own rows (icon disc, title and a
/// secondary line) under a back row. Its rows are the docked @ panel's projection of the same
/// catalog (`ChatMentionPanel.rows`), and choosing one inserts the same chip at the caret.
@MainActor
final class ChatMentionOverlayList: UIView, OverlayContentSizing, UICollectionViewDelegate {
  let category: String
  var onBack: (() -> Void)?
  var onChoose: ((ChatMentionItem) -> Void)?

  /// Rows the page shows before it scrolls.
  private static let visibleRows: CGFloat = 6.5
  private let metrics: OverlayControlMetrics
  private let backButton = UIButton(type: .custom)
  private let separator = UIView()
  private var list: UICollectionView!
  private var data: UICollectionViewDiffableDataSource<Int, String>!
  private var rows: [String: ChatMentionItem] = [:]
  private var items: [ChatMentionItem] = []
  private var enabled = true
  private let empty = UILabel()

  init(category: String, metrics: OverlayControlMetrics = ChatAttachmentMenu.metrics) {
    self.category = category
    self.metrics = metrics
    super.init(frame: .zero)
    accessibilityIdentifier = "attachment-reference-" + category
    configureBackButton()
    separator.backgroundColor = .separator.withAlphaComponent(0.35)
    separator.isUserInteractionEnabled = false

    let size = NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .estimated(metrics.rowHeight))
    let group = NSCollectionLayoutGroup.vertical(layoutSize: size, subitems: [NSCollectionLayoutItem(layoutSize: size)])
    let section = NSCollectionLayoutSection(group: group)
    section.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 0, bottom: metrics.menuVerticalInset, trailing: 0)
    list = UICollectionView(frame: .zero, collectionViewLayout: UICollectionViewCompositionalLayout(section: section))
    list.backgroundColor = .clear
    list.keyboardDismissMode = .none
    list.contentInsetAdjustmentBehavior = .never
    list.alwaysBounceVertical = false
    list.delegate = self
    list.accessibilityIdentifier = "attachment-reference-list"
    let registration = UICollectionView.CellRegistration<ChatMentionOverlayCell, String> { [weak self] cell, _, id in
      guard let self, let item = self.rows[id] else { return }
      cell.configure(item, metrics: self.metrics, enabled: self.enabled)
    }
    data = UICollectionViewDiffableDataSource(collectionView: list) { collection, indexPath, id in
      collection.dequeueConfiguredReusableCell(using: registration, for: indexPath, item: id)
    }

    empty.text = String(localized: "native.chat.mention.empty", bundle: .lody)
    empty.font = .preferredFont(forTextStyle: .subheadline)
    empty.adjustsFontForContentSizeCategory = true
    empty.textColor = .secondaryLabel
    empty.textAlignment = .center
    empty.numberOfLines = 0
    empty.isHidden = true

    let views: [UIView] = [backButton, separator, list, empty]
    for view in views {
      view.translatesAutoresizingMaskIntoConstraints = false
      addSubview(view)
    }
    NSLayoutConstraint.activate([
      backButton.topAnchor.constraint(equalTo: topAnchor, constant: metrics.menuVerticalInset),
      backButton.leadingAnchor.constraint(equalTo: leadingAnchor),
      backButton.trailingAnchor.constraint(equalTo: trailingAnchor),
      backButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
      separator.topAnchor.constraint(equalTo: backButton.bottomAnchor),
      separator.leadingAnchor.constraint(equalTo: leadingAnchor),
      separator.trailingAnchor.constraint(equalTo: trailingAnchor),
      separator.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale),
      list.topAnchor.constraint(equalTo: separator.bottomAnchor),
      list.leadingAnchor.constraint(equalTo: leadingAnchor),
      list.trailingAnchor.constraint(equalTo: trailingAnchor),
      list.bottomAnchor.constraint(equalTo: bottomAnchor),
      empty.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 20),
      empty.leadingAnchor.constraint(equalTo: leadingAnchor, constant: metrics.menuSideInset),
      empty.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -metrics.menuSideInset),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  /// Shows the category's rows of `catalog`, unfiltered (the overlay has no query). Returns
  /// whether the row count changed, so the host can resize the overlay.
  @discardableResult
  func update(catalog: [ChatMentionItem], enabled: Bool) -> Bool {
    let next = ChatMentionPanel.rows(for: .category(category), catalog: catalog, query: "", scoped: nil)
    guard next != items || enabled != self.enabled || data.snapshot().numberOfSections == 0 else { return false }
    let resized = next.count != items.count
    items = next
    self.enabled = enabled
    rows = Dictionary(next.map { (Self.id($0), $0) }, uniquingKeysWith: { first, _ in first })
    var seen = Set<String>()
    // Diffable identifiers must be unique; the catalog can repeat a path.
    let ids = next.map(Self.id).filter { seen.insert($0).inserted }
    var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
    snapshot.appendSections([0])
    snapshot.appendItems(ids)
    snapshot.reconfigureItems(ids)
    data.apply(snapshot, animatingDifferences: false)
    empty.isHidden = !ids.isEmpty
    return resized
  }

  func overlayHeight(forWidth width: CGFloat) -> CGFloat {
    let header = metrics.menuVerticalInset + 44 + 1 / UIScreen.main.scale
    guard !items.isEmpty else {
      let text = empty.sizeThatFits(CGSize(width: max(1, width - metrics.menuSideInset * 2), height: .greatestFiniteMagnitude))
      return ceil(header + 20 + text.height + 24)
    }
    let rowsHeight = min(CGFloat(items.count), Self.visibleRows) * metrics.rowHeight
    return ceil(header + rowsHeight + metrics.menuVerticalInset)
  }

  private static func id(_ item: ChatMentionItem) -> String { item.path + "\n" + item.kind }

  private func configureBackButton() {
    let title = ChatMentionPanel.title(category)
    backButton.accessibilityLabel = String(localized: "native.chat.mention.back", bundle: .lody)
    backButton.accessibilityValue = title
    backButton.accessibilityIdentifier = "attachment-reference-back"
    backButton.configurationUpdateHandler = { button in
      button.alpha = button.isHighlighted ? 0.55 : 1
    }
    backButton.addAction(UIAction { [weak self] _ in self?.onBack?() }, for: .touchUpInside)

    let chevron = UIImageView(image: UIImage(systemName: "chevron.left"))
    chevron.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
    chevron.tintColor = .secondaryLabel
    chevron.contentMode = .center
    let label = UILabel()
    label.text = title
    label.font = .systemFont(ofSize: UIFont.preferredFont(forTextStyle: .body).pointSize, weight: .medium)
    label.adjustsFontForContentSizeCategory = true
    label.textColor = .label
    for view in [chevron, label] {
      view.translatesAutoresizingMaskIntoConstraints = false
      view.isUserInteractionEnabled = false
      backButton.addSubview(view)
    }
    NSLayoutConstraint.activate([
      chevron.leadingAnchor.constraint(equalTo: backButton.leadingAnchor, constant: metrics.menuSideInset),
      chevron.centerYAnchor.constraint(equalTo: backButton.centerYAnchor),
      chevron.widthAnchor.constraint(equalToConstant: 18),
      chevron.heightAnchor.constraint(equalToConstant: 18),
      label.leadingAnchor.constraint(equalTo: chevron.trailingAnchor, constant: 8),
      label.trailingAnchor.constraint(lessThanOrEqualTo: backButton.trailingAnchor, constant: -metrics.menuSideInset),
      label.centerYAnchor.constraint(equalTo: backButton.centerYAnchor),
    ])
  }

  func collectionView(_ collectionView: UICollectionView, shouldHighlightItemAt indexPath: IndexPath) -> Bool { enabled }

  func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool { enabled }

  func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
    collectionView.deselectItem(at: indexPath, animated: false)
    guard enabled, let id = data.itemIdentifier(for: indexPath), let item = rows[id] else { return }
    onChoose?(item)
  }
}

/// One reference row: the kit's icon disc (a Role's emoji, otherwise the kind's symbol), then
/// the row's title over one secondary line.
@MainActor
private final class ChatMentionOverlayCell: UICollectionViewCell {
  private var disc: ChatOverlayIconDisc?
  private let title = UILabel()
  private let detail = UILabel()
  private let text = UIStackView()

  override init(frame: CGRect) {
    super.init(frame: frame)
    isAccessibilityElement = true
    accessibilityTraits = .button
    title.font = .preferredFont(forTextStyle: .body)
    title.adjustsFontForContentSizeCategory = true
    title.textColor = .label
    title.lineBreakMode = .byTruncatingMiddle
    detail.font = .preferredFont(forTextStyle: .footnote)
    detail.adjustsFontForContentSizeCategory = true
    detail.textColor = .secondaryLabel
    detail.lineBreakMode = .byTruncatingTail
    text.axis = .vertical
    text.spacing = 2
    text.addArrangedSubview(title)
    text.addArrangedSubview(detail)
    text.isUserInteractionEnabled = false
    text.translatesAutoresizingMaskIntoConstraints = false
    contentView.addSubview(text)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override var isHighlighted: Bool {
    didSet { contentView.alpha = isHighlighted ? 0.55 : 1 }
  }

  func configure(_ item: ChatMentionItem, metrics: OverlayControlMetrics, enabled: Bool) {
    let disc: ChatOverlayIconDisc
    if let current = self.disc {
      disc = current
    } else {
      disc = ChatOverlayIconDisc(metrics: metrics)
      contentView.addSubview(disc)
      let height = contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: metrics.rowHeight)
      height.priority = .required - 1
      NSLayoutConstraint.activate([
        height,
        disc.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: metrics.menuSideInset),
        disc.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
        text.leadingAnchor.constraint(equalTo: disc.trailingAnchor, constant: metrics.labelGap),
        text.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -metrics.menuSideInset),
        text.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
        text.topAnchor.constraint(greaterThanOrEqualTo: contentView.topAnchor, constant: 8),
        text.bottomAnchor.constraint(lessThanOrEqualTo: contentView.bottomAnchor, constant: -8),
      ])
      self.disc = disc
    }
    if item.kind == "role" {
      disc.setEmoji(item.emoji.flatMap { $0.isEmpty ? nil : $0 } ?? "🪼")
    } else {
      disc.setSymbol(item.glyph)
    }
    title.text = item.listTitle
    detail.text = item.subtitle
    detail.isHidden = item.subtitle.isEmpty
    contentView.alpha = enabled ? 1 : 0.55
    accessibilityLabel = item.listTitle
    accessibilityValue = item.subtitle.isEmpty ? nil : item.subtitle
    accessibilityIdentifier = "attachment-reference-item:" + item.path
    if enabled {
      accessibilityTraits.remove(.notEnabled)
    } else {
      accessibilityTraits.insert(.notEnabled)
    }
  }
}
#endif
