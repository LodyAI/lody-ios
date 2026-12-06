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
