import Foundation
import LodyCore

enum TodayTableAlignment: String, Codable, Equatable, Hashable, Sendable {
  case left
  case center
  case right
}

/// View-model representation of a Today table, intentionally decoupled from the stored wire format
/// so structured `MobileTodayRow.table` and GFM `text` fallback share one renderer.
struct TodayTableData: Codable, Equatable, Hashable, Sendable {
  let headers: [String]
  let alignments: [TodayTableAlignment?]
  let rows: [[String]]

  var columnCount: Int { headers.count }

  init(headers: [String], alignments: [TodayTableAlignment?], rows: [[String]]) {
    self.headers = headers
    self.alignments = alignments
    self.rows = rows
  }

  init(_ wire: RuntimeContract.TodayTable) {
    self.headers = wire.header
    self.alignments = wire.align.map { $0.flatMap { TodayTableAlignment(rawValue: $0.rawValue) } }
    self.rows = wire.rows
  }
}

/// Single adapter seam between `TodayNodeRow` and `TodayTableBlockView`.
/// Prefers structured `MobileTodayRow.table` when present and falls back to parsing GFM `text`
/// for legacy rows or WebView-only builds.
enum TodayTableDataSource {
  static func table(for row: TodayNodeRow) -> TodayTableData? {
    guard row.kind == .table else { return nil }
    if let structured = row.table, !structured.headers.isEmpty {
      return structured
    }
    return TodayGfmTableParser.parse(row.text)
  }
}

/// GFM table parser matching `lody_core::today::table::parse_today_table` (contract §1).
/// Handles `\|` escaped pipes, `<br>` / `<br/>` breaks, column alignment, and ragged row padding/trimming.
enum TodayGfmTableParser {
  static func parse(_ text: String) -> TodayTableData? {
    let normalized = text
      .replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
    let lines = normalized
      .split(separator: "\n", omittingEmptySubsequences: false)
      .map(String.init)
      .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }

    guard lines.count >= 2,
          let rawHeader = splitTableLine(lines[0]),
          let rawDelimiter = splitTableLine(lines[1]),
          !rawHeader.isEmpty,
          rawDelimiter.count == rawHeader.count,
          rawDelimiter.allSatisfy(isDelimiterCell) else {
      return nil
    }

    let headers = rawHeader.map(decodeCell)
    let alignments: [TodayTableAlignment?] = rawDelimiter.map { cell in
      let startsColon = cell.hasPrefix(":")
      let endsColon = cell.hasSuffix(":")
      if startsColon && endsColon { return .center }
      if endsColon { return .right }
      if startsColon { return .left }
      return nil
    }

    var rows: [[String]] = []
    for line in lines.dropFirst(2) {
      guard let cells = splitTableLine(line) else { break }
      var decoded = cells.prefix(headers.count).map(decodeCell)
      if decoded.count < headers.count {
        decoded.append(contentsOf: repeatElement("", count: headers.count - decoded.count))
      }
      rows.append(decoded)
    }

    return TodayTableData(headers: headers, alignments: alignments, rows: rows)
  }

  private static func isDelimiterCell(_ cell: String) -> Bool {
    var body = cell[...]
    if body.hasPrefix(":") { body = body.dropFirst() }
    if body.hasSuffix(":") { body = body.dropLast() }
    return !body.isEmpty && body.allSatisfy { $0 == "-" }
  }

  private static func splitTableLine(_ line: String) -> [String]? {
    var body = line.trimmingCharacters(in: .whitespaces)
    guard body.contains("|") else { return nil }
    if body.hasPrefix("|") {
      body.removeFirst()
    }
    if body.hasSuffix("|") && !body.hasSuffix("\\|") {
      body.removeLast()
    }
    var cells: [String] = []
    var current = ""
    var idx = body.startIndex
    while idx < body.endIndex {
      let ch = body[idx]
      let next = body.index(after: idx)
      if ch == "\\", next < body.endIndex, body[next] == "|" {
        current.append("\\|")
        idx = body.index(after: next)
      } else if ch == "|" {
        cells.append(current)
        current = ""
        idx = next
      } else {
        current.append(ch)
        idx = next
      }
    }
    cells.append(current)
    return cells.map { $0.trimmingCharacters(in: .whitespaces) }
  }

  static func decodeCell(_ raw: String) -> String {
    let unescaped = raw.replacingOccurrences(of: "\\|", with: "|")
    return unescaped.replacingOccurrences(
      of: "<br\\s*/?>",
      with: "\n",
      options: [.regularExpression, .caseInsensitive]
    )
  }
}
