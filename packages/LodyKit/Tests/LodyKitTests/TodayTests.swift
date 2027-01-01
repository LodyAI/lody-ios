import LodyCore
import XCTest
@testable import LodyKit

@MainActor
final class TodayTests: XCTestCase {
  override func setUp() async throws {
    try await super.setUp()
    resetPreferences()
  }

  override func tearDown() async throws {
    resetPreferences()
    try await super.tearDown()
  }

  private func resetPreferences() {
    UserDefaults.standard.removeObject(forKey: "experimentalFeaturesEnabled")
    UserDefaults.standard.removeObject(forKey: "todayExperimentEnabled")
    TodayPinnedPreferences.resetForTesting()
  }

  func testBackspaceAtStartClearsAToDoBeforeMerging() {
    func row(_ todo: TodayTodo?) -> TodayNodeRow {
      TodayNodeRow(
        id: "n-1", parentId: nil, depth: 0, text: "b", mentions: [],
        collapsed: false, hasChildren: false, descendantCount: 0, todo: todo
      )
    }
    let clear = RuntimeContract.TodayCommand.setTodo(
      .init(ids: ["n-1"], state: RuntimeContract.TodayCommandSetTodoState.none)
    )
    XCTAssertEqual(todayBackspaceAtStartCommand(nodeId: "n-1", row: row(.todo), within: "root"), clear)
    XCTAssertEqual(todayBackspaceAtStartCommand(nodeId: "n-1", row: row(.done)), clear)
    XCTAssertEqual(
      todayBackspaceAtStartCommand(nodeId: "n-1", row: row(nil), within: "root"),
      .mergeWithPrevious(.init(nodeId: "n-1", within: "root"))
    )
    XCTAssertEqual(
      todayBackspaceAtStartCommand(nodeId: "n-1", row: nil),
      .mergeWithPrevious(.init(nodeId: "n-1"))
    )
  }

  func testAllNineBatchActionsFitIn360Points() {
    let host = UIView(frame: CGRect(x: 0, y: 0, width: 360, height: 200))
    let bar = TodayBatchBar()
    bar.translatesAutoresizingMaskIntoConstraints = false
    host.addSubview(bar)
    NSLayoutConstraint.activate([
      bar.leadingAnchor.constraint(equalTo: host.leadingAnchor),
      bar.trailingAnchor.constraint(equalTo: host.trailingAnchor),
      bar.bottomAnchor.constraint(equalTo: host.bottomAnchor),
    ])
    bar.update(selectedCount: 1, canMoveToToday: true)
    host.layoutIfNeeded()

    func buttons(in view: UIView) -> [UIButton] {
      if let button = view as? UIButton { return button.isHidden ? [] : [button] }
      return view.subviews.flatMap { buttons(in: $0) }
    }
    let actions = buttons(in: bar).filter { $0.accessibilityIdentifier != "today-batch-done" }
    XCTAssertEqual(actions.count, 9)
    for action in actions {
      XCTAssertGreaterThanOrEqual(action.bounds.width, 44)
      XCTAssertGreaterThanOrEqual(action.bounds.height, 44)
      XCTAssertTrue(bar.bounds.contains(action.convert(action.bounds, to: bar)))
      action.layoutIfNeeded()
      let content = action.subviews.compactMap { $0 as? UIStackView }.first
      guard let title = content?.arrangedSubviews.last as? UILabel, let text = title.text,
            let icon = content?.arrangedSubviews.first as? UIImageView else {
        XCTFail("Missing visible icon or title for \(action.accessibilityIdentifier ?? "")")
        continue
      }
      XCTAssertFalse(text.isEmpty)
      XCTAssertFalse(title.isHidden)
      XCTAssertEqual(title.numberOfLines, 1)
      XCTAssertTrue(title.adjustsFontSizeToFitWidth)
      let readableFont = title.font.withSize(10)
      let readableWidth = (text as NSString).size(withAttributes: [.font: readableFont]).width
      XCTAssertGreaterThanOrEqual(title.bounds.width + 0.5, readableWidth, text)
      XCTAssertTrue(action.bounds.contains(title.convert(title.bounds, to: action)), text)
      XCTAssertLessThanOrEqual(icon.convert(icon.bounds, to: action).maxY, title.convert(title.bounds, to: action).minY + 0.01, text)
    }
  }

  func testHomeBottomBarHostsTodayTabAndPadBarFitsFourTabs() throws {
    let suffix = UUID().uuidString
    let plainID = "today-tab-plain-\(suffix)"
    let e2eeID = "today-tab-e2ee-\(suffix)"
    try WorkspaceModePins.shared.observe(plainID, mode: .plaintext)
    try WorkspaceModePins.shared.observe(e2eeID, mode: .e2ee)

    let plainWorkspace = AuthWorkspace(id: plainID, name: "Plain", slug: "plain", image: nil, contentMode: .plaintext)
    let e2eeWorkspace = AuthWorkspace(id: e2eeID, name: "Encrypted", slug: "e2ee", image: nil, contentMode: .e2ee)
    let changed = Notification.Name("TodayTabTests.\(suffix)")
    var state = SessionListState(
      userId: "u-1",
      accountEmail: "u@lody.ai",
      workspaceId: plainID,
      workspaces: [plainWorkspace, e2eeWorkspace]
    )
    let source = SessionSource(changes: [changed], read: { state }, write: { _, _, _ in })

    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
    let home = HomeController(source: source)
    LodyShell.shared.start(in: window, content: home)
    window.layoutIfNeeded()

    home.selectTab(.today)
    window.layoutIfNeeded()

    func descendants(_ view: UIView) -> [UIView] {
      [view] + view.subviews.flatMap(descendants)
    }

    let plainViews = descendants(window)
    XCTAssertTrue(plainViews.contains { $0.accessibilityIdentifier == "today-stream-page" })
    XCTAssertTrue(plainViews.contains { $0.accessibilityIdentifier == "today-outline-list" })
    XCTAssertFalse(plainViews.contains { $0.accessibilityIdentifier == "today-e2ee-lock" })

    // Switching to an E2EE workspace updates the persistent Today tab to its lock state.
    state.workspaceId = e2eeID
    NotificationCenter.default.post(name: changed, object: nil)
    window.layoutIfNeeded()
    let e2eeViews = descendants(window)
    XCTAssertTrue(e2eeViews.contains { $0.accessibilityIdentifier == "today-e2ee-lock" })

    // Regular-width InboxPadBar defaults to [Chats, Settings, More] + create and also fits all 5 pinned + More + create without overlap.
    HomeBarPreferences.reset()
    defer { HomeBarPreferences.reset() }
    let padBar = InboxPadBar(frame: CGRect(x: 0, y: 0, width: 320, height: InboxPadBar.height))
    padBar.layoutIfNeeded()
    let defaultControls = descendants(padBar).compactMap { $0 as? UIControl }
    let defaultIds = ["home-tab-chats", "home-tab-settings", "home-tab-more", "home-create"]
    let defaultFrames = defaultIds.compactMap { id in
      defaultControls.first(where: { $0.accessibilityIdentifier == id }).map { $0.convert($0.bounds, to: padBar) }
    }
    XCTAssertEqual(defaultFrames.count, defaultIds.count)
    for idx in 0..<(defaultFrames.count - 1) {
      XCTAssertLessThanOrEqual(defaultFrames[idx].maxX, defaultFrames[idx + 1].minX + 0.5)
    }
    XCTAssertLessThanOrEqual(defaultFrames.last?.maxX ?? 999, 320)

    HomeBarPreferences.store(HomeBarLayout(pinned: HomeTab.allCases, collapsed: []))
    padBar.bar.barLayout = HomeBarPreferences.load()
    padBar.layoutIfNeeded()
    let allControls = descendants(padBar).compactMap { $0 as? UIControl }
    let orderedIds = ["home-tab-chats", "home-tab-today", "home-tab-pullRequests", "home-tab-schedules", "home-tab-settings", "home-tab-more", "home-create"]
    let frames = orderedIds.compactMap { id in
      allControls.first(where: { $0.accessibilityIdentifier == id }).map { $0.convert($0.bounds, to: padBar) }
    }
    XCTAssertEqual(frames.count, orderedIds.count)
    for idx in 0..<(frames.count - 1) {
      XCTAssertLessThanOrEqual(frames[idx].maxX, frames[idx + 1].minX + 0.5)
    }
    XCTAssertLessThanOrEqual(frames.last?.maxX ?? 999, 320)
  }

  func testHomeBottomBarTabsAreIconOnlyWithVoiceOverLabels() {
    HomeBarPreferences.reset()
    defer { HomeBarPreferences.reset() }
    let source = SessionSource(changes: [], read: { SessionListState() }, write: { _, _, _ in })
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
    let home = HomeController(source: source)
    LodyShell.shared.start(in: window, content: home)
    window.layoutIfNeeded()

    func findTabs(in controller: UIViewController) -> HomeTabsController? {
      if let tabs = controller as? HomeTabsController { return tabs }
      for child in controller.children {
        if let found = findTabs(in: child) { return found }
      }
      return nil
    }
    func descendants(_ view: UIView) -> [UIView] {
      [view] + view.subviews.flatMap(descendants)
    }
    guard let tabsHost = findTabs(in: home) else {
      return XCTFail("Missing HomeTabsController")
    }

    // Default layout pins Chats + Settings and collapses Today, Pull Requests and Schedules into More.
    XCTAssertEqual(tabsHost.bottomBar.barLayout.pinned, [.chats, .settings])
    XCTAssertEqual(tabsHost.bottomBar.barLayout.collapsed, [.today, .pullRequests, .schedules])
    let barControls = descendants(tabsHost.bottomBar).compactMap { $0 as? UIControl }
    for destination in [HomeTab.chats, .settings] {
      let id = "home-tab-\(destination)"
      guard let control = barControls.first(where: { $0.accessibilityIdentifier == id }) else {
        XCTFail("Missing pinned control \(id)")
        continue
      }
      XCTAssertEqual(control.accessibilityLabel, destination.title, "Pinned tab \(id) must keep its VoiceOver label")
    }
    for collapsed in [HomeTab.today, .pullRequests, .schedules] {
      XCTAssertNil(
        barControls.first(where: { $0.accessibilityIdentifier == "home-tab-\(collapsed)" }),
        "\(collapsed) should be collapsed by default"
      )
    }
    XCTAssertNotNil(barControls.first(where: { $0.accessibilityIdentifier == "home-tab-more" }))

    for destination in [HomeTab.today, .pullRequests, .schedules, .settings, .chats] {
      home.selectTab(destination)
      XCTAssertEqual(tabsHost.selectedTab, destination)
    }
  }

  func testSessionRowMenuOffersAddToTodayByDefaultForActiveSessionsOnly() {
    UserDefaults.standard.set(false, forKey: "experimentalFeaturesEnabled")
    UserDefaults.standard.set(false, forKey: "todayExperimentEnabled")

    let activeRow = SessionRows.row(SessionItem(id: "s-1", title: "Test chat", archived: false))
    XCTAssertTrue(activeRow.menuActions.contains { $0.id == "addToToday" })

    let archivedRow = SessionRows.row(SessionItem(id: "s-2", title: "Archived", archived: true))
    XCTAssertFalse(archivedRow.menuActions.contains { $0.id == "addToToday" })
    XCTAssertTrue(archivedRow.leadingActions.isEmpty)
    XCTAssertEqual(archivedRow.actions, [SessionRows.archive(true)])
    var item = SessionItem(id: "s-3", title: "Pinned")
    item.pinned = true
    item.lastMessageAt = 100
    item.lastReadAt = 50
    let unread = SessionRows.row(item)
    XCTAssertEqual(unread.leadingActions, [SessionRows.pin(true)])
    XCTAssertEqual(unread.actions.map(\.id), ["read", "archive"])
    item.lastViewedMessageAt = 100
    item.pinned = false
    let viewed = SessionRows.row(item)
    XCTAssertEqual(viewed.actions, [SessionRows.archive(false)])
    XCTAssertEqual(viewed.leadingActions, [SessionRows.pin(false)])
    XCTAssertEqual(viewed.menuActions, activeRow.menuActions)
  }

  func testTodayLocalStoreAllowsPlaintextWithLegacyDisabledPrefsAndEnforcesE2EEAndGenerationFence() throws {
    UserDefaults.standard.set(false, forKey: "experimentalFeaturesEnabled")
    UserDefaults.standard.set(false, forKey: "todayExperimentEnabled")

    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let keychain = E2EEKeychain(service: "ai.lody.test.today", backend: EncryptedLocalStoreTests.MemoryKeychain())
    _ = try keychain.getOrCreateKek(accountId: "u-1")
    let store = LocalStore(
      url: tempDir.appendingPathComponent("today-test.sqlite"), vault: WorkspaceCacheVault(keychain: keychain)
    )
    let wsPlain = "ws-plain-\(UUID().uuidString)"
    let wsE2EE = "ws-e2ee-\(UUID().uuidString)"
    _ = try WorkspaceModePins.shared.observe(wsPlain, mode: .plaintext)
    _ = try WorkspaceModePins.shared.observe(wsE2EE, mode: .e2ee)

    let payload = Data([1, 2, 3, 4])

    // A locked E2EE workspace cannot be read; plaintext works without any experimental switch.
    try store.writeTodaySnapshot(payload, accountUserId: "u-1", workspaceId: wsE2EE, ownerUserId: "u-1", date: "2026-11-29", generation: store.generation)
    XCTAssertNil(try store.readTodaySnapshot(accountUserId: "u-1", workspaceId: wsE2EE, ownerUserId: "u-1", date: "2026-11-29"))

    let genBeforeClear = store.generation
    try store.writeTodaySnapshot(payload, accountUserId: "u-1", workspaceId: wsPlain, ownerUserId: "u-1", date: "2026-11-29", generation: genBeforeClear)
    XCTAssertEqual(try store.readTodaySnapshot(accountUserId: "u-1", workspaceId: wsPlain, ownerUserId: "u-1", date: "2026-11-29"), payload)
    XCTAssertEqual(try store.listCachedTodayDates(accountUserId: "u-1", workspaceId: wsPlain, ownerUserId: "u-1"), ["2026-11-29"])

    // Logout clear wipes today_docs and fences stale generation writes.
    try store.clear()
    XCTAssertNil(try store.readTodaySnapshot(accountUserId: "u-1", workspaceId: wsPlain, ownerUserId: "u-1", date: "2026-11-29"))
    try store.writeTodaySnapshot(payload, accountUserId: "u-1", workspaceId: wsPlain, ownerUserId: "u-1", date: "2026-11-29", generation: genBeforeClear)
    XCTAssertNil(try store.readTodaySnapshot(accountUserId: "u-1", workspaceId: wsPlain, ownerUserId: "u-1", date: "2026-11-29"))
  }

  func testTodayLinkEncoding() {
    XCTAssertEqual(
      TodayDateHelper.buildLink(workspaceId: "ws-1", userId: "local:alice", date: "2026-11-29"),
      "lody://today/local%3Aalice/2026-11-29?workspace=ws-1"
    )
  }

  func testFlowingSessionMentionUsesWordJoinerAndExactBidirectionalRangeMapping() {
    let title = "Approve long production deploy migration plan"
    let session = SessionItem(id: "s-long", title: title, status: "running", archived: false)
    let state = SessionListState(
      userId: "u-1",
      accountEmail: "u@lody.ai",
      workspaceId: "ws-1",
      loading: false,
      connected: true,
      catalog: SessionCatalog(sessions: [session])
    )
    let source = SessionSource(changes: [], read: { state }, write: { _, _, _ in }, statusCommand: { _, _, _ in 1 })
    let text = "Follow up on \u{FFFC} right now"
    let mentions = [TodayMentionRef(start: 13, kind: "session", id: "s-long")]

    let rendered = TodayRowRenderer.render(
      text: text,
      mentions: mentions,
      isDone: false,
      source: source,
      memberName: { _ in nil },
      maxCapsuleWidth: 220
    )

    // Flowing mention keeps prefix attachment + U+2060 word joiner + full untruncated title text.
    XCTAssertEqual(rendered.spans.count, 1)
    let span = rendered.spans[0]
    XCTAssertEqual(span.modelOffset, 13)
    XCTAssertEqual(span.kind, "session")
    XCTAssertEqual(span.id, "s-long")
    let spanText = (rendered.attributed.string as NSString).substring(with: span.displayRange)
    XCTAssertTrue(spanText.hasPrefix("\u{FFFC}\u{2060}\(title)"))
    XCTAssertEqual(span.displayRange.length, 2 + (title as NSString).length)

    // Bidirectional model <-> display offset mapping.
    XCTAssertEqual(rendered.displayOffset(forModelOffset: 0), 0)
    XCTAssertEqual(rendered.displayOffset(forModelOffset: 13), 13)
    XCTAssertEqual(rendered.displayOffset(forModelOffset: 14), NSMaxRange(span.displayRange))
    XCTAssertEqual(rendered.displayOffset(forModelOffset: 15), NSMaxRange(span.displayRange) + 1)

    XCTAssertEqual(rendered.modelOffset(forDisplayOffset: 13), 13)
    XCTAssertEqual(rendered.modelOffset(forDisplayOffset: NSMaxRange(span.displayRange)), 14)
    XCTAssertEqual(rendered.modelOffset(forDisplayOffset: NSMaxRange(span.displayRange) + 1), 15)
    // A range partially overlapping the flowing mention expands to cover the whole atomic U+FFFC.
    let mid = span.displayRange.location + 5
    XCTAssertEqual(rendered.modelRange(forDisplayRange: NSRange(location: mid, length: 4)), NSRange(location: 13, length: 1))
  }

  func testActiveEditorTwoStepAtomicBackspaceOnFlowingMention() {
    let session = SessionItem(id: "s-1", title: "Review iOS gesture ergonomics", status: "idle", archived: false)
    let state = SessionListState(
      userId: "u-1",
      accountEmail: "u@lody.ai",
      workspaceId: "ws-1",
      loading: false,
      connected: true,
      catalog: SessionCatalog(sessions: [session])
    )
    let source = SessionSource(changes: [], read: { state }, write: { _, _, _ in }, statusCommand: { _, _, _ in 1 })
    let editor = TodayActiveEditorView(frame: CGRect(x: 0, y: 0, width: 300, height: 60))
    editor.source = source

    var selectedEvents: [String?] = []
    editor.onSelectionMentionChanged = { mention in selectedEvents.append(mention?.id) }

    let row = TodayNodeRow(
      id: "n-1",
      parentId: nil,
      depth: 0,
      text: "Discuss \u{FFFC}",
      mentions: [TodayMentionRef(start: 8, kind: "session", id: "s-1")],
      collapsed: false,
      hasChildren: false,
      descendantCount: 0,
      todo: nil
    )
    editor.mount(date: "2026-11-29", row: row, maxWidth: 300, caretOffset: nil, toEnd: true, becomeFirstResponder: false)

    guard let tv = editor.subviews.first(where: { $0 is UITextView }) as? UITextView else {
      return XCTFail("Expected internal UITextView")
    }
    let lastDisplayIdx = (tv.attributedText?.length ?? 1) - 1
    // Step 1 Backspace at tail of flowing mention selects/highlights without deleting.
    let allowStep1 = editor.textView(tv, shouldChangeTextIn: NSRange(location: lastDisplayIdx, length: 1), replacementText: "")
    XCTAssertFalse(allowStep1)
    XCTAssertEqual(editor.selectedMentionOffset, 8)
    XCTAssertEqual(editor.currentText, "Discuss \u{FFFC}")
    XCTAssertEqual(selectedEvents.last ?? nil, "s-1")

    // Step 2 Backspace deletes the entire atomic flowing mention as one unit.
    let allowStep2 = editor.textView(tv, shouldChangeTextIn: NSRange(location: lastDisplayIdx, length: 1), replacementText: "")
    XCTAssertFalse(allowStep2)
    XCTAssertNil(editor.selectedMentionOffset)
    XCTAssertEqual(editor.currentText, "Discuss ")
    XCTAssertTrue(editor.currentMentions.isEmpty)
  }

  func testWrappedMentionBackdropSegmentsNeverOverlapVertically() {
    let longTitle = "Approve production database schema migration and mobile rollout checklist"
    let session = SessionItem(id: "s-wrap", title: longTitle, status: "requestPermission", archived: false)
    let state = SessionListState(
      userId: "u-1",
      accountEmail: "u@lody.ai",
      workspaceId: "ws-1",
      loading: false,
      connected: true,
      catalog: SessionCatalog(sessions: [session])
    )
    let source = SessionSource(changes: [], read: { state }, write: { _, _, _ in }, statusCommand: { _, _, _ in 1 })

    // Case 1: single long @Session wrapping across multiple lines.
    let singleView = TodayBrowseTextView()
    let singleRendered = TodayRowRenderer.render(
      text: "Follow up on \u{FFFC} today",
      mentions: [TodayMentionRef(start: 13, kind: "session", id: "s-wrap")],
      isDone: false,
      source: source,
      memberName: { _ in nil },
      maxCapsuleWidth: 220
    )
    singleView.frame = CGRect(x: 0, y: 0, width: 220, height: 200)
    singleView.apply(rendered: singleRendered)
    singleView.layoutIfNeeded()

    let singleSegments = TodayMentionBackdropView.computeSegments(for: singleView, spans: singleRendered.spans)
    XCTAssertGreaterThanOrEqual(singleSegments.count, 2, "Expected long @Session mention to wrap across >= 2 lines")
    let sortedSingle = singleSegments.sorted { $0.rect.minY < $1.rect.minY }
    for idx in 0..<(sortedSingle.count - 1) {
      let upper = sortedSingle[idx].rect
      let lower = sortedSingle[idx + 1].rect
      XCTAssertLessThan(upper.maxY, lower.minY, "Wrapped mention lines must not overlap vertically: \(upper) vs \(lower)")
      XCTAssertGreaterThanOrEqual(lower.minY - upper.maxY, 2.0, "Expected >= 2pt clear vertical gap between wrapped mention lines")
    }

    // Case 2: adjacent @Member followed immediately by wrapped @Session across lines.
    let pairView = TodayBrowseTextView()
    let pairRendered = TodayRowRenderer.render(
      text: "Ping \u{FFFC} about \u{FFFC}",
      mentions: [
        TodayMentionRef(start: 5, kind: "member", id: "m-1"),
        TodayMentionRef(start: 13, kind: "session", id: "s-wrap"),
      ],
      isDone: false,
      source: source,
      memberName: { id in id == "m-1" ? "Alice Chen" : nil },
      maxCapsuleWidth: 220
    )
    pairView.frame = CGRect(x: 0, y: 0, width: 220, height: 240)
    pairView.apply(rendered: pairRendered)
    pairView.layoutIfNeeded()

    let pairSegments = TodayMentionBackdropView.computeSegments(for: pairView, spans: pairRendered.spans)
    XCTAssertGreaterThanOrEqual(pairSegments.count, 3)
    for i in 0..<pairSegments.count {
      for j in (i + 1)..<pairSegments.count {
        let a = pairSegments[i].rect
        let b = pairSegments[j].rect
        if abs(a.midY - b.midY) < min(a.height, b.height) * 0.5 { continue }
        let upper = a.minY <= b.minY ? a : b
        let lower = a.minY <= b.minY ? b : a
        XCTAssertLessThan(upper.maxY, lower.minY, "Cross-line adjacent mentions must not overlap vertically: \(upper) vs \(lower)")
        XCTAssertGreaterThanOrEqual(lower.minY - upper.maxY, 2.0, "Expected >= 2pt gap between cross-line mentions")
      }
    }
  }

  func testWrappedMentionFirstLineHugsGlyphsInsteadOfStretchingToRightEdge() {
    // First word "Hi" stays on line 1 while the long second word wraps to line 2, leaving wide empty trailing space on line 1.
    let title = "Hi Supercalifragilisticexpialidocious"
    let session = SessionItem(id: "s-tight", title: title, status: "requestPermission", archived: false)
    let state = SessionListState(
      userId: "u-1",
      accountEmail: "u@lody.ai",
      workspaceId: "ws-1",
      loading: false,
      connected: true,
      catalog: SessionCatalog(sessions: [session])
    )
    let source = SessionSource(changes: [], read: { state }, write: { _, _, _ in }, statusCommand: { _, _, _ in 1 })
    let textView = TodayBrowseTextView()
    let containerWidth: CGFloat = 280
    let rendered = TodayRowRenderer.render(
      text: "Check \u{FFFC}",
      mentions: [TodayMentionRef(start: 6, kind: "session", id: "s-tight")],
      isDone: false,
      source: source,
      memberName: { _ in nil },
      maxCapsuleWidth: containerWidth
    )
    textView.frame = CGRect(x: 0, y: 0, width: containerWidth, height: 140)
    textView.apply(rendered: rendered)
    textView.layoutIfNeeded()

    let segments = TodayMentionBackdropView.computeSegments(for: textView, spans: rendered.spans)
      .sorted { $0.rect.minY < $1.rect.minY }
    XCTAssertGreaterThanOrEqual(segments.count, 2, "Expected mention to wrap across 2 lines")
    let firstLine = segments[0].rect
    // If TextKit 2 stretched line 1 to the container right edge, firstLine.maxX would be ~280.
    // Tightly hugging "[icon]Hi" must leave > 100pt of uncovered trailing space on line 1.
    XCTAssertLessThan(firstLine.maxX, containerWidth - 100, "Wrapped first-line mention highlight must hug actual glyphs, got \(firstLine)")
  }

  func testTodayStorePaginatesInitialStreamCapsConcurrencyStripsSnapshotAndEvicts() async throws {
    let allDates = (1...15).reversed().map { String(format: "2026-11-%02d", $0) }
    var activeOpens = 0
    var maxConcurrentOpens = 0
    var openedDates: [String] = []
    var closedDates: [String] = []
    var persistedSnapshots: [String] = []

    let service = TodayService(
      listDates: { _, _ in allDates },
      openPage: { ws, user, date, _ in
        activeOpens += 1
        maxConcurrentOpens = max(maxConcurrentOpens, activeOpens)
        openedDates.append(date)
        try? await Task.sleep(for: .milliseconds(15))
        activeOpens -= 1
        return TodayPageModel(
          workspaceId: ws,
          userId: user,
          date: date,
          visible: [
            TodayNodeRow(
              id: "row-\(date)",
              parentId: nil,
              depth: 0,
              text: "Notes for \(date)",
              mentions: [],
              collapsed: false,
              hasChildren: false,
              descendantCount: 0,
              todo: nil
            ),
          ],
          isEmpty: false,
          canUndo: false,
          canRedo: false,
          syncState: .live,
          revision: 1,
          snapshotBase64: "AAAA"
        )
      },
      closePage: { _, _, date in closedDates.append(date) },
      closeAll: {},
      getSubtree: { _, _, _, _ in fatalError("unused") },
      runCommand: { _, _, _, _ in fatalError("unused") },
      extract: { _, _, _, _, _ in fatalError("unused") },
      appendSession: { _, _, _, _, _ in fatalError("unused") },
      readLocalSnapshot: { _, _, _, _ in nil },
      writeLocalSnapshot: { base64, _, _, _, date, _ in persistedSnapshots.append("\(date):\(base64)") },
      listLocalDates: { _, _, _ in [] },
      workspaceMode: { _ in .plaintext }
    )

    let state = SessionListState(userId: "u-1", workspaceId: "ws-1")
    let source = SessionSource(changes: [], read: { state }, write: { _, _, _ in })
    let store = TodayStore(
      workspaceId: "ws-1",
      accountUserId: "u-1",
      ownerUserId: "u-1",
      anchorDate: allDates[0],
      source: source,
      service: service
    )
    defer { store.dispose() }

    store.start()
    for _ in 0..<40 where store.loadedPageCount < 3 {
      try await Task.sleep(for: .milliseconds(15))
    }

    // Initial open paginates to 3 dates instead of dumping all 15 empty headers on screen.
    XCTAssertEqual(store.streamDates, Array(allDates.prefix(3)))
    XCTAssertTrue(store.hasMoreDates)
    XCTAssertEqual(openedDates.count, 3)
    XCTAssertLessThanOrEqual(maxConcurrentOpens, 2)

    // Snapshot base64 is persisted to LocalStore and immediately stripped from in-memory pages.
    XCTAssertEqual(persistedSnapshots.count, 3)
    for date in store.streamDates {
      XCTAssertNil(store.page(for: date)?.snapshotBase64)
      XCTAssertEqual(store.row(date: date, nodeId: "row-\(date)")?.text, "Notes for \(date)")
    }

    // Repeated visible-window updates before scrolling further stay bounded and extend lazily by page step.
    for step in 0..<4 {
      let tail = store.streamDates.last!
      store.updateVisibleWindow(visibleDates: [tail])
      let expectedCount = min(allDates.count, 3 + (step + 1) * 3)
      for _ in 0..<60 where store.loadedPageCount < expectedCount && closedDates.isEmpty {
        try await Task.sleep(for: .milliseconds(15))
      }
      if step == 0 {
        XCTAssertEqual(store.streamDates.count, 6)
      }
    }

    // Scrolling back near the top after opening > 8 pages closes distant runtime docs and prunes pages below viewport.
    store.updateVisibleWindow(visibleDates: [allDates[0], allDates[1]])
    XCTAssertFalse(closedDates.isEmpty)
    for closed in closedDates {
      if let idx = allDates.firstIndex(of: closed), idx > 3 {
        XCTAssertNil(store.page(for: closed), "Closed page \(closed) below viewport should be evicted from memory")
      }
    }
  }

  func testTodaySessionSnapshotAvoidsRepeatedSourceReadsAndMatchesMeasuredHeight() {
    let sessions = (0..<25).map { idx in
      SessionItem(id: "s-\(idx)", title: "Session title number \(idx) with enough words to wrap", status: "running", archived: false)
    }
    let state = SessionListState(
      userId: "u-1",
      accountEmail: "u@lody.ai",
      workspaceId: "ws-1",
      loading: false,
      connected: true,
      catalog: SessionCatalog(sessions: sessions)
    )
    var readCount = 0
    let source = SessionSource(changes: [], read: {
      readCount += 1
      return state
    }, write: { _, _, _ in })

    let snapshot = TodaySessionSnapshot(source: source)
    XCTAssertEqual(readCount, 1)

    let traits = UITraitCollection(displayScale: 3)
    for idx in 0..<25 {
      let row = TodayNodeRow(
        id: "n-\(idx)",
        parentId: nil,
        depth: 0,
        text: "Review \u{FFFC} before shipping",
        mentions: [TodayMentionRef(start: 7, kind: "session", id: "s-\(idx)")],
        collapsed: false,
        hasChildren: false,
        descendantCount: 0,
        todo: nil
      )
      let measured = TodayRowCell.measureHeight(
        row: row,
        cellWidth: 390,
        source: source,
        sessionSnapshot: snapshot,
        memberName: { _ in nil },
        traits: traits
      )
      let renderedWithImages = TodayRowRenderer.attributedText(
        for: row,
        source: source,
        sessionSnapshot: snapshot,
        memberName: { _ in nil },
        maxCapsuleWidth: 338,
        traits: traits,
        includeImages: true
      )
      let width = TodayRowCell.textWidth(forCellWidth: 390, depth: 0, hasTodo: false)
      let expected = max(
        TodayIndentMetrics.singleLineRowHeight,
        ceil(renderedWithImages.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil).height) + 16
      )
      XCTAssertEqual(measured, expected)
    }

    // Measuring and rendering 25 session-mention rows read `source.state` only once.
    XCTAssertEqual(readCount, 1)
  }

  func testConvertToTaskDisablesSendHandoffAndLeavesNoWindowSnapshot() async {
    let prompt = "- [ ] Fix blurry share image"
    let sendId = "today-convert-handoff-\(UUID().uuidString)"
    defer { ChatSendHandoff.cancel(id: sendId) }

    var params = CreateSessionHostParams()
    params.userId = "u-1"
    params.workspaceId = "ws-plain"

    let service = CreateSessionService(
      options: { _, _ in CreationOptions(sessionId: "s-1", agents: [], capabilities: []) },
      repositories: { _ in [] },
      branches: { _, _, _ in CreateBranches(names: []) },
      readPrefs: { _ in nil },
      writePrefs: { _, _ in },
      put: { _, _, _, _ in Task {} },
      persistShare: false,
      workspaceMode: { _ in .plaintext }
    )

    let controller = TodayConvertTaskController(
      breadcrumbText: "Today \u{203A} 2026-12-02",
      plainPrompt: prompt,
      promptWithAncestors: nil,
      hostParams: params,
      service: service
    ) { _ in }

    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
    window.rootViewController = controller
    window.makeKeyAndVisible()
    controller.loadViewIfNeeded()

    for _ in 0..<200 {
      window.layoutIfNeeded()
      if controller.composer.window === window, !controller.composer.draftText.isEmpty { break }
      await Task.yield()
    }

    XCTAssertFalse(controller.composer.sendHandoff)
    XCTAssertTrue(controller.composer.window === window, "Expected Convert to Task composer to mount in window")
    XCTAssertEqual(controller.composer.draftText, prompt)

    let subviewsBeforeSend = window.subviews.count
    controller.composer.commitSend(["id": sendId])

    XCTAssertFalse(ChatSendHandoff.isInFlight(id: sendId))
    XCTAssertEqual(window.subviews.count, subviewsBeforeSend)
    XCTAssertEqual(controller.composer.draftText, prompt)
  }

  func testPinnedTodayLayoutGeometryAndBounds() {
    // 11" iPad landscape beside 320 pt sidebar (1194 - 320 = 874 pt).
    let elevenInch = PinnedTodayLayout.resolve(
      containerWidth: 874,
      preferredWidth: PinnedTodayLayout.defaultWidth,
      pinned: true,
      regular: true,
      folded: false,
      panelOpen: false
    )
    XCTAssertTrue(elevenInch.showsColumn)
    XCTAssertEqual(elevenInch.todayWidth, 360)
    XCTAssertEqual(elevenInch.mainWidth, 514)

    // 13" iPad landscape honors a wider stored column width.
    let thirteenInch = PinnedTodayLayout.resolve(
      containerWidth: 1046,
      preferredWidth: 440,
      pinned: true,
      regular: true,
      folded: false,
      panelOpen: false
    )
    XCTAssertTrue(thirteenInch.showsColumn)
    XCTAssertEqual(thirteenInch.todayWidth, 440)
    XCTAssertEqual(thirteenInch.mainWidth, 606)

    // Narrower regular width clamps Today so the main area keeps at least minMainWidth (340 pt).
    let clamped = PinnedTodayLayout.resolve(
      containerWidth: 660,
      preferredWidth: 440,
      pinned: true,
      regular: true,
      folded: false,
      panelOpen: false
    )
    XCTAssertTrue(clamped.showsColumn)
    XCTAssertEqual(clamped.todayWidth, 320)
    XCTAssertEqual(clamped.mainWidth, 340)

    // Below minimumContainerWidth (620 pt), compact, folded, or with Inspector open hides the column.
    XCTAssertFalse(PinnedTodayLayout.resolve(containerWidth: 600, preferredWidth: 360, pinned: true, regular: true, folded: false, panelOpen: false).showsColumn)
    XCTAssertFalse(PinnedTodayLayout.resolve(containerWidth: 874, preferredWidth: 360, pinned: true, regular: false, folded: false, panelOpen: false).showsColumn)
    XCTAssertFalse(PinnedTodayLayout.resolve(containerWidth: 874, preferredWidth: 360, pinned: true, regular: true, folded: true, panelOpen: false).showsColumn)
    XCTAssertFalse(PinnedTodayLayout.resolve(containerWidth: 874, preferredWidth: 360, pinned: true, regular: true, folded: false, panelOpen: true).showsColumn)
  }

  func testPinnedTodayColumnLifecycleOnRegularIPadWindow() throws {
    let suffix = UUID().uuidString
    let plainID = "today-pin-plain-\(suffix)"
    try WorkspaceModePins.shared.observe(plainID, mode: .plaintext)

    let workspace = AuthWorkspace(id: plainID, name: "Plain", slug: "plain", image: nil, contentMode: .plaintext)
    let session = SessionItem(id: "sess-pad-1", title: "iPad Split Session", status: "idle")
    let state = SessionListState(
      userId: "u-1",
      accountEmail: "u@lody.ai",
      workspaceId: plainID,
      workspaces: [workspace],
      catalog: SessionCatalog(sessions: [session])
    )
    let source = SessionSource(changes: [], read: { state }, write: { _, _, _ in })

    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1194, height: 834))
    let home = HomeController(source: source)
    if #available(iOS 17.0, *) {
      home.traitOverrides.horizontalSizeClass = .regular
    }
    LodyShell.shared.start(in: window, content: home)
    window.layoutIfNeeded()

    // Unpinned by default.
    XCTAssertFalse(home.isShowingPinnedToday)

    // Pin Today on regular iPad width.
    home.setTodayPinned(true)
    window.layoutIfNeeded()
    XCTAssertTrue(TodayPinnedPreferences.loadPinned())
    XCTAssertTrue(home.isShowingPinnedToday)

    func findView(_ id: String, in root: UIView) -> UIView? {
      if root.accessibilityIdentifier == id { return root }
      for child in root.subviews {
        if let hit = findView(id, in: child) { return hit }
      }
      return nil
    }

    let todayView = try XCTUnwrap(findView("ipad-today-pinned", in: window))
    let detailView = try XCTUnwrap(findView("ipad-detail", in: window))
    let todayFrame = todayView.convert(todayView.bounds, to: window)
    let detailFrame = detailView.convert(detailView.bounds, to: window)
    XCTAssertGreaterThanOrEqual(todayFrame.width, PinnedTodayLayout.minTodayWidth)
    XCTAssertLessThanOrEqual(abs(todayFrame.maxX - detailFrame.minX), 1)

    // Opening a session keeps Today pinned beside it and never shows an extra wrapper navigation bar.
    home.openSession(session.id)
    window.layoutIfNeeded()
    XCTAssertTrue(home.isShowingPinnedToday)
    XCTAssertNotNil(findView("ipad-today-pinned", in: window))
    let detailHeader = try XCTUnwrap(findView("chat-page-header", in: window))
    let detailHeaderFrame = detailHeader.convert(detailHeader.bounds, to: window)
    XCTAssertLessThanOrEqual(
      abs(detailHeaderFrame.minY - window.safeAreaInsets.top),
      1,
      "Regular iPad session header must not be pushed down by a wrapper navigation bar"
    )

    // Unpinning hides the column while keeping the open session in the main column.
    home.setTodayPinned(false)
    window.layoutIfNeeded()
    XCTAssertFalse(TodayPinnedPreferences.loadPinned())
    XCTAssertFalse(home.isShowingPinnedToday)
    let expandedDetailFrame = detailView.convert(detailView.bounds, to: window)
    XCTAssertGreaterThan(expandedDetailFrame.width, detailFrame.width + 200)
  }

  func testCompactSessionDoesNotShowDuplicateNavigationBarAbovePageHeader() throws {
    let suffix = UUID().uuidString
    let plainID = "compact-nav-plain-\(suffix)"
    try WorkspaceModePins.shared.observe(plainID, mode: .plaintext)

    let workspace = AuthWorkspace(id: plainID, name: "Plain", slug: "plain", image: nil, contentMode: .plaintext)
    let session = SessionItem(id: "sess-compact-1", title: "Compact Session", status: "idle")
    let state = SessionListState(
      userId: "u-1",
      accountEmail: "u@lody.ai",
      workspaceId: plainID,
      workspaces: [workspace],
      catalog: SessionCatalog(sessions: [session])
    )
    let source = SessionSource(changes: [], read: { state }, write: { _, _, _ in })

    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
    let home = HomeController(source: source)
    if #available(iOS 17.0, *) {
      home.traitOverrides.horizontalSizeClass = .compact
    }
    LodyShell.shared.start(in: window, content: home)
    window.layoutIfNeeded()

    UIView.performWithoutAnimation {
      home.openSession(session.id)
      window.layoutIfNeeded()
    }
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    window.layoutIfNeeded()

    func allControllers(from root: UIViewController) -> [UIViewController] {
      [root] + root.children.flatMap(allControllers)
    }

    func findView(_ id: String, in root: UIView) -> UIView? {
      if root.accessibilityIdentifier == id { return root }
      for child in root.subviews {
        if let hit = findView(id, in: child) { return hit }
      }
      return nil
    }

    let navControllers = allControllers(from: home).compactMap { $0 as? UINavigationController }
    let visibleNavBars = navControllers.filter { nav in
      nav.view.window != nil && !nav.isNavigationBarHidden && !nav.navigationBar.isHidden
    }
    let debugDesc = visibleNavBars.map { nav in
      "\(type(of: nav))(hidden=\(nav.isNavigationBarHidden), vcs=\(nav.viewControllers.map { "\(type(of: $0))" }), barFrame=\(nav.navigationBar.convert(nav.navigationBar.bounds, to: window)))"
    }.joined(separator: "; ")

    let pageHeader = try XCTUnwrap(findView("chat-page-header", in: window))
    let headerFrame = pageHeader.convert(pageHeader.bounds, to: window)
    let sessionVC = try XCTUnwrap(allControllers(from: home).compactMap { $0 as? SessionController }.first)
    let compactNav = try XCTUnwrap(navControllers.compactMap { $0 as? HomeCompactNavigation }.first)
    let detailColumn = try XCTUnwrap(navControllers.compactMap { $0 as? PinnedTodayColumnNavigation }.first)
    let secondaryNav = try XCTUnwrap(sessionVC.navigationController)

    XCTAssertTrue(
      compactNav.isNavigationBarHidden,
      "HomeCompactNavigation bar must stay hidden for SessionController; visibleNavBars=\(debugDesc)"
    )
    XCTAssertTrue(detailColumn.isNavigationBarHidden, "PinnedTodayColumnNavigation bar must always stay hidden")
    XCTAssertTrue(
      visibleNavBars.isEmpty,
      "No UINavigationBar should be visible above SessionController's page-owned header: \(debugDesc)"
    )
    XCTAssertLessThanOrEqual(
      abs(headerFrame.minY - window.safeAreaInsets.top),
      1,
      "SessionController pageHeader was pushed down (y=\(headerFrame.minY) vs safeTop=\(window.safeAreaInsets.top)); visibleNavBars=\(debugDesc)"
    )
    XCTAssertTrue(
      compactNav.interactivePopGestureRecognizer?.delegate is PageHeaderPopGestureDelegate,
      "Compact swipe-back delegate must stay installed for SessionController"
    )

    // Pushing a nested page inside the session stack must show only secondary's navigation bar
    // and hand edge-swipe back to secondary until popped back to SessionController.
    let childContent = UIViewController()
    let childPage = LodyPageController(
      spec: .init(title: "Details", style: "push", animation: "none", dismissible: true, headerShown: true, headerVariant: "transparent"),
      inSheet: false,
      content: childContent
    )
    UIView.performWithoutAnimation {
      secondaryNav.pushViewController(childPage, animated: false)
      window.layoutIfNeeded()
    }
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    window.layoutIfNeeded()

    XCTAssertTrue(compactNav.isNavigationBarHidden)
    XCTAssertTrue(detailColumn.isNavigationBarHidden)
    XCTAssertFalse(secondaryNav.isNavigationBarHidden)
    XCTAssertFalse(compactNav.interactivePopGestureRecognizer?.delegate is PageHeaderPopGestureDelegate)

    UIView.performWithoutAnimation {
      secondaryNav.popViewController(animated: false)
      window.layoutIfNeeded()
    }
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    window.layoutIfNeeded()

    XCTAssertTrue(compactNav.isNavigationBarHidden)
    XCTAssertTrue(detailColumn.isNavigationBarHidden)
    XCTAssertTrue(secondaryNav.isNavigationBarHidden)
    XCTAssertTrue(compactNav.interactivePopGestureRecognizer?.delegate is PageHeaderPopGestureDelegate)
    XCTAssertTrue(home.isShowingSession(session.id))

    UIView.performWithoutAnimation {
      compactNav.popToRootViewController(animated: false)
      window.layoutIfNeeded()
    }
    XCTAssertFalse(home.isShowingSession(session.id))
    XCTAssertFalse(allControllers(from: secondaryNav).contains { $0 === sessionVC })
    UIView.performWithoutAnimation {
      home.openSession(session.id)
      window.layoutIfNeeded()
    }
    XCTAssertTrue(home.isShowingSession(session.id))
    XCTAssertTrue(allControllers(from: secondaryNav).contains { $0 is SessionController && $0 !== sessionVC })
  }

  func testTodayStoreE2EEGateAllowsUnlockedSurvivesEncryptionObservedAndDisposesOnRevoke() {
    let wsId = "ws-today-e2ee-\(UUID().uuidString)"
    let genesis = String(repeating: "e", count: 64)
    defer { E2EESessionStore.shared.clearAll() }

    // 1. Locked .e2ee blocks Today.
    E2EESessionStore.shared.apply(RuntimeContract.E2eeStateEvent(
      workspaceId: wsId,
      state: .locked,
      genesisHash: genesis
    ))
    let state = SessionListState(userId: "u1", workspaceId: wsId)
    let source = SessionSource(changes: [], read: { state }, write: { _, _, _ in })
    let service = TodayService(
      listDates: { _, _ in ["2026-12-07"] },
      openPage: { ws, user, date, _ in
        TodayPageModel(
          workspaceId: ws,
          userId: user,
          date: date,
          visible: [],
          isEmpty: true,
          canUndo: false,
          canRedo: false,
          syncState: .live,
          revision: 1,
          snapshotBase64: nil
        )
      },
      closePage: { _, _, _ in },
      closeAll: {},
      getSubtree: { _, _, _, _ in fatalError("unused") },
      runCommand: { _, _, _, _ in fatalError("unused") },
      extract: { _, _, _, _, _ in fatalError("unused") },
      appendSession: { _, _, _, _, _ in ("n1", nil) },
      readLocalSnapshot: { _, _, _, _ in nil },
      writeLocalSnapshot: { _, _, _, _, _, _ in },
      listLocalDates: { _, _, _ in [] },
      workspaceMode: { _ in .e2ee }
    )
    let store = TodayStore(
      workspaceId: wsId,
      accountUserId: "u1",
      ownerUserId: "u1",
      anchorDate: "2026-12-07",
      source: source,
      service: service
    )
    defer { store.dispose() }
    store.start()
    XCTAssertFalse(store.isPlaintext, "Locked .e2ee workspace must block TodayStore")

    // 2. Unlocking .e2ee enables TodayStore automatically via .lodyE2EESessionStoreDidChange.
    E2EESessionStore.shared.apply(RuntimeContract.E2eeStateEvent(
      workspaceId: wsId,
      state: .unlocked,
      genesisHash: genesis,
      epoch: 0
    ))
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    XCTAssertTrue(store.isPlaintext, "Unlocked .e2ee workspace must allow TodayStore")

    // 3. Re-posting .lodyWorkspaceEncryptionObserved while already unlocked must NOT dispose TodayStore.
    NotificationCenter.default.post(name: .lodyWorkspaceEncryptionObserved, object: wsId)
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    XCTAssertTrue(store.isPlaintext, "Encryption observation while unlocked must not dispose TodayStore")

    // 4. Transitioning to .revoked via .lodyE2EESessionStoreDidChange must dispose and block TodayStore.
    E2EESessionStore.shared.apply(RuntimeContract.E2eeStateEvent(
      workspaceId: wsId,
      state: .revoked,
      genesisHash: genesis
    ))
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    XCTAssertFalse(store.isPlaintext, "Revoked .e2ee workspace must dispose and block TodayStore")
  }

  func testOfflinePageRetriesWithoutReportingAWriteRejection() async {
    let date = "2026-12-07"
    var service = TodayService.cloud
    var opens = 0
    service.workspaceMode = { _ in .plaintext }
    service.readLocalSnapshot = { _, _, _, _ in nil }
    service.closePage = { _, _, _ in }
    service.openPage = { workspace, user, date, _ in
      opens += 1
      return TodayPageModel(workspaceId: workspace, userId: user, date: date, visible: [], isEmpty: true,
                            canUndo: false, canRedo: false, syncState: opens == 1 ? .offline : .live, revision: opens)
    }
    let state = SessionListState(userId: "u", workspaceId: "w")
    let store = TodayStore(workspaceId: "w", accountUserId: "u", ownerUserId: "u", anchorDate: date,
      source: SessionSource(changes: [], read: { state }, write: { _, _, _ in }), service: service)
    defer { store.dispose() }
    store.ensureDateLoaded(date)
    for _ in 0..<100 where store.page(for: date) == nil { await Task.yield() }
    XCTAssertEqual(store.page(for: date)?.syncState, .offline)
    XCTAssertNil(store.saveState(for: date))
    store.retrySync(date: date)
    store.retrySync(date: date)
    for _ in 0..<100 where store.saveState(for: date) == .retrying { await Task.yield() }
    XCTAssertEqual(opens, 2)
    XCTAssertEqual(store.page(for: date)?.syncState, .live)
    XCTAssertNil(store.saveState(for: date))
    XCTAssertFalse(TodayStore.SaveState.datesFailed(code: "network_error").shouldShowErrorToast)
    XCTAssertFalse(TodayStore.SaveState.syncFailed(code: "offline").shouldShowErrorToast)
    XCTAssertTrue(TodayStore.SaveState.writeFailed(code: "WriterNotBound").shouldShowErrorToast)
    XCTAssertTrue(TodayStore.SaveState.writeFailed(code: "Forbidden").shouldShowErrorToast)
  }

  func testWriteFailureIsVisibleAndRetryReconcilesWithoutReplaying() async throws {
    let date = "2026-12-07"
    var service = TodayService.cloud
    var writes = 0
    var opens = 0
    service.workspaceMode = { _ in .plaintext }
    service.readLocalSnapshot = { _, _, _, _ in nil }
    service.closePage = { _, _, _ in }
    service.openPage = { workspace, user, date, _ in
      opens += 1
      if opens == 2 { throw DataRuntime.failure("network_error", "offline") }
      return TodayPageModel(workspaceId: workspace, userId: user, date: date, visible: [], isEmpty: true,
                            canUndo: false, canRedo: false, syncState: .live, revision: opens)
    }
    service.runCommand = { _, _, _, _ in
      writes += 1
      throw DataRuntime.failure("command_failed", "unconfirmed", runtimeCode: "today_command")
    }
    let state = SessionListState(userId: "u", workspaceId: "w")
    let store = TodayStore(workspaceId: "w", accountUserId: "u", ownerUserId: "u", anchorDate: date,
      source: SessionSource(changes: [], read: { state }, write: { _, _, _ in }), service: service)
    defer { store.dispose() }
    var observed: [TodayStore.SaveState] = []
    store.onChange = { [weak store] change in
      if change.changedDates.contains(date), let state = store?.saveState(for: date) { observed.append(state) }
    }
    let result = await store.runCommand(date: date, command: .insertFirst(.init(text: "once")))
    XCTAssertNil(result)
    XCTAssertEqual(observed.last, .writeFailed(code: "today_command"))
    store.retrySync(date: date)
    XCTAssertEqual(observed.last, .retrying)
    for _ in 0..<100 where store.saveState(for: date) == .retrying { await Task.yield() }
    XCTAssertEqual(observed.last, .syncFailed(code: "network_error"))
    store.retrySync(date: date)
    for _ in 0..<100 where store.saveState(for: date) != nil { await Task.yield() }
    XCTAssertNil(store.saveState(for: date))
    XCTAssertEqual(opens, 3)
    XCTAssertEqual(writes, 1)
  }

  func testACommandReopensAPageTheRuntimeLost() async throws {
    let date = "2026-12-07"
    var opened = 0
    var commands = 0
    var lostReplies = 1
    var rows: [TodayNodeRow] = []
    var onLost: @MainActor () -> Void = {}
    func page(_ workspace: String, _ user: String) -> TodayPageModel {
      TodayPageModel(
        workspaceId: workspace, userId: user, date: date, visible: rows, isEmpty: rows.isEmpty,
        canUndo: false, canRedo: false, syncState: .live, revision: 1
      )
    }
    let service = TodayService(
      listDates: { _, _ in [date] },
      openPage: { workspace, user, _, _ in
        opened += 1
        return page(workspace, user)
      },
      closePage: { _, _, _ in },
      closeAll: {},
      getSubtree: { _, _, _, _ in fatalError("unused") },
      runCommand: { workspace, user, _, _ in
        commands += 1
        if lostReplies > 0 {
          lostReplies -= 1
          onLost()
          throw DataRuntime.failure("command_failed", "today_page_not_open")
        }
        return (true, page(workspace, user), nil)
      },
      extract: { _, _, _, _, _ in fatalError("unused") },
      appendSession: { _, _, _, _, _ in fatalError("unused") },
      readLocalSnapshot: { _, _, _, _ in nil },
      writeLocalSnapshot: { _, _, _, _, _, _ in },
      listLocalDates: { _, _, _ in [] },
      workspaceMode: { _ in .plaintext }
    )
    let state = SessionListState(userId: "u-1", workspaceId: "ws-1")
    let store = TodayStore(
      workspaceId: "ws-1", accountUserId: "u-1", ownerUserId: "u-1", anchorDate: date,
      source: SessionSource(changes: [], read: { state }, write: { _, _, _ in }), service: service
    )
    defer { store.dispose() }

    let saved = await store.runCommand(date: date, command: .insertFirst(.init(text: "typed")))
    XCTAssertNotNil(saved)
    XCTAssertEqual(opened, 2)
    XCTAssertEqual(commands, 2)

    // Repeated once only.
    lostReplies = .max
    let lost = await store.runCommand(date: date, command: .insertFirst(.init(text: "typed")))
    XCTAssertNil(lost)
    XCTAssertEqual(commands, 4)

    // Not repeated on a page that came back without the rows the user saw.
    lostReplies = 0
    rows = [TodayNodeRow(
      id: "n-1", parentId: nil, depth: 0, text: "seen", mentions: [],
      collapsed: false, hasChildren: false, descendantCount: 0, todo: nil
    )]
    _ = await store.runCommand(date: date, command: .insertFirst(.init(text: "seen")))
    XCTAssertNotNil(store.row(date: date, nodeId: "n-1"))
    lostReplies = 1
    rows = []
    commands = 0
    let missing = await store.runCommand(date: date, command: .deleteNodes(.init(ids: ["n-1"])))
    XCTAssertNil(missing)
    XCTAssertEqual(commands, 1)

    // Not reopened for a screen that was left meanwhile.
    lostReplies = 1
    opened = 0
    onLost = { store.dispose() }
    let left = await store.runCommand(date: date, command: .insertFirst(.init(text: "typed")))
    onLost = {}
    XCTAssertNil(left)
    XCTAssertEqual(opened, 0)
  }

  func testRustRuntimeTodayZeroWebViewProjectionAndCommands() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rust-today-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let ws = "ws-rust-today-\(UUID().uuidString)"
    let user = "user-today"
    let date = "2026-12-11"
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    try pins.observe(ws, mode: .plaintext)

    if !MobileLodyClientFactory.isRustLinked {
      XCTAssertThrowsError(try MobileLodyClientFactory.makeClient(
        config: MobileClientConfig(serverId: "", baseDataDir: dir.path, initialWorkspaceId: ws)
      )) { error in
        guard case MobileClientError.failed(let code, _) = error else { return XCTFail("Wrong failure") }
        XCTAssertEqual(code, "capability_unavailable")
      }
      return
    }
    let client = try MobileLodyClientFactory.makeClient(
      config: MobileClientConfig(serverId: "", baseDataDir: dir.appendingPathComponent("repo").path, initialWorkspaceId: ws)
    )
    let rustBackend = RustRuntimeBackend(
      rustRepoURL: dir.appendingPathComponent("rust-repo", isDirectory: true),
      modePins: pins,
      clientFactory: { _ in client },
      authTokenProvider: { _ in "tok" }
    )
    let runtime = DataRuntime(
      localStore: LocalStore(url: dir.appendingPathComponent("catalog.sqlite")),
      backend: rustBackend,
      modePins: pins
    )
    runtime.start(workspace: ws, owner: "owner-today", userId: user)
    XCTAssertNil(runtime.webView)
    XCTAssertEqual(runtime.backendKind, .rust)

    let page = try await runtime.todayOpenPage(userId: user, date: date)
    XCTAssertEqual(page.date, date)
    let res = try await runtime.todayCommand(userId: user, date: date, command: .insertFirst(.init(text: "Zero WebView Note")))
    XCTAssertTrue(res.changed)
    XCTAssertEqual(res.page.visible.first?.text, "Zero WebView Note")
    let nodeId = try XCTUnwrap(res.page.visible.first?.id)
    let cycled = try await runtime.todayCommand(userId: user, date: date, command: .cycleTodo(.init(ids: [nodeId])))
    XCTAssertEqual(cycled.page.visible.first?.todo, .todo)
    let dates = try await runtime.todayListDates(userId: user)
    XCTAssertTrue(dates.dates.contains(date))
    do {
      _ = try await runtime.todayResolveImage(userId: user, date: date, nodeId: nodeId)
      XCTFail("Expected NotFound when resolving image on text node without image")
    } catch {
      let info = (error as NSError).userInfo
      let code = info[DataRuntime.runtimeCodeKey] as? String ?? info[DataRuntime.failureCodeKey] as? String
      XCTAssertEqual(code, "not_found")
    }
    runtime.todayCloseAll()
    runtime.stop()
  }

  func testGfmTableParserHandlesEscapesBreaksAlignmentAndRaggedRows() {
    let text = "| a | b | c |\n|:---|:---:|---:|\n| x \\| y<br>z | mid |\n| 1 | 2 | 3 | 4 |"
    let table = TodayGfmTableParser.parse(text)
    XCTAssertEqual(
      table,
      TodayTableData(
        headers: ["a", "b", "c"],
        alignments: [.left, .center, .right],
        rows: [
          ["x | y\nz", "mid", ""],
          ["1", "2", "3"],
        ]
      )
    )
    XCTAssertNil(TodayGfmTableParser.parse("not a table\njust text"))
    XCTAssertNil(TodayGfmTableParser.parse("| a | b |\n| --- |"))

    let row = TodayNodeRow(
      id: "t-1", parentId: nil, depth: 0, text: text, mentions: [],
      collapsed: false, hasChildren: false, descendantCount: 0, todo: nil, kind: .table
    )
    XCTAssertEqual(TodayTableDataSource.table(for: row), table)
    let metrics = TodayTableLayout.compute(table: table!)
    XCTAssertEqual(metrics.columnWidths.count, 3)
    XCTAssertTrue(metrics.columnWidths.allSatisfy { $0 >= TodayTableLayout.minCellWidth && $0 <= TodayTableLayout.maxCellWidth })
  }

  func testTableLayoutClampsWideCellsTo320ptAndWraps() {
    let wide = String(repeating: "longword ", count: 40)
    let table = TodayTableData(headers: ["Title"], alignments: [.left], rows: [[wide]])
    let metrics = TodayTableLayout.compute(table: table)
    XCTAssertEqual(metrics.columnWidths, [TodayTableLayout.maxCellWidth])
    XCTAssertGreaterThan(metrics.rowHeights[0], TodayTableLayout.minRowHeight * 2)
  }

  func testCodeFoldingCutsAt20LinesAndExpandsToAllLines() {
    let twentyLines = (1...20).map { "line \($0)" }.joined(separator: "\n")
    let notFoldable = TodayCodeFolding.fold(twentyLines, expanded: false)
    XCTAssertFalse(notFoldable.isFoldable)
    XCTAssertFalse(notFoldable.isFolded)
    XCTAssertEqual(notFoldable.totalLines, 20)

    let twentyFiveLines = (1...25).map { "line \($0)" }.joined(separator: "\n")
    let collapsed = TodayCodeFolding.fold(twentyFiveLines, expanded: false)
    XCTAssertTrue(collapsed.isFoldable)
    XCTAssertTrue(collapsed.isFolded)
    XCTAssertEqual(collapsed.totalLines, 25)
    XCTAssertEqual(collapsed.displayedText.split(separator: "\n").count, 20)

    let expanded = TodayCodeFolding.fold(twentyFiveLines, expanded: true)
    XCTAssertTrue(expanded.isFoldable)
    XCTAssertFalse(expanded.isFolded)
    XCTAssertEqual(expanded.displayedText, twentyFiveLines)

    let row = TodayNodeRow(
      id: "c-1", parentId: nil, depth: 0, text: twentyFiveLines, mentions: [],
      collapsed: false, hasChildren: false, descendantCount: 0, todo: .todo, kind: .code, lang: "swift"
    )
    // Contract §1: todo is ignored on code nodes.
    XCTAssertNil(row.effectiveTodo)
    let collapsedHeight = TodayCodeBlockView.measureHeight(text: twentyFiveLines, isExpanded: false, availableWidth: 320)
    let expandedHeight = TodayCodeBlockView.measureHeight(text: twentyFiveLines, isExpanded: true, availableWidth: 320)
    XCTAssertGreaterThan(expandedHeight, collapsedHeight)
  }

  func testImageDisplayBoxMatchesSpecAndUniFFIParity() {
    let tall = TodayImageRef(
      assetId: "ta_01TESTIMAGE00000000000001",
      transport: .cloud,
      mime: "image/png",
      bytes: 120_000,
      width: 800,
      height: 2000
    )
    let collapsed = TodayRichBridge.imageDisplayBox(for: tall, availableWidth: 400, expanded: false)
    let fallbackCollapsed = TodayRichBridge.fallbackImageDisplayBox(for: tall, availableWidth: 400, expanded: false)
    XCTAssertEqual(collapsed, TodayImageDisplayBox(width: 400, height: 480, fullHeight: 1000, cropped: true))
    XCTAssertEqual(collapsed, fallbackCollapsed)

    let expanded = TodayRichBridge.imageDisplayBox(for: tall, availableWidth: 400, expanded: true)
    let fallbackExpanded = TodayRichBridge.fallbackImageDisplayBox(for: tall, availableWidth: 400, expanded: true)
    XCTAssertEqual(expanded, TodayImageDisplayBox(width: 400, height: 1000, fullHeight: 1000, cropped: false))
    XCTAssertEqual(expanded, fallbackExpanded)

    let unlocked = TodayImageRef(
      assetId: "ta_01TESTIMAGE00000000000002",
      transport: .cloud,
      mime: "image/png",
      bytes: 40_000,
      width: 1000,
      height: 500,
      displayWidth: 600,
      displayHeight: 400
    )
    let resized = TodayRichBridge.imageDisplayBox(for: unlocked, availableWidth: 300, expanded: false)
    let fallbackResized = TodayRichBridge.fallbackImageDisplayBox(for: unlocked, availableWidth: 300, expanded: false)
    XCTAssertEqual(resized, TodayImageDisplayBox(width: 300, height: 200, fullHeight: 200, cropped: false))
    XCTAssertEqual(resized, fallbackResized)
  }

  func testImageDownsamplerBoundsExtremeScreenshotResolution() throws {
    let maxPix = TodayImageDecoder.targetMaxPixelSize(
      intrinsicWidth: 1080,
      intrinsicHeight: 12_000,
      displayWidth: 340,
      displayHeight: 3777,
      scale: 3
    )
    XCTAssertEqual(maxPix, TodayImageDecoder.defaultInlineMaxPixelCap)

    // Create a tall synthetic 200x4800 PNG and verify ImageIO downsamples it to <= 512px on the long edge.
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("today-tall-\(UUID().uuidString).png")
    defer { try? FileManager.default.removeItem(at: url) }
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let tallImage = UIGraphicsImageRenderer(size: CGSize(width: 200, height: 4800), format: format).image { ctx in
      UIColor.systemBlue.setFill()
      ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 4800))
    }
    let data = try XCTUnwrap(tallImage.pngData())
    try data.write(to: url)

    let downsampled = try XCTUnwrap(TodayImageDecoder.downsample(url: url, maxPixelSize: 512))
    let decodedMaxSide = max(downsampled.cgImage?.width ?? 0, downsampled.cgImage?.height ?? 0)
    XCTAssertGreaterThan(decodedMaxSide, 0)
    XCTAssertLessThanOrEqual(decodedMaxSide, 512)
  }

  func testTableDataSourcePrefersStructuredTableOverGfmTextAndKeepsFallback() {
    let wireTable = RuntimeContract.TodayTable(
      header: ["Surface", "Status", "Notes"],
      align: [.left, nil, .right],
      rows: [
        ["iOS", "Ready", "a | b\nline 2"],
        ["Android", "Ready", "42"],
      ]
    )
    let structuredWireRow = RuntimeContract.TodayRow(
      id: "t-struct",
      parentId: nil,
      depth: 0,
      text: "stale or malformed projection without delimiter",
      mentions: [],
      collapsed: false,
      hasChildren: false,
      descendantCount: 0,
      todo: nil,
      kind: .table,
      lang: nil,
      table: wireTable,
      image: nil
    )
    let structuredRow = TodayNodeRow(structuredWireRow)
    let resolved = TodayTableDataSource.table(for: structuredRow)
    XCTAssertEqual(
      resolved,
      TodayTableData(
        headers: ["Surface", "Status", "Notes"],
        alignments: [.left, nil, .right],
        rows: [
          ["iOS", "Ready", "a | b\nline 2"],
          ["Android", "Ready", "42"],
        ]
      )
    )

    // Structured table wins even when text is a different valid GFM table (lagging text projection after CRDT merge).
    let laggingRow = TodayNodeRow(
      id: "t-lag",
      parentId: nil,
      depth: 0,
      text: "| Old |\n| --- |\n| value |",
      mentions: [],
      collapsed: false,
      hasChildren: false,
      descendantCount: 0,
      todo: nil,
      kind: .table,
      table: TodayTableData(headers: ["New"], alignments: [.center], rows: [["merged"]])
    )
    XCTAssertEqual(
      TodayTableDataSource.table(for: laggingRow),
      TodayTableData(headers: ["New"], alignments: [.center], rows: [["merged"]])
    )

    // When structured `table` is absent (WebView-only / legacy row), fall back to GFM `text`.
    let legacyRow = TodayNodeRow(
      id: "t-legacy",
      parentId: nil,
      depth: 0,
      text: "| A | B |\n| :--- | ---: |\n| 1 | 2 |",
      mentions: [],
      collapsed: false,
      hasChildren: false,
      descendantCount: 0,
      todo: nil,
      kind: .table,
      table: nil
    )
    XCTAssertEqual(
      TodayTableDataSource.table(for: legacyRow),
      TodayTableData(headers: ["A", "B"], alignments: [.left, .right], rows: [["1", "2"]])
    )

    // Non-table rows never resolve as tables even if structured data is attached.
    let textRow = TodayNodeRow(
      id: "t-text",
      parentId: nil,
      depth: 0,
      text: "hello",
      mentions: [],
      collapsed: false,
      hasChildren: false,
      descendantCount: 0,
      todo: nil,
      kind: .text,
      table: TodayTableData(headers: ["H"], alignments: [nil], rows: [["V"]])
    )
    XCTAssertNil(TodayTableDataSource.table(for: textRow))
  }

  func testThumbHashDecodingAndPlaceholderViewRendering() throws {
    // 1. RGBA bitmap builder works on both Rust-linked and WebView-only builds.
    let rgba = Data((0..<(4 * 2)).flatMap { idx -> [UInt8] in
      [UInt8((idx * 30) & 0xFF), 120, 210, 255]
    })
    let bitmapImage = try XCTUnwrap(TodayImageDecoder.makeRGBAImage(width: 4, height: 2, rgba: rgba))
    XCTAssertEqual(bitmapImage.cgImage?.width, 4)
    XCTAssertEqual(bitmapImage.cgImage?.height, 2)
    XCTAssertNil(TodayImageDecoder.makeRGBAImage(width: 4, height: 2, rgba: Data([1, 2, 3])))
    XCTAssertNil(TodayImageDecoder.makeRGBAImage(width: 0, height: 2, rgba: Data()))

    let validHash = "1QcSHQRnh493V4dIh4eXh1h4kJUI"
    if MobileLodyClientFactory.isRustLinked {
      let decoded = try XCTUnwrap(TodayRichBridge.thumbhashRGBA(for: validHash))
      XCTAssertGreaterThan(decoded.width, 0)
      XCTAssertLessThanOrEqual(decoded.width, 32)
      XCTAssertGreaterThan(decoded.height, 0)
      XCTAssertLessThanOrEqual(decoded.height, 32)
      XCTAssertEqual(decoded.rgba.count, decoded.width * decoded.height * 4)

      XCTAssertThrowsError(try TodayRichBridge.thumbhashRGBA(for: "%%")) { error in
        guard case MobileClientError.failed(let code, _) = error else {
          return XCTFail("Expected MobileClientError.failed, got \(error)")
        }
        XCTAssertEqual(code, "invalid_input")
      }
    }

    let validImg = TodayImageRef(
      assetId: "ta_01THUMBHASH0000000000001",
      transport: .cloud,
      mime: "image/png",
      bytes: 1000,
      width: 400,
      height: 300,
      thumbhash: validHash
    )
    let invalidImg = TodayImageRef(
      assetId: "ta_01THUMBHASH0000000000002",
      transport: .cloud,
      mime: "image/png",
      bytes: 1000,
      width: 400,
      height: 300,
      thumbhash: "%%not-valid%%"
    )
    let absentImg = TodayImageRef(
      assetId: "ta_01THUMBHASH0000000000003",
      transport: .cloud,
      mime: "image/png",
      bytes: 1000,
      width: 400,
      height: 300,
      thumbhash: nil
    )

    let placeholder = TodayImagePlaceholderView(frame: CGRect(x: 0, y: 0, width: 320, height: 240))
    placeholder.apply(.loading(validImg))
    if MobileLodyClientFactory.isRustLinked {
      XCTAssertNotNil(placeholder.displayedThumbHashImage, "Valid ThumbHash must render in loading placeholder")
    } else {
      XCTAssertNil(placeholder.displayedThumbHashImage)
    }

    // Invalid or absent ThumbHash falls back to plain fill without crashing.
    placeholder.apply(.loading(invalidImg))
    XCTAssertNil(placeholder.displayedThumbHashImage)

    placeholder.apply(.loading(absentImg))
    XCTAssertNil(placeholder.displayedThumbHashImage)

    // Transitioning out of loading clears any previous ThumbHash image.
    placeholder.apply(.loading(validImg))
    placeholder.apply(.unavailableEncrypted)
    XCTAssertNil(placeholder.displayedThumbHashImage)
  }

  func testImagePlaceholderStatesForLocalAndEncryptedAssets() {
    let localImg = TodayImageRef(
      assetId: "ta_01LOCAL000000000000000001",
      transport: .local,
      machineId: "MacBook Pro",
      mime: "image/png",
      bytes: 1000,
      width: 400,
      height: 300
    )
    XCTAssertEqual(
      TodayImagePlaceholderState.immediateUnavailable(for: localImg),
      .unavailableLocal(machineId: "MacBook Pro")
    )

    // Encrypted cloud images are now resolved and decrypted by `today_resolve_image`,
    // so they are NOT short-circuited before attempting resolution.
    let encryptedImg = TodayImageRef(
      assetId: "ta_01ENCR0000000000000000001",
      transport: .cloud,
      mime: "image/png",
      bytes: 1000,
      width: 400,
      height: 300,
      encrypted: true
    )
    XCTAssertNil(TodayImagePlaceholderState.immediateUnavailable(for: encryptedImg))
    XCTAssertEqual(
      TodayImagePlaceholderState.fromError(DataRuntime.failure("forbidden", "workspace is locked or revoked"), image: encryptedImg),
      .unavailableEncrypted
    )
    XCTAssertEqual(
      TodayImagePlaceholderState.fromError(DataRuntime.failure("unauthorized", "encrypted attachment grant unavailable"), image: encryptedImg),
      .unavailableEncrypted
    )
    XCTAssertEqual(
      TodayImagePlaceholderState.fromError(DataRuntime.failure("unavailable", "network error"), image: encryptedImg),
      .failed(retryable: true)
    )
    XCTAssertEqual(
      TodayImagePlaceholderState.fromError(DataRuntime.failure("not_found", "missing"), image: encryptedImg),
      .notFound
    )

    let cloudImg = TodayImageRef(
      assetId: "ta_01CLOUD000000000000000001",
      transport: .cloud,
      mime: "image/png",
      bytes: 1000,
      width: 400,
      height: 300
    )
    XCTAssertNil(TodayImagePlaceholderState.immediateUnavailable(for: cloudImg))
    XCTAssertEqual(
      TodayImagePlaceholderState.fromError(DataRuntime.failure("not_found", "missing"), image: cloudImg),
      .notFound
    )
  }

  func testNodeLinkCopyBuildsCloudAndLocalPayloadsWithMentionLabels() throws {
    let cloud = try TodayRichBridge.nodeLink(
      workspaceId: "ws_1",
      userId: "u1",
      date: "2026-12-17",
      nodeId: "3@7",
      labelText: "  ",
      webOrigin: TodayRichBridge.webAppOrigin,
      workspaceSlug: "team"
    )
    let fallbackCloud = try TodayRichBridge.fallbackNodeLink(
      workspaceId: "ws_1",
      userId: "u1",
      date: "2026-12-17",
      nodeId: "3@7",
      labelText: "  ",
      webOrigin: TodayRichBridge.webAppOrigin,
      workspaceSlug: "team"
    )
    XCTAssertEqual(cloud, fallbackCloud)
    XCTAssertEqual(cloud.label, "2026-12-17")
    XCTAssertEqual(cloud.plainText, "https://lody.ai/team/today?member=u1&date=2026-12-17&workspace=ws_1&focus=3%407")
    XCTAssertEqual(cloud.lodyUrl, "lody://today/u1/2026-12-17?workspace=ws_1&focus=3%407")

    let local = try TodayRichBridge.nodeLink(
      workspaceId: "ws_1",
      userId: "u1",
      date: "2026-12-17",
      nodeId: "3@7",
      labelText: "a <b> & \"c\"",
      webOrigin: nil,
      workspaceSlug: nil
    )
    let fallbackLocal = try TodayRichBridge.fallbackNodeLink(
      workspaceId: "ws_1",
      userId: "u1",
      date: "2026-12-17",
      nodeId: "3@7",
      labelText: "a <b> & \"c\"",
      webOrigin: nil,
      workspaceSlug: nil
    )
    XCTAssertEqual(local, fallbackLocal)
    XCTAssertNil(local.webUrl)
    XCTAssertEqual(local.plainText, local.lodyUrl)
    XCTAssertTrue(local.html.contains(">a &lt;b&gt; &amp; &quot;c&quot;</a>"))

    let pbItem = TodayRichActions.pasteboardItem(for: cloud)
    XCTAssertEqual(pbItem["public.plain-text"] as? String, cloud.plainText)
    XCTAssertEqual(pbItem["public.html"] as? String, cloud.html)

    // Verify mention titles expand cleanly for Copy link labels.
    let sessionState = SessionListState(
      userId: "u1",
      workspaceId: "ws_1",
      loading: false,
      connected: true,
      catalog: SessionCatalog(sessions: [
        SessionItem(id: "s1", title: "Ship Rich Nodes", status: "idle", archived: false, pinned: false, lastMessageAt: 0, lastReadAt: 0)
      ])
    )
    let source = SessionSource(changes: [], read: { sessionState }, write: { _, _, _ in }, statusCommand: { _, _, _ in 1 })
    let row = TodayNodeRow(
      id: "3@7",
      parentId: nil,
      depth: 0,
      text: "Review \u{FFFC} with \u{FFFC}",
      mentions: [
        TodayMentionRef(start: 7, kind: "session", id: "s1"),
        TodayMentionRef(start: 14, kind: "member", id: "m1"),
      ],
      collapsed: false,
      hasChildren: false,
      descendantCount: 0,
      todo: nil
    )
    let label = TodayRowRenderer.plainLabelText(
      for: row,
      source: source,
      memberName: { $0 == "m1" ? "Alice" : nil }
    )
    XCTAssertEqual(label, "Review Ship Rich Nodes with @Alice")
  }

  func testHiddenTodayTabDefersWorkspaceReloadUntilVisible() async throws {
    LodyToastOverlay.shared.dismiss()
    defer { LodyToastOverlay.shared.dismiss() }

    let suffix = UUID().uuidString
    let wsA = "ws-hidden-a-\(suffix)"
    let wsB = "ws-hidden-b-\(suffix)"
    let changed = Notification.Name("TodayHiddenTabTest.\(suffix)")
    var state = SessionListState(userId: "u-1", workspaceId: wsA, loading: false, connected: true)
    let source = SessionSource(changes: [changed], read: { state }, write: { _, _, _ in })

    var listedWorkspaces: [String] = []
    var openedWorkspaces: [String] = []
    let service = TodayService(
      listDates: { ws, _ in
        listedWorkspaces.append(ws)
        return ["2026-12-25"]
      },
      openPage: { ws, user, date, _ in
        openedWorkspaces.append(ws)
        return TodayPageModel(
          workspaceId: ws, userId: user, date: date, visible: [], isEmpty: true,
          canUndo: false, canRedo: false, syncState: .live, revision: 1
        )
      },
      closePage: { _, _, _ in },
      closeAll: {},
      getSubtree: { _, _, _, _ in fatalError("unused") },
      runCommand: { _, _, _, _ in fatalError("unused") },
      extract: { _, _, _, _, _ in fatalError("unused") },
      appendSession: { _, _, _, _, _ in fatalError("unused") },
      readLocalSnapshot: { _, _, _, _ in nil },
      writeLocalSnapshot: { _, _, _, _, _, _ in },
      listLocalDates: { _, _, _ in [] },
      workspaceMode: { _ in .plaintext }
    )

    let tab = TodayTabController(source: source, service: service)
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
    window.rootViewController = tab
    window.makeKeyAndVisible()
    tab.beginAppearanceTransition(true, animated: false)
    tab.endAppearanceTransition()

    for _ in 0..<50 where !listedWorkspaces.contains(wsA) {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(listedWorkspaces, [wsA])
    XCTAssertEqual(tab.children.count, 1)

    // Hide the Today tab (simulating switching back to the Chats tab) and switch workspace to wsB.
    tab.beginAppearanceTransition(false, animated: false)
    tab.view.removeFromSuperview()
    window.rootViewController = UIViewController()
    tab.endAppearanceTransition()

    state.workspaceId = wsB
    NotificationCenter.default.post(name: changed, object: nil)
    try await Task.sleep(for: .milliseconds(50))

    XCTAssertTrue(tab.children.isEmpty, "Old workspace TodayStreamController should be torn down immediately on workspace switch")
    XCTAssertFalse(listedWorkspaces.contains(wsB), "Hidden Today tab must not load the new workspace while offscreen")
    XCTAssertFalse(openedWorkspaces.contains(wsB), "Hidden Today tab must not open pages for the new workspace while offscreen")
    XCTAssertEqual(LodyToastOverlay.shared.pillCount, 0)

    // Returning to Today starts loading wsB once visible again.
    window.rootViewController = tab
    tab.beginAppearanceTransition(true, animated: false)
    tab.endAppearanceTransition()

    for _ in 0..<50 where !openedWorkspaces.contains(wsB) {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertTrue(listedWorkspaces.contains(wsB))
    XCTAssertTrue(openedWorkspaces.contains(wsB))
    XCTAssertEqual(LodyToastOverlay.shared.pillCount, 0)
  }

  func testTodayStoreDefersTransientNotReadyWithoutToastingAndRecoversWhenCatalogReady() async throws {
    LodyToastOverlay.shared.dismiss()
    defer { LodyToastOverlay.shared.dismiss() }

    XCTAssertFalse(TodayStore.SaveState.datesFailed(code: "not_ready").shouldShowErrorToast)
    XCTAssertFalse(TodayStore.SaveState.syncFailed(code: "metadata_not_ready").shouldShowErrorToast)
    XCTAssertFalse(TodayStore.SaveState.syncFailed(code: "runtime_replaced").shouldShowErrorToast)
    XCTAssertFalse(TodayStore.SaveState.syncFailed(code: "workspace_blocked").shouldShowErrorToast)

    let date = "2026-12-25"
    let changed = Notification.Name("TodayTransientNotReady.\(UUID().uuidString)")
    var state = SessionListState(userId: "u-1", workspaceId: "ws-1", loading: true, connected: true)
    let source = SessionSource(changes: [changed], read: { state }, write: { _, _, _ in })

    var listAttempts = 0
    var openAttempts = 0
    var ready = false
    let service = TodayService(
      listDates: { _, _ in
        listAttempts += 1
        guard ready else { throw DataRuntime.notReady }
        return [date]
      },
      openPage: { ws, user, d, _ in
        openAttempts += 1
        return TodayPageModel(
          workspaceId: ws, userId: user, date: d, visible: [], isEmpty: true,
          canUndo: false, canRedo: false, syncState: .live, revision: 1
        )
      },
      closePage: { _, _, _ in },
      closeAll: {},
      getSubtree: { _, _, _, _ in fatalError("unused") },
      runCommand: { _, _, _, _ in fatalError("unused") },
      extract: { _, _, _, _, _ in fatalError("unused") },
      appendSession: { _, _, _, _, _ in fatalError("unused") },
      readLocalSnapshot: { _, _, _, _ in nil },
      writeLocalSnapshot: { _, _, _, _, _, _ in },
      listLocalDates: { _, _, _ in [date, "2026-12-24", "2026-12-23"] },
      workspaceMode: { _ in .plaintext }
    )

    let store = TodayStore(
      workspaceId: "ws-1", accountUserId: "u-1", ownerUserId: "u-1", anchorDate: date,
      source: source, service: service
    )
    defer { store.dispose() }

    store.start()
    for _ in 0..<50 where listAttempts == 0 {
      try await Task.sleep(for: .milliseconds(10))
    }
    try await Task.sleep(for: .milliseconds(30))

    XCTAssertEqual(listAttempts, 1)
    XCTAssertEqual(openAttempts, 0, "Transient not_ready from listDates must not cascade into failing openPage calls")
    XCTAssertNil(store.saveState(for: date))
    XCTAssertEqual(LodyToastOverlay.shared.pillCount, 0)

    // Once the runtime finishes loading and catalog publishes, TodayStore retries automatically.
    ready = true
    state.loading = false
    NotificationCenter.default.post(name: changed, object: nil)

    for _ in 0..<50 where store.page(for: date) == nil {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(listAttempts, 2)
    XCTAssertGreaterThanOrEqual(openAttempts, 1)
    XCTAssertEqual(store.page(for: date)?.syncState, .live)
    XCTAssertEqual(LodyToastOverlay.shared.pillCount, 0)
  }

  func testTodayStoreSuppressesErrorToastsWhenOffscreenOrWorkspaceChanged() async throws {
    LodyToastOverlay.shared.dismiss()
    defer { LodyToastOverlay.shared.dismiss() }

    let date1 = "2026-12-25"
    let date2 = "2026-12-24"
    var state = SessionListState(userId: "u-1", workspaceId: "ws-1", loading: false, connected: true)
    let source = SessionSource(changes: [], read: { state }, write: { _, _, _ in })

    let service = TodayService(
      listDates: { _, _ in [date1, date2] },
      openPage: { _, _, _, _ in throw DataRuntime.failure("server_error", "boom") },
      closePage: { _, _, _ in },
      closeAll: {},
      getSubtree: { _, _, _, _ in fatalError("unused") },
      runCommand: { _, _, _, _ in fatalError("unused") },
      extract: { _, _, _, _, _ in fatalError("unused") },
      appendSession: { _, _, _, _, _ in fatalError("unused") },
      readLocalSnapshot: { _, _, _, _ in nil },
      writeLocalSnapshot: { _, _, _, _, _, _ in },
      listLocalDates: { _, _, _ in [] },
      workspaceMode: { _ in .plaintext }
    )

    let store = TodayStore(
      workspaceId: "ws-1", accountUserId: "u-1", ownerUserId: "u-1", anchorDate: date1,
      source: source, service: service
    )
    defer { store.dispose() }

    let surface = NSObject()
    store.setSurfaceVisible(false, owner: surface)
    store.ensureDateLoaded(date1)
    for _ in 0..<50 where store.saveState(for: date1) == nil {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(store.saveState(for: date1), .syncFailed(code: "server_error"))
    XCTAssertEqual(LodyToastOverlay.shared.pillCount, 0, "Offscreen TodayStore must not show global toasts")

    // Becoming visible allows error toasts for the active workspace.
    store.setSurfaceVisible(true, owner: surface)
    store.ensureDateLoaded(date2)
    for _ in 0..<50 where store.saveState(for: date2) == nil {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(LodyToastOverlay.shared.pillCount, 1)

    // Switching away from this workspace disables error toasts immediately.
    state.workspaceId = "ws-2"
    XCTAssertFalse(store.allowsErrorToasts)
  }

  func testToastOverlayDeduplicatesMatchingActionToastsAndUpdatesAction() {
    LodyToastOverlay.shared.dismiss()
    defer { LodyToastOverlay.shared.dismiss() }

    var triggered = 0
    LodyToastOverlay.shared.show(message: "Could not sync Today.", kind: .error, actionTitle: "Retry sync") {
      triggered = 1
    }
    LodyToastOverlay.shared.show(message: "Could not sync Today.", kind: .error, actionTitle: "Retry sync") {
      triggered = 2
    }
    LodyToastOverlay.shared.show(message: "Could not sync Today.", kind: .error, actionTitle: "Retry sync") {
      triggered = 3
    }

    XCTAssertEqual(LodyToastOverlay.shared.pillCount, 1, "Repeated identical toasts with actions must not stack")
    LodyToastOverlay.shared.performFrontAction()
    XCTAssertEqual(triggered, 3, "Deduplicated toast should invoke the latest action handler")
    XCTAssertEqual(LodyToastOverlay.shared.pillCount, 0)
  }
}
