import Foundation

/// ConvexMobile 0.9.0 cannot be configured with the simulator's private roots.
/// For local self-hosts only, use iOS trust for the two Convex sync subscriptions.
/// Keep no replica. Each authenticated update only invalidates the HTTPS directory.
enum LoopbackMembershipSocket {
  static func endpoint(_ origin: String) -> URL? {
    guard var components = URLComponents(string: origin), components.scheme == "https",
          let host = components.host, ["127.0.0.1", "localhost", "[::1]", "::1"].contains(host),
          components.user == nil, components.password == nil, components.query == nil,
          components.fragment == nil, components.path.isEmpty || components.path == "/" else { return nil }
    components.scheme = "wss"
    components.path = "/api/1.33.1/sync"
    return components.url
  }

  // Convex sync protocol (convex 1.33.1, browser/sync/protocol.ts). Each new
  // connection starts with a fresh JWT, identity version 0 and an empty query set.
  static func handshake(token: String) throws -> [String] {
    guard !token.isEmpty else { throw WorkspaceMembershipWatch.Failure.unavailable }
    let additions: [[String: Any]] = WorkspaceMembershipWatch.queries.enumerated().map { id, path in
      ["type": "Add", "queryId": id, "udfPath": path, "args": [[:]]]
    }
    let messages: [[String: Any]] = [
      ["type": "Connect", "sessionId": UUID().uuidString.lowercased(), "connectionCount": 0,
       "lastCloseReason": NSNull(), "clientTs": Int(Date().timeIntervalSince1970 * 1000)],
      ["type": "Authenticate", "tokenType": "User", "value": token, "baseVersion": 0],
      ["type": "ModifyQuerySet", "baseVersion": 0, "newVersion": 1, "modifications": additions],
    ]
    return try messages.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
  }

  static func invalidates(_ data: Data) throws -> Bool {
    let failure = WorkspaceMembershipWatch.Failure.unavailable
    guard let message = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw failure }
    if message["type"] as? String == "Ping" { return false }
    guard message["type"] as? String == "Transition",
          let changes = message["modifications"] as? [[String: Any]] else { throw failure }
    guard !changes.isEmpty else { return false }
    guard let version = message["endVersion"] as? [String: Any],
          version["identity"] as? Int == 1, version["querySet"] as? Int == 1 else { throw failure }
    for change in changes {
      guard change["type"] as? String == "QueryUpdated",
            let id = change["queryId"] as? Int, WorkspaceMembershipWatch.queries.indices.contains(id),
            let value = change["value"], !(value is NSNull) else { throw failure }
    }
    return true
  }

  static func listen(url: URL, token: String, refresh: @MainActor @Sendable () async -> Void) async throws {
    let socket = AuthAPI.membershipSocket(url)
    defer { socket.cancel(with: .goingAway, reason: nil) }
    try await withTaskCancellationHandler {
      socket.resume()
      for message in try handshake(token: token) {
        try Task.checkCancellation()
        try await socket.send(.string(message))
      }
      while !Task.isCancelled {
        let data: Data
        switch try await socket.receive() {
        case .string(let text): data = Data(text.utf8)
        case .data(let bytes): data = bytes
        @unknown default: throw WorkspaceMembershipWatch.Failure.unavailable
        }
        try Task.checkCancellation()
        if try invalidates(data) { await refresh() }
      }
    } onCancel: {
      socket.cancel()
    }
  }
}
