import Foundation
import Kingfisher
import UIKit
import XCTest
@testable import LodyKit

private final class StubImageURLProtocol: URLProtocol, @unchecked Sendable {
  typealias Handler = @Sendable (URLRequest) -> (statusCode: Int, data: Data, mimeType: String?)

  private static let lock = NSLock()
  nonisolated(unsafe) private static var handlers: [String: Handler] = [:]

  static func register(host: String, handler: @escaping Handler) {
    lock.lock()
    handlers[host] = handler
    lock.unlock()
  }

  static func unregister(host: String) {
    lock.lock()
    handlers.removeValue(forKey: host)
    lock.unlock()
  }

  override class func canInit(with request: URLRequest) -> Bool {
    guard let host = request.url?.host else { return false }
    lock.lock()
    let matched = handlers[host] != nil
    lock.unlock()
    return matched
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func startLoading() {
    guard let url = request.url, let host = url.host else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    Self.lock.lock()
    let handler = Self.handlers[host]
    Self.lock.unlock()
    guard let handler else {
      client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
      return
    }
    let result = handler(request)
    let headers: [String: String] = result.mimeType.map { ["Content-Type": $0] } ?? [:]
    let response = HTTPURLResponse(
      url: url,
      statusCode: result.statusCode,
      httpVersion: "HTTP/1.1",
      headerFields: headers
    )!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: result.data)
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}

@MainActor
final class ImagePipelineTests: XCTestCase {
  private var temporaryDirectories: [URL] = []

  override func tearDown() {
    for dir in temporaryDirectories {
      try? FileManager.default.removeItem(at: dir)
    }
    temporaryDirectories.removeAll()
    super.tearDown()
  }

  private func makeIsolatedCache(name: String) throws -> ImageCache {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("lody-kf-test-\(UUID().uuidString)", isDirectory: true)
    temporaryDirectories.append(dir)
    return try ImageCache(name: name, cacheDirectoryURL: dir)
  }

  private func makeStubDownloader(name: String) -> ImageDownloader {
    let downloader = ImageDownloader(name: name)
    let config = URLSessionConfiguration.ephemeral
    config.urlCache = nil
    config.protocolClasses = [StubImageURLProtocol.self]
    downloader.sessionConfiguration = config
    return downloader
  }

  private static func validPNGData(width: Int = 4, height: Int = 4, color: UIColor = .systemBlue) -> Data {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = true
    let image = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { ctx in
      color.setFill()
      ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    }
    return image.pngData()!
  }

  func testKingfisherAuthenticatedLoaderCachesInMemoryAndDiskWithoutRefetch() async throws {
    let host = "kf-cache-\(UUID().uuidString.lowercased()).example.test"
    let url = URL(string: "https://\(host)/session-images/img-1")!
    let png = Self.validPNGData(width: 24, height: 24, color: .systemTeal)

    let counter = LockedCounter()
    let authHeaderBox = LockedValue<String?>(nil)
    StubImageURLProtocol.register(host: host) { request in
      counter.increment()
      authHeaderBox.set(request.value(forHTTPHeaderField: "Authorization"))
      return (200, png, "image/png")
    }
    defer { StubImageURLProtocol.unregister(host: host) }

    let cache = try makeIsolatedCache(name: "auth-cache-test")
    let downloader = makeStubDownloader(name: "auth-downloader-test")

    // 1. Cold load downloads once through Kingfisher with Bearer auth.
    let firstLoader = ChatRemoteImageLoader(
      policy: .media,
      sleep: { _ in },
      cache: cache,
      downloader: downloader,
      tokenProvider: { "secret-token" }
    )
    let firstLoaded = expectation(description: "first load completes")
    firstLoader.load(urls: [url]) { state in
      if case .loaded = state { firstLoaded.fulfill() }
    }
    await fulfillment(of: [firstLoaded], timeout: 5)
    XCTAssertEqual(counter.value, 1)
    XCTAssertEqual(authHeaderBox.value, "Bearer secret-token")

    // 2. Second loader hits memory cache synchronously without hitting network.
    let secondLoader = ChatRemoteImageLoader(
      policy: .media,
      sleep: { _ in },
      cache: cache,
      downloader: downloader,
      tokenProvider: { "secret-token" }
    )
    var secondStates: [String] = []
    secondLoader.load(urls: [url]) { state in
      switch state {
      case .loading: secondStates.append("loading")
      case .loaded: secondStates.append("loaded")
      case .failed: secondStates.append("failed")
      }
    }
    XCTAssertEqual(secondStates, ["loaded"], "Memory cache hit must deliver synchronously without spinner")
    XCTAssertEqual(counter.value, 1)

    // 3. After evicting memory cache, third loader reads from Kingfisher disk cache without network.
    // Wait briefly for Kingfisher's asynchronous disk write to flush.
    try await Task.sleep(for: .milliseconds(150))
    cache.clearMemoryCache()
    XCTAssertNil(cache.retrieveImageInMemoryCache(forKey: url.cacheKey))

    let thirdLoader = ChatRemoteImageLoader(
      policy: .media,
      sleep: { _ in },
      cache: cache,
      downloader: downloader,
      tokenProvider: { "secret-token" }
    )
    let diskLoaded = expectation(description: "disk cache hit completes")
    thirdLoader.load(urls: [url]) { state in
      if case .loaded = state { diskLoaded.fulfill() }
    }
    await fulfillment(of: [diskLoaded], timeout: 5)
    XCTAssertEqual(counter.value, 1, "Disk cache hit must not trigger a repeat HTTP request")

    // 4. fetchImage for Copy/Save/Share also reuses the cached image without network.
    let fetched = await ChatRemoteImageLoader.fetchImage(
      url: url,
      cache: cache,
      downloader: downloader,
      tokenProvider: { "secret-token" }
    )
    XCTAssertNotNil(fetched)
    XCTAssertEqual(counter.value, 1)
  }

  func testKingfisherFallbackURLCachesOriginalAndSkipsRepeated404Thumbnail() async throws {
    let host = "kf-fallback-\(UUID().uuidString.lowercased()).example.test"
    let thumb = URL(string: "https://\(host)/thumb.png")!
    let orig = URL(string: "https://\(host)/orig.png")!
    let png = Self.validPNGData(width: 16, height: 16, color: .systemOrange)

    let requested = LockedValue<[URL]>([])
    StubImageURLProtocol.register(host: host) { request in
      let url = request.url!
      requested.modify { $0.append(url) }
      if url == thumb {
        return (404, Data(), "text/plain")
      }
      return (200, png, "image/png")
    }
    defer { StubImageURLProtocol.unregister(host: host) }

    let cache = try makeIsolatedCache(name: "fallback-cache-test")
    let downloader = makeStubDownloader(name: "fallback-downloader-test")

    let first = ChatRemoteImageLoader(
      policy: .media,
      sleep: { _ in },
      cache: cache,
      downloader: downloader,
      tokenProvider: { "token" }
    )
    let firstDone = expectation(description: "fallback loaded")
    first.load(urls: [thumb, orig]) { state in
      if case .loaded = state { firstDone.fulfill() }
    }
    await fulfillment(of: [firstDone], timeout: 5)
    XCTAssertEqual(requested.value, [thumb, orig])

    // Subsequent load resolves original from cache without re-requesting the 404 thumbnail.
    let second = ChatRemoteImageLoader(
      policy: .media,
      sleep: { _ in },
      cache: cache,
      downloader: downloader,
      tokenProvider: { "token" }
    )
    var loadedImmediately = false
    second.load(urls: [thumb, orig]) { state in
      if case .loaded = state { loadedImmediately = true }
    }
    XCTAssertTrue(loadedImmediately)
    XCTAssertEqual(requested.value, [thumb, orig])
  }

  func testKingfisherErrorClassificationRetries503AndTerminates403AndCorruptBytes() async throws {
    let host = "kf-errors-\(UUID().uuidString.lowercased()).example.test"
    let retryURL = URL(string: "https://\(host)/retry.png")!
    let forbiddenURL = URL(string: "https://\(host)/forbidden.png")!
    let corruptURL = URL(string: "https://\(host)/corrupt.png")!
    let png = Self.validPNGData()

    let retryAttempts = LockedCounter()
    let forbiddenAttempts = LockedCounter()
    let corruptAttempts = LockedCounter()

    StubImageURLProtocol.register(host: host) { request in
      switch request.url! {
      case retryURL:
        let count = retryAttempts.incrementAndGet()
        return count <= 1 ? (503, Data(), "text/plain") : (200, png, "image/png")
      case forbiddenURL:
        forbiddenAttempts.increment()
        return (403, Data(), "text/plain")
      default:
        corruptAttempts.increment()
        return (200, Data("not-an-image".utf8), "image/png")
      }
    }
    defer { StubImageURLProtocol.unregister(host: host) }

    let cache = try makeIsolatedCache(name: "errors-cache-test")
    let downloader = makeStubDownloader(name: "errors-downloader-test")

    let retryLoader = ChatRemoteImageLoader(
      policy: .media,
      sleep: { _ in },
      cache: cache,
      downloader: downloader,
      tokenProvider: { "token" }
    )
    let recovered = expectation(description: "503 recovers via Kingfisher")
    retryLoader.load(urls: [retryURL]) { state in
      if case .loaded = state { recovered.fulfill() }
    }
    await fulfillment(of: [recovered], timeout: 5)
    XCTAssertEqual(retryAttempts.value, 2)

    let forbiddenLoader = ChatRemoteImageLoader(
      policy: .media,
      sleep: { _ in },
      cache: cache,
      downloader: downloader,
      tokenProvider: { "token" }
    )
    let forbiddenFailed = expectation(description: "403 fails terminally")
    var forbiddenRetryable: Bool?
    forbiddenLoader.load(urls: [forbiddenURL]) { state in
      if case .failed(let retryable) = state {
        forbiddenRetryable = retryable
        forbiddenFailed.fulfill()
      }
    }
    await fulfillment(of: [forbiddenFailed], timeout: 5)
    XCTAssertEqual(forbiddenAttempts.value, 1)
    XCTAssertEqual(forbiddenRetryable, false)

    let corruptLoader = ChatRemoteImageLoader(
      policy: .media,
      sleep: { _ in },
      cache: cache,
      downloader: downloader,
      tokenProvider: { "token" }
    )
    let corruptFailed = expectation(description: "corrupt bytes fail terminally")
    var corruptRetryable: Bool?
    corruptLoader.load(urls: [corruptURL]) { state in
      if case .failed(let retryable) = state {
        corruptRetryable = retryable
        corruptFailed.fulfill()
      }
    }
    await fulfillment(of: [corruptFailed], timeout: 5)
    XCTAssertEqual(corruptAttempts.value, 1)
    XCTAssertEqual(corruptRetryable, false)
  }

  func testClearAuthenticatedCacheWipesAuthOnlyAndPreservesPublicCache() async throws {
    let authKey = "https://example.test/auth-clear-\(UUID().uuidString).png"
    let publicKey = "https://example.test/public-keep-\(UUID().uuidString).png"
    let png = Self.validPNGData()
    let image = UIImage(data: png)!

    await withCheckedContinuation { continuation in
      LodyImagePipeline.authenticatedCache.store(image, original: png, forKey: authKey, toDisk: true) { _ in
        continuation.resume()
      }
    }
    await withCheckedContinuation { continuation in
      LodyImagePipeline.publicCache.store(image, original: png, forKey: publicKey, toDisk: true) { _ in
        continuation.resume()
      }
    }
    defer {
      LodyImagePipeline.publicCache.removeImage(forKey: publicKey)
    }

    await LodyImagePipeline.clearAuthenticatedCache()

    let authAfter = await LodyImagePipeline.retrieveCachedImage(
      forKey: authKey,
      cache: LodyImagePipeline.authenticatedCache
    )
    let publicAfter = await LodyImagePipeline.retrieveCachedImage(
      forKey: publicKey,
      cache: LodyImagePipeline.publicCache
    )
    XCTAssertNil(authAfter, "Authenticated image cache must be empty after sign-out cleanup")
    XCTAssertNotNil(publicAfter, "Public avatar cache must remain intact when clearing authenticated cache")
  }

  func testDiskFreshnessCheckAndProcessors() async throws {
    let cache = try makeIsolatedCache(name: "freshness-test")
    let key = "https://example.test/avatar.png"
    let png = Self.validPNGData(width: 120, height: 120, color: .systemIndigo)
    let image = UIImage(data: png)!

    await withCheckedContinuation { continuation in
      cache.store(image, original: png, forKey: key, toDisk: true) { _ in
        continuation.resume()
      }
    }

    XCTAssertTrue(LodyImagePipeline.isDiskEntryFresh(forKey: key, in: cache, maxAge: 24 * 60 * 60))
    let path = cache.cachePath(forKey: key)
    try FileManager.default.setAttributes(
      [.modificationDate: Date(timeIntervalSince1970: 1)],
      ofItemAtPath: path
    )
    XCTAssertFalse(LodyImagePipeline.isDiskEntryFresh(forKey: key, in: cache, maxAge: 24 * 60 * 60))
    let stillReadable = await LodyImagePipeline.retrieveCachedImage(forKey: key, cache: cache)
    XCTAssertNotNil(stillReadable, "Stale disk avatar must remain readable offline while background refresh runs")

    let oversized = LodyThumbnailProcessor(maxPixelSize: 64, maxDataBytes: 10)
    XCTAssertNil(oversized.process(item: .data(png), options: KingfisherParsedOptionsInfo(nil)))

    let thumb = LodyThumbnailProcessor(maxPixelSize: 64)
    let decoded = thumb.process(item: .data(png), options: KingfisherParsedOptionsInfo(nil))
    XCTAssertEqual(decoded?.cgImage?.width, 64)
    XCTAssertEqual(decoded?.cgImage?.height, 64)

    let muted = LodyMutedRepositoryProcessor(size: CGSize(width: 36, height: 36), rasterScale: 3)
      .process(item: .data(png), options: KingfisherParsedOptionsInfo(nil))
    XCTAssertNotNil(muted)
    XCTAssertEqual(muted?.size, CGSize(width: 36, height: 36))
  }
}

private final class LockedCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0

  var value: Int { lock.withLock { count } }

  func increment() {
    lock.withLock { count += 1 }
  }

  func incrementAndGet() -> Int {
    lock.withLock {
      count += 1
      return count
    }
  }
}

private final class LockedValue<T>: @unchecked Sendable {
  private let lock = NSLock()
  private var storage: T

  init(_ value: T) {
    self.storage = value
  }

  var value: T { lock.withLock { storage } }

  func set(_ next: T) {
    lock.withLock { storage = next }
  }

  func modify(_ body: (inout T) -> Void) {
    lock.withLock { body(&storage) }
  }
}
