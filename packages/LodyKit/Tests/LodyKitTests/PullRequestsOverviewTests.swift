import Foundation
import LodyCore
import SwiftUI
import UIKit
import XCTest
@testable import LodyKit

@MainActor
final class PullRequestsOverviewTests: XCTestCase {
  func testLayer1InversionNormalizesChildTabsAndComputesSettledUnmerged() {
    let pr = SessionPullRequest(
      repository: "LodyAI/Lody",
      number: 42,
      status: "open",
      ci: "s",
      url: "https://github.com/LodyAI/Lody/pull/42",
      merge: "c"
    )
    let parent = SessionItem(
      id: "parent-1",
      title: "Fix PR Overview",
      status: "idle",
      projectId: "proj-1",
      lastMessageAt: 1_000,
      settledAt: 2_000,
      branchName: "feat/pr-overview",
      machineId: "m-1"
    )
    let childTab = SessionItem(
      id: "tab-1",
      title: "Review tab",
      status: "idle",
      projectId: "proj-1",
      parentSessionId: "parent-1",
      lastMessageAt: 1_500,
      machineId: "m-1",
      pullRequests: [pr]
    )
    let catalog = SessionCatalog(sessions: [parent, childTab])

    let items = PullRequestsOverviewModel.buildSessionPullRequestIndex(catalog: catalog, nowMs: 5_000)
    XCTAssertEqual(items.count, 1)
    let item = items[0]
    XCTAssertEqual(item.key, "https://github.com/lodyai/lody/pull/42")
    XCTAssertEqual(item.linkedSessions.map(\.sessionId), ["parent-1"])
    XCTAssertEqual(item.primarySession?.state, .settled)
    XCTAssertTrue(item.settledButUnmerged)
    XCTAssertTrue(item.needsAttention)
    XCTAssertEqual(item.attentionRank, 1)
    XCTAssertEqual(item.title, "Fix PR Overview")
  }

  func testUnmergedBadgeFollowsAllLinkedChatsWhenReusingTheRow() throws {
    let pr = SessionPullRequest(repository: "acme/widget", number: 19, status: "open")
    let archived = SessionItem(id: "old", archived: true, lastMessageAt: 1_000, pullRequests: [pr])
    var other = SessionItem(id: "new", lastMessageAt: 1_000, settledAt: 2_000, pullRequests: [pr])
    let cell = PullRequestOverviewCell(frame: .zero)
    let archivedLabel = String(localized: "prs.badge.archivedUnmerged", bundle: .lody)
    let settledLabel = String(localized: "prs.badge.settledUnmerged", bundle: .lody)
    func labels(_ view: UIView) -> [String] {
      if let label = view as? UILabel, let text = label.text { return [text] }
      return view.subviews.flatMap(labels)
    }
    func render(_ sessions: [SessionItem], expected: [String]) throws {
      let item = try XCTUnwrap(PullRequestsOverviewModel.buildSessionPullRequestIndex(
        catalog: SessionCatalog(sessions: sessions), nowMs: 5_000
      ).first)
      cell.configure(item: item, showRepoName: false, nowMs: 5_000, archiving: false, actions: .init(
        onOpenSession: { _ in }, onShowAllSessions: { _ in }, onStartConversation: { _ in }, onArchiveSessions: { _ in }
      ))
      XCTAssertEqual(labels(cell.contentView).filter { $0 == archivedLabel || $0 == settledLabel }, expected)
      XCTAssertEqual(item.needsAttention, !expected.isEmpty)
    }

    try render([archived], expected: [archivedLabel])
    try render([archived, other], expected: [settledLabel])
    other.settledAt = nil
    try render([archived, other], expected: [])
    var merged = archived
    merged.pullRequests[0].status = "merged"
    try render([merged], expected: [])
  }

  func testMergedWithActiveSessionsAndTerminalClearsStaleMergeQueue() {
    let pr = SessionPullRequest(
      repository: "LodyAI/Lody",
      number: 99,
      status: "merged",
      url: "https://github.com/LodyAI/Lody/pull/99",
      merge: "q"
    )
    let activeSession = SessionItem(
      id: "s-active",
      title: "Active chat",
      archived: false,
      lastMessageAt: 2_000,
      pullRequests: [pr]
    )
    let archivedSession = SessionItem(
      id: "s-archived",
      title: "Archived chat",
      archived: true,
      lastMessageAt: 1_000,
      pullRequests: [pr]
    )
    let catalog = SessionCatalog(sessions: [activeSession, archivedSession])

    let items = PullRequestsOverviewModel.buildSessionPullRequestIndex(catalog: catalog, nowMs: 5_000)
    XCTAssertEqual(items.count, 1)
    let item = items[0]
    XCTAssertEqual(item.displayStatus, .merged)
    XCTAssertNil(item.merge)
    XCTAssertTrue(item.mergedWithActiveSessions)
    XCTAssertFalse(item.settledButUnmerged)
    XCTAssertFalse(item.allLinkedArchived)
    XCTAssertEqual(item.attentionRank, 6)
    XCTAssertEqual(item.primarySession?.sessionId, "s-active")
  }

  func testGitLabMergeRequestSubgroupAndSelfHostedBaseUrl() {
    let mr = SessionPullRequest(
      repository: "group/sub/service",
      number: 17,
      status: "open",
      provider: "gitlab",
      baseUrl: "https://git.corp.internal",
      url: "https://git.corp.internal/group/sub/service/-/merge_requests/17"
    )
    let session = SessionItem(
      id: "s-gl",
      title: "GitLab MR work",
      lastMessageAt: 3_000,
      pullRequests: [mr]
    )
    let items = PullRequestsOverviewModel.buildSessionPullRequestIndex(
      catalog: SessionCatalog(sessions: [session]),
      nowMs: 5_000
    )
    XCTAssertEqual(items.count, 1)
    XCTAssertEqual(items[0].provider, .gitlab)
    XCTAssertEqual(items[0].formattedNumber, "!17")
    XCTAssertEqual(items[0].url, "https://git.corp.internal/group/sub/service/-/merge_requests/17")
    XCTAssertEqual(items[0].repoKey, "gitlab|https://git.corp.internal|group/sub/service")
  }

  func testLayer2FullOuterJoinEnrichesSessionPrAndAddsRemoteOnly() {
    let localPr = SessionPullRequest(
      repository: "LodyAI/Lody",
      number: 10,
      status: "open",
      url: "https://github.com/LodyAI/Lody/pull/10"
    )
    let session = SessionItem(id: "s1", title: "Session Title", lastMessageAt: 1_000, pullRequests: [localPr])
    let sessionItems = PullRequestsOverviewModel.buildSessionPullRequestIndex(
      catalog: SessionCatalog(sessions: [session]),
      nowMs: 5_000
    )

    let remoteEnriched = RemotePullRequestSummary(
      key: "https://github.com/lodyai/lody/pull/10",
      provider: .github,
      baseUrl: "https://github.com",
      repoFullName: "LodyAI/Lody",
      repoKey: "github|https://github.com|lodyai/lody",
      number: 10,
      url: "https://github.com/LodyAI/Lody/pull/10",
      title: "Official PR Title",
      status: .open,
      displayStatus: .open,
      authorLogin: "octocat",
      headRefName: "feat/x",
      baseRefName: "main",
      updatedAtMs: 4_000,
      ci: "f",
      merge: "c",
      reviewDecision: .changesRequested
    )
    let remoteOnly = RemotePullRequestSummary(
      key: "https://github.com/lodyai/lody/pull/11",
      provider: .github,
      baseUrl: "https://github.com",
      repoFullName: "LodyAI/Lody",
      repoKey: "github|https://github.com|lodyai/lody",
      number: 11,
      url: "https://github.com/LodyAI/Lody/pull/11",
      title: "Unlinked Remote PR",
      status: .open,
      displayStatus: .open,
      updatedAtMs: 3_000
    )

    let merged = PullRequestsOverviewModel.mergeRemotePullRequests(
      sessionItems: sessionItems,
      remotePrs: [remoteEnriched, remoteOnly]
    )
    XCTAssertEqual(merged.count, 2)

    let first = merged.first { $0.number == 10 }!
    XCTAssertEqual(first.source, .both)
    XCTAssertEqual(first.title, "Official PR Title")
    XCTAssertEqual(first.attentionRank, 0)
    XCTAssertEqual(first.linkedSessions.count, 1)

    let second = merged.first { $0.number == 11 }!
    XCTAssertEqual(second.source, .remoteOnly)
    XCTAssertTrue(second.linkedSessions.isEmpty)
  }

  func testFetchPlannerPrivacyAndE2EEBoundaries() {
    let ghRepo = PullRequestOverviewKnownRepo(provider: .github, baseUrl: "https://github.com", repoFullName: "LodyAI/Private")
    let glRepo = PullRequestOverviewKnownRepo(provider: .gitlab, baseUrl: "https://gitlab.com", repoFullName: "org/app")
    let e2eeMachine = PullRequestMachineCandidate(
      machineId: "m-e2ee",
      canListGitHubPrs: true,
      canListGitLabMrs: true,
      localRepoKeys: [ghRepo.repoKey, glRepo.repoKey]
    )
    let plaintextMachine = PullRequestMachineCandidate(
      machineId: "m-plain",
      canListGitHubPrs: false,
      canListGitLabMrs: true,
      localRepoKeys: [glRepo.repoKey]
    )

    // Unknown or locked E2EE fails closed.
    XCTAssertTrue(PullRequestsOverviewModel.planRemoteFetches(
      mode: .unknown, e2eeUnlocked: false, hostedReposSettled: true,
      hostedRepos: ["LodyAI/Private"], candidateRepos: [ghRepo], machineCandidates: [e2eeMachine]
    ).isEmpty)
    XCTAssertTrue(PullRequestsOverviewModel.planRemoteFetches(
      mode: .e2ee, e2eeUnlocked: false, hostedReposSettled: true,
      hostedRepos: [], candidateRepos: [ghRepo], machineCandidates: [e2eeMachine]
    ).isEmpty)

    // Unlocked E2EE NEVER uses hosted GitHub or anonymous public REST.
    let e2eePlans = PullRequestsOverviewModel.planRemoteFetches(
      mode: .e2ee, e2eeUnlocked: true, hostedReposSettled: true,
      hostedRepos: ["LodyAI/Private"], candidateRepos: [ghRepo, glRepo], machineCandidates: [e2eeMachine]
    )
    XCTAssertEqual(e2eePlans, [
      .machineGitHub(repoKey: ghRepo.repoKey, repoFullName: "LodyAI/Private", machineId: "m-e2ee", allowPublicFallback: false),
      .machineGitLab(repoKey: glRepo.repoKey, repoFullName: "org/app", baseUrl: "https://gitlab.com", machineId: "m-e2ee"),
    ])

    // Unlocked E2EE without eligible machines must NOT fall back to public REST.
    XCTAssertTrue(PullRequestsOverviewModel.planRemoteFetches(
      mode: .e2ee, e2eeUnlocked: true, hostedReposSettled: true,
      hostedRepos: [], candidateRepos: [ghRepo], machineCandidates: []
    ).isEmpty)

    // Plaintext before hosted repos settle must NOT probe public REST.
    let unsettledPlaintext = PullRequestsOverviewModel.planRemoteFetches(
      mode: .plaintext, e2eeUnlocked: false, hostedReposSettled: false,
      hostedRepos: [], candidateRepos: [ghRepo, glRepo], machineCandidates: [plaintextMachine]
    )
    XCTAssertEqual(unsettledPlaintext, [
      .machineGitLab(repoKey: glRepo.repoKey, repoFullName: "org/app", baseUrl: "https://gitlab.com", machineId: "m-plain"),
    ])

    // Plaintext after hosted repos settle uses hosted GraphQL for hosted repos, public REST for others.
    let settledPlaintext = PullRequestsOverviewModel.planRemoteFetches(
      mode: .plaintext, e2eeUnlocked: false, hostedReposSettled: true,
      hostedRepos: ["LodyAI/Hosted"],
      candidateRepos: [
        PullRequestOverviewKnownRepo(provider: .github, baseUrl: "https://github.com", repoFullName: "LodyAI/Hosted"),
        ghRepo,
      ],
      machineCandidates: []
    )
    XCTAssertEqual(settledPlaintext, [
      .hosted(repoKey: "github|https://github.com|lodyai/hosted", repoFullName: "LodyAI/Hosted"),
      .publicGitHub(repoKey: ghRepo.repoKey, repoFullName: "LodyAI/Private"),
    ])
  }

  func testSafeHttpUrlRejectsUnsafeSchemesAndCredentials() {
    XCTAssertNil(PullRequestsOverviewModel.safeHttpURL("javascript:alert(1)"))
    XCTAssertNil(PullRequestsOverviewModel.safeHttpURL("//evil.com/path"))
    XCTAssertNil(PullRequestsOverviewModel.safeHttpURL("https://user:pass@github.com/a/b/pull/1"))
    XCTAssertEqual(
      PullRequestsOverviewModel.safeHttpUrlString("https://github.com/LodyAI/Lody/pull/1"),
      "https://github.com/LodyAI/Lody/pull/1"
    )
  }

  func testResolveCreateTargetPrefersOnlineLocalCheckoutThenGitHubOnlyWhenPlaintext() {
    let item = PullRequestsOverviewModel.buildSessionPullRequestIndex(
      catalog: SessionCatalog(sessions: [
        SessionItem(
          id: "s1",
          title: "PR",
          pullRequests: [SessionPullRequest(repository: "LodyAI/Lody", number: 5, status: "open")]
        ),
      ]),
      nowMs: 1_000
    )[0]

    var offlineProject = SessionProject(id: "p-off", name: "Offline", rootPath: "/a", repoFullName: "LodyAI/Lody")
    offlineProject.machineId = "m-off"
    var onlineProject = SessionProject(id: "p-on", name: "Online", rootPath: "/b", repoFullName: "LodyAI/Lody")
    onlineProject.machineId = "m-on"
    let catalog = SessionCatalog(projects: [offlineProject, onlineProject], machineIds: ["m-off", "m-on"])
    let onlineTarget = PullRequestsOverviewModel.resolveCreateTarget(
      for: item,
      catalog: catalog,
      onlineMachineIds: ["m-on"],
      allowHostedGitHub: false
    )
    XCTAssertEqual(onlineTarget.projectId, "p-on")
    XCTAssertEqual(onlineTarget.context, "local")

    // A stale presence event cannot outrank the checkout of a still-paired offline computer.
    var unpaired = catalog
    unpaired.machineIds = ["m-off"]
    let offlineTarget = PullRequestsOverviewModel.resolveCreateTarget(
      for: item, catalog: unpaired, onlineMachineIds: ["m-on"], allowHostedGitHub: true
    )
    XCTAssertEqual(offlineTarget.projectId, "p-off")
    XCTAssertEqual(offlineTarget.machineId, "m-off")

    let plaintextFallback = PullRequestsOverviewModel.resolveCreateTarget(
      for: item,
      catalog: SessionCatalog(),
      onlineMachineIds: [],
      allowHostedGitHub: true
    )
    XCTAssertEqual(plaintextFallback.projectId, "github:LodyAI/Lody")
    XCTAssertEqual(plaintextFallback.context, "github")

    // E2EE / unknown workspaces must NEVER fall back to hosted `github:` targets.
    let e2eeFallback = PullRequestsOverviewModel.resolveCreateTarget(
      for: item,
      catalog: SessionCatalog(),
      onlineMachineIds: [],
      allowHostedGitHub: false
    )
    XCTAssertNil(e2eeFallback.projectId)
    XCTAssertNil(e2eeFallback.context)
  }

  private func prCatalog(owner: String? = nil, rootPath: String = "/widget") -> SessionCatalog {
    var catalog = SessionCatalog(machineIds: ["one", "two", "offline"], machineOwners: ["one": "user"])
    if let owner {
      var checkout = SessionProject(id: "two:local:widget", name: "acme/widget", rootPath: rootPath, repoFullName: "acme/widget")
      checkout.machineId = "two"
      catalog.projects = [checkout]
      catalog.machineOwners["two"] = owner
    }
    return catalog
  }

  private func openPRChat(
    _ catalog: SessionCatalog, latest: SessionCatalog? = nil, provider: PullRequestOverviewProvider = .github,
    mode: WorkspaceContentMode = .plaintext, prefs: CreatePrefs? = nil
  ) throws -> CreateSessionForm {
    let workspace = "pr-create-\(UUID().uuidString)"
    _ = try WorkspaceModePins.shared.observe(workspace, mode: mode, genesis: mode == .e2ee ? "g-test" : nil)
    let base = provider == .gitlab ? "https://git.example.org" : "https://github.com"
    let url = provider == .gitlab ? "\(base)/acme/widget/-/merge_requests/19" : "\(base)/acme/widget/pull/19"
    let pr = RemotePullRequestSummary(
      key: url, provider: provider, baseUrl: base, repoFullName: "acme/widget",
      repoKey: "\(provider.rawValue)|\(base)|acme/widget", number: 19, url: url,
      title: "Unlinked PR", status: .open, displayStatus: .open, updatedAtMs: 1_000
    )
    let item = try XCTUnwrap(PullRequestsOverviewModel.mergeRemotePullRequests(
      sessionItems: [], remotePrs: [pr]
    ).first)
    let options = CreationOptions(sessionId: "new", agents: [
      CreationAgent(id: "a", name: "Codex", machineId: "one", machineName: "Mac", cliType: "builtin", agentType: "codex"),
      CreationAgent(id: "b", name: "Codex", machineId: "two", machineName: "Linux", cliType: "builtin", agentType: "codex"),
    ], capabilities: [])
    let state = SessionListState(
      userId: "user", workspaceId: workspace,
      presence: SettingsMachinePresence(state: "live", onlineMachineIds: ["one", "two"]),
      workspaces: [AuthWorkspace(id: workspace, name: "Test", slug: nil, image: nil, contentMode: mode)],
      catalog: catalog
    )
    let request = PullRequestsOverviewController.createRequest(for: item, in: state)
    XCTAssertEqual(request.initialText, url)
    var form = CreateSessionForm(
      userId: state.userId, workspaceId: workspace, projects: catalog.creatableCreateProjects(),
      machineIds: catalog.machineIds, machineOwners: catalog.machineOwners, workspaceEncrypted: mode == .e2ee, prefs: prefs
    )
    form.open(
      projectId: request.projectId, context: request.context, seeded: request.initialSelection,
      pullRequestRepoKey: request.pullRequestRepoKey, liveCatalog: (latest ?? catalog).createCatalogUpdate
    )
    form.applyOptions(options)
    return form
  }

  private var orders: SessionProject {
    var project = SessionProject(id: "one:local:orders", name: "Orders", rootPath: "/orders", repoFullName: "acme/orders")
    project.machineId = "one"
    return project
  }

  func testPRWithoutCheckoutNeverSubmitsAnUnrelatedProject() async throws {
    for provider in [PullRequestOverviewProvider.gitlab, .github] {
      var catalog = prCatalog(owner: "user", rootPath: "")
      catalog.pendingMachineCatalogs = []
      if provider == .gitlab {
        // The MR is still discoverable through history after the computer was removed.
        catalog.projects[0].repoFullName = nil
        catalog.projects[0].remoteRepo = .init(provider: "gitlab", baseUrl: "https://git.example.org", repoPath: "acme/widget")
        catalog.machineIds = ["one"]
        catalog.machineOwners = ["one": "user"]
      }
      catalog.projects.append(orders)
      let mode: WorkspaceContentMode = provider == .github ? .e2ee : .plaintext
      let url = provider == .github ? "https://github.com/acme/widget/pull/19" : "https://git.example.org/acme/widget/-/merge_requests/19"
      for prefs in [nil, CreatePrefs(projectId: orders.id)] {
        let form = try openPRChat(catalog, provider: provider, mode: mode, prefs: prefs)
        let (page, panel) = try await prPage(form)
        XCTAssertTrue(page.form.current.chat)
        let picker = try XCTUnwrap(panel.panel.cards.first { $0.id == "project" })
        XCTAssertTrue(picker.options.contains { $0.id == orders.id })
        XCTAssertFalse(page.form.current.machines.contains { !catalog.machineIds.contains($0.id) })
        var record: OutboxRecord?
        page.onSubmit = { draft, payload in
          record = draft.flatMap { CreateDraftRecord(draft: $0, payload: payload).record }
        }
        XCTAssertTrue(page.submit(["id": "draft", "text": url]))
        let sent = try XCTUnwrap(record)
        XCTAssertEqual(sent.send["text"]?.string, url)
        XCTAssertEqual(sent.session["projectId"]?.string, "one:unassigned")
        XCTAssertNil(try XCTUnwrap(CreateDraftRecord.selectionSnapshot(from: sent)).projectId)
      }
    }
  }

  func testStartConversationSeedsAnEditableProjectAndKeepsThePRWhenSwitchingMachines() throws {
    var hosted = try openPRChat(prCatalog())
    let machines = try XCTUnwrap(CreateSessionContext.panel(hosted).cards.first { $0.id == "machine" })
    XCTAssertEqual(machines.options.filter { !$0.disabled }.map(\.id), ["one", "two"])
    XCTAssertEqual(machines.options.first { $0.id == "offline" }?.disabled, true)
    XCTAssertEqual(CreateSessionContext.panel(hosted).cards.first { $0.id == "project" }?.title, "acme/widget")
    hosted.applyBranches(CreateBranches(names: ["main", "release"], defaultBranch: "main"))
    hosted.selectBranch("release")
    hosted.selectMachine("two")
    hosted.applyOptions(try XCTUnwrap(hosted.current.options))
    XCTAssertTrue(hosted.canSend)
    let draft = try XCTUnwrap(hosted.draft(sessionId: "new"))
    XCTAssertEqual(draft.agent.machineId, "two")
    XCTAssertEqual(draft.projectId, "github:acme/widget")
    XCTAssertEqual(draft.branch, "release")

    let local = try openPRChat(prCatalog(owner: "user"))
    XCTAssertEqual(CreateSessionContext.panel(local).cards.first { $0.id == "project" }?.title, "acme/widget")
    XCTAssertEqual(local.current.machineId, "two")
    XCTAssertEqual(local.current.projectId, "two:local:widget")
    XCTAssertTrue(local.canSend)
  }

  private func prPage(
    _ form: CreateSessionForm, visibility: (() async throws -> CreateProjectVisibility?)? = nil
  ) async throws -> (CreateSessionController, CreatePanelState) {
    let input = LodyComposerView(frame: .zero)
    let page = CreateSessionController(composer: input.composer, host: input)
    let options = try XCTUnwrap(form.current.options)
    page.form = form
    page.loadOptions = { options }
    page.loadProjectVisibility = visibility
    page.retryDelays = [.zero]
    page.loadViewIfNeeded()
    await page.optionsTask?.value
    await page.visibilityTask?.value
    let panel = try XCTUnwrap(page.children.compactMap { ($0 as? UIHostingController<CreateContextPanel>)?.rootView.state }.first)
    return (page, panel)
  }

  private func submitPR(
    _ page: CreateSessionController, url: String = "https://github.com/acme/widget/pull/19"
  ) throws -> CreateSessionDraft {
    var submitted: CreateSessionDraft?
    page.onSubmit = { draft, _ in submitted = draft }
    XCTAssertTrue(page.submit(["id": "draft", "text": url]))
    return try XCTUnwrap(submitted)
  }

  func testPRMachinePickerMatchesTheRepositoryOrUsesNoProject() async throws {
    var catalog = prCatalog(owner: "user")
    catalog.projects.append(orders)
    catalog.sessions = [SessionItem(id: "recent", title: "Orders", status: "idle", projectId: orders.id, lastMessageAt: 2_000, machineId: "one")]

    let (chat, picker) = try await prPage(openPRChat(catalog))
    picker.onPick("machine", "one")
    XCTAssertTrue(chat.form.current.chat)
    let draft = try submitPR(chat)
    XCTAssertEqual(draft.agent.machineId, "one")
    XCTAssertNil(draft.projectId)

    var match = catalog.projects[0]
    match.machineId = "one"
    match.id = "one:local:widget-mac"
    match.rootPath = "/mac/widget-mac"
    match.remoteRepo = .init(provider: "github", baseUrl: "https://github.com/", repoPath: "Acme/Widget")
    match.repoFullName = nil
    catalog.projects.append(match)
    let (page, panel) = try await prPage(openPRChat(catalog, mode: .e2ee))
    panel.onPick("machine", "one")
    try assertPRCheckout(page.form, match)
    // The same project ID can acquire a different remote while the draft is open.
    var retargeted = catalog
    retargeted.projects[2].remoteRepo?.repoPath = "acme/orders"
    page.form.syncCatalog(retargeted.createCatalogUpdate)
    XCTAssertNil(try XCTUnwrap(page.form.draft(sessionId: "new")).projectId)
    page.form.syncCatalog(catalog.createCatalogUpdate)
    panel.onPick("machine", "two")
    try assertPRCheckout(page.form, catalog.projects[0])
    panel.onPick("machine", "one")
    panel.onPick("project", orders.id)
    page.form.syncCatalog(catalog.createCatalogUpdate)
    XCTAssertEqual(try submitPR(page).projectId, orders.id)
  }

  func testPRMachinePickerDoesNotUseTheRemoteOfAPastSession() async throws {
    // Moving a checkout leaves the old path registered as a perfectly usable plain folder.
    let saved = #"""
    {"catalog":{"machineIds":["one","two"],"machineOwners":{"one":"user","two":"user"},
    "projects":[{"id":"one:local:old","machineId":"one","name":"Old","rootPath":"/old",
      "repoFullName":"acme/widget","remoteRepo":{"provider":"github","baseUrl":"https://github.com","repoPath":"acme/widget"},
      "hasCheckoutRemote":false}],"sessions":[]}}
    """#
    var catalog = try XCTUnwrap(SessionCatalog.decode(saved: Data(saved.utf8)))
    let old = try XCTUnwrap(catalog.projects.first)
    XCTAssertEqual(PullRequestsOverviewModel.knownRepos(from: catalog).map(\.repoFullName), ["acme/widget"])
    let noMatch = try openPRChat(catalog, mode: .e2ee)
    XCTAssertNil(try XCTUnwrap(noMatch.draft(sessionId: "new")).projectId)

    // The folder can also lose its remote after it was selected, without changing its ID.
    var previous = catalog
    previous.projects[0].hasCheckoutRemote = true
    var editing = try openPRChat(previous)
    try assertPRCheckout(editing, old)
    editing.current.worktree = true
    editing.syncCatalog(catalog.createCatalogUpdate)
    let refreshed = try XCTUnwrap(editing.draft(sessionId: "new"))
    XCTAssertNil(refreshed.projectId)
    XCTAssertNil(refreshed.useWorktree)

    let source = try XCTUnwrap(prCatalog(owner: "user").projects.first)
    catalog.projects.insert(source, at: 0)
    catalog.sessions = [
      SessionItem(id: "recent", title: "Earlier work", status: "idle", projectId: old.id, lastMessageAt: 2_000, machineId: "one")
    ]
    let form = try openPRChat(catalog)
    try assertPRCheckout(form, source)
    let (page, panel) = try await prPage(form)
    panel.onPick("machine", "one")
    XCTAssertTrue(page.form.current.chat)
    panel.onPick("project", old.id)
    XCTAssertEqual(try submitPR(page).projectId, old.id)

    var moved = source
    moved.machineId = "one"
    moved.id = "one:local:moved"
    moved.rootPath = "/moved"
    catalog.projects.append(moved)
    let (other, picker) = try await prPage(openPRChat(catalog))
    picker.onPick("machine", "one")
    try assertPRCheckout(other.form, moved)
    XCTAssertEqual(try submitPR(other).projectId, moved.id)
  }

  func testMRMachineSwitchDistinguishesServersAndRespectsNoProject() async throws {
    var catalog = prCatalog(owner: "user")
    catalog.projects[0].repoFullName = nil
    catalog.projects[0].remoteRepo = .init(provider: "gitlab", baseUrl: "https://git.example.org", repoPath: "acme/widget")
    var other = catalog.projects[0]
    other.id = "one:local:widget"
    other.machineId = "one"
    other.remoteRepo?.baseUrl = "https://other.example.org"
    catalog.projects.append(other)

    let (page, panel) = try await prPage(openPRChat(catalog, provider: .gitlab))
    panel.onPick("machine", "one")
    XCTAssertTrue(page.form.current.chat)
    panel.onPick("machine", "two")
    XCTAssertEqual(page.form.current.projectId, "two:local:widget")
    panel.onPick("machine", "one")
    panel.onPick("project", CreateSessionContext.chatOption)
    panel.onPick("machine", "two")
    XCTAssertNil(try submitPR(page, url: "https://git.example.org/acme/widget/-/merge_requests/19").projectId)
  }

  func testPRChatCanChooseTheOnlyComputerAfterUnpairing() async throws {
    let full = prCatalog(owner: "user")
    var retired = prCatalog(owner: "user", rootPath: "")
    retired.machineIds = ["one"]
    retired.machineOwners = ["one": "user"]
    var options = try XCTUnwrap(openPRChat(full).current.options)
    options.agents.removeAll { $0.machineId == "two" }

    // The history row still identifies the repository, but no longer identifies a usable checkout.
    var fresh = try openPRChat(retired)
    fresh.applyOptions(options)
    fresh.applyBranches(CreateBranches(names: ["main"], defaultBranch: "main"))
    XCTAssertEqual(fresh.draft(sessionId: "new")?.projectId, "github:acme/widget")
    XCTAssertEqual(fresh.current.machine?.id, "one")

    for duringPrefs in [true, false] {
      let form = try openPRChat(full, latest: duringPrefs ? retired : full)
      let (page, panel) = try await prPage(form)
      if !duringPrefs {
        page.form.current.worktree = true
        page.liveCatalog = { retired.createCatalogUpdate }
        NotificationCenter.default.post(name: .lodyCatalogDidChange, object: nil)
      }
      // A late options read from before unpairing must not authorize the removed computer.
      page.form.applyOptions(try XCTUnwrap(form.current.options))
      XCTAssertTrue(page.form.current.machineId.isEmpty)
      XCTAssertNil(page.form.current.machine)
      XCTAssertFalse(page.form.canSend)
      XCTAssertNil(page.form.draft(sessionId: "new"))
      page.form.applyOptions(options)
      page.render()
      XCTAssertFalse(page.form.canSend)
      let picker = try XCTUnwrap(panel.panel.cards.first { $0.id == "machine" })
      XCTAssertEqual(picker.options.filter { !$0.disabled }.map(\.id), ["one"])
      panel.onPick("machine", "one")
      page.form.syncCatalog(full.createCatalogUpdate)
      page.form.applyOptions(try XCTUnwrap(form.current.options))
      let draft = try submitPR(page)
      XCTAssertEqual(draft.agent.machineId, "one")
      XCTAssertNil(draft.projectId)
      XCTAssertNil(draft.useWorktree)
    }
  }

  func testPRChatOffersTheOnlyNewComputerWhenOptionsArriveBeforeMembership() async throws {
    var empty = prCatalog()
    empty.machineIds = []
    empty.machineOwners = [:]
    let (page, panel) = try await prPage(openPRChat(empty))
    page.form.applyBranches(CreateBranches(names: ["main"], defaultBranch: "main"))
    XCTAssertFalse(page.form.canSend)
    let paired = SessionCatalog(machineIds: ["one"], machineOwners: ["one": "user"])
    page.liveCatalog = { paired.createCatalogUpdate }
    NotificationCenter.default.post(name: .lodyCatalogDidChange, object: nil)
    let picker = try XCTUnwrap(panel.panel.cards.first { $0.id == "machine" })
    let computer = try XCTUnwrap(picker.options.first { !$0.disabled })
    panel.onPick("machine", computer.id)
    let draft = try submitPR(page)
    XCTAssertEqual(draft.agent.machineId, "one")
    XCTAssertEqual(draft.projectId, "github:acme/widget")
    XCTAssertEqual(draft.branch, "main")
  }

  func testPRChatRetriesVisibilityIndependentlyAndHonorsTheResult() async throws {
    let catalog = prCatalog(owner: "teammate")
    let project = try XCTUnwrap(catalog.projects.first)
    for shared in [true, false] {
      var timeout = true
      let (page, _) = try await prPage(openPRChat(catalog)) {
        if timeout {
          timeout = false
          throw URLError(.timedOut)
        }
        return CreateProjectVisibility(sharedProjectIds: shared ? [project.id] : [])
      }
      XCTAssertTrue(page.visibilityLoaded)
      let draft = try submitPR(page)
      XCTAssertEqual(draft.agent.machineId, "two")
      XCTAssertEqual(draft.projectId, shared ? project.id : nil)
    }
  }

  func testPRChatVisibilityExhaustionOffersRetryWithoutOverridingANewerChoice() async throws {
    let catalog = prCatalog(owner: "teammate")
    let project = try XCTUnwrap(catalog.projects.first)
    for changeMachine in [false, true] {
      let (page, panel) = try await prPage(openPRChat(catalog)) { throw URLError(.timedOut) }
      let picker = try XCTUnwrap(panel.panel.cards.first { $0.id == "project" })
      XCTAssertFalse(picker.loading)
      XCTAssertNotEqual(picker.title, project.name)
      XCTAssertFalse(picker.options.contains { $0.id == project.id })
      XCTAssertFalse(page.form.canSend)
      XCTAssertNil(page.form.draft(sessionId: "new"))
      let retry = try XCTUnwrap(picker.options.first { $0.id == CreateSessionContext.retryVisibilityOption })
      page.loadProjectVisibility = { CreateProjectVisibility(sharedProjectIds: [project.id]) }
      panel.onPick("project", retry.id)
      // A foreground refresh must join the in-flight read even if connectivity drops again.
      page.loadProjectVisibility = { throw URLError(.timedOut) }
      page.loadVisibility()
      if changeMachine { panel.onPick("machine", "one") }
      await page.visibilityTask?.value
      XCTAssertTrue(page.visibilityLoaded)
      let draft = try submitPR(page)
      XCTAssertEqual(draft.agent.machineId, changeMachine ? "one" : "two")
      XCTAssertEqual(draft.projectId, changeMachine ? nil : project.id)
    }
  }

  private func assertPRCheckout(_ form: CreateSessionForm, _ checkout: SessionProject, worktree: Bool = false) throws {
    XCTAssertEqual(CreateSessionContext.panel(form).cards.first { $0.id == "project" }?.title, checkout.name)
    XCTAssertTrue(form.canSend)
    let draft = try XCTUnwrap(form.draft(sessionId: "new"))
    let record = try XCTUnwrap(CreateDraftRecord(draft: draft, payload: ["text": "https://github.com/acme/widget/pull/19"]).record)
    XCTAssertEqual(record.session["machineId"]?.string, checkout.machineId)
    XCTAssertEqual(record.session["projectId"]?.string, checkout.id)
    let creation = try XCTUnwrap(CreateDraftRecord.selectionSnapshot(from: record))
    XCTAssertEqual(creation.machineId, checkout.machineId)
    XCTAssertEqual(creation.projectId, checkout.id)
    XCTAssertEqual(creation.useWorktree == true, worktree)
  }

  func testPRChatKeepsTheCheckoutAndWorktreeAcrossRuntimeRestart() throws {
    var full = prCatalog(owner: "user")
    full.pendingMachineCatalogs = ["one"]
    let checkout = try XCTUnwrap(full.projects.first)
    var initial = try openPRChat(full)
    initial.current.worktree = true
    let options = try XCTUnwrap(initial.current.options)

    // The new runtime publishes :meta before :mf:two. Only a project with prior sessions
    // has a history row while its folder is missing.
    let metadata = #"{"catalog":{"projects":[],"sessions":[],"machineIds":["one","two"],"machineOwners":{"two":"user"},"pendingMachineCatalogs":["two"]}}"#
    let partial = try XCTUnwrap(SessionCatalog.decode(saved: Data(metadata.utf8)))
    var history = partial
    history.projects = prCatalog(owner: "user", rootPath: "").projects
    for snapshot in [partial, history] {
      var form = initial
      form.syncCatalog(snapshot.createCatalogUpdate)
      form.applyOptions(options)
      form.applyProjectVisibility(CreateProjectVisibility(ownedMachineIds: ["two"]))
      XCTAssertEqual(form.current.projectId, checkout.id)
      XCTAssertEqual(form.current.machineId, checkout.machineId)
      XCTAssertEqual(CreateSessionContext.panel(form).cards.first { $0.id == "project" }?.loading, true)
      XCTAssertFalse(form.canSend)
      XCTAssertNil(form.draft(sessionId: options.sessionId))
      form.syncCatalog(full.createCatalogUpdate)
      try assertPRCheckout(form, checkout, worktree: true)
    }
  }

  func testPRChatRespectsRemovalDenialAndUserChangesDuringRestart() throws {
    let full = prCatalog(owner: "teammate")
    let checkout = try XCTUnwrap(full.projects.first)
    let shared = CreateProjectVisibility(sharedProjectIds: [checkout.id])
    var form = try openPRChat(full)
    form.applyProjectVisibility(shared)
    form.current.worktree = true
    var history = prCatalog(owner: "teammate", rootPath: "")
    history.pendingMachineCatalogs = ["one", "two"]
    form.syncCatalog(history.createCatalogUpdate)
    XCTAssertEqual(form.current.projectId, checkout.id)
    XCTAssertFalse(form.canSend)

    // The same pathless row means removal once this computer has finished syncing.
    var removed = form
    history.pendingMachineCatalogs = ["one"]
    removed.syncCatalog(history.createCatalogUpdate)
    var denied = form
    denied.applyProjectVisibility(CreateProjectVisibility())
    var changed = form
    changed.selectMachine("one")
    for var dropped in [removed, denied, changed] {
      XCTAssertTrue(dropped.current.chat)
      XCTAssertFalse(dropped.current.worktree)
      dropped.syncCatalog(full.createCatalogUpdate)
      dropped.applyProjectVisibility(shared)
      XCTAssertNil(try XCTUnwrap(dropped.draft(sessionId: "new")).projectId)
    }
    XCTAssertEqual(changed.current.machineId, "one")
  }

  func testPRChatWaitsForTheMatchingMachineDirectoryBeforeCreatingTheSession() throws {
    // Session history identifies the repository before the computer publishes its folder.
    for owner in ["user", "teammate"] {
      let history = prCatalog(owner: owner, rootPath: "")
      let synced = prCatalog(owner: owner)
      let checkout = try XCTUnwrap(synced.projects.first)
      let access = owner == "user"
        ? CreateProjectVisibility(ownedMachineIds: ["two"])
        : CreateProjectVisibility(sharedProjectIds: [checkout.id])
      let initial = try openPRChat(history)
      XCTAssertEqual(initial.current.machineId, checkout.machineId)
      XCTAssertTrue(initial.availableProjects.isEmpty)
      XCTAssertFalse(initial.canSend)
      XCTAssertNil(initial.draft(sessionId: "new"))

      for visibilityFirst in [true, false] {
        var form = initial
        if visibilityFirst { form.applyProjectVisibility(access) }
        form.syncCatalog(history.createCatalogUpdate)
        XCTAssertEqual(form.current.projectId, checkout.id)
        XCTAssertEqual(CreateSessionContext.panel(form).cards.first { $0.id == "project" }?.loading, true)
        XCTAssertFalse(form.canSend)
        XCTAssertNil(form.draft(sessionId: "new"))
        form.syncCatalog(synced.createCatalogUpdate)
        if !visibilityFirst {
          if owner == "teammate" { XCTAssertFalse(form.canSend) }
          form.applyProjectVisibility(access)
        }
        try assertPRCheckout(form, checkout)
      }
    }
  }

  func testPRChatKeepsTheSharedCheckoutAcrossCatalogAndVisibilityUpdates() throws {
    let catalog = prCatalog(owner: "teammate")
    let initial = try openPRChat(catalog)
    let checkout = try XCTUnwrap(catalog.projects.first)
    let shared = CreateProjectVisibility(sharedProjectIds: [checkout.id])
    let picker = try XCTUnwrap(CreateSessionContext.panel(initial).cards.first { $0.id == "project" })
    XCTAssertTrue(picker.loading)
    XCTAssertTrue(picker.options.contains { $0.id == CreateSessionContext.chatOption })
    XCTAssertTrue(initial.availableProjects.isEmpty)
    XCTAssertFalse(initial.canSend)
    XCTAssertNil(initial.draft(sessionId: "new"))

    for catalogFirst in [true, false] {
      var form = initial
      if !catalogFirst { form.applyProjectVisibility(shared) }
      form.syncCatalog(catalog.createCatalogUpdate)
      if catalogFirst {
        XCTAssertFalse(form.canSend)
        XCTAssertNil(form.draft(sessionId: "new"))
        form.applyProjectVisibility(shared)
      }
      try assertPRCheckout(form, checkout)
    }
  }

  func testPRChatDropsDeniedOrRemovedCheckoutsAndRespectsUserChanges() throws {
    let initial = try openPRChat(prCatalog(owner: "teammate"))
    let shared = CreateProjectVisibility(sharedProjectIds: ["two:local:widget"])

    var denied = initial
    denied.current.worktree = true
    denied.applyProjectVisibility(CreateProjectVisibility())
    XCTAssertTrue(denied.current.chat)
    XCTAssertFalse(denied.current.worktree)
    XCTAssertTrue(denied.availableProjects.isEmpty)

    var removed = initial
    removed.syncCatalog(prCatalog().createCatalogUpdate)
    removed.applyProjectVisibility(shared)
    XCTAssertTrue(removed.current.chat)

    var changed = initial
    changed.selectProject(nil)
    changed.selectMachine("one")
    XCTAssertTrue(changed.canSend)
    changed.applyProjectVisibility(shared)
    let draft = try XCTUnwrap(changed.draft(sessionId: "new"))
    XCTAssertEqual(draft.agent.machineId, "one")
    XCTAssertNil(draft.projectId)
  }

  func testLatePRDirectoryCannotRestoreADroppedSelection() throws {
    let history = prCatalog(owner: "teammate", rootPath: "")
    let initial = try openPRChat(history)
    let synced = prCatalog(owner: "teammate").createCatalogUpdate
    let shared = CreateProjectVisibility(sharedProjectIds: ["two:local:widget"])

    var denied = initial
    denied.applyProjectVisibility(CreateProjectVisibility())
    var removed = initial
    var noCheckout = history
    noCheckout.projects = []
    removed.syncCatalog(noCheckout.createCatalogUpdate)
    let removedBeforeOpen = try openPRChat(history, latest: noCheckout)
    var unpaired = initial
    var noComputer = history
    noComputer.machineIds.removeAll { $0 == "two" }
    unpaired.syncCatalog(noComputer.createCatalogUpdate)
    unpaired.syncCatalog(synced)
    XCTAssertNil(unpaired.draft(sessionId: "new"))
    unpaired.selectMachine("one")
    var deleted = initial
    deleted.syncCatalog(synced)
    deleted.syncCatalog(history.createCatalogUpdate)
    var chat = initial
    chat.selectProject(nil)
    for var form in [denied, removed, removedBeforeOpen, unpaired, deleted, chat] {
      XCTAssertTrue(form.current.chat)
      form.syncCatalog(synced)
      form.applyProjectVisibility(shared)
      XCTAssertNil(try XCTUnwrap(form.draft(sessionId: "new")).projectId)
    }

    var switched = initial
    switched.selectMachine("one")
    switched.applyProjectVisibility(shared)
    switched.syncCatalog(synced)
    let draft = try XCTUnwrap(switched.draft(sessionId: "new"))
    XCTAssertEqual(draft.agent.machineId, "one")
    XCTAssertNil(draft.projectId)
  }

  func testPlaintextGitHubSinksFailClosedForEncryptedAndUnknownWorkspaces() async {
    let e2eeWorkspace = "ws-p0-e2ee-\(UUID().uuidString)"
    let unknownWorkspace = "ws-p0-unknown-\(UUID().uuidString)"
    _ = try? WorkspaceModePins.shared.observe(e2eeWorkspace, mode: .e2ee, genesis: "g-test")

    for ws in [e2eeWorkspace, unknownWorkspace] {
      do {
        _ = try await GitHubCloud.repositories(workspace: ws)
        XCTFail("Expected GitHubCloud.repositories to block workspace \(ws)")
      } catch WorkspaceContentError.blocked {
        // Expected fail-closed.
      } catch {
        XCTFail("Unexpected error for repositories(\(ws)): \(error)")
      }

      do {
        _ = try await GitHubCloud.branches(workspace: ws, repo: "LodyAI/Secret", page: 1)
        XCTFail("Expected GitHubCloud.branches to block workspace \(ws)")
      } catch WorkspaceContentError.blocked {
        // Expected fail-closed.
      } catch {
        XCTFail("Unexpected error for branches(\(ws)): \(error)")
      }

      do {
        _ = try await GitHubPullRequests.fetchRepoPullRequests(workspaceId: ws, repository: "LodyAI/Secret", states: .open)
        XCTFail("Expected fetchRepoPullRequests to block workspace \(ws)")
      } catch WorkspaceContentError.blocked {
        // Expected fail-closed.
      } catch {
        XCTFail("Unexpected error for fetchRepoPullRequests(\(ws)): \(error)")
      }

      do {
        _ = try await GitHubPullRequests.fetchPublicRepoPullRequests(workspaceId: ws, repository: "LodyAI/Secret", states: .open)
        XCTFail("Expected fetchPublicRepoPullRequests to block workspace \(ws)")
      } catch WorkspaceContentError.blocked {
        // Expected fail-closed.
      } catch {
        XCTFail("Unexpected error for fetchPublicRepoPullRequests(\(ws)): \(error)")
      }
    }
  }

  func testStoreSkipsUnrelatedChangesButTracksTabOwnerAndPendingRows() {
    let id = "ws-pr-index-\(UUID().uuidString)"
    _ = try? WorkspaceModePins.shared.observe(id, mode: .plaintext)
    let workspace = AuthWorkspace(id: id, name: "Test", slug: nil, image: nil, contentMode: .plaintext)
    let pr = SessionPullRequest(repository: "LodyAI/Lody", number: 42, status: "open")
    let box = StateBox(SessionListState(
      userId: "u1", workspaceId: id, workspaces: [workspace],
      catalog: SessionCatalog(sessions: [
        SessionItem(id: "tab", title: "Review", parentSessionId: "parent", pullRequests: [pr]),
        SessionItem(id: "parent", title: "First")
      ]),
      catalogRevision: 1
    ))
    let source = SessionSource(changes: [], read: { box.value }, write: { _, _, _ in })
    let service = PullRequestsOverviewService(
      listHostedRepos: { _ in [] }, fetchHostedPrs: { _, _, _ in [] },
      fetchPublicPrs: { _, _, _ in [] }, gitHosts: { _, _ in .init(machines: []) }
    )
    let store = PullRequestsOverviewStore(source: source, service: service)
    var updates = 0
    store.watch(box) { updates += 1 }
    XCTAssertTrue(store.loadingRemote)
    box.value.connected = false
    store.catalogChanged()
    box.value.catalog.sessions.append(SessionItem(id: "other", title: "Other"))
    box.value.catalogRevision = 2
    store.catalogChanged()
    XCTAssertEqual(updates, 0)
    XCTAssertEqual(store.sessionItems.first?.primarySession?.title, "First")

    box.value.catalog.sessions[1].title = "Renamed"
    box.value.catalogRevision = 3
    store.catalogChanged()
    XCTAssertEqual(updates, 1)
    XCTAssertEqual(store.sessionItems.first?.primarySession?.title, "Renamed")
    box.value.pendingSessionIds = ["parent"]
    box.value.catalog.sessions[1].title = "Pending"
    store.catalogChanged()
    XCTAssertEqual(store.sessionItems.first?.primarySession?.title, "Pending")
    box.value.pendingSessionIds = []
    box.value.catalog.sessions[1].title = "Renamed"
    store.catalogChanged()
    XCTAssertEqual(store.sessionItems.first?.primarySession?.title, "Renamed")
    box.value.catalogRevision = nil
    box.value.catalog.sessions[0].pullRequests = []
    store.catalogChanged()
    XCTAssertTrue(store.sessionItems.isEmpty)
    let previous = updates
    box.value.presence = SettingsMachinePresence(state: "live", onlineMachineIds: ["m1"])
    store.catalogChanged()
    XCTAssertEqual(updates, previous + 1)
  }

  func testBackgroundDefersPRUpdatesUntilActiveButClearsOldScope() {
    let id = "ws-pr-background-\(UUID().uuidString)"
    _ = try? WorkspaceModePins.shared.observe(id, mode: .plaintext)
    let workspace = AuthWorkspace(id: id, name: "Test", slug: nil, image: nil, contentMode: .plaintext)
    let pr = SessionPullRequest(repository: "LodyAI/Lody", number: 42, status: "open")
    let box = StateBox(SessionListState(
      userId: "u", workspaceId: id, workspaces: [workspace],
      catalog: SessionCatalog(sessions: [SessionItem(id: "s", title: "Initial", pullRequests: [pr])]),
      catalogRevision: 1
    ))
    let source = SessionSource(changes: [], read: { box.value }, write: { _, _, _ in })
    let service = PullRequestsOverviewService(
      listHostedRepos: { _ in [] }, fetchHostedPrs: { _, _, _ in [] },
      fetchPublicPrs: { _, _, _ in [] }, gitHosts: { _, _ in .init(machines: []) }
    )
    let store = PullRequestsOverviewStore(source: source, service: service)
    let center = NotificationCenter.default
    XCTAssertTrue(store.loadingRemote)
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    for revision in 2...4 {
      box.value.catalog.sessions[0].title = "Title \(revision)"
      box.value.catalogRevision = revision
      store.catalogChanged()
      store.refreshRemote()
      XCTAssertFalse(store.loadingRemote)
      XCTAssertEqual(store.sessionItems.first?.primarySession?.title, "Initial")
    }
    center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    XCTAssertEqual(store.sessionItems.first?.primarySession?.title, "Title 4")
    XCTAssertTrue(store.loadingRemote)
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    box.value = SessionListState()
    store.catalogChanged()
    XCTAssertTrue(store.sessionItems.isEmpty)
    XCTAssertTrue(store.mergedItems.isEmpty)
    XCTAssertTrue(store.groups.isEmpty)
    XCTAssertFalse(store.loadingRemote)
    center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
  }

  func testLinkedSessionCacheExpiresAfterHeartbeatAndSnooze() {
    let pr = SessionPullRequest(repository: "LodyAI/Lody", number: 42, status: "open")
    let catalog = SessionCatalog(sessions: [SessionItem(
      id: "s", title: "Test", status: "running", lastRunningSeen: 1000,
      snoozedUntil: 100_000, pullRequests: [pr]
    )])
    func inputs(_ now: Double) -> (links: [PullRequestsOverviewModel.SessionLink], nextChange: Double) {
      PullRequestsOverviewModel.sessionInputs(catalog: catalog, nowMs: now, defaultSessionTitle: "")
    }
    let running = inputs(91_000)
    XCTAssertEqual(running.links.first?.owner.state, .working)
    XCTAssertEqual(running.nextChange, Double(91_000).nextUp)
    let later = inputs(running.nextChange)
    XCTAssertEqual(later.links.first?.owner.state, .later)
    XCTAssertEqual(later.nextChange, 100_000)
    let expired = inputs(later.nextChange)
    XCTAssertEqual(expired.links.first?.owner.state, .focus)
    XCTAssertEqual(expired.nextChange, .infinity)
  }

  func testStoreModeDegradationCancelsInflightFetchAndWipesPlaintextState() async {
    let wsId = "ws-p0-degrade-\(UUID().uuidString)"
    _ = try? WorkspaceModePins.shared.observe(wsId, mode: .plaintext)

    var currentWorkspace = AuthWorkspace(id: wsId, name: "Test", slug: nil, image: nil, contentMode: .plaintext)
    let stateBox = StateBox(SessionListState(
      userId: "u1",
      workspaceId: wsId,
      workspaces: [currentWorkspace],
      catalog: SessionCatalog()
    ))
    let source = SessionSource(
      changes: [],
      read: { stateBox.value },
      write: { _, _, _ in }
    )

    let releaseFirstBatch = AsyncGate()
    let initialLoaded = expectation(description: "initial plaintext load")
    var initialFulfilled = false
    let secondFetchEntered = expectation(description: "second fetch entered")
    let secondFetchCancelled = expectation(description: "second fetch cancelled")
    var hostedFetchCount = 0
    var cancelledDuringFetch = false
    let samplePr = RemotePullRequestSummary(
      key: "https://github.com/lodyai/lody/pull/42",
      provider: .github,
      baseUrl: "https://github.com",
      repoFullName: "LodyAI/Lody",
      repoKey: "github|https://github.com|lodyai/lody",
      number: 42,
      url: "https://github.com/LodyAI/Lody/pull/42",
      title: "Plaintext PR",
      status: .open,
      displayStatus: .open,
      updatedAtMs: 5_000
    )

    let service = PullRequestsOverviewService(
      listHostedRepos: { _ in ["LodyAI/Lody"] },
      fetchHostedPrs: { _, _, _ in
        hostedFetchCount += 1
        if hostedFetchCount == 2 {
          secondFetchEntered.fulfill()
          do {
            try await releaseFirstBatch.wait()
          } catch is CancellationError {
            cancelledDuringFetch = true
            secondFetchCancelled.fulfill()
            throw CancellationError()
          }
        }
        return [samplePr]
      },
      fetchPublicPrs: { _, _, _ in [] },
      gitHosts: { _, _ in .init(machines: []) }
    )

    let store = PullRequestsOverviewStore(
      source: source,
      service: service,
      retrySleep: { _ in }
    )
    let watcherOwner = NSObject()
    store.watch(watcherOwner) {
      if !initialFulfilled && !store.hostedRepoKeys.isEmpty {
        initialFulfilled = true
        initialLoaded.fulfill()
      }
    }
    if !initialFulfilled && !store.hostedRepoKeys.isEmpty {
      initialFulfilled = true
      initialLoaded.fulfill()
    }
    await fulfillment(of: [initialLoaded], timeout: 5.0)
    XCTAssertEqual(store.hostedRepoKeys, ["github|https://github.com|lodyai/lody"])
    XCTAssertEqual(store.mergedItems.count, 1)

    // Start a second refresh that suspends mid-flight, then degrade the SAME workspace to E2EE.
    store.refreshRemote(force: true)
    await fulfillment(of: [secondFetchEntered], timeout: 5.0)
    XCTAssertEqual(hostedFetchCount, 2)

    currentWorkspace = AuthWorkspace(id: wsId, name: "Test", slug: nil, image: nil, contentMode: .e2ee)
    stateBox.value = SessionListState(
      userId: "u1",
      workspaceId: wsId,
      workspaces: [currentWorkspace],
      catalog: SessionCatalog()
    )
    _ = try? WorkspaceModePins.shared.observe(wsId, mode: .e2ee, genesis: "g-degraded")
    store.catalogChanged()
    await fulfillment(of: [secondFetchCancelled], timeout: 5.0)

    XCTAssertTrue(cancelledDuringFetch)
    XCTAssertTrue(store.hostedRepoKeys.isEmpty)
    XCTAssertTrue(store.mergedItems.isEmpty)
    XCTAssertFalse(store.loadingRemote)
    _ = watcherOwner
  }

  func testPullRequestsIsFirstClassHomeTab() {
    XCTAssertEqual(HomeTab.allCases, [.chats, .today, .pullRequests, .schedules, .settings])
    XCTAssertEqual(HomeTab.pullRequests.icon, .pullRequest)
  }
}

@MainActor
private final class StateBox {
  var value: SessionListState
  init(_ value: SessionListState) { self.value = value }
}

private actor AsyncGate {
  private var opened = false
  private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]

  func wait() async throws {
    if opened { return }
    let id = UUID()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
        if opened {
          cont.resume()
        } else {
          waiters[id] = cont
        }
      }
    } onCancel: {
      Task { await self.cancel(id: id) }
    }
  }

  private func cancel(id: UUID) {
    if let cont = waiters.removeValue(forKey: id) {
      cont.resume(throwing: CancellationError())
    }
  }

  func open() {
    opened = true
    let all = waiters.values
    waiters.removeAll()
    for cont in all {
      cont.resume()
    }
  }
}
