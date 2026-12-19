import Foundation
import LodyDesignSystem
import MarkdownParser
import MarkdownView
import UIKit

/// Overrides MarkdownView 4.9.4's diff highlighter, whose `scanDiff()` maps `+` to `.comment`
/// (gray) and `-` to `.string` (green) under the default OKLCH syntax palette.
enum MarkdownDiffHighlight {
  enum LineKind: Equatable {
    case addition
    case deletion
    case hunk
    case neutral
  }

  nonisolated static func isDiffLanguage(_ info: String?) -> Bool {
    guard let info else { return false }
    let name = info.split(whereSeparator: { $0.isWhitespace || $0 == "{" || $0 == "," }).first.map { $0.lowercased() } ?? ""
    return name == "diff" || name == "patch"
  }

  nonisolated static func highlightMap(for content: String, trimTrailingWhitespace: Bool = true) -> CodeHighlighter.HighlightMap {
    let source = trimTrailingWhitespace ? deletingTrailingWhitespace(content) : content
    guard !source.isEmpty else { return [:] }
    var map: CodeHighlighter.HighlightMap = [:]
    forEachLine(in: source) { range, kind in
      switch kind {
      case .addition:
        map[range] = .string
      case .deletion:
        map[range] = .variable
      case .hunk:
        map[range] = .attribute
      case .neutral:
        break
      }
    }
    return map
  }

  @MainActor
  @discardableResult
  static func applyOverrides(
    to highlightMaps: inout [Int: CodeHighlighter.HighlightMap],
    blocks: [MarkdownBlockNode]
  ) -> Bool {
    var applied = false
    let highlighter = CodeHighlighter.current
    func collect(from nodes: [MarkdownBlockNode]) {
      for node in nodes {
        switch node {
        case let .codeBlock(language, content):
          guard isDiffLanguage(language) else { continue }
          let key = highlighter.key(for: content, language: language)
          highlightMaps[key] = highlightMap(for: content)
          applied = true
        case let .blockquote(children):
          collect(from: children)
        case let .bulletedList(_, items), let .numberedList(_, _, items):
          for item in items { collect(from: item.children) }
        case let .taskList(_, items):
          for item in items { collect(from: item.children) }
        case .paragraph, .heading, .table, .thematicBreak:
          break
        }
      }
    }
    collect(from: blocks)
    return applied
  }

  @MainActor
  static func content(_ source: MarkdownContent) -> MarkdownContent {
    var highlightMaps = source.highlightMaps
    guard applyOverrides(to: &highlightMaps, blocks: source.blocks) else { return source }
    return MarkdownContent(
      blocks: source.blocks,
      rendered: source.rendered,
      highlightMaps: highlightMaps,
      locale: source.locale
    )
  }

  @MainActor
  static func apply(to attributed: NSMutableAttributedString, traits: UITraitCollection) {
    let source = attributed.string
    guard !source.isEmpty else { return }
    let addedColor = LodyUIColor.diffAddedText.resolvedColor(with: traits)
    let removedColor = LodyUIColor.diffRemovedText.resolvedColor(with: traits)
    let hunkColor = LodyUIColor.diffHunkText.resolvedColor(with: traits)
    let length = attributed.length
    attributed.beginEditing()
    forEachLine(in: source) { range, kind in
      guard range.location >= 0, NSMaxRange(range) <= length else { return }
      switch kind {
      case .addition:
        attributed.addAttribute(.foregroundColor, value: addedColor, range: range)
      case .deletion:
        attributed.addAttribute(.foregroundColor, value: removedColor, range: range)
      case .hunk:
        attributed.addAttribute(.foregroundColor, value: hunkColor, range: range)
      case .neutral:
        break
      }
    }
    attributed.endEditing()
  }

  private nonisolated static func deletingTrailingWhitespace(_ value: String) -> String {
    var result = value
    while let scalar = result.last?.unicodeScalars.first, CharacterSet.whitespacesAndNewlines.contains(scalar) {
      result.removeLast()
    }
    return result
  }

  private nonisolated static func forEachLine(in source: String, body: (NSRange, LineKind) -> Void) {
    let units = Array(source.utf16)
    let count = units.count
    var index = 0
    while index < count {
      let start = index
      var end = start
      while end < count, units[end] != 0x0A, units[end] != 0x0D {
        end += 1
      }
      if end > start {
        let kind = lineKind(in: units, start: start, end: end)
        if kind != .neutral {
          body(NSRange(location: start, length: end - start), kind)
        }
      }
      index = end
      while index < count, units[index] == 0x0A || units[index] == 0x0D {
        index += 1
      }
    }
  }

  private nonisolated static func lineKind(in units: [UInt16], start: Int, end: Int) -> LineKind {
    let first = units[start]
    if first == 0x2B {
      let isHeader = start + 2 < end && units[start + 1] == 0x2B && units[start + 2] == 0x2B
      return isHeader ? .neutral : .addition
    }
    if first == 0x2D {
      let isHeader = start + 2 < end && units[start + 1] == 0x2D && units[start + 2] == 0x2D
      return isHeader ? .neutral : .deletion
    }
    if first == 0x40 {
      let isHunk = start + 1 < end && units[start + 1] == 0x40
      return isHunk ? .hunk : .neutral
    }
    return .neutral
  }
}
