import Foundation
import LodyDataChannel
import os

/// Ordered DataChannel framing: uint32 BE total + offset, then payload.
struct SimulatorRTCFrame {
  enum Failure: Error { case malformed }
  private var bytes = Data()
  private var length = 0

  mutating func append(_ chunk: Data) throws -> Data? {
    guard chunk.count > 8, chunk.count <= 16 * 1024 else { throw Failure.malformed }
    let (total, offset) = chunk.withUnsafeBytes { r -> (Int, Int) in
      let u32 = { (o: Int) in Int(r[o]) << 24 | Int(r[o + 1]) << 16 | Int(r[o + 2]) << 8 | Int(r[o + 3]) }
      return (u32(0), u32(4))
    }
    guard total > 0, total <= 16 * 1024 * 1024 + 8, offset == bytes.count,
          offset + chunk.count - 8 <= total, bytes.isEmpty || length == total else { throw Failure.malformed }
    length = total; bytes.append(chunk.dropFirst(8))
    guard bytes.count == length else { return nil }
    defer { bytes = Data(); length = 0 }
    return bytes
  }
}

/// One native, data-only peer for the CLI's authenticated simulator gateway.
@MainActor final class SimulatorRTC {
  private static let log = Logger(subsystem: "ai.lody.mobile", category: "simulator-transport")
  private static var owners: [Int32: Weak] = [:]
  private struct Weak { weak var rtc: SimulatorRTC? }

  var onOpen: (() -> Void)?
  var onMessage: ((URLSessionWebSocketTask.Message) -> Void)?
  var onFailure: ((Int) -> Void)?
  private(set) var isOpen = false
  private var closed = false, offerSent = false, readyReceived = false
  private var gatheringComplete = false, gatheringTimedOut = false, hasCandidate = false
  private var hasUdpTurn = false, hasStun = false
  private var peer: Int32?, media: Int32?, control: Int32?
  private var frames = SimulatorRTCFrame()
  private var signaling: Task<Void, Never>?, deadline: Task<Void, Never>?, gatheringGrace: Task<Void, Never>?
  private var pendingControl: (id: String, finish: (Bool) -> Void)?
  private var controlDeadline: Task<Void, Never>?
  private let viewer: URL, h264: Bool, session: URLSession

  init(viewer: URL, h264: Bool, session: URLSession) {
    self.viewer = viewer; self.h264 = h264; self.session = session
  }

  func start() {
    deadline = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(4500))
      if !Task.isCancelled { self?.fail("deadline") }
    }
    signaling = Task { [weak self] in
      guard let self, !closed else { return }
      do {
        let urls = try JSONDecoder().decode(IceConfiguration.self, from: try await read("rtc-config")).urls()
        guard !closed else { return }
        try open(iceServers: urls)
      } catch { fail("rtc-config") }
    }
  }

  private func open(iceServers: [String]) throws {
    // libjuice relays TURN over UDP only; never wait for `typ relay` when no UDP TURN URL exists.
    hasUdpTurn = iceServers.contains { $0.hasPrefix("turn:") && !$0.lowercased().contains("transport=tcp") }
    hasStun = iceServers.contains { $0.hasPrefix("stun:") }
    let peer = Self.withCStrings(iceServers) { servers in
      var cfg = rtcConfiguration()
      cfg.iceServers = servers; cfg.iceServersCount = Int32(iceServers.count); cfg.iceTransportPolicy = RTC_TRANSPORT_POLICY_ALL
      return rtcCreatePeerConnection(&cfg)
    }
    guard peer >= 0 else { throw URLError(.cannotConnectToHost) }
    self.peer = peer; Self.owners[peer] = Weak(rtc: self)
    rtcSetStateChangeCallback(peer, onState); rtcSetGatheringStateChangeCallback(peer, onGathering)
    rtcSetLocalCandidateCallback(peer, onCandidate); rtcSetDataChannelCallback(peer, onRemoteChannel)
    var opts = rtcDataChannelInit(); opts.reliability.unordered = false
    let media = rtcCreateDataChannelEx(peer, "media", &opts), control = rtcCreateDataChannelEx(peer, "control", &opts)
    guard media >= 0, control >= 0 else { throw URLError(.cannotConnectToHost) }
    self.media = media; self.control = control
    for ch in [media, control] {
      Self.owners[ch] = Weak(rtc: self)
      rtcSetOpenCallback(ch, onChannelOpen); rtcSetClosedCallback(ch, onChannelClosed); rtcSetMessageCallback(ch, onChannelMessage)
    }
    scheduleGrace(ms: 1500)
    exchangeOffer()
  }

  private func scheduleGrace(ms: Int) {
    gatheringGrace?.cancel()
    gatheringGrace = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(ms))
      guard !Task.isCancelled else { return }
      self?.gatheringTimedOut = true; self?.exchangeOffer()
    }
  }

  fileprivate enum Event: Sendable { case failed(String), state(rtcState), opened, candidate, gathered, message(Data, binary: Bool) }

  fileprivate static func handle(_ id: Int32, _ event: Event) {
    guard let rtc = owners[id]?.rtc else { return }
    switch event {
    case .failed(let r): rtc.fail(r)
    case .state(let s) where [RTC_FAILED, RTC_DISCONNECTED, RTC_CLOSED].contains(s): rtc.fail("peer state \(s.rawValue)")
    case .state: break
    case .opened: rtc.openIfReady()
    case .candidate:
      if !rtc.hasCandidate { rtc.hasCandidate = true; rtc.scheduleGrace(ms: 700) }
      rtc.exchangeOffer()
    case .gathered: rtc.gatheringComplete = true; rtc.exchangeOffer()
    case .message(let d, let b): rtc.receive(d, binary: b, channel: id)
    }
  }

  private func exchangeOffer() {
    guard !closed, !offerSent, let peer, let sdp = Self.string({ rtcGetLocalDescription(peer, $0, $1) }),
          Self.string({ rtcGetLocalDescriptionType(peer, $0, $1) }) == "offer" else { return }
    let ready = gatheringComplete || gatheringTimedOut || (hasUdpTurn && sdp.contains(" typ relay "))
      || (!hasUdpTurn && !hasStun && sdp.contains(" typ host "))
    guard ready else { return }
    guard sdp.utf8.count <= 64 * 1024 else { return fail("offer size") }
    offerSent = true; gatheringGrace?.cancel(); gatheringGrace = nil
    signaling = Task { [weak self] in
      guard let self else { return }
      do {
        struct Answer: Decodable { let sdp: String }
        let ans = try JSONDecoder().decode(Answer.self, from: try await read("rtc", body: ["sdp": sdp, "codec": h264 ? "h264" : "mjpeg"]))
        guard !closed else { return }
        guard !ans.sdp.isEmpty, ans.sdp.utf8.count <= 64 * 1024,
              rtcSetRemoteDescription(peer, ans.sdp, "answer") == RTC_ERR_SUCCESS else { return fail("answer") }
      } catch { fail("rtc") }
    }
  }

  private func read(_ name: String, body: [String: String]? = nil) async throws -> Data {
    guard let address = SimulatorRemote.endpoint(viewer, name) else { throw URLError(.badURL) }
    var req = SimulatorRemote.request(viewer, address, timeout: 5)
    if let body {
      req.httpMethod = "POST"; req.setValue("application/json", forHTTPHeaderField: "Content-Type")
      req.httpBody = try JSONSerialization.data(withJSONObject: body)
    }
    let (bytes, res) = try await session.bytes(for: req)
    guard (res as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
    var data = Data()
    for try await byte in bytes {
      guard data.count < 70 * 1024 else { throw URLError(.dataLengthExceedsMaximum) }
      data.append(byte)
    }
    try Task.checkCancellation()
    return data
  }

  func send(_ text: String) {
    guard !closed, isOpen, let control, rtcIsOpen(control) else { return }
    guard text.utf8.count <= 128 * 1024, rtcGetBufferedAmount(control) <= 128 * 1024,
          rtcSendMessage(control, text, -1) >= 0 else { return fail("send") }
  }

  func requestControl(operationId: String, control: [String: String]) async -> Bool {
    guard !closed, isOpen, pendingControl == nil else { return false }
    let id = UUID().uuidString
    guard let body = try? JSONSerialization.data(withJSONObject: ["operationId": operationId, "requestId": id, "control": control]),
          let text = String(data: body, encoding: .utf8) else { return false }
    return await withCheckedContinuation { cont in
      pendingControl = (id, { cont.resume(returning: $0) })
      controlDeadline = Task { [weak self] in
        try? await Task.sleep(for: .seconds(12))
        if !Task.isCancelled { self?.finishControl(false) }
      }
      send(text)
    }
  }

  private func finishControl(_ success: Bool) {
    let pending = pendingControl; pendingControl = nil
    controlDeadline?.cancel(); controlDeadline = nil
    pending?.finish(success)
  }

  func close() {
    guard !closed else { return }
    closed = true; isOpen = false
    [signaling, deadline, gatheringGrace].forEach { $0?.cancel() }
    signaling = nil; deadline = nil; gatheringGrace = nil
    finishControl(false); frames = SimulatorRTCFrame()
    [media, control, peer].compactMap { $0 }.forEach { Self.owners[$0] = nil }
    [media, control].compactMap { $0 }.forEach { rtcDeleteDataChannel($0) }
    if let peer { rtcClosePeerConnection(peer); rtcDeletePeerConnection(peer) }
    media = nil; control = nil; peer = nil
  }

  private func fail(_ reason: String, code: Int = 1000) {
    guard !closed else { return }
    Self.log.info("rtc failed: \(reason, privacy: .public)")
    close(); onFailure?(code)
  }

  private func openIfReady() {
    guard !closed, readyReceived, !isOpen, let media, let control, rtcIsOpen(media), rtcIsOpen(control) else { return }
    isOpen = true; deadline?.cancel(); deadline = nil; onOpen?()
  }

  private func receive(_ data: Data, binary: Bool, channel: Int32) {
    guard !closed else { return }
    if channel == media {
      guard isOpen, binary else { return fail("media frame") }
      do { if let frame = try frames.append(data) { onMessage?(.data(frame)) } } catch { fail("media reassembly") }
      return
    }
    guard !binary, data.count <= 128 * 1024,
          let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return fail("control message") }
    switch msg["type"] as? String {
    case "rtc-ready":
      guard !isOpen, !readyReceived else { return fail("ready") }
      readyReceived = true; openIfReady()
    case "rtc-close": fail("rtc-close", code: msg["code"] as? Int == 4002 ? 4002 : 1000)
    case "rtc-control-result":
      if msg["requestId"] as? String == pendingControl?.id { finishControl(msg["success"] as? Bool == true) }
    default: if isOpen, let text = String(data: data, encoding: .utf8) { onMessage?(.string(text)) }
    }
  }

  private static func string(_ read: (UnsafeMutablePointer<CChar>, Int32) -> Int32) -> String? {
    var buf = [CChar](repeating: 0, count: 64 * 1024 + 1)
    guard buf.withUnsafeMutableBufferPointer({ read($0.baseAddress!, Int32($0.count)) }) > 0 else { return nil }
    return String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
  }

  private static func withCStrings<T>(_ strings: [String], _ body: (UnsafeMutablePointer<UnsafePointer<CChar>?>?) -> T) -> T {
    let copies = strings.map { strdup($0) }; defer { copies.forEach { free($0) } }
    var ptrs = copies.map { UnsafePointer($0) }
    return ptrs.withUnsafeMutableBufferPointer { body($0.baseAddress) }
  }

  private struct IceConfiguration: Decodable {
    struct Server: Decodable { let urls: [String]; let username, credential: String? }
    let iceServers: [Server]
    func urls() throws -> [String] {
      guard iceServers.count <= 8 else { throw URLError(.badServerResponse) }
      return try iceServers.flatMap { s in
        guard !s.urls.isEmpty, s.urls.count <= 8,
              s.urls.allSatisfy({ $0.utf8.count <= 512 && ["stun:", "turn:", "turns:"].contains(where: $0.hasPrefix) }),
              (s.username?.utf8.count ?? 0) <= 1024, (s.credential?.utf8.count ?? 0) <= 4096 else { throw URLError(.badServerResponse) }
        return s.urls.map { u in
          guard !u.hasPrefix("stun:"), let user = s.username, let pass = s.credential, let c = u.firstIndex(of: ":") else { return u }
          let esc = { (v: String) in v.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "" }
          return "\(u[...c])\(esc(user)):\(esc(pass))@\(u[u.index(after: c)...])"
        }
      }
    }
  }
}

private func post(_ id: Int32, _ event: SimulatorRTC.Event) { DispatchQueue.main.async { MainActor.assumeIsolated { SimulatorRTC.handle(id, event) } } }
private let onState: rtcStateChangeCallbackFunc = { p, s, _ in post(p, .state(s)) }
private let onGathering: rtcGatheringStateCallbackFunc = { p, s, _ in post(p, s == RTC_GATHERING_COMPLETE ? .gathered : .candidate) }
private let onCandidate: rtcCandidateCallbackFunc = { p, _, _, _ in post(p, .candidate) }
private let onRemoteChannel: rtcDataChannelCallbackFunc = { p, _, _ in post(p, .failed("remote channel")) }
private let onChannelOpen: rtcOpenCallbackFunc = { c, _ in post(c, .opened) }
private let onChannelClosed: rtcClosedCallbackFunc = { c, _ in post(c, .failed("channel closed")) }
private let onChannelMessage: rtcMessageCallbackFunc = { c, msg, size, _ in
  guard let msg else { return }
  let binary = size >= 0
  post(c, .message(Data(bytes: msg, count: binary ? Int(size) : strlen(msg)), binary: binary))
}
