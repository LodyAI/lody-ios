import UIKit

/// Monotonic page-colour edge fade rendered directly via `CAGradientLayer` (`layerClass`) with
/// zero `CALayer.mask` offscreen GPU passes while content scrolls underneath.
final class LodyEdgeFade: UIView {
  enum Edge { case top, bottom, leading, trailing }
  enum Curve { case cosine, linear }

  override class var layerClass: AnyClass { CAGradientLayer.self }

  static let overlap: CGFloat = 20
  static let topExtent: CGFloat = 34
  static let opacity: CGFloat = 0.85
  static let bottomFadeHeight: CGFloat = 60
  static let topFadeHeight: CGFloat = 80

  private static let gradientSteps = 24
  private static let cosineWeights: [CGFloat] = (0...gradientSteps).map { step in
    let progress = CGFloat(step) / CGFloat(gradientSteps)
    return (1 - cos(.pi * progress)) / 2
  }

  private var gradientLayer: CAGradientLayer { layer as! CAGradientLayer }

  var color: UIColor {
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
  private let curve: Curve
  private let fadeHeight: CGFloat
  private var gradientOpacity: CGFloat
  private var lastLayoutExtent: CGFloat = -1

  private var isHorizontal: Bool { edge == .leading || edge == .trailing }
  private var isLeadingEdge: Bool { edge == .top || edge == .leading }

  init(
    edge: Edge = .bottom,
    color: UIColor = .lodyBackground,
    opacity: CGFloat = LodyEdgeFade.opacity,
    fadeHeight: CGFloat? = nil,
    curve: Curve = .cosine
  ) {
    self.edge = edge
    self.color = color
    self.curve = curve
    self.fadeHeight = fadeHeight ?? (edge == .bottom ? Self.bottomFadeHeight : Self.topFadeHeight)
    self.gradientOpacity = opacity
    super.init(frame: .zero)
    isUserInteractionEnabled = false
    backgroundColor = .clear
    if edge == .leading || edge == .trailing {
      gradientLayer.startPoint = CGPoint(x: 0, y: 0.5)
      gradientLayer.endPoint = CGPoint(x: 1, y: 0.5)
    } else {
      gradientLayer.startPoint = CGPoint(x: 0.5, y: 0)
      gradientLayer.endPoint = CGPoint(x: 0.5, y: 1)
    }
    updateGradientColors()
    lodyObserveTraitChanges([.userInterfaceStyle, .accessibilityContrast]) { (view: LodyEdgeFade, _) in
      view.updateGradientColors()
    }
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func layoutSubviews() {
    super.layoutSubviews()
    let extent = isHorizontal ? bounds.width : bounds.height
    guard abs(extent - lastLayoutExtent) > 0.25 else { return }
    lastLayoutExtent = extent
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    updateGradientLocations()
    CATransaction.commit()
  }

  private func updateGradientColors() {
    let resolved = color.resolvedColor(with: traitCollection)
    let cgColors: [CGColor]
    switch curve {
    case .linear:
      let solid = resolved.withAlphaComponent(gradientOpacity).cgColor
      let clear = resolved.withAlphaComponent(0).cgColor
      cgColors = isLeadingEdge ? [solid, solid, clear] : [clear, solid, solid]
    case .cosine:
      let weights = Self.cosineWeights
      var stops: [CGColor] = []
      stops.reserveCapacity(weights.count + 1)
      if isLeadingEdge {
        stops.append(resolved.withAlphaComponent(gradientOpacity).cgColor)
        for weight in weights.reversed() {
          stops.append(resolved.withAlphaComponent(gradientOpacity * weight).cgColor)
        }
      } else {
        for weight in weights {
          stops.append(resolved.withAlphaComponent(gradientOpacity * weight).cgColor)
        }
        stops.append(resolved.withAlphaComponent(gradientOpacity).cgColor)
      }
      cgColors = stops
    }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    gradientLayer.colors = cgColors
    CATransaction.commit()
  }

  private func updateGradientLocations() {
    let extent = max(1, isHorizontal ? bounds.width : bounds.height)
    switch curve {
    case .linear:
      if isLeadingEdge {
        let stop = Double(max(0, min(1, (extent - fadeHeight) / extent)))
        gradientLayer.locations = [0, NSNumber(value: stop), 1]
      } else {
        let stop = Double(max(0, min(1, fadeHeight / extent)))
        gradientLayer.locations = [0, NSNumber(value: stop), 1]
      }
    case .cosine:
      let steps = Self.gradientSteps
      var locations: [NSNumber] = []
      locations.reserveCapacity(steps + 2)
      if isLeadingEdge {
        let solidEnd = max(0, min(1, (extent - fadeHeight) / extent))
        let tailSpan = 1 - solidEnd
        locations.append(0)
        for step in 0...steps {
          let fraction = CGFloat(step) / CGFloat(steps)
          locations.append(NSNumber(value: Double(solidEnd + tailSpan * fraction)))
        }
      } else {
        let fadeEnd = max(0, min(1, fadeHeight / extent))
        for step in 0...steps {
          let fraction = CGFloat(step) / CGFloat(steps)
          locations.append(NSNumber(value: Double(fadeEnd * fraction)))
        }
        locations.append(1)
      }
      gradientLayer.locations = locations
    }
  }
}
