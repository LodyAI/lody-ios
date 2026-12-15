import Foundation
import LodyCore
import XCTest
@testable import LodyKit

/// Unit tests for pure prompt-reference copy formatting, legacy span reconstruction,
/// pending quote serialization, and expanded-paste mention parsing.
final class ChatReferenceCopyTests: XCTestCase {
  func testReconstructHandlesEscapesDuplicateTitlesRolesQuotesAndCodeRanges() throws {
    let rawExpanded =
      "Check use /auth [Skill Path](/home/My Skills/auth\\)/SKILL.md) "
      + "[@Same title](lody://session/s1) "
      + "[@Same title](lody://session/s2) "
      + "[Agent Role: Reviewer (agentRoleId: role-multi, agentRoleMachineId: m2)] "
      + "@\"docs/My \\\"File\\\".md\""
    let displayed = "Check $auth @Same title @Same title 🧪 Reviewer @docs/My \"File\".md"
    let ns = displayed as NSString
    let skillRange = ns.range(of: "$auth")
    let firstSessionRange = ns.range(of: "@Same title")
    let secondSessionRange = ns.range(of: "@Same title", options: .backwards)
    let roleRange = ns.range(of: "🧪 Reviewer")
    let fileRange = ns.range(of: "@docs/My \"File\".md")
    let json = """
    [{
      "id": "u-legacy",
      "role": "user",
      "status": "completed",
      "finished": true,
      "items": [{
        "itemId": "i-old",
        "type": "text",
        "text": \(String(decoding: try JSONEncoder().encode(displayed), as: UTF8.self)),
        "references": [
          {"start": \(skillRange.location), "end": \(NSMaxRange(skillRange)), "kind": "skill", "target": "/home/My Skills/auth)/SKILL.md"},
          {"start": \(firstSessionRange.location), "end": \(NSMaxRange(firstSessionRange)), "kind": "session", "target": "s1"},
          {"start": \(secondSessionRange.location), "end": \(NSMaxRange(secondSessionRange)), "kind": "session", "target": "s2"},
          {"start": \(roleRange.location), "end": \(NSMaxRange(roleRange)), "kind": "agent_role", "target": "role-multi@m2"},
          {"start": \(fileRange.location), "end": \(NSMaxRange(fileRange)), "kind": "file", "target": "docs/My \\"File\\".md"}
        ]
      }]
    }]
    """
    let entries = try JSONDecoder().decode([ChatEntry].self, from: Data(json.utf8))
    let row = try XCTUnwrap(ChatTranscript(entries: entries).rows().first { $0.kind == "user" })
    XCTAssertEqual(row.copiedText, rawExpanded)
  }

  func testPendingSendRowsCombineCopyTextAndQuoteWireFormat() throws {
    let rawExpanded = "use /auth [Skill Path](/skills/auth/SKILL.md) [@Review](lody://session/s1)"
    let displayed = "$auth @Review"
    let json = """
    {
      "id": "p-1",
      "text": "$auth @session:s1",
      "displayText": \(String(decoding: try JSONEncoder().encode(displayed), as: UTF8.self)),
      "copyText": \(String(decoding: try JSONEncoder().encode(rawExpanded), as: UTF8.self)),
      "references": [{"start": 0, "end": 5, "kind": "skill", "target": "/skills/auth/SKILL.md"}],
      "attachments": [],
      "status": "Sending…",
      "quotes": [{"id": "q-1", "text": "Line 1\\nLine 2", "comment": "Follow up"}]
    }
    """
    let pending = try JSONDecoder().decode(ChatPendingSend.self, from: Data(json.utf8))
    let row = try XCTUnwrap(pending.rows(entries: []).first { $0.kind == "user" })
    XCTAssertTrue(row.text.hasPrefix(displayed))
    XCTAssertEqual(
      row.copiedText,
      rawExpanded + "\n\n<message-quote>\nQuoted message (context):\n> Line 1\n> Line 2\n</message-quote>\n\nFollow up"
    )
  }

  func testExpandedReferenceParserRestoresSegmentsAndKeepsCodeLiteral() {
    let text =
      "```\nuse /literal [Skill Path](/tmp/SKILL.md)\n```\n"
      + "Keep `[Agent Role: Demo (agentRoleId: r0)]` and "
      + "use /auth [Skill Path](/home/My Skills/auth\\)/SKILL.md) "
      + "[@Fix \\[auth\\]](lody://session/s1) "
      + "[Agent Role: Reviewer (agentRoleId: role-multi, agentRoleMachineId: m2)]"

    let parsed = ChatExpandedReferenceParser.parse(text) { id, machineId in
      (id == "role-multi" && machineId == "m2") ? "🧪" : nil
    }
    XCTAssertEqual(parsed, [
      .plain("```\nuse /literal [Skill Path](/tmp/SKILL.md)\n```\nKeep `[Agent Role: Demo (agentRoleId: r0)]` and "),
      .reference(
        display: "$auth",
        wire: "use /auth [Skill Path](/home/My Skills/auth\\)/SKILL.md)",
        copy: "use /auth [Skill Path](/home/My Skills/auth\\)/SKILL.md)"
      ),
      .plain(" "),
      .reference(
        display: "@Fix [auth]",
        wire: "[@Fix \\[auth\\]](lody://session/s1)",
        copy: "[@Fix \\[auth\\]](lody://session/s1)"
      ),
      .plain(" "),
      .reference(
        display: "🧪 Reviewer",
        wire: "[Agent Role: Reviewer (agentRoleId: role-multi, agentRoleMachineId: m2)]",
        copy: "[Agent Role: Reviewer (agentRoleId: role-multi, agentRoleMachineId: m2)]"
      ),
    ])

    XCTAssertNil(ChatExpandedReferenceParser.parse("`use /auth [Skill Path](/tmp/SKILL.md)` only"))
  }

  func testMentionItemAndShortcutInsertionPreserveExpandedTargets() throws {
    let role = ChatMentionItem(
      path: "role-multi@m2",
      name: "Reviewer · Mac mini",
      kind: "role",
      subtitle: "Mac mini",
      insertText: "@role:role-multi@m2",
      roleName: "Reviewer",
      emoji: ""
    )
    XCTAssertEqual(role.resolvedReference.label, "🪼 Reviewer · Mac mini")
    XCTAssertEqual(role.resolvedReference.token, "@role:role-multi@m2")
    XCTAssertEqual(
      role.resolvedReference.copyText,
      "[Agent Role: Reviewer (agentRoleId: role-multi, agentRoleMachineId: m2)]"
    )

    let prompt = "Check $auth with 🧪 Reviewer"
    let mentions = [
      RuntimeContract.PromptShortcutMention(
        start: 6,
        end: 11,
        label: "$auth",
        target: .skill(.init(source: .project, path: "/skills/auth/SKILL.md", compatibleProviders: []))
      ),
      RuntimeContract.PromptShortcutMention(
        start: 17,
        end: 28,
        label: "🧪 Reviewer",
        target: .agentRole(.init(agentRoleId: "r1"))
      ),
    ]
    let segments = ChatShortcutInsertion.segments(prompt: prompt, mentions: mentions) { id in
      id == "r1" ? ChatRoleLabel(emoji: "🧪", name: "Reviewer", roleName: "Reviewer") : nil
    }
    XCTAssertEqual(segments, [
      .plain("Check "),
      .reference(display: "$auth", wire: "$auth", copy: "use /auth [Skill Path](/skills/auth/SKILL.md)"),
      .plain(" with "),
      .reference(display: "🧪 Reviewer", wire: "@role:r1", copy: "[Agent Role: Reviewer (agentRoleId: r1)]"),
    ])
  }
}
