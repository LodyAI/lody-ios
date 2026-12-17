import Darwin
import UIKit
import XCTest
@testable import LodyKit

@MainActor
final class ScrollPerformanceTests: XCTestCase {
  private struct ScrollMetrics {
    let label: String
    let steps: Int
    let totalWallMs: Double
    let totalCpuMs: Double
    let avgMs: Double
    let p50Ms: Double
    let p95Ms: Double
    let maxMs: Double
    let hitches120Hz: Int
    let hitches60Hz: Int

    var summary: String {
      String(
        format: "[PERF] %@ | steps=%d totalWall=%.2fms totalCPU=%.2fms avg=%.3fms p50=%.3fms p95=%.3fms max=%.3fms hitch120(>8.33ms)=%d hitch60(>16.67ms)=%d",
        label, steps, totalWallMs, totalCpuMs, avgMs, p50Ms, p95Ms, maxMs, hitches120Hz, hitches60Hz
      )
    }
  }

  private static func threadCpuTimeSeconds() -> Double {
    var ts = timespec()
    clock_gettime(CLOCK_THREAD_CPUTIME_ID, &ts)
    return Double(ts.tv_sec) + Double(ts.tv_nsec) / 1_000_000_000.0
  }

  private static func measureSteps(label: String, steps: Int, body: (Int) -> Void) -> ScrollMetrics {
    var samples: [Double] = []
    samples.reserveCapacity(steps)
    let cpuStart = threadCpuTimeSeconds()
    let wallStart = CACurrentMediaTime()
    for step in 0..<steps {
      let c0 = threadCpuTimeSeconds()
      body(step)
      let dt = (threadCpuTimeSeconds() - c0) * 1000.0
      samples.append(dt)
    }
    let totalWallMs = (CACurrentMediaTime() - wallStart) * 1000.0
    let totalCpuMs = (threadCpuTimeSeconds() - cpuStart) * 1000.0
    let sorted = samples.sorted()
    let avg = samples.reduce(0, +) / Double(max(1, samples.count))
    let p50 = sorted[sorted.count / 2]
    let p95 = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
    let maxMs = sorted.last ?? 0
    let h120 = samples.filter { $0 > 8.333 }.count
    let h60 = samples.filter { $0 > 16.667 }.count
    let metrics = ScrollMetrics(
      label: label,
      steps: steps,
      totalWallMs: totalWallMs,
      totalCpuMs: totalCpuMs,
      avgMs: avg,
      p50Ms: p50,
      p95Ms: p95,
      maxMs: maxMs,
      hitches120Hz: h120,
      hitches60Hz: h60
    )
    print(metrics.summary)
    return metrics
  }

  private func primeTestAvatarImage(url: URL, color: UIColor) {
    let size = CGSize(width: 48, height: 48)
    let image = UIGraphicsImageRenderer(size: size).image { ctx in
      color.setFill()
      ctx.fill(CGRect(origin: .zero, size: size))
    }
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("perf-avatar-\(UUID().uuidString).png")
    if let data = image.pngData() {
      try? data.write(to: file)
      LodyListPhoto.prime(url, from: file)
      try? FileManager.default.removeItem(at: file)
    }
  }

  func testChatListScrollBenchmark() throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
    let host = UIViewController()
    let nav = UINavigationController(rootViewController: host)
    let list = ChatListView(frame: window.bounds)
    list.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    host.view.addSubview(list)
    window.rootViewController = nav
    window.makeKeyAndVisible()
    window.layoutIfNeeded()

    let repoAvatar = RepositoryImages.url("lodyai/lody-ios")!
    primeTestAvatarImage(url: repoAvatar, color: .systemIndigo)
    let ownerURL = URL(string: "https://avatars.githubusercontent.com/u/123456?v=4")!
    primeTestAvatarImage(url: ownerURL, color: .systemTeal)

    var sections: [LodyListSection] = []
    var owners: [String: WorkspaceMember] = [:]
    let prStatuses = ["open", "merged", "draft", "closed", ""]
    let ciStates = ["pass", "fail", "pending", "expected", ""]
    let tints = ["", "", "", "blue", "warning", "danger"]

    for s in 0..<8 {
      var rows: [LodyListRow] = []
      let rowCount = s == 0 ? 12 : 24
      for i in 0..<rowCount {
        let id = "sec-\(s)-row-\(i)"
        var row = LodyListRow()
        row.id = id
        row.title = i % 3 == 0
          ? "修复对话页和列表页滚动卡顿与发热问题 #\(s)-\(i)"
          : "Optimize UIKit scroll pipeline & thermal budget \(s)-\(i)"
        row.place = "lody-ios"
        row.placeIsRepo = true
        row.repository = "lodyai/lody-ios"
        row.branch = "perf/scroll-\(s)-\(i)"
        row.value = "\(i + 1)m"
        row.unread = (i % 4 == 0)
        row.imageTint = tints[(s + i) % tints.count]
        row.prStatus = prStatuses[(s + i) % prStatuses.count]
        row.prCI = ciStates[(s + i) % ciStates.count]
        if i % 6 == 2 && i + 2 < rowCount {
          row.treeParent = true
          row.childCount = 2
        } else if i % 6 == 3 || i % 6 == 4 {
          row.parentId = "sec-\(s)-row-\(i - (i % 6 == 3 ? 1 : 2))"
          row.lastChild = (i % 6 == 4)
        }
        rows.append(row)
        owners[id] = WorkspaceMember(id: "u-\(i % 4)", name: "Member \(i % 4)", image: ownerURL.absoluteString)
      }
      sections.append(LodyListSection(
        id: "section-\(s)",
        header: s == 0 ? "Pinned" : "Project Group \(s)",
        rows: rows,
        project: s == 0 ? nil : LodyListSection.Project(repository: "lodyai/lody-ios", tint: "")
      ))
    }

    list.owners = owners
    list.setSections(sections)
    list.layoutIfNeeded()
    list.collection.layoutIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))

    let collection = list.collection!
    let minY = -collection.adjustedContentInset.top
    let maxY = max(minY + 1000, collection.contentSize.height - collection.bounds.height + collection.adjustedContentInset.bottom)

    // 1. Full sweep scroll (down and back up) — exercises cell dequeue + layout + topFade + projectIndex.
    let sweep = Self.measureSteps(label: "ChatList.fullSweep", steps: 240) { step in
      let progress = step < 120 ? CGFloat(step) / 119.0 : CGFloat(239 - step) / 119.0
      let y = minY + (maxY - minY) * progress
      collection.contentOffset = CGPoint(x: 0, y: y)
      collection.setNeedsLayout()
      collection.layoutIfNeeded()
      list.layoutIfNeeded()
    }

    // 2. Micro-scroll (6pt per frame, 120Hz cadence) — isolates per-frame layoutSubviews overhead.
    collection.contentOffset = CGPoint(x: 0, y: minY + 400)
    collection.layoutIfNeeded()
    let micro = Self.measureSteps(label: "ChatList.microScroll", steps: 120) { step in
      let y = minY + 400 + CGFloat(step % 40) * 6.0
      collection.contentOffset = CGPoint(x: 0, y: y)
      collection.setNeedsLayout()
      collection.layoutIfNeeded()
      list.layoutIfNeeded()
    }

    XCTAssertGreaterThan(sweep.steps, 0)
    XCTAssertGreaterThan(micro.steps, 0)
#if DEBUG
    XCTAssertEqual(sweep.hitches60Hz, 0, "ChatList fullSweep must stay within 60Hz even in Debug (-Onone)")
    XCTAssertLessThan(sweep.p95Ms, 8.333, "ChatList fullSweep p95 must meet 120Hz frame budget (<=8.33ms)")
#else
    XCTAssertEqual(sweep.hitches120Hz, 0, "ChatList fullSweep must meet 120Hz frame budget (<=8.33ms)")
#endif
    XCTAssertEqual(micro.hitches120Hz, 0, "ChatList microScroll must meet 120Hz frame budget (<=8.33ms)")
    XCTAssertLessThan(micro.avgMs, 1.0, "ChatList microScroll per-frame CPU should stay well under 1ms")

    // 3. Live catalog updates (mutating active session status/value/unread while visible).
    var liveSections = sections
    let liveUpdate = Self.measureSteps(label: "ChatList.liveCatalogUpdate", steps: 30) { step in
      liveSections[0].rows[step % liveSections[0].rows.count].value = "\(step + 1)s"
      liveSections[0].rows[step % liveSections[0].rows.count].unread.toggle()
      liveSections[1].rows[step % liveSections[1].rows.count].prCI = (step % 2 == 0) ? "pass" : "pending"
      list.setSections(liveSections)
      list.layoutIfNeeded()
      collection.layoutIfNeeded()
    }
    XCTAssertEqual(liveUpdate.hitches120Hz, 0, "ChatList liveCatalogUpdate must meet 120Hz budget (<=8.33ms)")

    // 4. Section fold / unfold cycles (24-row project group, discrete user taps).
    list.projectScope = "perf-scope"
    var toggleSamples: [Double] = []
    toggleSamples.reserveCapacity(10)
    var toggleWallMs = 0.0
    for _ in 0..<10 {
      let w0 = CACurrentMediaTime()
      let c0 = Self.threadCpuTimeSeconds()
      list.toggleGroup("section-1")
      list.layoutIfNeeded()
      collection.layoutIfNeeded()
      toggleSamples.append((Self.threadCpuTimeSeconds() - c0) * 1000.0)
      toggleWallMs += (CACurrentMediaTime() - w0) * 1000.0
      RunLoop.main.run(until: Date().addingTimeInterval(0.30))
    }
    let toggleCpuMs = toggleSamples.reduce(0, +)
    let toggleSorted = toggleSamples.sorted()
    let toggleAvg = toggleCpuMs / Double(toggleSamples.count)
    let toggleP50 = toggleSorted[toggleSorted.count / 2]
    let toggleP95 = toggleSorted[min(toggleSorted.count - 1, Int(Double(toggleSorted.count) * 0.95))]
    let toggleMax = toggleSorted.last ?? 0
    let toggleH120 = toggleSamples.filter { $0 > 8.333 }.count
    let toggleH60 = toggleSamples.filter { $0 > 16.667 }.count
    print(String(
      format: "[PERF] ChatList.toggleGroup | steps=%d totalWall=%.2fms totalCPU=%.2fms avg=%.3fms p50=%.3fms p95=%.3fms max=%.3fms hitch120(>8.33ms)=%d hitch60(>16.67ms)=%d",
      toggleSamples.count, toggleWallMs, toggleCpuMs, toggleAvg, toggleP50, toggleP95, toggleMax, toggleH120, toggleH60
    ))
#if DEBUG
    XCTAssertLessThan(toggleAvg, 16.667, "ChatList toggleGroup avg must stay under 16.67ms in Debug")
#else
    XCTAssertEqual(toggleH60, 0, "ChatList toggleGroup must stay hitch-free (<=16.67ms) on every tap")
    XCTAssertLessThan(toggleAvg, 11.0, "ChatList toggleGroup avg should stay close to the 120Hz frame budget")
#endif

    // Structural thermal & GPU invariants: no CALayer.mask offscreen pass, no SwiftUI UIHostingView per cell.
    let topFade = try XCTUnwrap(list.subviews.compactMap { $0 as? LodyEdgeFade }.first)
    XCTAssertNil(topFade.layer.mask, "LodyEdgeFade must use CAGradientLayer, not CALayer.mask")
    XCTAssertTrue(
      topFade.subviews.allSatisfy { $0.layer.mask == nil },
      "LodyEdgeFade subviews must not install CALayer.mask"
    )
    XCTAssertFalse(collection.visibleCells.isEmpty)
    for cell in collection.visibleCells {
      XCTAssertTrue(cell is ChatListSessionCell, "Visible session cells must use pure UIKit ChatListSessionCell")
    }
  }

  func testProjectsList120HzBenchmark() throws {
    let repoAvatar = RepositoryImages.url("lodyai/lody-ios")!
    primeTestAvatarImage(url: repoAvatar, color: .systemIndigo)

    var projects: [SessionProject] = []
    var sessions: [SessionItem] = []
    let now = Date().timeIntervalSince1970 * 1000
    for i in 0..<60 {
      let projectId = "proj-\(i)"
      let isGitHub = i % 3 != 0
      var project = SessionProject(
        id: projectId,
        name: isGitHub ? "lodyai/lody-ios" : "local-project-\(i)",
        rootPath: "/Users/dev/project-\(i)",
        repoFullName: isGitHub ? "lodyai/lody-ios" : nil
      )
      project.machineId = "m-1"
      projects.append(project)
      let status: String
      switch i % 4 {
      case 0: status = "running"
      case 1: status = "waiting_for_approval"
      case 2: status = "completed"
      default: status = "idle"
      }
      var session = SessionItem(
        id: "sess-\(i)",
        title: "Session \(i)",
        status: status,
        projectId: projectId,
        lastMessageAt: now - Double(i * 30_000),
        machineId: "m-1"
      )
      if i % 4 == 3 {
        session.pullRequests = [SessionPullRequest(
          repository: "lodyai/lody-ios",
          number: 100 + i,
          status: "open",
          url: "https://github.com/lodyai/lody-ios/pull/\(100 + i)"
        )]
      }
      sessions.append(session)
    }

    let catalog = SessionCatalog(
      projects: projects,
      sessions: sessions,
      machineIds: ["m-1"],
      machineNames: ["m-1": "MacBook Pro"]
    )
    let state = SessionListState(
      userId: "user-1",
      workspaceId: "ws-1",
      loading: false,
      connected: true,
      catalog: catalog
    )
    let source = SessionSource(changes: [], read: { state }, write: { _, _, _ in })
    let controller = ProjectsListController(source: source)
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
    let nav = UINavigationController(rootViewController: controller)
    window.rootViewController = nav
    window.makeKeyAndVisible()
    window.layoutIfNeeded()
    controller.list.layoutIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))

    let collection = controller.list!
    let minY = -collection.adjustedContentInset.top
    let maxY = max(minY + 1000, collection.contentSize.height - collection.bounds.height + collection.adjustedContentInset.bottom)

    let sweep = Self.measureSteps(label: "ProjectsList.fullSweep", steps: 120) { step in
      let progress = step < 60 ? CGFloat(step) / 59.0 : CGFloat(119 - step) / 59.0
      collection.contentOffset = CGPoint(x: 0, y: minY + (maxY - minY) * progress)
      collection.setNeedsLayout()
      collection.layoutIfNeeded()
    }

    XCTAssertEqual(sweep.hitches120Hz, 0, "ProjectsList fullSweep must meet 120Hz budget (<=8.33ms)")
    XCTAssertFalse(collection.visibleCells.isEmpty)
    for cell in collection.visibleCells {
      XCTAssertTrue(cell is ProjectCardCell, "ProjectsList cells must use pure UIKit ProjectCardCell")
    }
  }

  func testConversationScrollBenchmark() async throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
    let host = UIViewController()
    let nav = UINavigationController(rootViewController: host)
    let chat = LodyChatView(frame: window.bounds)
    chat.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    host.view.addSubview(chat)
    window.rootViewController = nav
    window.makeKeyAndVisible()
    window.layoutIfNeeded()

    let avatarURL = URL(string: "https://avatars.githubusercontent.com/u/999999?v=4")!
    primeTestAvatarImage(url: avatarURL, color: .systemBlue)
    chat.members = [
      "user-1": WorkspaceMember(id: "user-1", name: "Leon", image: avatarURL.absoluteString),
    ]

    // Build a realistic 60-turn conversation (120 entries -> ~240+ rows, well above the 24-view sizing pool)
    // with headings, prose, file paths, links, inline code, fenced Swift code blocks, and Markdown tables.
    var entriesPayload: [[String: Any]] = []
    let baseTime = 1_700_000_000_000.0
    for turn in 0..<60 {
      let userId = "turn-\(turn)-u"
      let assistantId = "turn-\(turn)-a"
      let userText = turn % 3 == 0
        ? "请帮我分析 `packages/LodyKit/Sources/LodyKit/Chat/LodyChatView.swift` 在长对话滚动时为什么掉帧和发热？这是第 \(turn) 轮追问，包含多行描述以便测试折叠测量与布局缓存。\n第二行上下文说明。\n第三行细节。"
        : "Check scroll performance in ChatListView and LodyChatView for turn \(turn) with https://github.com/lodyai/lody-ios/pull/\(100 + turn)"
      entriesPayload.append([
        "id": userId,
        "role": "user",
        "status": "handled",
        "finished": true,
        "userId": "user-1",
        "startedAt": baseTime + Double(turn * 20_000),
        "items": [
          ["itemId": "\(userId)-t", "type": "text", "text": userText],
        ],
      ])

      var assistantItems: [[String: Any]] = [
        [
          "itemId": "\(assistantId)-tool-1",
          "type": "tool_call",
          "name": "read_file",
          "status": "completed",
          "title": "Read LodyChatView.swift",
        ],
      ]
      let markdownBody: String
      switch turn % 4 {
      case 0:
        markdownBody = """
        ### Root Cause #\(turn)

        Scrolling triggers **redundant layout passes** in `packages/LodyKit/Sources/LodyKit/Chat/LodyChatView.swift` and `packages/LodyKit/Sources/LodyKit/Sessions/ChatListView.swift`.

        ```swift
        func updateViewport(offset: CGFloat, index: Int) -> CGRect {
          let rect = CGRect(x: 0, y: offset, width: 393, height: 852)
          return rect.integral
        }
        ```

        - Eliminate $O(N)$ `dataSource.snapshot().itemIdentifiers` lookups on every dequeue.
        - Avoid recursive subview walks with `NSStringFromClass` during every scroll frame.
        - Cache rendered markdown blocks and pre-sized views across scroll sweeps.
        """
      case 1:
        markdownBody = """
        Here is the measured breakdown for turn **\(turn)**:

        | Stage | Before (ms) | Target (ms) | Notes |
        | --- | --- | --- | --- |
        | Cell dequeue | 14.2 | 0.2 | Eliminate synchronous rebuild |
        | Layout pass | 6.8 | 0.1 | Skip per-frame tree walk |
        | GPU composite | 4.5 | 0.3 | Replace `CALayer.mask` |

        See [PR #\(200 + turn)](https://github.com/lodyai/lody-ios/pull/\(200 + turn)) and `packages/LodyKit/Sources/LodyKit/Chrome/LodyEdgeFade.swift`.
        """
      case 2:
        markdownBody = """
        第 \(turn) 轮排查结果：在 `ChatMarkdownCell.swift` 中，每次 `layoutSubviews` 都会触发 `ChatTableViewport.apply`，同时 `ChatCollectionView.layoutSubviews` 在每一帧滚动时都会调用 `refreshMarkdownSelections()`，导致主线程和 GPU 持续高负载。

        建议把静态表格与代码块引用缓存到 `FileMarkdownView`，只在可见单元格集合发生变化时更新选择组，并消除无意义的 `CATransaction` 写入。
        """
      default:
        markdownBody = """
        Verified fix candidate \(turn) across `packages/LodyKit/Sources/LodyKit/Chat/ChatCell.swift` and `packages/LodyKit/Sources/LodyKit/List/LodyListPhoto.swift`.

        1. Lazy-initialize `ChatNumericTextHost` so user bubbles never mount `UIHostingController`.
        2. Cache monogram bitmaps and button template icons statically.
        3. Defer `ChatMessageShare.content` until the user taps Copy.
        """
      }
      assistantItems.append([
        "itemId": "\(assistantId)-text",
        "type": "text",
        "text": markdownBody,
      ])
      entriesPayload.append([
        "id": assistantId,
        "role": "assistant",
        "status": "completed",
        "finished": true,
        "userTurnId": userId,
        "startedAt": baseTime + Double(turn * 20_000 + 1_000),
        "completedAt": baseTime + Double(turn * 20_000 + 12_000),
        "items": assistantItems,
      ])
    }

    let data = try JSONSerialization.data(withJSONObject: entriesPayload)
    let json = String(decoding: data, as: UTF8.self)
    chat.transcript.entries = try PreparedChatEntries.decode(json)
    // Load all entries into the active transcript window so scrolling crosses > 24 markdown cells.
    chat.historyStartID = "turn-0-u"
    chat.applyRows()
    await waitForApplyToSettle(chat)
    chat.layoutIfNeeded()
    chat.collection.layoutIfNeeded()
    try await Task.sleep(for: .milliseconds(50))

    let collection = chat.collection
    XCTAssertGreaterThanOrEqual(chat.rows.count, 180, "Expected long conversation with >= 180 rows")

    let minY = -collection.adjustedContentInset.top
    let maxY = max(minY + 1000, collection.contentSize.height - collection.bounds.height + collection.adjustedContentInset.bottom)
    chat.pauseTracking()

    // 1. Full sweep scroll (bottom -> top -> bottom) — forces > 24 markdown cell evictions & re-dequeues!
    let sweep = Self.measureSteps(label: "Chat.fullSweep", steps: 240) { step in
      let progress = step < 120 ? CGFloat(119 - step) / 119.0 : CGFloat(step - 120) / 119.0
      let y = minY + (maxY - minY) * progress
      collection.contentOffset = CGPoint(x: 0, y: y)
      chat.scrollViewDidScroll(collection)
      collection.setNeedsLayout()
      collection.layoutIfNeeded()
    }

    // 2. Micro-scroll (8pt per frame) — isolates per-frame refreshMarkdownSelections / scrollViewDidScroll overhead.
    let midY = minY + (maxY - minY) * 0.5
    collection.contentOffset = CGPoint(x: 0, y: midY)
    collection.layoutIfNeeded()
    let micro = Self.measureSteps(label: "Chat.microScroll", steps: 120) { step in
      let y = midY + CGFloat(step % 30) * 8.0
      collection.contentOffset = CGPoint(x: 0, y: y)
      chat.scrollViewDidScroll(collection)
      collection.setNeedsLayout()
      collection.layoutIfNeeded()
    }

    // 3. Layout invalidation pass (measures sizeForItemAt across all rows — exposes O(N^2) kind(before:)).
    let layoutPass = Self.measureSteps(label: "Chat.layoutInvalidation", steps: 10) { _ in
      collection.collectionViewLayout.invalidateLayout()
      collection.layoutIfNeeded()
    }

    XCTAssertGreaterThan(sweep.steps, 0)
    XCTAssertGreaterThan(micro.steps, 0)
    XCTAssertGreaterThan(layoutPass.steps, 0)
#if DEBUG
    XCTAssertEqual(sweep.hitches60Hz, 0, "Conversation fullSweep must stay within 60Hz even in Debug (-Onone)")
    XCTAssertLessThan(sweep.p95Ms, 8.333, "Conversation fullSweep p95 must meet 120Hz frame budget (<=8.33ms)")
#else
    XCTAssertEqual(sweep.hitches120Hz, 0, "Conversation fullSweep must meet 120Hz frame budget (<=8.33ms)")
#endif
    XCTAssertEqual(micro.hitches120Hz, 0, "Conversation microScroll must meet 120Hz frame budget (<=8.33ms)")
    XCTAssertEqual(layoutPass.hitches120Hz, 0, "Conversation layoutInvalidation must meet 120Hz frame budget (<=8.33ms)")
    XCTAssertLessThan(micro.avgMs, 1.0, "Conversation microScroll per-frame CPU should stay well under 1ms")
    XCTAssertLessThan(layoutPass.avgMs, 5.0, "Conversation layoutInvalidation should stay well under 5ms")

    // 4. Composer typing benchmark (120 keystrokes with active options, usage ring, action bar & cardStyle).
    chat.composer.cardStyle = true
    chat.composer.restsCollapsed = true
    let optionsJSON = """
    {"modelId":"claude-sonnet-4","effort":"high","agentAsset":"agent-claude","agentName":"Claude","fast":true,
     "models":[{"id":"claude-sonnet-4","title":"Claude Sonnet 4"}],
     "efforts":[{"id":"high","title":"High"}],
     "permissionId":"agent","permissions":[{"id":"agent","title":"Agent"}]}
    """
    chat.setComposerOptions(optionsJSON)
    let composerStateJSON = """
    {"editable":true,"canSend":true,"running":false,
     "usage":{"contextPercent":42,"contextUsedTokens":84000,"contextWindowTokens":200000,"visible":true},
     "actionBar":{"context":{"label":"#214","diff":{"add":48,"del":12}},"actions":[{"id":"merge","title":"Merge"}]}}
    """
    chat.setComposerState(composerStateJSON)
    // 4a. Composer cold expand (collapsed 1-line pill -> expanded card).
    chat.layoutIfNeeded()
    let expandStart = Self.threadCpuTimeSeconds()
    chat.composer.input.text = "a"
    let expandDidChangeStart = Self.threadCpuTimeSeconds()
    chat.composer.textViewDidChange(chat.composer.input)
    chat.layoutIfNeeded()
    let expandDidChangeMs = (Self.threadCpuTimeSeconds() - expandDidChangeStart) * 1000.0
    let expandTotalMs = (Self.threadCpuTimeSeconds() - expandStart) * 1000.0
    print(String(format: "[PERF] Chat.composerExpand | didChange=%.3fms total=%.3fms", expandDidChangeMs, expandTotalMs))
#if DEBUG
    XCTAssertLessThan(expandDidChangeMs, 16.667, "Chat composerExpand didChange must stay under 16.67ms in Debug")
#else
    XCTAssertLessThan(expandDidChangeMs, 10.0, "Chat composerExpand didChange should stay near 120Hz frame budget")
#endif

    // 4b. Composer steady typing benchmark (120 keystrokes with active options, usage ring, action bar & cardStyle).
    let typing = Self.measureSteps(label: "Chat.composerTyping", steps: 120) { step in
      chat.composer.input.text = String(repeating: "a", count: (step % 40) + 2)
      chat.composer.textViewDidChange(chat.composer.input)
      chat.layoutIfNeeded()
    }
    XCTAssertEqual(typing.hitches120Hz, 0, "Chat composerTyping must meet 120Hz frame budget (<=8.33ms)")

    // 5. Live streaming token commit benchmark (30 streaming chunks updating the tail assistant message).
    collection.contentOffset = CGPoint(x: 0, y: maxY)
    chat.followsBottom = true
    collection.layoutIfNeeded()
    var streamingEntries = chat.transcript.entries
    let liveId = "turn-live-a"
    let liveEntryJSON = """
    {"id":"\(liveId)","role":"assistant","status":"running","finished":false,"userTurnId":"turn-59-u",
     "startedAt":\(baseTime + 1_300_000),"items":[{"itemId":"\(liveId)-text","type":"text","text":"Starting stream..."}]}
    """
    let liveEntry = try PreparedChatEntries.decode("[\(liveEntryJSON)]")[0]
    streamingEntries.append(liveEntry)
    chat.transcript.entries = streamingEntries
    chat.applyRows()
    await waitForApplyToSettle(chat)
    collection.layoutIfNeeded()

    var accumulated = "Starting stream..."
    var streamSamples: [Double] = []
    streamSamples.reserveCapacity(30)
    var streamWallMs = 0.0
    for step in 0..<30 {
      accumulated += " token_\(step) **bold** `code_\(step)`"
      if step % 6 == 5 { accumulated += "\n\n- Bullet item \(step) with `LodyChatView.swift`" }
      // Mirror production `renderFrame()` which parses the tail on the preparation queue before `applyRows()`.
      _ = chat.store.parser.parse(accumulated, streaming: true)
      chat.transcript.entries[chat.transcript.entries.count - 1].items[0].text = accumulated
      let w0 = CACurrentMediaTime()
      let c0 = Self.threadCpuTimeSeconds()
      chat.applyRows()
      collection.layoutIfNeeded()
      streamSamples.append((Self.threadCpuTimeSeconds() - c0) * 1000.0)
      streamWallMs += (CACurrentMediaTime() - w0) * 1000.0
      await waitForApplyToSettle(chat)
    }
    let streamCpuMs = streamSamples.reduce(0, +)
    let streamSorted = streamSamples.sorted()
    let streamAvg = streamCpuMs / Double(streamSamples.count)
    let streamP50 = streamSorted[streamSorted.count / 2]
    let streamP95 = streamSorted[min(streamSorted.count - 1, Int(Double(streamSorted.count) * 0.95))]
    let streamMax = streamSorted.last ?? 0
    let streamH120 = streamSamples.filter { $0 > 8.333 }.count
    let streamH60 = streamSamples.filter { $0 > 16.667 }.count
    print(String(
      format: "[PERF] Chat.liveStreaming | steps=%d totalWall=%.2fms totalCPU=%.2fms avg=%.3fms p50=%.3fms p95=%.3fms max=%.3fms hitch120(>8.33ms)=%d hitch60(>16.67ms)=%d",
      streamSamples.count, streamWallMs, streamCpuMs, streamAvg, streamP50, streamP95, streamMax, streamH120, streamH60
    ))
#if DEBUG
    XCTAssertEqual(streamH60, 0, "Chat liveStreaming commits must stay within 60Hz even in Debug (-Onone)")
#else
    XCTAssertEqual(streamH120, 0, "Chat liveStreaming commits must meet 120Hz frame budget (<=8.33ms)")
#endif

    // 6. ProMotion 120Hz DisplayLink & GPU zero-mask invariants.
    chat.startMotion()
    if let link = chat.motionLink {
      XCTAssertEqual(link.preferredFrameRateRange.preferred, 120, "LodyChatView motionLink must target 120Hz")
      XCTAssertGreaterThanOrEqual(link.preferredFrameRateRange.maximum, 120)
    }
    chat.motionLink?.invalidate()
    chat.motionLink = nil

    let headerTint = SessionHeaderTint(frame: CGRect(x: 0, y: 0, width: 393, height: 100))
    headerTint.layoutSubviews()
    XCTAssertNil(headerTint.layer.mask, "SessionHeaderTint must use CAGradientLayer, not CALayer.mask")

    let planCell = ChatPlanCell(frame: CGRect(x: 0, y: 0, width: 360, height: 320))
    let planRow = ChatRow(id: "plan-1", entryID: "e-plan", kind: "proposed_plan", text: String(repeating: "Step detail line.\n\n", count: 20))
    let planMarkdown = chat.store.view(id: planRow.id, text: planRow.text, secondary: false, streaming: false, width: 328)
    planCell.configure(planRow, markdown: planMarkdown, expanded: false)
    planCell.layoutSubviews()
    XCTAssertTrue(
      planCell.contentView.subviews.allSatisfy { card in
        card.layer.mask == nil && card.subviews.allSatisfy { $0.layer.mask == nil }
      },
      "ChatPlanCell must use a CAGradientLayer overlay, not CALayer.mask"
    )

    // Structural thermal & GPU invariants: LodyEdgeFade uses no CALayer.mask, and user/duration ChatCells
    // keep ChatNumericTextHost lazily unloaded so no UIHostingController is allocated during scroll.
    XCTAssertNil(chat.edgeFade.layer.mask, "LodyChatView edgeFade must use CAGradientLayer, not CALayer.mask")
    XCTAssertTrue(chat.edgeFade.subviews.allSatisfy { $0.layer.mask == nil })
    let visibleUserOrDurationCells = collection.visibleCells
      .compactMap { $0 as? ChatCell }
      .filter { $0.row?.kind == "user" || $0.row?.kind == "duration" }
    for cell in visibleUserOrDurationCells {
      XCTAssertNil(cell.messageContent.numericTextIfLoaded, "Non-summary ChatCell must not instantiate ChatNumericTextHost")
    }
  }

  private func waitForApplyToSettle(_ view: LodyChatView) async {
    let deadline = Date().addingTimeInterval(10)
    while (view.applying || view.needsApply) && Date() < deadline {
      await Task.yield()
    }
  }
}
