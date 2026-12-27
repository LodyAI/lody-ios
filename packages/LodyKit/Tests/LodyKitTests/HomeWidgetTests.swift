import Foundation
import LodyCore
import XCTest
@testable import LodyKit

final class HomeWidgetTests: XCTestCase {
  private typealias Context = HomeWidgetCoordinator.Context
  private let now = Date(timeIntervalSince1970: 91_800) // 01:30 UTC
  private let owner = HomeWidgetOwner(userId: "me", workspaceId: "studio")

  private var list: SessionListState {
    var value = SessionListState(userId: "me", accountEmail: "private@example.invalid", workspaceId: "studio")
    value.workspaces = [.init(id: "studio", name: "Studio", slug: nil, image: nil)]
    value.catalog.machineNames = ["mac": "Work", "pc": "Work", "other": "Shared"]
    value.catalog.machineOwners = ["mac": "me", "pc": "me", "other": "someone"]
    value.catalog.machineCapabilities = ["mac": ["providerRateLimitsRefresh": 1]]
    value.presence = .init(state: "live", onlineMachineIds: ["mac", "other"])
    return value
  }

  private func context(
    list: SessionListState? = nil, account: String? = "me", mode: WorkspaceContentMode = .plaintext,
    user: String = "me", workspace: String = "studio", generation: Int = 1, synced: Bool = true,
    usage: [String: AgentUsage] = [:]
  ) -> Context? {
    Context(account: account, mode: mode, runtimeUser: user, runtimeWorkspace: workspace,
            runtimeOwner: "runtime", generation: generation,
            catalog: synced ? .init(cycle: 1, revision: 1, rustBaselineAt: now) : nil,
            list: list ?? self.list, usage: usage)
  }

  private var timeline: String {
    """
    {"workspaceId":"studio","range":"day","startMs":86400000,"endMs":91800000,"bucketSizeMs":3600000,
     "users":[{"email":"private@example.invalid"}],
     "totals":{"tokens":100,"costUSD":99,"breakdown":{"inputTokens":50,"outputTokens":30,"cacheReadInputTokens":20}},
     "buckets":[
       {"bucketStartMs":86400000,"tokens":70,"byModel":[{"modelId":"B","tokens":40},{"modelId":"A (recommended)","tokens":30}]},
       {"bucketStartMs":90000000,"tokens":30,"byModel":[{"modelId":"A (recommended)","tokens":20},{"modelId":"C","tokens":10}]},
       {"bucketStartMs":93600000,"tokens":0}
     ]}
    """
  }

  private func parse(_ source: String) -> WidgetTokenUsage? {
    WorkspaceUsage.widgetUsage(Data(source.utf8), workspace: owner.workspaceId, now: now)
  }

  private var report: AgentUsage {
    AgentUsage(configs: [
      .init(id: "personal", name: "My Codex", provider: "codex", eligible: true,
            rateLimitsAvailable: true, rateLimitsQueryable: true),
      .init(id: "api-key", name: "API", provider: "claude", eligible: false,
            rateLimitsAvailable: true, rateLimitsQueryable: true),
    ], quotas: [
      .init(id: "default", provider: "codex", agentConfigId: "personal", windows: [
        .init(usedPercent: 90, duration: 18_000, resetsAt: 91_920),
        .init(usedPercent: 25, duration: 604_800, resetsAt: 93_000),
        .init(label: "Special", usedPercent: 10, duration: 604_800),
      ]),
    ])
  }

  func testStandardWorkspaceMustMatchTheAccountAndActiveRuntime() {
    XCTAssertNil(context(account: nil))
    XCTAssertNil(context(account: "someone"))
    XCTAssertNil(context(user: "someone"))
    XCTAssertNil(context(workspace: "other"))
    XCTAssertNil(context(mode: .e2ee))
    XCTAssertNil(context(mode: .unknown))
    XCTAssertEqual(context(synced: false)?.scope.owner, owner)
    XCTAssertEqual(context(synced: false)?.ready, false)
    var disconnected = list
    disconnected.connected = false
    XCTAssertEqual(context(list: disconnected)?.ready, false)
  }

  @MainActor
  func testConversationPriorityAndFieldsUseOnlyOwnUnarchivedSessions() throws {
    var value = list
    value.catalog.sessions = [
      .init(id: "private-id", title: "  Answer\nthis ", userId: "me", agentConfigId: "personal",
            lastMessageAt: 1, awaitingUserSince: 1, branchName: "private-branch", machineId: "pc", agentType: "codex"),
      .init(id: "a", title: "Archived", status: "waiting", archived: true, userId: "me", lastMessageAt: 99),
      .init(id: "b", title: "Foreign", status: "waiting", userId: "someone", lastMessageAt: 105),
      .init(id: "c", title: "Running", status: "idle", userId: "me", lastMessageAt: 7, lastReadAt: 7, agentType: "claude"),
      .init(id: "d", title: "Read", userId: "me", lastMessageAt: 50, lastReadAt: 50),
      .init(id: "e", title: "Reply", userId: "me", lastMessageAt: 20, lastReadAt: 10),
      .init(id: "f", title: "Older", userId: "me", lastMessageAt: 12, lastReadAt: 10),
    ]
    value.catalog.prepareIndex()
    let live: HomeWidgetProjection.LiveSessions = ["c": .init(sessionId: "c", waiting: false, expiresAt: 91_875_000)]
    let items = HomeWidgetProjection.conversations(value, usage: ["pc": report], live: live, now: now)
    XCTAssertEqual(items.map(\.status), [.waiting, .running, .unread])
    XCTAssertEqual(items.map(\.title), ["Answer this", "Running", "Reply"])
    XCTAssertEqual(items.first?.agentName, "My Codex")
    let snapshot = try XCTUnwrap(context(list: value)).snapshot(.conversations(items), at: now)
    XCTAssertFalse(String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self).contains("private"))
  }

  @MainActor
  func testOnlyLivePresenceCanShowWorkAndTheTimelineWithdrawsItWithoutTheApp() throws {
    var value = list
    value.presence = .init(state: "live", onlineMachineIds: [])
    value.catalog.sessions = [
      .init(id: "old", title: "Stopped", status: "running", userId: "me",
            lastMessageAt: 100, lastReadAt: 200, lastRunningSeen: 100, machineId: "mac"),
      .init(id: "answer", title: "Approval", status: "running", userId: "me",
            lastMessageAt: 99, awaitingUserSince: 7, machineId: "pc"),
      .init(id: "reply", title: "Response", status: "initializing", userId: "me",
            lastMessageAt: 80, lastReadAt: 50, machineId: "mac"),
      .init(id: "live", title: "New", userId: "me", lastMessageAt: 5, lastReadAt: 5),
      .init(id: "other", title: "Not mine", userId: "someone"),
    ]
    value.catalog.prepareIndex()
    func items(_ live: HomeWidgetProjection.LiveSessions) -> [WidgetConversation] {
      HomeWidgetProjection.conversations(value, usage: [:], live: live, now: now)
    }
    XCTAssertEqual(items([:]).map(\.title), ["Approval", "Response"])
    XCTAssertEqual(items([:]).map(\.status), [.waiting, .unread])
    value.presence = .init(state: "live", onlineMachineIds: ["mac"])
    XCTAssertEqual(items([:]).map(\.status), [.waiting, .unread])
    let live: HomeWidgetProjection.LiveSessions = [
      "old": .init(sessionId: "old", waiting: false, expiresAt: 91_800_000),
      "other": .init(sessionId: "other", waiting: true, expiresAt: 91_890_000),
      "answer": .init(sessionId: "answer", waiting: false, expiresAt: 91_815_000),
      "reply": .init(sessionId: "reply", waiting: false, expiresAt: 91_820_000),
      "live": .init(sessionId: "live", waiting: true, expiresAt: 91_830_000),
    ]
    let active = items(live)
    XCTAssertEqual(active.map(\.title), ["Approval", "New", "Response"])
    XCTAssertEqual(active.map(\.status), [.waiting, .waiting, .running])
    let snapshot = try XCTUnwrap(context(list: value)).snapshot(.conversations(active), at: now)
    let first = now.addingTimeInterval(20), last = now.addingTimeInterval(30)
    XCTAssertEqual(snapshot.timelineDates(from: now), [now, first, last, snapshot.expiresAt])
    guard case .conversations(let expired) = snapshot.visibleContent(at: last) else { return XCTFail("Missing timeline") }
    XCTAssertEqual(expired.map(\.title), ["Approval", "Response"])
    XCTAssertEqual(expired.map(\.status), [.waiting, .unread])
    XCTAssertNil(snapshot.visibleContent(at: snapshot.expiresAt))
  }

  @MainActor
  func testWidgetCatalogReplayCannotRenewEitherSnapshotWithoutRemoteConfirmation() async throws {
    let name = suite
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let store = try XCTUnwrap(HomeWidgetStore(defaults: defaults, isPlaintext: { _ in true }))
    var date = now
    var cycle = 1, revision = 1
    final class Streams { var meta = true, machine = true }
    let remote = Streams()
    var connected = true
    var value = list
    value.catalog.sessions = [.init(id: "a", title: "Reply", userId: "me", lastMessageAt: 7)]
    let coordinator = HomeWidgetCoordinator(read: {
      Context(account: "me", mode: .plaintext, runtimeUser: "me", runtimeWorkspace: "studio",
              runtimeOwner: "runtime", generation: 1,
              catalog: connected ? .init(cycle: cycle, revision: revision, rustBaselineAt: nil) : nil,
              list: value, usage: ["mac": self.report])
    }, write: { _ = store.apply($0) }, fetchUsage: { _ in Data(self.timeline.utf8) },
       refreshLimits: { _, _ in }, verify: { _, _, source, _ in
         source == .meta ? remote.meta : remote.machine
       }, now: { date })
    defer { coordinator.background() }
    func finishChecks() async {
      await coordinator.checks[.meta]?.value
      await coordinator.checks[.machine("mac")]?.value
    }
    func snapshots() throws -> [HomeWidgetSnapshot] {
      try [HomeWidgetKind.conversations, .limits].map { try XCTUnwrap(store.load($0, now: date)) }
    }
    let installed = Set(HomeWidgetKind.allCases)
    coordinator.activate(installed: installed)
    await finishChecks()
    await coordinator.usageTask?.value
    let initial = try snapshots()
    XCTAssertTrue(initial.allSatisfy { $0.updatedAt == date })
    value.catalog.sessions[0].title = "New reply"
    date.addTimeInterval(210)
    revision += 1
    coordinator.reconcile(force: true)
    let edited = try snapshots()
    XCTAssertNotEqual(initial[0].content, edited[0].content)
    XCTAssertEqual(initial.map(\.expiresAt), edited.map(\.expiresAt))
    coordinator.background()
    cycle += 1
    date = now.addingTimeInterval(1800)
    remote.meta = false
    coordinator.activate(installed: installed)
    await finishChecks()
    XCTAssertEqual(try snapshots(), edited)
    revision += 1 // A purely local clock or metadata change.
    coordinator.reconcile(force: true)
    await finishChecks()
    XCTAssertEqual(try snapshots(), edited)
    connected = false
    coordinator.reconcile(force: true)
    XCTAssertTrue(try snapshots().allSatisfy { !$0.isFresh(at: date) })
    connected = true
    remote.meta = true
    remote.machine = false
    coordinator.reconcile(force: true)
    await finishChecks()
    let partial = try snapshots()
    XCTAssertTrue(partial[0].isFresh(at: date))
    XCTAssertEqual(partial[1], edited[1])
    remote.machine = true
    coordinator.reconcile(force: true)
    await finishChecks()
    XCTAssertTrue(try snapshots().allSatisfy { $0.isFresh(at: date) })
    date.addTimeInterval(901)
    remote.meta = false
    coordinator.reconcile(force: true)
    await finishChecks()
    XCTAssertTrue(try snapshots().allSatisfy { !$0.isFresh(at: date) })
  }

  @MainActor
  func testIndependentComputerChecksGateBothDisplayedLimitsAndRefreshRequests() async throws {
    let name = suite
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let store = try XCTUnwrap(HomeWidgetStore(defaults: defaults, isPlaintext: { _ in true }))
    var value = list
    value.catalog.machineCapabilities["pc"] = ["providerRateLimitsRefresh": 1]
    value.presence = .init(state: "live", onlineMachineIds: ["mac", "pc"])
    var usage = ["mac": report, "pc": report]
    usage["pc"]?.configs[0].name = "Other Codex"
    var computerReady = false
    let coordinator = HomeWidgetCoordinator(read: {
      Context(account: "me", mode: .plaintext, runtimeUser: "me", runtimeWorkspace: "studio",
              runtimeOwner: "runtime", generation: 1, catalog: .init(cycle: 1, revision: 1, rustBaselineAt: nil),
              list: value, usage: usage)
    }, write: { _ = store.apply($0) }, fetchUsage: { _ in Data(self.timeline.utf8) },
       refreshLimits: { _, target in
         if !computerReady && target.machine == "pc" { XCTFail("The PC's catalog has not caught up") }
         usage[target.machine]?.quotas = self.report.quotas
         usage[target.machine]?.quotas[0].windows[0].usedPercent = 20
       }, verify: { _, _, source, _ in source != .machine("pc") || computerReady }, now: { self.now })
    defer { coordinator.background() }
    func settle() async {
      await coordinator.usageTask?.value
      await coordinator.checks[.meta]?.value
      for task in Array(coordinator.checks.values) { await task.value }
      for task in Array(coordinator.quotaRequests.values) { await task.value }
    }
    func providers() throws -> [WidgetProvider] {
      let snapshot = try XCTUnwrap(store.load(.limits, now: now))
      guard case .limits(let providers) = snapshot.content else { XCTFail("Wrong timeline"); return [] }
      return providers
    }
    coordinator.activate(installed: Set(HomeWidgetKind.allCases))
    await settle()
    XCTAssertNotNil(store.load(.tokens, now: now))
    XCTAssertNotNil(store.load(.conversations, now: now))
    XCTAssertEqual(try providers().map(\.name), ["My Codex"])
    XCTAssertEqual(usage["pc"]?.quotas[0].windows[0].usedPercent, 90)
    usage["pc"]?.quotas = [] // Still a refresh target, with no cached limit.
    computerReady = true
    coordinator.reconcile(force: true)
    await settle()
    coordinator.background()
    coordinator.activate(installed: [.limits])
    await settle()
    XCTAssertEqual(try providers().map(\.name), ["My Codex", "Other Codex"])
    XCTAssertEqual(try providers().map { $0.windows[0].remainingPercent }, [80, 80])
  }

  @MainActor
  func testLateTailReplyCannotValidateANewerForegroundOrPreventTokenRefresh() async throws {
    let name = suite
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let store = try XCTUnwrap(HomeWidgetStore(defaults: defaults, isPlaintext: { _ in true }))
    var cycle = 1
    var active = true
    let started = expectation(description: "Meta verification in flight")
    var pending: CheckedContinuation<Bool, Never>?
    let coordinator = HomeWidgetCoordinator(read: {
      guard active else { return nil }
      return Context(account: "me", mode: .plaintext, runtimeUser: "me", runtimeWorkspace: "studio",
                     runtimeOwner: "runtime", generation: 1,
                     catalog: .init(cycle: cycle, revision: 1, rustBaselineAt: nil), list: self.list, usage: [:])
    }, write: { _ = store.apply($0) }, fetchUsage: { _ in Data(self.timeline.utf8) },
       refreshLimits: { _, _ in }, verify: { _, catalog, _, _ in
         if catalog.cycle != 1 { return false }
         return await withCheckedContinuation { pending = $0; started.fulfill() }
       }, now: { self.now })
    defer { coordinator.background() }
    coordinator.activate(installed: [.tokens, .conversations])
    await fulfillment(of: [started], timeout: 5)
    let prior = try XCTUnwrap(coordinator.checks[.meta])
    await coordinator.usageTask?.value
    XCTAssertNotNil(store.load(.tokens, now: now))
    XCTAssertNil(store.load(.conversations, now: now))
    coordinator.background()
    cycle += 1
    coordinator.activate(installed: [.tokens, .conversations])
    await coordinator.checks[.meta]?.value
    pending?.resume(returning: true)
    await prior.value
    XCTAssertNil(store.load(.conversations, now: now))
    active = false
    coordinator.reconcile()
    XCTAssertNil(store.load(.tokens, now: now))
  }

  @MainActor
  func testRustWidgetUsesPresenceOnlyAndDropsPendingPointers() async throws {
    var value = list
    let machines = ["offline": "pc", "shared": "other"]
    value.catalog.sessions = ["running", "waiting", "pointer", "offline", "shared"].map {
      .init(id: $0, title: $0, status: "running", userId: "me", lastMessageAt: 4, lastReadAt: 4,
            machineId: machines[$0] ?? "mac")
    }
    let ctx = try XCTUnwrap(context(list: value))
    var date = now
    var visible: [WidgetConversation] = []
    let coordinator = HomeWidgetCoordinator(read: { ctx }, write: {
      if case .publish(let snapshot) = $0, case .conversations(let items) = snapshot.content { visible = items }
    }, fetchUsage: { _ in nil }, refreshLimits: { _, _ in },
       rustStatus: { _, id in
         if id == "offline" || id == "shared" { XCTFail("Unexpected computer lookup") }
         if id == "pointer" {
           XCTAssertEqual(date, self.now, "An unconfirmed pointer must not start a poll loop")
           return .init(sessionId: id, state: .busy, detail: .initializing, source: .pointer)
         }
         return .init(sessionId: id, state: .busy, detail: id == "waiting" ? .waiting : .running, source: .presence)
       }, now: { date })
    defer { coordinator.background() }
    coordinator.activate(installed: [.conversations])
    await coordinator.presenceTask?.value
    XCTAssertEqual(visible.map(\.title), ["waiting", "running"])
    XCTAssertEqual(visible.map(\.status), [.waiting, .running])
    XCTAssertTrue(visible.allSatisfy { $0.visible(at: now.addingTimeInterval(90)) == nil })
    date.addTimeInterval(20)
    coordinator.reconcile(force: true)
    await coordinator.presenceTask?.value
    XCTAssertTrue(visible.allSatisfy { $0.visible(at: self.now.addingTimeInterval(35)) != nil })
    XCTAssertTrue(visible.allSatisfy { $0.visible(at: self.now.addingTimeInterval(50)) == nil })
  }

  func testHourlyCountsUseSourceWindowAndExcludeMembersAndCost() throws {
    let usage = try XCTUnwrap(parse(timeline))
    XCTAssertTrue(usage.isUTCDay)
    XCTAssertEqual(usage.total, 100)
    XCTAssertEqual(usage.models, [.init(name: "A", tokens: 50), .init(name: "B", tokens: 40)])
    XCTAssertEqual(usage.breakdown, .init(input: 50, output: 30, cacheRead: 20))
    XCTAssertEqual(usage.buckets.map(\.tokens), [70, 30, 0])
    let saved = String(decoding: try JSONEncoder().encode(usage), as: UTF8.self)
    XCTAssertFalse(saved.contains("private"))
    XCTAssertFalse(saved.contains("costUSD"))
    let later = now.addingTimeInterval(600)
    let snapshot = try XCTUnwrap(context()).snapshot(.tokens(usage), at: later)
    XCTAssertEqual(snapshot.timelineDates(from: later), [later, now.addingTimeInterval(900)])
    XCTAssertFalse(snapshot.isFresh(at: now.addingTimeInterval(900)))

    let rolling = timeline.replacingOccurrences(of: "86400000", with: "82800000")
      .replacingOccurrences(of: "\"startMs\":82800000", with: "\"startMs\":82900000")
      .replacingOccurrences(of: ",\n   {\"bucketStartMs\":93600000,\"tokens\":0}", with: "")
    XCTAssertEqual(parse(rolling)?.isUTCDay, false)
  }

  func testRejectsCrossWorkspaceMalformedAndFutureStatistics() {
    for (original, invalid) in [
      ("studio", "other"), ("\"day\"", "\"week\""), ("3600000", "60000"),
      ("91800000", "91860001"), ("90000000", "86400000"),
      ("\"tokens\":0", "\"tokens\":1"), ("\"tokens\":100", "\"tokens\":true"),
      ("\"tokens\":100", "\"tokens\":-1"), ("\"tokens\":100", "\"tokens\":1.5"),
      ("\"tokens\":40", "\"tokens\":-5"),
    ] {
      XCTAssertNil(parse(timeline.replacingOccurrences(of: original, with: invalid)), invalid)
    }
  }

  func testLimitsStayWithTheirExactProfileComputerAndCapability() throws {
    var mac = report
    for (provider, id) in [("codex", "missing"), ("codex", nil), ("claude", "personal"), ("claude", "api-key")] {
      mac.quotas.append(.init(id: "ignored", provider: provider, agentConfigId: id,
                              windows: [.init(usedPercent: 100, duration: 18_000)]))
    }
    var pc = report
    pc.quotas[0].windows = [.init(usedPercent: 0, duration: 604_800)]
    let result = HomeWidgetProjection.limits(list, usage: ["pc": pc, "mac": mac, "other": report])
    XCTAssertEqual(result.targets, [.init(machine: "mac", config: "personal")])
    XCTAssertEqual(result.providers.map(\.online), [true, false])
    XCTAssertEqual(result.providers.map(\.sourceIndex), [0, 1])
    let first = try XCTUnwrap(result.providers.first)
    XCTAssertEqual(first.windows.map(\.remainingPercent), [10, 75])
    XCTAssertEqual(first.additionalWindows, 1)
    let columns = WidgetProvider.columns(for: result.providers)
    XCTAssertNil(columns[1][0])
    XCTAssertEqual(columns[1][1]?.remainingPercent, 100)
    let snapshot = try XCTUnwrap(context()).snapshot(.limits(result.providers), at: now)
    let reset = now.addingTimeInterval(120)
    XCTAssertEqual(snapshot.timelineDates(from: now), [now, reset, now.addingTimeInterval(900)])
    XCTAssertFalse(first.windows[0].needsRefresh(at: now))
    XCTAssertTrue(first.windows[0].needsRefresh(at: reset))
    mac.configs[0].rateLimitsQueryable = false
    XCTAssertTrue(HomeWidgetProjection.limits(list, usage: ["mac": mac]).targets.isEmpty)
    mac.configs[0].rateLimitsQueryable = nil
    XCTAssertEqual(HomeWidgetProjection.limits(list, usage: ["mac": mac]).targets,
                   [.init(machine: "mac", config: "personal", needsConfirmation: true)])
    mac.configs[0].rateLimitsAvailable = false
    XCTAssertTrue(HomeWidgetProjection.limits(list, usage: ["mac": mac]).providers.isEmpty)
  }

  func testNamedLimitsAreNotMergedOrReplacedWithZero() throws {
    var value = report
    value.quotas[0].windows = [
      .init(label: "Chat", usedPercent: 0, duration: 18_000),
      .init(label: "Code", usedPercent: 100, duration: 18_000),
    ]
    let providers = HomeWidgetProjection.limits(list, usage: ["mac": value]).providers
    let columns = try XCTUnwrap(WidgetProvider.columns(for: providers).first)
    XCTAssertEqual(columns.compactMap { $0?.label }, ["5h · Chat", "5h · Code"])
    XCTAssertEqual(columns.compactMap { $0?.remainingPercent }, [100, 0])
    value.quotas = []
    let refreshOnly = HomeWidgetProjection.limits(list, usage: ["mac": value])
    XCTAssertTrue(refreshOnly.providers.isEmpty)
    XCTAssertEqual(refreshOnly.targets, [.init(machine: "mac", config: "personal")])
  }

  private var suite: String { "ai.lody.widget-tests." + UUID().uuidString }

  func testAppGroupIsolatesBackendsClearsAllKindsAndRejectsOldWriters() throws {
    let name = suite
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    var standard = true
    let store = try XCTUnwrap(HomeWidgetStore(defaults: defaults, suffix: "", isPlaintext: { _ in standard }))
    let other = try XCTUnwrap(HomeWidgetStore(defaults: defaults, suffix: ".local", isPlaintext: { _ in true }))
    let ctx = try XCTUnwrap(context())
    let contents: [HomeWidgetSnapshot.Content] = [.conversations([]), .tokens(try XCTUnwrap(parse(timeline))), .limits([])]
    _ = store.apply(.bind(owner))
    for content in contents {
      let value = ctx.snapshot(content, at: now)
      XCTAssertEqual(store.apply(.publish(value)), [content.kind])
      XCTAssertEqual(store.load(content.kind, now: now), value)
      XCTAssertNil(other.load(content.kind, now: now))
      XCTAssertNil(store.load(content.kind, now: now.addingTimeInterval(-1)))
    }

    standard = false
    XCTAssertNil(store.load(.tokens, now: now))
    XCTAssertEqual(store.apply(.publish(ctx.snapshot(.conversations([]), at: now))), HomeWidgetKind.allCases)
    standard = true
    XCTAssertTrue(HomeWidgetKind.allCases.allSatisfy { store.load($0, now: now) == nil })
    for content in contents { _ = store.apply(.publish(ctx.snapshot(content, at: now))) }
    XCTAssertNotNil(store.load(.tokens, now: now))
    let next = HomeWidgetOwner(userId: "another", workspaceId: "studio")
    _ = store.apply(.bind(next))
    let late = ctx.snapshot(.tokens(try XCTUnwrap(parse(timeline))), at: now)
    XCTAssertTrue(store.apply(.publish(late)).isEmpty)
    XCTAssertTrue(HomeWidgetKind.allCases.allSatisfy { store.load($0, now: now) == nil })
    XCTAssertEqual(store.apply(.bind(nil)), HomeWidgetKind.allCases)
    XCTAssertTrue(store.apply(.publish(late)).isEmpty)
  }

  func testUnchangedDataAndFailedPublicationDoNotRenewOtherWidgets() throws {
    let name = suite
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let store = try XCTUnwrap(HomeWidgetStore(defaults: defaults, isPlaintext: { _ in true }))
    let ctx = try XCTUnwrap(context())
    _ = store.apply(.bind(owner))
    let usage = try XCTUnwrap(parse(timeline))
    _ = store.apply(.publish(ctx.snapshot(.tokens(usage), at: now)))
    _ = store.apply(.publish(ctx.snapshot(.conversations([]), at: now)))
    let soon = now.addingTimeInterval(100)
    XCTAssertTrue(store.apply(.publish(ctx.snapshot(.conversations([]), at: soon))).isEmpty)
    let later = now.addingTimeInterval(500)
    XCTAssertTrue(store.apply(.publish(ctx.snapshot(.tokens(usage), at: later))).isEmpty)
    XCTAssertEqual(store.load(.tokens, now: later)?.updatedAt, now)
    XCTAssertEqual(store.apply(.publish(ctx.snapshot(.conversations([]), at: later))), [.conversations])
    let oversized = HomeWidgetSnapshot(
      owner: owner, workspaceName: String(repeating: "x", count: 33_000), locale: "en",
      updatedAt: later, content: .conversations([])
    )
    XCTAssertEqual(store.apply(.publish(oversized)), [.conversations])
    XCTAssertNil(store.load(.conversations, now: later))
    XCTAssertFalse(try XCTUnwrap(store.load(.tokens, now: later)).isFresh(at: now.addingTimeInterval(900)))
  }

  @MainActor
  func testIndependentUsageDuringCatalogLoadAndUninstalledWidgets() async throws {
    let name = suite
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let store = try XCTUnwrap(HomeWidgetStore(defaults: defaults, isPlaintext: { _ in true }))
    let ctx = try XCTUnwrap(context())
    let waiting = try XCTUnwrap(context(synced: false, usage: ["mac": report]))
    let saved = ctx.snapshot(.conversations([]), at: now.addingTimeInterval(-65))
    _ = store.apply(.bind(owner))
    _ = store.apply(.publish(saved))
    var current: Context? = waiting
    let payload = Data(timeline.utf8)
    let coordinator = HomeWidgetCoordinator(
      read: { current }, write: { _ = store.apply($0) }, fetchUsage: { _ in payload },
      refreshLimits: { _, _ in XCTFail("Uninstalled limits widget sent a request") }, now: { self.now }
    )
    defer { coordinator.background() }
    coordinator.activate(installed: nil)
    XCTAssertEqual(store.load(.conversations, now: now), saved)
    XCTAssertNil(coordinator.usageTask)
    coordinator.activate(installed: [.tokens, .conversations])
    await coordinator.usageTask?.value
    XCTAssertEqual(store.load(.conversations, now: now), saved)
    XCTAssertEqual(store.load(.tokens, now: now)?.content, .tokens(try XCTUnwrap(parse(timeline))))
    current = ctx
    coordinator.activate(installed: [.conversations])
    XCTAssertNil(store.load(.tokens, now: now))
    XCTAssertNil(coordinator.usageTask)
    coordinator.activate(installed: [])
    XCTAssertNil(store.load(.conversations, now: now))
  }

  @MainActor
  func testUsageDenialClearsOnlyTokensAndAllowsRecovery() async throws {
    let name = suite
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let store = try XCTUnwrap(HomeWidgetStore(defaults: defaults, isPlaintext: { _ in true }))
    let ctx = try XCTUnwrap(context(usage: ["mac": report]))
    let success = ConvexCloud.RawReply(ok: true, status: 200, valueJSON: Data(timeline.utf8), errorCode: nil)
    var reply: Result<ConvexCloud.RawReply, Error> = .success(success)
    var reloads: [HomeWidgetKind] = []
    let coordinator = HomeWidgetCoordinator(
      read: { ctx }, write: { reloads += store.apply($0) },
      fetchUsage: { _ in try await AuthSession.widgetUsageData { try reply.get() } },
      refreshLimits: { _, _ in }, now: { self.now }
    )
    defer { coordinator.background() }
    coordinator.activate(installed: Set(HomeWidgetKind.allCases))
    await coordinator.usageTask?.value
    for task in Array(coordinator.quotaRequests.values) { await task.value }
    let tokens = try XCTUnwrap(store.load(.tokens, now: now))
    let conversations = try XCTUnwrap(store.load(.conversations, now: now))
    let limits = try XCTUnwrap(store.load(.limits, now: now))

    func refresh(_ result: Result<ConvexCloud.RawReply, Error>) async {
      reply = result
      reloads.removeAll()
      coordinator.reconcile(force: true)
      await coordinator.usageTask?.value
    }
    await refresh(.failure(URLError(.notConnectedToInternet)))
    XCTAssertEqual(store.load(.tokens, now: now), tokens)
    await refresh(.failure(NSError(domain: "unrelated", code: 401)))
    XCTAssertEqual(store.load(.tokens, now: now), tokens)
    await refresh(.success(.init(ok: false, status: 503, valueJSON: nil, errorCode: "unavailable")))
    XCTAssertEqual(store.load(.tokens, now: now), tokens)
    XCTAssertTrue(reloads.isEmpty)
    await refresh(.failure(ConvexCloud.failure(code: 401, message: "unauthorized")))
    XCTAssertNil(store.load(.tokens, now: now))
    XCTAssertEqual(reloads, [.tokens])
    await refresh(.success(success))
    XCTAssertEqual(store.load(.tokens, now: now), tokens)
    await refresh(.success(.init(ok: false, status: 403, valueJSON: nil, errorCode: "forbidden")))
    XCTAssertNil(store.load(.tokens, now: now))
    XCTAssertEqual(reloads, [.tokens])
    await refresh(.success(success))
    await refresh(.failure(ConvexCloud.failure(code: 403, message: "convex_token_failed")))
    XCTAssertNil(store.load(.tokens, now: now))
    XCTAssertEqual(reloads, [.tokens])
    XCTAssertEqual(store.load(.conversations, now: now), conversations)
    XCTAssertEqual(store.load(.limits, now: now), limits)
  }

  @MainActor
  func testLateUsageCannotReplaceANewGenerationOrSurviveLogout() async throws {
    let name = suite
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let store = try XCTUnwrap(HomeWidgetStore(defaults: defaults, isPlaintext: { _ in true }))
    var current = context()
    let data = Data(timeline.utf8)
    let (started, signal) = AsyncStream<Void>.makeStream()
    var delayed: CheckedContinuation<Data?, Never>?
    let coordinator = HomeWidgetCoordinator(
      read: { current }, write: { _ = store.apply($0) },
      fetchUsage: { _ in
        if delayed != nil { return data }
        return await withCheckedContinuation { continuation in
          delayed = continuation
          signal.yield()
        }
      }, refreshLimits: { _, _ in }, now: { self.now }
    )
    defer { coordinator.background() }
    coordinator.activate(installed: [.tokens, .conversations])
    let first = try XCTUnwrap(coordinator.usageTask)
    var iterator = started.makeAsyncIterator()
    await iterator.next()
    current = context(generation: 2)
    coordinator.reconcile()
    await coordinator.usageTask?.value
    let updated = try XCTUnwrap(store.load(.tokens, now: now))
    delayed?.resume(returning: nil)
    await first.value
    XCTAssertEqual(store.load(.tokens, now: now), updated)
    current = nil
    coordinator.reconcile()
    XCTAssertNil(store.load(.tokens, now: now))
    XCTAssertNil(store.load(.conversations, now: now))
  }

  @MainActor
  func testLateCapabilityConfirmationCannotContactAPreviousAccountsComputer() async throws {
    let name = suite
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let store = try XCTUnwrap(HomeWidgetStore(defaults: defaults, isPlaintext: { _ in true }))
    var mac = report
    mac.configs[0].rateLimitsQueryable = nil
    var current = context(usage: ["mac": mac])
    _ = store.apply(.bind(owner))
    let old = try XCTUnwrap(current).snapshot(.limits(HomeWidgetProjection.limits(list, usage: ["mac": mac]).providers),
                                               at: now.addingTimeInterval(-600))
    _ = store.apply(.publish(old))
    let coordinator = HomeWidgetCoordinator(
      read: { current }, write: { _ = store.apply($0) },
      fetchUsage: { _ in XCTFail("Usage widget is not installed"); return nil },
      refreshLimits: { _, _ in XCTFail("Scope changed during the provider lookup") },
      confirmQuery: { profile in
        XCTAssertEqual(profile.machineId, "mac")
        XCTAssertEqual(profile.id, "personal")
        current = nil
        return true
      }, now: { self.now }
    )
    defer { coordinator.background() }
    coordinator.activate(installed: [.limits])
    let lookup = try XCTUnwrap(coordinator.quotaRequests.values.first)
    XCTAssertEqual(store.load(.limits, now: now), old)
    await lookup.value
    XCTAssertEqual(store.load(.limits, now: now), old)
    coordinator.reconcile()
    XCTAssertNil(store.load(.limits, now: now))
  }

  @MainActor
  func testUsageFailureDoesNotBlockQuotaOrConversationPublicationAndCanRetry() async throws {
    let name = suite
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let store = try XCTUnwrap(HomeWidgetStore(defaults: defaults, isPlaintext: { _ in true }))
    func web(_ list: SessionListState, usage: [String: AgentUsage] = [:]) -> Context? {
      Context(account: "me", mode: .plaintext, runtimeUser: "me", runtimeWorkspace: "studio",
              runtimeOwner: "runtime", generation: 1, catalog: .init(cycle: 1, revision: 1, rustBaselineAt: nil),
              list: list, usage: usage)
    }
    var current = web(list, usage: ["mac": report])
    let (responses, feed) = AsyncStream<Result<Data, URLError>>.makeStream()
    feed.yield(.failure(URLError(.networkConnectionLost)))
    feed.yield(.success(Data(timeline.utf8)))
    feed.yield(.failure(URLError(.networkConnectionLost)))
    feed.finish()
    let coordinator = HomeWidgetCoordinator(
      read: { current }, write: { _ = store.apply($0) }, fetchUsage: { _ in
        for await result in responses { return try result.get() }
        return nil
      }, refreshLimits: { _, _ in throw URLError(.timedOut) }, verify: { _, _, _, _ in true }, now: { self.now }
    )
    defer { coordinator.background() }
    coordinator.activate(installed: Set(HomeWidgetKind.allCases))
    await coordinator.checks[.meta]?.value
    await coordinator.checks[.machine("mac")]?.value
    let outbound = Array(coordinator.quotaRequests.values)
    await coordinator.usageTask?.value
    for request in outbound { await request.value }
    let cached = try XCTUnwrap(store.load(.limits, now: now))
    XCTAssertEqual(cached.content, .limits(HomeWidgetProjection.limits(list, usage: ["mac": report]).providers))
    XCTAssertEqual(store.load(.conversations, now: now)?.content, .conversations([]))
    XCTAssertNil(store.load(.tokens, now: now))
    var waiting = list
    waiting.catalog.pendingMachineCatalogs = ["mac"]
    current = web(waiting)
    coordinator.reconcile(force: true)
    await coordinator.usageTask?.value
    XCTAssertEqual(store.load(.limits, now: now), cached)
    let usage = try XCTUnwrap(store.load(.tokens, now: now))
    coordinator.reconcile(force: true)
    await coordinator.usageTask?.value
    XCTAssertEqual(store.load(.tokens, now: now), usage)
    coordinator.background()
    coordinator.reconcile(force: true)
    XCTAssertNil(coordinator.usageTask)
  }
}
