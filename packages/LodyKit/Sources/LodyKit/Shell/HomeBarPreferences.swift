import Foundation

/// User-customizable layout for Home's bottom navigation bar (shared between iPhone and iPad).
/// Chats stays pinned by default along with Settings; Today, Pull Requests and Schedules start
/// collapsed in the expandable navigation menu and can be pinned or reordered at any time.
struct HomeBarLayout: Equatable, Sendable {
  var pinned: [HomeTab]
  var collapsed: [HomeTab]

  static let defaultPinned: [HomeTab] = [.chats, .settings]
  static let defaultCollapsed: [HomeTab] = [.today, .pullRequests, .schedules]
  static let `default` = HomeBarLayout(pinned: defaultPinned, collapsed: defaultCollapsed)

  var isDefault: Bool { self == .default }

  /// Ensures Chats stays pinned and every `HomeTab` appears exactly once across pinned + collapsed.
  static func normalized(pinned rawPinned: [HomeTab], collapsed rawCollapsed: [HomeTab]) -> HomeBarLayout {
    var seen = Set<HomeTab>()
    var pinned: [HomeTab] = []
    for tab in rawPinned where seen.insert(tab).inserted {
      pinned.append(tab)
    }
    if !seen.contains(.chats) {
      pinned.insert(.chats, at: 0)
      seen.insert(.chats)
    }
    var collapsed: [HomeTab] = []
    for tab in rawCollapsed where !tab.isRequiredPinned && seen.insert(tab).inserted {
      collapsed.append(tab)
    }
    for tab in HomeTab.allCases where seen.insert(tab).inserted {
      if defaultPinned.contains(tab) {
        pinned.append(tab)
      } else {
        collapsed.append(tab)
      }
    }
    return HomeBarLayout(pinned: pinned, collapsed: collapsed)
  }

  func isPinned(_ tab: HomeTab) -> Bool {
    pinned.contains(tab)
  }

  mutating func setPinned(_ tab: HomeTab, _ shouldPin: Bool) {
    if tab.isRequiredPinned && !shouldPin { return }
    if shouldPin {
      guard !pinned.contains(tab) else { return }
      collapsed.removeAll { $0 == tab }
      if pinned.last == .settings, tab != .settings {
        pinned.insert(tab, at: pinned.count - 1)
      } else {
        pinned.append(tab)
      }
    } else {
      guard pinned.contains(tab) else { return }
      pinned.removeAll { $0 == tab }
      if !collapsed.contains(tab) {
        collapsed.append(tab)
      }
    }
    self = Self.normalized(pinned: pinned, collapsed: collapsed)
  }

  mutating func apply(pinned nextPinned: [HomeTab], collapsed nextCollapsed: [HomeTab]) {
    self = Self.normalized(pinned: nextPinned, collapsed: nextCollapsed)
  }
}

/// Workspace identity displayed in the expanded bottom navigation menu header.
struct HomeMenuWorkspace: Equatable, Sendable {
  var name: String
  var image: String
  var monogram: String

  static let fallback = HomeMenuWorkspace(name: "Lody", image: "", monogram: "L")

  init(name: String, image: String = "", monogram: String? = nil) {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    let resolved = trimmed.isEmpty ? "Lody" : trimmed
    self.name = resolved
    self.image = image
    self.monogram = monogram ?? String(resolved.prefix(1)).uppercased()
  }
}

extension Notification.Name {
  static let lodyHomeBarLayoutDidChange = Notification.Name("LodyHomeBarLayoutDidChange")
}

/// Device-local persistence for the customizable bottom bar.
enum HomeBarPreferences {
  static let pinnedKey = "lody.homeBar.pinned"
  static let collapsedKey = "lody.homeBar.collapsed"

  static func load(from defaults: UserDefaults = .standard) -> HomeBarLayout {
    guard let rawPinned = defaults.stringArray(forKey: pinnedKey) else {
      return .default
    }
    let rawCollapsed = defaults.stringArray(forKey: collapsedKey) ?? []
    let pinned = rawPinned.compactMap(HomeTab.init(rawValue:))
    let collapsed = rawCollapsed.compactMap(HomeTab.init(rawValue:))
    return HomeBarLayout.normalized(pinned: pinned, collapsed: collapsed)
  }

  @discardableResult
  static func store(_ layout: HomeBarLayout, to defaults: UserDefaults = .standard) -> HomeBarLayout {
    let normalized = HomeBarLayout.normalized(pinned: layout.pinned, collapsed: layout.collapsed)
    defaults.set(normalized.pinned.map(\.rawValue), forKey: pinnedKey)
    defaults.set(normalized.collapsed.map(\.rawValue), forKey: collapsedKey)
    NotificationCenter.default.post(name: .lodyHomeBarLayoutDidChange, object: defaults)
    return normalized
  }

  @discardableResult
  static func reset(in defaults: UserDefaults = .standard) -> HomeBarLayout {
    defaults.removeObject(forKey: pinnedKey)
    defaults.removeObject(forKey: collapsedKey)
    NotificationCenter.default.post(name: .lodyHomeBarLayoutDidChange, object: defaults)
    return .default
  }
}
