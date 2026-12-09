import Foundation

enum RemotePreviewTarget: Equatable, Sendable { case browser, iosSimulator, androidEmulator }

enum RemotePreviewDecision: Equatable, Sendable {
  case openBrowser, browserEmpty, openDevice(DevicePlatform), requiresMacOS
  case upgradeRequired(RemotePreviewTarget), ownerOnly, machineOffline
}

/// Pure eligibility and routing rules for the session More menu's Remote preview submenu.
enum SessionRemotePreview {
  static func isIosSimulatorDimmed(machineSimulator: String?) -> Bool { machineSimulator == nil }

  static func isBrowserServerStoppedError(_ errorCode: String?) -> Bool {
    errorCode == "port_not_listening" || errorCode == "local_server_unreachable"
  }

  private static let browserRuntimeErrorMatchers: [(token: String, key: String)] = [
    ("metadata_not_ready", "native.runtime.sessionNotSyncedRetry"),
    ("session_not_ready", "native.runtime.sessionNotSyncedRetry"),
    ("workspace_changed", "native.runtime.sessionNotSyncedRetry"),
    ("not_ready", "native.runtime.sessionNotSyncedRetry"),
    ("machine_unavailable", "session.remotePreview.machineOffline"),
    ("machine_offline", "session.remotePreview.machineOffline"),
    ("not_connected", "session.remotePreview.machineOffline"),
    ("disconnected", "session.remotePreview.machineOffline"),
    ("offline", "session.remotePreview.machineOffline"),
  ]

  static func browserErrorMessage(for error: Error, bundle: Bundle = .lody) -> String {
    if let settingsError = error as? SettingsError {
      return settingsError.description
    }
    if let outboxError = error as? OutboxError, outboxError == .scopeExpired {
      return String(localized: "native.runtime.sessionNotSyncedRetry", bundle: bundle)
    }
    let nsError = error as NSError
    let haystack = "\(error.localizedDescription) \(String(describing: error))".lowercased()
    for matcher in browserRuntimeErrorMatchers where AutoRefreshClassifier.containsToken(matcher.token, in: haystack) {
      return String(localized: String.LocalizationValue(matcher.key), bundle: bundle)
    }
    if nsError.domain == "LodyKit.DataRuntime" {
      return String(localized: "session.preview.generic", bundle: bundle)
    }
    let localized = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
    if !localized.isEmpty {
      return localized
    }
    return String(localized: "session.preview.generic", bundle: bundle)
  }

  static func evaluate(
    _ target: RemotePreviewTarget,
    sessionUserId: String?,
    currentUserId: String,
    machineSimulator: String?,
    machineEmulator: String?,
    machineCapabilities: [String: Int]?,
    machineOnline: Bool?,
    hasBrowserCandidate: Bool,
    hasCachedBrowser: Bool,
    iosRunning: Bool,
    androidRunning: Bool
  ) -> RemotePreviewDecision {
    if target == .iosSimulator, isIosSimulatorDimmed(machineSimulator: machineSimulator) { return .requiresMacOS }
    if let owner = sessionUserId, !owner.isEmpty, !currentUserId.isEmpty, owner != currentUserId { return .ownerOnly }
    switch target {
    case .browser:
      if !hasBrowserCandidate, let caps = machineCapabilities, !caps.isEmpty, (caps["previewControl"] ?? 0) < 1 {
        return .upgradeRequired(.browser)
      }
      if !hasBrowserCandidate { return .browserEmpty }
      return (!hasCachedBrowser && machineOnline == false) ? .machineOffline : .openBrowser
    case .iosSimulator:
      if machineSimulator == "upgrade-required" { return .upgradeRequired(.iosSimulator) }
      return (machineOnline == false && !iosRunning) ? .machineOffline : .openDevice(.ios)
    case .androidEmulator:
      if machineEmulator != "available" { return .upgradeRequired(.androidEmulator) }
      return (machineOnline == false && !androidRunning) ? .machineOffline : .openDevice(.android)
    }
  }
}
