import Foundation

/// Local visual state uses the dispatch ID, so authoritative history takes its place.
struct ChatAttachmentUploadProgress: Decodable, Equatable {
  let phase: String
  let percent: Int?
}

/// A chip in message text as a UTF-16 range. Lives here because the Share Extension compiles this file
/// without the transcript sources.
struct ChatTextReference: Decodable, Equatable {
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
  }
  let id: String
  let text: String
  let attachments: [Attachment]
  let status: String
  var displayText: String? = nil
  /// Portable expanded copy text for the pending bubble (Skill paths, session links, Roles).
  var copyText: String? = nil
  /// The composer's chips as ranges of `displayText`.
  var references: [ChatTextReference]? = nil
  var startedAt: Double? = nil
  var failed: Bool? = nil
  var reconnect: Bool? = nil
  var queue: Bool? = nil
  var guide: Bool? = nil
  var phase: String? = nil
  var rpcAccepted: Bool? = nil
  var reconciling: Bool? = nil
  var uploadProgress: [String: ChatAttachmentUploadProgress]? = nil
  /// The composer's quote cards, sent after the text (`ChatMessageQuote`).
  var quotes: [ChatMessageQuote]? = nil
}

/// Portable reference text matching `cloud-runtime` `mentionPrompt` (`mention-expansion.ts`).
/// Lives here because the Share Extension and standalone chat kits compile this file.
enum ChatReferenceCopy {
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
          result += slice
        }
      } else {
        result += slice
      }
      cursor = reference.end
    }
    result += ns.substring(from: cursor)
    return result
  }

  /// True when pasted Markdown carries Lody's expanded reference or quote wire syntax,
  /// which `MarkdownImporter` would otherwise unescape or turn into a broken link node.
  static func containsExpandedReference(_ text: String) -> Bool {
    text.contains("[Skill Path](")
      || text.contains("](lody://session/")
      || text.contains("[Agent Role: ")
      || text.contains("<message-quote>")
      || text.contains("@\"")
  }

  struct ParsedPart: Equatable {
    let text: String
    let token: String?
    let copyText: String?
    let roleId: String?
    let roleName: String?
  }

  private static let expandedReferenceRegex: NSRegularExpression? = {
    let pattern = [
      #"```[\s\S]*?(?:```|$)"#,
      #"~~~[\s\S]*?(?:~~~|$)"#,
      #"`+[^`\n]*`+"#,
      #"(?<!\S)use \/([^\s]+) \[Skill Path\]\(((?:\\.|[^\\)\n])+)\)"#,
      #"\[@((?:\\.|[^\]\\\n])*)\]\(lody:\/\/session\/([^)\s]+)\)"#,
      #"\[Agent Role: ([^\n\]]+?)\s*\(agentRoleId: ([^)\s]+)(?:, agentRoleMachineId: ([^)\s]+))?\)\]"#,
    ].joined(separator: "|")
    return try? NSRegularExpression(pattern: pattern, options: [])
  }()

  private static let roleOnlyRegex = try? NSRegularExpression(
    pattern: #"^\[Agent Role: ([^\n\]]+?)\s*\(agentRoleId: ([^)\s]+)(?:, agentRoleMachineId: ([^)\s]+))?\)\]$"#,
    options: []
  )

  private static func unescapeMarkdown(_ text: String) -> String {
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

  /// Extracts `(id, name)` from an expanded `[Agent Role: <name> (agentRoleId: <id>...)]` wire token.
  static func expandedRoleInfo(from token: String) -> (id: String, name: String)? {
    guard let regex = roleOnlyRegex else { return nil }
    let ns = token as NSString
    guard let match = regex.firstMatch(in: token, range: NSRange(location: 0, length: ns.length)),
          match.range(at: 1).location != NSNotFound,
          match.range(at: 2).location != NSNotFound else { return nil }
    let name = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces)
    let id = ns.substring(with: match.range(at: 2))
    guard !id.isEmpty, !name.isEmpty else { return nil }
    return (id, name)
  }

  /// Parses pasted text containing Lody's expanded Skill, Session, or Agent Role references
  /// back into display chip parts while keeping code fences/inline code literal.
  /// Returns `nil` when no expanded references appear outside code.
  static func parseExpandedReferences(_ text: String, roleEmojis: [String: String] = [:]) -> [ParsedPart]? {
    guard text.contains("[Skill Path](")
      || text.contains("](lody://session/")
      || text.contains("[Agent Role: "),
      let regex = expandedReferenceRegex else { return nil }
    let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
    let ns = normalized as NSString
    let matches = regex.matches(in: normalized, range: NSRange(location: 0, length: ns.length))
    guard !matches.isEmpty else { return nil }

    var parts: [ParsedPart] = []
    var plainBuffer = ""
    var cursor = 0
    var foundReference = false

    func flushPlain() {
      guard !plainBuffer.isEmpty else { return }
      parts.append(ParsedPart(text: plainBuffer, token: nil, copyText: nil, roleId: nil, roleName: nil))
      plainBuffer = ""
    }

    for match in matches {
      let fullRange = match.range
      if fullRange.location > cursor {
        plainBuffer += ns.substring(with: NSRange(location: cursor, length: fullRange.location - cursor))
      }
      let raw = ns.substring(with: fullRange)
      if match.range(at: 1).location != NSNotFound {
        let skillToken = ns.substring(with: match.range(at: 1))
        flushPlain()
        parts.append(ParsedPart(text: "$" + skillToken, token: raw, copyText: raw, roleId: nil, roleName: nil))
        foundReference = true
      } else if match.range(at: 3).location != NSNotFound, match.range(at: 4).location != NSNotFound {
        let escapedTitle = ns.substring(with: match.range(at: 3))
        let title = unescapeMarkdown(escapedTitle)
        flushPlain()
        parts.append(ParsedPart(text: "@" + title, token: raw, copyText: raw, roleId: nil, roleName: nil))
        foundReference = true
      } else if match.range(at: 5).location != NSNotFound, match.range(at: 6).location != NSNotFound {
        let roleName = ns.substring(with: match.range(at: 5)).trimmingCharacters(in: .whitespaces)
        let roleId = ns.substring(with: match.range(at: 6))
        let emoji = roleEmojis[roleId].flatMap { $0.isEmpty ? nil : $0 } ?? "🪼"
        flushPlain()
        parts.append(ParsedPart(
          text: "\(emoji) \(roleName)",
          token: raw,
          copyText: raw,
          roleId: roleId,
          roleName: roleName
        ))
        foundReference = true
      } else {
        // Code fence or inline code span: keep literal.
        plainBuffer += raw
      }
      cursor = NSMaxRange(fullRange)
    }

    guard foundReference else { return nil }
    if cursor < ns.length {
      plainBuffer += ns.substring(from: cursor)
    }
    flushPlain()
    return parts
  }
}
