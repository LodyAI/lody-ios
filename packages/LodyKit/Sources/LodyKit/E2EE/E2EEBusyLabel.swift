import SwiftUI

/// The label of a button that can be busy. Both sides keep room for the spinner, so the title stays
/// centred when it appears. The button animates it with `animation(_:value:)` on its busy state.
struct E2EEBusyLabel: View {
  let title: String
  let busy: Bool

  var body: some View {
    HStack(spacing: 8) {
      ZStack {
        if busy { ProgressView().transition(.opacity) }
      }
      .frame(width: 20, height: 20)
      // A new identity fades between the two titles; resizing one text would truncate it on the way.
      // Only `busy` makes one, so a title that follows typed text changes at once.
      ZStack {
        Text(title).id(busy).transition(.e2eeSwap)
      }
      Color.clear.frame(width: 20, height: 20)
    }
  }
}
