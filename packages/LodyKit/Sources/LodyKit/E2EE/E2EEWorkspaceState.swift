import Foundation
import LodyCore

/// Shared WebView and Rust connection policy. A refusal must never be retried as offline.
enum RuntimeError {
  static func isConnectionFailure(_ code: String) -> Bool {
    switch code {
    case "offline", "network", "network_error", "network_unavailable", "transport", "transport_error",
         "timeout", "upstream_unavailable", "e2ee_cloud_unavailable", "e2ee_cloud_busy", "convex_token_failed":
      return true
    default: return code.hasPrefix("e2ee_network_") || code.hasPrefix("http_5")
    }
  }

  static func isConnectionFailure(_ url: URLError) -> Bool {
    [.notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotFindHost,
     .cannotConnectToHost, .dnsLookupFailed].contains(url.code)
  }
}

/// Per-workspace E2EE runtime state projected from `DataRuntime`'s `e2eeStateChanged` events.
public struct E2EEWorkspaceState: Equatable, Sendable {
  public let workspaceId: String
  public let kind: RuntimeContract.E2eeWorkspaceStateKind
  public let genesisHash: String?
  public let epoch: Int?
  public let deviceId: String?
  public let safetyNumber: String?
  public let reason: String?
  public let requiresRecovery: Bool

  public var isUnlocked: Bool { kind == .unlocked }

  /// The server could not be reached, as opposed to a refusal or failed verification.
  var isConnectionFailure: Bool {
    guard kind == .error, !requiresRecovery, let reason else { return false }
    return RuntimeError.isConnectionFailure(reason)
  }

  /// Content already on screen must go. Waiting for a key or a connection keeps it.
  var closesContent: Bool {
    switch kind {
    case .unlocked, .plaintext, .awaitingKeys: return false
    default: return !isConnectionFailure
    }
  }

  /// True when this state means the device can no longer read workspace notifications and must
  /// purge delivered notifications and sealed notification subkeys for the workspace.
  /// Excludes transient connection failures and temporary locks that do not require recovery.
  var clearsNotifications: Bool {
    switch kind {
    case .revoked, .upgradeRequired:
      return true
    case .error:
      return !isConnectionFailure
    case .locked:
      return requiresRecovery
    case .plaintext, .unlocked, .awaitingApproval, .awaitingKeys:
      return false
    }
  }

  public init(
    workspaceId: String,
    kind: RuntimeContract.E2eeWorkspaceStateKind,
    genesisHash: String? = nil,
    epoch: Int? = nil,
    deviceId: String? = nil,
    safetyNumber: String? = nil,
    reason: String? = nil,
    requiresRecovery: Bool = false
  ) {
    self.workspaceId = workspaceId
    self.kind = kind
    self.genesisHash = genesisHash
    self.epoch = epoch
    self.deviceId = deviceId
    self.safetyNumber = safetyNumber
    self.reason = reason
    self.requiresRecovery = requiresRecovery
  }

  public init(event: RuntimeContract.E2eeStateEvent) {
    self.init(
      workspaceId: event.workspaceId,
      kind: event.state,
      genesisHash: event.genesisHash,
      epoch: event.epoch,
      deviceId: event.deviceId,
      safetyNumber: event.safetyNumber,
      reason: event.reason,
      requiresRecovery: event.requiresRecovery ?? false
    )
  }
}

/// In-memory pending invite payload from `#s=` deep links or Universal Links.
/// Never persisted to disk; redacted in string descriptions.
public struct E2EEPendingInvite: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
  public let workspace: String?
  public let inviteId: String
  public let offerJson: String?
  public let secret: String?

  public init(workspace: String?, inviteId: String, offerJson: String?, secret: String?) {
    self.workspace = workspace
    self.inviteId = inviteId
    self.offerJson = offerJson
    self.secret = secret
  }

  public var description: String {
    "E2EEPendingInvite(hasOffer: \(offerJson != nil), hasSecret: \(secret != nil))"
  }

  public var debugDescription: String { description }
}

/// In-memory pending device-pairing code from `lody://pair/...`.
/// Never persisted to disk; redacted in string descriptions.
public struct E2EEPendingPairing: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
  public let code: String

  public init(code: String) {
    self.code = code
  }

  public var description: String { "E2EEPendingPairing(code: <redacted>)" }
  public var debugDescription: String { description }
}

/// Native observable store for per-workspace E2EE runtime states and transient deep-link actions.
@MainActor
public final class E2EESessionStore {
  public static let shared = E2EESessionStore()

  public private(set) var states: [String: E2EEWorkspaceState] = [:] {
    didSet { vault.setUnlocked(unlockedWorkspaceIds) }
  }
  public private(set) var pendingInvite: E2EEPendingInvite?
  /// The last accepted request can be revisited without retaining the link or publishing a workspace pin.
  var pendingJoin: (account: AuthSession.InviteAccount, receipt: RuntimeContract.E2eeInviteJoinResult)?
  public private(set) var pendingPairing: E2EEPendingPairing?
  public private(set) var pendingUnlockWorkspaceId: String?
  private var attachmentTokens: [String: (token: String, expiresAt: Date)] = [:]
  /// Workspaces unlocked since their content was last closed.
  private var openedWorkspaceIds: Set<String> = []
  /// Workspaces whose user-requested refresh is running.
  public private(set) var refreshingWorkspaceIds: Set<String> = []
  /// Installed by `DataRuntime`; tries to unlock again and returns when that attempt ends.
  public var workspaceRefresher: (@MainActor (_ workspaceId: String) async -> Void)?
  /// Keeps the progress visible when an attempt ends at once.
  var minimumRefreshNanoseconds: UInt64 = 600_000_000
  public var attachmentTokenRefresher: (@MainActor (_ workspaceId: String) async -> String?)?

  private let pins: WorkspaceModePins
  private let vault: WorkspaceCacheVault

  init(pins: WorkspaceModePins = .shared, vault: WorkspaceCacheVault = .shared) {
    self.pins = pins
    self.vault = vault
  }

  public func state(for workspaceId: String) -> E2EEWorkspaceState? {
    states[workspaceId]
  }

  public func isUnlocked(_ workspaceId: String) -> Bool {
    states[workspaceId]?.isUnlocked == true
  }

  /// True when workspace content operations are permitted: `.plaintext` is always
  /// allowed, `.e2ee` is allowed only once `.unlocked`, and `.unknown` fails closed.
  func allowsWorkspaceContent(_ workspaceId: String, mode: WorkspaceContentMode) -> Bool {
    switch mode {
    case .plaintext:
      return true
    case .e2ee:
      return isUnlocked(workspaceId)
    case .unknown:
      return false
    }
  }

  public var unlockedWorkspaceIds: Set<String> {
    Set(states.values.filter(\.isUnlocked).map(\.workspaceId))
  }

  public func apply(_ event: RuntimeContract.E2eeStateEvent) {
    let next = E2EEWorkspaceState(event: event)
    if event.state != .plaintext {
      _ = try? pins.observe(event.workspaceId, mode: .e2ee, genesis: event.genesisHash)
    }
    let changed = states[event.workspaceId] != next
    states[event.workspaceId] = next
    if next.isUnlocked, pendingUnlockWorkspaceId == event.workspaceId {
      pendingUnlockWorkspaceId = nil
    }
    if !next.isUnlocked {
      attachmentTokens.removeValue(forKey: event.workspaceId)
    }
    if changed {
      NotificationCenter.default.post(
        name: .lodyE2EESessionStoreDidChange,
        object: self,
        userInfo: ["workspaceId": event.workspaceId]
      )
    }
    if next.isUnlocked {
      openedWorkspaceIds.insert(event.workspaceId)
    } else if next.closesContent {
      closeIfOpened(event.workspaceId)
    }
  }

  private func closeIfOpened(_ workspaceId: String) {
    guard openedWorkspaceIds.remove(workspaceId) != nil else { return }
    NotificationCenter.default.post(
      name: .lodyE2EEWorkspaceDidClose, object: self, userInfo: ["workspaceId": workspaceId]
    )
  }

  public func receivePendingInvite(workspace: String?, inviteId: String, offerJson: String?, secret: String?) {
    pendingInvite = E2EEPendingInvite(
      workspace: workspace,
      inviteId: inviteId,
      offerJson: offerJson,
      secret: secret
    )
    NotificationCenter.default.post(name: .lodyE2EEPendingActionDidChange, object: self)
  }

  public func consumePendingInvite() -> E2EEPendingInvite? {
    let value = pendingInvite
    pendingInvite = nil
    return value
  }

  public func receivePendingPairing(code: String) {
    pendingPairing = E2EEPendingPairing(code: code)
    NotificationCenter.default.post(name: .lodyE2EEPendingActionDidChange, object: self)
  }

  public func consumePendingPairing() -> E2EEPendingPairing? {
    let value = pendingPairing
    pendingPairing = nil
    return value
  }

  public func requestUnlock(workspaceId: String) {
    guard !workspaceId.isEmpty else { return }
    pendingUnlockWorkspaceId = workspaceId
    NotificationCenter.default.post(
      name: .lodyE2EEPendingActionDidChange,
      object: self,
      userInfo: ["workspaceId": workspaceId]
    )
    Task { await refresh(workspaceId: workspaceId) }
  }

  /// Runs one attempt per workspace at a time. The outcome arrives through `apply`.
  func refresh(workspaceId: String) async {
    guard let workspaceRefresher, !isUnlocked(workspaceId),
          refreshingWorkspaceIds.insert(workspaceId).inserted else { return }
    postRefreshChange(workspaceId)
    let minimum = minimumRefreshNanoseconds
    async let shown: Void? = try? Task.sleep(nanoseconds: minimum)
    await workspaceRefresher(workspaceId)
    _ = await shown
    refreshingWorkspaceIds.remove(workspaceId)
    postRefreshChange(workspaceId)
  }

  private func postRefreshChange(_ workspaceId: String) {
    NotificationCenter.default.post(
      name: .lodyE2EERefreshDidChange, object: self, userInfo: ["workspaceId": workspaceId]
    )
  }

  public func consumeUnlockRequest() -> String? {
    let value = pendingUnlockWorkspaceId
    pendingUnlockWorkspaceId = nil
    return value
  }

  func cacheAttachmentGrant(_ result: RuntimeContract.E2eeCloudResult, for workspaceId: String) -> String? {
    guard result.ok, case .object(let grant)? = result.value,
          case .string(let token)? = grant["attachmentToken"], !token.isEmpty else { return nil }
    let ttl: Double
    if case .number(let seconds)? = grant["expiresIn"] { ttl = seconds }
    else { ttl = 300 }
    setAttachmentToken(workspaceId: workspaceId, token: token, expiresAt: Date().addingTimeInterval(max(0, ttl - 15)))
    return token
  }

  public func setAttachmentToken(workspaceId: String, token: String, expiresAt: Date) {
    guard !workspaceId.isEmpty, !token.isEmpty else { return }
    attachmentTokens[workspaceId] = (token: token, expiresAt: expiresAt)
  }

  public func invalidateAttachmentToken(for workspaceId: String) {
    attachmentTokens.removeValue(forKey: workspaceId)
  }

  public func attachmentToken(for workspaceId: String) -> String? {
    guard isUnlocked(workspaceId),
          let entry = attachmentTokens[workspaceId],
          !entry.token.isEmpty,
          entry.expiresAt > Date() else {
      return nil
    }
    return entry.token
  }

  public func resolveAttachmentToken(for workspaceId: String, forceRefresh: Bool = false) async -> String? {
    if forceRefresh {
      attachmentTokens.removeValue(forKey: workspaceId)
    } else if let cached = attachmentToken(for: workspaceId) {
      return cached
    }
    guard isUnlocked(workspaceId), let refresher = attachmentTokenRefresher else {
      return nil
    }
    if let refreshed = await refresher(workspaceId), !refreshed.isEmpty {
      return refreshed
    }
    return attachmentToken(for: workspaceId)
  }

  public func clearWorkspace(_ workspaceId: String, closeContent: Bool = false) {
    let hadState = states.removeValue(forKey: workspaceId) != nil
    attachmentTokens.removeValue(forKey: workspaceId)
    if pendingUnlockWorkspaceId == workspaceId {
      pendingUnlockWorkspaceId = nil
    }
    if hadState {
      NotificationCenter.default.post(
        name: .lodyE2EESessionStoreDidChange,
        object: self,
        userInfo: ["workspaceId": workspaceId]
      )
    }
    // Remote removal can arrive while a detail page is still showing the old content.
    if closeContent { closeIfOpened(workspaceId) }
    else { openedWorkspaceIds.remove(workspaceId) }
  }

  public func clearAll() {
    let hadStates = !states.isEmpty
    states.removeAll()
    openedWorkspaceIds.removeAll()
    attachmentTokens.removeAll()
    pendingInvite = nil
    pendingJoin = nil
    pendingPairing = nil
    pendingUnlockWorkspaceId = nil
    if hadStates {
      NotificationCenter.default.post(name: .lodyE2EESessionStoreDidChange, object: self)
    }
  }
}

public extension Notification.Name {
  static let lodyE2EESessionStoreDidChange = Notification.Name("LodyE2EESessionStoreDidChange")
  /// An opened workspace was refused, such as after a removal: clear what is on screen.
  static let lodyE2EEWorkspaceDidClose = Notification.Name("LodyE2EEWorkspaceDidClose")
  /// Progress only. Separate from the state change, which also drives link routing.
  static let lodyE2EERefreshDidChange = Notification.Name("LodyE2EERefreshDidChange")
  static let lodyE2EEPendingActionDidChange = Notification.Name("LodyE2EEPendingActionDidChange")
}
