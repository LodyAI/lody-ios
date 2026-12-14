import Foundation
import XCTest
@testable import LodyKit

final class MentionMatchingTests: XCTestCase {
  // MARK: - Acronym, boundary, anti-noise & Unicode invariants

  func testAcronymWordPrefixAndLetterDigitBoundaryMatching() {
    let neonHigh = ChatMentionItem(path: "role-nh", name: "neon high", kind: "role", subtitle: "High reasoning model", insertText: "@role:role-nh")
    let camelFile = ChatMentionItem(path: "src/Chat/ChatMentionPanel.swift", name: "ChatMentionPanel.swift", kind: "file", subtitle: "src/Chat")
    let kebabSkill = ChatMentionItem(path: "/skills/lody-dev-loop/SKILL.md", name: "lody-dev-loop", kind: "skill", subtitle: "Dev loop", insertText: "$lody-dev-loop")
    let urlFile = ChatMentionItem(path: "src/URLSessionClient.swift", name: "URLSessionClient.swift", kind: "file", subtitle: "src")
    let modelRole = ChatMentionItem(path: "role-gpt", name: "gpt5-mini", kind: "role", subtitle: "Fast model")
    let versionFile = ChatMentionItem(path: "src/v2api.swift", name: "v2api.swift", kind: "file", subtitle: "src")

    XCTAssertTrue(neonHigh.matches("NH"))
    XCTAssertTrue(neonHigh.matches("nh"))
    XCTAssertTrue(neonHigh.matches("nehi"))
    XCTAssertTrue(neonHigh.matches("nhigh"))
    XCTAssertTrue(neonHigh.matches("neonhigh"))

    XCTAssertTrue(camelFile.matches("CMP"))
    XCTAssertTrue(camelFile.matches("chatmp"))
    XCTAssertTrue(camelFile.matches("src/CMP"))

    XCTAssertTrue(kebabSkill.matches("ldl"))
    XCTAssertTrue(kebabSkill.matches("ldev"))
    XCTAssertTrue(kebabSkill.matches("lodyloop"))

    XCTAssertTrue(urlFile.matches("USC"))
    XCTAssertTrue(modelRole.matches("g5m"))
    XCTAssertTrue(versionFile.matches("v2a"))
  }

  func testAcronymRejectsNonBoundaryNoiseDescriptionsAndOpaqueIds() {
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

  func testAcronymLengthCeilingFallsBackToContiguousMatching() {
    let longName = "neon " + String(repeating: "alpha ", count: 45) + "high"
    XCTAssertGreaterThan(longName.count, 256)
    let item = ChatMentionItem(path: "r-long", name: longName, kind: "role", subtitle: "")

    XCTAssertFalse(item.matches("NH"))
    XCTAssertTrue(item.matches("neon"))
    XCTAssertTrue(item.matches("high"))
  }

  func testUnicodeDiacriticCJKAndEmojiMatching() {
    let cafe = ChatMentionItem(path: "s-cafe", name: "Café menu", kind: "session", subtitle: "Notes")
    let cjk = ChatMentionItem(path: "r-cjk", name: "审核员&画家", kind: "role", subtitle: "代码评审", insertText: "@role:r-cjk")
    let emojiRole = ChatMentionItem(path: "r-emoji", name: "🪼 neon high", kind: "role", subtitle: "High", insertText: "@role:r-emoji")

    XCTAssertTrue(cafe.matches("cafe"))
    XCTAssertTrue(cafe.matches("CM"))
    XCTAssertTrue(cjk.matches("审核"))
    XCTAssertTrue(cjk.matches("审画"))
    XCTAssertTrue(emojiRole.matches("NH"))
  }

  // MARK: - Ranking hierarchy, multi-token & stability invariants

  func testSkillRankingPrioritizesNameTiersOverDescriptionAndFallbackPath() {
    let catalog = [
      ChatMentionItem(path: "/Users/test/.lody/skills/random-skill/SKILL.md", name: "random-skill", kind: "skill", subtitle: "Unrelated helper", insertText: "$random-skill"),
      ChatMentionItem(path: "/Users/test/.lody/skills/artideck-live-studio/SKILL.md", name: "artideck-live-studio", kind: "skill", subtitle: "Live studio integration with Lody", insertText: "$artideck-live-studio"),
      ChatMentionItem(path: "/Users/test/skills/melody/SKILL.md", name: "melody", kind: "skill", subtitle: "Music helper", insertText: "$melody"),
      ChatMentionItem(path: "/Users/test/skills/local-ops-data-yaml/SKILL.md", name: "local-ops-data-yaml", kind: "skill", subtitle: "YAML tool", insertText: "$local-ops-data-yaml"),
      ChatMentionItem(path: "/Users/test/skills/my-lody-helper/SKILL.md", name: "my-lody-helper", kind: "skill", subtitle: "Helper", insertText: "$my-lody-helper"),
      ChatMentionItem(path: "/Users/test/skills/lody-dev-loop/SKILL.md", name: "lody-dev-loop", kind: "skill", subtitle: "Run the dev loop", insertText: "$lody-dev-loop"),
      ChatMentionItem(path: "/Users/test/skills/lody/SKILL.md", name: "lody", kind: "skill", subtitle: "Core skill", insertText: "$lody"),
    ]

    XCTAssertEqual(ChatMentionItem.ranked(catalog, query: "lody").map(\.name), [
      "lody",
      "lody-dev-loop",
      "my-lody-helper",
      "local-ops-data-yaml",
      "melody",
      "artideck-live-studio",
      "random-skill",
    ])
  }

  func testIssueAndPullRequestNumberAliasOutranksSubtitleReference() {
    let catalog = [
      ChatMentionItem(path: "issue:99", name: "Follow-up task", kind: "issue", subtitle: "Blocks #11", insertText: "#99"),
      ChatMentionItem(path: "pr:110", name: "Cleanup", kind: "pr", subtitle: "LodyAI/lody-ios #110", insertText: "#110"),
      ChatMentionItem(path: "issue:11", name: "Mentions alignment", kind: "issue", subtitle: "LodyAI/lody-ios #11", insertText: "#11"),
    ]

    XCTAssertEqual(ChatMentionItem.ranked(catalog, query: "11").map(\.path), ["issue:11", "pr:110", "issue:99"])
    XCTAssertEqual(ChatMentionItem.ranked(catalog, query: "#11").map(\.path), ["issue:11", "pr:110", "issue:99"])
  }

  func testAcronymTightnessAndStableTieBreaking() {
    let items = [
      ChatMentionItem(path: "r-skip", name: "neon-alpha-high", kind: "role", subtitle: ""),
      ChatMentionItem(path: "r-late", name: "my neon high", kind: "role", subtitle: ""),
      ChatMentionItem(path: "r-first", name: "neon high", kind: "role", subtitle: ""),
      ChatMentionItem(path: "f-second", name: "NetHost.swift", kind: "file", subtitle: "src"),
      ChatMentionItem(path: "s-sub", name: "pinhole", kind: "skill", subtitle: ""),
    ]

    XCTAssertEqual(ChatMentionItem.ranked(items, query: "NH").map(\.path), [
      "r-first",
      "f-second",
      "r-late",
      "r-skip",
      "s-sub",
    ])
  }

  func testMultiTokenWhitespaceQueryScoring() {
    let catalog = [
      ChatMentionItem(path: "s-partial", name: "lody-only", kind: "skill", subtitle: "No second token"),
      ChatMentionItem(path: "s-mixed", name: "lody-helper", kind: "skill", subtitle: "Runs the loop"),
      ChatMentionItem(path: "s-split", name: "lody-dev-loop", kind: "skill", subtitle: "Dev loop"),
      ChatMentionItem(path: "s-direct", name: "lody loop", kind: "skill", subtitle: "Direct phrase"),
    ]

    // Direct match beats split primary match; split primary match beats primary+subtitle (worst token = subtitle); partial match is excluded.
    XCTAssertEqual(ChatMentionItem.ranked(catalog, query: "lody loop").map(\.path), [
      "s-direct",
      "s-split",
      "s-mixed",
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
    XCTAssertEqual(ChatMentionItem.ranked(items, query: "lody").map(\.path), items.map(\.path))
  }

  // MARK: - ChatMentionPanel.rows pure contract

  func testPanelRowsScopingShortcutPartitionAndLevels() {
    let catalog = [
      ChatMentionItem(path: "role-reviewer", name: "Reviewer", kind: "role", subtitle: "Normal helper", insertText: "@role:role-reviewer"),
      ChatMentionItem(path: "role-nh", name: "neon high", kind: "role", subtitle: "High reasoning", insertText: "@role:role-nh"),
      ChatMentionItem(path: "/Users/test/.lody/skills/artideck-live-studio/SKILL.md", name: "artideck-live-studio", kind: "skill", subtitle: "Build demos in Lody", insertText: "$artideck-live-studio"),
      ChatMentionItem(path: "/Users/test/.lody/skills/lody-dev-loop/SKILL.md", name: "lody-dev-loop", kind: "skill", subtitle: "Run dev loop", insertText: "$lody-dev-loop"),
      ChatMentionItem(path: "review-cmd", name: "review", kind: "cmd", subtitle: "Agent review command", insertText: "/review"),
      ChatMentionItem(path: "compact-cmd", name: "compact", kind: "cmd", subtitle: "Review and compact history", insertText: "/compact"),
      ChatMentionItem(path: "sc-notes", name: "/shortcut:notes", kind: "cmd", subtitle: "Review notes", insertText: "/shortcut:notes"),
      ChatMentionItem(path: "sc-review", name: "/shortcut:review", kind: "cmd", subtitle: "Review", insertText: "/shortcut:review"),
      ChatMentionItem(path: "sc-standup", name: "/shortcut:standup", kind: "cmd", subtitle: "Daily Standup", insertText: "/shortcut:standup"),
      ChatMentionItem(path: "README.md", name: "README.md", kind: "file", subtitle: ""),
      ChatMentionItem(path: "src", name: "src", kind: "directory", subtitle: ""),
      ChatMentionItem(path: "src/auth", name: "auth", kind: "directory", subtitle: "src"),
      ChatMentionItem(path: "src/auth/session.ts", name: "session.ts", kind: "file", subtitle: "src/auth"),
      ChatMentionItem(path: "src/auth/auth.ts", name: "auth.ts", kind: "file", subtitle: "src/auth"),
      ChatMentionItem(path: "docs/auth-notes.md", name: "auth-notes.md", kind: "file", subtitle: "docs"),
      ChatMentionItem(path: "src/NotificationHandler.swift", name: "NotificationHandler.swift", kind: "file", subtitle: "src"),
    ]

    // Empty unscoped `@` returns categories leading with Role.
    let categories = ChatMentionPanel.rows(for: .root, catalog: catalog, query: "", scoped: nil)
    XCTAssertEqual(categories.map(\.kind), Array(repeating: "category", count: categories.count))
    XCTAssertEqual(categories.first?.path, "role")

    // Unscoped `@NH` matches role acronym ahead of file acronym, without description noise.
    XCTAssertEqual(
      ChatMentionPanel.rows(for: .root, catalog: catalog, query: "NH", scoped: nil).map(\.path),
      ["role-nh", "src/NotificationHandler.swift"]
    )
    // Namespace `@role:nh` / `@role:` scoping.
    XCTAssertEqual(ChatMentionPanel.rows(for: .root, catalog: catalog, query: "nh", scoped: "role").map(\.path), ["role-nh"])
    XCTAssertEqual(ChatMentionPanel.rows(for: .root, catalog: catalog, query: "", scoped: "role").map(\.path), ["role-reviewer", "role-nh"])

    // `$lody` / empty `$` skill scoping.
    XCTAssertEqual(
      ChatMentionPanel.rows(for: .root, catalog: catalog, query: "", scoped: "skill").map(\.name),
      ["artideck-live-studio", "lody-dev-loop"]
    )
    XCTAssertEqual(
      ChatMentionPanel.rows(for: .root, catalog: catalog, query: "lody", scoped: "skill").map(\.name),
      ["lody-dev-loop", "artideck-live-studio"]
    )

    // `/` partitions shortcuts ahead of agent commands on both empty and non-empty queries, ranking within each partition.
    XCTAssertEqual(
      ChatMentionPanel.rows(for: .root, catalog: catalog, query: "", scoped: "cmd").map(\.path),
      ["sc-notes", "sc-review", "sc-standup", "review-cmd", "compact-cmd"]
    )
    XCTAssertEqual(
      ChatMentionPanel.rows(for: .root, catalog: catalog, query: "rev", scoped: "cmd").map(\.path),
      ["sc-review", "sc-notes", "review-cmd", "compact-cmd"]
    )
    XCTAssertEqual(
      ChatMentionPanel.rows(for: .root, catalog: catalog, query: "ds", scoped: "cmd").map(\.path),
      ["sc-standup"]
    )

    // Category & directory levels preserve folder browsing when empty and rank subtree when non-empty.
    XCTAssertEqual(ChatMentionPanel.rows(for: .category("file"), catalog: catalog, query: "", scoped: nil).map(\.path), ["README.md", "src"])
    XCTAssertEqual(
      ChatMentionPanel.rows(for: .category("file"), catalog: catalog, query: "auth", scoped: nil).map(\.path),
      ["src/auth", "src/auth/auth.ts", "docs/auth-notes.md", "src/auth/session.ts"]
    )
    XCTAssertEqual(ChatMentionPanel.rows(for: .directory("src"), catalog: catalog, query: "", scoped: nil).map(\.path), ["src/auth", "src/NotificationHandler.swift"])
    XCTAssertEqual(
      ChatMentionPanel.rows(for: .directory("src"), catalog: catalog, query: "auth", scoped: nil).map(\.path),
      ["src/auth", "src/auth/auth.ts", "src/auth/session.ts"]
    )
  }

  // MARK: - Shared picker contracts

  func testMentionPickerViewDirectoryBrowseVsFlatRankedSearch() {
    let items = [
      ChatMentionItem(path: "role-auth", name: "auth", kind: "role", subtitle: ""),
      ChatMentionItem(path: "src", name: "src", kind: "directory", subtitle: ""),
      ChatMentionItem(path: "src/auth", name: "auth", kind: "directory", subtitle: "src"),
      ChatMentionItem(path: "src/auth/session.ts", name: "session.ts", kind: "file", subtitle: "src/auth"),
      ChatMentionItem(path: "src/auth/auth.ts", name: "auth.ts", kind: "file", subtitle: "src/auth"),
      ChatMentionItem(path: "docs/auth-guide.md", name: "auth-guide.md", kind: "file", subtitle: "docs"),
    ]

    // Empty/whitespace query browses only direct children of `path` within the requested category.
    XCTAssertEqual(MentionPickerView.filteredRows(category: "file", items: items, path: "src", query: "").map(\.path), ["src/auth"])
    XCTAssertEqual(MentionPickerView.filteredRows(category: "file", items: items, path: "src", query: "  ").map(\.path), ["src/auth"])

    // Non-empty query searches flat across the category (excluding other categories) and ranks leaf matches first.
    XCTAssertEqual(
      MentionPickerView.filteredRows(category: "file", items: items, path: "src", query: "auth").map(\.path),
      ["src/auth", "src/auth/auth.ts", "docs/auth-guide.md", "src/auth/session.ts"]
    )
  }

  func testCreatePickerFilteredOptionsSwitchesBetweenRecentAndSearchOptions() {
    let recent = [
      CreateOption(id: "recent-only", title: "recent-app"),
      CreateOption(id: "more", title: "More projects…"),
    ]
    let all = [
      CreateOption(id: "other", title: "artideck-app", subtitle: "Project for Lody", searchText: "/Users/test/lody/artideck"),
      CreateOption(id: "nh", title: "neon high", subtitle: "High reasoning"),
      CreateOption(id: "reviewer", title: "Reviewer", subtitle: "Normal helper"),
      CreateOption(id: "lody-ios", title: "lody-ios", subtitle: "MacBook", searchText: "/Users/test/lody-ios"),
    ]
    let picker = CreatePicker(id: "project", glyph: .symbol("folder"), title: "Project", options: recent, searchOptions: all)

    // Empty/whitespace query keeps `options` verbatim; non-empty query searches `searchOptions` with acronym & relevance ranking.
    XCTAssertEqual(picker.filteredOptions(for: "").map(\.id), ["recent-only", "more"])
    XCTAssertEqual(picker.filteredOptions(for: "  ").map(\.id), ["recent-only", "more"])
    XCTAssertEqual(picker.filteredOptions(for: "NH").map(\.id), ["nh"])
    XCTAssertEqual(picker.filteredOptions(for: "lody").map(\.id), ["lody-ios", "other"])
  }
}
