import AVFoundation
import UIKit

/// The target Mac's DeviceKit bezel and geometry, in PNG pixels.
struct SimulatorExterior {
  let size: CGSize; let screen: CGRect; let radius: CGFloat
  let buttons: [(id: String, frame: CGRect)]; let image: UIImage?
  static func plain(_ size: CGSize, radius: CGFloat = 0) -> Self {
    Self(size: size, screen: CGRect(origin: .zero, size: size), radius: radius, buttons: [], image: nil)
  }
}

@MainActor final class SimulatorDeviceView: UIView {
  final class DisplayView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
  }

  private(set) var exterior: SimulatorExterior
  let display = DisplayView()
  let seed = UIImageView()
  private let bezel = UIImageView()
  private var buttons: [(UIButton, CGRect)] = []
  var onButton: ((String) -> Void)?
  var canvasSize: CGSize { exterior.size }
  var bodyFrame: CGRect { exterior.image == nil ? display.frame : bounds }
  var bodyCornerRadius: CGFloat {
    let scale = bounds.width / max(exterior.size.width, 1)
    return exterior.image == nil ? display.layer.cornerRadius : (exterior.radius + exterior.screen.minX) * scale
  }

  init(exterior: SimulatorExterior) {
    self.exterior = exterior
    super.init(frame: .zero)
    bezel.isUserInteractionEnabled = false; addSubview(bezel)
    for item in [seed, display] as [UIView] {
      item.clipsToBounds = true; item.layer.cornerCurve = .continuous
      item.isUserInteractionEnabled = false; addSubview(item)
    }
    seed.contentMode = .scaleAspectFill
    display.displayLayer.videoGravity = .resizeAspectFill
    apply(exterior)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// Updates bezel geometry and hardware buttons in-place so the live display layer stays intact.
  func apply(_ next: SimulatorExterior) {
    exterior = next; bezel.image = next.image
    buttons.forEach { $0.0.removeFromSuperview() }
    buttons = next.buttons.map { item in
      let button = UIButton(type: .custom), key = "native.simulator.button.\(item.id)"
      let text = String(localized: String.LocalizationValue(key), bundle: .lody)
      button.accessibilityLabel = text == key ? item.id : text
      button.accessibilityIdentifier = "simulator-button:\(item.id)"
      button.addAction(UIAction { [weak self] _ in self?.onButton?(item.id) }, for: .touchUpInside)
      addSubview(button); return (button, item.frame)
    }
    setNeedsLayout()
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    let s = bounds.width / max(exterior.size.width, 1)
    let scaled = { (r: CGRect) in CGRect(x: r.minX * s, y: r.minY * s, width: r.width * s, height: r.height * s) }
    bezel.frame = bounds
    for item in [seed, display] as [UIView] { item.frame = scaled(exterior.screen); item.layer.cornerRadius = exterior.radius * s }
    for (button, frame) in buttons {
      let t = scaled(frame)
      button.frame = t.insetBy(dx: min(0, (t.width - 44) / 2), dy: min(0, (t.height - 44) / 2))
    }
  }
}
