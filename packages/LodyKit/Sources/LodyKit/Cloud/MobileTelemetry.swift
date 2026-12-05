import Foundation
import UIKit
import LodyCore

private final class UserDefaultsTelemetryDayStore: MobileTelemetryDayStore, @unchecked Sendable {
  private let lock = NSLock()
  private let defaults: UserDefaults
  private let prefix: String

  init(defaults: UserDefaults = .standard, storageSuffix: String = BackendEnvironment.storageSuffix) {
    self.defaults = defaults
    self.prefix = "lody.telemetry.lastActiveDay\(storageSuffix)."
  }

  func lastRecordedDay(for accountId: String) -> String? {
    lock.withLock {
      defaults.string(forKey: prefix + accountId)
    }
  }

  func setLastRecordedDay(_ day: String?, for accountId: String) {
    lock.withLock {
      if let day {
        defaults.set(day, forKey: prefix + accountId)
      } else {
        defaults.removeObject(forKey: prefix + accountId)
      }
    }
  }

  func clearAll() {
    lock.withLock {
      for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
        defaults.removeObject(forKey: key)
      }
    }
  }
}

private final class NoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
}

private let telemetrySession: URLSession = {
  let configuration = URLSessionConfiguration.ephemeral
  configuration.httpShouldSetCookies = false
  configuration.httpCookieAcceptPolicy = .never
  configuration.urlCache = nil
  configuration.timeoutIntervalForRequest = 10
  configuration.timeoutIntervalForResource = 10
  return URLSession(configuration: configuration, delegate: NoRedirectSessionDelegate(), delegateQueue: nil)
}()

@MainActor
final class MobileTelemetry {
  static let shared = MobileTelemetry()

  private let coordinator: MobileTelemetryCoordinator
  private var currentAccountId: String?

  init() {
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    let config = MobileTelemetryConfig(
      apiKey: BackendEnvironment.postHogKey,
      host: BackendEnvironment.postHogHost,
      appVersion: version,
      osVersion: UIDevice.current.systemVersion,
      nativePlatform: "ios",
      lib: "iOS",
      osName: "iOS"
    )
    self.coordinator = MobileTelemetryCoordinator(
      config: config,
      dayStore: UserDefaultsTelemetryDayStore(),
      fetchPreference: {
        try await PreferencesController.accountSharing(nil)
      },
      sendEvent: { url, body in
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let (_, response) = try await telemetrySession.data(for: request)
        guard let http = response as? HTTPURLResponse else { return false }
        return (200...299).contains(http.statusCode)
      }
    )
  }

  func reconcile(accountId: String?) {
    guard !LodyUIVerify.enabled else { return }
    guard let accountId else {
      currentAccountId = nil
      Task { await coordinator.clear() }
      return
    }
    currentAccountId = accountId
    Task { await coordinator.recordActiveIfAllowed(accountId: accountId) }
  }

  func applyPreference(accountId: String, enabled: Bool) {
    guard !LodyUIVerify.enabled else { return }
    Task {
      await coordinator.applyPreference(accountId: accountId, enabled: enabled)
      if enabled, currentAccountId == accountId {
        await coordinator.recordActiveIfAllowed(accountId: accountId)
      }
    }
  }
}
