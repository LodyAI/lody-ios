#if !LODY_SHARE_EXTENSION
import AnchoredOverlayKit
import UIKit

/// Pushed second level of the composer `+` overlay: one @ category (Agent Roles, prompt
/// shortcuts, skills or conversations) in the overlay kit's own rows (`ChatMentionRowCell`, as
/// the @ panel: icon disc, title and a secondary line) under a back row. Its rows are the @
/// panel's projection of the same catalog (`ChatMentionPanel.rows`), and choosing one inserts
/// the same chip at the caret.
/// The header's search button swaps the title for a field that filters the rows as the @ query
/// does; the host moves the panel above the keyboard for it (`OverlayPages.beginEditing`).
@MainActor
final class ChatMentionOverlayList: UIView, OverlayContentSizing, OverlayPageActivity, UICollectionViewDelegate,
    UITextFieldDelegate {
  let category: String
  var onBack: (() -> Void)?
  var onChoose: ((ChatMentionItem) -> Void)?
  /// The field to focus; the host begins overlay editing with it.
  var onBeginSearch: ((UITextField) -> Void)?
  var onEndSearch: (() -> Void)?
  /// The row count changed while filtering; the host re-measures the page.
  var onContentSizeChange: (() -> Void)?
  private(set) var isSearching = false

  /// Rows the page shows before it scrolls.
  private static let visibleRows: CGFloat = 6.5
  private let metrics: OverlayControlMetrics
  private let backButton = UIButton(type: .custom)
  private let titleLabel = UILabel()
  private let searchButton = UIButton(type: .system)
  private let field = UISearchTextField()
  private let searchable: Bool
  private let separator = UIView()
  private var list: UICollectionView!
  private var data: UICollectionViewDiffableDataSource<Int, String>!
  private var rows: [String: ChatMentionItem] = [:]
  private var items: [ChatMentionItem] = []
  private var catalog: [ChatMentionItem] = []
  private var query = ""
  private var enabled = true
  private let empty = UILabel()

  init(category: String, searchable: Bool = true, metrics: OverlayControlMetrics = ChatAttachmentMenu.metrics) {
    self.category = category
    self.searchable = searchable
    self.metrics = metrics
    super.init(frame: .zero)
    accessibilityIdentifier = "attachment-reference-" + category
    configureBackButton()
    configureSearch()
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
    // The @ panel's rows, in the menu's proportions.
    let rowMetrics = ChatMentionRowMetrics(
      diameter: metrics.diameter, rowHeight: metrics.rowHeight, symbolSize: metrics.symbolSize,
      symbolBox: metrics.symbolBox, labelGap: metrics.labelGap, sideInset: metrics.menuSideInset)
    let registration = UICollectionView.CellRegistration<ChatMentionRowCell, String> { [weak self] cell, _, id in
      guard let self, let item = self.rows[id] else { return }
      cell.configure(item, metrics: rowMetrics, enabled: self.enabled, identifier: "attachment-reference-item:" + item.path)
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

    let views: [UIView] = [backButton, field, searchButton, separator, list, empty]
    for view in views {
      view.translatesAutoresizingMaskIntoConstraints = false
      addSubview(view)
    }
    NSLayoutConstraint.activate([
      backButton.topAnchor.constraint(equalTo: topAnchor, constant: metrics.menuVerticalInset),
      backButton.leadingAnchor.constraint(equalTo: leadingAnchor),
      backButton.trailingAnchor.constraint(equalTo: searchable ? searchButton.leadingAnchor : trailingAnchor),
      backButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
      searchButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -max(4, metrics.menuSideInset - 12)),
      searchButton.centerYAnchor.constraint(equalTo: backButton.centerYAnchor),
      searchButton.widthAnchor.constraint(equalToConstant: 44),
      searchButton.heightAnchor.constraint(equalToConstant: 44),
      // Over the title, leaving the chevron as the back control.
      field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: metrics.menuSideInset + 18 + 4),
      field.trailingAnchor.constraint(equalTo: searchButton.leadingAnchor),
      field.centerYAnchor.constraint(equalTo: backButton.centerYAnchor),
      field.heightAnchor.constraint(equalToConstant: 36),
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

  /// Shows the category's rows of `catalog` matching the search query. Returns whether the row
  /// count changed, so the host can resize the overlay.
  @discardableResult
  func update(catalog: [ChatMentionItem], enabled: Bool) -> Bool {
    self.catalog = catalog
    let all = ChatMentionPanel.rows(for: .category(category), catalog: catalog, query: "", scoped: nil)
    searchButton.isHidden = !searchable || (all.isEmpty && !isSearching)
    let next = query.isEmpty ? all : ChatMentionPanel.rows(for: .category(category), catalog: catalog, query: query, scoped: nil)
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
    let label = titleLabel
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

  private func configureSearch() {
    searchButton.setImage(UIImage(systemName: "magnifyingglass"), for: .normal)
    searchButton.setPreferredSymbolConfiguration(metrics.symbolConfiguration, forImageIn: .normal)
    searchButton.tintColor = .secondaryLabel
    searchButton.accessibilityLabel = String(localized: "native.chat.mention.search", bundle: .lody)
    searchButton.accessibilityIdentifier = "attachment-reference-search"
    searchButton.isHidden = !searchable
    searchButton.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      if self.isSearching { self.endSearch() } else { self.beginSearch() }
    }, for: .touchUpInside)

    field.placeholder = String(localized: "native.chat.mention.search", bundle: .lody)
    field.font = .preferredFont(forTextStyle: .body)
    field.adjustsFontForContentSizeCategory = true
    // The prompt's (default) keyboard traits, so focus moving between the two keeps the same
    // keyboard: different traits reload it, blanking its candidate bar and swapping Return.
    field.accessibilityIdentifier = "attachment-reference-search-field"
    field.delegate = self
    field.isHidden = true
    field.addAction(UIAction { [weak self] _ in self?.queryChanged() }, for: .editingChanged)
  }

  private func beginSearch() {
    guard searchable, !isSearching else { return }
    isSearching = true
    setSearchChrome()
    onBeginSearch?(field)
  }

  /// Leaves search in place: clears the query and hands the keyboard back via the host.
  private func endSearch() {
    guard isSearching else { return }
    resetSearch()
    onEndSearch?()
  }

  private func resetSearch() {
    isSearching = false
    field.text = nil
    setSearchChrome()
    applyQuery("")
  }

  private func setSearchChrome() {
    field.isHidden = !isSearching
    titleLabel.isHidden = isSearching
    let symbol = isSearching ? "xmark" : "magnifyingglass"
    searchButton.setImage(UIImage(systemName: symbol), for: .normal)
    let label = isSearching ? "native.close" : "native.chat.mention.search"
    searchButton.accessibilityLabel = String(localized: String.LocalizationValue(label), bundle: .lody)
  }

  private func queryChanged() {
    // Filter on committed text, not an IME composition in progress.
    guard field.markedTextRange == nil else { return }
    applyQuery(field.text ?? "")
  }

  private func applyQuery(_ next: String) {
    let trimmed = next.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed != query else { return }
    query = trimmed
    let resized = update(catalog: catalog, enabled: enabled)
    list.setContentOffset(.zero, animated: false)
    if resized { onContentSizeChange?() }
  }

  /// Return picks the best match.
  func textFieldShouldReturn(_ textField: UITextField) -> Bool {
    if enabled, let first = items.first { onChoose?(first) }
    return false
  }

  /// A cached page shown again starts unfiltered; the kit has already ended its editing.
  func overlayPageActivityDidChange(isActive: Bool) {
    if isActive && isSearching { resetSearch() }
  }

  func collectionView(_ collectionView: UICollectionView, shouldHighlightItemAt indexPath: IndexPath) -> Bool { enabled }

  func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool { enabled }

  func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
    collectionView.deselectItem(at: indexPath, animated: false)
    guard enabled, let id = data.itemIdentifier(for: indexPath), let item = rows[id] else { return }
    onChoose?(item)
  }
}

#endif
