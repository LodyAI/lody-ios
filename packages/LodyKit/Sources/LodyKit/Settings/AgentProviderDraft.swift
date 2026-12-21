import Foundation
import LodyCore

/// Shared mutable draft for a provider being created or edited across Level 2 and Level 3 pages.
/// Untouched server-owned fields remain omitted on save so stored values are preserved verbatim.
@MainActor
final class AgentProviderDraft {
  static let deepSeekOfficialURL = "https://api.deepseek.com/anthropic"
  static let codexDefaultURL = "https://api.openai.com/v1"

  /// Desktop's account-mode policy for the selected type (`resolveBuiltinAccountModeState`).
  enum AccountPolicy: Equatable {
    case unmanaged
    case restricted(String)
    case codex
    case managed
  }

  let machine: AgentProviderMachine
  var item: AgentProviderItem?
  let presets: [ProviderPreset]
  let newID: String
  /// Native built-ins of the same agent type already on this machine, providers and setups alike.
  let sameTypeCount: Int

  var selected: AgentProviderCatalogItem?
  var detail: ProviderDetail?
  var capabilities = ProviderCapabilities()

  // Basics
  var name: String
  var prompt: String
  /// Single-line launch command for Custom ACP (command + args combined, matching Web).
  var commandLine: String

  // Account & Connection
  var presetModeID: String?
  var endpointValue: String?
  var presetChanged = false
  var deepSeekCustomEndpoint = false
  var deepSeekEndpointChanged = false
  var credentialDraft = ""
  var codexSupported = false
  var agentProfilesSupported = false
  /// The account mode chosen on create (`default`, `chatgpt`, `api-key`, `oauth`); nil follows the default rule.
  var accountSelection: String?
  var codexURL = AgentProviderDraft.codexDefaultURL
  /// Whether an isolated account also reads the host's skills and instruction files.
  var sharedAssets = false
  private let profileID = UUID().uuidString.lowercased()

  // Title generation (explicit user choices only; unset stays empty)
  var titleValues: [String: ProviderJSON] = [:]
  var titleChanged = false

  // Environment (write-only patch: absent = keep, nil = remove, string = replace)
  var envKeys: [String] = []
  var envPatch: [String: String?] = [:]

  // Live refresh & load status (non-blocking)
  var detailLoading = false
  var detailFailed = false
  var refreshingModels = false
  var refreshModelName = ""
  var refreshIndex = 0
  var refreshTotal = 0
  var refreshError: String?
  var authRequired = false

  private var observers: [(id: UUID, handler: @MainActor () -> Void)] = []

  init(machine: AgentProviderMachine, item: AgentProviderItem?, selected: AgentProviderCatalogItem?, presets: [ProviderPreset],
       sameTypeCount: Int = 0) {
    self.machine = machine
    self.sameTypeCount = sameTypeCount
    self.item = item
    self.selected = selected
    self.presets = presets
    self.newID = item?.id ?? UUID().uuidString.lowercased()
    self.name = item?.name ?? selected?.name ?? ""
    self.prompt = item?.prompt ?? ""
    self.commandLine = Self.formatCommandLine(command: item?.command ?? "", args: item?.args ?? [])
    self.codexSupported = machine.supportsCodexProfiles == true
    self.agentProfilesSupported = machine.supportsAgentProfiles == true
    if let preset = self.preset {
      self.presetModeID = preset.modes.first?.id
    }
  }

  @discardableResult
  func observe(_ handler: @escaping @MainActor () -> Void) -> UUID {
    let id = UUID()
    observers.append((id, handler))
    return id
  }

  func removeObserver(_ id: UUID) {
    observers.removeAll { $0.id == id }
  }

  func notifyChanged() {
    for entry in observers { entry.handler() }
  }

  var isNew: Bool { item == nil }
  var isReadOnly: Bool { machine.readOnly || item?.readOnly == true }
  var providerID: String { item?.id ?? newID }

  var preset: ProviderPreset? {
    guard let id = selected?.presetId else { return nil }
    return presets.first { $0.id == id }
  }

  var activePresetMode: ProviderPreset.Mode? {
    guard let preset else { return nil }
    return preset.modes.first { $0.id == presetModeID } ?? preset.modes.first
  }

  var isDeepSeek: Bool { selected?.cliType == "builtin" && selected?.agentType == "deepseek" }
  var isCustom: Bool { selected?.cliType == "custom" }
  var showsCodex: Bool { accountPolicy == .codex }

  /// A built-in Lody ships as is: not a preset, nor a branded copy.
  var isNativeBuiltin: Bool {
    selected?.cliType == "builtin" && selected?.presetId == nil && preset == nil && item?.brandId == nil
      && item?.account != "gateway"
  }

  var accountPolicy: AccountPolicy {
    guard isNativeBuiltin, let type = selected?.agentType else { return .unmanaged }
    if AgentProviderSections.restrictedAccountAgents.contains(type) { return .restricted(type) }
    if type == "codex", codexSupported { return .codex }
    if AgentProviderSections.managedAccountAgents.contains(type), agentProfilesSupported { return .managed }
    return .unmanaged
  }

  /// `default`, `chatgpt`, `api-key` or `oauth`. An existing provider keeps the mode it was created with.
  var accountMode: String {
    if !isNew {
      if case .object(let profile) = detail?.codexAuth {
        if case .string(let mode) = profile["mode"] { return mode }
        return "chatgpt"
      }
      return detail?.accountProfile != nil ? "oauth" : "default"
    }
    switch accountPolicy {
    case .codex: return accountSelection ?? (sameTypeCount > 0 ? "chatgpt" : "default")
    case .managed: return accountSelection ?? (sameTypeCount > 0 ? "oauth" : "default")
    default: return "default"
    }
  }

  var hasIsolatedAccount: Bool { accountMode != "default" }

  /// Creating a second provider of a type on its machine default shares that machine's CLI login.
  var showsSharedDefaultWarning: Bool {
    guard isNew, sameTypeCount > 0, accountMode == "default" else { return false }
    return accountPolicy == .codex || accountPolicy == .managed
  }

  /// The terms notice for Antigravity and Kimi, which never get an isolated account.
  var restrictedAccountNotice: String? {
    guard case .restricted(let type) = accountPolicy else { return nil }
    let group = isNew && sameTypeCount > 0 ? "restrictedMultiAdd" : "restricted"
    return AgentProviderSections.agentText("accountMode.\(group).\(type)")
  }

  /// The list row's account fact after a save, before the machine republishes it.
  var listAccount: String? {
    guard hasIsolatedAccount else { return item?.account }
    if accountMode == "api-key" { return "custom-api" }
    return sharedAssets ? "isolated-shared" : "isolated"
  }

  private var sharedAssetsChanged: Bool {
    hasIsolatedAccount && sharedAssets != (detail?.profileSharedAssets == true)
  }

  var hasCredentials: Bool { preset != nil || isDeepSeek }

  var supportsAuthentication: Bool {
    guard !isNew, !isReadOnly, machine.online, let detail else { return false }
    return detail.supportsAuthentication
  }

  var protectedEnvKeys: Set<String> {
    if let preset { return Set(preset.protectedEnvKeys).union([preset.tokenEnvKey]) }
    if isDeepSeek { return ["DEEPSEEK_API_KEY", "DEEPSEEK_BASE_URL"] }
    return []
  }

  var tokenEnvKey: String? {
    if let preset { return preset.tokenEnvKey }
    if isDeepSeek { return "DEEPSEEK_API_KEY" }
    return nil
  }

  var hasSavedCredential: Bool {
    guard let key = tokenEnvKey else { return false }
    return detail?.env.contains { $0.key == key && $0.hasValue } == true
  }

  var currentEndpointText: String {
    if isDeepSeek {
      if let endpointValue { return endpointValue }
      return detail?.endpoints.first { $0.key == "DEEPSEEK_BASE_URL" }?.value ?? Self.deepSeekOfficialURL
    }
    if let endpointValue { return endpointValue }
    if let saved = detail?.endpoints.first(where: { $0.key == "ANTHROPIC_BASE_URL" })?.value { return saved }
    return activePresetMode?.endpoint ?? activePresetMode?.endpoints.first?.url ?? ""
  }

  var titleOptions: [ProviderCapabilities.Option] {
    var options = capabilities.options
    if !capabilities.models.isEmpty && !options.contains(where: { $0.id == "model" }) {
      options.insert(.init(id: "model", name: AgentProviderSections.text("titleModel"), type: "select", choices: capabilities.models), at: 0)
    }
    if !capabilities.modes.isEmpty && !options.contains(where: { $0.id == "mode" }) {
      options.append(.init(id: "mode", name: AgentProviderSections.text("titleMode"), type: "select", choices: capabilities.modes))
    }
    return options
  }

  var showsTitleGeneration: Bool {
    preset == nil && !capabilities.sessionTitle && !titleOptions.isEmpty
  }

  var visibleEnvKeys: [String] {
    Set(envKeys).union(envPatch.keys).subtracting(protectedEnvKeys).sorted()
  }

  var effectiveEnvCount: Int {
    visibleEnvKeys.filter { key in
      if let change = envPatch[key] { return change != nil }
      return envKeys.contains(key)
    }.count
  }

  var envHasPendingChanges: Bool {
    envPatch.keys.contains { !protectedEnvKeys.contains($0) }
  }

  var parsedCustomCommand: (command: String, args: [String])? {
    Self.parseCommandLine(commandLine)
  }

  var hasChanges: Bool {
    if isNew { return true }
    guard let item else { return true }
    if trimmedName != item.name { return true }
    if prompt != item.prompt { return true }
    if isCustom {
      let parsed = parsedCustomCommand
      if (parsed?.command ?? "") != item.command || (parsed?.args ?? []) != item.args { return true }
    }
    if !credentialDraft.isEmpty || presetChanged || deepSeekEndpointChanged { return true }
    if titleChanged || envHasPendingChanges || sharedAssetsChanged { return true }
    return false
  }

  var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

  var isValid: Bool {
    guard selected != nil, !trimmedName.isEmpty else { return false }
    // The machine does not publish a launch command, so an existing Agent may leave it blank to keep it.
    if isCustom, parsedCustomCommand == nil, isNew || !commandLine.trimmingCharacters(in: .whitespaces).isEmpty { return false }
    if isNew, hasCredentials, credentialDraft.isEmpty { return false }
    if let prefix = activePresetMode?.tokenPrefix, !credentialDraft.isEmpty, !credentialDraft.hasPrefix(prefix) { return false }
    if isDeepSeek, deepSeekCustomEndpoint, currentEndpointText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
    return true
  }

  func load(_ detail: ProviderDetail) {
    self.detail = detail
    capabilities = detail.capabilities
    codexSupported = detail.supportsCodexProfiles
    if let supported = detail.supportsAgentProfiles { agentProfilesSupported = supported }
    sharedAssets = detail.profileSharedAssets == true
    envKeys = detail.env.map(\.key)
    titleValues.removeAll()
    titleChanged = false
    if case .object(let generation) = detail.titleGeneration,
       case .object(let values) = generation["configOptionValues"] {
      titleValues = values
    }
    if let presetID = detail.presetId, let preset = presets.first(where: { $0.id == presetID }) {
      selected = AgentProviderCatalogItem(id: preset.id, name: preset.name, cliType: preset.cliType, agentType: preset.agentType, presetId: preset.id)
    }
    if case .object(let profile) = detail.codexAuth, case .string(let url) = profile["baseUrl"] {
      codexURL = url
    }
    if let current = detail.endpoints.first?.value {
      endpointValue = current
      if isDeepSeek {
        deepSeekCustomEndpoint = current.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != Self.deepSeekOfficialURL
      } else if let preset {
        presetModeID = preset.modes.first(where: { $0.endpoint == current || $0.endpoints.contains(where: { $0.url == current }) })?.id
          ?? preset.modes.first(where: { $0.customEndpoint })?.id
          ?? presetModeID
      }
    } else if isDeepSeek {
      deepSeekCustomEndpoint = false
    }
    presetChanged = false
    deepSeekEndpointChanged = false
    notifyChanged()
  }

  func updateCapabilities(_ next: ProviderCapabilities, authRequired: Bool = false) {
    capabilities = next
    self.authRequired = authRequired
    notifyChanged()
  }

  func clearSecrets() {
    credentialDraft = ""
    envPatch.removeAll()
    notifyChanged()
  }

  /// Run-config labels for the selected agent: Lody's own option ids read localized, others verbatim.
  private var runConfigLabels: RunConfigLabels {
    RunConfigLabels(cliType: selected?.cliType, agentType: selected?.agentType)
  }

  private static func configOption(_ option: ProviderCapabilities.Option) -> ConfigOption {
    ConfigOption(
      id: option.id, name: option.name, category: option.category, type: option.type,
      options: option.choices.map { CapabilityChoice(id: $0.id, name: $0.name) })
  }

  func titleOptionName(_ option: ProviderCapabilities.Option) -> String {
    runConfigLabels.optionTitle(Self.configOption(option))
  }

  func titleChoices(for option: ProviderCapabilities.Option) -> [(id: String, name: String, value: ProviderJSON)] {
    if option.type == "boolean" {
      return [
        ("true", AgentProviderSections.text("enabled"), .bool(true)),
        ("false", AgentProviderSections.text("disabled"), .bool(false)),
      ]
    }
    let labels = runConfigLabels
    let config = Self.configOption(option)
    return option.choices.map { choice in
      var name = labels.valueTitle(config, choice.id)
      // The synthesized Mode row lists the agent's dedicated modes.
      if option.id == "mode", name == choice.name {
        name = labels.modeTitle(CapabilityChoice(id: choice.id, name: choice.name))
      }
      return (choice.id, name, ProviderJSON.string(choice.id))
    }
  }

  func titleSummary() -> String? {
    guard showsTitleGeneration else { return nil }
    var parts: [String] = []
    for option in titleOptions {
      guard let override = titleValues[option.id] else { continue }
      let choices = titleChoices(for: option)
      if let match = choices.first(where: { $0.value == override }) {
        if option.type == "boolean" { parts.append("\(titleOptionName(option)): \(match.name)") }
        else { parts.append(match.name) }
      } else if case .string(let raw) = override, !raw.isEmpty {
        parts.append(raw)
      }
    }
    return parts.isEmpty ? nil : parts.joined(separator: " · ")
  }

  func buildFields() -> AgentProviderFields? {
    guard let selected else { return nil }
    let parsedCustom = isCustom ? parsedCustomCommand : nil
    var fields = AgentProviderFields(
      name: trimmedName,
      prompt: prompt,
      cliType: selected.cliType,
      agentType: selected.agentType,
      command: parsedCustom?.command ?? "",
      args: parsedCustom?.args ?? []
    )
    fields.detailRevision = detail?.revision
    // The account is fixed at creation; Machine default sends neither profile.
    if isNew, accountPolicy == .codex, accountMode != "default" {
      var profile: [String: ProviderJSON] = ["mode": .string(accountMode), "profileId": .string(profileID)]
      if accountMode == "api-key" {
        profile["baseUrl"] = .string(codexURL.trimmingCharacters(in: .whitespacesAndNewlines))
      }
      fields.codexAuth = .object(profile)
    } else if isNew, accountPolicy == .managed, accountMode == "oauth" {
      fields.accountProfile = .object(["mode": .string("oauth"), "profileId": .string(profileID)])
    }
    if isNew ? hasIsolatedAccount : sharedAssetsChanged {
      fields.profileSharedAssets = sharedAssets
    }
    var patch = envPatch.filter { !protectedEnvKeys.contains($0.key) }
    let endpoint = currentEndpointText.trimmingCharacters(in: .whitespacesAndNewlines)
    if let preset {
      if detail == nil || presetChanged || !credentialDraft.isEmpty || detail?.presetId != preset.id {
        fields.presetId = preset.id
        fields.presetModeId = activePresetMode?.id
        fields.presetEndpoint = endpoint.isEmpty ? nil : endpoint
      }
      if !credentialDraft.isEmpty {
        patch.updateValue(credentialDraft, forKey: preset.tokenEnvKey)
      }
    } else if isDeepSeek {
      if !credentialDraft.isEmpty {
        patch.updateValue(credentialDraft, forKey: "DEEPSEEK_API_KEY")
      }
      if isNew || deepSeekEndpointChanged {
        let targetURL = deepSeekCustomEndpoint ? endpoint : Self.deepSeekOfficialURL
        patch.updateValue(targetURL.isEmpty ? nil : targetURL, forKey: "DEEPSEEK_BASE_URL")
      }
    }
    if !patch.isEmpty { fields.envPatch = patch }

    if titleChanged {
      if titleValues.isEmpty {
        fields.titleGeneration = .object(["action": .string("clear")])
      } else {
        fields.titleGeneration = .object([
          "action": .string("set"),
          "value": .object(["configOptionValues": .object(titleValues)]),
        ])
      }
    }

    return fields
  }

  // MARK: - Command line formatting / parsing (matches Web Custom ACP single-line command)

  static func formatCommandLine(command: String, args: [String]) -> String {
    let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    let tokens = [trimmed] + args
    return tokens.map { token -> String in
      guard token.contains(where: { $0.isWhitespace || $0 == "\"" || $0 == "'" || $0 == "\\" }) else { return token }
      let escaped = token.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
      return "\"\(escaped)\""
    }.joined(separator: " ")
  }

  static func parseCommandLine(_ line: String) -> (command: String, args: [String])? {
    var tokens: [String] = []
    var current = ""
    var inToken = false
    var quote: Character?
    var escaping = false

    for ch in line {
      if escaping {
        current.append(ch)
        inToken = true
        escaping = false
        continue
      }
      if ch == "\\", quote != "'" {
        escaping = true
        inToken = true
        continue
      }
      if let active = quote {
        if ch == active {
          quote = nil
        } else {
          current.append(ch)
        }
        continue
      }
      if ch == "\"" || ch == "'" {
        quote = ch
        inToken = true
        continue
      }
      if ch.isWhitespace {
        if inToken {
          tokens.append(current)
          current = ""
          inToken = false
        }
        continue
      }
      current.append(ch)
      inToken = true
    }
    if quote != nil || escaping { return nil }
    if inToken { tokens.append(current) }
    guard let first = tokens.first, !first.isEmpty else { return nil }
    return (first, Array(tokens.dropFirst()))
  }
}
