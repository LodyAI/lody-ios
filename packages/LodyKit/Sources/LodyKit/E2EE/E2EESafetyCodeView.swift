import SwiftUI

/// A safety code in groups of five digits, three to a line so two people can compare it.
struct E2EESafetyCodeView: View {
  let code: String

  private var lines: [String] {
    let groups = code.split(whereSeparator: \.isWhitespace).map(String.init)
    return stride(from: 0, to: groups.count, by: 3).map { groups[$0..<min($0 + 3, groups.count)].joined(separator: "  ") }
  }

  var body: some View {
    Text(lines.joined(separator: "\n"))
      .font(.system(.title3, design: .monospaced))
      .lineSpacing(6)
      .minimumScaleFactor(0.6)
      .multilineTextAlignment(.center)
      .textSelection(.enabled)
      .padding(14)
      .frame(maxWidth: .infinity)
      .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
      .accessibilityLabel(code)
  }
}
