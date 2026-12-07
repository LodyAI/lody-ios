import UIKit

final class ChatImagePreviewPage: UIView, UIScrollViewDelegate {
  let scroll = UIScrollView()
  let photo = UIImageView()
  private let spinner = UIActivityIndicatorView(style: .large)
  private let failureLabel = UILabel()
  private let remoteLoader = ChatRemoteImageLoader()
  private var encryptedTask: Task<Void, Never>?
  private var item: ChatImagePreviewItem?
  private var workspace = ""
  private var session = ""
  private var safeTop: CGFloat = 0
  private var safeBottom: CGFloat = 0
  private var laidOutSize = CGSize.zero

  override init(frame: CGRect) {
    super.init(frame: frame)
    scroll.delegate = self
    scroll.minimumZoomScale = 1
    scroll.maximumZoomScale = ChatImagePreviewGeometry.maxScale
    scroll.contentInsetAdjustmentBehavior = .never
    scroll.showsHorizontalScrollIndicator = false
    scroll.showsVerticalScrollIndicator = false
    addSubview(scroll)
    photo.contentMode = .scaleAspectFit
    photo.clipsToBounds = true
    photo.layer.cornerCurve = .continuous
    photo.isAccessibilityElement = true
    photo.accessibilityTraits = .image
    scroll.addSubview(photo)
    spinner.color = .white
    addSubview(spinner)
    failureLabel.text = String(localized: "native.chat.image.failed", bundle: .lody)
    failureLabel.textColor = UIColor(white: 0.9, alpha: 1)
    failureLabel.font = .preferredFont(forTextStyle: .subheadline)
    failureLabel.textAlignment = .center
    failureLabel.numberOfLines = 0
    failureLabel.isHidden = true
    addSubview(failureLabel)
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  func configure(
    item: ChatImagePreviewItem,
    placeholder: UIImage?,
    workspace: String,
    session: String,
    safeTop: CGFloat,
    safeBottom: CGFloat
  ) {
    let same = self.item == item && self.workspace == workspace && self.session == session
    self.item = item
    self.workspace = workspace
    self.session = session
    self.safeTop = safeTop
    self.safeBottom = safeBottom
    photo.accessibilityLabel = item.image.fileName
    if let placeholder { photo.image = placeholder }
    if same, photo.image != nil { return }
    reload()
  }

  func reload() {
    remoteLoader.cancel()
    encryptedTask?.cancel()
    encryptedTask = nil
    failureLabel.isHidden = true
    guard let item else { return }
    if let uri = item.localURI, let url = URL(string: uri), url.isFileURL {
      photo.image = ChatAttachment.thumbnail(url) ?? photo.image
      spinner.stopAnimating()
      failureLabel.isHidden = photo.image != nil
      layoutImage()
      return
    }
    if LodyUIVerify.enabled, ChatImageCell.isVerifyImage(item.image.id) {
      photo.image = ChatImageCell.verifyBitmap()
      spinner.stopAnimating()
      failureLabel.isHidden = true
      layoutImage()
      return
    }
    let urls: [URL]
    if let remote = item.remoteURL {
      urls = [remote]
    } else if !workspace.isEmpty, !session.isEmpty, !item.image.id.isEmpty {
      let storage = item.image.storageSessionId ?? session
      switch WorkspaceModePins.shared.mode(workspace) {
      case .plaintext:
        urls = [
          SessionAttachments.imageThumbnailURL(workspace: workspace, session: storage, imageId: item.image.id, width: 768),
          SessionAttachments.imageDownloadURL(workspace: workspace, session: storage, imageId: item.image.id),
        ]
      case .e2ee:
        failureLabel.isHidden = true
        spinner.startAnimating()
        encryptedTask = Task { @MainActor [weak self, workspace, storage, image = item.image] in
          do {
            let decoded = try await SessionAttachments.downloadEncryptedImage(
              workspace: workspace,
              session: storage,
              image: image
            )
            guard !Task.isCancelled, let self else { return }
            self.spinner.stopAnimating()
            self.photo.image = decoded
            self.failureLabel.isHidden = true
            self.layoutImage()
          } catch {
            guard !Task.isCancelled, let self else { return }
            self.spinner.stopAnimating()
            self.failureLabel.isHidden = self.photo.image != nil
          }
        }
        return
      case .unknown:
        spinner.stopAnimating()
        failureLabel.isHidden = photo.image != nil
        layoutImage()
        return
      }
    } else {
      spinner.stopAnimating()
      failureLabel.isHidden = photo.image != nil
      layoutImage()
      return
    }
    remoteLoader.load(urls: urls, force: true) { [weak self] state in
      guard let self else { return }
      switch state {
      case .loading:
        self.failureLabel.isHidden = true
        self.spinner.startAnimating()
      case .loaded(let image):
        self.spinner.stopAnimating()
        self.photo.image = image
        self.failureLabel.isHidden = true
        self.layoutImage()
      case .failed:
        self.spinner.stopAnimating()
        self.failureLabel.isHidden = self.photo.image != nil
      }
    }
  }

  /// The original image for copy / save / share: the preview shows a 768 px thumbnail first,
  /// so remote images are re-read at full size; whatever is on screen is the fallback.
  func fullImage(_ completion: @escaping @MainActor @Sendable (UIImage?) -> Void) {
    let shown = photo.image
    guard let item else { completion(shown); return }
    if let uri = item.localURI, let url = URL(string: uri), url.isFileURL {
      completion(UIImage(contentsOfFile: url.path) ?? shown)
      return
    }
    if let remote = item.remoteURL {
      Task { @MainActor in
        let image = await ChatRemoteImageLoader.fetchImage(url: remote)
        completion(image ?? shown)
      }
      return
    }
    guard !workspace.isEmpty, !session.isEmpty, !item.image.id.isEmpty else {
      completion(shown)
      return
    }
    let storage = item.image.storageSessionId ?? session
    switch WorkspaceModePins.shared.mode(workspace) {
    case .plaintext:
      let url = SessionAttachments.imageDownloadURL(
        workspace: workspace, session: storage, imageId: item.image.id
      )
      Task { @MainActor in
        let image = await ChatRemoteImageLoader.fetchImage(url: url)
        completion(image ?? shown)
      }
    case .e2ee:
      Task { @MainActor [workspace, storage, image = item.image] in
        let decrypted = try? await SessionAttachments.downloadEncryptedImage(
          workspace: workspace,
          session: storage,
          image: image
        )
        completion(decrypted ?? shown)
      }
    case .unknown:
      completion(shown)
    }
  }

  func resetZoom() {
    scroll.zoomScale = 1
    centerPhoto()
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    scroll.frame = bounds
    spinner.center = CGPoint(x: bounds.midX, y: bounds.midY)
    failureLabel.frame = CGRect(x: 24, y: bounds.midY + 36, width: bounds.width - 48, height: 44)
    if laidOutSize != bounds.size {
      laidOutSize = bounds.size
      layoutImage()
    } else {
      centerPhoto()
    }
  }

  func viewForZooming(in scrollView: UIScrollView) -> UIView? { photo }
  func scrollViewDidZoom(_ scrollView: UIScrollView) {
    centerPhoto()
    let scale = max(scroll.zoomScale, 0.01)
    photo.layer.cornerRadius = ChatImagePreviewGeometry.cornerRadius / scale
    photo.accessibilityValue = "\(Int(scroll.zoomScale * 100))%"
  }

  private func layoutImage() {
    scroll.zoomScale = 1
    let image = photo.image?.size ?? CGSize(width: 1, height: 1)
    let box = ChatImagePreviewGeometry.box(
      viewport: ChatImagePreviewGeometry.Size(width: bounds.width, height: bounds.height),
      safeTop: safeTop,
      safeBottom: safeBottom
    )
    let fit = ChatImagePreviewGeometry.fitWithin(
      ChatImagePreviewGeometry.Size(width: image.width, height: image.height), in: box
    )
    photo.frame = CGRect(origin: .zero, size: CGSize(width: fit.width, height: fit.height))
    photo.layer.cornerRadius = ChatImagePreviewGeometry.cornerRadius
    scroll.contentSize = photo.frame.size
    centerPhoto()
  }

  private func centerPhoto() {
    let x = max(0, (scroll.bounds.width - photo.frame.width) / 2)
    let y = max(0, (scroll.bounds.height - photo.frame.height) / 2)
    scroll.contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
    photo.accessibilityValue = "\(Int(scroll.zoomScale * 100))%"
  }
}
