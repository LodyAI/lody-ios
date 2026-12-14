import UIKit
import XCTest
@testable import LodyKit

@MainActor
final class MentionMatchingTests: XCTestCase {
  private var window: UIWindow!

  override func tearDown() async throws {
    window?.isHidden = true
    window = nil
  }

  private func makePanel() -> (UITextView, ChatMentionPanel) {
    window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    let input = UITextView(frame: CGRect(x: 0, y: 400, width: 390, height: 60))
    let panel = ChatMentionPanel(frame: CGRect(x: 0, y: 120, width: 390, height: 280))
    window.addSubview(input)
    window.addSubview(panel)
    window.makeKeyAndVisible()
    XCTAssertTrue(input.becomeFirstResponder())
    return (input, panel)
  }

  private func update(_ text: String, input: UITextView, panel: ChatMentionPanel, items: [ChatMentionItem]) {
    input.text = text
    input.selectedRange = NSRange(location: (text as NSString).length, length: 0)
    panel.update(input: input, items: items)
  }

  // MARK: - ChatMentionItem.matches & acronym matching

  func testAcronymAndWordPrefixMatching() {
    let neonHigh = ChatMentionItem(path: "role-nh", name: "neon high", kind: "role", subtitle: "High reasoning model", insertText: "@role:role-nh")
    let camelFile = ChatMentionItem(path: "src/Chat/ChatMentionPanel.swift", name: "ChatMentionPanel.swift", kind: "file", subtitle: "src/Chat")
    let kebabSkill = ChatMentionItem(path: "/skills/lody-dev-loop/SKILL.md", name: "lody-dev-loop", kind: "skill", subtitle: "Dev loop", insertText: "$lody-dev-loop")
    let urlFile = ChatMentionItem(path: "src/URLSessionClient.swift", name: "URLSessionClient.swift", kind: "file", subtitle: "src")

    XCTAssertTrue(neonHigh.matches("NH"))
    XCTAssertTrue(neonHigh.matches("nh"))
    XCTAssertTrue(neonHigh.matches("nehi"))
    XCTAssertTrue(neonHigh.matches("nhigh"))
    XCTAssertTrue(neonHigh.matches("neonhigh"))
    XCTAssertTrue(neonHigh.matches(""))

    XCTAssertTrue(camelFile.matches("CMP"))
    XCTAssertTrue(camelFile.matches("cmp"))
    XCTAssertTrue(camelFile.matches("chatmp"))
    XCTAssertTrue(camelFile.matches("src/CMP"))
    XCTAssertTrue(camelFile.matches("src/Chat/ChatMentionPanel.swift"))

    XCTAssertTrue(kebabSkill.matches("ldl"))
    XCTAssertTrue(kebabSkill.matches("ldev"))
    XCTAssertTrue(kebabSkill.matches("lodyloop"))

    XCTAssertTrue(urlFile.matches("USC"))
    XCTAssertTrue(urlFile.matches("us"))
  }

  func testAcronymDoesNotFalseMatchNonBoundaryNoiseOrDescriptions() {
    let investigate = ChatMentionItem(path: "s1", name: "Investigate crash", kind: "session", subtitle: "Lody iOS")
    let loginHeader = ChatMentionItem(path: "s2", name: "Update login header", kind: "session", subtitle: "Lody iOS")
    let anotherTool = ChatMentionItem(path: "s3", name: "another-tool", kind: "skill", subtitle: "Utility", insertText: "$another-tool")
    let descOnlyRole = ChatMentionItem(path: "r1", name: "Reviewer", kind: "role", subtitle: "Normal helper for PRs", insertText: "@role:r1")
    let uuidSession = ChatMentionItem(path: "nh12-abcd-ef90", name: "Daily planning", kind: "session", subtitle: "Ops")

    XCTAssertFalse(investigate.matches("NH"))
    XCTAssertFalse(loginHeader.matches("NH"))
    XCTAssertFalse(anotherTool.matches("NH"))
    XCTAssertFalse(descOnlyRole.matches("NH"))
    XCTAssertFalse(uuidSession.matches("af"))
  }

  func testUnicodeDiacriticAndCJKMatching() {
    let cafe = ChatMentionItem(path: "s-cafe", name: "Café menu", kind: "session", subtitle: "Notes")
    let cjk = ChatMentionItem(path: "r-cjk", name: "审核员&画家", kind: "role", subtitle: "代码评审", insertText: "@role:r-cjk")
    let emojiRole = ChatMentionItem(path: "r-emoji", name: "🪼 neon high", kind: "role", subtitle: "High", insertText: "@role:r-emoji")

    XCTAssertTrue(cafe.matches("cafe"))
    XCTAssertTrue(cafe.matches("CM"))
    XCTAssertTrue(cjk.matches("审核"))
    XCTAssertTrue(cjk.matches("画家"))
    XCTAssertTrue(cjk.matches("审画"))
    XCTAssertTrue(emojiRole.matches("NH"))
  }

  // MARK: - Relevance ranking hierarchy

  func testSkillRankingPrioritizesNameOverDescriptionAndPath() {
    let catalog = [
      ChatMentionItem(path: "/Users/test/.lody/skills/random-skill/SKILL.md", name: "random-skill", kind: "skill", subtitle: "Unrelated helper", insertText: "$random-skill"),
      ChatMentionItem(path: "/Users/test/.lody/skills/artideck-live-studio/SKILL.md", name: "artideck-live-studio", kind: "skill", subtitle: "Live studio integration with Lody", insertText: "$artideck-live-studio"),
      ChatMentionItem(path: "/Users/test/skills/melody/SKILL.md", name: "melody", kind: "skill", subtitle: "Music helper", insertText: "$melody"),
      ChatMentionItem(path: "/Users/test/skills/local-ops-data-yaml/SKILL.md", name: "local-ops-data-yaml", kind: "skill", subtitle: "YAML tool", insertText: "$local-ops-data-yaml"),
      ChatMentionItem(path: "/Users/test/skills/my-lody-helper/SKILL.md", name: "my-lody-helper", kind: "skill", subtitle: "Helper", insertText: "$my-lody-helper"),
      ChatMentionItem(path: "/Users/test/skills/lody-dev-loop/SKILL.md", name: "lody-dev-loop", kind: "skill", subtitle: "Run the dev loop", insertText: "$lody-dev-loop"),
      ChatMentionItem(path: "/Users/test/skills/lody/SKILL.md", name: "lody", kind: "skill", subtitle: "Core skill", insertText: "$lody"),
    ]

    let ranked = ChatMentionItem.ranked(catalog, query: "lody")
    XCTAssertEqual(ranked.map(\.name), [
      "lody",
      "lody-dev-loop",
      "my-lody-helper",
      "local-ops-data-yaml",
      "melody",
      "artideck-live-studio",
      "random-skill",
    ])
  }

  func testAcronymTightnessAndStableTieBreaking() {
    let items = [
      ChatMentionItem(path: "r-skip", name: "neon-alpha-high", kind: "role", subtitle: ""),
      ChatMentionItem(path: "r-late", name: "my neon high", kind: "role", subtitle: ""),
      ChatMentionItem(path: "r-first", name: "neon high", kind: "role", subtitle: ""),
      ChatMentionItem(path: "f-second", name: "NetHost.swift", kind: "file", subtitle: "src"),
      ChatMentionItem(path: "s-sub", name: "pinhole", kind: "skill", subtitle: ""),
    ]

    let ranked = ChatMentionItem.ranked(items, query: "NH")
    XCTAssertEqual(ranked.map(\.path), [
      "r-first",
      "f-second",
      "r-late",
      "r-skip",
      "s-sub",
    ])
  }

  func testStableOrderPreservedOnEmptyQueryAndEqualRankTies() {
    let items = [
      ChatMentionItem(path: "role-1", name: "lody reviewer", kind: "role", subtitle: ""),
      ChatMentionItem(path: "file-1", name: "lody.swift", kind: "file", subtitle: "src"),
      ChatMentionItem(path: "skill-1", name: "lody-dev-loop", kind: "skill", subtitle: ""),
      ChatMentionItem(path: "session-new", name: "lody ios release", kind: "session", subtitle: "Lody"),
      ChatMentionItem(path: "session-old", name: "lody bug", kind: "session", subtitle: "Lody"),
    ]

    XCTAssertEqual(ChatMentionItem.ranked(items, query: "").map(\.path), items.map(\.path))
    XCTAssertEqual(ChatMentionItem.ranked(items, query: "   ").map(\.path), items.map(\.path))
    // Every item is a primary prefix match for "lody", so original catalog order must be preserved.
    XCTAssertEqual(ChatMentionItem.ranked(items, query: "lody").map(\.path), items.map(\.path))
  }

  // MARK: - ChatMentionPanel.rows across triggers & levels

  func testPanelAtTriggerMatchesAcronymAndPreservesRootCategoriesOnEmptyQuery() {
    let (input, panel) = makePanel()
    let catalog = [
      ChatMentionItem(path: "role-reviewer", name: "Reviewer", kind: "role", subtitle: "Normal helper", insertText: "@role:role-reviewer"),
      ChatMentionItem(path: "role-nh", name: "neon high", kind: "role", subtitle: "High reasoning", insertText: "@role:role-nh"),
      ChatMentionItem(path: "s-unrelated", name: "Investigate crash", kind: "session", subtitle: "Lody iOS"),
      ChatMentionItem(path: "src/NotificationHandler.swift", name: "NotificationHandler.swift", kind: "file", subtitle: "src"),
    ]

    update("@", input: input, panel: panel, items: catalog)
    let rootCategories = panel.rows(for: .root)
    XCTAssertEqual(rootCategories.map(\.kind), Array(repeating: "category", count: rootCategories.count))
    XCTAssertEqual(rootCategories.first?.path, "role")

    update("@NH", input: input, panel: panel, items: catalog)
    XCTAssertEqual(panel.rows(for: .root).map(\.path), ["role-nh", "src/NotificationHandler.swift"])

    update("@role:nh", input: input, panel: panel, items: catalog)
    XCTAssertEqual(panel.rows(for: .root).map(\.path), ["role-nh"])

    update("@role:", input: input, panel: panel, items: catalog)
    XCTAssertEqual(panel.rows(for: .root).map(\.path), ["role-reviewer", "role-nh"])
  }

  func testPanelSkillTriggersRankLodyDevLoopAheadOfDescriptionMatches() {
    let (input, panel) = makePanel()
    let catalog = [
      ChatMentionItem(path: "role-lody", name: "lody", kind: "role", subtitle: "Role", insertText: "@role:role-lody"),
      ChatMentionItem(path: "/Users/test/.lody/skills/artideck-live-studio/SKILL.md", name: "artideck-live-studio", kind: "skill", subtitle: "Build live studio demos in Lody", insertText: "$artideck-live-studio"),
      ChatMentionItem(path: "/Users/test/.lody/skills/another-tool/SKILL.md", name: "another-tool", kind: "skill", subtitle: "Lody workflow notes", insertText: "$another-tool"),
      ChatMentionItem(path: "/Users/test/.lody/skills/lody-dev-loop/SKILL.md", name: "lody-dev-loop", kind: "skill", subtitle: "Run the dev loop", insertText: "$lody-dev-loop"),
    ]

    // Empty `$` keeps catalog order of skills only.
    update("$", input: input, panel: panel, items: catalog)
    XCTAssertEqual(panel.rows(for: .root).map(\.name), [
      "artideck-live-studio",
      "another-tool",
      "lody-dev-loop",
    ])

    for trigger in ["$", "￥", "¥"] {
      update("\(trigger)lody", input: input, panel: panel, items: catalog)
      let rows = panel.rows(for: .root)
      XCTAssertEqual(rows.first?.name, "lody-dev-loop", "Trigger \(trigger) must rank lody-dev-loop first")
      XCTAssertEqual(rows.map(\.name), ["lody-dev-loop", "another-tool", "artideck-live-studio"])
    }
  }

  func testPanelSlashTriggerKeepsShortcutsAheadOfCommandsAndRanksWithinEachGroup() {
    let (input, panel) = makePanel()
    let catalog = [
      ChatMentionItem(path: "review-cmd", name: "review", kind: "cmd", subtitle: "Agent review command", insertText: "/review"),
      ChatMentionItem(path: "compact-cmd", name: "compact", kind: "cmd", subtitle: "Review and compact history", insertText: "/compact"),
      ChatMentionItem(path: "sc-notes", name: "/shortcut:notes", kind: "cmd", subtitle: "Review notes", insertText: "/shortcut:notes"),
      ChatMentionItem(path: "sc-review", name: "/shortcut:review", kind: "cmd", subtitle: "Review", insertText: "/shortcut:review"),
      ChatMentionItem(path: "sc-standup", name: "/shortcut:standup", kind: "cmd", subtitle: "Daily Standup", insertText: "/shortcut:standup"),
    ]

    // Empty `/` lists shortcuts first in catalog order, then commands in catalog order.
    update("/", input: input, panel: panel, items: catalog)
    XCTAssertEqual(panel.rows(for: .root).map(\.path), [
      "sc-notes", "sc-review", "sc-standup",
      "review-cmd", "compact-cmd",
    ])

    // `/rev` keeps matching shortcuts ahead of matching commands, ranking slug prefix ahead of subtitle match.
    update("/rev", input: input, panel: panel, items: catalog)
    XCTAssertEqual(panel.rows(for: .root).map(\.path), [
      "sc-review", "sc-notes",
      "review-cmd", "compact-cmd",
    ])

    // `/ds` matches shortcut display title "Daily Standup" via acronym.
    update("/ds", input: input, panel: panel, items: catalog)
    XCTAssertEqual(panel.rows(for: .root).map(\.path), ["sc-standup"])
  }

  func testPanelCategoryAndDirectoryLevels() {
    let (input, panel) = makePanel()
    let catalog = [
      ChatMentionItem(path: "README.md", name: "README.md", kind: "file", subtitle: ""),
      ChatMentionItem(path: "src", name: "src", kind: "directory", subtitle: ""),
      ChatMentionItem(path: "src/auth", name: "auth", kind: "directory", subtitle: "src"),
      ChatMentionItem(path: "src/auth/session.ts", name: "session.ts", kind: "file", subtitle: "src/auth"),
      ChatMentionItem(path: "src/auth/auth.ts", name: "auth.ts", kind: "file", subtitle: "src/auth"),
      ChatMentionItem(path: "docs/auth-notes.md", name: "auth-notes.md", kind: "file", subtitle: "docs"),
    ]

    update("@", input: input, panel: panel, items: catalog)
    XCTAssertEqual(panel.rows(for: .category("file")).map(\.path), ["README.md", "src"])
    XCTAssertEqual(panel.rows(for: .directory("src")).map(\.path), ["src/auth"])

    update("@auth", input: input, panel: panel, items: catalog)
    // Exact leaf name "auth" first, then leaf prefixes ("auth.ts", "auth-notes.md"), then path match ("session.ts").
    XCTAssertEqual(panel.rows(for: .category("file")).map(\.path), [
      "src/auth",
      "src/auth/auth.ts",
      "docs/auth-notes.md",
      "src/auth/session.ts",
    ])
    // Directory level restricts to `src/` subtree while still ranking exact/prefix ahead of parent-path match.
    XCTAssertEqual(panel.rows(for: .directory("src")).map(\.path), [
      "src/auth",
      "src/auth/auth.ts",
      "src/auth/session.ts",
    ])
  }

  // MARK: - Shared pickers

  func testMentionPickerViewFilteringAndRanking() {
    let skills = [
      ChatMentionItem(path: "/skills/artideck/SKILL.md", name: "artideck-live-studio", kind: "skill", subtitle: "Uses Lody", insertText: "$artideck-live-studio"),
      ChatMentionItem(path: "/skills/lody-dev-loop/SKILL.md", name: "lody-dev-loop", kind: "skill", subtitle: "Loop", insertText: "$lody-dev-loop"),
    ]
    XCTAssertEqual(
      MentionPickerView.filteredRows(category: "skill", items: skills, path: "", query: "lody").map(\.name),
      ["lody-dev-loop", "artideck-live-studio"]
    )
    XCTAssertEqual(
      MentionPickerView.filteredRows(category: "skill", items: skills, path: "", query: "lody loop").map(\.name),
      ["lody-dev-loop"]
    )

    let roles = [
      ChatMentionItem(path: "r1", name: "Reviewer", kind: "role", subtitle: "Normal helper"),
      ChatMentionItem(path: "r2", name: "neon high", kind: "role", subtitle: "High reasoning"),
    ]
    XCTAssertEqual(
      MentionPickerView.filteredRows(category: "role", items: roles, path: "", query: "NH").map(\.name),
      ["neon high"]
    )

    let files = [
      ChatMentionItem(path: "src", name: "src", kind: "directory", subtitle: ""),
      ChatMentionItem(path: "src/auth", name: "auth", kind: "directory", subtitle: "src"),
      ChatMentionItem(path: "src/auth/session.ts", name: "session.ts", kind: "file", subtitle: "src/auth"),
      ChatMentionItem(path: "src/auth/auth.ts", name: "auth.ts", kind: "file", subtitle: "src/auth"),
    ]
    XCTAssertEqual(
      MentionPickerView.filteredRows(category: "file", items: files, path: "src", query: "").map(\.path),
      ["src/auth"]
    )
    XCTAssertEqual(
      MentionPickerView.filteredRows(category: "file", items: files, path: "src", query: "auth").map(\.path),
      ["src/auth", "src/auth/auth.ts", "src/auth/session.ts"]
    )

    let picker = MentionPickerView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
    picker.configure(category: "role", items: roles, query: "NH", notice: "")
    let collection = picker.subviews.compactMap { $0 as? UICollectionView }.first!
    XCTAssertEqual(picker.collectionView(collection, numberOfItemsInSection: 0), 1)
  }

  func testOptionListSharedPickerSupportsAcronymAndRelevanceRanking() {
    let options = [
      CreateOption(id: "other", title: "artideck-app", subtitle: "Project for Lody", searchText: "/Users/test/lody/artideck"),
      CreateOption(id: "nh", title: "neon high", subtitle: "High reasoning"),
      CreateOption(id: "reviewer", title: "Reviewer", subtitle: "Normal helper"),
      CreateOption(id: "lody-ios", title: "lody-ios", subtitle: "MacBook", searchText: "/Users/test/lody-ios"),
    ]

    XCTAssertEqual(OptionList.filter(options, query: "").map(\.id), options.map(\.id))
    XCTAssertEqual(OptionList.filter(options, query: "NH").map(\.id), ["nh"])
    XCTAssertEqual(OptionList.filter(options, query: "lody").map(\.id), ["lody-ios", "other"])
  }
}
