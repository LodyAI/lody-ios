import Foundation

// Source extraction: pull `{@name code}` directives out of a surface body. Directives
// are brace-delimited blocks that appear at the top level of the fence; the rest of
// the source is the view, parsed as a JSX fragment. The scanner balances braces
// while skipping strings, template literals, escapes and comments, so directive
// bodies may contain arbitrary JavaScript.

struct GenuiDirective: Equatable {
  let name: String
  /// The code between `{@name` and the matching `}`.
  let code: String
  let offset: Int
}

struct GenuiSplitSource {
  let view: String
  let directives: [GenuiDirective]
  /// An unclosed `{@name ...` tail held back while a fence streams.
  let pending: String
}

enum GenuiDirectives {
  /// Strict extraction: an unclosed directive is an error.
  static func split(_ source: String) throws -> GenuiSplitSource {
    let result = scan(source)
    if let pending = result.unclosed {
      let name = directiveName(pending) ?? ""
      throw GenuiError(.directives, "unclosed '{@\(name)' directive", offset: result.unclosedOffset)
    }
    return GenuiSplitSource(view: result.view, directives: result.directives, pending: "")
  }

  /// Streaming extraction: an unclosed `{@name` directive is held back as `pending`
  /// instead of failing, so a fence still being written parses what it has.
  static func splitPartial(_ source: String) -> GenuiSplitSource {
    let result = scan(source)
    return GenuiSplitSource(
      view: result.view,
      directives: result.directives,
      pending: result.unclosed ?? ""
    )
  }

  private static func directiveName(_ pending: String) -> String? {
    let characters = Array(pending)
    guard characters.count > 2, characters[0] == "{", characters[1] == "@" else { return nil }
    var index = 2
    guard index < characters.count, characters[index].isLetter else { return nil }
    let start = index
    index += 1
    while index < characters.count,
      characters[index].isLetter || characters[index].isNumber || characters[index] == "_" || characters[index] == "-"
    {
      index += 1
    }
    return String(characters[start..<index])
  }

  private struct ScanResult {
    var view: String
    var directives: [GenuiDirective]
    var unclosed: String?
    var unclosedOffset: Int
  }

  private static func scan(_ source: String) -> ScanResult {
    let characters = Array(source)
    var view: [Character] = []
    var directives: [GenuiDirective] = []
    var cursor = 0
    var unclosed: String?
    var unclosedOffset = source.count

    while cursor < characters.count {
      guard let brace = nextIndex(of: "{", in: characters, from: cursor) else {
        view.append(contentsOf: characters[cursor...])
        break
      }
      guard let (name, bodyStart) = matchDirectiveHead(characters, at: brace) else {
        view.append(contentsOf: characters[cursor...brace])
        cursor = brace + 1
        continue
      }
      let end = GenuiScanner.scanBalanced(characters, open: brace)
      guard end != -1 else {
        view.append(contentsOf: characters[cursor..<brace])
        unclosed = String(characters[brace...])
        unclosedOffset = brace
        cursor = characters.count
        break
      }
      view.append(contentsOf: characters[cursor..<brace])
      let body = String(characters[bodyStart..<(end - 1)]).trimmingCharacters(in: .whitespacesAndNewlines)
      directives.append(GenuiDirective(name: name, code: body, offset: brace))
      cursor = end
    }

    return ScanResult(
      view: String(view),
      directives: directives,
      unclosed: unclosed,
      unclosedOffset: unclosedOffset
    )
  }

  private static func nextIndex(of character: Character, in characters: [Character], from start: Int) -> Int? {
    var index = start
    while index < characters.count {
      if characters[index] == character { return index }
      index += 1
    }
    return nil
  }

  /// Matches `{@name` followed by optional whitespace; returns the name and the index
  /// where the directive body starts.
  private static func matchDirectiveHead(_ characters: [Character], at brace: Int) -> (String, Int)? {
    var index = brace + 1
    guard index < characters.count, characters[index] == "@" else { return nil }
    index += 1
    guard index < characters.count, characters[index].isLetter, characters[index].isASCII else { return nil }
    let start = index
    index += 1
    while index < characters.count {
      let character = characters[index]
      if character.isLetter || character.isNumber || character == "_" || character == "-" {
        index += 1
      } else {
        break
      }
    }
    let name = String(characters[start..<index])
    while index < characters.count, characters[index].isWhitespace { index += 1 }
    return (name, index)
  }
}

/// Brace/quote scanning shared by directive extraction, template literals and JSX
/// attribute expressions.
enum GenuiScanner {
  /// Returns the index just past the `}` that closes the `{` at `open`, or -1 when
  /// the source ends inside a string, template, comment or unbalanced brace.
  static func scanBalanced(_ characters: [Character], open index: Int) -> Int {
    var depth = 0
    var cursor = index
    while cursor < characters.count {
      let character = characters[cursor]
      if character == "'" || character == "\"" {
        cursor = skipQuoted(characters, start: cursor, quote: character)
        if cursor == -1 { return -1 }
        continue
      }
      if character == "`" {
        cursor = skipTemplate(characters, start: cursor)
        if cursor == -1 { return -1 }
        continue
      }
      if character == "/", cursor + 1 < characters.count, characters[cursor + 1] == "/" {
        cursor = skipLineComment(characters, start: cursor + 2)
        continue
      }
      if character == "/", cursor + 1 < characters.count, characters[cursor + 1] == "*" {
        cursor = skipBlockComment(characters, start: cursor + 2)
        if cursor == -1 { return -1 }
        continue
      }
      if character == "{" {
        depth += 1
      } else if character == "}" {
        depth -= 1
        if depth == 0 { return cursor + 1 }
      }
      cursor += 1
    }
    return -1
  }

  static func skipQuoted(_ characters: [Character], start: Int, quote: Character) -> Int {
    var cursor = start + 1
    while cursor < characters.count {
      if characters[cursor] == "\\" {
        cursor += 2
        continue
      }
      if characters[cursor] == quote { return cursor + 1 }
      cursor += 1
    }
    return -1
  }

  static func skipTemplate(_ characters: [Character], start: Int) -> Int {
    var cursor = start + 1
    while cursor < characters.count {
      if characters[cursor] == "\\" {
        cursor += 2
        continue
      }
      if characters[cursor] == "`" { return cursor + 1 }
      if characters[cursor] == "$", cursor + 1 < characters.count, characters[cursor + 1] == "{" {
        let end = scanBalanced(characters, open: cursor + 1)
        if end == -1 { return -1 }
        cursor = end
        continue
      }
      cursor += 1
    }
    return -1
  }

  static func skipLineComment(_ characters: [Character], start: Int) -> Int {
    var cursor = start
    while cursor < characters.count, characters[cursor] != "\n" { cursor += 1 }
    return cursor < characters.count ? cursor + 1 : cursor
  }

  static func skipBlockComment(_ characters: [Character], start: Int) -> Int {
    var cursor = start
    while cursor + 1 < characters.count {
      if characters[cursor] == "*", characters[cursor + 1] == "/" { return cursor + 2 }
      cursor += 1
    }
    return -1
  }
}
