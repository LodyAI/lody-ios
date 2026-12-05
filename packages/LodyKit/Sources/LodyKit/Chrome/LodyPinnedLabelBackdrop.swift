import LodyDesignSystem
import UIKit

/// The fade behind a list's pinned group label, shared by Home Chats and Schedules.
/// Its host adds it to the collection view at zPosition 1, under headers at zPosition 2.
/// It is a `LodyEdgeFade` in the page colour, solid behind the label and fading only below it.
final class LodyPinnedLabelBackdrop: UIView {
  private let fade = LodyEdgeFade(edge: .top, fadeHeight: LodySpacing.xxl)
  var archived = false { didSet { if archived != oldValue { updateTone() } } }

  init() {
    super.init(frame: .zero)
    isUserInteractionEnabled = false
    addSubview(fade)
    updateTone()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// One continuous backdrop runs from the pinned label to the window top.
  /// Keep UIKit's original supplementary label, including its native push-off.
  /// Call from the collection view's finished layout pass (see `ChatListCollectionView`):
  /// `scrollViewDidScroll` still sees pinned header frames from the previous offset.
  func update(in collection: UICollectionView, pinsLabels: Bool) {
    let top = collection.contentOffset.y + collection.adjustedContentInset.top
    // At rest the first label already sits at the top edge; it only counts as pinned (and
    // brings the fade) once content has actually scrolled under it.
    let scrolled = top > 0.5
    // During a diffable update UIKit can still display headers from the old snapshot.
    // Their index paths are not valid in the new layout. Read the actual visible views'
    // frames instead of asking UICollectionView to resolve transitional index paths.
    let headers = collection.visibleSupplementaryViews(ofKind: UICollectionView.elementKindSectionHeader)
    let active = headers.filter { header in
      pinsLabels && scrolled && header.frame.minY <= top + 1
    }.max { $0.frame.minY < $1.frame.minY }
    // A departing header falls behind the continuous backdrop as it moves above the slot.
    for header in headers {
      header.layer.zPosition = pinsLabels && header.frame.minY < top - 1 ? 0 : 2
    }
    // The shared top fade would seam into this one, and at rest it would dim the first label.
    LodyScrollEdges.setEdgesHidden(collection, top: active != nil || !scrolled)
    isHidden = active == nil
    if let header = active {
      frame = CGRect(x: collection.bounds.minX, y: collection.bounds.minY,
                     width: collection.bounds.width,
                     height: collection.adjustedContentInset.top + header.frame.height + LodySpacing.xxl)
    }
  }

  private func updateTone() {
    // Light mode tints only the archived page's grey.
    fade.color = archived ? LodyUIColor.bgArchived : LodyUIColor.bgBase
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    fade.frame = bounds
  }
}
