import Foundation
import LodyCore

/// A piece of composer text: plain prose, or an atomic reference chip carrying display label,
/// wire token sent to the runtime, and optional portable copy text.
enum ChatComposerSegment: Equatable {
  case plain(String)
  case reference(display: String, wire: String, copy: String? = nil)

  var text: String {
    switch self {
    case .plain(let value), .reference(let value, _, _):
      return value
    }
  }
}

/// A Role as its chip shows it: emoji and name (web `applyAgentRoleEmojiChip`).
struct ChatRoleLabel: Equatable {
  let emoji: String
  let name: String
  var roleName: String? = nil
  var text: String {
    let mark = emoji.isEmpty ? "🪼" : emoji
    return [mark, name].filter { !$0.isEmpty }.joined(separator: " ")
  }
}

/// Choosing a prompt shortcut writes its body into the composer, as web's
/// `prepareShortcutSelection`: the prompt text, with each of its references as a chip carrying
/// the token the runtime expands at send (files `@path`, skills `$name`, Roles `@role:<id>`
/// shown as emoji + name, issues and pull requests `#number`).
enum ChatShortcutInsertion {
  static func segments(
    prompt: String, mentions: [RuntimeContract.PromptShortcutMention], role: (String) -> ChatRoleLabel?
  ) -> [ChatComposerSegment] {
    let text = prompt as NSString
    var result: [ChatComposerSegment] = []
    var cursor = 0
    for mention in mentions.sorted(by: { $0.start < $1.start }) {
      // Offsets are UTF-16, as web's string indices; skip anything out of order or bounds.
      guard mention.start >= cursor, mention.end > mention.start, mention.end <= text.length else { continue }
      if mention.start > cursor {
        result.append(.plain(text.substring(with: NSRange(location: cursor, length: mention.start - cursor))))
      }
      let label = text.substring(with: NSRange(location: mention.start, length: mention.end - mention.start))
      result.append(chip(mention.target, label: label, role: role))
      cursor = mention.end
    }
    if cursor < text.length { result.append(.plain(text.substring(from: cursor))) }
    return result
  }

  private static func chip(_ target: RuntimeContract.PromptShortcutTarget, label: String, role: (String) -> ChatRoleLabel?) -> ChatComposerSegment {
    switch target {
    case .file(let file):
      let token = "@" + file.path
      return .reference(display: token, wire: token)
    case .skill(let skill):
      let name = label.hasPrefix("$") ? label : "$" + label
      let copyText = skill.path.isEmpty ? nil : ChatReferenceCopy.skillPrompt(token: name, path: skill.path)
      return .reference(display: name, wire: name, copy: copyText)
    case .agentRole(let value):
      let token = "@role:" + value.agentRoleId
      let resolved = role(value.agentRoleId)
      let shown = resolved?.text ?? label
      let roleName = resolved?.roleName ?? resolved?.name ?? ChatReferenceCopy.stripRoleEmoji(label)
      let copyText = ChatReferenceCopy.rolePrompt(
        name: roleName.isEmpty ? value.agentRoleId : roleName,
        target: value.agentRoleId
      )
      return .reference(display: shown, wire: token, copy: copyText)
    case .issue(let issue):
      let token = "#\(issue.number)"
      return .reference(display: token, wire: token)
    case .pullRequest(let pull):
      let token = "#\(pull.number)"
      return .reference(display: token, wire: token)
    }
  }
}

/// Parses expanded Skill, Session, and Agent Role prompts (from copied user bubbles or notes)
/// back into composer mention segments while keeping code fences and inline code literal.
enum ChatExpandedReferenceParser {
  private static let expandedRegex: NSRegularExpression? = {
    let pattern = [
      ChatReferenceCopy.codeBlockPattern,
      ChatReferenceCopy.skillWirePattern,
      ChatReferenceCopy.sessionWirePattern,
      ChatReferenceCopy.roleWirePattern,
    ].joined(separator: "|")
    return try? NSRegularExpression(pattern: pattern, options: [])
  }()

  private static let roleOnlyRegex = try? NSRegularExpression(
    pattern: "^\(ChatReferenceCopy.roleWirePattern)$",
    options: []
  )

  static func roleKey(id: String, machineId: String?) -> String {
    if let machineId, !machineId.isEmpty { return "\(id)@\(machineId)" }
    return id
  }

  static func roleInfo(from token: String) -> (id: String, machineId: String?, name: String)? {
    guard let regex = roleOnlyRegex else { return nil }
    let ns = token as NSString
    guard let match = regex.firstMatch(in: token, range: NSRange(location: 0, length: ns.length)),
          match.range(at: 1).location != NSNotFound,
          match.range(at: 2).location != NSNotFound else { return nil }
    let name = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces)
    let id = ns.substring(with: match.range(at: 2))
    let machineId = match.range(at: 3).location == NSNotFound ? nil : ns.substring(with: match.range(at: 3))
    guard !id.isEmpty, !name.isEmpty else { return nil }
    return (id, machineId, name)
  }

  static func parse(
    _ text: String,
    roleEmoji: (String, String?) -> String? = { _, _ in nil }
  ) -> [ChatComposerSegment]? {
    guard text.contains("[Skill Path](")
      || text.contains("](lody://session/")
      || text.contains("[Agent Role: "),
      let regex = expandedRegex else { return nil }
    let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
    let ns = normalized as NSString
    let matches = regex.matches(in: normalized, range: NSRange(location: 0, length: ns.length))
    guard !matches.isEmpty else { return nil }

    var segments: [ChatComposerSegment] = []
    var plainBuffer = ""
    var cursor = 0
    var foundReference = false

    func flushPlain() {
      guard !plainBuffer.isEmpty else { return }
      segments.append(.plain(plainBuffer))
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
        segments.append(.reference(display: "$" + skillToken, wire: raw, copy: raw))
        foundReference = true
      } else if match.range(at: 3).location != NSNotFound, match.range(at: 4).location != NSNotFound {
        let title = ChatReferenceCopy.unescapeMarkdown(ns.substring(with: match.range(at: 3)))
        flushPlain()
        segments.append(.reference(display: "@" + title, wire: raw, copy: raw))
        foundReference = true
      } else if match.range(at: 5).location != NSNotFound, match.range(at: 6).location != NSNotFound {
        let roleName = ns.substring(with: match.range(at: 5)).trimmingCharacters(in: .whitespaces)
        let roleId = ns.substring(with: match.range(at: 6))
        let machineId = match.range(at: 7).location == NSNotFound ? nil : ns.substring(with: match.range(at: 7))
        let emoji = roleEmoji(roleId, machineId).flatMap { $0.isEmpty ? nil : $0 } ?? "🪼"
        flushPlain()
        segments.append(.reference(display: "\(emoji) \(roleName)", wire: raw, copy: raw))
        foundReference = true
      } else {
        plainBuffer += raw
      }
      cursor = NSMaxRange(fullRange)
    }

    guard foundReference else { return nil }
    if cursor < ns.length {
      plainBuffer += ns.substring(from: cursor)
    }
    flushPlain()
    return segments
  }
}
