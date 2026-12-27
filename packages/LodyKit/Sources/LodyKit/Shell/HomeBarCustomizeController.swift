import LodyDesignSystem
import UIKit

/// Linear-style sheet for customizing Home's bottom navigation bar.
/// Users drag items with the reorder handle across "Bottom Bar" and "Hidden" sections
/// to show, hide, and reorder destinations. Changes apply live immediately.
@MainActor
final class HomeBarCustomizeController: UIViewController, UICollectionViewDelegate {
  private enum Section: Int, CaseIterable, Hashable {
    case pinned
    case collapsed

    var title: String {
      switch self {
      case .pinned: String(localized: "home.bar.section.pinned", bundle: .lody)
      case .collapsed: String(localized: "home.bar.section.collapsed", bundle: .lody)
      }
    }
  }

  private enum RowItem: Hashable {
    case tab(HomeTab)
    case emptyCollapsed
  }

  private let defaults: UserDefaults
  private var barLayout: HomeBarLayout
  private var collectionView: UICollectionView!
  private var dataSource: UICollectionViewDiffableDataSource<Section, RowItem>!
  private var resetItem: UIBarButtonItem?
  private var observer: NSObjectProtocol?
  private var isCommitting = false

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    self.barLayout = HomeBarPreferences.load(from: defaults)
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    if let observer { NotificationCenter.default.removeObserver(observer) }
  }

  static func present(from presenter: UIViewController, defaults: UserDefaults = .standard) {
    let controller = HomeBarCustomizeController(defaults: defaults)
    let navigation = UINavigationController(rootViewController: controller)
    navigation.modalPresentationStyle = .pageSheet
    if let sheet = navigation.sheetPresentationController {
      sheet.detents = [.large()]
      sheet.prefersGrabberVisible = false
      sheet.prefersEdgeAttachedInCompactHeight = true
    }
    presenter.present(navigation, animated: true)
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    title = String(localized: "home.bar.customize", bundle: .lody)
    view.backgroundColor = .lodyGroupedBackground
    view.accessibilityIdentifier = "home-bar-customize"

    let reset = UIBarButtonItem(
      title: String(localized: "home.bar.reset", bundle: .lody),
      primaryAction: UIAction { [weak self] _ in
        self?.resetToDefaults()
      }
    )
    reset.accessibilityIdentifier = "home-customize-reset"
    resetItem = reset
    navigationItem.leftBarButtonItem = reset

    let done = UIBarButtonItem(
      title: String(localized: "common.done", bundle: .lody),
      primaryAction: UIAction { [weak self] _ in
        self?.dismiss(animated: true)
      }
    )
    done.tintColor = LodyUIColor.textPrimary
    done.accessibilityIdentifier = "home-customize-done"
    navigationItem.rightBarButtonItem = done

    setupCollectionView()
    applySnapshot(animated: false)
    updateResetState()

    observer = NotificationCenter.default.addObserver(
      forName: .lodyHomeBarLayoutDidChange,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        guard let self, !self.isCommitting else { return }
        let latest = HomeBarPreferences.load(from: self.defaults)
        if latest != self.barLayout {
          self.barLayout = latest
          self.applySnapshot(animated: true)
          self.updateResetState()
        }
      }
    }
  }

  private func setupCollectionView() {
    var config = UICollectionLayoutListConfiguration(appearance: .insetGrouped)
    config.backgroundColor = .lodyGroupedBackground
    config.headerMode = .supplementary
    let layout = UICollectionViewCompositionalLayout.list(using: config)

    collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
    collectionView.translatesAutoresizingMaskIntoConstraints = false
    collectionView.backgroundColor = .lodyGroupedBackground
    collectionView.delegate = self
    collectionView.allowsSelection = false
    collectionView.accessibilityIdentifier = "home-customize-list"
    view.addSubview(collectionView)

    NSLayoutConstraint.activate([
      collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      collectionView.topAnchor.constraint(equalTo: view.topAnchor),
      collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])

    LodyScrollEdges.bind(collectionView, to: self)
    LodyScrollEdges.grouped(collectionView)

    let tabRegistration = UICollectionView.CellRegistration<HomeBarCustomizeRowCell, HomeTab> { [weak self] cell, _, tab in
      self?.configureTabCell(cell, tab: tab)
    }

    let emptyRegistration = UICollectionView.CellRegistration<UICollectionViewListCell, Void> { cell, _, _ in
      var content = cell.defaultContentConfiguration()
      content.text = String(localized: "home.bar.noHiddenItems", bundle: .lody)
      content.textProperties.alignment = .center
      content.textProperties.color = .secondaryLabel
      content.textProperties.font = LodyDesign.font(.body, size: 15, weight: .regular)
      content.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 16, leading: 16, bottom: 16, trailing: 16)
      cell.contentConfiguration = content
      cell.accessories = []
      cell.accessibilityIdentifier = "home-customize-empty"
    }

    dataSource = UICollectionViewDiffableDataSource<Section, RowItem>(collectionView: collectionView) {
      collectionView, indexPath, item in
      switch item {
      case .tab(let tab):
        return collectionView.dequeueConfiguredReusableCell(using: tabRegistration, for: indexPath, item: tab)
      case .emptyCollapsed:
        return collectionView.dequeueConfiguredReusableCell(using: emptyRegistration, for: indexPath, item: ())
      }
    }

    let headerRegistration = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
      elementKind: UICollectionView.elementKindSectionHeader
    ) { headerView, _, indexPath in
      guard let section = Section(rawValue: indexPath.section) else { return }
      var content = headerView.defaultContentConfiguration()
      content.text = section.title
      headerView.contentConfiguration = content
    }

    dataSource.supplementaryViewProvider = { collectionView, _, indexPath in
      collectionView.dequeueConfiguredReusableSupplementary(using: headerRegistration, for: indexPath)
    }

    dataSource.reorderingHandlers.canReorderItem = { item in
      if case .tab = item { return true }
      return false
    }

    dataSource.reorderingHandlers.didReorder = { [weak self] transaction in
      guard let self else { return }
      let snapshot = transaction.finalSnapshot
      let nextPinned = snapshot.itemIdentifiers(inSection: .pinned).compactMap { item -> HomeTab? in
        if case .tab(let tab) = item { return tab }
        return nil
      }
      let nextCollapsed = snapshot.itemIdentifiers(inSection: .collapsed).compactMap { item -> HomeTab? in
        if case .tab(let tab) = item { return tab }
        return nil
      }
      self.commit(HomeBarLayout.normalized(pinned: nextPinned, collapsed: nextCollapsed), deferApply: true)
    }
  }

  private func configureTabCell(_ cell: HomeBarCustomizeRowCell, tab: HomeTab) {
    let isPinned = barLayout.isPinned(tab)
    cell.configure(tab: tab, pinned: isPinned)
    cell.accessories = [.reorder(displayed: .always)]
    cell.accessibilityIdentifier = "home-customize-row-\(tab)"
  }

  private func resetToDefaults() {
    UISelectionFeedbackGenerator().selectionChanged()
    isCommitting = true
    barLayout = HomeBarPreferences.reset(in: defaults)
    isCommitting = false
    applySnapshot(animated: true)
    updateResetState()
  }

  private func commit(_ next: HomeBarLayout, deferApply: Bool) {
    let normalized = HomeBarLayout.normalized(pinned: next.pinned, collapsed: next.collapsed)
    isCommitting = true
    barLayout = normalized
    HomeBarPreferences.store(normalized, to: defaults)
    isCommitting = false
    updateResetState()
    if deferApply {
      // `didReorder` runs inside UIKit's diffable apply lock; defer any follow-up snapshot update
      // (reconfiguring icons and managing the empty Hidden placeholder) until the lock unwinds.
      Task { @MainActor [weak self] in
        self?.applySnapshot(animated: true)
      }
    } else {
      applySnapshot(animated: true)
    }
  }

  private func updateResetState() {
    resetItem?.isEnabled = !barLayout.isDefault
  }

  private func applySnapshot(animated: Bool) {
    var snapshot = NSDiffableDataSourceSnapshot<Section, RowItem>()
    snapshot.appendSections([.pinned, .collapsed])
    snapshot.appendItems(barLayout.pinned.map(RowItem.tab), toSection: .pinned)
    if barLayout.collapsed.isEmpty {
      snapshot.appendItems([.emptyCollapsed], toSection: .collapsed)
    } else {
      snapshot.appendItems(barLayout.collapsed.map(RowItem.tab), toSection: .collapsed)
    }
    let existing = Set(dataSource.snapshot().itemIdentifiers)
    let itemsToReconfigure = (barLayout.pinned.map(RowItem.tab) + barLayout.collapsed.map(RowItem.tab))
      .filter { existing.contains($0) }
    if !itemsToReconfigure.isEmpty {
      snapshot.reconfigureItems(itemsToReconfigure)
    }
    dataSource.apply(snapshot, animatingDifferences: animated && !UIAccessibility.isReduceMotionEnabled)
  }

  func collectionView(
    _ collectionView: UICollectionView,
    targetIndexPathForMoveOfItemFromOriginalIndexPath originalIndexPath: IndexPath,
    atCurrentIndexPath currentIndexPath: IndexPath,
    toProposedIndexPath proposedIndexPath: IndexPath
  ) -> IndexPath {
    guard let item = dataSource.itemIdentifier(for: originalIndexPath) else { return proposedIndexPath }
    // Keep required pinned tabs (Chats) inside the Bottom Bar section.
    if case .tab(let tab) = item, tab.isRequiredPinned, proposedIndexPath.section != Section.pinned.rawValue {
      let maxRow = max(0, collectionView.numberOfItems(inSection: Section.pinned.rawValue) - 1)
      return IndexPath(item: maxRow, section: Section.pinned.rawValue)
    }
    return proposedIndexPath
  }
}

@MainActor
private final class HomeBarCustomizeRowCell: UICollectionViewListCell {
  private let iconView = UIImageView()
  private let titleLabel = UILabel()

  override init(frame: CGRect) {
    super.init(frame: frame)
    iconView.translatesAutoresizingMaskIntoConstraints = false
    iconView.contentMode = .scaleAspectFit

    titleLabel.translatesAutoresizingMaskIntoConstraints = false
    titleLabel.font = LodyDesign.font(.body, size: 17, weight: .regular)
    titleLabel.adjustsFontForContentSizeCategory = true
    titleLabel.textColor = .lodyInk
    titleLabel.lineBreakMode = .byTruncatingTail

    contentView.addSubview(iconView)
    contentView.addSubview(titleLabel)

    let minHeight = contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 52)
    minHeight.priority = .defaultHigh

    NSLayoutConstraint.activate([
      minHeight,
      iconView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
      iconView.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
      iconView.widthAnchor.constraint(equalToConstant: 22),
      iconView.heightAnchor.constraint(equalToConstant: 22),

      titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 14),
      titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: contentView.trailingAnchor, constant: -12),
      titleLabel.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func configure(tab: HomeTab, pinned: Bool) {
    iconView.image = tab.icon.uiImage?.withRenderingMode(.alwaysTemplate)
    iconView.tintColor = pinned ? LodyUIColor.iconPrimary : LodyUIColor.iconSecondary
    titleLabel.text = tab.title
  }
}
