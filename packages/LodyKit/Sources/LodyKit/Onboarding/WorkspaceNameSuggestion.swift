import Foundation

/// A first workspace name from the signed-in account: the company in a work
/// address, or the person's first name when the address says nothing about one.
enum WorkspaceNameSuggestion {
  private static let personalDomains: Set<String> = [
    "gmail", "googlemail", "outlook", "hotmail", "live", "msn", "icloud", "me", "mac", "yahoo", "ymail", "aol",
    "proton", "protonmail", "pm", "gmx", "mail", "yandex", "hey", "fastmail", "zoho", "naver", "daum", "hanmail",
    "qq", "163", "126", "yeah", "sina", "foxmail", "aliyun",
    // Relay addresses: the domain belongs to the provider, not the person's company.
    "appleid", "github",
  ]
  /// Second-level labels of registries such as `co.uk`; the name sits before them.
  private static let registryLabels: Set<String> = ["co", "com", "net", "org", "ac", "edu", "gov", "ne", "or", "go"]

  static func make(email: String, name: String) -> String {
    company(email) ?? personal(name) ?? String(localized: "firstRun.workspace.defaultName", bundle: .lody)
  }

  private static func company(_ email: String) -> String? {
    let sides = email.split(separator: "@")
    guard sides.count == 2 else { return nil }
    var labels = sides[1].lowercased().split(separator: ".").map(String.init)
    guard labels.count >= 2 else { return nil }
    labels.removeLast()
    if labels.count > 1, let last = labels.last, registryLabels.contains(last) { labels.removeLast() }
    guard let label = labels.last, !personalDomains.contains(label), !label.hasPrefix("xn--") else { return nil }
    return label.split(separator: "-").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
  }

  private static func personal(_ name: String) -> String? {
    // An account without a name reports its address instead.
    guard !name.contains("@"), let first = name.split(whereSeparator: \.isWhitespace).first else { return nil }
    return String.localizedStringWithFormat(String(localized: "firstRun.workspace.ownedName", bundle: .lody), String(first))
  }
}
