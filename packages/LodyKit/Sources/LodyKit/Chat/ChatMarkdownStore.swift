import MarkdownParser
import MarkdownView
import UIKit

// NSCache is thread-safe and each parse builds its own parser, so the cache is shared
// between the main actor and the preparation queue without a lock.
final class ChatParseCache: @unchecked Sendable {
  struct Prepared {
    let result: MarkdownParser.ParseResult
    let rewrittenAll: [MarkdownBlockNode]?
    let rewrittenPerBlock: [[MarkdownBlockNode]]?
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
    let prepared: Prepared
    if streaming {
      let splitNodes = Self.streamingBlocks(from: result.document)
      let perBlock = splitNodes.map { FileMarkdownView.rewriteDocument([$0]) }
      prepared = Prepared(result: result, rewrittenAll: nil, rewrittenPerBlock: perBlock)
    } else if Self.containsMermaid(result.document) {
      prepared = Prepared(result: result, rewrittenAll: nil, rewrittenPerBlock: nil)
    } else {
      let all = FileMarkdownView.rewriteDocument(result.document)
      prepared = Prepared(result: result, rewrittenAll: all, rewrittenPerBlock: nil)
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

  private static func containsMermaid(_ nodes: [MarkdownBlockNode]) -> Bool {
    for node in nodes {
      if case let .codeBlock(language, _) = node,
         language?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "mermaid" {
        return true
      }
      if !node.children.isEmpty, containsMermaid(node.children) { return true }
    }
    return false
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
  private struct Height {
    let text: String
    let secondary: Bool
    let streaming: Bool
    let width: CGFloat
    let height: CGFloat
  }
  private struct ViewKey: Equatable {
    let text: String
    let secondary: Bool
    let streaming: Bool
    let width: CGFloat
  }
  private static let sizingLimit = 128
  private static let memoryWarningLimit = 24

  private(set) var updateCount = 0
  var nonAnimatedRows: Set<String> = []
  var sessionId: String = "" {
    didSet {
      guard sessionId != oldValue else { return }
      heights.removeAll()
      views.removeAll()
      viewKeys.removeAll()
      recent.removeAll()
    }
  }
  var onRowLayoutChange: ((String) -> Void)?
  let parser = ChatParseCache()
  private var entries: [String: Entry] = [:]
  private var views: [String: ChatMarkdownView] = [:]
  private var viewKeys: [String: ViewKey] = [:]
  private var heights: [String: Height] = [:]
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
    guard let markdown = views[id], let frame = markdown.tailFrame else { return nil }
    return frame.offsetBy(dx: markdown.frame.minX, dy: markdown.frame.minY)
  }

  func tailLength(id: String) -> Int { views[id]?.tailLength ?? 0 }
  func isAnimating(id: String) -> Bool { views[id]?.isAnimating == true }

  func apply(traits: UITraitCollection) {
    theme = ChatMarkdownTheme.make(traits: traits, secondary: false)
    secondaryTheme = ChatMarkdownTheme.make(traits: traits, secondary: true)
    entries.removeAll()
    heights.removeAll()
    views.removeAll()
    viewKeys.removeAll()
    recent.removeAll()
  }

  private static func documentContainsCodeBlock(_ nodes: [MarkdownBlockNode]) -> Bool {
    for node in nodes {
      if case .codeBlock = node { return true }
      if !node.children.isEmpty, documentContainsCodeBlock(node.children) { return true }
    }
    return false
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
    let highlightMaps = Self.documentContainsCodeBlock(parsed.document) ? parsed.highlightMaps(theme: activeTheme) : [:]
    let context = MarkdownContent(blocks: parsed.document, rendered: rendered, highlightMaps: highlightMaps)
    let blocks: [ChatMarkdownBlock]
    if !streaming, let first = parsed.document.first {
      // Completed messages keep one native selection range across paragraphs.
      let content: MarkdownContent
      if let rewritten = prepared.rewrittenAll {
        content = MarkdownContent(blocks: rewritten, rendered: context.rendered, highlightMaps: context.highlightMaps, locale: context.locale)
      } else {
        content = FileMarkdownView.content(context, streaming: false)
      }
      blocks = [ChatMarkdownBlock(node: first, content: content)]
    } else {
      let streamingNodes = ChatParseCache.streamingBlocks(from: parsed.document)
      let perBlock = prepared.rewrittenPerBlock
      blocks = streamingNodes.enumerated().map { index, node -> ChatMarkdownBlock in
        if sameContext, let previous, previous.streaming == streaming,
           index < previous.blocks.count, previous.blocks[index].node == node {
          return previous.blocks[index]
        }
        let rewritten = (perBlock != nil && index < perBlock!.count)
          ? perBlock![index]
          : FileMarkdownView.rewriteDocument([node])
        let content = MarkdownContent(blocks: rewritten, rendered: context.rendered, highlightMaps: context.highlightMaps, locale: context.locale)
        return ChatMarkdownBlock(node: node, content: content)
      }
    }
    entries[id] = Entry(text: text, secondary: secondary, streaming: streaming, context: context, math: parsed.mathContext, blocks: blocks)
    return blocks
  }

  func view(id: String, text: String, secondary: Bool, streaming: Bool, width: CGFloat) -> ChatMarkdownView {
    let clampedWidth = max(1, width)
    let nextKey = ViewKey(text: text, secondary: secondary, streaming: streaming, width: clampedWidth)
    if let existing = views[id], viewKeys[id] == nextKey {
      existing.sessionId = sessionId
      if recent.last != id {
        if let idx = recent.firstIndex(of: id) { recent.remove(at: idx) }
        recent.append(id)
      }
      return existing
    }
    let view = views[id] ?? ChatMarkdownView()
    view.sessionId = sessionId
    if view.onLayoutChange == nil {
      view.onLayoutChange = { [weak self] in
        self?.invalidateHeight(id: id)
        self?.onRowLayoutChange?(id)
      }
    }
    views[id] = view
    view.update(blocks(id: id, text: text, secondary: secondary, streaming: streaming), theme: theme(secondary: secondary), streaming: streaming, width: clampedWidth, animateChanges: !nonAnimatedRows.contains(id))
    viewKeys[id] = nextKey
    heights[id] = Height(text: text, secondary: secondary, streaming: streaming, width: clampedWidth, height: view.measuredHeight)
    if recent.last != id {
      if let idx = recent.firstIndex(of: id) { recent.remove(at: idx) }
      recent.append(id)
    }
    trimOffscreenViews(limit: Self.sizingLimit, keeping: id)
    return view
  }

  private func trimOffscreenViews(limit: Int, keeping keptID: String?) {
    // Do not evict a view still attached to a cell: sizing must not create a
    // second copy of that row. Offscreen views remain bounded by the pool.
    while recent.count > limit,
          let index = recent.firstIndex(where: { $0 != keptID && views[$0]?.superview == nil }) {
      let evicted = recent.remove(at: index)
      views[evicted] = nil
      viewKeys[evicted] = nil
    }
  }

  // Flow layout asks every row for its size on each invalidation; only a
  // changed row may touch the bounded sizing pool.
  func height(id: String, text: String, secondary: Bool, streaming: Bool, width: CGFloat) -> CGFloat {
    let width = max(1, width)
    if let cached = heights[id], cached.text == text, cached.secondary == secondary, cached.streaming == streaming, cached.width == width {
      return cached.height
    }
    return view(id: id, text: text, secondary: secondary, streaming: streaming, width: width).measuredHeight
  }

  func invalidateHeight(id: String) {
    heights[id] = nil
    viewKeys[id] = nil
  }

  func retain(_ ids: Set<String>) {
    // Diffable deletion can leave the old cell in UIKit's reuse pool. Retire
    // selection with the row, including the table's independently owned group.
    for (id, view) in views where !ids.contains(id) { view.clearSelection() }
    entries = entries.filter { ids.contains($0.key) }
    heights = heights.filter { ids.contains($0.key) }
    views = views.filter { ids.contains($0.key) }
    viewKeys = viewKeys.filter { ids.contains($0.key) }
    recent.removeAll { !ids.contains($0) }
  }
}
