import LodyDesignSystem
import UIKit

/// Chats of a workspace with no computer, after "Later". It leaves the pictures and
/// their headings to the connect page, so opening that page shows something new.
@MainActor
func firstRunEmptyChats(connect: @escaping @MainActor () -> Void) -> LodyEmptyConfiguration {
  var configuration = LodyEmptyConfiguration()
  configuration.image = firstRunEmptyChatsImage()
  configuration.text = String(localized: "sessions.placeholder.empty", bundle: .lody)
  configuration.backgroundColor = LodyUIColor.bgBase
  configuration.button = .lodyProminent(font: LodyTextStyle.bodyEmphasis.uiFont)
  configuration.button.title = String(localized: "home.onboarding.pairing.open", bundle: .lody)
  configuration.button.cornerStyle = .capsule
  configuration.button.contentInsets = NSDirectionalEdgeInsets(
    top: LodySpacing.md, leading: LodySpacing.xxl, bottom: LodySpacing.md, trailing: LodySpacing.xxl
  )
  configuration.buttonAction = {
    UIImpactFeedbackGenerator(style: .light).impactOccurred()
    connect()
  }
  return configuration
}
