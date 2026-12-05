import UIKit

@MainActor
final class ChatMarkdownAttachmentSheet: UIViewController {
  private let file: ChatMessageAttachment
  private let workspace: String
  private let session: String
  private let localURL: URL?
  private let directory = ContentPreview.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
  private let loader = AutoRefreshLoader(policy: .transientRead)
  private var url: URL?
  private var document: LodyMarkdownDocumentView?
  private lazy var save = UIBarButtonItem(
    image: UIImage(systemName: "arrow.down.circle"),
    primaryAction: UIAction { [weak self] _ in self?.saveFile() }
  )
  private lazy var share = UIBarButtonItem(
    image: UIImage(systemName: "square.and.arrow.up"),
    primaryAction: UIAction { [weak self] _ in self?.shareFile() }
  )

  static func handles(_ file: ChatMessageAttachment) -> Bool {
    ContentStore.classify(path: file.fileName, binary: false, mimeType: nil) == "markdown"
  }

  static func present(file: ChatMessageAttachment, localURL: URL?, workspace: String, session: String, from controller: UIViewController) {
    let sheet = ChatMarkdownAttachmentSheet(file: file, localURL: localURL, workspace: workspace, session: session)
    let navigation = UINavigationController(rootViewController: sheet)
    navigation.modalPresentationStyle = .pageSheet
    if let presentation = navigation.sheetPresentationController {
      presentation.detents = [.medium(), .large()]
      presentation.selectedDetentIdentifier = .large
      presentation.prefersGrabberVisible = true
      presentation.prefersScrollingExpandsWhenScrolledToEdge = true
    }
    controller.present(navigation, animated: true)
  }

  private init(file: ChatMessageAttachment, localURL: URL?, workspace: String, session: String) {
    self.file = file
    self.localURL = localURL
    self.workspace = workspace
    self.session = file.storageSessionId ?? session
    super.init(nibName: nil, bundle: nil)
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .lodyBackground
    title = file.fileName
    navigationItem.largeTitleDisplayMode = .never
    let close = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
      self?.dismiss(animated: true)
    })
    close.accessibilityLabel = String(localized: "native.close", bundle: .lody)
    navigationItem.leftBarButtonItem = close
    save.accessibilityLabel = String(localized: "native.attachment.markdown.save", bundle: .lody)
    save.accessibilityIdentifier = "markdown-attachment-save"
    share.accessibilityLabel = String(localized: "pr.share", bundle: .lody)
    share.accessibilityIdentifier = "markdown-attachment-share"
    navigationItem.rightBarButtonItems = [share, save]
    load()
  }

  private func load() {
    let file = file
    let workspace = workspace
    let session = session
    let directory = directory
    let localURL = localURL
    loader.load(
      run: { () async throws -> AutoRefreshOutcome<(url: URL, data: Data)> in
        let resolvedURL: URL
        if let localURL {
          resolvedURL = localURL
        } else {
          guard file.transport == nil || file.transport == "r2" else {
            throw SessionAttachments.DownloadError(
              message: String(localized: "native.attachment.error.pending", bundle: .lody),
              isAutoRefreshRetryable: false
            )
          }
          try? FileManager.default.removeItem(at: directory)
          resolvedURL = try await SessionAttachments.download(
            workspace: workspace,
            session: session,
            fileId: file.id,
            fileName: file.fileName,
            sizeBytes: file.sizeBytes,
            directory: directory
          )
        }
        do {
          let data = try Data(contentsOf: resolvedURL)
          guard String(data: data, encoding: .utf8) != nil else {
            throw SessionAttachments.DownloadError(
              message: String(localized: "native.attachment.error.download", bundle: .lody),
              isAutoRefreshRetryable: false
            )
          }
          return .complete((url: resolvedURL, data: data))
        } catch {
          if localURL == nil { try? FileManager.default.removeItem(at: directory) }
          throw error
        }
      },
      onLoading: { [weak self] in
        guard let self else { return }
        self.setActions(enabled: false)
        var loading = LodyEmptyConfiguration()
        loading.loading = true
        loading.text = String(localized: "native.attachment.preview.loading", bundle: .lody)
        loading.backgroundColor = .lodyBackground
        self.lodyContentUnavailable = loading
      },
      onComplete: { [weak self] result, _ in
        guard let self else { return }
        switch result {
        case .success(let loaded):
          self.show(url: loaded.url, data: loaded.data)
        case .failure(let error):
          if self.localURL == nil { try? FileManager.default.removeItem(at: self.directory) }
          self.fail(error.localizedDescription)
        }
      }
    )
  }

  private func show(url: URL, data: Data) {
    self.url = url
    lodyContentUnavailable = nil
    document?.removeFromSuperview()
    let handle = ContentStore.shared.put(StoredContent(data: data, kind: "markdown", path: file.fileName, session: session, mimeType: nil))
    let next = LodyMarkdownDocumentView(frame: view.bounds)
    next.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    next.failed = { [weak self] in
      guard let self, let url = self.url, let data = try? Data(contentsOf: url) else { return }
      self.show(url: url, data: data)
    }
    next.setHandle(handle)
    view.addSubview(next)
    document = next
    setActions(enabled: true)
  }

  private func fail(_ message: String) {
    document?.removeFromSuperview()
    document = nil
    var failed = LodyEmptyConfiguration()
    failed.backgroundColor = .lodyBackground
    failed.image = UIImage(systemName: "doc.badge.ellipsis")
    failed.text = file.fileName
    failed.secondaryText = message
    lodyContentUnavailable = failed
  }

  private func setActions(enabled: Bool) {
    save.isEnabled = enabled
    share.isEnabled = enabled
  }

  private func saveFile() {
    guard let url, presentedViewController == nil else { return }
    let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
    present(picker, animated: true)
  }

  private func shareFile() {
    guard let url, presentedViewController == nil else { return }
    let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
    sheet.popoverPresentationController?.barButtonItem = share
    present(sheet, animated: true)
  }

  deinit {
    try? FileManager.default.removeItem(at: directory)
  }
}
