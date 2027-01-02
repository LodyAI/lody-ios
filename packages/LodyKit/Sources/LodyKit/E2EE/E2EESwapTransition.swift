import SwiftUI

extension AnyTransition {
  /// One text or page replaces another in the same place: the old one is mostly gone before the new
  /// one shows, so two are never read at once.
  static var e2eeSwap: AnyTransition {
    .asymmetric(
      insertion: .opacity.animation(.easeOut(duration: 0.22).delay(0.07)),
      removal: .opacity.animation(.easeOut(duration: 0.1))
    )
  }
}
