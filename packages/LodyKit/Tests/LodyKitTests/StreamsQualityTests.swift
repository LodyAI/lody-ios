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

  func testErrorDetailAndProvenanceAllowlistPersistsSafeDetailsAndDropsSensitiveValues() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = DiagnosticsStore(directory: root, process: .app)

    store.record("session-sync", "read_retry", fields: [
      "session": DiagnosticsStore.correlation("secret-session"),
      "readStage": "bootstrap",
      "syncCode": "internal_error",
      "failureKind": "local_crdt",
      "errorSource": "crdt",
      "errorStage": "crdt_apply",
      "errorOp": "join",
      "originalCode": "bad_request",
      "httpStatus": "502",
      "retryable": "false",
      "errorName": "RuntimeError",
      "errorDetail": "join first sync failed: memory access out of bounds",
    ])
    for unsafe in [
      "Bearer secret-jwt",
      "https://streams.lody.ai/ds/lody/ws:meta",
      "user@example.com failed",
      "eyJhbGciOiJIUzI1NiJ9.payload.sig",
      "session 123e4567-e89b-12d3-a456-426614174000 failed",
      "open /Users/alice/secret.txt failed",
      "token=supersecret",
      "line1\nline2",
      String(repeating: "a", count: 201),
    ] {
      store.record("session-sync", "read_retry", fields: [
        "syncCode": "internal_error",
        "errorDetail": unsafe,
      ])
    }
    store.flush()

    let url = try store.export(since: 3600)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let data = try String(contentsOf: url, encoding: .utf8)
    let rows = try data.split(separator: "\n").filter { $0.hasPrefix("{") }.map {
      try XCTUnwrap(try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
    }
    XCTAssertEqual(rows.count, 10)
    let first = try XCTUnwrap(rows[0]["fields"] as? [String: String])
    XCTAssertEqual(first["failureKind"], "local_crdt")
    XCTAssertEqual(first["errorSource"], "crdt")
    XCTAssertEqual(first["errorStage"], "crdt_apply")
    XCTAssertEqual(first["errorOp"], "join")
    XCTAssertEqual(first["originalCode"], "bad_request")
    XCTAssertEqual(first["httpStatus"], "502")
    XCTAssertEqual(first["retryable"], "false")
    XCTAssertEqual(first["errorName"], "RuntimeError")
    XCTAssertEqual(first["errorDetail"], "join first sync failed: memory access out of bounds")
    for row in rows.dropFirst() {
      let fields = try XCTUnwrap(row["fields"] as? [String: String])
      XCTAssertNil(fields["errorDetail"], "Expected unsafe errorDetail to be dropped: \(fields)")
    }
    XCTAssertFalse(data.contains("secret-jwt"))
    XCTAssertFalse(data.contains("streams.lody.ai"))
    XCTAssertFalse(data.contains("user@example.com"))
    XCTAssertFalse(data.contains("/Users/alice"))
  }
}
