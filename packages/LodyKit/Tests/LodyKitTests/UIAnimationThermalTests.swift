import SwiftUI
import UIKit
import XCTest
import LodyDesignSystem
@testable import LodyKit

@MainActor
private final class LayoutInvalidationSpyFlowLayout: UICollectionViewFlowLayout {
  var invalidationCount = 0

  override func invalidateLayout() {
    invalidationCount += 1
    super.invalidateLayout()
  }

  override func invalidateLayout(with context: UICollectionViewLayoutInvalidationContext) {
    invalidationCount += 1
    super.invalidateLayout(with: context)
  }
}

@MainActor
final class UIAnimationThermalTests: XCTestCase {
  func testScrollToLatestSpinsOnlyWhileVisibleAndWorking() throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
    window.makeKeyAndVisible()
    let overlay = ChatOverlay(frame: window.bounds)
    window.addSubview(overlay)
    UIView.performWithoutAnimation {
      overlay.scrollVisible = true
      overlay.layoutIfNeeded()
    }
    let button = try XCTUnwrap(overlay.hitTest(CGPoint(x: 296, y: 29), with: nil) as? UIButton)
    XCTAssertEqual(button.accessibilityIdentifier, "chat-scroll-to-bottom")
    let ring = try XCTUnwrap(button.layer.sublayers?.compactMap { $0 as? CAShapeLayer }.first)
    XCTAssertTrue(ring.isHidden)
    overlay.working = true
    XCTAssertFalse(ring.isHidden)
    XCTAssertEqual(ring.strokeEnd, UIAccessibility.isReduceMotionEnabled ? 1 : 0.25)
    let spins = !UIAccessibility.isReduceMotionEnabled && UIApplication.shared.applicationState == .active
    XCTAssertEqual(ring.animation(forKey: "lody.spin") != nil, spins)
    overlay.scrollVisible = false
    XCTAssertNil(ring.animation(forKey: "lody.spin"))
    overlay.scrollVisible = true
    XCTAssertEqual(ring.animation(forKey: "lody.spin") != nil, spins)
    overlay.removeFromSuperview()
    XCTAssertNil(ring.animation(forKey: "lody.spin"))
    window.addSubview(overlay)
    overlay.working = false
    XCTAssertTrue(ring.isHidden)
    XCTAssertNil(button.accessibilityValue)
    XCTAssertNil(ring.animation(forKey: "lody.spin"))
  }

  func testChatNumericTextHostPausesModelShinesWhenDetachedAndDisplayInactive() {
    let host = ChatNumericTextHost(frame: CGRect(x: 0, y: 0, width: 240, height: 24))
    let text = NSAttributedString(string: "Running 2 commands", attributes: [
      .font: UIFont.systemFont(ofSize: 13),
      .foregroundColor: UIColor.secondaryLabel,
    ])

    // Detached host keeps desiredShines without ticking model.shines.
    host.apply(text: text, animated: false, shines: true)
    XCTAssertTrue(host.desiredShines)
    XCTAssertFalse(host.model.shines)

    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
    window.makeKeyAndVisible()
    window.addSubview(host)
    XCTAssertTrue(host.model.shines)

    // Offscreen collection cell pause (`didEndDisplaying` -> `setDisplayActive(false)`).
    host.setDisplayActive(false)
    XCTAssertTrue(host.desiredShines)
    XCTAssertFalse(host.model.shines)

    // Scrolling back onscreen (`willDisplay` -> `setDisplayActive(true)`).
    host.setDisplayActive(true)
    XCTAssertTrue(host.model.shines)

    // Detaching from window pauses again; re-attaching resumes.
    host.removeFromSuperview()
    XCTAssertFalse(host.model.shines)
    window.addSubview(host)
    XCTAssertTrue(host.model.shines)

    host.reset()
    XCTAssertFalse(host.desiredShines)
    XCTAssertFalse(host.model.shines)
  }

  func testLodyStatusGlyphViewStopsSpinningWhenHidden() {
    XCTAssertTrue(LodyStatusGlyphView.rotates(kind: .live, reduceMotion: false, inWindow: true))
    XCTAssertFalse(LodyStatusGlyphView.rotates(kind: .live, reduceMotion: false, inWindow: true, isHidden: true))

    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 120, height: 120))
    window.makeKeyAndVisible()

    let glyph = LodyStatusGlyphView(kind: .live)
    glyph.frame = CGRect(x: 0, y: 0, width: 14, height: 14)
    window.addSubview(glyph)
    glyph.layoutIfNeeded()

    func isSpinning(_ view: UIView) -> Bool {
      view.layer.sublayers?.contains { ($0.animationKeys() ?? []).contains("lody.spin") } == true
    }

    if !UIAccessibility.isReduceMotionEnabled {
      XCTAssertTrue(isSpinning(glyph))
      glyph.isHidden = true
      XCTAssertFalse(isSpinning(glyph))
      glyph.isHidden = false
      XCTAssertTrue(isSpinning(glyph))
    }

    // ConversationTreeRow hides its `.live` glyph underneath `LodyWorkingGrid`; the hidden glyph must not spin.
    let treeRow = ConversationTreeRow(frame: CGRect(x: 0, y: 0, width: 300, height: 44))
    window.addSubview(treeRow)
    treeRow.glyph.kind = .live
    treeRow.layoutSubviews()
    XCTAssertTrue(treeRow.glyph.isHidden)
    XCTAssertFalse(isSpinning(treeRow.glyph))
  }

  func testLodyWorkingGridUsesCoreAnimationLayersAndPausesWhenDetached() {
    func animatedTileCount(in layer: CALayer) -> Int {
      let own = (layer.animationKeys() ?? []).contains("lody.workingGrid.pulse") ? 1 : 0
      return own + (layer.sublayers ?? []).reduce(0) { $0 + animatedTileCount(in: $1) }
    }

    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 120, height: 120))
    window.makeKeyAndVisible()
    let host = UIHostingController(rootView: LodyWorkingGrid(size: 16))
    host.view.frame = CGRect(x: 0, y: 0, width: 32, height: 32)
    window.addSubview(host.view)
    // didMoveToWindow installs and removes the animations synchronously. Driving
    // the whole application run loop here also drains unrelated pending work.
    window.layoutIfNeeded()
    host.view.layoutIfNeeded()
    XCTAssertTrue(host.view.window === window)

    if UIApplication.shared.applicationState == .active && !UIAccessibility.isReduceMotionEnabled {
      XCTAssertEqual(animatedTileCount(in: host.view.layer), 9)

      NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
      XCTAssertEqual(animatedTileCount(in: host.view.layer), 0)

      NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
      XCTAssertEqual(animatedTileCount(in: host.view.layer), 9)
    }

    host.view.removeFromSuperview()
    XCTAssertNil(host.view.window)
    XCTAssertEqual(animatedTileCount(in: host.view.layer), 0)
  }

  func testWorkDurationTimerUpdatesDurationTextWithoutInvalidatingCollectionLayout() async throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let view = LodyChatView(frame: window.bounds)
    let spyLayout = LayoutInvalidationSpyFlowLayout()
    spyLayout.minimumLineSpacing = 0
    spyLayout.minimumInteritemSpacing = 0
    spyLayout.sectionInset = UIEdgeInsets(
      top: ChatReadingColumn.sectionTop,
      left: ChatReadingColumn.cellMargin,
      bottom: ChatReadingColumn.sectionBottom,
      right: ChatReadingColumn.cellMargin
    )
    view.collection.collectionViewLayout = spyLayout
    window.addSubview(view)
    window.makeKeyAndVisible()
    await waitForApplyToSettle(view)

    let json = """
    [
      {"id":"u1","role":"user","status":"handled","finished":true,"startedAt":1700000000000,
       "items":[{"itemId":"ut1","type":"text","text":"Check overheating"}]},
      {"id":"a1","role":"assistant","status":"running","finished":false,"userTurnId":"u1",
       "startedAt":1700000001000,
       "items":[{"itemId":"t1","type":"text","text":"Working..."}]}
    ]
    """
    view.transcript.entries = try PreparedChatEntries.decode(json)
    view.applyRows()
    await waitForApplyToSettle(view)
    view.layoutIfNeeded()
    view.collection.layoutIfNeeded()

    let durationID = "u1:duration"
    let initialRow = try XCTUnwrap(view.rows[durationID])
    let baseline = try XCTUnwrap(view.workDurationBaselines[durationID])
    let indexPath = try XCTUnwrap(view.dataSource.indexPath(for: durationID))
    let cell = try XCTUnwrap(view.collection.cellForItem(at: indexPath) as? ChatCell)
    let title = try XCTUnwrap(cell.processTitle)
    XCTAssertEqual(title.attributedText.string, initialRow.text)
    let shineTimer = title.timer
    if UIApplication.shared.applicationState == .active && !UIAccessibility.isReduceMotionEnabled {
      XCTAssertNotNil(shineTimer)
      XCTAssertEqual(title.timerInterval, 1.0 / 30, accuracy: 0.0001)
    }

    if UIApplication.shared.applicationState == .active {
      XCTAssertNotNil(view.workDurationTimer)
    }

    spyLayout.invalidationCount = 0
    let changed = view.tickWorkDuration(now: baseline.projectedAt + 5_000)
    XCTAssertTrue(changed)
    let updatedRow = try XCTUnwrap(view.rows[durationID])
    XCTAssertNotEqual(updatedRow.text, initialRow.text)
    XCTAssertEqual(title.attributedText.string, updatedRow.text)
    XCTAssertTrue(title.timer === shineTimer)
    XCTAssertEqual(spyLayout.invalidationCount, 0)

    NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    XCTAssertNil(view.workDurationTimer)
  }

  func testDurationShinesOnlyWhileRunningAndVisible() throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 120))
    let cell = ChatCell(frame: window.bounds)
    window.addSubview(cell)
    window.makeKeyAndVisible()
    var row = ChatRow(id: "u1:duration", entryID: "a1", kind: "duration", text: "Working for 2s", running: true)
    cell.configure(row, text: NSAttributedString())
    let title = try XCTUnwrap(cell.processTitle)
    let animates = UIApplication.shared.applicationState == .active && !UIAccessibility.isReduceMotionEnabled
    XCTAssertEqual(title.timer != nil, animates)
    XCTAssertTrue(cell.label.isHidden)
    XCTAssertNil(cell.messageContent.numericTextIfLoaded)

    cell.setDisplayActive(false)
    XCTAssertNil(title.timer)
    cell.setDisplayActive(true)
    XCTAssertEqual(title.timer != nil, animates)

    row.running = false
    row.text = "Worked for 2s"
    cell.configure(row, text: NSAttributedString())
    XCTAssertNil(title.timer)
    XCTAssertEqual(title.attributedText.string, row.text)
    XCTAssertFalse(title.isHidden)

    row.running = true
    cell.configure(row, text: NSAttributedString())
    cell.prepareForReuse()
    XCTAssertNil(title.timer)
  }

  func testChatFadeLabelViewCapsShineAt30FpsAndPausesOffscreenOrInactive() {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 120))
    window.makeKeyAndVisible()
    let label = ChatFadeLabelView(frame: CGRect(x: 0, y: 0, width: 300, height: 30))
    label.attributedText = NSAttributedString(string: "Streaming response", attributes: [
      .font: UIFont.systemFont(ofSize: 15),
    ])
    window.addSubview(label)
    label.setShine(true)

    if UIApplication.shared.applicationState == .active && !UIAccessibility.isReduceMotionEnabled {
      XCTAssertNotNil(label.timer)
      XCTAssertEqual(label.timerInterval, 1.0 / 30, accuracy: 0.0001)

      label.setDisplayActive(false)
      XCTAssertNil(label.timer)

      label.setDisplayActive(true)
      XCTAssertNotNil(label.timer)

      NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
      XCTAssertNil(label.timer)

      NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
      XCTAssertNotNil(label.timer)
    }

    label.removeFromSuperview()
    XCTAssertNil(label.timer)
  }

  func testChatFadeLabelViewPausesActiveFadeTimerWhenDisplayInactive() {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 120))
    window.makeKeyAndVisible()
    let label = ChatFadeLabelView(frame: CGRect(x: 0, y: 0, width: 300, height: 30))
    window.addSubview(label)
    let first = NSAttributedString(string: "Hello", attributes: [.font: UIFont.systemFont(ofSize: 15)])
    let second = NSAttributedString(string: "Hello streaming world", attributes: [.font: UIFont.systemFont(ofSize: 15)])
    label.prepare(animate: false, reset: true)
    label.attributedText = first
    label.prepare(animate: true, reset: false)
    label.attributedText = second

    if UIApplication.shared.applicationState == .active && !UIAccessibility.isReduceMotionEnabled {
      XCTAssertNotNil(label.timer)
      label.setDisplayActive(false)
      XCTAssertNil(label.timer)
      label.setDisplayActive(true)
      XCTAssertNotNil(label.timer)
    }
    label.removeFromSuperview()
    XCTAssertNil(label.timer)
  }

  func testConversationTabStripWithOpaqueFadeColorUsesOverlaysWithoutLayerMask() {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 220, height: 80))
    window.makeKeyAndVisible()
    let strip = ConversationTabStrip(frame: CGRect(x: 0, y: 0, width: 200, height: 36))
    strip.fadeColor = .lodyBackground
    window.addSubview(strip)
    strip.configure(
      (1...6).map { i in
        ConversationTabStrip.Item(
          id: "tab-\(i)",
          title: "Long Conversation Tab Title \(i)",
          current: i == 3
        )
      }
    )
    strip.layoutIfNeeded()
    XCTAssertNil(strip.layer.mask, "Opaque tab strip must use direct LodyEdgeFade overlays without CALayer.mask")
    XCTAssertTrue(strip.fadesLeading || strip.fadesTrailing, "Overflowing tabs should activate edge fades")
  }

  func testSimulatorStreamViewSkipsForegroundReconnectWhenOffscreenAndReconnectsOnAttach() {
    let streamID = "thermal-test-\(UUID().uuidString)"
    let json = """
    {"streamId":"\(streamID)","url":"https://127.0.0.1:1/stream","udid":"sim-1","name":"iPhone"}
    """
    guard let stream = SimulatorStreamView.shared(json) else {
      XCTFail("Expected SimulatorStreamView")
      return
    }
    defer { stream.stop() }
    XCTAssertTrue(stream.hasActiveConnection)

    stream.handleDidEnterBackground()
    XCTAssertFalse(stream.hasActiveConnection)

    // Detached offscreen stream must NOT reconnect on foreground.
    stream.handleWillEnterForeground()
    XCTAssertFalse(stream.hasActiveConnection)

    // Attaching to a window reconnects lazily.
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
    window.makeKeyAndVisible()
    window.addSubview(stream)
    XCTAssertTrue(stream.hasActiveConnection)

    // Reconnecting on foreground succeeds when attached to a window.
    stream.handleDidEnterBackground()
    XCTAssertFalse(stream.hasActiveConnection)
    stream.handleWillEnterForeground()
    XCTAssertTrue(stream.hasActiveConnection)
  }

  func testChatCellLazilyInstantiatesNumericTextOnlyForSummaryRows() {
    let cell = ChatCell(frame: CGRect(x: 0, y: 0, width: 360, height: 60))
    let text = NSAttributedString(string: "Hello")
    cell.configure(ChatRow(id: "u1:user", entryID: "u1", kind: "user", text: "Hello"), text: text)
    XCTAssertNil(cell.messageContent.numericTextIfLoaded)

    cell.configure(ChatRow(id: "u1:duration", entryID: "u1", kind: "duration", text: "Worked for 3s"), text: NSAttributedString())
    XCTAssertNil(cell.messageContent.numericTextIfLoaded)

    cell.configure(ChatRow(id: "a1:process", entryID: "a1", kind: "summary", text: "Read 2 files"), text: text)
    XCTAssertNotNil(cell.messageContent.numericTextIfLoaded)
  }

  private func waitForApplyToSettle(_ view: LodyChatView) async {
    let deadline = Date().addingTimeInterval(5)
    while (view.applying || view.needsApply) && Date() < deadline {
      await Task.yield()
    }
  }
}
