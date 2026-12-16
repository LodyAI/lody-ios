import Foundation
import LodyCore

typealias GitHostMachine = RuntimeContract.GitHostMachine
typealias GitHostSummary = RuntimeContract.GitHostSummary
typealias GitHostCandidate = RuntimeContract.GitHostCandidate
typealias GitHostAuthMode = RuntimeContract.GitHostAuthMode

/// The runtime's `gitHosts` call: GitLab instances live on each of the user's computers and are
/// read and changed through that computer's sealed `machine/git-host-control` request.
@MainActor
struct GitLabSettingsService {
  var scope: @MainActor () -> (userId: String, workspaceId: String)?
  var call: @MainActor (_ workspaceId: String, RuntimeContract.GitHostsParams) async throws -> RuntimeContract.GitHostsResult

  static func live() -> GitLabSettingsService {
    GitLabSettingsService(
      scope: {
        let current = SettingsWorkspace.current
        guard !current.userId.isEmpty, !current.workspaceId.isEmpty else { return nil }
        return (current.userId, current.workspaceId)
      },
      call: { workspaceId, params in
        guard let runtime = DataRuntime.current, runtime.workspace == workspaceId else {
          throw CocoaError(.featureUnsupported)
        }
        return try await runtime.perform(RuntimeContract.Calls.GitHosts.self, params, timeout: 90)
      }
    )
  }
}

/// Rows for Settings › Git integrations › GitLab. Layout carries the information: a computer's
/// glyph and presence dot, an instance's account and state, the computer's own words on failure.
enum GitLabSettingsSections {
  static func text(_ key: String) -> String {
    String(localized: String.LocalizationValue("settings.gitlab." + key), bundle: .lody)
  }

  /// A runtime refusal in words; the computer's own message arrives separately as `error`.
  static func failure(_ error: Error) -> String {
    let raw = String(describing: error)
    if raw.contains("machine_unavailable") { return text("error.offline") }
    if raw.contains("machine_outdated") { return text("error.outdated") }
    if raw.contains("e2ee_feature_unavailable") { return text("error.encrypted") }
    return text("error.generic")
  }

  static func machineSymbol(_ os: String) -> String {
    switch os.lowercased() {
    case "darwin": return "laptopcomputer"
    case "win32", "windows": return "desktopcomputer"
    default: return "server.rack"
    }
  }

  static func machines(_ machines: [GitHostMachine]) -> [LodyListSection] {
    var section = LodyListSection()
    section.id = "machines"
    section.rows = machines.map { machine in
      var row = LodyListRow()
      row.id = "machine:\(machine.id)"
      row.title = machine.name
      row.image = machineSymbol(machine.os)
      row.status = machine.online ? "online" : "offline"
      let ready = machine.online && !machine.outdated
      if machine.outdated {
        row.subtitle = text("outdated")
      } else if !machine.online {
        row.subtitle = String(localized: "devices.offline", bundle: .lody)
      }
      row.action = ready
      row.navigates = ready
      row.disclosure = ready
      return row
    }
    return [section]
  }

  /// `git.example.com` for `https://git.example.com/`; the display name wins when set.
  static func name(_ displayName: String?, baseUrl: String) -> String {
    if let displayName, !displayName.isEmpty { return displayName }
    return URLComponents(string: baseUrl)?.host ?? baseUrl
  }

  static func status(_ value: String) -> String {
    switch value {
    case "connected": return text("status.connected")
    case "unauthenticated": return text("status.unauthenticated")
    case "unreachable": return text("status.unreachable")
    default: return text("status.unchecked")
    }
  }

  static func authMode(_ mode: GitHostAuthMode) -> String {
    switch mode {
    case .auto: return text("auth.auto")
    case .pat: return text("auth.pat")
    case .env: return text("auth.env")
    case .cli: return text("auth.cli")
    }
  }

  /// Configured instances (connected first), what the computer found but nobody added yet,
  /// then Add. `adding` holds the candidates being added, drawn with a spinner.
  static func machine(
    hosts: [GitHostSummary]?, discovered: [GitHostCandidate], adding: Set<String>, enabled: Bool
  ) -> [LodyListSection] {
    var sections: [LodyListSection] = []
    if let hosts, !hosts.isEmpty {
      var section = LodyListSection()
      section.id = "hosts"
      section.header = text("instances")
      section.rows = hosts.sorted { lhs, rhs in
        let left = lhs.status == "connected", right = rhs.status == "connected"
        if left != right { return left }
        return name(lhs.displayName, baseUrl: lhs.baseUrl)
          .localizedCaseInsensitiveCompare(name(rhs.displayName, baseUrl: rhs.baseUrl)) == .orderedAscending
      }.map { host in
        var row = LodyListRow()
        row.id = "host:\(host.id)"
        row.title = name(host.displayName, baseUrl: host.baseUrl)
        row.imageAsset = "lody.icon.gitlab"
        row.subtitle = [host.account.map { "@\($0)" } ?? "", status(host.status)]
          .filter { !$0.isEmpty }.joined(separator: " · ")
        row.action = true
        row.navigates = true
        row.disclosure = true
        return row
      }
      sections.append(section)
    }
    let candidates = discovered.filter { !$0.alreadyConfigured }
    if !candidates.isEmpty {
      var section = LodyListSection()
      section.id = "discovered"
      section.header = text("discovered")
      section.rows = candidates.map { candidate in
        var row = LodyListRow()
        row.id = "candidate:\(candidate.id)"
        row.title = name(candidate.displayName, baseUrl: candidate.baseUrl)
        row.imageAsset = "lody.icon.gitlab"
        row.imageTint = "secondary"
        var detail: [String] = []
        if let account = candidate.account, !account.isEmpty { detail.append("@\(account)") }
        if let project = candidate.projectNames.first {
          detail.append(candidate.projectNames.count > 1
            ? String(format: text("projectsMore"), project, candidate.projectNames.count - 1)
            : project)
        }
        row.subtitle = detail.joined(separator: " · ")
        var add = LodyListAction()
        add.id = "add"
        add.title = text("add")
        add.symbol = "plus.circle"
        row.trailingAction = add
        if adding.contains(candidate.id) {
          row.trailingActionState = .running
        } else {
          row.trailingActionState = enabled ? .ready : .disabled
        }
        return row
      }
      sections.append(section)
    }
    var add = LodyListRow()
    add.id = "add-host"
    add.title = text("addInstance")
    add.image = "plus"
    add.action = enabled
    var section = LodyListSection()
    section.id = "add"
    section.rows = [add]
    if hosts?.isEmpty == true, candidates.isEmpty { section.footer = text("emptyHint") }
    sections.append(section)
    return sections
  }

  static func host(_ host: GitHostSummary, testing: Bool, enabled: Bool) -> [LodyListSection] {
    var hero = LodyListRow()
    hero.id = "hero"
    hero.title = name(host.displayName, baseUrl: host.baseUrl)
    hero.subtitle = host.baseUrl
    hero.imageAsset = "lody.icon.gitlab"
    var heroSection = LodyListSection()
    heroSection.id = "hero"
    heroSection.rows = [hero]

    func info(_ id: String, _ title: String, _ value: String) -> LodyListRow {
      var row = LodyListRow()
      row.id = id
      row.title = title
      row.value = value
      return row
    }
    var details = LodyListSection()
    details.id = "details"
    details.rows = [info("status", text("statusTitle"), status(host.status))]
    if let account = host.account, !account.isEmpty { details.rows.append(info("account", text("account"), "@\(account)")) }
    var auth = authMode(host.authMode)
    if host.authMode == .env, let envVar = host.envVar, !envVar.isEmpty { auth += " · \(envVar)" }
    details.rows.append(info("auth", text("authTitle"), auth))
    if let version = host.serverVersion, !version.isEmpty { details.rows.append(info("version", text("version"), version)) }
    if let checked = host.checkedAtMs {
      let formatter = RelativeDateTimeFormatter()
      formatter.unitsStyle = .full
      let date = Date(timeIntervalSince1970: Double(checked) / 1000)
      details.rows.append(info("checked", text("checked"), formatter.localizedString(for: date, relativeTo: Date())))
    }
    if let error = host.lastError, !error.isEmpty, host.status != "connected" { details.footer = error }

    var test = LodyListRow()
    test.id = "test"
    test.title = text(testing ? "testing" : "test")
    test.image = "bolt.horizontal"
    test.action = enabled && !testing
    var edit = LodyListRow()
    edit.id = "edit"
    edit.title = text("edit")
    edit.image = "pencil"
    edit.action = enabled
    edit.navigates = true
    edit.disclosure = true
    var actions = LodyListSection()
    actions.id = "actions"
    actions.rows = [test, edit]
    var sections = [heroSection, details, actions]
    // Only instances someone added can be removed; the rest come from the computer itself.
    if host.source == "manual" {
      var remove = LodyListRow()
      remove.id = "remove"
      remove.title = text("remove")
      remove.image = "trash"
      remove.destructive = true
      remove.action = enabled
      var danger = LodyListSection()
      danger.id = "danger"
      danger.rows = [remove]
      sections.append(danger)
    }
    return sections
  }
}
