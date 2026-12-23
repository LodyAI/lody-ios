import Foundation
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

  func testResolveCreateTargetPrefersOnlineLocalCheckoutThenGitHub() {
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
    let onlineTarget = PullRequestsOverviewModel.resolveCreateTarget(for: item, catalog: catalog, onlineMachineIds: ["m-on"])
    XCTAssertEqual(onlineTarget.projectId, "p-on")
    XCTAssertEqual(onlineTarget.context, "local")

    let fallbackTarget = PullRequestsOverviewModel.resolveCreateTarget(for: item, catalog: SessionCatalog(), onlineMachineIds: [])
    XCTAssertEqual(fallbackTarget.projectId, "github:LodyAI/Lody")
    XCTAssertEqual(fallbackTarget.context, "github")
  }

  func testPullRequestsIsFirstClassHomeTab() {
    XCTAssertEqual(HomeTab.allCases, [.chats, .today, .pullRequests, .schedules, .settings])
    XCTAssertEqual(HomeTab.pullRequests.icon, .pullRequest)
  }
}
