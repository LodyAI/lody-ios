import UIKit

/// A separate row keeps image geometry out of text measurement and message bubbles.
final class ChatImageCell: UICollectionViewCell, UIContextMenuInteractionDelegate {
  private var photo = UIImageView()
  var compact = false
  /// Parent cells with their own combined menu (e.g. `ChatMessageAttachmentsCell`) disable this.
  var allowsContextMenu = true
  var onInteraction: (() -> Void)?
  /// Stack cards crop to their uniform card instead of letterboxing inside it.
  var fills = false {
    didSet { photo.contentMode = fills ? .scaleAspectFill : .scaleAspectFit }
  }
  private let spinner = UIActivityIndicatorView(style: .medium)
  private let failure = UILabel()
  private let remoteLoader = ChatRemoteImageLoader()
  private var encryptedTask: Task<Void, Never>?
  private var image: ChatImage?
  private var itemID = ""
  private var workspace = ""
  private var session = ""
  private var localURL: URL?
  private var handoffEntryID: String?

  override init(frame: CGRect) {
    super.init(frame: frame)
    photo.contentMode = .scaleAspectFit
    photo.backgroundColor = .lodyInset
    photo.layer.cornerRadius = 16
    photo.layer.cornerCurve = .continuous
    photo.clipsToBounds = true
    photo.layer.borderWidth = 0.5
    lodyObserveTraitChanges([.userInterfaceStyle, .accessibilityContrast]) { (cell: ChatImageCell, _) in cell.setNeedsLayout() }
    failure.text = String(localized: "native.chat.image.failed", bundle: .lody)
    failure.font = .preferredFont(forTextStyle: .caption1)
    failure.textColor = .secondaryLabel
    failure.textAlignment = .center
    failure.isHidden = true
    contentView.addSubview(photo)
    photo.addSubview(spinner)
    photo.addSubview(failure)
    contentView.addInteraction(UIContextMenuInteraction(delegate: self))
    isAccessibilityElement = true
    accessibilityTraits = [.image, .button]
    accessibilityHint = String(localized: "native.chat.image.openPreview", bundle: .lody)
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  static func size(_ image: ChatImage, width: CGFloat) -> CGSize {
    let ratio = max(0.1, min(10, (image.width ?? 4) / (image.height ?? 3)))
    let maximum = min(240, width * 0.84)
    return ratio >= 1 ? CGSize(width: maximum, height: maximum / ratio) : CGSize(width: maximum * ratio, height: maximum)
  }

  func configure(_ row: ChatRow, workspace: String, session: String) {
    guard let image = row.image else { return }
    let hadLocalImage = localURL != nil && handoffEntryID == row.entryID
    self.image = image
    self.itemID = row.id
    self.workspace = workspace
    self.session = session
    if row.localImageURI != nil { handoffEntryID = row.entryID }
    else if !hadLocalImage { handoffEntryID = nil }
    accessibilityIdentifier = row.id
    accessibilityLabel = String.localizedStringWithFormat(String(localized: "native.chat.image.label", bundle: .lody), String(describing: image.fileName))
    setNeedsLayout()
    if let uri = row.localImageURI, let url = URL(string: uri), url.isFileURL {
      remoteLoader.cancel()
      if localURL == url, photo.image != nil { return }
      localURL = url
      photo.image = ChatAttachment.thumbnail(url)
      spinner.stopAnimating()
      failure.isHidden = photo.image != nil
      return
    }
    if LodyUIVerify.enabled, Self.isVerifyImage(image.id) {
      remoteLoader.cancel()
      encryptedTask?.cancel()
      encryptedTask = nil
      localURL = nil
      photo.image = Self.verifyBitmap()
      spinner.stopAnimating()
      failure.isHidden = true
      return
    }
    guard !workspace.isEmpty, !session.isEmpty, !image.id.isEmpty else {
      remoteLoader.cancel()
      encryptedTask?.cancel()
      encryptedTask = nil
      localURL = nil
      photo.image = nil
      spinner.stopAnimating()
      failure.isHidden = false
      return
    }
    localURL = nil
    encryptedTask?.cancel()
    encryptedTask = nil
    let storage = image.storageSessionId ?? session
    switch WorkspaceModePins.shared.mode(workspace) {
    case .plaintext:
      let urls = [
        SessionAttachments.imageThumbnailURL(workspace: workspace, session: storage, imageId: image.id, width: 768),
        SessionAttachments.imageDownloadURL(workspace: workspace, session: storage, imageId: image.id),
      ]
      remoteLoader.load(urls: urls) { [weak self] state in
        guard let self else { return }
        switch state {
        case .loading:
          if !hadLocalImage { self.photo.image = nil }
          self.failure.isHidden = true
          self.spinner.startAnimating()
        case .loaded(let decoded):
          self.spinner.stopAnimating()
          self.photo.image = decoded
          self.failure.isHidden = true
        case .failed:
          self.spinner.stopAnimating()
          self.failure.isHidden = self.photo.image != nil
        }
      }
    case .e2ee:
      remoteLoader.cancel()
      if !hadLocalImage { photo.image = nil }
      failure.isHidden = true
      spinner.startAnimating()
      encryptedTask = Task { @MainActor [weak self, workspace, storage, image] in
        do {
          let decoded = try await SessionAttachments.downloadEncryptedImage(
            workspace: workspace,
            session: storage,
            image: image
          )
          guard !Task.isCancelled, let self else { return }
          self.spinner.stopAnimating()
          self.photo.image = decoded
          self.failure.isHidden = true
        } catch {
          guard !Task.isCancelled, let self else { return }
          self.spinner.stopAnimating()
          self.failure.isHidden = self.photo.image != nil
        }
      }
    case .unknown:
      remoteLoader.cancel()
      photo.image = nil
      spinner.stopAnimating()
      failure.isHidden = false
    }
  }

  override func prepareForReuse() {
    super.prepareForReuse()
    remoteLoader.cancel()
    encryptedTask?.cancel()
    encryptedTask = nil
    image = nil
    itemID = ""
    workspace = ""
    session = ""
    localURL = nil
    handoffEntryID = nil
    onInteraction = nil
    photo.image = nil
    spinner.stopAnimating()
    failure.isHidden = true
  }

  var zoomSource: UIView { photo }
  var displayedImage: UIImage? { photo.image }

  /// Captures an immutable snapshot of this cell's image identity so async menu actions never
  /// export a recycled cell's later image if the list scrolls while the menu is open.
  func fullImageLoader() -> (@escaping @MainActor @Sendable (UIImage?) -> Void) -> Void {
    let fallback = photo.image
    guard let image else {
      return { completion in completion(fallback) }
    }
    let item = ChatImagePreviewItem(
      id: itemID,
      image: image,
      localURI: localURL?.absoluteString
    )
    let workspace = self.workspace
    let session = self.session
    return { completion in
      ChatImageActions.loadFullImage(
        item: item,
        workspace: workspace,
        session: session,
        fallback: fallback,
        completion: completion
      )
    }
  }

  /// Reads the original full-resolution image for inline Copy / Save / Share actions.
  func fullImage(_ completion: @escaping @MainActor @Sendable (UIImage?) -> Void) {
    fullImageLoader()(completion)
  }

  func contextMenuInteraction(
    _ interaction: UIContextMenuInteraction,
    configurationForMenuAtLocation location: CGPoint
  ) -> UIContextMenuConfiguration? {
    guard allowsContextMenu, photo.image != nil, photo.frame.contains(location) else { return nil }
    onInteraction?()
    let load = fullImageLoader()
    let anchor = photo
    let presenter = ChatImageActions.presenter(for: self)
    return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak anchor, weak presenter] _ in
      UIMenu(children: ChatImageActions.menuActions(
        anchor: anchor,
        presenter: { presenter },
        load: load
      ))
    }
  }

  func contextMenuInteraction(
    _ interaction: UIContextMenuInteraction,
    previewForHighlightingMenuWithConfiguration configuration: UIContextMenuConfiguration
  ) -> UITargetedPreview? {
    guard photo.window != nil else { return nil }
    return ChatImageActions.targetedPreview(for: photo)
  }

  static func isVerifyImage(_ id: String) -> Bool {
    id.hasPrefix("ui-verify-image")
  }

  static func verifyBitmap() -> UIImage {
    UIGraphicsImageRenderer(size: CGSize(width: 600, height: 400)).image { context in
      UIColor.systemBlue.setFill(); context.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
      UIColor.white.setFill(); context.fill(CGRect(x: 100, y: 100, width: 400, height: 200))
    }
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard let image else { return }
    photo.layer.borderColor = UIColor.separator.resolvedColor(with: traitCollection).cgColor
    let size = compact ? contentView.bounds.size : Self.size(image, width: contentView.bounds.width)
    photo.frame = CGRect(x: 0, y: compact ? 0 : 6, width: size.width, height: size.height)
    spinner.center = CGPoint(x: size.width / 2, y: size.height / 2)
    failure.frame = photo.bounds.insetBy(dx: 4, dy: 4)
  }
}
