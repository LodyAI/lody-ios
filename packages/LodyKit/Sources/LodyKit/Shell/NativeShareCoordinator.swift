import LodyCore
import UIKit

@MainActor
final class NativeShareCoordinator {
  var workspaceMode: (String) -> WorkspaceContentMode = { WorkspaceModePins.shared.mode($0) }
  var prepareDelivery: ((_ workspaceId: String, _ userId: String) -> Void)?
  private var drain: Task<Void, Never>?
  private var form: LodyPageController?
  private var prefetch: Task<Void, Never>?
  private var failed: Set<String> = []
  private var pendingWake = false
  private var scope = ""
  private var catalogJSON = ""
  private var completedOptionsKey = ""
  private var inFlightOptionsKey = ""
  private var refreshedBranches: Set<String> = []
  private var snapshotVersion = 0
  private var prefetchDeadline: ContinuousClock.Instant?
  private var snapshotCache: (
    scope: String,
    catalogRevision: Int?,
    pendingSessionIds: [String],
    sort: InboxSort,
    projects: [SessionProject],
    machineIds: [String],
    machineNames: [String: String],
    machineOs: [String: String],
    encodedProjects: [CreateProject],
    json: String
  )?

  /// Requests an inbox drain. When local auth is still settling (cold launch from `lody://share`),
  /// remembers the request until the next `reconcile()` rather than wiping or missing the handoff.
  func requestWake(ready: Bool) {
    if ready {
      pendingWake = false
      wake()
    } else {
      pendingWake = true
    }
  }

  func wake() {
    pendingWake = false
    failed.removeAll()
    reconcile()
  }

  /// Marks the Share Extension snapshot stale when runtime options, presence, or roles catch up
  /// after initial catalog load so machines, agents, and branches refresh without manual retry.
  func refreshSnapshot() {
    snapshotVersion += 1
    completedOptionsKey = ""
    inFlightOptionsKey = ""
    reconcile()
  }

  func stop() {
    drain?.cancel(); drain = nil; prefetch?.cancel(); prefetch = nil; prefetchDeadline = nil
    if let form { LodyShell.shared.close(from: form) }
    pendingWake = false
    scope = ""; completedOptionsKey = ""; inFlightOptionsKey = ""; catalogJSON = ""
    refreshedBranches.removeAll(); snapshotCache = nil
  }

  func reconcile() {
    if pendingWake {
      pendingWake = false
      failed.removeAll()
    }
    let state = SessionSource.live.state
    let activePlaintext = !state.key.isEmpty && workspaceMode(state.workspaceId) == .plaintext
    if activePlaintext {
      if scope != state.key {
        drain?.cancel(); drain = nil; prefetch?.cancel(); prefetch = nil; prefetchDeadline = nil
        if let form { LodyShell.shared.close(from: form) }
        scope = state.key; failed.removeAll()
        completedOptionsKey = ""; inFlightOptionsKey = ""
        refreshedBranches.removeAll(); snapshotCache = nil
      }
      snapshot(state)
    } else {
      // Never export encrypted or unknown workspace metadata to the Share Extension.
      if !state.key.isEmpty || AuthSession.shared.snapshot.account == nil {
        ShareStore.clearCatalog()
      }
      prefetch?.cancel(); prefetch = nil; prefetchDeadline = nil
      completedOptionsKey = ""; inFlightOptionsKey = ""; catalogJSON = ""; snapshotCache = nil
      if state.key.isEmpty {
        drain?.cancel(); drain = nil
        if let form { LodyShell.shared.close(from: form) }
        scope = ""
        refreshedBranches.removeAll()
        return
      }
      if scope != state.key {
        drain?.cancel(); drain = nil
        if let form { LodyShell.shared.close(from: form) }
        scope = state.key; failed.removeAll(); refreshedBranches.removeAll()
      }
    }
    guard drain == nil else { return }
    guard ShareStore.pending().contains(where: { !failed.contains($0.id) }) else { return }
    drain = Task { [weak self] in
      guard let self else { return }
      defer { if !Task.isCancelled { drain = nil } }
      for entry in ShareStore.pending() where !failed.contains(entry.id) {
        guard !Task.isCancelled else { return }
        let account = AuthSession.shared.snapshot.account
        let deliveryKind: ShareDeliveryKind
        switch entry.delivery {
        case .send: deliveryKind = .directOutbox
        case .edit: deliveryKind = .editForm
        }
        switch ShareInboxRouting.resolve(
          user: account?.user.id ?? "",
          workspaces: account?.workspaces.map(\.id) ?? [],
          selected: state.workspaceId,
          loading: state.loading,
          entryUser: entry.userId,
          entryWorkspace: entry.workspaceId,
          workspaceAdmission: admission(for: entry.workspaceId),
          delivery: deliveryKind
        ) {
        case .discard:
          ShareStore.remove(entry.id)
          continue
        case .discardUnsupported:
          ShareStore.remove(entry.id)
          toast("workspace.e2ee.unsupported")
          continue
        case .skip:
          continue
        case .workspace(let id):
          CatalogSession.shared.selectWorkspace(id)
          DispatchQueue.main.async { [weak self] in self?.reconcile() }
          return
        case .wait:
          return
        case .deliver:
          await deliver(entry, scope: state.key)
        }
      }
    }
  }

  private func admission(for workspaceId: String) -> ShareWorkspaceAdmission {
    switch workspaceMode(workspaceId) {
    case .plaintext: return .plaintext
    case .e2ee: return .encrypted
    case .unknown: return .unknown
    }
  }

  private func isActivePlaintextScope(_ expectedScope: String, workspaceId: String) -> Bool {
    !Task.isCancelled && SessionSource.live.state.key == expectedScope && workspaceMode(workspaceId) == .plaintext
  }

  private func snapshot(_ state: SessionListState) {
    let index = UserDefaults.standard.integer(forKey: "inboxProjectSort")
    let sort = InboxSort.allCases.indices.contains(index) ? InboxSort.allCases[index] : .name
    // Presence and connection deliveries do not change the extension's catalog.
    // Retain only the latest projection; persistence failures still retry below.
    let cacheMatches: Bool
    if let cached = snapshotCache, cached.scope == state.key, cached.sort == sort {
      if sort == .name {
        if cached.catalogRevision != nil, cached.catalogRevision == state.catalogRevision {
          cacheMatches = true
        } else {
          cacheMatches = cached.projects == state.catalog.projects
            && cached.machineIds == state.catalog.machineIds
            && cached.machineNames == state.catalog.machineNames
            && cached.machineOs == state.catalog.machineOs
        }
      } else {
        cacheMatches = cached.catalogRevision != nil
          && cached.catalogRevision == state.catalogRevision
          && cached.pendingSessionIds == state.pendingSessionIds
      }
    } else {
      cacheMatches = false
    }
    if !cacheMatches {
      let projects = state.catalog.creatableCreateProjects(sort: sort)
      let catalog = ShareCatalog(
        userId: state.userId, workspaceId: state.workspaceId, projects: projects,
        machineIds: state.catalog.machineIds, machineNames: state.catalog.machineNames,
        machineOs: state.catalog.machineOs)
      snapshotCache = (
        state.key,
        state.catalogRevision,
        state.pendingSessionIds,
        sort,
        state.catalog.projects,
        state.catalog.machineIds,
        state.catalog.machineNames,
        state.catalog.machineOs,
        projects,
        CreateJSON.encode(catalog)
      )
    }
    guard let cached = snapshotCache else { return }
    let projects = cached.encodedProjects
    let json = cached.json
    if json != catalogJSON {
      do { try ShareStore.writeCatalog(json); catalogJSON = json }
      catch { report(error, operation: "snapshot") }
    }
    guard !state.loading, state.connected else { return }
    let machineKey = state.catalog.machineIds.sorted().joined(separator: ",")
    let key = "\(state.key):\(snapshotVersion):\(machineKey):" + projects.prefix(10).map(\.id).joined(separator: ",")
    guard key != completedOptionsKey, key != inFlightOptionsKey else { return }
    inFlightOptionsKey = key
    prefetch?.cancel()
    let githubRepos = recentGitHubRepos(projects: projects, prefs: ShareStore.prefs())
    // A machine change may signal both runtime options and a committed catalog.
    // Let the latest request use the first deadline so bursts cannot starve Share.
    let deadline = prefetchDeadline ?? ContinuousClock.now.advanced(by: .milliseconds(250))
    prefetchDeadline = deadline
    prefetch = Task { [weak self] in
      defer {
        if !Task.isCancelled, let self, self.inFlightOptionsKey == key {
          self.inFlightOptionsKey = ""
        }
      }
      do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
      guard self?.isActivePlaintextScope(state.key, workspaceId: state.workspaceId) == true else { return }
      self?.prefetchDeadline = nil
      if ShareStore.prefs() == nil,
        let prefs = await CreateSessionService.live.readPrefs(CreateSessionService.prefsKey(userId: state.userId, workspaceId: state.workspaceId)) {
        guard self?.isActivePlaintextScope(state.key, workspaceId: state.workspaceId) == true else { return }
        try? ShareStore.writePrefs(prefs)
      }
      // Mirror any already-cached GitHub branches from LocalStore immediately so the Share
      // Extension never shows "not synced" for repos the app already knows about.
      for repo in githubRepos where ShareStore.branches(repo) == nil {
        guard self?.isActivePlaintextScope(state.key, workspaceId: state.workspaceId) == true else { return }
        if let cachedBranches = await CreateSessionService.live.cachedBranches(state.userId, state.workspaceId, repo) {
          guard self?.isActivePlaintextScope(state.key, workspaceId: state.workspaceId) == true else { return }
          try? ShareStore.writeBranches(cachedBranches, repo: repo, userId: state.userId, workspaceId: state.workspaceId)
        }
      }
      var optionsSucceeded = false
      do {
        // Snapshot every synced machine (including currently offline ones) so the offline
        // Share Extension never hides or disables computers due to stale prefetch presence.
        let options = try await CreateSessionService.live.shareOptions(state.workspaceId)
        guard self?.isActivePlaintextScope(state.key, workspaceId: state.workspaceId) == true else { return }
        try ShareStore.writeOptions(options, target: CreateLogic.chatTarget)
        optionsSucceeded = true
      } catch {
        guard self?.isActivePlaintextScope(state.key, workspaceId: state.workspaceId) == true else { return }
        do {
          let fallback = try await CreateSessionService.live.options(state.workspaceId, nil)
          guard self?.isActivePlaintextScope(state.key, workspaceId: state.workspaceId) == true else { return }
          try ShareStore.writeOptions(fallback, target: CreateLogic.chatTarget, merge: true)
          optionsSucceeded = true
        } catch {
          self?.report(error, operation: "options")
        }
      }
      guard self?.isActivePlaintextScope(state.key, workspaceId: state.workspaceId) == true else { return }
      do {
        let roles = try await CreateSessionService.live.roles(state.workspaceId)
        guard self?.isActivePlaintextScope(state.key, workspaceId: state.workspaceId) == true else { return }
        try ShareStore.writeRoles(roles, userId: state.userId, workspaceId: state.workspaceId)
      } catch { self?.report(error, operation: "roles") }
      guard self?.isActivePlaintextScope(state.key, workspaceId: state.workspaceId) == true else { return }
      do {
        let groups = try await CreateSessionService.live.projectGroups(state.workspaceId)
        guard self?.isActivePlaintextScope(state.key, workspaceId: state.workspaceId) == true else { return }
        try ShareStore.writeProjectGroups(groups, userId: state.userId, workspaceId: state.workspaceId)
      } catch { self?.report(error, operation: "groups") }
      for repo in githubRepos.prefix(5) where self?.refreshedBranches.contains(repo) != true {
        guard self?.isActivePlaintextScope(state.key, workspaceId: state.workspaceId) == true else { return }
        do {
          let branches = try await CreateSessionService.live.branches(state.workspaceId, repo, 1)
          guard self?.isActivePlaintextScope(state.key, workspaceId: state.workspaceId) == true else { return }
          CreateSessionService.live.persistBranches(state.userId, state.workspaceId, repo, branches)
          try ShareStore.writeBranches(branches, repo: repo, userId: state.userId, workspaceId: state.workspaceId)
          self?.refreshedBranches.insert(repo)
        } catch { self?.report(error, operation: "branches") }
      }
      if optionsSucceeded, let self, self.isActivePlaintextScope(state.key, workspaceId: state.workspaceId) {
        self.completedOptionsKey = key
      }
    }
  }

  private func recentGitHubRepos(projects: [CreateProject], prefs: CreatePrefs?) -> [String] {
    var seen = Set<String>()
    var repos: [String] = []
    if let remembered = prefs?.projectId, remembered.hasPrefix("github:") {
      let repo = String(remembered.dropFirst(7))
      if !repo.isEmpty && seen.insert(repo).inserted { repos.append(repo) }
    }
    for project in projects where project.id.hasPrefix("github:") {
      let repo = String(project.id.dropFirst(7))
      if !repo.isEmpty && seen.insert(repo).inserted { repos.append(repo) }
      if repos.count >= 10 { break }
    }
    return repos
  }

  private func deliver(_ entry: ShareManifest, scope: String) async {
    guard isActivePlaintextScope(scope, workspaceId: entry.workspaceId) else { return }

    // Deduplicate confirmed sends before adopting attachments so duplicate wakes never copy temp files.
    if case .send(let draft) = entry.delivery {
      prepareDelivery?(draft.workspaceId, draft.userId)
      let sendId = entry.id.lowercased()
      guard let box = OutboxSession.shared.outboxStore(user: entry.userId, workspace: entry.workspaceId) else { return }
      let existing = await box.existingRecord(sessionId: draft.sessionId, sendId: sendId)
      guard isActivePlaintextScope(scope, workspaceId: entry.workspaceId), box.snapshot.ready, box.admitted else { return }
      let input = OutboxRecord.Key(sessionId: draft.sessionId, sendId: sendId)
      if box.hasSavedInput(input) {
        ShareStore.remove(entry.id)
        LodyShell.shared.openSessionFromExternal(draft.sessionId, choice: draft.choice)
        return
      }
      if existing != nil || SessionSource.live.state.catalog.session(draft.sessionId) != nil {
        // A local bubble or the session shell alone cannot retire the manifest.
        // Keep its originals and never replay a potentially accepted creation.
        failed.insert(entry.id)
        LodyShell.shared.openSessionFromExternal(draft.sessionId, choice: draft.choice)
        return
      }
    }

    do {
      _ = try await ShareStore.withAdopted(entry.id) { adopted in
        guard isActivePlaintextScope(scope, workspaceId: adopted.workspaceId) else { return false }
        switch adopted.delivery {
        case .send(let draft):
          return await deliverDirectOutbox(adopted, draft: draft, scope: scope)
        case .edit(let selection):
          return await deliverEditForm(adopted, selection: selection)
        }
      }
    } catch {
      // A temporary copy can fail for lack of space. A later wake can adopt it again.
      failed.insert(entry.id)
      toast("shareInbox.unreadable")
      report(error, operation: "adopt")
    }
  }

  private func deliverDirectOutbox(_ adopted: ShareManifest, draft: CreateSessionDraft, scope: String) async -> Bool {
    let sendId = adopted.id.lowercased()
    let attachments = adopted.attachments.map {
      ["id": $0.id, "name": $0.name, "uri": $0.uri, "kind": $0.kind]
    }
    var payload: [String: Any] = [
      "id": sendId,
      "text": adopted.text,
      "startedAt": Date().timeIntervalSince1970 * 1000,
      "attachments": attachments,
    ]
    if let displayText = adopted.displayText, !displayText.isEmpty {
      payload["displayText"] = displayText
      if let rawRefs = adopted.referencesJSON,
         let refs = try? JSONSerialization.jsonObject(with: Data(rawRefs.utf8)) as? [Any] {
        payload["references"] = refs
      }
    }
    let record = CreateDraftRecord(draft: draft, payload: payload)
    do {
      try await OutboxSession.shared.put(user: adopted.userId, workspace: adopted.workspaceId, json: record.recordJSON).value
    } catch {
      failed.insert(adopted.id)
      toast("shareInbox.saveFailed")
      report(error, operation: "persist")
      // A retryable in-memory bubble still refers to the adopted temporary
      // copies. The Share inbox owns the originals until SQLite commits.
      guard isActivePlaintextScope(scope, workspaceId: adopted.workspaceId),
            let box = OutboxSession.shared.outboxStore(user: adopted.userId, workspace: adopted.workspaceId),
            box.snapshot.record(.init(sessionId: draft.sessionId, sendId: sendId))?.localSaveFailed == true else { return false }
      LodyShell.shared.openSessionFromExternal(draft.sessionId, choice: draft.choice)
      return true
    }
    ShareStore.remove(adopted.id)
    NotificationOfferController.offerAfterSend()
    if isActivePlaintextScope(scope, workspaceId: adopted.workspaceId) {
      LodyShell.shared.openSessionFromExternal(draft.sessionId, choice: draft.choice)
    }
    return true
  }

  private func deliverEditForm(_ adopted: ShareManifest, selection: ShareSelectionSnapshot?) async -> Bool {
    do {
      let request = CreateNavigationRequest(
        workspaceId: adopted.workspaceId,
        projectId: adopted.projectId,
        context: adopted.context,
        initialText: adopted.text,
        initialAttachmentsJSON: CreateJSON.encode(adopted.attachments),
        initialSelection: selection,
        sheet: true
      )
      guard let page = try SessionNavigation.openCreate(request) else {
        failed.insert(adopted.id)
        return false
      }
      form = page
      ShareStore.remove(adopted.id)
      await withCheckedContinuation { done in
        page.onClose = { [weak self, weak page] in
          if self?.form === page { self?.form = nil }
          done.resume()
        }
      }
      return true
    } catch {
      failed.insert(adopted.id)
      report(error, operation: "form")
      return false
    }
  }

  private func toast(_ key: String) { LodyToastOverlay.shared.show(message: String(localized: String.LocalizationValue(key), bundle: .lody), kind: .error) }
  private func report(_ error: Error, operation: String) {
    DiagnosticsStore.shared.record("share", "failed", fields: ["operation": operation, "error": error.localizedDescription])
  }
}
