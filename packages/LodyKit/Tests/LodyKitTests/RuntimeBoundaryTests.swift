import LodyCore
import XCTest
@testable import LodyKit

final class RuntimeBoundaryTests: XCTestCase {
  func testOAuthHandoffUsesRFC7636S256AndBindsCallbacksToOneAttempt() throws {
    let handoff = NativeAuthHandoff(state: "current", verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
    XCTAssertEqual(handoff.challenge, "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    let callback = "lody://auth/mobile-callback?state=current&code=once"
    XCTAssertEqual(try handoff.code(from: XCTUnwrap(URL(string: callback))), "once")
    for address in [
      callback + "&state=current", callback + "&code=twice", callback + "&token=leaked",
      callback + "&error=oauth_failed", callback + "#fragment",
      "lody://auth/mobile-callback?state=expired&code=once",
      "lody://other/mobile-callback?state=current&code=once",
      "https://auth/mobile-callback?state=current&code=once",
    ] {
      let url = try XCTUnwrap(URL(string: address))
      XCTAssertThrowsError(try handoff.code(from: url), address)
    }
  }

  func testRestartAndHeartbeatCannotExtendForegroundStartupBudget() {
    var health = RuntimeHealth()
    health.started(at: 0)
    health.suspend(at: 10)
    health.suspend(at: 20)
    health.resume(at: 110)
    health.started(at: 110)
    health.acknowledged(at: 139)
    XCTAssertFalse(health.timedOut(at: 139))
    XCTAssertTrue(health.timedOut(at: 140))
    XCTAssertFalse(health.allowRestart(at: 140))
  }

  func testRestartBudgetExpiresOnRollingMinuteBoundary() {
    var health = RuntimeHealth()
    for time in [0.0, 12, 22] { XCTAssertTrue(health.allowRestart(at: time)) }
    XCTAssertFalse(health.allowRestart(at: 59.9))
    XCTAssertTrue(health.allowRestart(at: 60))
    XCTAssertFalse(health.allowRestart(at: 61))
  }

  @MainActor
  func testContentEvictionHonorsReadsAndSessionBoundaries() {
    let store = ContentStore(limit: 100)
    func put(_ size: Int, _ session: String) -> String {
      store.put(StoredContent(data: Data(count: size), kind: "text", path: "a", session: session, mimeType: nil))
    }
    let first = put(40, "a")
    let second = put(40, "b")
    XCTAssertNotNil(store.get(first))
    let third = put(40, "b")
    XCTAssertNil(store.get(second))
    store.clear(session: "b")
    XCTAssertNil(store.get(third))
    XCTAssertNotNil(store.get(first))
    XCTAssertEqual(store.totalBytes, 40)
    let large = put(150, "a")
    XCTAssertNil(store.get(first))
    XCTAssertNotNil(store.get(large))
    _ = put(1, "b")
    XCTAssertNil(store.get(large))
    XCTAssertEqual(store.totalBytes, 1)
  }

  func testPreviewResolvesFilesWithinTheDocumentNamespaceAndRedactsSecrets() throws {
    let path = "docs/intro page.html"
    let base = HTMLPreviewResource.url(path: path, host: "preview")
    let relative = try XCTUnwrap(URL(string: "../assets/app.js?v=1", relativeTo: base)).absoluteURL
    XCTAssertEqual(HTMLPreviewResource.path(relative, documentPath: path), "assets/app.js")
    let root = try XCTUnwrap(URL(string: "/assets/app.js", relativeTo: base)).absoluteURL
    XCTAssertNil(HTMLPreviewResource.path(root, documentPath: path))
    let source = Data("file:///Users/example/a%20b.png".utf8)
    let rewritten = HTMLPreviewResource.rewriteFileURLs(source, host: "preview")
    let local = try XCTUnwrap(URL(string: String(decoding: rewritten, as: UTF8.self)))
    XCTAssertEqual(local.scheme, "lody-preview")
    XCTAssertEqual(HTMLPreviewResource.path(local, documentPath: path), "/Users/example/a b.png")
    XCTAssertEqual(HTMLPreviewResource.safeReference("https://user:secret@example.com/a?token=secret#secret"),
                   "https://example.com/a")
  }
}
