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

/// Machine access & metadata resolution (includes cloud machines with wake/sleep metadata).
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
  var isCloud: Bool = false
  var cloud: CloudMachineDisplayInfo? = nil

  var id: String { item.id }
  var displayName: String { cloud?.displayName ?? (item.name.isEmpty ? item.id : item.name) }

  var osLabel: String {
    switch item.os.lowercased() {
    case "darwin": return "macOS"
    case "linux": return "Linux"
    case "win32", "windows": return "Windows"
    default: return item.os
    }
  }

  var symbol: String {
    if isCloud { return "cloud" }
    switch item.os.lowercased() {
    case "darwin": return "laptopcomputer"
    case "win32", "windows": return "desktopcomputer"
    default: return "server.rack"
    }
  }

  /// `Cloud · 4C · 8G · IAD` for cloud machines, else `Alice · macOS · v0.120.0`.
  var detailLine: String {
    if let cloud {
      var parts = [
        CloudMachineFormatting.badgeLabel(),
        CloudMachineFormatting.shapeCompactLabel(cloud.shape),
      ]
      if let region = CloudMachineFormatting.regionDisplayLabel(cloud.region) {
        parts.append(region)
      }
      return parts.joined(separator: " · ")
    }
    if isCloud {
      return CloudMachineFormatting.badgeLabel()
    }
    var parts: [String] = []
    if !access.isOwn { parts.append(ownerDisplayName) }
    if !osLabel.isEmpty { parts.append(osLabel) }
    if !item.cliVersion.isEmpty { parts.append("v\(item.cliVersion)") }
    return parts.joined(separator: " · ")
  }

  /// Online only counts while presence is live; otherwise the state is unknown.
  func online(presenceState: String) -> Bool? {
    if let cloud {
      return cloud.displayState == .awake
    }
    return presenceState == "live" ? item.online : nil
  }
}

enum MachinesProjection {
  static let searchThreshold = 8

  static func isCloud(_ item: MachineItemRecord, visibility: MachineVisibilityRecord?) -> Bool {
    if item.hostType == "cloud" { return true }
    let owner = visibility?.ownerUserId ?? item.ownerUserId
    return owner.hasPrefix("svc_ws_") || item.ownerUserId.hasPrefix("svc_ws_")
  }

  static func resolve(
    _ snapshot: MachinesSnapshot,
    cloudMachines: [String: CloudMachineDisplayInfo] = [:]
  ) -> [ResolvedMachine] {
    let visibilityById = Dictionary(
      snapshot.overlay.visibility.map { ($0.machineId, $0) },
      uniquingKeysWith: { _, last in last }
    )
    var seenIds = Set<String>()
    var results: [ResolvedMachine] = snapshot.machines.compactMap { item in
      let visibility = visibilityById[item.id]
      if snapshot.encrypted && isCloud(item, visibility: visibility) {
        return nil
      }
      seenIds.insert(item.id)
      let cloudInfo = snapshot.encrypted ? nil : cloudMachines[item.id]
      let cloudFlag = isCloud(item, visibility: visibility) || cloudInfo != nil
      var access = MachineAccess.resolve(
        machine: item, visibility: visibility,
        currentUserId: snapshot.userId,
        isWorkspaceAdmin: snapshot.overlay.isWorkspaceAdmin,
        isOnline: snapshot.presenceState == "live" && item.online
      )
      if cloudFlag {
        access.canDeleteOffline = false
      }
      let owner: String
      if cloudFlag {
        owner = CloudMachineFormatting.badgeLabel()
      } else {
        owner = snapshot.overlay.memberNames[access.ownerUserId].flatMap { $0.isEmpty ? nil : $0 }
          ?? text("ownerUnknown")
      }
      return ResolvedMachine(
        item: item,
        access: access,
        ownerDisplayName: owner,
        sharedWithTeam: cloudFlag ? false : (visibility?.sharedWithTeam ?? false),
        isCloud: cloudFlag,
        cloud: cloudInfo
      )
    }

    if !snapshot.encrypted {
      let extraClouds = cloudMachines.values
        .filter { !seenIds.contains($0.machineId) }
        .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
      for cloudInfo in extraClouds {
        let placeholder = MachineItemRecord(
          id: cloudInfo.machineId,
          name: cloudInfo.displayName,
          os: "linux",
          cliVersion: "",
          ownerUserId: "",
          hostType: "cloud",
          online: cloudInfo.displayState == .awake,
          projects: [],
          agents: []
        )
        results.append(ResolvedMachine(
          item: placeholder,
          access: MachineAccess(ownerUserId: "", isOwn: false, canDeleteOffline: false),
          ownerDisplayName: CloudMachineFormatting.badgeLabel(),
          sharedWithTeam: false,
          isCloud: true,
          cloud: cloudInfo
        ))
      }
    }
    return results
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

  /// Sharing is meaningful only for the owner, in a plaintext team workspace, once visibility is known.
  static func sharingApplies(_ machine: ResolvedMachine, snapshot: MachinesSnapshot) -> Bool {
    !machine.isCloud && machine.access.isOwn && !snapshot.encrypted && snapshot.overlay.isMultiMember && snapshot.overlay.visibilityLoaded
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

  var localizedMessage: String {
    switch self {
    case .readOnly: return MachinesProjection.text("errorReadOnly")
    case .conflict: return MachinesProjection.text("errorConflict")
    case .onlineBlocked: return MachinesProjection.text("errorOnline")
    case .unavailable: return MachinesProjection.text("errorFailed")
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
}
