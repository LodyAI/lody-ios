import LodyCore
import UIKit

@MainActor
final class ProjectVisibilityPreviewController: ProjectVisibilityController {
  init() {
    let fixture = ProjectVisibilityFixture()
    let catalog = SettingsCatalog(
      projects: [
        SettingsProject(id: "m1:local:history", machineId: "m1", name: "Local project", rootPath: ""),
        SettingsProject(id: "m1:local:same", machineId: "m1", name: "lody-mobile", rootPath: "/Users/leon/work/lody-mobile"),
        SettingsProject(id: "m1:local:unregistered", machineId: "m1", name: "design-system", rootPath: "/Users/leon/work/design-system"),
        SettingsProject(id: "m2:local:same", machineId: "m2", name: "backend-api", rootPath: "/Users/alice/backend-api"),
      ],
      machineNames: ["m1": "Studio Mac", "m2": "Alice MacBook"],
      machineOs: ["m1": "darwin", "m2": "darwin"],
      machineOwners: ["m1": "owner", "m2": "teammate"],
      sessionCounts: ["m1:local:same": 14, "m1:local:unregistered": 3, "m2:local:same": 6]
    )
    let workspace = SettingsWorkspace(
      userId: "owner",
      workspaceId: "visibility-fixture",
      connected: true,
      presence: SettingsMachinePresence(state: "live", onlineMachineIds: ["m1"]),
      catalog: catalog
    )
    super.init(
      workspace: workspace,
      service: { request, _ in try await fixture.request(request) },
      projectSettingsCall: { params in try await fixture.projectSettings(params) },
      changed: {}
    )
    title = ProjectVisibilitySections.text("title")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }
}

@MainActor
private final class ProjectVisibilityFixture {
  private var snapshot = VisibilitySnapshot(
    userId: "owner",
    rows: [
      VisibilityRow(machineId: "m1", localProjectId: "same", ownerUserId: "owner", sharedWithTeam: true, updatedAt: 1),
      VisibilityRow(machineId: "m2", localProjectId: "same", ownerUserId: "teammate", sharedWithTeam: true, updatedAt: 1),
    ],
    ownedMachineIds: ["m1"],
    githubRepos: [
      GitHubProjectRow(
        repoFullName: "LodyAI/lody",
        name: "lody",
        private: true,
        worktreeSetup: ProjectWorktreeConfigData(bash: "cp .env.example .env\npnpm install"),
        worktreeCleanup: ProjectWorktreeConfigData(bash: "rm -rf .turbo node_modules")
      ),
      GitHubProjectRow(
        repoFullName: "LodyAI/skills",
        name: "skills",
        private: false
      ),
    ]
  )

  private var setupConfig = RuntimeContract.WorktreeScriptConfig(
    bash: "cp .env.example .env\nexport NODE_ENV=development\npnpm install",
    powershell: nil,
    timeoutMs: 120000
  )
  private var cleanupConfig = RuntimeContract.WorktreeScriptConfig(
    bash: "rm -rf node_modules/.cache",
    powershell: nil,
    timeoutMs: nil
  )

  private var mcpState = RuntimeContract.ProjectDefaultMcpState(
    servers: [
      RuntimeContract.ProjectDefaultMcpServer(
        id: "mcp-github",
        name: "GitHub",
        transport: .http,
        description: "Issues, PRs & code search",
        connectionSummary: "https://api.githubcopilot.com/mcp",
        enabledByDefault: true,
        configured: true
      ),
      RuntimeContract.ProjectDefaultMcpServer(
        id: "mcp-linear",
        name: "Linear",
        transport: .http,
        description: "Workspace issues",
        connectionSummary: "https://mcp.linear.app/sse",
        enabledByDefault: false,
        configured: true
      ),
      RuntimeContract.ProjectDefaultMcpServer(
        id: "mcp-postgres",
        name: "Local Postgres",
        transport: .stdio,
        description: nil,
        connectionSummary: "npx @modelcontextprotocol/server-postgres",
        enabledByDefault: false,
        configured: false
      ),
    ],
    selectedIds: ["mcp-github", "mcp-linear"],
    customized: true,
    inheritingMachineDefault: false,
    canManage: true,
    readOnlyReason: nil
  )

  private var providers: [RuntimeContract.ProjectHistoryProviderState] = [
    RuntimeContract.ProjectHistoryProviderState(
      providerKey: "claude-code:claude",
      provider: RuntimeContract.ProjectHistoryProviderRef(cliType: "claude-code", agentType: "claude", agentConfigId: nil),
      label: "Claude Code",
      canSync: true,
      lastListedAt: 1765350000000,
      sessions: [
        RuntimeContract.ProjectHistoryItem(
          acpSessionId: "acp-1",
          title: "Refactor mobile project settings navigation",
          updatedAt: "2026-12-10T14:20:00Z",
          importedSessionId: nil,
          status: .available
        ),
        RuntimeContract.ProjectHistoryItem(
          acpSessionId: "acp-2",
          title: "Fix worktree cleanup timeout on Windows",
          updatedAt: "2026-12-10T12:05:00Z",
          importedSessionId: nil,
          status: .available
        ),
        RuntimeContract.ProjectHistoryItem(
          acpSessionId: "acp-3",
          title: "Add MCP default inheritance badges",
          updatedAt: "2026-12-09T19:40:00Z",
          importedSessionId: "sess-3",
          status: .syncConflict
        ),
        RuntimeContract.ProjectHistoryItem(
          acpSessionId: "acp-4",
          title: "Swift 6 concurrency cleanup in CloudRuntime",
          updatedAt: "2026-12-08T09:15:00Z",
          importedSessionId: "sess-4",
          status: .imported
        ),
      ]
    ),
    RuntimeContract.ProjectHistoryProviderState(
      providerKey: "codex:codex",
      provider: RuntimeContract.ProjectHistoryProviderRef(cliType: "codex", agentType: "codex", agentConfigId: nil),
      label: "Codex",
      canSync: true,
      lastListedAt: 1765340000000,
      sessions: [
        RuntimeContract.ProjectHistoryItem(
          acpSessionId: "codex-1",
          title: "Audit Android LodyGlass backdrop transitions",
          updatedAt: "2026-12-10T11:30:00Z",
          importedSessionId: nil,
          status: .available
        ),
      ]
    ),
  ]

  func request(_ request: VisibilityRequest) async throws -> VisibilitySnapshot {
    if request.action == "set", let machine = request.machineId, let project = request.localProjectId, let shared = request.sharedWithTeam {
      if let idx = snapshot.rows.firstIndex(where: { $0.machineId == machine && $0.localProjectId == project }) {
        snapshot.rows[idx].sharedWithTeam = shared
      } else {
        snapshot.rows.append(
          VisibilityRow(machineId: machine, localProjectId: project, ownerUserId: "owner", sharedWithTeam: shared, updatedAt: 2)
        )
      }
    }
    return snapshot
  }

  func projectSettings(_ params: RuntimeContract.ProjectSettingsParams) async throws -> RuntimeContract.ProjectSettingsResult {
    switch params {
    case .getWorktree:
      return .worktree(RuntimeContract.ProjectSettingsResultWorktree(
        shell: .bash,
        setup: setupConfig,
        cleanup: cleanupConfig
      ))
    case .setWorktree(let input):
      if input.phase == .cleanup {
        cleanupConfig = input.config
      } else {
        setupConfig = input.config
      }
      return .worktreeSaved(RuntimeContract.ProjectSettingsResultWorktreeSaved(
        phase: input.phase == .cleanup ? .cleanup : .setup,
        config: input.config
      ))
    case .getDefaultMcp:
      return .defaultMcp(RuntimeContract.ProjectSettingsResultDefaultMcp(state: mcpState))
    case .setDefaultMcp(let input):
      mcpState.selectedIds = input.serverIds
      mcpState.customized = true
      return .defaultMcp(RuntimeContract.ProjectSettingsResultDefaultMcp(state: mcpState))
    case .getHistory:
      return .history(RuntimeContract.ProjectSettingsResultHistory(providers: providers))
    case .syncHistory(let input):
      let p = providers.first(where: { $0.provider.cliType == input.provider.cliType }) ?? providers[0]
      return .historySynced(RuntimeContract.ProjectSettingsResultHistorySynced(provider: p))
    case .importHistory(let input):
      if let idx = providers.firstIndex(where: { $0.provider.cliType == input.provider.cliType }) {
        let ids = Set(input.acpSessionIds)
        providers[idx].sessions = providers[idx].sessions.map { item in
          guard ids.contains(item.acpSessionId) else { return item }
          return RuntimeContract.ProjectHistoryItem(
            acpSessionId: item.acpSessionId,
            title: item.title,
            updatedAt: item.updatedAt,
            importedSessionId: "imported-\(item.acpSessionId)",
            status: .imported
          )
        }
        return .historyImported(RuntimeContract.ProjectSettingsResultHistoryImported(
          provider: providers[idx],
          summary: RuntimeContract.ProjectHistorySyncSummary(
            listed: providers[idx].sessions.count,
            imported: ids.count,
            refreshed: 0,
            skipped: 0,
            conflicted: 0,
            failed: 0,
            failures: []
          )
        ))
      }
      return .historyImported(RuntimeContract.ProjectSettingsResultHistoryImported(
        provider: providers[0],
        summary: RuntimeContract.ProjectHistorySyncSummary(listed: 0, imported: 0, refreshed: 0, skipped: 0, conflicted: 0, failed: 0, failures: [])
      ))
    case .resolveHistoryConflict(let input):
      if let idx = providers.firstIndex(where: { $0.provider.cliType == input.provider.cliType }) {
        providers[idx].sessions = providers[idx].sessions.map { item in
          guard item.acpSessionId == input.acpSessionId else { return item }
          return RuntimeContract.ProjectHistoryItem(
            acpSessionId: item.acpSessionId,
            title: item.title,
            updatedAt: item.updatedAt,
            importedSessionId: item.importedSessionId ?? input.sessionId,
            status: .imported
          )
        }
        return .historyConflictResolved(RuntimeContract.ProjectSettingsResultHistoryConflictResolved(provider: providers[idx]))
      }
      return .historyConflictResolved(RuntimeContract.ProjectSettingsResultHistoryConflictResolved(provider: providers[0]))
    case .deleteLocalProject:
      return .deleted(RuntimeContract.ProjectSettingsResultDeleted())
    case .renameLocalProject(let input):
      return .renamed(RuntimeContract.ProjectSettingsResultRenamed(name: input.name))
    }
  }
}
