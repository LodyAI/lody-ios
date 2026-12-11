import Foundation

@MainActor
enum MachinePairingCloud {
  static func service(userId: String, workspaceId: String) -> MachinePairingService {
    // Keep each request bound to the account that opened the guide, including cleanup
    // after dismissal. A different account's credential must never adopt the request.
    let credential = try? AuthKeychain.read()
    return MachinePairingService(
      create: {
        guard let credential, !credential.isEmpty, try AuthKeychain.read() == credential,
              let account = AuthSession.shared.snapshot.account, account.user.id == userId,
              account.workspaces.first(where: { $0.id == workspaceId })?.resolvedMode == .plaintext else {
          throw ConvexCloud.failure(code: 401, message: "machine_pairing_unavailable")
        }
        let (data, status) = try await ConvexCloud.requestData(
          "\(BackendEnvironment.site)/api/cli/machine-pairing/create",
          token: credential, body: ["workspaceId": workspaceId]
        )
        guard (200..<300).contains(status) else {
          throw ConvexCloud.failure(code: status, message: "machine_pairing_create_failed")
        }
        return try decoder().decode(MachinePairingService.Created.self, from: data)
      },
      status: { id in
        guard let credential else { throw ConvexCloud.failure(code: 401, message: "unauthenticated") }
        let reply = try await ConvexCloud.callRaw(
          "query", path: "machinePairing:getRequest", args: ["requestId": id], expectedCredential: credential
        )
        guard reply.ok, let data = reply.valueJSON else {
          throw ConvexCloud.failure(code: reply.status, message: "machine_pairing_status_failed")
        }
        return try decoder().decode(MachinePairingService.Request?.self, from: data)
      },
      cancel: { id in
        guard let credential else { return }
        _ = try? await ConvexCloud.callRaw(
          "mutation", path: "machinePairing:cancelRequest", args: ["requestId": id], expectedCredential: credential
        )
      }
    )
  }

  private static func decoder() -> JSONDecoder {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .millisecondsSince1970
    return decoder
  }
}
