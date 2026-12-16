import Foundation
import LodyCore

struct EditMessageScope: Encodable {
  let sessionId: String
  let expectedUserTurnId: String
  var action = "read"
  var id: String?
}

struct EditMessageDraft: Decodable {
  struct Attachment: Codable {
    let id: String
    let name: String
    let uri: String
    let kind: String
  }
  let state: String
  /// The main text; the message's quotes, when it has any, are restored as `quotes` cards.
  let text: String
  var quotes: [ChatMessageQuote]? = nil
  let attachments: [Attachment]
}

struct EditMessageSubmission: Codable {
  let id: String
  let text: String
  let attachments: [EditMessageDraft.Attachment]
  var quotes: [ChatMessageQuote]? = nil

  func payload(scope: EditMessageScope, originals: Set<String>) throws -> String {
    struct Request: Encodable {
      let action = "send"
      let sessionId: String
      let expectedUserTurnId: String
      let id: String
      let text: String
      let retainedIds: [String]
      let attachments: [EditMessageDraft.Attachment]
      let quotes: [ChatMessageQuote]?
    }
    return String(decoding: try JSONEncoder().encode(Request(
      sessionId: scope.sessionId, expectedUserTurnId: scope.expectedUserTurnId, id: id, text: text,
      retainedIds: attachments.filter { originals.contains($0.id) }.map(\.id),
      attachments: attachments.filter { !originals.contains($0.id) },
      quotes: quotes?.isEmpty == false ? quotes : nil
    )), as: UTF8.self)
  }
}

@MainActor
struct EditMessageService {
  var prepare: @MainActor (EditMessageScope) async throws -> EditMessageDraft
  var send: @MainActor (EditMessageScope, EditMessageSubmission, Set<String>) async throws -> RuntimeContract.EditSessionResult
  var read: @MainActor (EditMessageScope) async throws -> RuntimeContract.EditSessionResult

  static let live = Self(
    prepare: { scope in
      let runtime = try Self.runtime(scope)
      let payload = String(decoding: try JSONEncoder().encode(scope), as: UTF8.self)
      return try await runtime.prepareSessionEdit(payload)
    },
    send: { scope, submission, originals in
      let runtime = try Self.runtime(scope)
      let payload = try submission.payload(scope: scope, originals: originals)
      return try await runtime.sendEdit(payload)
    },
    read: { scope in
      let runtime = try Self.runtime(scope)
      let payload = String(decoding: try JSONEncoder().encode(scope), as: UTF8.self)
      return try await runtime.readEdit(payload)
    }
  )

  private static func runtime(_ scope: EditMessageScope) throws -> DataRuntime {
    guard let runtime = DataRuntime.current, runtime.sessionId == scope.sessionId else { throw OutboxError.scopeExpired }
    return runtime
  }
}
