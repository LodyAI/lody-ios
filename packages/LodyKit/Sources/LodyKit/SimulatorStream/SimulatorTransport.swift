import Foundation
import os

/// WebRTC-first transport with a single fallback to WebSocket.
@MainActor final class SimulatorTransport {
  private nonisolated static let log = Logger(subsystem: "ai.lody.mobile", category: "simulator-transport")
  enum Mode { case connecting, webRTC, webSocket, closed }
  typealias Viewport = (width: Int, height: Int, dpr: Double)

  private(set) var mode: Mode = .connecting
  var onOpen: (() -> Void)?
  var onMessage: ((URLSessionWebSocketTask.Message) -> Void)?
  var onClose: ((Int) -> Void)?
  var onFallback: (() -> Void)?
  private var rtc: SimulatorRTC?, socket: URLSessionWebSocketTask?, receiving: Task<Void, Never>?
  private let viewer: URL, h264: Bool, viewport: Viewport?, session: URLSession

  init(viewer: URL, h264: Bool, viewport: Viewport? = nil, configuration: URLSessionConfiguration = .ephemeral) {
    self.viewer = viewer; self.h264 = h264; self.viewport = viewport
    session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
  }

  func start(preferRTC: Bool) {
    guard mode == .connecting, rtc == nil, socket == nil else { return }
    guard preferRTC else { return startWebSocket() }
    let rtc = SimulatorRTC(viewer: viewer, h264: h264, session: session)
    self.rtc = rtc
    rtc.onOpen = { [weak self, weak rtc] in
      guard let self, let rtc, self.rtc === rtc, mode != .closed else { return }
      mode = .webRTC; Self.log.info("open: WebRTC"); onOpen?()
    }
    rtc.onMessage = { [weak self, weak rtc] message in
      guard let self, let rtc, self.rtc === rtc, mode == .webRTC else { return }
      onMessage?(message)
    }
    rtc.onFailure = { [weak self, weak rtc] code in
      guard let self, let rtc, self.rtc === rtc, mode != .closed else { return }
      self.rtc = nil; mode = .connecting
      Self.log.info("WebRTC failed (\(code, privacy: .public)); falling back to WebSocket")
      onFallback?()
      if code == 4002 { return fail(code) }
      startWebSocket()
    }
    rtc.start()
  }

  private func startWebSocket() {
    var query = h264 ? [URLQueryItem(name: "codec", value: "h264")] : []
    if let vp = viewport {
      query += [URLQueryItem(name: "width", value: "\(vp.width)"), URLQueryItem(name: "height", value: "\(vp.height)"), URLQueryItem(name: "dpr", value: "\(vp.dpr)")]
    }
    guard mode != .closed, let address = SimulatorRemote.endpoint(viewer, "stream", query: query, websocket: true) else { return fail(1000) }
    let socket = session.webSocketTask(with: SimulatorRemote.request(viewer, address, timeout: 20))
    self.socket = socket; socket.maximumMessageSize = 16 * 1024 * 1024 + 16; socket.resume()
    mode = .webSocket; Self.log.info("open: WebSocket"); onOpen?()
    receiving = Task { [weak self] in
      while !Task.isCancelled {
        do {
          let message = try await socket.receive()
          guard let self, self.socket === socket, mode == .webSocket else { return }
          onMessage?(message)
        } catch {
          guard let self, self.socket === socket else { return }
          return fail(socket.closeCode.rawValue)
        }
      }
    }
  }

  func send(_ envelope: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: envelope), let text = String(data: data, encoding: .utf8) else { return }
    switch mode {
    case .webRTC: rtc?.send(text)
    case .webSocket: socket?.send(.string(text)) { _ in }
    case .connecting, .closed: break
    }
  }

  func perform(operationId: String, control: [String: String]) async -> Bool {
    switch mode {
    case .webRTC: await rtc?.requestControl(operationId: operationId, control: control) ?? false
    case .webSocket: await SimulatorRemote.control(viewer, operationId: operationId, control: control, session: session)
    case .connecting, .closed: false
    }
  }

  func close() {
    guard mode != .closed else { return }
    mode = .closed
    rtc?.close(); rtc = nil; receiving?.cancel(); receiving = nil
    socket?.cancel(with: .goingAway, reason: nil); socket = nil
    session.invalidateAndCancel()
  }

  private func fail(_ code: Int) { if mode != .closed { close(); onClose?(code) } }

  private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
  }
}
