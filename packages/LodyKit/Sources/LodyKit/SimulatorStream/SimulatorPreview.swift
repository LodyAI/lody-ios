import UIKit

/// Retains one stream for its chat; full-screen navigation temporarily borrows it.
@MainActor final class SimulatorPreview: UIView {
  private var stream: SimulatorStreamView?, leaving: SimulatorStreamView?, standIn: UIView?
  private let shadow = UIView(), content = UIView(), zoomAnchor = UIView()
  private let expand = UIButton(type: .system), close = UIButton(type: .system)
  private var display = CGRect.zero, area = CGRect.zero, dragStart = CGPoint.zero, position = CGPoint(x: 1, y: 0)
  private var displayRadius: CGFloat = 12, motion: String?, motionID = 0
  private var needsEntrance = false, zoomed = false, standInHidden = false
  var onAction: ((String) -> Void)?

  override var isHidden: Bool {
    didSet {
      guard oldValue != isHidden else { return }
      if isHidden { endMotion(); standInHidden = standInHidden || standIn != nil } else { needsEntrance = true; setNeedsLayout() }
    }
  }

  override init(frame: CGRect) {
    super.init(frame: frame)
    shadow.isUserInteractionEnabled = false; shadow.layer.shadowColor = UIColor.black.cgColor
    shadow.layer.shadowOpacity = 0.22; shadow.layer.shadowRadius = 16; shadow.layer.shadowOffset = CGSize(width: 0, height: 8)
    content.clipsToBounds = true; content.layer.cornerRadius = 12; content.layer.cornerCurve = .continuous
    zoomAnchor.isUserInteractionEnabled = false
    [shadow, content, zoomAnchor].forEach(addSubview)
    for (button, symbol, key, id) in [
      (expand, "arrow.up.left.and.arrow.down.right", "native.simulator.expand", "simulator-preview-expand"),
      (close, "xmark", "native.simulator.close", "simulator-preview-close"),
    ] {
      button.setImage(UIImage(systemName: symbol), for: .normal)
      button.setPreferredSymbolConfiguration(.init(pointSize: 12, weight: .medium), forImageIn: .normal)
      button.adjustsImageSizeForAccessibilityContentSizeCategory = true; button.tintColor = .label
      button.imageView?.clipsToBounds = false; button.imageView?.layer.shadowOpacity = 1
      button.imageView?.layer.shadowRadius = 3; button.imageView?.layer.shadowOffset = .zero
      button.accessibilityLabel = String(localized: String.LocalizationValue(key), bundle: .lody)
      button.accessibilityIdentifier = id; addSubview(button)
    }
    expand.addAction(UIAction { [weak self] _ in self?.onAction?("expand") }, for: .touchUpInside)
    close.addAction(UIAction { [weak self] _ in self?.hide() }, for: .touchUpInside)
    content.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(open)))
    addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(drag)))
    accessibilityIdentifier = "simulator-preview"; isHidden = true
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    for item in [stream, leaving].compactMap({ $0 }) {
      if item.preview === self { item.preview = nil }
      if !item.isRetainedByCache { item.stop() }
    }
  }

  func setSource(_ source: SimulatorStreamSource?) {
    let next = SimulatorStreamView.shared(source)
    guard next !== stream else { return }
    let prev = stream; stream = next; next?.preview = self
    if let next {
      let prefix = next.android ? "native.emulator." : "native.simulator."
      expand.accessibilityLabel = String(localized: String.LocalizationValue(prefix + "expand"), bundle: .lody)
      close.accessibilityLabel = String(localized: String.LocalizationValue(prefix + "close"), bundle: .lody)
    }
    if let prev, next != nil, prev.fullscreen?.window != nil {
      prev.preview = nil
    } else if let prev, next == nil, motion != "hide", !isHidden, window != nil, prev.superview === content {
      fadeOut(prev)
    } else {
      endMotion(); release(prev)
    }
    if next == nil, motion == nil { isHidden = true }
    if next != nil { attach() }
    superview?.setNeedsLayout()
  }

  private func release(_ target: SimulatorStreamView?) {
    guard let target else { return }
    if target.preview === self { target.preview = nil }
    if !target.isRetainedByCache { target.stop() }
    target.removeFromSuperview()
  }

  func attach(returning: Bool = false) {
    guard let stream, stream.fullscreen?.window == nil else { return }
    if motion == "stop" { endMotion() }
    stream.compact = true; content.addSubview(stream); stream.frame = content.bounds
    let landed = returning && zoomed
    if returning { recordLanding(zoomed: landed) }
    standIn?.removeFromSuperview(); standIn = nil; zoomed = false; isHidden = false
    if landed { needsEntrance = false }
    setNeedsLayout(); superview?.setNeedsLayout()
  }

  func zoomSource(fitting size: CGSize) -> UIView? {
    guard window != nil, bounds.height > 48, size.width > 0, size.height > 0 else { return nil }
    layoutIfNeeded()
    if display == .zero || display == content.frame {
      let s = min(content.frame.width / size.width, content.frame.height / size.height)
      let f = CGSize(width: size.width * s, height: size.height * s)
      display = CGRect(x: content.frame.midX - f.width / 2, y: content.frame.midY - f.height / 2, width: f.width, height: f.height)
    }
    zoomAnchor.frame = display; zoomed = true
    if standIn == nil, let stream, stream.fullscreen?.window != nil,
       let snap = stream.resizableSnapshotView(from: stream.displayFrame, afterScreenUpdates: false, withCapInsets: .zero) {
      snap.frame = display; snap.clipsToBounds = true; snap.layer.cornerRadius = displayRadius
      snap.layer.cornerCurve = .continuous; snap.isUserInteractionEnabled = false
      insertSubview(snap, aboveSubview: content); standIn = snap; standInHidden = false
      isHidden = false; needsEntrance = false
    }
    return zoomAnchor
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    if window == nil { endMotion(); standIn?.removeFromSuperview(); standIn = nil; needsEntrance = true } else { attach() }
  }

  func layout(in available: CGRect) {
    area = available.insetBy(dx: 12, dy: 12)
    guard let stream, motion != "hide" else { return }
    isHidden = (stream.fullscreen?.window != nil && standIn == nil) || area.width < 116 || area.height < 132
    guard area.width >= 116, area.height >= 132 else { return }
    let h = min(268, area.height), w = min(144, area.width, max(116, (h - 48) / 2 + 8))
    bounds.size = CGSize(width: w, height: h)
    center = CGPoint(x: area.minX + (area.width - w) * position.x + w / 2, y: area.minY + (area.height - h) * position.y + h / 2)
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    content.frame = CGRect(x: 4, y: 44, width: bounds.width - 8, height: max(0, bounds.height - 48))
    if let hosted = content.subviews.lazy.compactMap({ $0 as? SimulatorStreamView }).first {
      hosted.frame = content.bounds; hosted.layoutIfNeeded()
      display = hosted.convert(hosted.displayFrame, to: self); displayRadius = hosted.displayCornerRadius
    }
    let body = display == .zero ? content.frame : display
    shadow.frame = bounds; shadow.layer.shadowPath = UIBezierPath(roundedRect: body, cornerRadius: displayRadius).cgPath
    zoomAnchor.frame = body; standIn?.frame = body
    expand.frame = CGRect(x: 4, y: 0, width: bounds.width / 2 - 4, height: 44)
    close.frame = CGRect(x: bounds.width / 2, y: 0, width: bounds.width / 2 - 4, height: 44)
    for button in [expand, close] {
      button.layoutIfNeeded()
      button.imageView?.layer.shadowColor = UIColor.systemBackground.resolvedColor(with: traitCollection).cgColor
      if let icon = button.imageView {
        icon.layer.shadowPath = UIBezierPath(roundedRect: icon.bounds.insetBy(dx: -3, dy: -2), cornerRadius: 4).cgPath
      }
    }
    if needsEntrance, motion == nil, !isHidden, window != nil, bounds.height > 48 { beginEntrance() }
  }

  private func setChrome(alpha: CGFloat) { [shadow, expand, close].forEach { $0.alpha = alpha } }

  private func endMotion() {
    motionID += 1; motion = nil
    [self, shadow, expand, close].forEach { $0.layer.removeAllAnimations() }
    transform = .identity; alpha = 1; setChrome(alpha: 1)
    release(leaving); leaving = nil; isUserInteractionEnabled = true
  }

  private func beginEntrance() {
    needsEntrance = false; endMotion(); motion = "appear"; let id = motionID
    alpha = 0; if !UIAccessibility.isReduceMotionEnabled { transform = CGAffineTransform(scaleX: 0.86, y: 0.86) }
    record(id)
    UIView.animate(withDuration: 0.3, delay: 0, usingSpringWithDamping: 0.86, initialSpringVelocity: 0, options: .allowUserInteraction) {
      self.transform = .identity; self.alpha = 1
    } completion: { _ in if id == self.motionID { self.endMotion() } }
  }

  private func hide() {
    guard window != nil else { onAction?("close"); return }
    endMotion(); motion = "hide"; let id = motionID; isUserInteractionEnabled = false; record(id)
    UIView.animate(withDuration: 0.08, delay: 0, options: .curveEaseIn) { self.setChrome(alpha: 0) }
    let reduced = UIAccessibility.isReduceMotionEnabled
    UIView.animate(withDuration: 0.22, delay: 0.08, options: .curveEaseIn) {
      if !reduced { self.transform = CGAffineTransform(scaleX: 0.3, y: 0.3) }; self.alpha = 0
    } completion: { _ in
      guard id == self.motionID else { return }
      self.endMotion(); self.isHidden = true; self.onAction?("close")
    }
  }

  private func fadeOut(_ previous: SimulatorStreamView) {
    endMotion(); motion = "stop"; leaving = previous; let id = motionID; isUserInteractionEnabled = false
    let reduced = UIAccessibility.isReduceMotionEnabled
    UIView.animate(withDuration: 0.2, delay: 0, options: .curveEaseIn) {
      if !reduced { self.transform = CGAffineTransform(scaleX: 0.92, y: 0.92) }
      self.alpha = 0; self.setChrome(alpha: 0)
    } completion: { _ in
      guard id == self.motionID else { return }
      self.endMotion(); if self.stream == nil { self.isHidden = true }
    }
  }

  private func motionSample(_ started: CFTimeInterval, presentation: Bool) -> [String: Double] {
    let l = { (layer: CALayer) in presentation ? layer.presentation() ?? layer : layer }
    return ["seconds": CACurrentMediaTime() - started, "scale": Double(l(layer).affineTransform().a),
            "alpha": Double(l(layer).opacity), "chrome": Double(l(shadow.layer).opacity)]
  }

  private func record(_ id: Int) {
    guard LodyUIVerify.enabled, let kind = motion else { return }
    let started = CACurrentMediaTime()
    var samples = [motionSample(started, presentation: false)]
    Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { [weak self] timer in
      let done = MainActor.assumeIsolated { () -> Bool in
        guard let self else { return true }
        if self.motionID == id { samples.append(self.motionSample(started, presentation: true)); return false }
        if let data = try? JSONSerialization.data(withJSONObject: ["kind": kind, "samples": samples, "visible": !self.isHidden && self.window != nil]) {
          try? data.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("lody-simulator-motion-\(kind)-\(UUID().uuidString).json"))
        }
        return true
      }
      if done { timer.invalidate() }
    }
  }

  private func recordLanding(zoomed: Bool) {
    guard LodyUIVerify.enabled,
          let data = try? JSONSerialization.data(withJSONObject: ["zoomed": zoomed, "standIn": standIn != nil, "hiddenWhileLanding": standInHidden]) else { return }
    try? data.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("lody-simulator-motion-land-\(UUID().uuidString).json"))
  }

  @objc private func open() { onAction?("expand") }

  @objc private func drag(_ gesture: UIPanGestureRecognizer) {
    if gesture.state == .began { dragStart = CGPoint(x: center.x - bounds.width / 2, y: center.y - bounds.height / 2) }
    let t = gesture.translation(in: superview)
    let travel = CGSize(width: max(1, area.width - bounds.width), height: max(1, area.height - bounds.height))
    position = CGPoint(x: min(1, max(0, (dragStart.x + t.x - area.minX) / travel.width)),
                       y: min(1, max(0, (dragStart.y + t.y - area.minY) / travel.height)))
    if gesture.state == .ended || gesture.state == .cancelled {
      position.x = position.x < 0.5 ? 0 : 1
      UIView.animate(withDuration: 0.2) { self.layout(in: self.area.insetBy(dx: -12, dy: -12)) }
    } else {
      layout(in: area.insetBy(dx: -12, dy: -12))
    }
  }
}
