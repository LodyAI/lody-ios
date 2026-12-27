import Foundation

enum HomeWidgetProjection {
  static func text(_ value: String, limit: Int) -> String {
    let trimmed = value.components(separatedBy: .controlCharacters).joined(separator: " ")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return String(trimmed.unicodeScalars.prefix(limit))
  }

  @MainActor static func conversations(_ list: SessionListState, usage: [String: AgentUsage]) -> [WidgetConversation] {
    // Reuse the indexed owner filter, attention policy and deterministic order
    // without requiring ActivityKit authorization or an existing Live Activity.
    ConversationActivities.summary(list).items.prefix(3).compactMap { item in
      guard let session = list.catalog.session(item.id), session.userId == list.userId else { return nil }
      let config = usage[session.machineId]?.configs.first { $0.id == session.agentConfigId }
      let configured = text(config?.name ?? "", limit: 48)
      let fallback = RemoteSettingsSections.agentName(session.agentType)
      let name = configured.isEmpty ? text(fallback, limit: 48) : configured
      let status: WidgetConversation.Status
      switch item.status {
      case .permission, .question: status = .waiting
      case .running: status = .running
      case .unread: status = .unread
      }
      return WidgetConversation(
        title: text(item.title, limit: 96), status: status,
        agentLogoKind: text(item.agentLogoKind, limit: 48), agentLogoText: text(item.agentLogoText, limit: 3),
        agentName: name.isEmpty ? "Agent" : name, updatedAt: max(0, item.updatedAt)
      )
    }
  }

  struct RefreshTarget: Hashable, Sendable {
    let machine: String
    let config: String
    var needsConfirmation = false
  }

  struct Limits: Equatable, Sendable {
    var providers: [WidgetProvider]
    var targets: [RefreshTarget]
  }

  private struct Candidate {
    let target: RefreshTarget
    let provider: String
    let online: Bool
    let quota: AgentQuota?
    let name: String
    let machineName: String
  }

  // Prefer one account per provider, then fill empty rows with other profiles.
  private static func select(_ values: [Candidate]) -> [Candidate] {
    let order = ["codex", "claude", "kimi", "deepseek", "minimax", "mimo", "glm"]
    let sorted = values.sorted { left, right in
      if left.online != right.online { return left.online }
      let a = order.firstIndex(of: left.provider) ?? order.count
      let b = order.firstIndex(of: right.provider) ?? order.count
      if a != b { return a < b }
      return (left.target.machine, left.target.config, left.quota?.id ?? "")
        < (right.target.machine, right.target.config, right.quota?.id ?? "")
    }
    var selected: [Candidate] = [], extra: [Candidate] = []
    var seen = Set<String>()
    for item in sorted {
      if seen.insert(item.provider).inserted { selected.append(item) }
      else if extra.count < 3 { extra.append(item) }
      if selected.count == 3 { break }
    }
    return Array((selected + extra).prefix(3))
  }

  static func limits(_ list: SessionListState, usage: [String: AgentUsage]) -> Limits {
    var sources: [Candidate] = [], refreshable: [Candidate] = []
    for (machine, report) in usage where list.catalog.machineOwners[machine] == list.userId {
      let online = list.presence.status(of: machine) == "online"
      let machineName = text(list.catalog.machineNames[machine] ?? "", limit: 48)
      let canQuery = (list.catalog.machineCapabilities[machine]?["providerRateLimitsRefresh"] ?? 0) >= 1
      for config in report.configs where config.eligible && config.rateLimitsAvailable == true && !config.id.isEmpty {
        let target = RefreshTarget(machine: machine, config: config.id,
                                   needsConfirmation: config.rateLimitsQueryable == nil)
        let name = config.name.isEmpty ? config.provider : config.name
        if online && canQuery && config.rateLimitsQueryable != false {
          refreshable.append(Candidate(target: target, provider: config.provider, online: true,
                                      quota: nil, name: name, machineName: machineName))
        }
        for quota in report.quotas where quota.agentConfigId == config.id && quota.provider == config.provider {
          guard quota.windows.contains(where: { window($0) != nil }) else { continue }
          let label = [name, quota.name ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
          sources.append(Candidate(target: target, provider: config.provider, online: online,
                                   quota: quota, name: label, machineName: machineName))
        }
      }
    }
    let selected = select(sources)
    let providers = selected.map { item in
      let windows = item.quota?.windows.compactMap(window) ?? []
      let name = text(item.name, limit: 48)
      return WidgetProvider(
        name: name.isEmpty ? "Agent" : name,
        machineName: item.machineName.isEmpty ? String(localized: "create.machine.unnamed", bundle: .lody) : item.machineName,
        sourceIndex: selected.firstIndex { $0.target.machine == item.target.machine } ?? 0,
        logoKind: text(item.provider, limit: 48), logoText: text(item.provider, limit: 2).uppercased(),
        online: item.online, windows: Array(windows.prefix(2)), additionalWindows: min(999, max(0, windows.count - 2))
      )
    }
    return Limits(providers: providers, targets: select(refreshable).map(\.target))
  }

  private static func window(_ value: UsageWindow) -> WidgetProvider.Window? {
    var parts: [String] = []
    if let seconds = value.duration, seconds >= 1, seconds <= 8_640_000_000_000 {
      if seconds.truncatingRemainder(dividingBy: 86400) == 0 { parts.append("\(Int(seconds / 86400))d") }
      else if seconds.truncatingRemainder(dividingBy: 3600) == 0 { parts.append("\(Int(seconds / 3600))h") }
      else { parts.append("\(max(1, Int((seconds / 60).rounded())))m") }
    }
    let label = text(value.label ?? "", limit: 48)
    if !label.isEmpty && label != parts.first { parts.append(label) }
    let result = WidgetProvider.Window(label: parts.joined(separator: " · "), duration: value.duration,
                                       remainingPercent: 100 - value.usedPercent, resetsAt: value.resetsAt)
    return result.valid ? result : nil
  }
}

extension WorkspaceUsage {
  // Decode only the hourly workspace totals and model counts. User lists, cost
  // and per-member breakdowns never enter the App Group.
  private struct HourlyUsage: Decodable {
    struct Bucket: Decodable {
      struct Model: Decodable {
        let modelId: String
        let tokens: Double
      }
      let bucketStartMs: Double
      let tokens: Double
      let byModel: [Model]?
    }
    let workspaceId: String
    let range: String
    let startMs: Double
    let endMs: Double
    let bucketSizeMs: Double
    let totals: UsageTotals
    let buckets: [Bucket]
  }

  nonisolated static func widgetUsage(_ data: Data, workspace: String, now: Date) -> WidgetTokenUsage? {
    guard let raw = try? JSONDecoder().decode(HourlyUsage.self, from: data),
          raw.workspaceId == workspace, raw.range == "day", raw.bucketSizeMs == WidgetTokenUsage.hour,
          raw.buckets.count <= 25 else { return nil }
    var totals: [String: Double] = [:]
    for bucket in raw.buckets {
      for model in bucket.byModel ?? [] {
        guard WidgetTokenUsage.validCount(model.tokens), bucket.bucketStartMs <= raw.endMs || model.tokens == 0 else { return nil }
        totals[model.modelId, default: 0] += model.tokens
      }
    }
    guard totals.values.allSatisfy(WidgetTokenUsage.validCount) else { return nil }
    let models = totals.filter { $0.value > 0 }
      .sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
      .prefix(2).compactMap { key, value -> WidgetTokenUsage.Model? in
        let label = key.replacingOccurrences(of: "(recommended)", with: "", options: .caseInsensitive)
        let name = HomeWidgetProjection.text(label, limit: 64)
        return name.isEmpty ? nil : .init(name: name, tokens: value)
      }
    var breakdown: WidgetTokenUsage.Breakdown?
    if let parts = raw.totals.breakdown, let input = parts.inputTokens, let output = parts.outputTokens,
       let cache = parts.cacheReadInputTokens {
      breakdown = .init(input: input, output: output, cacheRead: cache)
    }
    let usage = WidgetTokenUsage(
      startMs: raw.startMs, endMs: raw.endMs, total: raw.totals.tokens, models: models, breakdown: breakdown,
      buckets: raw.buckets.map { .init(startMs: $0.bucketStartMs, tokens: $0.tokens) }
    )
    return usage.valid(at: now) ? usage : nil
  }
}
