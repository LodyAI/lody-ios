import Foundation
import LodyCore
import XCTest
@testable import LodyKit

@MainActor
final class AgentRoleDraftTests: XCTestCase {
  private func codexCapability(machineId: String, agentConfigId: String) -> RuntimeContract.Capability {
    RuntimeContract.Capability(
      machineId: machineId,
      agentConfigId: agentConfigId,
      cliType: "builtin",
      agentType: "codex",
      models: [
        .init(id: "gpt-5", name: "GPT-5"),
        .init(id: "gpt-5-mini", name: "GPT-5 Mini"),
      ],
      modes: [
        .init(id: "agent-auto-review", name: "Auto review"),
        .init(id: "agent-full-access", name: "Full access"),
      ],
      fastModes: ["gpt-5": true, "gpt-5-mini": false],
      reasoningEfforts: [
        "gpt-5": ["low", "medium", "high", "xhigh"],
        "gpt-5-mini": ["low", "medium"],
      ],
      reasoningEffortConfigId: "reasoning_effort",
      configOptions: [
        .select(.init(id: "model", name: "Model", category: "model", options: [
          .init(id: "gpt-5", name: "GPT-5"),
          .init(id: "gpt-5-mini", name: "GPT-5 Mini"),
        ], currentValue: "gpt-5")),
        .select(.init(id: "reasoning_effort", name: "Reasoning", category: "thought_level", options: [
          .init(id: "low", name: "Low"),
          .init(id: "medium", name: "Medium"),
          .init(id: "high", name: "High"),
          .init(id: "xhigh", name: "X-High"),
        ], currentValue: "medium")),
        .boolean(.init(id: "fast-mode", name: "Fast", options: [], currentValue: false)),
        .boolean(.init(id: "plan_mode", name: "Plan", options: [], currentValue: false)),
        .select(.init(id: "tone", name: "Tone", options: [
          .init(id: "concise", name: "Concise"),
          .init(id: "detailed", name: "Detailed"),
        ], currentValue: "concise")),
      ],
      steer: true
    )
  }

  private func makeSnapshot() -> AgentRoleSnapshot {
    let existing = AgentRole(
      id: "existing",
      ownerUserId: "me",
      visibility: .private,
      name: "Code Reviewer",
      description: "",
      promptPrefix: "",
      emoji: "🔍",
      revision: 1,
      updatedAt: 1,
      targets: [
        .init(machineId: "m1", agentConfigId: "a1", machineName: "Studio", agentName: "Codex", state: .configured),
      ]
    )
    return AgentRoleSnapshot(
      roles: [existing],
      agents: [
        .init(id: "a1", name: "Codex", machineId: "m1", machineName: "Studio", cliType: "builtin", agentType: "codex"),
        .init(id: "a2", name: "Codex", machineId: "m2", machineName: "Laptop", cliType: "builtin", agentType: "codex"),
      ],
      capabilities: [
        codexCapability(machineId: "m1", agentConfigId: "a1"),
        codexCapability(machineId: "m2", agentConfigId: "a2"),
      ],
      onlineMachineIds: ["m1"]
    )
  }

  func testNewRoleSeedsConcreteDefaultsAndCarriesOptionsOnModelSwitch() {
    let draft = AgentRoleDraft(role: nil, snapshot: makeSnapshot())
    XCTAssertEqual(draft.targets.count, 1)
    let first = draft.targets[0]
    XCTAssertEqual(first.machineId, "m1")
    XCTAssertEqual(first.modelId, "gpt-5")
    XCTAssertEqual(first.modeId, "agent-auto-review")
    XCTAssertEqual(first.configOptionValues["reasoning_effort"], .string("medium"))
    XCTAssertEqual(first.configOptionValues["fast-mode"], .bool(false))
    XCTAssertEqual(first.configOptionValues["plan_mode"], .bool(false))
    XCTAssertEqual(first.configOptionValues["tone"], .string("concise"))

    // Select xhigh + fast on gpt-5, then switch to gpt-5-mini (which only allows low/medium and no fast).
    draft.selectEffort("xhigh", for: "m1")
    draft.setFastToggle(true, for: "m1")
    draft.setPlan(true, for: "m1")
    draft.selectModel("gpt-5-mini", for: "m1")

    let updated = draft.targets[0]
    XCTAssertEqual(updated.modelId, "gpt-5-mini")
    XCTAssertEqual(updated.configOptionValues["reasoning_effort"], .string("low"))
    XCTAssertNil(updated.configOptionValues["fast-mode"])
    XCTAssertEqual(updated.configOptionValues["plan_mode"], .bool(true))
    XCTAssertEqual(updated.configOptionValues["tone"], .string("concise"))
  }

  func testAddMachineSuggestsSameAgentAndPreservesRunConfigAndValidatesAliases() {
    let draft = AgentRoleDraft(role: nil, snapshot: makeSnapshot())
    draft.name = "Architect"
    draft.selectEffort("high", for: "m1")
    draft.selectPermission("agent-full-access", for: "m1")

    draft.addMachine("m2")
    XCTAssertEqual(draft.targets.count, 2)
    XCTAssertEqual(draft.targets[1].agentConfigId, "a2")
    XCTAssertEqual(draft.targets[1].modelId, "gpt-5")
    XCTAssertEqual(draft.targets[1].modeId, "agent-full-access")
    XCTAssertEqual(draft.targets[1].configOptionValues["reasoning_effort"], .string("high"))

    // Duplicate against existing role's derived mention slug ("Code Reviewer" -> "Code-Reviewer").
    draft.name = "Code-Reviewer"
    XCTAssertTrue(draft.validationErrors().contains(.nameTaken))

    // Valid name, but alias collides with own role name.
    draft.name = "Architect"
    draft.setAlias("Architect", for: "m2")
    XCTAssertTrue(draft.validationErrors().contains(.aliasTaken))

    // Distinct alias passes and serializes cleanly; removing second target drops alias.
    draft.setAlias("arch-laptop", for: "m2")
    XCTAssertTrue(draft.isValid)
    let multiTargets = draft.buildSaveTargets()
    XCTAssertEqual(multiTargets.count, 2)
    XCTAssertEqual(multiTargets[1].alias, "arch-laptop")

    draft.removeMachine("m2")
    XCTAssertEqual(draft.targets.count, 1)
    XCTAssertNil(draft.buildSaveTargets()[0].alias)
  }

  func testIssuesDetectUnsupportedSavedPinsWithoutDroppingThem() {
    var snap = makeSnapshot()
    let brokenRole = AgentRole(
      id: "broken-pins",
      ownerUserId: "me",
      visibility: .private,
      name: "Legacy",
      description: "",
      promptPrefix: "",
      emoji: "🤖",
      revision: 1,
      updatedAt: 1,
      targets: [
        .init(
          machineId: "m1",
          agentConfigId: "a1",
          runConfig: .init(
            modelId: "retired-model",
            modeId: "retired-mode",
            configOptionValues: [
              "reasoning_effort": .string("ultra"),
              "removed_option": .string("yes"),
            ]
          ),
          machineName: "Studio",
          agentName: "Codex",
          state: .configured
        ),
      ]
    )
    snap.roles.append(brokenRole)
    let draft = AgentRoleDraft(role: brokenRole, snapshot: snap)
    let issues = draft.issues(for: draft.targets[0])
    XCTAssertTrue(issues.contains(.modelUnsupported("retired-model")))
    XCTAssertTrue(issues.contains(.modeUnsupported("retired-mode")))
    XCTAssertTrue(issues.contains(.optionUnsupported("removed_option")))
    XCTAssertTrue(issues.contains(.optionValueUnsupported(configId: "reasoning_effort", value: "ultra")))
  }
}
