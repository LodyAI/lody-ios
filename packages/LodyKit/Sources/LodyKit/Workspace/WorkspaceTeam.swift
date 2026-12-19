import Foundation

enum WorkspaceRole: String, Equatable, Sendable {
  case owner, admin, member

  init(rawRole: String) {
    let roles = Set(rawRole.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
    if roles.contains("owner") {
      self = .owner
    } else if roles.contains("admin") {
      self = .admin
    } else {
      self = .member
    }
  }

  var canEditWorkspace: Bool { self == .owner || self == .admin }
  var canDeleteWorkspace: Bool { self == .owner }
}

enum WorkspaceTeamRole: String, CaseIterable, Sendable {
  case member, admin
}

struct WorkspaceTeamMember: Equatable, Sendable {
  /// The membership id, which role changes and removal address.
  let id: String
  let userId: String
  let name: String
  let email: String
  let image: String?
  /// Better Auth role list (`owner`, `admin`, `member`, comma separated).
  let role: String

  var resolvedRole: WorkspaceRole { WorkspaceRole(rawRole: role) }
  var isOwner: Bool { resolvedRole == .owner }
  var isAdmin: Bool { resolvedRole.canEditWorkspace }
  /// The role shown on the row; web `organization.role.*`.
  var displayRole: String { resolvedRole.rawValue }
}

struct WorkspaceInvitation: Equatable, Sendable {
  let id: String
  let email: String
  let role: String
  let status: String
  let expiresAt: Date?
}

struct WorkspaceTeam: Equatable, Sendable {
  var members: [WorkspaceTeamMember]
  var invitations: [WorkspaceInvitation]

  /// Web Settings › Members: the signed-in user first, then the server's order.
  func sorted(userId: String) -> [WorkspaceTeamMember] {
    members.filter { $0.userId == userId } + members.filter { $0.userId != userId }
  }

  func pending(now: Date = Date()) -> [WorkspaceInvitation] {
    invitations.filter { $0.status == "pending" && ($0.expiresAt.map { $0 > now } ?? true) }
  }

  func me(_ userId: String) -> WorkspaceTeamMember? { members.first { $0.userId == userId } }

  /// Owners and admins manage everyone except owners and themselves on Better Auth (plaintext workspaces only).
  /// Encrypted workspaces use signed ledger actions in `E2EESecuritySettingsController` instead.
  func canManage(_ member: WorkspaceTeamMember, userId: String, encrypted: Bool) -> Bool {
    !encrypted && me(userId)?.isAdmin == true && !member.isOwner && member.userId != userId
  }

  func canInvite(userId: String, encrypted: Bool) -> Bool { !encrypted && me(userId)?.isAdmin == true }

  /// The only owner cannot leave (Better Auth refuses). Encrypted workspaces manage removal in
  /// Encryption & Devices (owner-only) and leaving/role changes on desktop.
  func canLeave(userId: String, encrypted: Bool) -> Bool {
    guard !encrypted, let me = me(userId) else { return false }
    return !me.isOwner
  }
}
