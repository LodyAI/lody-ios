import XCTest
import LodyCore

final class CreationCapabilitiesTests: XCTestCase {
  func testModelControlsSurviveCacheAndFollowSelectedModel() throws {
    let wire = """
    {"machineId":"m","agentConfigId":"a","cliType":"builtin","agentType":"codex","models":[],"modes":[],
     "reasoningEfforts":{"small":[],"large":["high","max"]},"fastModes":{"small":false,"large":true},
     "configOptions":[{"id":"model","name":"Model","category":"model","type":"select","currentValue":"small","options":[{"id":"small","name":"Small"},{"id":"large","name":"Large"}]},
     {"id":"fast-mode","name":"Fast","type":"boolean","currentValue":false,"options":[]}]}
    """
    let capability = try JSONDecoder().decode(Capability.self, from: Data(wire.utf8))
    let restored = try JSONDecoder().decode(Capability.self, from: JSONEncoder().encode(capability))
    XCTAssertEqual(CreateLogic.effortsFor(restored, modelId: "large"), ["high", "max"])
    XCTAssertEqual(CreateLogic.effortsFor(restored, modelId: "small"), [])
    XCTAssertNil(CreateLogic.fastMode(restored, ModelChoice()))
    XCTAssertNil(CreateLogic.fastMode(restored, ModelChoice(modelId: "small")))
    XCTAssertEqual(CreateLogic.fastMode(restored, ModelChoice(modelId: "large"))?.enabled, false)
  }

  func testInheritedModelAndEffortResolveWithoutBecomingOverrides() throws {
    let wire = """
    {"machineId":"m","cliType":"builtin","agentType":"codex","models":[{"id":"small","name":"Small"},{"id":"large","name":"Large"}],"modes":[],
     "reasoningEfforts":{"small":[],"large":["low","high"]},
     "configOptions":[{"id":"model","name":"Model","category":"model","type":"select","currentValue":"large","options":[]},
     {"id":"thought_level","name":"Effort","category":"thought_level","type":"select","currentValue":"high","options":[{"id":"low","name":"Low"},{"id":"high","name":"High"}]}]}
    """
    let capability = try JSONDecoder().decode(Capability.self, from: Data(wire.utf8))
    XCTAssertEqual(CreateLogic.resolvedModelId(capability), "large")
    XCTAssertEqual(CreateLogic.resolvedModelId(capability, modelId: "default"), "large")
    XCTAssertEqual(CreateLogic.resolvedModelId(capability, modelId: "small"), "small")
    XCTAssertEqual(CreateLogic.resolvedEffort(capability, ModelChoice()), "high")
    XCTAssertEqual(CreateLogic.resolvedEffort(capability, ModelChoice(effort: "low")), "low")
    XCTAssertEqual(CreateLogic.resolvedEffort(capability, ModelChoice(configOptionValues: ["thought_level": .string("low")])), "low")
    XCTAssertNil(CreateLogic.resolvedEffort(capability, ModelChoice(modelId: "small")))
    XCTAssertNil(CreateLogic.resolvedModelId(nil))

    let claudeModes = Capability(
      machineId: "m", cliType: "builtin", agentType: "claude",
      modes: [CapabilityChoice(id: "default", name: "Manual"), CapabilityChoice(id: "auto", name: "Auto")])
    XCTAssertEqual(CreateLogic.permissionMode(claudeModes, ModelChoice())?.value, "auto")

    let deepseekMode = Capability(
      machineId: "m", cliType: "builtin", agentType: "deepseek",
      modes: [CapabilityChoice(id: "read-only", name: "Read"), CapabilityChoice(id: "workspace-write", name: "Write")],
      legacyModes: [],
      configOptions: [ConfigOption(
        id: "mode", name: "Permission", category: "mode", type: "select", currentValue: .string("read-only"),
        options: [CapabilityChoice(id: "read-only", name: "Read"), CapabilityChoice(id: "workspace-write", name: "Write")])])
    XCTAssertEqual(CreateLogic.permissionMode(deepseekMode, ModelChoice(modeId: "read-only"))?.value, "read-only")
    XCTAssertEqual(CreateLogic.permissionMode(deepseekMode, ModelChoice())?.value, "workspace-write")
  }

  func testPerModelDefaultsAndObservedOptionsPreventBorrowingProbedLowEffort() throws {
    let modelChoices = [
      CapabilityChoice(id: "mini", name: "Mini"),
      CapabilityChoice(id: "gpt-5.4", name: "GPT-5.4"),
      CapabilityChoice(id: "gpt-5.4-pro", name: "GPT-5.4 Pro"),
      CapabilityChoice(id: "other", name: "Other"),
    ]
    let effortChoices = [
      CapabilityChoice(id: "low", name: "Low"),
      CapabilityChoice(id: "medium", name: "Medium"),
      CapabilityChoice(id: "high", name: "High"),
    ]
    let presetChoices = [
      CapabilityChoice(id: "balanced", name: "Balanced"),
      CapabilityChoice(id: "coder", name: "Coder"),
    ]
    let capability = Capability(
      machineId: "m1", agentConfigId: "a1", cliType: "builtin", agentType: "codex",
      models: modelChoices,
      modes: [CapabilityChoice(id: "agent-auto-review", name: "Auto"), CapabilityChoice(id: "agent-full-access", name: "Full")],
      reasoningEfforts: [
        "mini": ["low", "medium"],
        "gpt-5.4": ["low", "medium", "high"],
        "gpt-5.4-pro": ["low", "medium", "high"],
        "other": ["low", "medium", "high"],
      ],
      reasoningEffortConfigId: "reasoning_effort",
      configOptions: [
        ConfigOption(id: "model", name: "Model", category: "model", type: "select", currentValue: .string("mini"), options: modelChoices),
        ConfigOption(id: "reasoning_effort", name: "Reasoning", category: "thought_level", type: "select", currentValue: .string("low"), options: effortChoices),
        ConfigOption(id: "agent_preset", name: "Agent preset", type: "select", currentValue: .string("balanced"), options: presetChoices),
      ],
      modelConfigOptions: [
        "gpt-5.4": [
          ConfigOption(id: "reasoning_effort", name: "Reasoning", category: "thought_level", type: "select", currentValue: .string("medium"), options: effortChoices),
          ConfigOption(id: "agent_preset", name: "Agent preset", type: "select", currentValue: nil, options: presetChoices),
        ],
      ],
      sessionDefaults: AgentSessionDefaults(
        modelId: "gpt-5.4",
        modeId: "agent-full-access",
        configOptionValues: ["reasoning_effort": .string("medium")],
        modelConfigOptionValues: ["gpt-5.4-pro": ["reasoning_effort": .string("high")]]
      )
    )

    // Session defaults resolve model & effort without borrowing probed mini's "low" or dynamic options[0].
    let defaultResolved = CreateLogic.resolveRunConfig(capability, ModelChoice())
    XCTAssertEqual(defaultResolved.resolvedModelId, "gpt-5.4")
    XCTAssertEqual(defaultResolved.resolvedEffort, "medium")
    XCTAssertEqual(defaultResolved.permission?.value, "agent-full-access")
    XCTAssertEqual(defaultResolved.extraDynamicOptions.map(\.option.id), ["agent_preset"])
    XCTAssertNil(defaultResolved.extraDynamicOptions.first?.value)

    // Per-model sessionDefaults apply to gpt-5.4-pro.
    XCTAssertEqual(CreateLogic.resolvedEffort(capability, ModelChoice(modelId: "gpt-5.4-pro")), "high")

    // Another model without observed configOptions or defaults must NOT borrow probed mini's "low" or "balanced".
    let otherResolved = CreateLogic.resolveRunConfig(capability, ModelChoice(modelId: "other"))
    XCTAssertNil(otherResolved.resolvedEffort)
    XCTAssertNil(otherResolved.extraDynamicOptions.first?.value)

    // Provider-supported "default" effort option (e.g. Claude) stays valid and selectable.
    let claude = Capability(
      machineId: "m1", cliType: "builtin", agentType: "claude",
      models: [CapabilityChoice(id: "sonnet", name: "Sonnet")],
      reasoningEfforts: ["sonnet": ["default", "low", "medium", "high"]],
      reasoningEffortConfigId: "effort",
      configOptions: [
        ConfigOption(id: "effort", name: "Effort", category: "thought_level", type: "select", currentValue: .string("default"), options: [
          CapabilityChoice(id: "default", name: "Default"),
        ] + effortChoices),
      ]
    )
    XCTAssertEqual(CreateLogic.resolveRunConfig(claude, ModelChoice()).resolvedEffort, "default")
    XCTAssertEqual(CreateLogic.resolvedEffort(claude, ModelChoice(effort: "default")), "default")

    // Custom thought_level value persisted from desktop is not dropped even if probed model options omitted it.
    let customThought = Capability(
      machineId: "m1", cliType: "builtin", agentType: "antigravity",
      models: [CapabilityChoice(id: "a", name: "A"), CapabilityChoice(id: "b", name: "B")],
      reasoningEfforts: ["a": ["low"], "b": ["low", "medium", "high"]],
      reasoningEffortConfigId: "thought_level",
      configOptions: [
        ConfigOption(id: "model", name: "Model", category: "model", type: "select", currentValue: .string("a"), options: [
          CapabilityChoice(id: "a", name: "A"),
          CapabilityChoice(id: "b", name: "B"),
        ]),
        ConfigOption(id: "thought_level", name: "Thinking", category: "thought_level", type: "select", currentValue: .string("low"), options: [
          CapabilityChoice(id: "low", name: "Low"),
        ]),
      ]
    )
    let persisted = ModelChoice(modelId: "b", configOptionValues: ["thought_level": .string("medium")])
    XCTAssertEqual(CreateLogic.chosenEffort(customThought, persisted), "medium")
    XCTAssertEqual(CreateLogic.resolvedEffort(customThought, persisted), "medium")
  }

  func testCapabilityRefreshNeedsALiveOnlineSnapshotAndAManageableComputer() throws {
    let wire = #"{"availability":"online","sessionId":"s","agents":[{"id":"c1","name":"Codex","machineId":"m1","machineName":"Mac","cliType":"builtin","agentType":"codex","manageable":true},{"id":"c2","name":"Claude","machineId":"m2","machineName":"Team","cliType":"builtin","agentType":"claude","manageable":false},{"id":"c3","name":"Old","machineId":"m3","machineName":"Old","cliType":"builtin","agentType":"codex"}],"capabilities":[]}"#
    let options = try JSONDecoder().decode(CreationOptions.self, from: Data(wire.utf8))
    let restored = try JSONDecoder().decode(CreationOptions.self, from: JSONEncoder().encode(options))
    XCTAssertEqual(restored.agents.map(\.manageable), [true, false, nil], "manageable survives the options cache")
    XCTAssertTrue(CreateLogic.canRefreshCapabilities(options, agent: options.agents[0]))
    XCTAssertFalse(CreateLogic.canRefreshCapabilities(options, agent: options.agents[1]), "a teammate's computer is read-only")
    XCTAssertFalse(CreateLogic.canRefreshCapabilities(options, agent: options.agents[2]), "older runtimes hide Refresh")
    XCTAssertFalse(CreateLogic.canRefreshCapabilities(options, agent: nil), "no agent selected")
    var offline = options
    offline.availability = "offline"
    XCTAssertFalse(CreateLogic.canRefreshCapabilities(offline, agent: options.agents[0]))
    var unknown = options
    unknown.availability = nil
    XCTAssertFalse(CreateLogic.canRefreshCapabilities(unknown, agent: options.agents[0]))
    var gone = options
    gone.agents.removeFirst()
    XCTAssertFalse(CreateLogic.canRefreshCapabilities(gone, agent: options.agents[0]), "its computer went offline")
  }

  func testCreationOptionsDirectWireInitializerMatchesJSONRoundTrip() throws {
    let wire = RuntimeContract.CreationOptions(
      availability: .online,
      onlineMachineIds: ["m1"],
      sessionId: "s-1",
      project: .init(id: "m1:local:/app", machineId: "m1", name: "app", rootPath: "/app"),
      agents: [
        .init(id: "c1", name: "Claude", machineId: "m1", machineName: "Mac", cliType: "builtin", agentType: "claude", manageable: true),
      ],
      capabilities: [
        .init(
          machineId: "m1",
          agentConfigId: "c1",
          cliType: "builtin",
          agentType: "claude",
          models: [.init(id: "opus", name: "Opus", description: "Best")],
          modes: [.init(id: "default", name: "Default")],
          fastModes: ["opus": true],
          reasoningEfforts: ["opus": ["low", "high"]],
          reasoningEffortConfigId: "effort",
          configOptions: [
            .select(.init(id: "effort", name: "Effort", category: "thought_level", options: [.init(id: "high", name: "High")], currentValue: "high")),
            .boolean(.init(id: "fast", name: "Fast", category: "fast", options: [], currentValue: true)),
          ],
          sessionDefaults: .init(modelId: "opus", modeId: "default", configOptionValues: ["effort": .string("high")]),
          steer: true
        ),
      ]
    )
    let direct = CreationOptions(wire)
    let roundTripped = try JSONDecoder().decode(CreationOptions.self, from: JSONEncoder().encode(wire))
    XCTAssertEqual(direct, roundTripped)
  }
}
