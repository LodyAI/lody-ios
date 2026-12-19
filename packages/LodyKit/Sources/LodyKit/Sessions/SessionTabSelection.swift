import Foundation

/// Device-local navigation preference, scoped to the signed-in user and workspace.
struct SessionTabSelection {
  var defaults: UserDefaults = .standard

  private func key(user: String, workspace: String, root: String) -> String {
    "session-tab-v1\(BackendEnvironment.storageSuffix):" + [user, workspace, root].map { "\($0.utf8.count):\($0)" }.joined()
  }

  func remember(_ session: SessionItem, all: [SessionItem], user: String, workspace: String) {
    guard !user.isEmpty, !workspace.isEmpty else { return }
    remember(session, tabs: DirectoryTabs.project(current: session, all: all), user: user, workspace: workspace)
  }

  func remember(_ session: SessionItem, tabs: DirectoryTabs.Projection, user: String, workspace: String) {
    guard !user.isEmpty, !workspace.isEmpty,
      tabs.open.contains(where: { $0.id == session.id }) else { return }
    let key = key(user: user, workspace: workspace, root: tabs.rootId)
    if defaults.string(forKey: key) != session.id { defaults.set(session.id, forKey: key) }
  }

  /// Used only for opening the containing conversation from a list, never an explicit Tab link.
  func resolve(_ session: SessionItem, all: [SessionItem], user: String, workspace: String) -> String {
    guard !user.isEmpty, !workspace.isEmpty, session.parentSessionId == nil else { return session.id }
    let projection = DirectoryTabs.project(current: session, all: all)
    let saved = defaults.string(forKey: key(user: user, workspace: workspace, root: projection.rootId))
    return projection.open.first(where: { $0.id == saved })?.id ?? projection.open.first?.id ?? session.id
  }
}
