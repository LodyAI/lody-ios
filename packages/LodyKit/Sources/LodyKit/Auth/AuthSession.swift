import Foundation
import UIKit

struct AuthSnapshot: Encodable, Sendable {
  var account: AuthAccount?
  var busy = true
  var localReady = false
  var initialWorkspace = ""
  var catalogRevision = 0
  var error: String?
  /// An email sign-up or resend sent a verification link; nothing was installed.
  var verificationSent = false

  var json: String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .withoutEscapingSlashes
    return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
  }
}

final class AuthPublished: @unchecked Sendable {
  private let lock = NSLock()
  private var state = AuthSnapshot().json

  var json: String { lock.withLock { state } }

  fileprivate func set(_ json: String) -> Bool {
    lock.withLock {
      let changed = state != json
      state = json
      return changed
    }
  }
}

@MainActor
final class AuthSession {
  static let shared = AuthSession()
  nonisolated static let published = AuthPublished()

  private(set) var snapshot = AuthSnapshot()
  var api = AuthAPI()
  var presenter: (() -> UIViewController?)?
  var lockRuntime: ((GlobalLockReason) -> Void)?
  var stopRuntime: (() -> Void)?
  var clearRuntimeStorage: (() async -> Void)?
  var lockWorkspace: ((_ accountId: String, _ workspaceId: String) -> Void)?
  var removeWorkspaceStorage: ((_ accountId: String, _ workspaceId: String) async -> Void)?

  struct Session {
    var account: AuthAccount
    let credential: String
  }

  enum AuthState {
    case starting
    case working(Session?, localReady: Bool)
    case ready(Session?)

    var session: Session? {
      switch self {
      case .starting: nil
      case .working(let session, _), .ready(let session): session
      }
    }

    var busy: Bool {
      if case .ready = self { return false }
      return true
    }

    var localReady: Bool {
      switch self {
      case .starting: false
      case .working(_, let ready): ready
      case .ready: true
      }
    }

    mutating func replace(_ session: Session?) {
      self = busy ? .working(session, localReady: true) : .ready(session)
    }
  }

  struct SessionFence: Equatable {
    let accountId: String
    let credential: String
    let generation: Int
    let attempt: Int
  }

  /// An invitation belongs to this sign-in, including across a workspace-list refresh.
  struct InviteAccount: Equatable {
    let id: String
    let attempt: Int
  }

  var inviteAccount: InviteAccount? {
    guard !busy, localReady, let id = account?.user.id, !id.isEmpty else { return nil }
    return InviteAccount(id: id, attempt: attempt)
  }

  private var state: AuthState = .starting
  private var account: AuthAccount? { state.session?.account }
  private var credential: String? { state.session?.credential }
  private var busy: Bool { state.busy }
  private var localReady: Bool { state.localReady }
  private var fence: SessionFence? {
    guard let session = state.session else { return nil }
    return SessionFence(accountId: session.account.user.id, credential: session.credential,
                        generation: LocalStore.shared.generation, attempt: attempt)
  }

  private var initialWorkspace = ""
  private var initialCatalog: String?
  private var initialCatalogDigest: SavedCatalogDigest?
  private var catalogRevision = 0
  private var error: String?
  private var verificationSent = false
  private var current: Task<Void, Never>?
  private var attempt = 0
  private var modeRefresh: Task<Void, Never>?
  private var started = false
  private let providers = NativeAuthProviders()

  var catalogScope: AuthCatalogScope {
    AuthCatalogScope(
      account: account,
      localReady: localReady,
      initialWorkspace: initialWorkspace,
      initialCatalog: initialCatalog,
      initialCatalogDigest: initialCatalogDigest
    )
  }

  func start() {
    guard !started else { return }
    started = true
    Task { await restore() }
  }

  func restore() async {
    await begin { id in await self.performRestore(id) }
  }

  func login(_ method: NativeLoginMethod) async {
    guard !LodyUIVerify.enabled else { return }
    await begin { id in await self.performLogin(id, method: method) }
  }

  func cancel() {
    modeRefresh?.cancel(); modeRefresh = nil
    current?.cancel()
    attempt += 1
    providers.cancel()
    state = .ready(state.session)
    publish()
  }

  private func suspendMissingWorkspaces(previous: AuthAccount?, fresh: AuthAccount) {
    // Even successful membership lists can be incomplete. Suspend access,
    // but keep device identity and local data until removal is confirmed.
    let missing = previous?.user.id == fresh.user.id
      ? Set(previous?.workspaces.map(\.id) ?? []).subtracting(fresh.workspaces.map(\.id)) : []
    if !missing.isEmpty { StreamsGrantKeychain.clear() }
    for workspace in missing {
      suspendWorkspaceAccess(accountId: fresh.user.id, id: workspace, closeContent: true)
    }
  }

  private var membershipForeground = false
  private var membershipRefresh: MembershipRefresh?
  private var membershipWatch: Task<Void, Never>?

  func setMembershipForeground(_ visible: Bool) {
    membershipForeground = visible
    reconcileMembershipWatch()
  }

  private func reconcileMembershipWatch() {
    let next = membershipForeground && !busy ? fence : nil
    guard membershipRefresh?.fence != next else { return }
    membershipWatch?.cancel()
    membershipRefresh?.stop()
    membershipRefresh = nil
    guard let next else { membershipWatch = nil; return }
    let refresh = MembershipRefresh(fence: next)
    membershipRefresh = refresh
    refresh.observeNetwork()
    membershipWatch = Task { [self] in
      guard refresh.isCurrent(membershipRefresh, fence: fence) else { return }
      // The socket may never finish setup. Keep a single independent HTTPS reader
      // for this foreground session, across all subscription reconnects.
      async let subscription: Void = subscribeToMemberships(refresh)
      for await _ in refresh.requests {
        guard refresh.isCurrent(membershipRefresh, fence: fence) else { return }
        await refreshMemberships(refresh)
      }
      await subscription
    }
  }

  private func subscribeToMemberships(_ refresh: MembershipRefresh) async {
    let retry = MembershipReconnect()
    while refresh.isCurrent(membershipRefresh, fence: fence) {
      let watch = WorkspaceMembershipWatch { [weak self] in
        guard let self else { throw CancellationError() }
        return try await self.membershipToken(refresh)
      }
      do {
        try await watch.run {
          retry.connected()
          refresh.invalidate()
        }
      } catch {
        guard !Task.isCancelled else { return }
      }
      try? await Task.sleep(for: retry.nextDelay())
    }
  }

  private func membershipToken(_ refresh: MembershipRefresh) async throws -> String {
    guard refresh.isCurrent(membershipRefresh, fence: fence) else { throw CancellationError() }
    let token = try await api.membershipToken(token: refresh.fence.credential)
    guard refresh.isCurrent(membershipRefresh, fence: fence) else { throw CancellationError() }
    return token
  }

  private func refreshMemberships(_ refresh: MembershipRefresh) async {
    let expected = refresh.fence
    // Bounded retries belong to one invalidation, never to socket reconnect attempts.
    for attempt in 0...3 {
      if attempt > 0 { try? await Task.sleep(for: .seconds(1 << (attempt - 1))) }
      guard !Task.isCancelled else { return }
      await modeRefresh?.value
      guard refresh.isCurrent(membershipRefresh, fence: fence), let previous = account else { return }
      guard let read = try? await api.joinedWorkspaces(token: expected.credential, previous: previous.workspaces)
      else { continue }
      guard refresh.isCurrent(membershipRefresh, fence: fence) else { return }
      if account != previous { continue }
      let fresh = previous.refreshed(read.rows, complete: read.complete)
      if fresh != previous {
        suspendMissingWorkspaces(previous: previous, fresh: fresh)
        await commitWorkspaceChange(expected) { $0 = fresh }
      }
      // An empty list that was not read in full may still be missing an encrypted workspace.
      guard fresh.workspaces.isEmpty, fresh.workspacesComplete != true else { return }
    }
  }

  func refreshWorkspaceModes() async {
    if let modeRefresh { await modeRefresh.value; return }
    guard let account, let fence else { return }
    let beforeModes = account.workspaces.map { api.modePins.mode($0.id) }
    let beforeIDs = account.workspaces.map(\.id)
    let task = Task { [self] in
      guard let rows = try? await api.workspaceModes(token: fence.credential, workspaces: account.workspaces).rows,
        !Task.isCancelled, self.fence == fence, var current = self.account else { return }
      let modes = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
      current.workspaces = current.workspaces.map { row in
        guard let mode = modes[row.id] else { return row }
        var next = row; next.contentMode = mode.contentMode; next.genesisHash = mode.genesisHash
        return next
      }
      // A leave during mode lookup must not reinsert a workspace from the old list.
      var seenIDs = Set(current.workspaces.map(\.id)).union(beforeIDs)
      for row in rows where !seenIDs.contains(row.id) {
        seenIDs.insert(row.id)
        current.workspaces.append(row)
      }
      state.replace(Session(account: current, credential: fence.credential))
      let afterModes = current.workspaces.map { api.modePins.mode($0.id) }
      let afterIDs = current.workspaces.map(\.id)
      publish(force: afterModes != beforeModes || afterIDs != beforeIDs)
      await save(current, generation: fence.generation)
    }
    modeRefresh = task
    await task.value
    if attempt == fence.attempt { modeRefresh = nil }
  }

  func logout() async {
    let token = credential
    await begin { id in await self.performLogout(id, token: token) }
  }

  private func requireSignedIn() throws -> SessionFence {
    guard let fence else {
      throw AuthFailure(message: String(localized: "workspace.edit.signedOut", bundle: .lody))
    }
    return fence
  }

  /// Single authoritative mutation boundary for the account's workspaces: fences by credential and
  /// account id so late completions after sign-out or account switch never corrupt the next account.
  private func commitWorkspaceChange(
    _ fence: SessionFence,
    clearStreamsGrant: Bool = false,
    _ mutate: (inout AuthAccount) -> Void
  ) async {
    guard self.fence == fence, var current = account else { return }
    if clearStreamsGrant { StreamsGrantKeychain.clear() }
    mutate(&current)
    state.replace(Session(account: current, credential: fence.credential))
    publish(force: true)
    await save(current, generation: fence.generation)
  }

  /// Keep the authenticated request in the app. Only the projected counts
  /// reach WidgetKit, even if the service returns per-member details.
  func hourlyWidgetUsage(_ owner: HomeWidgetOwner) async throws -> Data? {
    let session = try requireSignedIn()
    guard session.accountId == owner.userId, !busy,
          account?.workspaces.first(where: { $0.id == owner.workspaceId })?.resolvedMode == .plaintext else {
      throw CancellationError()
    }
    let data = try await Self.widgetUsageData {
      try await ConvexCloud.callRaw(
        "query", path: "usage:getWorkspaceUsageTimeline",
        args: ["workspaceId": owner.workspaceId, "range": "day", "granularity": "hour"],
        expectedCredential: session.credential
      )
    }
    guard !Task.isCancelled, fence == session else { throw CancellationError() }
    return data
  }

  static func widgetUsageData(_ query: () async throws -> ConvexCloud.RawReply) async throws -> Data? {
    // callRaw retries a rejected JWT itself. A final 401 is thrown, while
    // the usage query can return a 403 as a normal HTTP reply.
    let response: ConvexCloud.RawReply
    do {
      response = try await query()
    } catch let error as NSError where ConvexCloud.isAccessDenied(error) {
      return nil
    }
    if response.status == 401 || response.status == 403 { return nil }
    guard response.ok else { throw GitHubCloud.failure() }
    return response.valueJSON
  }

  func createWorkspace(name: String, handle: String? = nil) async throws -> AuthWorkspace {
    let fence = try requireSignedIn()
    var created = try await api.createWorkspace(token: fence.credential, name: name, slug: handle)
    guard self.fence == fence else { throw CancellationError() }
    if let classified = try? await api.workspaceModes(token: fence.credential, workspaces: [created]).rows,
       let matched = classified.first(where: { $0.id == created.id }) {
      created = matched
    }
    await commitWorkspaceChange(fence) { account in
      if let existingIndex = account.workspaces.firstIndex(where: { $0.id == created.id }) {
        account.workspaces[existingIndex] = created
      } else {
        account.workspaces.append(created)
      }
    }
    return created
  }

  func updateWorkspace(id: String, name: String) async throws {
    let fence = try requireSignedIn()
    let updated = try await api.updateWorkspace(token: fence.credential, id: id, name: name)
    await commitWorkspaceChange(fence) { account in
      account.workspaces = account.workspaces.map { Self.mergeWorkspaceMetadata(existing: $0, updated: updated) }
    }
  }

  func updateWorkspaceIcon(id: String, file: WorkspaceIconFile) async throws -> String {
    let fence = try requireSignedIn()
    let image = try await api.uploadWorkspaceIcon(token: fence.credential, id: id, file: file)
    guard self.fence == fence else { throw CancellationError() }
    let updated = try await api.updateWorkspaceIcon(token: fence.credential, id: id, image: image)
    await commitWorkspaceChange(fence) { account in
      account.workspaces = account.workspaces.map { Self.mergeWorkspaceMetadata(existing: $0, updated: updated) }
    }
    return image
  }

  /// Member management with the signed-in credential (Settings › Members). Only `leaveWorkspace` changes the account.
  func team<T: Sendable>(_ body: @Sendable (AuthAPI, String) async throws -> T) async throws -> T {
    let fence = try requireSignedIn()
    return try await body(api, fence.credential)
  }

  /// Leaves on the server, then drops the workspace from the account; the catalog falls back to another workspace.
  func leaveWorkspace(id: String) async throws {
    let fence = try requireSignedIn()
    try await api.leave(token: fence.credential, workspaceId: id)
    await removeMembership(id, fence: fence)
  }

  private func suspendWorkspaceAccess(accountId: String, id: String, closeContent: Bool = false) {
    lockWorkspace?(accountId, id)
    SealedNotificationKeys.remove(workspaceId: id)
    PushNotifications.shared.removeDelivered(workspaceId: id)
    E2EESessionStore.shared.clearWorkspace(id, closeContent: closeContent)
  }

  private func removeMembership(_ id: String, fence: SessionFence) async {
    guard self.fence == fence else { return }
    let accountId = fence.accountId
    suspendWorkspaceAccess(accountId: accountId, id: id)
    do { try E2EEKeychain.shared.clearScope(accountId: accountId, workspaceId: id) }
    catch { DiagnosticsStore.shared.record("e2ee", "workspace_custody_remove_failed") }
    do {
      try KeychainKekCustody.shared.deleteKek(
        accountId: accountId, namespace: id, keyId: "e2ee-dek-v1"
      )
    } catch { DiagnosticsStore.shared.record("e2ee", "workspace_rust_custody_remove_failed") }
    await commitWorkspaceChange(fence, clearStreamsGrant: true) {
      $0.workspaces.removeAll { $0.id == id }
    }
    guard self.fence == fence else { return }
    await removeWorkspaceStorage?(accountId, id)
  }

  /// Single deletion entry for both plaintext (Better Auth `/organization/delete`) and E2EE
  /// (Convex `e2eeWorkspaces:deleteWorkspace`).
  ///
  /// Invariants:
  /// - E2EE deletion verifies `deleted == true` before wiping `E2EEKeychain` custody scope and `E2EESessionStore`.
  /// - `WorkspaceModePins` `.e2ee` pins are intentionally preserved so a deleted E2EE workspace ID can never downgrade.
  /// - Removing the workspace triggers `CatalogSession.reconcile()` to fall back to the next available workspace.
  /// - Its local rows go last, once the runtime has left the workspace.
  func deleteWorkspace(id: String, encrypted: Bool) async throws {
    guard E2EECloud.isValidWorkspaceId(id) else {
      throw AuthFailure(message: String(localized: "auth.error.invalidResponse", bundle: .lody))
    }
    let fence = try requireSignedIn()
    if encrypted {
      let result = try await ConvexCloud.call("action", path: "e2eeWorkspaces:deleteWorkspace", args: ["workspaceId": id])
      guard (result as? [String: Any])?["deleted"] as? Bool == true else {
        throw AuthFailure(message: String(localized: "auth.error.invalidResponse", bundle: .lody))
      }
    } else {
      try await api.deleteWorkspace(token: fence.credential, workspaceId: id)
    }
    PushNotifications.shared.removeDelivered(workspaceId: id)
    await removeMembership(id, fence: fence)
  }

  private static func mergeWorkspaceMetadata(existing: AuthWorkspace, updated: AuthWorkspace) -> AuthWorkspace {
    guard existing.id == updated.id else { return existing }
    var merged = updated
    if merged.contentMode == nil { merged.contentMode = existing.contentMode }
    if merged.genesisHash == nil { merged.genesisHash = existing.genesisHash }
    return merged
  }

  private func begin(_ work: @escaping @MainActor (Int) async -> Void) async {
    modeRefresh?.cancel(); modeRefresh = nil
    let previous = current
    previous?.cancel()
    providers.cancel()
    attempt += 1
    let id = attempt
    let task = Task {
      // Drain prior local persistence before admitting a replacement account.
      await previous?.value
      guard self.active(id) else { return }
      await work(id)
    }
    current = task
    await task.value
  }

  private func active(_ id: Int) -> Bool { id == attempt && !Task.isCancelled }

  private func update(_ id: Int, _ change: () -> Void) {
    guard active(id) else { return }
    change()
    publish()
  }

  private func setCatalog(_ raw: String?, digest: SavedCatalogDigest? = nil) {
    initialCatalog = raw
    initialCatalogDigest = raw == nil ? nil : digest
    catalogRevision += 1
  }

  private func performRestore(_ id: Int) async {
    if LodyUIVerify.enabled {
      update(id) { state = .ready(state.session) }
      return
    }
    update(id) { state = .working(state.session, localReady: localReady); error = nil }
    do {
      try await hydrateAndRefresh(id)
    } catch {
      if (error as? AuthFailure)?.expired == true, active(id) {
        update(id) { state.replace(nil); setCatalog(nil) }
        if !(await clearLocalAndCredentials()) { toast("auth.toast.clearLocalFailed") }
      }
      update(id) { self.error = error.localizedDescription }
    }
    update(id) { state = .ready(state.session) }
  }

  private func hydrateAndRefresh(_ id: Int) async throws {
    let started = ProcessInfo.processInfo.systemUptime
    let token = try AuthKeychain.read()
    let startup: (boot: [String: String], catalogDigest: SavedCatalogDigest?) = (try? await Self.onStore { store in
      let boot = try store.startup()
      return (boot, SavedCatalogDigest.decode(boot["catalog"]))
    }) ?? ([:], nil)
    let boot = startup.boot
    guard active(id) else { return }
    if let token, let saved = AuthAccount.decode(boot["account"]) {
      #if DEBUG
      NSLog("LodyLocal hydrate_ms=%.2f", (ProcessInfo.processInfo.systemUptime - started) * 1000)
      #endif
      update(id) {
        state.replace(Session(account: saved, credential: token))
        initialWorkspace = boot["workspace"] ?? ""
        setCatalog(boot["catalog"], digest: startup.catalogDigest)
      }
    } else {
      update(id) { state.replace(state.session) }
    }
    guard let token else {
      update(id) { state.replace(nil) }
      return
    }
    #if DEBUG
    // Match the native grant failure probe without changing product endpoints.
    if LodyUIVerify.offline { throw AuthFailure(message: "Network unavailable") }
    #endif
    let previous = account
    let fresh = try await api.account(token: token, previous: previous)
    guard active(id) else { return }
    if let saved = AuthAccount.userID(boot["account"]), saved != fresh.user.id {
      try await clearLocal(lockReason: .accountSwitch)
      update(id) { setCatalog(nil); initialWorkspace = "" }
    }
    guard active(id) else { return }
    suspendMissingWorkspaces(previous: previous, fresh: fresh)
    update(id) { state.replace(Session(account: fresh, credential: token)) }
    await save(fresh)
  }

  private func performLogin(_ id: Int, method: NativeLoginMethod) async {
    update(id) { state = .working(state.session, localReady: localReady); error = nil; verificationSent = false }
    do {
      let token: String
      switch method {
      case let .email(email, password): token = try await api.email(email: email, password: password)
      case let .register(name, email, password):
        guard let registered = try await api.register(name: name, email: email, password: password) else {
          update(id) { state = .ready(state.session); verificationSent = true }
          return
        }
        token = registered
      case let .resendVerification(email):
        try await api.resendVerification(email: email)
        update(id) { state = .ready(state.session); verificationSent = true }
        return
      case .apple, .google, .github, .discord:
        guard let controller = presenter?() else { throw CancellationError() }
        token = try await providers.signIn(method, presenting: controller, api: api)
      }
      guard active(id) else { return }
      let fresh = try await api.account(token: token)
      guard active(id) else { return }
      try await clearLocal(lockReason: .accountSwitch)
      // clearLocal suspends: cancellation must be rechecked BEFORE Keychain writes.
      guard active(id) else { return }
      await save(fresh)
      guard active(id) else { return }
      try AuthKeychain.save(token)
      NativeLastLoginMethod(method)?.write()
      update(id) { state.replace(Session(account: fresh, credential: token)) }
    } catch is CancellationError {
      // Cancellation is not an authentication error.
    } catch {
      update(id) { self.error = error.localizedDescription }
    }
    update(id) { state = .ready(state.session) }
  }

  private func performLogout(_ id: Int, token: String?) async {
    update(id) { state = .working(state.session, localReady: localReady); error = nil }
    update(id) { state.replace(nil); setCatalog(nil) }
    do {
      guard await clearLocalAndCredentials() else { throw AuthFailure(message: String(localized: "auth.error.signOutIncomplete", bundle: .lody)) }
      if let token { try await api.signOut(token: token) }
    } catch {
      update(id) { self.error = String(localized: "auth.error.signOutIncomplete", bundle: .lody) }
    }
    update(id) { state = .ready(state.session) }
  }

  private func clearLocalAndCredentials() async -> Bool {
    var cleared = true
    do { try await clearLocal(lockReason: .logout) } catch { cleared = false }
    do { try clearCredentials() } catch { cleared = false }
    return cleared
  }

  private func clearLocal(lockReason: GlobalLockReason) async throws {
    // Stop producers before clearing their queued writes, including background Sessions.
    lockRuntime?(lockReason)
    stopRuntime?()
    ShareStore.clear()
    SealedNotificationKeys.clear()
    PromptSuggestionsStore.shared.clearAll()
    try await Self.onStore { try $0.clear() }
    await clearRuntimeStorage?()
  }

  private func clearCredentials() throws {
    stopRuntime?()
    PushNotifications.shared.identify(nil)
    try AuthKeychain.clear()
  }

  private func save(_ account: AuthAccount, generation: Int? = nil) async {
    let json = account.json
    do { try await Self.onStore { try $0.write("account", json, generation: generation) } }
    catch { toast("auth.toast.accountSaveFailed") }
  }

  private func toast(_ key: String) {
    LodyToastOverlay.shared.show(message: String(localized: String.LocalizationValue(key), bundle: .lody), kind: .error)
  }

  private func publish(force: Bool = false) {
    reconcileMembershipWatch()
    if let account {
      for ws in account.workspaces where ws.resolvedMode == .e2ee || WorkspaceModePins.shared.mode(ws.id) == .e2ee {
        SealedNotificationWorkspaces.markEncrypted(workspaceId: ws.id, slug: ws.slug)
      }
    }
    if localReady {
      let plaintext = (account?.workspaces ?? []).filter { $0.resolvedMode == .plaintext }
      SealedNotificationWorkspaces.setPlaintext(Set(plaintext.map(\.id)))
    }
    if localReady && (!busy || account == nil) {
      PushNotifications.shared.identify(account?.user.id, credential: credential)
    }
    snapshot = AuthSnapshot(
      account: account,
      busy: busy,
      localReady: localReady,
      initialWorkspace: initialWorkspace,
      catalogRevision: catalogRevision,
      error: error,
      verificationSent: verificationSent
    )
    let changed = Self.published.set(snapshot.json)
    guard changed || force else { return }
    NotificationCenter.default.post(name: .lodyAuthDidChange, object: nil)
  }

  private nonisolated static func onStore<T: Sendable>(_ body: @escaping @Sendable (LocalStore) throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
      LocalStore.asyncInteractive { continuation.resume(with: Result { try body(LocalStore.shared) }) }
    }
  }
}

extension Notification.Name {
  static let lodyAuthDidChange = Notification.Name("LodyAuthDidChange")
}
