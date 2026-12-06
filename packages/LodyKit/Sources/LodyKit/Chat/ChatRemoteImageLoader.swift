import Foundation
import Kingfisher
import UIKit

/// Fetches authenticated remote conversation images through Kingfisher's isolated
/// memory + disk cache with sequential fallback URLs, bounded `.media` backoff,
/// and automatic foreground re-arm on transient failures.
@MainActor
final class ChatRemoteImageLoader {
  enum State {
    case loading
    case loaded(UIImage)
    case failed(retryable: Bool)
  }

  typealias Fetch = @Sendable (URLRequest) async throws -> (Data, URLResponse)
  typealias TokenProvider = @Sendable () throws -> String?

  private let loader: AutoRefreshLoader
  private let cache: ImageCache
  private let cacheToDisk: Bool
  private let downloader: ImageDownloader
  private let fetch: Fetch?
  private let tokenProvider: TokenProvider
  private var activeURLs: [URL]?
  private var hasLoadedImage = false

  init(
    policy: AutoRefreshPolicy = .media,
    sleep: @escaping AutoRefreshSleep = AutoRefresh.defaultSleep,
    cache: ImageCache? = nil,
    downloader: ImageDownloader = LodyImagePipeline.authenticatedDownloader,
    fetch: Fetch? = nil,
    tokenProvider: @escaping TokenProvider = { try AuthKeychain.read() }
  ) {
    self.loader = AutoRefreshLoader(policy: policy, sleep: sleep)
    if let cache {
      self.cache = cache
      self.cacheToDisk = true
    } else if fetch != nil {
      // Custom test fetches default to an isolated memory-only cache so parallel tests stay independent.
      self.cache = ImageCache(name: "lody-test-\(UUID().uuidString)")
      self.cacheToDisk = false
    } else {
      self.cache = LodyImagePipeline.authenticatedCache
      self.cacheToDisk = true
    }
    self.downloader = downloader
    self.fetch = fetch
    self.tokenProvider = tokenProvider
  }

  /// Starts loading `urls` sequentially (for example `[thumbnail, original]` or `[remote]`).
  /// Memory cache hits resolve synchronously; identical in-flight or already-loaded chains are
  /// deduplicated unless `force` is `true`.
  func load(
    urls: [URL],
    force: Bool = false,
    onState: @escaping @MainActor (State) -> Void
  ) {
    guard !urls.isEmpty else {
      cancel()
      onState(.failed(retryable: false))
      return
    }
    if !force, activeURLs == urls, loader.isLoading || hasLoadedImage {
      return
    }
    if let cached = cachedImageInMemory(for: urls) {
      loader.cancel()
      activeURLs = urls
      hasLoadedImage = true
      onState(.loaded(cached))
      return
    }
    activeURLs = urls
    hasLoadedImage = false
    let cache = cache
    let cacheToDisk = cacheToDisk
    let downloader = downloader
    let fetch = fetch
    let tokenProvider = tokenProvider
    loader.load(
      run: {
        try await Self.attempt(
          urls: urls,
          cache: cache,
          cacheToDisk: cacheToDisk,
          downloader: downloader,
          fetch: fetch,
          tokenProvider: tokenProvider
        )
      },
      onLoading: {
        onState(.loading)
      },
      onComplete: { [weak self] result, retryableFailure in
        guard let self else { return }
        switch result {
        case .success(let image?):
          self.hasLoadedImage = true
          onState(.loaded(image))
        case .success(nil), .failure:
          self.hasLoadedImage = false
          onState(.failed(retryable: retryableFailure))
        }
      }
    )
  }

  func cancel() {
    loader.cancel()
    activeURLs = nil
    hasLoadedImage = false
  }

  private func cachedImageInMemory(for urls: [URL]) -> UIImage? {
    for url in urls {
      if let image = cache.retrieveImageInMemoryCache(forKey: url.cacheKey) {
        return image
      }
    }
    return nil
  }

  static func makeRequest(url: URL, token: String) -> URLRequest {
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    request.setValue("image/*,*/*", forHTTPHeaderField: "Accept")
    return request
  }

  /// Single unretried authenticated fetch for Copy, Save, and Share of original remote images,
  /// reading from and populating Kingfisher's authenticated cache.
  static func fetchImage(
    url: URL,
    cache: ImageCache = LodyImagePipeline.authenticatedCache,
    downloader: ImageDownloader = LodyImagePipeline.authenticatedDownloader,
    fetch: Fetch? = nil,
    tokenProvider: @escaping TokenProvider = { try AuthKeychain.read() }
  ) async -> UIImage? {
    if let cached = await LodyImagePipeline.retrieveCachedImage(forKey: url.cacheKey, cache: cache) {
      return cached
    }
    guard let token = try? tokenProvider() else { return nil }
    if let fetch {
      let request = makeRequest(url: url, token: token)
      guard let (data, response) = try? await fetch(request),
            let http = response as? HTTPURLResponse,
            (200..<300).contains(http.statusCode),
            let image = UIImage(data: data) else {
        return nil
      }
      _ = try? await cache.store(image, original: data, forKey: url.cacheKey, toDisk: true)
      return image
    }
    let manager = KingfisherManager(downloader: downloader, cache: cache)
    let options = LodyImagePipeline.authenticatedOptions(
      token: token,
      cache: cache,
      downloader: downloader
    )
    return try? await LodyImagePipeline.retrieveImage(with: url, manager: manager, options: options).image
  }

  private static func attempt(
    urls: [URL],
    cache: ImageCache,
    cacheToDisk: Bool,
    downloader: ImageDownloader,
    fetch: Fetch?,
    tokenProvider: TokenProvider
  ) async throws -> AutoRefreshOutcome<UIImage?> {
    for url in urls {
      try Task.checkCancellation()
      if let cached = await LodyImagePipeline.retrieveCachedImage(forKey: url.cacheKey, cache: cache) {
        return .complete(cached)
      }
    }
    guard let token = try? tokenProvider() else {
      return .retryable(nil)
    }
    let manager = KingfisherManager(downloader: downloader, cache: cache)
    var lastRetryable = false
    for url in urls {
      try Task.checkCancellation()
      if let fetch {
        let request = makeRequest(url: url, token: token)
        do {
          let (data, response) = try await fetch(request)
          try Task.checkCancellation()
          let statusCode = (response as? HTTPURLResponse)?.statusCode
          let valid = statusCode.map { (200..<300).contains($0) } ?? false
          if valid, let decoded = UIImage(data: data) {
            _ = try? await cache.store(decoded, original: data, forKey: url.cacheKey, toDisk: cacheToDisk)
            return .complete(decoded)
          }
          if valid {
            lastRetryable = false
          } else if let statusCode {
            lastRetryable = AutoRefreshClassifier.isRetryableHTTPStatus(statusCode)
          } else {
            lastRetryable = true
          }
        } catch is CancellationError {
          throw CancellationError()
        } catch {
          lastRetryable = AutoRefreshClassifier.isRetryable(error)
        }
      } else {
        let options = LodyImagePipeline.authenticatedOptions(
          token: token,
          cache: cache,
          downloader: downloader
        )
        do {
          let result = try await LodyImagePipeline.retrieveImage(
            with: url,
            manager: manager,
            options: options
          )
          try Task.checkCancellation()
          return .complete(result.image)
        } catch is CancellationError {
          throw CancellationError()
        } catch let error as KingfisherError {
          if error.isTaskCancelled {
            throw CancellationError()
          }
          lastRetryable = isRetryable(error)
        } catch {
          lastRetryable = AutoRefreshClassifier.isRetryable(error)
        }
      }
    }
    return lastRetryable ? .retryable(nil) : .terminal(nil)
  }

  private static func isRetryable(_ error: KingfisherError) -> Bool {
    switch error {
    case .responseError(let reason):
      switch reason {
      case .invalidHTTPStatusCode(let response):
        return AutoRefreshClassifier.isRetryableHTTPStatus(response.statusCode)
      case .URLSessionError(let underlying):
        return AutoRefreshClassifier.isRetryable(underlying)
      case .invalidURLResponse, .dataModifyingFailed, .noURLResponse, .cancelledByDelegate:
        return true
      }
    case .requestError, .processorError, .imageSettingError, .cacheError:
      return false
    }
  }
}
