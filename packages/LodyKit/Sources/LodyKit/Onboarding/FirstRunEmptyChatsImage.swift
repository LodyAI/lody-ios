import UIKit

/// Two blank messages, drawn like the devices on the connect page: a face, a thin body behind it
/// and the same shear. A template, so the empty state tints it for light and dark.
@MainActor
func firstRunEmptyChatsImage() -> UIImage {
  let size = CGSize(width: 176, height: 138)
  return UIGraphicsImageRenderer(size: size).image { renderer in
    let context = renderer.cgContext
    let projection = FirstRunDeviceCasing.projection
    // Shear around the middle of this smaller picture.
    context.concatenate(CGAffineTransform(a: projection.a, b: projection.b, c: projection.c, d: projection.d,
                                          tx: 0, ty: -projection.b * size.width / 2))

    // One side runs straight down into a tail, as in the Chats tab icon.
    func outline(_ box: CGRect, tailOnLeft: Bool) -> UIBezierPath {
      let radius: CGFloat = 18
      let tip = CGPoint(x: box.minX, y: box.maxY + 14)
      let path = UIBezierPath()
      path.move(to: CGPoint(x: tip.x, y: tip.y - 5))
      path.addLine(to: CGPoint(x: box.minX, y: box.minY + radius))
      path.addArc(withCenter: CGPoint(x: box.minX + radius, y: box.minY + radius), radius: radius, startAngle: .pi, endAngle: .pi * 1.5, clockwise: true)
      path.addArc(withCenter: CGPoint(x: box.maxX - radius, y: box.minY + radius), radius: radius, startAngle: .pi * 1.5, endAngle: 0, clockwise: true)
      path.addArc(withCenter: CGPoint(x: box.maxX - radius, y: box.maxY - radius), radius: radius, startAngle: 0, endAngle: .pi / 2, clockwise: true)
      path.addLine(to: CGPoint(x: box.minX + 18, y: box.maxY))
      path.addLine(to: CGPoint(x: tip.x + 4.5, y: tip.y - 3.5))
      path.addQuadCurve(to: CGPoint(x: tip.x, y: tip.y - 5), controlPoint: tip)
      path.close()
      path.lineJoinStyle = .round
      if !tailOnLeft { path.apply(CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: box.minX + box.maxX, ty: 0)) }
      return path
    }

    func bubble(_ box: CGRect, tailOnLeft: Bool) {
      let depth: CGFloat = 4
      for offset in [-depth, 0] {
        let face = outline(box.offsetBy(dx: offset, dy: offset), tailOnLeft: tailOnLeft)
        // Each face hides the lines behind it.
        face.fill(with: .clear, alpha: 1)
        UIColor.black.setStroke()
        face.stroke()
      }
      UIColor.black.withAlphaComponent(0.35).setStroke()
      UIBezierPath(roundedRect: box.insetBy(dx: 5, dy: 5), cornerRadius: 13).stroke()
    }

    bubble(CGRect(x: 62, y: 18, width: 104, height: 62), tailOnLeft: false)
    bubble(CGRect(x: 12, y: 58, width: 92, height: 54), tailOnLeft: true)
  }.withRenderingMode(.alwaysTemplate)
}
