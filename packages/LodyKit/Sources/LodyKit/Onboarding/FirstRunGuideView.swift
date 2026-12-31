import LodyDesignSystem
import UIKit

/// Chats of a workspace with no computer, after "Later": the same pictures, and
/// a way back to the connect page.
@MainActor
final class FirstRunGuideView: UIView {
  private let playback = FirstRunPlayback()
  private let observers = NotificationObservers()
  /// Whether the page that holds the guide is on screen.
  var visible = false { didSet { update() } }
  private var covered = false { didSet { update() } }

  init(frame: CGRect, connect: @escaping @MainActor () -> Void) {
    super.init(frame: frame)
    backgroundColor = LodyUIColor.bgBase
    accessibilityIdentifier = "first-run-guide"
    let carousel = FirstRunCarousel(playback: playback)
    let button = firstRunPrimaryButton(String(localized: "home.onboarding.pairing.open", bundle: .lody), action: connect)
    button.accessibilityIdentifier = "first-run-guide-connect"
    for child in [carousel, button] {
      child.translatesAutoresizingMaskIntoConstraints = false
      addSubview(child)
    }
    NSLayoutConstraint.activate([
      carousel.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor),
      carousel.leadingAnchor.constraint(equalTo: leadingAnchor),
      carousel.trailingAnchor.constraint(equalTo: trailingAnchor),
      button.topAnchor.constraint(equalTo: carousel.bottomAnchor, constant: LodySpacing.md),
      button.leadingAnchor.constraint(equalTo: leadingAnchor, constant: LodySpacing.xxl),
      button.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -LodySpacing.xxl),
      button.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -LodySpacing.lg),
    ])
    observers.add(NotificationCenter.default.addObserver(forName: Notification.Name("LodyWillPresent"), object: nil, queue: .main) { [weak self] note in
      let container = note.object as? UINavigationController
      // Only a shell page reports closing, which is what lets the pictures go on.
      MainActor.assumeIsolated {
        if container?.viewControllers.first is LodyPageController { self?.covered = true }
      }
    })
    observers.observe(.lodyPageDidClose) { [weak self] in
      // The closing page is still leaving; look again once it has gone.
      DispatchQueue.main.async { self?.updateCovered() }
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    if window != nil { updateCovered() }
  }

  private func updateCovered() {
    // Anything but a shell page would leave the pictures paused, because it never reports closing.
    guard let top = LodyShell.shared.presenter as? UINavigationController,
          top.viewControllers.first is LodyPageController else { covered = false; return }
    covered = !isDescendant(of: top.view)
  }

  private func update() {
    let plays = visible && !covered
    if playback.visible != plays { playback.visible = plays }
  }
}
