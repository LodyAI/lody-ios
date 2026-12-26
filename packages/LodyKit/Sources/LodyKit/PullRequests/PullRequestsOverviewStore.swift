import Foundation
import LodyCore
import UIKit

extension WorkspaceContentError: AutoRefreshClassifiableError {
  var isAutoRefreshRetryable: Bool { false }
}

@MainActor
struct PullRequestsOverviewService {
  var listHostedRepos: @MainActor (_ workspaceId: String) async throws -> [String]
  var fetchHostedPrs: @MainActor (_ workspaceId: String, _ repo: String, _ states: PullRequestOverviewStateFilter) async throws -> [RemotePullRequestSummary]
  var fetchPublicPrs: @MainActor (_ workspaceId: String, _ repo: String, _ states: PullRequestOverviewStateFilter) async throws -> [RemotePullRequestSummary]
  var gitHosts: @MainActor (_ workspaceId: String, _ params: RuntimeContract.GitHostsParams) async throws -> RuntimeContract.GitHostsResult

  static let live = PullRequestsOverviewService(
    listHostedRepos: { workspaceId in
      try await GitHubCloud.repositories(workspace: workspaceId)
    },
    fetchHostedPrs: { workspaceId, repo, states in
      try await GitHubPullRequests.fetchRepoPullRequests(workspaceId: workspaceId, repository: repo, states: states, limit: 50)
    },
    fetchPublicPrs: { workspaceId, repo, states in
      try await GitHubPullRequests.fetchPublicRepoPullRequests(workspaceId: workspaceId, repository: repo, states: states, limit: 30)
    },
    gitHosts: { workspaceId, params in
      guard let runtime = DataRuntime.current, runtime.workspace == workspaceId else {
        throw DataRuntime.notReady
      }
      return try await runtime.perform(RuntimeContract.Calls.GitHosts.self, params, timeout: 90)
    }
  )
}

@MainActor
final class PullRequestsOverviewStore {
  private struct Watcher {
    weak var owner: AnyObject?
    let changed: () -> Void
  }

  let source: SessionSource
  private let service: PullRequestsOverviewService
  private let loader: AutoRefreshLoader
  private var watchers: [Watcher] = []
  private var observers: [NSObjectProtocol] = []

  var filter = PullRequestOverviewFilter() {
    didSet {
      guard filter != oldValue, !suppressFilterDidSet else { return }
      let needsRefetch = filter.state != oldValue.state || filter.repoKey != oldValue.repoKey
      recomputeProjection()
      if needsRefetch {
        refreshRemote(force: false)
      }
    }
  }
  var groupMode: PullRequestOverviewGroupMode = .repo {
    didSet {
      guard groupMode != oldValue else { return }
      recomputeProjection()
    }
  }
  var sortMode: PullRequestOverviewSortMode = .attention {
    didSet {
      guard sortMode != oldValue else { return }
      recomputeProjection()
    }
  }

  private(set) var scopeKey = ""
  private(set) var sessionItems: [PullRequestOverviewItem] = []
  private(set) var mergedItems: [PullRequestOverviewItem] = []
  private(set) var filteredItems: [PullRequestOverviewItem] = []
  private(set) var groups: [PullRequestOverviewGroup] = []
  private(set) var repoOptions: [PullRequestOverviewRepoOption] = []
  private(set) var hostedRepoKeys: Set<String> = []
  var loadingRemote: Bool { loadingSignature != nil }
  private(set) var remoteError: String?
  private(set) var archivingKeys: Set<String> = []

  private var hostedRepos: [String] = []
  private var hostedReposSettled = false
  private var discoveredGitLabRepos: [PullRequestOverviewKnownRepo] = []
  private var remotePrs: [RemotePullRequestSummary] = []
  private var indexedRevision: Int?
  private var indexedLinks: [PullRequestsOverviewModel.SessionLink]?
  private var nextSessionChange = Double.infinity
  private var knownRepos: [PullRequestOverviewKnownRepo] = []
  private var knownRepoKeys = ""
  private var loadingSignature: String?
  private var lastFetchedSignature: String?
  private var generation: UInt64 = 0
  private var suppressFilterDidSet = false
  private var projectedMode: WorkspaceContentMode = .unknown
  private var paused = UIApplication.shared.applicationState == .background

  init(
    source: SessionSource = .live,
    service: PullRequestsOverviewService = .live,
    retrySleep: @escaping AutoRefreshSleep = AutoRefresh.defaultSleep
  ) {
    self.source = source
    self.service = service
    self.loader = AutoRefreshLoader(policy: .transientRead, sleep: retrySleep)
    observers = (source.changes + [.lodyWorkspaceEncryptionObserved, UIApplication.didEnterBackgroundNotification,
                                   UIApplication.didBecomeActiveNotification]).map { name in
      NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self else { return }
          if name == UIApplication.didEnterBackgroundNotification {
            self.paused = true
            self.generation &+= 1
            self.loader.cancel()
            if self.loadingRemote { self.lastFetchedSignature = nil }
            self.loadingSignature = nil
          } else if name == UIApplication.didBecomeActiveNotification {
            guard self.paused else { return }
            self.paused = false
            self.catalogChanged(forceProjection: true)
          } else {
            self.catalogChanged()
          }
        }
      }
    }
    catalogChanged()
  }

  isolated deinit {
    loader.cancel()
    for observer in observers {
      NotificationCenter.default.removeObserver(observer)
    }
  }

  func watch(_ owner: AnyObject, changed: @escaping () -> Void) {
    watchers.append(Watcher(owner: owner, changed: changed))
  }

  private func publish() {
    watchers.removeAll { $0.owner == nil }
    for watcher in watchers {
      watcher.changed()
    }
  }

  var stateCounts: (open: Int, merged: Int, closed: Int, all: Int, settledUnmerged: Int, needsAttention: Int) {
    let scopedByRepo = mergedItems.filter { item in
      filter.repoKey == "all" || filter.repoKey.isEmpty || item.repoKey == filter.repoKey
    }
    var open = 0
    var merged = 0
    var closed = 0
    var settled = 0
    var attention = 0
    for item in scopedByRepo {
      switch item.displayStatus {
      case .open, .draft, .queued: open += 1
      case .merged: merged += 1
      case .closed: closed += 1
      }
      if item.settledButUnmerged { settled += 1 }
      if item.needsAttention { attention += 1 }
    }
    return (open, merged, closed, scopedByRepo.count, settled, attention)
  }

  func catalogChanged(forceProjection: Bool = false) {
    let state = source.state
    // While suspended, drop inaccessible data immediately, but defer the
    // expensive projection and any new reads until the app is active again.
    let mode = state.workspace?.resolvedMode ?? .unknown
    if paused && state.key == scopeKey && mode == projectedMode {
      if mode == .plaintext || (mode == .e2ee && E2EESessionStore.shared.isUnlocked(state.workspaceId)) { return }
      if indexedLinks == nil && remotePrs.isEmpty { return }
    }
    projectedMode = mode
    if state.key != scopeKey || paused {
      generation &+= 1
      loader.cancel()
      scopeKey = state.key
      indexedRevision = nil
      indexedLinks = nil
      loadingSignature = nil
      hostedRepos = []
      hostedRepoKeys = []
      hostedReposSettled = false
      discoveredGitLabRepos = []
      remotePrs = []
      remoteError = nil
      lastFetchedSignature = nil
      archivingKeys = []
      if filter.repoKey != "all" {
        suppressFilterDidSet = true
        filter.repoKey = "all"
        suppressFilterDidSet = false
      }
      if paused {
        sessionItems = []
        mergedItems = []
        filteredItems = []
        groups = []
        repoOptions = []
        knownRepos = []
        knownRepoKeys = ""
        publish()
        return
      }
    }
    recomputeProjection(onlyIfCatalogChanged: !forceProjection)
    // Presence and workspace mode still govern remote reads and revocation.
    refreshRemote(force: false)
  }

  private func resetRemoteForRestrictedMode() {
    generation &+= 1
    loader.cancel()
    let hadState = !hostedRepos.isEmpty || !hostedRepoKeys.isEmpty || hostedReposSettled ||
      !discoveredGitLabRepos.isEmpty || !remotePrs.isEmpty || loadingRemote || remoteError != nil ||
      lastFetchedSignature != nil
    hostedRepos = []
    hostedRepoKeys = []
    hostedReposSettled = false
    discoveredGitLabRepos = []
    remotePrs = []
    remoteError = nil
    loadingSignature = nil
    lastFetchedSignature = nil
    if hadState {
      recomputeProjection()
    } else {
      publish()
    }
  }

  func refreshRemote(force: Bool = true) {
    guard !paused else { return }
    let state = source.state
    guard !state.userId.isEmpty, !state.workspaceId.isEmpty else {
      resetRemoteForRestrictedMode()
      return
    }
    let mode = state.workspace?.resolvedMode ?? .unknown
    let e2eeUnlocked = mode == .e2ee && E2EESessionStore.shared.isUnlocked(state.workspaceId)
    if mode == .unknown || (mode == .e2ee && !e2eeUnlocked) {
      resetRemoteForRestrictedMode()
      return
    }
    if mode != .plaintext && (!hostedRepos.isEmpty || !hostedRepoKeys.isEmpty || hostedReposSettled) {
      hostedRepos = []
      hostedRepoKeys = []
      hostedReposSettled = false
      recomputeProjection()
    }
    let signature = "\(state.key)|\(state.presence.state)|\(mode)|\(filter.state.rawValue)|\(filter.repoKey)|\(state.presence.onlineMachineIds.sorted().joined(separator: ","))|\(knownRepoKeys)"
    if !force, signature == (loadingSignature ?? lastFetchedSignature) { return }
    generation &+= 1
    let currentGen = generation
    let targetScope = state.key
    let userId = state.userId
    let workspaceId = state.workspaceId
    let requestedState = filter.state
    let selectedRepo = filter.repoKey
    let catalogSnapshot = state.catalog
    let presence = state.presence
    let existingSessionItems = sessionItems
    let svc = service

    loader.load(
      canStart: { [weak self] in
        guard let self else { return false }
        return self.source.state.key == targetScope && self.generation == currentGen
      },
      run: { [weak self] () -> AutoRefreshOutcome<RemoteFetchBatch> in
        guard let self else { throw CancellationError() }
        let batch: RemoteFetchBatch
        do {
          batch = try await Self.executeFetchBatch(
            mode: mode,
            e2eeUnlocked: e2eeUnlocked,
            userId: userId,
            workspaceId: workspaceId,
            catalog: catalogSnapshot,
            presence: presence,
            sessionItems: existingSessionItems,
            selectedRepoKey: selectedRepo,
            requestedState: requestedState,
            service: svc
          )
        } catch is WorkspaceContentError, is CancellationError {
          if self.generation == currentGen {
            self.loadingSignature = nil
            self.publish()
          }
          throw CancellationError()
        }
        guard self.source.state.key == targetScope && self.generation == currentGen else {
          throw CancellationError()
        }
        return .complete(batch)
      },
      onLoading: { [weak self] in
        guard let self, self.source.state.key == targetScope, self.generation == currentGen else { return }
        self.loadingSignature = signature
        self.remoteError = nil
        self.publish()
      },
      onComplete: { [weak self] result, _ in
        guard let self, self.source.state.key == targetScope, self.generation == currentGen else { return }
        self.loadingSignature = nil
        switch result {
        case .success(let batch):
          self.hostedRepos = batch.hostedRepos
          self.hostedRepoKeys = Set(batch.hostedRepos.map {
            PullRequestsOverviewModel.remoteRepoKey(
              provider: .github,
              baseUrl: PullRequestsOverviewModel.defaultGitHubBaseUrl,
              repoPath: $0
            )
          })
          self.hostedReposSettled = batch.hostedReposSettled
          self.discoveredGitLabRepos = batch.discoveredGitLabRepos
          if !batch.prs.isEmpty || batch.hadAnySuccess {
            self.remotePrs = batch.prs
          }
          self.remoteError = batch.softError
          self.lastFetchedSignature = signature
          self.recomputeProjection()
        case .failure(let error):
          // Preserve previously loaded remotePrs on transient failure; never wipe to empty.
          self.remoteError = PullRequestStore.errorText(error.localizedDescription)
          self.publish()
        }
      }
    )
  }

  /// One-shot non-retried archive for all active (non-archived) conversations linked to a merged/closed PR.
  func archiveActiveSessions(for item: PullRequestOverviewItem) async -> Bool {
    let state = source.state
    let targetScope = state.key
    let workspaceId = state.workspaceId
    let activeIds = item.linkedSessions.filter { !$0.isArchived }.map(\.sessionId)
    guard !activeIds.isEmpty, !workspaceId.isEmpty, !archivingKeys.contains(item.key) else {
      return false
    }
    archivingKeys.insert(item.key)
    publish()
    defer {
      archivingKeys.remove(item.key)
      publish()
    }
    var allSucceeded = true
    for sessionId in activeIds {
      guard source.state.key == targetScope else { return false }
      do {
        try await source.write(workspaceId, sessionId, .archive(true))
      } catch {
        allSucceeded = false
      }
    }
    return allSucceeded
  }

  private func updateSessionIndex(_ state: SessionListState, nowMs: Double) -> Bool {
    // Pending rows can change independently of a committed catalog revision.
    let revision = state.listRevision
    if let revision, indexedRevision == revision, nowMs < nextSessionChange { return false }
    let inputs = PullRequestsOverviewModel.sessionInputs(
      catalog: state.catalog, nowMs: nowMs,
      defaultSessionTitle: String(localized: "session.operation.untitled", bundle: .lody)
    )
    indexedRevision = revision
    nextSessionChange = inputs.nextChange
    let repos = PullRequestsOverviewModel.knownRepos(from: state.catalog)
    let linksChanged = indexedLinks != inputs.links
    guard linksChanged || repos != knownRepos else { return false }
    if linksChanged {
      indexedLinks = inputs.links
      sessionItems = PullRequestsOverviewModel.buildSessionPullRequestIndex(links: inputs.links)
    }
    knownRepos = repos
    knownRepoKeys = Set(repos.map(\.repoKey) + sessionItems.map(\.repoKey)).sorted().joined(separator: ",")
    return true
  }

  private func recomputeProjection(onlyIfCatalogChanged: Bool = false) {
    guard !paused else { return }
    let changed = updateSessionIndex(source.state, nowMs: LodyRelativeTime.now())
    if onlyIfCatalogChanged && !changed { return }
    mergedItems = PullRequestsOverviewModel.mergeRemotePullRequests(
      sessionItems: sessionItems,
      remotePrs: remotePrs
    )
    var known = knownRepos
    for hosted in hostedRepos {
      known.append(PullRequestOverviewKnownRepo(
        provider: .github,
        baseUrl: PullRequestsOverviewModel.defaultGitHubBaseUrl,
        repoFullName: hosted
      ))
    }
    known.append(contentsOf: discoveredGitLabRepos)
    repoOptions = PullRequestsOverviewModel.buildRepoOptions(items: mergedItems, knownRepos: known)
    if filter.repoKey != "all" && !repoOptions.contains(where: { $0.repoKey == filter.repoKey }) {
      suppressFilterDidSet = true
      filter.repoKey = "all"
      suppressFilterDidSet = false
    }
    filteredItems = PullRequestsOverviewModel.filterItems(mergedItems, filter: filter)
    groups = PullRequestsOverviewModel.groupAndSort(filteredItems, groupMode: groupMode, sortMode: sortMode)
    publish()
  }

  // MARK: - Remote Fetch Execution

  private struct RemoteFetchBatch: Sendable {
    var hostedRepos: [String]
    var hostedReposSettled: Bool
    var discoveredGitLabRepos: [PullRequestOverviewKnownRepo]
    var prs: [RemotePullRequestSummary]
    var hadAnySuccess: Bool
    var softError: String?
  }

  private static func executeFetchBatch(
    mode: WorkspaceContentMode,
    e2eeUnlocked: Bool,
    userId: String,
    workspaceId: String,
    catalog: SessionCatalog,
    presence: SettingsMachinePresence,
    sessionItems: [PullRequestOverviewItem],
    selectedRepoKey: String,
    requestedState: PullRequestOverviewStateFilter,
    service: PullRequestsOverviewService
  ) async throws -> RemoteFetchBatch {
    let isPlaintext = mode == .plaintext
    let isEncrypted = mode == .e2ee && e2eeUnlocked

    // 1. Discover hosted GitHub repos (plaintext only) and online v3 machines in parallel.
    var hostedRepos: [String] = []
    var hostedSettled = !isPlaintext
    var machineCandidates: [PullRequestMachineCandidate] = []
    var discoveredGitLabRepos: [PullRequestOverviewKnownRepo] = []

    if isPlaintext {
      do {
        hostedRepos = try await service.listHostedRepos(workspaceId)
        hostedSettled = true
      } catch is CancellationError {
        throw CancellationError()
      } catch is WorkspaceContentError {
        throw WorkspaceContentError.blocked
      } catch {
        // Keep hostedReposSettled = false if broker errored so private repos are not probed publicly.
        hostedSettled = false
      }
    }

    let localRepoKeysByMachine = buildLocalRepoKeysByMachine(catalog: catalog)
    let onlineSet = presence.state == "live" ? Set(presence.onlineMachineIds) : Set<String>()

    if let machinesResult = try? await service.gitHosts(
      workspaceId,
      .machines(.init(workspaceId: workspaceId, userId: userId, includeEncrypted: isEncrypted ? true : nil))
    ), let machines = machinesResult.machines {
      for machine in machines where machine.online && machine.prListSupported == true {
        if isEncrypted && machine.e2eeRemoteControl != true { continue }
        machineCandidates.append(PullRequestMachineCandidate(
          machineId: machine.id,
          canListGitHubPrs: isEncrypted && machine.e2eeRemoteControl == true,
          canListGitLabMrs: true,
          localRepoKeys: localRepoKeysByMachine[machine.id] ?? []
        ))
      }
      // Best-effort GitLab repo discovery from the first online v3 machine.
      if let firstGitLabMachine = machineCandidates.first(where: \.canListGitLabMrs),
         let reposResult = try? await service.gitHosts(
           workspaceId,
           .listRepos(.init(workspaceId: workspaceId, userId: userId, machineId: firstGitLabMachine.machineId, perPage: 30))
         ),
         let repos = reposResult.repos
      {
        for repo in repos {
          guard let safeBaseUrl = PullRequestsOverviewModel.safeHttpUrlString(repo.baseUrl) else { continue }
          discoveredGitLabRepos.append(PullRequestOverviewKnownRepo(
            provider: .gitlab,
            baseUrl: safeBaseUrl,
            repoFullName: repo.repoPath
          ))
        }
      }
    } else if !onlineSet.isEmpty {
      // Fallback: derive eligible owned machines directly from catalog capabilities.
      for machineId in onlineSet {
        let owner = catalog.machineOwners[machineId] ?? ""
        if owner != userId || owner.hasPrefix("svc_ws_") { continue }
        let caps = catalog.machineCapabilities[machineId] ?? [:]
        let gitHostV3 = (caps["gitHostControl"] ?? 0) >= 3
        let rpcV2 = (caps["rpcSecretV2"] ?? 0) >= 1
        let e2eeCtrl = (caps["e2eeRemoteControl"] ?? 0) >= 1
        if isEncrypted && !(gitHostV3 && e2eeCtrl) { continue }
        if isPlaintext && !(gitHostV3 && rpcV2) { continue }
        machineCandidates.append(PullRequestMachineCandidate(
          machineId: machineId,
          canListGitHubPrs: isEncrypted && e2eeCtrl,
          canListGitLabMrs: true,
          localRepoKeys: localRepoKeysByMachine[machineId] ?? []
        ))
      }
    }

    // 2. Build ordered candidate repos: active PR repos first, then catalog projects + discovered GitLab repos.
    var candidateRepos: [PullRequestOverviewKnownRepo] = []
    var preferredMachineByRepo: [String: String] = [:]
    for item in sessionItems {
      candidateRepos.append(PullRequestOverviewKnownRepo(
        provider: item.provider,
        baseUrl: item.baseUrl,
        repoFullName: item.repoFullName
      ))
      if let machineId = item.primarySession?.machineId, preferredMachineByRepo[item.repoKey] == nil {
        preferredMachineByRepo[item.repoKey] = machineId
      }
    }
    candidateRepos.append(contentsOf: PullRequestsOverviewModel.knownRepos(from: catalog))
    candidateRepos.append(contentsOf: discoveredGitLabRepos)

    let plans = PullRequestsOverviewModel.planRemoteFetches(
      mode: mode,
      e2eeUnlocked: e2eeUnlocked,
      hostedReposSettled: hostedSettled,
      hostedRepos: hostedRepos,
      candidateRepos: candidateRepos,
      machineCandidates: machineCandidates,
      preferredMachineByRepoKey: preferredMachineByRepo,
      selectedRepoKey: selectedRepoKey
    )

    if plans.isEmpty {
      return RemoteFetchBatch(
        hostedRepos: hostedRepos,
        hostedReposSettled: hostedSettled,
        discoveredGitLabRepos: discoveredGitLabRepos,
        prs: [],
        hadAnySuccess: true,
        softError: nil
      )
    }

    // 3. Execute planned fetches concurrently with bounded fan-out.
    var collected: [RemotePullRequestSummary] = []
    var hadAnySuccess = false
    var firstTransientError: Error?
    let contractState = mapContractState(requestedState)

    for plan in plans {
      try Task.checkCancellation()
      do {
        let fetched = try await executeSinglePlan(
          plan,
          userId: userId,
          workspaceId: workspaceId,
          requestedState: requestedState,
          contractState: contractState,
          service: service
        )
        collected.append(contentsOf: fetched.prs)
        if fetched.countedAsSuccess { hadAnySuccess = true }
      } catch is CancellationError {
        throw CancellationError()
      } catch is WorkspaceContentError {
        throw WorkspaceContentError.blocked
      } catch {
        let code = error.localizedDescription.lowercased()
        let benign = code.contains("not_found") || code.contains("forbidden") || code.contains("authorization_required") || code.contains("permission_denied") || code.contains("unsupported")
        if !benign && firstTransientError == nil {
          firstTransientError = error
        }
      }
    }

    if !hadAnySuccess, let firstTransientError {
      throw firstTransientError
    }
    let softError = firstTransientError.map { PullRequestStore.errorText($0.localizedDescription) }
    return RemoteFetchBatch(
      hostedRepos: hostedRepos,
      hostedReposSettled: hostedSettled,
      discoveredGitLabRepos: discoveredGitLabRepos,
      prs: collected,
      hadAnySuccess: hadAnySuccess,
      softError: softError
    )
  }

  private static func executeSinglePlan(
    _ plan: PullRequestRemoteFetchPlan,
    userId: String,
    workspaceId: String,
    requestedState: PullRequestOverviewStateFilter,
    contractState: RuntimeContract.GitHostPullRequestListState,
    service: PullRequestsOverviewService
  ) async throws -> (prs: [RemotePullRequestSummary], countedAsSuccess: Bool) {
    switch plan {
    case .hosted(_, let repoFullName):
      let prs = try await service.fetchHostedPrs(workspaceId, repoFullName, requestedState)
      return (prs, true)

    case .publicGitHub(_, let repoFullName):
      do {
        let prs = try await service.fetchPublicPrs(workspaceId, repoFullName, requestedState)
        return (prs, true)
      } catch is CancellationError {
        throw CancellationError()
      } catch is WorkspaceContentError {
        throw WorkspaceContentError.blocked
      } catch {
        // Private/404 repos degrade silently to Layer 1.
        return ([], false)
      }

    case .machineGitHub(_, let repoFullName, let machineId, _):
      let res = try await service.gitHosts(
        workspaceId,
        .listGithubPrs(.init(
          workspaceId: workspaceId,
          userId: userId,
          machineId: machineId,
          repoFullName: repoFullName,
          states: contractState,
          limit: 50
        ))
      )
      if res.pullRequestsUnavailableReason != nil {
        return ([], false)
      }
      if let err = res.error, !err.isEmpty {
        throw PullRequestStore.failure(err)
      }
      return ((res.pullRequests ?? []).compactMap(convertContractSummary), true)

    case .machineGitLab(_, let repoFullName, let baseUrl, let machineId):
      let res = try await service.gitHosts(
        workspaceId,
        .listGitlabMrs(.init(
          workspaceId: workspaceId,
          userId: userId,
          machineId: machineId,
          baseUrl: baseUrl,
          repoPath: repoFullName,
          states: contractState,
          limit: 50
        ))
      )
      if res.pullRequestsUnavailableReason != nil {
        return ([], false)
      }
      if let err = res.error, !err.isEmpty {
        throw PullRequestStore.failure(err)
      }
      return ((res.pullRequests ?? []).compactMap(convertContractSummary), true)
    }
  }

  private static func buildLocalRepoKeysByMachine(catalog: SessionCatalog) -> [String: Set<String>] {
    var out: [String: Set<String>] = [:]
    for project in catalog.projects where !project.machineId.isEmpty {
      if let remote = project.remoteRepo,
         let provider = PullRequestOverviewProvider(rawValue: remote.provider)
      {
        let key = PullRequestsOverviewModel.remoteRepoKey(provider: provider, baseUrl: remote.baseUrl, repoPath: remote.repoPath)
        out[project.machineId, default: []].insert(key)
      } else if let repo = project.repoFullName, !repo.isEmpty {
        let key = PullRequestsOverviewModel.remoteRepoKey(
          provider: .github,
          baseUrl: PullRequestsOverviewModel.defaultGitHubBaseUrl,
          repoPath: repo
        )
        out[project.machineId, default: []].insert(key)
      }
    }
    return out
  }

  private static func mapContractState(_ state: PullRequestOverviewStateFilter) -> RuntimeContract.GitHostPullRequestListState {
    switch state {
    case .open: return .open
    case .merged: return .merged
    case .closed: return .closed
    case .all: return .all
    }
  }

  private static func convertContractSummary(_ raw: RuntimeContract.GitHostPullRequestSummary) -> RemotePullRequestSummary? {
    let provider: PullRequestOverviewProvider = raw.provider == .gitlab ? .gitlab : .github
    let status: PullRequestOverviewStatus
    switch raw.status {
    case .open: status = .open
    case .draft: status = .draft
    case .merged: status = .merged
    case .closed: status = .closed
    }
    let isTerminal = status == .merged || status == .closed
    let merge = isTerminal ? nil : raw.merge?.rawValue
    let display = PullRequestsOverviewModel.displayStatus(status: status, merge: merge)
    let review = raw.reviewDecision.flatMap { PullRequestOverviewReviewDecision(rawValue: $0.rawValue) }
    guard let safeUrl = PullRequestsOverviewModel.safeHttpUrlString(
      PullRequestsOverviewModel.canonicalPullRequestUrl(
        provider: provider,
        baseUrl: raw.baseUrl,
        repoFullName: raw.repoFullName,
        number: raw.number
      )
    ) else { return nil }
    let safeAvatar = raw.authorAvatarUrl.flatMap { PullRequestsOverviewModel.safeHttpUrlString($0) }
    return RemotePullRequestSummary(
      key: safeUrl.lowercased(),
      provider: provider,
      baseUrl: raw.baseUrl,
      repoFullName: raw.repoFullName,
      repoKey: PullRequestsOverviewModel.remoteRepoKey(provider: provider, baseUrl: raw.baseUrl, repoPath: raw.repoFullName),
      number: raw.number,
      url: safeUrl,
      title: raw.title,
      status: status,
      displayStatus: display,
      authorLogin: raw.authorLogin,
      authorAvatarUrl: safeAvatar,
      headRefName: raw.headRefName,
      baseRefName: raw.baseRefName,
      updatedAtMs: raw.updatedAtMs,
      createdAtMs: raw.createdAtMs,
      ci: raw.ci?.rawValue,
      merge: merge,
      reviewDecision: review,
      commentCount: raw.commentCount,
      additions: raw.additions,
      deletions: raw.deletions
    )
  }
}
