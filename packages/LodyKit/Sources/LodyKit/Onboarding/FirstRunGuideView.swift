import LodyDesignSystem
import SwiftUI
import UIKit

/// Chats of a workspace with no computer, after "Later": the same pictures, and
/// a way back to the connect page.
@MainActor
final class FirstRunGuideView: UIView {
  private let playback = FirstRunPlayback()
  private var observers: [NSObjectProtocol] = []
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
    observers = [
      NotificationCenter.default.addObserver(forName: Notification.Name("LodyWillPresent"), object: nil, queue: .main) { [weak self] note in
        let container = note.object as? UINavigationController
        // Only a shell page reports closing, which is what lets the pictures go on.
        MainActor.assumeIsolated {
          if container?.viewControllers.first is LodyPageController { self?.covered = true }
        }
      },
      NotificationCenter.default.addObserver(forName: .lodyPageDidClose, object: nil, queue: .main) { [weak self] _ in
        // The closing page is still leaving; look again once it has gone.
        DispatchQueue.main.async { self?.updateCovered() }
      },
    ]
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    observers.forEach(NotificationCenter.default.removeObserver)
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    if window != nil { updateCovered() }
  }

  private func updateCovered() {
    covered = LodyShell.shared.presenter.map { !isDescendant(of: $0.view) } ?? false
  }

  private func update() {
    let plays = visible && !covered
    if playback.visible != plays { playback.visible = plays }
  }
}

@MainActor
func firstRunPrimaryButton(_ title: String, action: @escaping @MainActor () -> Void) -> UIButton {
  var configuration = UIButton.Configuration.lodyProminent(font: LodyTextStyle.bodyEmphasis.uiFont)
  configuration.title = title
  configuration.cornerStyle = .capsule
  configuration.imagePadding = LodySpacing.sm
  let button = UIButton(configuration: configuration, primaryAction: UIAction { _ in
    UIImpactFeedbackGenerator(style: .light).impactOccurred()
    action()
  })
  // The system's disabled fill keeps the white title, which then cannot be read.
  button.configurationUpdateHandler = { button in
    let enabled = button.isEnabled
    let pressed = enabled && button.isHighlighted && !UIAccessibility.isReduceMotionEnabled
    UIView.animate(withDuration: LodyMotion.fast, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut]) {
      button.transform = pressed ? CGAffineTransform(scaleX: 0.985, y: 0.985) : .identity
    }
    button.configuration?.background.backgroundColor = enabled ? nil : LodyUIColor.fillDisabled
    button.configuration?.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
      var attributes = attributes
      attributes.font = LodyTextStyle.bodyEmphasis.uiFont
      attributes.foregroundColor = enabled ? LodyAccent.foregroundColor : LodyUIColor.textTertiary
      return attributes
    }
  }
  button.heightAnchor.constraint(greaterThanOrEqualToConstant: LodySize.controlLg).isActive = true
  return button
}
