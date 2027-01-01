import SwiftUI
import UIKit

/// Liquid Glass on iOS 26 and later; the system thin material before it.
@MainActor
enum LodyGlass {
  static func effect(interactive: Bool = false, tint: UIColor? = nil) -> UIVisualEffect {
    guard #available(iOS 26.0, *) else { return UIBlurEffect(style: .systemThinMaterial) }
    let glass = UIGlassEffect(style: .regular)
    glass.isInteractive = interactive
    glass.tintColor = tint
    return glass
  }

  /// Merges neighbouring glass surfaces on iOS 26; earlier systems draw each material alone.
  static func containerEffect(spacing: CGFloat? = nil) -> UIVisualEffect? {
    guard #available(iOS 26.0, *) else { return nil }
    let container = UIGlassContainerEffect()
    if let spacing { container.spacing = spacing }
    return container
  }
}

enum LodyCorners: Equatable {
  case fixed(CGFloat)
  case capsule(maximum: CGFloat? = nil)
  case top(CGFloat)
}

private final class LodyCapsuleCorners: NSObject {
  var observation: NSKeyValueObservation?
}

@MainActor private var capsuleCornersKey: UInt8 = 0

extension UIView {
  /// `cornerConfiguration` on iOS 26; a continuous layer radius (tracking capsules) before it.
  func lodySetCorners(_ corners: LodyCorners) {
    if #available(iOS 26.0, *) {
      switch corners {
      case .fixed(let radius): cornerConfiguration = .corners(radius: .fixed(radius))
      case .capsule(let maximum): cornerConfiguration = maximum.map { .capsule(maximumRadius: $0) } ?? .capsule()
      case .top(let radius):
        let top = UICornerRadius.fixed(radius)
        cornerConfiguration = .corners(topLeftRadius: top, topRightRadius: top, bottomLeftRadius: .fixed(0), bottomRightRadius: .fixed(0))
      }
      return
    }
    layer.cornerCurve = .continuous
    if self is UIVisualEffectView { clipsToBounds = true }
    layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
    objc_setAssociatedObject(self, &capsuleCornersKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    switch corners {
    case .fixed(let radius): layer.cornerRadius = radius
    case .top(let radius):
      layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
      layer.cornerRadius = radius
    case .capsule(let maximum):
      let tracker = LodyCapsuleCorners()
      tracker.observation = layer.observe(\.bounds, options: [.initial, .new]) { layer, _ in
        let radius = min(layer.bounds.width, layer.bounds.height) / 2
        layer.cornerRadius = min(radius, maximum ?? radius)
      }
      objc_setAssociatedObject(self, &capsuleCornersKey, tracker, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }
  }
}

extension UIButton.Configuration {
  /// `glass()` on iOS 26; a gray capsule before it.
  static func lodyGlass() -> UIButton.Configuration {
    if #available(iOS 26.0, *) { return .glass() }
    var configuration = UIButton.Configuration.gray()
    configuration.cornerStyle = .capsule
    return configuration
  }

  /// `prominentGlass()` on iOS 26; a filled capsule before it.
  static func lodyProminentGlass() -> UIButton.Configuration {
    if #available(iOS 26.0, *) { return .prominentGlass() }
    var configuration = UIButton.Configuration.filled()
    configuration.cornerStyle = .capsule
    return configuration
  }
}

extension UIBarButtonItem.Style {
  /// `.prominent` on iOS 26; `.done` before it.
  static var lodyProminent: UIBarButtonItem.Style {
    if #available(iOS 26.0, *) { return .prominent }
    return .done
  }
}

extension View {
  /// `glassEffect` on iOS 26; the thin material in the same shape before it.
  @ViewBuilder
  func lodyGlass(interactive: Bool = false, tint: Color? = nil, in shape: some Shape) -> some View {
    if #available(iOS 26.0, *) {
      glassEffect(.regular.tint(tint).interactive(interactive), in: shape)
    } else {
      background(.thinMaterial, in: shape)
    }
  }

  /// Actions that stay at the bottom while the page scrolls beneath them. The hard edge keeps plain
  /// text actions legible on iOS 26; earlier systems cover the page with `ground`.
  @ViewBuilder
  func lodyBottomBar(ground: Color, @ViewBuilder content: () -> some View) -> some View {
    if #available(iOS 26.0, *) {
      modifier(LodyBottomBar(bar: content()))
    } else {
      safeAreaInset(edge: .bottom) { content().background(ground) }
    }
  }

  /// The glass button style on iOS 26; bordered before it.
  @ViewBuilder
  func lodyGlassButtonStyle() -> some View {
    if #available(iOS 26.0, *) {
      buttonStyle(.glass)
    } else {
      buttonStyle(.bordered)
    }
  }
}

@available(iOS 26.0, *)
private struct LodyBottomBar<Bar: View>: ViewModifier {
  let bar: Bar
  @State private var fits = true

  func body(content: Content) -> some View {
    content
      .safeAreaBar(edge: .bottom) { bar }
      .scrollEdgeEffectStyle(.hard, for: .bottom)
      // The edge draws a line, which a page that never passes under the bar does not need.
      .scrollEdgeEffectHidden(fits, for: .bottom)
      .onScrollGeometryChange(for: Bool.self) { geometry in
        geometry.contentSize.height + geometry.contentInsets.top + geometry.contentInsets.bottom <= geometry.containerSize.height
      } action: { _, now in fits = now }
  }
}

/// The filled primary button, like `UIButton.Configuration.lodyProminent`. `.borderedProminent`
/// always draws white titles, and the Ink tint is near-white in dark mode.
struct LodyProminentButtonStyle: ButtonStyle {
  var minHeight: CGFloat = 44
  var cornerRadius: CGFloat = 10

  func makeBody(configuration: Configuration) -> some View {
    Face(configuration: configuration, minHeight: minHeight, cornerRadius: cornerRadius)
  }

  private struct Face: View {
    @Environment(\.isEnabled) private var isEnabled
    let configuration: Configuration
    let minHeight: CGFloat
    let cornerRadius: CGFloat

    var body: some View {
      configuration.label
        .padding(.horizontal, 14)
        .frame(minHeight: minHeight)
        .foregroundStyle(Color(uiColor: isEnabled ? LodyAccent.foregroundColor : .secondaryLabel))
        .background(
          Color(uiColor: isEnabled ? LodyAccent.color : .tertiarySystemFill),
          in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        )
        .contentShape(Rectangle())
        .opacity(configuration.isPressed ? 0.7 : 1)
    }
  }
}

/// `LodyProminentButtonStyle` for a button that floats above scrolling content. Buttons inside a page
/// or a card stay solid.
struct LodyFloatingProminentButtonStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    if #available(iOS 26.0, *) {
      Face(configuration: configuration)
    } else {
      LodyProminentButtonStyle().makeBody(configuration: configuration)
    }
  }

  @available(iOS 26.0, *)
  private struct Face: View {
    @Environment(\.isEnabled) private var isEnabled
    let configuration: Configuration

    var body: some View {
      configuration.label
        .padding(.horizontal, 20)
        .frame(minHeight: 50)
        .foregroundStyle(Color(uiColor: isEnabled ? LodyAccent.foregroundColor : .secondaryLabel))
        .contentShape(Capsule())
        .glassEffect(isEnabled ? .regular.tint(Color(uiColor: LodyAccent.color)).interactive() : .regular, in: Capsule())
    }
  }
}

/// The quiet partner of `LodyProminentButtonStyle`, with the same height and corners. `.bordered`
/// is a taller capsule on iOS 26.
struct LodySecondaryButtonStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    Face(configuration: configuration)
  }

  private struct Face: View {
    @Environment(\.isEnabled) private var isEnabled
    let configuration: Configuration

    var body: some View {
      configuration.label
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .foregroundStyle(Color(uiColor: isEnabled ? .label : .secondaryLabel))
        .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .contentShape(Rectangle())
        .opacity(configuration.isPressed ? 0.7 : 1)
    }
  }
}

/// `GlassEffectContainer` on iOS 26; the content alone before it.
struct LodyGlassGroup<Content: View>: View {
  var spacing: CGFloat?
  @ViewBuilder var content: Content

  var body: some View {
    if #available(iOS 26.0, *) {
      GlassEffectContainer(spacing: spacing) { content }
    } else {
      content
    }
  }
}
