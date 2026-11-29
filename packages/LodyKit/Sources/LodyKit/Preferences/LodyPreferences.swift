import Foundation

struct PreferencesSnapshot: Codable, Equatable, Sendable {
  let accentColor: String
  let queuedMessageBehavior: String
}

enum LodyPreferences {
  private static let queuedKey = "queuedMessageBehavior"
  private static let developerKey = "developerModeEnabled"
  private static let roostKey = "roostHistoryExperimentEnabled"
  private static let experimentalKey = "experimentalFeaturesEnabled"
  private static let todayExperimentKey = "todayExperimentEnabled"
  private static let liveActivitiesKey = "liveActivitiesEnabled"

  static var developerModeEnabled: Bool { UserDefaults.standard.bool(forKey: developerKey) }
  static var roostHistoryEnabled: Bool { developerModeEnabled && UserDefaults.standard.bool(forKey: roostKey) }
  static var roostHistoryExperimentEnabled: Bool { UserDefaults.standard.bool(forKey: roostKey) }

  /// User-facing experimental features master switch (not under Developer Mode, matching desktop/web).
  static var experimentalFeaturesEnabled: Bool { UserDefaults.standard.bool(forKey: experimentalKey) }
  static var todayExperimentEnabled: Bool { UserDefaults.standard.bool(forKey: todayExperimentKey) }
  static var todayFeatureEnabled: Bool { experimentalFeaturesEnabled && todayExperimentEnabled }

  /// Lody's own Live Activity switch; on until the user turns it off. iOS Settings still has the final say.
  static var liveActivitiesEnabled: Bool { UserDefaults.standard.object(forKey: liveActivitiesKey) as? Bool ?? true }

  static func saveLiveActivities(_ enabled: Bool) {
    guard enabled != liveActivitiesEnabled else { return }
    UserDefaults.standard.set(enabled, forKey: liveActivitiesKey); changed()
  }
  static func saveDeveloperMode(_ enabled: Bool) {
    UserDefaults.standard.set(enabled, forKey: developerKey); changed()
  }
  static func saveRoostHistoryExperiment(_ enabled: Bool) {
    UserDefaults.standard.set(enabled, forKey: roostKey); changed()
  }
  static func saveExperimentalFeatures(_ enabled: Bool) {
    guard enabled != experimentalFeaturesEnabled else { return }
    UserDefaults.standard.set(enabled, forKey: experimentalKey); changed()
  }
  static func saveTodayExperiment(_ enabled: Bool) {
    guard enabled != todayExperimentEnabled else { return }
    UserDefaults.standard.set(enabled, forKey: todayExperimentKey); changed()
  }

  static var snapshot: PreferencesSnapshot {
    PreferencesSnapshot(
      accentColor: "ink",
      queuedMessageBehavior: queuedMessageBehavior
    )
  }

  static var json: String {
    (try? JSONEncoder().encode(snapshot)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
  }

  static var queuedMessageBehavior: String {
    UserDefaults.standard.string(forKey: queuedKey) == "guide" ? "guide" : "queue"
  }

  static func saveQueuedMessageBehavior(_ value: String) {
    let next = value == "guide" ? "guide" : "queue"
    guard next != queuedMessageBehavior else { return }
    UserDefaults.standard.set(next, forKey: queuedKey)
    changed()
  }

  private static func changed() {
    DispatchQueue.main.async {
      NotificationCenter.default.post(name: .lodyPreferencesDidChange, object: nil)
    }
  }
}

extension Notification.Name {
  static let lodyPreferencesDidChange = Notification.Name("LodyPreferencesDidChange")
}
