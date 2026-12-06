import UIKit
import UIKit.UIGestureRecognizerSubclass

@MainActor final class SimulatorStreamView: UIView {
  typealias Source = SimulatorStreamSource

  private static let streams = NSMapTable<NSString, SimulatorStreamView>.strongToWeakObjects()
  private static let fixtureURL = "lody-simulator-fixture://stream"
  private static let iosButtons: Set<String> = ["home", "app-switcher", "lock", "volume-up", "volume-down", "action", "software-keyboard"]
  private static let androidButtons: Set<String> = ["back", "home", "app-switcher"]

  weak var preview: SimulatorPreview?
  weak var fullscreen: LodySimulatorView?
  var isRetainedByCache = false
  var compact = false { didSet { isUserInteractionEnabled = !compact; setNeedsLayout() } }
  var displayFrame: CGRect { device.map { $0.convert($0.bodyFrame, to: self) } ?? bounds }
  var displayCornerRadius: CGFloat { device?.bodyCornerRadius ?? 12 }
  var android: Bool { source?.android == true }
  var hasActiveConnection: Bool { transport != nil || fixtureTimer != nil }

  static func shared(_ source: Source?) -> SimulatorStreamView? {
    guard let source, !source.streamId.isEmpty else { return nil }
    if let existing = streams.object(forKey: source.streamId as NSString), existing.source?.matchesStream(source) == true {
      existing.updateName(source.name)
      return existing
    }
    let stream = SimulatorStreamView(frame: .zero)
    stream.setSource(source)
    streams.setObject(stream, forKey: source.streamId as NSString)
    return stream
  }

  static func shared(_ json: String) -> SimulatorStreamView? {
    (try? JSONDecoder().decode(Source.self, from: Data(json.utf8))).flatMap { shared($0) }
  }

  private var source: Source?, viewer: URL?, device: SimulatorDeviceView?, exterior: SimulatorExterior?
  private var transport: SimulatorTransport?, exteriorTask: Task<Void, Never>?
  private var frameSize = CGSize.zero, configuredSize = CGSize.zero, lastMessageAt = Date.distantPast
  private var rtcDisabled = false, h264Disabled = false, usingH264 = false, showingVideo = false, controlBusy = false
  private var transportRetries = 0, recoveries = 0, fixtureFrame = 0, fixtureConnections = 0
  private var timers: [Timer] = [], retryTimer: Timer?, configTimer: Timer?, fixtureTimer: Timer?
  private var finger: UITouch?, edge: String?, observers: [NSObjectProtocol] = []
  private let status = UILabel(), decoder = SimulatorStreamDecoder(), fixtureID = UUID().uuidString
  private static var fixtureActive = 0

  override init(frame: CGRect) {
    super.init(frame: frame)
    status.textColor = .secondaryLabel; status.font = .preferredFont(forTextStyle: .subheadline)
    status.adjustsFontForContentSizeCategory = true; addSubview(status)
    let fingers = FingerRecognizer(); fingers.stream = self
    fingers.cancelsTouchesInView = false; fingers.delaysTouchesEnded = false; addGestureRecognizer(fingers)
    let center = NotificationCenter.default
    observers = [
      center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.handleDidEnterBackground() }
      },
      center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.handleWillEnterForeground() }
      },
    ]
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit { exteriorTask?.cancel(); disconnect(); observers.forEach(NotificationCenter.default.removeObserver) }

  func handleDidEnterBackground() { disconnect() }
  func handleWillEnterForeground() { if window != nil { connect() } }
  override func didMoveToWindow() { super.didMoveToWindow(); if window != nil, UIApplication.shared.applicationState != .background { connect() } }
  override func safeAreaInsetsDidChange() { super.safeAreaInsetsDidChange(); setNeedsLayout() }

  func stop() {
    if let source, Self.streams.object(forKey: source.streamId as NSString) === self {
      Self.streams.removeObject(forKey: source.streamId as NSString)
    }
    source = nil; viewer = nil; exteriorTask?.cancel(); disconnect()
  }

  private func updateName(_ name: String) {
    guard let cur = source, cur.name != name else { return }
    source = Source(streamId: cur.streamId, url: cur.url, udid: cur.udid, name: name, operationId: cur.operationId, platform: cur.platform)
    device?.display.accessibilityLabel = name
  }

  private func setSource(_ next: Source) {
    disconnect(); source = next; viewer = URL(string: next.url)
    h264Disabled = false; rtcDisabled = false; transportRetries = 0
    guard let viewer else { return setStatus("unavailable") }
    if next.url != Self.fixtureURL, !next.android {
      exteriorTask = Task { [weak self] in
        guard let loaded = await SimulatorRemote.exterior(viewer), let self, self.source?.matchesStream(next) == true else { return }
        exterior = loaded; installDevice()
      }
    }
    connect()
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    let inset: CGFloat = compact ? 0 : 16, safe = compact ? UIEdgeInsets.zero : safeAreaInsets
    let area = bounds.inset(by: UIEdgeInsets(top: safe.top + inset, left: safe.left + inset, bottom: safe.bottom + inset, right: safe.right + inset))
    status.sizeToFit(); status.center = CGPoint(x: area.midX, y: area.midY)
    if bounds.size != configuredSize { scheduleStreamConfig() }
    guard let device, area.width > 0, area.height > 0 else { return }
    let canvas = device.canvasSize, scale = min(area.width / canvas.width, area.height / canvas.height), prev = device.frame
    device.bounds = CGRect(origin: .zero, size: CGSize(width: canvas.width * scale, height: canvas.height * scale))
    device.center = CGPoint(x: area.midX, y: area.midY)
    if compact, prev != device.frame { preview?.setNeedsLayout() }
    bringSubviewToFront(status)
  }

  private func install(_ size: CGSize) {
    let prev = frameSize; frameSize = size
    let turned = android && prev != .zero && (prev.width > prev.height) != (size.width > size.height)
    if device == nil || turned { installDevice() }
  }

  private func installDevice() {
    let plain = frameSize == .zero ? nil : SimulatorExterior.plain(frameSize, radius: android ? min(frameSize.width, frameSize.height) * 0.05 : 0)
    guard let shape = exterior ?? plain else { return }
    if let device {
      device.apply(shape)
    } else {
      let next = SimulatorDeviceView(exterior: shape)
      next.onButton = { [weak self] in self?.perform($0) }
      next.display.accessibilityIdentifier = "simulator-stream"
      next.display.isAccessibilityElement = true
      next.display.accessibilityLabel = source?.name
      insertSubview(next, belowSubview: status); device = next
    }
    setNeedsLayout(); preview?.setNeedsLayout()
  }

  private func currentViewport() -> SimulatorTransport.Viewport {
    let size = bounds.size == .zero ? UIScreen.main.bounds.size : bounds.size
    return (Int(min(8192, max(1, size.width.rounded()))), Int(min(8192, max(1, size.height.rounded()))),
            Double(min(2, max(0.5, traitCollection.displayScale))))
  }

  private func connect() {
    guard transport == nil, fixtureTimer == nil, retryTimer == nil, let source, let viewer else { return }
    decoder.reset(); recoveries = 0
    if LodyUIVerify.enabled, source.url == Self.fixtureURL {
      fixtureConnections += 1; Self.fixtureActive += 1
      fixtureTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
        MainActor.assumeIsolated { self?.fixtureTick() }
      }
      return
    }
    if device == nil { setStatus("connecting") }
    usingH264 = !h264Disabled
    let t = SimulatorTransport(viewer: viewer, h264: usingH264, viewport: currentViewport())
    transport = t
    t.onOpen = { [weak self, weak t] in guard let self, let t, transport === t else { return }; opened(t) }
    t.onMessage = { [weak self, weak t] m in guard let self, let t, transport === t else { return }; receive(m, transport: t) }
    t.onClose = { [weak self, weak t] c in guard let self, let t else { return }; failed(t, code: c) }
    t.onFallback = { [weak self, weak t] in
      guard let self, let t, transport === t else { return }
      rtcDisabled = true; decoder.reset(); finger = nil; edge = nil
      timers.forEach { $0.invalidate() }; timers = []
    }
    t.start(preferRTC: !rtcDisabled)
  }

  private func opened(_ transport: SimulatorTransport) {
    let mode = transport.mode; configuredSize = .zero; lastMessageAt = Date(); let started = Date()
    timers = [
      Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self, UIApplication.shared.applicationState != .background, self.window != nil || self.isRetainedByCache else { return }
          self.send(["type": "heartbeat"])
        }
      },
      Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self, self.transport === transport else { return }
          if self.usingH264, Date().timeIntervalSince(self.lastMessageAt) >= 8 { return self.failed(transport) }
          if self.frameSize == .zero, Date().timeIntervalSince(started) >= 20 { self.failed(transport) }
        }
      },
    ]
    sendStreamConfig()
    if self.transport === transport, transport.mode == mode { send(["type": "heartbeat"]) }
  }

  private func receive(_ message: URLSessionWebSocketTask.Message, transport: SimulatorTransport) {
    lastMessageAt = Date()
    switch message {
    case .string(let text):
      guard text.utf8.count <= 4096, let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
            obj["type"] as? String == "ping", let id = obj["id"] as? Int, id > 0 else { return }
      send(["type": "pong", "id": id])
    case .data(let data):
      guard let packet = try? decoder.handle(data, h264: usingH264) else { return failed(transport, codec: usingH264) }
      if let size = packet.size { install(size) }
      if let output = packet.output { show(output) }
      if self.transport === transport { send(["type": "frame-ack", "sequence": packet.sequence]) }
    @unknown default: break
    }
  }

  private func failed(_ transport: SimulatorTransport, code: Int = 1000, codec: Bool = false) {
    guard self.transport === transport else { return }
    let rejected = usingH264 && (codec || code == 4002), retry = usingH264 && !rejected
    disconnect()
    if rejected {
      guard !android else { return setStatus("disconnected") }
      h264Disabled = true; return connect()
    }
    guard retry, transportRetries < 2 else { return setStatus("disconnected") }
    transportRetries += 1
    if device == nil { setStatus("connecting") }
    retryTimer = Timer.scheduledTimer(withTimeInterval: transportRetries == 1 ? 0.5 : 1.5, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated { self?.retryTimer = nil; self?.connect() }
    }
  }

  private func disconnect() {
    if fixtureTimer != nil { Self.fixtureActive -= 1 }
    ([fixtureTimer, retryTimer, configTimer] + timers).forEach { $0?.invalidate() }
    fixtureTimer = nil; retryTimer = nil; configTimer = nil; timers = []
    transport?.close(); transport = nil; controlBusy = false; finger = nil; edge = nil
  }

  private func scheduleStreamConfig() {
    guard transport != nil else { return }
    configTimer?.invalidate()
    configTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated { self?.sendStreamConfig() }
    }
  }

  private func sendStreamConfig() {
    configuredSize = bounds.size
    let vp = currentViewport()
    send(["type": "stream-config", "width": vp.width, "height": vp.height, "dpr": vp.dpr])
  }

  private func fixtureTick() {
    fixtureFrame += 1
    let image = UIGraphicsImageRenderer(size: CGSize(width: 184, height: 384)).image { ctx in
      UIColor.systemIndigo.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 184, height: 384))
      let p = NSMutableParagraphStyle(); p.alignment = .center
      ("Lody\nSimulator\n\(fixtureFrame)" as NSString).draw(in: CGRect(x: 8, y: 140, width: 168, height: 180), withAttributes: [
        .font: UIFont.systemFont(ofSize: 24, weight: .semibold), .foregroundColor: UIColor.white, .paragraphStyle: p,
      ])
    }
    var header = Data([0x4C, 0x4F, 0x44, 0x59])
    withUnsafeBytes(of: UInt32(fixtureFrame).bigEndian) { header.append(contentsOf: $0) }
    if let data = image.jpegData(compressionQuality: 0.8), let packet = try? decoder.handle(header + data, h264: false) {
      if let size = packet.size { install(size) }
      if let output = packet.output { show(output) }
    }
    device?.display.accessibilityValue = "stream:\(fixtureID),connections:\(fixtureConnections),active:\(Self.fixtureActive),frame:\(fixtureFrame)"
  }

  private func show(_ output: SimulatorStreamDecoder.Output) {
    status.isHidden = true
    guard let device else { return }
    switch output {
    case .image(let image):
      device.seed.image = image
      if showingVideo { device.display.displayLayer.flushAndRemoveImage(); showingVideo = false }
    case .frame(let sample):
      let layer = device.display.displayLayer
      if layer.status == .failed {
        layer.flush(); recoveries += 1
        if recoveries > 3, let transport { return failed(transport, codec: true) }
        decoder.awaitKeyFrame(); return send(["type": "keyframe-request"])
      }
      layer.enqueue(sample); showingVideo = true
    }
  }

  private func setStatus(_ key: String) {
    status.text = String(localized: String.LocalizationValue((android ? "native.emulator." : "native.simulator.") + key), bundle: .lody)
    status.isHidden = false; setNeedsLayout()
  }

  private func showKeyboardUnavailable() {
    LodyToastOverlay.shared.show(message: String(localized: "simulator.keyboardUnavailable", bundle: .lody), kind: .error)
  }

  func perform(_ action: String, text: String? = nil) {
    guard let source, let opId = source.operationId, !controlBusy else { return }
    guard let transport else { if action == "software-keyboard" { showKeyboardUnavailable() }; return }
    let control: [String: String]
    if (source.android ? Self.androidButtons : Self.iosButtons).contains(action) { control = ["kind": "button", "button": action] }
    else if action == "rotate-left" || action == "rotate-right" { control = ["kind": "rotate", "direction": action == "rotate-left" ? "left" : "right"] }
    else if action == "shake", !source.android { control = ["kind": "shake"] }
    else if source.android, action == "appearance-light" || action == "appearance-dark" { control = ["kind": "appearance", "appearance": action == "appearance-light" ? "light" : "dark"] }
    else if source.android, action == "text", let text, !text.isEmpty, text.utf16.count <= 16000 { control = ["kind": "text", "text": text] }
    else { return }
    lift(); controlBusy = true
    Task { [weak self] in
      let ok = await transport.perform(operationId: opId, control: control)
      guard let self, self.transport === transport else { return }
      controlBusy = false
      if action == "software-keyboard", !ok { showKeyboardUnavailable() }
    }
  }

  private final class FingerRecognizer: UIGestureRecognizer {
    weak var stream: SimulatorStreamView?; private var tracked: UITouch?
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
      guard tracked == nil else { return touches.forEach { ignore($0, for: event) } }
      guard let touch = touches.first, let stream, stream.press(touch) else { state = .failed; return }
      tracked = touch; touches.filter { $0 !== touch }.forEach { ignore($0, for: event) }; state = .began
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
      if let tracked, touches.contains(tracked) { stream?.touch("touch1-move", tracked); state = .changed }
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
      if let tracked, touches.contains(tracked) { stream?.touch("touch1-up", tracked); stream?.finger = nil; state = .ended }
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
      if let tracked, touches.contains(tracked) { stream?.lift(); state = .cancelled }
    }
    override func reset() { super.reset(); tracked = nil }
    override func canBePrevented(by preventing: UIGestureRecognizer) -> Bool { false }
  }

  private func press(_ touch: UITouch) -> Bool {
    guard !compact, finger == nil, !controlBusy, let transport,
          transport.mode == .webRTC || transport.mode == .webSocket, let device,
          device.display.bounds.contains(touch.location(in: device.display)) else { return false }
    let pt = location(touch); finger = touch
    edge = pt.y >= frameSize.height * 0.93 ? "bottom" : nil
    sendTouch("touch1-down", pt); return true
  }

  private func touch(_ type: String, _ t: UITouch) { if finger === t { sendTouch(type, location(t)) } }
  private func lift() { if let finger { sendTouch("touch1-up", location(finger)); self.finger = nil } }

  private func location(_ touch: UITouch) -> CGPoint {
    guard let device, device.display.bounds.width > 0, device.display.bounds.height > 0 else { return .zero }
    let p = touch.location(in: device.display), b = device.display.bounds
    return CGPoint(x: min(max(p.x / b.width, 0), 1) * frameSize.width, y: min(max(p.y / b.height, 0), 1) * frameSize.height)
  }

  private func sendTouch(_ type: String, _ pt: CGPoint) {
    var env: [String: Any] = ["type": type, "x": pt.x, "y": pt.y, "width": Int(frameSize.width), "height": Int(frameSize.height)]
    if let edge { env["edge"] = edge }
    send(env)
  }
  private func send(_ envelope: [String: Any]) { transport?.send(envelope) }
}
