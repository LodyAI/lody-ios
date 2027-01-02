import SwiftUI

/// The label of a copy button, whose icon turns into a check mark once it copied.
struct E2EECopyLabel: View {
  let title: String
  let copied: Bool

  var body: some View {
    Label {
      Text(copied ? String(localized: "e2ee.pairing.copiedButton", bundle: .lody) : title)
        .id(copied)
        .transition(.e2eeSwap)
    } icon: {
      Image(systemName: copied ? "checkmark" : "doc.on.doc").modifier(E2EESymbolReplace())
    }
    .animation(.smooth(duration: 0.3), value: copied)
  }
}
