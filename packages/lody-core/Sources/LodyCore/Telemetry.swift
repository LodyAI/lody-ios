import Foundation

public struct MobileTelemetryConfig: Equatable, Sendable {
  public let apiKey: String
  public let host: String
  public let appVersion: String
  public let osVersion: String
  public let nativePlatform: String
  public let lib: String
  public let osName: String

  public init(
    apiKey: String,
    host: String,
    appVersion: String,
    osVersion: String,
    nativePlatform: String = "ios",
    lib: String = "iOS",
    osName: String = "iOS"
  ) {
    self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    var normalizedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
    while normalizedHost.hasSuffix("/") {
      normalizedHost.removeLast()
    }
    self.host = normalizedHost
    self.appVersion = appVersion.trimmingCharacters(in: .whitespacesAndNewlines)
    self.osVersion = osVersion.trimmingCharacters(in: .whitespacesAndNewlines)
    self.nativePlatform = nativePlatform
    self.lib = lib
    self.osName = osName
  }

  public var isConfigured: Bool {
    guard !apiKey.isEmpty, host.hasPrefix("https://"), let url = URL(string: host) else {
      return false
    }
    return url.scheme?.lowercased() == "https" && url.host != nil
  }

  public var captureURL: URL? {
    guard isConfigured else { return nil }
    return URL(string: host + "/capture/")
  }
}

public enum MobileTelemetryValidator {
  public static func isValidAccountId(_ value: String) -> Bool {
    guard !value.isEmpty, value.count <= 128 else { return false }
    for scalar in value.unicodeScalars {
      let ok =
        (scalar.value >= 0x30 && scalar.value <= 0x39)
        || (scalar.value >= 0x41 && scalar.value <= 0x5A)
        || (scalar.value >= 0x61 && scalar.value <= 0x7A)
        || scalar.value == 0x2D
        || scalar.value == 0x5F
      if !ok { return false }
    }
    return true
  }

  public static func utcDayKey(_ date: Date) -> String {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
    let parts = calendar.dateComponents([.year, .month, .day], from: date)
    let year = parts.year ?? 1970
    let month = parts.month ?? 1
    let day = parts.day ?? 1
    return String(format: "%04d-%02d-%02d", year, month, day)
  }

  public static func iso8601UTC(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    return formatter.string(from: date)
  }
}

public enum MobileTelemetryPayload {
  public static func activeEventBody(
    config: MobileTelemetryConfig,
    userId: String,
    timestamp: Date
  ) -> Data? {
    guard config.isConfigured, MobileTelemetryValidator.isValidAccountId(userId) else {
      return nil
    }
    var properties: [String: Any] = [
      "user_id": userId,
      "platform": "mobile",
      "native_platform": config.nativePlatform,
      "$lib": config.lib,
      "$os": config.osName,
      "$process_person_profile": false,
    ]
    if !config.appVersion.isEmpty {
      properties["$lib_version"] = config.appVersion
    }
    if !config.osVersion.isEmpty {
      properties["$os_version"] = config.osVersion
    }
    let body: [String: Any] = [
      "api_key": config.apiKey,
      "event": "app/active",
      "distinct_id": userId,
      "properties": properties,
      "timestamp": MobileTelemetryValidator.iso8601UTC(timestamp),
    ]
    return try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
  }
}

public protocol MobileTelemetryDayStore: Sendable {
  func lastRecordedDay(for accountId: String) -> String?
  func setLastRecordedDay(_ day: String?, for accountId: String)
  func clearAll()
}

public actor MobileTelemetryCoordinator {
  public typealias FetchPreference = @Sendable () async throws -> Bool
  public typealias SendEvent = @Sendable (URL, Data) async throws -> Bool

  private let config: MobileTelemetryConfig
  private let dayStore: any MobileTelemetryDayStore
  private let now: @Sendable () -> Date
  private let fetchPreference: FetchPreference
  private let sendEvent: SendEvent

  private var activeAccountId: String?
  private var preferenceByAccount: [String: Bool] = [:]
  private var epoch: UInt64 = 0
  private var inFlightKey: String?

  public init(
    config: MobileTelemetryConfig,
    dayStore: any MobileTelemetryDayStore,
    now: @escaping @Sendable () -> Date = { Date() },
    fetchPreference: @escaping FetchPreference,
    sendEvent: @escaping SendEvent
  ) {
    self.config = config
    self.dayStore = dayStore
    self.now = now
    self.fetchPreference = fetchPreference
    self.sendEvent = sendEvent
  }

  public func recordActiveIfAllowed(accountId: String) async {
    guard let captureURL = config.captureURL, MobileTelemetryValidator.isValidAccountId(accountId) else {
      return
    }
    if activeAccountId != accountId {
      activeAccountId = accountId
      epoch &+= 1
      inFlightKey = nil
    }
    if preferenceByAccount[accountId] == false {
      return
    }
    let timestamp = now()
    let today = MobileTelemetryValidator.utcDayKey(timestamp)
    if dayStore.lastRecordedDay(for: accountId) == today {
      return
    }
    let key = "\(accountId):\(today)"
    if inFlightKey == key {
      return
    }
    inFlightKey = key
    let capturedEpoch = epoch
    defer {
      if inFlightKey == key {
        inFlightKey = nil
      }
    }

    let allowed: Bool
    do {
      allowed = try await fetchPreference()
    } catch {
      return
    }
    guard epoch == capturedEpoch, activeAccountId == accountId else {
      return
    }
    preferenceByAccount[accountId] = allowed
    if !allowed {
      dayStore.setLastRecordedDay(nil, for: accountId)
      return
    }

    guard let body = MobileTelemetryPayload.activeEventBody(
      config: config,
      userId: accountId,
      timestamp: timestamp
    ) else {
      return
    }

    let delivered: Bool
    do {
      delivered = try await sendEvent(captureURL, body)
    } catch {
      return
    }
    guard delivered, epoch == capturedEpoch, activeAccountId == accountId else {
      return
    }
    if preferenceByAccount[accountId] != false {
      dayStore.setLastRecordedDay(today, for: accountId)
    }
  }

  public func applyPreference(accountId: String, enabled: Bool) {
    epoch &+= 1
    inFlightKey = nil
    preferenceByAccount[accountId] = enabled
    if !enabled {
      dayStore.setLastRecordedDay(nil, for: accountId)
    }
  }

  public func clear() {
    epoch &+= 1
    inFlightKey = nil
    activeAccountId = nil
    preferenceByAccount.removeAll()
    dayStore.clearAll()
  }
}
