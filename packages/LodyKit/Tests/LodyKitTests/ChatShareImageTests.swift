import CoreGraphics
import ImageIO
import LodyCore
import UIKit
import XCTest
@testable import LodyKit

@MainActor
final class ChatShareImageTests: XCTestCase {
  func testSelectionPreservesChronologicalOrderAndHandlesOlderPages() {
    let payload = RuntimeContract.ConversationShareMessagesResultReady(
      title: "Architecture review",
      createdAt: "2026-11-26T02:00:00.000Z",
      cliType: "builtin",
      agentType: "claude",
      messages: [
        .init(id: "older-u0", role: .user, text: "Earlier prompt", estimatedTokens: 25),
        .init(id: "older-a0", role: .assistant, text: "Earlier answer", estimatedTokens: 75, modelName: "Claude Haiku"),
        .init(id: "u1", role: .user, text: "First loaded prompt", estimatedTokens: 40),
        .init(id: "a1", role: .assistant, text: "First loaded reply", estimatedTokens: 120, modelName: "Claude Sonnet 4.5", userTurnId: "u1"),
        .init(id: "u2", role: .user, text: "Second loaded prompt", estimatedTokens: 30),
        .init(id: "a2", role: .assistant, text: "Second loaded reply", estimatedTokens: 200, modelName: "Claude Opus 4", userTurnId: "u2"),
      ]
    )

    var session = ChatShareSelectionSession(
      userId: "user-1",
      workspaceId: "ws-1",
      sessionId: "sess-1",
      payload: payload
    )

    var loaded: Set<String> = ["u1", "a1", "u2", "a2", "tool-only-turn"]
    XCTAssertEqual(session.selectableEntryIDs(loadedEntryIDs: loaded), ["u1", "a1", "u2", "a2"])
    XCTAssertFalse(session.toggleEntry("older-u0", loadedEntryIDs: loaded))
    XCTAssertFalse(session.toggleEntry("tool-only-turn", loadedEntryIDs: loaded))

    // Tap in reverse/non-contiguous order; ordered output stays chronological.
    XCTAssertTrue(session.toggleEntry("a2", loadedEntryIDs: loaded))
    XCTAssertTrue(session.toggleEntry("u1", loadedEntryIDs: loaded))
    XCTAssertTrue(session.toggleEntry("a1", loadedEntryIDs: loaded))
    XCTAssertEqual(session.orderedSelectedMessages(loadedEntryIDs: loaded).map(\.id), ["u1", "a1", "a2"])
    XCTAssertFalse(session.areAllLoadedSelected(loadedEntryIDs: loaded))

    // Select all selects all currently loaded selectable turns.
    session.toggleSelectAll(loadedEntryIDs: loaded)
    XCTAssertTrue(session.areAllLoadedSelected(loadedEntryIDs: loaded))
    XCTAssertEqual(session.orderedSelectedMessages(loadedEntryIDs: loaded).map(\.id), ["u1", "a1", "u2", "a2"])

    // Older history page arrives: newly loaded turns become selectable and Select all covers them.
    loaded.formUnion(["older-u0", "older-a0"])
    XCTAssertFalse(session.areAllLoadedSelected(loadedEntryIDs: loaded))
    session.toggleSelectAll(loadedEntryIDs: loaded)
    XCTAssertTrue(session.areAllLoadedSelected(loadedEntryIDs: loaded))
    XCTAssertEqual(
      session.orderedSelectedMessages(loadedEntryIDs: loaded).map(\.id),
      ["older-u0", "older-a0", "u1", "a1", "u2", "a2"]
    )

    // Clear selection clears all loaded selectable turns.
    session.toggleSelectAll(loadedEntryIDs: loaded)
    XCTAssertTrue(session.orderedSelectedMessages(loadedEntryIDs: loaded).isEmpty)
  }

  func testVerticalGapDistinguishesReplyFromExchangeAndChecksUserTurnId() {
    let messages: [RuntimeContract.ConversationShareMessage] = [
      .init(id: "u1", role: .user, text: "Question 1", estimatedTokens: 10),
      .init(id: "a1", role: .assistant, text: "Answer 1", estimatedTokens: 20, userTurnId: "u1"),
      .init(id: "u2", role: .user, text: "Question 2", estimatedTokens: 10),
      // Selected without u3, so its userTurnId ("u3") does not match previous ("u2").
      .init(id: "a3", role: .assistant, text: "Answer 3", estimatedTokens: 20, userTurnId: "u3"),
      .init(id: "u4", role: .user, text: "Question 4", estimatedTokens: 10),
      // Legacy turn without userTurnId binds to immediately preceding user prompt.
      .init(id: "a4", role: .assistant, text: "Answer 4", estimatedTokens: 20, userTurnId: nil),
      .init(id: "a5", role: .assistant, text: "Follow-up assistant", estimatedTokens: 20, userTurnId: nil),
    ]

    XCTAssertEqual(ChatShareCardFormatting.verticalGap(at: 0, in: messages, destination: .chat), 0)
    XCTAssertEqual(ChatShareCardFormatting.verticalGap(at: 1, in: messages, destination: .chat), 12)
    XCTAssertEqual(ChatShareCardFormatting.verticalGap(at: 2, in: messages, destination: .chat), 24)
    XCTAssertEqual(ChatShareCardFormatting.verticalGap(at: 3, in: messages, destination: .chat), 24)
    XCTAssertEqual(ChatShareCardFormatting.verticalGap(at: 5, in: messages, destination: .chat), 12)
    XCTAssertEqual(ChatShareCardFormatting.verticalGap(at: 6, in: messages, destination: .chat), 24)

    XCTAssertEqual(ChatShareCardFormatting.verticalGap(at: 1, in: messages, destination: .post), 14)
    XCTAssertEqual(ChatShareCardFormatting.verticalGap(at: 3, in: messages, destination: .post), 28)
  }

  func testMetadataExtractionCompactTokensDateAndSignOffPlacement() {
    XCTAssertEqual(ChatShareCardFormatting.compactTokens(420), "420")
    XCTAssertEqual(ChatShareCardFormatting.compactTokens(1_000), "1k")
    XCTAssertEqual(ChatShareCardFormatting.compactTokens(1_240), "1.2k")
    XCTAssertEqual(ChatShareCardFormatting.compactTokens(12_300), "12k")
    XCTAssertEqual(ChatShareCardFormatting.compactTokens(1_200_000), "1.2M")
    XCTAssertEqual(ChatShareCardFormatting.compactTokens(15_400_000), "15M")

    let allMessages: [RuntimeContract.ConversationShareMessage] = [
      .init(id: "u1", role: .user, text: "Prompt", estimatedTokens: 400),
      .init(id: "a1", role: .assistant, text: "Reply 1", estimatedTokens: 800, modelName: "Claude Sonnet 4.5"),
      .init(id: "a2", role: .assistant, text: "Reply 2 without model", estimatedTokens: 50, modelName: "  "),
      .init(id: "a3", role: .assistant, text: "Unselected reply", estimatedTokens: 5_000, modelName: "GPT-5"),
    ]
    let payload = RuntimeContract.ConversationShareMessagesResultReady(
      title: "Token & model check",
      createdAt: "2026-11-26T02:05:00.000Z",
      cliType: "builtin",
      agentType: "claude",
      agentName: nil,
      messages: allMessages
    )

    let selected = ChatShareCardFormatting.orderedMessages(from: allMessages, selectedIDs: ["u1", "a1", "a2"])
    let utc = TimeZone(secondsFromGMT: 0)!
    let meta = ChatShareCardFormatting.makeMeta(from: payload, selectedMessages: selected, timeZone: utc)
    XCTAssertEqual(meta.name, "Claude Code")
    XCTAssertEqual(meta.params.first, "Claude Sonnet 4.5")
    XCTAssertEqual(meta.params.count, 2)
    XCTAssertTrue(meta.params[1].contains("1.3k"))
    XCTAssertEqual(meta.date, "2026-11-26 02:05")

    var customPayload = payload
    customPayload.cliType = "custom"
    customPayload.agentName = "Internal Runner"
    let customMeta = ChatShareCardFormatting.makeMeta(from: customPayload, selectedMessages: selected, timeZone: utc)
    XCTAssertEqual(customMeta.name, "Internal Runner")

    var fallbackPayload = payload
    fallbackPayload.cliType = nil
    fallbackPayload.agentType = nil
    let fallbackMeta = ChatShareCardFormatting.makeMeta(from: fallbackPayload, selectedMessages: selected, timeZone: utc)
    XCTAssertEqual(fallbackMeta.name, "Lody")

    XCTAssertFalse(ChatShareCardFormatting.signOffOnMat(backdrop: .none, mat: 56))
    XCTAssertFalse(ChatShareCardFormatting.signOffOnMat(backdrop: .lody, mat: 8))
    XCTAssertTrue(ChatShareCardFormatting.signOffOnMat(backdrop: .lody, mat: 12))
  }

  func testScalePlanCapsAt16384AndRejectsOversizedCards() throws {
    let normal = try ChatShareRasterizer.scalePlan(outerWidth: 392, outerHeight: 1_200)
    XCTAssertEqual(normal.scale, 2.0)
    XCTAssertEqual(normal.pixelWidth, 784)
    XCTAssertEqual(normal.pixelHeight, 2_400)
    XCTAssertEqual(normal.stripCount, 2)

    let reduced = try ChatShareRasterizer.scalePlan(outerWidth: 560, outerHeight: 10_000)
    XCTAssertEqual(reduced.scale, 1.63, accuracy: 0.001)
    XCTAssertLessThanOrEqual(reduced.pixelHeight, 16_384)
    XCTAssertGreaterThanOrEqual(reduced.scale, 1.25)

    XCTAssertThrowsError(try ChatShareRasterizer.scalePlan(outerWidth: 560, outerHeight: 13_500)) { error in
      XCTAssertEqual(error as? ChatShareExportError, .tooLarge)
    }
  }

  func testOffscreenRasterizationPaletteIsolationQuotesCodeWrappingAndMultiStrip() throws {
    let sixLineQuote = (1...6).map { "Quoted line \($0) from earlier message" }.joined(separator: "\n")
    let userText = "\(sixLineQuote)\nInspect @src/very/long/path/component.tsx please."
    let quoteRange = (userText as NSString).range(of: sixLineQuote)
    let fileRange = (userText as NSString).range(of: "@src/very/long/path/component.tsx")
    let longCodeLine = "const extremelyLongIdentifierThatMustWrapCleanlyWithoutHorizontalScrolling = '" + String(repeating: "abcdef0123456789", count: 8) + "';"

    let messages: [RuntimeContract.ConversationShareMessage] = [
      .init(
        id: "u1",
        role: .user,
        text: userText,
        references: [
          .init(start: quoteRange.location, end: NSMaxRange(quoteRange), kind: "message_quote", label: "Quote", quote: sixLineQuote),
          .init(start: fileRange.location, end: NSMaxRange(fileRange), kind: "file", label: "component.tsx", target: "src/very/long/path/component.tsx"),
        ],
        estimatedTokens: 180
      ),
      .init(
        id: "a1",
        role: .assistant,
        text: "Here is the fix:\n\n```ts\n\(longCodeLine)\n```",
        estimatedTokens: 340,
        modelName: "Claude Sonnet 4.5",
        userTurnId: "u1"
      ),
    ]
    let meta = ChatShareCardMeta(name: "Claude Code", cliType: "builtin", agentType: "claude", params: ["Claude Sonnet 4.5", "~520 tokens"], date: "2026-11-26 10:00")

    // Verify full quote expansion & zero horizontal overflow inside ChatShareCardView.
    let cardView = ChatShareCardView(frame: .zero)
    let chatSize = cardView.configure(
      ChatShareConfiguration(
        messages: messages,
        title: "Palette & wrap verification",
        destination: .chat,
        mat: 0,
        theme: .light,
        backdrop: .none,
        meta: meta
      )
    )
    XCTAssertEqual(chatSize.width, 360)
    let fragments = cardView.renderedTextFragments().joined(separator: "\n")
    XCTAssertTrue(fragments.contains("Quoted line 6 from earlier message"))
    XCTAssertFalse(fragments.contains("Quoted line 3 from earlier message…"))

    // Host window forced to DARK while card is LIGHT -> exported card background must still be light (#FFFFFF).
    let darkHost = UIWindow(frame: CGRect(x: 0, y: 0, width: 420, height: 900))
    darkHost.overrideUserInterfaceStyle = .dark
    darkHost.isHidden = false
    defer { darkHost.isHidden = true }

    let lightPNG = try ChatShareRasterizer.renderPNG(
      ChatShareConfiguration(
        messages: messages,
        title: "Light card under dark host",
        destination: .chat,
        mat: 0,
        theme: .light,
        backdrop: .none,
        meta: meta
      ),
      hostView: darkHost
    )
    let lightImage = try Self.decodePNG(lightPNG)
    XCTAssertEqual(lightImage.width, 720)
    let lightBgSample = Self.sampleLuminance(in: lightImage, x: 20, y: 20)
    XCTAssertGreaterThan(lightBgSample, 0.92, "Light card must render white even when host traits are dark")

    // Host window forced to LIGHT while card is DARK -> exported card background must be soft dark (#161618, never #000000).
    let lightHost = UIWindow(frame: CGRect(x: 0, y: 0, width: 620, height: 900))
    lightHost.overrideUserInterfaceStyle = .light
    lightHost.isHidden = false
    defer { lightHost.isHidden = true }

    let darkPostPNG = try ChatShareRasterizer.renderPNG(
      ChatShareConfiguration(
        messages: messages,
        title: "Dark post card under light host",
        destination: .post,
        mat: 0,
        theme: .dark,
        backdrop: .none,
        meta: meta
      ),
      hostView: lightHost
    )
    let darkImage = try Self.decodePNG(darkPostPNG)
    XCTAssertEqual(darkImage.width, 1_120)
    let darkBgSample = Self.sampleLuminance(in: darkImage, x: 24, y: 24)
    XCTAssertGreaterThan(darkBgSample, 0.05, "Dark card must use soft dark surface, never pure black")
    XCTAssertLessThan(darkBgSample, 0.16, "Dark card must stay dark even when host traits are light")

    // Long multi-strip card (> 2500pt height -> > 5000px across >= 3 strips).
    var tallMessages: [RuntimeContract.ConversationShareMessage] = []
    for index in 0..<24 {
      tallMessages.append(.init(
        id: "u-\(index)",
        role: .user,
        text: "Prompt \(index): explain step \(index) in detail across multiple lines so the card grows past 2500 points.",
        estimatedTokens: 40
      ))
      tallMessages.append(.init(
        id: "a-\(index)",
        role: .assistant,
        text: "Answer \(index): Detailed explanation paragraph for exchange \(index) with `inlineCode` and clear vertical rhythm across stitched strips.",
        estimatedTokens: 80,
        modelName: "Claude Sonnet 4.5",
        userTurnId: "u-\(index)"
      ))
    }
    let tallConfig = ChatShareConfiguration(
      messages: tallMessages,
      title: "Multi-strip stitched export",
      destination: .chat,
      mat: 16,
      theme: .light,
      backdrop: .lody,
      meta: meta
    )
    let measuredSize = ChatShareCardView(frame: .zero).configure(tallConfig)
    XCTAssertGreaterThan(measuredSize.height, 2_500)

    let tallPNG = try ChatShareRasterizer.renderPNG(tallConfig, hostView: lightHost)
    let tallImage = try Self.decodePNG(tallPNG)
    XCTAssertEqual(tallImage.width, Int((measuredSize.width * 2).rounded()))
    XCTAssertEqual(tallImage.height, Int(floor(measuredSize.height * 2)))
    XCTAssertGreaterThan(tallImage.height, 5_000)

    // Sample center X in top strip, middle strip, and bottom strip: inside the light card surface, luminance is bright.
    let midX = tallImage.width / 2
    XCTAssertGreaterThan(Self.sampleLuminance(in: tallImage, x: midX, y: 120), 0.5)
    XCTAssertGreaterThan(Self.sampleLuminance(in: tallImage, x: midX, y: tallImage.height / 2), 0.5)
    XCTAssertGreaterThan(Self.sampleLuminance(in: tallImage, x: midX, y: tallImage.height - 160), 0.5)
  }

  func testTempStoreSanitizesTitlesStagesAndCleansUpStaleExports() throws {
    XCTAssertEqual(ChatShareTempStore.sanitizeFileName("Fix: auth/login? *draft* <v2> | test\nline"), "Fix-auth-login-draft-v2-test-line.png")
    XCTAssertEqual(ChatShareTempStore.sanitizeFileName("   ...   "), "lody-chat.png")
    let veryLong = String(repeating: "a", count: 90)
    XCTAssertEqual(ChatShareTempStore.sanitizeFileName(veryLong), String(repeating: "a", count: 60) + ".png")

    let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent("lody-chat-share-test-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: sandbox) }

    let staged = try ChatShareTempStore.stagePNG(Data([0x89, 0x50, 0x4E, 0x47]), title: "My Session", baseDirectory: sandbox)
    XCTAssertTrue(FileManager.default.fileExists(atPath: staged.fileURL.path))
    XCTAssertEqual(staged.fileURL.lastPathComponent, "My Session.png")

    let staleDir = sandbox.appendingPathComponent("stale-item", isDirectory: true)
    try FileManager.default.createDirectory(at: staleDir, withIntermediateDirectories: true)
    let oldDate = Date(timeIntervalSinceNow: -700)
    try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: staleDir.path)

    ChatShareTempStore.cleanupStale(in: sandbox, maxAge: 600, now: Date())
    XCTAssertFalse(FileManager.default.fileExists(atPath: staleDir.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: staged.fileURL.path))

    ChatShareTempStore.removeDirectory(staged.directory)
    XCTAssertFalse(FileManager.default.fileExists(atPath: staged.directory.path))
  }

  func testLodyChatViewSelectionModeTogglesMultiRowTurnsAndRestoresComposer() throws {
    let view = LodyChatView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let json = """
    [
      {"id":"u1","role":"user","status":"completed","finished":true,"items":[{"itemId":"t1","type":"text","text":"Hello"}]},
      {"id":"sys1","role":"assistant","status":"completed","finished":true,"items":[{"itemId":"n1","type":"system_notice","name":"session_fork_origin","meta":{"sourceSessionId":"s0","sourceTitle":"Origin"}}]},
      {"id":"a1","role":"assistant","status":"completed","finished":true,"endedAt":1793268064000,"items":[
        {"itemId":"p1","type":"text","text":"First part"},
        {"itemId":"tool1","type":"tool_call","kind":"execute","status":"completed","title":"ls -la"},
        {"itemId":"p2","type":"text","text":"Final answer"}
      ]}
    ]
    """
    view.transcript.entries = try JSONDecoder().decode([ChatEntry].self, from: Data(json.utf8))
    view.applyRows()
    view.layoutIfNeeded()

    let payload = RuntimeContract.ConversationShareMessagesResultReady(
      title: "Chat view test",
      messages: [
        .init(id: "u1", role: .user, text: "Hello", estimatedTokens: 10),
        .init(id: "a1", role: .assistant, text: "First part\n\nFinal answer", estimatedTokens: 30, userTurnId: "u1"),
      ]
    )
    let session = ChatShareSelectionSession(userId: "u", workspaceId: "w", sessionId: "s", payload: payload)
    XCTAssertTrue(view.beginShareSelection(session))
    XCTAssertTrue(view.composer.isHidden)
    XCTAssertFalse(view.shareSelectionToolbar.isHidden)
    XCTAssertFalse(view.shareSelectionToolbar.previewButton.isEnabled)

    // Non-prose notice row is dimmed; multi-row assistant turn highlights all rows together.
    let noticeRow = try XCTUnwrap(view.rows.values.first { $0.entryID == "sys1" })
    XCTAssertEqual(view.shareCellSelectionState(for: noticeRow), .dimmed)

    view.toggleShareEntry("a1")
    XCTAssertTrue(view.shareSelectionToolbar.previewButton.isEnabled)
    let assistantRows = view.dataSource.snapshot().itemIdentifiers.compactMap { view.rows[$0] }.filter { $0.entryID == "a1" }
    XCTAssertGreaterThanOrEqual(assistantRows.count, 2)
    for (idx, row) in assistantRows.enumerated() {
      XCTAssertEqual(
        view.shareCellSelectionState(for: row),
        .selectable(selected: true, isFirstRow: idx == 0, isLastRow: idx == assistantRows.count - 1)
      )
    }

    view.endShareSelection()
    XCTAssertFalse(view.composer.isHidden)
    XCTAssertTrue(view.shareSelectionToolbar.isHidden)
  }

  func testShareCardRendersMarkdownInsideQuoteBlocks() {
    let markdownQuote = "**Important** [guide](https://example.com)\n\n- Check `src/router.ts`"
    let userText = "\(markdownQuote)\n\nWhy does this branch skip validation?"
    let quoteRange = (userText as NSString).range(of: markdownQuote)
    let messages: [RuntimeContract.ConversationShareMessage] = [
      .init(
        id: "u-md-quote",
        role: .user,
        text: userText,
        references: [
          .init(start: quoteRange.location, end: NSMaxRange(quoteRange), kind: "message_quote", label: "[Important guide]", quote: markdownQuote),
        ],
        estimatedTokens: 64
      ),
    ]
    let cardView = ChatShareCardView(frame: .zero)
    _ = cardView.configure(
      ChatShareConfiguration(
        messages: messages,
        title: "Markdown quote",
        destination: .post,
        mat: 0,
        theme: .light,
        backdrop: .none,
        meta: ChatShareCardMeta(name: "Claude Code", cliType: "builtin", agentType: "claude", params: [], date: "2026-12-11")
      )
    )
    let fragments = cardView.renderedTextFragments().joined(separator: "\n")
    XCTAssertTrue(fragments.contains("Important"))
    XCTAssertTrue(fragments.contains("src/router.ts"))
    XCTAssertTrue(fragments.contains("Why does this branch skip validation?"))
    // Rendered Markdown must not print raw asterisks or Markdown link syntax.
    XCTAssertFalse(fragments.contains("**Important**"))
    XCTAssertFalse(fragments.contains("](https://example.com)"))

    // Older projections with raw <message-quote> wire text and quote == nil decode cleanly.
    let wireBlock = "<message-quote>\nQuoted message (context):\n> **Wire** `check`\n</message-quote>"
    let wireText = "\(wireBlock)\n\nFollow up"
    let wireRange = (wireText as NSString).range(of: wireBlock)
    let wireCard = ChatShareCardView(frame: .zero)
    _ = wireCard.configure(
      ChatShareConfiguration(
        messages: [
          .init(
            id: "u-wire-quote",
            role: .user,
            text: wireText,
            references: [
              .init(start: wireRange.location, end: NSMaxRange(wireRange), kind: "message_quote", label: "[Wire check]", quote: nil),
            ],
            estimatedTokens: 32
          ),
        ],
        title: "Wire quote",
        destination: .post,
        mat: 0,
        theme: .light,
        backdrop: .none,
        meta: ChatShareCardMeta(name: "Claude Code", cliType: "builtin", agentType: "claude", params: [], date: "2026-12-11")
      )
    )
    let wireFragments = wireCard.renderedTextFragments().joined(separator: "\n")
    XCTAssertTrue(wireFragments.contains("Wire"))
    XCTAssertTrue(wireFragments.contains("check"))
    XCTAssertTrue(wireFragments.contains("Follow up"))
    XCTAssertFalse(wireFragments.contains("<message-quote>"))
    XCTAssertFalse(wireFragments.contains("</message-quote>"))
  }

  func testQuoteJumpScrollsHighlightsExpandsAndFallsBackToViewer() throws {
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let host = UIViewController()
    host.view.backgroundColor = .systemBackground
    window.rootViewController = host
    window.makeKeyAndVisible()

    let view = LodyChatView(frame: window.bounds)
    view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    host.view.addSubview(view)

    let earlyWork = "Early **progress** note before tool calls."
    let finalAnswer = [
      "Paragraph 1: Opening overview of the iOS transcript architecture.",
      "Paragraph 2: Final visible answer with **bold emphasis**, `inlineCode`, and [a guide](https://example.com).",
    ].joined(separator: "\n\n")
    let longPlan = (1...18).map { index in
      index == 16
        ? "TARGET_COLLAPSED_PLAN_STEP: Verify collapsed plan expands on quote jump."
        : "Plan step #\(index): prepare the next migration checkpoint carefully."
    }.joined(separator: "\n\n")
    let longUser = (1...12).map { index in
      index == 11
        ? "TARGET_COLLAPSED_USER_LINE: Verify collapsed bubble expands on jump."
        : "Long user context line #\(index) describing an earlier scenario in detail."
    }.joined(separator: "\n")

    var jsonEntries: [[String: Any]] = [
      [
        "id": "a-1",
        "role": "assistant",
        "status": "completed",
        "finished": true,
        "startedAt": 1793268056000,
        "endedAt": 1793268064000,
        "items": [
          ["itemId": "t-early", "type": "text", "text": earlyWork],
          ["itemId": "tool-1", "type": "tool_call", "kind": "read", "status": "completed", "title": "Read LodyChatView.swift"],
          ["itemId": "t-final", "type": "text", "text": finalAnswer],
          ["itemId": "plan-1", "type": "proposed_plan", "status": "completed", "markdown": longPlan, "isLatest": true],
        ],
      ],
      [
        "id": "u-1",
        "role": "user",
        "status": "completed",
        "finished": true,
        "items": [["itemId": "u1-text", "type": "text", "text": longUser]],
      ],
    ]
    for index in 1...6 {
      jsonEntries.append([
        "id": "u-fill-\(index)",
        "role": "user",
        "status": "completed",
        "finished": true,
        "items": [["itemId": "uf-\(index)", "type": "text", "text": "Filler question #\(index)"]],
      ])
      jsonEntries.append([
        "id": "a-fill-\(index)",
        "role": "assistant",
        "status": "completed",
        "finished": true,
        "items": [["itemId": "af-\(index)", "type": "text", "text": "Filler assistant explanation #\(index) with enough prose to push earlier turns offscreen.\n\nSecond paragraph for filler turn #\(index)."]],
      ])
    }

    let q1 = "Final visible answer with bold emphasis, inlineCode, and a guide."
    let q2 = "Early progress note before tool calls."
    let q3 = "TARGET_COLLAPSED_USER_LINE: Verify collapsed bubble expands on jump."
    let q4 = "Missing passage outside loaded transcript window."
    let quoteUserText = "\(q1)\n\nCheck this"
    let q1Range = (quoteUserText as NSString).range(of: q1)
    jsonEntries.append([
      "id": "u-quotes",
      "role": "user",
      "status": "completed",
      "finished": true,
      "items": [[
        "itemId": "uq-text",
        "type": "text",
        "text": quoteUserText,
        "references": [[
          "start": q1Range.location,
          "end": NSMaxRange(q1Range),
          "kind": "message_quote",
          "label": "[Final visible…]",
          "quote": q1,
        ]],
      ]],
    ])

    let data = try JSONSerialization.data(withJSONObject: jsonEntries)
    view.transcript.entries = try JSONDecoder().decode([ChatEntry].self, from: data)
    view.applyRows()
    view.layoutIfNeeded()
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))

    let quoteRow = try XCTUnwrap(view.rows.values.first { $0.entryID == "u-quotes" && $0.kind == "user" })

    func quoteHighlightMatch(in root: UIView) -> (host: UIView, layer: CAShapeLayer)? {
      if let layer = root.layer.sublayers?.compactMap({ $0 as? CAShapeLayer }).first(where: { $0.name == ChatQuoteHighlight.layerName }) {
        return (root, layer)
      }
      for subview in root.subviews {
        if let found = quoteHighlightMatch(in: subview) {
          return found
        }
      }
      return nil
    }

    view.scrollToBottom()
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))

    // 1. Jump to earlier assistant prose containing bold + inlineCode + link:
    // must match exact text range (ignoring inline code attachment spacers), not whole-cell fallback.
    view.openUserMessageLink(ChatQuoteLink.prefix + q1, fromRowID: quoteRow.id, fromEntryID: quoteRow.entryID)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
    XCTAssertNil(host.presentedViewController)
    XCTAssertFalse(view.expandedWork.contains("a-1"))
    let assistantHighlight = try XCTUnwrap(quoteHighlightMatch(in: view.collection))
    let assistantCell = try XCTUnwrap(view.collection.visibleCells.first { assistantHighlight.host.isDescendant(of: $0.contentView) })
    XCTAssertTrue(
      assistantHighlight.host !== assistantCell.contentView,
      "Expected exact text highlight inside Markdown label even with inline code spacers, not whole-cell fallback"
    )
    let assistantBox = assistantHighlight.layer.path?.boundingBoxOfPath ?? .zero
    XCTAssertGreaterThan(assistantBox.height, 10)
    XCTAssertLessThan(assistantBox.height, assistantCell.contentView.bounds.height * 0.75)

    // 2. Jump to folded assistant work -> expands "Worked for …", scrolls, and highlights.
    view.openUserMessageLink(ChatQuoteLink.prefix + q2, fromRowID: quoteRow.id, fromEntryID: quoteRow.entryID)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
    XCTAssertNil(host.presentedViewController)
    XCTAssertTrue(view.expandedWork.contains("a-1"), "Folded assistant turn must expand for quote target")
    let foldedHighlight = try XCTUnwrap(quoteHighlightMatch(in: view.collection))
    let foldedCell = try XCTUnwrap(view.collection.visibleCells.first { foldedHighlight.host.isDescendant(of: $0.contentView) })
    XCTAssertTrue(foldedHighlight.host !== foldedCell.contentView, "Expected exact text highlight on revealed folded work cell")

    // 3. Jump to collapsed long user bubble -> expands bubble, syncs cell.expanded, scrolls into unobstructed viewport, and highlights.
    view.openUserMessageLink(ChatQuoteLink.prefix + q3, fromRowID: quoteRow.id, fromEntryID: quoteRow.entryID)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
    XCTAssertNil(host.presentedViewController)
    XCTAssertTrue(view.expandedMessages.contains("u-1"), "Collapsed user bubble must expand for quote target")
    let userHighlight = try XCTUnwrap(quoteHighlightMatch(in: view.collection))
    let userCell = try XCTUnwrap(view.collection.visibleCells.first { userHighlight.host.isDescendant(of: $0.contentView) } as? ChatCell)
    XCTAssertTrue(userCell.expanded, "Visible/prefetched ChatCell must sync expanded = true on quote jump")
    XCTAssertTrue(userHighlight.host !== userCell.contentView, "Expected exact text highlight on expanded user bubble")

    // 3b. Jump to collapsed proposed_plan -> expands plan card, syncs cell.expanded, keeps target clear of top/bottom insets, and highlights exact text.
    let qPlan = "TARGET_COLLAPSED_PLAN_STEP: Verify collapsed plan expands on quote jump."
    view.openUserMessageLink(ChatQuoteLink.prefix + qPlan, fromRowID: quoteRow.id, fromEntryID: quoteRow.entryID)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
    XCTAssertNil(host.presentedViewController)
    XCTAssertFalse(view.expandedPlans.isEmpty, "Collapsed proposed_plan must expand for quote target")
    let planHighlight = try XCTUnwrap(quoteHighlightMatch(in: view.collection))
    let planCell = try XCTUnwrap(view.collection.visibleCells.first { planHighlight.host.isDescendant(of: $0.contentView) } as? ChatPlanCell)
    XCTAssertTrue(planCell.expanded, "Visible/prefetched ChatPlanCell must sync expanded = true on quote jump")
    XCTAssertTrue(planHighlight.host !== planCell.contentView, "Expected exact text highlight inside expanded plan card")
    let planHighlightRect = planHighlight.host.convert(planHighlight.layer.path?.boundingBoxOfPath ?? .zero, to: view.collection)
    let visibleTop = view.collection.contentOffset.y + view.collection.adjustedContentInset.top
    let visibleBottom = view.collection.contentOffset.y + view.collection.bounds.height - (view.collection.safeAreaInsets.bottom + view.composerInset)
    XCTAssertGreaterThanOrEqual(planHighlightRect.minY, visibleTop - 1, "Highlighted plan step must not sit behind the top bar")
    XCTAssertLessThanOrEqual(planHighlightRect.maxY, visibleBottom + 1, "Highlighted plan step must not sit behind the composer")

    // Clearing highlights removes every highlight layer cleanly.
    view.clearQuoteHighlights()
    XCTAssertNil(quoteHighlightMatch(in: view.collection))

    // 4. Absent source -> falls back to ChatQuoteViewerController sheet.
    view.openUserMessageLink(ChatQuoteLink.prefix + q4, fromRowID: quoteRow.id, fromEntryID: quoteRow.entryID)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.4))
    _ = try XCTUnwrap(host.presentedViewController as? ChatQuoteViewerController, "Missing quote source must present ChatQuoteViewerController fallback")
    host.dismiss(animated: false)

    // 5. Render rich Markdown quote + mention Share Card PNGs (Light & Dark).
    let richQuote = "**Important** check [the guide](https://lody.ai) before merging:\n\n- Keep **bold**, `inlineCode`, and links\n- Scale wide tables cleanly\n\n| Platform | Status |\n| --- | --- |\n| Web | Merged |\n| iOS | Verified |"
    let shareUserText = "Please review @ChatShareCardView.swift with this excerpt:\n\n\(richQuote)\n\nLooks clean, right?"
    let mentionRange = (shareUserText as NSString).range(of: "@ChatShareCardView.swift")
    let richQuoteRange = (shareUserText as NSString).range(of: richQuote)
    let shareMessages: [RuntimeContract.ConversationShareMessage] = [
      .init(
        id: "u-share",
        role: .user,
        text: shareUserText,
        references: [
          .init(start: mentionRange.location, end: NSMaxRange(mentionRange), kind: "file", label: "ChatShareCardView.swift", target: "ChatShareCardView.swift"),
          .init(start: richQuoteRange.location, end: NSMaxRange(richQuoteRange), kind: "message_quote", label: "[Important check…]", quote: richQuote),
        ],
        estimatedTokens: 120
      ),
      .init(
        id: "a-share",
        role: .assistant,
        text: "Confirmed — both **quote blocks** and `@ChatShareCardView.swift` mentions render properly:\n\n```swift\nlet snapshot = ref.quote ?? substring\n```",
        estimatedTokens: 360,
        modelName: "Claude Opus 4.6",
        userTurnId: "u-share"
      ),
    ]
    let shareMeta = ChatShareCardMeta(
      name: "Claude Code",
      cliType: "builtin",
      agentType: "claude",
      params: ["Claude Opus 4.6", "~480 tokens"],
      date: "2026-12-12 02:35"
    )
    let lightPNG = try ChatShareRasterizer.renderPNG(
      ChatShareConfiguration(
        messages: shareMessages,
        title: "Message Quotes & Share Card",
        destination: .chat,
        mat: 16,
        theme: .light,
        backdrop: .lody,
        meta: shareMeta
      ),
      hostView: window
    )
    let darkPNG = try ChatShareRasterizer.renderPNG(
      ChatShareConfiguration(
        messages: shareMessages,
        title: "Message Quotes & Share Card",
        destination: .chat,
        mat: 16,
        theme: .dark,
        backdrop: .lody,
        meta: shareMeta
      ),
      hostView: window
    )
    XCTAssertGreaterThan(lightPNG.count, 5_000)
    XCTAssertGreaterThan(darkPNG.count, 5_000)
    view.removeFromSuperview()
    window.isHidden = true
  }

  private static func decodePNG(_ data: Data) throws -> CGImage {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
      throw ChatShareExportError.renderFailed
    }
    return image
  }

  private static func sampleLuminance(in image: CGImage, x: Int, y: Int) -> Double {
    let clampedX = max(0, min(image.width - 1, x))
    let clampedY = max(0, min(image.height - 1, y))
    var pixel: [UInt8] = [0, 0, 0, 0]
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
      data: &pixel,
      width: 1,
      height: 1,
      bitsPerComponent: 8,
      bytesPerRow: 4,
      space: colorSpace,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    ) else { return 0 }
    ctx.draw(
      image,
      in: CGRect(x: -clampedX, y: -(image.height - 1 - clampedY), width: image.width, height: image.height)
    )
    let r = Double(pixel[0]) / 255.0
    let g = Double(pixel[1]) / 255.0
    let b = Double(pixel[2]) / 255.0
    return 0.2126 * r + 0.7152 * g + 0.0722 * b
  }
}
