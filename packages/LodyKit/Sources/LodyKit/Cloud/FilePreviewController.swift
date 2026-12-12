import LodyCore
import QuickLook
import UIKit

enum FilePreviewDownloadResult {
  case ready(URL)
  case failed(stage: FileReadFailureStage, code: String, message: String, retryable: Bool)
}

@MainActor
enum FilePreview {
  private static let maxDownloadBytes = 100 * 1024 * 1024
  nonisolated private static let rasterImageExtensions: Set<String> = [
    "png", "jpg", "jpeg", "gif", "webp", "bmp", "heic", "heif", "avif", "ico",
  ]
  nonisolated private static let videoExtensions: Set<String> = [
    "mp4", "mov", "m4v", "webm", "mkv", "avi", "ogv",
  ]

  nonisolated static func isRasterImage(_ path: String) -> Bool {
    let ext = (path as NSString).pathExtension.lowercased()
    return rasterImageExtensions.contains(ext)
  }

  nonisolated static func isVideo(_ path: String) -> Bool {
    let ext = (path as NSString).pathExtension.lowercased()
    return videoExtensions.contains(ext)
  }

  nonisolated static func safeFileName(for path: String) -> String {
    let name = (path as NSString).lastPathComponent
    if name.isEmpty || name == "." || name == ".." {
      return "file"
    }
    return name
  }

  static func read(sessionId: String, path: String, runtime: DataRuntime) async throws -> String {
    let payload = String(
      data: try JSONSerialization.data(withJSONObject: ["sessionId": sessionId, "path": path]),
      encoding: .utf8
    )!
    if let failure = FilePreviewFixture.failure(payload) {
      throw failure
    }
    if let response = FilePreviewFixture.response(payload) {
      let fast = ["document.pdf", "interactive.html", "broken.html", "preview.css", "preview.js"].contains { payload.contains($0) }
      let delay = fast ? 0.0 : 5.0
      if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
      try Task.checkCancellation()
      return response
    }
    return try await runtime.readFile(payload)
  }

  /// Downloads a session computer file to `directory/<basename>`.
  /// Tries single-RPC `file/preview` first (works on Free and Paid workspaces up to 5 MiB binary /
  /// 10 MiB text); falls back to chunked `file/download-chunk` (up to 100 MiB on Paid workspaces)
  /// when the machine reports `too_large`.
  static func downloadToFile(
    sessionId: String,
    path: String,
    runtime: DataRuntime,
    directory: URL
  ) async -> FilePreviewDownloadResult {
    do {
      let json = try await read(sessionId: sessionId, path: path, runtime: runtime)
      guard let data = json.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return .failed(
          stage: .quickLookParse,
          code: "invalid_json",
          message: FileReadErrorMapper.message(forCode: "invalid_json"),
          retryable: false
        )
      }
      if object["status"] as? String == "ok" {
        guard let handle = object["handle"] as? String else {
          return .failed(
            stage: .quickLookParse,
            code: "missing_handle",
            message: FileReadErrorMapper.message(forCode: "missing_handle"),
            retryable: false
          )
        }
        do {
          try? FileManager.default.removeItem(at: directory)
          let prepared = try ContentPreview.prepare(handle: handle, directory: directory)
          return .ready(prepared)
        } catch {
          return .failed(
            stage: .quickLookPrepare,
            code: "content_expired",
            message: String(localized: "native.file.error.stale", bundle: .lody),
            retryable: true
          )
        }
      }
      let code = object["code"] as? String ?? ""
      if code == "too_large" {
        return await downloadChunkedToFile(sessionId: sessionId, path: path, runtime: runtime, directory: directory)
      }
      let classified = FileReadErrorMapper.classify(code: code)
      return .failed(
        stage: .quickLookResponse,
        code: classified.code,
        message: FileReadErrorMapper.message(for: classified),
        retryable: classified.isRetryable
      )
    } catch is CancellationError {
      return .failed(
        stage: .quickLookRpc,
        code: "cancelled",
        message: FileReadErrorMapper.message(forCode: "read_failed"),
        retryable: false
      )
    } catch {
      let classified = FileReadErrorMapper.classify(error: error)
      return .failed(
        stage: .quickLookRpc,
        code: classified.code,
        message: FileReadErrorMapper.message(for: classified),
        retryable: classified.isRetryable
      )
    }
  }

  private static func downloadChunkedToFile(
    sessionId: String,
    path: String,
    runtime: DataRuntime,
    directory: URL
  ) async -> FilePreviewDownloadResult {
    try? FileManager.default.removeItem(at: directory)
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    } catch {
      return .failed(
        stage: .quickLookPrepare,
        code: "transient_io",
        message: FileReadErrorMapper.message(forCode: "transient_io"),
        retryable: true
      )
    }
    let destination = directory.appendingPathComponent(safeFileName(for: path))
    FileManager.default.createFile(atPath: destination.path, contents: nil)
    guard let fileHandle = try? FileHandle(forWritingTo: destination) else {
      try? FileManager.default.removeItem(at: directory)
      return .failed(
        stage: .quickLookPrepare,
        code: "transient_io",
        message: FileReadErrorMapper.message(forCode: "transient_io"),
        retryable: true
      )
    }

    var offset = 0
    var expectedRevision: String?
    var expectedSize: Int?
    var succeeded = false
    defer {
      try? fileHandle.close()
      if !succeeded {
        try? FileManager.default.removeItem(at: directory)
      }
    }

    while true {
      if Task.isCancelled {
        return .failed(
          stage: .quickLookRpc,
          code: "cancelled",
          message: FileReadErrorMapper.message(forCode: "read_failed"),
          retryable: false
        )
      }
      let response: RuntimeContract.FileChunk
      do {
        response = try await runtime.readFileChunk(
          sessionId: sessionId,
          path: path,
          offset: offset,
          revision: expectedRevision
        )
      } catch is CancellationError {
        return .failed(
          stage: .quickLookRpc,
          code: "cancelled",
          message: FileReadErrorMapper.message(forCode: "read_failed"),
          retryable: false
        )
      } catch {
        let classified = FileReadErrorMapper.classify(error: error)
        return .failed(
          stage: .quickLookRpc,
          code: classified.code,
          message: FileReadErrorMapper.message(for: classified),
          retryable: classified.isRetryable
        )
      }

      switch response {
      case .error(let err):
        // Older daemons without `fileDownload` or unpaid plans keep the original size limit copy.
        let effectiveCode = err.code == "unsupported_protocol" ? "too_large" : err.code
        let classified = FileReadErrorMapper.classify(code: effectiveCode)
        return .failed(
          stage: .quickLookResponse,
          code: classified.code,
          message: FileReadErrorMapper.message(for: classified),
          retryable: classified.isRetryable
        )
      case .ok(let chunk):
        guard chunk.sizeBytes <= maxDownloadBytes else {
          let classified = FileReadErrorMapper.classify(code: "too_large")
          return .failed(
            stage: .quickLookResponse,
            code: classified.code,
            message: FileReadErrorMapper.message(for: classified),
            retryable: false
          )
        }
        if let rev = expectedRevision, rev != chunk.revision {
          let classified = FileReadErrorMapper.classify(code: "file_changed")
          return .failed(
            stage: .quickLookResponse,
            code: classified.code,
            message: FileReadErrorMapper.message(for: classified),
            retryable: false
          )
        }
        if let size = expectedSize, size != chunk.sizeBytes {
          let classified = FileReadErrorMapper.classify(code: "file_changed")
          return .failed(
            stage: .quickLookResponse,
            code: classified.code,
            message: FileReadErrorMapper.message(for: classified),
            retryable: false
          )
        }
        guard chunk.offset == offset, let bytes = Data(base64Encoded: chunk.data) else {
          let classified = FileReadErrorMapper.classify(code: "decode_error")
          return .failed(
            stage: .quickLookParse,
            code: classified.code,
            message: FileReadErrorMapper.message(for: classified),
            retryable: false
          )
        }
        expectedRevision = chunk.revision
        expectedSize = chunk.sizeBytes
        if !bytes.isEmpty {
          do {
            try fileHandle.write(contentsOf: bytes)
          } catch {
            let classified = FileReadErrorMapper.classify(code: "transient_io")
            return .failed(
              stage: .quickLookPrepare,
              code: classified.code,
              message: FileReadErrorMapper.message(for: classified),
              retryable: true
            )
          }
          offset += bytes.count
        }
        if offset >= chunk.sizeBytes {
          succeeded = true
          return .ready(destination)
        }
        if bytes.isEmpty {
          let classified = FileReadErrorMapper.classify(code: "file_changed")
          return .failed(
            stage: .quickLookResponse,
            code: classified.code,
            message: FileReadErrorMapper.message(for: classified),
            retryable: false
          )
        }
      }
    }
  }

  static func presentsQuickLook(_ path: String) -> Bool {
    switch ChatFileLink.iconName(for: path) {
    case "image", "pdf", "video", "audio", "zip", "word", "powerpoint", "table":
      return true
    default:
      return false
    }
  }

  static func open(
    sessionId: String,
    path: String,
    line: Int,
    runtime: DataRuntime,
    from controller: UIViewController
  ) async -> Bool {
    guard !sessionId.isEmpty, !path.isEmpty else { return false }
    if isVideo(path) {
      await FileVideoPreviewController.present(
        sessionId: sessionId, path: path, runtime: runtime, from: controller
      )
      return true
    }
    if presentsQuickLook(path) {
      await FileQuickLookController.present(
        sessionId: sessionId, path: path, runtime: runtime, from: controller
      )
      return true
    }
    return false
  }
}

@MainActor
final class FileQuickLookController: QLPreviewController, QLPreviewControllerDataSource, @MainActor QLPreviewControllerDelegate {
  private enum LoadedPreview {
    case ready(URL)
    case failed(stage: FileReadFailureStage, code: String, message: String)
  }

  private let sessionId: String
  private let path: String
  private let runtime: DataRuntime
  private let loader = AutoRefreshLoader(policy: .transientRead)
  private var onClose: (() -> Void)?
  private var previewURL: URL?
  private let directory = ContentPreview.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
  private let spinner = UIActivityIndicatorView(style: .medium)

  static func present(
    sessionId: String,
    path: String,
    runtime: DataRuntime,
    from controller: UIViewController
  ) async {
    await withCheckedContinuation { continuation in
      let preview = FileQuickLookController(sessionId: sessionId, path: path, runtime: runtime)
      preview.onClose = { continuation.resume() }
      let navigation = UINavigationController(rootViewController: preview)
      navigation.modalPresentationStyle = .pageSheet
      if let sheet = navigation.sheetPresentationController {
        sheet.detents = [.large()]
        sheet.prefersGrabberVisible = true
      }
      var host = controller
      while let presented = host.presentedViewController { host = presented }
      host.present(navigation, animated: true)
    }
  }

  private init(sessionId: String, path: String, runtime: DataRuntime) {
    self.sessionId = sessionId
    self.path = path
    self.runtime = runtime
    super.init(nibName: nil, bundle: nil)
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func viewDidLoad() {
    super.viewDidLoad()
    dataSource = self
    delegate = self
    let close = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
      self?.dismiss(animated: true)
    })
    close.accessibilityLabel = String(localized: "native.close", bundle: .lody)
    close.accessibilityIdentifier = "file-quicklook-close"
    navigationItem.leftBarButtonItem = close
    spinner.color = .secondaryLabel
    spinner.accessibilityIdentifier = "file-loading"
    spinner.accessibilityLabel = String(localized: "native.file.reading", bundle: .lody)
    spinner.hidesWhenStopped = true
    view.addSubview(spinner)
    load()
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    spinner.center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
  }

  private func load() {
    let sessionId = sessionId
    let path = path
    let runtime = runtime
    let directory = directory
    loader.load(
      run: { () async throws -> AutoRefreshOutcome<LoadedPreview> in
        let outcome = await FilePreview.downloadToFile(
          sessionId: sessionId, path: path, runtime: runtime, directory: directory
        )
        try Task.checkCancellation()
        switch outcome {
        case .ready(let url):
          return .complete(.ready(url))
        case .failed(let stage, let code, let message, let retryable):
          let failure = LoadedPreview.failed(stage: stage, code: code, message: message)
          return retryable ? .retryable(failure) : .terminal(failure)
        }
      },
      onLoading: { [weak self] in
        guard let self else { return }
        var loading = LodyEmptyConfiguration()
        loading.loading = true
        loading.text = String(localized: "native.file.reading", bundle: .lody)
        loading.backgroundColor = .lodyBackground
        self.lodyContentUnavailable = loading
        self.spinner.startAnimating()
      },
      onComplete: { [weak self] result, _ in
        guard let self, case .success(let loaded) = result else { return }
        switch loaded {
        case .ready(let url):
          self.previewURL = url
          self.spinner.stopAnimating()
          self.lodyContentUnavailable = nil
          self.reloadData()
        case .failed(let stage, let code, let message):
          FileReadErrorMapper.recordFailure(sessionId: self.sessionId, stage: stage, code: code)
          self.fail(message)
        }
      }
    )
  }

  private func fail(_ message: String) {
    var failed = LodyEmptyConfiguration()
    failed.backgroundColor = .lodyBackground
    failed.image = UIImage(systemName: "doc.badge.ellipsis")
    failed.text = (path as NSString).lastPathComponent
    failed.secondaryText = message
    spinner.stopAnimating()
    lodyContentUnavailable = failed
  }

  func previewControllerDidDismiss(_ controller: QLPreviewController) {
    finish()
  }

  private func finish() {
    loader.cancel()
    try? FileManager.default.removeItem(at: directory)
    let close = onClose
    onClose = nil
    close?()
  }

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    if isBeingDismissed || navigationController?.isBeingDismissed == true {
      finish()
    }
  }

  deinit {
    try? FileManager.default.removeItem(at: directory)
  }

  func numberOfPreviewItems(in controller: QLPreviewController) -> Int { previewURL == nil ? 0 : 1 }
  func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
    previewURL! as NSURL
  }
}
