import Foundation

/// The chosen app icon, mirrored through the App Group so the Live Activity extension,
/// which cannot read `UIApplication.alternateIconName`, draws the matching mark.
enum LodyAppIconMark {
  private static let key = "appIcon"
  private static var defaults: UserDefaults? { UserDefaults(suiteName: "group.ai.lody.mobile") }

  static var current: String { defaults?.string(forKey: key) ?? "default" }

  /// The widget asset for the mirrored icon; unknown names fall back to the default mark.
  static var asset: String { ["Aqua": "LodyLogoAqua"][current] ?? "LodyLogo" }

  /// Returns whether the mirrored value changed.
  @discardableResult
  static func save(_ name: String) -> Bool {
    guard let defaults, current != name else { return false }
    defaults.set(name, forKey: key)
    return true
  }
}
