import UIKit
import XCTest
@testable import LodyKit

@MainActor
final class ComposerCollapsedMarkLayoutTests: XCTestCase {
  private var window: UIWindow!

  override func tearDown() async throws {
    window?.isHidden = true
    window = nil
  }

  private func findView(withIdentifier id: String, in view: UIView) -> UIView? {
    if view.accessibilityIdentifier == id { return view }
    for child in view.subviews {
      if let found = findView(withIdentifier: id, in: child) { return found }
    }
    return nil
  }

  func testCollapsedMarkStaysAlignedAndUncompressedBesideUsageWithLongPlaceholder() {
    window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let composer = ChatComposerView(frame: CGRect(x: 0, y: 700, width: 390, height: 80))
    composer.cardStyle = true
    composer.restsCollapsed = true
    composer.setComposerState(#"""
    {
      "editable": true,
      "canSend": true,
      "sending": false,
      "running": true,
      "canStop": true,
      "notice": "",
      "placeholder": "Work with GPT - Astra Medium Long Name",
      "usage": {
        "context": {
          "used": 90000,
          "size": 200000
        }
      }
    }
    """#)
    composer.setComposerOptions(#"""
    {
      "agentAsset": "agent-codex",
      "agentName": "GPT - Astra Medium",
      "models": []
    }
    """#)
    window.addSubview(composer)
    window.makeKeyAndVisible()

    let markButton = try! XCTUnwrap(findView(withIdentifier: "session-model-collapsed", in: composer) as? UIButton)
    let usageButton = try! XCTUnwrap(findView(withIdentifier: "session-usage", in: composer) as? UIButton)
    let sendButton = try! XCTUnwrap(findView(withIdentifier: "session-stop", in: composer) as? UIButton)

    // In LodyKitTests, the app asset catalog is not in Bundle.main, so apply the same 20x20 configuration if needed.
    if markButton.configuration?.image == nil {
      let image = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 20)).image { ctx in
        UIColor.label.setFill()
        ctx.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
      }.withRenderingMode(.alwaysOriginal)
      var config = UIButton.Configuration.plain()
      config.image = image
      config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 18, bottom: 0, trailing: 6)
      markButton.configuration = config
    }

    composer.setNeedsLayout()
    composer.layoutIfNeeded()

    let markFrame = markButton.convert(markButton.bounds, to: composer)
    let usageFrame = usageButton.convert(usageButton.bounds, to: composer)
    let sendFrame = sendButton.convert(sendButton.bounds, to: composer)
    let imageView = try! XCTUnwrap(markButton.imageView)
    let imageFrame = imageView.convert(imageView.bounds, to: composer)

    // 1. collapsedMark must keep its full 44pt width (18 + 20 + 6), never compressed by a long placeholder.
    XCTAssertEqual(markFrame.width, 44, accuracy: 1, "collapsedMark frame=\(markFrame), imageFrame=\(imageFrame), usageFrame=\(usageFrame)")
    // 2. Its image must sit completely to the left of usageButton (never overlapping 45%).
    XCTAssertLessThanOrEqual(imageFrame.maxX, usageFrame.minX + 0.5, "imageFrame=\(imageFrame) overlaps usageFrame=\(usageFrame)")
    // 3. Its image must be vertically centered with sendButton and usageButton.
    XCTAssertEqual(imageFrame.midY, sendFrame.midY, accuracy: 1.5, "imageFrame=\(imageFrame) not centered with sendFrame=\(sendFrame)")
  }
}
