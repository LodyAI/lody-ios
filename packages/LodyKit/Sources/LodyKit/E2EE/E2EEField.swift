import SwiftUI
import UIKit

extension View {
  /// The gray fill of a text field on a plain page, as in New Workspace.
  func e2eeField() -> some View {
    padding(.horizontal, 14)
      .frame(minHeight: 48)
      .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
  }
}
