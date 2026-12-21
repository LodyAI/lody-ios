import XCTest
@testable import LodyKit

@MainActor
final class SubagentTaskFormattingTests: XCTestCase {
  func testParsesObservedTimingModelEffortAndUsage() {
    let raw: [String: Any] = [
      "itemId": "task-item-1",
      "type": "subagent_task",
      "status": "in_progress",
      "actor": "Explore",
      "description": "Inspect mobile subagent UI",
      "startedAtEpochSeconds": 1_700_000_000.0,
      "modelId": "claude-sonnet-4-6",
      "reasoningEffort": "high",
      "totalTokens": 4200,
      "toolCallCount": 3,
      "group": "subagents",
      "run": [
        "sessionId": "root-acp",
        "state": "running",
        "items": [
          [
            "itemId": "[\"task-item-1\",\"call-bash\"]",
            "type": "tool_call",
            "kind": "execute",
            "title": "`git status`",
            "status": "in_progress",
            "hasDetail": true,
          ],
        ],
      ],
    ]

    let parsed = SubagentTaskFormatting.parse(raw)
    XCTAssertNotNil(parsed)
    guard let task = parsed else { return }
    XCTAssertTrue(task.running)
    XCTAssertTrue(task.needsLiveTimer)
    XCTAssertEqual(task.actor, "Explore")
    XCTAssertEqual(task.modelId, "claude-sonnet-4-6")
    XCTAssertEqual(task.reasoningEffort, "high")
    XCTAssertEqual(task.latest, "git status")
    XCTAssertEqual(task.totalTokens, 4200)
    XCTAssertEqual(task.toolCallCount, 3)

    let meta = SubagentTaskFormatting.rowTrailingMeta(task: task, nowEpochSeconds: 1_700_000_075.0)
    XCTAssertNotNil(meta)
    XCTAssertEqual(meta?.danger, false)
    XCTAssertEqual(meta?.text, ChatWorkDuration.label(75_000))

    let config = SubagentTaskFormatting.configurationLabel(
      modelId: task.modelId,
      reasoningEffort: task.reasoningEffort
    )
    XCTAssertTrue(config.contains("claude-sonnet-4-6"))
    XCTAssertTrue(config.contains(RunConfigLabels.effortLabel(id: "high")))

    let subtitle = SubagentTaskFormatting.detailSubtitle(task: task, nowEpochSeconds: 1_700_000_075.0)
    XCTAssertTrue(subtitle.contains(ChatWorkDuration.label(75_000)))
    XCTAssertTrue(subtitle.contains("claude-sonnet-4-6"))
    XCTAssertTrue(subtitle.contains(RunConfigLabels.effortLabel(id: "high")))
    XCTAssertTrue(subtitle.contains("4.2K"))
  }

  func testCompletedAndFailedTrailingMetaAndMissingFieldsOmitted() {
    let completedRaw: [String: Any] = [
      "itemId": "task-done",
      "type": "subagent_task",
      "status": "completed",
      "actor": "local_bash",
      "description": "Run tests",
      "startedAtEpochSeconds": 1000.0,
      "endedAtEpochSeconds": 1042.0,
      "modelId": "gpt-5.4",
      "group": "tasks",
    ]
    let completed = SubagentTaskFormatting.parse(completedRaw)
    XCTAssertEqual(completed?.actor, "Bash")
    XCTAssertEqual(completed?.group, .tasks)
    XCTAssertEqual(completed?.needsLiveTimer, false)
    let completedMeta = completed.flatMap { SubagentTaskFormatting.rowTrailingMeta(task: $0, nowEpochSeconds: 2000.0) }
    XCTAssertEqual(completedMeta?.text, ChatWorkDuration.label(42_000))
    XCTAssertEqual(completedMeta?.danger, false)
    let configOnlyModel = SubagentTaskFormatting.configurationLabel(modelId: completed?.modelId, reasoningEffort: nil)
    XCTAssertTrue(configOnlyModel.contains("gpt-5.4"))
    XCTAssertFalse(configOnlyModel.contains(" · "))

    let failedRaw: [String: Any] = [
      "itemId": "task-failed",
      "type": "subagent_task",
      "status": "failed",
      "actor": "Worker",
      "startedAtEpochSeconds": 1000.0,
      "endedAtEpochSeconds": 1010.0,
    ]
    let failed = SubagentTaskFormatting.parse(failedRaw)
    let failedMeta = failed.flatMap { SubagentTaskFormatting.rowTrailingMeta(task: $0, nowEpochSeconds: 2000.0) }
    XCTAssertEqual(failedMeta?.danger, true)
    XCTAssertEqual(failedMeta?.text, SubagentTaskFormatting.stateLabel("failed"))
  }
}
