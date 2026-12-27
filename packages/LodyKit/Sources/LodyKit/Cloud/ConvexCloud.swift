import Foundation

/// Shared native Convex HTTP + JWT broker. Long-lived Better Auth credentials
/// and short-lived Convex JWTs stay in native memory and never enter WebViews.
@MainActor enum ConvexCloud {
  private static let errorDomain = "LodyKit.ConvexCloud"

  struct RawReply: Sendable {
    let ok: Bool
    let status: Int
    let valueJSON: Data?
    let errorCode: String?
  }

  private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
      _ session: URLSession,
      task: URLSessionTask,
      willPerformHTTPRedirection response: HTTPURLResponse,
      newRequest request: URLRequest,
      completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
      completionHandler(nil)
    }
  }

  static func makeNoRedirectSession(protocolClasses: [AnyClass]? = nil) -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpShouldSetCookies = false
    configuration.httpCookieAcceptPolicy = .never
    configuration.httpCookieStorage = nil
    configuration.urlCache = nil
    configuration.timeoutIntervalForRequest = 30
    if let protocolClasses {
      configuration.protocolClasses = protocolClasses
    }
    return URLSession(configuration: configuration, delegate: NoRedirectDelegate(), delegateQueue: nil)
  }

  /// Ephemeral, cookie-free, redirect-refusing session used for all credentialed requests.
  /// Verification harnesses may replace this via `makeNoRedirectSession(protocolClasses:)`.
  static var noRedirectSession: URLSession = makeNoRedirectSession()

  private static var convexJWT: (credential: String, token: String, until: Date)?
  private static var convexJWTPending: (credential: String, task: Task<String, Error>)?

  static func clearCachedToken() {
    convexJWT = nil
    convexJWTPending?.task.cancel()
    convexJWTPending = nil
  }

  static func call(_ kind: String, path: String, args: [String: Any]) async throws -> Any {
    let reply = try await callRaw(kind, path: path, args: args)
    guard reply.ok, let data = reply.valueJSON,
          let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
      throw failure(code: reply.status == 401 ? 401 : 1, message: reply.errorCode ?? "convex_unavailable")
    }
    return value
  }

  static func callRaw(
    _ kind: String, path: String, args: [String: Any], expectedCredential: String? = nil
  ) async throws -> RawReply {
    guard ["query", "mutation", "action"].contains(kind) else {
      throw failure(code: 400, message: "invalid_kind")
    }
    guard let credential = try AuthKeychain.read(), !credential.isEmpty,
          expectedCredential == nil || expectedCredential == credential else {
      throw failure(code: 401, message: "unauthenticated")
    }
    for attempt in 0..<2 {
      let jwt = try await convexToken(credential)
      if expectedCredential != nil, try AuthKeychain.read() != credential {
        throw failure(code: 401, message: "credential_changed")
      }
      do {
        let (data, status) = try await requestData(
          "\(BackendEnvironment.convex)/api/\(kind)",
          token: jwt,
          body: ["path": path, "format": "convex_encoded_json", "args": [args]]
        )
        guard try AuthKeychain.read() == credential else {
          throw failure(code: 401, message: "credential_changed")
        }
        guard status == 200,
              let response = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
          let code = extractErrorCode(from: data) ?? "http_\(status)"
          return RawReply(ok: false, status: status, valueJSON: nil, errorCode: code)
        }
        if response["status"] as? String == "success" {
          let value = response["value"] ?? NSNull()
          let encoded = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed])
          return RawReply(ok: true, status: 200, valueJSON: encoded, errorCode: nil)
        }
        let errorCode = extractConvexErrorCode(response) ?? "convex_error"
        return RawReply(ok: false, status: status, valueJSON: nil, errorCode: errorCode)
      } catch let error as NSError where error.code == 401 && attempt == 0 {
        if convexJWT?.token == jwt { convexJWT = nil }
      }
    }
    throw failure(code: 401, message: "convex_unauthorized")
  }

  /// Reuses the Convex JWT until a minute before its `exp` claim.
  static func convexToken(_ credential: String) async throws -> String {
    if let cached = convexJWT, cached.credential == credential, cached.until > Date() { return cached.token }
    if let pending = convexJWTPending, pending.credential == credential { return try await pending.task.value }
    let task = Task { () throws -> String in
      let (data, status) = try await requestData("\(BackendEnvironment.site)/api/auth/convex/token", token: credential)
      guard (200..<300).contains(status),
            let auth = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let jwt = auth["token"] as? String, !jwt.isEmpty else {
        throw failure(code: status == 401 || status == 403 ? status : 1, message: "convex_token_failed")
      }
      return jwt
    }
    convexJWTPending = (credential, task)
    defer { if convexJWTPending?.task == task { convexJWTPending = nil } }
    let jwt = try await task.value
    if try AuthKeychain.read() == credential { convexJWT = (credential, jwt, expiry(jwt)) }
    return jwt
  }

  static func expiry(_ jwt: String, now: Date = Date()) -> Date {
    let parts = jwt.split(separator: ".", omittingEmptySubsequences: false)
    var payload = parts.count == 3 ? parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") : ""
    while payload.count % 4 != 0 { payload += "=" }
    guard let data = Data(base64Encoded: payload),
          let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let exp = (claims["exp"] as? NSNumber)?.doubleValue else { return now.addingTimeInterval(60) }
    return Date(timeIntervalSince1970: exp - 60)
  }

  static func requestData(_ address: String, token: String? = nil, body: [String: Any]? = nil) async throws -> (Data, Int) {
    guard let url = URL(string: address), url.scheme == "https" else {
      throw failure(code: 400, message: "invalid_url")
    }
    var request = URLRequest(url: url, timeoutInterval: 30)
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
    if let body {
      request.httpMethod = "POST"
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.httpBody = try JSONSerialization.data(withJSONObject: body)
    }
    let (data, response) = try await noRedirectSession.data(for: request)
    guard let http = response as? HTTPURLResponse else { throw failure(code: 1, message: "invalid_response") }
    if http.statusCode == 401 { throw failure(code: 401, message: "unauthorized") }
    return (data, http.statusCode)
  }

  private static func extractConvexErrorCode(_ response: [String: Any]) -> String? {
    if let data = response["errorData"] as? [String: Any],
       let rawCode = data["code"] as? String,
       let code = sanitizeCode(rawCode.lowercased()) {
      return code
    }
    if let raw = response["errorData"] as? String,
       let code = sanitizeCode(raw.lowercased()) {
      return code
    }
    if let message = response["errorMessage"] as? String {
      if message.contains("ArgumentValidationError") {
        return "convex_argument_validation"
      }
      for token in message.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "_" && $0 != "-" }) {
        let candidate = String(token).lowercased()
        let knownWorkspaceCode = candidate == "workspace_deletion_in_progress"
          || candidate == "active_subscription"
          || candidate == "workspace_active_subscription"
        if (candidate.hasPrefix("e2ee_") || knownWorkspaceCode), let code = sanitizeCode(candidate) {
          return code
        }
      }
    }
    return nil
  }

  static func extractErrorCode(from data: Data) -> String? {
    guard data.count <= 4096,
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    return sanitizeCode(obj["code"] as? String)
  }

  static func sanitizeCode(_ raw: String?) -> String? {
    guard let raw, !raw.isEmpty, raw.count <= 64,
          raw.allSatisfy({ $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "_" || $0 == "-") }) else { return nil }
    return raw
  }

  static func isAccessDenied(_ error: NSError) -> Bool {
    error.domain == errorDomain && (error.code == 401 || error.code == 403)
  }

  static func failure(code: Int, message: String) -> NSError {
    NSError(domain: errorDomain, code: code, userInfo: [NSLocalizedDescriptionKey: message])
  }
}
