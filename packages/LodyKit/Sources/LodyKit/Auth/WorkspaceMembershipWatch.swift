import ConvexMobile
import Foundation

/// Convex owns socket reconnects and token renewal. Neither query grants workspace access.
final class WorkspaceMembershipWatch: QuerySubscriber, AuthTokenProvider, Sendable {
  enum Failure: Error { case unavailable }

  private let jwt: @Sendable () async throws -> String
  private let events: AsyncThrowingStream<Void, Error>.Continuation
  let changes: AsyncThrowingStream<Void, Error>

  init(jwt: @escaping @Sendable () async throws -> String) {
    self.jwt = jwt
    (changes, events) = AsyncThrowingStream.makeStream(bufferingPolicy: .bufferingNewest(1))
  }

  func fetchToken(forceRefresh: Bool) async throws -> String? {
    do { return try await jwt() }
    catch {
      events.finish(throwing: Failure.unavailable)
      return nil
    }
  }

  func onUpdate(value: String) {
    // An empty fingerprint is a valid account with no memberships. Null is unauthenticated.
    if value != "null" { events.yield(()) }
  }

  func onError(message: String, value: String?) {
    events.finish(throwing: Failure.unavailable)
  }

  func run(refresh: @MainActor @Sendable () async -> Void) async throws {
    let client = MobileConvexClient(
      deploymentUrl: BackendEnvironment.convex, clientId: "lody-ios-0.9.0", webSocketStateSubscriber: nil)
    var handles: [SubscriptionHandle] = []
    defer {
      handles.forEach { $0.cancel() }
      events.finish()
      withExtendedLifetime(client) {}
    }
    try await client.setAuthCallback(provider: self)
    for path in ["auth:getMyWorkspaceMembershipFingerprint", "e2eeMembers:workspaces"] {
      try Task.checkCancellation()
      handles.append(try await client.subscribe(name: path, args: [:], subscriber: self))
    }
    // The initial snapshot catches changes missed while backgrounded. During a slow read
    // one buffered invalidation is sufficient to fetch the latest complete list.
    for try await _ in changes {
      try Task.checkCancellation()
      await refresh()
    }
  }
}

/// Back off only after subscription failure. A healthy connection has no refresh timer.
@MainActor
final class MembershipReconnect {
  private var seconds = 1

  func connected() { seconds = 1 }

  func nextDelay() -> Duration {
    defer { seconds = min(60, seconds * 2) }
    return .seconds(seconds)
  }
}
