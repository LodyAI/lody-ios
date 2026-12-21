import Foundation
import LodyCore
import UIKit

struct MachineVisibilityRecord: Codable, Sendable, Equatable {
  var machineId: String
  var ownerUserId: String
  var sharedWithTeam: Bool
  var updatedAt: Double
}

struct MachineProjectRef: Codable, Sendable, Equatable {
  var id: String
  var localProjectId: String
  var name: String
  var rootPath: String
}

struct MachineAgentRef: Codable, Sendable, Equatable {
  var id: String
  var name: String
  var cliType: String?
  var agentType: String?
}

struct MachineItemRecord: Codable, Sendable, Equatable {
  var id: String
  var name: String
  var os: String
  var cliVersion: String
  var ownerUserId: String
  var hostType: String
  var online: Bool
  var projects: [MachineProjectRef]
  var agents: [MachineAgentRef]
}

struct MachineOverlay: Codable, Sendable, Equatable {
  var visibility: [MachineVisibilityRecord] = []
  var memberNames: [String: String] = [:]
  var isWorkspaceAdmin = false
  var isMultiMember = false
  var visibilityLoaded = false
}

struct MachinesSnapshot: Codable, Sendable, Equatable {
  var userId: String
  var workspaceId: String
  var encrypted: Bool
  var presenceState: String
  var machines: [MachineItemRecord]
  var overlay: MachineOverlay
}

/// Personal machines only: cloud machines are not managed on mobile.
struct MachineAccess: Equatable, Sendable {
  var ownerUserId: String
  var isOwn: Bool
  var canDeleteOffline: Bool

  static func resolve(
    machine: MachineItemRecord,
    visibility: MachineVisibilityRecord?,
    currentUserId: String,
    isWorkspaceAdmin: Bool,
    isOnline: Bool
  ) -> MachineAccess {
    let recorded = visibility?.ownerUserId ?? ""
    let owner = (recorded.isEmpty ? machine.ownerUserId : recorded).trimmingCharacters(in: .whitespaces)
    let isOwn = !currentUserId.isEmpty && owner == currentUserId
    return MachineAccess(
      ownerUserId: owner,
      isOwn: isOwn,
      canDeleteOffline: !isOnline && (isOwn || isWorkspaceAdmin)
    )
  }
}

struct ResolvedMachine: Equatable, Sendable {
  var item: MachineItemRecord
  var access: MachineAccess
  var ownerDisplayName: String
  var sharedWithTeam: Bool

  var id: String { item.id }
  var displayName: String { item.name.isEmpty ? item.id : item.name }

  var osLabel: String {
    switch item.os.lowercased() {
    case "darwin": return "macOS"
    case "linux": return "Linux"
    case "win32", "windows": return "Windows"
    default: return item.os
    }
  }

  var symbol: String {
    switch item.os.lowercased() {
    case "darwin": return "laptopcomputer"
    case "win32", "windows": return "desktopcomputer"
    default: return "server.rack"
    }
  }

  /// `Alice · macOS · v0.120.0` for a teammate, `macOS · v0.120.0` for the user's own machine.
  var detailLine: String {
    var parts: [String] = []
    if !access.isOwn { parts.append(ownerDisplayName) }
    if !osLabel.isEmpty { parts.append(osLabel) }
    if !item.cliVersion.isEmpty { parts.append("v\(item.cliVersion)") }
    return parts.joined(separator: " · ")
  }

  /// Online only counts while presence is live; otherwise the state is unknown.
  func online(presenceState: String) -> Bool? {
    presenceState == "live" ? item.online : nil
  }
}

enum MachinesProjection {
  static let searchThreshold = 8

  static func isCloud(_ item: MachineItemRecord, visibility: MachineVisibilityRecord?) -> Bool {
    if item.hostType == "cloud" { return true }
    let owner = visibility?.ownerUserId ?? item.ownerUserId
    return owner.hasPrefix("svc_ws_") || item.ownerUserId.hasPrefix("svc_ws_")
  }

  static func resolve(_ snapshot: MachinesSnapshot) -> [ResolvedMachine] {
    let visibilityById = Dictionary(
      snapshot.overlay.visibility.map { ($0.machineId, $0) },
      uniquingKeysWith: { _, last in last }
    )
    return snapshot.machines.compactMap { item in
      let visibility = visibilityById[item.id]
      guard !isCloud(item, visibility: visibility) else { return nil }
      let access = MachineAccess.resolve(
        machine: item, visibility: visibility,
        currentUserId: snapshot.userId,
        isWorkspaceAdmin: snapshot.overlay.isWorkspaceAdmin,
        isOnline: snapshot.presenceState == "live" && item.online
      )
      let owner = snapshot.overlay.memberNames[access.ownerUserId].flatMap { $0.isEmpty ? nil : $0 }
        ?? text("ownerUnknown")
      return ResolvedMachine(
        item: item, access: access, ownerDisplayName: owner,
        sharedWithTeam: visibility?.sharedWithTeam ?? false
      )
    }
  }

  /// The user's machines, then teammates'; each online first, then by name.
  static func groups(_ machines: [ResolvedMachine], presenceState: String) -> (mine: [ResolvedMachine], team: [ResolvedMachine]) {
    let sorted = machines.sorted { lhs, rhs in
      let left = lhs.online(presenceState: presenceState) == true
      let right = rhs.online(presenceState: presenceState) == true
      if left != right { return left }
      return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
    }
    return (sorted.filter { $0.access.isOwn }, sorted.filter { !$0.access.isOwn })
  }

  static func filter(_ machines: [ResolvedMachine], query: String) -> [ResolvedMachine] {
    let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !needle.isEmpty else { return machines }
    return machines.filter { machine in
      [machine.displayName, machine.osLabel, machine.access.isOwn ? "" : machine.ownerDisplayName]
        .contains { $0.lowercased().contains(needle) }
    }
  }

  static func encryptedSharingApplies(_ machine: ResolvedMachine, snapshot: MachinesSnapshot) -> Bool {
    snapshot.encrypted && machine.access.isOwn
  }

  /// The plaintext switch requires team visibility. Encrypted policies are read separately.
  static func sharingApplies(_ machine: ResolvedMachine, snapshot: MachinesSnapshot) -> Bool {
    machine.access.isOwn && !snapshot.encrypted && snapshot.overlay.isMultiMember && snapshot.overlay.visibilityLoaded
  }

  static func showsPrivateMark(_ machine: ResolvedMachine, snapshot: MachinesSnapshot) -> Bool {
    sharingApplies(machine, snapshot: snapshot) && !machine.sharedWithTeam
  }

  static func text(_ key: String) -> String {
    String(localized: String.LocalizationValue("machines." + key), bundle: .lody)
  }
}

enum MachineSettingsError: Error, Equatable {
  case readOnly
  case conflict
  case onlineBlocked
  case unavailable
  /// The machine did not answer in time (a ping reads "Ping timed out").
  case timeout

  var localizedMessage: String {
    switch self {
    case .readOnly: return MachinesProjection.text("errorReadOnly")
    case .conflict: return MachinesProjection.text("errorConflict")
    case .onlineBlocked: return MachinesProjection.text("errorOnline")
    case .unavailable, .timeout: return MachinesProjection.text("errorFailed")
    }
  }

  static func message(_ error: Error) -> String {
    (error as? MachineSettingsError ?? .unavailable).localizedMessage
  }
}

@MainActor
struct MachinesService {
  var scope: @MainActor () -> (userId: String, workspaceId: String, encrypted: Bool)?
  var load: @MainActor (String, String, Bool) async throws -> MachinesSnapshot
  var rename: @MainActor (String, String, String, String, String) async throws -> Void
  var removeOffline: @MainActor (String, String, String, Bool) async throws -> Void
  var ping: @MainActor (String, String, String) async throws -> Int
  var setShared: @MainActor (String, String, Bool) async throws -> Void
  var credentialCount: @MainActor (String, String) async throws -> Int
  var revokeCredentials: @MainActor (String, String) async throws -> Int
  var encryptedSharing: MachineSharingService = .live
}

extension Notification.Name {
  /// A machine's ping started or finished; `object` is the machine id.
  static let lodyMachinePingChanged = Notification.Name("lody.machine-ping-changed")
}

/// Desktop's machine ping, shared by Settings › Machines and AI Providers: one ping per machine at a
/// time, and the last result per machine id kept in memory for the app session, so the Machines list
/// can show the latency on that machine's row.
@MainActor
enum MachinePingStore {
  enum State: Equatable {
    case running
    case latency(Int)
    case failed(String)
  }

  private static var states: [String: State] = [:]
  /// The last successful latency, kept through a later ping that runs or fails.
  private static var latencies: [String: Int] = [:]

  static func state(_ machineId: String) -> State? { states[machineId] }

  /// "42 ms" after the machine's last successful ping in this session.
  static func latencyText(_ machineId: String) -> String? {
    guard let ms = latencies[machineId] else { return nil }
    return String.localizedStringWithFormat(String(localized: "settings.agent.machinePing.latency", bundle: .lody), ms)
  }

  static func ping(_ machineId: String, run: @escaping @MainActor () async throws -> Int) {
    guard states[machineId] != .running else { return }
    states[machineId] = .running
    changed(machineId)
    Task { @MainActor in
      let next: State
      do {
        next = .latency(try await run())
      } catch MachineSettingsError.timeout {
        next = .failed(String(localized: "settings.agent.machinePing.timeout", bundle: .lody))
      } catch {
        next = .failed(String(localized: "settings.agent.machinePing.failed", bundle: .lody))
      }
      states[machineId] = next
      if case .latency(let ms) = next { latencies[machineId] = ms }
      changed(machineId)
    }
  }

  /// The Ping row: "…" while it runs, then the latency in green or why it failed in red.
  static func row(id: String, machineId: String, enabled: Bool) -> LodyListRow {
    var row = LodyListRow()
    row.id = id
    row.image = "waveform.path.ecg"
    row.title = String(localized: "settings.agent.machinePing.button", bundle: .lody)
    let state = states[machineId]
    row.action = enabled && state != .running
    switch state {
    case .running?: row.valueSegments = [LodyListValueSegment(text: "…")]
    case .latency?: row.valueSegments = [LodyListValueSegment(text: latencyText(machineId) ?? "", tint: "green")]
    case .failed(let message)?: row.valueSegments = [LodyListValueSegment(text: message, tint: "danger")]
    case nil: break
    }
    return row
  }

  private static func changed(_ machineId: String) {
    NotificationCenter.default.post(name: .lodyMachinePingChanged, object: machineId)
  }
}
