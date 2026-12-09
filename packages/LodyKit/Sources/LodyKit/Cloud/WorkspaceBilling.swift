import Foundation

struct WorkspaceCreationAvailability: Equatable, Sendable {
  let canCreateFree: Bool
  let current: Int
  let limit: Int
  let hasPendingWorkspace: Bool

  static func parse(_ value: Any) -> WorkspaceCreationAvailability? {
    guard let dict = value as? [String: Any],
          let canCreateFree = dict["canCreateFree"] as? Bool,
          let current = (dict["current"] as? NSNumber)?.intValue,
          let limit = (dict["limit"] as? NSNumber)?.intValue else {
      return nil
    }
    let hasPendingWorkspace = (dict["pendingWorkspace"] as? [String: Any]) != nil
    return WorkspaceCreationAvailability(
      canCreateFree: canCreateFree,
      current: current,
      limit: limit,
      hasPendingWorkspace: hasPendingWorkspace
    )
  }
}

/// Only the small plan projection enters the bundled data runtime. The Better
/// Auth credential and short-lived Convex JWT remain in native memory.
@MainActor final class WorkspaceBilling {
  static func workspaceCreationAvailability() async -> WorkspaceCreationAvailability? {
    guard !LodyUIVerify.enabled else { return nil }
    do {
      let value = try await ConvexCloud.call(
        "query",
        path: "billing:getWorkspaceCreationAvailability",
        args: [:]
      )
      return WorkspaceCreationAvailability.parse(value)
    } catch {
      return nil
    }
  }

  private struct Entitlement: Sendable {
    let effectivePlanTier: String
    let checkoutPending: Bool
    var dictionary: [String: Any] {
      ["effectivePlanTier": effectivePlanTier, "checkoutPending": checkoutPending]
    }
  }

  private var cached: (workspace: String, user: String, expiresAt: TimeInterval, value: Entitlement)?
  private var inflight: (workspace: String, user: String, task: Task<Entitlement?, Never>)?
  private var generation = 0

  func clear() {
    generation += 1
    cached = nil
    inflight?.task.cancel()
    inflight = nil
  }

  /// Warms the short-lived entitlement cache ahead of `createSession` / `sendTurn` so
  /// user-initiated creation does not stall on a cold Convex query.
  func warm(workspace: String, user: String) {
    guard !workspace.isEmpty, !user.isEmpty, !LodyUIVerify.enabled else { return }
    Task { @MainActor [weak self] in
      _ = await self?.entitlement(workspace: workspace, user: user)
    }
  }

  func entitlement(workspace: String, user: String) async -> [String: Any]? {
    if let cached, cached.workspace == workspace, cached.user == user,
       cached.expiresAt > Date.timeIntervalSinceReferenceDate {
      return cached.value.dictionary
    }
    if let inflight, inflight.workspace == workspace, inflight.user == user {
      return await inflight.task.value?.dictionary
    }
    let gen = generation
    let task = Task<Entitlement?, Never> { @MainActor [weak self] in
      do {
        guard let value = try await GitHubCloud.call(
          "query", path: "billing:getWorkspaceBillingEntitlement",
          args: ["workspaceId": workspace]
        ) as? [String: Any],
          let tier = value["effectivePlanTier"] as? String,
          ["free", "plus", "enterprise"].contains(tier),
          let pending = value["checkoutPending"] as? Bool else { return nil }
        let projection = Entitlement(effectivePlanTier: tier, checkoutPending: pending)
        if let self, self.generation == gen {
          self.cached = (workspace, user, Date.timeIntervalSinceReferenceDate + 60, projection)
        }
        return projection
      } catch {
        // An unavailable entitlement fails open, matching the other clients.
        return nil
      }
    }
    inflight = (workspace, user, task)
    let result = await task.value
    if generation == gen, inflight?.workspace == workspace, inflight?.user == user {
      inflight = nil
    }
    return result?.dictionary
  }
}
