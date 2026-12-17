import Foundation
import MarkdownParser

/// Markdown as it should sound: prose stays, while code blocks, tables, link
/// destinations, images and bare URLs become short spoken cues or disappear.
enum MarkdownSpeechText {
  static let limit = 20_000
  static let inlineCodeLimit = 40

  static func string(_ source: String) -> String {
    let lines = blocks(MarkdownParser().parse(source).document)
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
    var text = ""
    for line in lines {
      if text.count + line.count > limit {
        text += String(localized: "native.chat.speech.truncated", bundle: .lody)
        break
      }
      text += line + "\n"
    }
    return text.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func blocks(_ nodes: [MarkdownBlockNode]) -> [String] {
    nodes.flatMap { node -> [String] in
      switch node {
      case .paragraph(let children), .heading(_, let children): return inline(children).components(separatedBy: "\n")
      case .blockquote(let children): return blocks(children)
      case .bulletedList(_, let items), .numberedList(_, _, let items): return items.flatMap { blocks($0.children) }
      case .taskList(_, let items): return items.flatMap { blocks($0.children) }
      case .codeBlock(let fence, _): return [codeCue(fence)]
      case .table(_, let rows):
        let header = rows.first?.cells.map { inline($0.content).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } ?? []
        guard !header.isEmpty else { return [] }
        let format = String(localized: "native.chat.speech.table", bundle: .lody)
        return [String(format: format, header.joined(separator: ", "))]
      case .thematicBreak: return []
      }
    }
  }

  static func codeCue(_ fence: String?) -> String {
    let language = fence?.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
    guard !language.isEmpty, language.allSatisfy({ $0.isLetter || $0.isNumber || "+#-".contains($0) }) else {
      return String(localized: "native.chat.speech.codeBlock", bundle: .lody)
    }
    let format = String(localized: "native.chat.speech.codeBlockLanguage", bundle: .lody)
    return String(format: format, language.prefix(1).uppercased() + language.dropFirst())
  }

  private static func inline(_ nodes: [MarkdownInlineNode]) -> String {
    MarkdownRuby.inline(nodes, render: { .text($0.base) }).map { node in
      switch node {
      case .text(let text): return spokenURLs(text)
      case .code(let text):
        if text.count > inlineCodeLimit { return String(localized: "native.chat.speech.inlineCode", bundle: .lody) }
        return text
      case .softBreak: return " "
      case .lineBreak: return "\n"
      case .emphasis(let children), .strong(let children), .strikethrough(let children): return inline(children)
      case .link(let destination, let children):
        let label = inline(children)
        if label.trimmingCharacters(in: .whitespaces).isEmpty { return host(destination) ?? "" }
        return label
      case .math(let content, _): return content
      case .image, .html: return ""
      }
    }.joined()
  }

  private static let urls = try! NSRegularExpression(pattern: #"https?://[^\s<>()]+"#, options: [.caseInsensitive])

  /// Bare URLs read as their host, never character by character.
  static func spokenURLs(_ text: String) -> String {
    guard text.contains("://") else { return text }
    let source = text as NSString
    var result = ""
    var cursor = 0
    for match in urls.matches(in: text, range: NSRange(location: 0, length: source.length)) {
      result += source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
      let url = source.substring(with: match.range)
      result += host(url) ?? ""
      cursor = match.range.location + match.range.length
    }
    return result + source.substring(from: cursor)
  }

  private static func host(_ url: String) -> String? {
    guard let host = URL(string: url)?.host, !host.isEmpty else { return nil }
    return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
  }
}
