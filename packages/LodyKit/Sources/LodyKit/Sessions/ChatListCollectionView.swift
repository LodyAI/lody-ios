import LodyDesignSystem
import UIKit

/// Reports each finished layout pass. `scrollViewDidScroll` runs before UIKit moves a pinned
/// header, so geometry compared against the current offset must be read from here.
final class ChatListCollectionView: UICollectionView {
  var onLayout: (() -> Void)?

  override func layoutSubviews() {
    super.layoutSubviews()
    onLayout?()
  }

  /// A label's ⋯ menu keeps its 44 pt target although it overhangs the compact label, ahead of
  /// the rows and spacing it overlaps.
  override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
    guard self.point(inside: point, with: event) else { return nil }
    for case let header as ChatSectionHeaderCell in visibleSupplementaryViews(ofKind: UICollectionView.elementKindSectionHeader) {
      let button = header.menuButton
      guard !header.isHidden, !button.isHidden, button.bounds.contains(button.convert(point, from: self)) else { continue }
      return button
    }
    return super.hitTest(point, with: event)
  }
}

/// A group label. A pin section's ⋯ menu is a UIKit button centred on the label, so its full touch
/// target does not set the label's height.
final class ChatSectionHeaderCell: UICollectionViewListCell {
  private static let clearBackground: UIBackgroundConfiguration = .clear()
  private static let ellipsisImage: UIImage? = UIImage(
    systemName: "ellipsis",
    withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
  )

  let titleView = ChatSectionTitleView()
  let menuButton = UIButton(type: .system)
  var sectionId = ""
  private var hasText = true

  override init(frame: CGRect) {
    super.init(frame: frame)
    automaticallyUpdatesContentConfiguration = false
    automaticallyUpdatesBackgroundConfiguration = false
    contentView.addSubview(titleView)
    menuButton.setImage(Self.ellipsisImage, for: .normal)
    menuButton.tintColor = LodyUIColor.iconSecondary
    menuButton.showsMenuAsPrimaryAction = true
    menuButton.accessibilityLabel = String(localized: "home.pins.menu", bundle: .lody)
    menuButton.isHidden = true
    addSubview(menuButton)
    backgroundConfiguration = Self.clearBackground
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func configureTitle(
    text: String,
    repository: String,
    count: String,
    hasMenu: Bool,
    foldsEnabled: Bool,
    collapsed: Bool,
    groupId: String,
    animated: Bool = false,
    onToggle: @escaping () -> Void
  ) {
    hasText = !text.isEmpty
    titleView.configure(
      text: text,
      repository: repository,
      count: count,
      hasMenu: hasMenu,
      foldsEnabled: foldsEnabled,
      collapsed: collapsed,
      groupId: groupId,
      animated: animated,
      onToggle: onToggle
    )
    setNeedsLayout()
  }

  func setMenu(_ actions: [LodyListAction], groupId: String, onAction: @escaping (String) -> Void) {
    menuButton.isHidden = actions.isEmpty
    menuButton.accessibilityIdentifier = "label-menu:" + groupId
    menuButton.menu = actions.isEmpty ? nil : UIMenu(children: actions.map { action in
      UIAction(
        title: action.title, image: UIImage(systemName: action.symbol),
        attributes: action.destructive ? .destructive : []
      ) { _ in onAction(action.id) }
    })
  }

  override func safeAreaInsetsDidChange() {
    super.safeAreaInsetsDidChange()
    setNeedsLayout()
  }

  override func preferredLayoutAttributesFitting(_ layoutAttributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
    let width = layoutAttributes.frame.width > 0 ? layoutAttributes.frame.width : max(bounds.width, 320)
    layoutAttributes.frame.size = CGSize(width: width, height: ChatSectionTitleView.preferredHeight(for: traitCollection, hasText: hasText))
    return layoutAttributes
  }

  override func systemLayoutSizeFitting(
    _ targetSize: CGSize,
    withHorizontalFittingPriority horizontalFittingPriority: UILayoutPriority,
    verticalFittingPriority: UILayoutPriority
  ) -> CGSize {
    let width = targetSize.width > 0 ? targetSize.width : max(bounds.width, 320)
    return CGSize(width: width, height: ChatSectionTitleView.preferredHeight(for: traitCollection, hasText: hasText))
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    titleView.frame = contentView.bounds
    let size = LodySize.touchTarget
    let safe = safeAreaLayoutGuide.layoutFrame
    let trailingX = safe.width > 0 ? safe.maxX : bounds.maxX
    menuButton.frame = CGRect(x: trailingX - LodySpacing.xs - size, y: bounds.midY - size / 2, width: size, height: size)
    bringSubviewToFront(menuButton)
  }
}
