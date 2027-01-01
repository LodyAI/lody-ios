import Litext
import MarkdownParser
import UIKit

// ```genui fences inside assistant Markdown become live surfaces. Like Mermaid
// diagrams, a qualifying fence is rewritten to a marker paragraph during block
// preparation and turned into a TextLabel attachment during decoration, so the
// surface keeps native text selection around it.

@MainActor
enum MarkdownGenui {
  nonisolated static let marker = "\u{F0000}lody-genui:"
  private static let separator: Character = "\u{1F}"
  /// A surface body is bounded before parsing so model-generated input stays small.
  private static let maxSourceBytes = 32 * 1024

  struct Surface: Equatable {
    let id: String
    let source: String
    let streaming: Bool
  }

  /// Where a surface sits, so its state survives streaming revisions and row reuse
  /// without colliding with another message's surfaces (web `surfaceId`).
  /// Counts only `genui` fences so splitting multi-item lists during streaming never
  /// shifts a surface's identity when the message settles.
  struct Scope {
    /// The hosting message row.
    let owner: String
    /// Ordinal of the first `genui` fence in the slice passed to `blocks(_:streaming:scope:)`.
    let firstOrdinal: Int
  }

  /// Counts `genui` fences inside `nodes` without mutating or compiling them.
  nonisolated static func fenceCount(in nodes: [MarkdownBlockNode]) -> Int {
    var count = 0
    _ = nodes.rewrite { (node: MarkdownBlockNode) -> [MarkdownBlockNode] in
      if case let .codeBlock(language, _) = node,
         language?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "genui" {
        count += 1
      }
      return [node]
    }
    return count
  }

  /// Rewrite each `genui` fence to a marker paragraph. A settled fence that cannot
  /// compile at all stays its original code block (the plain-code fallback).
  static func blocks(
    _ nodes: [MarkdownBlockNode],
    streaming: Bool,
    scope: Scope? = nil,
    bridge: GenuiBridge = .shared
  ) -> [MarkdownBlockNode] {
    var ordinal = scope?.firstOrdinal ?? 0
    return nodes.rewrite { (node: MarkdownBlockNode) -> [MarkdownBlockNode] in
      guard case let .codeBlock(language, source) = node,
        language?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "genui"
      else { return [node] }
      // Without a host scope the source is the identity, as on web.
      let id = scope.map { "\($0.owner)#genui.\(ordinal)" } ?? "code:\(source)"
      ordinal += 1
      guard source.utf8.count <= maxSourceBytes, bridge.isAvailable else { return [node] }
      // An unparseable or empty settled surface degrades to its own fenced code.
      if !streaming, !bridge.renderable(source) { return [node] }
      let payload = (streaming ? "1" : "0")
        + String(separator) + id
        + String(separator) + source
      return [.paragraph(content: [.text(marker + payload)])]
    }
  }

  static func decode(_ text: String) -> Surface? {
    guard text.hasPrefix(marker) else { return nil }
    let body = String(text.dropFirst(marker.count))
    let parts = body.split(separator: separator, maxSplits: 2, omittingEmptySubsequences: false)
    guard parts.count == 3 else { return nil }
    return Surface(id: String(parts[1]), source: String(parts[2]), streaming: parts[0] == "1")
  }

  static func isSurfaceView(_ view: UIView) -> Bool {
    view is GenuiSurfaceHost
  }

  static func attachment(
    _ text: String,
    label: TextLabelView,
    onSendPrompt: @escaping (String) -> Void,
    onOpenSession: ((String) -> Void)? = nil,
    onInteraction: (() -> Void)? = nil
  ) -> TextLabel.Attachment? {
    guard let surface = decode(text) else { return nil }
    var capabilities = GenuiCapabilities()
    capabilities.sendPrompt = onSendPrompt
    capabilities.openSession = onOpenSession
    let runtime = GenuiSurfaceRuntime(
      id: surface.id, source: surface.source, streaming: surface.streaming, capabilities: capabilities)
    let renderContext = GenuiRenderContext()
    renderContext.onInteraction = onInteraction
    let host = GenuiSurfaceHost(runtime: runtime, context: renderContext)
    return GenuiSurfaceAttachment(label: label, host: host, source: surface.source)
  }

  static func actions(_ nodes: [MarkdownBlockNode]) -> [UIAccessibilityCustomAction] {
    var actions: [UIAccessibilityCustomAction] = []
    _ = nodes.rewrite { (node: MarkdownInlineNode) -> [MarkdownInlineNode] in
      if case let .text(text) = node, let surface = decode(text) {
        actions.append(UIAccessibilityCustomAction(
          name: String(localized: "native.chat.copy", bundle: .lody) + " · GenUI"
        ) { _ in
          UIPasteboard.general.string = surface.source
          return true
        })
      }
      return [node]
    }
    return actions
  }
}
