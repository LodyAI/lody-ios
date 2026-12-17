import Foundation
import ImageIO
import LodyCore
import UIKit

/// Downsampling decoder for Today images using `CGImageSourceCreateThumbnailAtIndex`
/// so 10k+ px screenshots decode safely without OOM or blank CoreAnimation layers.
enum TodayImageDecoder {
  static let defaultInlineMaxPixelCap = 4096
  static let defaultViewerMaxPixelCap = 4096
  static let minPixelSize = 256

  /// Computes a safe target `kCGImageSourceThumbnailMaxPixelSize` for decoding a local image file.
  static func targetMaxPixelSize(
    intrinsicWidth: Int,
    intrinsicHeight: Int,
    displayWidth: CGFloat,
    displayHeight: CGFloat,
    scale: CGFloat,
    maxCap: Int = defaultInlineMaxPixelCap
  ) -> Int {
    let intrinsicLong = max(1, max(intrinsicWidth, intrinsicHeight))
    let safeScale = max(1.0, scale)
    let targetLong = Int(ceil(max(displayWidth, displayHeight) * safeScale))
    let bounded = min(intrinsicLong, max(minPixelSize, targetLong))
    return min(max(minPixelSize, maxCap), bounded)
  }

  /// Decodes and downsamples a local image file off the main thread using ImageIO.
  static func downsample(url: URL, maxPixelSize: Int) -> UIImage? {
    guard url.isFileURL,
          let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
      return nil
    }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: max(minPixelSize, maxPixelSize),
    ]
    guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
      return nil
    }
    return UIImage(cgImage: cgImage)
  }

  /// Builds a `UIImage` from raw non-premultiplied RGBA bytes (e.g. `today_thumbhash_rgba`).
  static func makeRGBAImage(width: Int, height: Int, rgba: Data) -> UIImage? {
    guard width > 0, height > 0 else { return nil }
    let expectedBytes = width * height * 4
    guard rgba.count == expectedBytes else { return nil }
    let bytesPerRow = width * 4
    let bitmapInfo = CGBitmapInfo(
      rawValue: CGImageAlphaInfo.last.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    )
    guard let provider = CGDataProvider(data: rgba as CFData),
          let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
          let cgImage = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
          ) else {
      return nil
    }
    return UIImage(cgImage: cgImage)
  }
}

/// Isolated placeholder state for `TodayImagePlaceholderView`.
/// Kept separate so adding `thumbhash` decoding inside `.loading` later requires no layout or loader refactor.
enum TodayImagePlaceholderState: Equatable, Sendable {
  case loading(TodayImageRef)
  case unavailableLocal(machineId: String?)
  case unavailableEncrypted
  case notFound
  case failed(retryable: Bool)

  static func immediateUnavailable(for image: TodayImageRef) -> TodayImagePlaceholderState? {
    if image.transport == .local {
      return .unavailableLocal(machineId: image.machineId)
    }
    return nil
  }

  static func fromError(_ error: Error, image: TodayImageRef) -> TodayImagePlaceholderState {
    let nsError = error as NSError
    let code = (nsError.userInfo[DataRuntime.runtimeCodeKey] as? String)
      ?? (nsError.userInfo[DataRuntime.failureCodeKey] as? String)
      ?? (error as? RuntimeFailure)?.code
      ?? (error as? MobileClientError).map {
        switch $0 { case .failed(let code, _): return code }
      }
      ?? ""
    switch code.lowercased() {
    case "forbidden", "unauthorized", "locked", "revoked", "e2ee_locked", "e2ee_revoked":
      if image.encrypted {
        return .unavailableEncrypted
      }
      return .failed(retryable: true)
    case "unavailable":
      if image.transport == .local || image.machineId != nil {
        return .unavailableLocal(machineId: image.machineId)
      }
      return .failed(retryable: true)
    case "not_found", "notfound":
      return .notFound
    default:
      return .failed(retryable: true)
    }
  }
}

/// In-memory cache of resolved local paths and downsampled Today images so scrolling stays instant.
@MainActor
final class TodayImageCache {
  static let shared = TodayImageCache()

  private let decodedCache: NSCache<NSString, UIImage> = {
    let cache = NSCache<NSString, UIImage>()
    cache.countLimit = 48
    cache.totalCostLimit = 64 * 1024 * 1024
    return cache
  }()

  private let thumbhashCache: NSCache<NSString, UIImage> = {
    let cache = NSCache<NSString, UIImage>()
    cache.countLimit = 128
    return cache
  }()

  private var resolvedPaths: [String: URL] = [:]

  func thumbhashImage(for hash: String?) -> UIImage? {
    guard let trimmed = hash?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
      return nil
    }
    let key = trimmed as NSString
    if let cached = thumbhashCache.object(forKey: key) {
      return cached
    }
    guard let decoded = TodayRichBridge.thumbhashImage(for: trimmed) else {
      return nil
    }
    thumbhashCache.setObject(decoded, forKey: key)
    return decoded
  }

  func cachedFileURL(assetId: String) -> URL? {
    guard let url = resolvedPaths[assetId],
          FileManager.default.fileExists(atPath: url.path) else {
      resolvedPaths.removeValue(forKey: assetId)
      return nil
    }
    return url
  }

  func storeFileURL(_ url: URL, for assetId: String) {
    resolvedPaths[assetId] = url
  }

  func cachedImage(assetId: String, maxPixelSize: Int) -> UIImage? {
    decodedCache.object(forKey: "\(assetId):\(maxPixelSize)" as NSString)
  }

  func storeImage(_ image: UIImage, assetId: String, maxPixelSize: Int) {
    let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
    decodedCache.setObject(image, forKey: "\(assetId):\(maxPixelSize)" as NSString, cost: max(1, cost))
  }

  func clearAll() {
    decodedCache.removeAllObjects()
    thumbhashCache.removeAllObjects()
    resolvedPaths.removeAll()
  }
}

/// Isolated placeholder view for loading (with ThumbHash preview when available),
/// encrypted, local-machine, and failed Today images.
@MainActor
final class TodayImagePlaceholderView: UIView {
  private let thumbhashImageView = UIImageView()
  private let iconView = UIImageView()
  private let spinner = UIActivityIndicatorView(style: .medium)
  private let label = UILabel()
  private let retryButton = UIButton(type: .system)
  private let stack = UIStackView()

  var displayedThumbHashImage: UIImage? {
    thumbhashImageView.isHidden ? nil : thumbhashImageView.image
  }

  var onRetry: (() -> Void)?

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = TodayPalette.cardFill
    clipsToBounds = true

    thumbhashImageView.contentMode = .scaleAspectFill
    thumbhashImageView.clipsToBounds = true
    thumbhashImageView.isUserInteractionEnabled = false
    thumbhashImageView.isHidden = true
    thumbhashImageView.translatesAutoresizingMaskIntoConstraints = false
    addSubview(thumbhashImageView)

    iconView.contentMode = .scaleAspectFit
    iconView.tintColor = TodayPalette.secondaryLabel
    iconView.translatesAutoresizingMaskIntoConstraints = false

    spinner.color = TodayPalette.secondaryLabel
    spinner.hidesWhenStopped = true

    label.font = .dynamic(of: 13, weight: .medium)
    label.textColor = TodayPalette.secondaryLabel
    label.textAlignment = .center
    label.numberOfLines = 2

    var retryConfig = UIButton.Configuration.tinted()
    retryConfig.title = String(localized: "today.image.retry", bundle: .lody)
    retryConfig.cornerStyle = .capsule
    retryConfig.baseForegroundColor = TodayPalette.accent
    retryConfig.baseBackgroundColor = TodayPalette.accent
    retryConfig.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 14, bottom: 6, trailing: 14)
    retryButton.configuration = retryConfig
    retryButton.isHidden = true
    retryButton.addAction(UIAction { [weak self] _ in self?.onRetry?() }, for: .touchUpInside)

    stack.axis = .vertical
    stack.alignment = .center
    stack.spacing = 6
    stack.translatesAutoresizingMaskIntoConstraints = false
    stack.addArrangedSubview(spinner)
    stack.addArrangedSubview(iconView)
    stack.addArrangedSubview(label)
    stack.addArrangedSubview(retryButton)
    addSubview(stack)

    NSLayoutConstraint.activate([
      thumbhashImageView.topAnchor.constraint(equalTo: topAnchor),
      thumbhashImageView.bottomAnchor.constraint(equalTo: bottomAnchor),
      thumbhashImageView.leadingAnchor.constraint(equalTo: leadingAnchor),
      thumbhashImageView.trailingAnchor.constraint(equalTo: trailingAnchor),

      iconView.widthAnchor.constraint(equalToConstant: 24),
      iconView.heightAnchor.constraint(equalToConstant: 24),
      retryButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
      stack.centerXAnchor.constraint(equalTo: centerXAnchor),
      stack.centerYAnchor.constraint(equalTo: centerYAnchor),
      stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 16),
      stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -16),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func reset() {
    thumbhashImageView.image = nil
    thumbhashImageView.isHidden = true
    spinner.stopAnimating()
    iconView.isHidden = true
    label.isHidden = true
    retryButton.isHidden = true
  }

  func apply(_ state: TodayImagePlaceholderState) {
    switch state {
    case .loading(let image):
      if let preview = TodayImageCache.shared.thumbhashImage(for: image.thumbhash) {
        thumbhashImageView.image = preview
        thumbhashImageView.isHidden = false
      } else {
        thumbhashImageView.image = nil
        thumbhashImageView.isHidden = true
      }
      iconView.isHidden = true
      label.isHidden = true
      retryButton.isHidden = true
      spinner.startAnimating()
      accessibilityLabel = String(localized: "today.image.loading", bundle: .lody)
    case .unavailableLocal(let machineId):
      thumbhashImageView.image = nil
      thumbhashImageView.isHidden = true
      spinner.stopAnimating()
      iconView.isHidden = false
      iconView.image = UIImage(systemName: "desktopcomputer")
      label.isHidden = false
      if let machineId, !machineId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        label.text = String.localizedStringWithFormat(
          String(localized: "today.image.storedOnMachine", bundle: .lody),
          machineId
        )
      } else {
        label.text = String(localized: "today.image.unavailable", bundle: .lody)
      }
      retryButton.isHidden = true
      accessibilityLabel = label.text
    case .unavailableEncrypted:
      thumbhashImageView.image = nil
      thumbhashImageView.isHidden = true
      spinner.stopAnimating()
      iconView.isHidden = false
      iconView.image = UIImage(systemName: "lock.fill")
      label.isHidden = false
      label.text = String(localized: "today.image.encrypted", bundle: .lody)
      retryButton.isHidden = true
      accessibilityLabel = label.text
    case .notFound:
      thumbhashImageView.image = nil
      thumbhashImageView.isHidden = true
      spinner.stopAnimating()
      iconView.isHidden = false
      iconView.image = UIImage(systemName: "photo")
      label.isHidden = false
      label.text = String(localized: "today.image.unavailable", bundle: .lody)
      retryButton.isHidden = true
      accessibilityLabel = label.text
    case .failed(let retryable):
      thumbhashImageView.image = nil
      thumbhashImageView.isHidden = true
      spinner.stopAnimating()
      iconView.isHidden = false
      iconView.image = UIImage(systemName: "exclamationmark.triangle")
      label.isHidden = false
      label.text = String(localized: "today.image.loadFailed", bundle: .lody)
      retryButton.isHidden = !retryable
      accessibilityLabel = label.text
    }
  }
}

/// Renders one Today image below a node's text (§4):
/// - Reserves the exact `today_image_display_box_for` frame before download so rows never jump.
/// - Crops images taller than 480 pt from the top with a bottom fade and "Expand" control.
/// - Lazily resolves via `today_resolve_image` and downsamples via `CGImageSourceCreateThumbnailAtIndex`.
/// - Tapping a loaded image opens a full-screen zoom/pan viewer.
@MainActor
final class TodayImageBlockView: UIView {
  private let containerView = UIView()
  private let imageView = UIImageView()
  private let placeholderView = TodayImagePlaceholderView()
  private let fadeOverlay = UIView()
  private let fadeGradient = CAGradientLayer()
  private let expandButton = UIButton(type: .system)

  private var widthConstraint: NSLayoutConstraint!
  private var heightConstraint: NSLayoutConstraint!

  private var currentImageRef: TodayImageRef?
  private var currentBox: TodayImageDisplayBox?
  private var currentFileURL: URL?
  private var currentRequestKey: String = ""
  private var loadTask: Task<Void, Never>?
  private var resolver: (@MainActor () async throws -> String)?

  var onToggleExpanded: (() -> Void)?
  var onTapOpenViewer: ((_ fileURL: URL?, _ inlineImage: UIImage, _ alt: String?, _ sourceView: UIView) -> Void)?

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .clear

    containerView.backgroundColor = TodayPalette.cardFill
    containerView.layer.cornerRadius = 8
    containerView.layer.cornerCurve = .continuous
    containerView.layer.borderWidth = 1.0 / max(1, UIScreen.main.scale)
    containerView.layer.borderColor = TodayPalette.separator.cgColor
    containerView.clipsToBounds = true
    containerView.translatesAutoresizingMaskIntoConstraints = false
    addSubview(containerView)

    imageView.contentMode = .scaleToFill
    imageView.isUserInteractionEnabled = true
    imageView.isAccessibilityElement = true
    imageView.accessibilityTraits = .image
    let tap = UITapGestureRecognizer(target: self, action: #selector(handleImageTap))
    imageView.addGestureRecognizer(tap)
    containerView.addSubview(imageView)

    placeholderView.translatesAutoresizingMaskIntoConstraints = false
    placeholderView.onRetry = { [weak self] in self?.retryLoad() }
    containerView.addSubview(placeholderView)

    fadeOverlay.isUserInteractionEnabled = false
    fadeOverlay.isHidden = true
    fadeOverlay.layer.addSublayer(fadeGradient)
    containerView.addSubview(fadeOverlay)

    var btnConfig = UIButton.Configuration.filled()
    btnConfig.cornerStyle = .capsule
    btnConfig.baseBackgroundColor = TodayPalette.elevatedSurface.withAlphaComponent(0.92)
    btnConfig.baseForegroundColor = TodayPalette.label
    btnConfig.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 14, bottom: 6, trailing: 14)
    btnConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
      var out = incoming
      out.font = .dynamic(of: 13, weight: .semibold)
      return out
    }
    expandButton.configuration = btnConfig
    expandButton.isHidden = true
    expandButton.layer.shadowColor = UIColor.black.cgColor
    expandButton.layer.shadowOpacity = 0.14
    expandButton.layer.shadowRadius = 6
    expandButton.layer.shadowOffset = CGSize(width: 0, height: 2)
    expandButton.accessibilityIdentifier = "today-image-expand-toggle"
    expandButton.translatesAutoresizingMaskIntoConstraints = false
    expandButton.addAction(UIAction { [weak self] _ in
      self?.onToggleExpanded?()
    }, for: .touchUpInside)
    containerView.addSubview(expandButton)

    widthConstraint = containerView.widthAnchor.constraint(equalToConstant: 120)
    heightConstraint = containerView.heightAnchor.constraint(equalToConstant: 120)

    NSLayoutConstraint.activate([
      containerView.topAnchor.constraint(equalTo: topAnchor),
      containerView.bottomAnchor.constraint(equalTo: bottomAnchor),
      containerView.leadingAnchor.constraint(equalTo: leadingAnchor),
      containerView.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
      widthConstraint,
      heightConstraint,

      placeholderView.topAnchor.constraint(equalTo: containerView.topAnchor),
      placeholderView.bottomAnchor.constraint(equalTo: containerView.bottomAnchor),
      placeholderView.leadingAnchor.constraint(equalTo: containerView.leadingAnchor),
      placeholderView.trailingAnchor.constraint(equalTo: containerView.trailingAnchor),

      expandButton.centerXAnchor.constraint(equalTo: containerView.centerXAnchor),
      expandButton.bottomAnchor.constraint(equalTo: containerView.bottomAnchor, constant: -8),
      expandButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
    ])

    lodyObserveTraitChanges([.userInterfaceStyle]) { (view: TodayImageBlockView, _) in
      view.containerView.layer.borderColor = TodayPalette.separator.cgColor
      view.updateFadeColors()
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func resetForReuse() {
    loadTask?.cancel()
    loadTask = nil
    currentRequestKey = ""
    currentImageRef = nil
    currentBox = nil
    currentFileURL = nil
    resolver = nil
    imageView.image = nil
    imageView.isHidden = true
    placeholderView.reset()
    placeholderView.isHidden = false
    fadeOverlay.isHidden = true
    expandButton.isHidden = true
  }

  func configure(
    image: TodayImageRef,
    nodeId: String,
    availableWidth: CGFloat,
    isExpanded: Bool,
    resolvePath: @escaping @MainActor () async throws -> String
  ) {
    let box = TodayRichBridge.imageDisplayBox(
      for: image,
      availableWidth: Double(max(1, availableWidth)),
      expanded: isExpanded
    )
    currentImageRef = image
    currentBox = box
    resolver = resolvePath

    widthConstraint.constant = CGFloat(box.width)
    heightConstraint.constant = CGFloat(box.height)
    imageView.accessibilityLabel = image.alt ?? String(localized: "today.image.accessibilityLabel", bundle: .lody)
    accessibilityIdentifier = "today-image-block-\(nodeId)"

    updateCropControls(box: box, isExpanded: isExpanded)
    setNeedsLayout()

    if let immediate = TodayImagePlaceholderState.immediateUnavailable(for: image) {
      loadTask?.cancel()
      loadTask = nil
      currentRequestKey = ""
      currentFileURL = nil
      imageView.image = nil
      imageView.isHidden = true
      placeholderView.isHidden = false
      placeholderView.apply(immediate)
      fadeOverlay.isHidden = true
      expandButton.isHidden = true
      return
    }

    let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : UIScreen.main.scale
    let maxPixelSize = TodayImageDecoder.targetMaxPixelSize(
      intrinsicWidth: image.width,
      intrinsicHeight: image.height,
      displayWidth: CGFloat(box.width),
      displayHeight: CGFloat(box.fullHeight),
      scale: scale
    )
    let requestKey = "\(nodeId):\(image.assetId):\(maxPixelSize)"

    if let cached = TodayImageCache.shared.cachedImage(assetId: image.assetId, maxPixelSize: maxPixelSize) {
      loadTask?.cancel()
      loadTask = nil
      currentRequestKey = requestKey
      currentFileURL = TodayImageCache.shared.cachedFileURL(assetId: image.assetId)
      showLoadedImage(cached, box: box, isExpanded: isExpanded)
      return
    }

    if currentRequestKey == requestKey, loadTask != nil {
      return
    }

    startLoad(image: image, box: box, isExpanded: isExpanded, maxPixelSize: maxPixelSize, requestKey: requestKey)
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard let box = currentBox else { return }
    // Anchor image strictly at top (y = 0) with full scaled height so collapsed >480pt images crop cleanly from the top.
    imageView.frame = CGRect(x: 0, y: 0, width: CGFloat(box.width), height: CGFloat(box.fullHeight))
    let fadeHeight: CGFloat = min(96, containerView.bounds.height * 0.45)
    fadeOverlay.frame = CGRect(
      x: 0,
      y: max(0, containerView.bounds.height - fadeHeight),
      width: containerView.bounds.width,
      height: fadeHeight
    )
    fadeGradient.frame = fadeOverlay.bounds
    updateFadeColors()
  }

  private func updateFadeColors() {
    let base = TodayPalette.background.resolvedColor(with: traitCollection)
    fadeGradient.colors = [
      base.withAlphaComponent(0).cgColor,
      base.withAlphaComponent(0.75).cgColor,
      base.withAlphaComponent(0.95).cgColor,
    ]
    fadeGradient.locations = [0, 0.65, 1]
  }

  private func updateCropControls(box: TodayImageDisplayBox, isExpanded: Bool) {
    let canCollapse = isExpanded && box.fullHeight > TodayRichBridge.collapsedImageMaxHeight
    let showButton = (box.cropped || canCollapse) && imageView.image != nil
    fadeOverlay.isHidden = !(box.cropped && imageView.image != nil)
    expandButton.isHidden = !showButton
    if showButton {
      var cfg = expandButton.configuration ?? .filled()
      cfg.title = box.cropped
        ? String(localized: "today.action.expand", bundle: .lody)
        : String(localized: "today.action.collapse", bundle: .lody)
      cfg.baseBackgroundColor = TodayPalette.elevatedSurface.withAlphaComponent(0.92)
      cfg.baseForegroundColor = TodayPalette.label
      expandButton.configuration = cfg
    }
  }

  private func showLoadedImage(_ decoded: UIImage, box: TodayImageDisplayBox, isExpanded: Bool) {
    imageView.image = decoded
    imageView.isHidden = false
    placeholderView.isHidden = true
    updateCropControls(box: box, isExpanded: isExpanded)
    setNeedsLayout()
  }

  private func retryLoad() {
    guard let image = currentImageRef, let box = currentBox else { return }
    let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : UIScreen.main.scale
    let maxPixelSize = TodayImageDecoder.targetMaxPixelSize(
      intrinsicWidth: image.width,
      intrinsicHeight: image.height,
      displayWidth: CGFloat(box.width),
      displayHeight: CGFloat(box.fullHeight),
      scale: scale
    )
    let isExpanded = !box.cropped && box.fullHeight > TodayRichBridge.collapsedImageMaxHeight
    startLoad(
      image: image,
      box: box,
      isExpanded: isExpanded,
      maxPixelSize: maxPixelSize,
      requestKey: "retry:\(image.assetId):\(maxPixelSize)"
    )
  }

  private func startLoad(
    image: TodayImageRef,
    box: TodayImageDisplayBox,
    isExpanded: Bool,
    maxPixelSize: Int,
    requestKey: String
  ) {
    loadTask?.cancel()
    currentRequestKey = requestKey
    currentFileURL = nil
    imageView.image = nil
    imageView.isHidden = true
    placeholderView.reset()
    placeholderView.isHidden = false
    placeholderView.apply(.loading(image))
    fadeOverlay.isHidden = true
    expandButton.isHidden = true

    let resolvePath = resolver
    loadTask = Task { @MainActor [weak self] in
      guard let self, let resolvePath else { return }
      do {
        let fileURL: URL
        if let cachedURL = TodayImageCache.shared.cachedFileURL(assetId: image.assetId) {
          fileURL = cachedURL
        } else {
          let path = try await resolvePath()
          fileURL = URL(fileURLWithPath: path)
          TodayImageCache.shared.storeFileURL(fileURL, for: image.assetId)
        }
        guard !Task.isCancelled, self.currentRequestKey == requestKey else { return }

        let decoded = await Task.detached(priority: .userInitiated) {
          TodayImageDecoder.downsample(url: fileURL, maxPixelSize: maxPixelSize)
        }.value

        guard !Task.isCancelled, self.currentRequestKey == requestKey else { return }
        guard let decoded else {
          self.placeholderView.isHidden = false
          self.placeholderView.apply(.failed(retryable: true))
          return
        }
        TodayImageCache.shared.storeImage(decoded, assetId: image.assetId, maxPixelSize: maxPixelSize)
        self.currentFileURL = fileURL
        self.showLoadedImage(decoded, box: box, isExpanded: isExpanded)
      } catch {
        guard !Task.isCancelled, self.currentRequestKey == requestKey else { return }
        self.placeholderView.isHidden = false
        self.placeholderView.apply(TodayImagePlaceholderState.fromError(error, image: image))
      }
    }
  }

  @objc private func handleImageTap() {
    guard let image = imageView.image else { return }
    onTapOpenViewer?(currentFileURL, image, currentImageRef?.alt, imageView)
  }
}
