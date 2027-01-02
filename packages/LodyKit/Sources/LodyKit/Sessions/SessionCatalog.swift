import Foundation

struct SessionPullRequest: Decodable, Equatable, Sendable {
  var repository: String
  var number: Int
  var status: String
  var provider: String? = nil
  var baseUrl: String? = nil
  var ci: String?
  var url: String? = nil
  /// GitHub merge state: `c` clean, `b` blocked, `d` conflicts, `h` behind, `u` unstable,
  /// `q` waiting in the merge queue.
  var merge: String? = nil

  var isGitLab: Bool { provider == "gitlab" }

  /// Web `resolveSessionPullRequestDisplayStatus`: `queued` only for an open PR in GitHub's merge
  /// queue; merged, closed and draft always win over a stale queue mark.
  var displayStatus: String { status == "open" && merge == "q" ? "queued" : status }

  var resolvedURL: String {
    if let url, !url.isEmpty { return url }
    if isGitLab {
      let base = (baseUrl ?? "https://gitlab.com").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
      return "\(base)/\(repository)/-/merge_requests/\(number)"
    }
    return "https://github.com/\(repository)/pull/\(number)"
  }
}

/// A PR link the computer has not associated yet (web `SessionPullRequestLinkListItem` pending):
/// `checking` until GitHub confirms it, `unreadable` when the computer's GitHub account could not
/// read it, `unsupported` for a provider Lody does not read.
struct SessionPullRequestLink: Decodable, Equatable, Sendable {
  var url: String
  var repository: String?
  var number: Int?
  var reason: String
}

/// One repository or folder of a Project group conversation, in placement order.
struct SessionProjectMember: Decodable, Equatable, Sendable {
  var id: String
  /// Path under the conversation's directory, e.g. `api/proto`.
  var path: String
  /// `github` or `local`.
  var kind: String
  var depth = 0
  var submodule = false
  /// `additional` / `link`: a local folder used in place, with no branch or PR.
  var access: String?
  var repoFullName: String?
  var branch: String?
  var diff: SessionDiff?
  var dirty: Bool?
  var unpushed: Bool?
  /// The member repository's current PR (the last one recorded for it).
  var pullRequest: SessionPullRequest?

  /// Web `repoFullName ?? path`.
  var identity: String { repoFullName ?? path }
  var inPlace: Bool { access == "additional" || access == "link" }
}

struct SessionDiff: Decodable, Equatable, Sendable {
  var add: Int
  var del: Int
  var files: Int?
}

/// The frozen Project group snapshot of a conversation (session meta `projectRun`).
struct SessionProjectRun: Decodable, Equatable, Sendable {
  var id: String
  var name: String
  var members: [SessionProjectMember]

  /// Current PRs across members, one per repository.
  var pullRequests: [SessionPullRequest] { members.compactMap(\.pullRequest) }
}

struct SessionItem: Equatable, Sendable {
  var id: String
  var title = ""
  var status = "idle"
  var archived = false
  var isTabClosed = false
  var pinned = false
  /// The owning Lody user; nil from runtimes older than the field.
  var userId: String?
  /// The agent config (ACP provider) the session runs; picks its model capability.
  var agentConfigId: String?
  /// Agent Role provenance written on session creation (`SessionMeta.agentRoleId`).
  var agentRoleId: String?
  var projectId = ""
  var createdAt = "" {
    didSet { cachedCreatedAtMs.value = Self.parse(createdAt) }
  }
  var openedBySessionId: String?
  var openedByRootSessionId: String?
  /// An absent field inherits the opener. Explicit null (detached) suppresses both opener fields.
  var parentConversationId: String?
  var detached = false
  var childSessionPlacement: String?
  var parentSessionId: String?
  var lastMessageAt: Double?
  /// Session meta `unreadMessageAt`: the latest human-alertable message. Absent falls back to
  /// `lastMessageAt`; an explicit null (`unreadQuiet`) means only Agent-consumed output ran.
  var unreadMessageAt: Double?
  var unreadQuiet = false
  var lastReadAt: Double?
  var lastRunningSeen: Double?
  var awaitingUserSince: Double?
  var snoozedUntil: Double?
  var settledAt: Double?
  var focusRestoredAt: Double?
  /// Latest user turn id recorded in `:meta` (for Outbox reconciliation).
  var latestUserMsgId: String?
  /// Latest user turn the machine finished (session meta `lastHandledUserMsgId`).
  var lastHandledUserMsgId: String?
  /// Latest user turn that ended in failure (session meta `lastFailedUserMsgId`).
  var lastFailedUserMsgId: String?
  /// Latest failed user turn acknowledged in the foreground (session meta `lastSeenFailedUserMsgId`).
  var lastSeenFailedUserMsgId: String?
  /// Device-local seen failed turn watermark overlaid from `LocalStore`.
  var localSeenFailedUserMsgId: String?
  var branchName: String?
  /// Web `session.baseBranch || project.branch`; the Copy menu offers it beside a different current branch.
  var baseBranch: String?
  var modelName: String?
  var modelNeverRan = false
  var diff: [String: Int] = [:]
  var lastViewedMessageAt: Double?
  var machineId = ""
  var cliType = ""
  var agentType = ""
  var resume: String?
  var pullRequests: [SessionPullRequest] = []
  /// Linked PRs not yet associated, in link order (runtime `pullRequestLinks`).
  var pullRequestLinks: [SessionPullRequestLink] = []
  var iosSimulatorPreviewRequestId: String?
  var androidEmulatorPreviewRequestId: String?
  /// Uncommitted changes / local commits the remote lacks (the action bar's Commit & Push).
  var workspaceDirty = false
  var workspaceUnpushed = false
  /// Auto delivery progress written by the owning machine (`SessionMeta.autoDelivery`).
  var autoDelivery: SessionAutoDelivery?
  /// Present for Project group conversations.
  var projectRun: SessionProjectRun?
  /// A local creation the catalog has not read back yet (Outbox); the runtime layout cannot list it.
  var pending = false
  /// Cached parsed epoch-ms for `createdAt`, excluded from `Equatable` so decoded and constructed items match.
  var cachedCreatedAtMs = IgnoredInEquality<Double?>(nil)

  struct IgnoredInEquality<Value: Sendable>: Equatable, Sendable {
    var value: Value
    init(_ value: Value) { self.value = value }
    static func == (_: Self, _: Self) -> Bool { true }
  }

  var activityAt: Double {
    var best: Double?
    for candidate in [lastMessageAt, lastRunningSeen, awaitingUserSince] {
      guard let candidate, candidate.isFinite else { continue }
      best = best.map { max($0, candidate) } ?? candidate
    }
    if let best { return best }
    if let cached = cachedCreatedAtMs.value { return cached }
    return createdAt.isEmpty ? .nan : Self.parse(createdAt) ?? .nan
  }

  /// An explicit null detaches even when the immutable opener remains. Tabs own their receipts.
  var isAttachedConversation: Bool {
    parentSessionId == nil && logicalParentId != nil
  }

  /// The message time that drives unread (shared `resolveSessionEffectiveUnreadAt`).
  var unreadAt: Double? { isAttachedConversation || unreadQuiet ? nil : unreadMessageAt ?? lastMessageAt }

  private static let isoFractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
  private static let isoPlain = Date.ISO8601FormatStyle()

  private static func parse(_ value: String) -> Double? {
    guard !value.isEmpty else { return nil }
    guard let date = (try? isoFractional.parse(value)) ?? (try? isoPlain.parse(value)) else { return nil }
    return date.timeIntervalSince1970 * 1000
  }
}

extension SessionItem {
  var logicalParentId: String? {
    detached ? nil : parentConversationId ?? openedBySessionId
  }

  /// Runtime parents omit roots. Without that map only legacy rows may try the recorded root.
  func familyParent(parents: [String: String]?, resolve: (String) -> String?) -> String? {
    if !archived, let parents { return parents[id].flatMap(resolve) }
    if let parent = logicalParentId.flatMap(resolve) { return parent }
    guard !detached, parentConversationId == nil else { return nil }
    return openedByRootSessionId.flatMap(resolve)
  }

  /// The latest finished turn failed and has not been closed, archived, or viewed yet
  /// (web `hasUnseenFailedLatestTurn`). A later handled or canceled turn moves
  /// `lastHandledUserMsgId` on, and viewing writes `lastSeenFailedUserMsgId`.
  var latestTurnFailed: Bool {
    guard !isTabClosed, !archived, let failed = lastFailedUserMsgId else { return false }
    guard failed == lastHandledUserMsgId else { return false }
    return lastSeenFailedUserMsgId != failed && localSeenFailedUserMsgId != failed
  }

  var outboxWatermarks: CatalogSessionWatermarks {
    CatalogSessionWatermarks(
      latestUserMsgId: latestUserMsgId,
      lastHandledUserMsgId: lastHandledUserMsgId,
      lastFailedUserMsgId: lastFailedUserMsgId,
      archived: archived,
      machineId: machineId.isEmpty ? nil : machineId
    )
  }
}

extension SessionItem {
  /// Offline fixtures only: what the catalog shows once the runtime has written the unlink.
  mutating func unlinkPullRequest(_ url: String) {
    let key = url.lowercased()
    pullRequests.removeAll { ($0.url ?? "").lowercased() == key }
    pullRequestLinks.removeAll { $0.url.lowercased() == key }
  }
}

extension SessionItem {
  static func markedPending(_ session: SessionItem) -> SessionItem {
    var session = session
    session.pending = true
    return session
  }
}

extension SessionItem: Decodable {
  private enum CodingKeys: String, CodingKey {
    case id, title, status, isTabClosed, archived, pinned, projectId, createdAt, openedBySessionId, openedByRootSessionId
    case childSessionPlacement, parentSessionId, parentConversationId, lastMessageAt, unreadMessageAt, lastReadAt, lastRunningSeen, awaitingUserSince
    case snoozedUntil, settledAt, focusRestoredAt, branchName, baseBranch, lastModel, diff, machineId
    case latestUserMsgId, lastHandledUserMsgId, lastFailedUserMsgId, lastSeenFailedUserMsgId
    case cliType, agentType, resume, pullRequests, pullRequestLinks, iosSimulatorPreviewRequestId, androidEmulatorPreviewRequestId, userId, agentConfigId, agentRoleId
    case workspaceDirty, workspaceUnpushed, autoDelivery, projectRun
  }

  private struct Model: Decodable {
    var modelId: String?
    var name: String?
  }

  private struct Diff: Decodable {
    var add: Int?
    var del: Int?
    var files: Int?
  }

  init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    func present(_ text: String?) -> String? { text?.isEmpty == false ? text : nil }
    func value<T: Decodable>(_ key: CodingKeys) -> T? { (try? values.decodeIfPresent(T.self, forKey: key)) ?? nil }
    id = try values.decode(String.self, forKey: .id)
    title = value(.title) ?? ""
    status = value(.status) ?? "idle"
    archived = value(.archived) ?? false
    isTabClosed = value(.isTabClosed) ?? false
    pinned = value(.pinned) ?? false
    userId = present(value(.userId))
    agentConfigId = present(value(.agentConfigId))
    agentRoleId = present(value(.agentRoleId))
    projectId = value(.projectId) ?? ""
    createdAt = value(.createdAt) ?? ""
    cachedCreatedAtMs = IgnoredInEquality(Self.parse(createdAt))
    openedBySessionId = present(value(.openedBySessionId))
    openedByRootSessionId = present(value(.openedByRootSessionId))
    parentConversationId = present(value(.parentConversationId))
    detached = values.contains(.parentConversationId) && ((try? values.decodeNil(forKey: .parentConversationId)) ?? false)
    parentSessionId = present(value(.parentSessionId))
    childSessionPlacement = present(value(.childSessionPlacement))
    lastMessageAt = value(.lastMessageAt)
    unreadMessageAt = value(.unreadMessageAt)
    unreadQuiet = values.contains(.unreadMessageAt) && ((try? values.decodeNil(forKey: .unreadMessageAt)) ?? false)
    lastReadAt = value(.lastReadAt)
    lastRunningSeen = value(.lastRunningSeen)
    awaitingUserSince = value(.awaitingUserSince)
    snoozedUntil = value(.snoozedUntil)
    settledAt = value(.settledAt)
    focusRestoredAt = value(.focusRestoredAt)
    latestUserMsgId = value(.latestUserMsgId)
    lastHandledUserMsgId = present(value(.lastHandledUserMsgId))
    lastFailedUserMsgId = present(value(.lastFailedUserMsgId))
    lastSeenFailedUserMsgId = present(value(.lastSeenFailedUserMsgId))
    branchName = present(value(.branchName))
    baseBranch = present(value(.baseBranch))
    machineId = value(.machineId) ?? ""
    cliType = value(.cliType) ?? ""
    agentType = value(.agentType) ?? ""
    resume = present(value(.resume))
    pullRequests = value(.pullRequests) ?? []
    pullRequestLinks = value(.pullRequestLinks) ?? []
    iosSimulatorPreviewRequestId = present(value(.iosSimulatorPreviewRequestId))
    androidEmulatorPreviewRequestId = present(value(.androidEmulatorPreviewRequestId))
    workspaceDirty = value(.workspaceDirty) ?? false
    workspaceUnpushed = value(.workspaceUnpushed) ?? false
    autoDelivery = value(.autoDelivery)
    projectRun = value(.projectRun)
    modelNeverRan = values.contains(.lastModel) && ((try? values.decodeNil(forKey: .lastModel)) ?? false)
    if let model: Model = value(.lastModel) {
      modelName = [model.name, model.modelId].compactMap { $0 }.first { !$0.isEmpty } ?? ""
    }
    if let diff: Diff = value(.diff), let add = diff.add, let del = diff.del {
      self.diff = ["add": add, "del": del]
      if let files = diff.files { self.diff["files"] = files }
    }
  }
}

struct SessionProjectRemoteRepo: Decodable, Equatable, Sendable {
  var provider: String
  var baseUrl: String
  var repoPath: String
}

struct SessionProject: Decodable, Equatable, Sendable {
  var id: String
  var name = ""
  var rootPath = ""
  var machineId = ""
  var repoFullName: String?
  var remoteRepo: SessionProjectRemoteRepo?
  /// A machine can report a plain folder while history still supplies a repository name.
  var hasCheckoutRemote: Bool?
  /// A multi-repository project's GitHub members (`projectRun`), in member order.
  var repositories: [String] = []
  /// A Project group (`group:<id>`): its member count, from the workspace's group list.
  var memberCount: Int?

  var isGroup: Bool { id.hasPrefix("group:") }

  private enum CodingKeys: String, CodingKey { case id, name, rootPath, repoFullName, remoteRepo, hasCheckoutRemote, machineId, repositories }

  init(id: String, name: String = "", rootPath: String = "", repoFullName: String? = nil, remoteRepo: SessionProjectRemoteRepo? = nil) {
    self.id = id
    self.name = name
    self.rootPath = rootPath
    self.repoFullName = repoFullName
    self.remoteRepo = remoteRepo
  }

  init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    id = try values.decode(String.self, forKey: .id)
    name = (try? values.decodeIfPresent(String.self, forKey: .name)) ?? ""
    rootPath = (try? values.decodeIfPresent(String.self, forKey: .rootPath)) ?? ""
    machineId = (try? values.decodeIfPresent(String.self, forKey: .machineId)) ?? ""
    repoFullName = (try? values.decodeIfPresent(String.self, forKey: .repoFullName)) ?? nil
    remoteRepo = (try? values.decodeIfPresent(SessionProjectRemoteRepo.self, forKey: .remoteRepo)) ?? nil
    hasCheckoutRemote = try? values.decodeIfPresent(Bool.self, forKey: .hasCheckoutRemote)
    repositories = (try? values.decodeIfPresent([String].self, forKey: .repositories)) ?? []
  }

  /// GitHub repositories whose PRs belong to this project: its repository, or a group's members.
  var githubRepositories: [String] {
    var result = repositories
    if let repoFullName, !repoFullName.isEmpty { result.insert(repoFullName, at: 0) }
    if result.isEmpty, id.hasPrefix("github:") { result.append(String(id.dropFirst(7))) }
    return result
  }
}

/// Positions only. The lookup always reads the current rows, including local
/// viewed watermarks. Copies of a confirmed revision can share this metadata.
struct SessionIndex: Sendable {
  let positions: [String: Int]
  let tabs: [Int]
  let linked: [Int]
  // Only positions, never lock-screen content. Local viewed/failed overlays
  // affect emphasis, not the running, attention or unread criteria.
  private(set) var activityPositions = IndexSet()

  mutating func updateActivity(at index: Int, for row: SessionItem) {
    let eligible = ConversationActivityPolicy.status(for: row) != nil
    guard eligible != activityPositions.contains(index) else { return }
    if eligible { activityPositions.insert(index) }
    else { activityPositions.remove(index) }
  }

  let hasPending: Bool
  private(set) var sessionCounts: [String: Int] = [:]
  let active: HomeFilterCounts
  let archived: HomeFilterCounts

  init(_ rows: [SessionItem]) {
    var positions: [String: Int] = [:]
    positions.reserveCapacity(rows.count)
    var tabs: [Int] = []
    var linked: [Int] = []
    var pending = false
    var active = HomeFilterCounts()
    var archived = HomeFilterCounts()
    for i in rows.indices {
      let row = rows[i]
      if positions[row.id] == nil { positions[row.id] = i }
      if Self.hasPullRequest(row) { linked.append(i) }
      if ConversationActivityPolicy.status(for: row) != nil { activityPositions.insert(i) }
      if row.pending && !row.archived { pending = true }
      if !row.archived, !row.projectId.isEmpty { sessionCounts[row.projectId, default: 0] += 1 }
      if SessionRows.isTab(row) {
        if !row.archived && row.childSessionPlacement != "side-panel" { tabs.append(i) }
      } else if row.archived {
        archived.include(row)
      } else {
        active.include(row)
      }
    }
    self.positions = positions
    self.tabs = tabs
    self.linked = linked
    self.hasPending = pending
    self.active = active
    self.archived = archived
  }

  static func hasPullRequest(_ row: SessionItem) -> Bool {
    !row.pullRequests.isEmpty || row.projectRun?.members.contains { $0.pullRequest != nil } == true
  }

  static func sameMembership(_ a: SessionItem, _ b: SessionItem) -> Bool {
    a.id == b.id && a.projectId == b.projectId && a.archived == b.archived && a.pending == b.pending &&
      a.machineId == b.machineId && a.userId == b.userId &&
      a.parentSessionId == b.parentSessionId && a.childSessionPlacement == b.childSessionPlacement &&
      hasPullRequest(a) == hasPullRequest(b)
  }
}

protocol SessionLookup {
  subscript(_ id: String) -> SessionItem? { get }
}

extension Dictionary: SessionLookup where Key == String, Value == SessionItem {}

struct IndexedSessions: SessionLookup {
  let rows: [SessionItem]
  let positions: [String: Int]
  subscript(_ id: String) -> SessionItem? { positions[id].map { rows[$0] } }
}

struct SessionCatalog: Equatable, Sendable {
  var projects: [SessionProject] = []
  var sessions: [SessionItem] = [] {
    didSet { preparedIndex.value = nil }
  }
  private(set) var preparedIndex = SessionItem.IgnoredInEquality<SessionIndex?>(nil)

  mutating func prepareIndex() {
    preparedIndex.value = SessionIndex(sessions)
  }

  enum SessionReuse { case unchanged, updated }

  // Reuse an index only with the rows it describes. Reject the entire edit
  // before mutating anything if any membership or project count could change.
  mutating func reuseSessions(from base: Self, edits: [(Int, SessionItem)]) -> SessionReuse? {
    guard var index = base.preparedIndex.value else { return nil }
    var values = base.sessions
    var reuse = SessionReuse.unchanged
    for (i, value) in edits {
      guard values.indices.contains(i), SessionIndex.sameMembership(values[i], value) else { return nil }
      if values[i] == value { continue }
      values[i] = value
      index.updateActivity(at: i, for: value)
      reuse = .updated
    }
    sessions = values
    preparedIndex.value = index
    return reuse
  }

  var listMetadata: Self {
    var copy = self
    copy.sessions = []
    copy.projects = []
    copy.statusView?.nowMs = 0
    copy.statusView?.receivedAt = nil
    return copy
  }

  var machineIds: [String] = []
  /// Computers still waiting for their first :mf: snapshot. Older catalogs omit this signal.
  var pendingMachineCatalogs: Set<String>?
  var machineNames: [String: String] = [:]
  /// Computer id to OS (`darwin` / `win32` / `linux`), for its icon.
  var machineOs: [String: String] = [:]
  /// Computer id to owner user id (or `svc_ws_<workspaceId>` for shared workspace Cloud Machines).
  var machineOwners: [String: String] = [:]
  /// Computer id to `available` / `upgrade-required` for iOS Simulator preview (Macs only).
  var machineSimulators: [String: String] = [:]
  /// Computer id to `available` when its CLI offers Android Emulator preview, on any OS.
  var machineEmulators: [String: String] = [:]
  /// Computer id to numeric protocol capability versions advertised by its CLI.
  var machineCapabilities: [String: [String: Int]] = [:]
  /// The shared runtime's Status view and pin layout; nil from a runtime or cache older than it.
  var statusView: StatusViewLayouts?
  /// Pin section definitions in display order.
  var pinSections: [StatusViewPinSection] = []

  func session(_ id: String) -> SessionItem? {
    if let index = preparedIndex.value { return index.positions[id].map { sessions[$0] } }
    return sessions.first { $0.id == id }
  }

  var sessionWatermarks: [String: CatalogSessionWatermarks] {
    Dictionary(sessions.map { ($0.id, $0.outboxWatermarks) }, uniquingKeysWith: { first, _ in first })
  }

  var repos: [String: String] {
    Dictionary(projects.compactMap { project in
      guard let repo = project.repoFullName, !repo.isEmpty else { return nil }
      return (project.id, repo)
    }, uniquingKeysWith: { _, last in last })
  }

  func supportsPreviewStopProcess(machineId: String) -> Bool {
    (machineCapabilities[machineId]?["previewStopProcess"] ?? 0) >= 1
  }

  func viewed(_ views: [String: Double], seenFailures: [String: String] = [:]) -> SessionCatalog {
    guard !views.isEmpty || !seenFailures.isEmpty else { return self }
    var next = self
    if let index = preparedIndex.value, index.positions.count == sessions.count,
       views.count + seenFailures.count < sessions.count {
      // Usually only a few local overrides exist. Avoid mapping the directory
      // and avoid copying the array at all when none of these ids are present.
      for (id, value) in views {
        if let i = index.positions[id] { next.sessions[i].lastViewedMessageAt = value }
      }
      for (id, value) in seenFailures {
        if let i = index.positions[id] { next.sessions[i].localSeenFailedUserMsgId = value }
      }
      next.preparedIndex = preparedIndex
      return next
    }
    next.sessions = sessions.map { session in
      var session = session
      if let viewedAt = views[session.id] {
        session.lastViewedMessageAt = viewedAt
      }
      if let seenFailed = seenFailures[session.id] {
        session.localSeenFailedUserMsgId = seenFailed
      }
      return session
    }
    next.preparedIndex = preparedIndex
    return next
  }

  static func decode(saved: Data, pending: [SessionItem] = []) -> SessionCatalog? {
    decodeWithUsage(saved: saved, pending: pending)?.catalog
  }

  static func decodeWithUsage(saved: Data, pending: [SessionItem] = []) -> (catalog: SessionCatalog, usage: [String: AgentUsage])? {
    struct Shape: Decodable {
      var agentUsage: Lossy<[String: AgentUsage]>?
      var projects: [Lossy<SessionProject>]
      var sessions: [Lossy<SessionItem>]
      var machineIds: [Lossy<String>]
      var pendingMachineCatalogs: Lossy<Set<String>>?
      var machineNames: Lossy<[String: String]>?
      var machineOs: Lossy<[String: String]>?
      var machineOwners: Lossy<[String: String]>?
      var machineSimulators: Lossy<[String: String]>?
      var machineEmulators: Lossy<[String: String]>?
      var machineCapabilities: Lossy<[String: [String: Int]]>?
      var statusView: Lossy<StatusViewLayouts>?
      var pinSections: [Lossy<StatusViewPinSection>]?
    }
    struct Saved: Decodable {
      var catalog: Shape
      /// Device time the catalog was received (`CatalogSession` wraps every saved catalog with it).
      var syncedAt: Double?
      // Delta snapshots sample the server clock independently of reusable layout rows.
      var statusNowMs: Double?
    }
    guard let wrapper = try? JSONDecoder().decode(Saved.self, from: saved) else { return nil }
    let shape = wrapper.catalog
    var statusView = shape.statusView?.value
    if let sample = wrapper.statusNowMs { statusView?.nowMs = sample }
    statusView?.receivedAt = wrapper.syncedAt
    let catalog = SessionCatalog(
      projects: shape.projects.compactMap(\.value), sessions: shape.sessions.compactMap(\.value) + pending,
      machineIds: shape.machineIds.compactMap(\.value), pendingMachineCatalogs: shape.pendingMachineCatalogs?.value,
      machineNames: shape.machineNames?.value ?? [:], machineOs: shape.machineOs?.value ?? [:], machineOwners: shape.machineOwners?.value ?? [:], machineSimulators: shape.machineSimulators?.value ?? [:],
      machineEmulators: shape.machineEmulators?.value ?? [:], machineCapabilities: shape.machineCapabilities?.value ?? [:],
      statusView: statusView, pinSections: (shape.pinSections ?? []).compactMap(\.value)
    )
    return (catalog, shape.agentUsage?.value ?? [:])
  }
}

// A malformed entry is dropped rather than discarding the whole catalog.
struct Lossy<T: Decodable>: Decodable {
  var value: T?

  init(from decoder: any Decoder) throws {
    value = try? T(from: decoder)
  }
}
