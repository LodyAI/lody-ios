import Foundation

// Tolerant parse of a view that may still be streaming. Where `GenuiParser.parseView`
// requires the whole fragment to be valid, `GenuiPartialView.parse` commits what is
// complete: an element mounts when its open tag closes, children stream into open
// elements, and the unparseable tail is returned as `pending` for the host to hide.
// Malformed-but-complete constructs hold the tail too; the committed compile reports
// them as diagnostics.

struct GenuiPartialViewResult {
  /// The committed children of a `#fragment` root.
  let children: [GenuiJsxChild]
  /// Trailing source that has not committed yet.
  let pending: String
  let diagnostics: [GenuiDiagnostic]
}

enum GenuiPartialView {
  /// Mutable node used while scanning, so an open element is already visible in its
  /// parent while later children stream into it.
  private final class OpenNode {
    let tag: String
    let props: [GenuiJsxProp]
    var children: [OpenChild] = []

    init(tag: String, props: [GenuiJsxProp]) {
      self.tag = tag
      self.props = props
    }

    func snapshot() -> GenuiJsxElement {
      GenuiJsxElement(tag: tag, props: props, children: children.map { $0.snapshot() })
    }
  }

  private enum OpenChild {
    case text(String)
    case expression(GenuiExpr)
    case node(OpenNode)

    func snapshot() -> GenuiJsxChild {
      switch self {
      case .text(let text): return .text(text)
      case .expression(let expression): return .expression(expression)
      case .node(let node): return .element(node.snapshot())
      }
    }
  }

  private enum TagScan {
    case pending
    case open(tag: String, props: [GenuiJsxProp])
    case selfClosing(tag: String, props: [GenuiJsxProp])
    case close(String)
  }

  static func parse(_ view: String) -> GenuiPartialViewResult {
    let characters = Array(view)
    let count = characters.count
    let root = OpenNode(tag: "#fragment", props: [])
    var stack: [OpenNode] = [root]
    var diagnostics: [GenuiDiagnostic] = []
    var pending = ""
    var index = 0
    var textStart = 0

    func append(_ child: OpenChild) {
      stack[stack.count - 1].children.append(child)
    }

    func flushText(_ end: Int) {
      guard end > textStart else { return }
      if let text = GenuiParser.cleanJsxText(String(characters[textStart..<end])) {
        append(.text(text))
      }
    }

    while index < count {
      let character = characters[index]
      if character == "<" {
        guard let tag = scanTag(characters, start: index) else {
          index += 1
          continue
        }
        flushText(index)
        switch tag.kind {
        case .pending:
          pending = String(characters[index...])
          index = count
        case .close(let name):
          closeElement(&stack, name: name)
          index = tag.end
        case .open(let name, let props):
          let node = OpenNode(tag: name, props: props)
          append(.node(node))
          stack.append(node)
          index = tag.end
        case .selfClosing(let name, let props):
          append(.node(OpenNode(tag: name, props: props)))
          index = tag.end
        }
        textStart = index
        continue
      }
      if character == "{" {
        let end = GenuiScanner.scanBalanced(characters, open: index)
        if end == -1 {
          flushText(index)
          pending = String(characters[index...])
          index = count
          break
        }
        flushText(index)
        let inner = String(characters[(index + 1)..<(end - 1)])
        let trimmedSource = inner.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSource.isEmpty, !GenuiParser.isEmptyHole(trimmedSource) {
          let source = trimmedSource.hasPrefix("...") ? String(trimmedSource.dropFirst(3)) : inner
          if let expression = try? GenuiParser.parseExpressionString(source, offset: index + 1, phase: .jsx) {
            append(.expression(expression))
          } else {
            diagnostics.append(GenuiDiagnostic(.jsx, "invalid expression", offset: index))
          }
        }
        index = end
        textStart = index
        continue
      }
      index += 1
    }
    if pending.isEmpty {
      flushText(count)
    }
    let committed = root.children.map { $0.snapshot() }
    return GenuiPartialViewResult(children: committed, pending: pending, diagnostics: diagnostics)
  }

  /// Close the nearest open element with `name`; its committed content stays in the
  /// parent, which is why the open node was appended the moment its tag completed.
  private static func closeElement(_ stack: inout [OpenNode], name: String) {
    for depth in stride(from: stack.count - 1, through: 1, by: -1) {
      guard stack[depth].tag == name else { continue }
      stack.removeSubrange(depth..<stack.count)
      return
    }
  }

  private static func scanTag(_ characters: [Character], start: Int) -> (kind: TagScan, end: Int)? {
    let count = characters.count
    var index = start + 1
    guard index < count else { return (.pending, count) }
    if characters[index] == "/" {
      index += 1
      guard index < count else { return (.pending, count) }
      if characters[index] == ">" {
        return (.close("#fragment"), index + 1)
      }
      guard let (name, afterName) = readTagName(characters, at: index) else { return nil }
      index = skipSpace(characters, afterName)
      guard index < count else { return (.pending, count) }
      guard characters[index] == ">" else { return nil }
      return (.close(name), index + 1)
    }
    if characters[index] == ">" {
      return (.open(tag: "#fragment", props: []), index + 1)
    }
    guard let (name, afterName) = readTagName(characters, at: index) else { return nil }
    index = afterName
    var props: [GenuiJsxProp] = []
    while true {
      index = skipSpace(characters, index)
      guard index < count else { return (.pending, count) }
      let character = characters[index]
      if character == ">" {
        return (.open(tag: name, props: props), index + 1)
      }
      if character == "/" {
        guard index + 1 < count else { return (.pending, count) }
        if characters[index + 1] == ">" {
          // Self-closing: the element is complete and has no children.
          return (.selfClosing(tag: name, props: props), index + 2)
        }
        return (.pending, count)
      }
      if character == "{" {
        let end = GenuiScanner.scanBalanced(characters, open: index)
        guard end != -1 else { return (.pending, count) }
        let inner = String(characters[(index + 1)..<(end - 1)]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard inner.hasPrefix("..."),
          let expression = try? GenuiParser.parseExpressionString(
            String(inner.dropFirst(3)), offset: index + 1, phase: .jsx)
        else { return (.pending, count) }
        props.append(.spread(expression))
        index = end
        continue
      }
      guard let (attribute, afterAttribute) = readAttributeName(characters, at: index) else {
        return (.pending, count)
      }
      index = skipSpace(characters, afterAttribute)
      guard index < count else { return (.pending, count) }
      guard characters[index] == "=" else {
        props.append(.attribute(GenuiJsxAttribute(name: attribute, value: .literal(.boolean(true)))))
        continue
      }
      index = skipSpace(characters, index + 1)
      guard index < count else { return (.pending, count) }
      let valueCharacter = characters[index]
      if valueCharacter == "\"" || valueCharacter == "'" {
        var close = index + 1
        while close < count, characters[close] != valueCharacter { close += 1 }
        guard close < count else { return (.pending, count) }
        let value = String(characters[(index + 1)..<close])
        props.append(.attribute(GenuiJsxAttribute(name: attribute, value: .literal(.string(value)))))
        index = close + 1
        continue
      }
      if valueCharacter == "{" {
        let end = GenuiScanner.scanBalanced(characters, open: index)
        guard end != -1 else { return (.pending, count) }
        let inner = String(characters[(index + 1)..<(end - 1)]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let expression = try? GenuiParser.parseExpressionString(inner, offset: index + 1, phase: .jsx) else {
          return (.pending, count)
        }
        props.append(.attribute(GenuiJsxAttribute(name: attribute, value: .expression(expression))))
        index = end
        continue
      }
      return (.pending, count)
    }
  }

  private static func readTagName(_ characters: [Character], at start: Int) -> (String, Int)? {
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

  private static func readAttributeName(_ characters: [Character], at start: Int) -> (String, Int)? {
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

  private static func skipSpace(_ characters: [Character], _ start: Int) -> Int {
    var index = start
    while index < characters.count, characters[index].isWhitespace { index += 1 }
    return index
  }
}
