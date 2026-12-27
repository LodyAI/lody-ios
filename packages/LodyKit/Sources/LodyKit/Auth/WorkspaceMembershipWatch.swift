import ConvexMobile
import Foundation
import Network

/// One reader per foreground/account lifetime. A change during a read needs one
/// follow-up, even if both queries and the network report it together.
@MainActor
final class MembershipRefresh {
  let requests: AsyncStream<Void>
  private let continuation: AsyncStream<Void>.Continuation
  private let monitor = NWPathMonitor()
  private var reachable: Bool?
  let fence: AuthSession.SessionFence

  init(fence: AuthSession.SessionFence) {
    self.fence = fence
    (requests, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    invalidate()
  }

  // A new foreground can have the very same credential, generation and attempt.
  func isCurrent(_ active: MembershipRefresh?, fence current: AuthSession.SessionFence?) -> Bool {
    !Task.isCancelled && self === active && fence == current
  }

  func invalidate() { continuation.yield(()) }

  func pathChanged(reachable next: Bool) {
    if reachable == false && next { invalidate() }
    reachable = next
  }

  func observeNetwork() {
    monitor.pathUpdateHandler = { [weak self] path in
      MainActor.assumeIsolated { self?.pathChanged(reachable: path.status == .satisfied) }
    }
    monitor.start(queue: .main)
  }

  func stop() {
    monitor.cancel()
    continuation.finish()
  }
}

/// Neither subscription grants workspace access. Only authenticated HTTPS reads supply rows.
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

  static let queries = ["auth:getMyWorkspaceMembershipFingerprint", "e2eeMembers:workspaces"]

  func run(refresh: @MainActor @Sendable () async -> Void) async throws {
    if let url = LoopbackMembershipSocket.endpoint(BackendEnvironment.convex) {
      let token = try await jwt()
      try Task.checkCancellation()
      try await LoopbackMembershipSocket.listen(url: url, token: token, refresh: refresh)
      return
    }
    let client = MobileConvexClient(
      deploymentUrl: BackendEnvironment.convex, clientId: "lody-ios-0.9.0", webSocketStateSubscriber: nil)
    var handles: [SubscriptionHandle] = []
    defer {
      handles.forEach { $0.cancel() }
      events.finish()
      withExtendedLifetime(client) {}
    }
    try await client.setAuthCallback(provider: self)
    for path in Self.queries {
      try Task.checkCancellation()
      handles.append(try await client.subscribe(name: path, args: [:], subscriber: self))
    }
    // Include initial snapshots to cover changes since the foreground read.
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
