import SwiftUI

/// Swaps one SF Symbol for another in place, such as a copy icon for its check mark. Reduce Motion
/// and systems before iOS 17 get a fade.
struct E2EESymbolReplace: ViewModifier {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  @ViewBuilder
  func body(content: Content) -> some View {
    if #available(iOS 17.0, *) {
      content.contentTransition(reduceMotion ? .opacity : .symbolEffect(.replace))
    } else {
      content.contentTransition(.opacity)
    }
  }
}
