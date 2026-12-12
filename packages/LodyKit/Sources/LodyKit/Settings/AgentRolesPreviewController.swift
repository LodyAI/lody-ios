import LodyCore
import UIKit

@MainActor
final class AgentRolesPreviewController: AgentRolesController {
  private let fixture: AgentRolesFixture
  private let switched = UILabel()

  init() {
    let fixture = AgentRolesFixture()
    self.fixture = fixture
    super.init(
      scope: SettingsScope(change: AgentRolesFixture.change) { fixture.workspace },
      service: { try await fixture.request($0) }
    )
    title = "Agent Roles"
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    switched.text = "Account changed"
    switched.font = .preferredFont(forTextStyle: .body)
    switched.textAlignment = .center
    switched.accessibilityIdentifier = "role-scope-switched"
    switched.backgroundColor = .lodyGroupedBackground
    switched.frame = view.bounds
    switched.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    switched.isHidden = true
    view.addSubview(switched)
  }

  override func sync(force: Bool = false) {
    super.sync(force: force)
    switched.isHidden = !fixture.switched
    list.isHidden = fixture.switched
  }
}

@MainActor
private final class AgentRolesFixture {
  static let change = Notification.Name("LodyAgentRolesFixtureScope")
  private(set) var switched = false
  private var failList = true
  private var failSave = true
  private var failDelete = true

  private static func codexCap(machineId: String, agentConfigId: String) -> RuntimeContract.Capability {
    RuntimeContract.Capability(
      machineId: machineId,
      agentConfigId: agentConfigId,
      cliType: "builtin",
      agentType: "codex",
      models: [
        .init(id: "gpt-5.4", name: "GPT-5.4"),
        .init(id: "gpt-5.3-codex", name: "GPT-5.3 Codex"),
        .init(id: "gpt-5.3-codex-spark", name: "GPT-5.3 Codex Spark"),
        .init(id: "gpt-5-mini", name: "GPT-5 Mini"),
        .init(id: "o3", name: "o3"),
        .init(id: "o4-mini", name: "o4-mini"),
        .init(id: "gpt-4.1", name: "GPT-4.1"),
      ],
      modes: [
        .init(id: "read-only", name: "Read only"),
        .init(id: "agent-auto-review", name: "Auto review"),
        .init(id: "agent-full-access", name: "Full access"),
      ],
      fastModes: ["gpt-5.4": true, "gpt-5.3-codex": true, "gpt-5.3-codex-spark": false, "gpt-5-mini": false],
      reasoningEfforts: [
        "gpt-5.4": ["low", "medium", "high", "xhigh"],
        "gpt-5.3-codex": ["low", "medium", "high", "xhigh"],
        "gpt-5.3-codex-spark": ["low", "medium"],
        "gpt-5-mini": ["low", "medium"],
      ],
      reasoningEffortConfigId: "reasoning_effort",
      configOptions: [
        .select(.init(id: "model", name: "Model", category: "model", options: [
          .init(id: "gpt-5.4", name: "GPT-5.4"),
          .init(id: "gpt-5.3-codex", name: "GPT-5.3 Codex"),
          .init(id: "gpt-5.3-codex-spark", name: "GPT-5.3 Codex Spark"),
          .init(id: "gpt-5-mini", name: "GPT-5 Mini"),
          .init(id: "o3", name: "o3"),
          .init(id: "o4-mini", name: "o4-mini"),
          .init(id: "gpt-4.1", name: "GPT-4.1"),
        ], currentValue: "gpt-5.4")),
        .select(.init(id: "reasoning_effort", name: "Reasoning", category: "thought_level", options: [
          .init(id: "low", name: "Low"),
          .init(id: "medium", name: "Medium"),
          .init(id: "high", name: "High"),
          .init(id: "xhigh", name: "X-High"),
        ], currentValue: "high")),
        .boolean(.init(id: "fast-mode", name: "Fast", options: [], currentValue: false)),
        .boolean(.init(id: "plan_mode", name: "Plan", options: [], currentValue: false)),
        .select(.init(id: "tone", name: "Tone", options: [
          .init(id: "concise", name: "Concise"),
          .init(id: "balanced", name: "Balanced"),
          .init(id: "detailed", name: "Detailed"),
        ], currentValue: "concise")),
        .select(.init(id: "network_access", name: "Network", options: [
          .init(id: "off", name: "Off"),
          .init(id: "restricted", name: "Restricted"),
          .init(id: "full", name: "Full"),
        ], currentValue: "restricted")),
        .boolean(.init(id: "web_search", name: "Web search", options: [], currentValue: true)),
      ],
      steer: true
    )
  }

  private static let claudeCap = RuntimeContract.Capability(
    machineId: "m1",
    agentConfigId: "a3",
    cliType: "builtin",
    agentType: "claude",
    models: [
      .init(id: "claude-opus-4-6", name: "Claude Opus 4.6"),
      .init(id: "claude-sonnet-4-6", name: "Claude Sonnet 4.6"),
      .init(id: "claude-haiku-4-5", name: "Claude Haiku 4.5"),
    ],
    modes: [
      .init(id: "default", name: "Default"),
      .init(id: "plan", name: "Plan"),
      .init(id: "bypassPermissions", name: "Bypass permissions"),
    ],
    reasoningEfforts: [
      "claude-opus-4-6": ["low", "medium", "high"],
      "claude-sonnet-4-6": ["low", "medium", "high"],
    ],
    reasoningEffortConfigId: "effort",
    configOptions: [
      .select(.init(id: "effort", name: "Effort", category: "thought_level", options: [
        .init(id: "low", name: "Low"),
        .init(id: "medium", name: "Medium"),
        .init(id: "high", name: "High"),
      ], currentValue: "medium")),
      .boolean(.init(id: "fast-mode", name: "Fast", options: [], currentValue: false)),
    ],
    steer: true
  )

  private static let target = RuntimeContract.AgentRoleItemTargetsItem(
    machineId: "m1",
    agentConfigId: "a1",
    runConfig: .init(
      modelId: "gpt-5.4",
      modeId: "agent-auto-review",
      configOptionValues: ["reasoning_effort": .string("high"), "fast-mode": .bool(false)]
    ),
    machineName: "Studio",
    agentName: "Coder",
    state: .configured
  )

  private var data = AgentRoleSnapshot(
    roles: [
      AgentRolesFixture.role("review", "Reviewer"),
      AgentRolesFixture.role("search", "Search", owner: "other", visibility: .workspace),
      AgentRolesFixture.role("missing", "Needs setup", targets: [
        .init(machineId: "m1", agentConfigId: "missing", machineName: "Studio", agentName: "Missing agent", state: .agentUnavailable),
      ]),
      AgentRolesFixture.role("multi", "Everywhere", targets: [
        AgentRolesFixture.target,
        .init(
          machineId: "m2",
          agentConfigId: "a2",
          alias: "laptop-rev",
          runConfig: .init(
            modelId: "gpt-5.3-codex",
            modeId: "agent-full-access",
            configOptionValues: ["reasoning_effort": .string("medium")]
          ),
          machineName: "Laptop",
          agentName: "Reviewer",
          state: .configured
        ),
      ]),
    ],
    agents: [
      .init(id: "a1", name: "Coder", machineId: "m1", machineName: "Studio", cliType: "builtin", agentType: "codex"),
      .init(id: "a3", name: "Researcher", machineId: "m1", machineName: "Studio", cliType: "builtin", agentType: "claude"),
      .init(id: "a2", name: "Reviewer", machineId: "m2", machineName: "Laptop", cliType: "builtin", agentType: "codex"),
    ],
    capabilities: [
      AgentRolesFixture.codexCap(machineId: "m1", agentConfigId: "a1"),
      AgentRolesFixture.claudeCap,
      AgentRolesFixture.codexCap(machineId: "m2", agentConfigId: "a2"),
    ],
    onlineMachineIds: ["m1", "m2"]
  )

  var workspace: SettingsWorkspace {
    SettingsWorkspace(userId: switched ? "settings-baseline-user" : "me", workspaceId: "offline-roles")
  }

  func request(_ request: AgentRoleRequest) async throws -> AgentRoleSnapshot {
    switch request {
    case .list:
      if failList {
        failList = false
        throw CocoaError(.fileReadUnknown)
      }
    case .save(let id, let base, let fields, let target, let targetChanges, let targets):
      if fields.name == "Switch" {
        switched = true
        NotificationCenter.default.post(name: Self.change, object: nil)
        try await Task.sleep(for: .seconds(3600))
      }
      if data.roles.contains(where: { $0.id != id && $0.name == fields.name.trimmingCharacters(in: .whitespacesAndNewlines) }) {
        throw Self.failure("role_duplicate")
      }
      if base != nil, failSave {
        failSave = false
        throw Self.failure("role_conflict")
      }
      let builtTargets: [AgentRoleTarget]? = targets?.map { item in
        let agent = data.agents.first { $0.machineId == item.machineId && $0.id == item.agentConfigId }
        let rc = item.runConfig.map {
          RuntimeContract.AgentRoleItemTargetsItemRunConfig(
            modelId: $0.modelId, modeId: $0.modeId, configOptionValues: $0.configOptionValues
          )
        }
        return AgentRoleTarget(
          machineId: item.machineId,
          agentConfigId: item.agentConfigId,
          alias: (targets?.count ?? 0) > 1 ? item.alias : nil,
          runConfig: rc,
          machineName: agent?.machineName ?? item.machineId,
          agentName: agent?.name ?? item.agentConfigId,
          state: agent == nil ? .agentUnavailable : .configured
        )
      }
      if base != nil {
        data.roles = data.roles.map { role in
          guard role.id == id else { return role }
          var next = role
          next.name = fields.name
          next.description = fields.description
          next.promptPrefix = fields.promptPrefix
          next.visibility = fields.visibility == .workspace ? .workspace : .private
          if let emoji = fields.emoji { next.emoji = emoji }
          if let builtTargets {
            next.targets = builtTargets
          } else {
            next.targets = role.targets.map { current in
              guard let change = targetChanges?.first(where: { $0.fromMachineId == current.machineId }),
                    let agent = data.agents.first(where: { $0.machineId == change.machineId && $0.id == change.agentConfigId })
              else { return current }
              return .init(
                machineId: agent.machineId, agentConfigId: agent.id, alias: current.alias,
                machineName: agent.machineName, agentName: agent.name, state: .configured
              )
            }
          }
          next.revision += 1
          next.updatedAt = 2
          return next
        }
      } else if let builtTargets, !builtTargets.isEmpty {
        data.roles.append(AgentRole(
          id: id, ownerUserId: "me", visibility: fields.visibility == .workspace ? .workspace : .private,
          name: fields.name, description: fields.description, promptPrefix: fields.promptPrefix,
          emoji: fields.emoji ?? AgentRoleSections.defaultEmoji, revision: 1, updatedAt: 1, targets: builtTargets
        ))
      } else if let agent = data.agents.first(where: { $0.machineId == target?.machineId && $0.id == target?.agentConfigId }) {
        let placed = RuntimeContract.AgentRoleItemTargetsItem(
          machineId: agent.machineId, agentConfigId: agent.id, machineName: agent.machineName, agentName: agent.name,
          state: .configured
        )
        data.roles.append(AgentRole(
          id: id, ownerUserId: "me", visibility: fields.visibility == .workspace ? .workspace : .private, name: fields.name,
          description: fields.description, promptPrefix: fields.promptPrefix,
          emoji: fields.emoji ?? AgentRoleSections.defaultEmoji, revision: 1, updatedAt: 1, targets: [placed]
        ))
      }
    case .delete(let base):
      data.roles.removeAll { $0.id == base.id }
      if failDelete {
        failDelete = false
        throw Self.failure("role_write_unknown")
      }
    }
    return data
  }

  private static func failure(_ code: String) -> NSError {
    NSError(domain: "LodyKit.AgentRolesFixture", code: 1, userInfo: [NSLocalizedDescriptionKey: code])
  }

  private static func role(
    _ id: String, _ name: String, owner: String = "me", visibility: RuntimeContract.AgentRoleItemVisibility = .private,
    targets: [RuntimeContract.AgentRoleItemTargetsItem] = [AgentRolesFixture.target]
  ) -> AgentRole {
    AgentRole(
      id: id, ownerUserId: owner, visibility: visibility, name: name, description: "Review changes",
      promptPrefix: "Keep changes focused.", revision: 1, updatedAt: 1, targets: targets
    )
  }
}
