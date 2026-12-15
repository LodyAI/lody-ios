import Foundation

// A recursive-descent parser for the confined JavaScript and JSX subset a
// Generative UI surface may contain. It deliberately covers only what the contract
// allows: literals, templates, arithmetic, conditionals, arrow functions, calls and
// member access, object/array literals, JSX, and the statement forms an arrow block
// body can use. No classes, modules, async, regex literals or ambient syntax.

enum GenuiRawTemplatePart {
  case text(String)
  case expression(String)
}

enum GenuiTokenKind {
  case identifier(String)
  case number(Double)
  case string(String)
  case template([GenuiRawTemplatePart])
  case punctuation(String)
  case end
}

struct GenuiToken {
  let kind: GenuiTokenKind
  let start: Int
  let end: Int
  let lineBreakBefore: Bool
}

/// A parsed JSX node produced by the raw scanner: an element or a `<>…</>` fragment.
enum GenuiJsxNode {
  case element(GenuiJsxElement)
  case fragment(GenuiJsxFragment)

  var scheduleIndex: Int { 0 }
}

final class GenuiParser {
  let characters: [Character]
  let phase: GenuiDiagnosticPhase
  private(set) var current: GenuiToken
  private(set) var previousEnd: Int = 0

  init(source: String, phase: GenuiDiagnosticPhase) throws {
    self.characters = Array(source)
    self.phase = phase
    self.current = GenuiToken(kind: .end, start: 0, end: 0, lineBreakBefore: false)
    self.current = try lex(from: 0)
  }

  // MARK: - Convenience entry points

  /// Parse an expression source on its own (JSX holes, attribute values, template
  /// substitutions). The whole source must be one expression.
  static func parseExpressionString(_ source: String, offset: Int = 0, phase: GenuiDiagnosticPhase) throws -> GenuiExpr {
    let parser = try GenuiParser(source: source, phase: phase)
    do {
      let expression = try parser.parseExpression()
      guard parser.isEnd else { throw parser.error("unexpected token after expression") }
      return expression
    } catch let error as GenuiError {
      throw GenuiError(error.phase, error.message, offset: error.offset.map { $0 + offset } ?? offset)
    }
  }

  /// Parse a directive body (a list of statements) on its own.
  static func parseStatements(_ source: String, phase: GenuiDiagnosticPhase) throws -> [GenuiStmt] {
    let parser = try GenuiParser(source: source, phase: phase)
    return try parser.parseProgram()
  }

  /// Parse the view part of a surface: a JSX fragment wrapping the whole body.
  static func parseView(_ view: String) throws -> GenuiJsxFragment {
    let source = "<>\(view)</>"
    do {
      let parser = try GenuiParser(source: source, phase: .jsx)
      let expression = try parser.parseExpression()
      guard parser.isEnd else { throw parser.error("unexpected token after the surface view") }
      guard case .jsxFragment(let fragment) = expression else {
        throw GenuiError(.jsx, "surface view must be a JSX fragment")
      }
      return fragment
    } catch let error as GenuiError {
      // Diagnostic offsets refer to the view, not to the injected fragment wrapper.
      let adjusted = error.offset.map { max(0, $0 - 2) }
      throw GenuiError(error.phase, error.message, offset: adjusted)
    }
  }

  // MARK: - Token access

  var isEnd: Bool {
    if case .end = current.kind { return true }
    return false
  }

  func isPunctuation(_ text: String) -> Bool {
    if case .punctuation(let value) = current.kind, value == text { return true }
    return false
  }

  func identifierName() -> String? {
    if case .identifier(let name) = current.kind { return name }
    return nil
  }

  func isIdentifier(_ name: String? = nil) -> Bool {
    guard case .identifier(let value) = current.kind else { return false }
    if let name { return value == name }
    return true
  }

  @discardableResult
  func consumePunctuation(_ text: String) throws -> Bool {
    guard isPunctuation(text) else { return false }
    try advance()
    return true
  }

  func expectPunctuation(_ text: String) throws {
    guard isPunctuation(text) else { throw error("expected '\(text)'") }
    try advance()
  }

  func advance() throws {
    previousEnd = current.end
    current = try lex(from: current.end)
  }

  private struct Mark {
    let current: GenuiToken
    let previousEnd: Int
  }

  private func mark() -> Mark { Mark(current: current, previousEnd: previousEnd) }

  private func restore(_ mark: Mark) {
    current = mark.current
    previousEnd = mark.previousEnd
  }

  func error(_ message: String, offset: Int? = nil) -> GenuiError {
    GenuiError(phase, message, offset: offset ?? current.start)
  }

  // MARK: - Lexer

  private func isIdentifierStart(_ character: Character) -> Bool {
    character == "_" || character == "$" || character.isLetter
  }

  private func isIdentifierPart(_ character: Character) -> Bool {
    character == "_" || character == "$" || captureASCII(character) || character.isLetter || character.isNumber
  }

  private func captureASCII(_ character: Character) -> Bool {
    guard let scalar = character.unicodeScalars.first, character.unicodeScalars.count == 1 else { return false }
    return scalar.value < 128 && (character.isNumber || character.isLetter)
  }

  private func lex(from start: Int) throws -> GenuiToken {
    let count = characters.count
    var index = start
    var lineBreak = false
    while index < count {
      let character = characters[index]
      if character == "\n" {
        lineBreak = true
        index += 1
        continue
      }
      if character.isWhitespace {
        index += 1
        continue
      }
      if character == "/", index + 1 < count, characters[index + 1] == "/" {
        index = GenuiScanner.skipLineComment(characters, start: index + 2)
        lineBreak = true
        continue
      }
      if character == "/", index + 1 < count, characters[index + 1] == "*" {
        let end = GenuiScanner.skipBlockComment(characters, start: index + 2)
        guard end != -1 else { throw GenuiError(phase, "unterminated comment", offset: index) }
        index = end
        continue
      }
      break
    }
    guard index < count else {
      return GenuiToken(kind: .end, start: index, end: index, lineBreakBefore: lineBreak)
    }
    let character = characters[index]

    if isIdentifierStart(character) {
      var end = index + 1
      while end < count, isIdentifierPart(characters[end]) { end += 1 }
      let name = String(characters[index..<end])
      return GenuiToken(kind: .identifier(name), start: index, end: end, lineBreakBefore: lineBreak)
    }

    if character.isNumber || (character == "." && index + 1 < count && characters[index + 1].isNumber) {
      let (value, end) = try readNumber(index)
      return GenuiToken(kind: .number(value), start: index, end: end, lineBreakBefore: lineBreak)
    }

    if character == "'" || character == "\"" {
      let (value, end) = try readString(index, quote: character)
      return GenuiToken(kind: .string(value), start: index, end: end, lineBreakBefore: lineBreak)
    }

    if character == "`" {
      let (parts, end) = try readTemplate(index)
      return GenuiToken(kind: .template(parts), start: index, end: end, lineBreakBefore: lineBreak)
    }

    if let (text, length) = GenuiParser.punctuator(at: index, in: characters) {
      return GenuiToken(kind: .punctuation(text), start: index, end: index + length, lineBreakBefore: lineBreak)
    }

    throw GenuiError(phase, "unexpected character '\(character)'", offset: index)
  }

  private func readNumber(_ start: Int) throws -> (Double, Int) {
    let count = characters.count
    var index = start
    if characters[index] == "0", index + 1 < count {
      let marker = characters[index + 1]
      if marker == "x" || marker == "X" || marker == "b" || marker == "B" || marker == "o" || marker == "O" {
        let radix: Int
        switch marker {
        case "x", "X": radix = 16
        case "b", "B": radix = 2
        default: radix = 8
        }
        var end = index + 2
        while end < count, characters[end].isHexDigit(forRadix: radix) { end += 1 }
        let digits = String(characters[(index + 2)..<end])
        guard !digits.isEmpty, let value = UInt64(digits, radix: radix) else {
          throw GenuiError(phase, "invalid number literal", offset: start)
        }
        return (Double(value), end)
      }
    }
    while index < count, characters[index].isNumber { index += 1 }
    if index < count, characters[index] == "." {
      index += 1
      while index < count, characters[index].isNumber { index += 1 }
    }
    if index < count, characters[index] == "e" || characters[index] == "E" {
      var probe = index + 1
      if probe < count, characters[probe] == "+" || characters[probe] == "-" { probe += 1 }
      if probe < count, characters[probe].isNumber {
        probe += 1
        while probe < count, characters[probe].isNumber { probe += 1 }
        index = probe
      }
    }
    let text = String(characters[start..<index])
    guard let value = Double(text) else {
      throw GenuiError(phase, "invalid number literal", offset: start)
    }
    return (value, index)
  }

  private func readString(_ start: Int, quote: Character) throws -> (String, Int) {
    let count = characters.count
    var index = start + 1
    var output = ""
    while index < count {
      let character = characters[index]
      if character == "\\" {
        if let decoded = try readEscape(&index) {
          output.append(decoded)
        }
        continue
      }
      if character == quote { return (output, index + 1) }
      if character == "\n" { throw GenuiError(phase, "unterminated string literal", offset: start) }
      output.append(character)
      index += 1
    }
    throw GenuiError(phase, "unterminated string literal", offset: start)
  }

  private func readEscape(_ index: inout Int) throws -> Character? {
    let count = characters.count
    index += 1
    guard index < count else { throw GenuiError(phase, "unterminated escape", offset: index) }
    let escaped = characters[index]
    index += 1
    switch escaped {
    case "n": return "\n"
    case "t": return "\t"
    case "r": return "\r"
    case "b": return "\u{8}"
    case "f": return "\u{C}"
    case "v": return "\u{B}"
    case "0": return "\0"
    case "\\": return "\\"
    case "'": return "'"
    case "\"": return "\""
    case "`": return "`"
    case "$": return "$"
    case "\n": return nil  // line continuation
    case "x":
      return try readHexEscape(&index, digits: 2)
    case "u":
      if index < count, characters[index] == "{" {
        var end = index + 1
        var digits = ""
        while end < count, characters[end] != "}" {
          digits.append(characters[end])
          end += 1
        }
        guard end < count, let value = UInt32(digits, radix: 16), let scalar = Unicode.Scalar(value) else {
          throw GenuiError(phase, "invalid unicode escape", offset: index)
        }
        index = end + 1
        return Character(scalar)
      }
      return try readHexEscape(&index, digits: 4)
    default:
      return escaped
    }
  }

  private func readHexEscape(_ index: inout Int, digits: Int) throws -> Character {
    let count = characters.count
    guard index + digits <= count else { throw GenuiError(phase, "invalid escape", offset: index) }
    let text = String(characters[index..<(index + digits)])
    guard let value = UInt32(text, radix: 16), let scalar = Unicode.Scalar(value) else {
      throw GenuiError(phase, "invalid escape", offset: index)
    }
    index += digits
    return Character(scalar)
  }

  private func readTemplate(_ start: Int) throws -> ([GenuiRawTemplatePart], Int) {
    let count = characters.count
    var index = start + 1
    var parts: [GenuiRawTemplatePart] = []
    var text = ""
    while index < count {
      let character = characters[index]
      if character == "\\" {
        if let escaped = try readEscape(&index) {
          text.append(escaped)
        }
        continue
      }
      if character == "`" {
        if !text.isEmpty { parts.append(.text(text)) }
        return (parts, index + 1)
      }
      if character == "$", index + 1 < count, characters[index + 1] == "{" {
        if !text.isEmpty {
          parts.append(.text(text))
          text = ""
        }
        let end = GenuiScanner.scanBalanced(characters, open: index + 1)
        guard end != -1 else { throw GenuiError(phase, "unterminated template expression", offset: index) }
        let expression = String(characters[(index + 2)..<(end - 1)])
        parts.append(.expression(expression))
        index = end
        continue
      }
      text.append(character)
      index += 1
    }
    throw GenuiError(phase, "unterminated template literal", offset: start)
  }

  private static let punctuators: [String] = [
    ">>>=", "===", "!==", "**=", "<<=", ">>=", "&&=", "||=", "??=", "...",
    "=>", "==", "!=", "<=", ">=", "&&", "||", "??", "?.", "**", "<<", ">>", ">>>",
    "++", "--", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=",
    "(", ")", "{", "}", "[", "]", ";", ",", ".", "<", ">", "+", "-", "*", "/", "%",
    "&", "|", "^", "!", "~", "?", ":", "=",
  ]

  private static func punctuator(at index: Int, in characters: [Character]) -> (String, Int)? {
    for candidate in punctuators {
      let candidateCharacters = Array(candidate)
      guard index + candidateCharacters.count <= characters.count else { continue }
      var matches = true
      for offset in 0..<candidateCharacters.count where characters[index + offset] != candidateCharacters[offset] {
        matches = false
        break
      }
      if matches { return (candidate, candidateCharacters.count) }
    }
    return nil
  }

  // MARK: - Statements

  func parseProgram() throws -> [GenuiStmt] {
    var statements: [GenuiStmt] = []
    while !isEnd {
      if try consumePunctuation(";") { continue }
      statements.append(try parseStatement())
    }
    return statements
  }

  private func parseBlockStatements() throws -> [GenuiStmt] {
    try expectPunctuation("{")
    var statements: [GenuiStmt] = []
    while !isPunctuation("}") {
      guard !isEnd else { throw error("unterminated block") }
      if try consumePunctuation(";") { continue }
      statements.append(try parseStatement())
    }
    try expectPunctuation("}")
    return statements
  }

  private func parseStatement() throws -> GenuiStmt {
    if isPunctuation("{") {
      return .block(try parseBlockStatements())
    }
    if try consumePunctuation(";") { return .empty }
    if let name = identifierName() {
      switch name {
      case "const", "let", "var":
        return try parseVariableStatement()
      case "return":
        try advance()
        if isEnd || isPunctuation(";") || isPunctuation("}") || current.lineBreakBefore {
          try consumePunctuation(";")
          return .returnStatement(nil)
        }
        let value = try parseExpression()
        try consumePunctuation(";")
        return .returnStatement(value)
      case "if":
        try advance()
        try expectPunctuation("(")
        let test = try parseExpression()
        try expectPunctuation(")")
        let consequent = try parseStatement()
        var alternate: GenuiStmt?
        if isIdentifier("else") {
          try advance()
          alternate = try parseStatement()
        }
        return .ifStatement(test: test, consequent: consequent, alternate: alternate)
      case "for":
        return try parseForStatement()
      case "while":
        try advance()
        try expectPunctuation("(")
        let test = try parseExpression()
        try expectPunctuation(")")
        return .whileStatement(test: test, body: try parseStatement())
      case "do":
        try advance()
        let body = try parseStatement()
        guard isIdentifier("while") else { throw error("expected 'while'") }
        try advance()
        try expectPunctuation("(")
        let test = try parseExpression()
        try expectPunctuation(")")
        try consumePunctuation(";")
        return .doWhileStatement(body: body, test: test)
      case "break":
        try advance()
        try consumePunctuation(";")
        return .breakStatement
      case "continue":
        try advance()
        try consumePunctuation(";")
        return .continueStatement
      case "throw":
        try advance()
        let value = try parseExpression()
        try consumePunctuation(";")
        return .throwStatement(value)
      case "function":
        // A function declaration is not part of the contract; only expressions are.
        throw error("statement 'function' is not supported")
      default:
        break
      }
    }
    let expression = try parseExpression()
    try consumePunctuation(";")
    return .expression(expression)
  }

  private func parseVariableStatement() throws -> GenuiStmt {
    let kind = identifierName() ?? "var"
    try advance()
    var declarations: [GenuiVariableDeclarator] = []
    repeat {
      let pattern = try parsePattern()
      var initializer: GenuiExpr?
      if try consumePunctuation("=") {
        initializer = try parseAssignment()
      }
      declarations.append(GenuiVariableDeclarator(pattern: pattern, initializer: initializer))
    } while try consumePunctuation(",")
    try consumePunctuation(";")
    return .variable(kind: kind, declarations: declarations)
  }

  private func parseForStatement() throws -> GenuiStmt {
    try advance()
    try expectPunctuation("(")
    if let name = identifierName() {
      if name == "const" || name == "let" || name == "var" {
        let kind = name
        try advance()
        let pattern = try parsePattern()
        if isIdentifier("of") {
          try advance()
          let right = try parseExpression()
          try expectPunctuation(")")
          let body = try parseStatement()
          return .forOfStatement(left: .declaration(kind: kind, pattern: pattern), right: right, body: body)
        }
        var initializer: GenuiExpr?
        if try consumePunctuation("=") {
          initializer = try parseAssignment()
        }
        var declarations = [GenuiVariableDeclarator(pattern: pattern, initializer: initializer)]
        while try consumePunctuation(",") {
          let nextPattern = try parsePattern()
          var nextInitializer: GenuiExpr?
          if try consumePunctuation("=") { nextInitializer = try parseAssignment() }
          declarations.append(GenuiVariableDeclarator(pattern: nextPattern, initializer: nextInitializer))
        }
        try expectPunctuation(";")
        return try finishForStatement(initializer: .variable(kind: kind, declarations: declarations))
      }
    }
    var initializer: GenuiStmt?
    if !isPunctuation(";") {
      let expression = try parseExpression()
      if isIdentifier("of") {
        guard case .identifier(let name) = expression else {
          throw error("for..of target must be a local variable")
        }
        try advance()
        let right = try parseExpression()
        try expectPunctuation(")")
        let body = try parseStatement()
        return .forOfStatement(left: .pattern(.identifier(name)), right: right, body: body)
      }
      initializer = .expression(expression)
    }
    try expectPunctuation(";")
    return try finishForStatement(initializer: initializer)
  }

  private func finishForStatement(initializer: GenuiStmt?) throws -> GenuiStmt {
    var test: GenuiExpr?
    if !isPunctuation(";") { test = try parseExpression() }
    try expectPunctuation(";")
    var update: GenuiExpr?
    if !isPunctuation(")") { update = try parseExpression() }
    try expectPunctuation(")")
    let body = try parseStatement()
    return .forStatement(initializer: initializer, test: test, update: update, body: body)
  }

  // MARK: - Patterns

  func parsePattern() throws -> GenuiPattern {
    if try consumePunctuation("...") {
      return .rest(try parsePattern())
    }
    if isPunctuation("[") {
      try advance()
      var elements: [GenuiPattern?] = []
      while !isPunctuation("]") {
        if try consumePunctuation(",") {
          elements.append(nil)
          continue
        }
        elements.append(try parsePattern())
        if !isPunctuation("]") { try expectPunctuation(",") }
      }
      try expectPunctuation("]")
      return .array(elements)
    }
    if isPunctuation("{") {
      try advance()
      var properties: [(key: String, pattern: GenuiPattern)] = []
      while !isPunctuation("}") {
        if try consumePunctuation("...") {
          _ = try parsePattern()  // rest properties are parsed and ignored, as in the reference binder
        } else {
          let key = try parsePropertyName()
          if try consumePunctuation(":") {
            properties.append((key: key, pattern: try parsePattern()))
          } else {
            properties.append((key: key, pattern: .identifier(key)))
          }
        }
        if !isPunctuation("}") { try expectPunctuation(",") }
      }
      try expectPunctuation("}")
      return .object(properties)
    }
    guard case .identifier(let name) = current.kind else { throw error("expected a binding name") }
    try advance()
    if try consumePunctuation("=") {
      return .assignment(.identifier(name), try parseAssignment())
    }
    return .identifier(name)
  }

  private func parsePropertyName() throws -> String {
    switch current.kind {
    case .identifier(let name): try advance(); return name
    case .string(let value): try advance(); return value
    case .number(let value): try advance(); return GenuiNumberFormat.string(value)
    default: throw error("expected a property name")
    }
  }

  // MARK: - Expressions

  func parseExpression() throws -> GenuiExpr {
    let first = try parseAssignment()
    guard isPunctuation(",") else { return first }
    var list = [first]
    while try consumePunctuation(",") {
      list.append(try parseAssignment())
    }
    return .sequence(list)
  }

  func parseAssignment() throws -> GenuiExpr {
    let left = try parseConditional()
    if let op = GenuiParser.assignmentOperator(current) {
      guard case .identifier(let name) = left else {
        throw error("only local variable assignment is supported")
      }
      try advance()
      let value = try parseAssignment()
      return .assignment(target: name, operator: op, value: value)
    }
    return left
  }

  private static func assignmentOperator(_ token: GenuiToken) -> String? {
    guard case .punctuation(let text) = token.kind else { return nil }
    switch text {
    case "=", "+=", "-=", "*=", "/=", "%=", "**=", "<<=", ">>=", ">>>=", "&=", "|=", "^=", "&&=", "||=", "??=":
      return text
    default:
      return nil
    }
  }

  private func parseConditional() throws -> GenuiExpr {
    let test = try parseBinary(minimumPrecedence: 1)
    guard try consumePunctuation("?") else { return test }
    let consequent = try parseAssignment()
    try expectPunctuation(":")
    let alternate = try parseAssignment()
    return .conditional(test: test, consequent: consequent, alternate: alternate)
  }

  private static let binaryOperators: [String: (precedence: Int, rightAssociative: Bool)] = [
    "??": (1, false), "||": (2, false), "&&": (3, false),
    "|": (4, false), "^": (5, false), "&": (6, false),
    "==": (7, false), "!=": (7, false), "===": (7, false), "!==": (7, false),
    "<": (8, false), ">": (8, false), "<=": (8, false), ">=": (8, false), "in": (8, false), "instanceof": (8, false),
    "<<": (9, false), ">>": (9, false), ">>>": (9, false),
    "+": (10, false), "-": (10, false),
    "*": (11, false), "/": (11, false), "%": (11, false),
    "**": (12, true),
  ]

  private static func binaryOperator(_ token: GenuiToken) -> (String, Int, Bool)? {
    let name: String
    switch token.kind {
    case .punctuation(let text): name = text
    case .identifier(let text): name = text
    default: return nil
    }
    guard let entry = binaryOperators[name] else { return nil }
    return (name, entry.precedence, entry.rightAssociative)
  }

  private func parseBinary(minimumPrecedence: Int) throws -> GenuiExpr {
    var left = try parseUnary()
    while let (op, precedence, rightAssociative) = GenuiParser.binaryOperator(current), precedence >= minimumPrecedence {
      try advance()
      let right = try parseBinary(minimumPrecedence: rightAssociative ? precedence : precedence + 1)
      switch op {
      case "&&", "||", "??":
        left = .logical(operator: op, left, right)
      default:
        left = .binary(operator: op, left, right)
      }
    }
    return left
  }

  private func parseUnary() throws -> GenuiExpr {
    if case .punctuation(let text) = current.kind {
      switch text {
      case "!", "-", "+", "~":
        try advance()
        return .unary(operator: text, try parseUnary())
      case "++", "--":
        try advance()
        guard case .identifier(let name) = current.kind else {
          throw error("only local variable update is supported")
        }
        try advance()
        return .update(target: name, operator: text, prefix: true)
      default:
        break
      }
    }
    if case .identifier(let name) = current.kind, name == "typeof" || name == "void" {
      try advance()
      return .unary(operator: name, try parseUnary())
    }
    return try parsePostfix()
  }

  private func parsePostfix() throws -> GenuiExpr {
    var expression = try parsePrimary()
    while true {
      if isPunctuation(".") {
        try advance()
        guard case .identifier(let name) = current.kind else { throw error("expected a property name") }
        try advance()
        expression = .member(object: expression, key: .name(name), optional: false)
        continue
      }
      if isPunctuation("?.") {
        try advance()
        if isPunctuation("(") {
          let arguments = try parseArguments()
          expression = .call(callee: expression, arguments: arguments, optional: true)
          continue
        }
        if isPunctuation("[") {
          try advance()
          let key = try parseExpression()
          try expectPunctuation("]")
          expression = .member(object: expression, key: .computed(key), optional: true)
          continue
        }
        guard case .identifier(let name) = current.kind else { throw error("expected a property name") }
        try advance()
        expression = .member(object: expression, key: .name(name), optional: true)
        continue
      }
      if isPunctuation("[") {
        try advance()
        let key = try parseExpression()
        try expectPunctuation("]")
        expression = .member(object: expression, key: .computed(key), optional: false)
        continue
      }
      if isPunctuation("(") {
        let arguments = try parseArguments()
        expression = .call(callee: expression, arguments: arguments, optional: false)
        continue
      }
      if isPunctuation("++") || isPunctuation("--") {
        guard case .identifier(let name) = expression else {
          throw error("only local variable update is supported")
        }
        let op: String
        if case .punctuation(let text) = current.kind { op = text } else { break }
        try advance()
        expression = .update(target: name, operator: op, prefix: false)
        continue
      }
      break
    }
    return expression
  }

  private func parseArguments() throws -> [GenuiCallArgument] {
    try expectPunctuation("(")
    var arguments: [GenuiCallArgument] = []
    while !isPunctuation(")") {
      guard !isEnd else { throw error("unterminated argument list") }
      if try consumePunctuation("...") {
        arguments.append(.spread(try parseAssignment()))
      } else {
        arguments.append(.value(try parseAssignment()))
      }
      if !isPunctuation(")") { try expectPunctuation(",") }
    }
    try expectPunctuation(")")
    return arguments
  }

  private func parsePrimary() throws -> GenuiExpr {
    switch current.kind {
    case .number(let value):
      try advance()
      return .literal(.number(value))
    case .string(let value):
      try advance()
      return .literal(.string(value))
    case .template(let parts):
      try advance()
      var parsed: [GenuiTemplatePart] = []
      for part in parts {
        switch part {
        case .text(let text):
          parsed.append(.text(text))
        case .expression(let source):
          parsed.append(.expression(try GenuiParser.parseExpressionString(source, phase: phase)))
        }
      }
      return .template(parsed)
    case .punctuation("("):
      return try parseParenthesizedOrArrow()
    case .punctuation("["):
      return try parseArrayLiteral()
    case .punctuation("{"):
      return try parseObjectLiteral()
    case .punctuation("<"):
      return try parseJsxExpression()
    case .punctuation("..."):
      try advance()
      return .spread(try parseAssignment())
    case .punctuation(let text):
      if text == "!" || text == "-" || text == "+" || text == "~" || text == "++" || text == "--" {
        return try parseUnary()
      }
      throw error("unexpected token '\(text)'")
    case .identifier(let name):
      if name == "function" {
        return try parseFunctionExpression()
      }
      if name == "typeof" || name == "void" {
        return try parseUnary()
      }
      if name == "new" || name == "class" || name == "async" || name == "await" || name == "import" {
        throw error("'\(name)' is not supported in a surface")
      }
      try advance()
      if isPunctuation("=>") {
        try advance()
        let body = try parseArrowBody()
        return .arrow(parameters: [.identifier(name)], body: body)
      }
      switch name {
      case "true": return .literal(.boolean(true))
      case "false": return .literal(.boolean(false))
      case "null": return .literal(.null)
      case "undefined": return .literal(.undefined)
      case "NaN": return .literal(.nan)
      case "Infinity": return .literal(.number(.infinity))
      default: return .identifier(name)
      }
    case .end:
      throw error("unexpected end of source")
    }
  }

  private func parseParenthesizedOrArrow() throws -> GenuiExpr {
    let saved = mark()
    try advance()  // "("
    var parameters: [GenuiPattern] = []
    var isParameterList = true
    while !isPunctuation(")") {
      guard let pattern = try? parsePattern() else {
        isParameterList = false
        break
      }
      parameters.append(pattern)
      if !isPunctuation(")") {
        if isPunctuation(",") {
          try advance()
        } else {
          isParameterList = false
          break
        }
      }
    }
    if isParameterList, isPunctuation(")") {
      try advance()
      if isPunctuation("=>") {
        try advance()
        let body = try parseArrowBody()
        return .arrow(parameters: parameters, body: body)
      }
    }
    restore(saved)
    try expectPunctuation("(")
    let expression = try parseExpression()
    try expectPunctuation(")")
    return expression
  }

  private func parseArrowBody() throws -> GenuiFunctionBody {
    if isPunctuation("{") {
      return .block(try parseBlockStatements())
    }
    return .expression(try parseAssignment())
  }

  private func parseFunctionExpression() throws -> GenuiExpr {
    try advance()  // "function"
    var name: String?
    if case .identifier(let value) = current.kind {
      name = value
      try advance()
    }
    try expectPunctuation("(")
    var parameters: [GenuiPattern] = []
    while !isPunctuation(")") {
      parameters.append(try parsePattern())
      if !isPunctuation(")") { try expectPunctuation(",") }
    }
    try expectPunctuation(")")
    let body = try parseBlockStatements()
    return .function(name: name, parameters: parameters, body: .block(body))
  }

  private func parseArrayLiteral() throws -> GenuiExpr {
    try advance()  // "["
    var elements: [GenuiExpr?] = []
    while !isPunctuation("]") {
      guard !isEnd else { throw error("unterminated array literal") }
      if try consumePunctuation(",") {
        elements.append(nil)
        continue
      }
      elements.append(try parseAssignment())
      if !isPunctuation("]") { try expectPunctuation(",") }
    }
    try expectPunctuation("]")
    return .array(elements)
  }

  private func parseObjectLiteral() throws -> GenuiExpr {
    try advance()  // "{"
    var entries: [GenuiObjectEntry] = []
    while !isPunctuation("}") {
      guard !isEnd else { throw error("unterminated object literal") }
      if try consumePunctuation("...") {
        entries.append(.spread(try parseAssignment()))
      } else if try consumePunctuation("[") {
        let key = try parseAssignment()
        try expectPunctuation("]")
        try expectPunctuation(":")
        entries.append(.computed(key: key, value: try parseAssignment()))
      } else {
        let key = try parsePropertyName()
        if try consumePunctuation(":") {
          entries.append(.property(key: key, value: try parseAssignment()))
        } else {
          entries.append(.property(key: key, value: .identifier(key)))
        }
      }
      if !isPunctuation("}") { try expectPunctuation(",") }
    }
    try expectPunctuation("}")
    return .object(entries)
  }

  // MARK: - JSX

  /// Parse a JSX element or fragment starting at the `<` raw index, leaving the
  /// parser positioned on the token after the closing `>`.
  private func parseJsxExpression() throws -> GenuiExpr {
    let start = current.start
    let (node, end) = try parseJsxNode(lessThan: start)
    previousEnd = end
    current = try lex(from: end)
    switch node {
    case .element(let element): return .jsxElement(element)
    case .fragment(let fragment): return .jsxFragment(fragment)
    }
  }

  func parseJsxNode(lessThan: Int) throws -> (node: GenuiJsxNode, end: Int) {
    let count = characters.count
    var index = lessThan + 1
    guard index < count else { throw GenuiError(phase, "unterminated element", offset: lessThan) }
    index = skipSpace(index)
    if index < count, characters[index] == ">" {
      let (children, end) = try parseJsxChildren(openEnd: index + 1, closingTag: nil, offset: lessThan)
      return (.fragment(GenuiJsxFragment(children: children)), end)
    }
    guard let (tag, afterName) = readTagName(index) else {
      throw GenuiError(phase, "invalid element name", offset: index)
    }
    let (element, end) = try parseJsxElementTail(tag: tag, afterName: afterName, offset: lessThan)
    return (.element(element), end)
  }

  private func parseJsxElementTail(tag: String, afterName: Int, offset: Int) throws -> (GenuiJsxElement, Int) {
    let count = characters.count
    var index = afterName
    var props: [GenuiJsxProp] = []
    while true {
      index = skipSpace(index)
      guard index < count else { throw GenuiError(phase, "unterminated element <\(tag)>", offset: offset) }
      let character = characters[index]
      if character == "/" {
        guard index + 1 < count, characters[index + 1] == ">" else {
          throw GenuiError(phase, "invalid self-closing tag <\(tag)>", offset: index)
        }
        return (GenuiJsxElement(tag: tag, props: props, children: []), index + 2)
      }
      if character == ">" {
        let (children, end) = try parseJsxChildren(openEnd: index + 1, closingTag: tag, offset: offset)
        return (GenuiJsxElement(tag: tag, props: props, children: children), end)
      }
      if character == "{" {
        let end = GenuiScanner.scanBalanced(characters, open: index)
        guard end != -1 else {
          throw GenuiError(phase, "unterminated spread attribute", offset: index)
        }
        let inner = String(characters[(index + 1)..<(end - 1)]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard inner.hasPrefix("...") else {
          throw GenuiError(phase, "unsupported attribute expression on <\(tag)>", offset: index)
        }
        let expression = try GenuiParser.parseExpressionString(
          String(inner.dropFirst(3)), offset: index, phase: phase)
        props.append(.spread(expression))
        index = end
        continue
      }
      guard let (name, afterAttribute) = readAttributeName(index) else {
        throw GenuiError(phase, "invalid attribute on <\(tag)>", offset: index)
      }
      index = skipSpace(afterAttribute)
      var value: GenuiJsxAttributeValue = .literal(.boolean(true))
      if index < count, characters[index] == "=" {
        index = skipSpace(index + 1)
        guard index < count else {
          throw GenuiError(phase, "missing value for '\(name)'", offset: index)
        }
        let next = characters[index]
        if next == "\"" || next == "'" {
          guard let close = findQuote(next, from: index + 1) else {
            throw GenuiError(phase, "unterminated attribute string for '\(name)'", offset: index)
          }
          value = .literal(.string(String(characters[(index + 1)..<close])))
          index = close + 1
        } else if next == "{" {
          let end = GenuiScanner.scanBalanced(characters, open: index)
          guard end != -1 else {
            throw GenuiError(phase, "unterminated attribute expression for '\(name)'", offset: index)
          }
          let inner = String(characters[(index + 1)..<(end - 1)]).trimmingCharacters(in: .whitespacesAndNewlines)
          if inner.isEmpty || GenuiParser.isEmptyHole(inner) {
            value = .literal(.boolean(true))
          } else {
            value = .expression(try GenuiParser.parseExpressionString(inner, offset: index, phase: phase))
          }
          index = end
        } else {
          throw GenuiError(phase, "unsupported attribute value for '\(name)'", offset: index)
        }
      }
      props.append(.attribute(GenuiJsxAttribute(name: name, value: value)))
    }
  }

  private func parseJsxChildren(openEnd: Int, closingTag: String?, offset: Int) throws -> ([GenuiJsxChild], Int) {
    let count = characters.count
    var index = openEnd
    var textStart = index
    var children: [GenuiJsxChild] = []

    func flush(_ end: Int) {
      guard end > textStart else { return }
      if let text = GenuiParser.cleanJsxText(String(characters[textStart..<end])) {
        children.append(.text(text))
      }
    }

    while index < count {
      let character = characters[index]
      if character == "<", index + 1 < count, characters[index + 1] == "/" {
        flush(index)
        var cursor = skipSpace(index + 2)
        if let closingTag {
          guard let (name, afterName) = readTagName(cursor), name == closingTag else {
            throw GenuiError(phase, "mismatched closing tag, expected </\(closingTag)>", offset: index)
          }
          cursor = skipSpace(afterName)
          guard cursor < count, characters[cursor] == ">" else {
            throw GenuiError(phase, "invalid closing tag for <\(closingTag)>", offset: index)
          }
          return (children, cursor + 1)
        }
        guard cursor < count, characters[cursor] == ">" else {
          throw GenuiError(phase, "invalid closing fragment tag", offset: index)
        }
        return (children, cursor + 1)
      }
      if character == "<" {
        flush(index)
        let nested = try parseJsxNode(lessThan: index)
        switch nested.node {
        case .element(let element): children.append(.element(element))
        case .fragment(let fragment): children.append(.fragment(fragment))
        }
        index = nested.end
        textStart = index
        continue
      }
      if character == "{" {
        flush(index)
        let end = GenuiScanner.scanBalanced(characters, open: index)
        guard end != -1 else {
          throw GenuiError(phase, "unbalanced '{' in element children", offset: index)
        }
        let inner = String(characters[(index + 1)..<(end - 1)])
        let trimmed = inner.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, !GenuiParser.isEmptyHole(trimmed) {
          let source = trimmed.hasPrefix("...") ? String(trimmed.dropFirst(3)) : trimmed
          let expression = try GenuiParser.parseExpressionString(source, offset: index, phase: phase)
          children.append(.expression(expression))
        }
        index = end
        textStart = index
        continue
      }
      index += 1
    }
    if let closingTag {
      throw GenuiError(phase, "unclosed element <\(closingTag)>", offset: offset)
    }
    throw GenuiError(phase, "unclosed fragment", offset: offset)
  }

  private func skipSpace(_ start: Int) -> Int {
    var index = start
    while index < characters.count, characters[index].isWhitespace { index += 1 }
    return index
  }

  private func readTagName(_ start: Int) -> (String, Int)? {
    let count = characters.count
    guard start < count, characters[start].isLetter || characters[start] == "_" else { return nil }
    var index = start + 1
    while index < count {
      let character = characters[index]
      if character.isLetter || character.isNumber || character == "_" || character == "-" || character == "."
        || character == ":" || character == "$"
      {
        index += 1
      } else {
        break
      }
    }
    return (String(characters[start..<index]), index)
  }

  private func readAttributeName(_ start: Int) -> (String, Int)? {
    let count = characters.count
    guard start < count, characters[start].isLetter || characters[start] == "_" else { return nil }
    var index = start + 1
    while index < count {
      let character = characters[index]
      if character.isLetter || character.isNumber || character == "_" || character == "-" || character == ":" {
        index += 1
      } else {
        break
      }
    }
    return (String(characters[start..<index]), index)
  }

  private func findQuote(_ quote: Character, from start: Int) -> Int? {
    var index = start
    while index < characters.count {
      if characters[index] == quote { return index }
      index += 1
    }
    return nil
  }

  /// A `{expr}` hole that holds only whitespace or comments renders nothing.
  static func isEmptyHole(_ source: String) -> Bool {
    let characters = Array(source)
    var index = 0
    while index < characters.count {
      let character = characters[index]
      if character.isWhitespace {
        index += 1
        continue
      }
      if character == "/", index + 1 < characters.count, characters[index + 1] == "/" {
        index = GenuiScanner.skipLineComment(characters, start: index + 2)
        continue
      }
      if character == "/", index + 1 < characters.count, characters[index + 1] == "*" {
        let end = GenuiScanner.skipBlockComment(characters, start: index + 2)
        if end == -1 { return false }
        index = end
        continue
      }
      return false
    }
    return true
  }

  /// Standard JSX literal child whitespace normalization (React/Babel
  /// `cleanJSXElementLiteralChild`): tabs become spaces, leading spaces on lines
  /// after a newline and trailing spaces on lines before a newline are trimmed,
  /// empty lines drop, and remaining lines join with a single space. Inline spaces
  /// on a single line (e.g. around `{expr}`) are preserved.
  static func cleanJsxText(_ raw: String) -> String? {
    guard !raw.isEmpty else { return nil }
    let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map { Array($0) }
    var lastNonEmptyLine = 0
    for (index, line) in lines.enumerated() where line.contains(where: { $0 != " " && $0 != "\t" }) {
      lastNonEmptyLine = index
    }
    var output = ""
    for (index, rawLine) in lines.enumerated() {
      var line = rawLine.map { $0 == "\t" ? " " : $0 }
      if index > 0 {
        while let first = line.first, first == " " { line.removeFirst() }
      }
      if index < lines.count - 1 {
        while let last = line.last, last == " " { line.removeLast() }
      }
      guard !line.isEmpty else { continue }
      output.append(contentsOf: line)
      if index != lastNonEmptyLine { output.append(" ") }
    }
    return output.isEmpty ? nil : output
  }
}

private extension Character {
  func isHexDigit(forRadix radix: Int) -> Bool {
    guard let scalar = unicodeScalars.first, unicodeScalars.count == 1 else { return false }
    switch scalar.value {
    case 48...57: return true
    case 65...70: return radix == 16
    case 97...102: return radix == 16
    default: return false
    }
  }
}
