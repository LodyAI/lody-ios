import UIKit

@MainActor
class FileContentController: UIViewController {
  let sessionId: String
  let path: String
  let line: Int?
  let feedback: PreviewFeedback?
  let service: FileContentService
  private let html: Bool
  private let markdown: Bool
  private let spinner = UIActivityIndicatorView(style: .medium)
  private let notice = LodyEmptyStateView()
  private let summary = FileIssuesSummary()
  private let content = UIView()
  private static let maxTextPreviewBytes: Int64 = 5 * 1024 * 1024

  enum LoadedFile {
    case ready(handle: String, text: String, content: StoredContent)
    case binary(url: URL, byteCount: Int64)
    case failed(stage: FileReadFailureStage, code: String, message: String, rawCode: String?)
  }

  /// Promotes a chunk-downloaded file (for example > 64 KiB over Code Collab v3) to an inline
  /// text/Markdown/HTML preview when it is valid UTF-8 without NUL bytes and within the 5 MiB text budget.
  static func loadDownloadedFile(url: URL, path: String, sessionId: String) -> LoadedFile {
    let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
    if size <= maxTextPreviewBytes,
       let data = try? Data(contentsOf: url),
       !data.contains(0),
       let contents = String(data: data, encoding: .utf8) {
      let kind = ContentStore.classify(path: path, binary: false, mimeType: nil)
      let stored = StoredContent(data: data, kind: kind, path: path, session: sessionId, mimeType: nil)
      let handle = ContentStore.shared.put(stored)
      return .ready(handle: handle, text: contents, content: stored)
    }
    return .binary(url: url, byteCount: size)
  }

  private let loader = AutoRefreshLoader(policy: .transientRead)
  private let shareDirectory = ContentPreview.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
  private var body: UIView?
  private var handle: String?
  private var loadedContent: StoredContent?
  private var text: String?
  private var binaryURL: URL?
  private var binaryBytes: Int64 = 0
  private var error = ""
  private var issues: [[String: String]] = []
  private var source: Bool
  private var opening = false
  private var probeWrite: Task<Void, Never>?
  private var resourceTasks: [String: Task<Void, Never>] = [:]

  init(sessionId: String, path: String, line: Int? = nil, preview: Bool = false, feedback: PreviewFeedback? = nil, service: FileContentService = .live) {
    self.sessionId = sessionId
    self.path = path
    self.line = line
    self.feedback = feedback
    self.service = service
    html = HTMLPreviewText.isHTML(path)
    markdown = ["md", "markdown", "mdx"].contains((path as NSString).pathExtension.lowercased())
    source = (line ?? 0) > 0 || (html && !preview)
    super.init(nibName: nil, bundle: nil)
    title = FilePathText.basename(path)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    probeWrite?.cancel()
    for task in resourceTasks.values { task.cancel() }
    resourceTasks.removeAll()
    try? FileManager.default.removeItem(at: shareDirectory)
  }

  static func open(
    sessionId: String, path: String, line: Int? = nil, feedback: PreviewFeedback? = nil,
    service: FileContentService = .live, from controller: UIViewController
  ) async {
    guard !sessionId.isEmpty, !path.isEmpty else { return }
    if await service.quickLook(sessionId, path, controller) { return }
    let content = FileContentController(sessionId: sessionId, path: path, line: line, feedback: feedback, service: service)
    LodyShell.shared.presentDetail(content, title: FilePathText.basename(path), from: controller, detents: [1])
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .lodyBackground
    spinner.accessibilityIdentifier = "file-loading"
    for subview in [spinner, notice] {
      subview.frame = content.bounds
      subview.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      content.addSubview(subview)
    }
    summary.addAction(UIAction { [weak self] _ in self?.showIssues() }, for: .primaryActionTriggered)
    let stack = UIStackView(arrangedSubviews: [content, summary])
    stack.axis = .vertical
    stack.frame = view.bounds
    stack.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    view.addSubview(stack)
    reload()
  }

  override func didMove(toParent parent: UIViewController?) {
    super.didMove(toParent: parent)
    renderHeader()
  }

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    if isBeingDismissed || isMovingFromParent || navigationController?.isBeingDismissed == true {
      cancelResourceTasks()
    }
  }

  private func cancelResourceTasks() {
    for task in resourceTasks.values { task.cancel() }
    resourceTasks.removeAll()
  }

  /// Re-hydrates `ContentStore` from the page's retained `StoredContent` if the 32 MiB shared
  /// cache evicted the handle while the file remained visible (for Share or source/preview toggle).
  func ensureStoredHandle(in store: ContentStore = .shared) -> String? {
    if let handle, store.get(handle) != nil {
      return handle
    }
    guard let loadedContent else { return nil }
    let refreshed = store.put(loadedContent)
    self.handle = refreshed
    return refreshed
  }

  private func reload() {
    cancelResourceTasks()
    let sessionId = sessionId
    let path = path
    let service = service
    let shareDirectory = shareDirectory
    loader.load(
      run: { () async throws -> AutoRefreshOutcome<LoadedFile> in
        do {
          let read = try await service.read(sessionId, path)
          switch read {
          case .failed(let code):
            if code == "too_large", let runtime = DataRuntime.current {
              let download = await FilePreview.downloadChunkedToFile(
                sessionId: sessionId, path: path, runtime: runtime, directory: shareDirectory
              )
              try Task.checkCancellation()
              if case .ready(let url) = download {
                return .complete(Self.loadDownloadedFile(url: url, path: path, sessionId: sessionId))
              }
              if case .failed(let stage, let downloadCode, let message, let retryable) = download {
                let failure = LoadedFile.failed(stage: stage, code: downloadCode, message: message, rawCode: downloadCode)
                return retryable ? .retryable(failure) : .terminal(failure)
              }
            }
            let classified = FileReadErrorMapper.classify(code: code)
            let failure = LoadedFile.failed(
              stage: .contentResponse,
              code: classified.code,
              message: FileReadErrorMapper.message(for: classified),
              rawCode: code
            )
            return classified.isRetryable ? .retryable(failure) : .terminal(failure)
          case .ok(let handle):
            guard let stored = ContentStore.shared.get(handle) else {
              let failure = LoadedFile.failed(
                stage: .contentStore,
                code: "content_expired",
                message: String(localized: "native.file.error.stale", bundle: .lody),
                rawCode: nil
              )
              return .retryable(failure)
            }
            if stored.kind != "binary", let contents = String(data: stored.data, encoding: .utf8) {
              return .complete(.ready(handle: handle, text: contents, content: stored))
            }
            // Binary or non-UTF-8 file: prepare on disk so the user can natively share or save it.
            do {
              try? FileManager.default.removeItem(at: shareDirectory)
              let url = try ContentPreview.prepare(handle: handle, directory: shareDirectory)
              return .complete(.binary(url: url, byteCount: Int64(stored.data.count)))
            } catch {
              let classified = FileReadErrorMapper.classify(code: "transient_io")
              let failure = LoadedFile.failed(
                stage: .contentDecode,
                code: classified.code,
                message: FileReadErrorMapper.message(for: classified),
                rawCode: nil
              )
              return .retryable(failure)
            }
          }
        } catch is CancellationError {
          throw CancellationError()
        } catch {
          let classified = FileReadErrorMapper.classify(error: error)
          let failure = LoadedFile.failed(
            stage: .contentRpc,
            code: classified.code,
            message: FileReadErrorMapper.message(for: classified),
            rawCode: HTMLPreviewText.readError(error)
          )
          return classified.isRetryable ? .retryable(failure) : .terminal(failure)
        }
      },
      onLoading: { [weak self] in
        guard let self else { return }
        self.cancelResourceTasks()
        self.handle = nil
        self.loadedContent = nil
        self.text = nil
        self.binaryURL = nil
        self.binaryBytes = 0
        self.error = ""
        self.issues = []
        self.render()
      },
      onComplete: { [weak self] result, _ in
        guard let self, case .success(let loaded) = result else { return }
        switch loaded {
        case .ready(let handle, let text, let content):
          self.handle = handle
          self.loadedContent = content
          self.text = text
          self.binaryURL = nil
          self.binaryBytes = 0
        case .binary(let url, let byteCount):
          self.handle = nil
          self.loadedContent = nil
          self.text = nil
          self.binaryURL = url
          self.binaryBytes = byteCount
        case .failed(let stage, let code, let message, let rawCode):
          FileReadErrorMapper.recordFailure(sessionId: self.sessionId, stage: stage, code: code)
          if self.html, let rawCode {
            self.issues = [["reference": self.path, "path": self.path, "kind": "document", "code": rawCode]]
          }
          self.error = message
        }
        self.render()
      }
    )
  }

  private func render() {
    body?.removeFromSuperview()
    body = nil
    spinner.stopAnimating()
    notice.isHidden = true
    if !error.isEmpty {
      var configuration = LodyEmptyConfiguration()
      configuration.text = error
      if html, !issues.isEmpty {
        configuration.secondaryButton = .plain()
        configuration.secondaryButton.title = String(localized: "html.issues.title", bundle: .lody)
        configuration.secondaryButtonAction = { [weak self] in self?.showIssues() }
      }
      notice.configuration = configuration
      notice.isHidden = false
    } else if let binaryURL {
      var configuration = LodyEmptyConfiguration()
      configuration.image = UIImage(systemName: "doc")
      configuration.text = FilePreview.safeFileName(for: path)
      let subtitle = String(localized: "native.file.binary.unavailable", bundle: .lody)
      if binaryBytes > 0 {
        let formatted = ByteCountFormatter.string(fromByteCount: binaryBytes, countStyle: .file)
        configuration.secondaryText = "\(subtitle)\n\(formatted)"
      } else {
        configuration.secondaryText = subtitle
      }
      configuration.button = .filled()
      configuration.button.title = String(localized: "native.file.action.shareOrSave", bundle: .lody)
      configuration.buttonAction = { [weak self] in self?.presentShareSheet(for: binaryURL, sourceItem: nil) }
      notice.configuration = configuration
      notice.isHidden = false
    } else if let text, let resolvedHandle = ensureStoredHandle() {
      let next = makeBody(handle: resolvedHandle, text: text)
      next.frame = content.bounds
      next.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      content.addSubview(next)
      body = next
    } else {
      spinner.startAnimating()
    }
    renderSummary()
    renderHeader()
  }

  private func makeBody(handle: String, text: String) -> UIView {
    if html, !source {
      let preview = LodyHTMLPreviewView(frame: .zero)
      preview.failed = { [weak self] code in self?.htmlFailed(code) }
      preview.issuesChanged = { [weak self] issues in
        self?.issues = issues
        self?.renderSummary()
      }
      preview.resourceRequested = { [weak self, weak preview] id, path in
        guard let self, let preview else { return }
        self.serve(id: id, path: path, to: preview, handle: handle)
      }
      preview.resourceCancelled = { [weak self] id in
        self?.resourceTasks.removeValue(forKey: id)?.cancel()
      }
      preview.setHandle(handle, documentPath: path)
      return preview
    }
    if markdown, !source {
      let document = LodyMarkdownDocumentView(frame: .zero)
      document.failed = { [weak self] in
        guard let self else { return }
        FileReadErrorMapper.recordFailure(sessionId: self.sessionId, stage: .contentStore, code: "content_expired")
        self.error = String(localized: "native.file.error.stale", bundle: .lody)
        self.render()
      }
      document.filePressed = { [weak self] href, line in self?.openLink(href, line: line) }
      document.setHandle(handle)
      return document
    }
    let document = DiffDocumentView()
    document.collectionView.contentInsetAdjustmentBehavior = .automatic
    document.collectionView.accessibilityIdentifier = "file-source-loading"
    LodyScrollEdges.navigation(document.collectionView)
    document.onRender = { [weak self, weak document] in
      document?.collectionView.accessibilityIdentifier = "file-source"
      self?.writeProbe(document, handle: handle)
    }
    document.onScroll = { [weak self, weak document] in self?.writeProbe(document, handle: handle) }
    document.show(path: path, old: "", new: text, mode: .file(line: (line ?? 0) > 0 ? line : nil))
    LodyScrollEdges.bind(document.collectionView, to: self)
    return document
  }

  private func serve(id: String, path: String, to preview: LodyHTMLPreviewView, handle: String) {
    let remaining = preview.remainingResourceBytes
    guard remaining > 0 else {
      preview.respond([["id": id, "code": "resource_limit"]])
      return
    }
    let budget = min(FilePreview.maxInlineBytes, remaining)
    resourceTasks[id]?.cancel()
    resourceTasks[id] = Task { [weak self, weak preview, sessionId, service] in
      defer { self?.resourceTasks.removeValue(forKey: id) }
      var reply = ["id": id]
      do {
        switch try await service.loadResource(sessionId: sessionId, path: path, maxBytes: budget) {
        case .ok(let resource): reply["handle"] = resource
        case .failed(let code):
          reply["code"] = (code == "too_large" && budget < FilePreview.maxInlineBytes) ? "resource_limit" : code
        }
      } catch is CancellationError {
        return
      } catch {
        reply["code"] = HTMLPreviewText.readError(error)
      }
      guard !Task.isCancelled, let self, self.handle == handle, !self.source, let preview else { return }
      preview.respond([reply])
    }
  }

  private func htmlFailed(_ code: String) {
    if issues.isEmpty { issues = [["reference": path, "path": path, "kind": "document", "code": code]] }
    error = String(localized: "html.error.resource", bundle: .lody)
    render()
  }

  private func renderSummary() {
    let visible = html && !source && error.isEmpty && body != nil && !issues.isEmpty
    summary.isHidden = !visible
    if visible { summary.configure(count: issues.count) }
  }

  private func renderHeader() {
    guard let host = parent?.navigationItem else { return }
    host.title = title
    let close = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in self?.close() })
    close.accessibilityIdentifier = "file-back"
    close.accessibilityLabel = String(localized: "native.close", bundle: .lody)
    host.leftBarButtonItems = [close]
    guard error.isEmpty, handle != nil || binaryURL != nil else {
      host.rightBarButtonItems = []
      return
    }
    var rightItems: [UIBarButtonItem] = []
    let shareItem = UIBarButtonItem(image: UIImage(systemName: "square.and.arrow.up"), primaryAction: nil)
    shareItem.primaryAction = UIAction { [weak self, weak shareItem] _ in
      self?.shareLoadedFile(from: shareItem)
    }
    shareItem.accessibilityIdentifier = "file-share"
    shareItem.accessibilityLabel = String(localized: "pr.share", bundle: .lody)
    rightItems.append(shareItem)
    if handle != nil, markdown || html {
      let label = String(localized: String.LocalizationValue(source ? "file.preview" : "file.source"), bundle: .lody)
      let toggle: UIBarButtonItem
      if html {
        toggle = UIBarButtonItem(image: UIImage(systemName: source ? "eye" : "doc.text"), primaryAction: UIAction { [weak self] _ in self?.toggle() })
      } else {
        toggle = UIBarButtonItem(title: label, primaryAction: UIAction { [weak self] _ in self?.toggle() })
      }
      toggle.accessibilityIdentifier = "file-preview-toggle"
      toggle.accessibilityLabel = label
      rightItems.append(toggle)
    }
    host.rightBarButtonItems = rightItems
  }

  private func shareLoadedFile(from barButtonItem: UIBarButtonItem?) {
    if let binaryURL {
      presentShareSheet(for: binaryURL, sourceItem: barButtonItem)
      return
    }
    guard let resolvedHandle = ensureStoredHandle() else { return }
    try? FileManager.default.removeItem(at: shareDirectory)
    guard let url = try? ContentPreview.prepare(handle: resolvedHandle, directory: shareDirectory) else { return }
    presentShareSheet(for: url, sourceItem: barButtonItem)
  }

  private func presentShareSheet(for url: URL, sourceItem: UIBarButtonItem?) {
    let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
    if let sourceItem {
      sheet.popoverPresentationController?.barButtonItem = sourceItem
    } else {
      sheet.popoverPresentationController?.sourceView = view
      sheet.popoverPresentationController?.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
    }
    present(sheet, animated: true)
  }

  private func toggle() {
    cancelResourceTasks()
    let reload = html && source
    source.toggle()
    if reload { self.reload() } else { render() }
  }

  private func close(then completion: (() -> Void)? = nil) {
    if HomeController.current?.closePanel(from: self) == true { completion?(); return }
    let sheet = navigationController ?? self
    guard let presenter = sheet.presentingViewController else { completion?(); return }
    presenter.dismiss(animated: true, completion: completion)
  }

  private func showIssues() {
    let feedback = feedback
    let send: @MainActor (String) async throws -> PreviewFeedbackResult = { report in
      guard let feedback else { throw PreviewFeedbackError.unavailable }
      return try await feedback.send(report)
    }
    let sheet = HTMLPreviewIssuesController(path: path, issues: issues, send: send) { [weak self] in
      // The notice can outlive the preview; the conversation still opens.
      guard let self else { feedback?.openSession(); return }
      close { feedback?.openSession() }
    }
    LodyShell.shared.presentNative(sheet, title: String(localized: "html.issues.title", bundle: .lody), grabber: true)
  }

  private func openLink(_ href: String, line: Int) {
    guard !opening else { return }
    let parent = path.replacingOccurrences(of: #"[^/\\]+$"#, with: "", options: .regularExpression)
    let absolute = href == "~" || href.range(of: #"^(/|[A-Za-z]:[\\/]|~/)"#, options: .regularExpression) != nil
    opening = true
    Task { [weak self, sessionId, feedback, service] in
      guard let self else { return }
      await Self.open(
        sessionId: sessionId, path: absolute ? href : parent + href, line: line > 0 ? line : nil,
        feedback: feedback, service: service, from: self
      )
      self.opening = false
    }
  }

  private func writeProbe(_ document: DiffDocumentView?, handle: String) {
    guard LodyUIVerify.enabled, let document else { return }
    probeWrite?.cancel()
    probeWrite = Task { [weak document] in
      try? await Task.sleep(for: .milliseconds(100))
      guard !Task.isCancelled, let document else { return }
      var value = document.probe()
      value["handle"] = handle
      guard let data = try? JSONSerialization.data(withJSONObject: value) else { return }
      try? data.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("lody-file-source.json"), options: .atomic)
    }
  }
}

private final class FileIssuesSummary: UIButton {
  private let title = UILabel()
  private let detail = UILabel()

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .secondarySystemGroupedBackground
    isAccessibilityElement = true
    accessibilityIdentifier = "html-issues-summary"
    accessibilityTraits = .button
    let warning = UIImageView(image: UIImage(systemName: "exclamationmark.triangle"))
    warning.tintColor = .systemOrange
    let chevron = UIImageView(image: UIImage(systemName: "chevron.right"))
    chevron.tintColor = .tertiaryLabel
    title.font = .preferredFont(forTextStyle: .body)
    detail.font = .preferredFont(forTextStyle: .footnote)
    detail.textColor = .secondaryLabel
    detail.text = String(localized: "html.issues.incomplete", bundle: .lody)
    for label in [title, detail] {
      label.numberOfLines = 0
      label.adjustsFontForContentSizeCategory = true
    }
    let labels = UIStackView(arrangedSubviews: [title, detail])
    labels.axis = .vertical
    labels.spacing = 4
    let row = UIStackView(arrangedSubviews: [warning, labels, chevron])
    row.alignment = .center
    row.spacing = 12
    row.isUserInteractionEnabled = false
    row.translatesAutoresizingMaskIntoConstraints = false
    addSubview(row)
    NSLayoutConstraint.activate([
      warning.widthAnchor.constraint(equalToConstant: 24),
      chevron.widthAnchor.constraint(equalToConstant: 12),
      row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
      row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
      row.topAnchor.constraint(equalTo: topAnchor, constant: 16),
      row.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -16),
      heightAnchor.constraint(greaterThanOrEqualToConstant: 56),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func configure(count: Int) {
    title.text = String.localizedStringWithFormat(String(localized: "html.issues.count", bundle: .lody), count)
    accessibilityLabel = title.text
  }
}
