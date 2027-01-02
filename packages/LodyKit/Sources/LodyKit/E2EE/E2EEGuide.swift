import Foundation
import LodyCore

/// Copy shared by the encrypted-workspace pages and the names their sentences need.
@MainActor
enum E2EEGuide {
  static func text(_ key: String, _ arguments: CVarArg...) -> String {
    let format = String(localized: String.LocalizationValue(key), bundle: .lody)
    return arguments.isEmpty ? format : String(format: format, locale: .current, arguments: arguments)
  }

  /// The account's own name for the workspace, or words that fit the same place in a sentence.
  static func workspace(_ id: String?) -> String {
    let known = AuthSession.shared.snapshot.account?.workspaces.first { $0.id == id }?.name
    return named(known)
  }

  static func named(_ name: String?) -> String {
    if let name, !name.isEmpty { return name }
    return text("e2ee.open.unnamed")
  }

  static var email: String? {
    guard let email = AuthSession.shared.snapshot.account?.user.email, !email.isEmpty else { return nil }
    return email
  }
}
