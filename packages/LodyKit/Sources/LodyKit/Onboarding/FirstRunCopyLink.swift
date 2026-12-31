import LodyDesignSystem
import SwiftUI
import UIKit

/// The download address. A tap copies it and swaps the line to "Copied" and back.
struct FirstRunCopyLink: View {
  /// Called once the line shows the address again.
  let finished: @MainActor () -> Void
  @State private var copied = false
  @State private var copies = 0
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var url: String { FirstRunCarousel.text("home.onboarding.downloadUrl") }

  var body: some View {
    Button(action: copy) {
      ZStack {
        if copied {
          HStack(spacing: LodySpacing.sm) {
            icon(.check)
            Text(FirstRunCarousel.text("home.onboarding.copied"))
          }
          .transition(swap)
        } else {
          HStack(spacing: LodySpacing.sm) {
            Text(url.replacingOccurrences(of: "https://", with: ""))
            icon(.copy)
          }
          .transition(swap)
        }
      }
      .lodyTextStyle(.bodyEmphasis)
      .foregroundStyle(LodyColor.textPrimary)
      .padding(.horizontal, LodySpacing.md)
      .frame(minHeight: LodySize.touchTarget)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel(FirstRunCarousel.text("home.onboarding.copyDownload"))
    .accessibilityIdentifier("first-run-connect-copy")
    .frame(maxWidth: .infinity)
    .task(id: copies) {
      guard copies > 0 else { return }
      do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
      withAnimation { copied = false }
      finished()
    }
  }

  /// The old line leaves upward before the new one rises into its place, so they never overlap.
  private var swap: AnyTransition {
    guard !reduceMotion else { return .opacity.animation(.easeOut(duration: LodyMotion.fast)) }
    let leave = Animation.easeInOut(duration: 0.15)
    return .asymmetric(
      insertion: .modifier(active: FirstRunSwapPhase(y: 4, hidden: true), identity: FirstRunSwapPhase(y: 0, hidden: false))
        .animation(leave.delay(0.15)),
      removal: .modifier(active: FirstRunSwapPhase(y: -4, hidden: true), identity: FirstRunSwapPhase(y: 0, hidden: false))
        .animation(leave)
    )
  }

  @ViewBuilder
  private func icon(_ icon: LodyIcon) -> some View {
    if let image = icon.uiImage {
      Image(uiImage: image).renderingMode(.template).resizable().scaledToFit()
        .frame(width: LodyIconSize.sm, height: LodyIconSize.sm)
        .foregroundStyle(LodyColor.iconSecondary)
    }
  }

  private func copy() {
    UIPasteboard.general.string = url
    UINotificationFeedbackGenerator().notificationOccurred(.success)
    UIAccessibility.post(notification: .announcement, argument: FirstRunCarousel.text("home.onboarding.copied"))
    withAnimation { copied = true }
    copies += 1
  }
}

private struct FirstRunSwapPhase: ViewModifier {
  let y: CGFloat
  let hidden: Bool

  func body(content: Content) -> some View {
    content.blur(radius: hidden ? 2 : 0).opacity(hidden ? 0 : 1).offset(y: y)
  }
}
