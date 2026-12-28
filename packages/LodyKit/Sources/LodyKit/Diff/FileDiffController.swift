import LodyCore
import UIKit

@MainActor
class FileDiffController: UIViewController {
  private enum Body {
    case loading
    case notice(String, allowsPreview: Bool)
    case document(old: String, new: String)
  }

  private static let reasons = [
    "not_changed": "diff.reason.notChanged",
    "base_unavailable": "diff.reason.baseUnavailable",
    "transient_io": "diff.reason.transientIo",
    "unsupported_binary": "diff.reason.unsupportedBinary",
  ]

  let request: FileDiffRequest
  let feedback: PreviewFeedback?
  private let service: FileDiffService
  private let files: FileContentService
  private let document = DiffDocumentView()
  private let toolbar = LodyDiffToolbar(frame: .zero)
  private let coverageBanner = UIVisualEffectView(effect: LodyGlass.effect())
  private let coverageLabel = UILabel()
  private let notice = LodyEmptyStateView()
  private let spinner = UIActivityIndicatorView(style: .medium)
  private let renderProbe = UIView(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
  private let loader = AutoRefreshLoader(policy: .transientRead)
  private var body = Body.loading
  private var result: RuntimeContract.DiffResultOk?
  private var oldText = ""
  private var newText = ""
  private var nextCursor: String?
  private var coverage: RuntimeContract.PageCoverage?
  private var seenCursors = Set<String>()
  private var loadingMore = false
  private var stalePagination = false
  private var generation = 0
  private var style = DiffDocumentStyle.unified
  private var readyAt: CFTimeInterval = 0

  init(request: FileDiffRequest, feedback: PreviewFeedback? = nil, service: FileDiffService = .live, files: FileContentService = .live) {
    self.request = request
    self.feedback = feedback
    self.service = service
    self.files = files
    super.init(nibName: nil, bundle: nil)
    title = FilePathText.basename(request.path)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  private var html: Bool { HTMLPreviewText.isHTML(request.path) }
  private var sides: (old: String, new: String)? {
    if case .document(let old, let new) = body { return (old, new) }
    return nil
  }
  private var completeSides: (old: String, new: String)? {
    guard !stalePagination, nextCursor == nil, coverage != .partial, coverage != .limited else { return nil }
    return sides
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .lodyOpaqueBackground
    for subview in [document, notice, spinner] {
      subview.frame = view.bounds
      subview.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      view.addSubview(subview)
    }
    document.collectionView.contentInsetAdjustmentBehavior = .automatic
    document.collectionView.contentInset.bottom = 72
    LodyScrollEdges.navigation(document.collectionView)
    document.onRender = { [weak self] in self?.rendered() }
    toolbar.translatesAutoresizingMaskIntoConstraints = false
    toolbar.styleChanged = { [weak self] value in self?.changeStyle(DiffDocumentStyle(rawValue: value) ?? .unified) }
    view.addSubview(toolbar)
    coverageBanner.lodySetCorners(.capsule())
    coverageBanner.translatesAutoresizingMaskIntoConstraints = false
    coverageBanner.isHidden = true
    coverageLabel.translatesAutoresizingMaskIntoConstraints = false
    coverageLabel.font = .preferredFont(forTextStyle: .footnote)
    coverageLabel.adjustsFontForContentSizeCategory = true
    coverageLabel.textColor = .secondaryLabel
    coverageLabel.textAlignment = .center
    coverageLabel.numberOfLines = 2
    coverageBanner.contentView.addSubview(coverageLabel)
    view.addSubview(coverageBanner)
    NSLayoutConstraint.activate([
      toolbar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      toolbar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      toolbar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -16),
      toolbar.heightAnchor.constraint(equalToConstant: 56),
      coverageBanner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
      coverageBanner.leadingAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
      coverageBanner.trailingAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
      coverageBanner.bottomAnchor.constraint(equalTo: toolbar.topAnchor, constant: -8),
      coverageLabel.leadingAnchor.constraint(equalTo: coverageBanner.contentView.leadingAnchor, constant: 14),
      coverageLabel.trailingAnchor.constraint(equalTo: coverageBanner.contentView.trailingAnchor, constant: -14),
      coverageLabel.topAnchor.constraint(equalTo: coverageBanner.contentView.topAnchor, constant: 8),
      coverageLabel.bottomAnchor.constraint(equalTo: coverageBanner.contentView.bottomAnchor, constant: -8),
    ])
    renderProbe.isAccessibilityElement = true
    renderProbe.accessibilityIdentifier = "diff-render-ms"
    renderProbe.isUserInteractionEnabled = false
    renderProbe.isHidden = true
    view.addSubview(renderProbe)
    Task { [weak self] in
      guard let stored = await self?.service.readStyle(), let self, stored != self.style else { return }
      self.style = stored
      self.toolbar.setStyle(stored.rawValue)
      if case .document = self.body { self.document.setStyle(stored) }
    }
    reload()
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    LodyScrollEdges.bind(document.collectionView, to: self)
    toolbar.attachScrollEdge(to: document.collectionView)
    renderHeader()
  }

  override func didMove(toParent parent: UIViewController?) {
    super.didMove(toParent: parent)
    renderHeader()
  }

  private func reload() {
    generation += 1
    let gen = generation
    loadingMore = false
    stalePagination = false
    seenCursors.removeAll()
    var initialRequest = request
    initialRequest.cursor = nil
    let service = service
    loader.load(
      run: {
        try await service.diff(initialRequest).autoRefreshOutcome
      },
      onLoading: { [weak self] in
        guard let self, gen == self.generation else { return }
        self.result = nil
        self.oldText = ""
        self.newText = ""
        self.nextCursor = nil
        self.coverage = nil
        self.renderProbe.isHidden = true
        self.show(.loading)
      },
      onComplete: { [weak self] result, _ in
        guard let self, gen == self.generation else { return }
        switch result {
        case .success(let value):
          self.loaded(value)
        case .failure(let error):
          let key = Self.failureLocalizationKey(for: error)
          self.show(.notice(String(localized: String.LocalizationValue(key), bundle: .lody), allowsPreview: false))
        }
      }
    )
  }

  private func loadMore() {
    guard !loadingMore, let current = result, let cursor = nextCursor else { return }
    guard seenCursors.insert(cursor).inserted else { return }
    let gen = generation
    loadingMore = true
    renderHeader()
    var nextRequest = request
    nextRequest.cursor = cursor
    Task { [weak self, service] in
      guard let self else { return }
      do {
        let page = try await service.diff(nextRequest)
        guard gen == self.generation else { return }
        switch page {
        case .ok(let ok):
          guard ok.path == current.path, ok.base == current.base else {
            self.loadingMore = false
            self.seenCursors.remove(cursor)
            LodyToastOverlay.shared.show(message: String(localized: "diff.toast.loadMoreFailed", bundle: .lody), kind: .error)
            self.renderHeader()
            return
          }
          self.oldText += ok.old.text ?? ""
          self.newText += ok.new.text ?? ""
          self.nextCursor = ok.nextCursor
          if self.coverage == .limited || ok.coverage == .limited {
            self.coverage = .limited
          } else {
            self.coverage = ok.coverage
          }
          self.result = RuntimeContract.DiffResultOk(
            base: ok.base,
            path: ok.path,
            old: RuntimeContract.DiffSide(kind: current.old.kind == .text || ok.old.kind == .text ? .text : ok.old.kind, text: self.oldText),
            new: RuntimeContract.DiffSide(kind: current.new.kind == .text || ok.new.kind == .text ? .text : ok.new.kind, text: self.newText),
            add: ok.add ?? current.add,
            del: ok.del ?? current.del,
            nextCursor: ok.nextCursor,
            coverage: self.coverage
          )
          self.loadingMore = false
          self.show(.document(old: self.oldText, new: self.newText))
        case .unavailable(let unavailable):
          self.loadingMore = false
          self.seenCursors.remove(cursor)
          if let access = FileReadErrorMapper.remoteAccessError(forReason: unavailable.reason) {
            self.result = nil
            self.oldText = ""
            self.newText = ""
            self.nextCursor = nil
            self.coverage = nil
            self.stalePagination = false
            self.show(.notice(String(localized: String.LocalizationValue(access.localizationKey), bundle: .lody), allowsPreview: false))
          } else if FileReadErrorMapper.isStalePaginationReason(unavailable.reason) {
            self.nextCursor = nil
            self.stalePagination = true
            LodyToastOverlay.shared.show(message: String(localized: "native.file.error.stale", bundle: .lody), kind: .error)
            self.updateCoverageBanner()
            self.renderHeader()
          } else {
            LodyToastOverlay.shared.show(message: String(localized: "diff.toast.loadMoreFailed", bundle: .lody), kind: .error)
            self.renderHeader()
          }
        }
      } catch {
        guard gen == self.generation else { return }
        self.loadingMore = false
        self.seenCursors.remove(cursor)
        if let access = FileReadErrorMapper.remoteAccessError(for: error) {
          self.result = nil
          self.oldText = ""
          self.newText = ""
          self.nextCursor = nil
          self.coverage = nil
          self.stalePagination = false
          self.show(.notice(String(localized: String.LocalizationValue(access.localizationKey), bundle: .lody), allowsPreview: false))
        } else if FileReadErrorMapper.isStalePaginationError(error) {
          self.nextCursor = nil
          self.stalePagination = true
          LodyToastOverlay.shared.show(message: String(localized: "native.file.error.stale", bundle: .lody), kind: .error)
          self.updateCoverageBanner()
          self.renderHeader()
        } else {
          LodyToastOverlay.shared.show(message: String(localized: "diff.toast.loadMoreFailed", bundle: .lody), kind: .error)
          self.renderHeader()
        }
      }
    }
  }

  static func failureLocalizationKey(for error: Error) -> String {
    FileReadErrorMapper.remoteAccessError(for: error)?.localizationKey ?? "diff.error.offline"
  }

  static func unavailableLocalizationKey(forReason reason: String) -> String? {
    if let access = FileReadErrorMapper.remoteAccessError(forReason: reason) {
      return access.localizationKey
    }
    return Self.reasons[reason]
  }

  private func loaded(_ value: RuntimeContract.DiffResult) {
    switch value {
    case .unavailable(let unavailable):
      let text = Self.unavailableLocalizationKey(forReason: unavailable.reason)
        .map { String(localized: String.LocalizationValue($0), bundle: .lody) }
        ?? unavailable.message
        ?? String(localized: "diff.error.fetch", bundle: .lody)
      show(.notice(text, allowsPreview: unavailable.reason == "unsupported_binary"))
    case .ok(let ok):
      result = ok
      nextCursor = ok.nextCursor
      coverage = ok.coverage
      if ok.new.kind == .binary || ok.old.kind == .binary {
        show(.notice(String(localized: "diff.reason.unsupportedBinary", bundle: .lody), allowsPreview: true))
      } else if ok.new.kind == .tooLarge || ok.old.kind == .tooLarge {
        show(.notice(String(localized: "diff.error.tooLarge", bundle: .lody), allowsPreview: false))
      } else {
        oldText = ok.old.text ?? ""
        newText = ok.new.text ?? ""
        readyAt = CACurrentMediaTime()
        show(.document(old: oldText, new: newText))
      }
    }
  }

  private func show(_ next: Body) {
    body = next
    spinner.stopAnimating()
    notice.isHidden = true
    document.isHidden = true
    switch next {
    case .loading:
      spinner.startAnimating()
    case .notice(let text, let allowsPreview):
      var configuration = LodyEmptyConfiguration()
      configuration.secondaryText = text
      if allowsPreview {
        configuration.button.title = String(localized: "diff.action.previewFile", bundle: .lody)
        configuration.buttonAction = { [weak self] in self?.preview() }
      }
      notice.configuration = configuration
      notice.isHidden = false
    case .document(let old, let new):
      document.isHidden = false
      document.show(path: request.path, old: old, new: new, mode: .diff(style))
    }
    toolbar.isHidden = result == nil
    if let result {
      toolbar.setStats(add: result.add ?? 0, del: result.del ?? 0, base: String(localized: String.LocalizationValue(result.base == .turn ? "diff.base.turn" : "diff.base.current"), bundle: .lody))
    }
    updateCoverageBanner()
    renderHeader()
  }

  private func updateCoverageBanner() {
    guard case .document = body else {
      coverageBanner.isHidden = true
      document.collectionView.contentInset.bottom = 72
      return
    }
    if coverage == .limited {
      coverageLabel.text = String(localized: "diff.notice.limited", bundle: .lody)
      coverageBanner.isHidden = false
      document.collectionView.contentInset.bottom = 120
    } else if stalePagination {
      coverageLabel.text = String(localized: "native.file.error.stale", bundle: .lody)
      coverageBanner.isHidden = false
      document.collectionView.contentInset.bottom = 120
    } else if nextCursor != nil || coverage == .partial {
      coverageLabel.text = String(localized: "diff.notice.partial", bundle: .lody)
      coverageBanner.isHidden = false
      document.collectionView.contentInset.bottom = 120
    } else {
      coverageBanner.isHidden = true
      document.collectionView.contentInset.bottom = 72
    }
  }

  private func rendered() {
    guard readyAt > 0, sides != nil else { return }
    renderProbe.accessibilityLabel = String(max(1, Int((CACurrentMediaTime() - readyAt) * 1000)))
    renderProbe.isHidden = false
  }

  private func changeStyle(_ next: DiffDocumentStyle) {
    style = next
    document.setStyle(next)
    service.writeStyle(next)
  }

  private func renderHeader() {
    guard let host = parent?.navigationItem else { return }
    host.title = title
    func action(_ key: String, _ symbol: String, disabled: Bool = false, _ handler: @escaping (FileDiffController) -> Void) -> UIAction {
      UIAction(title: String(localized: String.LocalizationValue(key), bundle: .lody), image: UIImage(systemName: symbol), attributes: disabled ? .disabled : []) { [weak self] _ in
        self.map(handler)
      }
    }
    let complete = completeSides, path = request.path
    var actions = [
      action("diff.action.copyFileName", "doc.on.doc") { $0.copy(FilePathText.basename(path)) },
      action("diff.action.copyPath", "folder") { $0.copy(path) },
      action("diff.action.copyContents", "doc.text", disabled: complete == nil) {
        guard let current = $0.completeSides else { return }
        $0.copy(current.new)
      },
      action("diff.action.copyPatch", "plus.forwardslash.minus", disabled: complete == nil) {
        guard let current = $0.completeSides else { return }
        $0.copy(UnifiedPatch.make(path: path, old: current.old, new: current.new))
      },
    ]
    if !html { actions.append(action("diff.action.previewFile", "eye") { $0.preview() }) }
    if nextCursor != nil {
      actions.append(action("diff.action.loadMore", "arrow.down.circle", disabled: loadingMore) { $0.loadMore() })
    } else if stalePagination {
      actions.append(action("session.preview.reload", "arrow.clockwise") { $0.reload() })
    }
    let more = UIBarButtonItem(image: UIImage(systemName: "ellipsis"), menu: UIMenu(children: actions))
    more.accessibilityLabel = String(localized: "common.more", bundle: .lody)
    var items = [more]
    if nextCursor != nil {
      let loadMoreItem = UIBarButtonItem(
        title: loadingMore
          ? String(localized: "common.reading", bundle: .lody)
          : String(localized: "diff.action.loadMore", bundle: .lody),
        primaryAction: UIAction { [weak self] _ in self?.loadMore() }
      )
      loadMoreItem.isEnabled = !loadingMore
      items.append(loadMoreItem)
    } else if stalePagination {
      let reloadItem = UIBarButtonItem(
        title: String(localized: "session.preview.reload", bundle: .lody),
        primaryAction: UIAction { [weak self] _ in self?.reload() }
      )
      items.append(reloadItem)
    }
    if html {
      let eye = UIBarButtonItem(primaryAction: UIAction(image: UIImage(systemName: "eye")) { [weak self] _ in self?.preview() })
      eye.accessibilityLabel = String(localized: "file.preview", bundle: .lody)
      items.append(eye)
    }
    host.rightBarButtonItems = items
  }

  private func copy(_ text: String?) {
    guard let text else { return }
    UIPasteboard.general.string = text
    LodyToastOverlay.shared.show(message: String(localized: "diff.toast.copied", bundle: .lody), kind: .neutral)
  }

  func preview() {
    if html {
      let content = FileContentController(sessionId: request.sessionId, path: request.path, preview: true, feedback: feedback, service: files)
      LodyShell.shared.presentDetail(content, title: FilePathText.basename(request.path), from: self, detents: [1])
      return
    }
    Task { [weak self, request, service] in
      guard let self else { return }
      do {
        try await service.preview(request.sessionId, request.path, self)
      } catch let failure as FilePreviewFailure {
        LodyToastOverlay.shared.show(message: failure.message, kind: .error)
      } catch {
        LodyToastOverlay.shared.show(message: String(localized: "diff.toast.previewFailed", bundle: .lody), kind: .error)
      }
    }
  }
}

struct FilePreviewFailure: Error {
  let message: String
}
