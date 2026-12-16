import LodyCore
import UIKit

/// Shared plumbing of the GitLab pages: one list, pull to refresh, a retryable failure.
@MainActor
class GitLabListController: UIViewController {
  let list = LodyGroupedList(frame: .zero)
  let service: GitLabSettingsService
  let userId: String
  let workspaceId: String
  var busy = false
  var failure: String?
  var pulled = false
  var version = 0

  init(service: GitLabSettingsService, userId: String, workspaceId: String) {
    self.service = service
    self.userId = userId
    self.workspaceId = workspaceId
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    list.frame = view.bounds
    list.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    list.forwarded = { [weak self] name, body in self?.handle(name, body) }
    list.setRefreshEnabled(true)
    view.addSubview(list)
  }

  private func handle(_ name: String, _ body: [String: Any]) {
    switch name {
    case "refresh":
      pulled = true
      reload()
    case "noticeAction", "unavailableAction":
      reload()
    default:
      event(name, body)
    }
  }

  func reload() {}
  func event(_ name: String, _ body: [String: Any]) {}

  /// Paints the shared states; `hasData` keeps the last list under a failure notice.
  func renderState(hasData: Bool) {
    list.setRefreshing(pulled && busy)
    list.setLoading(busy && !hasData && !pulled)
    if let failure, !busy {
      if hasData {
        list.setUnavailable(nil)
        list.setNotice(LodyListNotice(
          symbol: "exclamationmark.triangle", text: failure, tint: "orange",
          actionSymbol: "arrow.clockwise", actionLabel: String(localized: "settings.state.tryAgain", bundle: .lody)
        ))
      } else {
        list.setNotice(nil)
        list.setSections([], animated: false)
        list.setUnavailable(LodyListUnavailable(
          symbol: "exclamationmark.triangle", title: failure, message: "",
          actionTitle: String(localized: "settings.state.tryAgain", bundle: .lody)
        ))
      }
    } else {
      list.setNotice(nil)
      list.setUnavailable(nil)
    }
  }

  func alert(_ message: String) {
    let alert = UIAlertController(title: GitLabSettingsSections.text("failedTitle"), message: message, preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: String(localized: "common.ok", bundle: .lody), style: .default))
    present(alert, animated: true)
  }
}

/// Level 2: the user's own computers. GitLab instances and their tokens live on each computer.
@MainActor
final class GitLabMachinesController: GitLabListController {
  private var machines: [GitHostMachine]?

  convenience init?(service: GitLabSettingsService = .live()) {
    guard let scope = service.scope() else { return nil }
    self.init(service: service, userId: scope.userId, workspaceId: scope.workspaceId)
    title = "GitLab"
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    reload()
  }

  override func reload() {
    version += 1
    let id = version
    busy = true
    render()
    Task { [weak self, service, workspaceId, userId] in
      var next: [GitHostMachine]?
      var failure: String?
      do {
        let result = try await service.call(workspaceId, .machines(.init(workspaceId: workspaceId, userId: userId)))
        next = result.machines ?? []
      } catch {
        failure = GitLabSettingsSections.failure(error)
      }
      guard let self, self.version == id else { return }
      if let next { self.machines = next }
      self.failure = failure
      self.busy = false
      self.pulled = false
      self.render()
    }
  }

  private func render() {
    renderState(hasData: machines != nil)
    guard failure == nil || machines != nil, let machines else { return }
    if machines.isEmpty {
      list.setSections([], animated: false)
      list.setUnavailable(LodyListUnavailable(
        symbol: "desktopcomputer", title: GitLabSettingsSections.text("noMachines"),
        message: GitLabSettingsSections.text("noMachinesHint")
      ))
      return
    }
    list.setSections(GitLabSettingsSections.machines(machines), animated: false)
  }

  override func event(_ name: String, _ body: [String: Any]) {
    guard name == "rowPress", let id = body["id"] as? String, id.hasPrefix("machine:"),
          let machine = machines?.first(where: { "machine:\($0.id)" == id }),
          machine.online, !machine.outdated else { return }
    let page = GitLabMachineController(machine: machine, service: service, userId: userId, workspaceId: workspaceId)
    LodyShell.shared.pushNative(page, title: machine.name, from: self)
  }
}

/// Level 3: one computer's GitLab instances, what it found on its own, and Add.
@MainActor
final class GitLabMachineController: GitLabListController {
  let machine: GitHostMachine
  private var hosts: [GitHostSummary]?
  private var discovered: [GitHostCandidate] = []
  private var adding: Set<String> = []

  init(machine: GitHostMachine, service: GitLabSettingsService, userId: String, workspaceId: String) {
    self.machine = machine
    super.init(service: service, userId: userId, workspaceId: workspaceId)
    title = machine.name
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    reload()
  }

  override func reload() {
    version += 1
    let id = version
    busy = true
    render()
    Task { [weak self, service, workspaceId, userId, machine] in
      var result: RuntimeContract.GitHostsResult?
      var failure: String?
      do {
        result = try await service.call(
          workspaceId, .list(.init(workspaceId: workspaceId, userId: userId, machineId: machine.id))
        )
        if let error = result?.error { failure = error }
      } catch {
        failure = GitLabSettingsSections.failure(error)
      }
      guard let self, self.version == id else { return }
      if let hosts = result?.hosts {
        self.hosts = hosts
        self.discovered = result?.discovered ?? []
      }
      self.failure = failure
      self.busy = false
      self.pulled = false
      self.render()
    }
  }

  /// A change made on a deeper page (or by Add) hands back the computer's new list.
  func apply(_ hosts: [GitHostSummary]) {
    self.hosts = hosts
    let configured = Set(hosts.map(\.id))
    discovered = discovered.map { candidate in
      var next = candidate
      if configured.contains(candidate.id) { next.alreadyConfigured = true }
      return next
    }
    render()
  }

  private func render() {
    guard isViewLoaded else { return }
    renderState(hasData: hosts != nil)
    // Until the computer answers once there is nothing to list; a failure shows its own state.
    guard let hosts else { return }
    list.setSections(
      GitLabSettingsSections.machine(hosts: hosts, discovered: discovered, adding: adding, enabled: true),
      animated: false
    )
  }

  override func event(_ name: String, _ body: [String: Any]) {
    let id = body["id"] as? String ?? ""
    if name == "rowAction", id.hasPrefix("candidate:"), body["actionId"] as? String == "add" {
      add(String(id.dropFirst("candidate:".count)))
      return
    }
    guard name == "rowPress" else { return }
    if id == "add-host" {
      openEditor(nil)
    } else if id.hasPrefix("host:"), let host = hosts?.first(where: { "host:\($0.id)" == id }) {
      let page = GitLabHostController(host: host, machine: machine, service: service, userId: userId, workspaceId: workspaceId)
      page.changed = { [weak self] hosts in self?.apply(hosts) }
      LodyShell.shared.pushNative(page, title: "", from: self)
    }
  }

  func openEditor(_ host: GitHostSummary?) {
    let editor = GitLabHostEditorController(host: host, machine: machine, service: service, userId: userId, workspaceId: workspaceId)
    editor.saved = { [weak self] hosts, _ in self?.apply(hosts) }
    LodyShell.shared.presentNative(
      editor, title: GitLabSettingsSections.text(host == nil ? "addInstance" : "edit")
    )
  }

  /// One tap: the computer saves the instance with automatic sign-in (token, environment, glab).
  private func add(_ candidateId: String) {
    guard !adding.contains(candidateId), let candidate = discovered.first(where: { $0.id == candidateId }) else { return }
    adding.insert(candidateId)
    render()
    let input = RuntimeContract.GitHostInput(
      baseUrl: candidate.baseUrl,
      displayName: candidate.displayName,
      sshHosts: candidate.sshHosts.isEmpty ? nil : candidate.sshHosts,
      authMode: .auto
    )
    Task { [weak self, service, workspaceId, userId, machine] in
      var message: String?
      var hosts: [GitHostSummary]?
      do {
        let result = try await service.call(
          workspaceId, .upsert(.init(workspaceId: workspaceId, userId: userId, machineId: machine.id, input: input))
        )
        message = result.error
        hosts = result.hosts
      } catch {
        message = GitLabSettingsSections.failure(error)
      }
      guard let self else { return }
      self.adding.remove(candidateId)
      if let hosts, message == nil { self.apply(hosts) } else { self.render() }
      if let message { self.alert(message) }
    }
  }
}

/// Level 4: one instance — its state, a connection test, Edit and Remove.
@MainActor
final class GitLabHostController: GitLabListController {
  private var host: GitHostSummary
  private let machine: GitHostMachine
  private var testing = false
  private var removing = false
  var changed: (@MainActor ([GitHostSummary]) -> Void)?

  init(host: GitHostSummary, machine: GitHostMachine, service: GitLabSettingsService, userId: String, workspaceId: String) {
    self.host = host
    self.machine = machine
    super.init(service: service, userId: userId, workspaceId: workspaceId)
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    list.setRefreshEnabled(false)
    render()
  }

  private func render() {
    guard isViewLoaded else { return }
    list.setSections(GitLabSettingsSections.host(host, testing: testing, enabled: !removing), animated: false)
  }

  private func accept(_ hosts: [GitHostSummary]?) {
    guard let hosts else { return }
    if let next = hosts.first(where: { $0.id == host.id }) { host = next }
    changed?(hosts)
    render()
  }

  override func event(_ name: String, _ body: [String: Any]) {
    guard name == "rowPress", let id = body["id"] as? String else { return }
    switch id {
    case "test": test()
    case "edit": edit()
    case "remove": confirmRemove()
    default: break
    }
  }

  private func edit() {
    let editor = GitLabHostEditorController(host: host, machine: machine, service: service, userId: userId, workspaceId: workspaceId)
    editor.saved = { [weak self] hosts, saved in
      guard let self else { return }
      if let saved { self.host = saved }
      self.accept(hosts)
    }
    LodyShell.shared.presentNative(editor, title: GitLabSettingsSections.text("edit"))
  }

  private func test() {
    guard !testing, !removing else { return }
    testing = true
    render()
    Task { [weak self, service, workspaceId, userId, machine, host] in
      var result: RuntimeContract.GitHostsResult?
      var message: String?
      do {
        result = try await service.call(
          workspaceId, .test(.init(workspaceId: workspaceId, userId: userId, machineId: machine.id, instanceId: host.id))
        )
        message = result?.error
      } catch {
        message = GitLabSettingsSections.failure(error)
      }
      guard let self else { return }
      self.testing = false
      self.accept(result?.hosts)
      self.render()
      if let message {
        self.alert(message)
      } else if let outcome = result?.testResult, !outcome.ok {
        self.alert(outcome.error ?? GitLabSettingsSections.status(outcome.status))
      } else if result?.testResult?.ok == true {
        let done = UIAlertController(
          title: GitLabSettingsSections.text("testPassed"),
          message: result?.testResult?.account.map { "@\($0)" }, preferredStyle: .alert
        )
        done.addAction(UIAlertAction(title: String(localized: "common.ok", bundle: .lody), style: .default))
        self.present(done, animated: true)
      }
    }
  }

  private func confirmRemove() {
    guard !removing, !testing else { return }
    let alert = UIAlertController(
      title: String(format: GitLabSettingsSections.text("removeTitle"), GitLabSettingsSections.name(host.displayName, baseUrl: host.baseUrl)),
      message: GitLabSettingsSections.text("removeMessage"), preferredStyle: .alert
    )
    alert.addAction(UIAlertAction(title: String(localized: "common.cancel", bundle: .lody), style: .cancel))
    alert.addAction(UIAlertAction(title: GitLabSettingsSections.text("remove"), style: .destructive) { [weak self] _ in
      MainActor.assumeIsolated { self?.remove() }
    })
    present(alert, animated: true)
  }

  private func remove() {
    removing = true
    render()
    Task { [weak self, service, workspaceId, userId, machine, host] in
      var result: RuntimeContract.GitHostsResult?
      var message: String?
      do {
        result = try await service.call(
          workspaceId, .remove(.init(workspaceId: workspaceId, userId: userId, machineId: machine.id, instanceId: host.id))
        )
        message = result?.error
      } catch {
        message = GitLabSettingsSections.failure(error)
      }
      guard let self else { return }
      self.removing = false
      if let message {
        self.render()
        self.alert(message)
        return
      }
      self.changed?(result?.hosts?.filter { $0.id != host.id } ?? [])
      LodyShell.shared.close(from: self)
    }
  }
}
