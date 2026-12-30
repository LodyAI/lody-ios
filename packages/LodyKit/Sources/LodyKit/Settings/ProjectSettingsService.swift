import Foundation
import LodyCore

/// Target project opened in Level 2 `ProjectDetailController`.
enum ProjectSettingsTarget: Equatable, Sendable {
  case local(LocalProjectTarget)
  case github(GitHubProjectRow)

  struct LocalProjectTarget: Equatable, Sendable {
    var machineId: String
    var machineName: String
    var machineOs: String
    var machineStatus: String // "online", "offline", "unknown"
    var localProjectId: String
    var name: String
    var rootPath: String
    var owned: Bool
    var sharedCloud: Bool = false
    /// Nil when registration state is unknown (before live read or machine list failure).
    var visibilityRow: VisibilityRow?
    var conversationCount: Int

    var canManageResources: Bool { owned || sharedCloud }
    /// The path is empty when the machine's catalog has no such project, so there is no name to write.
    var canRename: Bool { canManageResources && !rootPath.isEmpty }
  }

  var title: String {
    switch self {
    case .local(let item): return item.name
    case .github(let repo): return repo.name.isEmpty ? repo.repoFullName : repo.name
    }
  }

  var location: String {
    switch self {
    case .local(let item): return item.canManageResources ? item.rootPath : ""
    case .github(let repo): return repo.repoFullName
    }
  }

  var isLocal: Bool {
    if case .local = self { return true }
    return false
  }
}

/// Runtime bridge service for project-level settings (Worktree, Default MCP, History Sync, Delete).
@MainActor
struct ProjectSettingsService: Sendable {
  var call: @MainActor (RuntimeContract.ProjectSettingsParams) async throws -> RuntimeContract.ProjectSettingsResult
  var visibility: VisibilityService

  static var live: ProjectSettingsService {
    ProjectSettingsService(
      call: { params in
        guard let runtime = DataRuntime.current, runtime.workspace == params.workspaceId else {
          throw CocoaError(.fileReadUnknown)
        }
        return try await runtime.workspaceCall(RuntimeContract.Calls.ProjectSettings.self) { _, _ in params }
      },
      visibility: ProjectVisibilityController.cloud
    )
  }

  /// Detects `export VAR=...` / `$env:VAR = ...` so the editor can show a concise hint.
  static func scriptSetsEphemeralEnv(shell: String, script: String) -> Bool {
    guard !script.isEmpty else { return false }
    if shell == "powershell" {
      return script.range(of: #"\$env:[A-Za-z_]\w*\s*="#, options: .regularExpression) != nil
        || script.range(of: #"\[Environment\]::SetEnvironmentVariable"#, options: [.regularExpression, .caseInsensitive]) != nil
    }
    return script.range(of: #"(^|[\n;&|])\s*export\s+[A-Za-z_]"#, options: .regularExpression) != nil
  }

  static func worktreePlaceholder(shell: String, phase: String) -> String {
    if phase == "cleanup" {
      return shell == "powershell"
        ? "Remove-Item -Recurse -Force node_modules -ErrorAction SilentlyContinue"
        : "rm -rf node_modules"
    }
    return shell == "powershell"
      ? "Copy-Item .env.example .env\npnpm install"
      : "cp .env.example .env\npnpm install"
  }
}

private extension RuntimeContract.ProjectSettingsParams {
  var workspaceId: String {
    switch self {
    case .getWorktree(let p): return p.workspaceId
    case .setWorktree(let p): return p.workspaceId
    case .getDefaultMcp(let p): return p.workspaceId
    case .setDefaultMcp(let p): return p.workspaceId
    case .getHistory(let p): return p.workspaceId
    case .syncHistory(let p): return p.workspaceId
    case .importHistory(let p): return p.workspaceId
    case .resolveHistoryConflict(let p): return p.workspaceId
    case .deleteLocalProject(let p): return p.workspaceId
    case .renameLocalProject(let p): return p.workspaceId
    }
  }
}
