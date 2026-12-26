import Foundation
import LodyCore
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
    let catalog = SessionCatalog(projects: [offlineProject, onlineProject])
    let onlineTarget = PullRequestsOverviewModel.resolveCreateTarget(
      for: item,
      catalog: catalog,
      onlineMachineIds: ["m-on"],
      allowHostedGitHub: false
    )
    XCTAssertEqual(onlineTarget.projectId, "p-on")
    XCTAssertEqual(onlineTarget.context, "local")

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

  private func openPRChat(checkoutOwner: String? = nil) throws -> CreateSessionForm {
    let workspace = "pr-create-\(UUID().uuidString)"
    _ = try WorkspaceModePins.shared.observe(workspace, mode: .plaintext)
    let repo = "acme/widget"
    let pr = SessionPullRequest(repository: repo, number: 19, status: "open")
    let item = try XCTUnwrap(PullRequestsOverviewModel.buildSessionPullRequestIndex(
      catalog: SessionCatalog(sessions: [SessionItem(id: "s", pullRequests: [pr])]), nowMs: 1_000
    ).first)
    let options = CreationOptions(sessionId: "new", agents: [
      CreationAgent(id: "a", name: "Codex", machineId: "one", machineName: "Mac", cliType: "builtin", agentType: "codex"),
      CreationAgent(id: "b", name: "Codex", machineId: "two", machineName: "Linux", cliType: "builtin", agentType: "codex"),
    ], capabilities: [])
    var catalog = SessionCatalog(machineIds: ["one", "two", "offline"], machineOwners: ["one": "user"])
    if let checkoutOwner {
      var checkout = SessionProject(id: "two:local:widget", name: repo, rootPath: "/widget", repoFullName: repo)
      checkout.machineId = "two"
      catalog.projects = [checkout]
      catalog.machineOwners["two"] = checkoutOwner
    }
    let state = SessionListState(
      userId: "user", workspaceId: workspace,
      presence: SettingsMachinePresence(state: "live", onlineMachineIds: ["one", "two"]),
      workspaces: [AuthWorkspace(id: workspace, name: "Test", slug: nil, image: nil, contentMode: .plaintext)],
      catalog: catalog
    )
    let request = PullRequestsOverviewController.createRequest(for: item, in: state)
    XCTAssertEqual(request.initialText, "https://github.com/acme/widget/pull/19")
    var form = CreateSessionForm(
      userId: state.userId, workspaceId: workspace, projects: catalog.creatableCreateProjects(),
      machineIds: catalog.machineIds, machineOwners: catalog.machineOwners
    )
    form.open(projectId: request.projectId, context: request.context, seeded: request.initialSelection)
    form.applyOptions(options)
    let machines = try XCTUnwrap(CreateSessionContext.panel(form).cards.first { $0.id == "machine" })
    XCTAssertEqual(machines.options.filter { !$0.disabled }.map(\.id), ["one", "two"])
    XCTAssertEqual(machines.options.first { $0.id == "offline" }?.disabled, true)
    return form
  }

  func testStartConversationSeedsAnEditableProjectAndKeepsThePRWhenSwitchingMachines() throws {
    var hosted = try openPRChat()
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

    let local = try openPRChat(checkoutOwner: "user")
    XCTAssertEqual(CreateSessionContext.panel(local).cards.first { $0.id == "project" }?.title, "acme/widget")
    XCTAssertEqual(local.current.machineId, "two")
    XCTAssertEqual(local.current.projectId, "two:local:widget")
    XCTAssertTrue(local.canSend)
  }

  func testPRChatKeepsTheSharedCheckoutAcrossCatalogAndVisibilityUpdates() throws {
    let initial = try openPRChat(checkoutOwner: "teammate")
    let checkout = try XCTUnwrap(initial.projects.first)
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
      form.syncCatalog(
        projects: initial.projects, machineIds: initial.machineIds, machineNames: [:],
        machineOs: [:], machineOwners: initial.machineOwners
      )
      if catalogFirst {
        XCTAssertFalse(form.canSend)
        XCTAssertNil(form.draft(sessionId: "new"))
        form.applyProjectVisibility(shared)
      }
      XCTAssertEqual(CreateSessionContext.panel(form).cards.first { $0.id == "project" }?.title, checkout.name)
      XCTAssertTrue(form.canSend)
      let draft = try XCTUnwrap(form.draft(sessionId: "new"))
      let record = try XCTUnwrap(CreateDraftRecord(draft: draft, payload: ["text": "Review this PR"]).record)
      XCTAssertEqual(record.session["machineId"]?.string, checkout.machineId)
      XCTAssertEqual(record.session["projectId"]?.string, checkout.id)
      XCTAssertEqual(CreateDraftRecord.selectionSnapshot(from: record)?.projectId, checkout.id)
    }
  }

  func testPRChatDropsDeniedOrRemovedCheckoutsAndRespectsUserChanges() throws {
    let initial = try openPRChat(checkoutOwner: "teammate")
    let shared = CreateProjectVisibility(sharedProjectIds: ["two:local:widget"])

    var denied = initial
    denied.current.worktree = true
    denied.applyProjectVisibility(CreateProjectVisibility())
    XCTAssertTrue(denied.current.chat)
    XCTAssertFalse(denied.current.worktree)
    XCTAssertTrue(denied.availableProjects.isEmpty)

    var removed = initial
    removed.syncCatalog(
      projects: [], machineIds: initial.machineIds, machineNames: [:],
      machineOs: [:], machineOwners: initial.machineOwners
    )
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
