import UIKit

enum FileRead: Equatable {
  case ok(handle: String)
  case failed(code: String)
}

@MainActor
struct FileContentService {
  var read: @MainActor (_ sessionId: String, _ path: String) async throws -> FileRead
  var readResource: @MainActor (_ sessionId: String, _ path: String, _ maxBytes: Int) async throws -> FileRead
  var quickLook: @MainActor (_ sessionId: String, _ path: String, _ from: UIViewController) async -> Bool

  nonisolated init(
    read: @escaping @MainActor (_ sessionId: String, _ path: String) async throws -> FileRead,
    quickLook: @escaping @MainActor (_ sessionId: String, _ path: String, _ from: UIViewController) async -> Bool
  ) {
    self.read = read
    self.readResource = { sessionId, path, _ in
      try await read(sessionId, path)
    }
    self.quickLook = quickLook
  }

  nonisolated init(
    read: @escaping @MainActor (_ sessionId: String, _ path: String) async throws -> FileRead,
    readResource: @escaping @MainActor (_ sessionId: String, _ path: String, _ maxBytes: Int) async throws -> FileRead,
    quickLook: @escaping @MainActor (_ sessionId: String, _ path: String, _ from: UIViewController) async -> Bool
  ) {
    self.read = read
    self.readResource = readResource
    self.quickLook = quickLook
  }

  func loadResource(sessionId: String, path: String, maxBytes: Int) async throws -> FileRead {
    try await readResource(sessionId, path, maxBytes)
  }

  static let live = FileContentService(
    read: { sessionId, path in
      let runtime = try DataRuntime.requireCurrent()
      return try await FilePreview.readContent(sessionId: sessionId, path: path, runtime: runtime)
    },
    readResource: { sessionId, path, maxBytes in
      let runtime = try DataRuntime.requireCurrent()
      return try await FilePreview.readContent(sessionId: sessionId, path: path, maxBytes: maxBytes, runtime: runtime)
    },
    quickLook: { sessionId, path, controller in
      guard let runtime = DataRuntime.current else { return false }
      return await FilePreview.open(sessionId: sessionId, path: path, line: 0, runtime: runtime, from: controller)
    }
  )

  static func parse(_ json: String) -> FileRead {
    let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
    if object["status"] as? String == "ok", let handle = object["handle"] as? String { return .ok(handle: handle) }
    return .failed(code: object["code"] as? String ?? "read_failed")
  }
}
