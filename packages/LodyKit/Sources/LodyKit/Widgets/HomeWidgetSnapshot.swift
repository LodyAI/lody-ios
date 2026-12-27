import Foundation

// Keep the existing WidgetKit identities across the move from the Capacitor app.
enum HomeWidgetKind: String, CaseIterable, Sendable {
  case conversations = "LodyConversationSummary"
  case tokens = "LodyTokenUsage"
  case limits = "LodyProviderQuota"
}

struct HomeWidgetOwner: Codable, Equatable, Sendable {
  let userId: String
  let workspaceId: String
}

struct WidgetConversation: Codable, Equatable, Sendable {
  enum Status: String, Codable { case waiting, running, unread }
  let title: String
  var status: Status
  let agentLogoKind: String
  let agentLogoText: String
  let agentName: String
  let updatedAt: Double
  var liveUntil: Date?
  var unreadAfterExpiry: Bool?

  func visible(at date: Date) -> Self? {
    guard let liveUntil else { return status == .running ? nil : self }
    if date < liveUntil { return self }
    guard unreadAfterExpiry == true else { return nil }
    var unread = self
    unread.status = .unread
    return unread
  }
}

struct WidgetTokenUsage: Codable, Equatable, Sendable {
  struct Model: Codable, Equatable, Sendable {
    let name: String
    let tokens: Double
  }
  struct Breakdown: Codable, Equatable, Sendable {
    let input: Double
    let output: Double
    let cacheRead: Double
  }
  struct Bucket: Codable, Equatable, Sendable {
    let startMs: Double
    let tokens: Double
  }

  let startMs: Double
  let endMs: Double
  let total: Double
  let models: [Model]
  let breakdown: Breakdown?
  let buckets: [Bucket]

  static let hour = 3_600_000.0
  var isUTCDay: Bool { startMs == floor(endMs / 86_400_000) * 86_400_000 }

  static func validCount(_ n: Double) -> Bool {
    n >= 0 && n <= 9_007_199_254_740_991 && n.rounded() == n
  }

  func valid(at date: Date) -> Bool {
    guard Self.validCount(startMs), Self.validCount(endMs), endMs >= startMs, endMs - startMs <= 25 * Self.hour,
          endMs <= date.timeIntervalSince1970 * 1000 + 60_000, Self.validCount(total),
          models.count <= 2, models.allSatisfy({ !$0.name.isEmpty && Self.validCount($0.tokens) }),
          buckets.count <= 25 else { return false }
    if let breakdown, ![breakdown.input, breakdown.output, breakdown.cacheRead].allSatisfy(Self.validCount) {
      return false
    }
    // A UTC day may contain the remaining hours as zeros. A rolling window may
    // start partway through its first bucket.
    let first = floor(startMs / Self.hour) * Self.hour
    let last = isUTCDay ? startMs + 23 * Self.hour : endMs
    var previous = -Double.infinity
    for bucket in buckets {
      guard Self.validCount(bucket.startMs), bucket.startMs >= first, bucket.startMs <= last,
            bucket.startMs > previous, Self.validCount(bucket.tokens),
            bucket.startMs <= endMs || bucket.tokens == 0 else { return false }
      previous = bucket.startMs
    }
    return true
  }
}

struct WidgetProvider: Codable, Equatable, Sendable {
  struct Window: Codable, Equatable, Sendable {
    let label: String
    let duration: Double?
    let remainingPercent: Double
    let resetsAt: Double?

    var valid: Bool {
      !label.isEmpty && (0...100).contains(remainingPercent)
        && (duration.map { $0 >= 1 && $0 <= 8_640_000_000_000 } ?? true)
        && (resetsAt.map { $0 > 0 && $0 < 8_640_000_000_000 } ?? true)
    }

    func needsRefresh(at date: Date) -> Bool {
      resetsAt.map { date.timeIntervalSince1970 >= $0 } ?? false
    }
  }

  // Align shared durations without inventing missing data or merging named
  // windows of the same duration. Other combinations retain provider order.
  static func columns(for providers: [Self]) -> [[Window?]] {
    let periods = Set(providers.flatMap { $0.windows.compactMap(\.duration) }).sorted()
    let aligned = periods.count <= 2 && providers.allSatisfy {
      Set($0.windows.compactMap(\.duration)).count == $0.windows.count
    }
    let width = providers.map { $0.windows.count }.max() ?? 0
    return providers.map { provider in
      if aligned {
        return periods.map { duration in provider.windows.first { $0.duration == duration } }
      }
      return (0..<width).map { $0 < provider.windows.count ? provider.windows[$0] : nil }
    }
  }

  let name: String
  let machineName: String
  let sourceIndex: Int
  let logoKind: String
  let logoText: String
  let online: Bool
  let windows: [Window]
  let additionalWindows: Int

  var valid: Bool {
    !name.isEmpty && !machineName.isEmpty && (0...2).contains(sourceIndex) && (1...2).contains(windows.count)
      && windows.allSatisfy(\.valid) && (0...999).contains(additionalWindows)
  }
}

/// The extension gets display fields only. Never encode the catalog, provider
/// configuration, session body, permission request or credential in this record.
struct HomeWidgetSnapshot: Codable, Equatable, Sendable {
  enum Content: Codable, Equatable, Sendable {
    case conversations([WidgetConversation])
    case tokens(WidgetTokenUsage)
    case limits([WidgetProvider])

    var kind: HomeWidgetKind {
      switch self {
      case .conversations: .conversations
      case .tokens: .tokens
      case .limits: .limits
      }
    }
  }

  let owner: HomeWidgetOwner
  let workspaceName: String
  let locale: String
  let updatedAt: Date
  let content: Content

  func valid(at now: Date) -> Bool {
    guard !owner.userId.isEmpty, !owner.workspaceId.isEmpty, !workspaceName.isEmpty,
          !locale.isEmpty, updatedAt.timeIntervalSince1970 <= now.timeIntervalSince1970 else { return false }
    switch content {
    case .conversations(let items):
      return items.count <= 3 && items.allSatisfy { !$0.agentName.isEmpty && (0...8_640_000_000_000_000).contains($0.updatedAt) }
    case .tokens(let usage):
      return usage.valid(at: updatedAt)
    case .limits(let providers):
      return providers.count <= 3 && providers.allSatisfy(\.valid)
    }
  }

  var expiresAt: Date {
    // Republishing an old response cannot make the server's usage window fresh.
    if case .tokens(let usage) = content { return Date(timeIntervalSince1970: usage.endMs / 1000 + 900) }
    return updatedAt.addingTimeInterval(900)
  }

  func isFresh(at date: Date) -> Bool {
    date.timeIntervalSince1970 >= updatedAt.timeIntervalSince1970 && date.timeIntervalSince1970 < expiresAt.timeIntervalSince1970
  }

  func visibleContent(at date: Date) -> Content? {
    guard isFresh(at: date) else { return nil }
    guard case .conversations(let items) = content else { return content }
    let visible = items.compactMap { $0.visible(at: date) }
    return .conversations(visible.filter { $0.status != .unread } +
      visible.filter { $0.status == .unread }.sorted { $0.updatedAt > $1.updatedAt })
  }

  func timelineDates(from now: Date) -> [Date] {
    guard isFresh(at: now) else { return [now] }
    var dates: Set<Date> = [now, expiresAt]
    if case .conversations(let items) = content {
      for expiry in items.compactMap(\.liveUntil) where expiry > now && expiry < expiresAt { dates.insert(expiry) }
    }
    if case .limits(let providers) = content {
      for provider in providers {
        for reset in provider.windows.compactMap(\.resetsAt) where reset > now.timeIntervalSince1970 && reset < expiresAt.timeIntervalSince1970 {
          dates.insert(Date(timeIntervalSince1970: reset))
        }
      }
    }
    return dates.sorted()
  }
}

/// One writer in the app, read-only in WidgetKit. Changing the owner invalidates
/// all old records before the new workspace can publish its first partial result.
struct HomeWidgetStore {
  private let defaults: UserDefaults
  private let prefix: String
  private let isPlaintext: (String) -> Bool
  private var ownerKey: String { prefix + "owner" }
  private var owner: HomeWidgetOwner? {
    guard let data = defaults.data(forKey: ownerKey) else { return nil }
    return try? JSONDecoder().decode(HomeWidgetOwner.self, from: data)
  }

  init?(defaults: UserDefaults? = UserDefaults(suiteName: SealedNotificationKeys.accessGroup),
        suffix: String = BackendEnvironment.storageSuffix,
        isPlaintext: @escaping (String) -> Bool = SealedNotificationWorkspaces.isPlaintext) {
    guard let defaults else { return nil }
    self.defaults = defaults
    self.isPlaintext = isPlaintext
    prefix = "homeWidgets.v1" + suffix + "."
  }

  func load(_ kind: HomeWidgetKind, now: Date) -> HomeWidgetSnapshot? {
    guard let data = defaults.data(forKey: prefix + kind.rawValue), data.count <= 32 * 1024,
          let value = try? JSONDecoder().decode(HomeWidgetSnapshot.self, from: data),
          value.content.kind == kind, value.valid(at: now), value.owner == owner,
          isPlaintext(value.owner.workspaceId) else { return nil }
    return value
  }

  enum Update: Sendable {
    case bind(HomeWidgetOwner?)
    case clear(HomeWidgetKind)
    case publish(HomeWidgetSnapshot)
  }

  /// Returns only the timelines that need a reload. A hard clear also retires
  /// previously rendered entries when the underlying key is already gone.
  func apply(_ update: Update) -> [HomeWidgetKind] {
    switch update {
    case .bind(let next):
      guard next == nil || owner != next else { return [] }
      defaults.removeObject(forKey: ownerKey)
      for kind in HomeWidgetKind.allCases { defaults.removeObject(forKey: prefix + kind.rawValue) }
      if let next, let data = try? JSONEncoder().encode(next) { defaults.set(data, forKey: ownerKey) }
      return HomeWidgetKind.allCases
    case .clear(let kind):
      guard defaults.object(forKey: prefix + kind.rawValue) != nil else { return [] }
      defaults.removeObject(forKey: prefix + kind.rawValue)
      return [kind]
    case .publish(let snapshot):
      guard snapshot.owner == owner else { return [] }
      let kind = snapshot.content.kind
      // A concurrent classification change can arrive before the catalog
      // event. Hide every kind immediately. A matching scope can republish
      // after verification without requiring a second owner transition.
      guard isPlaintext(snapshot.owner.workspaceId) else {
        return HomeWidgetKind.allCases.flatMap { apply(.clear($0)) }
      }
      guard snapshot.valid(at: snapshot.updatedAt), let data = try? JSONEncoder().encode(snapshot),
            data.count <= 32 * 1024 else { return apply(.clear(kind)) }
      if let last = load(kind, now: snapshot.updatedAt),
         last.content == snapshot.content, last.workspaceName == snapshot.workspaceName, last.locale == snapshot.locale,
         kind == .tokens || snapshot.updatedAt.timeIntervalSince(last.updatedAt) < 300 { return [] }
      defaults.set(data, forKey: prefix + kind.rawValue)
      return [kind]
    }
  }
}
