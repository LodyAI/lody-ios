import SwiftUI

/// How a new state of an encrypted-workspace page comes in: once the old one has faded, it fades in
/// and rises a little. The container decides when, with `animation(_:value:)`.
struct E2EEStateTransition: ViewModifier {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  func body(content: Content) -> some View {
    content.transition(
      reduceMotion
        ? .e2eeSwap
        : .asymmetric(insertion: .e2eeSwap.combined(with: .offset(y: 8)), removal: .e2eeSwap)
    )
  }
}
