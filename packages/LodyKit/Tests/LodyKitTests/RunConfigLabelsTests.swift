import LodyCore
import XCTest
@testable import LodyKit

/// Run-config labels are localized by id for Lody's own adapters and kept verbatim otherwise,
/// as desktop's `acp-selector-i18n.ts`. Keys are echoed so the tests do not depend on a locale.
final class RunConfigLabelsTests: XCTestCase {
  private let key: (String) -> String = { "<\($0)>" }

  private func labels(_ agentType: String, cliType: String = "builtin") -> RunConfigLabels {
    RunConfigLabels(cliType: cliType, agentType: agentType, text: key)
  }

  private func select(_ id: String, name: String, category: String? = nil, _ values: [String]) -> ConfigOption {
    ConfigOption(
      id: id, name: name, category: category, type: "select",
      options: values.map { CapabilityChoice(id: $0, name: $0.uppercased(), description: "provider \($0)") })
  }

  func testClaudeModesNormalizeCamelCaseAndLocalizeDescriptions() {
    let claude = labels("claude")
    let edits = CapabilityChoice(id: "acceptEdits", name: "Accept Edits", description: "provider")
    XCTAssertEqual(claude.modeTitle(edits), "<runConfig.permissionMode.acceptEdits.label>")
    XCTAssertEqual(claude.modeDescription(edits), "<runConfig.permissionMode.claude.acceptEdits.description>")
    XCTAssertEqual(claude.modeTitle(CapabilityChoice(id: "default", name: "Default")), "<runConfig.permissionMode.manual.label>")
    XCTAssertEqual(claude.modeTitle(CapabilityChoice(id: "plan", name: "Plan Mode")), "<create.runConfig.plan>")
    XCTAssertEqual(claude.modeTitle(id: "bypassPermissions"), "<runConfig.permissionMode.bypassPermissions.label>")
    XCTAssertNil(claude.modeTitle(id: "custom-mode"))
  }

  func testPermissionRowsUseTheSelectorVocabularyWhenAConfigOptionOwnsThem() {
    let codex = labels("codex")
    let choices = codex.permissionChoices(
      [CapabilityChoice(id: "agent-full-access", name: "Full Access"), CapabilityChoice(id: "mystery", name: "Mystery")],
      configId: "mode")
    XCTAssertEqual(choices.map(\.id), ["agent-full-access", "mystery"])
    XCTAssertEqual(choices.map(\.name), ["<runConfig.permissionMode.fullAccess.label>", "Mystery"])
    XCTAssertEqual(choices.first?.description, "<runConfig.permissionMode.codex.fullAccess.description>")

    let kimi = labels("kimi")
    XCTAssertEqual(
      kimi.permissionTitle(CapabilityChoice(id: "auto", name: "Auto"), configId: "permission_mode"),
      "<runConfig.permissionMode.auto.label>")
    XCTAssertEqual(
      kimi.permissionDescription(CapabilityChoice(id: "auto", name: "Auto"), configId: "permission_mode"),
      "<runConfig.permissionMode.kimi.auto.description>")

    let grok = labels("grok")
    let permission = select("permission_mode", name: "Permission Mode", ["ask", "auto", "always-approve"])
    XCTAssertEqual(grok.optionTitle(permission), "<runConfig.grok.permission.label>")
    XCTAssertEqual(grok.valueTitle(permission, "ask"), "<model.permission.ask>")
    XCTAssertEqual(grok.valueTitle(permission, "always-approve"), "<model.permission.alwaysApprove>")
    XCTAssertEqual(grok.valueDescription(permission, "auto"), "<runConfig.grok.permission.auto.description>")
  }

  func testDeepSeekPresetsAndModesAreTranslated() {
    let deepseek = labels("DeepSeek")
    let preset = select("agent_preset", name: "Agent preset", ["standard", "cordis", "future"])
    XCTAssertEqual(deepseek.optionTitle(preset), "<model.config.preset>")
    XCTAssertEqual(deepseek.optionDescription(preset), "<runConfig.config.agentPreset.description>")
    XCTAssertEqual(deepseek.valueTitle(preset, "cordis"), "<runConfig.agentPreset.cordis.label>")
    XCTAssertEqual(deepseek.valueTitle(preset, "future"), "FUTURE")
    XCTAssertEqual(deepseek.valueDescription(preset, "future"), "provider future")
    XCTAssertEqual(
      deepseek.modeTitle(CapabilityChoice(id: "workspace-write", name: "Workspace Write")),
      "<runConfig.permissionMode.workspaceWrite.label>")
  }

  func testRegistryAndCustomAgentsKeepProviderTextForAgentOwnedIds() {
    for custom in [labels("claude", cliType: "registry"), labels("claude", cliType: "custom")] {
      XCTAssertNil(custom.agent)
      XCTAssertEqual(custom.modeTitle(CapabilityChoice(id: "acceptEdits", name: "Accept Edits")), "Accept Edits")
      XCTAssertEqual(custom.modelTitle(CapabilityChoice(id: "default", name: "Default (recommended)")), "Default (recommended)")
      let interaction = select("interaction_mode", name: "Interaction", ["agent"])
      XCTAssertEqual(custom.optionTitle(interaction), "Interaction")
      XCTAssertEqual(custom.valueTitle(interaction, "agent"), "AGENT")
    }
    XCTAssertEqual(labels("devin").optionTitle(select("thinking", name: "Thinking", ["a"])), "Thinking")
  }

  func testLodyOwnedIdsTranslateForEveryAgent() {
    let custom = labels("anything", cliType: "custom")
    XCTAssertEqual(
      custom.optionTitle(ConfigOption(id: "plan_mode", name: "Plan", type: "boolean")), "<create.runConfig.plan>")
    XCTAssertEqual(
      custom.optionTitle(ConfigOption(id: "fast", name: "Fast", type: "boolean")), "<model.config.fast>")
    XCTAssertEqual(custom.optionTitle(id: "permission_mode"), "<model.tab.permission>")
    XCTAssertEqual(custom.optionTitle(id: "prompt_suggestions"), "<runConfig.config.promptSuggestions.label>")
    XCTAssertNil(custom.optionTitle(id: "unknown_option"))

    let speed = select("fast-mode", name: "Speed", ["off", "fast", "ultrafast", "warp"])
    XCTAssertEqual(custom.optionTitle(speed), "<runConfig.config.speed.label>")
    XCTAssertEqual(custom.valueTitle(speed, "off"), "<runConfig.speed.standard.label>")
    XCTAssertEqual(custom.valueTitle(speed, "warp"), "WARP")

    let toggle = select("verbose", name: "Verbose", ["on", "off"])
    XCTAssertEqual(custom.optionTitle(toggle), "Verbose")
    XCTAssertEqual(custom.valueTitle(toggle, "on"), "<model.config.on>")
  }

  func testEffortLadderIsSharedAndUnknownIdsStayVerbatim() {
    let effort = select("reasoning_effort", name: "Reasoning Effort", ["low", "xhigh", "turbo"])
    let custom = labels("anything", cliType: "custom")
    XCTAssertEqual(custom.optionTitle(effort), "Reasoning Effort")
    XCTAssertEqual(custom.valueTitle(effort, "xhigh"), "<runConfig.effort.xhigh>")
    XCTAssertEqual(custom.valueTitle(effort, "turbo"), "TURBO")
    XCTAssertEqual(labels("codex").optionTitle(effort), "<runConfig.config.reasoningEffort.label>")

    XCTAssertEqual(RunConfigLabels.effortLabel(id: "High", text: key), "<runConfig.effort.high>")
    XCTAssertEqual(RunConfigLabels.effortLabel(id: "default", text: key), "<runConfig.value.default>")
    XCTAssertEqual(RunConfigLabels.effortLabel(id: "deep_think", name: "Deep Think", text: key), "Deep Think")
    XCTAssertEqual(RunConfigLabels.effortLabel(id: "deep_think", text: key), "deep_think")
  }

  func testClaudeDefaultModelIsLocalizedButModelNamesAreNot() {
    let claude = labels("claude")
    XCTAssertEqual(claude.modelTitle(CapabilityChoice(id: "default", name: "Default")), "<runConfig.value.default>")
    XCTAssertEqual(claude.modelTitle(CapabilityChoice(id: "opus", name: "Opus")), "Opus")
    XCTAssertEqual(labels("codex").modelTitle(CapabilityChoice(id: "default", name: "Default")), "Default")
  }

  /// Every key the vocabulary can produce exists in the catalog (the source check sees literals only).
  func testEveryProducedKeyIsInTheCatalog() {
    var produced: Set<String> = []
    let record: (String) -> String = { produced.insert($0); return $0 }
    let agents = ["claude", "codex", "kimi", "pi", "deepseek", "grok"]
    let ids = [
      "default", "accept-edits", "acceptEdits", "plan", "auto", "bypassPermissions", "dontAsk", "read-only", "agent",
      "agent-auto-review", "agent-full-access", "yolo", "workspace-write", "danger-full-access", "standard", "ptc",
      "minimal", "cordis", "ask", "always-approve", "on", "off", "fast", "ultrafast", "low", "medium", "high",
      "xhigh", "max", "ultra",
    ]
    let optionIds = [
      "mode", "model", "effort", "reasoning_effort", "thinking", "thought_level", "plan_mode", "fast", "fast-mode",
      "agent_preset", "permission_mode", "interaction_mode", "collaboration_mode", "prompt_suggestions",
    ]
    for agent in agents {
      let labels = RunConfigLabels(cliType: "builtin", agentType: agent, text: record)
      for id in ids { _ = labels.modeTitle(id: id) }
      for optionId in optionIds {
        let option = select(optionId, name: optionId, ids)
        _ = labels.optionTitle(option)
        _ = labels.optionDescription(option)
        for id in ids {
          _ = labels.valueTitle(option, id)
          _ = labels.valueDescription(option, id)
          _ = labels.permissionChoices([CapabilityChoice(id: id, name: id)], configId: optionId)
          _ = labels.permissionChoices([CapabilityChoice(id: id, name: id)], configId: nil)
        }
      }
    }
    XCTAssertGreaterThan(produced.count, 60)
    for key in produced {
      XCTAssertNotEqual(String(localized: String.LocalizationValue(key), bundle: .lody), key, "missing catalog key \(key)")
    }
  }
}
