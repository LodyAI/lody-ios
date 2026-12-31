import Foundation

/// A first workspace name from the signed-in account: the company in a work
/// address, or the person's first name when the address says nothing about one.
/// An account without a name uses the part of its address before the `@`.
enum WorkspaceNameSuggestion {
  private static let personalDomains: Set<String> = [
    "gmail", "googlemail", "outlook", "hotmail", "live", "msn", "icloud", "me", "mac", "yahoo", "ymail", "aol",
    "proton", "protonmail", "pm", "gmx", "mail", "yandex", "hey", "fastmail", "zoho", "naver", "daum", "hanmail",
    "qq", "163", "126", "yeah", "sina", "foxmail", "aliyun",
  ]
  /// Relay addresses: neither side of the `@` says anything about the person.
  private static let relayDomains: Set<String> = ["appleid", "github"]
  /// Second-level labels of registries such as `co.uk`; the name sits before them.
  private static let registryLabels: Set<String> = ["co", "com", "net", "org", "ac", "edu", "gov", "ne", "or", "go"]

  static func make(email: String, name: String) -> String {
    let sides = email.split(separator: "@")
    let domain = sides.count == 2 ? domainLabel(sides[1]) : nil
    return domain.flatMap(company) ?? firstName(name).map(owned)
      ?? domain.flatMap { relayDomains.contains($0) ? nil : handle(sides[0]) }.map(owned)
      ?? String(localized: "firstRun.workspace.defaultName", bundle: .lody)
  }

  private static func domainLabel(_ domain: Substring) -> String? {
    var labels = domain.lowercased().split(separator: ".").map(String.init)
    guard labels.count >= 2 else { return nil }
    labels.removeLast()
    if labels.count > 1, let last = labels.last, registryLabels.contains(last) { labels.removeLast() }
    return labels.last
  }

  private static func company(_ label: String) -> String? {
    guard !personalDomains.contains(label), !relayDomains.contains(label), !label.hasPrefix("xn--") else { return nil }
    return label.split(separator: "-").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
  }

  private static func firstName(_ name: String) -> String? {
    // An account without a name reports its address instead.
    guard !name.contains("@") else { return nil }
    return name.split(whereSeparator: \.isWhitespace).first.map(String.init)
  }

  /// `maya` in `maya.chen+news`. Digits and single letters do not read as a name.
  private static func handle(_ local: Substring) -> String? {
    local.prefix { $0 != "+" }.split { !$0.isLetter }.first { $0.count > 1 }
      .map { $0.prefix(1).uppercased() + $0.dropFirst().lowercased() }
  }

  private static func owned(_ person: String) -> String {
    String.localizedStringWithFormat(String(localized: "firstRun.workspace.ownedName", bundle: .lody), person)
  }
}
