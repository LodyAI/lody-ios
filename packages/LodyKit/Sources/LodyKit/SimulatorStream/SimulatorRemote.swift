import UIKit

/// The CLI gateway behind a Quick Tunnel: one fixed viewer, one device stream and typed controls.
enum SimulatorRemote {
  private static let session = URLSession(configuration: .ephemeral)
  private static let validButtons: Set<String> = ["home", "lock", "volume-up", "volume-down", "action"]

  static func endpoint(_ viewer: URL, _ name: String, query: [URLQueryItem] = [], websocket: Bool = false) -> URL? {
    guard let resolved = URL(string: name, relativeTo: viewer),
          var c = URLComponents(url: resolved, resolvingAgainstBaseURL: true) else { return nil }
    c.queryItems = (URLComponents(url: viewer, resolvingAgainstBaseURL: false)?.queryItems ?? []) + query
    if websocket { c.scheme = viewer.scheme == "https" ? "wss" : "ws" }
    return c.url
  }

  static func request(_ viewer: URL, _ address: URL, timeout: TimeInterval) -> URLRequest {
    var req = URLRequest(url: address, timeoutInterval: timeout)
    if let scheme = viewer.scheme, let host = viewer.host {
      req.setValue("\(scheme)://\(host)\(viewer.port.map { ":\($0)" } ?? "")", forHTTPHeaderField: "Origin")
    }
    return req
  }

  static func control(_ viewer: URL, operationId: String, control: [String: String], session: URLSession? = nil) async -> Bool {
    guard let address = endpoint(viewer, "control"),
          let body = try? JSONSerialization.data(withJSONObject: ["operationId": operationId, "requestId": UUID().uuidString, "control": control]) else { return false }
    var post = request(viewer, address, timeout: 12)
    post.httpMethod = "POST"; post.setValue("application/json", forHTTPHeaderField: "Content-Type"); post.httpBody = body
    guard let (data, res) = try? await (session ?? Self.session).data(for: post),
          (res as? HTTPURLResponse)?.statusCode == 200,
          let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
    return result["success"] as? Bool == true
  }

  private struct Geometry: Decodable {
    struct Screen: Decodable { let x, y, width, height, radius: Double }
    struct Button: Decodable { let x, y, width, height: Double; let button: String }
    let width, height: Double; let screen: Screen; let buttons: [Button]?
  }

  @MainActor static func exterior(_ viewer: URL) async -> SimulatorExterior? {
    func read(_ name: String, limit: Int) async -> Data? {
      guard let address = endpoint(viewer, name),
            let (data, res) = try? await session.data(for: request(viewer, address, timeout: 12)),
            (res as? HTTPURLResponse)?.statusCode == 200, data.count <= limit else { return nil }
      return data
    }
    async let jsonTask = read("exterior.json", limit: 64 * 1024)
    async let pngTask = read("bezel.png", limit: 4 * 1024 * 1024)
    guard let json = await jsonTask, let png = await pngTask,
          let g = try? JSONDecoder().decode(Geometry.self, from: json),
          let image = UIImage(data: png, scale: 1), let px = image.cgImage,
          g.width > 0, g.height > 0, g.width <= 16384, g.height <= 16384, px.width == Int(g.width), px.height == Int(g.height),
          g.screen.x >= 0, g.screen.y >= 0, g.screen.width > 0, g.screen.height > 0,
          g.screen.radius >= 0, g.screen.radius <= min(g.screen.width, g.screen.height) / 2 else { return nil }
    let bounds = CGRect(x: 0, y: 0, width: g.width, height: g.height)
    let screen = CGRect(x: g.screen.x, y: g.screen.y, width: g.screen.width, height: g.screen.height)
    guard bounds.contains(screen) else { return nil }
    let buttons = (g.buttons ?? []).prefix(16).compactMap { b -> (id: String, frame: CGRect)? in
      let f = CGRect(x: b.x, y: b.y, width: b.width, height: b.height)
      guard validButtons.contains(b.button), b.x >= 0, b.y >= 0, b.width > 0, b.height > 0, bounds.contains(f) else { return nil }
      return (b.button, f)
    }
    return SimulatorExterior(size: bounds.size, screen: screen, radius: g.screen.radius, buttons: buttons, image: image)
  }
}
