import UIKit
import XCTest
@testable import LodyKit

@MainActor
private final class InlineCompletionDataSource: UICollectionViewDiffableDataSource<String, String> {
  var depth = 0
  var nestedApply = false
  var onFirstCompletion: (() -> Void)?
  var onSecondCompletion: (() -> Void)?
  var applications = 0

  override func apply(
    _ snapshot: NSDiffableDataSourceSnapshot<String, String>,
    animatingDifferences: Bool = true,
    completion: (() -> Void)? = nil
  ) {
    depth += 1
    nestedApply = nestedApply || depth > 1
    applications += 1
    let application = applications
    // UIKit permits an inline completion. Force that timing while still applying
    // the real snapshot to UIKit, so the regression does not depend on scheduling.
    super.apply(snapshot, animatingDifferences: false)
    if application == 1 { onFirstCompletion?() }
    completion?()
    if application == 2 { onSecondCompletion?() }
    depth -= 1
  }
}

@MainActor
final class ChatSnapshotReentrancyTests: XCTestCase {
  func testInlineSnapshotCompletionDefersReentrantUpdate() async throws {
    let view = LodyChatView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    view.collection.register(UICollectionViewCell.self, forCellWithReuseIdentifier: "test")
    let source = InlineCompletionDataSource(collectionView: view.collection) { collection, index, _ in
      collection.dequeueReusableCell(withReuseIdentifier: "test", for: index)
    }
    view.dataSource = source
    let first = try entries("first")
    let latest = try entries("latest")
    view.transcript.entries = first
    let completed = expectation(description: "queued snapshot committed")
    var enteredCompletion = false
    source.onFirstCompletion = {
      enteredCompletion = true
      XCTAssertTrue(view.applying)
      view.transcript.entries = latest
      view.applyRows()
      XCTAssertTrue(view.needsApply)
    }
    source.onSecondCompletion = { completed.fulfill() }
    view.applyRows()
    XCTAssertTrue(enteredCompletion, "The test must inject its update inside the first apply")
    await fulfillment(of: [completed], timeout: 5)
    XCTAssertFalse(source.nestedApply, "A completion must not start another snapshot before apply returns")
    let actual = source.snapshot().itemIdentifiers.compactMap { view.rows[$0]?.text }
    XCTAssertTrue(actual.contains("latest"), "The queued snapshot must contain the newest transcript")
    XCTAssertFalse(actual.contains("first"))
  }

  func testCompactSheetAndProcessBackgroundFollowSystemGlassSupport() {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let spec = ShellPageSpec(
      title: "Activity", style: "formSheet", animation: "none",
      dismissible: true, headerShown: true, headerVariant: "transparent"
    )
    let page = LodyPageController(spec: spec, inSheet: true, content: UIViewController())
    let navigation = UINavigationController(rootViewController: page)
    navigation.modalPresentationStyle = .formSheet
    window.rootViewController = navigation
    window.makeKeyAndVisible()
    page.loadViewIfNeeded()
    page.beginAppearanceTransition(true, animated: false)
    page.endAppearanceTransition()

    let chat = LodyChatView(frame: window.bounds)
    window.addSubview(chat)
    chat.setProcessEntryID("entry-1")

    let lightTraits = UITraitCollection(userInterfaceStyle: .light)
    let darkTraits = UITraitCollection(userInterfaceStyle: .dark)

    if #available(iOS 26.0, *) {
      XCTAssertEqual(page.view.backgroundColor, .clear)
      XCTAssertNil(page.navigationItem.standardAppearance?.backgroundEffect)
      XCTAssertEqual(chat.backgroundColor, .clear)
    } else {
      for traits in [lightTraits, darkTraits] {
        var pageAlpha: CGFloat = 0
        page.view.backgroundColor?.resolvedColor(with: traits).getRed(nil, green: nil, blue: nil, alpha: &pageAlpha)
        XCTAssertGreaterThan(pageAlpha, 0.99)
      }
      XCTAssertNil(page.navigationItem.scrollEdgeAppearance?.backgroundEffect)
      XCTAssertNotNil(page.navigationItem.standardAppearance?.backgroundEffect)

      XCTAssertEqual(
        chat.backgroundColor?.resolvedColor(with: lightTraits),
        UIColor.lodyBackground.resolvedColor(with: lightTraits)
      )
      XCTAssertEqual(
        chat.backgroundColor?.resolvedColor(with: darkTraits),
        UIColor.lodyBackground.resolvedColor(with: darkTraits)
      )
    }

    let overlaySpec = ShellPageSpec(
      title: "Overlay", style: "overFullScreen", animation: "none",
      dismissible: true, headerShown: false, headerVariant: "transparent"
    )
    let overlay = LodyPageController(spec: overlaySpec, inSheet: true, content: UIViewController())
    let overlayNav = UINavigationController(rootViewController: overlay)
    overlayNav.modalPresentationStyle = .overFullScreen
    window.rootViewController = overlayNav
    overlay.loadViewIfNeeded()
    overlay.beginAppearanceTransition(true, animated: false)
    overlay.endAppearanceTransition()
    XCTAssertEqual(overlay.view.backgroundColor, .clear)
  }

  private func entries(_ text: String) throws -> [ChatEntry] {
    let json = """
    [{"id":"message","role":"user","status":"completed","finished":true,
      "items":[{"itemId":"text","type":"text","text":"\(text)"}]}]
    """
    return try JSONDecoder().decode([ChatEntry].self, from: Data(json.utf8))
  }

  func testLiveStatusEnvelopeParsingAndLabelsCoverIntermediateStages() async throws {
    let envelope = SessionEnvelope.prepare("""
    {"v":1,"status":"live","revision":4,"liveStatus":{"type":"initializing","stage":"resuming","detail":"Resuming agent session"},"entries":[]}
    """)
    XCTAssertEqual(
      envelope?.liveStatus,
      SessionLiveStatus(type: "initializing", stage: "resuming", detail: "Resuming agent session")
    )
    XCTAssertEqual(
      SessionLiveStatusLabel.text(for: envelope?.liveStatus),
      String(localized: "native.chat.liveStatus.resuming", bundle: .lody)
    )
    XCTAssertEqual(
      SessionLiveStatusLabel.text(for: SessionLiveStatus(type: "initializing", stage: "acp", detail: "Starting agent process")),
      String(localized: "native.chat.liveStatus.startingAgent", bundle: .lody)
    )
    XCTAssertEqual(
      SessionLiveStatusLabel.text(for: SessionLiveStatus(type: "initializing", stage: "git-clone", detail: "Cloning repository")),
      String(localized: "native.chat.liveStatus.cloningRepo", bundle: .lody)
    )
    XCTAssertEqual(
      SessionLiveStatusLabel.text(for: SessionLiveStatus(type: "initializing", stage: "git-clone", detail: "Preparing worktree")),
      String(localized: "native.chat.liveStatus.preparingWorktree", bundle: .lody)
    )
    XCTAssertEqual(
      SessionLiveStatusLabel.text(for: SessionLiveStatus(
        type: "initializing",
        stage: "git-clone",
        detail: #"lody-project-prep:{"step":"member","done":1,"total":3,"path":"apps/web"}"#
      )),
      String.localizedStringWithFormat(
        String(localized: "native.chat.liveStatus.projectPrep.member", bundle: .lody),
        1, 3, "apps/web"
      )
    )
    XCTAssertEqual(
      SessionLiveStatusLabel.text(for: SessionLiveStatus(type: "initializing", stage: "managed-runtime", detail: "Downloading Codex runtime 42%")),
      "Downloading Codex runtime 42%"
    )
    XCTAssertEqual(
      SessionLiveStatusLabel.text(for: SessionLiveStatus(type: "running", phase: "finalizing")),
      String(localized: "native.chat.liveStatus.finalizing", bundle: .lody)
    )
    XCTAssertNil(SessionLiveStatusLabel.text(for: SessionLiveStatus(type: "running")))
    XCTAssertEqual(ChatOverlay.slot(connection: "connecting"), .connecting)
    XCTAssertEqual(ChatOverlay.slot(connection: "connecting", liveStatus: "Resuming session…"), .progress("Resuming session…"))

    let view = LodyChatView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    view.collection.register(UICollectionViewCell.self, forCellWithReuseIdentifier: "test")
    let source = InlineCompletionDataSource(collectionView: view.collection) { collection, index, _ in
      collection.dequeueReusableCell(withReuseIdentifier: "test", for: index)
    }
    let cleared = expectation(description: "live status row cleared")
    source.onSecondCompletion = { cleared.fulfill() }
    view.dataSource = source
    view.transcript.entries = try entries("continue please")
    view.setLiveStatusLabel("Starting agent process…")
    XCTAssertEqual(view.rows["__live_status__:duration"]?.text, "Starting agent process…")
    view.setLiveStatusLabel(nil)
    await fulfillment(of: [cleared], timeout: 5)
    XCTAssertNil(view.rows["__live_status__:duration"])
  }
}
