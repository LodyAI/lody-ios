import Foundation

/// Deep, pure relevance-ranked matcher shared by composer mentions (`@`, `$`, `/`) and searchable pickers.
///
/// Invariants that callers and maintainers must preserve (beyond what the nested enum types enforce):
/// - **Ranking precedence**: `FieldGroup` (`primary` > `path` > `subtitle` > `fallback`) ->
///   `QueryMatchMode` (`direct` > `allTokens`) -> `MatchKind` (`exact` > `prefix` > `wordBoundary` >
///   `acronym` > `substring`) -> `AliasPriority` (`primary` > `alias`) -> `AcronymTightness`
///   (`consecutiveFromStart` > `consecutiveLater` > `skippedWords`) -> **stable input order** on ties
///   and empty/whitespace queries.
/// - **Acronym anti-noise & complexity bounds**: word-boundary-anchored acronym/word-prefix matching
///   runs only on `.primary` and `.path` (enforced via `FieldGroup.allowsAcronym`), requires at least
///   2 query characters, and caps DP input at `maxAcronymQueryLength` / `maxAcronymTargetLength` so
///   very long targets gracefully fall back to contiguous matching.
/// - **Multi-token whitespace queries**: whitespace-split queries (used in searchable pickers) require
///   every token to match and score by the worst-matching token under `.allTokens`, so a direct match
///   always outranks a split match within the same field group.
/// - **ASCII/Unicode parity**: `PreparedQuery` always populates `unicode` even for ASCII queries so
///   an ASCII query (e.g. `"cafe"`) still matches diacritic/Unicode targets (`"Café menu"`).
enum ChatMentionMatcher {
  struct Field: Sendable {
    fileprivate let kind: FieldKind
    let text: String

    static func primary(_ text: String) -> Field { Field(kind: .primary, text: text) }
    static func alias(_ text: String) -> Field { Field(kind: .alias, text: text) }
    static func path(_ text: String) -> Field { Field(kind: .path, text: text) }
    static func subtitle(_ text: String) -> Field { Field(kind: .subtitle, text: text) }
    static func fallback(_ text: String) -> Field { Field(kind: .fallback, text: text) }
  }

  /// Filters and ranks `items` against `query`. Preserves original input order when `query` is
  /// empty/whitespace-only or when two items tie on relevance rank.
  static func rank<Item>(_ items: [Item], query: String, fields: (Item) -> [Field]) -> [Item] {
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

  // MARK: - Typed ranking model

  fileprivate enum FieldKind: Sendable {
    case primary, alias, path, subtitle, fallback

    var group: FieldGroup {
      switch self {
      case .primary, .alias: .primary
      case .path: .path
      case .subtitle: .subtitle
      case .fallback: .fallback
      }
    }

    var aliasPriority: AliasPriority {
      switch self {
      case .alias: .alias
      case .primary, .path, .subtitle, .fallback: .primary
      }
    }
  }

  fileprivate enum FieldGroup: Int, Comparable, Sendable {
    case primary, path, subtitle, fallback

    /// Descriptions and opaque fallback IDs/paths only allow contiguous matching to avoid acronym noise.
    var allowsAcronym: Bool {
      switch self {
      case .primary, .path: true
      case .subtitle, .fallback: false
      }
    }

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
  }

  private enum QueryMatchMode: Int, Comparable, Sendable {
    case direct, allTokens
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
  }

  private enum MatchKind: Int, Comparable, Sendable {
    case exact, prefix, wordBoundary, acronym, substring
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
  }

  fileprivate enum AliasPriority: Int, Comparable, Sendable {
    case primary, alias
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
  }

  private enum AcronymTightness: Int, Comparable, Sendable {
    case consecutiveFromStart, consecutiveLater, skippedWords
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
  }

  private enum FieldMatch: Sendable {
    case exact
    case prefix
    case wordBoundary
    case acronym(AcronymTightness)
    case substring

    var kind: MatchKind {
      switch self {
      case .exact: .exact
      case .prefix: .prefix
      case .wordBoundary: .wordBoundary
      case .acronym: .acronym
      case .substring: .substring
      }
    }

    var acronymTightness: AcronymTightness {
      switch self {
      case .acronym(let tightness): tightness
      case .exact, .prefix, .wordBoundary, .substring: .consecutiveFromStart
      }
    }
  }

  private struct Rank: Comparable, Sendable {
    let fieldGroup: FieldGroup
    let queryMode: QueryMatchMode
    let matchKind: MatchKind
    let aliasPriority: AliasPriority
    let acronymTightness: AcronymTightness

    static func < (lhs: Self, rhs: Self) -> Bool {
      (lhs.fieldGroup, lhs.queryMode, lhs.matchKind, lhs.aliasPriority, lhs.acronymTightness)
        < (rhs.fieldGroup, rhs.queryMode, rhs.matchKind, rhs.aliasPriority, rhs.acronymTightness)
    }
  }

  // MARK: - Query & scalar tokenization

  private struct PreparedQuery: Sendable {
    let raw: String
    let unicode: [QueryToken<Character>]
    let ascii: [QueryToken<UInt8>]?
    let tokens: [PreparedQuery]
  }

  private struct QueryToken<Element: Equatable & Sendable>: Sendable {
    let value: Element
    let isSeparator: Bool
  }

  private struct TargetToken<Element: Equatable> {
    let value: Element
    let isBoundary: Bool
    let isSeparator: Bool
    let wordIndex: Int
  }

  private struct AcronymState: Comparable {
    let startsAfterFirstWord: Bool
    let skippedWords: Int
    let jumps: Int
    let firstIndex: Int
    let lastIndex: Int

    var span: Int { lastIndex - firstIndex }

    static func < (lhs: Self, rhs: Self) -> Bool {
      if lhs.startsAfterFirstWord != rhs.startsAfterFirstWord {
        return !lhs.startsAfterFirstWord
      }
      return (lhs.skippedWords, lhs.jumps, lhs.firstIndex, lhs.span)
        < (rhs.skippedWords, rhs.jumps, rhs.firstIndex, rhs.span)
    }
  }

  fileprivate protocol MatchScalar {
    var isLetter: Bool { get }
    var isDigit: Bool { get }
    var isUpper: Bool { get }
    var isLower: Bool { get }
  }

  private struct ASCIIScalar: MatchScalar {
    let byte: UInt8
    var isUpper: Bool { byte >= 65 && byte <= 90 }
    var isLower: Bool { byte >= 97 && byte <= 122 }
    var isLetter: Bool { isUpper || isLower }
    var isDigit: Bool { byte >= 48 && byte <= 57 }
  }

  private struct UnicodeScalarChar: MatchScalar {
    let character: Character
    var isUpper: Bool { character.isUppercase }
    var isLower: Bool { character.isLowercase }
    var isLetter: Bool { character.isLetter }
    var isDigit: Bool { character.isNumber }
  }

  private static let maxAcronymQueryLength = 64
  private static let maxAcronymTargetLength = 256

  private static func prepare(_ query: String) -> PreparedQuery? {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    return prepareSingle(trimmed, splitWhitespace: true)
  }

  private static func prepareSingle(_ raw: String, splitWhitespace: Bool) -> PreparedQuery {
    let ascii: [QueryToken<UInt8>]?
    if raw.utf8.allSatisfy({ $0 < 128 }) {
      ascii = raw.utf8.map { byte in
        let lowered = asciiLower(byte)
        return QueryToken(value: lowered, isSeparator: !ASCIIScalar(byte: lowered).isAlphaNum)
      }
    } else {
      ascii = nil
    }
    var unicode: [QueryToken<Character>] = []
    unicode.reserveCapacity(raw.count)
    for character in raw {
      let separator = !UnicodeScalarChar(character: character).isAlphaNum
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

  // MARK: - Field scoring

  private static func rank(fields: [Field], query: PreparedQuery) -> Rank? {
    var best = directRank(fields: fields, query: query)
    if query.tokens.count > 1 {
      var worstTokenRank: Rank?
      var allMatched = true
      for token in query.tokens {
        guard let tokenRank = directRank(fields: fields, query: token) else {
          allMatched = false
          break
        }
        worstTokenRank = worstTokenRank.map { max($0, tokenRank) } ?? tokenRank
      }
      if allMatched, let worst = worstTokenRank {
        let combined = Rank(
          fieldGroup: worst.fieldGroup,
          queryMode: .allTokens,
          matchKind: worst.matchKind,
          aliasPriority: worst.aliasPriority,
          acronymTightness: worst.acronymTightness
        )
        best = best.map { min($0, combined) } ?? combined
      }
    }
    return best
  }

  private static func directRank(fields: [Field], query: PreparedQuery) -> Rank? {
    var best: Rank?
    for field in fields {
      guard !field.text.isEmpty else { continue }
      let group = field.kind.group
      if let current = best, current.fieldGroup < group { continue }
      guard let match = matchField(field.text, query: query, allowAcronym: group.allowsAcronym) else { continue }
      let candidate = Rank(
        fieldGroup: group,
        queryMode: .direct,
        matchKind: match.kind,
        aliasPriority: field.kind.aliasPriority,
        acronymTightness: match.acronymTightness
      )
      best = best.map { min($0, candidate) } ?? candidate
    }
    return best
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
      for raw in bytes where asciiLower(raw) == query[qi].value {
        qi += 1
        if qi == query.count { break }
      }
      if qi < query.count { return nil }
    } else if !containsASCIIContiguous(bytes, query: query) {
      return nil
    }

    let scalars = bytes.map(ASCIIScalar.init)
    var tokens: [TargetToken<UInt8>] = []
    tokens.reserveCapacity(scalars.count)
    var wordIndex = -1
    for index in 0..<scalars.count {
      let scalar = scalars[index]
      let boundary = isWordBoundary(at: index, in: scalars)
      if boundary { wordIndex += 1 }
      tokens.append(TargetToken(
        value: asciiLower(scalar.byte),
        isBoundary: boundary,
        isSeparator: !scalar.isAlphaNum,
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
    for start in 0...limit where asciiLower(bytes[start]) == first {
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
    let scalars = target.map(UnicodeScalarChar.init)
    var tokens: [TargetToken<Character>] = []
    tokens.reserveCapacity(scalars.count)
    var wordIndex = -1
    for index in 0..<scalars.count {
      let scalar = scalars[index]
      let boundary = isWordBoundary(at: index, in: scalars)
      if boundary { wordIndex += 1 }
      let folded = String(scalar.character).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
      var firstFolded = true
      for foldedChar in folded {
        tokens.append(TargetToken(
          value: foldedChar,
          isBoundary: boundary && firstFolded,
          isSeparator: !scalar.isAlphaNum,
          wordIndex: max(0, wordIndex)
        ))
        firstFolded = false
      }
    }
    return matchTokens(target: tokens, query: query.unicode, allowAcronym: allowAcronym)
  }

  /// Shared word-boundary rules: string start, after non-alphanumeric separator, camelCase
  /// lower->Upper, acronym->word Upper->Upper+lower, and letter<->digit transitions.
  private static func isWordBoundary<S: MatchScalar>(at index: Int, in scalars: [S]) -> Bool {
    let current = scalars[index]
    guard current.isAlphaNum else { return false }
    if index == 0 { return true }
    let prev = scalars[index - 1]
    if !prev.isAlphaNum { return true }
    if prev.isLower && current.isUpper { return true }
    if prev.isUpper && current.isUpper && index + 1 < scalars.count && scalars[index + 1].isLower { return true }
    return (prev.isLetter && current.isDigit) || (prev.isDigit && current.isLetter)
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
      return tCount == qCount ? .exact : .prefix
    }

    var foundSubstring = false
    if tCount > qCount {
      let first = query[0].value
      for start in 1...(tCount - qCount) where target[start].value == first {
        var matched = true
        for offset in 1..<qCount where target[start + offset].value != query[offset].value {
          matched = false
          break
        }
        if matched {
          if target[start].isBoundary { return .wordBoundary }
          foundSubstring = true
        }
      }
    }

    if allowAcronym, qCount >= 2, qCount <= maxAcronymQueryLength, tCount <= maxAcronymTargetLength,
       let tightness = matchAcronym(target: target, query: query) {
      return .acronym(tightness)
    }

    return foundSubstring ? .substring : nil
  }

  /// Word-boundary-anchored acronym / word-prefix DP: each query character matches either a word
  /// boundary (or matching separator) or continues immediately after the previous matched character.
  private static func matchAcronym<Element: Equatable>(
    target: [TargetToken<Element>],
    query: [QueryToken<Element>]
  ) -> AcronymTightness? {
    let tCount = target.count
    let qCount = query.count
    var prevRow = Array<AcronymState?>(repeating: nil, count: tCount)
    var hasAny = false

    let firstQuery = query[0]
    for ti in 0..<tCount where target[ti].value == firstQuery.value {
      let anchored = target[ti].isBoundary || (firstQuery.isSeparator && target[ti].isSeparator)
      guard anchored else { continue }
      prevRow[ti] = AcronymState(
        startsAfterFirstWord: target[ti].wordIndex != 0,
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

      for ti in qi..<tCount where target[ti].value == qToken.value {
        var best: AcronymState?

        if let prev = prevRow[ti - 1] {
          best = AcronymState(
            startsAfterFirstWord: prev.startsAfterFirstWord,
            skippedWords: prev.skippedWords,
            jumps: prev.jumps,
            firstIndex: prev.firstIndex,
            lastIndex: ti
          )
        }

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
            best = best.map { min($0, candidate) } ?? candidate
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

    guard let bestFinal = prevRow.compactMap({ $0 }).min() else { return nil }
    if !bestFinal.startsAfterFirstWord && bestFinal.skippedWords == 0 { return .consecutiveFromStart }
    if bestFinal.skippedWords == 0 { return .consecutiveLater }
    return .skippedWords
  }

  private static func asciiLower(_ byte: UInt8) -> UInt8 {
    (byte >= 65 && byte <= 90) ? byte + 32 : byte
  }
}

fileprivate extension ChatMentionMatcher.MatchScalar {
  var isAlphaNum: Bool { isLetter || isDigit }
}
