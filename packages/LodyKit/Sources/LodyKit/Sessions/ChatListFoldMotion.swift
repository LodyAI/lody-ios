import LodyDesignSystem
import UIKit

/// Moves Home's list while a family folds or unfolds. The opener stays still, the folded line and
/// the first child swap in place, and everything below them moves as one sheet: the other children
/// come out from under the first child's row and push the rest of the list.
///
/// The snapshot itself is applied without animation. UIKit's own transition starts from the row
/// heights before self-sizing, which throws rows across each other.
@MainActor
final class ChatListFoldMotion {
  static let key = "lody.family.fold"
  private static let duration: CFTimeInterval = 0.32

  struct Family {
    let opener: IndexPath
    /// Nil while folded.
    let lastChild: IndexPath?
  }

  struct Start {
    let openerTop: CGFloat
    let offset: CGFloat
    let slotBottom: CGFloat
    let sheetBottom: CGFloat
    /// How far the sheet still was from `sheetBottom` when an earlier fold was interrupted.
    let inFlight: CGFloat
    let rows: [(key: AnyHashable, picture: UIView, frame: CGRect)]
  }

  private unowned let collection: UICollectionView
  /// Follows the sheet, so a fold interrupted by another one continues from where it is on screen.
  private let probe = CALayer()
  private var overlay: UIView?
  private var masked: [UIView] = []
  private var generation = 0

  init(collection: UICollectionView) {
    self.collection = collection
    collection.layer.addSublayer(probe)
  }

  private func frame(_ path: IndexPath) -> CGRect? {
    collection.layoutAttributesForItem(at: path)?.frame
  }

  private func slotBottom(_ family: Family, opener: CGRect) -> CGFloat? {
    guard family.lastChild != nil else { return opener.maxY }
    return frame(IndexPath(item: family.opener.item + 1, section: family.opener.section))?.maxY
  }

  private func sheetBottom(_ family: Family, opener: CGRect) -> CGFloat? {
    guard let last = family.lastChild else { return opener.maxY }
    return frame(last)?.maxY
  }

  /// Records the list before the change. `visible` holds every cell and label on screen by identity.
  func begin(_ family: Family, visible: [AnyHashable: UIView]) -> Start? {
    guard let opener = frame(family.opener), let slot = slotBottom(family, opener: opener),
          let bottom = sheetBottom(family, opener: opener) else { return nil }
    let inFlight = probe.presentation()?.position.y ?? 0
    let rows = visible.compactMap { key, view -> (AnyHashable, UIView, CGRect)? in
      guard view.frame.minY > slot - 1, let picture = view.snapshotView(afterScreenUpdates: false) else { return nil }
      return (key, picture, view.frame)
    }
    settle()
    return Start(openerTop: opener.minY, offset: collection.contentOffset.y, slotBottom: slot,
      sheetBottom: bottom, inFlight: inFlight, rows: rows.map { (key: $0.0, picture: $0.1, frame: $0.2) })
  }

  /// Animates from `start` to the layout the list has now.
  func finish(_ start: Start, _ family: Family, visible: () -> [AnyHashable: UIView]) {
    guard let opener = frame(family.opener) else { return }
    // Keep the opener where it was on screen, unless the shorter list cannot scroll that far.
    let inset = collection.adjustedContentInset
    let lowest = max(-inset.top, collection.contentSize.height - collection.bounds.height + inset.bottom)
    let offset = min(lowest, max(-inset.top, start.offset + opener.minY - start.openerTop))
    if abs(collection.contentOffset.y - offset) > 0.5, !collection.isTracking {
      collection.contentOffset.y = offset
      collection.layoutIfNeeded()
    }
    guard let slot = slotBottom(family, opener: opener),
          let bottom = sheetBottom(family, opener: opener) else { return }
    let moved = opener.minY - start.openerTop
    let sheet = start.sheetBottom + start.inFlight + moved - bottom
    let scrolled = collection.contentOffset.y - start.offset - moved
    guard abs(sheet) > 0.5 || abs(scrolled) > 0.5 else { return }

    generation += 1
    let current = generation
    CATransaction.begin()
    CATransaction.setCompletionBlock { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.generation == current else { return }
        self.settle()
      }
    }
    let now = visible()
    let children = family.lastChild.map { family.opener.item + 2 ..< $0.item + 1 }
    for view in now.values {
      let below = view.frame.minY > slot - 1
      slide(view.layer, by: scrolled + (below ? sheet : 0))
      guard below, let children, let cell = view as? UICollectionViewCell,
            let path = collection.indexPath(for: cell),
            path.section == family.opener.section, children.contains(path.item) else { continue }
      // Hidden above the first child's row, whose background is clear.
      let mask = CALayer()
      mask.backgroundColor = UIColor.black.cgColor
      mask.frame = CGRect(x: 0, y: slot - view.frame.minY, width: view.bounds.width, height: view.frame.maxY - slot)
      view.layer.mask = mask
      masked.append(view)
      slide(mask, by: -sheet)
    }
    // Rows that left the screen, or the list, finish their move as pictures.
    let edge = min(slot, start.slotBottom + moved)
    let clip = UIView(frame: CGRect(x: 0, y: edge, width: collection.bounds.width,
      height: collection.bounds.height + abs(sheet)))
    clip.clipsToBounds = true
    clip.isUserInteractionEnabled = false
    clip.accessibilityElementsHidden = true
    for row in start.rows where now[row.key] == nil {
      row.picture.frame = row.frame.offsetBy(dx: 0, dy: bottom - start.sheetBottom - edge)
      clip.addSubview(row.picture)
      slide(row.picture.layer, by: sheet)
    }
    if !clip.subviews.isEmpty {
      collection.addSubview(clip)
      slide(clip.layer, by: scrolled)
      overlay = clip
    }
    slide(probe, by: sheet)
    CATransaction.commit()
  }

  private func settle() {
    overlay?.removeFromSuperview()
    overlay = nil
    masked.forEach { $0.layer.mask = nil }
    masked = []
  }

  private func slide(_ layer: CALayer, by distance: CGFloat) {
    guard abs(distance) > 0.5 else {
      layer.removeAnimation(forKey: Self.key)
      return
    }
    let move = CABasicAnimation(keyPath: "position.y")
    move.isAdditive = true
    move.fromValue = distance
    move.toValue = 0
    move.duration = Self.duration
    move.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 0.8, 0.25, 1)
    layer.add(move, forKey: Self.key)
  }
}
