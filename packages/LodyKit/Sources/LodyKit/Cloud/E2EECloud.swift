import Foundation
import LodyCore

/// Strictly allowlisted native bridge for E2EE 0.21 Convex functions and
/// checkpoint snapshot HTTP routes. Credentials stay in Swift Keychain and
/// never cross into the bundled WebView.
@MainActor enum E2EECloud {
  static let maxSnapshotManifestBytes = 1024 * 1024
  static let maxSnapshotChunkBytes = 8 * 1024 * 1024

  /// Exact Convex `namespace:function` allowlist mirroring `@lody/cloud-api` `CloudApi`.
  static let allowedConvexPaths: [String: Set<String>] = [
    "query": [
      "accountSecurityEvents:list",
      "e2eeAccountPairing:claim",
      "e2eeAccountPairing:pending",
      "e2eeAccountPairing:read",
      "e2eeAutomaticPairing:pending",
      "e2eeAutomaticPairing:read",
      "e2eeEpochStaging:readGroup",
      "e2eeJoinMailbox:claim",
      "e2eeJoinMailbox:readRequest",
      "e2eeJoinMailbox:status",
      "e2eeMachinePairing:bootstrap",
      "e2eeMachinePairing:inspect",
      "e2eeMachinePairing:workspaceEntitlement",
      "e2eeMachineSharing:listVersions",
      "e2eeMailbox:batchStatus",
      "e2eeMailbox:fetch",
      "e2eeMailbox:read",
      "e2eeMailbox:status",
      "e2eeMembers:claim",
      "e2eeMembers:pending",
      "e2eeMembers:preview",
      "e2eeMembers:read",
      "e2eeMembers:workspaces",
      "e2eeRecoveryVault:hasAccountVault",
      "e2eeRecoveryVault:readEntries",
      "e2eeRecoveryVault:readEntry",
      "e2eeRecoveryVault:readIndex",
      "e2eeRecoveryVault:replacementState",
      "e2eeWorkspaces:describe",
      "e2eeWorkspaces:ledgerHead",
      "e2eeWorkspaces:memberProfiles",
    ],
    "mutation": [
      "e2eeAccountPairing:decline",
      "e2eeAccountPairing:publish",
      "e2eeAccountPairing:submit",
      "e2eeAutomaticPairing:exchange",
      "e2eeEpochStaging:deleteGroup",
      "e2eeEpochStaging:releaseGroupCapacity",
      "e2eeEpochStaging:stageGroup",
      "e2eeJoinMailbox:begin",
      "e2eeJoinMailbox:cancel",
      "e2eeJoinMailbox:publish",
      "e2eeMachinePairing:authorizeExisting",
      "e2eeMachinePairing:begin",
      "e2eeMachinePairing:cancel",
      "e2eeMachinePairing:complete",
      "e2eeMailbox:put",
      "e2eeMailbox:repair",
      "e2eeMailbox:report",
      "e2eeMembers:createInvitation",
      "e2eeMembers:reject",
      "e2eeMembers:retire",
      "e2eeMembers:revoke",
      "e2eeMembers:submit",
      "e2eeRecoveryVault:abandonReplacement",
      "e2eeRecoveryVault:compareAndSwapIndex",
      "e2eeRecoveryVault:deleteUnreferenced",
      "e2eeRecoveryVault:finishReplacement",
      "e2eeRecoveryVault:putImmutable",
      "e2eeRecoveryVault:reserveReplacementVault",
      "e2eeWorkspaces:reportDeviceProfile",
    ],
    "action": [
      "e2eeContent:contentStreamsToken",
      "e2eeMachineSharing:commit",
      "e2eeMachineSharing:readHead",
      "e2eeMachineSharing:readRequest",
      "e2eeMachineSharing:readVersion",
      "e2eeWorkspaces:appendRecord",
      "e2eeWorkspaces:appendRecordsBatch",
      "e2eeWorkspaces:create",
      "e2eeWorkspaces:deleteWorkspace",
      "e2eeWorkspaces:history",
      "e2eeWorkspaces:historyBatch",
    ],
  ]

  static func isAllowedConvexCall(kind: String, path: String) -> Bool {
    allowedConvexPaths[kind]?.contains(path) == true
  }

  static func isValidWorkspaceId(_ id: String) -> Bool {
    guard !id.isEmpty, id.count <= 200 else { return false }
    return id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
  }

  static func isValidStateDigest(_ digest: String) -> Bool {
    guard digest.count == 64 else { return false }
    return digest.allSatisfy { ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") }
  }

  static func snapshotURL(
    origin: String = BackendEnvironment.site,
    workspaceId: String,
    stateDigest: String,
    target: RuntimeContract.E2eeCloudParamsSnapshotTarget,
    chunkIndex: Int?
  ) -> URL? {
    guard isValidWorkspaceId(workspaceId), isValidStateDigest(stateDigest) else { return nil }
    let suffix: String
    switch target {
    case .manifest:
      guard chunkIndex == nil else { return nil }
      suffix = "/e2ee/workspaces/\(workspaceId)/snapshots/\(stateDigest)/manifest"
    case .chunk:
      guard let index = chunkIndex, index >= 0 else { return nil }
      suffix = "/e2ee/workspaces/\(workspaceId)/snapshots/\(stateDigest)/chunks/\(index)"
    }
    guard let url = URL(string: origin + suffix), url.scheme == "https" else { return nil }
    return url
  }

  static func execute(_ params: RuntimeContract.E2eeCloudParams) async -> RuntimeContract.E2eeCloudResult {
    switch params {
    case .convex(let request):
      return await executeConvex(request)
    case .snapshot(let request):
      return await executeSnapshot(request)
    }
  }

  private static func executeConvex(
    _ request: RuntimeContract.E2eeCloudParamsConvex
  ) async -> RuntimeContract.E2eeCloudResult {
    let kind = request.kind.rawValue
    guard isAllowedConvexCall(kind: kind, path: request.path) else {
      return .init(ok: false, status: 403, errorCode: "e2ee_path_not_allowed")
    }
    if let workspaceId = request.workspaceId, !isValidWorkspaceId(workspaceId) {
      return .init(ok: false, status: 400, errorCode: "e2ee_invalid_workspace")
    }
    guard let rawArgs = try? RuntimeJSON.object(request.args) else {
      return .init(ok: false, status: 400, errorCode: "e2ee_invalid_args")
    }
    do {
      let reply = try await ConvexCloud.callRaw(kind, path: request.path, args: rawArgs)
      if reply.ok, let data = reply.valueJSON {
        let decoded = try? JSONDecoder().decode(RuntimeContract.JSONValue.self, from: data)
        return .init(ok: true, status: reply.status, value: decoded)
      }
      return .init(ok: false, status: reply.status, errorCode: reply.errorCode ?? "e2ee_cloud_failed")
    } catch let error as NSError {
      let code = networkCode(error) ?? ConvexCloud.sanitizeCode(error.localizedDescription) ?? "e2ee_cloud_unavailable"
      let status = error.code >= 400 && error.code < 600 ? error.code : nil
      return .init(ok: false, status: status, errorCode: code)
    }
  }

  /// Category of a transport failure. The system's description is localized and can
  /// contain the address, so it is neither shown nor logged.
  static func networkCode(_ error: NSError) -> String? {
    guard error.domain == NSURLErrorDomain else { return nil }
    switch URLError.Code(rawValue: error.code) {
    case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff, .callIsActive:
      return "e2ee_network_offline"
    case .timedOut: return "e2ee_network_timeout"
    case .cannotFindHost, .dnsLookupFailed: return "e2ee_network_dns"
    case .cannotConnectToHost, .networkConnectionLost: return "e2ee_network_connection_lost"
    case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
         .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid:
      return "e2ee_network_tls"
    case .cancelled: return "e2ee_network_cancelled"
    default: return "e2ee_network_failed"
    }
  }

  private static func executeSnapshot(
    _ request: RuntimeContract.E2eeCloudParamsSnapshot
  ) async -> RuntimeContract.E2eeCloudResult {
    guard let url = snapshotURL(
      workspaceId: request.workspaceId,
      stateDigest: request.stateDigest,
      target: request.target,
      chunkIndex: request.chunkIndex
    ) else {
      return .init(ok: false, status: 400, errorCode: "e2ee_invalid_snapshot_request")
    }
    guard let token = try? AuthKeychain.read(), !token.isEmpty else {
      return .init(ok: false, status: 401, errorCode: "unauthenticated")
    }
    var urlRequest = URLRequest(url: url, timeoutInterval: 30)
    urlRequest.httpMethod = "GET"
    urlRequest.cachePolicy = URLRequest.CachePolicy.reloadIgnoringLocalCacheData
    urlRequest.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    if let credential = request.credential, !credential.isEmpty {
      urlRequest.setValue(credential, forHTTPHeaderField: "x-lody-e2ee-credential")
    }
    let maxBytes = request.target == .manifest ? maxSnapshotManifestBytes : maxSnapshotChunkBytes
    do {
      let (data, response) = try await ConvexCloud.noRedirectSession.data(for: urlRequest)
      guard (try? AuthKeychain.read()) == token else {
        return .init(ok: false, status: 401, errorCode: "credential_changed")
      }
      guard let http = response as? HTTPURLResponse else {
        return .init(ok: false, errorCode: "invalid_response")
      }
      let encoding = http.value(forHTTPHeaderField: "Content-Encoding")
      let contentLength = http.value(forHTTPHeaderField: "Content-Length").flatMap(Int.init)
      guard http.statusCode == 200 else {
        let code = ConvexCloud.extractErrorCode(from: data) ?? "http_\(http.statusCode)"
        return .init(ok: false, status: http.statusCode, errorCode: code)
      }
      if let encoding, !encoding.isEmpty, encoding.lowercased() != "identity" {
        return .init(ok: false, status: 200, contentEncoding: encoding, errorCode: "encoded")
      }
      guard data.count <= maxBytes else {
        return .init(ok: false, status: 200, contentLength: contentLength, errorCode: "oversize")
      }
      return .init(
        ok: true,
        status: 200,
        bodyBase64: data.base64EncodedString(),
        contentLength: contentLength ?? data.count,
        contentEncoding: encoding
      )
    } catch {
      return .init(ok: false, errorCode: "unavailable")
    }
  }
}
