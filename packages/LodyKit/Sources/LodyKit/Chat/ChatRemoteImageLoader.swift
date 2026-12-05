import Foundation
import UIKit

/// Fetches authenticated remote conversation images with sequential fallback URLs, bounded `.media`
/// backoff, and automatic foreground re-arm on transient failures.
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
  private let fetch: Fetch
  private let tokenProvider: TokenProvider
  private var activeURLs: [URL]?
  private var hasLoadedImage = false

  init(
    policy: AutoRefreshPolicy = .media,
    sleep: @escaping AutoRefreshSleep = AutoRefresh.defaultSleep,
    fetch: @escaping Fetch = { try await URLSession.shared.data(for: $0) },
    tokenProvider: @escaping TokenProvider = { try AuthKeychain.read() }
  ) {
    self.loader = AutoRefreshLoader(policy: policy, sleep: sleep)
    self.fetch = fetch
    self.tokenProvider = tokenProvider
  }

  /// Starts loading `urls` sequentially (for example `[thumbnail, original]` or `[remote]`).
  /// Identical in-flight or already-loaded chains are deduplicated unless `force` is `true`.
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
    activeURLs = urls
    hasLoadedImage = false
    let fetch = fetch
    let tokenProvider = tokenProvider
    loader.load(
      run: {
        try await Self.attempt(urls: urls, fetch: fetch, tokenProvider: tokenProvider)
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

  static func makeRequest(url: URL, token: String) -> URLRequest {
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    request.setValue("image/*,*/*", forHTTPHeaderField: "Accept")
    return request
  }

  /// Single unretried authenticated fetch for Copy, Save, and Share of original remote images.
  static func fetchImage(
    url: URL,
    fetch: @escaping Fetch = { try await URLSession.shared.data(for: $0) },
    tokenProvider: @escaping TokenProvider = { try AuthKeychain.read() }
  ) async -> UIImage? {
    guard let token = try? tokenProvider() else { return nil }
    let request = makeRequest(url: url, token: token)
    guard let (data, response) = try? await fetch(request),
          let http = response as? HTTPURLResponse,
          (200..<300).contains(http.statusCode) else {
      return nil
    }
    return UIImage(data: data)
  }

  private static func attempt(
    urls: [URL],
    fetch: Fetch,
    tokenProvider: TokenProvider
  ) async throws -> AutoRefreshOutcome<UIImage?> {
    guard let token = try? tokenProvider() else {
      return .retryable(nil)
    }
    var lastRetryable = false
    for url in urls {
      try Task.checkCancellation()
      let request = makeRequest(url: url, token: token)
      do {
        let (data, response) = try await fetch(request)
        try Task.checkCancellation()
        let statusCode = (response as? HTTPURLResponse)?.statusCode
        let valid = statusCode.map { (200..<300).contains($0) } ?? false
        if valid, let decoded = UIImage(data: data) {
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
    }
    return lastRetryable ? .retryable(nil) : .terminal(nil)
  }
}
