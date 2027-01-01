import LodyCore
import SwiftUI
import UIKit

/// Copy and small views shared by the encrypted-workspace pages: numbered steps, the names a
/// sentence needs, and the first page of a device that cannot open the workspace yet.
@MainActor
enum E2EEGuide {
  struct Step: Equatable {
    let title: String
    var detail: String?
  }

  static func text(_ key: String, _ arguments: CVarArg...) -> String {
    let format = String(localized: String.LocalizationValue(key), bundle: .lody)
    return arguments.isEmpty ? format : String(format: format, locale: .current, arguments: arguments)
  }

  /// The account's own name for the workspace, or words that fit the same place in a sentence.
  static func workspace(_ id: String?, startsSentence: Bool = false) -> String {
    let known = AuthSession.shared.snapshot.account?.workspaces.first { $0.id == id }?.name
    return named(known, startsSentence: startsSentence)
  }

  static func named(_ name: String?, startsSentence: Bool = false) -> String {
    if let name, !name.isEmpty { return name }
    return text(startsSentence ? "e2ee.open.unnamedFirst" : "e2ee.open.unnamed")
  }

  static var email: String? {
    guard let email = AuthSession.shared.snapshot.account?.user.email, !email.isEmpty else { return nil }
    return email
  }

  /// Where the computer shows the code this phone needs.
  static func findCodeSteps(workspace: String, typing: Bool = false) -> [Step] {
    [
      Step(title: text("e2ee.open.step.workspace", workspace), detail: email.map { text("e2ee.open.step.signIn", $0) }),
      Step(title: text("e2ee.open.step.menu"), detail: text("e2ee.open.step.menuPlace")),
      Step(
        title: text("e2ee.open.step.addPhone"),
        detail: text(typing ? "e2ee.pairing.enterCodeFooter" : "e2ee.open.step.scan")
      ),
    ]
  }

  /// What to do on the new device before this phone can scan its code.
  static func addDeviceSteps(workspace: String) -> [Step] {
    [
      Step(title: text("e2ee.pairing.add.open"), detail: text("e2ee.pairing.add.download")),
      Step(
        title: email.map { text("e2ee.pairing.add.signIn", $0, workspace) } ?? text("e2ee.open.step.workspace", workspace)
      ),
      Step(title: text("e2ee.pairing.add.scan"), detail: text("e2ee.pairing.add.neverScan")),
    ]
  }
}

struct E2EEStepsView: View {
  let steps: [E2EEGuide.Step]

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      ForEach(steps.indices, id: \.self) { index in
        HStack(alignment: .firstTextBaseline, spacing: 10) {
          Text("\(index + 1)")
            .font(.footnote.weight(.semibold))
            .foregroundColor(.secondary)
            .frame(width: 24, height: 24)
            .background(Color(uiColor: .tertiarySystemFill), in: Circle())
          VStack(alignment: .leading, spacing: 2) {
            Text(steps[index].title).font(.body.weight(.medium))
            if let detail = steps[index].detail {
              Text(detail).font(.subheadline).foregroundColor(.secondary)
            }
          }
          .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

extension View {
  /// The gray fill of a text field on a plain page, as in New Workspace.
  func e2eeField() -> some View {
    padding(.horizontal, 14)
      .frame(minHeight: 48)
      .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
  }
}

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
