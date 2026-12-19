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
final class ChatSectionHeaderCell: ChatListBaseCell {
  let titleView = ChatSectionTitleView()
  let menuButton = ChatSectionMenuButton.make()
  var sectionId = ""
  private var hasText = true

  override init(frame: CGRect) {
    super.init(frame: frame)
    contentView.addSubview(titleView)
    addSubview(menuButton)
  }

  func configure(
    _ model: ChatSectionHeaderModel,
    animated: Bool = false,
    onToggle: @escaping () -> Void,
    onAction: @escaping (String) -> Void
  ) {
    sectionId = model.id
    hasText = !model.title.isEmpty
    ChatSectionMenuButton.configure(
      menuButton,
      actions: model.hasMenu ? model.menu : [],
      groupId: model.id,
      onAction: onAction
    )
    titleView.configure(model, animated: animated, onToggle: onToggle)
    setNeedsLayout()
  }

  override func safeAreaInsetsDidChange() {
    super.safeAreaInsetsDidChange()
    setNeedsLayout()
  }

  override func preferredLayoutAttributesFitting(_ layoutAttributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
    layoutAttributes.frame.size = CGSize(
      width: resolvedFittingWidth(layoutAttributes.frame.width),
      height: ChatSectionTitleView.preferredHeight(for: traitCollection, hasText: hasText)
    )
    return layoutAttributes
  }

  override func systemLayoutSizeFitting(
    _ targetSize: CGSize,
    withHorizontalFittingPriority horizontalFittingPriority: UILayoutPriority,
    verticalFittingPriority: UILayoutPriority
  ) -> CGSize {
    CGSize(
      width: resolvedFittingWidth(targetSize.width),
      height: ChatSectionTitleView.preferredHeight(for: traitCollection, hasText: hasText)
    )
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    titleView.frame = contentView.bounds
    let safe = safeAreaLayoutGuide.layoutFrame
    let trailingX = safe.width > 0 ? safe.maxX : bounds.maxX
    menuButton.frame = ChatSectionMenuButton.frame(in: bounds, safeTrailingX: trailingX)
    if subviews.last !== menuButton { bringSubviewToFront(menuButton) }
  }
}
