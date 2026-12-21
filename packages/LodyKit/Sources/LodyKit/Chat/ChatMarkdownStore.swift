import MarkdownParser
import MarkdownView
import UIKit

/// Structural features discovered in a single AST scan so parsing, highlighting,
/// inline-code theming, and subview metadata caching never re-walk the document.
nonisolated struct MarkdownBlockFeatures: OptionSet, Sendable {
  let rawValue: UInt8

  static let codeBlock = Self(rawValue: 1 << 0)
  static let mermaid = Self(rawValue: 1 << 1)
  static let table = Self(rawValue: 1 << 2)
  static let specialMarker = Self(rawValue: 1 << 3)

  nonisolated static func scan(_ nodes: [MarkdownBlockNode]) -> MarkdownBlockFeatures {
    var features: MarkdownBlockFeatures = []

    func scanInlines(_ inlines: [MarkdownInlineNode]) {
      for inline in inlines {
        switch inline {
        case .text(let value):
          if value.contains("\u{F0000}") {
            features.insert(.specialMarker)
            return
          }
        case .emphasis(let children), .strong(let children), .strikethrough(let children),
             .link(_, let children), .image(_, let children):
          scanInlines(children)
        default:
          break
        }
        if features.contains(.specialMarker) { return }
      }
    }

    func walk(_ list: [MarkdownBlockNode]) {
      for node in list {
        switch node {
        case .codeBlock(let language, _):
          features.insert(.codeBlock)
          if language?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "mermaid" {
            features.insert(.mermaid)
          }
        case .table(_, let rows):
          features.insert(.table)
          if !features.contains(.specialMarker) {
            for row in rows {
              for cell in row.cells {
                scanInlines(cell.content)
                if features.contains(.specialMarker) { break }
              }
              if features.contains(.specialMarker) { break }
            }
          }
        case .paragraph(let content), .heading(_, let content):
          if !features.contains(.specialMarker) { scanInlines(content) }
        default:
          if !node.children.isEmpty { walk(node.children) }
        }
      }
    }

    walk(nodes)
    return features
  }
}

// NSCache is thread-safe and each parse builds its own parser, so the cache is shared
// between the main actor and the preparation queue without a lock.
final class ChatParseCache: @unchecked Sendable {
  struct RewrittenDocument {
    let nodes: [MarkdownBlockNode]
    let features: MarkdownBlockFeatures
  }
  struct RewrittenBlock {
    let sourceNode: MarkdownBlockNode
    let nodes: [MarkdownBlockNode]
    let features: MarkdownBlockFeatures
  }
  struct Prepared {
    let result: MarkdownParser.ParseResult
    let documentFeatures: MarkdownBlockFeatures
    let rewrittenAll: RewrittenDocument?
    let rewrittenPerBlock: [RewrittenBlock]?
  }
  private final class Box {
    let prepared: Prepared
    init(_ prepared: Prepared) { self.prepared = prepared }
  }
  private let cache = NSCache<NSString, Box>()
  init() {
    cache.countLimit = 256
    cache.totalCostLimit = 8 * 1024 * 1024
  }

  func prepare(_ text: String, streaming: Bool = false) -> Prepared {
    let key = "\(streaming)\u{0}\(text)" as NSString
    if let cached = cache.object(forKey: key) { return cached.prepared }
    // ponytail: full background parsing preserves late reference/math changes;
    // incremental source parsing needs parser-owned invalidation if it dominates.
    let source = streaming ? ChatMarkdownRepair.shared.repair(text) : text
    let result = MarkdownParser().parse(source)
    let documentFeatures = MarkdownBlockFeatures.scan(result.document)
    let prepared: Prepared
    if streaming {
      let splitNodes = Self.streamingBlocks(from: result.document)
      let perBlock = splitNodes.map { node -> RewrittenBlock in
        let rewritten = FileMarkdownView.rewriteDocument([node])
        return RewrittenBlock(sourceNode: node, nodes: rewritten, features: MarkdownBlockFeatures.scan(rewritten))
      }
      prepared = Prepared(
        result: result,
        documentFeatures: documentFeatures,
        rewrittenAll: nil,
        rewrittenPerBlock: perBlock
      )
    } else if documentFeatures.contains(.mermaid) {
      prepared = Prepared(
        result: result,
        documentFeatures: documentFeatures,
        rewrittenAll: nil,
        rewrittenPerBlock: nil
      )
    } else {
      let all = FileMarkdownView.rewriteDocument(result.document)
      prepared = Prepared(
        result: result,
        documentFeatures: documentFeatures,
        rewrittenAll: RewrittenDocument(nodes: all, features: MarkdownBlockFeatures.scan(all)),
        rewrittenPerBlock: nil
      )
    }
    cache.setObject(Box(prepared), forKey: key, cost: text.utf8.count)
    return prepared
  }

  /// Splits multi-item top-level lists into per-item blocks while streaming so completed
  /// list items retain their immutable `ChatMarkdownBlock` identity and CoreText layout
  /// instead of re-laying out the entire list on every incoming token.
  nonisolated static func streamingBlocks(from document: [MarkdownBlockNode]) -> [MarkdownBlockNode] {
    var result: [MarkdownBlockNode] = []
    result.reserveCapacity(document.count)
    for node in document {
      switch node {
      case let .bulletedList(isTight, items) where items.count > 1:
        for item in items {
          result.append(.bulletedList(isTight: isTight, items: [item]))
        }
      case let .numberedList(isTight, start, items) where items.count > 1:
        for (offset, item) in items.enumerated() {
          result.append(.numberedList(isTight: isTight, start: start + offset, items: [item]))
        }
      case let .taskList(isTight, items) where items.count > 1:
        for item in items {
          result.append(.taskList(isTight: isTight, items: [item]))
        }
      default:
        result.append(node)
      }
    }
    return result
  }

  func parse(_ text: String, streaming: Bool = false) -> MarkdownParser.ParseResult {
    prepare(text, streaming: streaming).result
  }
}

/// Cached blocks and heights outlive the bounded view pool. Visible rows use the
/// same view that measured them, including the active streaming row.
@MainActor
final class ChatMarkdownStore {
  private struct Entry {
    let text: String
    let secondary: Bool
    let streaming: Bool
    let context: MarkdownContent
    let math: [Int: String]
    let blocks: [ChatMarkdownBlock]
  }
  private struct RenderKey: Equatable {
    let text: String
    let secondary: Bool
    let streaming: Bool
    let width: CGFloat
  }
  private struct PooledView {
    let view: ChatMarkdownView
    var key: RenderKey?
  }
  private static let sizingLimit = 64
  private static let memoryWarningLimit = 24

  private(set) var updateCount = 0
  var nonAnimatedRows: Set<String> = []
  var sessionId: String = "" {
    didSet {
      guard sessionId != oldValue else { return }
      heights.removeAll()
      pool.removeAll()
      recent.removeAll()
      // Host-owned ```genui state is session-scoped: a new conversation starts fresh.
      GenuiBridge.shared.reset()
    }
  }
  var onRowLayoutChange: ((String) -> Void)?
  let parser = ChatParseCache()
  private var entries: [String: Entry] = [:]
  private var pool: [String: PooledView] = [:]
  private var heights: [String: (key: RenderKey, height: CGFloat)] = [:]
  private var recent: [String] = []
  private var memoryWarningObserver: NSObjectProtocol?
  private(set) var theme: MarkdownTheme
  private(set) var secondaryTheme: MarkdownTheme

  init(traits: UITraitCollection) {
    theme = ChatMarkdownTheme.make(traits: traits, secondary: false)
    secondaryTheme = ChatMarkdownTheme.make(traits: traits, secondary: true)
    memoryWarningObserver = NotificationCenter.default.addObserver(
      forName: UIApplication.didReceiveMemoryWarningNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.trimOffscreenViews(limit: Self.memoryWarningLimit, keeping: nil) }
    }
  }

  isolated deinit {
    if let memoryWarningObserver { NotificationCenter.default.removeObserver(memoryWarningObserver) }
  }

  func theme(secondary: Bool) -> MarkdownTheme { secondary ? secondaryTheme : theme }

  func tailFrame(id: String) -> CGRect? {
    guard let markdown = pool[id]?.view, let frame = markdown.tailFrame else { return nil }
    return frame.offsetBy(dx: markdown.frame.minX, dy: markdown.frame.minY)
  }

  func tailLength(id: String) -> Int { pool[id]?.view.tailLength ?? 0 }
  func isAnimating(id: String) -> Bool { pool[id]?.view.isAnimating == true }
  func animatingRowIDs() -> [String] {
    pool.compactMap { $0.value.view.isAnimating ? $0.key : nil }
  }

  func apply(traits: UITraitCollection) {
    theme = ChatMarkdownTheme.make(traits: traits, secondary: false)
    secondaryTheme = ChatMarkdownTheme.make(traits: traits, secondary: true)
    entries.removeAll()
    heights.removeAll()
    pool.removeAll()
    recent.removeAll()
  }

  private func blocks(id: String, text: String, secondary: Bool, streaming: Bool) -> [ChatMarkdownBlock] {
    let previous = entries[id]
    if let previous, previous.text == text, previous.secondary == secondary, previous.streaming == streaming { return previous.blocks }
    updateCount += 1
    let prepared = parser.prepare(text, streaming: streaming)
    let parsed = prepared.result
    let sameContext = previous?.secondary == secondary && previous?.math == parsed.mathContext
    let activeTheme = theme(secondary: secondary)
    let rendered = sameContext ? previous!.context.rendered : parsed.renderedContent(theme: activeTheme)
    var highlightMaps = prepared.documentFeatures.contains(.codeBlock) ? parsed.highlightMaps(theme: activeTheme) : [:]
    if prepared.documentFeatures.contains(.codeBlock) {
      MarkdownDiffHighlight.applyOverrides(to: &highlightMaps, blocks: parsed.document)
    }
    let context = MarkdownContent(blocks: parsed.document, rendered: rendered, highlightMaps: highlightMaps)
    let blocks: [ChatMarkdownBlock]
    if !streaming, let first = parsed.document.first {
      // Completed messages keep one native selection range across paragraphs.
      let content: MarkdownContent
      let features: MarkdownBlockFeatures
      if let rewritten = prepared.rewrittenAll {
        let nodes = MarkdownGenui.blocks(
          rewritten.nodes,
          streaming: false,
          scope: MarkdownGenui.Scope(owner: id, firstOrdinal: 0)
        )
        content = MarkdownContent(
          blocks: nodes,
          rendered: context.rendered,
          highlightMaps: context.highlightMaps,
          locale: context.locale
        )
        features = MarkdownBlockFeatures.scan(nodes)
      } else {
        content = FileMarkdownView.content(
          context,
          streaming: false,
          genuiScope: MarkdownGenui.Scope(owner: id, firstOrdinal: 0)
        )
        features = MarkdownBlockFeatures.scan(content.blocks)
      }
      blocks = [ChatMarkdownBlock(node: first, content: content, features: features)]
    } else if let perBlock = prepared.rewrittenPerBlock {
      var genuiOrdinal = 0
      blocks = perBlock.enumerated().map { index, block -> ChatMarkdownBlock in
        let blockGenuiCount = MarkdownGenui.fenceCount(in: block.nodes)
        let startOrdinal = genuiOrdinal
        genuiOrdinal += blockGenuiCount
        if sameContext, let previous, previous.streaming == streaming,
           index < previous.blocks.count, previous.blocks[index].node == block.sourceNode {
          return previous.blocks[index]
        }
        let nodes = MarkdownGenui.blocks(
          block.nodes,
          streaming: true,
          scope: MarkdownGenui.Scope(owner: id, firstOrdinal: startOrdinal)
        )
        let content = MarkdownContent(
          blocks: nodes,
          rendered: context.rendered,
          highlightMaps: context.highlightMaps,
          locale: context.locale
        )
        return ChatMarkdownBlock(
          node: block.sourceNode,
          content: content,
          features: MarkdownBlockFeatures.scan(nodes)
        )
      }
    } else {
      let streamingNodes = ChatParseCache.streamingBlocks(from: parsed.document)
      var genuiOrdinal = 0
      blocks = streamingNodes.enumerated().map { index, node -> ChatMarkdownBlock in
        let blockGenuiCount = MarkdownGenui.fenceCount(in: [node])
        let startOrdinal = genuiOrdinal
        genuiOrdinal += blockGenuiCount
        if sameContext, let previous, previous.streaming == streaming,
           index < previous.blocks.count, previous.blocks[index].node == node {
          return previous.blocks[index]
        }
        let source = MarkdownContent(
          blocks: [node],
          rendered: context.rendered,
          highlightMaps: context.highlightMaps,
          locale: context.locale
        )
        let content = FileMarkdownView.content(
          source,
          streaming: streaming,
          genuiScope: MarkdownGenui.Scope(owner: id, firstOrdinal: startOrdinal)
        )
        return ChatMarkdownBlock(
          node: node,
          content: content,
          features: MarkdownBlockFeatures.scan(content.blocks)
        )
      }
    }
    entries[id] = Entry(text: text, secondary: secondary, streaming: streaming, context: context, math: parsed.mathContext, blocks: blocks)
    return blocks
  }

  private func touchRecent(_ id: String) {
    if recent.last != id {
      if let idx = recent.firstIndex(of: id) { recent.remove(at: idx) }
      recent.append(id)
    }
  }

  func view(id: String, text: String, secondary: Bool, streaming: Bool, width: CGFloat) -> ChatMarkdownView {
    let clampedWidth = max(1, width)
    let nextKey = RenderKey(text: text, secondary: secondary, streaming: streaming, width: clampedWidth)
    if let existing = pool[id], existing.key == nextKey {
      existing.view.sessionId = sessionId
      touchRecent(id)
      return existing.view
    }
    let view = pool[id]?.view ?? ChatMarkdownView()
    view.sessionId = sessionId
    if view.onLayoutChange == nil {
      view.onLayoutChange = { [weak self] in
        self?.invalidateHeight(id: id)
        self?.onRowLayoutChange?(id)
      }
    }
    view.update(
      blocks(id: id, text: text, secondary: secondary, streaming: streaming),
      theme: theme(secondary: secondary),
      streaming: streaming,
      width: clampedWidth,
      animateChanges: !nonAnimatedRows.contains(id)
    )
    pool[id] = PooledView(view: view, key: nextKey)
    heights[id] = (nextKey, view.measuredHeight)
    touchRecent(id)
    trimOffscreenViews(limit: Self.sizingLimit, keeping: id)
    return view
  }

  private func trimOffscreenViews(limit: Int, keeping keptID: String?) {
    // Do not evict a view still attached to a cell: sizing must not create a
    // second copy of that row. Offscreen views remain bounded by the pool.
    while recent.count > limit,
          let index = recent.firstIndex(where: { $0 != keptID && pool[$0]?.view.superview == nil }) {
      let evicted = recent.remove(at: index)
      pool[evicted] = nil
    }
  }

  // Flow layout asks every row for its size on each invalidation; only a
  // changed row may touch the bounded sizing pool.
  func height(id: String, text: String, secondary: Bool, streaming: Bool, width: CGFloat) -> CGFloat {
    let clampedWidth = max(1, width)
    let key = RenderKey(text: text, secondary: secondary, streaming: streaming, width: clampedWidth)
    if let cached = heights[id], cached.key == key {
      return cached.height
    }
    return view(id: id, text: text, secondary: secondary, streaming: streaming, width: clampedWidth).measuredHeight
  }

  func invalidateHeight(id: String) {
    heights[id] = nil
    pool[id]?.key = nil
  }

  func retain(_ ids: Set<String>) {
    // Diffable deletion can leave the old cell in UIKit's reuse pool. Retire
    // selection with the row, including the table's independently owned group.
    for (id, item) in pool where !ids.contains(id) { item.view.clearSelection() }
    entries = entries.filter { ids.contains($0.key) }
    heights = heights.filter { ids.contains($0.key) }
    pool = pool.filter { ids.contains($0.key) }
    recent.removeAll { !ids.contains($0) }
  }
}
