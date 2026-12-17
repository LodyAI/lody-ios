import LodyCore
import UIKit

@MainActor
final class SessionPreviewController: SessionController {
  private let scenario: String
  private let fixture: SessionPreviewFixture
  private let probe = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))

  init(scenario: String) {
    precondition(!scenario.hasPrefix("cards-") || _isDebugAssertConfiguration())
    self.scenario = scenario
    let fixture = SessionPreviewFixture(offline: scenario == "offline", tools: LodyUIVerify.has("--ui-verify-process-tools"), bar: scenario)
    self.fixture = fixture
    _ = try? WorkspaceModePins.shared.observe("preview-workspace", mode: .plaintext)
    super.init(
      sessionId: SessionPreviewFixture.sessionId, findQuery: scenario == "find" ? "needle" : "",
      source: SessionSource(
        changes: [SessionPreviewFixture.change], read: { fixture.state },
        write: { _, id, write in try await fixture.write(id, write) }
      ),
      feed: SessionFeedService(
        watch: { _, receive in fixture.watch(receive) },
        reconnect: { _, _ in fixture.reconnect() },
        cached: { _, _, _ in
          scenario == "thinking" ? nil : SessionPreviewFixture.envelope(status: "syncing", revision: 0, reply: "Cached reply")
        }
      ),
      environment: fixture.queueEnvironment,
      itemDetail: ItemDetailService(load: { params in
        .init(itemId: params.itemId, rev: 1, blocks: [.object([
          "type": .string("terminal_output"), "output": .string("Native session tool detail"),
        ])], truncated: false)
      }, observe: { _ in {} }),
      simulator: .ios { command in
        if case .stop = command { return .init(success: true) }
        if case .list = command {
          return .init(success: true, devices: [.init(udid: "native-fixture-phone", name: "Fixture Phone", runtime: "iOS 27", deviceType: "iPhone", state: "Booted", available: true, occupancy: .available)])
        }
        return .init(success: true, preview: .init(operationId: "native-fixture", udid: "native-fixture-phone", phase: .ready, transport: .remote, viewerUrl: "lody-simulator-fixture://stream"))
      },
      pullRequest: { reference, _ in PullRequestPreviewController(params: scenario.hasPrefix("bar-") ? ["state": reference.status, "reference": reference] : [:]) },
      browser: { _, _, _, _ in
        if scenario == "simulator" {
          fixture.browserAttempts += 1
          if fixture.browserAttempts == 1 { return .init(error: "port_not_listening") }
          return .init(error: "failed", message: "Fixture tunnel unavailable")
        }
        return .init(url: "https://native-fixture.trycloudflare.com", active: true)
      },
      previewCache: SessionPreviewCache(observeMemoryWarning: false)
    )
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// Copy submenu reads, scripted so the menu runs offline.
  static let copyFixture = SessionCopyService(
    workspacePath: { _, _ in "/Users/preview/.lody/repos/github---innei---lody-ios/worktrees/native-session" },
    markdown: { _ in
      .ready(.init(markdown: "# Native session preview\n\nLive reply with a needle\n", estimatedTokens: 12, overBudget: false,
                   toolCallsCollapsed: false, thinkingTruncated: false, terminalTrimmed: false, toolResultsTruncated: 0))
    },
    shareMessages: { _ in
      .ready(.init(
        title: "Native session preview",
        createdAt: "2026-10-29T10:00:00Z",
        cliType: "builtin",
        agentType: "claude",
        messages: [
          .init(id: "preview-user", role: .user, text: "Show the native session page", estimatedTokens: 18),
          .init(id: "preview-answer", role: .assistant, text: "Live reply with a needle", estimatedTokens: 64, modelName: "Native fixture model", userTurnId: "preview-user"),
        ]
      ))
    }
  )

  /// Offline automation fixture for `--ui-review-automation*` screenshot reviews.
  static func automationFixture(autoDeliverEnabled: Bool = true, recoverCapacity: Bool = true) -> SessionAutomationService {
    var settings = RuntimeContract.AutomationSettings(
      recoverCapacity: recoverCapacity,
      archiveAfterMerge: true,
      compactWhenIdleEnabled: true,
      compactWhenIdle: .init(contextTokens: 300_000, cacheTtlMs: 600_000, leadTimeMs: 60_000),
      autoDeliverEnabled: autoDeliverEnabled,
      autoDeliver: autoDeliverEnabled ? .init(fixCi: true, resolveConflicts: true, merge: false, mergeMethod: .squash) : nil
    )
    var waits: [RuntimeContract.AutomationWait] = [
      .init(
        id: "preview-wait-ci",
        sessionId: SessionPreviewFixture.sessionId,
        reason: "Wait for CI checks to pass before merging PR #31",
        state: "waiting",
        nextCheckAt: Date().timeIntervalSince1970 * 1000 + 185_000,
        expiresAt: Date().timeIntervalSince1970 * 1000 + 3_600_000
      ),
      .init(
        id: "preview-wait-blocked",
        sessionId: SessionPreviewFixture.sessionId,
        reason: "Resume review follow-up after sub-session completes",
        state: "matched",
        nextCheckAt: Date().timeIntervalSince1970 * 1000,
        expiresAt: Date().timeIntervalSince1970 * 1000 + 7_200_000,
        continuation: .init(state: "blocked", reason: "target_stopped")
      ),
    ]
    return SessionAutomationService(
      call: { params in
        switch params.command {
        case .list:
          return .init(ok: true, waits: waits)
        case .settings:
          return .init(ok: true, settings: settings)
        case .configure(let cfg):
          settings = cfg.settings
          return .init(ok: true, settings: settings)
        case .cancel(let req):
          waits.removeAll { $0.id == req.id }
          return .init(ok: true)
        }
      },
      resumeCollaboration: { _, _ in
        waits = waits.map { wait in
          guard wait.id == "preview-wait-blocked" else { return wait }
          var next = wait
          next.continuation = .init(state: "queued")
          return next
        }
      }
    )
  }

  override var persistsDraft: Bool { false }

  override var resourceItems: [[String: Any]] {
    guard scenario.hasPrefix("bar-") else { return super.resourceItems }
    return SessionActionBarPreview.resources(scenario, browser: browserItem)
  }

  override func adjustComposer(_ state: inout [String: Any]) {
    if scenario == "queue" {
      state["connection"] = ""
      state["canStop"] = true
      state["canMutateQueue"] = true
      return
    }
    if scenario.hasPrefix("usage") {
      state["connection"] = ""
      state["usage"] = [
        "context": ["used": 84_000, "size": 200_000],
        "modelLabel": "Claude Sonnet 4.5",
        "quota": ["windows": [
          ["usedPercent": 21, "duration": 604_800, "resetsAt": 1_800_000_000],
          ["usedPercent": 63, "duration": 18_000, "resetsAt": 1_799_600_000],
        ]],
      ]
      return
    }
    guard scenario.hasPrefix("bar-") else { return }
    state["connection"] = ""
    if scenario == "bar-running", let session = source.state.catalog.session(sessionId) {
      state["actionBar"] = actionBarState(session, busy: true)
    }
    if ["bar-ready-pending", "bar-merge-pending"].contains(scenario) {
      var bar = state["actionBar"] as? [String: Any] ?? [:]
      let key = scenario == "bar-ready-pending" ? "bar.ready.pending" : "bar.merge.pending"
      bar["primary"] = ["label": String(localized: String.LocalizationValue(key), bundle: .lody), "busy": true, "more": [], "moreLabel": ""]
      state["actionBar"] = bar
    }
  }

  override func viewDidLoad() {
    probe.isAccessibilityElement = true
    probe.accessibilityIdentifier = "session-preview-probe"
    probe.accessibilityLabel = scenario.hasPrefix("cards-") ? "Offline card review: " + scenario : "Native session preview"
    copyService = Self.copyFixture
    if scenario.hasPrefix("automation") {
      let autoDeliverOn = scenario != "automation-start"
      let recoverOn = scenario != "automation-settings"
      automationStore = SessionAutomationStore(service: Self.automationFixture(autoDeliverEnabled: autoDeliverOn, recoverCapacity: recoverOn))
    }
    super.viewDidLoad()
    // Two members make Change owner available, as in a team workspace.
    chat.members = [
      "preview-user": WorkspaceMember(id: "preview-user", name: "Preview User", image: nil),
      "preview-teammate": WorkspaceMember(id: "preview-teammate", name: "Ada Lovelace", image: nil),
    ]
    render()
    if scenario.hasPrefix("cards-") {
      chat.onProposalDecision = { [weak self] row, accept in
        self?.fixture.decideCard(itemId: row.itemID, accept: accept)
        self?.chat.setProposalState(entryId: row.entryID, itemId: row.itemID, nil)
      }
      chat.onProposalOpenSchedule = { [weak self] id in
        guard let self else { return }
        let page = SchedulesController(source: source, service: ScheduleFixture.shared.service)
        page.opening = id
        LodyShell.shared.presentNative(page, title: String(localized: "native.chat.proposal.schedules", bundle: .lody), detents: [1])
      }
      if scenario == "cards-notices" {
        fixtureSignIn = true
        chat.agentSignInAvailable = true
        chat.onAgentSignIn = {
          LodyShell.shared.presentNative(AgentProvidersAuthPreview.make(), title: String(localized: "native.chat.error.signIn", bundle: .lody), detents: [1])
        }
      }
      chat.onProposalInspect = { [weak self] row in
        guard let result = SessionPreviewFixture.inspection(row.itemID) else { return }
        // The runtime answers asynchronously; never re-enter the projection that asked.
        DispatchQueue.main.async { self?.chat.setProposalInspection(entryId: row.entryID, itemId: row.itemID, result) }
      }
      if scenario == "cards-states" {
        chat.setProposalState(entryId: "preview-answer", itemId: "error", .init(message: String(localized: "native.chat.proposal.error.failed", bundle: .lody)))
        chat.setProposalState(entryId: "preview-answer", itemId: "pending", .init(pending: true))
      }
    }
    if scenario.hasPrefix("bar-") {
      let action = chat.onPreview
      chat.onPreview = { [weak self] body in
        guard let self else { return }
        let id = body["action"] as? String ?? ""
        if id == "bar:context:diff" || id == "bar:diff" {
          LodyShell.shared.presentDetail(WorkspaceChangesPreviewController(), title: String(localized: "workspaceChanges.title", bundle: .lody), from: self)
        } else if id == "bar:act", self.infoBar?.actions.first != .merge {
          // Screenshot fixtures never send prompts or write to GitHub.
          return
        } else if id.hasPrefix("bar:more:") { return }
        else { action(body) }
      }
    }
    if scenario == "mentions" {
      // Offline fixture: input and bubble exercise the production native renderers.
      chat.onSend = { _ in }
      func findInput(_ view: UIView) -> ChatComposerInput? {
        if let input = view as? ChatComposerInput { return input }
        return view.subviews.lazy.compactMap(findInput).first
      }
      if let input = findInput(chat.composer) {
        input.text = "@Same title "
        input.insertReference("@session:first", label: "@Same title", replacing: NSRange(location: (input.text as NSString).length, length: 0))
        input.insertReference("@session:second", label: "@Same title", replacing: NSRange(location: (input.text as NSString).length, length: 0))
        let expected = input.markdown
        precondition(expected.contains("@Same title @session:first @session:second"))
        let draft = input.draftEnvelope
        input.text = ""
        input.restoreDraft(draft)
        precondition(input.markdown == expected && !input.text.contains("session:"))
        input.text = ""
        input.insertReference("@session:fixture-session", label: "@Fix sign-in", replacing: NSRange(location: 0, length: 0))
        input.insertReference("@role:fixture-role", label: "🧪 Reviewer", replacing: NSRange(location: (input.text as NSString).length, length: 0))
      }
    }
    view.addSubview(probe)
    fixture.changed = { [weak self] in self?.updateProbe() }
    updateProbe()
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    if scenario.hasPrefix("usage") { chat.composer.usageNow = { Date(timeIntervalSince1970: 1_799_596_400) } }
    if scenario == "usage-popup" { chat.composer.presentUsage() }
    if scenario == "quote" {
      chat.composer.quotesSupported = { true }
      chat.composer.beginQuote("What can I help you with?")
    }
    if scenario == "bar-tabs" {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.chat.onTitlePress([:]) }
    }
    if scenario == "automation-detail" {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
        guard let self else { return }
        if let first = self.chat.automationNotes.first {
          self.presentAutomationDetail(first)
        }
      }
    }
    if scenario == "automation-wait-detail" {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
        guard let self else { return }
        if let stopped = self.chat.automationNotes.last {
          self.presentAutomationDetail(stopped)
        }
      }
    }
    if scenario == "automation-settings" {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
        self?.presentAutomationSettings()
      }
    }
    if scenario == "automation-start" {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
        self?.presentAutoDeliveryStart()
      }
    }
  }

  private func updateProbe() {
    probe.accessibilityValue = fixture.log.joined(separator: ",")
  }
}

@MainActor
private final class SessionPreviewFixture {
  static let change = Notification.Name("LodySessionPreviewFixture")
  static let thinkingStep = Notification.Name("LodySessionPreviewThinkingStep")
  nonisolated static let sessionId = "native-session"
  private(set) var log: [String] = []
  var changed: (() -> Void)?
  private let offline: Bool
  private let tools: Bool
  private let bar: String
  private var catalog: SessionCatalog
  private var receive: (@MainActor (SessionRuntimeEvent) -> Void)?
  private var revision = 1
  var browserAttempts = 0
  private var thinkingStage = 0
  nonisolated(unsafe) private var thinkingObserver: NSObjectProtocol?
  private var cardOutcomes: [String: String] = [:]
  private var queuedItems: [[String: Any]] = []

  init(offline: Bool, tools: Bool = false, bar: String = "", now: Double = LodyRelativeTime.now()) {
    self.bar = bar
    self.offline = offline
    self.tools = tools
    if bar == "queue" {
      queuedItems = Self.initialQueuedItems()
    }
    catalog = SessionCatalog(
      projects: [SessionProject(id: "preview-lody", name: "Lody", rootPath: "/Users/preview/lody")],
      sessions: [
        SessionItem(
          id: Self.sessionId, title: "Native session preview", status: "idle", userId: "preview-user", projectId: "preview-lody",
          lastMessageAt: now - 60_000, branchName: "feature/native-session", baseBranch: "main", machineId: "preview-mac",
          pullRequests: [.init(repository: "Innei/lody-ios", number: 31, status: "open", ci: "f")]
        ),
      ],
      machineIds: ["preview-mac"], machineNames: ["preview-mac": "Preview Mac"], machineSimulators: ["preview-mac": "available"]
    )
    if bar == "live" { catalog.projects[0].repoFullName = "Innei/lody-ios" }
    if bar == "queue" || bar == "thinking" {
      catalog.sessions[0].status = bar == "queue" ? "running" : "idle"
      catalog.sessions[0].cliType = "builtin"
      catalog.sessions[0].agentType = "claude"
      catalog.sessions[0].agentConfigId = "preview-claude"
    }
    if bar == "thinking" {
      thinkingObserver = NotificationCenter.default.addObserver(forName: Self.thinkingStep, object: nil, queue: .main) { [weak self] note in
        let step = note.object as? String
        MainActor.assumeIsolated {
          guard let self else { return }
          if step == "advance" { self.thinkingStage = max(self.thinkingStage, 1) }
          else if step == "finish" { self.thinkingStage = 2 }
          else { return }
          self.revision += 1
          self.emit()
        }
      }
    }
    if bar == "simulator" { catalog.sessions[0].iosSimulatorPreviewRequestId = "native-fixture" }
    if bar == "archived" { catalog.sessions[0].archived = true }
    if bar.hasPrefix("automation") {
      catalog.projects[0].repoFullName = "LodyAI/Lody"
      catalog.machineCapabilities["preview-mac"] = ["remoteAutomationControl": 1, "sessionCollaborationControl": 1]
      catalog.sessions[0].pullRequests = [
        .init(repository: "LodyAI/Lody", number: 31, status: "open", ci: "f", url: "https://github.com/LodyAI/Lody/pull/31"),
        .init(repository: "LodyAI/lody-ios", number: 128, status: "open", ci: "s", url: "https://github.com/LodyAI/lody-ios/pull/128"),
      ]
      if bar != "automation-start" {
        catalog.sessions[0].autoDelivery = SessionAutoDelivery(
          state: .fix,
          attempt: 2,
          prUrl: "https://github.com/LodyAI/Lody/pull/31",
          prIndex: 1,
          prTotal: 2,
          updatedAt: now
        )
      }
    }
    if bar == "bar-tabs", let root = catalog.sessions.first {
      var tab = root
      tab.id = "preview-second-tab"
      tab.title = String(localized: "session.tabs.defaultTitle", bundle: .lody) + " 2"
      tab.parentSessionId = root.id
      tab.status = "idle"
      catalog.sessions.append(tab)
      var closed = tab
      closed.id = "preview-closed-tab"
      closed.title = String(localized: "session.tabs.defaultTitle", bundle: .lody) + " 3"
      closed.isTabClosed = true
      catalog.sessions.append(closed)
    }
    if bar == "cards-settled-parent" || bar == "cards-settled-child" {
      let seeded: [(id: String, title: String, agentType: String, roleId: String?)] = [
        ("settled-child-1", "Audit PR #2799 security & fault isolation", "claude", nil),
        ("settled-child-2", "Fix the flaky portal selection test", "codex", nil),
        ("settled-child-3", "Verify lockfile consistency & add regression tests", "codex", nil),
        ("settled-child-4", "Check E2EE Roost sync edge cases", "claude", nil),
        ("settled-child-5", "Audit Storybook dark theme contrast", "claude", "role-reviewer"),
        ("settled-child-6", "Tighten background WAL checkpoint timeout", "codex", nil),
        ("settled-child-7", "Deduplicate session stream reconnect timers", "claude", nil),
        ("settled-child-8", "Clean up expired pairing offers on sign-out", "codex", nil),
        ("settled-parent-short", "Refactor message stream", "claude", nil),
        ("settled-parent-long", "Investigate Agent MCP tool return errors and audit conversation history sync, status transitions, and E2EE recovery", "claude", nil),
      ]
      for item in seeded {
        var session = SessionItem(id: item.id)
        session.title = item.title
        session.projectId = "preview-mac:local:preview"
        session.machineId = "preview-mac"
        session.cliType = "builtin"
        session.agentType = item.agentType
        session.agentRoleId = item.roleId
        session.createdAt = "2026-12-17T09:00:00Z"
        catalog.sessions.append(session)
      }
    }
    if bar.hasPrefix("bar-") { SessionActionBarPreview.configure(&catalog, scenario: bar) }
  }

  deinit {
    if let observer = thinkingObserver {
      NotificationCenter.default.removeObserver(observer)
    }
  }

  var state: SessionListState {
    SessionListState(
      userId: "preview-user", workspaceId: "preview-workspace",
      presence: SettingsMachinePresence(state: bar == "bar-unknown" ? "syncing" : "live", onlineMachineIds: bar == "bar-offline" ? [] : ["preview-mac"]),
      workspaces: [AuthWorkspace(id: "preview-workspace", name: "Preview", slug: "preview", image: nil)], catalog: catalog
    )
  }

  var queueEnvironment: SessionSendEnvironment {
    var env = SessionSendEnvironment.live
    if bar == "cards-settled-parent" {
      let reviewer = RuntimeContract.AgentRoleItem(
        id: "role-reviewer",
        ownerUserId: "preview-user",
        visibility: .workspace,
        name: "Reviewer",
        description: "Reviews changes",
        promptPrefix: "",
        emoji: "\u{1F50D}",
        revision: 1,
        updatedAt: 1_797_480_200_000,
        targets: []
      )
      env.composer = SessionComposerService(
        options: { _, _ in CreationOptions(sessionId: Self.sessionId, agents: [], capabilities: []) },
        tier: { _, _ in nil },
        cachedRoles: { _ in [reviewer] },
        roles: { _ in [reviewer] }
      )
      return env
    }
    guard bar == "queue" else { return env }
    env.store = { _, _ in nil }
    env.control = { _ in #"{"state":"applied"}"# }
    env.composer = SessionComposerService(
      options: { _, _ in
        CreationOptions(
          sessionId: Self.sessionId,
          agents: [CreationAgent(id: "preview-claude", name: "Claude Code", machineId: "preview-mac", machineName: "Preview Mac", cliType: "builtin", agentType: "claude")],
          capabilities: [
            Capability(
              machineId: "preview-mac",
              agentConfigId: "preview-claude",
              cliType: "builtin",
              agentType: "claude",
              models: [
                CapabilityChoice(id: "claude-sonnet-4.5", name: "Claude Sonnet 4.5"),
                CapabilityChoice(id: "claude-opus-4.5", name: "Claude Opus 4.5"),
              ],
              modes: [
                CapabilityChoice(id: "auto", name: "Auto"),
                CapabilityChoice(id: "plan", name: "Plan"),
              ],
              reasoningEfforts: [
                "claude-sonnet-4.5": ["low", "medium", "high"],
                "claude-opus-4.5": ["low", "medium", "high"],
              ],
              steer: true
            ),
          ]
        )
      },
      tier: { _, _ in nil }
    )
    env.manageQueue = { [weak self] raw in
      guard let self else { return #"{"state":"unknown"}"# }
      return self.applyQueueMutation(raw)
    }
    return env
  }

  private func applyQueueMutation(_ raw: String) -> String {
    guard let data = raw.data(using: .utf8),
          let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let action = body["action"] as? String else {
      return #"{"state":"rejected"}"#
    }
    switch action {
    case "lock", "unlock":
      let itemId = body["itemId"] as? String ?? ""
      guard let index = queuedItems.firstIndex(where: { ($0["cid"] as? String) == itemId || ($0["id"] as? String) == itemId }) else {
        return #"{"state":"gone"}"#
      }
      queuedItems[index]["isEditing"] = action == "lock"
    case "remove", "send":
      let itemId = body["itemId"] as? String ?? ""
      let before = queuedItems.count
      queuedItems.removeAll { ($0["cid"] as? String) == itemId || ($0["id"] as? String) == itemId }
      if queuedItems.count == before { return #"{"state":"gone"}"# }
    case "reorder":
      let orderedIds = body["orderedIds"] as? [String] ?? []
      let byId = Dictionary(uniqueKeysWithValues: queuedItems.compactMap { item -> (String, [String: Any])? in
        guard let cid = item["cid"] as? String else { return nil }
        return (cid, item)
      })
      queuedItems = orderedIds.compactMap { byId[$0] }
    case "save":
      let itemId = body["itemId"] as? String ?? ""
      guard let index = queuedItems.firstIndex(where: { ($0["cid"] as? String) == itemId || ($0["id"] as? String) == itemId }) else {
        return #"{"state":"gone"}"#
      }
      let text = body["text"] as? String ?? ""
      queuedItems[index]["task"] = text
      queuedItems[index]["displayText"] = text
      queuedItems[index]["editText"] = text
      queuedItems[index]["isEditing"] = false
      if let retainedIds = body["retainedIds"] as? [String],
         let existing = queuedItems[index]["attachments"] as? [[String: Any]] {
        let keptSet = Set(retainedIds)
        queuedItems[index]["attachments"] = existing.filter { keptSet.contains($0["editId"] as? String ?? "") }
      }
    default:
      return #"{"state":"rejected"}"#
    }
    revision += 1
    emit()
    return #"{"state":"ok"}"#
  }

  private static func initialQueuedItems() -> [[String: Any]] {
    [
      [
        "cid": "cid:1@preview:Map",
        "id": "queue-1",
        "task": "Update the retry timeout metrics and export the summary table",
        "displayText": "Update the retry timeout metrics and export the summary table",
        "editText": "Update the retry timeout metrics and export the summary table",
        "attachments": [
          [
            "editId": "kept:0",
            "type": "file",
            "fileName": "metrics-report.csv",
            "fileId": "file-metrics-1",
          ],
        ],
        "userId": "preview-user",
        "userName": "Preview User",
        "timestamp": "2026-11-29T08:30:00Z",
        "paused": false,
        "isEditing": false,
        "steering": false,
        "canSteer": true,
        "runConfig": [
          "modelId": "claude-sonnet-4.5",
          "effort": "high",
          "modeId": "plan",
          "agentRoleName": "Reviewer",
        ],
      ],
      [
        "cid": "cid:2@preview:Map",
        "id": "queue-2",
        "task": "Run the iOS and Android contract verification suite before merging",
        "displayText": "Run the iOS and Android contract verification suite before merging",
        "editText": "Run the iOS and Android contract verification suite before merging",
        "attachments": [],
        "userId": "preview-teammate",
        "userName": "Ada Lovelace",
        "timestamp": "2026-11-29T08:32:00Z",
        "paused": false,
        "isEditing": false,
        "steering": false,
        "canSteer": true,
      ],
      [
        "cid": "cid:3@preview:Map",
        "id": "queue-3",
        "task": "Draft release notes highlighting queued message editing and reordering",
        "displayText": "Draft release notes highlighting queued message editing and reordering",
        "editText": "Draft release notes highlighting queued message editing and reordering",
        "attachments": [],
        "userId": "preview-user",
        "userName": "Preview User",
        "timestamp": "2026-11-29T08:35:00Z",
        "paused": true,
        "isEditing": false,
        "steering": false,
        "canSteer": true,
        "runConfig": [
          "modelId": "claude-opus-4.5",
          "effort": "medium",
          "modeId": "auto",
        ],
      ],
    ]
  }

  func watch(_ receive: @escaping @MainActor (SessionRuntimeEvent) -> Void) -> @MainActor () -> Void {
    self.receive = receive
    record("watch")
    emit()
    return { [weak self] in
      self?.receive = nil
      self?.record("unwatch")
    }
  }

  func reconnect() {
    record("reconnect")
    revision += 1
    emit(forceLive: true)
  }

  func write(_ id: String, _ change: SessionWrite) async throws {
    guard let index = catalog.sessions.firstIndex(where: { $0.id == id }) else { return }
    switch change {
    case .tabClosed(let closed):
      catalog.sessions[index].isTabClosed = closed
      record(closed ? "close-tab" : "restore-tab")
    case .archive(let archived):
      if bar == "archive-error" {
        try await Task.sleep(for: .seconds(1))
        throw NSError(domain: "SessionPreview", code: 1)
      }
      catalog.sessions[index].archived = archived
      record(archived ? "archive" : "unarchive")
    case .owner(let userId):
      catalog.sessions[index].userId = userId
      record("owner:\(userId)")
    case .rename(let title):
      catalog.sessions[index].title = title
      record("rename")
    case .unlinkPullRequest(let url):
      catalog.sessions[index].unlinkPullRequest(url)
      record("unlink-pr")
    case .delete:
      try await Task.sleep(for: .milliseconds(300))
      catalog.sessions.removeAll { $0.id == id }
      record("delete")
    case .pin, .read, .unread:
      return
    }
    NotificationCenter.default.post(name: Self.change, object: nil)
  }

  func decideCard(itemId: String, accept: Bool) {
    let accepted = ["cards-schedules": "created", "cards-schedule-edit": "applied"][bar] ?? "saved"
    cardOutcomes[itemId] = accept ? accepted : "dismissed"
    revision += 1
    emit()
  }

  private func emit(forceLive: Bool = false) {
    let status = offline && !forceLive ? "offline" : "live"
    var session = Self.envelope(
      status: status, revision: revision, reply: "Live reply with a needle", tools: tools, reportsHistorySync: offline
    )
    if bar.hasPrefix("bar-"), let data = session?.data(using: .utf8),
       var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       var entries = object["entries"] as? [[String: Any]] {
      entries[0]["items"] = [["itemId": "text", "type": "text", "text": SessionActionBarPreview.text("prompt")]]
      entries[1]["items"] = [["itemId": "reply", "type": "text", "text": SessionActionBarPreview.text("reply")]]
      if bar == "bar-tasks" || bar == "bar-crowded" {
        var items = entries[1]["items"] as! [[String: Any]]
        for index in 1...3 {
          items.insert(["itemId": "task-\(index)", "type": "subagent_task", "taskId": "review-\(index)", "status": "in_progress", "actor": SessionActionBarPreview.text("task") + " \(index)", "description": SessionActionBarPreview.text("taskDescription")], at: 0)
        }
        entries[1]["items"] = items
      }
      object["entries"] = entries
      session = SessionController.json(object)
    }
    if bar == "queue", let data = session?.data(using: .utf8),
       var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       var entries = object["entries"] as? [[String: Any]] {
      entries[0]["items"] = [["itemId": "text", "type": "text", "text": "Refactor the message queue sync pipeline and verify CRDT ordering."]]
      entries[1]["finished"] = false
      entries[1]["items"] = [["itemId": "reply", "type": "text", "text": "Analyzing the Loro MovableList move semantics and verifying edit lease behavior across clients..."]]
      object["entries"] = entries
      object["queuedMessages"] = queuedItems
      session = SessionController.json(object)
    }
    if bar == "mentions", let data = session?.data(using: .utf8),
       var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       var entries = object["entries"] as? [[String: Any]] {
      let text = "Please review @Fix sign-in with 🧪 Reviewer and @src/auth/login.ts."
      let source = text as NSString
      let refs = ["@Fix sign-in", "🧪 Reviewer"].enumerated().map { index, label -> [String: Any] in
        let range = source.range(of: label)
        return ["start": range.location, "end": NSMaxRange(range), "kind": index == 0 ? "session" : "agent_role"]
      }
      entries[0]["items"] = [["itemId": "text", "type": "text", "text": text, "references": refs]]
      entries[1]["items"] = [["itemId": "reply", "type": "text", "text": "References keep their readable names in the conversation."]]
      object["entries"] = entries
      session = SessionController.json(object)
    }
    if bar == "markdown-links", let data = session?.data(using: .utf8),
       var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       var entries = object["entries"] as? [[String: Any]] {
      let markdown = [
        "`https://example.com/docs`",
        "`https://github.com/LodyAI/lody-ios/pull/42`",
        "`http://localhost:3000/api` · `curl https://example.com`",
        "See https://example.com/a\u{3002}then",
        "Local http://localhost:3000/a\u{3002}then · [Admin](http://localhost:3000)",
      ].joined(separator: "\n\n")
      entries[0]["items"] = [["itemId": "text", "type": "text", "text": "Share the preview links and local dev server."]]
      entries[1]["items"] = [["itemId": "reply", "type": "text", "text": markdown]]
      object["entries"] = entries
      session = SessionController.json(object)
    }
    if bar == "video", let data = session?.data(using: .utf8),
       var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       var entries = object["entries"] as? [[String: Any]] {
      entries[0]["items"] = [["itemId": "text", "type": "text", "text": "Play the recorded walkthrough video."]]
      entries[1]["items"] = [
        ["itemId": "reply", "type": "text", "text": "Here is the walkthrough clip."],
        [
          "itemId": "video",
          "type": "file",
          "file": [
            "id": "video",
            "fileName": "walkthrough.mp4",
            "mimeType": "video/mp4",
            "sizeBytes": 65_536,
            "storageSessionId": "ui-verify-attachments",
            "transport": "r2",
          ],
        ],
      ]
      object["entries"] = entries
      session = SessionController.json(object)
    }
    if bar == "thinking" {
      session = Self.thinkingEnvelope(revision: revision, stage: thinkingStage)
    }
    if bar.hasPrefix("cards-") {
      session = Self.cardsEnvelope(scenario: bar, revision: revision, outcomes: cardOutcomes)
    }
    // Deliver after the cached frame, the way the runtime answers an open.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
      MainActor.assumeIsolated {
        guard let self, let receive = self.receive else { return }
        if status == "offline" {
          receive(SessionRuntimeEvent(generation: 1, state: "failed"))
        } else {
          receive(SessionRuntimeEvent(generation: 1, state: "live", sessionId: Self.sessionId, session: session))
        }
        self.record(status)
      }
    }
  }

  private func record(_ entry: String) {
    log.append(entry)
    changed?()
  }

  /// Synthetic `inspectProposal` answers for the edit proposal scenes, by item.
  nonisolated static func inspection(_ itemId: String) -> RuntimeContract.InspectProposalResult? {
    let daily = RuntimeContract.ScheduleRule(kind: .daily, hour: 9, minute: 0, timeZone: "UTC")
    let states: [String: RuntimeContract.InspectProposalResultState] = [
      "edit-pending": .ready, "edit-stale": .stale, "edit-deleted": .unavailable, "edit-teammate": .notOwner,
    ]
    guard let state = states[itemId] else { return nil }
    if state == .unavailable { return .init(state: state, isOwner: false, timeZone: "UTC") }
    let diff: [RuntimeContract.PromptDiffLine] = [
      .init(kind: .same, text: "Summarize open tasks."),
      .init(kind: .del, text: "Post in the team chat."),
      .init(kind: .add, text: "Post in the team chat with owners."),
      .init(kind: .add, text: "Flag anything blocked for two days."),
    ]
    return .init(state: state, isOwner: state != .notOwner, currentTitle: "Daily review", currentRule: daily,
      timeZone: "UTC", promptDiff: diff)
  }

  nonisolated static func thinkingEnvelope(revision: Int, stage: Int) -> String {
    let liveThoughtText = stage >= 1
      ? "Tracing live delta chunks and verifying inline expansion survives completion."
      : "Tracing live delta chunks..."
    var liveItems: [[String: Any]] = [
      ["itemId": "live-thought", "type": "thought", "text": liveThoughtText],
    ]
    let liveStart = Date().addingTimeInterval(-4)
    let liveTimestamp = liveStart.ISO8601Format()
    var liveEntry: [String: Any] = [
      "id": "live-answer",
      "role": "assistant",
      "status": stage >= 2 ? "completed" : "running",
      "finished": stage >= 2,
      "timestamp": liveTimestamp,
      "userTurnId": "live-user",
      "modelInfo": ["name": "Claude Sonnet 4.5", "thoughtLevel": "High"],
    ]
    if stage >= 1 {
      liveItems.append(["itemId": "live-read", "type": "tool_call", "kind": "read",
        "title": "Read ChatStream.swift", "status": "completed", "hasDetail": true])
    }
    if stage >= 2 {
      liveItems.append(["itemId": "live-reply", "type": "text", "text": "Streaming verification complete."])
      liveEntry["endedAt"] = Int((liveStart.timeIntervalSince1970 + 8) * 1000)
    }
    liveEntry["items"] = liveItems
    let object: [String: Any] = [
      "v": 1, "status": "live", "revision": revision,
      "entries": [
        [
          "id": "legacy-user", "role": "user", "status": "completed", "finished": true,
          "timestamp": "2026-10-29T10:00:00Z",
          "items": [["itemId": "text", "type": "text", "text": "List files in the repo"]],
        ],
        [
          "id": "legacy-answer", "role": "assistant", "status": "completed", "finished": true,
          "timestamp": "2026-10-29T10:00:00Z", "endedAt": 1_793_268_012_000, "userTurnId": "legacy-user",
          "items": [
            ["itemId": "ls", "type": "tool_call", "kind": "execute", "status": "completed", "title": "ls -la", "hasDetail": true],
            ["itemId": "legacy-reply", "type": "text", "text": "Found 12 files in the workspace."],
          ],
        ],
        [
          "id": "history-user", "role": "user", "status": "completed", "finished": true,
          "timestamp": "2026-10-29T10:01:00Z",
          "items": [["itemId": "text", "type": "text", "text": "Explain how session thinking renders on iOS"]],
        ],
        [
          "id": "history-answer", "role": "assistant", "status": "completed", "finished": true,
          "timestamp": "2026-10-29T10:01:00Z", "endedAt": 1_793_268_078_000, "userTurnId": "history-user",
          "modelInfo": ["name": "Claude Sonnet 4.5", "thoughtLevel": "High"],
          "items": [
            ["itemId": "hist-thought", "type": "thought",
             "text": "Check the transcript folding rules and verify that inline thinking uses semantic secondary gray ink with `ChatMarkdownTheme` readability in light and dark mode."],
            ["itemId": "hist-read", "type": "tool_call", "kind": "read", "path": "ChatTranscript.swift",
             "title": "Read ChatTranscript.swift", "status": "completed", "hasDetail": true],
            ["itemId": "hist-reply", "type": "text",
             "text": "Thinking expands inline in low-emphasis gray prose while preserving tools and final answers."],
          ],
        ],
        [
          "id": "live-user", "role": "user", "status": "completed", "finished": true,
          "timestamp": liveTimestamp,
          "items": [["itemId": "text", "type": "text", "text": "Inspect the streaming path too"]],
        ],
        liveEntry,
      ],
    ]
    return String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
  }

  /// Synthetic summaries in the same JSON shape delivered by the cloud runtime.
  /// Keep taller cards separate so each launch is a useful phone screenshot.
  nonisolated static func cardsEnvelope(scenario: String, revision: Int, outcomes: [String: String]) -> String {
    func role(_ id: String, fields: [String: String], before: [String: String]? = nil,
              owner: String = "preview-user", outcome: String? = nil) -> [String: Any] {
      var proposal: [String: Any] = ["kind": "agent_role", "action": before == nil ? "create" : "update",
        "roleId": "fixture-" + id, "requesterUserId": owner, "fields": fields]
      proposal["before"] = before
      proposal["outcome"] = outcomes[id] ?? outcome
      return ["itemId": id, "type": "system_notice", "name": "agent_role_proposal", "proposal": proposal]
    }
    func schedule(_ id: String, created: Bool) -> [String: Any] {
      var proposal: [String: Any] = ["kind": "schedule", "proposalId": id, "title": "Daily review",
        "prompt": "Summarize open tasks.", "destination": "new_session",
        "rule": ["kind": "daily", "hour": 9, "minute": 0, "timeZone": "UTC"]]
      let outcome = outcomes[id] ?? (created ? "created" : nil)
      proposal["outcome"] = outcome
      if outcome == "created" { proposal["scheduleId"] = "daily-review" }
      return ["itemId": id, "type": "system_notice", "name": "schedule_proposal", "proposal": proposal]
    }
    func edit(_ id: String, outcome: String? = nil) -> [String: Any] {
      var proposal: [String: Any] = ["kind": "schedule_edit", "proposalId": id, "scheduleId": "daily-review",
        "title": "Daily review", "baseActivityId": "created-1",
        "patch": ["title": "Morning review", "prompt": "Summarize open tasks.\nPost in the team chat with owners.",
          "rule": ["kind": "weekdays", "hour": 8, "minute": 30]]]
      proposal["outcome"] = outcomes[id] ?? outcome
      return ["itemId": id, "type": "system_notice", "name": "schedule_edit_proposal", "proposal": proposal]
    }
    let items: [[String: Any]]
    switch scenario {
    case "cards-schedule-edit":
      items = [edit("edit-pending"), edit("edit-applied", outcome: "applied")]
    case "cards-schedule-edit-states":
      items = [edit("edit-stale"), edit("edit-deleted"), edit("edit-teammate")]
    case "cards-notices":
      items = [
        ["itemId": "fork", "type": "system_notice", "name": "session_fork_origin",
         "meta": ["sourceSessionId": "preview-source", "sourceTitle": "Fix the login redirect"]],
        ["itemId": "resume", "type": "system_notice", "name": "resume_from_external_chat_history", "meta": ["truncated": true]],
        ["itemId": "warning", "type": "system_notice", "name": "agent_warning",
         "meta": ["source": "sessionStopTimedOut", "message": "SIGTERM sent; the process is still running."]],
        ["itemId": "future", "type": "system_notice", "name": "future_notice", "meta": ["message": "never shown"]],
        ["itemId": "auth", "type": "system_notice", "name": "chat_failed", "meta": ["reason": "acp_auth_required", "message": "Authentication required"]],
        ["itemId": "setup", "type": "worktree_script", "phase": "setup", "status": "failed",
         "steps": [["command": "pnpm install", "status": "completed", "output": "Done in 2.1s"],
                   ["command": "pnpm build", "status": "failed", "output": "error TS2304: Cannot find name 'x'."]]],
      ]
    case "cards-role-create":
      items = [role("create", fields: ["name": "Reviewer", "description": "Reviews proposed changes.",
        "promptPrefix": "Focus on correctness and clear feedback."])]
    case "cards-role-update":
      items = [role("update", fields: ["name": "Release reviewer", "description": "Reviews release readiness.",
        "promptPrefix": "Check compatibility."], before: ["name": "Reviewer", "description": "Reviews changes.", "promptPrefix": "Check correctness."])]
    case "cards-owner-only":
      items = [role("owner", fields: ["name": "Team reviewer", "description": "Reviews team changes."], owner: "preview-teammate")]
    case "cards-receipts":
      items = [role("saved", fields: ["name": "Reviewer", "description": "Reviews changes."], outcome: "saved"),
        role("dismissed", fields: ["name": "Release helper"], outcome: "dismissed")]
    case "cards-schedules":
      items = [schedule("schedule-pending", created: false), schedule("schedule-created", created: true)]
    case "cards-states":
      items = [role("error", fields: ["name": "Reviewer"]), role("pending", fields: ["name": "Release helper"])]
    case "cards-files":
      items = [
        ["itemId": "report", "type": "file", "file": ["id": "fixture-report", "fileName": "report.pdf", "mimeType": "application/pdf", "sizeBytes": 240_000]],
        ["itemId": "notes", "type": "file", "file": ["id": "fixture-notes", "fileName": "notes.md", "mimeType": "text/markdown", "sizeBytes": 3_000]],
      ]
    case "cards-settled-parent":
      let parentEntries: [[String: Any]] = [
        [
          "id": "settled-user", "role": "user", "status": "completed", "finished": true,
          "timestamp": "2026-12-17T10:00:00Z",
          "items": [["itemId": "text", "type": "text", "text": "Summarize both child reviews and settle them once verified."]],
        ],
        [
          "id": "settled-assistant", "role": "assistant", "status": "completed", "finished": true,
          "startedAt": 1_797_480_192_000, "endedAt": 1_797_480_200_000,
          "items": [
            ["itemId": "reply", "type": "text", "text": "Both child reviews and fixes are verified and merged. I have marked them as settled."],
          ],
        ],
        [
          "id": "settled-pair", "role": "system", "status": "completed", "finished": true,
          "items": [
            [
              "itemId": "pair", "type": "system_notice", "name": "session_settled",
              "meta": [
                "targets": [
                  ["sessionId": "settled-child-1", "title": "Fallback title 1", "settledAt": 1_797_480_200_000, "deferred": false],
                  ["sessionId": "settled-child-2", "title": "Fallback title 2", "settledAt": 1_797_480_200_000, "deferred": false],
                ],
              ],
            ],
          ],
        ],
        [
          "id": "settled-sep-1", "role": "assistant", "status": "completed", "finished": true,
          "items": [
            ["itemId": "note-1", "type": "text", "text": "Queued deferred settle while the lockfile verification turn finishes:"],
          ],
        ],
        [
          "id": "settled-deferred", "role": "system", "status": "completed", "finished": true,
          "items": [
            [
              "itemId": "single-deferred", "type": "system_notice", "name": "session_settled",
              "meta": [
                "targets": [
                  ["sessionId": "settled-child-3", "title": "Verify lockfile consistency", "settledAt": 1_797_480_210_000, "deferred": true],
                ],
              ],
            ],
          ],
        ],
        [
          "id": "settled-sep-2", "role": "assistant", "status": "completed", "finished": true,
          "items": [
            ["itemId": "note-2", "type": "text", "text": "Batch settle across 8 child sessions (merged consecutive system rows, collapsed to 5):"],
          ],
        ],
        [
          "id": "settled-batch-1", "role": "system", "status": "completed", "finished": true,
          "items": [
            [
              "itemId": "b1", "type": "system_notice", "name": "session_settled",
              "meta": [
                "targets": [
                  ["sessionId": "settled-child-1", "title": "Audit PR #2799", "settledAt": 1_797_480_220_000, "deferred": false],
                  ["sessionId": "settled-child-2", "title": "Fix portal test", "settledAt": 1_797_480_220_000, "deferred": false],
                  ["sessionId": "settled-child-3", "title": "Verify lockfile", "settledAt": 1_797_480_220_000, "deferred": false],
                  ["sessionId": "settled-child-4", "title": "Check E2EE Roost sync", "settledAt": 1_797_480_220_000, "deferred": false],
                ],
              ],
            ],
          ],
        ],
        [
          "id": "settled-batch-2", "role": "system", "status": "completed", "finished": true,
          "items": [
            [
              "itemId": "b2", "type": "system_notice", "name": "session_settled",
              "meta": [
                "targets": [
                  ["sessionId": "settled-child-5", "title": "Storybook contrast", "settledAt": 1_797_480_225_000, "deferred": false],
                  ["sessionId": "settled-child-6", "title": "WAL timeout", "settledAt": 1_797_480_225_000, "deferred": false],
                  ["sessionId": "settled-child-7", "title": "Reconnect timers", "settledAt": 1_797_480_225_000, "deferred": false],
                  ["sessionId": "settled-snapshot-only", "title": "Snapshot fallback title for unsynced session", "settledAt": 1_797_480_225_000, "deferred": false],
                ],
              ],
            ],
          ],
        ],
      ]
      let parentObject: [String: Any] = ["v": 1, "status": "live", "revision": revision, "entries": parentEntries]
      return String(decoding: try! JSONSerialization.data(withJSONObject: parentObject), as: UTF8.self)
    case "cards-settled-child":
      let childEntries: [[String: Any]] = [
        [
          "id": "child-reply", "role": "assistant", "status": "completed", "finished": true,
          "startedAt": 1_797_480_176_000, "endedAt": 1_797_480_200_000,
          "items": [
            ["itemId": "reply", "type": "text", "text": "Completed the security and fault isolation audit for PR #2799: fixed 1 leaked subscription handle during teardown and added regression coverage."],
          ],
        ],
        [
          "id": "child-settled-short", "role": "system", "status": "completed", "finished": true,
          "items": [
            [
              "itemId": "n1", "type": "system_notice", "name": "session_settled",
              "meta": [
                "targets": [["sessionId": Self.sessionId, "settledAt": 1_797_480_200_000, "deferred": false]],
                "sourceSession": ["sessionId": "settled-parent-short", "title": "Fallback parent title"],
              ],
            ],
          ],
        ],
        [
          "id": "child-settled-long", "role": "system", "status": "completed", "finished": true,
          "items": [
            [
              "itemId": "n2", "type": "system_notice", "name": "session_settled",
              "meta": [
                "targets": [["sessionId": Self.sessionId, "settledAt": 1_797_480_210_000, "deferred": false]],
                "sourceSession": ["sessionId": "settled-parent-long", "title": "Very long fallback parent title"],
              ],
            ],
          ],
        ],
        [
          "id": "child-settled-self", "role": "system", "status": "completed", "finished": true,
          "items": [
            [
              "itemId": "n3", "type": "system_notice", "name": "session_settled",
              "meta": [
                "targets": [["sessionId": Self.sessionId, "settledAt": 1_797_480_220_000, "deferred": false]],
              ],
            ],
          ],
        ],
      ]
      let childObject: [String: Any] = ["v": 1, "status": "live", "revision": revision, "entries": childEntries]
      return String(decoding: try! JSONSerialization.data(withJSONObject: childObject), as: UTF8.self)
    default: preconditionFailure("Unknown card review scenario: \(scenario)")
    }
    let object: [String: Any] = ["v": 1, "status": "live", "revision": revision, "entries": [
      ["id": "preview-answer", "role": "assistant", "status": "completed", "finished": true,
       "endedAt": 1_793_268_064_000, "items": items],
    ]]
    return String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
  }

  nonisolated static func envelope(
    status: String, revision: Int, reply: String, tools: Bool = false, reportsHistorySync: Bool = false
  ) -> String? {
    var object: [String: Any] = [
      "v": 1, "status": status, "revision": revision,
      "preview": ["label": "localhost:5173", "active": true],
      "entries": [
        [
          "id": "preview-user", "role": "user", "status": "completed", "finished": true, "timestamp": "2026-10-29T10:00:00Z",
          "items": [["itemId": "text", "type": "text", "text": "Show the native session page"]],
        ],
        [
          "id": "preview-answer", "role": "assistant", "status": "completed", "finished": true, "endedAt": 1_793_268_064_000,
          "modelInfo": ["name": "Native fixture model", "thoughtLevel": "High"],
          "items": [
            ["itemId": "edit", "rev": 1, "hasDetail": true, "type": "tool_call", "kind": "edit", "status": "completed", "title": "Edit", "path": "src/App.tsx",
             "added": 3, "removed": 1],
            ["itemId": "task", "type": "subagent_task", "taskId": "native-task", "status": "completed",
             "actor": "test-runner", "description": "Verify the native session", "summary": "Native task summary: all checks passed."],
            ["itemId": "reply", "type": "text", "text": reply],
          ],
        ],
      ],
    ]
    if reportsHistorySync { object["historySync"] = ["source": "streams", "phase": "syncing"] }
    if tools {
      var entries = object["entries"] as! [[String: Any]]
      entries[1]["items"] = [
        ["itemId": "intro", "type": "text", "text": "I'll update the session branch name first."],
        ["itemId": "command", "type": "tool_call", "kind": "execute", "status": "completed", "hasDetail": true,
         "title": "git branch -m session/example fix/keep-tool-calls-after-prose-and-display-one-line\nprintf 'ready'"],
        ["itemId": "answer", "type": "text", "text": "Hi! What would you like to work on?"],
      ]
      object["entries"] = entries
    }
    return (try? JSONSerialization.data(withJSONObject: object)).map { String(decoding: $0, as: UTF8.self) }
  }
}
