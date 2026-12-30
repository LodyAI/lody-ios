import LodyDesignSystem
import UIKit

/// Explains session alerts before iOS asks, once, after the first message is on
/// its way. Before that there is nothing to be notified about.
@MainActor
final class NotificationOfferController: UIViewController {
  private static let offeredKey = "lody.notifications.offered"
  private static var scheduled = false

  static func offerAfterSend(_ defaults: UserDefaults = .standard) {
    guard PushNotifications.hasAppBundle, !LodyUIVerify.enabled, !LodyUIVerify.offline, !scheduled, !defaults.bool(forKey: offeredKey) else { return }
    scheduled = true
    PushNotifications.shared.status { status in
      guard status["permission"] as? String == "notDetermined" else { scheduled = false; return }
      Task { @MainActor in
        // Let the message land in its conversation first.
        try? await Task.sleep(for: .seconds(1.7))
        scheduled = false
        // Something else is open: ask after a later message instead.
        guard let presenter = LodyShell.shared.presenter, presenter.presentingViewController == nil,
              UIApplication.shared.applicationState == .active else { return }
        defaults.set(true, forKey: offeredKey)
        presenter.view.endEditing(true)
        present()
      }
    }
  }

  static func present() {
    // A share of the screen would cut off "Not now" on a small phone; the largest text needs the full sheet.
    let screen = LodyShell.shared.presenter?.view
    let large = screen?.traitCollection.preferredContentSizeCategory.isAccessibilityCategory == true
    // On an iPad the form sheet takes `size`, and a detent would be a share of that.
    let sized = screen?.traitCollection.horizontalSizeClass == .regular
    let offer = NotificationOfferController()
    let detent = large || sized ? 1 : min(1, offer.height(width: screen?.bounds.width ?? 0) / max(1, (screen?.bounds.height ?? 0) - 60))
    LodyShell.shared.presentNative(offer, title: "", detents: [detent], headerShown: false,
                                   size: CGSize(width: 420, height: 310))
  }

  private let column = UIStackView()

  private func height(width: CGFloat) -> CGFloat {
    loadViewIfNeeded()
    let room = CGSize(width: width - LodyLayout.listEdgeX * 2 - LodySpacing.lg, height: 0)
    return LodySpacing.xxxl + LodySpacing.xxl
      + column.systemLayoutSizeFitting(room, withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel).height
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.accessibilityIdentifier = "notification-offer"
    let badge = UIView()
    badge.backgroundColor = LodyUIColor.fillTertiary
    badge.layer.cornerRadius = 26
    let bell = UIImageView(image: LodyIcon.bell.uiImage?.withRenderingMode(.alwaysTemplate))
    bell.tintColor = LodyUIColor.iconPrimary
    bell.contentMode = .scaleAspectFit
    bell.translatesAutoresizingMaskIntoConstraints = false
    badge.addSubview(bell)
    let title = label(String(localized: "firstRun.notifications.title", bundle: .lody), .title, LodyUIColor.textPrimary)
    title.accessibilityTraits = .header
    let body = label(String(localized: "firstRun.notifications.body", bundle: .lody), .body, LodyUIColor.textSecondary)
    let turnOn = firstRunPrimaryButton(String(localized: "notifications.permission.turnOn", bundle: .lody)) { [weak self] in
      PushNotifications.shared.request { _ in self.map { LodyShell.shared.close(from: $0) } }
    }
    turnOn.accessibilityIdentifier = "notification-offer-turn-on"
    var plain = UIButton.Configuration.plain()
    plain.attributedTitle = AttributedString(
      String(localized: "firstRun.notifications.notNow", bundle: .lody),
      attributes: AttributeContainer([.font: LodyTextStyle.body.uiFont])
    )
    plain.baseForegroundColor = LodyUIColor.textPrimary
    let notNow = UIButton(configuration: plain, primaryAction: UIAction { [weak self] _ in LodyShell.shared.close(from: self) })
    notNow.accessibilityIdentifier = "notification-offer-not-now"

    [badge, title, body, turnOn, notNow].forEach(column.addArrangedSubview)
    column.axis = .vertical
    column.alignment = .center
    column.spacing = LodySpacing.sm
    column.setCustomSpacing(LodySpacing.lg, after: badge)
    column.setCustomSpacing(LodySpacing.xxl, after: body)
    column.setCustomSpacing(LodySpacing.xs, after: turnOn)
    column.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(column)
    let edge = LodyLayout.listEdgeX
    NSLayoutConstraint.activate([
      badge.widthAnchor.constraint(equalToConstant: 52), badge.heightAnchor.constraint(equalToConstant: 52),
      bell.widthAnchor.constraint(equalToConstant: LodyIconSize.lg), bell.heightAnchor.constraint(equalToConstant: LodyIconSize.lg),
      bell.centerXAnchor.constraint(equalTo: badge.centerXAnchor), bell.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
      // Narrower than the button, so the last word does not wrap alone.
      body.widthAnchor.constraint(lessThanOrEqualToConstant: 310),
      turnOn.widthAnchor.constraint(equalTo: column.widthAnchor),
      notNow.heightAnchor.constraint(greaterThanOrEqualToConstant: LodySize.touchTarget),
      column.topAnchor.constraint(equalTo: view.topAnchor, constant: LodySpacing.xxxl),
      column.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: edge),
      column.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -edge),
    ])
  }

  private func label(_ text: String, _ style: LodyTextStyle, _ color: UIColor) -> UILabel {
    let label = UILabel()
    label.font = style.uiFont
    label.textColor = color
    label.attributedText = firstRunText(text, style, alignment: .center)
    label.numberOfLines = 0
    label.adjustsFontForContentSizeCategory = true
    return label
  }
}
