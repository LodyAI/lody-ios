import LodyCore
import Foundation

extension DataRuntime {
  static var notReady: NSError {
    failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
  }

  static func requireCurrent(workspace: String? = nil, user: String? = nil, session: String? = nil) throws -> DataRuntime {
    guard let runtime = current,
          workspace == nil || runtime.workspace == workspace,
          user == nil || runtime.userId == user,
          session == nil || runtime.sessionId == session else { throw notReady }
    return runtime
  }

  /// `userInfo` key holding the bare error code of a `failure(_:_:)` error.
  nonisolated static let failureCodeKey = "LodyRuntimeFailureCode"
  /// `userInfo` key holding the underlying wire `RuntimeFailure.code` when `perform` wraps it as `"command_failed"`.
  nonisolated static let runtimeCodeKey = "LodyRuntimeWireCode"

  static func failure(_ code: String, _ message: String, runtimeCode: String? = nil) -> NSError {
    var userInfo: [String: Any] = [
      NSLocalizedDescriptionKey: "\(code): \(message)",
      failureCodeKey: code,
    ]
    if let runtimeCode { userInfo[runtimeCodeKey] = runtimeCode }
    return NSError(domain: "LodyKit.DataRuntime", code: 1, userInfo: userInfo)
  }

  nonisolated static func scope(_ payload: String) -> [String: Any]? {
    payload.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
  }

  func request(_ payload: String, openSession: Bool = false) throws -> [String: Any] {
    guard payload.utf8.count <= 128 * 1024, let args = Self.scope(payload) else { throw Self.notReady }
    if openSession {
      guard let sessionId, args["sessionId"] as? String == sessionId else { throw Self.notReady }
    }
    return args
  }

  func decodeParams<C: RuntimeCall>(_ call: C.Type, _ args: [String: Any]) throws -> C.Params where C.Params: Decodable {
    do { return try RuntimeJSON.decode(C.Params.self, from: args) }
    catch { throw Self.failure("command_failed", "invalid_params: \(C.method)") }
  }

  func perform<C: RuntimeCall>(_ call: C.Type, _ params: C.Params, timeout: Double? = nil) async throws -> C.Result {
    guard let workspace, modePins.allowsRuntime(workspace) else {
      throw DataRuntime.notReady
    }
    return try await activeBackend.performRuntimeCall(call, params, timeout: timeout, e2ee: false)
  }

  func workspaceCall<C: RuntimeCall>(
    _ call: C.Type, timeout: Double? = nil, _ params: (_ workspaceId: String, _ userId: String) -> C.Params
  ) async throws -> C.Result {
    guard let workspace else { throw DataRuntime.notReady }
    return try await perform(C.self, params(workspace, userId), timeout: timeout)
  }

  /// Pairing can run before attachment, but a client owned only by an invitation is not shared.
  func performE2EE<C: RuntimeCall>(_ call: C.Type, _ params: C.Params, timeout: Double? = 30) async throws -> C.Result {
    guard workspace != nil else { throw Self.notReady }
    return try await activeBackend.performRuntimeCall(call, params, timeout: timeout, e2ee: true)
  }
}
