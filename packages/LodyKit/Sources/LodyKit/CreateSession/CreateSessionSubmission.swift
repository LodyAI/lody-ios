import Foundation

extension CreateSessionService {
  /// Admission precedes invoking the outbox port, which can publish and queue a write immediately.
  @MainActor
  func submit(user: String, workspace: String, json: String, submitted: OutboxDraft? = nil) throws -> Task<Void, Error> {
    guard E2EESessionStore.shared.allowsWorkspaceContent(workspace, mode: workspaceMode(workspace)) else {
      throw WorkspaceContentError.blocked
    }
    return put(user, workspace, json, submitted)
  }
}
