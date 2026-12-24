import LodyDesignSystem
import UIKit

/// Home's list layout. Folding or unfolding a family replaces its folded line in place: the opener
/// stays where it is, the first child takes the line's slot at once, and the other children slide
/// out from (or back into) that slot together with the rows below them.
final class ChatListLayout: UICollectionViewCompositionalLayout {
  struct FamilyFold {
    /// Child index paths to their opener's: after the update when unfolding, before it when folding.
    let children: [IndexPath: IndexPath]
    let unfolding: Bool
  }

  var familyFold: FamilyFold?

  /// How much lower a child's title sits in its row than the folded line's text in the same slot.
  static var foldedLineRise: CGFloat {
    LodySize.controlMd / 2 - (LodySpacing.xs + ChatListStyleCache.footnoteLineHeight / 2)
  }

  override func initialLayoutAttributesForAppearingItem(at path: IndexPath) -> UICollectionViewLayoutAttributes? {
    let base = super.initialLayoutAttributesForAppearingItem(at: path)
    guard let fold = familyFold, fold.unfolding, let opener = fold.children[path],
          let slot = layoutAttributesForItem(at: opener)?.frame.maxY,
          let start = layoutAttributesForItem(at: path)?.copy() as? UICollectionViewLayoutAttributes else { return base }
    let first = path.item == opener.item + 1
    start.frame.origin.y = first ? slot - Self.foldedLineRise : slot
    start.alpha = first ? 1 : 0
    return start
  }

  override func finalLayoutAttributesForDisappearingItem(at path: IndexPath) -> UICollectionViewLayoutAttributes? {
    let base = super.finalLayoutAttributesForDisappearingItem(at: path)
    guard let fold = familyFold, !fold.unfolding, let opener = fold.children[path],
          let slot = layoutAttributesForItem(at: opener)?.frame.maxY,
          let end = base?.copy() as? UICollectionViewLayoutAttributes else { return base }
    end.transform = .identity
    end.frame.origin.y = slot - LodySize.controlMd
    end.alpha = 0
    return end
  }
}
