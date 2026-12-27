import Foundation
import LodyCore
#if canImport(UIKit)
import UIKit
#endif

@MainActor
struct ItemDetailService {
  var load: (RuntimeContract.ItemDetailParams) async throws -> RuntimeContract.ItemDetail
  // Observe the session owner's projection without opening another runtime session.
  var observe: (@escaping @MainActor (Int, String?) -> Void) -> (() -> Void)
}

@MainActor
final class ItemDetailStore {
  struct Item {
    var detail: RuntimeContract.ItemDetail?
    var loading = false
    var error: String?
    var cursor: String?
    var request = UUID()
  }

  let itemIds: [String]
  private(set) var items: [String: Item] = [:]
  var changed: (() -> Void)?
  private let sessionId: String
  private let entryId: String
  private let service: ItemDetailService
  private let retries: KeyedAutoRefresh<String>
  private var generation: Int
  private var revision = -1
  private var expected: [String: Int] = [:]
  private var waiting = false
  private var tasks: [String: Task<Void, Never>] = [:]
  private var observers: NotificationObservers?
  private var unobserve: (() -> Void)?

  init(
    sessionId: String,
    entryId: String,
    itemIds: [String],
    generation: Int,
    service: ItemDetailService,
    retrySleep: @escaping AutoRefreshSleep = AutoRefresh.defaultSleep
  ) {
    precondition(!itemIds.isEmpty && Set(itemIds).count == itemIds.count)
    self.sessionId = sessionId
    self.entryId = entryId
    self.itemIds = itemIds
    self.generation = generation
    self.service = service
    self.retries = KeyedAutoRefresh(policy: .transientRead, sleep: retrySleep)
  }

  isolated deinit {
    unobserve?()
    unobserve = nil
    observers = nil
    for task in tasks.values { task.cancel() }
    tasks.removeAll()
    retries.resetAll()
  }

  func start() {
    guard unobserve == nil else { return }
    unobserve = service.observe { [weak self] generation, json in self?.receive(generation: generation, json: json) }
    #if canImport(UIKit)
    let observers = NotificationObservers()
    observers.observe(UIApplication.didBecomeActiveNotification) { [weak self] in
      guard let self else { return }
      self.retries.rearmRetryable(
        keys: self.itemIds,
        isActive: { self.tasks[$0] != nil }
      ) { [weak self] id in
        self?.retry(id)
      }
    }
    self.observers = observers
    #endif
    for id in itemIds { load(id) }
  }

  func finish() {
    unobserve?()
    unobserve = nil
    observers = nil
    invalidate()
  }

  private func invalidate() {
    for task in tasks.values { task.cancel() }
    tasks.removeAll()
    retries.resetAll()
    items.removeAll()
  }

  func retry(_ id: String) {
    retries.clear(for: id)
    load(id, cursor: items[id]?.cursor, resetRetry: true)
  }

  func loadMore(_ id: String) {
    guard let detail = items[id]?.detail, detail.truncated else { return }
    load(id, cursor: detail.nextCursor, resetRetry: true)
  }

  private func load(_ id: String, cursor: String? = nil, resetRetry: Bool = true) {
    tasks[id]?.cancel()
    retries.cancel(for: id, resetAttempts: resetRetry)
    let token = UUID()
    var item = items[id] ?? Item()
    item.loading = true
    item.error = nil
    item.cursor = cursor
    item.request = token
    items[id] = item
    changed?()
    let load = service.load
    let params = RuntimeContract.ItemDetailParams(sessionId: sessionId, entryId: entryId, itemId: id, cursor: cursor)
    tasks[id] = Task { [weak self] in
      do {
        var page = try await load(params)
        guard let self, items[id]?.request == token else { return }
        guard page.itemId == id else { throw DetailError("Item detail returned a different item ID") }
        guard !page.truncated || (page.nextCursor?.isEmpty == false && page.nextCursor != cursor) else {
          throw DetailError("Truncated item detail requires a new cursor")
        }
        if let expected = expected[id], page.rev < expected { throw DetailError("Item detail revision is behind the session") }
        if cursor != nil {
          guard let previous = items[id]?.detail, previous.rev == page.rev else {
            // A new version cannot be appended to a previous version's blocks.
            self.load(id)
            return
          }
          page.blocks = previous.blocks + page.blocks
          page.rawInput = page.rawInput ?? previous.rawInput
          page.rawOutput = page.rawOutput ?? previous.rawOutput
        }
        retries.clear(for: id)
        items[id]?.detail = page
        items[id]?.loading = false
        tasks[id] = nil
        changed?()
      } catch {
        guard let self, items[id]?.request == token else { return }
        tasks[id] = nil
        if AutoRefreshClassifier.isRetryable(error) {
          let scheduled = retries.schedule(for: id) { [weak self] in
            self?.load(id, cursor: cursor, resetRetry: false)
          }
          if scheduled {
            changed?()
            return
          }
        } else {
          retries.clear(for: id)
        }
        items[id]?.error = error.localizedDescription
        items[id]?.loading = false
        changed?()
      }
    }
  }

  private func receive(generation incoming: Int, json: String?) {
    guard incoming >= generation else { return }
    if incoming > generation {
      invalidate()
      expected.removeAll()
      waiting = true
      generation = incoming
      revision = -1
      changed?()
    }
    guard let json else { return }
    do {
      let envelope = try JSONDecoder().decode(Projection.self, from: Data(json.utf8))
      guard envelope.v == 1 else { throw DetailError("Unsupported session projection version", unsupported: true) }
      guard envelope.revision > revision else { return }
      revision = envelope.revision
      guard envelope.status == "live" else { changed?(); return }
      let resuming = waiting
      waiting = false
      let entry = envelope.entries.first { $0.id == entryId }
      let projected = (entry?.items ?? []).flatMap { [$0] + ($0.run?.items ?? []) }
      for id in itemIds {
        if let item = projected.first(where: { $0.itemId == id }) {
          let previous = expected[id] ?? items[id]?.detail?.rev
          expected[id] = item.rev
          if !resuming, item.rev > (previous ?? -1) { load(id) }
        }
        if resuming { load(id) }
      }
    } catch {
      for id in itemIds { items[id, default: Item()].error = error.localizedDescription }
      changed?()
    }
  }

  private struct Projection: Decodable {
    var v: Int
    var revision: Int
    var status: String
    var entries: [Entry]
    struct Entry: Decodable { var id: String; var items: [ProjectedItem] }
    struct ProjectedItem: Decodable {
      var itemId: String
      var rev: Int
      var run: Run?
      struct Run: Decodable { var items: [ProjectedItem]? }
    }
  }

  /// Protocol faults keep their diagnostic `message`; people read a localized summary under
  /// `detail.error.load` instead of the internal wording.
  private struct DetailError: LocalizedError, AutoRefreshClassifiableError, CustomDebugStringConvertible {
    var message: String
    var unsupported = false
    init(_ message: String, unsupported: Bool = false) {
      self.message = message
      self.unsupported = unsupported
    }
    var errorDescription: String? {
      unsupported
        ? String(localized: "detail.error.unsupported", bundle: .lody)
        : String(localized: "detail.error.outOfSync", bundle: .lody)
    }
    var debugDescription: String { message }
    var isAutoRefreshRetryable: Bool { false }
  }
}

/// Decodes safe inline raster tool images (base64 `data` or `data:` URI) with strict bounds.
enum ItemDetailImageDecoder {
  struct DecodedImage: Equatable {
    var mimeType: String
    var bytes: Data
    var name: String
  }

  private static let maxBase64Chars = 20 * 1024 * 1024
  private static let maxRawChars = 22 * 1024 * 1024
  private static let maxBytes = 15 * 1024 * 1024
  private static let safeExtensions: [String: String] = [
    "image/png": "png",
    "image/jpeg": "jpg",
    "image/gif": "gif",
    "image/webp": "webp",
  ]

  static func decode(mimeType: String?, data: String?, uri: String?) -> DecodedImage? {
    let rawMime: String
    let rawBase64: Substring
    if let data, data.utf8.count > maxRawChars { return nil }
    if let data, data.contains(where: { !$0.isWhitespace }) {
      guard let mimeType else { return nil }
      rawMime = mimeType
      rawBase64 = data[...]
    } else if let uri,
              uri.utf8.count <= maxRawChars,
              uri.prefix(5).lowercased() == "data:",
              let comma = uri.firstIndex(of: ",") {
      let headerStart = uri.index(uri.startIndex, offsetBy: 5)
      let header = uri[headerStart..<comma]
      let parts = header.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
      guard parts.last?.lowercased() == "base64", let first = parts.first else { return nil }
      rawMime = first
      rawBase64 = uri[uri.index(after: comma)...]
    } else {
      return nil
    }
    var normalized = rawMime.split(separator: ";", maxSplits: 1).first.map {
      $0.trimmingCharacters(in: .whitespaces).lowercased()
    } ?? ""
    if normalized == "image/jpg" { normalized = "image/jpeg" }
    guard let ext = safeExtensions[normalized] else { return nil }
    let cleaned = String(rawBase64.filter { !$0.isWhitespace })
    guard !cleaned.isEmpty, cleaned.count <= maxBase64Chars,
          let bytes = Data(base64Encoded: cleaned),
          !bytes.isEmpty, bytes.count <= maxBytes else { return nil }
    return DecodedImage(mimeType: normalized, bytes: bytes, name: "image.\(ext)")
  }
}
