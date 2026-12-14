import ChatKit
import LodyCore
import UIKit

struct ChatMentionItem: Decodable, Equatable {
  let path: String
  let name: String
  let kind: String
  let subtitle: String
  var insertText: String?
  /// A Role's emoji: it leads the row instead of a symbol (as the run-config Role row).
  var emoji: String?
  /// A prompt shortcut's listed revision; a body read ahead belongs to exactly this revision.
  var revision: String?

  /// Folders browse with the files; prompt shortcuts (the runtime lists them with the agent's
  /// commands, inserting `/shortcut:<slug>`) are their own category, as web's mention menu.
  var category: String {
    if kind == "directory" { return "file" }
    if kind == "cmd", (insertText ?? "").hasPrefix("/shortcut:") { return "shortcut" }
    return kind
  }
  /// Whether a trigger's scope includes this item: `/` offers shortcuts and commands (web).
  func inScope(_ scoped: String?) -> Bool {
    guard let scoped else { return true }
    return category == scoped || (scoped == "cmd" && category == "shortcut")
  }
  /// Root order: Agent Roles and prompt shortcuts lead, then the rest (agent commands last).
  static let categories = ["role", "shortcut", "file", "skill", "session", "issue", "pr", "cmd"]
  static let labels = ["file": "files", "skill": "skills", "session": "sessions", "role": "roles", "issue": "issues", "pr": "prs", "shortcut": "shortcuts", "cmd": "commands"]
  static let glyphs = ["file": "doc.text", "directory": "folder", "skill": "sparkles", "session": "bubble.left.and.bubble.right", "role": "person.crop.rectangle", "issue": "exclamationmark.circle", "pr": "arrow.triangle.branch", "shortcut": "bolt", "cmd": "command"]

  /// An emoji as a list image (drawn in its own colours, never tinted).
  static func emojiImage(_ emoji: String, size: CGFloat) -> UIImage {
    let font = UIFont.systemFont(ofSize: size * 0.85)
    let image = UIGraphicsImageRenderer(size: CGSize(width: size, height: size)).image { _ in
      let text = emoji as NSString
      let bounds = text.size(withAttributes: [.font: font])
      text.draw(at: CGPoint(x: (size - bounds.width) / 2, y: (size - bounds.height) / 2), withAttributes: [.font: font])
    }
    return image.withRenderingMode(.alwaysOriginal)
  }

  func matches(_ query: String) -> Bool {
    guard let prepared = ChatMentionMatcher.prepare(query) else { return true }
    return ChatMentionMatcher.rank(fields: searchFields, query: prepared) != nil
  }

  func matchRank(for query: String) -> ChatMentionMatcher.Rank? {
    guard let prepared = ChatMentionMatcher.prepare(query) else { return nil }
    return ChatMentionMatcher.rank(fields: searchFields, query: prepared)
  }

  /// Filters and ranks items for a non-empty query, preserving input order when the query is empty
  /// or when two items tie on match relevance.
  static func ranked(_ items: [ChatMentionItem], query: String) -> [ChatMentionItem] {
    ChatMentionMatcher.rank(items, query: query) { $0.searchFields }
  }

  private var searchFields: ChatMentionMatcher.Fields {
    var primary: [String] = []
    var secondaryPrimary: [String] = []
    var pathFields: [String] = []
    var subtitleFields: [String] = []
    var fallbackFields: [String] = []

    func appendUnique(_ value: String?, to list: inout [String]) {
      guard let value, !value.isEmpty, !list.contains(value) else { return }
      list.append(value)
    }

    switch category {
    case "shortcut":
      let token = insertText ?? name
      if token.hasPrefix("/shortcut:") {
        appendUnique(String(token.dropFirst("/shortcut:".count)), to: &primary)
      }
      if name.hasPrefix("/") {
        appendUnique(String(name.dropFirst()), to: &primary)
      }
      appendUnique(name, to: &primary)
      appendUnique(insertText, to: &primary)
      // A prompt shortcut's subtitle holds its human display name (`entry.name`), not long prose.
      appendUnique(subtitle, to: &secondaryPrimary)
      appendUnique(path, to: &fallbackFields)
    case "file":
      let leaf = (path as NSString).lastPathComponent
      appendUnique(leaf, to: &primary)
      appendUnique(name, to: &primary)
      appendUnique(path, to: &pathFields)
      appendUnique(subtitle, to: &subtitleFields)
    case "skill", "cmd":
      appendUnique(name, to: &primary)
      if let token = insertText {
        let stripped = String(token.drop(while: { $0 == "$" || $0 == "/" || $0 == "@" }))
        appendUnique(stripped, to: &secondaryPrimary)
        appendUnique(token, to: &secondaryPrimary)
      }
      appendUnique(subtitle, to: &subtitleFields)
      appendUnique(path, to: &fallbackFields)
    case "issue", "pr":
      appendUnique(name, to: &primary)
      if let token = insertText {
        appendUnique(token, to: &secondaryPrimary)
        if token.hasPrefix("#") {
          appendUnique(String(token.dropFirst()), to: &secondaryPrimary)
        }
      }
      appendUnique(subtitle, to: &subtitleFields)
      appendUnique(path, to: &fallbackFields)
    default:
      appendUnique(name, to: &primary)
      appendUnique(subtitle, to: &subtitleFields)
      appendUnique(path, to: &fallbackFields)
    }

    return ChatMentionMatcher.Fields(
      primary: primary,
      secondaryPrimary: secondaryPrimary,
      path: pathFields,
      subtitle: subtitleFields,
      fallback: fallbackFields
    )
  }

  var content: UIListContentConfiguration {
    var content = UIListContentConfiguration.subtitleCell()
    content.text = name
    content.secondaryText = subtitle
    content.textProperties.font = .dynamic(of: 16, weight: .medium)
    content.secondaryTextProperties.font = .dynamic(of: 13)
    content.secondaryTextProperties.color = .secondaryLabel
    content.secondaryTextProperties.numberOfLines = 1
    let glyph = Self.glyphs[kind == "category" ? path : (category == "shortcut" ? "shortcut" : kind)] ?? "doc.text"
    content.image = UIImage(systemName: glyph, withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .regular))
    if kind == "role" {
      content.image = Self.emojiImage(emoji?.isEmpty == false ? emoji! : "🪼", size: 20)
    }
    content.imageProperties.tintColor = .secondaryLabel
    content.imageProperties.maximumSize = CGSize(width: 20, height: 20)
    content.imageProperties.reservedLayoutSize = CGSize(width: 32, height: 32)
    content.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 9, leading: 14, bottom: 9, trailing: 14)
    return content
  }
}

/// Relevance-ranked matcher shared by mention filtering (`@`, `$`, `/`) and searchable pickers.
/// Prioritizes exact/prefix/word-boundary/acronym matches on names ahead of path and description
/// matches while preserving catalog order on ties and empty queries.
enum ChatMentionMatcher {
  struct Fields: Sendable {
    let primary: [String]
    let secondaryPrimary: [String]
    let path: [String]
    let subtitle: [String]
    let fallback: [String]

    init(primary: [String], secondaryPrimary: [String] = [], path: [String] = [], subtitle: [String] = [], fallback: [String] = []) {
      self.primary = primary
      self.secondaryPrimary = secondaryPrimary
      self.path = path
      self.subtitle = subtitle
      self.fallback = fallback
    }
  }

  struct Rank: Comparable, Sendable {
    /// 0 = primary name / alias, 1 = meaningful path, 2 = subtitle / description, 3 = fallback id/path.
    let fieldGroup: Int
    /// 0 = direct query match, 1 = multi-word whitespace-split token match.
    let multiToken: Int
    /// 0 = exact, 1 = prefix, 2 = wordBoundary, 3 = acronym, 4 = substring.
    let matchKind: Int
    /// 0 = primary name/slug, 1 = secondary primary alias (shortcut title, issue number, token).
    let subRank: Int
    /// Acronym tightness: 0 = consecutive from word 0, 1 = consecutive later, 2 = skipped words.
    let detail: Int

    static func < (lhs: Rank, rhs: Rank) -> Bool {
      (lhs.fieldGroup, lhs.multiToken, lhs.matchKind, lhs.subRank, lhs.detail)
        < (rhs.fieldGroup, rhs.multiToken, rhs.matchKind, rhs.subRank, rhs.detail)
    }
  }

  struct PreparedQuery: Sendable {
    let raw: String
    let unicode: [QueryToken<Character>]
    let ascii: [QueryToken<UInt8>]?
    let tokens: [PreparedQuery]
  }

  struct QueryToken<Element: Equatable & Sendable>: Sendable {
    let value: Element
    let isSeparator: Bool
  }

  private struct TargetToken<Element: Equatable> {
    let value: Element
    let isBoundary: Bool
    let isSeparator: Bool
    let wordIndex: Int
  }

  private struct FieldMatch: Comparable {
    let kind: Int
    let detail: Int

    static func < (lhs: FieldMatch, rhs: FieldMatch) -> Bool {
      (lhs.kind, lhs.detail) < (rhs.kind, rhs.detail)
    }
  }

  private struct AcronymState: Comparable {
    let startsAfterFirstWord: Int
    let skippedWords: Int
    let jumps: Int
    let firstIndex: Int
    let lastIndex: Int

    var span: Int { lastIndex - firstIndex }

    static func < (lhs: AcronymState, rhs: AcronymState) -> Bool {
      (lhs.startsAfterFirstWord, lhs.skippedWords, lhs.jumps, lhs.firstIndex, lhs.span)
        < (rhs.startsAfterFirstWord, rhs.skippedWords, rhs.jumps, rhs.firstIndex, rhs.span)
    }
  }

  private static let maxAcronymQueryLength = 64
  private static let maxAcronymTargetLength = 256

  static func prepare(_ query: String) -> PreparedQuery? {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    return prepareSingle(trimmed, splitWhitespace: true)
  }

  static func rank<Item>(_ items: [Item], query: String, fields: (Item) -> Fields) -> [Item] {
    guard let prepared = prepare(query) else { return items }
    var scored: [(item: Item, rank: Rank, index: Int)] = []
    scored.reserveCapacity(items.count)
    for (index, item) in items.enumerated() {
      if let itemRank = rank(fields: fields(item), query: prepared) {
        scored.append((item, itemRank, index))
      }
    }
    scored.sort { lhs, rhs in
      if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
      return lhs.index < rhs.index
    }
    return scored.map(\.item)
  }

  static func rank(fields: Fields, query: PreparedQuery) -> Rank? {
    var best = directRank(fields: fields, query: query)
    if query.tokens.count > 1 {
      var worstTokenRank: Rank?
      var allMatched = true
      for token in query.tokens {
        guard let tokenRank = directRank(fields: fields, query: token) else {
          allMatched = false
          break
        }
        if let current = worstTokenRank {
          if tokenRank > current { worstTokenRank = tokenRank }
        } else {
          worstTokenRank = tokenRank
        }
      }
      if allMatched, let worst = worstTokenRank {
        let combined = Rank(
          fieldGroup: worst.fieldGroup,
          multiToken: 1,
          matchKind: worst.matchKind,
          subRank: worst.subRank,
          detail: worst.detail
        )
        if let existing = best {
          if combined < existing { best = combined }
        } else {
          best = combined
        }
      }
    }
    return best
  }

  private static func directRank(fields: Fields, query: PreparedQuery) -> Rank? {
    var best: Rank?

    func consider(_ values: [String], fieldGroup: Int, subRank: Int, allowAcronym: Bool) {
      if let current = best, current.fieldGroup < fieldGroup { return }
      for value in values {
        guard let match = matchField(value, query: query, allowAcronym: allowAcronym) else { continue }
        let candidate = Rank(
          fieldGroup: fieldGroup,
          multiToken: 0,
          matchKind: match.kind,
          subRank: subRank,
          detail: match.detail
        )
        if let current = best {
          if candidate < current { best = candidate }
        } else {
          best = candidate
        }
      }
    }

    consider(fields.primary, fieldGroup: 0, subRank: 0, allowAcronym: true)
    consider(fields.secondaryPrimary, fieldGroup: 0, subRank: 1, allowAcronym: true)
    consider(fields.path, fieldGroup: 1, subRank: 0, allowAcronym: true)
    consider(fields.subtitle, fieldGroup: 2, subRank: 0, allowAcronym: false)
    consider(fields.fallback, fieldGroup: 3, subRank: 0, allowAcronym: false)
    return best
  }

  private static func prepareSingle(_ raw: String, splitWhitespace: Bool) -> PreparedQuery {
    let ascii: [QueryToken<UInt8>]?
    if raw.utf8.allSatisfy({ $0 < 128 }) {
      ascii = raw.utf8.map { byte in
        let lowered = asciiLower(byte)
        return QueryToken(value: lowered, isSeparator: !isASCIIAlphaNum(lowered))
      }
    } else {
      ascii = nil
    }
    var unicode: [QueryToken<Character>] = []
    unicode.reserveCapacity(raw.count)
    for character in raw {
      let separator = !(character.isLetter || character.isNumber)
      let folded = String(character).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
      for foldedChar in folded {
        unicode.append(QueryToken(value: foldedChar, isSeparator: separator))
      }
    }
    let tokens: [PreparedQuery]
    if splitWhitespace {
      let parts = raw.split(whereSeparator: \.isWhitespace).map(String.init)
      tokens = parts.count > 1 ? parts.map { prepareSingle($0, splitWhitespace: false) } : []
    } else {
      tokens = []
    }
    return PreparedQuery(raw: raw, unicode: unicode, ascii: ascii, tokens: tokens)
  }

  private static func matchField(_ target: String, query: PreparedQuery, allowAcronym: Bool) -> FieldMatch? {
    guard !target.isEmpty, !query.unicode.isEmpty else { return nil }
    if let queryASCII = query.ascii, target.utf8.allSatisfy({ $0 < 128 }) {
      return matchASCII(target, query: queryASCII, allowAcronym: allowAcronym)
    }
    return matchUnicode(target, query: query, allowAcronym: allowAcronym)
  }

  private static func matchASCII(_ target: String, query: [QueryToken<UInt8>], allowAcronym: Bool) -> FieldMatch? {
    let bytes = Array(target.utf8)
    guard bytes.count >= query.count else { return nil }
    if allowAcronym {
      var qi = 0
      for raw in bytes {
        if asciiLower(raw) == query[qi].value {
          qi += 1
          if qi == query.count { break }
        }
      }
      if qi < query.count { return nil }
    } else if !containsASCIIContiguous(bytes, query: query) {
      return nil
    }

    var tokens: [TargetToken<UInt8>] = []
    tokens.reserveCapacity(bytes.count)
    var wordIndex = -1
    for i in 0..<bytes.count {
      let byte = bytes[i]
      let alphaNum = isASCIIAlphaNum(byte)
      var boundary = false
      if alphaNum {
        if i == 0 {
          boundary = true
        } else {
          let prev = bytes[i - 1]
          let prevAlphaNum = isASCIIAlphaNum(prev)
          if !prevAlphaNum {
            boundary = true
          } else if isASCIILower(prev) && isASCIIUpper(byte) {
            boundary = true
          } else if isASCIIUpper(prev) && isASCIIUpper(byte) && i + 1 < bytes.count && isASCIILower(bytes[i + 1]) {
            boundary = true
          } else if (isASCIILetter(prev) && isASCIIDigit(byte)) || (isASCIIDigit(prev) && isASCIILetter(byte)) {
            boundary = true
          }
        }
      }
      if boundary { wordIndex += 1 }
      tokens.append(TargetToken(
        value: asciiLower(byte),
        isBoundary: boundary,
        isSeparator: !alphaNum,
        wordIndex: max(0, wordIndex)
      ))
    }
    return matchTokens(target: tokens, query: query, allowAcronym: allowAcronym)
  }

  private static func containsASCIIContiguous(_ bytes: [UInt8], query: [QueryToken<UInt8>]) -> Bool {
    let qCount = query.count
    let limit = bytes.count - qCount
    guard limit >= 0 else { return false }
    let first = query[0].value
    for start in 0...limit {
      if asciiLower(bytes[start]) != first { continue }
      var matched = true
      for offset in 1..<qCount where asciiLower(bytes[start + offset]) != query[offset].value {
        matched = false
        break
      }
      if matched { return true }
    }
    return false
  }

  private static func matchUnicode(_ target: String, query: PreparedQuery, allowAcronym: Bool) -> FieldMatch? {
    if !allowAcronym,
       target.range(of: query.raw, options: [.caseInsensitive, .diacriticInsensitive], locale: .current) == nil {
      return nil
    }
    let chars = Array(target)
    var tokens: [TargetToken<Character>] = []
    tokens.reserveCapacity(chars.count)
    var wordIndex = -1
    for i in 0..<chars.count {
      let ch = chars[i]
      let alphaNum = ch.isLetter || ch.isNumber
      var boundary = false
      if alphaNum {
        if i == 0 {
          boundary = true
        } else {
          let prev = chars[i - 1]
          let prevAlphaNum = prev.isLetter || prev.isNumber
          if !prevAlphaNum {
            boundary = true
          } else if prev.isLowercase && ch.isUppercase {
            boundary = true
          } else if prev.isUppercase && ch.isUppercase && i + 1 < chars.count && chars[i + 1].isLowercase {
            boundary = true
          } else if (prev.isLetter && ch.isNumber) || (prev.isNumber && ch.isLetter) {
            boundary = true
          }
        }
      }
      if boundary { wordIndex += 1 }
      let folded = String(ch).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
      var firstFolded = true
      for foldedChar in folded {
        tokens.append(TargetToken(
          value: foldedChar,
          isBoundary: boundary && firstFolded,
          isSeparator: !alphaNum,
          wordIndex: max(0, wordIndex)
        ))
        firstFolded = false
      }
    }
    return matchTokens(target: tokens, query: query.unicode, allowAcronym: allowAcronym)
  }

  private static func matchTokens<Element: Equatable>(
    target: [TargetToken<Element>],
    query: [QueryToken<Element>],
    allowAcronym: Bool
  ) -> FieldMatch? {
    let tCount = target.count
    let qCount = query.count
    guard qCount > 0, tCount >= qCount else { return nil }

    var startsWithQuery = true
    for i in 0..<qCount where target[i].value != query[i].value {
      startsWithQuery = false
      break
    }
    if startsWithQuery {
      return FieldMatch(kind: tCount == qCount ? 0 : 1, detail: 0)
    }

    var foundSubstring = false
    if tCount > qCount {
      let first = query[0].value
      for start in 1...(tCount - qCount) {
        if target[start].value != first { continue }
        var matched = true
        for offset in 1..<qCount where target[start + offset].value != query[offset].value {
          matched = false
          break
        }
        if matched {
          if target[start].isBoundary {
            return FieldMatch(kind: 2, detail: 0)
          }
          foundSubstring = true
        }
      }
    }

    if allowAcronym, qCount >= 2, qCount <= maxAcronymQueryLength, tCount <= maxAcronymTargetLength,
       let detail = matchAcronym(target: target, query: query) {
      return FieldMatch(kind: 3, detail: detail)
    }

    if foundSubstring {
      return FieldMatch(kind: 4, detail: 0)
    }
    return nil
  }

  /// Word-boundary-anchored acronym / word-prefix DP: each query character matches either a word
  /// boundary (or matching separator) or continues immediately after the previous matched character.
  private static func matchAcronym<Element: Equatable>(
    target: [TargetToken<Element>],
    query: [QueryToken<Element>]
  ) -> Int? {
    let tCount = target.count
    let qCount = query.count
    var prevRow = Array<AcronymState?>(repeating: nil, count: tCount)
    var hasAny = false

    let firstQuery = query[0]
    for ti in 0..<tCount {
      guard target[ti].value == firstQuery.value else { continue }
      let anchored = target[ti].isBoundary || (firstQuery.isSeparator && target[ti].isSeparator)
      guard anchored else { continue }
      prevRow[ti] = AcronymState(
        startsAfterFirstWord: target[ti].wordIndex == 0 ? 0 : 1,
        skippedWords: 0,
        jumps: 0,
        firstIndex: ti,
        lastIndex: ti
      )
      hasAny = true
    }
    guard hasAny else { return nil }

    for qi in 1..<qCount {
      let qToken = query[qi]
      var currRow = Array<AcronymState?>(repeating: nil, count: tCount)
      var rowHasAny = false

      for ti in qi..<tCount {
        guard target[ti].value == qToken.value else { continue }
        var best: AcronymState?

        // Adjacent continuation inside the same word or immediately after a matched separator.
        if let prev = prevRow[ti - 1] {
          best = AcronymState(
            startsAfterFirstWord: prev.startsAfterFirstWord,
            skippedWords: prev.skippedWords,
            jumps: prev.jumps,
            firstIndex: prev.firstIndex,
            lastIndex: ti
          )
        }

        // Jump to a word boundary (or matching separator) from any earlier matched position.
        let canJumpHere = target[ti].isBoundary || (qToken.isSeparator && target[ti].isSeparator)
        if canJumpHere {
          let targetWord = target[ti].wordIndex
          let isSep = target[ti].isSeparator
          for p in 0..<(ti - 1) {
            guard let prev = prevRow[p] else { continue }
            let rawGap = isSep ? (targetWord - target[p].wordIndex) : (targetWord - target[p].wordIndex - 1)
            let candidate = AcronymState(
              startsAfterFirstWord: prev.startsAfterFirstWord,
              skippedWords: prev.skippedWords + max(0, rawGap),
              jumps: prev.jumps + 1,
              firstIndex: prev.firstIndex,
              lastIndex: ti
            )
            if let existing = best {
              if candidate < existing { best = candidate }
            } else {
              best = candidate
            }
          }
        }

        if let best {
          currRow[ti] = best
          rowHasAny = true
        }
      }

      guard rowHasAny else { return nil }
      prevRow = currRow
    }

    var bestFinal: AcronymState?
    for state in prevRow {
      guard let state else { continue }
      if let existing = bestFinal {
        if state < existing { bestFinal = state }
      } else {
        bestFinal = state
      }
    }
    guard let bestFinal else { return nil }
    if bestFinal.startsAfterFirstWord == 0 && bestFinal.skippedWords == 0 { return 0 }
    if bestFinal.skippedWords == 0 { return 1 }
    return 2
  }

  private static func asciiLower(_ byte: UInt8) -> UInt8 {
    (byte >= 65 && byte <= 90) ? byte + 32 : byte
  }

  private static func isASCIIUpper(_ byte: UInt8) -> Bool {
    byte >= 65 && byte <= 90
  }

  private static func isASCIILower(_ byte: UInt8) -> Bool {
    byte >= 97 && byte <= 122
  }

  private static func isASCIILetter(_ byte: UInt8) -> Bool {
    isASCIIUpper(byte) || isASCIILower(byte)
  }

  private static func isASCIIDigit(_ byte: UInt8) -> Bool {
    byte >= 48 && byte <= 57
  }

  private static func isASCIIAlphaNum(_ byte: UInt8) -> Bool {
    isASCIILetter(byte) || isASCIIDigit(byte)
  }
}

/// One level of the mention panel: the categories (or typed matches), one category, or a folder.
enum ChatMentionLevel: Hashable {
  case root
  case category(String)
  case directory(String)
}

/// Notion-style mention panel, docked between the prompt and the keyboard: the prompt stays
/// above it and keeps focus (typing after the trigger filters the visible level), and choosing a
/// category or folder pushes the next level on a native navigation stack.
final class ChatMentionPanel: UIView {
  /// The panel's height while shown; the keyboard sits right below it.
  static let dockHeight: CGFloat = 280
  /// The least the composer shrinks it to when the conversation runs out of room; the lists scroll.
  static let minimumDockHeight: CGFloat = 120
  private let navigation = UINavigationController()
  private let root: ChatMentionLevelController
  private var catalog: [ChatMentionItem] = []
  private(set) var query = ""
  private(set) var scoped: String?
  private var applyingEdit = false
  private var range: NSRange?
  private var dismissedText: String?
  private var browserDraft: (text: String, range: NSRange)?
  private weak var input: UITextView?
  private(set) var showing = false
  private var lastOpenedFileScope = false
  var onChange: (() -> Void)?
  /// Fired when the panel opens in an `@` (unscoped or file) context so the host can lazy-load `@file`.
  var onOpen: (() -> Void)?
  /// Kept for hosts that still route a category to a page; the docked panel never asks.
  var onBrowse: (([String: String]) -> Void)?
  /// Reads a prompt shortcut's body by id, so choosing one writes the body (web); without it, or
  /// when the read fails, the `/shortcut:<slug>` token goes in and the runtime expands it at send.
  var loadShortcut: ((String) async throws -> RuntimeContract.PromptShortcut)?
  /// Bodies of the shortcuts this showing of the panel lists, read ahead so choosing one writes
  /// its body at once; keyed by id and listed revision, and dropped when the panel hides.
  private var shortcutBodies: [String: RuntimeContract.PromptShortcut] = [:]
  private var shortcutWarmup: Task<Void, Never>?
  private(set) var panelHeight: CGFloat = 0

  override init(frame: CGRect) {
    root = ChatMentionLevelController(level: .root)
    super.init(frame: frame)
    accessibilityIdentifier = "mention-panel"
    isHidden = true
    alpha = 0
    backgroundColor = .lodyBackground
    layer.cornerRadius = 20
    layer.cornerCurve = .continuous
    layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
    clipsToBounds = true
    root.panel = self
    navigation.setViewControllers([root], animated: false)
    navigation.view.backgroundColor = .clear
    // Levels draw their own compact header; the system bar never shows.
    navigation.setNavigationBarHidden(true, animated: false)
    // A hidden bar would otherwise disable the edge swipe back between levels.
    navigation.interactivePopGestureRecognizer?.delegate = nil
    let separator = UIView()
    separator.backgroundColor = .separator
    separator.isUserInteractionEnabled = false
    for view in [navigation.view!, separator] {
      addSubview(view)
      view.translatesAutoresizingMaskIntoConstraints = false
    }
    // A host that cannot fit the composer and the panel above the keyboard (the new-chat card
    // on a short screen) lets the keyboard cover the panel's bottom edge. The panel never moves
    // the composer; it only ends its lists at the keyboard so the last rows stay reachable.
    let dockedBottom = navigation.view.bottomAnchor.constraint(equalTo: bottomAnchor)
    dockedBottom.priority = .defaultHigh
    let keyboardBottom = navigation.view.bottomAnchor.constraint(lessThanOrEqualTo: keyboardLayoutGuide.topAnchor)
    keyboardBottom.priority = .required - 1
    NSLayoutConstraint.activate([
      navigation.view.topAnchor.constraint(equalTo: topAnchor),
      dockedBottom, keyboardBottom,
      navigation.view.leadingAnchor.constraint(equalTo: leadingAnchor),
      navigation.view.trailingAnchor.constraint(equalTo: trailingAnchor),
      separator.topAnchor.constraint(equalTo: topAnchor),
      separator.leadingAnchor.constraint(equalTo: leadingAnchor),
      separator.trailingAnchor.constraint(equalTo: trailingAnchor),
      separator.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale),
    ])
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    if window == nil {
      navigation.willMove(toParent: nil)
      navigation.removeFromParent()
      reset(animated: false)
      return
    }
    // Proper containment so the stack gets appearance callbacks and its push transitions.
    var responder: UIResponder? = next
    while let current = responder {
      if let controller = current as? UIViewController {
        if navigation.parent !== controller {
          navigation.willMove(toParent: nil)
          navigation.removeFromParent()
          controller.addChild(navigation)
          navigation.didMove(toParent: controller)
        }
        break
      }
      responder = current.next
    }
  }

  // NSString ranges match UITextView selections, including emoji before the trigger.
  static func activeRange(text: String, selection: NSRange) -> NSRange? {
    let text = text as NSString
    guard selection.length == 0, selection.location > 0, selection.location <= text.length else { return nil }
    let prefix = text.substring(to: selection.location)
    guard let token = prefix.range(of: "(?:^|\\s)[@$￥¥][^\\s@$￥¥]*$|^/[^\\s/]*$", options: .regularExpression),
          let at = prefix[token].firstIndex(where: { "@$￥¥/".contains($0) }) else { return nil }
    return NSRange(at..<prefix.endIndex, in: prefix)
  }

  func update(input: UITextView, items: [ChatMentionItem], enabled: Bool = true) {
    guard !applyingEdit else { return }
    self.input = input
    catalog = items
    range = Self.activeRange(text: input.text ?? "", selection: input.selectedRange)
    let correction: UITextAutocorrectionType = range != nil && enabled ? .no : .default
    if input.autocorrectionType != correction {
      input.autocorrectionType = correction
      input.reloadInputViews()
    }
    guard input.isFirstResponder, input.markedTextRange == nil, browserDraft == nil,
          enabled, let range, dismissedText != input.text else {
      reset(animated: true)
      return
    }
    query = ((input.text ?? "") as NSString).substring(with: NSRange(location: range.location + 1, length: range.length - 1))
    let trigger = ((input.text ?? "") as NSString).substring(with: NSRange(location: range.location, length: 1))
    scoped = nil
    if ["$", "￥", "¥"].contains(trigger) { scoped = "skill" }
    if trigger == "/" { scoped = "cmd" }
    if trigger == "@", let colon = query.firstIndex(of: ":") {
      let namespace = String(query[..<colon])
      if ChatMentionItem.categories.contains(namespace) {
        scoped = namespace
        query = String(query[query.index(after: colon)...])
      }
    }
    // At the root nothing to offer closes the panel; a pushed level shows its own empty state.
    if navigation.viewControllers.count <= 1 && rows(for: .root).isEmpty {
      reset(animated: true)
      return
    }
    for controller in navigation.viewControllers {
      (controller as? ChatMentionLevelController)?.reload(animated: controller === navigation.topViewController && showing)
    }
    setShowing(true)
    warmShortcuts()
  }

  /// The rows one level shows for the current query.
  func rows(for level: ChatMentionLevel) -> [ChatMentionItem] {
    let items = catalog.filter { $0.kind != "category" }
    switch level {
    case .root:
      guard query.isEmpty && scoped == nil else {
        let candidates = items.filter { $0.inScope(scoped) }
        // `/` leads with prompt shortcuts, then the agent's commands (web's category order).
        guard scoped == "cmd" else { return ChatMentionItem.ranked(candidates, query: query) }
        let shortcuts = ChatMentionItem.ranked(candidates.filter { $0.category == "shortcut" }, query: query)
        let commands = ChatMentionItem.ranked(candidates.filter { $0.category != "shortcut" }, query: query)
        return shortcuts + commands
      }
      let provided = catalog.filter { $0.kind == "category" }
      if !provided.isEmpty { return provided }
      return ChatMentionItem.categories.filter { category in
        category == "file" || category == "skill" || items.contains { $0.category == category }
      }.map { category in
        ChatMentionItem(path: category, name: Self.title(category), kind: "category", subtitle: "")
      }
    case .category(let category):
      let scopedItems = items.filter { $0.category == category }
      if category == "file" && query.isEmpty { return scopedItems.filter { Self.parent($0.path).isEmpty } }
      return ChatMentionItem.ranked(scopedItems, query: query)
    case .directory(let path):
      let files = items.filter { $0.category == "file" }
      if query.isEmpty { return files.filter { Self.parent($0.path) == path } }
      return ChatMentionItem.ranked(files.filter { $0.path.hasPrefix(path + "/") }, query: query)
    }
  }

  static func title(_ category: String) -> String {
    String(localized: String.LocalizationValue("native.chat.mention." + (ChatMentionItem.labels[category] ?? category)), bundle: .lody)
  }

  private static func parent(_ path: String) -> String { (path as NSString).deletingLastPathComponent }

  /// A row was chosen: categories and folders open their level; anything else is inserted.
  func choose(_ item: ChatMentionItem) {
    if item.kind == "category" {
      push(.category(item.path), title: item.name)
    } else if item.kind == "directory" {
      push(.directory(item.path), title: (item.path as NSString).lastPathComponent)
    } else if item.category == "shortcut", loadShortcut != nil {
      insertShortcut(item)
    } else {
      insert(item)
    }
  }

  /// A Role's chip: its emoji and name, as the catalog lists it (web).
  private func roleLabel(_ id: String) -> ChatRoleLabel? {
    guard let role = catalog.first(where: { $0.kind == "role" && ($0.path == id || $0.path.hasPrefix(id + "@")) }) else { return nil }
    return ChatRoleLabel(emoji: role.emoji.flatMap { $0.isEmpty ? nil : $0 } ?? "🪼", name: role.name)
  }

  /// Writes the shortcut's body over the trigger at once when it was read ahead. Otherwise the
  /// trigger becomes a chip named for the shortcut that sends `/shortcut:<slug>` (the runtime
  /// expands it at send), and the body replaces that chip alone when it arrives, never the text
  /// typed meanwhile.
  private func insertShortcut(_ item: ChatMentionItem) {
    guard let input, let range, let load = loadShortcut, let composer = input as? ChatComposerInput,
          let token = item.insertText else { return insert(item) }
    let length = ((input.text ?? "") as NSString).length
    guard NSMaxRange(range) <= length else { return }
    if let body = shortcutBodies[Self.bodyKey(item)] {
      let segments = segments(body)
      guard length - range.length + segments.reduce(1, { $0 + ($1.text as NSString).length }) <= 32000 else { return }
      UIImpactFeedbackGenerator(style: .light).impactOccurred()
      edit { _ = composer.insertSegments(segments, replacing: range) }
      return
    }
    let label = item.subtitle.isEmpty ? token : item.subtitle
    guard length - range.length + (label as NSString).length + 1 <= 32000 else { return }
    UIImpactFeedbackGenerator(style: .light).impactOccurred()
    var chip: String?
    edit { chip = composer.insertReference(token, label: label == token ? nil : label, replacing: range) }
    guard let chip else { return }
    Task { @MainActor [weak self, weak composer] in
      guard let body = try? await load(item.path), let self, let composer else { return }
      let segments = self.segments(body)
      let current = ((composer.text ?? "") as NSString).length
      guard current - (label as NSString).length + segments.reduce(0, { $0 + ($1.text as NSString).length }) <= 32000 else { return }
      self.edit { composer.replaceReference(chip, token: token, with: segments) }
    }
  }

  private static func bodyKey(_ item: ChatMentionItem) -> String { item.path + "\n" + (item.revision ?? "") }

  private func segments(_ body: RuntimeContract.PromptShortcut) -> [ChatComposerSegment] {
    ChatShortcutInsertion.segments(prompt: body.prompt, mentions: body.mentions) { self.roleLabel($0) }
  }

  private func edit(_ change: () -> Void) {
    applyingEdit = true
    change()
    applyingEdit = false
    onChange?()
  }

  /// Reads the bodies of the shortcuts the visible level lists, one at a time, while it shows.
  private func warmShortcuts() {
    guard shortcutWarmup == nil, let load = loadShortcut else { return }
    shortcutWarmup = Task { @MainActor [weak self] in
      var tried: Set<String> = []
      while let self, self.showing, !Task.isCancelled {
        let level = (self.navigation.topViewController as? ChatMentionLevelController)?.level ?? .root
        guard let next = self.rows(for: level).first(where: {
          $0.category == "shortcut" && self.shortcutBodies[Self.bodyKey($0)] == nil && !tried.contains(Self.bodyKey($0))
        }) else { break }
        tried.insert(Self.bodyKey(next))
        let body = try? await load(next.path)
        guard !Task.isCancelled else { return }
        if let body, body.revision == next.revision ?? body.revision { self.shortcutBodies[Self.bodyKey(next)] = body }
      }
      if !Task.isCancelled { self?.shortcutWarmup = nil }
    }
  }

  /// A folder level's own row: reference the folder itself.
  func chooseDirectory(_ path: String) {
    let item = catalog.first { $0.path == path && $0.kind == "directory" }
      ?? ChatMentionItem(path: path, name: (path as NSString).lastPathComponent, kind: "directory", subtitle: "")
    insert(item)
  }

  private func push(_ level: ChatMentionLevel, title: String) {
    let controller = ChatMentionLevelController(level: level)
    controller.panel = self
    controller.title = title
    UISelectionFeedbackGenerator().selectionChanged()
    navigation.pushViewController(controller, animated: !UIAccessibility.isReduceMotionEnabled)
  }

  private func insert(_ item: ChatMentionItem) {
    guard let input, let range else { return }
    insert(item, into: input, range: range)
  }

  private func setShowing(_ value: Bool, animated: Bool = true) {
    let isFileScope = value && (scoped == nil || scoped == "file")
    let enteredFileScope = isFileScope && !lastOpenedFileScope
    lastOpenedFileScope = isFileScope
    let height = value ? Self.dockHeight : 0
    let changed = showing != value || panelHeight != height
    showing = value
    panelHeight = height
    if value { isHidden = false }
    if enteredFileScope { onOpen?() }
    guard changed else { return }
    let apply = { self.alpha = value ? 1 : 0 }
    if animated && window != nil && !UIAccessibility.isReduceMotionEnabled {
      UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .curveEaseOut], animations: apply) { _ in
        if !self.showing { self.isHidden = true }
      }
    } else {
      apply()
      isHidden = !value
    }
  }

  /// Hide and return to the categories, so the next trigger starts at the top.
  private func reset(animated: Bool) {
    shortcutWarmup?.cancel()
    shortcutWarmup = nil
    shortcutBodies = [:]
    setShowing(false, animated: animated)
    if navigation.viewControllers.count > 1 { navigation.popToRootViewController(animated: false) }
  }

  func open(input: UITextView) {
    dismissedText = nil
    input.becomeFirstResponder()
    if Self.activeRange(text: input.text ?? "", selection: input.selectedRange) == nil {
      let text = (input.text ?? "") as NSString
      let caret = input.selectedRange.location
      var prefix = ""
      if caret > 0 && text.substring(to: caret).last?.isWhitespace == false { prefix = " " }
      input.insertText(prefix + "@")
    }
    onChange?()
  }

  func finishBrowse(path: String?, selectedItem: ChatMentionItem? = nil) {
    guard let input, let draft = browserDraft else { return }
    browserDraft = nil
    guard input.text == draft.text else { return }
    if let path, let item = selectedItem ?? catalog.first(where: { $0.path == path }), item.path == path {
      insert(item, into: input, range: draft.range)
    } else {
      dismissedText = input.text
      onChange?()
    }
  }

  private func insert(_ item: ChatMentionItem, into input: UITextView, range: NSRange) {
    let text = (item.insertText ?? ("@" + item.path)) + " "
    let currentLength = ((input.text ?? "") as NSString).length
    guard NSMaxRange(range) <= currentLength, currentLength - range.length + (text as NSString).length <= 32000 else { return }
    UIImpactFeedbackGenerator(style: .light).impactOccurred()
    applyingEdit = true
    if let composer = input as? ChatComposerInput {
      // An Agent Role reads as its emoji and name; it still sends `@role:<id>` (web).
      let label = item.kind == "role" ? ChatRoleLabel(emoji: item.emoji.flatMap { $0.isEmpty ? nil : $0 } ?? "🪼", name: item.name).text : item.kind == "session" ? "@" + item.name : nil
      composer.insertReference(String(text.dropLast()), label: label, replacing: range)
      applyingEdit = false
      onChange?()
      return
    }
    input.selectedRange = range
    input.insertText(text)
    applyingEdit = false
    input.textStorage.addAttribute(.foregroundColor, value: UIColor.lodyAccent, range: NSRange(location: range.location, length: (text as NSString).length - 1))
    input.typingAttributes[.foregroundColor] = UIColor.label
    onChange?()
  }
}

/// One level of the panel: a native list (diffable data source) on the panel's navigation stack.
/// Rows never take focus, so the prompt keeps the keyboard while the reader moves through levels.
final class ChatMentionLevelController: UIViewController, UICollectionViewDelegate {
  let level: ChatMentionLevel
  weak var panel: ChatMentionPanel?
  private var list: UICollectionView!
  private var data: UICollectionViewDiffableDataSource<Int, String>!
  private var rows: [String: ChatMentionItem] = [:]
  private static let folderRow = "\u{0}folder"

  init(level: ChatMentionLevel) {
    self.level = level
    super.init(nibName: nil, bundle: nil)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func viewDidLoad() {
    super.viewDidLoad()
    // Opaque, so the level being covered never shows through during the push.
    view.backgroundColor = .lodyBackground
    edgesForExtendedLayout = []
    var config = UICollectionLayoutListConfiguration(appearance: .plain)
    config.backgroundColor = .clear
    config.showsSeparators = true
    list = UICollectionView(frame: .zero, collectionViewLayout: UICollectionViewCompositionalLayout.list(using: config))
    list.translatesAutoresizingMaskIntoConstraints = false
    list.backgroundColor = .clear
    list.keyboardDismissMode = .none
    list.contentInsetAdjustmentBehavior = .never
    list.delegate = self
    list.accessibilityIdentifier = "mention-list"
    view.addSubview(list)
    // The system bar is much too tall for a 280 pt panel; deeper levels get a compact header
    // (back chevron + title) and the stack keeps its native push / pop transitions.
    let header = level == .root ? nil : makeHeader()
    NSLayoutConstraint.activate([
      list.topAnchor.constraint(equalTo: header?.bottomAnchor ?? view.topAnchor),
      list.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      list.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      list.trailingAnchor.constraint(equalTo: view.trailingAnchor),
    ])
    let registration = UICollectionView.CellRegistration<UICollectionViewListCell, String> { [weak self] cell, _, id in
      guard let self else { return }
      if id == Self.folderRow, case .directory(let path) = self.level {
        var content = UIListContentConfiguration.cell()
        content.text = String.localizedStringWithFormat(
          String(localized: "native.chat.mention.directory", bundle: .lody), (path as NSString).lastPathComponent)
        content.textProperties.color = .lodyAccent
        content.textProperties.font = .dynamic(of: 16, weight: .medium)
        content.image = UIImage(systemName: "folder.badge.plus")
        content.imageProperties.tintColor = .lodyAccent
        content.imageProperties.reservedLayoutSize = CGSize(width: 32, height: 32)
        cell.contentConfiguration = content
        cell.accessories = []
        cell.accessibilityIdentifier = "mention-use-directory"
        return
      }
      guard let item = self.rows[id] else { return }
      cell.contentConfiguration = Self.content(item)
      cell.accessibilityIdentifier = "mention-item:" + item.path
      cell.accessories = item.kind == "category" || item.kind == "directory" ? [.disclosureIndicator()] : []
    }
    data = UICollectionViewDiffableDataSource(collectionView: list) { collection, indexPath, id in
      collection.dequeueConfiguredReusableCell(using: registration, for: indexPath, item: id)
    }
    reload(animated: false)
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    navigationController?.setNavigationBarHidden(true, animated: false)
    if isViewLoaded { reload(animated: false) }
  }

  /// 44 pt (the minimum touch target, still far shorter than the system bar): a plain back
  /// chevron, the level's title, and a hairline under them.
  private func makeHeader() -> UIView {
    let header = UIView()
    header.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(header)
    let back = UIButton(type: .system)
    var config = UIButton.Configuration.plain()
    config.image = UIImage(systemName: "chevron.left", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold))
    config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 8)
    back.configuration = config
    back.tintColor = .label
    back.accessibilityLabel = String(localized: "native.chat.mention.back", bundle: .lody)
    back.accessibilityIdentifier = "mention-back"
    back.addAction(UIAction { [weak self] _ in self?.navigationController?.popViewController(animated: true) }, for: .touchUpInside)
    let label = UILabel()
    label.text = title
    label.font = .dynamic(of: 15, weight: .semibold)
    label.textColor = .label
    label.lineBreakMode = .byTruncatingMiddle
    label.accessibilityTraits = .header
    let line = UIView()
    line.backgroundColor = .separator
    for child in [back, label, line] {
      child.translatesAutoresizingMaskIntoConstraints = false
      header.addSubview(child)
    }
    NSLayoutConstraint.activate([
      header.topAnchor.constraint(equalTo: view.topAnchor),
      header.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      header.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      header.heightAnchor.constraint(equalToConstant: 44),
      back.leadingAnchor.constraint(equalTo: header.leadingAnchor),
      back.topAnchor.constraint(equalTo: header.topAnchor),
      back.bottomAnchor.constraint(equalTo: header.bottomAnchor),
      back.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
      label.leadingAnchor.constraint(equalTo: back.trailingAnchor),
      label.trailingAnchor.constraint(lessThanOrEqualTo: header.trailingAnchor, constant: -16),
      label.centerYAnchor.constraint(equalTo: header.centerYAnchor),
      line.leadingAnchor.constraint(equalTo: header.leadingAnchor),
      line.trailingAnchor.constraint(equalTo: header.trailingAnchor),
      line.bottomAnchor.constraint(equalTo: header.bottomAnchor),
      line.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale),
    ])
    return header
  }

  func reload(animated: Bool) {
    guard isViewLoaded, let panel else { return }
    let items = panel.rows(for: level)
    rows = Dictionary(items.map { ($0.path + "\n" + $0.kind, $0) }, uniquingKeysWith: { first, _ in first })
    var seen = Set<String>()
    // Diffable identifiers must be unique; the catalog can repeat a path.
    var ids = items.map { $0.path + "\n" + $0.kind }.filter { seen.insert($0).inserted }
    if case .directory = level, panel.query.isEmpty { ids.insert(Self.folderRow, at: 0) }
    var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
    snapshot.appendSections([0])
    snapshot.appendItems(ids)
    snapshot.reconfigureItems(ids)
    data.apply(snapshot, animatingDifferences: animated)
    var empty: LodyEmptyConfiguration?
    if ids.isEmpty {
      empty = LodyEmptyConfiguration()
      empty?.text = String(localized: "native.chat.mention.empty", bundle: .lody)
      empty?.textFont = .dynamic(of: 15)
      empty?.textColor = .secondaryLabel
    }
    lodyContentUnavailable = empty
  }

  func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
    collectionView.deselectItem(at: indexPath, animated: true)
    guard let id = data.itemIdentifier(for: indexPath), let panel else { return }
    if id == Self.folderRow, case .directory(let path) = level { return panel.chooseDirectory(path) }
    if let item = rows[id] { panel.choose(item) }
  }

  private static func content(_ item: ChatMentionItem) -> UIListContentConfiguration {
    var content = item.content
    if item.kind == "category" {
      content.secondaryText = item.subtitle.isEmpty ? nil : item.subtitle
      content.textProperties.font = .dynamic(of: 16)
      let glyph = ChatMentionItem.glyphs[item.path] ?? "folder"
      content.image = UIImage(systemName: glyph, withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .regular))
      content.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16)
    } else {
      if item.kind == "file" || item.kind == "directory" { content.text = (item.path as NSString).lastPathComponent }
      if item.kind == "skill" || item.kind == "cmd" { content.text = item.insertText ?? item.name }
    }
    return content
  }
}

/// Exercise the production SessionScreen/CreateSessionScreen wiring without a cloud account.
@MainActor enum MentionFixture {
  private static var creationSequence = 0
  static func response(_ payload: String, options: Bool = false) -> String? {
    guard LodyUIVerify.mentions,
          let data = payload.data(using: .utf8),
          let args = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          args["workspaceId"] as? String == "ui-home" else { return nil }
    if options {
      creationSequence += 1
      let sessionId = "ui-new-\(creationSequence)"
      if (args["projectId"] as? String)?.hasPrefix("github:") == true {
        return ##"{"sessionId":"\##(sessionId)","agents":[{"id":"fixture","name":"Fixture Agent","machineId":"ui","machineName":"Fixture Mac","cliType":"builtin","agentType":"codex"},{"id":"shared-agent","name":"Teammate Agent","machineId":"shared","machineName":"Teammate Mac","cliType":"builtin","agentType":"codex"}],"capabilities":[]}"##
      }
      return ##"{"sessionId":"\##(sessionId)","agents":[{"id":"fixture","name":"Fixture Agent","machineId":"ui","machineName":"Fixture Mac","cliType":"builtin","agentType":"codex"}],"capabilities":[]}"##
    }
    switch args["category"] as? String {
    case "skill":
      return ##"{"items":[{"path":"/fixture/skills/auth/SKILL.md","name":"auth-review","kind":"skill","subtitle":"Review authentication","insertText":"$auth-review"}],"truncated":false,"incomplete":false}"##
    case "session":
      return ##"{"items":[{"path":"ui-review","name":"Review authentication","kind":"session","subtitle":"Lody iOS","insertText":"@session:ui-review"},{"path":"ui-followup","name":"Follow up","kind":"session","subtitle":"Lody iOS","insertText":"@session:ui-followup"}],"truncated":false,"incomplete":false}"##
    case "role":
      return ##"{"items":[{"path":"role-reviewer","name":"Reviewer","kind":"role","subtitle":"Review changes and report regressions","insertText":"@role:role-reviewer"}],"truncated":false,"incomplete":false}"##
    case "issue":
      return ##"{"items":[{"path":"issue:11","name":"Mentions alignment","kind":"issue","subtitle":"LodyAI/Lody #11","insertText":"#11"}],"truncated":false,"incomplete":false}"##
    case "pr":
      return ##"{"items":[{"path":"pr:12","name":"Review implementation","kind":"pr","subtitle":"LodyAI/Lody #12","insertText":"#12"}],"truncated":false,"incomplete":false}"##
    case "cmd":
      return ##"{"items":[{"path":"ui-review-shortcut","name":"/shortcut:review","kind":"cmd","subtitle":"Review","insertText":"/shortcut:review","revision":"r1"},{"path":"compact","name":"compact","kind":"cmd","subtitle":"Compact this conversation","insertText":"/compact"}],"truncated":false,"incomplete":false}"##
    case "file":
      return ##"{"items":[{"path":"src","name":"src","kind":"directory","subtitle":""},{"path":"src/session.ts","name":"session.ts","kind":"file","subtitle":"src","insertText":"@src/session.ts"}],"truncated":true,"incomplete":false}"##
    default:
      return ##"{"items":[],"truncated":false,"incomplete":false}"##
    }
  }

  /// The listed fixture shortcut's body, so choosing it runs the production insertion offline.
  static func shortcut(_ id: String) -> RuntimeContract.PromptShortcut? {
    guard LodyUIVerify.mentions, id == "ui-review-shortcut" else { return nil }
    return try? JSONDecoder().decode(RuntimeContract.PromptShortcut.self, from: Data(##"""
    {"v":1,"id":"ui-review-shortcut","workspaceId":"ui-home","ownerUserId":"ui","name":"Review","slug":"review","scope":{},"revision":"r1","createdAt":1,"updatedAt":1,"prompt":"Review the diff","mentions":[]}
    """##.utf8))
  }
}
