import CoreImage
import Foundation
import ImageIO
import Kingfisher
import UIKit

/// Centralized Kingfisher image loading and caching configuration.
///
/// Public images (avatars, workspace icons, repository icons, public markdown images) and
/// authenticated conversation images use strictly separated caches and downloaders so that
/// sign-out and account switching wipe authenticated bytes without discarding public avatars,
/// and nonproduction builds remain isolated via `BackendEnvironment.storageSuffix`.
enum LodyImagePipeline {
  static let avatarDiskRefreshInterval: TimeInterval = 24 * 60 * 60
  static let maxShareImageBytes = 20 * 1024 * 1024

  static let publicCache: ImageCache = {
    let cache = ImageCache(name: "lody-public-v1\(BackendEnvironment.storageSuffix)")
    cache.memoryStorage.config.totalCostLimit = 32 * 1024 * 1024
    cache.memoryStorage.config.countLimit = 256
    cache.diskStorage.config.sizeLimit = 64 * 1024 * 1024
    cache.diskStorage.config.expiration = .days(30)
    return cache
  }()

  static let publicDownloader: ImageDownloader = {
    let downloader = ImageDownloader(name: "lody-public")
    downloader.downloadTimeout = 15
    return downloader
  }()

  static let publicManager = KingfisherManager(
    downloader: publicDownloader,
    cache: publicCache
  )

  static let authenticatedCache: ImageCache = {
    let cache = ImageCache(name: "lody-auth-images-v1\(BackendEnvironment.storageSuffix)")
    cache.memoryStorage.config.totalCostLimit = 64 * 1024 * 1024
    cache.memoryStorage.config.countLimit = 128
    cache.diskStorage.config.sizeLimit = 256 * 1024 * 1024
    cache.diskStorage.config.expiration = .days(14)
    return cache
  }()

  static let authenticatedDownloader: ImageDownloader = {
    let downloader = ImageDownloader(name: "lody-auth")
    // Keep authenticated image bytes out of URLSession's shared URLCache and cookie store;
    // Kingfisher's isolated `authenticatedCache` is the sole persistence layer and is wiped on sign-out.
    let configuration = URLSessionConfiguration.ephemeral
    configuration.urlCache = nil
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    configuration.timeoutIntervalForRequest = 30
    downloader.sessionConfiguration = configuration
    downloader.downloadTimeout = 30
    return downloader
  }()

  static let authenticatedManager = KingfisherManager(
    downloader: authenticatedDownloader,
    cache: authenticatedCache
  )

  static let publicRequestModifier = AnyModifier { request in
    var modified = request
    modified.timeoutInterval = 15
    modified.setValue("image/*", forHTTPHeaderField: "Accept")
    return modified
  }

  static func authenticatedRequestModifier(token: String) -> AnyModifier {
    AnyModifier { request in
      var modified = request
      modified.cachePolicy = .reloadIgnoringLocalCacheData
      modified.timeoutInterval = 30
      modified.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
      modified.setValue("image/*,*/*", forHTTPHeaderField: "Accept")
      return modified
    }
  }

  static func publicOptions(
    processor: (any ImageProcessor)? = nil,
    forceRefresh: Bool = false,
    cacheOriginalImage: Bool = false
  ) -> KingfisherOptionsInfo {
    var options: KingfisherOptionsInfo = [
      .targetCache(publicCache),
      .downloader(publicDownloader),
      .requestModifier(publicRequestModifier),
      .backgroundDecode,
    ]
    if let processor {
      options.append(.processor(processor))
    }
    if cacheOriginalImage {
      options.append(.cacheOriginalImage)
    }
    if forceRefresh {
      options.append(.forceRefresh)
    }
    return options
  }

  static func authenticatedOptions(
    token: String,
    cache: ImageCache = authenticatedCache,
    downloader: ImageDownloader = authenticatedDownloader,
    processor: (any ImageProcessor)? = nil,
    forceRefresh: Bool = false
  ) -> KingfisherOptionsInfo {
    var options: KingfisherOptionsInfo = [
      .targetCache(cache),
      .downloader(downloader),
      .requestModifier(authenticatedRequestModifier(token: token)),
      .backgroundDecode,
    ]
    if let processor {
      options.append(.processor(processor))
    }
    if forceRefresh {
      options.append(.forceRefresh)
    }
    return options
  }

  static func clearAuthenticatedMemoryCache() {
    authenticatedCache.clearMemoryCache()
  }

  static func clearAllMemoryCaches() {
    authenticatedCache.clearMemoryCache()
    publicCache.clearMemoryCache()
    if Thread.isMainThread {
      MainActor.assumeIsolated {
        LodyListPhoto.clearMemoryCache()
        RepositoryImages.clearMemoryCache()
      }
    } else {
      Task { @MainActor in
        LodyListPhoto.clearMemoryCache()
        RepositoryImages.clearMemoryCache()
      }
    }
  }

  static func clearAuthenticatedCache() async {
    authenticatedCache.clearMemoryCache()
    await withCheckedContinuation { continuation in
      authenticatedCache.clearDiskCache {
        continuation.resume()
      }
    }
  }

  static func isDiskEntryFresh(forKey key: String, in cache: ImageCache, maxAge: TimeInterval) -> Bool {
    let path = cache.cachePath(forKey: key)
    guard let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.contentModificationDateKey]),
          let date = values.contentModificationDate else {
      return false
    }
    return Date().timeIntervalSince(date) < maxAge
  }

  /// Retrieves an image through Kingfisher with Swift structured concurrency cancellation.
  static func retrieveImage(
    with url: URL,
    manager: KingfisherManager,
    options: KingfisherOptionsInfo
  ) async throws -> RetrieveImageResult {
    final class TaskBox: @unchecked Sendable {
      private let lock = NSLock()
      private var task: DownloadTask?
      private var cancelled = false

      func set(_ task: DownloadTask?) {
        lock.lock()
        let shouldCancel = cancelled
        self.task = task
        lock.unlock()
        if shouldCancel { task?.cancel() }
      }

      func cancel() {
        lock.lock()
        cancelled = true
        let active = task
        lock.unlock()
        active?.cancel()
      }
    }

    let box = TaskBox()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        let task = manager.retrieveImage(with: url, options: options) { result in
          switch result {
          case .success(let value):
            continuation.resume(returning: value)
          case .failure(let error):
            if error.isTaskCancelled {
              continuation.resume(throwing: CancellationError())
            } else {
              continuation.resume(throwing: error)
            }
          }
        }
        box.set(task)
      }
    } onCancel: {
      box.cancel()
    }
  }

  /// Reads an image from a Kingfisher cache (memory or disk) without touching the network.
  static func retrieveCachedImage(
    forKey key: String,
    cache: ImageCache,
    options: KingfisherOptionsInfo = [.backgroundDecode]
  ) async -> UIImage? {
    await withCheckedContinuation { continuation in
      cache.retrieveImage(forKey: key, options: options) { result in
        switch result {
        case .success(let value):
          continuation.resume(returning: value.image)
        case .failure:
          continuation.resume(returning: nil)
        }
      }
    }
  }
}

/// Decodes and downsamples image bytes to a bounded pixel budget using ImageIO,
/// keeping EXIF orientation and `.alwaysOriginal` rendering mode.
struct LodyThumbnailProcessor: ImageProcessor {
  let maxPixelSize: Int
  let maxDataBytes: Int?

  init(maxPixelSize: Int, maxDataBytes: Int? = nil) {
    self.maxPixelSize = maxPixelSize
    self.maxDataBytes = maxDataBytes
  }

  var identifier: String {
    if let maxDataBytes {
      return "ai.lody.thumbnail.\(maxPixelSize).max\(maxDataBytes)"
    }
    return "ai.lody.thumbnail.\(maxPixelSize)"
  }

  func process(item: ImageProcessItem, options: KingfisherParsedOptionsInfo) -> KFCrossPlatformImage? {
    switch item {
    case .data(let data):
      if let maxDataBytes, data.count > maxDataBytes { return nil }
      return Self.decode(data, maxPixelSize: maxPixelSize)
    case .image(let image):
      let pixelWidth = image.size.width * image.scale
      let pixelHeight = image.size.height * image.scale
      let longest = max(pixelWidth, pixelHeight)
      guard longest > CGFloat(maxPixelSize), longest > 0 else {
        return image.withRenderingMode(.alwaysOriginal)
      }
      let ratio = CGFloat(maxPixelSize) / longest
      let target = CGSize(width: max(1, floor(pixelWidth * ratio)), height: max(1, floor(pixelHeight * ratio)))
      let format = UIGraphicsImageRendererFormat()
      format.scale = 1
      format.opaque = false
      return UIGraphicsImageRenderer(size: target, format: format).image { _ in
        image.draw(in: CGRect(origin: .zero, size: target))
      }.withRenderingMode(.alwaysOriginal)
    }
  }

  static func decode(_ data: Data, maxPixelSize: Int) -> UIImage? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
    ]
    guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
    return UIImage(cgImage: cg, scale: 1, orientation: .up).withRenderingMode(.alwaysOriginal)
  }
}

/// Crops and rasterizes a circular avatar at explicit Retina scale so 36 pt avatars keep 108 px detail.
struct LodyCircleAvatarProcessor: ImageProcessor {
  let size: CGSize
  let rasterScale: CGFloat

  var identifier: String {
    "ai.lody.avatar.circle.\(Int(size.width))x\(Int(size.height))@\(Int(rasterScale))"
  }

  func process(item: ImageProcessItem, options: KingfisherParsedOptionsInfo) -> KFCrossPlatformImage? {
    let base: UIImage?
    switch item {
    case .data(let data):
      base = LodyThumbnailProcessor.decode(data, maxPixelSize: Int(max(size.width, size.height) * rasterScale))
    case .image(let image):
      base = image
    }
    guard let base else { return nil }
    return Self.circular(base, size: size, rasterScale: rasterScale)
  }

  static func circular(_ image: UIImage, size: CGSize, rasterScale: CGFloat) -> UIImage {
    let format = UIGraphicsImageRendererFormat()
    format.opaque = false
    // Decoded CGImages have scale 1; keep the thumbnail pixel budget when masking.
    format.scale = rasterScale
    return UIGraphicsImageRenderer(size: size, format: format).image { _ in
      UIBezierPath(ovalIn: CGRect(origin: .zero, size: size)).addClip()
      let scale = max(size.width / max(image.size.width, 1), size.height / max(image.size.height, 1))
      image.draw(in: CGRect(
        x: (size.width - image.size.width * scale) / 2,
        y: (size.height - image.size.height * scale) / 2,
        width: image.size.width * scale,
        height: image.size.height * scale
      ))
    }.withRenderingMode(.alwaysOriginal)
  }
}

/// Applies the repository list's muted saturation and alpha treatment through Kingfisher's cache pipeline.
struct LodyMutedRepositoryProcessor: ImageProcessor {
  let size: CGSize
  let rasterScale: CGFloat

  private static let context = CIContext()

  var identifier: String {
    "ai.lody.repo.muted.\(Int(size.width))x\(Int(size.height))@\(Int(rasterScale))"
  }

  func process(item: ImageProcessItem, options: KingfisherParsedOptionsInfo) -> KFCrossPlatformImage? {
    let base: UIImage?
    switch item {
    case .data(let data):
      base = LodyThumbnailProcessor.decode(data, maxPixelSize: Int(max(size.width, size.height) * rasterScale))
    case .image(let image):
      base = image
    }
    guard let base else { return nil }
    return Self.mute(base, size: size)
  }

  static func mute(_ image: UIImage, size: CGSize) -> UIImage {
    guard let input = CIImage(image: image),
          let cg = context.createCGImage(
            input.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0.55]),
            from: input.extent
          ) else {
      return image.withRenderingMode(.alwaysOriginal)
    }
    return UIGraphicsImageRenderer(size: size).image { _ in
      UIImage(cgImage: cg).draw(in: CGRect(origin: .zero, size: size), blendMode: .normal, alpha: 0.8)
    }.withRenderingMode(.alwaysOriginal)
  }
}
