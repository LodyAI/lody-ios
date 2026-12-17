import Kingfisher
import UIKit

@MainActor
enum LodyListPhoto {
  enum Shape { case circle, original }

  nonisolated static let size = CGSize(width: 36, height: 36)
  private nonisolated static let rasterScale: CGFloat = 3
  private nonisolated static let originalProcessor = LodyThumbnailProcessor(
    maxPixelSize: Int(size.width * rasterScale)
  )
  private nonisolated static let circleProcessor = LodyCircleAvatarProcessor(
    size: size,
    rasterScale: rasterScale
  )
  private static var refreshedURLs = Set<URL>()

  static func url(_ value: String) -> URL? {
    guard let url = URL(string: value), url.user == nil, url.password == nil else { return nil }
    let scheme = url.scheme?.lowercased()
    if scheme == "https" { return url }
    if scheme == "data", value.hasPrefix("data:image/") { return url }
    if url.isFileURL { return url }
    return nil
  }

  private nonisolated static func processor(for shape: Shape) -> any ImageProcessor {
    switch shape {
    case .circle: return circleProcessor
    case .original: return originalProcessor
    }
  }

  static func cached(_ url: URL, shape: Shape = .circle) -> UIImage? {
    LodyImagePipeline.publicCache.retrieveImageInMemoryCache(
      forKey: url.cacheKey,
      options: [.processor(processor(for: shape))]
    )
  }

  static func image(for url: URL, shape: Shape = .circle, ready: @escaping (UIImage) -> Void) -> UIImage? {
    if let image = cached(url, shape: shape) { return image }
    if url.isFileURL || url.scheme?.lowercased() == "data" {
      _ = storeLocal(url)
      return cached(url, shape: shape)
    }
    retrieve(url, shape: shape) { image in
      if let image { ready(image) }
    }
    return nil
  }

  static func prime(_ url: URL, from source: URL) {
    guard let data = try? Data(contentsOf: source),
          let thumbnail = LodyThumbnailProcessor.decode(data, maxPixelSize: Int(size.width * rasterScale)) else {
      return
    }
    _ = storeInMemory(thumbnail, for: url)
  }

  static func load(_ url: URL, completion: @escaping (UIImage?) -> Void) {
    if let image = cached(url, shape: .circle) {
      completion(image)
      return
    }
    if url.isFileURL || url.scheme?.lowercased() == "data" {
      completion(storeLocal(url))
      return
    }
    retrieve(url, shape: .circle, completion: completion)
  }

  @discardableResult
  private static func storeLocal(_ url: URL) -> UIImage? {
    guard let data = try? Data(contentsOf: url),
          let thumbnail = LodyThumbnailProcessor.decode(data, maxPixelSize: Int(size.width * rasterScale)) else {
      return nil
    }
    return storeInMemory(thumbnail, for: url)
  }

  private static func storeInMemory(_ thumbnail: UIImage, for url: URL) -> UIImage {
    let circle = circular(thumbnail)
    let key = url.cacheKey
    LodyImagePipeline.publicCache.store(
      thumbnail,
      forKey: key,
      processorIdentifier: originalProcessor.identifier,
      toDisk: false
    )
    LodyImagePipeline.publicCache.store(
      circle,
      forKey: key,
      processorIdentifier: circleProcessor.identifier,
      toDisk: false
    )
    return circle
  }

  private static func retrieve(_ url: URL, shape: Shape, completion: @escaping (UIImage?) -> Void) {
    let options = LodyImagePipeline.publicOptions(
      processor: processor(for: shape),
      cacheOriginalImage: true
    )
    Task { @MainActor in
      do {
        let value = try await LodyImagePipeline.retrieveImage(
          with: url,
          manager: LodyImagePipeline.publicManager,
          options: options
        )
        let image = value.image.withRenderingMode(.alwaysOriginal)
        completion(image)
        if value.cacheType == .disk {
          refreshIfStale(url, shape: shape, ready: completion)
        }
      } catch {
        completion(nil)
      }
    }
  }

  private static func refreshIfStale(_ url: URL, shape: Shape, ready: @escaping (UIImage?) -> Void) {
    guard !refreshedURLs.contains(url) else { return }
    let fresh = LodyImagePipeline.isDiskEntryFresh(
      forKey: url.cacheKey,
      in: LodyImagePipeline.publicCache,
      maxAge: LodyImagePipeline.avatarDiskRefreshInterval
    )
    guard !fresh else { return }
    refreshedURLs.insert(url)
    let options = LodyImagePipeline.publicOptions(
      processor: processor(for: shape),
      forceRefresh: true,
      cacheOriginalImage: true
    )
    Task { @MainActor in
      guard let value = try? await LodyImagePipeline.retrieveImage(
        with: url,
        manager: LodyImagePipeline.publicManager,
        options: options
      ) else {
        return
      }
      ready(value.image.withRenderingMode(.alwaysOriginal))
    }
  }

  static func apply(_ content: inout UIListContentConfiguration, image: UIImage, placeholder: Bool = false) {
    content.image = image
    content.imageProperties.maximumSize = size
    content.imageProperties.reservedLayoutSize = size
    content.imageProperties.cornerRadius = size.width / 2
    content.imageProperties.tintColor = placeholder ? .tertiaryLabel : nil
  }

  private static var monogramCache: [String: UIImage] = [:]

  static func clearMemoryCache() {
    monogramCache.removeAll()
  }

  static func monogram(_ text: String, side: CGFloat) -> UIImage {
    let key = "\(text)#\(Int(round(side * 10)))"
    if let cached = monogramCache[key] { return cached }
    let asset = UIImageAsset()
    for style in [UIUserInterfaceStyle.light, .dark] {
      let traits = UITraitCollection(userInterfaceStyle: style)
      asset.register(draw(text, in: CGRect(x: 0, y: 0, width: side, height: side), traits: traits), with: traits)
    }
    let image = asset.image(with: .current)
    if monogramCache.count >= 128 { monogramCache.removeAll(keepingCapacity: true) }
    monogramCache[key] = image
    return image
  }

  /// An emoji as an untinted image, sized to sit where a row's symbol would.
  static func emoji(_ glyph: String, side: CGFloat) -> UIImage {
    let bounds = CGRect(x: 0, y: 0, width: side, height: side)
    return UIGraphicsImageRenderer(bounds: bounds).image { _ in
      let label = NSAttributedString(string: glyph, attributes: [.font: UIFont.systemFont(ofSize: side * 0.82)])
      let size = label.size()
      label.draw(at: CGPoint(x: (side - size.width) / 2, y: (side - size.height) / 2))
    }.withRenderingMode(.alwaysOriginal)
  }

  private static func draw(_ text: String, in bounds: CGRect, traits: UITraitCollection) -> UIImage {
    UIGraphicsImageRenderer(bounds: bounds).image { _ in
      UIColor.lodyInk.resolvedColor(with: traits).setFill()
      UIBezierPath(ovalIn: bounds).fill()
      let label = NSAttributedString(string: text, attributes: [
        .font: UIFont.systemFont(ofSize: bounds.height * 0.4, weight: .semibold),
        .foregroundColor: UIColor.lodyGround.resolvedColor(with: traits),
      ])
      let size = label.size()
      label.draw(at: CGPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2))
    }.withRenderingMode(.alwaysOriginal)
  }

  nonisolated static func circular(_ image: UIImage) -> UIImage {
    LodyCircleAvatarProcessor.circular(image, size: size, rasterScale: rasterScale)
  }
}

enum LodyListGlyph {
  static let symbolConfiguration = UIImage.SymbolConfiguration(textStyle: .title3)
  static let reservedSize = CGSize(
    width: UIListContentConfiguration.ImageProperties.standardDimension,
    height: UIListContentConfiguration.ImageProperties.standardDimension
  )

  static var size: CGSize {
    UIImage(systemName: "square", withConfiguration: symbolConfiguration)?.size
      ?? CGSize(
        width: UIFont.preferredFont(forTextStyle: .title3).pointSize,
        height: UIFont.preferredFont(forTextStyle: .title3).pointSize
      )
  }

  static func apply(_ content: inout UIListContentConfiguration, image: UIImage?, asset: Bool) {
    content.image = image
    content.imageProperties.preferredSymbolConfiguration = symbolConfiguration
    content.imageProperties.reservedLayoutSize = reservedSize
    if asset {
      content.imageProperties.maximumSize = size
    }
  }
}
