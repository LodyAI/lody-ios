import CoreFoundation
import Foundation

private func jsonInt(_ value: Any?) -> Int? {
  // JSONSerialization's numeric 0 and 1 also bridge to Bool.
  guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
  return number as? Int
}

private func jsonFiniteDouble(_ value: Any?) -> Double? {
  if value is Bool { return nil }
  guard let number = (value as? NSNumber)?.doubleValue, number.isFinite else { return nil }
  return number
}

struct WorkspaceCreationAvailability: Equatable, Sendable {
  let canCreateFree: Bool
  let current: Int
  let limit: Int
  let hasPendingWorkspace: Bool

  static func parse(_ value: Any) -> WorkspaceCreationAvailability? {
    guard let dict = value as? [String: Any],
          let canCreateFree = dict["canCreateFree"] as? Bool,
          let current = jsonInt(dict["current"]),
          let limit = jsonInt(dict["limit"]) else {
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

enum WorkspaceDeleteBillingGuard: Equatable, Sendable {
  case activeSubscription
  case cancelScheduled(endDate: Date?)

  /// Mirrors Web `deriveWorkspaceDeleteBillingGuard`: a live paid subscription blocks deletion
  /// on mobile; a cancel-scheduled one warns that the scheduled end and accrued charges remain.
  /// Prefers a future `giftEndsAt` over `currentPeriodEnd`, matching Web.
  static func parse(_ value: Any, now: Date = Date()) -> WorkspaceDeleteBillingGuard? {
    guard let dict = value as? [String: Any],
          let tier = dict["effectivePlanTier"] as? String else {
      return nil
    }
    let source = dict["entitlementSource"] as? String ?? ""
    let autoRenewAfterGift = dict["autoRenewAfterGift"] as? Bool ?? false
    if tier == "free" || (source == "stripe_gift" && !autoRenewAfterGift) {
      return nil
    }
    let cancelAtPeriodEnd = dict["cancelAtPeriodEnd"] as? Bool ?? false
    if !cancelAtPeriodEnd {
      return .activeSubscription
    }
    let nowMs = now.timeIntervalSince1970 * 1000
    let giftEndsAt = jsonFiniteDouble(dict["giftEndsAt"])
    let currentPeriodEnd = jsonFiniteDouble(dict["currentPeriodEnd"])
    let endMs: Double?
    if let giftEndsAt, giftEndsAt > nowMs {
      endMs = giftEndsAt
    } else {
      endMs = currentPeriodEnd
    }
    let endDate = endMs.map { Date(timeIntervalSince1970: $0 / 1000) }
    return .cancelScheduled(endDate: endDate)
  }
}

/// Only the small plan projection enters the bundled data runtime. The Better
/// Auth credential and short-lived Convex JWT remain in native memory.
@MainActor final class WorkspaceBilling {
  /// Fails open on unavailable billing read; backend remains authoritative on creation limits.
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

  /// Nil when it could not be checked. Creating the workspace still decides.
  static func isHandleAvailable(_ handle: String) async -> Bool? {
    guard !LodyUIVerify.enabled else { return nil }
    let value = try? await ConvexCloud.call("query", path: "auth:isWorkspaceSlugAvailable", args: ["slug": handle])
    return (value as? [String: Any])?["available"] as? Bool
  }

  /// Fails open on unavailable billing read, matching Web; backend still enforces active subscription refusal.
  static func deleteBillingGuard(workspaceId: String) async -> WorkspaceDeleteBillingGuard? {
    guard !LodyUIVerify.enabled, !workspaceId.isEmpty else { return nil }
    do {
      let value = try await ConvexCloud.call(
        "query",
        path: "billing:getBillingOverview",
        args: ["workspaceId": workspaceId]
      )
      return WorkspaceDeleteBillingGuard.parse(value)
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
  private(set) var warmCount = 0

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
    warmCount += 1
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
        guard let value = try await ConvexCloud.call(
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
