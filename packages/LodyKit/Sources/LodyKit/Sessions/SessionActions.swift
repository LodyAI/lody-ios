import LodyCore
import UIKit

@MainActor
final class SessionActions {
  private static var deleting: Set<String> = []
  private let source: SessionSource
  /// Begins an optimistic archive/unarchive hold when wired (Home); nil writes directly.
  var runArchive: (@MainActor (_ sessionId: String, _ archived: Bool) -> Void)?
  /// Optimistic archive state override so rapid unarchive before catalog confirmation does not invert stale state.
  var archivedState: (@MainActor (_ sessionId: String) -> Bool?)?

  init(source: SessionSource) {
    self.source = source
  }

  static func isDeleting(_ workspaceId: String, _ sessionId: String) -> Bool {
    deleting.contains("\(workspaceId):\(sessionId)")
  }

  func open(_ rowId: String, findQuery: String? = nil, from controller: UIViewController) {
    if rowId.hasPrefix("project:") {
      let page = ProjectController(projectId: String(rowId.dropFirst(8)), source: source)
      LodyShell.shared.pushNative(page, title: String(localized: "project.title", bundle: .lody), from: controller)
      return
    }
    let state = source.state
    guard state.catalog.session(rowId) != nil, let session = source.raw(rowId) else { return }
    var intent: [String: Any] = ["workspaceId": state.workspaceId, "session": session]
    if let findQuery, !findQuery.isEmpty { intent["findQuery"] = findQuery }
    LodyShell.shared.sessionIntent("open", intent)
  }

  static func create(_ fields: [String: Any]) {
    LodyShell.shared.sessionIntent("create", fields)
  }

  func perform(_ actionId: String, row id: String, from controller: UIViewController) {
    let state = source.state
    guard !state.workspaceId.isEmpty else { return }
    switch actionId {
    case "copyPath":
      return
    case "open":
      open(SessionRows.projectId(ofRow: id).map { "project:\($0)" } ?? id, from: controller)
    case "newChat":
      Self.create(["workspaceId": state.workspaceId, "context": "chat"])
    case "newSession":
      let session = state.catalog.session(id)
      var intent: [String: Any] = ["workspaceId": state.workspaceId]
      if let session, SessionRows.isChat(session.projectId) {
        Self.create(intent)
        return
      }
      if let project = SessionRows.projectId(ofRow: id) ?? session?.projectId { intent["projectId"] = project }
      Self.create(intent)
    case "share":
      LodyShell.shared.sessionIntent("share", ["workspaceId": state.workspaceId, "sessionId": id])
    default:
      guard let session = state.catalog.session(id) else { return }
      sessionAction(actionId, session, in: state, from: controller)
    }
  }

  private func sessionAction(_ actionId: String, _ session: SessionItem, in state: SessionListState, from controller: UIViewController) {
    let workspace = state.workspaceId
    if ["archive", "delete", "pin", "rename"].contains(actionId), StatusViewActions.readOnly(state) { return }
    switch actionId {
    case "delete":
      authorizeDeletion([session.id], in: state, denied: "session.delete.denied") { [weak self, weak controller] state in
        guard let self, let controller, let current = state.catalog.session(session.id) else { return }
        self.confirmDeletion(current, in: state, from: controller)
      }
    case "archive":
      let archived = !(archivedState?(session.id) ?? session.archived)
      if let runArchive {
        runArchive(session.id, archived)
        return
      }
      write(workspace, session.id, .archive(archived)) { failed in
        let key = archived ? "archive" : "unarchive"
        Self.toast(failed ? "\(key)Failed" : "\(key)d", kind: failed ? .error : .neutral)
      }
    case "pin":
      let pinned = !session.pinned
      write(workspace, session.id, .pin(pinned)) { failed in
        if failed { Self.toast(pinned ? "pinFailed" : "unpinFailed", kind: .error) }
      }
    case "read":
      let unreadAt = session.lastMessageAt.flatMap { message in
        (session.lastReadAt ?? -.infinity) < message ? max(LodyRelativeTime.now(), message) : nil
      }
      let seenFailed = session.latestTurnFailed ? session.lastFailedUserMsgId : nil
      guard unreadAt != nil || seenFailed != nil else { return }
      if let seenFailed {
        SessionSource.markFailureSeen(userId: state.userId, workspaceId: workspace, sessionId: session.id, turnId: seenFailed)
      }
      write(workspace, session.id, .read(unreadAt, seenFailedUserMsgId: seenFailed)) { failed in
        if failed { Self.toast("readFailed", kind: .error) }
      }
    case "unread":
      SessionSource.clearViewed(userId: state.userId, workspaceId: workspace, sessionId: session.id)
      write(workspace, session.id, .unread) { failed in
        if failed { Self.toast("unreadFailed", kind: .error) }
      }
    case "rename":
      promptRename(session, workspace: workspace, from: controller)
    case "addToToday":
      TodayCoordinator.shared.appendSessionToToday(
        sessionId: session.id,
        workspaceId: workspace,
        accountUserId: state.userId,
        from: controller
      )
    default:
      break
    }
  }

  private func write(_ workspace: String, _ id: String, _ change: SessionWrite, done: @escaping @MainActor (Bool) -> Void) {
    Task { [source] in
      do {
        try await source.write(workspace, id, change)
        done(false)
      } catch {
        done(true)
      }
    }
  }

  private func promptRename(_ session: SessionItem, workspace: String, from controller: UIViewController) {
    let sheet = RenameSessionSheetController(
      session: session,
      workspaceId: workspace,
      source: source,
      generateTitle: { requestId in
        try await Self.generateTitle(workspace, session.id, requestId: requestId)
      },
      cancelGenerate: { requestId in
        await Self.cancelGenerateTitle(workspace, session.id, requestId: requestId)
      },
      onSave: { [weak self] next in
        self?.write(workspace, session.id, .rename(next)) { failed in
          if failed { Self.toast("renameFailed", kind: .error) }
        }
      }
    )
    controller.present(sheet, animated: true)
  }

  private static func canDelete(_ id: String, in state: SessionListState) -> Bool {
    SessionRows.canPermanentlyDelete(
      state.catalog.sessions, id: id, userId: state.userId,
      role: WorkspaceMembers.role(userId: state.userId, workspaceId: state.workspaceId)
    )
  }

  /// Continues at once when every conversation may be deleted. Otherwise the role is read again first, so a
  /// role not loaded yet or changed since does not refuse an admin; one refused conversation refuses them all.
  private func authorizeDeletion(
    _ ids: Set<String>, in state: SessionListState, denied: String, proceed: @escaping @MainActor (SessionListState) -> Void
  ) {
    if ids.allSatisfy({ Self.canDelete($0, in: state) }) {
      proceed(state)
      return
    }
    Task { [source] in
      await WorkspaceMembers.load(userId: state.userId, workspaceId: state.workspaceId) { _ in }
      let current = source.state
      guard current.key == state.key, !StatusViewActions.readOnly(current) else { return }
      if ids.allSatisfy({ Self.canDelete($0, in: current) }) {
        proceed(current)
        return
      }
      let known = WorkspaceMembers.role(userId: state.userId, workspaceId: state.workspaceId) != nil
      let key = known ? denied : "session.delete.failed"
      LodyToastOverlay.shared.show(message: String(localized: String.LocalizationValue(key), bundle: .lody), kind: .error)
    }
  }

  func deleteArchives(_ ids: Set<String>, from controller: UIViewController, confirmed: @escaping @MainActor () -> Void) {
    let state = source.state
    guard !ids.isEmpty, !state.key.isEmpty, !StatusViewActions.readOnly(state) else { return }
    authorizeDeletion(ids, in: state, denied: "home.batch.denied") { [weak self, weak controller] state in
      guard let self, let controller else { return }
      self.confirmArchiveDeletion(ids, in: state, from: controller, confirmed: confirmed)
    }
  }

  private func confirmArchiveDeletion(
    _ ids: Set<String>, in state: SessionListState, from controller: UIViewController, confirmed: @escaping @MainActor () -> Void
  ) {
    let roots = state.catalog.sessions.filter { ids.contains($0.id) && $0.archived && !SessionRows.isTab($0) }
    guard roots.count == ids.count else { return }
    let plan = roots.map { root in
      (root.id, SessionRows.deletionTargets(state.catalog.sessions, id: root.id).map(\.id))
    }
    let keys = plan.flatMap { $0.1 }.map { "\(state.workspaceId):\($0)" }
    let title = String.localizedStringWithFormat(String(localized: "home.batch.confirm", bundle: .lody), String(ids.count))
    let warning = roots.contains(where: { !SessionRows.isChat($0.projectId) })
      ? String(localized: "session.delete.worktree", bundle: .lody) : nil
    let alert = UIAlertController(title: title, message: warning, preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: String(localized: "common.cancel", bundle: .lody), style: .cancel))
    alert.addAction(UIAlertAction(title: String(localized: "home.batch.delete", bundle: .lody), style: .destructive) { [weak self] _ in
      guard let self, self.source.state.key == state.key, Self.deleting.isDisjoint(with: keys) else { return }
      Self.deleting.formUnion(keys)
      confirmed()
      LodyToastOverlay.shared.show(message: String(localized: "session.delete.pending", bundle: .lody), kind: .neutral)
      Task { [source = self.source] in
        defer { Self.deleting.subtract(keys) }
        var remaining = plan.count
        for (id, expected) in plan {
          let current = source.state
          guard current.key == state.key, !StatusViewActions.readOnly(current) else { return }
          let targets = SessionRows.deletionTargets(current.catalog.sessions, id: id)
          guard targets.contains(where: { $0.id == id && $0.archived && !SessionRows.isTab($0) }),
            Self.canDelete(id, in: current), !SessionRows.deletionBlocked(targets), Set(targets.map(\.id)) == Set(expected) else { continue }
          do {
            try await source.write(state.workspaceId, id, .delete(expected))
            remaining -= 1
          } catch { continue }
        }
        guard source.state.key == state.key else { return }
        if remaining == 0 {
          LodyToastOverlay.shared.show(message: String(localized: "session.delete.success", bundle: .lody), kind: .neutral)
        } else {
          let failure = String.localizedStringWithFormat(String(localized: "home.batch.failed", bundle: .lody), String(remaining))
          LodyToastOverlay.shared.show(message: failure, kind: .error)
        }
      }
    })
    controller.present(alert, animated: true)
  }

  private func confirmDeletion(_ session: SessionItem, in state: SessionListState, from controller: UIViewController) {
    let targets = SessionRows.deletionTargets(state.catalog.sessions, id: session.id)
    let ids = targets.map(\.id)
    let keys = ids.map { "\(state.workspaceId):\($0)" }
    guard Self.deleting.isDisjoint(with: keys) else { return }
    let title = String(localized: "session.delete.title", bundle: .lody)
    if SessionRows.deletionBlocked(targets) {
      let alert = UIAlertController(title: title, message: String(localized: "session.delete.busy", bundle: .lody), preferredStyle: .alert)
      alert.addAction(UIAlertAction(title: String(localized: "common.ok", bundle: .lody), style: .default))
      controller.present(alert, animated: true)
      return
    }
    var message = targets.count > 1
      ? String.localizedStringWithFormat(String(localized: "session.delete.withTabs", bundle: .lody), String(describing: targets.count - 1), String(describing: session.title))
      : String.localizedStringWithFormat(String(localized: "session.delete.message", bundle: .lody), String(describing: session.title))
    if !SessionRows.isChat(session.projectId) { message += "\n\n" + String(localized: "session.delete.worktree", bundle: .lody) }
    let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: String(localized: "common.cancel", bundle: .lody), style: .cancel))
    alert.addAction(UIAlertAction(title: String(localized: "session.action.delete", bundle: .lody), style: .destructive) { [weak self] _ in
      guard let self, Self.deleting.isDisjoint(with: keys) else { return }
      Self.deleting.formUnion(keys)
      LodyToastOverlay.shared.show(message: String(localized: "session.delete.pending", bundle: .lody), kind: .neutral)
      self.write(state.workspaceId, session.id, .delete(ids)) { failed in
        Self.deleting.subtract(keys)
        if failed {
          LodyToastOverlay.shared.show(message: String(localized: "session.delete.failed", bundle: .lody), kind: .error)
        } else {
          LodyToastOverlay.shared.show(message: String(localized: "session.delete.success", bundle: .lody), kind: .neutral)
        }
      }
    })
    controller.present(alert, animated: true)
  }

  static func toast(_ key: String, kind: LodyToastKind) {
    LodyToastOverlay.shared.show(message: String(localized: String.LocalizationValue("session.toast." + key), bundle: .lody), kind: kind)
  }

  private static func json(_ object: [String: Any]) -> String {
    (try? JSONSerialization.data(withJSONObject: object)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
  }

  static func generateTitle(_ workspaceId: String, _ sessionId: String, requestId: String) async throws -> RuntimeContract.GenerateSessionTitleResult {
    let runtime = try DataRuntime.requireCurrent(workspace: workspaceId)
    return try await runtime.workspaceCall(RuntimeContract.Calls.GenerateSessionTitle.self) { workspace, _ in
      .generate(.init(workspaceId: workspace, sessionId: sessionId, requestId: requestId))
    }
  }

  static func cancelGenerateTitle(_ workspaceId: String, _ sessionId: String, requestId: String) async {
    guard let runtime = DataRuntime.current, runtime.workspace == workspaceId else { return }
    _ = try? await runtime.workspaceCall(RuntimeContract.Calls.GenerateSessionTitle.self, timeout: 5) { workspace, _ in
      .cancel(.init(workspaceId: workspace, sessionId: sessionId, requestId: requestId))
    }
  }

  static func cloud(_ workspaceId: String, _ sessionId: String, _ write: SessionWrite) async throws {
    let runtime = try DataRuntime.requireCurrent(workspace: workspaceId)
    switch write {
    case .tabClosed(let closed):
      let result = try await runtime.workspaceCall(RuntimeContract.Calls.SetTabClosed.self) { workspace, _ in
        .init(workspaceId: workspace, sessionId: sessionId, closed: closed)
      }
      if result.agentStopped == false {
        LodyToastOverlay.shared.show(message: String(localized: "session.sideChat.stopFailed", bundle: .lody), kind: .warning)
      }
    case .archive(let archived):
      _ = try await runtime.workspaceCall(RuntimeContract.Calls.ArchiveSession.self) { workspace, _ in
        .init(workspaceId: workspace, sessionId: sessionId, archived: archived)
      }
    case .pin(let pinned):
      _ = try await runtime.workspaceCall(RuntimeContract.Calls.PinSession.self) { workspace, _ in
        .init(workspaceId: workspace, sessionId: sessionId, pinned: pinned)
      }
    case .read(let at, let seenFailedUserMsgId):
      _ = try await runtime.workspaceCall(RuntimeContract.Calls.MarkSessionRead.self) { workspace, _ in
        .init(
          workspaceId: workspace,
          sessionId: sessionId,
          lastReadAt: at,
          seenFailedUserMsgId: seenFailedUserMsgId
        )
      }
    case .unread:
      _ = try await runtime.workspaceCall(RuntimeContract.Calls.MarkSessionUnread.self) { workspace, _ in
        .init(workspaceId: workspace, sessionId: sessionId)
      }
    case .rename(let title):
      _ = try await runtime.workspaceCall(RuntimeContract.Calls.RenameSession.self) { workspace, _ in
        .init(workspaceId: workspace, sessionId: sessionId, title: title)
      }
    case .owner(let userId):
      _ = try await runtime.workspaceCall(RuntimeContract.Calls.SetSessionOwner.self) { workspace, _ in
        .init(workspaceId: workspace, sessionId: sessionId, userId: userId)
      }
    case .unlinkPullRequest(let url):
      _ = try await runtime.workspaceCall(RuntimeContract.Calls.UnlinkPullRequest.self) { workspace, _ in
        .init(workspaceId: workspace, sessionId: sessionId, url: url)
      }
    case .delete(let ids):
      let payload = json(["workspaceId": workspaceId, "sessionId": sessionId, "sessionIds": ids])
      guard OutboxSession.shared.allowsDeletion(payload) else {
        throw DataRuntime.failure("session_has_pending_send", "session_has_pending_send")
      }
      let outbox = OutboxSession.shared.outboxStore(user: runtime.userId, workspace: workspaceId)
      let deleted = try await runtime.workspaceCall(RuntimeContract.Calls.DeleteSession.self) { workspace, _ in
        .init(workspaceId: workspace, sessionId: sessionId, sessionIds: ids)
      }
      outbox?.discardDeletedSessions(Set(deleted.sessionIds))
    }
  }
}
