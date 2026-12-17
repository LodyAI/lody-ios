import Litext
import MarkdownParser
import UIKit

@MainActor
final class MarkdownInlineMediaCache {
  static let shared = MarkdownInlineMediaCache()

  final class Entry: NSObject {
    let image: UIImage
    let data: Data
    let pixelSize: CGSize
    let sessionId: String

    init(image: UIImage, data: Data, pixelSize: CGSize, sessionId: String) {
      self.image = image
      self.data = data
      self.pixelSize = pixelSize
      self.sessionId = sessionId
    }
  }

  private let cache: NSCache<NSString, Entry> = {
    let cache = NSCache<NSString, Entry>()
    cache.countLimit = 48
    cache.totalCostLimit = 32 * 1024 * 1024
    return cache
  }()
  private var keysBySession: [String: Set<String>] = [:]

  private static func key(sessionId: String, path: String) -> String {
    "\(sessionId)\u{0}\(path)"
  }

  func entry(sessionId: String, path: String) -> Entry? {
    guard !sessionId.isEmpty, !path.isEmpty else { return nil }
    return cache.object(forKey: Self.key(sessionId: sessionId, path: path) as NSString)
  }

  func store(sessionId: String, path: String, image: UIImage, data: Data) {
    guard !sessionId.isEmpty, !path.isEmpty else { return }
    let key = Self.key(sessionId: sessionId, path: path)
    let pixelSize = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
    let cost = max(data.count, Int(pixelSize.width * pixelSize.height * 4))
    let entry = Entry(image: image, data: data, pixelSize: pixelSize, sessionId: sessionId)
    cache.setObject(entry, forKey: key as NSString, cost: cost)
    keysBySession[sessionId, default: []].insert(key)
  }

  func clear(session: String) {
    guard let keys = keysBySession.removeValue(forKey: session) else { return }
    for key in keys {
      cache.removeObject(forKey: key as NSString)
    }
  }

  func clearAll() {
    keysBySession.removeAll()
    cache.removeAllObjects()
  }
}

@MainActor
enum MarkdownInlineMedia {
  nonisolated static let imageMarker = "\u{F0000}lody-media-image:"
  nonisolated static let videoMarker = "\u{F0000}lody-media-video:"
  private nonisolated static let separator = "\u{1F}"

  struct Payload: Equatable {
    let kind: Kind
    let path: String
    let alt: String

    enum Kind: Equatable {
      case image
      case video
    }

    var displayTitle: String {
      let trimmed = alt.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty { return trimmed }
      return FilePreview.safeFileName(for: path)
    }
  }

  nonisolated static func imagePayload(path: String, alt: String) -> String {
    imageMarker + path + separator + alt
  }

  nonisolated static func videoPayload(path: String, alt: String) -> String {
    videoMarker + path + separator + alt
  }

  static func decode(_ text: String) -> Payload? {
    let kind: Payload.Kind
    let body: Substring
    if text.hasPrefix(imageMarker) {
      kind = .image
      body = text.dropFirst(imageMarker.count)
    } else if text.hasPrefix(videoMarker) {
      kind = .video
      body = text.dropFirst(videoMarker.count)
    } else {
      return nil
    }
    let parts = body.split(separator: Character(separator), maxSplits: 1, omittingEmptySubsequences: false)
    let path = String(parts.first ?? "")
    guard !path.isEmpty else { return nil }
    let alt = parts.count > 1 ? String(parts[1]) : ""
    return Payload(kind: kind, path: path, alt: alt)
  }

  static func attachment(
    _ text: String,
    sessionId: String,
    label: TextLabelView,
    onOpenFile: @escaping (String) -> Void,
    onSizeChanged: @escaping () -> Void
  ) -> TextLabel.Attachment? {
    guard let payload = decode(text) else { return nil }
    switch payload.kind {
    case .image:
      return InlineImageAttachment(
        payload: payload,
        sessionId: sessionId,
        label: label,
        onOpenFile: onOpenFile,
        onSizeChanged: onSizeChanged
      )
    case .video:
      return InlineVideoAttachment(
        payload: payload,
        label: label,
        onOpenFile: onOpenFile
      )
    }
  }

  static func isMediaView(_ view: UIView) -> Bool {
    view is InlineMediaImageView || view is InlineMediaVideoView
  }

  static func resize(_ label: TextLabelView, width: CGFloat) {
    guard width > 0, label.preferredMaxLayoutWidth != width else { return }
    var hasMedia = false
    let text = label.attributedText
    text.enumerateAttribute(.litextAttachment, in: NSRange(location: 0, length: text.length)) { value, _, _ in
      if let attachment = value as? TextLabel.Attachment,
         attachment.view is InlineMediaImageView || attachment.view is InlineMediaVideoView {
        hasMedia = true
      }
    }
    guard hasMedia else { return }
    label.preferredMaxLayoutWidth = width
    label.reloadTextLayout()
  }

  static func actions(
    in blocks: [MarkdownBlockNode],
    onOpenFile: @escaping (String) -> Void
  ) -> [UIAccessibilityCustomAction] {
    var result: [UIAccessibilityCustomAction] = []
    _ = blocks.rewrite { (node: MarkdownInlineNode) -> [MarkdownInlineNode] in
      if case let .text(text) = node, let payload = decode(text) {
        result.append(UIAccessibilityCustomAction(name: payload.displayTitle) { _ in
          onOpenFile(payload.path)
          return true
        })
      }
      return [node]
    }
    return result
  }

  fileprivate static func availableWidth(for attachment: TextLabel.Attachment, in label: TextLabelView?, fallback: CGFloat) -> CGFloat {
    var indent: CGFloat = 0
    if let text = label?.attributedText {
      text.enumerateAttribute(.litextAttachment, in: NSRange(location: 0, length: text.length)) { value, range, _ in
        guard let candidate = value as? TextLabel.Attachment, candidate === attachment,
              let style = text.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle else { return }
        indent = max(style.headIndent, style.firstLineHeadIndent) + max(0, -style.tailIndent)
      }
    }
    let preferred = label?.preferredMaxLayoutWidth ?? 0
    let base = preferred > 0 ? preferred : fallback
    return max(1, base - indent)
  }
}

@MainActor
private final class InlineImageAttachment: TextLabel.Attachment {
  private weak var label: TextLabelView?
  private let payload: MarkdownInlineMedia.Payload
  private var naturalSize: CGSize?
  private let cardView: InlineMediaImageView

  init(
    payload: MarkdownInlineMedia.Payload,
    sessionId: String,
    label: TextLabelView,
    onOpenFile: @escaping (String) -> Void,
    onSizeChanged: @escaping () -> Void
  ) {
    self.payload = payload
    self.label = label
    let cached = MarkdownInlineMediaCache.shared.entry(sessionId: sessionId, path: payload.path)
    if let cached {
      self.naturalSize = cached.image.size
    }
    self.cardView = InlineMediaImageView(
      payload: payload,
      sessionId: sessionId,
      cached: cached,
      onOpenFile: onOpenFile
    )
    super.init()
    descent = 0
    view = cardView
    cardView.onImageSizeResolved = { [weak self] resolvedSize in
      guard let self else { return }
      let previous = self.size
      self.naturalSize = resolvedSize
      let next = self.size
      if abs(previous.width - next.width) > 1 || abs(previous.height - next.height) > 1 {
        self.label?.reloadTextLayout()
        onSizeChanged()
      }
    }
  }

  override var size: CGSize {
    get {
      let available = MarkdownInlineMedia.availableWidth(for: self, in: label, fallback: 300)
      let maxWidth = min(available, 360)
      guard let naturalSize, naturalSize.width > 0, naturalSize.height > 0 else {
        return CGSize(width: min(maxWidth, 300), height: 180)
      }
      let ratio = naturalSize.height / naturalSize.width
      var width = min(maxWidth, max(160, naturalSize.width))
      var height = ceil(width * ratio)
      let maxHeight: CGFloat = 320
      let minHeight: CGFloat = 100
      if height > maxHeight {
        height = maxHeight
        width = min(maxWidth, max(120, ceil(height / ratio)))
      } else if height < minHeight {
        height = minHeight
      }
      return CGSize(width: ceil(width), height: ceil(height))
    }
    set {}
  }

  override func attributedStringRepresentation() -> NSAttributedString {
    NSAttributedString(string: payload.displayTitle)
  }
}

@MainActor
private final class InlineMediaImageView: UIView {
  private enum LoadResult {
    case ready(image: UIImage, data: Data)
    case failed(code: String, message: String, retryable: Bool)
  }

  private let payload: MarkdownInlineMedia.Payload
  private let sessionId: String
  private let onOpenFile: (String) -> Void
  private let loader = AutoRefreshLoader(policy: .media)
  private let imageView = UIImageView()
  private let spinner = UIActivityIndicatorView(style: .medium)
  private let statusStack = UIStackView()
  private let statusIcon = UIImageView()
  private let titleLabel = UILabel()
  private let detailLabel = UILabel()
  private var loadedImage: UIImage?
  private var loadedData: Data?
  private let previewDirectory = ContentPreview.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
  var onImageSizeResolved: ((CGSize) -> Void)?

  init(
    payload: MarkdownInlineMedia.Payload,
    sessionId: String,
    cached: MarkdownInlineMediaCache.Entry?,
    onOpenFile: @escaping (String) -> Void
  ) {
    self.payload = payload
    self.sessionId = sessionId
    self.onOpenFile = onOpenFile
    super.init(frame: .zero)
    setupViews()
    if let cached {
      applyLoaded(image: cached.image, data: cached.data, animated: false)
    } else if !sessionId.isEmpty {
      startLoading()
    } else {
      showPlaceholder(icon: "photo", detail: FilePreview.safeFileName(for: payload.path), isError: false)
    }
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  deinit {
    try? FileManager.default.removeItem(at: previewDirectory)
  }

  private func setupViews() {
    backgroundColor = .secondarySystemBackground
    layer.cornerRadius = 12
    layer.cornerCurve = .continuous
    layer.borderWidth = 1 / max(1, traitCollection.displayScale)
    layer.borderColor = UIColor.separator.resolvedColor(with: traitCollection).cgColor
    clipsToBounds = true
    isAccessibilityElement = true
    accessibilityTraits = [.image, .button]
    accessibilityLabel = payload.displayTitle
    accessibilityIdentifier = "markdown-inline-image"

    imageView.contentMode = .scaleAspectFit
    imageView.clipsToBounds = true
    imageView.isHidden = true
    addSubview(imageView)

    spinner.hidesWhenStopped = true
    spinner.color = .secondaryLabel
    addSubview(spinner)

    statusIcon.contentMode = .scaleAspectFit
    statusIcon.tintColor = .secondaryLabel
    statusIcon.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      statusIcon.widthAnchor.constraint(equalToConstant: 22),
      statusIcon.heightAnchor.constraint(equalToConstant: 22),
    ])

    titleLabel.font = .preferredFont(forTextStyle: .subheadline)
    titleLabel.textColor = .label
    titleLabel.textAlignment = .center
    titleLabel.numberOfLines = 2
    titleLabel.text = payload.displayTitle

    detailLabel.font = .preferredFont(forTextStyle: .caption1)
    detailLabel.textColor = .secondaryLabel
    detailLabel.textAlignment = .center
    detailLabel.numberOfLines = 2

    statusStack.axis = .vertical
    statusStack.alignment = .center
    statusStack.spacing = 6
    statusStack.addArrangedSubview(statusIcon)
    statusStack.addArrangedSubview(titleLabel)
    statusStack.addArrangedSubview(detailLabel)
    statusStack.translatesAutoresizingMaskIntoConstraints = false
    addSubview(statusStack)

    NSLayoutConstraint.activate([
      statusStack.centerYAnchor.constraint(equalTo: centerYAnchor),
      statusStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
      statusStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
    ])

    addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
    lodyObserveTraitChanges([.userInterfaceStyle, .accessibilityContrast]) { (view: InlineMediaImageView, _) in
      view.layer.borderColor = UIColor.separator.resolvedColor(with: view.traitCollection).cgColor
    }
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    imageView.frame = bounds
    spinner.center = CGPoint(x: bounds.midX, y: bounds.midY - 24)
  }

  private func showPlaceholder(icon: String, detail: String?, isError: Bool) {
    imageView.isHidden = true
    spinner.stopAnimating()
    statusStack.isHidden = false
    statusIcon.image = UIImage(systemName: icon)
    statusIcon.tintColor = isError ? .systemRed : .secondaryLabel
    detailLabel.text = detail
    detailLabel.isHidden = (detail ?? "").isEmpty
    detailLabel.textColor = isError ? .secondaryLabel : .tertiaryLabel
  }

  private func applyLoaded(image: UIImage, data: Data, animated: Bool) {
    loadedImage = image
    loadedData = data
    spinner.stopAnimating()
    statusStack.isHidden = true
    imageView.image = image
    imageView.isHidden = false
    if animated && !UIAccessibility.isReduceMotionEnabled {
      imageView.alpha = 0
      UIView.animate(withDuration: 0.18) { self.imageView.alpha = 1 }
    } else {
      imageView.alpha = 1
    }
    onImageSizeResolved?(image.size)
  }

  private func startLoading() {
    let sessionId = sessionId
    let path = payload.path
    loader.load(
      run: { () async throws -> AutoRefreshOutcome<LoadResult> in
        guard let runtime = DataRuntime.current else {
          let message = FileReadErrorMapper.message(forCode: "not_ready")
          return .retryable(.failed(code: "not_ready", message: message, retryable: true))
        }
        do {
          let json = try await FilePreview.read(sessionId: sessionId, path: path, runtime: runtime)
          guard let raw = json.data(using: .utf8),
                let object = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
            let msg = FileReadErrorMapper.message(forCode: "invalid_json")
            return .terminal(.failed(code: "invalid_json", message: msg, retryable: false))
          }
          if object["status"] as? String != "ok" {
            let code = object["code"] as? String ?? "read_failed"
            let classified = FileReadErrorMapper.classify(code: code)
            let msg = FileReadErrorMapper.message(for: classified)
            let failure = LoadResult.failed(code: classified.code, message: msg, retryable: classified.isRetryable)
            return classified.isRetryable ? .retryable(failure) : .terminal(failure)
          }
          guard let handle = object["handle"] as? String,
                let stored = ContentStore.shared.get(handle) else {
            let msg = String(localized: "native.file.error.stale", bundle: .lody)
            return .retryable(.failed(code: "content_expired", message: msg, retryable: true))
          }
          let bytes = stored.data
          let decoded = await Task.detached(priority: .userInitiated) {
            UIImage(data: bytes)
          }.value
          guard let image = decoded else {
            let msg = FileReadErrorMapper.message(forCode: "decode_error")
            return .terminal(.failed(code: "decode_error", message: msg, retryable: false))
          }
          return .complete(.ready(image: image, data: bytes))
        } catch is CancellationError {
          throw CancellationError()
        } catch {
          let classified = FileReadErrorMapper.classify(error: error)
          let msg = FileReadErrorMapper.message(for: classified)
          let failure = LoadResult.failed(code: classified.code, message: msg, retryable: classified.isRetryable)
          return classified.isRetryable ? .retryable(failure) : .terminal(failure)
        }
      },
      onLoading: { [weak self] in
        guard let self, self.loadedImage == nil else { return }
        self.statusStack.isHidden = false
        self.statusIcon.image = nil
        self.detailLabel.text = String(localized: "native.file.reading", bundle: .lody)
        self.detailLabel.isHidden = false
        self.detailLabel.textColor = .tertiaryLabel
        self.spinner.startAnimating()
      },
      onComplete: { [weak self] result, _ in
        guard let self, case .success(let outcome) = result else { return }
        switch outcome {
        case .ready(let image, let data):
          MarkdownInlineMediaCache.shared.store(
            sessionId: self.sessionId, path: self.payload.path, image: image, data: data
          )
          self.applyLoaded(image: image, data: data, animated: true)
        case .failed(_, let message, _):
          self.showPlaceholder(icon: "photo.badge.exclamationmark", detail: message, isError: true)
        }
      }
    )
  }

  override func accessibilityActivate() -> Bool {
    openTapped()
    return true
  }

  @objc private func tapped() {
    openTapped()
  }

  private func openTapped() {
    if let image = loadedImage, let controller = nearestViewController() {
      var tempURL: URL?
      if let data = loadedData {
        let target = previewDirectory.appendingPathComponent(FilePreview.safeFileName(for: payload.path))
        if (try? FileManager.default.createDirectory(at: previewDirectory, withIntermediateDirectories: true)) != nil,
           (try? data.write(to: target, options: .atomic)) != nil {
          tempURL = target
        }
      }
      ChatImagePreview.present(
        from: controller,
        image: image,
        name: FilePreview.safeFileName(for: payload.path),
        url: tempURL,
        sourceView: self
      )
      return
    }
    // If the image exceeded the 5 MiB inline preview limit (or failed), fall back to full file open
    // which supports chunked download + Quick Look.
    onOpenFile(payload.path)
  }

  private func nearestViewController() -> UIViewController? {
    var responder: UIResponder? = self
    while let next = responder {
      if let controller = next as? UIViewController { return controller }
      responder = next.next
    }
    return nil
  }
}

@MainActor
private final class InlineVideoAttachment: TextLabel.Attachment {
  private weak var label: TextLabelView?
  private let payload: MarkdownInlineMedia.Payload

  init(
    payload: MarkdownInlineMedia.Payload,
    label: TextLabelView,
    onOpenFile: @escaping (String) -> Void
  ) {
    self.payload = payload
    self.label = label
    super.init()
    descent = 0
    view = InlineMediaVideoView(payload: payload, onOpenFile: onOpenFile)
  }

  override var size: CGSize {
    get {
      let available = MarkdownInlineMedia.availableWidth(for: self, in: label, fallback: 300)
      let width = min(available, 320)
      return CGSize(width: ceil(width), height: 176)
    }
    set {}
  }

  override func attributedStringRepresentation() -> NSAttributedString {
    NSAttributedString(string: payload.displayTitle)
  }
}

@MainActor
private final class InlineMediaVideoView: UIView {
  private let payload: MarkdownInlineMedia.Payload
  private let onOpenFile: (String) -> Void
  private let playCircle = UIView()
  private let playIcon = UIImageView()
  private let badgeLabel = UILabel()
  private let titleLabel = UILabel()
  private let subtitleLabel = UILabel()

  init(payload: MarkdownInlineMedia.Payload, onOpenFile: @escaping (String) -> Void) {
    self.payload = payload
    self.onOpenFile = onOpenFile
    super.init(frame: .zero)
    setupViews()
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private func setupViews() {
    backgroundColor = .secondarySystemBackground
    layer.cornerRadius = 12
    layer.cornerCurve = .continuous
    layer.borderWidth = 1 / max(1, traitCollection.displayScale)
    layer.borderColor = UIColor.separator.resolvedColor(with: traitCollection).cgColor
    clipsToBounds = true
    isAccessibilityElement = true
    accessibilityTraits = [.button]
    accessibilityLabel = "\(payload.displayTitle), \(String(localized: "native.file.video.tapToPlay", bundle: .lody))"
    accessibilityIdentifier = "markdown-inline-video"

    playCircle.backgroundColor = UIColor.label.withAlphaComponent(0.12)
    playCircle.layer.cornerRadius = 26
    playCircle.translatesAutoresizingMaskIntoConstraints = false
    addSubview(playCircle)

    let config = UIImage.SymbolConfiguration(pointSize: 20, weight: .semibold)
    playIcon.image = UIImage(systemName: "play.fill", withConfiguration: config)
    playIcon.tintColor = .label
    playIcon.contentMode = .scaleAspectFit
    playIcon.translatesAutoresizingMaskIntoConstraints = false
    playCircle.addSubview(playIcon)

    let ext = (payload.path as NSString).pathExtension.uppercased()
    badgeLabel.text = ext.isEmpty ? "VIDEO" : ext
    badgeLabel.font = .monospacedSystemFont(ofSize: 11, weight: .semibold)
    badgeLabel.textColor = .secondaryLabel
    badgeLabel.backgroundColor = UIColor.label.withAlphaComponent(0.08)
    badgeLabel.layer.cornerRadius = 5
    badgeLabel.clipsToBounds = true
    badgeLabel.textAlignment = .center
    badgeLabel.translatesAutoresizingMaskIntoConstraints = false
    addSubview(badgeLabel)

    titleLabel.text = payload.displayTitle
    titleLabel.font = .preferredFont(forTextStyle: .subheadline)
    titleLabel.textColor = .label
    titleLabel.lineBreakMode = .byTruncatingMiddle
    titleLabel.translatesAutoresizingMaskIntoConstraints = false
    addSubview(titleLabel)

    subtitleLabel.text = String(localized: "native.file.video.tapToPlay", bundle: .lody)
    subtitleLabel.font = .preferredFont(forTextStyle: .caption1)
    subtitleLabel.textColor = .secondaryLabel
    subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
    addSubview(subtitleLabel)

    NSLayoutConstraint.activate([
      playCircle.centerXAnchor.constraint(equalTo: centerXAnchor),
      playCircle.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -18),
      playCircle.widthAnchor.constraint(equalToConstant: 52),
      playCircle.heightAnchor.constraint(equalToConstant: 52),

      playIcon.centerXAnchor.constraint(equalTo: playCircle.centerXAnchor, constant: 2),
      playIcon.centerYAnchor.constraint(equalTo: playCircle.centerYAnchor),

      badgeLabel.topAnchor.constraint(equalTo: topAnchor, constant: 10),
      badgeLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
      badgeLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 40),
      badgeLabel.heightAnchor.constraint(equalToConstant: 20),

      titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
      titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
      titleLabel.bottomAnchor.constraint(equalTo: subtitleLabel.topAnchor, constant: -2),

      subtitleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
      subtitleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
      subtitleLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
    ])

    addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
    lodyObserveTraitChanges([.userInterfaceStyle, .accessibilityContrast]) { (view: InlineMediaVideoView, _) in
      view.layer.borderColor = UIColor.separator.resolvedColor(with: view.traitCollection).cgColor
    }
  }

  override func accessibilityActivate() -> Bool {
    onOpenFile(payload.path)
    return true
  }

  @objc private func tapped() {
    onOpenFile(payload.path)
  }
}
