import Foundation
import LodyCore

@MainActor
final class Harness {
  struct Pending {
    var params: RuntimeContract.ItemDetailParams
    var continuation: CheckedContinuation<RuntimeContract.ItemDetail, Error>
  }
  var requests: [Pending] = []
  var receive: (@MainActor (Int, String?) -> Void)?
  var removals = 0
  var service: ItemDetailService {
    .init(load: { [self] params in
      try await withCheckedThrowingContinuation { requests.append(.init(params: params, continuation: $0)) }
    }, observe: { [self] receive in
      self.receive = receive
      return { [self] in removals += 1; self.receive = nil }
    })
  }
  func event(_ generation: Int = 0, _ revision: Int, status: String = "live", itemRev: Int, nested: Bool = false) {
    let item = "{\"itemId\":\"item\",\"rev\":\(itemRev)}"
    let items = nested ? "{\"itemId\":\"task\",\"rev\":1,\"run\":{\"items\":[\(item)]}}" : item
    receive?(generation, "{\"v\":1,\"revision\":\(revision),\"status\":\"\(status)\",\"entries\":[{\"id\":\"entry\",\"items\":[\(items)]}]}")
  }
  func response(_ index: Int, rev: Int = 1, text: String, truncated: Bool = false, cursor: String? = nil) {
    requests[index].continuation.resume(returning: .init(itemId: "item", rev: rev, blocks: [.string(text)],
                                                        truncated: truncated, nextCursor: cursor))
  }
  func fail(_ index: Int) { requests[index].continuation.resume(throwing: CocoaError(.fileReadUnknown)) }
}

@main
struct Check {
  @MainActor static func settle() async { for _ in 0..<20 { await Task.yield() } }
  @MainActor static func main() async {
    let io = Harness()
    let store = ItemDetailStore(sessionId: "session", entryId: "entry", itemIds: ["item"], generation: 0, service: io.service, retrySleep: { _ in })
    store.start()
    await settle()
    precondition(io.requests.count == 1)
    // Transient failure auto-retries with exponential backoff without requiring a manual retry tap.
    io.fail(0)
    await settle()
    precondition(io.requests.count == 2 && store.items["item"]?.error == nil && store.items["item"]?.loading == true)
    io.response(1, text: "first", truncated: true, cursor: "next")
    await settle()
    store.loadMore("item")
    await settle()
    precondition(io.requests[2].params.cursor == "next")
    // Transient cursor failure auto-retries keeping the same cursor and existing blocks.
    io.fail(2)
    await settle()
    precondition(store.items["item"]?.detail?.blocks == [.string("first")])
    precondition(io.requests.count == 4 && io.requests[3].params.cursor == "next")
    io.response(3, text: "second")
    await settle()
    precondition(store.items["item"]?.detail?.blocks == [.string("first"), .string("second")])

    // A nested subagent projection supersedes an outstanding revision request.
    io.event(0, 1, itemRev: 2, nested: true)
    await settle()
    io.event(0, 2, itemRev: 3, nested: true)
    await settle()
    precondition(io.requests.count == 6)
    io.response(5, rev: 3, text: "new")
    io.response(4, rev: 2, text: "late")
    await settle()
    precondition(store.items["item"]?.detail?.blocks == [.string("new")])
    io.event(0, 1, itemRev: 1)
    await settle()
    precondition(io.requests.count == 6)

    // Recovery waits for live, and a replaced generation can never restore its blocks.
    io.receive?(1, nil)
    precondition(store.items.isEmpty)
    io.event(1, 0, status: "syncing", itemRev: 3)
    io.event(0, 9, itemRev: 8)
    await settle()
    precondition(io.requests.count == 6)
    io.event(1, 1, itemRev: 4)
    await settle()
    precondition(io.requests.count == 7)
    io.response(6, rev: 4, text: "recovered", truncated: true, cursor: "page")
    await settle()
    store.loadMore("item")
    await settle()
    io.response(7, rev: 5, text: "wrong revision")
    await settle()
    precondition(io.requests.count == 9 && io.requests[8].params.cursor == nil)
    io.response(8, rev: 5, text: "fresh")
    await settle()
    precondition(store.items["item"]?.detail?.blocks == [.string("fresh")])

    io.event(1, 2, itemRev: 6)
    await settle()
    store.finish()
    io.response(9, rev: 6, text: "after close")
    await settle()
    precondition(store.items.isEmpty && io.removals == 1)

    // Broken pagination contracts fail visibly instead of reloading page one forever.
    store.start()
    await settle()
    io.response(10, rev: 6, text: "invalid", truncated: true)
    await settle()
    precondition(store.items["item"]?.error?.contains("cursor") == true)
    store.finish()
    // A first projection arriving during the initial read must supersede that read too.
    let initial = Harness()
    let starting = ItemDetailStore(sessionId: "session", entryId: "entry", itemIds: ["item"], generation: 0,
                                   service: initial.service)
    starting.start()
    await settle()
    initial.event(0, 1, itemRev: 2)
    await settle()
    precondition(initial.requests.count == 2)
    initial.response(0, rev: 1, text: "old initial response")
    initial.response(1, rev: 2, text: "current initial response")
    await settle()
    precondition(starting.items["item"]?.detail?.rev == 2 && starting.items["item"]?.error == nil)
    starting.finish()

    let recovery = Harness()
    let recovering = ItemDetailStore(sessionId: "session", entryId: "entry", itemIds: ["item"], generation: 0,
                                     service: recovery.service)
    recovering.start()
    await settle()
    recovery.receive?(1, nil)
    recovery.response(0, text: "old runtime")
    await settle()
    precondition(recovering.items.isEmpty && recovery.requests.count == 1)
    recovery.event(1, 0, itemRev: 1)
    await settle()
    recovery.response(1, text: "new runtime")
    await settle()
    precondition(recovering.items["item"]?.detail?.blocks == [.string("new runtime")])
    recovering.finish()

    let multiple = Harness()
    let multi = ItemDetailStore(sessionId: "session", entryId: "entry", itemIds: ["item", "other"], generation: 0,
                                service: multiple.service, retrySleep: { _ in })
    multi.start()
    await settle()
    let first = multiple.requests.firstIndex { $0.params.itemId == "item" }!
    let other = multiple.requests.firstIndex { $0.params.itemId == "other" }!
    multiple.response(first, text: "first item")
    await settle()
    precondition(multi.items["item"]?.loading == false && multi.items["other"]?.loading == true)
    multiple.fail(other)
    await settle()
    // Transient failure auto-retries `other` in isolation without affecting `item`; exhausting retries surfaces the error.
    for _ in 0..<AutoRefreshPolicy.transientRead.delays.count {
      precondition(multi.items["item"]?.error == nil && multi.items["other"]?.loading == true)
      multiple.fail(multiple.requests.count - 1)
      await settle()
    }
    precondition(multi.items["item"]?.error == nil && multi.items["other"]?.error != nil)
    multi.finish()

    // Non-retryable DetailError (e.g. mismatched itemId) fails immediately on attempt 1 without retrying.
    let mismatch = Harness()
    let mismatched = ItemDetailStore(sessionId: "session", entryId: "entry", itemIds: ["item"], generation: 0,
                                     service: mismatch.service, retrySleep: { _ in })
    mismatched.start()
    await settle()
    precondition(mismatch.requests.count == 1)
    mismatch.requests[0].continuation.resume(returning: .init(itemId: "wrong-id", rev: 1, blocks: [.string("bad")],
                                                              truncated: false, nextCursor: nil))
    await settle()
    precondition(mismatch.requests.count == 1 && mismatched.items["item"]?.error != nil && mismatched.items["item"]?.loading == false,
                 "DetailError must fail immediately without retrying")
    mismatched.finish()

    // Tool-call inline image decoder: accepts safe raster base64 & data: URIs, rejects SVG/remote/malformed.
    let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    let pngBase64 = pngBytes.base64EncodedString()
    let splitBase64 = String(pngBase64.prefix(4)) + "\n" + String(pngBase64.dropFirst(4))
    let decodedPng = ItemDetailImageDecoder.decode(mimeType: "image/png", data: splitBase64, uri: nil)
    precondition(decodedPng == .init(mimeType: "image/png", bytes: pngBytes, name: "image.png"))

    let jpegBytes = Data([0xFF, 0xD8, 0xFF, 0xE0])
    let jpegUri = "data:image/jpg;base64," + jpegBytes.base64EncodedString()
    let decodedJpeg = ItemDetailImageDecoder.decode(mimeType: nil, data: nil, uri: jpegUri)
    precondition(decodedJpeg == .init(mimeType: "image/jpeg", bytes: jpegBytes, name: "image.jpg"))

    precondition(ItemDetailImageDecoder.decode(mimeType: "image/svg+xml", data: "PHN2Zy8+", uri: nil) == nil)
    precondition(ItemDetailImageDecoder.decode(mimeType: nil, data: nil, uri: "DATA:image/svg+xml;base64,PHN2Zy8+") == nil)
    precondition(ItemDetailImageDecoder.decode(mimeType: "image/png", data: nil, uri: "https://evil.example/a.png") == nil)
    precondition(ItemDetailImageDecoder.decode(mimeType: "image/png", data: "not***base64", uri: nil) == nil)
    precondition(ItemDetailImageDecoder.decode(mimeType: "image/png", data: String(repeating: " ", count: 23 * 1024 * 1024), uri: nil) == nil)
    precondition(ItemDetailImageDecoder.decode(mimeType: nil, data: nil, uri: "DATA:image/png;base64," + pngBase64) == .init(mimeType: "image/png", bytes: pngBytes, name: "image.png"))

    print("Item detail: retry, pagination, nested revisions, stale responses, recovery, close, cursor and image decoding passed")
  }
}
