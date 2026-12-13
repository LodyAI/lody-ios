import LodyCore
import LodyDesignSystem
import SwiftUI
import UIKit

// Graphic-first, restrained overview of the selected computer's hardware telemetry and
// rate-limit-capable agents in the upper canvas of the New Session screen.
//
// Visual grammar:
// - Monochrome Ink by default; color is reserved strictly for status (green online dot,
//   amber warning, red critical).
// - Hardware telemetry uses 240-degree open-bottom load dials (CPU / RAM / Disk).
// - Agent quotas use 360-degree dual concentric capacity rings (outer = shorter/tighter
//   window, inner = longer window) with the agent's brand mark centered inside.
// - Tapping any agent ring opens a compact detail sheet with all windows and reset times.

// MARK: - Model

enum MachineOverviewTone: Equatable, Sendable {
  case normal
  case warning
  case critical
}

enum MachineOverviewStatus: Equatable, Sendable {
  case online
  case offline
  case unknown
}

struct MachineTelemetryMetric: Identifiable, Equatable, Sendable {
  enum Kind: String, Equatable, Sendable {
    case cpu
    case memory
    case disk

    var symbol: String {
      switch self {
      case .cpu: "cpu"
      case .memory: "memorychip"
      case .disk: "internaldrive"
      }
    }
  }

  let kind: Kind
  var id: String { kind.rawValue }
  /// 0...1 load or used fraction.
  let fraction: Double
  /// Compact tabular figure shown under the dial ("24%", "62%", "142G").
  let value: String
  /// Concise VoiceOver summary ("CPU 24%, 16 cores").
  let accessibilityLabel: String
  let tone: MachineOverviewTone
}

struct MachineAgentQuotaWindow: Identifiable, Equatable, Sendable {
  let id: String
  /// Raw provider window label (e.g. "Gemini Models"), used for provider-specific prioritization.
  let rawLabel: String?
  /// Ultra-compact tag ("5h", "7d", "3d").
  let shortLabel: String
  /// Descriptive label for the detail sheet and VoiceOver.
  let fullLabel: String
  /// 0...100 used percentage, matching the composer usage ring.
  let usedPercent: Int
  /// 0...1 used fraction.
  let usedFraction: Double
  let duration: Double?
  let resetsAt: Double?
  let tone: MachineOverviewTone
}

struct MachineAgentQuotaItem: Identifiable, Equatable {
  let id: String
  let provider: String
  let name: String
  /// Shown only when multiple configs share the same provider on this computer.
  let disambiguator: String?
  let glyph: CreateGlyph
  let active: Bool
  /// One or two primary windows rendered as concentric rings (outer first, inner second).
  let primaryWindows: [MachineAgentQuotaWindow]
  let extraWindowCount: Int
  /// All reported windows across this agent's quotas, for the tap-to-inspect detail sheet.
  let allWindows: [MachineAgentQuotaWindow]
}

struct CreateMachineOverview: Equatable {
  let machineId: String
  let symbol: String
  let osLabel: String?
  let status: MachineOverviewStatus
  /// Compact hardware notation ("16c · 64G") when live resources are reported.
  let hardwareSpec: String?
  let metrics: [MachineTelemetryMetric]
  let agentQuotas: [MachineAgentQuotaItem]

  var isEmpty: Bool {
    metrics.isEmpty && agentQuotas.isEmpty && osLabel == nil && status == .unknown
  }

  /// Minimum vertical room required above the collapsed pickers before hiding gracefully.
  var minimumHeight: CGFloat {
    if !metrics.isEmpty && !agentQuotas.isEmpty { return 236 }
    if !agentQuotas.isEmpty { return 164 }
    if !metrics.isEmpty { return 132 }
    return 64
  }
}

// MARK: - Projection

#if !LODY_SHARE_EXTENSION
extension CreateMachineOverview {
  private static let tibInTenthsGiB = 10_240.0
  private static let fiveHoursSeconds = 18_000.0
  private static let sevenDaysSeconds = 604_800.0

  static func make(
    machineId: String,
    machineName: String,
    os: String?,
    presence: SettingsMachinePresence,
    agentUsage: AgentUsage?,
    activeAgentConfigId: String?
  ) -> CreateMachineOverview? {
    guard !machineId.isEmpty else { return nil }
    let status: MachineOverviewStatus
    switch presence.status(of: machineId) {
    case "online": status = .online
    case "offline": status = .offline
    default: status = .unknown
    }
    let osLabel = Self.osLabel(os)
    let symbol = CreateSessionContext.machineSymbol(os: os, name: machineName)
    let resources = presence.resources(of: machineId)
    let metrics = resources.map(Self.telemetryMetrics) ?? []
    let hardwareSpec = resources.map { "\($0.cc)c · \(formatTenthsGiB($0.mt))" }
    let agentQuotas = Self.agentQuotaItems(
      usage: agentUsage,
      activeAgentConfigId: activeAgentConfigId
    )
    let overview = CreateMachineOverview(
      machineId: machineId,
      symbol: symbol,
      osLabel: osLabel,
      status: status,
      hardwareSpec: hardwareSpec,
      metrics: metrics,
      agentQuotas: agentQuotas
    )
    return overview.isEmpty ? nil : overview
  }

  private static func osLabel(_ os: String?) -> String? {
    switch os {
    case "darwin": "macOS"
    case "win32": "Windows"
    case "linux": "Linux"
    default: nil
    }
  }

  static func telemetryMetrics(_ resources: RuntimeContract.MachineResources) -> [MachineTelemetryMetric] {
    let cores = max(1, resources.cc)
    let cpuPercent = max(0, resources.cp)
    let cpuRatio = clamp01(Double(cpuPercent) / Double(cores * 100))
    let cpuDisplayPercent = Int((cpuRatio * 100).rounded())
    let cpuTone = loadTone(cpuRatio)

    let memRatio = resources.mt > 0 ? clamp01(Double(max(0, resources.mu)) / Double(resources.mt)) : 0
    let memDisplayPercent = Int((memRatio * 100).rounded())
    let memTone = loadTone(memRatio)
    let memPair = formatTenthsGiBPair(resources.mu, resources.mt)

    var items: [MachineTelemetryMetric] = [
      MachineTelemetryMetric(
        kind: .cpu,
        fraction: cpuRatio,
        value: "\(cpuDisplayPercent)%",
        accessibilityLabel: "CPU \(cpuDisplayPercent)% (\(cores)c)",
        tone: cpuTone
      ),
      MachineTelemetryMetric(
        kind: .memory,
        fraction: memRatio,
        value: "\(memDisplayPercent)%",
        accessibilityLabel: "RAM \(memDisplayPercent)% (\(memPair))",
        tone: memTone
      ),
    ]

    if let df = resources.df, let dt = resources.dt, dt > 0 {
      let freeRatio = clamp01(Double(max(0, df)) / Double(dt))
      let usedRatio = clamp01(1 - freeRatio)
      let diskUsedPercent = Int((usedRatio * 100).rounded())
      let diskTone = diskTone(freeTenthsGiB: df, totalTenthsGiB: dt)
      let freeText = formatTenthsGiB(df)
      let pairText = formatTenthsGiBPair(df, dt)
      items.append(MachineTelemetryMetric(
        kind: .disk,
        fraction: usedRatio,
        value: "\(diskUsedPercent)%",
        accessibilityLabel: "Disk \(diskUsedPercent)% used, \(freeText) free (\(pairText))",
        tone: diskTone
      ))
    }
    return items
  }

  static func agentQuotaItems(
    usage: AgentUsage?,
    activeAgentConfigId: String?
  ) -> [MachineAgentQuotaItem] {
    guard let usage else { return [] }
    let eligibleConfigs = usage.configs.filter { $0.eligible && $0.rateLimitsAvailable == true }
    if !eligibleConfigs.isEmpty {
      let eligibleByProvider = Dictionary(grouping: eligibleConfigs, by: \.provider)
      var raw: [(config: AgentUsageConfig, windows: [MachineAgentQuotaWindow])] = []
      for config in eligibleConfigs {
        var matching = usage.quotas.filter { $0.provider == config.provider && $0.agentConfigId == config.id }
        if matching.isEmpty, (eligibleByProvider[config.provider]?.count ?? 0) == 1 {
          matching = usage.quotas.filter {
            $0.provider == config.provider && ($0.agentConfigId == nil || $0.agentConfigId?.isEmpty == true)
          }
        }
        let windows = flattenWindows(matching)
        guard !windows.isEmpty else { continue }
        raw.append((config, windows))
      }
      let providerCounts = Dictionary(grouping: raw, by: { $0.config.provider }).mapValues(\.count)
      return raw.map { entry in
        let selected = pickPrimaryWindows(provider: entry.config.provider, windows: entry.windows)
        let title = displayName(configName: entry.config.name, provider: entry.config.provider)
        let showDisambiguator = (providerCounts[entry.config.provider] ?? 0) > 1
        let disambiguator = showDisambiguator ? title : nil
        return MachineAgentQuotaItem(
          id: entry.config.id,
          provider: entry.config.provider,
          name: title,
          disambiguator: disambiguator,
          glyph: CreateSessionContext.agentGlyph("builtin", entry.config.provider),
          active: activeAgentConfigId == entry.config.id,
          primaryWindows: selected,
          extraWindowCount: max(0, entry.windows.count - selected.count),
          allWindows: entry.windows
        )
      }.sorted { lhs, rhs in
        let order = lhs.name.localizedStandardCompare(rhs.name)
        return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
      }
    }

    // Legacy fallback: unscoped quotas when a machine has not published agent configs yet.
    let grouped = Dictionary(grouping: usage.quotas.filter { !$0.provider.isEmpty }, by: \.provider)
    return grouped.keys.sorted().compactMap { provider in
      let windows = flattenWindows(grouped[provider] ?? [])
      guard !windows.isEmpty else { return nil }
      let selected = pickPrimaryWindows(provider: provider, windows: windows)
      let title = displayName(configName: "", provider: provider)
      return MachineAgentQuotaItem(
        id: "legacy:\(provider)",
        provider: provider,
        name: title,
        disambiguator: nil,
        glyph: CreateSessionContext.agentGlyph("builtin", provider),
        active: false,
        primaryWindows: selected,
        extraWindowCount: max(0, windows.count - selected.count),
        allWindows: windows
      )
    }
  }

  private static func flattenWindows(_ quotas: [AgentQuota]) -> [MachineAgentQuotaWindow] {
    var result: [MachineAgentQuotaWindow] = []
    let multiQuota = quotas.count > 1
    for quota in quotas {
      let quotaName = quota.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      for (index, window) in quota.windows.enumerated() where window.usedPercent.isFinite {
        let clampedUsed = min(100, max(0, window.usedPercent))
        let usedFraction = clamp01(clampedUsed / 100)
        let usedPercent = Int((usedFraction * 100).rounded())
        let short = shortWindowLabel(duration: window.duration, label: window.label)
        let full = fullWindowLabel(duration: window.duration, label: window.label, quotaName: multiQuota ? quotaName : "")
        let tone = quotaTone(usedPercent: usedPercent)
        result.append(MachineAgentQuotaWindow(
          id: "\(quota.id):\(index)",
          rawLabel: window.label?.trimmingCharacters(in: .whitespacesAndNewlines),
          shortLabel: short,
          fullLabel: full,
          usedPercent: usedPercent,
          usedFraction: usedFraction,
          duration: window.duration,
          resetsAt: window.resetsAt,
          tone: tone
        ))
      }
    }
    return result
  }

  /// Picks at most two windows for the dual concentric rings:
  /// - Antigravity prioritizes its Gemini Models windows first (5h outer, 7d inner).
  /// - Other providers pick the two highest-usage (most constrained) windows.
  /// Selected windows are ordered with the shorter duration on the outer ring.
  private static func pickPrimaryWindows(
    provider: String,
    windows: [MachineAgentQuotaWindow]
  ) -> [MachineAgentQuotaWindow] {
    let normalizedProvider = provider.lowercased()
    let isAntigravity = normalizedProvider == "antigravity" || normalizedProvider == "antigravity-acp"
    var pool = windows
    if isAntigravity {
      let gemini = windows.filter { ($0.rawLabel ?? "").lowercased().contains("gemini") }
      if !gemini.isEmpty { pool = gemini }
    }
    let picked: [MachineAgentQuotaWindow]
    if pool.count <= 2 {
      picked = pool
    } else {
      picked = Array(
        pool.sorted { lhs, rhs in
          if lhs.usedPercent != rhs.usedPercent {
            return lhs.usedPercent > rhs.usedPercent
          }
          let leftDur = lhs.duration ?? Double.greatestFiniteMagnitude
          let rightDur = rhs.duration ?? Double.greatestFiniteMagnitude
          return leftDur < rightDur
        }.prefix(2)
      )
    }
    return picked.sorted { lhs, rhs in
      let leftDur = lhs.duration ?? Double.greatestFiniteMagnitude
      let rightDur = rhs.duration ?? Double.greatestFiniteMagnitude
      if leftDur != rightDur { return leftDur < rightDur }
      return lhs.usedPercent > rhs.usedPercent
    }
  }

  private static func shortWindowLabel(duration: Double?, label: String?) -> String {
    if let seconds = duration, seconds.isFinite, seconds > 0 {
      if seconds.truncatingRemainder(dividingBy: 86_400) == 0 {
        return "\(Int(seconds / 86_400))d"
      }
      if seconds.truncatingRemainder(dividingBy: 3_600) == 0 {
        return "\(Int(seconds / 3_600))h"
      }
      return "\(max(1, Int((seconds / 60).rounded())))m"
    }
    let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return trimmed.isEmpty ? "—" : trimmed
  }

  private static func fullWindowLabel(duration: Double?, label: String?, quotaName: String) -> String {
    let durationLabel: String
    switch duration {
    case sevenDaysSeconds:
      durationLabel = ChatSessionUsage.text("weekly")
    case fiveHoursSeconds:
      durationLabel = ChatSessionUsage.text("fiveHours")
    case let seconds? where seconds.isFinite && seconds > 0:
      durationLabel = shortWindowLabel(duration: seconds, label: nil)
    default:
      durationLabel = ChatSessionUsage.text("title")
    }
    let windowName = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    var parts: [String] = []
    if !quotaName.isEmpty { parts.append(quotaName) }
    parts.append(durationLabel)
    if !windowName.isEmpty, windowName.caseInsensitiveCompare(quotaName) != .orderedSame {
      parts.append(windowName)
    }
    return parts.joined(separator: " · ")
  }

  private static func displayName(configName: String, provider: String) -> String {
    let trimmed = configName.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmed.isEmpty { return trimmed }
    return RemoteSettingsSections.agentName(provider)
  }

  private static func loadTone(_ ratio: Double) -> MachineOverviewTone {
    if ratio >= 0.95 { return .critical }
    if ratio >= 0.85 { return .warning }
    return .normal
  }

  private static func diskTone(freeTenthsGiB: Int, totalTenthsGiB: Int) -> MachineOverviewTone {
    guard totalTenthsGiB > 0 else { return .normal }
    let freeRatio = Double(max(0, freeTenthsGiB)) / Double(totalTenthsGiB)
    if freeRatio <= 0.05 || freeTenthsGiB < 50 { return .critical }
    if freeRatio <= 0.10 || freeTenthsGiB < 150 { return .warning }
    return .normal
  }

  private static func quotaTone(usedPercent: Int) -> MachineOverviewTone {
    if usedPercent >= 95 { return .critical }
    if usedPercent >= 80 { return .warning }
    return .normal
  }

  private static func clamp01(_ value: Double) -> Double {
    guard value.isFinite else { return 0 }
    return min(1, max(0, value))
  }

  private static func formatCompact(_ value: Double) -> String {
    guard value.isFinite, value >= 0 else { return "0" }
    if value >= 100 { return "\(Int(value.rounded()))" }
    let rounded = (value * 10).rounded() / 10
    if rounded.truncatingRemainder(dividingBy: 1) == 0 {
      return "\(Int(rounded))"
    }
    return String(format: "%.1f", rounded)
  }

  private static func formatTenthsGiB(_ tenthsGiB: Int) -> String {
    let safe = Double(max(0, tenthsGiB))
    if safe >= tibInTenthsGiB {
      return "\(formatCompact(safe / tibInTenthsGiB))T"
    }
    return "\(formatCompact(safe / 10))G"
  }

  private static func formatTenthsGiBPair(_ numeratorTenthsGiB: Int, _ totalTenthsGiB: Int) -> String {
    let safeNum = Double(max(0, numeratorTenthsGiB))
    let safeTotal = Double(max(1, totalTenthsGiB))
    let totalIsTiB = safeTotal >= tibInTenthsGiB
    let numIsTiB = safeNum >= tibInTenthsGiB
    if safeNum == 0 || totalIsTiB == numIsTiB {
      let divisor = totalIsTiB ? tibInTenthsGiB : 10
      let suffix = totalIsTiB ? "T" : "G"
      return "\(formatCompact(safeNum / divisor))/\(formatCompact(safeTotal / divisor))\(suffix)"
    }
    return "\(formatTenthsGiB(numeratorTenthsGiB))/\(formatTenthsGiB(totalTenthsGiB))"
  }
}
#endif

// MARK: - SwiftUI Views

struct CreateMachineOverviewView: View {
  let overview: CreateMachineOverview
  var onInspectQuota: (MachineAgentQuotaItem) -> Void = { _ in }

  var body: some View {
    VStack(spacing: LodySpacing.md) {
      deviceCluster
      if !overview.agentQuotas.isEmpty {
        quotaCluster
      }
    }
    .frame(maxWidth: .infinity)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("create-machine-overview")
  }

  @ViewBuilder
  private var deviceCluster: some View {
    if !overview.metrics.isEmpty {
      VStack(alignment: .leading, spacing: 5) {
        OverviewSectionLabel(
          title: String(localized: "create.overview.device", bundle: .lody),
          metric: String(localized: "create.overview.used", bundle: .lody)
        )
        HStack(spacing: LodySpacing.md) {
          VStack(spacing: 5) {
            ZStack(alignment: .bottomTrailing) {
              RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(LodyColor.bgBase)
                .frame(width: 42, height: 42)
                .overlay {
                  Image(systemName: overview.symbol)
                    .font(.system(size: 19, weight: .regular))
                    .foregroundStyle(LodyColor.iconPrimary)
                }
              MachineStatusDot(status: overview.status)
                .offset(x: 2, y: 2)
            }
            if let spec = overview.hardwareSpec ?? overview.osLabel {
              Text(spec)
                .font(.system(size: 10, weight: .medium).monospacedDigit())
                .foregroundStyle(LodyColor.textTertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            }
          }
          .frame(minWidth: 62)
          .accessibilityElement(children: .ignore)
          .accessibilityLabel(deviceAccessibilityLabel)

          Rectangle()
            .fill(LodyColor.borderSubtle.opacity(0.6))
            .frame(width: 0.5, height: 40)
            .accessibilityHidden(true)

          HStack(spacing: LodySpacing.sm) {
            ForEach(overview.metrics) { metric in
              HardwareArcGauge(metric: metric)
                .frame(maxWidth: .infinity)
            }
          }
        }
        .padding(.horizontal, LodySpacing.lg)
        .padding(.vertical, 13)
        .background(
          RoundedRectangle(cornerRadius: LodyRadius.xl, style: .continuous)
            .fill(LodyColor.fillTertiary)
        )
        .accessibilityIdentifier("create-machine-telemetry")
      }
    } else {
      HStack(spacing: LodySpacing.sm) {
        ZStack(alignment: .bottomTrailing) {
          Image(systemName: overview.symbol)
            .font(.system(size: 15, weight: .regular))
            .foregroundStyle(overview.status == .offline ? LodyColor.iconTertiary : LodyColor.iconPrimary)
          MachineStatusDot(status: overview.status, size: 7)
            .offset(x: 3, y: 2)
        }
        if let osLabel = overview.osLabel {
          Text(osLabel)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(LodyColor.textSecondary)
        }
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 8)
      .background(Capsule().fill(LodyColor.fillTertiary))
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(deviceAccessibilityLabel)
      .accessibilityIdentifier("create-machine-status-pill")
    }
  }

  private var quotaCluster: some View {
    VStack(alignment: .leading, spacing: 5) {
      OverviewSectionLabel(
        title: String(localized: "create.overview.quota", bundle: .lody),
        metric: String(localized: "create.overview.used", bundle: .lody)
      )
      if overview.agentQuotas.count == 1, let item = overview.agentQuotas.first {
        SingleAgentQuotaCard(item: item) { onInspectQuota(item) }
      } else if overview.agentQuotas.count <= 3 {
        HStack(alignment: .top, spacing: 10) {
          ForEach(overview.agentQuotas) { item in
            AgentQuotaRingTile(item: item) { onInspectQuota(item) }
              .frame(maxWidth: .infinity, maxHeight: .infinity)
          }
        }
        .fixedSize(horizontal: false, vertical: true)
      } else {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(alignment: .top, spacing: 10) {
            ForEach(overview.agentQuotas) { item in
              AgentQuotaRingTile(item: item) { onInspectQuota(item) }
                .frame(width: 108)
                .frame(maxHeight: .infinity)
            }
          }
          .fixedSize(horizontal: false, vertical: true)
        }
      }
    }
  }

  private var deviceAccessibilityLabel: String {
    let statusKey: String
    switch overview.status {
    case .online: statusKey = "devices.online"
    case .offline: statusKey = "devices.offline"
    case .unknown: statusKey = "devices.unknown"
    }
    let statusText = String(localized: String.LocalizationValue(statusKey), bundle: .lody)
    return [overview.osLabel, overview.hardwareSpec, statusText]
      .compactMap { $0 }
      .joined(separator: ", ")
  }
}

private struct OverviewSectionLabel: View {
  let title: String
  let metric: String

  var body: some View {
    HStack(spacing: 4) {
      Text(title)
      Spacer(minLength: 0)
      Text(metric)
    }
    .font(.system(size: 11, weight: .regular))
    .foregroundStyle(LodyColor.textTertiary)
    .padding(.horizontal, 4)
    .accessibilityHidden(true)
  }
}

private struct MachineStatusDot: View {
  let status: MachineOverviewStatus
  var size: CGFloat = 9

  var body: some View {
    Group {
      switch status {
      case .online:
        Circle()
          .fill(LodyColor.successDefault)
      case .offline:
        Circle()
          .fill(LodyColor.iconTertiary)
      case .unknown:
        Circle()
          .fill(LodyColor.bgBase)
          .overlay(Circle().strokeBorder(LodyColor.iconTertiary, lineWidth: 1.5))
      }
    }
    .frame(width: size, height: size)
    .overlay(Circle().stroke(LodyColor.bgBase, lineWidth: 1.5))
    .accessibilityHidden(true)
  }
}

/// 240-degree open-bottom dial for hardware pressure (CPU / Memory / Disk).
private struct HardwareArcGauge: View {
  let metric: MachineTelemetryMetric
  private let arcFraction: CGFloat = 240.0 / 360.0

  private var tint: Color {
    switch metric.tone {
    case .normal: LodyColor.textPrimary
    case .warning: LodyColor.warningDefault
    case .critical: LodyColor.dangerDefault
    }
  }

  private var iconTint: Color {
    switch metric.tone {
    case .normal: LodyColor.iconSecondary
    case .warning: LodyColor.warningDefault
    case .critical: LodyColor.dangerDefault
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      ZStack {
        Circle()
          .trim(from: 0, to: arcFraction)
          .stroke(LodyColor.fillSecondary, style: StrokeStyle(lineWidth: 3, lineCap: .round))
          .rotationEffect(.degrees(150))
        if metric.fraction > 0 {
          Circle()
            .trim(from: 0, to: arcFraction * CGFloat(max(0.02, metric.fraction)))
            .stroke(tint, style: StrokeStyle(lineWidth: 3, lineCap: .round))
            .rotationEffect(.degrees(150))
            .animation(.smooth(duration: 0.35), value: metric.fraction)
        }
        Image(systemName: metric.kind.symbol)
          .font(.system(size: 12, weight: .medium))
          .foregroundStyle(iconTint)
      }
      .frame(width: 36, height: 36)

      Text(metric.value)
        .font(.system(size: 11.5, weight: .medium).monospacedDigit())
        .foregroundStyle(tint)
        .lineLimit(1)
        .minimumScaleFactor(0.85)
        .offset(y: -2)
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(metric.accessibilityLabel)
  }
}

/// Dual concentric 360-degree capacity ring around the agent's brand mark.
private struct AgentQuotaRings: View {
  let glyph: CreateGlyph
  let windows: [MachineAgentQuotaWindow]
  var outerDiameter: CGFloat = 48

  private var outerWindow: MachineAgentQuotaWindow? { windows.first }
  private var innerWindow: MachineAgentQuotaWindow? { windows.count > 1 ? windows[1] : nil }

  private func strokeColor(_ window: MachineAgentQuotaWindow, isInner: Bool) -> Color {
    switch window.tone {
    case .critical: return LodyColor.dangerDefault
    case .warning: return LodyColor.warningDefault
    case .normal: return isInner ? LodyColor.textSecondary.opacity(0.75) : LodyColor.textPrimary
    }
  }

  var body: some View {
    let hasInner = innerWindow != nil
    let outerWidth: CGFloat = hasInner ? 3.2 : 3.6
    let innerWidth: CGFloat = 2.6
    let innerDiameter = outerDiameter - (outerWidth * 2) - 4.5
    let markSize: CGFloat = hasInner ? 16 : 19

    ZStack {
      if let outer = outerWindow {
        Circle()
          .stroke(LodyColor.fillSecondary, lineWidth: outerWidth)
          .frame(width: outerDiameter, height: outerDiameter)
        if outer.usedFraction > 0 {
          Circle()
            .trim(from: 0, to: CGFloat(max(0.02, outer.usedFraction)))
            .stroke(
              strokeColor(outer, isInner: false),
              style: StrokeStyle(lineWidth: outerWidth, lineCap: .round)
            )
            .rotationEffect(.degrees(-90))
            .frame(width: outerDiameter, height: outerDiameter)
            .animation(.smooth(duration: 0.35), value: outer.usedFraction)
        }
      }

      if let inner = innerWindow {
        Circle()
          .stroke(LodyColor.fillSecondary.opacity(0.85), lineWidth: innerWidth)
          .frame(width: innerDiameter, height: innerDiameter)
        if inner.usedFraction > 0 {
          Circle()
            .trim(from: 0, to: CGFloat(max(0.02, inner.usedFraction)))
            .stroke(
              strokeColor(inner, isInner: true),
              style: StrokeStyle(lineWidth: innerWidth, lineCap: .round)
            )
            .rotationEffect(.degrees(-90))
            .frame(width: innerDiameter, height: innerDiameter)
            .animation(.smooth(duration: 0.35), value: inner.usedFraction)
        }
      }

      GlyphView(glyph: glyph, size: markSize)
    }
    .frame(width: outerDiameter + 4, height: outerDiameter + 4)
  }
}

/// Compact tile used when 2 or more agents on the selected computer report rate limits.
private struct AgentQuotaRingTile: View {
  let item: MachineAgentQuotaItem
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      ZStack(alignment: .topTrailing) {
        VStack(spacing: 8) {
          AgentQuotaRings(glyph: item.glyph, windows: item.primaryWindows, outerDiameter: 46)

          if let disambiguator = item.disambiguator {
            Text(disambiguator)
              .font(.system(size: 10, weight: .medium))
              .foregroundStyle(LodyColor.textTertiary)
              .lineLimit(1)
              .truncationMode(.tail)
          }

          VStack(spacing: 3) {
            ForEach(Array(item.primaryWindows.enumerated()), id: \.element.id) { index, window in
              QuotaWindowMicroRow(window: window, isSecondary: index > 0)
            }
          }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(.vertical, 12)
        .padding(.horizontal, 8)

        if item.extraWindowCount > 0 {
          Text("+\(item.extraWindowCount)")
            .font(.system(size: 9.5, weight: .medium).monospacedDigit())
            .foregroundStyle(LodyColor.textTertiary)
            .padding(.top, 7)
            .padding(.trailing, 8)
        }
      }
      .background(
        RoundedRectangle(cornerRadius: 16, style: .continuous)
          .fill(LodyColor.fillTertiary)
      )
      .overlay {
        if item.active {
          RoundedRectangle(cornerRadius: 16, style: .continuous)
            .strokeBorder(LodyColor.borderStrong, lineWidth: 1)
        }
      }
      .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
    .buttonStyle(.plain)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(item.accessibilityLabel)
    .accessibilityIdentifier("create-quota-tile-\(item.provider)")
  }
}

/// Wide single-row card used when exactly 1 agent on the computer reports rate limits.
private struct SingleAgentQuotaCard: View {
  let item: MachineAgentQuotaItem
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      HStack(spacing: LodySpacing.md) {
        AgentQuotaRings(glyph: item.glyph, windows: item.primaryWindows, outerDiameter: 46)

        VStack(alignment: .leading, spacing: 8) {
          ForEach(Array(item.primaryWindows.enumerated()), id: \.element.id) { index, window in
            SingleQuotaBarRow(window: window, isSecondary: index > 0)
          }
        }
        .frame(maxWidth: .infinity)

        if item.extraWindowCount > 0 {
          Text("+\(item.extraWindowCount)")
            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
            .foregroundStyle(LodyColor.textTertiary)
        }
      }
      .padding(.horizontal, LodySpacing.lg)
      .padding(.vertical, 13)
      .background(
        RoundedRectangle(cornerRadius: LodyRadius.xl, style: .continuous)
          .fill(LodyColor.fillTertiary)
      )
      .overlay {
        if item.active {
          RoundedRectangle(cornerRadius: LodyRadius.xl, style: .continuous)
            .strokeBorder(LodyColor.borderStrong, lineWidth: 1)
        }
      }
      .contentShape(RoundedRectangle(cornerRadius: LodyRadius.xl, style: .continuous))
    }
    .buttonStyle(.plain)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(item.accessibilityLabel)
    .accessibilityIdentifier("create-quota-tile-\(item.provider)")
  }
}

private struct QuotaWindowMicroRow: View {
  let window: MachineAgentQuotaWindow
  let isSecondary: Bool

  private var dotColor: Color {
    switch window.tone {
    case .critical: LodyColor.dangerDefault
    case .warning: LodyColor.warningDefault
    case .normal: isSecondary ? LodyColor.textSecondary.opacity(0.65) : LodyColor.textPrimary
    }
  }

  private var valueColor: Color {
    switch window.tone {
    case .critical: LodyColor.dangerDefault
    case .warning: LodyColor.warningDefault
    case .normal: isSecondary ? LodyColor.textSecondary : LodyColor.textPrimary
    }
  }

  var body: some View {
    HStack(spacing: 4) {
      Circle()
        .fill(dotColor)
        .frame(width: 4, height: 4)
      Text(window.shortLabel)
        .font(.system(size: 10.5, weight: .regular).monospacedDigit())
        .foregroundStyle(LodyColor.textTertiary)
        .lineLimit(1)
      Text("\(window.usedPercent)%")
        .font(.system(size: 11, weight: isSecondary ? .regular : .medium).monospacedDigit())
        .foregroundStyle(valueColor)
        .lineLimit(1)
    }
  }
}

private struct SingleQuotaBarRow: View {
  let window: MachineAgentQuotaWindow
  let isSecondary: Bool

  private var fillColor: Color {
    switch window.tone {
    case .critical: LodyColor.dangerDefault
    case .warning: LodyColor.warningDefault
    case .normal: isSecondary ? LodyColor.textSecondary.opacity(0.75) : LodyColor.textPrimary
    }
  }

  var body: some View {
    HStack(spacing: LodySpacing.sm) {
      Text(window.shortLabel)
        .font(.system(size: 11.5, weight: .medium).monospacedDigit())
        .foregroundStyle(LodyColor.textTertiary)
        .frame(minWidth: 24, alignment: .leading)
        .lineLimit(1)
      GeometryReader { proxy in
        ZStack(alignment: .leading) {
          Capsule().fill(LodyColor.fillSecondary)
          if window.usedFraction > 0 {
            Capsule()
              .fill(fillColor)
              .frame(width: max(4, proxy.size.width * CGFloat(window.usedFraction)))
              .animation(.smooth(duration: 0.35), value: window.usedFraction)
          }
        }
      }
      .frame(height: 5)
      Text("\(window.usedPercent)%")
        .font(.system(size: 12, weight: isSecondary ? .regular : .medium).monospacedDigit())
        .foregroundStyle(fillColor)
        .frame(minWidth: 34, alignment: .trailing)
    }
  }
}

private extension MachineAgentQuotaItem {
  var accessibilityLabel: String {
    let usedWord = String(localized: "create.overview.used", bundle: .lody)
    let windows = primaryWindows.map { "\($0.shortLabel) \($0.usedPercent)%" }.joined(separator: ", ")
    return "\(name), \(usedWord) \(windows)"
  }
}

// MARK: - Quota Detail Sheet

#if !LODY_SHARE_EXTENSION
struct CreateQuotaDetailSheet: View {
  let item: MachineAgentQuotaItem
  @State private var absoluteReset = false
  var onHeightChange: (CGFloat) -> Void = { _ in }

  private func barColor(_ tone: MachineOverviewTone) -> Color {
    switch tone {
    case .critical: LodyColor.dangerDefault
    case .warning: LodyColor.warningDefault
    case .normal: LodyColor.textPrimary
    }
  }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: LodySpacing.lg) {
        HStack(spacing: LodySpacing.sm) {
          GlyphView(glyph: item.glyph, size: LodyIconSize.md)
          Text(item.name)
            .lodyTextStyle(.headline)
            .foregroundStyle(LodyColor.textPrimary)
          Spacer(minLength: 0)
          Text(String(localized: "create.overview.used", bundle: .lody))
            .lodyTextStyle(.caption)
            .foregroundStyle(LodyColor.textTertiary)
        }
        .padding(.top, LodySpacing.xl)

        VStack(spacing: LodySpacing.md) {
          ForEach(item.allWindows) { window in
            VStack(alignment: .leading, spacing: 6) {
              HStack(alignment: .firstTextBaseline) {
                Text(window.fullLabel)
                  .lodyTextStyle(.subhead)
                  .foregroundStyle(LodyColor.textPrimary)
                Spacer(minLength: LodySpacing.sm)
                Text("\(window.usedPercent)%")
                  .font(.system(size: 14, weight: .medium).monospacedDigit())
                  .foregroundStyle(barColor(window.tone))
              }
              GeometryReader { proxy in
                ZStack(alignment: .leading) {
                  Capsule().fill(LodyColor.fillSecondary)
                  if window.usedFraction > 0 {
                    Capsule()
                      .fill(barColor(window.tone))
                      .frame(width: max(4, proxy.size.width * CGFloat(window.usedFraction)))
                  }
                }
              }
              .frame(height: 5)

              if let resetsAt = window.resetsAt, resetsAt.isFinite, resetsAt > 0 {
                Button {
                  absoluteReset.toggle()
                } label: {
                  let reset = ChatUsageReset(absolute: absoluteReset)
                  HStack(spacing: 4) {
                    Text(reset.text(epoch: resetsAt, now: Date()))
                      .lodyTextStyle(.caption)
                      .foregroundStyle(LodyColor.textTertiary)
                    Image(systemName: "arrow.left.arrow.right")
                      .font(.system(size: 10))
                      .foregroundStyle(LodyColor.iconTertiary)
                  }
                }
                .buttonStyle(.plain)
              }
            }
          }
        }
      }
      .padding(.horizontal, LodyLayout.screenPaddingX)
      .padding(.bottom, LodySpacing.xl)
      .frame(maxWidth: .infinity, alignment: .leading)
      .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onHeightChange($0) }
    }
    .background(LodyColor.bgBase.ignoresSafeArea())
    .accessibilityIdentifier("create-quota-detail-sheet")
  }
}

@MainActor
final class CreateQuotaDetailSheetController: UIHostingController<CreateQuotaDetailSheet> {
  private static let minHeight: CGFloat = 180
  private var contentHeight: CGFloat = 240

  init(item: MachineAgentQuotaItem) {
    super.init(rootView: CreateQuotaDetailSheet(item: item))
    modalPresentationStyle = .pageSheet
    rootView = CreateQuotaDetailSheet(item: item) { [weak self] height in
      guard let self, height > 0 else { return }
      let clamped = max(height, Self.minHeight)
      guard abs(self.contentHeight - clamped) > 1 else { return }
      self.contentHeight = clamped
      guard self.presentingViewController != nil else { return }
      self.sheetPresentationController?.animateChanges {
        self.sheetPresentationController?.invalidateDetents()
      }
    }
    if let presentation = sheetPresentationController {
      presentation.detents = [.custom(identifier: .init("createQuotaDetail")) { [weak self] context in
        min(max(self?.contentHeight ?? Self.minHeight, Self.minHeight), context.maximumDetentValue)
      }]
      presentation.prefersGrabberVisible = true
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = LodyUIColor.bgBase
  }
}
#endif
