import Foundation

struct PreferencesSnapshot: Codable, Equatable, Sendable {
  let accentColor: String
  let queuedMessageBehavior: String
}

enum LodyPreferences {
  private static let queuedKey = "queuedMessageBehavior"
  private static let developerKey = "developerModeEnabled"
  private static let roostKey = "roostHistoryExperimentEnabled"
  private static let rustRuntimeKey = "rustRuntimeBackendExperimentEnabled"
  private static let legacyWebViewFallbackKey = "legacyWebViewRuntimeFallbackEnabled"
  private static let liveActivitiesKey = "liveActivitiesEnabled"
  private static let readAloudLanguageKey = "readAloudLanguage"
  private static let readAloudVoiceKey = "readAloudVoice"
  private static let readAloudRateKey = "readAloudRate"

  static var developerModeEnabled: Bool { UserDefaults.standard.bool(forKey: developerKey) }
  static var roostHistoryEnabled: Bool { developerModeEnabled && UserDefaults.standard.bool(forKey: roostKey) }
  static var roostHistoryExperimentEnabled: Bool { UserDefaults.standard.bool(forKey: roostKey) }
  static var rustRuntimeEnabled: Bool { developerModeEnabled && UserDefaults.standard.bool(forKey: rustRuntimeKey) }
  static var rustRuntimeExperimentEnabled: Bool { UserDefaults.standard.bool(forKey: rustRuntimeKey) }
  static var legacyWebViewFallbackEnabled: Bool {
    developerModeEnabled && UserDefaults.standard.bool(forKey: legacyWebViewFallbackKey)
  }
  static var legacyWebViewFallbackExperimentEnabled: Bool {
    UserDefaults.standard.bool(forKey: legacyWebViewFallbackKey)
  }

  /// Lody's own Live Activity switch; on until the user turns it off. iOS Settings still has the final say.
  static var liveActivitiesEnabled: Bool { UserDefaults.standard.object(forKey: liveActivitiesKey) as? Bool ?? true }

  static func saveLiveActivities(_ enabled: Bool) {
    guard enabled != liveActivitiesEnabled else { return }
    UserDefaults.standard.set(enabled, forKey: liveActivitiesKey); changed()
  }
  /// A fixed read-aloud language, or nil to follow each message's language.
  static var readAloudLanguage: String? { UserDefaults.standard.string(forKey: readAloudLanguageKey) }
  /// A system voice identifier chosen for `readAloudLanguage`, or nil for the best installed voice.
  static var readAloudVoice: String? { UserDefaults.standard.string(forKey: readAloudVoiceKey) }

  /// Changing the language drops a voice chosen for the previous one.
  static func saveReadAloudLanguage(_ language: String?) {
    guard language != readAloudLanguage else { return }
    UserDefaults.standard.set(language, forKey: readAloudLanguageKey)
    UserDefaults.standard.removeObject(forKey: readAloudVoiceKey)
    changed()
  }
  /// A speaking rate key from `MessageSpeech.rates`, or nil to follow the system rate.
  static var readAloudRate: String? { UserDefaults.standard.string(forKey: readAloudRateKey) }
  static func saveReadAloudRate(_ rate: String?) {
    guard rate != readAloudRate else { return }
    UserDefaults.standard.set(rate, forKey: readAloudRateKey); changed()
  }
  static func saveReadAloudVoice(_ voice: String?) {
    guard voice != readAloudVoice else { return }
    UserDefaults.standard.set(voice, forKey: readAloudVoiceKey); changed()
  }
  static func saveDeveloperMode(_ enabled: Bool) {
    UserDefaults.standard.set(enabled, forKey: developerKey); changed()
  }
  static func saveRoostHistoryExperiment(_ enabled: Bool) {
    UserDefaults.standard.set(enabled, forKey: roostKey); changed()
  }
  static func saveRustRuntimeExperiment(_ enabled: Bool) {
    UserDefaults.standard.set(enabled, forKey: rustRuntimeKey); changed()
  }
  static func saveLegacyWebViewFallbackExperiment(_ enabled: Bool) {
    UserDefaults.standard.set(enabled, forKey: legacyWebViewFallbackKey); changed()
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
