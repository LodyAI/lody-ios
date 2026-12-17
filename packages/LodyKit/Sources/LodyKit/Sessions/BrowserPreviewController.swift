import LodyRuntime
import SafariServices
import UIKit
import WebKit

/// Embedded browser preview for the user's dev server behind a share tunnel.
/// Runs in a non-persistent website data store with no script message handlers.
@MainActor
final class BrowserPreviewController: UIViewController, WKNavigationDelegate, WKUIDelegate {
  enum LinkStatus: Equatable { case idle, checking, needsRegenerate, regenerating, unconfirmed }

  private static let ownedButtonPrefix = "browser-preview-"

  private(set) var url: URL?
  private let notice = LodyEmptyStateView()
  var linkStatus: LinkStatus = .idle { didSet { if oldValue != linkStatus { renderNavigationItems() } } }
  var canStopProcess = false { didSet { if oldValue != canStopProcess { renderNavigationItems() } } }
  var onRegenerate: (() -> Void)?
  var onDisconnect: ((Bool) -> Void)?

  private var webViewCreated = false
  private lazy var webView: WKWebView = {
    webViewCreated = true
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    let view = DataRuntimeDiagnostics.makePreviewWebView(frame: .zero, configuration: config)
    view.navigationDelegate = self
    view.uiDelegate = self
    view.allowsBackForwardNavigationGestures = true
    view.accessibilityIdentifier = "browser-preview-web"
    return view
  }()
  private let progress = UIProgressView(progressViewStyle: .bar)
  private var observations: [NSKeyValueObservation] = []

  var currentPageURL: URL? { webViewCreated ? (webView.url ?? url) : url }

  init(url: URL? = nil) {
    self.url = url
    super.init(nibName: nil, bundle: nil)
    title = String(localized: "session.preview.title", bundle: .lody)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .lodyBackground
    if url != nil { mountBrowser(); return }
    notice.frame = view.bounds
    notice.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    view.addSubview(notice)
  }

  func showConnecting() {
    var cfg = LodyEmptyConfiguration()
    cfg.loading = true
    cfg.text = String(localized: "session.preview.connecting", bundle: .lody)
    notice.configuration = cfg
    notice.accessibilityIdentifier = "browser-preview-connecting"
  }

  func showFailure(_ message: String, retry: @escaping @MainActor () -> Void, insert: (@MainActor () -> Void)? = nil) {
    var cfg = LodyEmptyConfiguration()
    cfg.image = UIImage(systemName: "exclamationmark.triangle")
    cfg.text = String(localized: "session.preview.failed", bundle: .lody)
    cfg.secondaryText = message
    cfg.button.title = String(localized: "common.retry", bundle: .lody)
    cfg.buttonAction = retry
    if let insert {
      cfg.secondaryButton.title = String(localized: "session.remotePreview.browserEmpty.insert", bundle: .lody)
      cfg.secondaryButtonAction = insert
    }
    notice.accessibilityIdentifier = "browser-preview-error"
    notice.configuration = cfg
  }

  func connected(to url: URL) {
    self.url = url
    if viewIfLoaded?.window != nil { mountBrowser() }
  }

  private func mountBrowser() {
    guard let url else { return }
    notice.removeFromSuperview()
    notice.configuration = .init()
    renderNavigationItems()
    for child in [webView, progress] as [UIView] {
      child.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(child)
    }
    progress.trackTintColor = .clear
    NSLayoutConstraint.activate([
      webView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
      webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      progress.topAnchor.constraint(equalTo: webView.topAnchor),
      progress.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      progress.trailingAnchor.constraint(equalTo: view.trailingAnchor),
    ])
    observations = [
      webView.observe(\.estimatedProgress, options: [.initial, .new]) { [weak self] wv, _ in
        MainActor.assumeIsolated { self?.renderProgress(wv.estimatedProgress, loading: wv.isLoading) }
      },
      webView.observe(\.isLoading, options: [.new]) { [weak self] wv, _ in
        MainActor.assumeIsolated { self?.renderProgress(wv.estimatedProgress, loading: wv.isLoading) }
      },
    ]
    webView.load(URLRequest(url: url))
  }

  override func viewIsAppearing(_ animated: Bool) {
    super.viewIsAppearing(animated)
    if url != nil, !webViewCreated { mountBrowser() }
    renderNavigationItems()
  }

  func detachFromParentIfNeeded() {
    guard parent != nil else { return }
    willMove(toParent: nil)
    viewIfLoaded?.removeFromSuperview()
    removeFromParent()
  }

  func loadRegeneratedURL(_ nextURL: URL) {
    url = nextURL
    linkStatus = .idle
    if isViewLoaded { webView.load(URLRequest(url: nextURL)) }
  }

  func updateCachedURL(_ nextURL: URL) { url = nextURL }

  func teardown() {
    detachFromParentIfNeeded()
    observations.removeAll()
    if webViewCreated {
      webView.stopLoading()
      webView.navigationDelegate = nil
      webView.uiDelegate = nil
    }
    onRegenerate = nil
    onDisconnect = nil
  }

  private func barItem(symbol: String, labelKey: String, id: String, tint: UIColor? = nil, action: @escaping () -> Void) -> UIBarButtonItem {
    let item = UIBarButtonItem(image: UIImage(systemName: symbol), primaryAction: UIAction { _ in action() })
    if let tint { item.tintColor = tint }
    item.accessibilityLabel = String(localized: String.LocalizationValue(labelKey), bundle: .lody)
    item.accessibilityIdentifier = Self.ownedButtonPrefix + id
    return item
  }

  private func renderNavigationItems() {
    guard url != nil, let item = parent?.navigationItem else { return }
    let preserved = (item.rightBarButtonItems ?? []).filter {
      !($0.accessibilityIdentifier?.hasPrefix(Self.ownedButtonPrefix) ?? false)
    }
    var owned: [UIBarButtonItem] = []
    if onDisconnect != nil {
      var actions = [UIAction(title: String(localized: "session.preview.disconnectRemoteOnly", bundle: .lody),
                              image: UIImage(systemName: "stop.circle")) { [weak self] _ in self?.onDisconnect?(false) }]
      if canStopProcess {
        actions.append(UIAction(title: String(localized: "session.preview.disconnectAndStopProcess", bundle: .lody),
                                image: UIImage(systemName: "power"), attributes: .destructive) { [weak self] _ in self?.onDisconnect?(true) })
      }
      let disconnect = UIBarButtonItem(image: UIImage(systemName: "power"), menu: UIMenu(children: actions))
      disconnect.accessibilityLabel = String(localized: "session.preview.stop", bundle: .lody)
      disconnect.accessibilityIdentifier = "browser-preview-disconnect"
      owned.append(disconnect)
    }
    switch linkStatus {
    case .idle: break
    case .checking, .regenerating:
      let spinner = UIActivityIndicatorView(style: .medium); spinner.startAnimating()
      let button = UIBarButtonItem(customView: spinner)
      let key = linkStatus == .checking ? "session.preview.checking" : "session.preview.regenerating"
      button.accessibilityLabel = String(localized: String.LocalizationValue(key), bundle: .lody)
      button.accessibilityIdentifier = "browser-preview-checking"
      owned.append(button)
    case .needsRegenerate:
      owned.append(barItem(symbol: "arrow.trianglehead.2.clockwise", labelKey: "session.preview.regenerate",
                           id: "regenerate", tint: .tintColor) { [weak self] in self?.onRegenerate?() })
    case .unconfirmed:
      owned.append(barItem(symbol: "exclamationmark.triangle", labelKey: "session.preview.unconfirmed",
                           id: "unconfirmed", tint: .systemOrange) {
        LodyToastOverlay.shared.show(message: String(localized: "session.preview.unconfirmed", bundle: .lody), kind: .neutral)
      })
    }
    let reload = barItem(symbol: "arrow.clockwise", labelKey: "session.preview.reload", id: "reload") { [weak self] in self?.webView.reload() }
    let safari = barItem(symbol: "safari", labelKey: "session.preview.openInSafari", id: "safari") { [weak self] in
      guard let self, let currentPageURL else { return }
      present(SFSafariViewController(url: currentPageURL), animated: true)
    }
    item.rightBarButtonItems = preserved + owned + [safari, reload]
  }

  private func renderProgress(_ value: Double, loading: Bool) {
    progress.setProgress(Float(value), animated: loading)
    progress.isHidden = !loading
  }

  func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
    guard let target = navigationAction.request.url else { return .cancel }
    if ["http", "https", "about", "blob", "data"].contains(target.scheme?.lowercased() ?? "") { return .allow }
    if navigationAction.navigationType == .linkActivated { await UIApplication.shared.open(target) }
    return .cancel
  }

  func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
               for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
    if navigationAction.targetFrame == nil { webView.load(navigationAction.request) }
    return nil
  }
}
