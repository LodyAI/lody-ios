import Foundation

// Display-only projection: credentials and launch environment values never belong in this list.
struct AgentProviderMachine: Codable, Equatable, Sendable {
  var id: String
  var name: String
  var online: Bool
  var readOnly: Bool
  var os: String?
  var supportsSetup: Bool = false
  var supportsCodexProfiles: Bool?
  /// Claude, Grok and MiniMax providers may use an isolated account.
  var supportsAgentProfiles: Bool?
  var supportsAuthentication: Bool?
  var supportsPiExtensions: Bool?
  /// Why this device cannot manage the machine's Agents: `not-owner` or `outdated`.
  var agentBlock: String?

  /// Whether Agent configuration may be changed here; refreshing and signing in only need `!readOnly`.
  var canManage: Bool { !readOnly && agentBlock == nil }

  /// Desktop's management block, in its order: `not-owner`, then `outdated`, then `offline`. A
  /// blocked machine lists its Agents read-only (icon and name) under the notice naming the reason.
  var block: String? {
    if let agentBlock { return agentBlock }
    if readOnly { return "not-owner" }
    return online ? nil : "offline"
  }
}

struct AgentProviderItem: Codable, Equatable, Sendable {
  var id: String
  var machineId: String
  var name: String
  var cliType: String
  var agentType: String
  var prompt: String = ""
  var readOnly: Bool = false
  var command: String = ""
  var args: [String] = []
  /// Saved in the workspace before its machine stored Agents; it cannot run until its owner keeps it.
  var needsReview: Bool?
  /// A preset brand; a branded row is not a plain built-in of its agent type.
  var brandId: String?
  /// The login it runs with: `custom-api`, `isolated`, `isolated-shared` or `gateway`; nil is the machine's own.
  var account: String?
  /// When the machine last read this provider's models and modes (epoch ms).
  var capabilitiesReadAt: Double?
  /// When the machine last read a usable model list (desktop's `previousModelListTime`).
  var modelListReadAt: Double?
  /// The machine can re-read this provider's subscription quota.
  var quotaRefreshable: Bool?
}

struct AgentProviderSetup: Codable, Equatable, Sendable {
  var id: String
  var machineId: String
  var name: String
  var agentType: String
  var status: String
  var attempt: Int = 0
  var failureCode: String?
  var canRetry: Bool = false
  var canDelete: Bool = false
}

struct AgentProviderCatalogItem: Codable, Equatable, Sendable {
  var id: String
  var name: String
  var cliType: String
  var agentType: String
  var presetId: String?
}

struct AgentProviderReview: Codable, Equatable, Sendable {
  struct Variable: Codable, Equatable, Sendable {
    var name: String
    var value: String?
  }

  var id: String
  var name: String
  var revision: Int
  var cliType: String
  var agentType: String
  var command: String?
  var runtime: [String] = []
  var endpoint: String?
  var gateway: String?
  var env: [Variable] = []
  var prompt: String?
}

struct AgentProviderSnapshot: Codable, Equatable, Sendable {
  var machines: [AgentProviderMachine]
  var providers: [AgentProviderItem]
  var setups: [AgentProviderSetup]
  var catalog: [AgentProviderCatalogItem]
  var authRequired: Bool?
  var presets: [ProviderPreset]?
  var review: AgentProviderReview?

  /// What may be kept on disk: launch commands and arguments can carry credentials and the
  /// cached list is read-only, so they are dropped with the pending review and the sign-in state.
  var cacheable: AgentProviderSnapshot {
    var saved = self
    saved.authRequired = nil
    saved.review = nil
    for index in saved.providers.indices {
      saved.providers[index].command = ""
      saved.providers[index].args = []
    }
    return saved
  }
}

enum AgentProviderSections {
  /// Built-ins that may run on an isolated account instead of the machine's own login.
  static let managedAccountAgents: Set<String> = ["claude", "grok", "minimax"]
  /// Built-ins whose terms rule out isolated accounts: they always share the machine's login.
  static let restrictedAccountAgents: Set<String> = ["antigravity", "kimi"]

  static func merging(_ next: AgentProviderSnapshot, into previous: AgentProviderSnapshot?, machineID: String) -> AgentProviderSnapshot {
    let machines = Set(next.machines.map(\.id))
    var merged = next
    merged.providers = (previous?.providers ?? []).filter { $0.machineId != machineID && machines.contains($0.machineId) }
      + next.providers.filter { $0.machineId == machineID && machines.contains($0.machineId) }
    merged.setups = (previous?.setups ?? []).filter { $0.machineId != machineID && machines.contains($0.machineId) }
      + next.setups.filter { $0.machineId == machineID && machines.contains($0.machineId) }
    return merged
  }

  /// The chosen computer, else the first one the user owns, else the first listed (online first, then by name).
  static func selected(_ snapshot: AgentProviderSnapshot, id: String?) -> AgentProviderMachine? {
    snapshot.machines.first { $0.id == id } ?? snapshot.machines.first { !$0.readOnly } ?? snapshot.machines.first
  }

  /// Native built-ins of `agentType` already on the machine, providers and setups alike, apart from `excluding`.
  static func sameTypeCount(_ snapshot: AgentProviderSnapshot?, machineID: String, agentType: String, excluding: String?) -> Int {
    guard let snapshot else { return 0 }
    var ids: Set<String> = []
    for provider in snapshot.providers where provider.id != excluding && provider.machineId == machineID
      && provider.cliType == "builtin" && provider.agentType == agentType && (provider.brandId ?? "").isEmpty
      && provider.account != "gateway" {
      ids.insert(provider.id)
    }
    for setup in snapshot.setups where setup.id != excluding && setup.machineId == machineID && setup.agentType == agentType {
      ids.insert(setup.id)
    }
    return ids.count
  }

  /// The selected computer's line and its providers (tap to open; long-press for actions; a trailing
  /// Refresh button where the machine can read the provider's models and modes). A provider
  /// with subscription windows carries their compact summary as its accessibility value; the page draws
  /// it as the row's quota line (`AgentProviderRowContent`). Adding lives in the bar's "+".
  /// `refreshing` maps each provider being refreshed (`refreshKey`) to the progress line shown in
  /// place of its subtitle; several providers may refresh at once. A blocked machine (`block`)
  /// lists its providers by icon and name only, under the notice, with no actions or setups.
  static func make(_ snapshot: AgentProviderSnapshot, selectedID: String?, busy: Bool, usage: [String: AgentUsage] = [:],
                   now: Double = Date().timeIntervalSince1970 * 1000,
                   refreshing: [String: String] = [:]) -> [LodyListSection] {
    guard let machine = selected(snapshot, id: selectedID) else { return [] }
    var computers = LodyListSection()
    computers.id = "provider-machine"
    var selector = machineRow(machine)
    selector.id = "provider-machine-picker"
    selector.action = snapshot.machines.count > 1
    selector.disclosure = snapshot.machines.count > 1
    computers.rows = [selector]

    var providers = LodyListSection()
    providers.id = "providers"
    providers.header = text("title")
    let locked = machine.readOnly
    let manage = machine.canManage
    if let message = blockedMessage(machine) {
      var notice = LodyListRow()
      notice.id = "providers-blocked"
      notice.title = message
      notice.image = machine.block == "offline" ? "wifi.slash" : "lock"
      notice.wrapSubtitle = true
      providers.rows = [notice] + visibleProviders(snapshot, machineID: machine.id).map { provider in
        var row = LodyListRow()
        row.id = "provider:\(provider.id)"
        row.title = displayName(provider)
        row.image = provider.cliType == "custom" ? "terminal" : "sparkles"
        row.imageAsset = LodyAgentIcon.asset(cliType: provider.cliType, agentType: provider.agentType) ?? ""
        return row
      }
      return [computers, providers]
    }
    providers.rows = snapshot.setups.filter { $0.machineId == machine.id && $0.agentType != "sorbet" }.map { setup in
      var row = LodyListRow()
      row.id = "provider-setup:\(setup.id)"
      row.title = setup.name
      row.imageAsset = LodyAgentIcon.asset(cliType: "builtin", agentType: setup.agentType) ?? ""
      row.image = "sparkles"
      row.subtitle = text("setup.\(setup.status)")
      row.wrapSubtitle = true
      let canAuthenticate = setup.status == "awaiting-auth" && machine.online && !locked && machine.supportsAuthentication == true
      if !busy {
        if canAuthenticate { row.menuActions.append(action("authenticate", "signIn", "person.crop.circle")) }
        if setup.canRetry && manage { row.menuActions.append(action("retry", "retry", "arrow.clockwise")) }
        if setup.canDelete && manage { row.menuActions.append(action("deleteSetup", "delete", "trash", destructive: true)) }
      }
      row.actions = row.menuActions
      row.action = !busy && ((setup.canRetry && manage) || canAuthenticate)
      return row
    }
    let windows = usageWindows(snapshot, machine: machine, usage: usage, now: now)
    providers.rows += visibleProviders(snapshot, machineID: machine.id).map { provider in
      var row = LodyListRow()
      row.id = "provider:\(provider.id)"
      row.title = displayName(provider)
      // Built-in config IDs can be identical on two computers.
      let progress = refreshing[refreshKey(machineId: machine.id, id: provider.id)]
      row.image = provider.cliType == "custom" ? "terminal" : "sparkles"
      row.imageAsset = LodyAgentIcon.asset(cliType: provider.cliType, agentType: provider.agentType) ?? ""
      row.subtitle = subtitle(provider)
      row.accessibilityValue = quotaSummary(windows[provider.id] ?? [])
      if let progress {
        row.subtitle = progress
        row.wrapSubtitle = true
      }
      row.action = true
      row.disclosure = true
      row.navigates = true
      if !busy, !locked, !provider.readOnly, manage, provider.needsReview != true {
        row.menuActions = [action("edit", "edit", "pencil"), action("delete", "delete", "trash", destructive: true)]
      }
      row.actions = row.menuActions
      // Refresh is the row's own button, not a menu entry, offered on the terms the menu had; it
      // stays in place (unavailable) while another change runs, and spins on the provider it reads.
      // Its hint is desktop's "Last read" tooltip.
      if !locked, !provider.readOnly, machine.online, provider.needsReview != true {
        var refresh = action("refresh", "refreshModels", "arrow.clockwise")
        refresh.hint = lastRead(provider.capabilitiesReadAt, now: now) ?? ""
        row.trailingAction = refresh
        if progress != nil { row.trailingActionState = .running }
        else if busy { row.trailingActionState = .disabled }
      }
      return row
    }
    if providers.rows.isEmpty {
      var empty = LodyListRow()
      empty.id = "providers-empty"
      empty.title = text(locked || !machine.online ? "empty" : "emptyAdd")
      if locked { empty.image = "lock" }
      else if machine.online { empty.image = "plus.circle" }
      else { empty.image = "wifi.slash" }
      empty.wrapSubtitle = true
      providers.rows = [empty]
    }
    return [computers, providers]
  }

  /// The machine's providers as listed, without unreleased Lody Agent entries, by name.
  static func visibleProviders(_ snapshot: AgentProviderSnapshot, machineID: String) -> [AgentProviderItem] {
    snapshot.providers.filter { $0.machineId == machineID && !($0.cliType == "builtin" && $0.agentType == "sorbet") }
      .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }

  static func displayName(_ provider: AgentProviderItem) -> String {
    provider.name.isEmpty ? RemoteSettingsSections.agentName(provider.agentType) : provider.name
  }

  /// One provider's refresh, keyed by its machine as well: built-in config IDs repeat across computers.
  static func refreshKey(machineId: String, id: String) -> String { machineId + "\u{0}" + id }

  /// Desktop's "Last read 5 minutes ago" for a provider whose models and modes the machine has read.
  static func lastRead(_ readAt: Double?, now: Double = LodyRelativeTime.now()) -> String? {
    guard let readAt, readAt.isFinite, readAt > 0 else { return nil }
    return String.localizedStringWithFormat(agentText("provider.lastRefreshed"), LodyRelativeTime.text(readAt, now: now))
  }

  /// Subscription windows per provider id, as the shared usage projection reports them.
  static func usageWindows(_ snapshot: AgentProviderSnapshot, machine: AgentProviderMachine, usage: [String: AgentUsage], now: Double) -> [String: [LodyListVisualItem]] {
    guard let reported = usage[machine.id] else { return [:] }
    var seen: Set<String> = []
    var result: [String: [LodyListVisualItem]] = [:]
    for provider in snapshot.providers where provider.machineId == machine.id {
      let item = RemoteSetting(kind: "agent", id: provider.id, name: provider.name, machineId: machine.id, detail: provider.agentType)
      let rings = RemoteSettingsSections.rings(item, reported, now: now).filter { seen.insert($0.id).inserted }
      guard !rings.isEmpty else { continue }
      result[provider.id] = rings
    }
    return result
  }

  /// Desktop's provider facts: review, then the kind (none for built-ins), then the account of a
  /// plain Codex, Claude, Grok or MiniMax built-in.
  static func subtitle(_ provider: AgentProviderItem) -> String {
    var parts: [String] = []
    if provider.needsReview == true { parts.append(text("needsReview")) }
    if provider.cliType == "custom" { parts.append(agentText("dialog.group.custom")) }
    else if provider.cliType != "builtin" { parts.append(agentText("dialog.group.registry")) }
    let accountAgents = managedAccountAgents.union(["codex"])
    if provider.cliType == "builtin", (provider.brandId ?? "").isEmpty, provider.account != "gateway",
       accountAgents.contains(provider.agentType) {
      let keys = [
        "custom-api": "codex.customApi",
        "isolated": "provider.isolatedAccount",
        "isolated-shared": "provider.isolatedSharedAssets",
      ]
      parts.append(agentText(provider.account.flatMap { keys[$0] } ?? "provider.machineDefaultAccount"))
    }
    return parts.joined(separator: " · ")
  }

  /// The inline quota line shows at most two windows: the tightest (least remaining), kept in
  /// their reported order, and counts the rest.
  static func compactQuota(_ windows: [LodyListVisualItem]) -> (shown: [LodyListVisualItem], more: Int) {
    let tightest = Set(windows.indices.sorted { a, b in
      windows[a].fraction == windows[b].fraction ? a < b : windows[a].fraction > windows[b].fraction
    }.prefix(2))
    let shown = windows.indices.filter { tightest.contains($0) }.map { windows[$0] }
    return (shown, windows.count - shown.count)
  }

  /// Whole percent left in a window.
  static func remaining(_ window: LodyListVisualItem) -> Int {
    Int(((1 - min(1, max(0, window.fraction))) * 100).rounded())
  }

  /// A window at or below a fifth of its allowance reads as a warning.
  static func quotaWarning(_ window: LodyListVisualItem) -> Bool { remaining(window) <= 20 }

  static func percent(_ value: Int) -> String { String.localizedStringWithFormat(text("quotaPercent"), value) }

  /// "Remaining 5h 82% 7d 40% +1", spoken and shown for a provider's windows; empty without any.
  static func quotaSummary(_ windows: [LodyListVisualItem]) -> String {
    guard !windows.isEmpty else { return "" }
    let compact = compactQuota(windows)
    var parts = [text("quotaRemaining")] + compact.shown.map { "\($0.shortLabel) \(percent(remaining($0)))" }
    if compact.more > 0 { parts.append(String.localizedStringWithFormat(text("quotaMore"), compact.more)) }
    return parts.joined(separator: " ")
  }

  struct QuotaGroup {
    var id: String
    var title: String
    var windows: [LodyListVisualItem]
  }

  /// Windows grouped by the quota (bucket or model) that reported them, in reported order. Window ids
  /// end in their index within the quota, so the prefix names the quota.
  static func quotaGroups(_ windows: [LodyListVisualItem]) -> [QuotaGroup] {
    var groups: [QuotaGroup] = []
    for window in windows {
      let key = window.id.lastIndex(of: ":").map { String(window.id[..<$0]) } ?? window.id
      if groups.last?.id == key { groups[groups.count - 1].windows.append(window) }
      else { groups.append(QuotaGroup(id: key, title: window.group, windows: [window])) }
    }
    return groups
  }

  static func picker(_ machines: [AgentProviderMachine], selectedID: String?) -> [LodyListSection] {
    var section = LodyListSection()
    section.id = "machines"
    section.rows = machines.map { machine in
      var row = machineRow(machine)
      row.id = "provider-machine:\(machine.id)"
      row.action = true
      row.selected = machine.id == selectedID
      return row
    }
    return [section]
  }

  private static func machineRow(_ machine: AgentProviderMachine) -> LodyListRow {
    var row = LodyListRow()
    row.title = machine.name.isEmpty ? machine.id : machine.name
    row.image = machineSymbol(machine)
    row.status = machine.online ? "online" : "offline"
    if machine.readOnly {
      row.trailingSymbol = "lock.fill"
      row.trailingSymbolLabel = text("teammateMachine")
    }
    return row
  }

  static func machineSymbol(_ machine: AgentProviderMachine) -> String {
    let os = (machine.os ?? "").lowercased()
    if os.contains("win") { return "pc" }
    if os.contains("linux") { return "server.rack" }
    let name = machine.name.lowercased()
    if name.contains("macbook") { return "laptopcomputer" }
    if name.contains("imac") { return "desktopcomputer" }
    if name.contains("mini") { return "macmini" }
    return "desktopcomputer"
  }

  private static func action(_ id: String, _ title: String, _ symbol: String, destructive: Bool = false) -> LodyListAction {
    LodyListAction(id: id, title: text(title), symbol: symbol, destructive: destructive)
  }

  static func text(_ key: String) -> String {
    String(localized: String.LocalizationValue("settings.providers." + key), bundle: .lody)
  }

  /// Copy shared with desktop under its `settings.agent.` keys.
  static func agentText(_ key: String) -> String {
    String(localized: String.LocalizationValue("settings.agent." + key), bundle: .lody)
  }

  /// "Reading options for GPT-6 Astra (2/7)": the model a capability refresh is reading.
  static func refreshProgress(modelName: String, index: Int, total: Int) -> String {
    String.localizedStringWithFormat(text("readingModelOptions"), modelName, index, total)
  }

  /// The machine keeps every launch field itself; this says why this device may not change them.
  static func blockedMessage(_ machine: AgentProviderMachine) -> String? {
    switch machine.block {
    case "not-owner": return text("notOwner")
    case "outdated": return text("blockedOutdated")
    case "offline":
      let name = machine.name.isEmpty ? machine.id : machine.name
      return String.localizedStringWithFormat(agentText("machineOwned.offline"), name, "lody daemon start")
    default: return nil
    }
  }

  /// The message for a failed Agent change, from the code the runtime reports.
  static func writeMessage(_ error: Error) -> String {
    let described = "\(error) \((error as NSError).localizedDescription)"
    let mapping: [(String, String)] = [
      ("provider_conflict", "conflict"),
      ("provider_not_found", "conflict"),
      // Codes the machine or the runtime refuses a configuration with.
      ("invalid_", "invalidSettings"),
      ("_unsupported", "invalidSettings"),
      ("provider_not_supported", "invalidSettings"),
      ("provider_title_managed", "invalidSettings"),
      ("provider_identity_immutable", "invalidSettings"),
      ("provider_override", "invalidSettings"),
      ("machine_outdated", "blockedOutdated"),
      ("setting_read_only", "notOwner"),
      ("machine_unavailable", "offlineWrite"),
    ]
    if let key = mapping.first(where: { described.contains($0.0) })?.1 { return text(key) }
    return text("writeFailed")
  }
}

struct ProviderPreset: Codable, Equatable, Sendable {
  struct Endpoint: Codable, Equatable, Sendable {
    var id: String
    var name: String
    var url: String
  }
  struct Mode: Codable, Equatable, Sendable {
    var id: String
    var name: String
    var endpoint: String?
    var tokenPrefix: String?
    var customEndpoint: Bool
    var endpoints: [Endpoint]
  }
  var id: String
  var name: String
  var cliType: String
  var agentType: String
  var tokenEnvKey: String
  var protectedEnvKeys: [String]
  var modes: [Mode]
}

// Lody's own preset modes and clusters read localized by id, as desktop; brand names
// (bigmodel.cn, z.ai) and unknown ids keep the preset's text.
extension ProviderPreset.Mode {
  var displayName: String {
    let keys = ["pay-as-you-go": "presetMode.payAsYouGo", "token-plan": "presetMode.tokenPlan"]
    return keys[id].map(AgentProviderSections.text) ?? name
  }
}

extension ProviderPreset.Endpoint {
  var displayName: String {
    let keys = ["cn": "presetEndpoint.cn", "sgp": "presetEndpoint.sgp", "ams": "presetEndpoint.ams"]
    return keys[id].map(AgentProviderSections.text) ?? name
  }
}

