import UIKit

/// Settings › Git integrations: one row per host. GitHub is the workspace's (App, repositories,
/// your identity); GitLab instances live on each of your computers. Each opens its own page.
@MainActor
final class GitIntegrationsController: UIViewController {
  private let list = LodyGroupedList(frame: .zero)
  private var github: GitHubSettings?

  init() {
    super.init(nibName: nil, bundle: nil)
    title = Self.text("title")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  static func text(_ key: String) -> String {
    String(localized: String.LocalizationValue("settings.git." + key), bundle: .lody)
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    list.frame = view.bounds
    list.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    list.forwarded = { [weak self] name, body in self?.event(name, body) }
    view.addSubview(list)
    render()
  }

  /// The GitHub row summarizes the last complete GitHub read; it never starts one itself.
  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    let current = SettingsWorkspace.current
    guard !current.userId.isEmpty, !current.workspaceId.isEmpty else { return }
    let store = SettingsSnapshotStore<GitHubSettings>(kind: "github", userId: current.userId, workspaceId: current.workspaceId)
    Task { [weak self] in
      let cached = await store.read()
      guard let self, let cached, cached.valid, SettingsWorkspace.current.key == current.key else { return }
      self.github = cached
      self.render()
    }
  }

  static func sections(github: GitHubSettings?) -> [LodyListSection] {
    var githubRow = LodyListRow()
    githubRow.id = "github"
    githubRow.title = "GitHub"
    githubRow.imageAsset = "lody.icon.github"
    var parts: [String] = []
    if let personal = github?.personal, personal.authorization.state == .authorized,
       let login = personal.authorization.profile?.login, !login.isEmpty {
      parts.append("@\(login)")
    }
    if let repositories = github?.repositories, !repositories.isEmpty {
      parts.append(String(format: GitHubSettingsSections.text("enabledCount"), repositories.filter(\.enabled).count, repositories.count))
    }
    githubRow.subtitle = parts.joined(separator: " · ")
    var gitlabRow = LodyListRow()
    gitlabRow.id = "gitlab"
    gitlabRow.title = "GitLab"
    gitlabRow.imageAsset = "lody.icon.gitlab"
    gitlabRow.subtitle = text("gitlabSubtitle")
    var rows = [githubRow, gitlabRow]
    for index in rows.indices {
      rows[index].action = true
      rows[index].navigates = true
      rows[index].disclosure = true
    }
    var section = LodyListSection()
    section.id = "hosts"
    section.rows = rows
    return [section]
  }

  private func render() {
    list.setSections(Self.sections(github: github), animated: false)
  }

  private func event(_ name: String, _ body: [String: Any]) {
    guard name == "rowPress", let id = body["id"] as? String else { return }
    if id == "github" {
      LodyShell.shared.pushNative(GitHubSettingsController(), title: "GitHub", from: self)
    } else if id == "gitlab", let page = GitLabMachinesController() {
      LodyShell.shared.pushNative(page, title: "GitLab", from: self)
    }
  }
}
