import LodyCore
import LodyDesignSystem
import SwiftUI
import UIKit

/// Waits for the first computer of a workspace that has none: what Lody does,
/// the download link to send to that computer, and how to sign in there. It asks
/// for no pairing, because a computer signed in to the same account registers itself.
@MainActor
final class FirstRunConnectController: UIViewController {
  /// ID of the first online computer, or nil when the page closed without one.
  var finished: ((String?) -> Void)?
  private let source: SessionSource
  private let scope: String
  private let observers = NotificationObservers()
  private var onScreen = false
  private var done = false

  private let playback = FirstRunPlayback()
  private let waiting = UILabel()
  private lazy var later = firstRunGlassButton(String(localized: "home.status.later", bundle: .lody)) { [weak self] in self?.finish(nil) }
  private let spinner = UIHostingConfiguration {
    LodyWorkingGrid(size: LodyIconSize.sm, color: LodyColor.textSecondary)
  }.margins(.all, 0).makeContentView()
  private let check = UIImageView(image: LodyIcon.stateDone.uiImage?
    .preparingThumbnail(of: CGSize(width: LodyIconSize.sm, height: LodyIconSize.sm))?.withRenderingMode(.alwaysTemplate))

  init(source: SessionSource) {
    self.source = source
    scope = source.state.key
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = LodyUIColor.bgBase
    view.accessibilityIdentifier = "first-run-connect"
    buildLayout()
    for name in source.changes { observers.observe(name) { [weak self] in self?.reconcile() } }
    observers.add(NotificationCenter.default.addObserver(forName: Notification.Name("LodyWillPresent"), object: nil, queue: .main) { [weak self] note in
      let container = note.object as? UINavigationController
      // Only a shell page reports closing, which is what lets the pictures go on.
      MainActor.assumeIsolated {
        if container?.viewControllers.first is LodyPageController { self?.playback.visible = false }
      }
    })
    observers.observe(.lodyPageDidClose) { [weak self] in
      // The closing page is still leaving; look again once it has gone.
      DispatchQueue.main.async { self?.reconcile() }
    }
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    onScreen = true
    reconcile()
  }

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    onScreen = false
    playback.visible = false
  }

  /// The first computer that is both registered in the workspace and online.
  static func connectedMachineId(_ state: SessionListState) -> String? {
    state.catalog.machineIds.first(where: state.presence.onlineMachineIds.contains)
  }

  /// How to sign in on the computer so that it joins this account.
  static func signInHint(email: String, method: NativeLastLoginMethod?) -> String {
    let providers: [NativeLastLoginMethod: String] = [.github: "GitHub", .google: "Google", .apple: "Apple", .discord: "Discord"]
    // A relay address is Apple's, and nobody recognizes theirs.
    if email.lowercased().hasSuffix("@privaterelay.appleid.com") {
      return String.localizedStringWithFormat(String(localized: "firstRun.connect.signInWith", bundle: .lody), "Apple")
    }
    guard let method, let provider = providers[method] else {
      return String.localizedStringWithFormat(String(localized: "firstRun.connect.signInAs", bundle: .lody), email)
    }
    return String.localizedStringWithFormat(String(localized: "firstRun.connect.signInWithAs", bundle: .lody), provider, email)
  }

  private func reconcile() {
    guard !done else { return }
    let state = source.state
    guard state.key == scope else { finish(nil); return }
    guard onScreen, !covered else { return }
    if !playback.visible { playback.visible = true }
    // A shared draft sent from above this page already started the first session.
    if !state.catalog.sessions.isEmpty { finish(nil) }
    else if let id = Self.connectedMachineId(state) { finish(id) }
  }

  /// Closing this page also closes what is above it, such as a shared draft being edited.
  private var covered: Bool {
    presentedViewController.map { !($0 is UIActivityViewController) } ?? false
  }

  private func finish(_ machineId: String?) {
    guard !done else { return }
    done = true
    finished?(machineId)
  }

  func showConnected(_ message: String) {
    view.isUserInteractionEnabled = false
    playback.visible = false
    later.isHidden = true
    spinner.isHidden = true
    check.isHidden = false
    // A swap to the sign-in hint may still be running.
    waiting.layer.removeAllAnimations()
    waiting.alpha = 1
    waiting.transform = .identity
    waiting.accessibilityIdentifier = "first-run-connect-connected"
    waiting.text = message
    waiting.textColor = LodyUIColor.textPrimary
    if !UIAccessibility.isReduceMotionEnabled {
      check.transform = CGAffineTransform(scaleX: 0.75, y: 0.75)
      UIView.animate(withDuration: LodyMotion.fast, delay: 0, options: .curveEaseOut) { self.check.transform = .identity }
    }
    UIAccessibility.post(notification: .announcement, argument: message)
    UINotificationFeedbackGenerator().notificationOccurred(.success)
  }

  // MARK: Layout

  private func buildLayout() {
    spinner.isAccessibilityElement = false
    spinner.accessibilityElementsHidden = true
    spinner.setContentHuggingPriority(.required, for: .horizontal)
    check.isHidden = true
    check.tintColor = LodyUIColor.stateDone
    check.setContentHuggingPriority(.required, for: .horizontal)
    waiting.text = String(localized: "home.onboarding.pairing.waiting", bundle: .lody)
    waiting.numberOfLines = 0
    waiting.font = LodyTextStyle.bodySmall.uiFont
    waiting.adjustsFontForContentSizeCategory = true
    waiting.textColor = LodyUIColor.textSecondary
    waiting.accessibilityIdentifier = "first-run-connect-waiting"
    later.accessibilityIdentifier = "first-run-connect-later"
    let bar = UIStackView(arrangedSubviews: [spinner, check, waiting, later])
    bar.alignment = .center
    bar.spacing = LodySpacing.sm

    let carousel = FirstRunCarousel(playback: playback)

    let link = UIHostingConfiguration {
      FirstRunCopyLink { [weak self] in self?.showSignIn() }
    }.margins(.all, 0).makeContentView()

    let share = firstRunPrimaryButton(String(localized: "firstRun.connect.share", bundle: .lody)) { [weak self] in self?.shareLink() }
    share.accessibilityIdentifier = "first-run-connect-share"
    shareButton = share

    for child in [bar, carousel, link, share] {
      child.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(child)
    }
    // The pictures take the room that is left, so the lines around them stay as low as their text.
    let restingBottom = share.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -LodySpacing.sm)
    restingBottom.priority = .defaultHigh
    // An iPad sheet has no top safe area to keep Later off its edge.
    let restingTop = bar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor)
    restingTop.priority = .defaultHigh
    let lines = [bar, link].map { $0.heightAnchor.constraint(equalToConstant: 0) }
    lines.forEach { $0.priority = .defaultLow + 1 }
    let edge = LodySpacing.xxl
    NSLayoutConstraint.activate(lines + [
      restingTop,
      bar.topAnchor.constraint(greaterThanOrEqualTo: view.topAnchor, constant: LodySpacing.lg),
      bar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: edge),
      bar.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -LodySpacing.lg),
      bar.heightAnchor.constraint(greaterThanOrEqualToConstant: LodySize.touchTarget),
      carousel.topAnchor.constraint(equalTo: bar.bottomAnchor),
      carousel.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      carousel.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      link.topAnchor.constraint(equalTo: carousel.bottomAnchor, constant: LodySpacing.xs),
      link.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: edge),
      link.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -edge),
      link.heightAnchor.constraint(greaterThanOrEqualToConstant: LodySize.touchTarget),
      share.topAnchor.constraint(equalTo: link.bottomAnchor, constant: LodySpacing.lg),
      share.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: edge),
      share.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -edge),
      share.bottomAnchor.constraint(lessThanOrEqualTo: view.bottomAnchor, constant: -edge),
      restingBottom,
    ])
  }

  private weak var shareButton: UIButton?

  // MARK: Actions

  private func shareLink() {
    guard let url = URL(string: String(localized: "home.onboarding.downloadUrl", bundle: .lody)) else { return }
    let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
    // An iPad needs the anchor, also in a narrow window that may widen while the sheet is open.
    // On an iPhone it would grow the sheet out of the button instead of the bottom edge.
    if traitCollection.userInterfaceIdiom == .pad || view.window?.traitCollection.horizontalSizeClass == .regular {
      sheet.popoverPresentationController?.sourceView = shareButton
    }
    onScreen = false
    playback.visible = false
    sheet.completionWithItemsHandler = { [weak self] _, completed, _, _ in
      self?.onScreen = true
      self?.reconcile()
      if completed { self?.showSignIn() }
    }
    present(sheet, animated: true)
  }

  /// Replace the waiting message, never the action someone might need to repeat.
  private func showSignIn() {
    let hint = Self.signInHint(email: source.state.accountEmail, method: .read())
    guard !done, waiting.text != hint else { return }
    // The same swap as the copied link: the old line leaves before the new one arrives.
    let shift: CGFloat = UIAccessibility.isReduceMotionEnabled ? 0 : 4
    UIView.animate(withDuration: 0.15, delay: 0, options: .curveEaseInOut) {
      self.waiting.alpha = 0
      self.waiting.transform = CGAffineTransform(translationX: 0, y: -shift)
    } completion: { _ in
      guard !self.done else { return }
      self.waiting.text = hint
      self.waiting.accessibilityIdentifier = "first-run-connect-sign-in"
      self.waiting.transform = CGAffineTransform(translationX: 0, y: shift)
      UIView.animate(withDuration: 0.15, delay: 0, options: .curveEaseInOut) {
        self.waiting.alpha = 1
        self.waiting.transform = .identity
      }
    }
    UIAccessibility.post(notification: .announcement, argument: hint)
  }
}
