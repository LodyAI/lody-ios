import Foundation

/// Local visual state uses the dispatch ID, so authoritative history takes its place.
struct ChatAttachmentUploadProgress: Decodable, Equatable {
  let phase: String
  let percent: Int?
}

/// A chip in message text as a UTF-16 range. Lives here because the Share Extension compiles this file
/// without the transcript sources.
struct ChatTextReference: Codable, Equatable {
  var start: Int
  var end: Int
  let kind: String
  let target: String?
  /// `message_quote` only: the quoted snapshot this range shows (runtime `presentMessageText`).
  var quote: String? = nil
}

struct ChatPendingSend: Decodable {
  struct Attachment: Decodable {
    let id: String
    let name: String
    let uri: String
    let kind: String
    var queued: QueuedMessageAttachment? = nil
  }
  let id: String
  let text: String
  let attachments: [Attachment]
  var status: String
  var displayText: String? = nil
  /// Portable expanded copy text for the pending bubble (Skill paths, session links, Roles).
  var copyText: String? = nil
  /// The composer's chips as ranges of `displayText`.
  var references: [ChatTextReference]? = nil
  var startedAt: Double? = nil
  var acceptedAt: Double? = nil
  var failed: Bool? = nil
  var reconnect: Bool? = nil
  var queue: Bool? = nil
  var guide: Bool? = nil
  var steerDelivery: String? = nil
  var reasonCode: String? = nil
  var phase: String? = nil
  var creating: Bool? = nil
  var primary: Bool? = nil
  var awaitingTranscript: Bool? = nil
  var inputRevision: String? = nil
  var inputUserId: String? = nil
  var steerTarget: String? = nil
  var uploadedAttachments: [QueuedMessageAttachment]? = nil
  var editInputId: String? = nil
  var editRevision: String? = nil
  var queueSourceRevision: String? = nil
  var queueSourceId: String? = nil
  var queueSourceCid: String? = nil
  var handoffBlocked: Bool? = nil
  var rpcAccepted: Bool? = nil
  var reconciling: Bool? = nil
  var uploadProgress: [String: ChatAttachmentUploadProgress]? = nil
  /// The composer's quote cards, sent after the text (`ChatMessageQuote`).
  var quotes: [ChatMessageQuote]? = nil

  /// Matches web `@lody/components` / `session-live-status.ts` `UNSTARTED_TRAILING_USER_TURN_TIMEOUT_MS`.
  static let optimisticWorkingWindowMs: Double = 30_000

  /// Single source of truth for anchoring optimistic local working duration (prefers `acceptedAt`, falls back to `startedAt`).
  static func optimisticWorkingAnchor(acceptedAt: Double?, startedAt: Double?) -> Double? {
    if let acceptedAt, acceptedAt.isFinite { return acceptedAt }
    if let startedAt, startedAt.isFinite { return startedAt }
    return nil
  }

  /// Wall-clock deadline (epoch ms) at which an RPC-accepted turn's local optimistic working window expires.
  static func optimisticWorkingDeadline(
    phase: String?,
    rpcAccepted: Bool?,
    acceptedAt: Double?,
    startedAt: Double?
  ) -> Double? {
    guard phase == "accepted", rpcAccepted != false,
          let anchor = optimisticWorkingAnchor(acceptedAt: acceptedAt, startedAt: startedAt) else { return nil }
    return anchor + optimisticWorkingWindowMs
  }

  /// True once the Outbox record has left the local sending phase so the composer draft is no longer held.
  /// Shared with `OutboxRecord.releasesComposer` (Share Extension compiles this file standalone).
  static func releasesComposer(phase: String?, guide: Bool?) -> Bool {
    phase == "accepted" || phase == "queued" || (guide == true && (phase == "uploaded" || phase == "unknown"))
  }

  var releasesComposer: Bool {
    reasonCode == "delivery_unknown" || Self.releasesComposer(phase: phase, guide: guide)
  }

  /// A stalled handoff can finish the original storage operations. The
  /// provider verdict itself is always checked without replaying a Steer.
  var isRecoverable: Bool {
    if handoffBlocked == true { return true }
    guard creating != true, ["unknown", "uploaded"].contains(phase ?? "") else { return false }
    return guide != true || phase == "unknown" || steerDelivery == "unknown" || steerDelivery == "rejected"
  }

  func isOptimisticallyWorking(now: Double = Date().timeIntervalSince1970 * 1000) -> Bool {
    guard now.isFinite,
          let deadline = Self.optimisticWorkingDeadline(
            phase: phase,
            rpcAccepted: rpcAccepted,
            acceptedAt: acceptedAt,
            startedAt: startedAt
          ) else { return false }
    return now < deadline && deadline - now <= Self.optimisticWorkingWindowMs
  }
}

/// Portable reference text matching `cloud-runtime` `mentionPrompt` (`protocol/message-references.ts`).
/// Lives here because the Share Extension and standalone transcript checks compile this file
/// without `Lexical`, `ChatReferenceNode.swift`, or `ChatShortcutInsertion.swift`.
enum ChatReferenceCopy {
  static let codeBlockPattern = #"```[\s\S]*?(?:```|$)|~~~[\s\S]*?(?:~~~|$)|`+[^`\n]*`+"#
  static let skillWirePattern = #"(?<!\S)use \/([^\s]+) \[Skill Path\]\(((?:\\.|[^\\)\n])+)\)"#
  static let sessionWirePattern = #"\[@((?:\\.|[^\]\\\n])*)\]\(lody:\/\/session\/([^)\s]+)\)"#
  static let roleWirePattern = #"\[Agent Role: ([^\n\]]+?)\s*\(agentRoleId: ([^)\s]+)(?:, agentRoleMachineId: ([^)\s]+))?\)\]"#

  static func unescapeMarkdown(_ text: String) -> String {
    var result = ""
    result.reserveCapacity(text.count)
    var escaped = false
    for character in text {
      if escaped {
        result.append(character)
        escaped = false
      } else if character == "\\" {
        escaped = true
      } else {
        result.append(character)
      }
    }
    if escaped { result.append("\\") }
    return result
  }

  static func skillPrompt(token: String, path: String) -> String {
    let cleanToken = token.hasPrefix("$") ? String(token.dropFirst()) : token
    let destination = path
      .replacingOccurrences(of: "\\", with: "\\\\")
      .replacingOccurrences(of: ")", with: "\\)")
    return "use /\(cleanToken) [Skill Path](\(destination))"
  }

  static func sessionPrompt(title: String, sessionId: String) -> String {
    let cleanTitle = title.hasPrefix("@") ? String(title.dropFirst()) : title
    let escaped = cleanTitle
      .replacingOccurrences(of: "\\", with: "\\\\")
      .replacingOccurrences(of: "]", with: "\\]")
    return "[@\(escaped)](lody://session/\(sessionId))"
  }

  static func rolePrompt(name: String, target: String) -> String {
    let parts = target.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
    let id = String(parts[0])
    let machineId = parts.count > 1 ? String(parts[1]) : ""
    if !machineId.isEmpty {
      return "[Agent Role: \(name) (agentRoleId: \(id), agentRoleMachineId: \(machineId))]"
    }
    return "[Agent Role: \(name) (agentRoleId: \(id))]"
  }

  static func stripRoleEmoji(_ label: String) -> String {
    guard let space = label.firstIndex(of: " ") else { return label }
    let prefix = label[..<space]
    let rest = label[label.index(after: space)...].trimmingCharacters(in: .whitespaces)
    guard !prefix.isEmpty, !rest.isEmpty else { return label }
    let isEmojiPrefix = prefix.unicodeScalars.allSatisfy { scalar in
      !(scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || scalar == "@"))
    }
    return isEmojiPrefix ? rest : label
  }

  static func derivedCopyText(token: String, label: String) -> String {
    if token.hasPrefix("@session:") {
      let sessionId = String(token.dropFirst("@session:".count))
      guard !sessionId.isEmpty else { return token }
      let title = label == token ? sessionId : label
      return sessionPrompt(title: title, sessionId: sessionId)
    }
    if token.hasPrefix("@role:") {
      let target = String(token.dropFirst("@role:".count))
      guard !target.isEmpty else { return token }
      let id = String(target.split(separator: "@", maxSplits: 1)[0])
      let name = label == token ? id : stripRoleEmoji(label)
      return rolePrompt(name: name.isEmpty ? id : name, target: target)
    }
    return token
  }

  /// Fallback reconstruction when an older cached `ChatItem` carries `references` without `copyText`.
  static func reconstruct(text: String, references: [ChatTextReference]) -> String {
    guard !references.isEmpty else { return text }
    let ns = text as NSString
    var result = ""
    var cursor = 0
    for reference in references.sorted(by: { $0.start < $1.start }) {
      guard reference.start >= cursor, reference.end > reference.start, reference.end <= ns.length else { continue }
      result += ns.substring(with: NSRange(location: cursor, length: reference.start - cursor))
      let slice = ns.substring(with: NSRange(location: reference.start, length: reference.end - reference.start))
      if reference.kind == "message_quote", let quote = reference.quote {
        result += ChatMessageQuote.wireFormat(quote)
      } else if reference.kind == "skill", let target = reference.target, !target.isEmpty {
        result += skillPrompt(token: slice, path: target)
      } else if reference.kind == "session", let target = reference.target, !target.isEmpty {
        result += sessionPrompt(title: slice, sessionId: target)
      } else if reference.kind == "agent_role", let target = reference.target, !target.isEmpty {
        let name = stripRoleEmoji(slice)
        let id = String(target.split(separator: "@", maxSplits: 1)[0])
        result += rolePrompt(name: name.isEmpty ? id : name, target: target)
      } else if (reference.kind == "file" || reference.kind == "dir"), let target = reference.target, !target.isEmpty {
        if target.rangeOfCharacter(from: .whitespacesAndNewlines) != nil || target.contains("\"") {
          let escaped = target
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
          result += "@\"\(escaped)\""
        } else {
          result += "@" + target
        }
      } else {
        result += slice
      }
      cursor = reference.end
    }
    result += ns.substring(from: cursor)
    return result
  }
}
