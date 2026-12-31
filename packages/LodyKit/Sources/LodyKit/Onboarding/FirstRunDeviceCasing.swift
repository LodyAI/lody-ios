import LodyDesignSystem
import SwiftUI

struct FirstRunDeviceCasing: View {
  // Shear around the centre of the 360-point illustration, including the screen contents.
  static let projection = CGAffineTransform(a: 1, b: -0.17, c: 0, d: 1, tx: 0, ty: 30.6)

  let radius: CGFloat
  let depth: CGFloat

  var body: some View {
    let outline = RoundedRectangle(cornerRadius: radius, style: .continuous)
    ZStack {
      if depth > 0 {
        outline.fill(LodyColor.bgBase).overlay(outline.stroke(LodyColor.iconSecondary))
          .offset(x: -depth, y: -depth)
      }
      outline.fill(LodyColor.bgBase).overlay(outline.stroke(LodyColor.iconSecondary))
      outline.inset(by: 5).stroke(LodyColor.borderDefault)
    }
  }
}
