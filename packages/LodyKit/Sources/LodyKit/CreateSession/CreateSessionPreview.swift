import LodyCore
import UIKit

@MainActor
final class CreateSessionPreviewController: CreateSessionHostController {
  init(scenario: String) {
    let fixture = CreateSessionFixture(scenario: scenario)
    super.init(params: fixture.params, service: fixture.service())
    if let overviewContext = fixture.overviewContext() {
      form.overviewContext = overviewContext
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }
}

@MainActor
struct CreateSessionFixture {
  private static let optionsJSON = ##"{"sessionId":"SESSION","agents":[{"id":"agent","name":"Fixture Agent","machineId":"ui","machineName":"Fixture Mac","cliType":"builtin","agentType":"codex"},{"id":"grok","name":"grok","machineId":"ui","machineName":"Fixture Mac","cliType":"builtin","agentType":"grok"},{"id":"claude","name":"claude","machineId":"ui","machineName":"Fixture Mac","cliType":"builtin","agentType":"claude"},{"id":"deepseek","name":"deepseek","machineId":"ui","machineName":"Fixture Mac","cliType":"builtin","agentType":"deepseek"}],"capabilities":[{"machineId":"ui","cliType":"builtin","agentType":"codex","models":[{"id":"a","name":"Model A"},{"id":"b","name":"Model B"}],"modes":[{"id":"read-only","name":"Read Only"},{"id":"agent-full-access","name":"Full Access"}],"reasoningEfforts":{"a":["low","high"],"b":["low","high"]},"configOptions":[{"id":"fast-mode","name":"Fast mode","category":"model_config","type":"boolean","currentValue":false,"options":[]},{"id":"collaboration_mode","name":"Collaboration mode","category":"collaboration_mode","type":"select","currentValue":"default","options":[{"id":"default","name":"default"},{"id":"plan","name":"plan"}]}],"steer":true},{"machineId":"ui","cliType":"builtin","agentType":"grok","models":[{"id":"grok-a","name":"Grok A"},{"id":"grok-b","name":"Grok B"}],"modes":[{"id":"agent","name":"Agent"},{"id":"plan","name":"Plan"}],"reasoningEfforts":{"grok-a":["low","high"],"grok-b":["low","high"]},"configOptions":[{"id":"interaction_mode","name":"Interaction Mode","category":"mode","type":"select","currentValue":"agent","options":[{"id":"agent","name":"agent"},{"id":"plan","name":"plan"}]},{"id":"permission_mode","name":"Permission Mode","category":"_permission","type":"select","currentValue":"ask","options":[{"id":"ask","name":"ask"},{"id":"auto","name":"auto"},{"id":"always-approve","name":"always-approve"}]}],"steer":false},{"machineId":"ui","cliType":"builtin","agentType":"claude","models":[{"id":"claude","name":"Claude"}],"modes":[],"reasoningEfforts":{},"configOptions":[{"id":"model","name":"Model","category":"model","type":"select","currentValue":"claude","options":[{"id":"claude","name":"claude"}]},{"id":"effort","name":"Effort","category":"thought_level","type":"select","currentValue":"low","options":[{"id":"low","name":"low"},{"id":"high","name":"high"}]},{"id":"fast","name":"Fast mode","category":"model_config","type":"boolean","currentValue":false,"options":[]}],"steer":false},{"machineId":"ui","cliType":"builtin","agentType":"deepseek","models":[],"modes":[],"reasoningEfforts":{},"configOptions":[{"id":"agent_preset","name":"Agent preset","category":"agent_preset","type":"select","currentValue":"standard","options":[{"id":"standard","name":"standard"},{"id":"coder","name":"coder"}]}],"steer":false}]}"##

  private static let overviewOptionsJSON = ##"{"sessionId":"ui-create-overview","agents":[{"id":"ag-cfg","name":"Antigravity","machineId":"studio","machineName":"lz's mac studio","cliType":"builtin","agentType":"antigravity"},{"id":"claude-cfg","name":"Claude","machineId":"studio","machineName":"lz's mac studio","cliType":"builtin","agentType":"claude"},{"id":"codex-cfg","name":"Codex","machineId":"studio","machineName":"lz's mac studio","cliType":"builtin","agentType":"codex"}],"capabilities":[{"machineId":"studio","agentConfigId":"ag-cfg","cliType":"builtin","agentType":"antigravity","models":[{"id":"gemini-4-neon","name":"Gemini 4 Neon"}],"modes":[],"reasoningEfforts":{"gemini-4-neon":["low","high"]},"configOptions":[{"id":"effort","name":"Effort","category":"thought_level","type":"select","currentValue":"high","options":[{"id":"low","name":"low"},{"id":"high","name":"high"}]}],"steer":true},{"machineId":"studio","agentConfigId":"claude-cfg","cliType":"builtin","agentType":"claude","models":[{"id":"claude-opus-4-6","name":"Claude Opus 4.6"}],"modes":[],"reasoningEfforts":{},"configOptions":[],"steer":true},{"machineId":"studio","agentConfigId":"codex-cfg","cliType":"builtin","agentType":"codex","models":[{"id":"gpt-5.4","name":"GPT-5.4"}],"modes":[],"reasoningEfforts":{},"configOptions":[],"steer":true}]}"##

  let scenario: String

  var params: CreateSessionHostParams {
    var params = CreateSessionHostParams()
    params.userId = SettingsSource.live.state.account?.user.id ?? ""
    switch scenario {
    case "model-memory":
      params.workspaceId = "ui-model-memory"
      params.projects = [CreateProject(id: "ui:local:models", machineId: "ui", name: "Model Memory", rootPath: "/fixture")]
      params.projectId = "ui:local:models"
    case "create-recovery":
      params.workspaceId = "ui-home"
      params.projects = [Self.alpha]
      params.initialText = "Keep this draft"
      params.initialAttachmentsJSON = ##"[{"id":"device-draft","name":"notes.txt","kind":"file","uri":"file:///tmp/device-recovery-notes.txt"}]"##
    case "create-agent-refresh":
      params.workspaceId = "ui-agent-refresh"
      params.projects = [Self.alpha]
    case "create-run-config-offline":
      params.workspaceId = "ui-home"
      params.projects = [Self.alpha]
      params.machineNames = ["ui": "Fixture Mac"]
      params.machineOs = ["ui": "darwin"]
    case "create-overview":
      params.workspaceId = "ui-overview"
      params.pullRequestRepoKey = "github|https://github.com|acme/widget"
      params.initialSelection = ShareSelectionSnapshot(projectId: "github:acme/widget", context: "github")
      params.initialText = "https://github.com/acme/widget/pull/19"
      params.machineIds = ["studio", "linux-box"]
      params.machineNames = ["studio": "lz's mac studio", "linux-box": "dev-linux"]
      params.machineOs = ["studio": "darwin", "linux-box": "linux"]
      params.pushed = true
    case "create-first-run":
      params.workspaceId = "ui-first-run"
      params.context = "chat"
      params.machineIds = ["ui"]
      params.machineNames = ["ui": "Office Mac"]
      params.machineOs = ["ui": "darwin"]
      params.pushed = true
      params.offersPrompts = true
    default:
      params.workspaceId = "ui-project-picker"
      params.projects = [Self.alpha, CreateProject(id: "ui:local:beta", machineId: "ui", name: "Beta", rootPath: "/tmp/beta")]
    }
    return params
  }

  func service() -> CreateSessionService {
    var service = CreateSessionService.live
    let params = params
    let scenario = scenario
    service.persistShare = false
    service.workspaceMode = { _ in .plaintext }
    _ = try? WorkspaceModePins.shared.observe(params.workspaceId, mode: .plaintext)
    Self.write(CreateSessionService.prefsKey(userId: params.userId, workspaceId: params.workspaceId), "null")
    if scenario == "create-recovery" { Self.write("ui-device-options-error", "true") }
    if scenario == "create-run-config-offline" {
      Self.write("ui-device-options-error", "false")
      Self.write("ui-create-live-gate", "hold")
      service.cachedOptions = { _, _, projectId in
        Self.options("ui-create-cached", project: params.projects.first { $0.id == projectId })
      }
    }
    if scenario == "create-agent-refresh" {
      Self.write("ui-agent-refreshed", "false")
      // Settings' machine re-read: three models' options in turn, then the agent offers Model C.
      service.probeProvider = { target in
        let models = ["Model A", "Model B", "Model C"]
        for (index, name) in models.enumerated() {
          NotificationCenter.default.post(
            name: .lodyProviderRefreshProgress,
            object: RuntimeContract.AgentProviderRefreshProgress(
              machineId: target.machineId, id: target.id, modelId: name, modelName: name, index: index + 1, total: models.count),
            userInfo: ["scopeKey": "\(params.userId):\(params.workspaceId)"])
          try await Task.sleep(for: .seconds(2))
        }
        Self.write("ui-agent-refreshed", "true")
        return ProviderProbe(success: true, authRequired: false, capabilities: ProviderCapabilities())
      }
    }
    service.options = { _, projectId in
      let project = params.projects.first { $0.id == projectId }
      switch scenario {
      case "model-memory": return Self.options("ui-model-memory", project: params.projects.first)
      case "create-agent-refresh": return await Self.refreshable(project: project)
      case "create-recovery": return try await Self.recovery(project: projectId == nil ? nil : project)
      case "create-run-config-offline":
        while await Self.read("ui-create-live-gate") == "hold", !Task.isCancelled {
          try await Task.sleep(for: .milliseconds(50))
        }
        return try await Self.recovery(project: projectId == nil ? nil : project)
      case "create-overview":
        var opts = CreateJSON.decode(CreationOptions.self, Self.overviewOptionsJSON) ?? CreationOptions(sessionId: "ui-create-overview", agents: [], capabilities: [])
        opts.agents.append(CreationAgent(
          id: "linux-codex", name: "Codex", machineId: "linux-box", machineName: "dev-linux",
          cliType: "builtin", agentType: "codex"))
        opts.project = project
        return opts
      case "create-first-run":
        var opts = Self.options("ui-create-first-run", project: project)
        opts.agents = [CreationAgent(id: "agent", name: "Codex", machineId: "ui", machineName: "Office Mac", cliType: "builtin", agentType: "codex")]
        return opts
      default: return Self.options("ui-create-parity", project: project)
      }
    }
    if scenario == "create-overview" {
      service.branches = { _, _, _ in CreateBranches(names: ["main", "develop"], defaultBranch: "main") }
    }
    return service
  }

  func overviewContext() -> (() -> RemoteSettingsContext)? {
    guard scenario == "create-overview" else { return nil }
    let now = Date().timeIntervalSince1970
    let presence = SettingsMachinePresence(
      state: "live",
      onlineMachineIds: ["studio", "linux-box"],
      machineResources: [
        "studio": RuntimeContract.MachineResources(cp: 448, cc: 16, mu: 392, mt: 640, df: 1420, dt: 5000),
      ]
    )
    let usage = AgentUsage(
      configs: [
        AgentUsageConfig(id: "ag-cfg", name: "Antigravity", provider: "antigravity", eligible: true, rateLimitsAvailable: true),
        AgentUsageConfig(id: "claude-cfg", name: "Claude", provider: "claude", eligible: true, rateLimitsAvailable: true),
        AgentUsageConfig(id: "codex-cfg", name: "Codex", provider: "codex", eligible: true, rateLimitsAvailable: true),
      ],
      quotas: [
        AgentQuota(id: "antigravity", provider: "antigravity", agentConfigId: "ag-cfg", name: nil, windows: [
          UsageWindow(label: "Gemini Models", usedPercent: 3, duration: 604_800, resetsAt: now + 518_400),
          UsageWindow(label: "Gemini Models", usedPercent: 13, duration: 18_000, resetsAt: now + 9_600),
          UsageWindow(label: "Claude and GPT models", usedPercent: 50, duration: 604_800, resetsAt: now + 345_600),
          UsageWindow(label: "Claude and GPT models", usedPercent: 0, duration: 18_000, resetsAt: nil),
        ]),
        AgentQuota(id: "claude", provider: "claude", agentConfigId: "claude-cfg", name: nil, windows: [
          UsageWindow(label: nil, usedPercent: 36, duration: 18_000, resetsAt: now + 7_200),
          UsageWindow(label: nil, usedPercent: 9, duration: 604_800, resetsAt: now + 420_000),
        ]),
        AgentQuota(id: "codex", provider: "codex", agentConfigId: "codex-cfg", name: nil, windows: [
          UsageWindow(label: nil, usedPercent: 84, duration: 18_000, resetsAt: now + 5_400),
          UsageWindow(label: nil, usedPercent: 52, duration: 604_800, resetsAt: now + 250_000),
        ]),
      ]
    )
    let context = RemoteSettingsContext(connected: true, presence: presence, agentUsage: ["studio": usage])
    return { context }
  }

  private static let alpha = CreateProject(id: "ui:local:alpha", machineId: "ui", name: "Alpha", rootPath: "/tmp/alpha")

  private static func options(_ sessionId: String, project: CreateProject?) -> CreationOptions {
    var options = CreateJSON.decode(CreationOptions.self, optionsJSON) ?? CreationOptions(sessionId: sessionId, agents: [], capabilities: [])
    options.sessionId = sessionId
    options.project = project
    return options
  }

  /// A live online read whose agents this account may refresh; after a refresh Codex offers Model C.
  private static func refreshable(project: CreateProject?) async -> CreationOptions {
    var options = options("ui-agent-refresh", project: project)
    options.availability = "online"
    for index in options.agents.indices { options.agents[index].manageable = true }
    if await read("ui-agent-refreshed") == "true",
       let codex = options.capabilities.firstIndex(where: { $0.agentType == "codex" }) {
      options.capabilities[codex].models.append(CapabilityChoice(id: "c", name: "Model C"))
      options.capabilities[codex].reasoningEfforts["c"] = ["low", "high"]
    }
    return options
  }

  private static func recovery(project: CreateProject?) async throws -> CreationOptions {
    if await read("ui-device-options-error") == "true" { throw CocoaError(.featureUnsupported, userInfo: [NSLocalizedDescriptionKey: "fixture_device_unavailable"]) }
    struct Presence: Decodable { var state: String?; var onlineMachineIds: [String]? }
    let presence = await read("ui-device-presence").flatMap { CreateJSON.decode(Presence.self, $0) }
    var options = options("ui-device-recovery", project: project)
    var availability = "unknown"
    if presence?.state == "live" { availability = presence?.onlineMachineIds?.contains("ui") == true ? "online" : "offline" }
    options.availability = availability
    if availability != "online" { options.agents = [] }
    return options
  }

  static func read(_ key: String) async -> String? {
    await withCheckedContinuation { continuation in
      LocalStore.queue.async { continuation.resume(returning: (try? LocalStore.shared.read(key)) ?? nil) }
    }
  }

  // The store queue is serial, so these land before the page's first prefs or options read.
  private static func write(_ key: String, _ value: String) {
    LocalStore.queue.async { _ = try? LocalStore.shared.write(key, value) }
  }
}
