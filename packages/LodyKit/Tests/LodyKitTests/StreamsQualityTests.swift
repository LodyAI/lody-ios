import Foundation
import XCTest
@testable import LodyKit

final class StreamsQualityTests: XCTestCase {
  func testOnlyBoundedRouteStatisticsReachExport() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = DiagnosticsStore(directory: root, process: .app)
    store.recordStreamsQuality(route: "tokyo", code: "wifi:ack:3:220:430")
    store.recordStreamsQuality(route: "direct", code: "cellular:heartbeat_timeout:1:0:0")
    store.recordStreamsQuality(route: "private-address", code: "wifi:ack:1:2:2")
    for bad in ["wifi:ack:1:2:1", "wifi:ack:0:0:0", "wifi:ack:1:2:600001", "wifi:ack:1:2:2:secret",
                "unknown:ack:1:1:2", "wifi:payload:1:1:2", "wifi:ack:1:token:2"] {
      store.recordStreamsQuality(route: "gcp", code: bad)
    }
    store.flush()
    let url = try store.export(since: 3600)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let data = try String(contentsOf: url, encoding: .utf8)
    let rows = try data.split(separator: "\n").filter { $0.hasPrefix("{") }.map {
      try XCTUnwrap(try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
    }
    XCTAssertEqual(rows.count, 2)
    let fields = try XCTUnwrap(rows.first?["fields"] as? [String: String])
    XCTAssertEqual(fields, ["route": "tokyo", "interface": "wifi", "routeEvent": "ack", "count": "3",
                            "meanMs": "220", "maxMs": "430"])
    XCTAssertTrue(data.contains("heartbeat_timeout"))
    XCTAssertFalse(data.contains("private-address"))
    XCTAssertFalse(data.contains("secret"))
  }
}
