import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Native port of Web SessionPrIcon / MaskedPrCiIcon (sidebar-row-shared.tsx).
/// Lucide base: 14/16, stroke 2.25. Verdict: 10/16, stroke 3, transparent cutout.
public struct LodyPullRequestIcon: View {
  public let status: String
  public let ci: String?
  public var size: CGFloat

  public init(status: String, ci: String? = nil, size: CGFloat = LodyIconSize.sm) {
    self.status = status
    self.ci = ci
    self.size = size
  }

  private var verdict: String {
    switch ci {
    case "s", "pass": "pass"
    case "f", "e", "fail": "fail"
    case "p", "pending": "pending"
    case "x", "expected": "expected"
    default: ""
    }
  }

  private var icon: LodyIcon {
    switch status {
    case "merged": .merge
    case "closed": .pullRequestClosed
    case "draft": .pullRequestDraft
    default: .pullRequest
    }
  }

  private var color: Color {
    switch status {
    case "merged": LodyColor.prMerged
    case "closed": LodyColor.prClosed
    case "draft": LodyColor.prDraft
    default: LodyColor.prOpen
    }
  }

  public var body: some View {
    let unit = size / 16
    ZStack(alignment: .topLeading) {
      icon.image.resizable().renderingMode(.template)
        .foregroundStyle(color).frame(width: 14 * unit, height: 14 * unit)
        .frame(width: size, height: size, alignment: .topLeading)
        .mask {
          Rectangle().overlay(alignment: .topLeading) {
            if !verdict.isEmpty {
              let radius = (verdict == "pending" ? 3.75 : 5) * unit
              Circle().frame(width: radius * 2, height: radius * 2)
                .offset(x: 12 * unit - radius, y: 12 * unit - radius)
                .blendMode(.destinationOut)
            }
          }.compositingGroup()
        }
      Canvas { context, _ in
        let center = CGPoint(x: 12 * unit, y: 12 * unit)
        func circle(_ radius: CGFloat) -> Path {
          Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
        }
        let stroke = StrokeStyle(lineWidth: 3 * 10 / 24 * unit, lineCap: .round, lineJoin: .round)
        switch verdict {
        case "pending": context.fill(circle(2.5 * unit), with: .color(LodyColor.warningDefault))
        case "expected":
          context.stroke(circle(10 * 10 / 24 * unit), with: .color(LodyColor.warningDefault), style: stroke)
          context.stroke(circle(10 / 24 * unit), with: .color(LodyColor.warningDefault), style: stroke)
        case "pass", "fail":
          func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: (7 + x * 10 / 24) * unit, y: (7 + y * 10 / 24) * unit)
          }
          var path = Path()
          if verdict == "pass" {
            path.move(to: point(20, 6)); path.addLine(to: point(9, 17)); path.addLine(to: point(4, 12))
          } else {
            path.move(to: point(18, 6)); path.addLine(to: point(6, 18))
            path.move(to: point(6, 6)); path.addLine(to: point(18, 18))
          }
          context.stroke(path, with: .color(verdict == "pass" ? LodyColor.successDefault : LodyColor.dangerDefault), style: stroke)
        default: break
        }
      }
      // The verdict slot reaches past the 16-unit layout box. Preserve its round edge.
      .frame(width: 18 * unit, height: 18 * unit)
      .frame(width: size, height: size, alignment: .topLeading)
    }
    .frame(width: size, height: size)
    .accessibilityHidden(true)
  }

  #if canImport(UIKit)
  @MainActor
  private struct CacheKey: Hashable {
    let status: String
    let verdict: String
    let sizeTenths: Int
    let dark: Bool
    let scale: Int
  }

  @MainActor
  private static var imageCache: [CacheKey: UIImage] = [:]

  /// Pre-rendered bitmap matching the SwiftUI icon and CI verdict cutout, cached by
  /// (status, verdict, size, appearance, scale) so list rows avoid per-frame offscreen masks.
  @MainActor
  public static func uiImage(
    status: String,
    ci: String? = nil,
    size: CGFloat = LodyIconSize.sm,
    traits: UITraitCollection = .current
  ) -> UIImage {
    let verdict: String
    switch ci {
    case "s", "pass": verdict = "pass"
    case "f", "e", "fail": verdict = "fail"
    case "p", "pending": verdict = "pending"
    case "x", "expected": verdict = "expected"
    default: verdict = ""
    }
    let scale = max(1, Int(round(traits.displayScale > 0 ? traits.displayScale : UIScreen.main.scale)))
    let key = CacheKey(
      status: status,
      verdict: verdict,
      sizeTenths: Int(round(size * 10)),
      dark: traits.userInterfaceStyle == .dark,
      scale: scale
    )
    if let cached = imageCache[key] { return cached }

    let icon: LodyIcon
    let baseColor: UIColor
    switch status {
    case "merged":
      icon = .merge
      baseColor = LodyUIColor.prMerged
    case "closed":
      icon = .pullRequestClosed
      baseColor = LodyUIColor.prClosed
    case "draft":
      icon = .pullRequestDraft
      baseColor = LodyUIColor.prDraft
    default:
      icon = .pullRequest
      baseColor = LodyUIColor.prOpen
    }

    let unit = size / 16
    let canvasSize = CGSize(width: ceil(18 * unit), height: ceil(18 * unit))
    let format = UIGraphicsImageRendererFormat()
    format.scale = CGFloat(scale)
    format.opaque = false

    let rendered = UIGraphicsImageRenderer(size: canvasSize, format: format).image { rendererContext in
      let cg = rendererContext.cgContext
      let resolvedBase = baseColor.resolvedColor(with: traits)
      if let symbol = icon.uiImage?.withTintColor(resolvedBase, renderingMode: .alwaysOriginal) {
        symbol.draw(in: CGRect(x: 0, y: 0, width: 14 * unit, height: 14 * unit))
      }

      if !verdict.isEmpty {
        let cutoutRadius = (verdict == "pending" ? 3.75 : 5) * unit
        let cutoutRect = CGRect(
          x: 12 * unit - cutoutRadius,
          y: 12 * unit - cutoutRadius,
          width: cutoutRadius * 2,
          height: cutoutRadius * 2
        )
        cg.saveGState()
        cg.setBlendMode(.clear)
        cg.fillEllipse(in: cutoutRect)
        cg.restoreGState()

        let center = CGPoint(x: 12 * unit, y: 12 * unit)
        let strokeWidth = 3 * 10 / 24 * unit
        cg.setLineWidth(strokeWidth)
        cg.setLineCap(.round)
        cg.setLineJoin(.round)

        switch verdict {
        case "pending":
          let radius = 2.5 * unit
          LodyUIColor.warningDefault.resolvedColor(with: traits).setFill()
          cg.fillEllipse(in: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
        case "expected":
          LodyUIColor.warningDefault.resolvedColor(with: traits).setStroke()
          let outer = 10 * 10 / 24 * unit
          let inner = 10 / 24 * unit
          cg.strokeEllipse(in: CGRect(x: center.x - outer, y: center.y - outer, width: outer * 2, height: outer * 2))
          cg.strokeEllipse(in: CGRect(x: center.x - inner, y: center.y - inner, width: inner * 2, height: inner * 2))
        case "pass", "fail":
          let strokeColor = (verdict == "pass" ? LodyUIColor.successDefault : LodyUIColor.dangerDefault).resolvedColor(with: traits)
          strokeColor.setStroke()
          func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: (7 + x * 10 / 24) * unit, y: (7 + y * 10 / 24) * unit)
          }
          if verdict == "pass" {
            cg.move(to: pt(20, 6))
            cg.addLine(to: pt(9, 17))
            cg.addLine(to: pt(4, 12))
          } else {
            cg.move(to: pt(18, 6))
            cg.addLine(to: pt(6, 18))
            cg.move(to: pt(6, 6))
            cg.addLine(to: pt(18, 18))
          }
          cg.strokePath()
        default:
          break
        }
      }
    }.withRenderingMode(.alwaysOriginal)

    imageCache[key] = rendered
    return rendered
  }
  #endif
}
