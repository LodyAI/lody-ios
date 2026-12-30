import Foundation

enum PullRequestOverviewProvider: String, Equatable, Hashable, Sendable {
  case github
  case gitlab
}

enum PullRequestOverviewStatus: String, Equatable, Hashable, Sendable {
  case draft
  case open
  case closed
  case merged

  var priority: Int {
    switch self {
    case .draft: return 0
    case .open: return 1
    case .closed: return 2
    case .merged: return 3
    }
  }

  var isTerminal: Bool {
    self == .merged || self == .closed
  }
}

enum PullRequestOverviewDisplayStatus: String, Equatable, Hashable, Sendable {
  case open
  case draft
  case queued
  case merged
  case closed

  var isOpenLike: Bool {
    self == .open || self == .draft || self == .queued
  }
}

enum PullRequestOverviewStateFilter: String, CaseIterable, Equatable, Hashable, Sendable {
  case open
  case merged
  case closed
  case all
}

enum PullRequestOverviewAttentionFilter: String, Equatable, Hashable, Sendable {
  case all
  case settledUnmerged = "settled_unmerged"
  case needsAction = "needs_action"
}

enum PullRequestOverviewGroupMode: String, Equatable, Hashable, Sendable {
  case repo
  case flat
}

enum PullRequestOverviewSortMode: String, Equatable, Hashable, Sendable {
  case attention
  case updated
}

enum PullRequestOverviewSessionState: String, Equatable, Hashable, Sendable {
  case waiting
  case working
  case failed
  case unread
  case focus
  case later
  case settled
  case archived

  var rank: Int {
    switch self {
    case .waiting: return 0
    case .working: return 1
    case .failed: return 2
    case .unread: return 3
    case .focus: return 4
    case .later: return 5
    case .settled: return 6
    case .archived: return 7
    }
  }
}

enum PullRequestOverviewReviewDecision: String, Equatable, Hashable, Sendable {
  case approved = "APPROVED"
  case changesRequested = "CHANGES_REQUESTED"
  case reviewRequired = "REVIEW_REQUIRED"
}

enum PullRequestOverviewSource: String, Equatable, Hashable, Sendable {
  case sessionOnly = "session_only"
  case remoteOnly = "remote_only"
  case both
}

struct PullRequestOverviewLinkedSession: Equatable, Hashable, Sendable {
  var sessionId: String
  var title: String
  var userId: String?
  var machineId: String?
  var branchName: String?
  var state: PullRequestOverviewSessionState
  var isArchived: Bool
  var isCurrentWorkPr: Bool
  var lastActivityAtMs: Double
}

struct RemotePullRequestSummary: Equatable, Hashable, Sendable {
  var key: String
  var provider: PullRequestOverviewProvider
  var baseUrl: String
  var repoFullName: String
  var repoKey: String
  var number: Int
  var url: String
  var title: String
  var status: PullRequestOverviewStatus
  var displayStatus: PullRequestOverviewDisplayStatus
  var authorLogin: String?
  var authorAvatarUrl: String?
  var headRefName: String?
  var baseRefName: String?
  var updatedAtMs: Double
  var createdAtMs: Double?
  var ci: String?
  var merge: String?
  var reviewDecision: PullRequestOverviewReviewDecision?
  var commentCount: Int?
  var additions: Int?
  var deletions: Int?
}

struct PullRequestOverviewKnownRepo: Equatable, Hashable, Sendable {
  var provider: PullRequestOverviewProvider
  var baseUrl: String
  var repoFullName: String

  var repoKey: String {
    PullRequestsOverviewModel.remoteRepoKey(provider: provider, baseUrl: baseUrl, repoPath: repoFullName)
  }
}

struct PullRequestOverviewItem: Equatable, Hashable, Sendable {
  var key: String
  var provider: PullRequestOverviewProvider
  var baseUrl: String
  var repoFullName: String
  var repoKey: String
  var number: Int
  var url: String
  var title: String
  var remoteTitle: String?
  var status: PullRequestOverviewStatus
  var displayStatus: PullRequestOverviewDisplayStatus
  var ci: String?
  var merge: String?
  var reviewDecision: PullRequestOverviewReviewDecision?
  var authorLogin: String?
  var authorAvatarUrl: String?
  var headRefName: String?
  var baseRefName: String?
  var providerUpdatedAtMs: Double
  var updatedAtMs: Double
  var createdAtMs: Double?
  var commentCount: Int?
  var additions: Int?
  var deletions: Int?
  var source: PullRequestOverviewSource
  var linkedSessions: [PullRequestOverviewLinkedSession]
  var primarySession: PullRequestOverviewLinkedSession?
  var settledButUnmerged: Bool
  var allLinkedArchived: Bool
  var mergedWithActiveSessions: Bool
  var needsAttention: Bool
  var attentionRank: Int

  var formattedNumber: String {
    if provider == .gitlab {
      return "!\(number)"
    }
    return "#\(number)"
  }
}

struct PullRequestOverviewRepoOption: Equatable, Hashable, Sendable {
  var repoKey: String
  var provider: PullRequestOverviewProvider
  var baseUrl: String
  var repoFullName: String
  var openCount: Int
  var attentionCount: Int
  var settledUnmergedCount: Int
  var totalCount: Int
  var latestUpdatedAtMs: Double
}

struct PullRequestOverviewGroup: Equatable, Hashable, Sendable {
  var repoKey: String
  var provider: PullRequestOverviewProvider
  var baseUrl: String
  var repoFullName: String
  var openCount: Int
  var attentionCount: Int
  var items: [PullRequestOverviewItem]
}

struct PullRequestOverviewFilter: Equatable, Hashable, Sendable {
  var repoKey: String = "all"
  var state: PullRequestOverviewStateFilter = .open
  var attention: PullRequestOverviewAttentionFilter = .all
  var linkedOnly: Bool = false
  var query: String = ""
}

struct PullRequestMachineCandidate: Equatable, Hashable, Sendable {
  var machineId: String
  var canListGitHubPrs: Bool
  var canListGitLabMrs: Bool
  var localRepoKeys: Set<String>
}

enum PullRequestRemoteFetchPlan: Equatable, Hashable, Sendable {
  case hosted(repoKey: String, repoFullName: String)
  case machineGitHub(repoKey: String, repoFullName: String, machineId: String, allowPublicFallback: Bool)
  case machineGitLab(repoKey: String, repoFullName: String, baseUrl: String, machineId: String)
  case publicGitHub(repoKey: String, repoFullName: String)

  var repoKey: String {
    switch self {
    case .hosted(let key, _): return key
    case .machineGitHub(let key, _, _, _): return key
    case .machineGitLab(let key, _, _, _): return key
    case .publicGitHub(let key, _): return key
    }
  }
}

enum PullRequestsOverviewModel {
  static let defaultGitHubBaseUrl = "https://github.com"
  static let defaultGitLabBaseUrl = "https://gitlab.com"
  static let heartbeatTTLMs: Double = 90_000
  static let defaultMaxAllRepos = 8
  static let defaultMaxPublicRepos = 4

  static func remoteRepoKey(provider: PullRequestOverviewProvider, baseUrl: String, repoPath: String) -> String {
    let cleanBase = baseUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")).lowercased()
    let cleanPath = repoPath.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")).lowercased()
    return "\(provider.rawValue)|\(cleanBase)|\(cleanPath)"
  }

  static func canonicalPullRequestUrl(
    provider: PullRequestOverviewProvider,
    baseUrl: String,
    repoFullName: String,
    number: Int
  ) -> String {
    let cleanBase = baseUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
    let cleanRepo = repoFullName.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
    if provider == .gitlab {
      return "\(cleanBase)/\(cleanRepo)/-/merge_requests/\(number)"
    }
    return "\(defaultGitHubBaseUrl)/\(cleanRepo)/pull/\(number)"
  }

  static func safeHttpURL(_ raw: String) -> URL? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !trimmed.hasPrefix("//"), trimmed.count <= 1024 else { return nil }
    guard let components = URLComponents(string: trimmed),
          let scheme = components.scheme?.lowercased(),
          scheme == "http" || scheme == "https",
          let host = components.host, !host.isEmpty,
          components.user == nil, components.password == nil
    else { return nil }
    return components.url
  }

  static func safeHttpUrlString(_ raw: String) -> String? {
    safeHttpURL(raw)?.absoluteString
  }

  static func displayStatus(status: PullRequestOverviewStatus, merge: String?) -> PullRequestOverviewDisplayStatus {
    if status == .open && merge == "q" { return .queued }
    switch status {
    case .open: return .open
    case .draft: return .draft
    case .merged: return .merged
    case .closed: return .closed
    }
  }

  // MARK: - Layer 1: Zero-Auth Session Inversion

  static func buildSessionPullRequestIndex(
    catalog: SessionCatalog,
    nowMs: Double,
    defaultSessionTitle: String = "Untitled"
  ) -> [PullRequestOverviewItem] {
    let inputs = sessionInputs(catalog: catalog, nowMs: nowMs, defaultSessionTitle: defaultSessionTitle)
    return buildSessionPullRequestIndex(links: inputs.links)
  }

  /// Only fields consumed by the PR overview. A change to an unrelated conversation
  /// should not force URL normalization, grouping and sorting of all linked PRs.
  struct SessionLink: Equatable {
    let owner: PullRequestOverviewLinkedSession
    let prs: [SessionPullRequest]
  }

  static func sessionInputs(
    catalog: SessionCatalog, nowMs: Double, defaultSessionTitle: String
  ) -> (links: [SessionLink], nextChange: Double) {
    let sessions = catalog.sessions
    let index = catalog.preparedIndex.value
    let linked = index?.linked ?? sessions.indices.filter { SessionIndex.hasPullRequest(sessions[$0]) }
    guard !linked.isEmpty else { return ([], .infinity) }
    let parents: [String: Int]
    if let index, index.positions.count == sessions.count {
      parents = index.positions
    } else {
      // Keep the previous last-parent rule for malformed duplicate ids.
      let parentIds = Set(linked.compactMap { sessions[$0].parentSessionId })
      var found: [String: Int] = [:]
      if !parentIds.isEmpty {
        for i in sessions.indices where parentIds.contains(sessions[i].id) { found[sessions[i].id] = i }
      }
      parents = found
    }
    let statusRows = catalog.statusView?.team.index ?? [:]
    var nextChange = Double.infinity
    var links: [SessionLink] = []
    links.reserveCapacity(linked.count)
    for i in linked {
      let session = sessions[i]
      let owner = sessions[session.parentSessionId.flatMap { parents[$0] } ?? i]
      let state = resolveSessionState(owner, statusRow: statusRows[owner.id], nowMs: nowMs)
      // These states can expire without a new catalog revision.
      if state == .working, let seen = owner.lastRunningSeen, seen.isFinite {
        nextChange = min(nextChange, (seen + heartbeatTTLMs).nextUp)
      }
      if let until = owner.snoozedUntil, until > nowMs { nextChange = min(nextChange, until) }
      let branch = (session.branchName ?? owner.branchName)?.trimmingCharacters(in: .whitespacesAndNewlines)
      let title = owner.title.trimmingCharacters(in: .whitespacesAndNewlines)
      let link = PullRequestOverviewLinkedSession(
        sessionId: owner.id,
        title: title.isEmpty ? defaultSessionTitle : title,
        userId: owner.userId,
        machineId: owner.machineId.isEmpty ? nil : owner.machineId,
        branchName: branch?.isEmpty == false ? branch : nil,
        state: state,
        isArchived: owner.archived,
        isCurrentWorkPr: false,
        lastActivityAtMs: max(sessionActivityMs(owner), sessionActivityMs(session))
      )
      links.append(SessionLink(owner: link, prs: collectSessionPullRequests(session)))
    }
    return (links, nextChange)
  }

  static func buildSessionPullRequestIndex(links: [SessionLink]) -> [PullRequestOverviewItem] {
    struct MutableRecord {
      var key: String
      var provider: PullRequestOverviewProvider
      var baseUrl: String
      var repoFullName: String
      var repoKey: String
      var number: Int
      var url: String
      var status: PullRequestOverviewStatus
      var displayStatus: PullRequestOverviewDisplayStatus
      var ci: String?
      var merge: String?
      var providerUpdatedAtMs: Double
      var updatedAtMs: Double
      var headRefName: String?
      var sessionsByOwnerId: [String: PullRequestOverviewLinkedSession]
    }

    var byKey: [String: MutableRecord] = [:]

    for link in links {
      let prs = link.prs
      let ownerId = link.owner.sessionId
      let ownerActivityMs = link.owner.lastActivityAtMs
      let cleanBranch = link.owner.branchName
      for (index, pr) in prs.enumerated() {
        guard pr.number > 0, !pr.repository.isEmpty else { continue }
        let provider: PullRequestOverviewProvider = pr.isGitLab ? .gitlab : .github
        let baseUrl: String
        if provider == .gitlab {
          baseUrl = pr.baseUrl?.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")) ?? defaultGitLabBaseUrl
        } else {
          baseUrl = defaultGitHubBaseUrl
        }
        let canonicalUrl = canonicalPullRequestUrl(
          provider: provider,
          baseUrl: baseUrl,
          repoFullName: pr.repository,
          number: pr.number
        )
        let key = canonicalUrl.lowercased()
        let repoKey = remoteRepoKey(provider: provider, baseUrl: baseUrl, repoPath: pr.repository)
        let status = PullRequestOverviewStatus(rawValue: pr.status) ?? .open
        let terminal = status.isTerminal
        let merge: String? = terminal ? nil : pr.merge
        let resolvedDisplay = displayStatus(status: status, merge: merge)
        var linkedEntry = link.owner
        linkedEntry.isCurrentWorkPr = index == prs.count - 1

        if var existing = byKey[key] {
          if let prev = existing.sessionsByOwnerId[ownerId] {
            var merged = prev
            merged.isCurrentWorkPr = prev.isCurrentWorkPr || linkedEntry.isCurrentWorkPr
            merged.lastActivityAtMs = max(prev.lastActivityAtMs, linkedEntry.lastActivityAtMs)
            if merged.branchName == nil { merged.branchName = linkedEntry.branchName }
            existing.sessionsByOwnerId[ownerId] = merged
          } else {
            existing.sessionsByOwnerId[ownerId] = linkedEntry
          }

          if status.priority > existing.status.priority {
            existing.status = status
            if let incomingCi = pr.ci { existing.ci = incomingCi }
            if existing.status.isTerminal {
              existing.merge = nil
            } else if let incomingMerge = pr.merge {
              existing.merge = incomingMerge
            }
            existing.displayStatus = displayStatus(status: existing.status, merge: existing.merge)
          } else {
            if existing.ci == nil, let incomingCi = pr.ci { existing.ci = incomingCi }
            if !existing.status.isTerminal, existing.merge == nil, let incomingMerge = pr.merge {
              existing.merge = incomingMerge
              existing.displayStatus = displayStatus(status: existing.status, merge: existing.merge)
            }
          }
          if existing.headRefName == nil { existing.headRefName = cleanBranch }
          existing.updatedAtMs = max(existing.updatedAtMs, ownerActivityMs)
          byKey[key] = existing
        } else {
          byKey[key] = MutableRecord(
            key: key,
            provider: provider,
            baseUrl: baseUrl,
            repoFullName: pr.repository,
            repoKey: repoKey,
            number: pr.number,
            url: canonicalUrl,
            status: status,
            displayStatus: resolvedDisplay,
            ci: pr.ci,
            merge: merge,
            providerUpdatedAtMs: 0,
            updatedAtMs: ownerActivityMs,
            headRefName: cleanBranch,
            sessionsByOwnerId: [ownerId: linkedEntry]
          )
        }
      }
    }

    return byKey.values.map { record in
      finalizeItem(
        key: record.key,
        provider: record.provider,
        baseUrl: record.baseUrl,
        repoFullName: record.repoFullName,
        repoKey: record.repoKey,
        number: record.number,
        url: record.url,
        remoteTitle: nil,
        status: record.status,
        displayStatus: record.displayStatus,
        ci: record.ci,
        merge: record.merge,
        reviewDecision: nil,
        authorLogin: nil,
        authorAvatarUrl: nil,
        headRefName: record.headRefName,
        baseRefName: nil,
        providerUpdatedAtMs: record.providerUpdatedAtMs,
        updatedAtMs: record.updatedAtMs,
        createdAtMs: nil,
        commentCount: nil,
        additions: nil,
        deletions: nil,
        source: .sessionOnly,
        linkedSessions: Array(record.sessionsByOwnerId.values)
      )
    }
  }

  private static func collectSessionPullRequests(_ session: SessionItem) -> [SessionPullRequest] {
    if session.projectRun == nil && session.pullRequests.count == 1 { return session.pullRequests }
    var result: [SessionPullRequest] = []
    var seen = Set<String>()
    for pr in session.pullRequests {
      let key = pr.resolvedURL.lowercased()
      if seen.insert(key).inserted { result.append(pr) }
    }
    if let run = session.projectRun {
      for pr in run.pullRequests {
        let key = pr.resolvedURL.lowercased()
        if seen.insert(key).inserted { result.append(pr) }
      }
    }
    return result
  }

  private static func sessionActivityMs(_ session: SessionItem) -> Double {
    let raw = session.activityAt
    return raw.isFinite ? raw : 0
  }

  static func resolveSessionState(
    _ session: SessionItem,
    statusRow: StatusViewRow?,
    nowMs: Double
  ) -> PullRequestOverviewSessionState {
    if session.archived { return .archived }
    if session.status == "requestPermission" || session.awaitingUserSince != nil {
      return .waiting
    }
    let activeStatus = session.status == "running" || session.status == "initializing"
    if activeStatus {
      if let seen = session.lastRunningSeen, seen.isFinite {
        if nowMs - seen <= heartbeatTTLMs { return .working }
      } else {
        return .working
      }
    }
    if session.latestTurnFailed { return .failed }

    if let statusRow {
      switch statusRow.tier {
      case .settled: return .settled
      case .later: return .later
      case .pinned, .focus:
        return !session.isAttachedConversation && statusRow.unread ? .unread : .focus
      }
    }

    let activityAt = sessionActivityMs(session)
    if let snoozed = session.snoozedUntil, snoozed.isFinite, snoozed > nowMs {
      return .later
    }
    if let settledAt = session.settledAt, settledAt.isFinite {
      let restored = session.focusRestoredAt ?? -Double.infinity
      if settledAt >= activityAt && settledAt >= restored {
        return .settled
      }
    }
    if let unreadAt = session.unreadAt, unreadAt.isFinite {
      let readAt = max(session.lastReadAt ?? -Double.infinity, session.lastViewedMessageAt ?? -Double.infinity)
      if unreadAt > readAt { return .unread }
    }
    return .focus
  }

  // MARK: - Layer 2: Full Outer Join

  static func mergeRemotePullRequests(
    sessionItems: [PullRequestOverviewItem],
    remotePrs: [RemotePullRequestSummary]
  ) -> [PullRequestOverviewItem] {
    var byKey: [String: PullRequestOverviewItem] = [:]
    for item in sessionItems {
      byKey[item.key] = item
    }

    for remote in remotePrs {
      guard let canonicalUrl = safeHttpUrlString(
        canonicalPullRequestUrl(
          provider: remote.provider,
          baseUrl: remote.baseUrl,
          repoFullName: remote.repoFullName,
          number: remote.number
        )
      ) else { continue }
      let key = canonicalUrl.lowercased()
      let repoKey = remoteRepoKey(
        provider: remote.provider,
        baseUrl: remote.baseUrl,
        repoPath: remote.repoFullName
      )

      if let existing = byKey[key] {
        let remoteFresher = remote.updatedAtMs >= existing.providerUpdatedAtMs
        let status = remoteFresher ? remote.status : existing.status
        let terminal = status.isTerminal
        let ci: String?
        if remoteFresher {
          ci = remote.ci ?? existing.ci
        } else {
          ci = existing.ci ?? remote.ci
        }
        let merge: String?
        if terminal {
          merge = nil
        } else if remoteFresher {
          merge = remote.merge ?? existing.merge
        } else {
          merge = existing.merge ?? remote.merge
        }
        let resolvedDisplay = displayStatus(status: status, merge: merge)
        let providerUpdated = max(existing.providerUpdatedAtMs, remote.updatedAtMs)
        let resolvedTitle = remote.title.isEmpty ? existing.remoteTitle : remote.title
        let resolvedRepo = remote.repoFullName.isEmpty ? existing.repoFullName : remote.repoFullName

        byKey[key] = finalizeItem(
          key: existing.key,
          provider: existing.provider,
          baseUrl: existing.baseUrl,
          repoFullName: resolvedRepo,
          repoKey: existing.repoKey,
          number: existing.number,
          url: canonicalUrl,
          remoteTitle: resolvedTitle,
          status: status,
          displayStatus: resolvedDisplay,
          ci: ci,
          merge: merge,
          reviewDecision: remote.reviewDecision ?? existing.reviewDecision,
          authorLogin: remote.authorLogin ?? existing.authorLogin,
          authorAvatarUrl: remote.authorAvatarUrl ?? existing.authorAvatarUrl,
          headRefName: remote.headRefName ?? existing.headRefName,
          baseRefName: remote.baseRefName ?? existing.baseRefName,
          providerUpdatedAtMs: providerUpdated,
          updatedAtMs: max(existing.updatedAtMs, remote.updatedAtMs),
          createdAtMs: remote.createdAtMs ?? existing.createdAtMs,
          commentCount: remote.commentCount ?? existing.commentCount,
          additions: remote.additions ?? existing.additions,
          deletions: remote.deletions ?? existing.deletions,
          source: .both,
          linkedSessions: existing.linkedSessions
        )
      } else {
        let terminal = remote.status.isTerminal
        let merge: String? = terminal ? nil : remote.merge
        let resolvedDisplay = displayStatus(status: remote.status, merge: merge)
        byKey[key] = finalizeItem(
          key: key,
          provider: remote.provider,
          baseUrl: remote.baseUrl,
          repoFullName: remote.repoFullName,
          repoKey: repoKey,
          number: remote.number,
          url: canonicalUrl,
          remoteTitle: remote.title,
          status: remote.status,
          displayStatus: resolvedDisplay,
          ci: remote.ci,
          merge: merge,
          reviewDecision: remote.reviewDecision,
          authorLogin: remote.authorLogin,
          authorAvatarUrl: remote.authorAvatarUrl,
          headRefName: remote.headRefName,
          baseRefName: remote.baseRefName,
          providerUpdatedAtMs: remote.updatedAtMs,
          updatedAtMs: remote.updatedAtMs,
          createdAtMs: remote.createdAtMs,
          commentCount: remote.commentCount,
          additions: remote.additions,
          deletions: remote.deletions,
          source: .remoteOnly,
          linkedSessions: []
        )
      }
    }

    return Array(byKey.values)
  }

  // MARK: - Attention Ranking & Finalization

  private static func compareLinkedSessions(
    _ lhs: PullRequestOverviewLinkedSession,
    _ rhs: PullRequestOverviewLinkedSession
  ) -> Bool {
    if lhs.isCurrentWorkPr != rhs.isCurrentWorkPr { return lhs.isCurrentWorkPr }
    if lhs.isArchived != rhs.isArchived { return !lhs.isArchived }
    if lhs.state.rank != rhs.state.rank { return lhs.state.rank < rhs.state.rank }
    if lhs.lastActivityAtMs != rhs.lastActivityAtMs { return lhs.lastActivityAtMs > rhs.lastActivityAtMs }
    return lhs.sessionId < rhs.sessionId
  }

  private static func finalizeItem(
    key: String,
    provider: PullRequestOverviewProvider,
    baseUrl: String,
    repoFullName: String,
    repoKey: String,
    number: Int,
    url: String,
    remoteTitle: String?,
    status: PullRequestOverviewStatus,
    displayStatus: PullRequestOverviewDisplayStatus,
    ci: String?,
    merge: String?,
    reviewDecision: PullRequestOverviewReviewDecision?,
    authorLogin: String?,
    authorAvatarUrl: String?,
    headRefName: String?,
    baseRefName: String?,
    providerUpdatedAtMs: Double,
    updatedAtMs: Double,
    createdAtMs: Double?,
    commentCount: Int?,
    additions: Int?,
    deletions: Int?,
    source: PullRequestOverviewSource,
    linkedSessions: [PullRequestOverviewLinkedSession]
  ) -> PullRequestOverviewItem {
    let sortedSessions = linkedSessions.sorted(by: compareLinkedSessions)
    let primarySession = sortedSessions.first

    let isOpen = displayStatus.isOpenLike
    let hasLinked = !sortedSessions.isEmpty
    let allLinkedArchived = hasLinked && sortedSessions.allSatisfy(\.isArchived)
    let settledButUnmerged = (displayStatus == .open || displayStatus == .draft)
      && hasLinked
      && sortedSessions.allSatisfy { $0.state == .settled || $0.state == .archived }
    let mergedWithActiveSessions = (displayStatus == .merged || displayStatus == .closed)
      && sortedSessions.contains { !$0.isArchived }

    let hasCiFailure = ci == "f" || ci == "e"
    let hasConflict = merge == "d"
    let hasChangesRequested = reviewDecision == .changesRequested
    let isBlockedOutsidePendingCi = merge == "b" && ci != "p" && ci != "x"
    let isReadyToMerge = displayStatus == .open && merge == "c" && (ci == nil || ci == "s")

    let needsAttention = isOpen && (
      hasCiFailure || hasConflict || hasChangesRequested || settledButUnmerged || isBlockedOutsidePendingCi
    )

    let attentionRank: Int
    if isOpen {
      if hasCiFailure || hasConflict || hasChangesRequested {
        attentionRank = 0
      } else if settledButUnmerged {
        attentionRank = 1
      } else if isBlockedOutsidePendingCi {
        attentionRank = 2
      } else if isReadyToMerge {
        attentionRank = 3
      } else if displayStatus == .queued {
        attentionRank = 4
      } else {
        attentionRank = 5
      }
    } else if mergedWithActiveSessions {
      attentionRank = 6
    } else {
      attentionRank = 7
    }

    let trimmedRemote = remoteTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let trimmedSession = primarySession?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let title: String
    if !trimmedRemote.isEmpty {
      title = trimmedRemote
    } else if !trimmedSession.isEmpty {
      title = trimmedSession
    } else {
      let sep = provider == .gitlab ? "!" : "#"
      title = "\(repoFullName)\(sep)\(number)"
    }

    return PullRequestOverviewItem(
      key: key,
      provider: provider,
      baseUrl: baseUrl,
      repoFullName: repoFullName,
      repoKey: repoKey,
      number: number,
      url: url,
      title: title,
      remoteTitle: trimmedRemote.isEmpty ? nil : trimmedRemote,
      status: status,
      displayStatus: displayStatus,
      ci: ci,
      merge: merge,
      reviewDecision: reviewDecision,
      authorLogin: authorLogin,
      authorAvatarUrl: authorAvatarUrl,
      headRefName: headRefName,
      baseRefName: baseRefName,
      providerUpdatedAtMs: providerUpdatedAtMs,
      updatedAtMs: updatedAtMs,
      createdAtMs: createdAtMs,
      commentCount: commentCount,
      additions: additions,
      deletions: deletions,
      source: source,
      linkedSessions: sortedSessions,
      primarySession: primarySession,
      settledButUnmerged: settledButUnmerged,
      allLinkedArchived: allLinkedArchived,
      mergedWithActiveSessions: mergedWithActiveSessions,
      needsAttention: needsAttention,
      attentionRank: attentionRank
    )
  }

  // MARK: - Known Repos, Filtering, Grouping & Sorting

  static func knownRepos(from catalog: SessionCatalog) -> [PullRequestOverviewKnownRepo] {
    var seen = Set<String>()
    var out: [PullRequestOverviewKnownRepo] = []
    func append(_ repo: PullRequestOverviewKnownRepo) {
      guard !repo.repoFullName.isEmpty else { return }
      if seen.insert(repo.repoKey).inserted {
        out.append(repo)
      }
    }
    for project in catalog.projects {
      if let remote = project.remoteRepo,
         let provider = PullRequestOverviewProvider(rawValue: remote.provider)
      {
        append(PullRequestOverviewKnownRepo(provider: provider, baseUrl: remote.baseUrl, repoFullName: remote.repoPath))
      }
      for githubRepo in project.githubRepositories {
        append(PullRequestOverviewKnownRepo(provider: .github, baseUrl: defaultGitHubBaseUrl, repoFullName: githubRepo))
      }
    }
    return out
  }

  static func buildRepoOptions(
    items: [PullRequestOverviewItem],
    knownRepos: [PullRequestOverviewKnownRepo] = []
  ) -> [PullRequestOverviewRepoOption] {
    var byKey: [String: PullRequestOverviewRepoOption] = [:]

    func ensure(provider: PullRequestOverviewProvider, baseUrl: String, repoFullName: String) -> String {
      let key = remoteRepoKey(provider: provider, baseUrl: baseUrl, repoPath: repoFullName)
      if byKey[key] == nil {
        byKey[key] = PullRequestOverviewRepoOption(
          repoKey: key,
          provider: provider,
          baseUrl: baseUrl,
          repoFullName: repoFullName,
          openCount: 0,
          attentionCount: 0,
          settledUnmergedCount: 0,
          totalCount: 0,
          latestUpdatedAtMs: 0
        )
      }
      return key
    }

    for known in knownRepos {
      let clean = known.repoFullName.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !clean.isEmpty else { continue }
      _ = ensure(provider: known.provider, baseUrl: known.baseUrl, repoFullName: clean)
    }

    for item in items {
      let key = ensure(provider: item.provider, baseUrl: item.baseUrl, repoFullName: item.repoFullName)
      guard var opt = byKey[key] else { continue }
      opt.totalCount += 1
      if item.displayStatus.isOpenLike { opt.openCount += 1 }
      if item.needsAttention { opt.attentionCount += 1 }
      if item.settledButUnmerged { opt.settledUnmergedCount += 1 }
      if item.updatedAtMs > opt.latestUpdatedAtMs { opt.latestUpdatedAtMs = item.updatedAtMs }
      byKey[key] = opt
    }

    return byKey.values.sorted { lhs, rhs in
      if lhs.attentionCount != rhs.attentionCount { return lhs.attentionCount > rhs.attentionCount }
      if lhs.openCount != rhs.openCount { return lhs.openCount > rhs.openCount }
      if lhs.latestUpdatedAtMs != rhs.latestUpdatedAtMs { return lhs.latestUpdatedAtMs > rhs.latestUpdatedAtMs }
      return lhs.repoFullName.localizedCaseInsensitiveCompare(rhs.repoFullName) == .orderedAscending
    }
  }

  static func filterItems(
    _ items: [PullRequestOverviewItem],
    filter: PullRequestOverviewFilter
  ) -> [PullRequestOverviewItem] {
    let query = filter.query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return items.filter { item in
      if filter.repoKey != "all" && !filter.repoKey.isEmpty && item.repoKey != filter.repoKey {
        return false
      }
      switch filter.state {
      case .open:
        if !item.displayStatus.isOpenLike { return false }
      case .merged:
        if item.displayStatus != .merged { return false }
      case .closed:
        if item.displayStatus != .closed { return false }
      case .all:
        break
      }
      if filter.linkedOnly && item.linkedSessions.isEmpty {
        return false
      }
      switch filter.attention {
      case .all:
        break
      case .settledUnmerged:
        if !item.settledButUnmerged { return false }
      case .needsAction:
        if !item.needsAttention { return false }
      }
      if !query.isEmpty && !matchesQuery(item, normalizedQuery: query) {
        return false
      }
      return true
    }
  }

  private static func matchesQuery(_ item: PullRequestOverviewItem, normalizedQuery: String) -> Bool {
    if item.title.lowercased().contains(normalizedQuery) { return true }
    if let remoteTitle = item.remoteTitle, remoteTitle.lowercased().contains(normalizedQuery) { return true }
    if item.repoFullName.lowercased().contains(normalizedQuery) { return true }
    if "#\(item.number)".contains(normalizedQuery) || "!\(item.number)".contains(normalizedQuery) || String(item.number) == normalizedQuery {
      return true
    }
    if let head = item.headRefName, head.lowercased().contains(normalizedQuery) { return true }
    if let author = item.authorLogin, author.lowercased().contains(normalizedQuery) { return true }
    return item.linkedSessions.contains { session in
      if session.title.lowercased().contains(normalizedQuery) { return true }
      if let branch = session.branchName, branch.lowercased().contains(normalizedQuery) { return true }
      return false
    }
  }

  static func compareItems(
    _ lhs: PullRequestOverviewItem,
    _ rhs: PullRequestOverviewItem,
    sortMode: PullRequestOverviewSortMode
  ) -> Bool {
    if sortMode == .attention && lhs.attentionRank != rhs.attentionRank {
      return lhs.attentionRank < rhs.attentionRank
    }
    if lhs.updatedAtMs != rhs.updatedAtMs {
      return lhs.updatedAtMs > rhs.updatedAtMs
    }
    return lhs.number > rhs.number
  }

  static func groupAndSort(
    _ items: [PullRequestOverviewItem],
    groupMode: PullRequestOverviewGroupMode,
    sortMode: PullRequestOverviewSortMode
  ) -> [PullRequestOverviewGroup] {
    let sorted = items.sorted { compareItems($0, $1, sortMode: sortMode) }
    if sorted.isEmpty { return [] }
    if groupMode == .flat {
      let first = sorted[0]
      return [
        PullRequestOverviewGroup(
          repoKey: "__all__",
          provider: first.provider,
          baseUrl: first.baseUrl,
          repoFullName: "",
          openCount: sorted.filter { $0.displayStatus.isOpenLike }.count,
          attentionCount: sorted.filter(\.needsAttention).count,
          items: sorted
        ),
      ]
    }

    var order: [String] = []
    var byRepo: [String: PullRequestOverviewGroup] = [:]
    for item in sorted {
      if var group = byRepo[item.repoKey] {
        group.items.append(item)
        if item.displayStatus.isOpenLike { group.openCount += 1 }
        if item.needsAttention { group.attentionCount += 1 }
        byRepo[item.repoKey] = group
      } else {
        order.append(item.repoKey)
        byRepo[item.repoKey] = PullRequestOverviewGroup(
          repoKey: item.repoKey,
          provider: item.provider,
          baseUrl: item.baseUrl,
          repoFullName: item.repoFullName,
          openCount: item.displayStatus.isOpenLike ? 1 : 0,
          attentionCount: item.needsAttention ? 1 : 0,
          items: [item]
        )
      }
    }

    return order.compactMap { byRepo[$0] }.sorted { lhs, rhs in
      if sortMode == .attention {
        let lhsBest = lhs.items.first?.attentionRank ?? 99
        let rhsBest = rhs.items.first?.attentionRank ?? 99
        if lhsBest != rhsBest { return lhsBest < rhsBest }
      }
      let lhsUpdated = lhs.items.first?.updatedAtMs ?? 0
      let rhsUpdated = rhs.items.first?.updatedAtMs ?? 0
      if lhsUpdated != rhsUpdated { return lhsUpdated > rhsUpdated }
      return lhs.repoFullName.localizedCaseInsensitiveCompare(rhs.repoFullName) == .orderedAscending
    }
  }

  // MARK: - Fetch Planner (Privacy / E2EE / Ownership Boundaries)

  /// Mirrors Web `planRepoPullRequestFetches` on mobile (no local desktop IPC):
  /// - Plaintext workspace: Tier 1 hosted GitHub GraphQL, Tier 2 `list-gitlab-mrs` via sealed v3 RPC,
  ///   Tier 3 anonymous public GitHub REST ONLY after `hostedReposSettled == true`.
  /// - E2EE workspace: Tier 2 `list-github-prs` & `list-gitlab-mrs` ONLY on owned online machines with
  ///   `gitHostControl >= 3 && e2eeRemoteControl >= 1`. NEVER hosted GitHub or public REST!
  /// - Unknown/locked workspace: returns `[]` (fail closed).
  static func planRemoteFetches(
    mode: WorkspaceContentMode,
    e2eeUnlocked: Bool,
    hostedReposSettled: Bool,
    hostedRepos: [String],
    candidateRepos: [PullRequestOverviewKnownRepo],
    machineCandidates: [PullRequestMachineCandidate],
    preferredMachineByRepoKey: [String: String] = [:],
    selectedRepoKey: String = "all",
    maxAllRepos: Int = defaultMaxAllRepos,
    maxPublicRepos: Int = defaultMaxPublicRepos
  ) -> [PullRequestRemoteFetchPlan] {
    if mode == .unknown { return [] }
    if mode == .e2ee && !e2eeUnlocked { return [] }

    let isPlaintext = mode == .plaintext
    let allowHosted = isPlaintext
    let allowPublicFallback = isPlaintext && hostedReposSettled

    var hostedByKey: [String: String] = [:]
    if allowHosted {
      for fullName in hostedRepos {
        let trimmed = fullName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { continue }
        let key = remoteRepoKey(provider: .github, baseUrl: defaultGitHubBaseUrl, repoPath: trimmed)
        if hostedByKey[key] == nil { hostedByKey[key] = trimmed }
      }
    }

    var orderedKeys: [String] = []
    var orderedByKey: [String: PullRequestOverviewKnownRepo] = [:]
    for repo in candidateRepos {
      if repo.provider == .github && repo.baseUrl.lowercased() != defaultGitHubBaseUrl {
        continue
      }
      let normalizedBase = repo.provider == .github ? defaultGitHubBaseUrl : repo.baseUrl
      let key = remoteRepoKey(provider: repo.provider, baseUrl: normalizedBase, repoPath: repo.repoFullName)
      if orderedByKey[key] == nil {
        orderedKeys.append(key)
        orderedByKey[key] = PullRequestOverviewKnownRepo(
          provider: repo.provider,
          baseUrl: normalizedBase,
          repoFullName: repo.repoFullName
        )
      }
    }
    if allowHosted {
      for fullName in hostedRepos {
        let trimmed = fullName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { continue }
        let key = remoteRepoKey(provider: .github, baseUrl: defaultGitHubBaseUrl, repoPath: trimmed)
        if orderedByKey[key] == nil {
          orderedKeys.append(key)
          orderedByKey[key] = PullRequestOverviewKnownRepo(
            provider: .github,
            baseUrl: defaultGitHubBaseUrl,
            repoFullName: trimmed
          )
        }
      }
    }

    func pickMachine(provider: PullRequestOverviewProvider, repoKey: String) -> PullRequestMachineCandidate? {
      let eligible = machineCandidates.filter { candidate in
        provider == .github ? candidate.canListGitHubPrs : candidate.canListGitLabMrs
      }
      if eligible.isEmpty { return nil }
      if let withLocal = eligible.first(where: { $0.localRepoKeys.contains(repoKey) }) {
        return withLocal
      }
      if let preferredId = preferredMachineByRepoKey[repoKey],
         let preferred = eligible.first(where: { $0.machineId == preferredId })
      {
        return preferred
      }
      return eligible.first
    }

    func toPlan(key: String, repo: PullRequestOverviewKnownRepo) -> PullRequestRemoteFetchPlan? {
      if repo.provider == .gitlab {
        guard let machine = pickMachine(provider: .gitlab, repoKey: key) else { return nil }
        return .machineGitLab(repoKey: key, repoFullName: repo.repoFullName, baseUrl: repo.baseUrl, machineId: machine.machineId)
      }
      if allowHosted, let hostedFullName = hostedByKey[key] {
        return .hosted(repoKey: key, repoFullName: hostedFullName)
      }
      if mode == .e2ee, let machine = pickMachine(provider: .github, repoKey: key) {
        return .machineGitHub(repoKey: key, repoFullName: repo.repoFullName, machineId: machine.machineId, allowPublicFallback: false)
      }
      if allowPublicFallback {
        return .publicGitHub(repoKey: key, repoFullName: repo.repoFullName)
      }
      return nil
    }

    if selectedRepoKey != "all" && !selectedRepoKey.isEmpty {
      guard let selected = orderedByKey[selectedRepoKey],
            let plan = toPlan(key: selectedRepoKey, repo: selected)
      else { return [] }
      return [plan]
    }

    var hostedPlans: [PullRequestRemoteFetchPlan] = []
    var machinePlans: [PullRequestRemoteFetchPlan] = []
    var publicPlans: [PullRequestRemoteFetchPlan] = []
    for key in orderedKeys {
      guard let repo = orderedByKey[key], let plan = toPlan(key: key, repo: repo) else { continue }
      switch plan {
      case .hosted: hostedPlans.append(plan)
      case .machineGitHub, .machineGitLab: machinePlans.append(plan)
      case .publicGitHub: publicPlans.append(plan)
      }
    }

    let selectedHosted = Array(hostedPlans.prefix(maxAllRepos))
    let afterHosted = max(0, maxAllRepos - selectedHosted.count)
    let selectedMachine = Array(machinePlans.prefix(afterHosted))
    let afterMachine = max(0, afterHosted - selectedMachine.count)
    let selectedPublic = Array(publicPlans.prefix(min(afterMachine, maxPublicRepos)))
    return selectedHosted + selectedMachine + selectedPublic
  }

  /// Opening a PR and moving its draft to another computer must use the same repository identity.
  static func checkoutRepoKey(_ project: SessionProject) -> String? {
    guard !project.isGroup, !project.id.hasPrefix("github:"), !project.machineId.isEmpty,
          project.hasCheckoutRemote != false else { return nil }
    if let remote = project.remoteRepo {
      guard let provider = PullRequestOverviewProvider(rawValue: remote.provider) else { return nil }
      return remoteRepoKey(provider: provider, baseUrl: remote.baseUrl, repoPath: remote.repoPath)
    }
    guard let repo = project.repoFullName, !repo.isEmpty else { return nil }
    return remoteRepoKey(provider: .github, baseUrl: defaultGitHubBaseUrl, repoPath: repo)
  }

  /// Resolves which project / context to seed when opening "Start conversation" for a PR/repo.
  /// Prefers an online local checkout matching the repo, falling back to `github:<repoFullName>`
  /// strictly when `allowHostedGitHub` is true (plaintext workspaces only).
  static func resolveCreateTarget(
    for item: PullRequestOverviewItem,
    catalog: SessionCatalog,
    onlineMachineIds: Set<String>,
    allowHostedGitHub: Bool
  ) -> (projectId: String?, context: String?, machineId: String?) {
    let targetKey = item.repoKey
    // History can keep a repository row long after its computer was unpaired.
    // Presence only ranks paired computers: an offline checkout can still be the right one.
    let paired = Set(catalog.machineIds)
    let localCandidates = catalog.projects.filter { project in
      guard paired.contains(project.machineId), checkoutRepoKey(project) == targetKey else { return false }
      if let pending = catalog.pendingMachineCatalogs, !pending.contains(project.machineId),
         project.rootPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
      return true
    }
    if let checkout = localCandidates.first(where: { onlineMachineIds.contains($0.machineId) }) ?? localCandidates.first {
      return (checkout.id, "local", checkout.machineId)
    }
    if allowHostedGitHub && item.provider == .github {
      return ("github:\(item.repoFullName)", "github", nil)
    }
    return (nil, nil, nil)
  }
}
