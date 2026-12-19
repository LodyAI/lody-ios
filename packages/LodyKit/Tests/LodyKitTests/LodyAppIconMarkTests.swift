import XCTest
@testable import LodyKit

final class LodyAppIconMarkTests: XCTestCase {
  private var saved: String?
  private let defaults = UserDefaults(suiteName: "group.ai.lody.mobile")

  override func setUp() {
    super.setUp()
    saved = defaults?.string(forKey: "appIcon")
    defaults?.removeObject(forKey: "appIcon")
  }

  override func tearDown() {
    defaults?.set(saved, forKey: "appIcon")
    super.tearDown()
  }

  func testMarkFollowsMirroredIcon() {
    XCTAssertEqual(LodyAppIconMark.asset, "LodyLogo")
    XCTAssertTrue(LodyAppIconMark.save("Aqua"))
    XCTAssertEqual(LodyAppIconMark.asset, "LodyLogoAqua")
    XCTAssertFalse(LodyAppIconMark.save("Aqua"))
    XCTAssertTrue(LodyAppIconMark.save("default"))
    XCTAssertEqual(LodyAppIconMark.asset, "LodyLogo")
  }

  func testUnknownIconFallsBackToDefaultMark() {
    LodyAppIconMark.save("Retired")
    XCTAssertEqual(LodyAppIconMark.asset, "LodyLogo")
  }
}
