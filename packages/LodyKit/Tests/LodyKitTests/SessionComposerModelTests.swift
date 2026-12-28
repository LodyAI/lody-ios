import Foundation
import LodyCore
import LodyDesignSystem
import UIKit
import XCTest
@testable import LodyKit

/// The conversation composer's run config when the computer's creation options arrive late: the
/// runtime can answer before the computer's stream caught up, listing no capability for it.
@MainActor
final class SessionComposerModelTests: XCTestCase {
  func testNewChatSelectsSleepingCloudBeforeAgentSyncAndTargetsItOnFirstSend() throws {
    var form = CreateSessionForm(userId: "user", workspaceId: "workspace", machineIds: ["offline-pc"])
    var base = CreationOptions(availability: "offline", sessionId: "new", agents: [], capabilities: [])
    base.cloudMachineNames = ["m1": "Sleeping cloud"]
    form.applyOptions(base)
    let picker = try XCTUnwrap(CreateSessionContext.panel(form).cards.first { $0.id == "machine" })
    XCTAssertEqual(picker.options.first { $0.id == "m1" }?.disabled, false)
    XCTAssertEqual(picker.options.first { $0.id == "offline-pc" }?.disabled, true)
    form.selectMachine("m1")
    XCTAssertNil(form.current.unavailableMessage)
    XCTAssertFalse(form.canSend)
    form.applyOptions(base.includingCloudAgents(from: complete, machines: ["m1"]))
    XCTAssertTrue(form.canSend)
    let draft = try XCTUnwrap(form.draft(sessionId: "new"))
    let record = try XCTUnwrap(CreateDraftRecord(draft: draft, payload: ["text": "hello"]).record)
    let creation = try XCTUnwrap(record.creation)
    XCTAssertEqual(DataRuntime.scope(creation)?["machineId"] as? String, "m1")
    XCTAssertEqual(record.session["machineId"]?.string, "m1")
  }

  private struct Unready: Error {}

  private final class Options {
    var replies: [Result<CreationOptions, Error>] = []
    var reads = 0
  }

  private let session = SessionItem(id: "s1", agentConfigId: "a1", machineId: "m1", cliType: "builtin", agentType: "codex")
  private let complete = CreationOptions(
    sessionId: "s1",
    agents: [CreationAgent(id: "a1", name: "Codex", machineId: "m1", machineName: "Mac", cliType: "builtin", agentType: "codex")],
    capabilities: [Capability(
      machineId: "m1", agentConfigId: "a1", cliType: "builtin", agentType: "codex",
      models: [CapabilityChoice(id: "gpt", name: "GPT")], reasoningEfforts: ["gpt": ["low", "high"]])])
  private var caughtUpLate: CreationOptions { CreationOptions(sessionId: "s1", agents: complete.agents, capabilities: []) }

  private func model(_ options: Options, probes: Probes? = nil, configNames: [String: String] = [:]) -> SessionComposerModel {
    SessionComposerModel(choice: nil, service: SessionComposerService(
      options: { _, _ in
        options.reads += 1
        return try options.replies.removeFirst().get()
      },
      tier: { _, _ in nil },
      roles: { _ in [] },
      probe: { _, _, configId in probes?.configs.append(configId) },
      configName: { _, configId in configNames[configId] }))
  }

  private final class Probes {
    var configs: [String] = []
  }

  private let custom = SessionItem(
    id: "s2", agentConfigId: "c1", machineId: "m1", cliType: "custom", agentType: "custom-8c130ff1-9d74-4f46-a79b-6a1f0e2d3c4b")

  private func agentTitle(_ model: SessionComposerModel) -> String? {
    model.runConfig.first { $0.id == "agent" }?.title
  }

  /// The run-config rows the computer's options decide (the Role row follows the Roles list).
  private func rows(_ model: SessionComposerModel) -> [String] {
    model.runConfig.map(\.id).filter { $0 != "role" }
  }

  /// Runs an action and waits for the options read it started.
  private func settle(_ model: SessionComposerModel, _ action: () -> Void) async {
    action()
    await model.capabilityTask?.value
  }

  func testOptionsWithoutTheComputersCapabilityAreReadAgainWhenTheyChange() async {
    let options = Options()
    options.replies = [.success(caughtUpLate), .success(complete)]
    let model = model(options)
    await settle(model) { model.load(workspaceId: "w1", projectId: nil, session: session) }
    XCTAssertNil(model.capability)
    XCTAssertEqual(rows(model), ["agent"], "without a capability the sheet has only the locked agent")

    // Renders of the same conversation do not re-read; changed options do.
    model.load(workspaceId: "w1", projectId: nil, session: session)
    XCTAssertEqual(options.reads, 1)
    await settle(model) { model.optionsChanged() }
    XCTAssertEqual(options.reads, 2)
    XCTAssertEqual(rows(model), ["agent", "model"])
    XCTAssertEqual(model.runConfig.first { $0.id == "agent" }?.title, "Codex")

    // Once complete, further option changes leave the conversation alone.
    model.optionsChanged()
    model.load(workspaceId: "w1", projectId: nil, session: session)
    XCTAssertEqual(options.reads, 2)
  }

  func testAFailedReadWaitsForChangedOptionsAndRetriesKeepTheCapability() async {
    let options = Options()
    options.replies = [.failure(Unready()), .success(CreationOptions(sessionId: "s1", agents: [], capabilities: complete.capabilities)), .failure(Unready())]
    let model = model(options)
    await settle(model) { model.load(workspaceId: "w1", projectId: nil, session: session) }
    XCTAssertNil(model.capability)
    // A failed read is not retried by every render (that re-read in a loop while the runtime started).
    model.load(workspaceId: "w1", projectId: nil, session: session)
    XCTAssertEqual(options.reads, 1)

    // The computer is offline: its capability is listed, its agent is not, so it reads again.
    await settle(model) { model.optionsChanged() }
    XCTAssertEqual(rows(model), ["agent", "model"])
    XCTAssertNil(model.agentName)

    await settle(model) { model.optionsChanged() }
    XCTAssertEqual(options.reads, 3)
    XCTAssertEqual(rows(model), ["agent", "model"], "a failed retry keeps the capability it had")

    // A retry while the computer's stream imports updates lists neither; what was found stays.
    options.replies.append(.success(CreationOptions(sessionId: "s1", agents: [], capabilities: [])))
    await settle(model) { model.optionsChanged() }
    XCTAssertEqual(options.reads, 4)
    XCTAssertEqual(rows(model), ["agent", "model"], "a retry missing the computer keeps its capability")
  }

  func testACustomAgentShowsItsConfiguredNameNeverItsInternalType() async {
    let options = Options()
    // The computer is offline: the options list neither its agent nor a capability.
    options.replies = [.success(CreationOptions(sessionId: "s2", agents: [], capabilities: []))]
    let named = model(options, configNames: ["c1": "Cursor yolo"])
    await settle(named) { named.load(workspaceId: "w1", projectId: nil, session: custom) }
    XCTAssertEqual(agentTitle(named), "Cursor yolo")
    XCTAssertTrue(named.optionsJSON.contains("Cursor yolo"), "the collapsed mark names it too")

    options.replies = [.failure(Unready())]
    let unknown = model(options)
    await settle(unknown) { unknown.load(workspaceId: "w1", projectId: nil, session: custom) }
    let title = agentTitle(unknown) ?? ""
    XCTAssertFalse(title.isEmpty)
    XCTAssertFalse(title.contains("custom-"), "the agent type is an internal slug, not a name")
    XCTAssertFalse(unknown.optionsJSON.contains("custom-8c130ff1"))
  }

  func testAnOnlineAgentWithoutACapabilityIsProbedOnceAndItsAnswerLoadsTheOptions() async {
    let options = Options(), probes = Probes()
    let agent = CreationAgent(id: "c1", name: "Cursor yolo", machineId: "m1", machineName: "Mac", cliType: "custom", agentType: custom.agentType)
    let unprobed = CreationOptions(sessionId: "s2", agents: [agent], capabilities: [])
    let probed = CreationOptions(sessionId: "s2", agents: [agent], capabilities: [Capability(
      machineId: "m1", agentConfigId: "c1", cliType: "custom", agentType: custom.agentType,
      models: [CapabilityChoice(id: "auto", name: "Auto")], reasoningEfforts: [:])])
    options.replies = [.success(unprobed), .success(unprobed), .success(probed)]
    let model = model(options, probes: probes)
    await settle(model) { model.load(workspaceId: "w1", projectId: nil, session: custom) }
    await model.probeTask?.value
    XCTAssertEqual(probes.configs, ["c1"])
    XCTAssertEqual(agentTitle(model), "Cursor yolo")
    XCTAssertEqual(rows(model), ["agent"])

    // A change before the probe answers does not probe again.
    await settle(model) { model.optionsChanged() }
    XCTAssertEqual(probes.configs, ["c1"])

    await settle(model) { model.optionsChanged() }
    XCTAssertEqual(rows(model), ["agent", "model"])
    XCTAssertEqual(probes.configs, ["c1"])
  }

  @MainActor
  private final class Signal {
    private var count = 0
    private var waiter: CheckedContinuation<Void, Never>?

    func fire() {
      if let waiter {
        self.waiter = nil
        waiter.resume()
      } else {
        count += 1
      }
    }

    func wait() async {
      if count > 0 {
        count -= 1
        return
      }
      await withCheckedContinuation { continuation in
        waiter = continuation
      }
    }
  }

  func testCreateRunConfigSheetDismissesCleanlyAndNeverCollapsesWhenMachineGoesOffline() async {
    UIView.setAnimationsEnabled(false)
    defer { UIView.setAnimationsEnabled(true) }

    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
    let input = LodyComposerView(frame: .zero)
    let controller = CreateSessionController(composer: input.composer, host: input)
    controller.form = CreateSessionForm(
      userId: "u1",
      workspaceId: "w1",
      projects: [CreateProject(id: "github:LodyAI/Lody", machineId: "", name: "LodyAI/Lody")],
      machineNames: ["m1": "Mac Studio"],
      machineOs: ["m1": "darwin"]
    )
    controller.form.open(projectId: "github:LodyAI/Lody", context: nil)
    controller.form.applyBranches(CreateBranches(names: ["main"], defaultBranch: "main"))

    let selectionSignal = Signal()
    let liveGate = Signal()
    var liveReply: CheckedContinuation<CreationOptions, Error>?
    var nextOptions: CreationOptions?
    var presentedSheet: CreateRunConfigSheetController?

    controller.presentSheet = { viewController, _ in
      guard let sheet = viewController as? CreateRunConfigSheetController else { return }
      presentedSheet = sheet
      sheet.onDismissed = {
        if presentedSheet === sheet { presentedSheet = nil }
      }
    }
    controller.onSelection = { _ in selectionSignal.fire() }
    controller.loadCachedOptions = { [complete] in complete }
    controller.loadOptions = {
      if let nextOptions { return nextOptions }
      return try await withCheckedThrowingContinuation { continuation in
        liveReply = continuation
        liveGate.fire()
      }
    }

    window.rootViewController = UINavigationController(rootViewController: controller)
    window.makeKeyAndVisible()
    controller.loadViewIfNeeded()
    window.layoutIfNeeded()

    await selectionSignal.wait()
    await liveGate.wait()

    input.composer.onRunConfig?()
    guard let sheet = presentedSheet else {
      return XCTFail("Expected CreateRunConfigSheetController to be presented from cached options")
    }
    XCTAssertTrue(controller.runConfigSheet === sheet)
    sheet.loadViewIfNeeded()
    sheet.view.frame = CGRect(x: 0, y: 0, width: 393, height: 420)
    sheet.view.layoutIfNeeded()
    XCTAssertEqual(sheet.view.backgroundColor, LodyUIColor.bgBase)
    XCTAssertEqual(sheet.state.runConfig.map(\.id), ["agent", "model"])

    // Live options arrive with the selected computer offline while the sheet is open.
    let offline = CreationOptions(availability: "offline", sessionId: "s-offline", agents: [], capabilities: [])
    liveReply?.resume(returning: offline)
    liveReply = nil
    await selectionSignal.wait()

    XCTAssertTrue(sheet.isDismissPending, "Offline options must mark the presented run-config sheet for dismissal")
    XCTAssertEqual(
      sheet.state.runConfig.map(\.id),
      ["agent", "model"],
      "The dismissing sheet keeps its last rows rather than blanking out mid-transition"
    )
    XCTAssertFalse(controller.form.canSend)
    XCTAssertNotNil(controller.form.current.unavailableMessage)
    XCTAssertNil(controller.runConfigSheet)
    XCTAssertNil(presentedSheet, "The run-config sheet must dismiss when no rows remain")

    // Tapping run-config while the selected computer remains offline must not open an empty sheet.
    input.composer.onRunConfig?()
    XCTAssertNil(controller.runConfigSheet)
    XCTAssertNil(presentedSheet)

    // Defense-in-depth: even if a sheet's state is emptied directly, its scroll surface stays full-width
    // and its detent height stays above the minimum floor rather than collapsing to a narrow title pill.
    let standaloneWindow = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 320))
    let standaloneState = CreatePanelState()
    standaloneState.runConfig = [CreatePicker(id: "agent", glyph: .lody(.agent), title: "Codex")]
    let standalone = CreateRunConfigSheetController(state: standaloneState)
    standaloneWindow.rootViewController = standalone
    standaloneWindow.makeKeyAndVisible()
    standaloneWindow.layoutIfNeeded()
    standaloneState.runConfig = []
    standaloneState.recents = []
    standalone.view.setNeedsLayout()
    standaloneWindow.layoutIfNeeded()
    let scrollViews = Self.descendantScrollViews(in: standalone.view)
    XCTAssertFalse(scrollViews.isEmpty)
    for scrollView in scrollViews {
      XCTAssertEqual(scrollView.bounds.width, 393, accuracy: 1, "Empty run-config ScrollView must never shrink horizontally to title width")
    }
    XCTAssertGreaterThanOrEqual(standalone.contentHeight, CreateRunConfigSheetController.minimumDetentHeight)
    standaloneWindow.isHidden = true

    // When the computer comes back online, run configuration can be opened again cleanly.
    nextOptions = complete
    controller.load(background: true)
    await selectionSignal.wait()
    XCTAssertTrue(controller.form.canSend)
    input.composer.onRunConfig?()
    guard let reopened = presentedSheet else {
      return XCTFail("Expected run-config sheet to reopen once the computer is online again")
    }
    XCTAssertTrue(controller.runConfigSheet === reopened)
    reopened.dismissCleanly(animated: false)
    XCTAssertNil(presentedSheet)
    window.isHidden = true
  }

  private func descendantScrollViews(in root: UIView) -> [UIScrollView] {
    Self.descendantScrollViews(in: root)
  }

  private func roleItem(
    _ id: String,
    _ name: String,
    state: RuntimeContract.AgentRoleItemTargetsItemState = .configured
  ) -> RuntimeContract.AgentRoleItem {
    RuntimeContract.AgentRoleItem(
      id: id,
      ownerUserId: "u1",
      visibility: .workspace,
      name: name,
      description: "",
      promptPrefix: "",
      emoji: "🧪",
      revision: 1,
      updatedAt: 1,
      targets: [
        RuntimeContract.AgentRoleItemTargetsItem(
          machineId: "m1",
          agentConfigId: "a1",
          runConfig: .init(modelId: "gpt"),
          machineName: "Mac",
          agentName: "Codex",
          state: state
        ),
      ]
    )
  }

  func testCreateSessionRestoresCachedRolesAndRetriesFailedRoleReadWithoutHidingSend() async {
    UIView.setAnimationsEnabled(false)
    defer { UIView.setAnimationsEnabled(true) }

    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
    let input = LodyComposerView(frame: .zero)
    let controller = CreateSessionController(composer: input.composer, host: input)
    controller.form = CreateSessionForm(
      userId: "u1",
      workspaceId: "w1",
      projects: [],
      machineNames: ["m1": "Mac"],
      machineOs: ["m1": "darwin"]
    )
    controller.form.open(projectId: nil, context: "chat")

    let cachedRole = roleItem("r-cached", "Cached Reviewer")
    let liveRole = roleItem("r-live", "Live Reviewer")
    var roleAttempts = 0
    var roleReplies: [Result<[RuntimeContract.AgentRoleItem], Error>] = [
      .failure(Unready()),
      .success([liveRole]),
      .failure(Unready()),
    ]
    var presentedSheet: CreateRunConfigSheetController?
    controller.presentSheet = { viewController, _ in
      guard let sheet = viewController as? CreateRunConfigSheetController else { return }
      presentedSheet = sheet
    }
    controller.loadCachedOptions = { [complete] in complete }
    controller.loadOptions = { [complete] in complete }
    controller.loadCachedRoles = { [cachedRole] in [cachedRole] }
    controller.loadRoles = {
      roleAttempts += 1
      return try roleReplies.removeFirst().get()
    }

    window.rootViewController = UINavigationController(rootViewController: controller)
    window.makeKeyAndVisible()
    controller.loadViewIfNeeded()
    window.layoutIfNeeded()
    await controller.rolesTask?.value

    let noneLabel = String(localized: "create.role.none", bundle: .lody)
    // First live read failed while runtime started: cached Role row still renders immediately.
    XCTAssertFalse(controller.rolesLoaded)
    XCTAssertEqual(roleAttempts, 1)
    input.composer.onRunConfig?()
    guard let sheet = presentedSheet else {
      return XCTFail("Expected CreateRunConfigSheetController to present with cached Role row")
    }
    XCTAssertEqual(sheet.state.runConfig.map(\.id), ["role", "agent", "model"])
    XCTAssertEqual(sheet.state.runConfig.first?.options.map(\.title), [noneLabel, "Cached Reviewer"])

    // Runtime turns live: retrying loadAgentRoles replaces cached rows with live rows in the open sheet.
    controller.loadAgentRoles()
    await controller.rolesTask?.value
    XCTAssertTrue(controller.rolesLoaded)
    XCTAssertEqual(roleAttempts, 2)
    XCTAssertEqual(sheet.state.runConfig.first?.options.map(\.title), [noneLabel, "Live Reviewer"])

    // A later transient failure on `agentRolesChanged` keeps the last loaded Role list.
    controller.loadAgentRoles()
    await controller.rolesTask?.value
    XCTAssertEqual(roleAttempts, 3)
    XCTAssertEqual(sheet.state.runConfig.first?.options.map(\.title), [noneLabel, "Live Reviewer"])

    sheet.dismissCleanly(animated: false)
    window.isHidden = true
  }

  func testSessionComposerRetriesUnloadedRolesOnOptionsAndRolesEventsAndKeepsLoadedList() async {
    let noneLabel = String(localized: "create.role.none", bundle: .lody)
    let options = Options()
    options.replies = [.success(complete), .success(complete)]
    let cachedRole = roleItem("r-cached", "Cached Reviewer")
    let liveRole = roleItem("r-live", "Live Reviewer")
    var roleReads = 0
    var roleReplies: [Result<[RuntimeContract.AgentRoleItem], Error>] = [
      .failure(Unready()),
      .success([liveRole]),
      .failure(Unready()),
    ]
    let composer = SessionComposerModel(choice: nil, service: SessionComposerService(
      options: { _, _ in
        options.reads += 1
        return try options.replies.removeFirst().get()
      },
      tier: { _, _ in nil },
      cachedRoles: { _ in [cachedRole] },
      roles: { _ in
        roleReads += 1
        return try roleReplies.removeFirst().get()
      }
    ))

    await settle(composer) { composer.load(workspaceId: "w1", projectId: nil, session: session) }
    await composer.rolesTask?.value
    XCTAssertEqual(roleReads, 1)
    XCTAssertEqual(composer.runConfig.first?.id, "role", "Cached Roles keep the Role row visible while live read is unready")
    XCTAssertEqual(composer.runConfig.first?.options.map(\.title), [noneLabel, "Cached Reviewer"])

    // Ordinary renders do not loop failed Role reads; `optionsChanged` (runtime live) retries an unloaded Role list
    // even when capability/agent options were already complete.
    composer.load(workspaceId: "w1", projectId: nil, session: session)
    XCTAssertEqual(roleReads, 1)
    composer.optionsChanged()
    await composer.rolesTask?.value
    XCTAssertEqual(roleReads, 2)
    XCTAssertEqual(composer.runConfig.first?.options.map(\.title), [noneLabel, "Live Reviewer"])

    // Once loaded, routine live `optionsChanged()` stops re-reading Roles, while explicit
    // `optionsChanged(refreshRoles: true)` (creationOptionsChanged) and `rolesChanged` refresh.
    composer.optionsChanged()
    await composer.rolesTask?.value
    XCTAssertEqual(roleReads, 2)
    composer.rolesChanged()
    await composer.rolesTask?.value
    XCTAssertEqual(roleReads, 3)
    XCTAssertEqual(composer.runConfig.first?.options.map(\.title), [noneLabel, "Live Reviewer"])
  }

  func testSessionComposerRefreshesUnavailableRoleStateWhenMachineOptionsCatchUp() async {
    let options = Options()
    options.replies = [.success(caughtUpLate), .success(complete)]
    let staleRole = roleItem("r1", "Steward", state: .machineUnavailable)
    let readyRole = roleItem("r1", "Steward", state: .configured)
    var roleReads = 0
    var roleReplies: [Result<[RuntimeContract.AgentRoleItem], Error>] = [
      .success([staleRole]),
      .success([readyRole]),
    ]
    let composer = SessionComposerModel(choice: nil, service: SessionComposerService(
      options: { _, _ in
        options.reads += 1
        return try options.replies.removeFirst().get()
      },
      tier: { _, _ in nil },
      roles: { _ in
        roleReads += 1
        return try roleReplies.removeFirst().get()
      }
    ))

    await settle(composer) { composer.load(workspaceId: "w1", projectId: nil, session: session) }
    await composer.rolesTask?.value
    XCTAssertEqual(roleReads, 1)
    XCTAssertEqual(composer.roleItems.first?.unavailable, "create.role.unavailable.machine")
    XCTAssertEqual(composer.runConfig.first?.options.last?.disabled, true)

    // Machine stream finishes catching up: creationOptionsChanged refreshes both options and Roles
    // even though the initial Roles read already succeeded.
    await settle(composer) { composer.optionsChanged(refreshRoles: true) }
    await composer.rolesTask?.value
    XCTAssertEqual(roleReads, 2)
    XCTAssertNil(composer.roleItems.first?.unavailable)
    XCTAssertEqual(composer.runConfig.first?.options.last?.disabled, false)

    composer.selectRole("r1")
    XCTAssertEqual(composer.activeRole?.role.id, "r1")
    XCTAssertEqual(composer.active.modelId, "gpt")
  }

  func testMcpSelectionResolvesProjectDefaultsOverridesAndPersistedSelections() async {
    let catalog = RuntimeContract.McpCatalogResult(
      servers: [
        .init(id: "docs", name: "Docs", transport: .http, description: "Docs API", connectionSummary: "https://example.invalid/mcp", enabledByDefault: true),
        .init(id: "local", name: "Local", transport: .stdio, description: nil, connectionSummary: "npx -y @acme/mcp", enabledByDefault: false),
        .init(id: "bare", name: "Bare", transport: .http, description: nil, connectionSummary: nil, enabledByDefault: false),
      ],
      projectDefaults: [
        "github:lodyai/lody": ["local"],
        "m1:local:p1": [],
      ],
      synced: true
    )

    // New conversation inherits workspace defaults without a project override, or project overrides (including []).
    XCTAssertEqual(SessionMcpLogic.effectiveDefaults(catalog: catalog, projectId: nil), ["docs"])
    XCTAssertEqual(SessionMcpLogic.effectiveDefaults(catalog: catalog, projectId: "github:LodyAI/Lody"), ["local"])
    XCTAssertEqual(SessionMcpLogic.effectiveDefaults(catalog: catalog, projectId: "m1:local:p1"), [])
    XCTAssertEqual(SessionMcpLogic.effectiveDefaults(catalog: catalog, projectId: "group:1234"), ["docs"])

    // Detail formatting matches Web: description (non-mono), connectionSummary (mono), then transport label (mono).
    let docsDetail = SessionMcpLogic.detail(for: catalog.servers[0])
    XCTAssertEqual(docsDetail.text, "Docs API")
    XCTAssertFalse(docsDetail.monospaced)
    let localDetail = SessionMcpLogic.detail(for: catalog.servers[1])
    XCTAssertEqual(localDetail.text, "npx -y @acme/mcp")
    XCTAssertTrue(localDetail.monospaced)
    let bareDetail = SessionMcpLogic.detail(for: catalog.servers[2])
    XCTAssertEqual(bareDetail.text, "Streamable HTTP")
    XCTAssertTrue(bareDetail.monospaced)

    // CreateSessionForm scopes manual MCP edits to the target project and includes mcpServerIds on the draft.
    var form = CreateSessionForm(
      userId: "u1",
      workspaceId: "w1",
      projects: [
        CreateProject(id: "github:LodyAI/Lody", machineId: "", name: "LodyAI/Lody"),
        CreateProject(id: "m1:local:p1", machineId: "m1", name: "Local"),
      ]
    )
    form.mcpCatalog = catalog
    form.open(projectId: "github:LodyAI/Lody", context: nil)
    form.applyOptions(complete)
    form.applyBranches(CreateBranches(names: ["main"], defaultBranch: "main"))
    XCTAssertEqual(form.selectedMcpIds, ["local"])
    form.setSelectedMcpIds(["docs", "local"])
    XCTAssertEqual(form.draft(sessionId: "s1")?.mcpServerIds, ["docs", "local"])

    // Switching project resets the manual override and adopts the new project's defaults ([] disables all).
    form.selectProject(form.projects[1])
    XCTAssertEqual(form.selectedMcpIds, [])
    XCTAssertEqual(form.draft(sessionId: "s1")?.mcpServerIds, [])

    // Existing session retains persisted selection (including []) and drops local edits when a newer turn lands.
    let options = Options()
    options.replies = [.success(complete)]
    let composer = SessionComposerModel(choice: nil, service: SessionComposerService(
      options: { _, _ in try options.replies.removeFirst().get() },
      tier: { _, _ in nil },
      roles: { _ in [] },
      mcpCatalog: { _ in catalog }
    ))
    composer.load(workspaceId: "w1", projectId: nil, session: session, isDraftTab: false)
    await composer.mcpTask?.value
    composer.hydrate(pending: nil, ready: true, snapshot: nil, role: nil, mcpServerIds: [])
    XCTAssertEqual(composer.selectedMcpIds, [], "existing session with [] must not adopt workspace defaults")
    composer.setSelectedMcpIds(["local"])
    XCTAssertEqual(composer.selectedMcpIds, ["local"])
    XCTAssertEqual(composer.sendMcpServerIds, ["local"])
    XCTAssertEqual(composer.mcpState(disabled: false)?.existingSession, true)

    // A newer persisted turn resets the local override to the new persisted selection.
    composer.hydrate(pending: nil, ready: true, snapshot: nil, role: nil, mcpServerIds: ["docs"])
    XCTAssertEqual(composer.selectedMcpIds, ["docs"])
    XCTAssertEqual(composer.sendMcpServerIds, ["docs"])
  }

  func testComposerFollowsLatestRemoteTurnsAndDropsUnsentOverrideWhenNewerTurnLands() async {
    let options = Options()
    let rich = CreationOptions(
      sessionId: "s1",
      agents: complete.agents,
      capabilities: [Capability(
        machineId: "m1", agentConfigId: "a1", cliType: "builtin", agentType: "codex",
        models: [CapabilityChoice(id: "gpt", name: "GPT"), CapabilityChoice(id: "mini", name: "Mini")],
        modes: [CapabilityChoice(id: "agent-auto-review", name: "Auto"), CapabilityChoice(id: "agent-full-access", name: "Full")],
        reasoningEfforts: ["gpt": ["low", "high"], "mini": ["low"]],
        reasoningEffortConfigId: "thinking",
        configOptions: [ConfigOption(
          id: "thinking", name: "Thinking", category: "thought_level", type: "select", currentValue: .string("low"),
          options: [CapabilityChoice(id: "low", name: "Low"), CapabilityChoice(id: "high", name: "High")])])])
    options.replies = [.success(rich)]
    let composer = model(options)
    await settle(composer) { composer.load(workspaceId: "w1", projectId: nil, session: session) }

    // First remote turn uses custom `thinking` option key and `agent-auto-review`.
    composer.hydrate(
      pending: nil, ready: true,
      snapshot: ModelChoice(modelId: "gpt", modeId: "agent-auto-review", configOptionValues: ["thinking": .string("high")]),
      role: nil, turnKey: "turn:t1")
    XCTAssertEqual(composer.active.modelId, "gpt")
    XCTAssertEqual(CreateLogic.chosenEffort(composer.capability, composer.active), "high")
    XCTAssertTrue(composer.sendChoice.isEmpty, "untouched composer delegates inheritance to sendTurn")

    // Another client sends a second turn switching model and mode: iOS follows immediately.
    composer.hydrate(
      pending: nil, ready: true,
      snapshot: ModelChoice(modelId: "mini", effort: "low", modeId: "agent-full-access"),
      role: nil, turnKey: "turn:t2")
    XCTAssertEqual(composer.active.modelId, "mini")
    XCTAssertEqual(composer.active.modeId, "agent-full-access")

    // Local unsent edit holds across streaming frames of the same turn, then yields to a newer turn.
    composer.pick("model", "gpt")
    composer.pick("effort", "high")
    XCTAssertEqual(composer.active.modelId, "gpt")
    XCTAssertEqual(composer.sendChoice["modelId"], .string("gpt"))
    XCTAssertEqual(composer.sendChoice["effort"], .string("high"))
    composer.hydrate(
      pending: nil, ready: true,
      snapshot: ModelChoice(modelId: "mini", effort: "low", modeId: "agent-full-access"),
      role: nil, turnKey: "turn:t2")
    XCTAssertEqual(composer.active.modelId, "gpt", "same-turn streaming frame preserves unsent edit")

    composer.hydrate(
      pending: nil, ready: true,
      snapshot: ModelChoice(modelId: "mini", effort: "low", modeId: "agent-auto-review"),
      role: nil, turnKey: "turn:t3")
    XCTAssertEqual(composer.active.modelId, "mini", "a newly sent turn becomes the authority")
    XCTAssertEqual(composer.active.modeId, "agent-auto-review")
    XCTAssertTrue(composer.sendChoice.isEmpty)
  }

  func testDurableRoleStaysActiveWhenSnapshotStoresCustomThoughtLevelInConfigOptionValues() async {
    let antigravitySession = SessionItem(
      id: "s-ag", agentConfigId: "ag1", machineId: "m1", cliType: "builtin", agentType: "antigravity"
    )
    let options = Options()
    options.replies = [.success(CreationOptions(
      sessionId: "s-ag",
      agents: [CreationAgent(id: "ag1", name: "Antigravity", machineId: "m1", machineName: "Mac", cliType: "builtin", agentType: "antigravity")],
      capabilities: [Capability(
        machineId: "m1", agentConfigId: "ag1", cliType: "builtin", agentType: "antigravity",
        models: [CapabilityChoice(id: "gemini", name: "Gemini")],
        modes: [CapabilityChoice(id: "auto", name: "Auto")],
        reasoningEfforts: ["gemini": ["low", "high", "xhigh"]],
        reasoningEffortConfigId: "thought_level",
        configOptions: [ConfigOption(
          id: "thought_level", name: "Thinking", category: "thought_level", type: "select",
          currentValue: .string("high"),
          options: [
            CapabilityChoice(id: "low", name: "Low"),
            CapabilityChoice(id: "high", name: "High"),
            CapabilityChoice(id: "xhigh", name: "Extra"),
          ]
        )]
      )]
    ))]
    let leader = RuntimeContract.AgentRoleItem(
      id: "leader", ownerUserId: "u1", visibility: .private, name: "Leader", description: "",
      promptPrefix: "Lead.", emoji: nil, revision: 1, updatedAt: 1,
      targets: [.init(
        machineId: "m1", agentConfigId: "ag1",
        runConfig: .init(modelId: "gemini", modeId: "auto", configOptionValues: ["thought_level": .string("xhigh")]),
        machineName: "Mac", agentName: "Antigravity", state: .configured
      )]
    )
    let composer = SessionComposerModel(choice: nil, service: SessionComposerService(
      options: { _, _ in try options.replies.removeFirst().get() },
      tier: { _, _ in nil },
      roles: { _ in [leader] }
    ))
    await settle(composer) { composer.load(workspaceId: "w1", projectId: nil, session: antigravitySession) }
    await composer.rolesTask?.value

    // Hydrated snapshot from cloud-runtime leaves custom thought_level in configOptionValues with effort == nil.
    composer.hydrate(
      pending: nil, ready: true,
      snapshot: ModelChoice(modelId: "gemini", modeId: "auto", configOptionValues: ["thought_level": .string("xhigh")]),
      role: .some("leader"),
      turnKey: "turn:t1"
    )
    XCTAssertEqual(composer.activeRole?.role.id, "leader")
    XCTAssertEqual(composer.sendRole, .string("leader"))
    XCTAssertEqual(CreateLogic.chosenEffort(composer.capability, composer.active), "xhigh")

    // Changing effort away from the pinned custom thought_level detaches the Role and sends explicit null.
    composer.pick("effort", "high")
    XCTAssertNil(composer.activeRole)
    XCTAssertEqual(composer.sendRole, .null)
  }

  func testCreateSessionHidesFailureWarningAndAutoRetriesWithoutPollingOnceLive() async {
    UIView.setAnimationsEnabled(false)
    defer { UIView.setAnimationsEnabled(true) }

    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
    let input = LodyComposerView(frame: .zero)
    let controller = CreateSessionController(composer: input.composer, host: input)
    controller.retryDelays = [.milliseconds(15), .milliseconds(15), .milliseconds(15)]
    controller.form = CreateSessionForm(
      userId: "u1",
      workspaceId: "w1",
      projects: [CreateProject(id: "m1:local:p1", machineId: "m1", name: "App", rootPath: "/app")],
      machineNames: ["m1": "Mac"],
      machineOs: ["m1": "darwin"]
    )
    controller.form.open(projectId: nil, context: nil)
    // While still loading a local project without options, never falsely show an offline warning.
    XCTAssertNil(controller.form.current.unavailableMessage)
    XCTAssertEqual(CreateSessionContext.panel(controller.form).note, "")

    let unknown = CreationOptions(availability: "unknown", sessionId: "s-unknown", agents: [], capabilities: [])
    let replies: [Result<CreationOptions, Error>] = [
      .failure(Unready()),
      .success(unknown),
      .success(complete),
    ]
    var attempts = 0
    var beforeRetries = 0
    let recovered = Signal()
    let firstFailure = Signal()

    controller.onBeforeRetry = { beforeRetries += 1 }
    controller.loadCachedOptions = { [complete] in complete }
    controller.loadOptions = {
      let index = attempts
      attempts += 1
      let reply = replies[min(index, replies.count - 1)]
      return try reply.get()
    }
    controller.onSelection = { form in
      if form.current.failed && attempts == 1 {
        firstFailure.fire()
      }
      if form.canSend {
        recovered.fire()
      }
    }

    window.rootViewController = UINavigationController(rootViewController: controller)
    window.makeKeyAndVisible()
    controller.loadViewIfNeeded()
    window.layoutIfNeeded()

    await firstFailure.wait()
    XCTAssertTrue(controller.form.current.failed)
    XCTAssertFalse(controller.form.canSend)
    XCTAssertEqual(controller.form.current.options, complete, "failed refresh retains cached options")
    XCTAssertNil(controller.form.current.unavailableMessage, "transient failure must not surface a tap-to-retry warning")
    XCTAssertEqual(CreateSessionContext.panel(controller.form).note, "")

    await recovered.wait()
    XCTAssertEqual(attempts, 3, "bounded auto-retry recovers across failure and unknown presence")
    XCTAssertEqual(beforeRetries, 2)
    XCTAssertTrue(controller.form.canSend)
    XCTAssertFalse(controller.form.current.failed)
    XCTAssertEqual(CreateSessionContext.panel(controller.form).note, "")

    // Once live options succeed, auto-retry stops and does not poll.
    try? await Task.sleep(for: .milliseconds(60))
    XCTAssertEqual(attempts, 3)
    window.isHidden = true
  }

  func testDraftTabAllowsSwitchingProviderAndCrossAgentRoleOnSameMachine() async throws {
    let codexAgent = CreationAgent(id: "a1", name: "Codex", machineId: "m1", machineName: "Mac", cliType: "builtin", agentType: "codex")
    let claudeAgent = CreationAgent(id: "a2", name: "Claude Code", machineId: "m1", machineName: "Mac", cliType: "builtin", agentType: "claude")
    let unprobedAgent = CreationAgent(id: "a3", name: "Gemini", machineId: "m1", machineName: "Mac", cliType: "builtin", agentType: "gemini")
    let otherMachineAgent = CreationAgent(id: "a4", name: "Remote Claude", machineId: "m2", machineName: "Linux", cliType: "builtin", agentType: "claude")

    let codexCap = Capability(
      machineId: "m1", agentConfigId: "a1", cliType: "builtin", agentType: "codex",
      models: [CapabilityChoice(id: "gpt", name: "GPT")],
      modes: [CapabilityChoice(id: "auto", name: "Auto")],
      reasoningEfforts: ["gpt": ["low", "high"]],
      reasoningEffortConfigId: "reasoning_effort"
    )
    let claudeCap = Capability(
      machineId: "m1", agentConfigId: "a2", cliType: "builtin", agentType: "claude",
      models: [CapabilityChoice(id: "sonnet", name: "Sonnet"), CapabilityChoice(id: "opus", name: "Opus")],
      modes: [CapabilityChoice(id: "default", name: "Default")],
      reasoningEfforts: ["opus": ["max"]],
      reasoningEffortConfigId: "effort"
    )
    let multiProvider = CreationOptions(
      sessionId: "draft-1",
      agents: [codexAgent, claudeAgent, unprobedAgent, otherMachineAgent],
      capabilities: [codexCap, claudeCap]
    )

    let claudeRole = RuntimeContract.AgentRoleItem(
      id: "r-claude",
      ownerUserId: "u1",
      visibility: .private,
      name: "Claude Reviewer",
      description: "",
      promptPrefix: "Review carefully.",
      emoji: "🦉",
      revision: 3,
      updatedAt: 1,
      targets: [
        .init(
          machineId: "m1",
          agentConfigId: "a2",
          runConfig: .init(modelId: "opus", modeId: "default", configOptionValues: ["effort": .string("max")]),
          machineName: "Mac",
          agentName: "Claude Code",
          state: .configured
        ),
      ]
    )
    let otherMachineRole = RuntimeContract.AgentRoleItem(
      id: "r-remote",
      ownerUserId: "u1",
      visibility: .private,
      name: "Remote Role",
      description: "",
      promptPrefix: "Remote.",
      emoji: "🛰️",
      revision: 1,
      updatedAt: 1,
      targets: [
        .init(machineId: "m2", agentConfigId: "a4", runConfig: nil, machineName: "Linux", agentName: "Remote Claude", state: .configured),
      ]
    )

    let draftSession = SessionItem(
      id: "draft-1", agentConfigId: "a1", projectId: "m1:local:p1",
      parentSessionId: "root-1", machineId: "m1", cliType: "builtin", agentType: "codex"
    )

    let options = Options()
    let probes = Probes()
    options.replies = [.success(multiProvider), .success(multiProvider)]
    let composer = SessionComposerModel(
      choice: ModelChoice(modelId: "gpt", effort: "high", modeId: "auto"),
      service: SessionComposerService(
        options: { _, _ in
          options.reads += 1
          return try options.replies.removeFirst().get()
        },
        tier: { _, _ in nil },
        roles: { _ in [claudeRole, otherMachineRole] },
        probe: { _, _, configId in probes.configs.append(configId) }
      )
    )
    var switchedAgents: [CreationAgent] = []
    composer.draftAgentChanged = { switchedAgents.append($0) }

    await settle(composer) { composer.load(workspaceId: "w1", projectId: nil, session: draftSession, isDraftTab: true) }
    await composer.rolesTask?.value

    // Draft Tab unlocks Agent switching across online agents on the same computer only.
    let agentRow = try XCTUnwrap(composer.runConfig.first { $0.id == "agent" })
    XCTAssertEqual(agentRow.options.map(\.id), ["a1", "a2", "a3"])
    XCTAssertEqual(agentRow.options.first { $0.selected }?.id, "a1")

    // Draft Tab offers every Role bound to the computer, even for another provider.
    XCTAssertEqual(composer.roleItems.map(\.role.id), ["r-claude"])
    XCTAssertNil(composer.activeRole)

    // Picking a Role bound to Claude switches the draft Tab's agent and applies its pinned config.
    composer.pick("role", "r-claude")
    XCTAssertEqual(switchedAgents.last?.id, "a2")
    XCTAssertEqual(composer.matchedAgentConfigId, "a2")
    XCTAssertEqual(composer.agentName, "Claude Code")
    XCTAssertEqual(composer.capability?.agentConfigId, "a2")
    XCTAssertEqual(composer.activeRole?.role.id, "r-claude")
    XCTAssertEqual(composer.active.modelId, "opus")
    XCTAssertEqual(composer.active.modeId, "default")
    XCTAssertEqual(composer.active.effort, "max")

    // Picking None clears only the Role identity while retaining Claude and its seeded values.
    composer.pick("role", CreateSessionContext.roleNoneOption)
    XCTAssertNil(composer.activeRole)
    XCTAssertEqual(composer.matchedAgentConfigId, "a2")
    XCTAssertEqual(composer.active.modelId, "opus")

    // Picking another provider manually switches agent, clears previous choices, and probes missing capability.
    composer.pick("agent", "a3")
    await composer.probeTask?.value
    XCTAssertEqual(switchedAgents.last?.id, "a3")
    XCTAssertEqual(composer.matchedAgentConfigId, "a3")
    XCTAssertEqual(composer.agentName, "Gemini")
    XCTAssertNil(composer.capability)
    XCTAssertEqual(composer.active, ModelChoice())
    XCTAssertEqual(probes.configs, ["a3"])

    // An older machine keeps the Agent row locked after submission.
    var submitted = draftSession
    submitted.agentConfigId = "a2"
    submitted.cliType = "builtin"
    submitted.agentType = "claude"
    composer.pick("agent", "a2")
    composer.load(workspaceId: "w1", projectId: nil, session: submitted, isDraftTab: false)
    let lockedAgentRow = try XCTUnwrap(composer.runConfig.first { $0.id == "agent" })
    XCTAssertTrue(lockedAgentRow.options.isEmpty, "submitted session must lock the Agent row")
    composer.pick("agent", "a1")
    XCTAssertEqual(composer.matchedAgentConfigId, "a2", "locked session must ignore agent picks")

    composer.configureSwitch(session: submitted, pendingId: "missing", supported: true)
    XCTAssertTrue(composer.awaitingAgent)
    XCTAssertFalse(composer.steerable)
    composer.configureSwitch(session: submitted, pendingId: "a1", supported: true)
    XCTAssertEqual(composer.turnAgent?.id, "a1")
    XCTAssertFalse(composer.awaitingAgent)
    composer.configureSwitch(session: submitted, supported: true)
    composer.hydrate(pending: nil, ready: true, snapshot: ModelChoice(modelId: "sonnet"), role: nil, turnKey: "turn:1")
    composer.pick("agent", "a4")
    XCTAssertNil(composer.stagedAgent, "cannot switch to another machine")
    composer.pick("agent", "a1")
    composer.load(workspaceId: "w1", projectId: nil, session: submitted)
    XCTAssertEqual(composer.stagedAgent?.id, "a1")
    XCTAssertEqual(composer.active, ModelChoice())
    XCTAssertEqual(composer.capability?.agentConfigId, "a1")
    composer.pick("agent", "a2")
    XCTAssertNil(composer.stagedAgent)
    XCTAssertEqual(composer.active.modelId, "sonnet")
    XCTAssertEqual(composer.matchedAgentConfigId, "a2")
  }

  func testSyncSuppressionPreSyncEditMergeAndModelSwitchEffortCompatibility() async throws {
    let options = Options()
    let models = [
      CapabilityChoice(id: "gpt-5-mini", name: "GPT-5 Mini"),
      CapabilityChoice(id: "gpt-5", name: "GPT-5"),
      CapabilityChoice(id: "no-effort", name: "No Effort"),
    ]
    let efforts = [
      CapabilityChoice(id: "low", name: "Low"),
      CapabilityChoice(id: "medium", name: "Medium"),
      CapabilityChoice(id: "high", name: "High"),
    ]
    options.replies = [.success(CreationOptions(
      sessionId: "s-sync",
      agents: complete.agents,
      capabilities: [Capability(
        machineId: "m1", agentConfigId: "a1", cliType: "builtin", agentType: "codex",
        models: models,
        modes: [
          CapabilityChoice(id: "agent-auto-review", name: "Auto"),
          CapabilityChoice(id: "agent-full-access", name: "Full Access"),
        ],
        reasoningEfforts: ["gpt-5-mini": ["low", "medium"], "gpt-5": ["low", "medium", "high"], "no-effort": []],
        reasoningEffortConfigId: "reasoning_effort",
        configOptions: [
          ConfigOption(id: "model", name: "Model", category: "model", type: "select", currentValue: .string("gpt-5-mini"), options: models),
          ConfigOption(id: "reasoning_effort", name: "Reasoning", category: "thought_level", type: "select", currentValue: .string("low"), options: efforts),
          ConfigOption(id: "fast", name: "Fast", type: "boolean", currentValue: .bool(false)),
        ]
      )]
    ))]
    let composer = model(options)
    await settle(composer) { composer.load(workspaceId: "w1", projectId: nil, session: session) }

    // 1. Before initial sync lands: probed "low" is suppressed (chip empty, effort row placeholder & unselected).
    composer.hydrate(pending: nil, ready: false, snapshot: nil, role: nil, turnKey: nil, resolved: false)
    XCTAssertTrue(composer.isComposerUnresolved)
    let syncingOptions = try JSONDecoder().decode(ChatComposerOptions.self, from: Data(composer.optionsJSON.utf8))
    XCTAssertEqual(syncingOptions.displayModelId, "")
    XCTAssertEqual(syncingOptions.displayEffort, "")
    let syncingEffortRow = try XCTUnwrap(composer.runConfig.first { $0.id == "effort" })
    XCTAssertTrue(syncingEffortRow.placeholder)
    XCTAssertFalse(syncingEffortRow.options.contains(where: \.selected))

    // 2. Explicit edit before initial sync survives late hydration while untouched fields merge from snapshot.
    composer.pick("effort", "high")
    composer.hydrate(
      pending: nil, ready: true,
      snapshot: ModelChoice(modelId: "gpt-5", effort: "medium", modeId: "agent-auto-review"),
      role: nil, turnKey: "turn:t1", resolved: true
    )
    XCTAssertFalse(composer.isComposerUnresolved)
    XCTAssertEqual(composer.active.effort, "high")
    XCTAssertEqual(composer.active.modelId, "gpt-5")
    XCTAssertEqual(composer.active.modeId, "agent-auto-review")
    XCTAssertEqual(composer.sendChoice["effort"], .string("high"))
    XCTAssertEqual(composer.sendChoice["modelId"], .string("gpt-5"))

    // 3. Single-field Fast/Permission change never fabricates a model/effort clear.
    composer.hydrate(
      pending: nil, ready: true,
      snapshot: ModelChoice(modelId: "gpt-5", effort: "medium", modeId: "agent-auto-review"),
      role: nil, turnKey: "turn:t2", resolved: true
    )
    XCTAssertTrue(composer.sendChoice.isEmpty, "untouched session keeps inheriting without synthetic overrides")
    composer.change(["fast": true])
    XCTAssertEqual(composer.sendChoice["effort"], .string("medium"))
    XCTAssertEqual(composer.sendChoice["modelId"], .string("gpt-5"))

    // 4. Switching to a model that supports the active effort preserves it; switching to one without clears it.
    composer.pick("model", "gpt-5-mini")
    XCTAssertEqual(composer.active.modelId, "gpt-5-mini")
    XCTAssertEqual(composer.sendChoice["effort"], .string("medium"))
    composer.pick("model", "no-effort")
    XCTAssertNil(composer.active.effort)
    XCTAssertEqual(composer.sendChoice["effort"], .null)
  }

  func testInlineProjectPickerOffersAddFolderOnlyWhenEnabledInApp() {
    var form = CreateSessionForm(
      userId: "u1",
      workspaceId: "w1",
      projects: [CreateProject(id: "m1:local:p1", machineId: "m1", name: "App", rootPath: "/Users/dev/App")],
      machineIds: ["m1"],
      machineNames: ["m1": "MacBook Pro"]
    )
    form.open(projectId: nil, context: nil)

    let inAppPicker = CreateSessionContext.panel(form, canAddProject: true).cards.first { $0.id == "project" }
    XCTAssertTrue(inAppPicker?.options.contains { $0.id == CreateSessionContext.addProjectOption } == true)

    let disabledPicker = CreateSessionContext.panel(form, canAddProject: false).cards.first { $0.id == "project" }
    XCTAssertFalse(disabledPicker?.options.contains { $0.id == CreateSessionContext.addProjectOption } == true)

    // Share Extension (`deferUnresolved`) and locked project forms never expose Add Folder.
    var shareForm = form
    shareForm.deferUnresolved = true
    let sharePicker = CreateSessionContext.panel(shareForm, canAddProject: true).cards.first { $0.id == "project" }
    XCTAssertFalse(sharePicker?.options.contains { $0.id == CreateSessionContext.addProjectOption } == true)

    var lockedForm = form
    lockedForm.locked = true
    let lockedPicker = CreateSessionContext.panel(lockedForm, canAddProject: true).cards.first { $0.id == "project" }
    XCTAssertTrue(lockedPicker?.options.isEmpty == true)

    // Newly added project is appended and selected along with its machine.
    let added = CreateProject(id: "m2:local:fresh", machineId: "m2", name: "Fresh", rootPath: "/Users/dev/Fresh")
    form.selectProject(added)
    XCTAssertEqual(form.current.projectId, added.id)
    XCTAssertEqual(form.current.machineId, "m2")
    XCTAssertTrue(form.projects.contains { $0.id == added.id })
  }

  func testDirectoryControllerOwnerPolicyHomeWarningErrorMappingAndPostAddCancelSuppression() async throws {
    let ownedMachine = DirectoryMachine(
      id: "m1", name: "My Mac", os: "darwin", online: true, supportsCreateDirectory: true, canAdd: true
    )
    let teammateMachine = DirectoryMachine(
      id: "m2", name: "Teammate Mac", os: "darwin", online: true, supportsCreateDirectory: false, canAdd: false
    )
    var cancelCalls = 0
    var addCalls = 0
    var selectedProject: CreateProject?

    let service = DirectoryService(
      machines: { [ownedMachine, teammateMachine] },
      roots: { _ in
        XCTFail("A POSIX home listing already identifies home for the whole browser")
        throw SettingsError("offline")
      },
      browse: { _, path, _ in
        let current = path ?? "/Users/dev"
        return DirectoryListing(path: current, parentPath: "/", entries: [], truncated: false)
      },
      createDirectory: { _, _, _ in
        throw DataRuntime.failure("command_failed", "Folder exists", runtimeCode: "already_exists")
      },
      add: { machineId, path in
        addCalls += 1
        return LocalProjectAddResult(
          project: RuntimeContract.Project(id: "\(machineId):local:p9", machineId: machineId, name: "repo", rootPath: path)
        )
      },
      cancel: { cancelCalls += 1 }
    )
    let browser = DirectoryBrowser(service: service) { project, _ in
      selectedProject = project
    }

    // 1. Tapping a teammate's machine surfaces ownerOnly without pushing a folder browser.
    let machinePicker = DirectoryController(browser: browser)
    machinePicker.loadViewIfNeeded()
    await machinePicker.activeTask?.value
    machinePicker.event("rowPress", ["id": teammateMachine.id])
    XCTAssertEqual(machinePicker.error, DirectoryController.text("error.ownerOnly"))

    // 2. Folder creation maps wrapped DataRuntime wire codes (`runtimeCodeKey`) to localized messages.
    let homeFolder = DirectoryController(browser: browser, machine: ownedMachine)
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
    window.rootViewController = homeFolder
    window.makeKeyAndVisible()
    homeFolder.loadViewIfNeeded()
    await homeFolder.activeTask?.value
    XCTAssertEqual(browser.location(for: ownedMachine.id)?.homeDir, "/Users/dev")
    XCTAssertNil(browser.location(for: teammateMachine.id))

    homeFolder.createFolder(named: "existing")
    await homeFolder.activeTask?.value
    XCTAssertEqual(homeFolder.error, DirectoryController.text("newFolder.error.exists"))

    // 3. Confirming home folder presents a confirmation alert instead of calling add immediately.
    homeFolder.confirm()
    XCTAssertEqual(addCalls, 0)
    XCTAssertTrue(homeFolder.presentedViewController is UIAlertController)
    homeFolder.dismiss(animated: false)

    // 4. Confirming a non-home folder registers immediately and suppresses subsequent browser.close() cancel RPC.
    let projectFolder = DirectoryController(browser: browser, machine: ownedMachine, path: "/Users/dev/repo")
    window.rootViewController = projectFolder
    projectFolder.loadViewIfNeeded()
    await projectFolder.activeTask?.value

    projectFolder.confirm()
    await projectFolder.activeTask?.value
    XCTAssertEqual(addCalls, 1)
    XCTAssertEqual(selectedProject?.id, "m1:local:p9")

    browser.close()
    XCTAssertEqual(cancelCalls, 0, "Closing after a completed project add must not send a spurious cancel RPC")
    window.isHidden = true
  }

  func testDirectoryNavigationDoesNotWaitForDriveDiscovery() async throws {
    let machine = DirectoryMachine(
      id: "win", name: "PC", os: "win32", online: true, supportsCreateDirectory: true, canAdd: true
    )
    let home = #"C:\Users\Dev"#
    let (responses, sender) = AsyncStream<DirectoryRoots>.makeStream()
    defer { sender.finish() }
    var service = DirectoryService.live(workspaceId: "test")
    service.roots = { _ in
      for await roots in responses { return roots }
      throw SettingsError("offline")
    }
    service.browse = { _, path, _ in
      DirectoryListing(path: path ?? home, parentPath: nil, entries: [], truncated: false)
    }
    var selected: CreateProject?
    service.add = { id, path in
      LocalProjectAddResult(project: RuntimeContract.Project(id: "p", machineId: id, name: "Repo", rootPath: path))
    }
    let browser = DirectoryBrowser(service: service) { project, _ in selected = project }
    let first = DirectoryController(browser: browser, machine: machine)
    first.loadViewIfNeeded()
    await first.activeTask?.value
    let pending = try XCTUnwrap(browser.loadRootsIfNeeded(for: machine.id))
    XCTAssertEqual(browser.location(for: machine.id)?.homeDir, home)
    XCTAssertEqual(browser.location(for: machine.id)?.pathSeparator, "\\")

    let repo = home + #"\Repo"#
    let child = DirectoryController(browser: browser, machine: machine, path: repo)
    child.loadViewIfNeeded()
    await child.activeTask?.value
    XCTAssertEqual(browser.loadRootsIfNeeded(for: machine.id), pending)
    child.confirm()
    await child.activeTask?.value
    XCTAssertEqual(selected?.rootPath, repo)
    sender.yield(DirectoryRoots(platform: .win32, pathSeparator: "\\", homeDir: home, drives: ["C:\\", "D:\\"]))
    await pending.value
    XCTAssertNil(browser.location(for: machine.id)?.drives, "A completed browser ignores late metadata")
  }

  func testDirectoryExplicitPathCanRecoverMissingHomeWithoutMistakingItForHome() async throws {
    var service = DirectoryService.live(workspaceId: "test")
    let repo = #"D:\Repo"#
    let home = #"C:\Users\Dev"#
    var metadata: DirectoryRoots?
    service.roots = { _ in
      guard let metadata else { throw SettingsError("offline") }
      return metadata
    }
    service.browse = { _, path, _ in
      DirectoryListing(path: path ?? home, parentPath: nil, entries: [], truncated: false)
    }
    let browser = DirectoryBrowser(service: service) { _, _ in }
    let listing = try await browser.browse("win", path: repo)
    XCTAssertEqual(listing.path, repo)
    let first = try XCTUnwrap(browser.loadRootsIfNeeded(for: "win"))
    await first.value
    XCTAssertNil(browser.location(for: "win"))

    metadata = DirectoryRoots(platform: .win32, pathSeparator: "\\", homeDir: home, drives: ["C:\\", "D:\\"])
    let retry = try XCTUnwrap(browser.loadRootsIfNeeded(for: "win"))
    await retry.value
    XCTAssertEqual(browser.location(for: "win")?.homeDir, home)
    XCTAssertEqual(browser.location(for: "win")?.drives, ["C:\\", "D:\\"])
    XCTAssertNil(browser.loadRootsIfNeeded(for: "win"))
  }

  func testCreateSessionFiltersPathlessPlaceholdersSyncsCatalogAndAppliesSharedVisibility() async {
    let placeholder = CreateProject(id: "m4:local:p1", machineId: "m4", name: "Local project", rootPath: "")
    let blankPath = CreateProject(id: "m4:local:p2", machineId: "m4", name: "Blank", rootPath: "   ")
    let sharedProject = CreateProject(id: "m4:local:p1", machineId: "m4", name: "Shared App", rootPath: "/Users/other/shared")
    let privateProject = CreateProject(id: "m4:local:p3", machineId: "m4", name: "Private App", rootPath: "/Users/other/private")
    let ownProject = CreateProject(id: "m1:local:mine", machineId: "m1", name: "My App", rootPath: "/Users/me/app")
    let cloudProject = CreateProject(id: "m-cloud:local:svc", machineId: "m-cloud", name: "Cloud App", rootPath: "/workspace/app")
    let githubProject = CreateProject(id: "github:LodyAI/Lody", machineId: "", name: "LodyAI/Lody")

    XCTAssertFalse(CreateSessionForm.isCreatableProject(placeholder))
    XCTAssertFalse(CreateSessionForm.isCreatableProject(blankPath))
    XCTAssertTrue(CreateSessionForm.isCreatableProject(sharedProject))
    XCTAssertTrue(CreateSessionForm.isCreatableProject(githubProject))

    // 1. Before visibility loads: own machine and plaintext shared cloud machine stay visible,
    // while another member's personal machine fails closed and pathless placeholders stay hidden.
    var form = CreateSessionForm(
      userId: "u-me",
      workspaceId: "ws-1",
      projects: [placeholder, blankPath, sharedProject, privateProject, ownProject, cloudProject, githubProject],
      machineIds: ["m1", "m4", "m-cloud"],
      machineNames: ["m1": "My Mac", "m4": "m4", "m-cloud": "Cloud"],
      machineOwners: ["m1": "u-me", "m4": "u-other", "m-cloud": "svc_ws_ws-1"]
    )
    form.open(projectId: nil, context: nil)
    XCTAssertEqual(form.current.projectId, "m1:local:mine")
    XCTAssertEqual(
      form.selectableProjects.map(\.id),
      ["m1:local:mine", "m-cloud:local:svc", "github:LodyAI/Lody"]
    )

    // 2. Plaintext visibility snapshot reveals only explicitly shared projects on another member's machine.
    let snapshot = VisibilitySnapshot(
      userId: "u-me",
      rows: [
        VisibilityRow(machineId: "m4", localProjectId: "p1", ownerUserId: "u-other", sharedWithTeam: true, updatedAt: 1),
        VisibilityRow(machineId: "m4", localProjectId: "p3", ownerUserId: "u-other", sharedWithTeam: false, updatedAt: 1),
      ],
      ownedMachineIds: ["m1"],
      sharedCloudMachineIds: ["m-cloud"]
    )
    let plaintextVisibility = CreateSessionService.projectVisibility(snapshot: snapshot, userId: "u-me")
    XCTAssertTrue(form.applyProjectVisibility(plaintextVisibility))
    form.current.machineId = "m4"
    XCTAssertEqual(form.availableProjects.map(\.id), ["m4:local:p1", "github:LodyAI/Lody"])

    // 3. E2EE machine sharing policy honors sharedWithTeam, projects, removed, signerRevoked, and never allows svc_ws_.
    let e2eeVisibility = CreateSessionService.projectVisibility(policies: [
      .init(machineId: "m1", ownerMembershipId: "mem-me", isOwner: true, generation: "g1", revision: 1, sharedWithTeam: false, projects: [], signerRevoked: false, needsReSign: false, removed: false),
      .init(machineId: "m4", ownerMembershipId: "mem-other", isOwner: false, generation: "g2", revision: 2, sharedWithTeam: true, projects: ["p1"], signerRevoked: false, needsReSign: false, removed: false),
      .init(machineId: "m5", ownerMembershipId: "mem-revoked", isOwner: false, generation: "g3", revision: 1, sharedWithTeam: true, projects: ["p9"], signerRevoked: true, needsReSign: true, removed: false),
      .init(machineId: "m6", ownerMembershipId: "mem-removed", isOwner: false, generation: "g4", revision: 1, sharedWithTeam: true, projects: ["p8"], signerRevoked: false, needsReSign: false, removed: true),
    ])
    var e2eeForm = form
    e2eeForm.workspaceEncrypted = true
    e2eeForm.projects.append(CreateProject(id: "m5:local:p9", machineId: "m5", name: "Revoked", rootPath: "/r"))
    e2eeForm.projects.append(CreateProject(id: "m6:local:p8", machineId: "m6", name: "Removed", rootPath: "/x"))
    e2eeForm.applyProjectVisibility(e2eeVisibility)
    XCTAssertEqual(
      e2eeForm.selectableProjects.map(\.id),
      ["m4:local:p1", "m1:local:mine", "github:LodyAI/Lody"]
    )

    // 4. Live catalog updates refresh projects as `:mf:m4` catches up while preserving groups and manual picks.
    let composer = ChatComposerView(frame: .zero)
    let controller = CreateSessionController(composer: composer, host: composer)
    controller.form = CreateSessionForm(
      userId: "u-me",
      workspaceId: "ws-1",
      projects: [],
      machineIds: ["m4"],
      machineNames: ["m4": "m4"],
      machineOwners: ["m4": "u-other"]
    )
    controller.form.open(projectId: nil, context: nil)
    controller.form.applyGroups([
      .init(
        id: "g1",
        name: "Multi",
        ownerUserId: "u-me",
        machineId: nil,
        conflict: false,
        members: [
          .init(id: "m1", kind: .github, label: "a/b", path: "a"),
          .init(id: "m2", kind: .github, label: "c/d", path: "b"),
        ]
      )
    ])
    var latestCatalog = CreateCatalogUpdate(
      projects: [placeholder],
      machineIds: ["m4"],
      machineNames: ["m4": "m4"],
      machineOs: ["m4": "darwin"],
      machineOwners: ["m4": "u-other"]
    )
    controller.liveCatalog = { latestCatalog }
    controller.loadProjectVisibility = { plaintextVisibility }
    controller.loadViewIfNeeded()
    for _ in 0..<5 { await Task.yield() }
    XCTAssertTrue(controller.visibilityLoaded)
    XCTAssertEqual(controller.form.availableProjects.map(\.id), ["group:g1"])

    // Simulate `:mf:m4` completing sync and posting `.lodyCatalogDidChange`.
    latestCatalog.projects = [sharedProject, privateProject]
    NotificationCenter.default.post(name: .lodyCatalogDidChange, object: nil)
    for _ in 0..<5 { await Task.yield() }
    XCTAssertEqual(controller.form.availableProjects.map(\.id), ["m4:local:p1", "group:g1"])
    XCTAssertEqual(controller.form.availableProjects.first?.name, "Shared App")
    XCTAssertEqual(controller.form.availableProjects.first?.rootPath, "/Users/other/shared")
  }

  private static func descendantScrollViews(in root: UIView) -> [UIScrollView] {
    var result: [UIScrollView] = []
    if let scroll = root as? UIScrollView { result.append(scroll) }
    for child in root.subviews {
      result.append(contentsOf: descendantScrollViews(in: child))
    }
    return result
  }
}
