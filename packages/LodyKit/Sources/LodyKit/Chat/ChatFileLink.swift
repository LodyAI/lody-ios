import Foundation

struct ChatFileLink {
  let path: String
  let line: Int?

  init?(_ href: String) {
    var value = href.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\\", with: "/")
    // `file:///Users/a/report.html` and `file:///C:/a/report.html` name a file on the session's computer.
    if let range = value.range(of: #"^file://(?:localhost)?/"#, options: [.regularExpression, .caseInsensitive]) {
      let rest = String(value[range.upperBound...])
      value = rest.range(of: #"^[A-Za-z]:/"#, options: .regularExpression) != nil ? rest : "/" + rest
    }
    let suffix = #"(?:#L([1-9][0-9]*)(?:C[0-9]+)?(?:-L?[0-9]+(?:C[0-9]+)?)?|:L([1-9][0-9]*)(?:C[0-9]+)?|:([1-9][0-9]*)(?::[0-9]+)?)$"#
    var start: Int?
    if let range = value.range(of: suffix, options: .regularExpression) {
      start = Int(value[range].drop(while: { !$0.isNumber }).prefix(while: \.isNumber))
      value.removeSubrange(range)
    }
    let windows = value.range(of: #"^[A-Za-z]:/"#, options: .regularExpression) != nil
    guard !value.isEmpty, !value.hasPrefix("#"), !value.hasPrefix("//"),
      windows || value.range(of: #"^[A-Za-z][A-Za-z0-9+.-]*:"#, options: .regularExpression) == nil else { return nil }
    guard !value.contains("?"), !value.contains("#"),
      value.contains("/") || !(value as NSString).pathExtension.isEmpty else { return nil }
    value = value.removingPercentEncoding ?? value
    guard !value.contains("\0"), value.utf8.count <= 32768 else { return nil }
    path = value
    line = start
  }

  enum TextSegment: Equatable {
    case text(String)
    case path(String)
  }

  private static let bareDomainTLDs: Set<String> = ["com", "org", "net", "io", "dev", "app", "co", "ai", "gov", "edu", "info"]
  private static let directPreviewIconNames: Set<String> = [
    "markdown", "html", "image", "pdf", "video", "audio", "zip", "word", "powerpoint", "table",
  ]
  // Additional UTF-8 text/source/config extensions `FileContentController` opens natively even when
  // `iconName(for:)` falls back to `"file"`.
  private static let additionalOpenableExtensions: Set<String> = [
    "kt", "kts", "gradle", "groovy", "scala", "clj", "cljs",
    "m", "mm", "cxx", "hh", "cs", "metal", "xcconfig", "pbxproj", "plist", "xcstrings", "strings",
    "entitlements", "storyboard", "xib",
    "vue", "svelte", "astro", "less", "xml", "xhtml", "graphql", "gql", "prisma",
    "rb", "php", "lua", "pl", "pm", "r", "dart", "ex", "exs", "erl", "hs", "elm", "zig", "nim",
    "fish", "ps1", "bat", "cmd", "sql", "proto",
    "toml", "ini", "cfg", "conf", "env", "properties", "jsonl", "ndjson", "tsv", "rst", "tex",
    "diff", "patch", "lock", "cmake", "mk", "tf", "hcl", "nix", "dockerfile",
  ]
  // Web `linkify-file-paths.ts` + Android `ProjectFiles.textSegments`: one greedy run of path-ish
  // characters plus an optional line anchor. Whitespace and CJK stay outside so candidates stop at
  // word and sentence boundaries.
  private static let textCandidate = try! NSRegularExpression(
    pattern: #"(?:[Ff][Ii][Ll][Ee]://(?:[Ll][Oo][Cc][Aa][Ll][Hh][Oo][Ss][Tt])?/(?:[A-Za-z]:[\\/])?|[A-Za-z]:[\\/]|~/|[\\/]{1,2}|\.{1,2}[\\/])?[A-Za-z0-9._-]+(?:[\\/][A-Za-z0-9._-]+)*(?:#L\d+(?:C\d+)?(?:-L?\d+(?:C\d+)?)?|:L?\d+(?:C\d+)?(?::\d+)?)?"#
  )
  // ASCII + full-width CJK / smart-quote trailing punctuation (written as ICU \uXXXX escapes).
  private static let trailingPunctuation = try! NSRegularExpression(
    pattern: #"[.,;:!?'")\]}>\uFF0C\u3002\uFF01\uFF1F\uFF1B\uFF1A\u3001\uFF09\u3011\u300D\u300F\u300B\u201C\u201D\u2018\u2019]+$"#
  )

  /// `example.com/readme.md` is an unschemed URL: a dotted first segment with a known TLD is never
  /// a file path, as web `looksLikeBareDomain`.
  static func looksLikeBareDomain(_ path: String) -> Bool {
    guard path.contains("/") else { return false }
    let first = path.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
    guard first.contains("."), let tld = first.split(separator: ".").last else { return false }
    return bareDomainTLDs.contains(tld.lowercased())
  }

  private static func fileExtension(of path: String) -> String? {
    let name = path.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? path
    guard let dot = name.lastIndex(of: "."),
          dot > name.startIndex,
          name.index(after: dot) < name.endIndex else {
      return nil
    }
    return String(name[name.index(after: dot)...]).lowercased()
  }

  /// Files safe to auto-link even without a directory prefix in whole inline code (Markdown, HTML,
  /// and Quick Look images/documents/media). Avoids false positives on bare code identifiers such as
  /// `Node.js` or `www.ts`.
  static func isDirectPreviewable(_ path: String) -> Bool {
    guard fileExtension(of: path) != nil else { return false }
    return directPreviewIconNames.contains(iconName(for: path))
  }

  /// A path with a directory separator and a recognized file extension iOS can natively open via
  /// Quick Look or `FileContentController`.
  static func isOpenableDirectoryPath(_ path: String) -> Bool {
    guard path.contains("/"), let ext = fileExtension(of: path), !looksLikeBareDomain(path) else {
      return false
    }
    return iconName(for: path) != "file" || additionalOpenableExtensions.contains(ext)
  }

  /// Web `matchWholeFilePath` for inline code: the whole span must be one file path iOS can open.
  /// Paths with a directory prefix accept any recognized openable type (Markdown, HTML, Quick Look
  /// images/media/documents, and source/text files); bare filenames without `/` require a direct
  /// previewable type so names like `Node.js` or `www.ts` stay inline code. Native clients have no
  /// session file index to confirm relative paths, so a missing file shows the preview's not-found
  /// state.
  static func inlineCodePath(_ code: String) -> String? {
    let value = code.trimmingCharacters(in: .whitespaces)
    guard !value.isEmpty, value.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
          let link = ChatFileLink(value) else { return nil }
    if link.path.contains("/") {
      guard isOpenableDirectoryPath(link.path) else { return nil }
    } else {
      guard isDirectPreviewable(link.path) else { return nil }
    }
    return value
  }

  /// Split prose into text and file-path segments, matching web `splitTextIntoFilePathSegments` and
  /// Android's stricter token-boundary checks. Prose requires a directory separator and a recognized
  /// openable extension, so `and/or`, `Math.max`, `Node.js`, `12:30`, version ratios (`v1.0/v2.0`),
  /// URLs, emails, `$HOME/...` and `~user/...` stay plain text.
  static func textSegments(_ text: String, precedingCharacter: Character? = nil) -> [TextSegment] {
    guard !text.isEmpty else { return [] }
    guard text.contains("/") || text.contains("\\") else { return [.text(text)] }
    let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
    let matches = textCandidate.matches(in: text, range: fullRange)
    guard !matches.isEmpty else { return [.text(text)] }
    var segments: [TextSegment] = []
    var cursor = text.startIndex
    for match in matches {
      guard let range = Range(match.range, in: text) else { continue }
      let start = range.lowerBound
      if start < cursor { continue }
      // Require a token boundary so tails of URLs, ports, emails, `$HOME/...`, `~user/...`,
      // escaped backticks or non-ASCII path segments never become broken links.
      if start == text.startIndex {
        if let preceding = precedingCharacter, isDirectTokenContinuation(preceding) { continue }
      } else if continuesToken(text, at: start) {
        continue
      }
      let pathRange = trimTrailingPunctuation(in: text, range: range)
      let path = String(text[pathRange])
      guard !path.isEmpty, isProsePath(path) else { continue }
      if start > cursor {
        segments.append(.text(String(text[cursor..<start])))
      }
      segments.append(.path(path))
      cursor = pathRange.upperBound
    }
    if cursor < text.endIndex {
      segments.append(.text(String(text[cursor..<text.endIndex])))
    }
    return segments
  }

  private static func isDirectTokenContinuation(_ character: Character) -> Bool {
    if character == "@" || character == "$" || character == "~" || character == "}" ||
       character == "`" || character == ":" || character == "/" || character == "\\" ||
       character == "." || character == "_" || character == "-" {
      return true
    }
    return character.isASCII && (character.isLetter || character.isNumber)
  }

  private static func continuesToken(_ text: String, at start: String.Index) -> Bool {
    guard start > text.startIndex else { return false }
    let prevIndex = text.index(before: start)
    let previous = text[prevIndex]
    if isDirectTokenContinuation(previous) {
      return true
    }
    guard previous.isLetter || previous.isNumber else { return false }
    // A non-ASCII path segment is not a boundary: a path containing non-ASCII folder names must
    // not link its ASCII tail, while a non-ASCII prose word before `/tmp/a.png` still is one.
    var index = prevIndex
    while index > text.startIndex {
      let before = text.index(before: index)
      if text[before].isLetter || text[before].isNumber {
        index = before
      } else {
        let ch = text[before]
        return ch == "/" || ch == "\\" || ch == "." || ch == "_" || ch == "-" ||
          (ch.isASCII && (ch.isLetter || ch.isNumber))
      }
    }
    return false
  }

  private static func isProsePath(_ value: String) -> Bool {
    guard let link = ChatFileLink(value) else { return false }
    return isOpenableDirectoryPath(link.path)
  }

  private static func trimTrailingPunctuation(in text: String, range: Range<String.Index>) -> Range<String.Index> {
    let nsRange = NSRange(range, in: text)
    guard let match = trailingPunctuation.firstMatch(in: text, range: nsRange),
          let punctRange = Range(match.range, in: text) else {
      return range
    }
    return range.lowerBound..<punctRange.lowerBound
  }

  static func iconName(for path: String) -> String {
    let name = (path as NSString).lastPathComponent.lowercased()
    if name == "dockerfile" { return "docker" }
    if name == "package.json" { return "nodejs" }
    if name.hasPrefix(".git") { return "git" }
    switch (name as NSString).pathExtension {
    case "md", "markdown", "mdx": return "markdown"
    case "png", "jpg", "jpeg", "gif", "webp", "bmp", "heic", "heif", "avif", "svg", "ico": return "image"
    case "pdf": return "pdf"
    case "mp4", "mov", "m4v", "webm": return "video"
    case "mp3", "wav", "m4a", "aac", "flac": return "audio"
    case "zip", "gz", "tar", "7z", "rar": return "zip"
    case "swift": return "swift"
    case "ts", "mts", "cts": return "typescript"
    case "tsx": return "react_ts"
    case "js", "mjs", "cjs": return "javascript"
    case "jsx": return "react"
    case "json", "jsonc": return "json"
    case "py": return "python"
    case "html", "htm": return "html"
    case "css": return "css"
    case "scss", "sass": return "sass"
    case "yml", "yaml": return "yaml"
    case "rs": return "rust"
    case "go": return "go"
    case "java": return "java"
    case "c", "h": return "c"
    case "cpp", "hpp", "cc": return "cpp"
    case "sh", "bash", "zsh": return "console"
    case "doc", "docx": return "word"
    case "ppt", "pptx": return "powerpoint"
    case "xls", "xlsx", "csv": return "table"
    case "txt", "rtf", "log": return "document"
    default: return "file"
    }
  }
}
