import LodyCore
import Foundation

extension DataRuntime {
  func readFile(_ payload: String) async throws -> String {
    typealias Call = RuntimeContract.Calls.ReadFile
    let params = try decodeParams(Call.self, request(payload, openSession: true))
    guard activeBackend.callsReady else { throw Self.notReady }
    let result = try await perform(Call.self, params)
    guard case .ok(let file) = result else { return try RuntimeJSON.string(result) }

    // Keep bodies in ContentStore. Only metadata and a handle cross into UI state.
    let binary = file.kind == .binary
    let body: Data
    if binary {
      guard let decoded = Data(base64Encoded: file.base64 ?? "") else { return try RuntimeJSON.string(result) }
      body = decoded
    } else {
      body = Data((file.text ?? "").utf8)
    }
    let kind = ContentStore.classify(path: file.path, binary: binary, mimeType: file.mimeType)
    let handle = ContentStore.shared.put(StoredContent(data: body, kind: kind, path: file.path, session: params.sessionId, mimeType: file.mimeType))
    var metadata: [String: Any] = ["status": "ok", "path": file.path, "kind": kind, "bytes": file.bytes, "handle": handle]
    metadata["mimeType"] = file.mimeType
    return String(decoding: try JSONSerialization.data(withJSONObject: metadata), as: UTF8.self)
  }

  func readFileChunk(sessionId: String, path: String, offset: Int, revision: String? = nil) async throws -> RuntimeContract.FileChunk {
    guard sessionId == self.sessionId else {
      throw DataRuntime.notReady
    }
    return try await perform(
      RuntimeContract.Calls.ReadFileChunk.self,
      RuntimeContract.ReadFileChunkParams(sessionId: sessionId, path: path, offset: offset, revision: revision)
    )
  }
}
