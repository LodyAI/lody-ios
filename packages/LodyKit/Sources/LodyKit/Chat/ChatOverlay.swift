import ChatKit
import UIKit

final class ChatOverlay: UIView {
  enum Slot: Equatable {
    case idle
    case connecting
    case progress(String)
  }

  static let controlSize: CGFloat = 44
  static let visualSize: CGFloat = 30
  static let tasksProcessStartID = "__tasks__"

  static func slot(connection: String, liveStatus: String? = nil) -> Slot {
    switch connection {
    case "connecting", "paused":
      if let liveStatus, !liveStatus.isEmpty { .progress(liveStatus) } else { .connecting }
    default: .idle
    }
  }

  var slot = Slot.idle {
    didSet {
      guard oldValue != slot else { return }
      apply()
    }
  }
  var scrollVisible = false {
    didSet {
      guard oldValue != scrollVisible else { return }
      apply()
    }
  }
  var working = false {
    didSet {
      guard oldValue != working else { return }
      scrollButton.accessibilityValue = working
        ? String(localized: "native.chat.transcript.status.running", bundle: .lody) : nil
      updateWorkingRing()
    }
  }
  /// The composer has grown up to the page header: no room above it for the controls.
  var crowded = false {
    didSet {
      guard oldValue != crowded else { return }
      apply()
    }
  }
  var onScrollToBottom: (() -> Void)?

  private let statusSurface = CKGlassSurface(interactive: false)
  private let scrollHost = UIView()
  private let scrollSurface = CKGlassSurface(interactive: true)
  private let statusButton = UIButton(type: .system)
  private let scrollButton = UIButton(type: .system)
  private let workingRing = CAShapeLayer()

  override init(frame: CGRect) {
    super.init(frame: frame)
    isHidden = true
    isUserInteractionEnabled = false
    statusSurface.lodySetCorners(.capsule())
    scrollSurface.lodySetCorners(.capsule())
    scrollHost.isUserInteractionEnabled = false
    addSubview(statusSurface)
    addSubview(scrollHost)
    scrollHost.addSubview(scrollSurface)
    for surface in [statusSurface, scrollSurface] {
      surface.onHidden = { [weak self] in
        guard let self else { return }
        self.isHidden = self.statusSurface.isHidden && self.scrollSurface.isHidden
      }
    }
    statusSurface.contentView.addSubview(statusButton)
    scrollSurface.contentView.addSubview(scrollButton)
    [statusSurface, scrollHost, scrollSurface, statusButton, scrollButton].forEach {
      $0.translatesAutoresizingMaskIntoConstraints = false
    }
    var statusConfiguration = UIButton.Configuration.plain()
    statusConfiguration.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12)
    statusConfiguration.titleLineBreakMode = .byTruncatingTail
    statusConfiguration.baseForegroundColor = .label
    statusConfiguration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
      var outgoing = incoming
      outgoing.font = UIFont.preferredFont(forTextStyle: .subheadline)
      return outgoing
    }
    statusButton.configuration = statusConfiguration
    statusButton.accessibilityIdentifier = "chat-overlay-status"
    statusButton.accessibilityTraits = .staticText
    statusButton.isUserInteractionEnabled = false
    statusButton.setContentHuggingPriority(.required, for: .horizontal)
    statusSurface.setContentHuggingPriority(.required, for: .horizontal)
    var scrollConfiguration = UIButton.Configuration.plain()
    scrollConfiguration.contentInsets = .zero
    let scrollSymbol = UIImage.SymbolConfiguration(pointSize: 14, weight: .bold, scale: .medium)
    scrollConfiguration.image = UIImage(systemName: "arrow.down", withConfiguration: scrollSymbol)
    scrollConfiguration.preferredSymbolConfigurationForImage = scrollSymbol
    scrollConfiguration.baseForegroundColor = .label
    scrollButton.configuration = scrollConfiguration
    scrollButton.accessibilityLabel = String(localized: "native.chat.scrollToBottom", bundle: .lody)
    scrollButton.accessibilityIdentifier = "chat-scroll-to-bottom"
    workingRing.frame = CGRect(x: 0, y: 0, width: Self.visualSize, height: Self.visualSize)
    workingRing.path = UIBezierPath(ovalIn: workingRing.bounds.insetBy(dx: 1, dy: 1)).cgPath
    workingRing.fillColor = nil
    workingRing.lineWidth = 1.5
    workingRing.lineCap = .round
    scrollButton.layer.addSublayer(workingRing)
    lodyObserveTraitChanges([.userInterfaceStyle, .accessibilityContrast]) { (view: ChatOverlay, _) in
      view.updateWorkingRing()
    }
    let center = NotificationCenter.default
    center.addObserver(self, selector: #selector(updateWorkingRing), name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil)
    center.addObserver(self, selector: #selector(updateWorkingRing), name: UIApplication.didBecomeActiveNotification, object: nil)
    center.addObserver(self, selector: #selector(stopWorkingRing), name: UIApplication.willResignActiveNotification, object: nil)
    scrollButton.addAction(UIAction { [weak self] _ in self?.onScrollToBottom?() }, for: .touchUpInside)
    NSLayoutConstraint.activate([
      statusSurface.centerXAnchor.constraint(equalTo: centerXAnchor),
      statusSurface.bottomAnchor.constraint(equalTo: bottomAnchor),
      statusSurface.trailingAnchor.constraint(lessThanOrEqualTo: scrollHost.leadingAnchor, constant: -8),
      scrollHost.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
      scrollHost.bottomAnchor.constraint(equalTo: bottomAnchor),
      scrollHost.widthAnchor.constraint(equalToConstant: Self.controlSize),
      scrollHost.heightAnchor.constraint(equalToConstant: Self.controlSize),
      scrollSurface.centerXAnchor.constraint(equalTo: scrollHost.centerXAnchor),
      scrollSurface.bottomAnchor.constraint(equalTo: scrollHost.bottomAnchor),
      scrollSurface.widthAnchor.constraint(equalToConstant: Self.visualSize),
      scrollSurface.heightAnchor.constraint(equalToConstant: Self.visualSize),
      statusButton.leadingAnchor.constraint(equalTo: statusSurface.contentView.leadingAnchor),
      statusButton.trailingAnchor.constraint(equalTo: statusSurface.contentView.trailingAnchor),
      statusButton.topAnchor.constraint(equalTo: statusSurface.contentView.topAnchor),
      statusButton.bottomAnchor.constraint(equalTo: statusSurface.contentView.bottomAnchor),
      scrollButton.leadingAnchor.constraint(equalTo: scrollSurface.contentView.leadingAnchor),
      scrollButton.trailingAnchor.constraint(equalTo: scrollSurface.contentView.trailingAnchor),
      scrollButton.topAnchor.constraint(equalTo: scrollSurface.contentView.topAnchor),
      scrollButton.bottomAnchor.constraint(equalTo: scrollSurface.contentView.bottomAnchor),
    ])
    apply(animated: false)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    updateWorkingRing()
  }

  @objc private func stopWorkingRing() {
    workingRing.removeAnimation(forKey: "lody.spin")
  }

  @objc private func updateWorkingRing() {
    let visible = working && scrollVisible && !crowded && window != nil
    let reduceMotion = UIAccessibility.isReduceMotionEnabled
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    workingRing.isHidden = !visible
    workingRing.strokeColor = UIColor.lodyInk.resolvedColor(with: traitCollection).cgColor
    workingRing.strokeEnd = reduceMotion ? 1 : 0.25
    workingRing.opacity = reduceMotion ? 0.42 : 0.9
    CATransaction.commit()
    guard visible, !reduceMotion, UIApplication.shared.applicationState == .active else {
      stopWorkingRing()
      return
    }
    guard workingRing.animation(forKey: "lody.spin") == nil else { return }
    let spin = CABasicAnimation(keyPath: "transform.rotation.z")
    spin.fromValue = 0
    spin.toValue = CGFloat.pi * 2
    spin.duration = 1.4
    spin.repeatCount = .infinity
    spin.timingFunction = CAMediaTimingFunction(name: .linear)
    spin.preferredFrameRateRange = CAFrameRateRange(minimum: 20, maximum: 30, preferred: 30)
    workingRing.add(spin, forKey: "lody.spin")
  }

  override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
    guard !isHidden, isUserInteractionEnabled, alpha > 0.01 else { return nil }
    if scrollVisible {
      let bounds = scrollButton.bounds
      let target = bounds.insetBy(
        dx: -max(0, Self.controlSize - bounds.width) / 2,
        dy: -max(0, Self.controlSize - bounds.height) / 2
      )
      if target.contains(scrollButton.convert(point, from: self)) { return scrollButton }
    }
    let hit = super.hitTest(point, with: event)
    if hit === self || hit?.isDescendant(of: statusSurface) == true { return nil }
    return hit
  }

  private func apply(animated: Bool? = nil) {
    let showStatus = slot != .idle && !crowded
    let showScroll = scrollVisible && !crowded
    let active = showStatus || showScroll
    var configuration = statusButton.configuration ?? .plain()
    if showStatus {
      configuration.title = slot.title
      statusButton.configuration = configuration
      statusButton.accessibilityLabel = slot.title
    }
    let shouldAnimate = (animated ?? (window != nil && !UIAccessibility.isReduceMotionEnabled))
      && UIView.areAnimationsEnabled
    if active { isHidden = false }
    isUserInteractionEnabled = active
    statusSurface.setVisible(showStatus, animated: shouldAnimate)
    scrollSurface.setVisible(showScroll, animated: shouldAnimate)
    updateWorkingRing()
    isHidden = statusSurface.isHidden && scrollSurface.isHidden
  }
}

private extension ChatOverlay.Slot {
  var title: String {
    switch self {
    case .connecting: String(localized: "native.chat.connection.connecting", bundle: .lody)
    case .progress(let text): text
    case .idle: ""
    }
  }
}
