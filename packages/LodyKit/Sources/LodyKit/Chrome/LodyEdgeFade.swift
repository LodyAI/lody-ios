import UIKit

/// Monotonic page-colour edge fade rendered directly via `CAGradientLayer` (zero `CALayer.mask`
/// offscreen GPU passes while scrolling content underneath).
final class LodyEdgeFade: UIView {
  enum Edge { case top, bottom }

  static let overlap: CGFloat = 20
  static let topExtent: CGFloat = 34
  static let opacity: CGFloat = 0.85
  static let bottomFadeHeight: CGFloat = 60
  static let topFadeHeight: CGFloat = 80
  static let bottomMask = mask(fadeHeight: bottomFadeHeight, solidEdge: .bottom)
  static let topMask = mask(fadeHeight: topFadeHeight, solidEdge: .top)

  private static let gradientSteps = 24
  private static let cosineWeights: [CGFloat] = (0...gradientSteps).map { step in
    let progress = CGFloat(step) / CGFloat(gradientSteps)
    return (1 - cos(.pi * progress)) / 2
  }

  static func mask(fadeHeight: CGFloat, solidEdge: Edge) -> UIImage {
    let steps = gradientSteps
    let colors = (0...steps).map { step -> CGColor in
      let progress = CGFloat(step) / CGFloat(steps)
      return UIColor(white: 0, alpha: (1 - cos(.pi * progress)) / 2).cgColor
    }
    let gradient = CGGradient(colorsSpace: nil, colors: colors as CFArray, locations: nil)!
    let size = CGSize(width: 1, height: fadeHeight + 1)
    let image = UIGraphicsImageRenderer(size: size).image { context in
      UIColor.black.setFill()
      if solidEdge == .bottom {
        context.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: fadeHeight), options: [])
        context.fill(CGRect(x: 0, y: fadeHeight, width: 1, height: 1))
      } else {
        context.cgContext.drawLinearGradient(gradient, start: CGPoint(x: 0, y: size.height), end: CGPoint(x: 0, y: 1), options: [])
        context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
      }
    }
    let caps = solidEdge == .bottom
      ? UIEdgeInsets(top: fadeHeight, left: 0, bottom: 0, right: 0)
      : UIEdgeInsets(top: 0, left: 0, bottom: fadeHeight, right: 0)
    return image.resizableImage(withCapInsets: caps, resizingMode: .stretch)
  }

  var color: UIColor = .lodyBackground {
    didSet {
      guard color != oldValue else { return }
      updateGradientColors()
    }
  }

  var fadeOpacity: CGFloat {
    get { gradientOpacity }
    set {
      guard gradientOpacity != newValue else { return }
      gradientOpacity = newValue
      updateGradientColors()
    }
  }

  private let edge: Edge
  private let fadeHeight: CGFloat
  private var gradientOpacity: CGFloat
  private let gradientLayer = CAGradientLayer()
  private var lastLayoutHeight: CGFloat = -1

  init(edge: Edge = .bottom, mask: UIImage? = nil, opacity: CGFloat = LodyEdgeFade.opacity, fadeHeight: CGFloat? = nil) {
    self.edge = edge
    let defaultFadeHeight = edge == .bottom ? Self.bottomFadeHeight : Self.topFadeHeight
    if let fadeHeight {
      self.fadeHeight = fadeHeight
    } else if let mask {
      let cap = edge == .bottom ? mask.capInsets.top : mask.capInsets.bottom
      self.fadeHeight = cap > 0 ? cap : defaultFadeHeight
    } else {
      self.fadeHeight = defaultFadeHeight
    }
    self.gradientOpacity = opacity
    super.init(frame: .zero)
    isUserInteractionEnabled = false
    backgroundColor = .clear
    gradientLayer.startPoint = CGPoint(x: 0.5, y: 0)
    gradientLayer.endPoint = CGPoint(x: 0.5, y: 1)
    layer.addSublayer(gradientLayer)
    updateGradientColors()
    lodyObserveTraitChanges([.userInterfaceStyle, .accessibilityContrast]) { (view: LodyEdgeFade, _) in
      view.updateGradientColors()
    }
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func layoutSubviews() {
    super.layoutSubviews()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    gradientLayer.frame = bounds
    if abs(bounds.height - lastLayoutHeight) > 0.25 {
      lastLayoutHeight = bounds.height
      updateGradientLocations()
    }
    CATransaction.commit()
  }

  private func updateGradientColors() {
    let resolved = color.resolvedColor(with: traitCollection)
    let weights = Self.cosineWeights
    var cgColors: [CGColor] = []
    cgColors.reserveCapacity(weights.count + 1)
    if edge == .top {
      // Solid top edge [0, solidRatio], then cosine ramp from solidRatio..1 down to transparent.
      cgColors.append(resolved.withAlphaComponent(gradientOpacity).cgColor)
      for weight in weights.reversed() {
        cgColors.append(resolved.withAlphaComponent(gradientOpacity * weight).cgColor)
      }
    } else {
      // Cosine ramp from 0..fadeRatio up to solid, then solid bottom edge [fadeRatio, 1].
      for weight in weights {
        cgColors.append(resolved.withAlphaComponent(gradientOpacity * weight).cgColor)
      }
      cgColors.append(resolved.withAlphaComponent(gradientOpacity).cgColor)
    }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    gradientLayer.colors = cgColors
    CATransaction.commit()
  }

  private func updateGradientLocations() {
    let height = max(1, bounds.height)
    let steps = Self.gradientSteps
    var locations: [NSNumber] = []
    locations.reserveCapacity(steps + 2)
    if edge == .top {
      let solidEnd = max(0, min(1, (height - fadeHeight) / height))
      let tailSpan = 1 - solidEnd
      locations.append(0)
      for step in 0...steps {
        let fraction = CGFloat(step) / CGFloat(steps)
        locations.append(NSNumber(value: Double(solidEnd + tailSpan * fraction)))
      }
    } else {
      let fadeEnd = max(0, min(1, fadeHeight / height))
      for step in 0...steps {
        let fraction = CGFloat(step) / CGFloat(steps)
        locations.append(NSNumber(value: Double(fadeEnd * fraction)))
      }
      locations.append(1)
    }
    gradientLayer.locations = locations
  }
}
