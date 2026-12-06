import UIKit

/// Full-screen host borrows the chat-owned renderer, including its live decoder.
final class LodySimulatorView: UIView {
  private var stream: SimulatorStreamView?

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override init(frame: CGRect) {
    super.init(frame: frame)
    NotificationCenter.default.addObserver(self, selector: #selector(willPush(_:)), name: Notification.Name("LodyWillPush"), object: nil)
  }

  isolated deinit { NotificationCenter.default.removeObserver(self) }

  @objc private func willPush(_ notification: Notification) {
    if let vc = notification.object as? UIViewController, isDescendant(of: vc.view) { adoptZoomTransition(on: vc) }
  }

  func setSource(_ source: SimulatorStreamSource?) {
    let next = SimulatorStreamView.shared(source)
    guard next !== stream else { return }
    returnToPreview(); stream = next
    if window != nil { attach() }
  }

  func perform(_ action: String, text: String? = nil) { stream?.perform(action, text: text) }
  override func didMoveToSuperview() { super.didMoveToSuperview(); adoptZoomTransition() }
  override func layoutSubviews() { super.layoutSubviews(); if stream?.superview === self { stream?.frame = bounds } }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    if window == nil { returnToPreview() } else { adoptZoomTransition(); attach() }
  }

  func adoptZoomTransition(on destination: UIViewController? = nil) {
    guard #available(iOS 18.0, *),
          let vc = destination ?? (sequence(first: self as UIResponder, next: \.next).first { $0 is UIViewController } as? UIViewController),
          vc.preferredTransition == nil else { return }
    let opts = UIViewController.Transition.ZoomOptions()
    opts.interactiveDismissShouldBegin = { [weak self, weak vc] ctx in
      guard ctx.willBegin else { return false }
      guard let self, let vc, let stream, stream.superview === self else { return true }
      return !stream.convert(stream.displayFrame, to: vc.view).contains(ctx.location)
    }
    opts.alignmentRectProvider = { [weak self] ctx in
      guard let stream = self?.stream, stream.superview === self else { return nil }
      return stream.convert(stream.displayFrame, to: ctx.zoomedViewController.view)
    }
    vc.preferredTransition = .zoom(options: opts) { [weak self] _ in
      guard let stream = self?.stream else { return nil }
      return stream.preview?.zoomSource(fitting: stream.displayFrame.size)
    }
  }

  private func attach() {
    guard let stream else { return }
    stream.fullscreen = self; stream.compact = false
    addSubview(stream); stream.frame = bounds; stream.preview?.isHidden = true
  }

  func returnToPreview() {
    guard let stream, stream.fullscreen === self else { return }
    stream.fullscreen = nil; stream.preview?.attach(returning: window == nil)
  }
}
