import Foundation
import Testing
@testable import LodyCore

private final class InMemoryDayStore: MobileTelemetryDayStore, @unchecked Sendable {
  private let lock = NSLock()
  private var days: [String: String] = [:]

  func lastRecordedDay(for accountId: String) -> String? {
    lock.withLock { days[accountId] }
  }

  func setLastRecordedDay(_ day: String?, for accountId: String) {
    lock.withLock {
      if let day {
        days[accountId] = day
      } else {
        days.removeValue(forKey: accountId)
      }
    }
  }

  func clearAll() {
    lock.withLock { days.removeAll() }
  }
}

private final class SendRecorder: @unchecked Sendable {
  private let lock = NSLock()
  private var entries: [(URL, Data)] = []

  func append(_ url: URL, _ data: Data) {
    lock.withLock { entries.append((url, data)) }
  }

  var all: [(URL, Data)] {
    lock.withLock { entries }
  }
}

private final class ClockBox: @unchecked Sendable {
  private let lock = NSLock()
  private var value: Date

  init(_ date: Date) { self.value = date }

  var current: Date {
    get { lock.withLock { value } }
    set { lock.withLock { value = newValue } }
  }
}

private struct PreferenceError: Error {}

@Suite("MobileTelemetry")
struct TelemetryTests {
  private let config = MobileTelemetryConfig(
    apiKey: "phc_test_key",
    host: "https://us.i.posthog.com/",
    appVersion: "1.2.3",
    osVersion: "18.4"
  )

  @Test("sends minimal app/active payload once per UTC day and rolls over on the next day")
  func dailyDeduplicationAndRollover() async throws {
    let store = InMemoryDayStore()
    let sent = SendRecorder()
    let clock = ClockBox(Date(timeIntervalSince1970: 1_796_464_800)) // 2026-12-05T10:00:00Z
    let coordinator = MobileTelemetryCoordinator(
      config: config,
      dayStore: store,
      now: { clock.current },
      fetchPreference: { true },
      sendEvent: { url, body in
        sent.append(url, body)
        return true
      }
    )

    await coordinator.recordActiveIfAllowed(accountId: "user_opaque_42")
    await coordinator.recordActiveIfAllowed(accountId: "user_opaque_42")
    #expect(sent.all.count == 1)

    let first = try #require(sent.all.first)
    #expect(first.0.absoluteString == "https://us.i.posthog.com/capture/")
    let json = try #require(JSONSerialization.jsonObject(with: first.1) as? [String: Any])
    #expect(json["api_key"] as? String == "phc_test_key")
    #expect(json["event"] as? String == "app/active")
    #expect(json["distinct_id"] as? String == "user_opaque_42")
    let props = try #require(json["properties"] as? [String: Any])
    #expect(props["user_id"] as? String == "user_opaque_42")
    #expect(props["platform"] as? String == "mobile")
    #expect(props["native_platform"] as? String == "ios")
    #expect(props["$lib"] as? String == "iOS")
    #expect(props["$lib_version"] as? String == "1.2.3")
    #expect(props["$os"] as? String == "iOS")
    #expect(props["$os_version"] as? String == "18.4")
    #expect(props["$process_person_profile"] as? Bool == false)
    #expect(props["workspace_id"] == nil)
    #expect(props["session_id"] == nil)

    // Next UTC day sends once more.
    clock.current = Date(timeIntervalSince1970: 1_796_515_260) // 2026-12-06T00:01:00Z
    await coordinator.recordActiveIfAllowed(accountId: "user_opaque_42")
    #expect(sent.all.count == 2)
  }

  @Test("honors opt-out preference and fails closed on preference fetch error")
  func optOutAndFailClosed() async {
    let store = InMemoryDayStore()
    let sent = SendRecorder()
    let optedOut = MobileTelemetryCoordinator(
      config: config,
      dayStore: store,
      fetchPreference: { false },
      sendEvent: { url, body in
        sent.append(url, body)
        return true
      }
    )
    await optedOut.recordActiveIfAllowed(accountId: "user_1")
    #expect(sent.all.isEmpty)
    #expect(store.lastRecordedDay(for: "user_1") == nil)

    let failing = MobileTelemetryCoordinator(
      config: config,
      dayStore: store,
      fetchPreference: { throw PreferenceError() },
      sendEvent: { url, body in
        sent.append(url, body)
        return true
      }
    )
    await failing.recordActiveIfAllowed(accountId: "user_1")
    #expect(sent.all.isEmpty)
  }

  @Test("applies opt-out toggle and clears local day markers immediately")
  func applyPreferenceAndClear() async {
    let store = InMemoryDayStore()
    let sent = SendRecorder()
    let coordinator = MobileTelemetryCoordinator(
      config: config,
      dayStore: store,
      now: { Date(timeIntervalSince1970: 1_796_464_800) },
      fetchPreference: { true },
      sendEvent: { url, body in
        sent.append(url, body)
        return true
      }
    )

    await coordinator.recordActiveIfAllowed(accountId: "user_1")
    #expect(sent.all.count == 1)
    #expect(store.lastRecordedDay(for: "user_1") == "2026-12-05")

    await coordinator.applyPreference(accountId: "user_1", enabled: false)
    #expect(store.lastRecordedDay(for: "user_1") == nil)
    await coordinator.recordActiveIfAllowed(accountId: "user_1")
    #expect(sent.all.count == 1)

    await coordinator.applyPreference(accountId: "user_1", enabled: true)
    await coordinator.recordActiveIfAllowed(accountId: "user_1")
    #expect(sent.all.count == 2)

    await coordinator.clear()
    #expect(store.lastRecordedDay(for: "user_1") == nil)
  }

  @Test("stays inert when unconfigured or given invalid account identifiers")
  func unconfiguredAndInvalidId() async {
    let store = InMemoryDayStore()
    let sent = SendRecorder()
    let unconfigured = MobileTelemetryCoordinator(
      config: MobileTelemetryConfig(apiKey: "", host: "", appVersion: "1.0.0", osVersion: "18.0"),
      dayStore: store,
      fetchPreference: { true },
      sendEvent: { url, body in
        sent.append(url, body)
        return true
      }
    )
    await unconfigured.recordActiveIfAllowed(accountId: "user_1")
    #expect(sent.all.isEmpty)

    let configured = MobileTelemetryCoordinator(
      config: config,
      dayStore: store,
      fetchPreference: { true },
      sendEvent: { url, body in
        sent.append(url, body)
        return true
      }
    )
    await configured.recordActiveIfAllowed(accountId: "local:synthetic")
    await configured.recordActiveIfAllowed(accountId: "user@example.com")
    #expect(sent.all.isEmpty)
  }
}
