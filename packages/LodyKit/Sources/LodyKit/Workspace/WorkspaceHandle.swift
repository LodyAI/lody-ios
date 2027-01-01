import CryptoKit
import Foundation
import LodyCore

/// The rules for a workspace's handle, the same as on the web.
enum WorkspaceHandle {
  enum Problem: Equatable {
    case invalidChars, invalidLength, invalidTrailing, unavailable

    var text: String {
      switch self {
      case .invalidChars: return String(localized: "workspace.create.handle.invalidChars", bundle: .lody)
      case .invalidLength: return String(localized: "workspace.create.handle.invalidLength", bundle: .lody)
      case .invalidTrailing: return String(localized: "workspace.create.handle.invalidTrailing", bundle: .lody)
      case .unavailable: return String(localized: "workspace.create.handle.unavailable", bundle: .lody)
      }
    }
  }

  private static let maxLength = 40
  private static let minLength = 3

  /// What someone is typing. A hyphen at the end stays, since more may follow.
  static func typed(_ value: String) -> String {
    let plain = value.decomposedStringWithCompatibilityMapping
      .replacingOccurrences(of: "[\\u0300-\\u036f]", with: "", options: .regularExpression)
      .lowercased()
      .replacingOccurrences(of: "^-+", with: "", options: .regularExpression)
      .replacingOccurrences(of: "-{2,}", with: "-", options: .regularExpression)
    return String(plain.prefix(maxLength))
  }

  /// The handles to try for a name, best first. The second one is the same every time for an
  /// account, so a creation that was interrupted finds its saved request again.
  static func suggestions(name: String, accountId: String) -> [String] {
    let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty else { return [] }
    let hyphenated = typed(name).replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
    let words = hyphenated.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    let base = words.isEmpty ? "workspace" : words
    let digest = SHA256.hash(data: Data("\(accountId)\0\(name)".utf8))
    let suffix = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    let stem = base.prefix(maxLength - suffix.count - 1).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    return [base, "\(stem)-\(suffix)"]
  }

  /// The service refused the handle itself, and made nothing under it.
  static func isRefusal(_ code: String?) -> Bool {
    code == "workspace_slug_taken" || code == "workspace_slug_unavailable"
  }

  static func problem(_ handle: String) -> Problem? {
    if AppLink.isReservedWorkspaceSlug(handle) { return .unavailable }
    if handle.count < minLength || handle.count > maxLength { return .invalidLength }
    if handle.range(of: "^[a-z0-9-]+$", options: .regularExpression) == nil { return .invalidChars }
    return handle.hasSuffix("-") ? .invalidTrailing : nil
  }
}
