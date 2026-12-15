import Foundation
import LodyCore

#if canImport(LodyMobileUniffi)
import LodyMobileUniffi
#endif

/// Swift contract layer matching `lody-mobile-uniffi` (#4148) exports so `LodyKit` compiles
/// cleanly without prebuilt binary artifacts and binds directly when `LodyMobileUniffi` is linked.
enum E2EELockReason: String, Sendable, Equatable {
  case logout
  case accountSwitch = "account_switch"
  case deviceRevoked = "device_revoked"
  case memberRemoved = "member_removed"
  case userExplicitLock = "user_explicit_lock"
}

public enum MobileClientError: Error, Equatable, Sendable {
  case failed(code: String, message: String)
}

public struct MobileClientConfig: Equatable, Sendable {
  public var serverId: String
  public var baseDataDir: String
  public var initialWorkspaceId: String?
  public var readOnlyOffline: Bool
  public var instanceId: String
  public var controlApiUrl: String
  public var authIssuerUrl: String
  public var streamsSyncUrl: String?
  public var userId: String?

  public init(
    serverId: String,
    baseDataDir: String,
    initialWorkspaceId: String? = nil,
    readOnlyOffline: Bool = false,
    instanceId: String? = nil,
    controlApiUrl: String? = nil,
    authIssuerUrl: String? = nil,
    streamsSyncUrl: String? = nil,
    userId: String? = nil
  ) {
    self.serverId = serverId
    self.baseDataDir = baseDataDir
    self.initialWorkspaceId = initialWorkspaceId
    self.readOnlyOffline = readOnlyOffline
    self.instanceId = instanceId ?? BackendEnvironment.installationId
    self.controlApiUrl = controlApiUrl ?? BackendEnvironment.convex
    self.authIssuerUrl = authIssuerUrl ?? BackendEnvironment.site
    let streams = (streamsSyncUrl ?? BackendEnvironment.worker).trimmingCharacters(in: .whitespacesAndNewlines)
    self.streamsSyncUrl = streams.isEmpty ? nil : streams
    self.userId = userId
  }
}

public enum MobileClientStatus: Equatable, Sendable {
  case stopped
  case starting
  case ready(activeWorkspace: String?)
  case suspended
  case degraded(reason: String)
}

public enum MobileWorkspaceSecurityMode: Equatable, Sendable {
  case unknown
  case plaintext
  case encrypted(genesisHash: String)
}

public enum MobileE2eeState: Equatable, Sendable {
  case locked(workspaceId: String)
  case unlocked(workspaceId: String, genesisHash: String)
  case pairing(workspaceId: String, lookupId: String?)
  case pendingApproval(workspaceId: String, requestId: String?)
  case upgradeBlocked(workspaceId: String, requiredAtMs: UInt64?, reason: String)
  case pinRejected(workspaceId: String, reason: String)
}

public enum MobileCatalogEvent: Equatable, Sendable {
  case workspaceAttached(workspaceId: String, securityMode: MobileWorkspaceSecurityMode)
  case workspaceDetached(workspaceId: String)
  case sessionListUpdated(workspaceId: String)
}

public enum MobileSessionEvent: Equatable, Sendable {
  case activityChanged(workspaceId: String, sessionId: String, state: String)
  case historyAppended(workspaceId: String, sessionId: String, revision: UInt64)
}

public enum MobileClientEventKind: Equatable, Sendable {
  case runtime(eventJson: String)
  case catalog(event: MobileCatalogEvent)
  case session(event: MobileSessionEvent)
  case e2ee(state: MobileE2eeState)
  case status(status: MobileClientStatus)
}

public struct MobileClientEvent: Equatable, Sendable {
  public var seq: UInt64
  public var timestampMs: UInt64
  public var kind: MobileClientEventKind

  public init(seq: UInt64, timestampMs: UInt64, kind: MobileClientEventKind) {
    self.seq = seq
    self.timestampMs = timestampMs
    self.kind = kind
  }
}

public struct MobileOpenedDoc: Equatable, Sendable {
  public var handleId: String
  public var workspaceId: String
  public var docId: String
  public var snapshotBytes: Data

  public init(handleId: String, workspaceId: String, docId: String, snapshotBytes: Data) {
    self.handleId = handleId
    self.workspaceId = workspaceId
    self.docId = docId
    self.snapshotBytes = snapshotBytes
  }
}

public struct MobileExternalDocUpdate: Equatable, Sendable {
  public var handleId: String
  public var workspaceId: String
  public var docId: String
  public var seq: UInt64
  public var updateBytes: Data

  public init(handleId: String, workspaceId: String, docId: String, seq: UInt64, updateBytes: Data) {
    self.handleId = handleId
    self.workspaceId = workspaceId
    self.docId = docId
    self.seq = seq
    self.updateBytes = updateBytes
  }
}

public protocol MobileAuthBridge: AnyObject, Sendable {
  func currentAuthToken(serverId: String) throws -> String?
}

public protocol MobileKekCustodyBridge: AnyObject, Sendable {
  func wrapKek(namespace: String, keyId: String, plaintextKek: Data) throws -> Data
  func unwrapKek(namespace: String, keyId: String, wrappedKek: Data) throws -> Data
  func deleteKek(namespace: String, keyId: String) throws
}

public protocol MobilePasskeyBridge: AnyObject, Sendable {
  func createCredential(challenge: Data, rpId: String, userId: String) throws -> Data
  func getAssertion(challenge: Data, rpId: String, allowCredentialIds: [Data]) throws -> Data
}

public protocol MobileEventListener: AnyObject, Sendable {
  func onClientEvent(event: MobileClientEvent)
  func onExternalDocUpdate(update: MobileExternalDocUpdate)
}

// MARK: - Today FFI Contract Types (UniFFI 0.32.2)

public enum MobileTodayTodoState: String, Equatable, Hashable, Sendable {
  case todo
  case done
}

public enum MobileTodaySetTodoState: String, Equatable, Hashable, Sendable {
  case todo
  case done
  case none
}

public enum MobileTodaySyncState: String, Equatable, Hashable, Sendable {
  case idle
  case syncing
  case live
  case offline
}

public enum MobileTodayPasteKind: String, Equatable, Hashable, Sendable {
  case pageStart = "page-start"
  case pageEnd = "page-end"
  case after
  case text
}

public struct MobileTodayMention: Equatable, Hashable, Sendable {
  public var start: UInt32
  public var kind: String
  public var id: String

  public init(start: UInt32, kind: String, id: String) {
    self.start = start
    self.kind = kind
    self.id = id
  }
}

public struct MobileTodayRow: Equatable, Hashable, Sendable {
  public var id: String
  public var parentId: String?
  public var depth: UInt32
  public var text: String
  public var mentions: [MobileTodayMention]
  public var collapsed: Bool
  public var hasChildren: Bool
  public var descendantCount: UInt32
  public var todo: MobileTodayTodoState?

  public init(
    id: String,
    parentId: String?,
    depth: UInt32,
    text: String,
    mentions: [MobileTodayMention],
    collapsed: Bool,
    hasChildren: Bool,
    descendantCount: UInt32,
    todo: MobileTodayTodoState?
  ) {
    self.id = id
    self.parentId = parentId
    self.depth = depth
    self.text = text
    self.mentions = mentions
    self.collapsed = collapsed
    self.hasChildren = hasChildren
    self.descendantCount = descendantCount
    self.todo = todo
  }
}

public enum MobileTodayFocusIntent: Equatable, Hashable, Sendable {
  case caret(nodeId: String, offset: UInt32?, toEnd: Bool)
  case blockSelect(nodeIds: [String])
}

public struct MobileTodayBreadcrumb: Equatable, Hashable, Sendable {
  public var id: String
  public var text: String
  public var mentions: [MobileTodayMention]

  public init(id: String, text: String, mentions: [MobileTodayMention]) {
    self.id = id
    self.text = text
    self.mentions = mentions
  }
}

public struct MobileTodayPageSnapshotPayload: Equatable, Hashable, Sendable {
  public var workspaceId: String
  public var userId: String
  public var date: String
  public var visible: [MobileTodayRow]
  public var isEmpty: Bool
  public var canUndo: Bool
  public var canRedo: Bool
  public var syncState: MobileTodaySyncState
  public var revision: UInt64
  public var focusIntent: MobileTodayFocusIntent?
  public var snapshotBase64: String?

  public init(
    workspaceId: String,
    userId: String,
    date: String,
    visible: [MobileTodayRow],
    isEmpty: Bool,
    canUndo: Bool,
    canRedo: Bool,
    syncState: MobileTodaySyncState,
    revision: UInt64,
    focusIntent: MobileTodayFocusIntent?,
    snapshotBase64: String?
  ) {
    self.workspaceId = workspaceId
    self.userId = userId
    self.date = date
    self.visible = visible
    self.isEmpty = isEmpty
    self.canUndo = canUndo
    self.canRedo = canRedo
    self.syncState = syncState
    self.revision = revision
    self.focusIntent = focusIntent
    self.snapshotBase64 = snapshotBase64
  }
}

public struct MobileTodaySubtreePayload: Equatable, Hashable, Sendable {
  public var workspaceId: String
  public var userId: String
  public var date: String
  public var rootId: String
  public var exists: Bool
  public var root: MobileTodayRow?
  public var breadcrumbs: [MobileTodayBreadcrumb]
  public var visible: [MobileTodayRow]
  public var isEmpty: Bool
  public var canUndo: Bool
  public var canRedo: Bool
  public var syncState: MobileTodaySyncState
  public var revision: UInt64

  public init(
    workspaceId: String,
    userId: String,
    date: String,
    rootId: String,
    exists: Bool,
    root: MobileTodayRow?,
    breadcrumbs: [MobileTodayBreadcrumb],
    visible: [MobileTodayRow],
    isEmpty: Bool,
    canUndo: Bool,
    canRedo: Bool,
    syncState: MobileTodaySyncState,
    revision: UInt64
  ) {
    self.workspaceId = workspaceId
    self.userId = userId
    self.date = date
    self.rootId = rootId
    self.exists = exists
    self.root = root
    self.breadcrumbs = breadcrumbs
    self.visible = visible
    self.isEmpty = isEmpty
    self.canUndo = canUndo
    self.canRedo = canRedo
    self.syncState = syncState
    self.revision = revision
  }
}

public struct MobileTodayListDatesResult: Equatable, Hashable, Sendable {
  public var workspaceId: String
  public var userId: String
  public var dates: [String]

  public init(workspaceId: String, userId: String, dates: [String]) {
    self.workspaceId = workspaceId
    self.userId = userId
    self.dates = dates
  }
}

public struct MobileTodayDatesChangedEvent: Equatable, Hashable, Sendable {
  public var workspaceId: String
  public var userId: String
  public var dates: [String]

  public init(workspaceId: String, userId: String, dates: [String]) {
    self.workspaceId = workspaceId
    self.userId = userId
    self.dates = dates
  }
}

public struct MobileTodayExtractResult: Equatable, Hashable, Sendable {
  public var fragmentsJson: String
  public var markdown: String
  public var markdownWithAncestors: String?

  public init(fragmentsJson: String, markdown: String, markdownWithAncestors: String?) {
    self.fragmentsJson = fragmentsJson
    self.markdown = markdown
    self.markdownWithAncestors = markdownWithAncestors
  }
}

public struct MobileTodayAppendSessionResult: Equatable, Hashable, Sendable {
  public var nodeId: String
  public var snapshotBase64: String?

  public init(nodeId: String, snapshotBase64: String?) {
    self.nodeId = nodeId
    self.snapshotBase64 = snapshotBase64
  }
}

public struct MobileTodayCommandResult: Equatable, Hashable, Sendable {
  public var changed: Bool
  public var page: MobileTodayPageSnapshotPayload
  public var otherPage: MobileTodayPageSnapshotPayload?

  public init(
    changed: Bool,
    page: MobileTodayPageSnapshotPayload,
    otherPage: MobileTodayPageSnapshotPayload?
  ) {
    self.changed = changed
    self.page = page
    self.otherPage = otherPage
  }
}

public enum MobileTodayCommand: Equatable, Hashable, Sendable {
  case setSelection(nodeId: String?, anchor: UInt32?, focus: UInt32?, blockSelect: [String]?)
  case editText(nodeId: String, text: String, mentions: [MobileTodayMention], caretOffset: UInt32?)
  case insertFirst(text: String?, parentId: String?)
  case split(nodeId: String, offset: UInt32, intoChildren: Bool?)
  case enterOnEmpty(nodeId: String, within: String?)
  case mergeWithPrevious(nodeId: String, within: String?)
  case mergeWithNext(nodeId: String, within: String?)
  case indent(ids: [String])
  case outdent(ids: [String], within: String?)
  case moveUp(ids: [String])
  case moveDown(ids: [String])
  case moveTo(ids: [String], parentId: String?, index: UInt32)
  case moveAcross(ids: [String], targetDate: String, parentId: String?, index: UInt32?, within: String?)
  case cycleTodo(ids: [String])
  case setTodo(ids: [String], state: MobileTodaySetTodoState)
  case setCollapsed(nodeId: String, collapsed: Bool)
  case deleteNodes(ids: [String], within: String?)
  case insertMention(nodeId: String, offset: UInt32, deleteCount: UInt32, kind: String, id: String)
  case insertMentionNode(parentId: String?, index: UInt32, kind: String, id: String)
  case convertToMention(nodeId: String, kind: String, id: String, expectedText: String, expectedMentions: [MobileTodayMention])
  case pasteText(positionKind: MobileTodayPasteKind, nodeId: String?, offset: UInt32?, text: String)
  case pasteFragments(positionKind: MobileTodayPasteKind, nodeId: String?, offset: UInt32?, fragmentsJson: String)
  case undo
  case redo
}

public enum MobileTodayEvent: Equatable, Hashable, Sendable {
  case todayPageUpdated(payload: MobileTodayPageSnapshotPayload)
  case todayDatesChanged(event: MobileTodayDatesChangedEvent)
}

public protocol MobileTodayEventListener: AnyObject, Sendable {
  func onTodayEvent(event: MobileTodayEvent)
}

// MARK: - E2EE 22-Action Command Surface

public enum RustE2eeCommand: String, CaseIterable, Sendable {
  case getState = "get_state"
  case createGroup = "create_group"
  case syncLedger = "sync_ledger"
  case syncEnvelopes = "sync_envelopes"
  case pairInitiate = "pair_initiate"
  case pairApprove = "pair_approve"
  case pairComplete = "pair_complete"
  case inviteMember = "invite_member"
  case admitMember = "admit_member"
  case rotateEpoch = "rotate_epoch"
  case resumePendingRotations = "resume_pending_rotations"
  case revokeDevice = "revoke_device"
  case removeMember = "remove_member"
  case vaultCreate = "vault_create"
  case vaultUnlock = "vault_unlock"
  case vaultAddSlot = "vault_add_slot"
  case vaultRemoveSlot = "vault_remove_slot"
  case rewrapKek = "rewrap_kek"
  case lock = "lock"
  case unlock = "unlock"
  case completePendingWipe = "complete_pending_wipe"
  case securityCode = "security_code"
}

// MARK: - Protocol Additions

public protocol MobileLodyClientProtocol: AnyObject, Sendable {
  func start(
    authBridge: any MobileAuthBridge,
    kekCustody: (any MobileKekCustodyBridge)?,
    passkeyBridge: (any MobilePasskeyBridge)?,
    eventListener: any MobileEventListener
  ) throws
  func setActive(active: Bool) throws
  func suspend(drainTimeoutMs: UInt64) throws
  func resume() throws
  func trimMemory() throws
  func stop() throws
  func executeJson(commandJson: String) throws -> String
  func runtimeCall(method: String, paramsJson: String) throws -> String
  func openExternalDoc(workspaceId: String, docId: String) throws -> MobileOpenedDoc
  func applyExternalDocUpdate(handleId: String, updateBytes: Data) throws
  func closeExternalDoc(handleId: String) throws
  func status() -> MobileClientStatus
  func isActive() -> Bool
  func serverId() -> String
  func officialCloudServerId() -> String
  func baseDataDir() -> String
  func verifyPlaintextWorkspace(workspaceId: String) throws
  func setTodayEventListener(listener: (any MobileTodayEventListener)?)
  func todayListDates(workspaceId: String, userId: String) throws -> MobileTodayListDatesResult
  func todayOpenPage(workspaceId: String, userId: String, date: String, cachedSnapshotBase64: String?) throws -> MobileTodayPageSnapshotPayload
  func todayClosePage(workspaceId: String, userId: String, date: String) throws
  func todayCloseAll() throws
  func todayGetSubtree(workspaceId: String, userId: String, date: String, rootId: String) throws -> MobileTodaySubtreePayload
  func todayCommand(workspaceId: String, userId: String, date: String, command: MobileTodayCommand) throws -> MobileTodayCommandResult
  func todayExtract(workspaceId: String, userId: String, date: String, ids: [String], includeAncestors: Bool) throws -> MobileTodayExtractResult
  func todayAppendSession(workspaceId: String, userId: String, date: String, sessionId: String, cachedSnapshotBase64: String?) throws -> MobileTodayAppendSessionResult
}

extension MobileLodyClientProtocol {
  func executeWorkspaceCommand(
    _ action: String, workspaceId: String, payload: [String: String] = [:]
  ) throws {
    let envelope: [String: Any] = [
      "schemaVersion": 1,
      "command": [
        "domain": "workspace", "action": action, "workspace_id": workspaceId, "payload": payload,
      ] as [String: Any],
    ]
    let data = try JSONSerialization.data(withJSONObject: envelope)
    _ = try executeJson(commandJson: String(decoding: data, as: UTF8.self))
  }

  func executeE2eeCommand(
    _ action: RustE2eeCommand,
    workspaceId: String?,
    payload: [String: any Sendable] = [:]
  ) throws -> String {
    let command: [String: Any] = [
      "domain": "e2ee",
      "action": action.rawValue,
      "workspace_id": workspaceId ?? "",
      "payload": payload,
    ]
    let envelope: [String: Any] = [
      "schemaVersion": 1,
      "command": command,
    ]
    let data = try JSONSerialization.data(withJSONObject: envelope, options: [])
    let json = String(decoding: data, as: UTF8.self)
    return try executeJson(commandJson: json)
  }

  static func unwrapJsonReplyData(_ replyJson: String) -> [String: Any] {
    guard let data = replyJson.data(using: .utf8),
          let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return [:]
    }
    if let reply = root["reply"] as? [String: Any] {
      if let payloadData = reply["data"] as? [String: Any] {
        return payloadData
      }
      return reply
    }
    return root
  }
}

enum MobileLodyClientFactory {
  static let isRustLinked: Bool = {
    #if canImport(LodyMobileUniffi)
    return true
    #else
    return false
    #endif
  }()

  static func requiresRustLinked(
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) -> Bool {
    guard let raw = environment["LODY_E2E_REQUIRE_RUST_LINKED"]?
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased(),
      !raw.isEmpty else {
      return false
    }
    return raw == "1" || raw == "true" || raw == "yes"
  }

  static func enforceRustLinkedIfRequired(
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) {
    if requiresRustLinked(environment: environment), !isRustLinked {
      fatalError("LODY_E2E_REQUIRE_RUST_LINKED=1 but LodyMobileUniffi XCFramework is not linked")
    }
  }

  static func makeClient(
    config: MobileClientConfig,
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) throws -> any MobileLodyClientProtocol {
    guard !config.baseDataDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw MobileClientError.failed(code: "invalid_input", message: "base_data_dir must not be empty")
    }
    #if canImport(LodyMobileUniffi)
    return try UniffiMobileLodyClientAdapter(config: config)
    #else
    enforceRustLinkedIfRequired(environment: environment)
    return ContractPlaceholderMobileLodyClient(config: config)
    #endif
  }
}

/// Compile-time Swift contract placeholder used when the `LodyMobileUniffi` XCFramework
/// is not linked yet. Enforces the #4148 lifecycle state machine without holding locks or files.
private final class ContractPlaceholderMobileLodyClient: MobileLodyClientProtocol, @unchecked Sendable {
  private let lock = NSLock()
  private let resolvedServerId: String
  private let dataDir: String
  private var activeWorkspace: String?
  private var currentStatus: MobileClientStatus = .stopped
  private var active = false
  private var nextSeq: UInt64 = 1
  private weak var listener: (any MobileEventListener)?
  private weak var todayListener: (any MobileTodayEventListener)?

  init(config: MobileClientConfig) {
    let trimmedServer = config.serverId.trimmingCharacters(in: .whitespacesAndNewlines)
    self.resolvedServerId = trimmedServer.isEmpty ? "lody-cloud" : trimmedServer
    self.dataDir = config.baseDataDir
    let trimmedWorkspace = config.initialWorkspaceId?.trimmingCharacters(in: .whitespacesAndNewlines)
    self.activeWorkspace = (trimmedWorkspace?.isEmpty == false) ? trimmedWorkspace : nil
  }

  func start(
    authBridge: any MobileAuthBridge,
    kekCustody: (any MobileKekCustodyBridge)?,
    passkeyBridge: (any MobilePasskeyBridge)?,
    eventListener: any MobileEventListener
  ) throws {
    _ = authBridge
    _ = kekCustody
    _ = passkeyBridge
    let event: MobileClientEvent = try lock.withLock {
      guard case .stopped = currentStatus else {
        throw MobileClientError.failed(code: "conflict", message: "mobile client is already started")
      }
      let next = MobileClientStatus.ready(activeWorkspace: activeWorkspace)
      currentStatus = next
      active = true
      listener = eventListener
      return makeEventLocked(.status(status: next))
    }
    eventListener.onClientEvent(event: event)
  }

  func setActive(active: Bool) throws {
    try lock.withLock {
      if case .stopped = currentStatus {
        throw MobileClientError.failed(code: "conflict", message: "mobile client is stopped; call start() first")
      }
      self.active = active
    }
  }

  func suspend(drainTimeoutMs: UInt64) throws {
    _ = drainTimeoutMs
    let emission: (any MobileEventListener, MobileClientEvent)? = try lock.withLock {
      switch currentStatus {
      case .stopped:
        throw MobileClientError.failed(code: "conflict", message: "mobile client is stopped; cannot suspend")
      case .suspended:
        return nil
      default:
        currentStatus = .suspended
        active = false
        guard let listener else { return nil }
        return (listener, makeEventLocked(.status(status: .suspended)))
      }
    }
    emission?.0.onClientEvent(event: emission!.1)
  }

  func resume() throws {
    let emission: (any MobileEventListener, MobileClientEvent)? = try lock.withLock {
      switch currentStatus {
      case .stopped:
        throw MobileClientError.failed(code: "conflict", message: "mobile client is stopped; call start() first")
      case .ready:
        return nil
      default:
        let next = MobileClientStatus.ready(activeWorkspace: activeWorkspace)
        currentStatus = next
        active = true
        guard let listener else { return nil }
        return (listener, makeEventLocked(.status(status: next)))
      }
    }
    emission?.0.onClientEvent(event: emission!.1)
  }

  func trimMemory() throws {
    try lock.withLock {
      if case .stopped = currentStatus {
        throw MobileClientError.failed(code: "conflict", message: "mobile client is stopped; cannot trim memory")
      }
    }
  }

  func stop() throws {
    let emission: (any MobileEventListener, MobileClientEvent)? = lock.withLock {
      if case .stopped = currentStatus { return nil }
      currentStatus = .stopped
      active = false
      let currentListener = listener
      listener = nil
      guard let currentListener else { return nil }
      return (currentListener, makeEventLocked(.status(status: .stopped)))
    }
    emission?.0.onClientEvent(event: emission!.1)
  }

  func runtimeCall(method: String, paramsJson: String) throws -> String {
    throw MobileClientError.failed(
      code: "capability_unavailable",
      message: "LodyMobileUniffi XCFramework is not linked in this build"
    )
  }

  func executeJson(commandJson: String) throws -> String {
    _ = commandJson
    try lock.withLock {
      guard case .ready = currentStatus else {
        throw MobileClientError.failed(code: "conflict", message: "mobile client is not ready")
      }
    }
    throw MobileClientError.failed(
      code: "capability_unavailable",
      message: "LodyMobileUniffi XCFramework is not linked in this build"
    )
  }

  func openExternalDoc(workspaceId: String, docId: String) throws -> MobileOpenedDoc {
    _ = workspaceId
    _ = docId
    throw MobileClientError.failed(
      code: "capability_unavailable",
      message: "LodyMobileUniffi XCFramework is not linked in this build"
    )
  }

  func applyExternalDocUpdate(handleId: String, updateBytes: Data) throws {
    _ = handleId
    _ = updateBytes
    throw MobileClientError.failed(
      code: "capability_unavailable",
      message: "LodyMobileUniffi XCFramework is not linked in this build"
    )
  }

  func closeExternalDoc(handleId: String) throws {
    _ = handleId
  }

  func status() -> MobileClientStatus {
    lock.withLock { currentStatus }
  }

  func isActive() -> Bool {
    lock.withLock { active }
  }

  func serverId() -> String { resolvedServerId }
  func officialCloudServerId() -> String { "lody-cloud" }
  func baseDataDir() -> String { dataDir }

  func verifyPlaintextWorkspace(workspaceId: String) throws {
    try WorkspaceModePins.shared.observe(workspaceId, mode: .plaintext)
  }

  func setTodayEventListener(listener: (any MobileTodayEventListener)?) {
    lock.withLock { todayListener = listener }
  }

  func todayListDates(workspaceId: String, userId: String) throws -> MobileTodayListDatesResult {
    _ = workspaceId
    _ = userId
    throw Self.unlinkedTodayError()
  }

  func todayOpenPage(
    workspaceId: String,
    userId: String,
    date: String,
    cachedSnapshotBase64: String?
  ) throws -> MobileTodayPageSnapshotPayload {
    _ = workspaceId
    _ = userId
    _ = date
    _ = cachedSnapshotBase64
    throw Self.unlinkedTodayError()
  }

  func todayClosePage(workspaceId: String, userId: String, date: String) throws {
    _ = workspaceId
    _ = userId
    _ = date
    throw Self.unlinkedTodayError()
  }

  func todayCloseAll() throws {
    throw Self.unlinkedTodayError()
  }

  func todayGetSubtree(
    workspaceId: String,
    userId: String,
    date: String,
    rootId: String
  ) throws -> MobileTodaySubtreePayload {
    _ = workspaceId
    _ = userId
    _ = date
    _ = rootId
    throw Self.unlinkedTodayError()
  }

  func todayCommand(
    workspaceId: String,
    userId: String,
    date: String,
    command: MobileTodayCommand
  ) throws -> MobileTodayCommandResult {
    _ = workspaceId
    _ = userId
    _ = date
    _ = command
    throw Self.unlinkedTodayError()
  }

  func todayExtract(
    workspaceId: String,
    userId: String,
    date: String,
    ids: [String],
    includeAncestors: Bool
  ) throws -> MobileTodayExtractResult {
    _ = workspaceId
    _ = userId
    _ = date
    _ = ids
    _ = includeAncestors
    throw Self.unlinkedTodayError()
  }

  func todayAppendSession(
    workspaceId: String,
    userId: String,
    date: String,
    sessionId: String,
    cachedSnapshotBase64: String?
  ) throws -> MobileTodayAppendSessionResult {
    _ = workspaceId
    _ = userId
    _ = date
    _ = sessionId
    _ = cachedSnapshotBase64
    throw Self.unlinkedTodayError()
  }

  private static func unlinkedTodayError() -> MobileClientError {
    .failed(code: "capability_unavailable", message: "LodyMobileUniffi XCFramework is not linked in this build")
  }

  private func makeEventLocked(_ kind: MobileClientEventKind) -> MobileClientEvent {
    let seq = nextSeq
    nextSeq &+= 1
    let ts = UInt64(Date().timeIntervalSince1970 * 1000)
    return MobileClientEvent(seq: seq, timestampMs: ts, kind: kind)
  }
}

#if canImport(LodyMobileUniffi)
private final class UniffiMobileLodyClientAdapter: MobileLodyClientProtocol, @unchecked Sendable {
  private let client: LodyMobileUniffi.MobileLodyClient

  init(config: MobileClientConfig) throws {
    let ffiConfig = LodyMobileUniffi.MobileProductionConfig(
      serverId: config.serverId,
      baseDataDir: config.baseDataDir,
      initialWorkspaceId: config.initialWorkspaceId,
      readOnlyOffline: config.readOnlyOffline,
      instanceId: config.instanceId,
      controlApiUrl: config.controlApiUrl,
      authIssuerUrl: config.authIssuerUrl,
      streamsSyncUrl: config.streamsSyncUrl,
      userId: config.userId
    )
    do {
      self.client = try LodyMobileUniffi.openMobileLodyClientProduction(config: ffiConfig)
    } catch let err as LodyMobileUniffi.MobileClientError {
      throw Self.mapError(err)
    }
  }

  func start(
    authBridge: any MobileAuthBridge,
    kekCustody: (any MobileKekCustodyBridge)?,
    passkeyBridge: (any MobilePasskeyBridge)?,
    eventListener: any MobileEventListener
  ) throws {
    do {
      try client.start(
        authBridge: AuthAdapter(authBridge),
        kekCustody: kekCustody.map(KekAdapter.init),
        passkeyBridge: passkeyBridge.map(PasskeyAdapter.init),
        eventListener: ListenerAdapter(eventListener)
      )
    } catch let err as LodyMobileUniffi.MobileClientError {
      throw Self.mapError(err)
    }
  }

  func setActive(active: Bool) throws {
    try mapThrow { try client.setActive(active: active) }
  }

  func suspend(drainTimeoutMs: UInt64) throws {
    try mapThrow { try client.suspend(drainTimeoutMs: drainTimeoutMs) }
  }

  func resume() throws {
    try mapThrow { try client.resume() }
  }

  func trimMemory() throws {
    try mapThrow { try client.trimMemory() }
  }

  func stop() throws {
    try mapThrow { try client.stop() }
  }

  func runtimeCall(method: String, paramsJson: String) throws -> String {
    try mapThrow { try client.runtimeCall(method: method, paramsJson: paramsJson) }
  }

  func executeJson(commandJson: String) throws -> String {
    try mapThrow { try client.executeJson(commandJson: commandJson) }
  }

  func openExternalDoc(workspaceId: String, docId: String) throws -> MobileOpenedDoc {
    let doc = try mapThrow { try client.openExternalDoc(workspaceId: workspaceId, docId: docId) }
    return MobileOpenedDoc(
      handleId: doc.handleId,
      workspaceId: doc.workspaceId,
      docId: doc.docId,
      snapshotBytes: doc.snapshotBytes
    )
  }

  func applyExternalDocUpdate(handleId: String, updateBytes: Data) throws {
    try mapThrow { try client.applyExternalDocUpdate(handleId: handleId, updateBytes: updateBytes) }
  }

  func closeExternalDoc(handleId: String) throws {
    try mapThrow { try client.closeExternalDoc(handleId: handleId) }
  }

  func status() -> MobileClientStatus {
    Self.mapStatus(client.status())
  }

  func isActive() -> Bool { client.isActive() }
  func serverId() -> String { client.serverId() }
  func officialCloudServerId() -> String { client.officialCloudServerId() }
  func baseDataDir() -> String { client.baseDataDir() }

  func verifyPlaintextWorkspace(workspaceId: String) throws {
    try mapThrow { try client.verifyPlaintextWorkspace(workspaceId: workspaceId) }
  }

  func setTodayEventListener(listener: (any MobileTodayEventListener)?) {
    client.setTodayEventListener(listener: listener.map(TodayEventListenerAdapter.init))
  }

  func todayListDates(workspaceId: String, userId: String) throws -> MobileTodayListDatesResult {
    let res = try mapThrow { try client.todayListDates(workspaceId: workspaceId, userId: userId) }
    return MobileTodayListDatesResult(workspaceId: res.workspaceId, userId: res.userId, dates: res.dates)
  }

  func todayOpenPage(
    workspaceId: String,
    userId: String,
    date: String,
    cachedSnapshotBase64: String?
  ) throws -> MobileTodayPageSnapshotPayload {
    let res = try mapThrow {
      try client.todayOpenPage(
        workspaceId: workspaceId,
        userId: userId,
        date: date,
        cachedSnapshotBase64: cachedSnapshotBase64
      )
    }
    return Self.mapTodayPage(res)
  }

  func todayClosePage(workspaceId: String, userId: String, date: String) throws {
    try mapThrow { try client.todayClosePage(workspaceId: workspaceId, userId: userId, date: date) }
  }

  func todayCloseAll() throws {
    try mapThrow { try client.todayCloseAll() }
  }

  func todayGetSubtree(
    workspaceId: String,
    userId: String,
    date: String,
    rootId: String
  ) throws -> MobileTodaySubtreePayload {
    let res = try mapThrow {
      try client.todayGetSubtree(workspaceId: workspaceId, userId: userId, date: date, rootId: rootId)
    }
    return MobileTodaySubtreePayload(
      workspaceId: res.workspaceId,
      userId: res.userId,
      date: res.date,
      rootId: res.rootId,
      exists: res.exists,
      root: res.root.map(Self.mapTodayRow),
      breadcrumbs: res.breadcrumbs.map {
        MobileTodayBreadcrumb(id: $0.id, text: $0.text, mentions: $0.mentions.map(Self.mapTodayMention))
      },
      visible: res.visible.map(Self.mapTodayRow),
      isEmpty: res.isEmpty,
      canUndo: res.canUndo,
      canRedo: res.canRedo,
      syncState: Self.mapTodaySyncState(res.syncState),
      revision: res.revision
    )
  }

  func todayCommand(
    workspaceId: String,
    userId: String,
    date: String,
    command: MobileTodayCommand
  ) throws -> MobileTodayCommandResult {
    let ffiCommand = Self.toFfiTodayCommand(command)
    let res = try mapThrow {
      try client.todayCommand(workspaceId: workspaceId, userId: userId, date: date, command: ffiCommand)
    }
    return MobileTodayCommandResult(
      changed: res.changed,
      page: Self.mapTodayPage(res.page),
      otherPage: res.otherPage.map(Self.mapTodayPage)
    )
  }

  func todayExtract(
    workspaceId: String,
    userId: String,
    date: String,
    ids: [String],
    includeAncestors: Bool
  ) throws -> MobileTodayExtractResult {
    let res = try mapThrow {
      try client.todayExtract(
        workspaceId: workspaceId,
        userId: userId,
        date: date,
        ids: ids,
        includeAncestors: includeAncestors
      )
    }
    return MobileTodayExtractResult(
      fragmentsJson: res.fragmentsJson,
      markdown: res.markdown,
      markdownWithAncestors: res.markdownWithAncestors
    )
  }

  func todayAppendSession(
    workspaceId: String,
    userId: String,
    date: String,
    sessionId: String,
    cachedSnapshotBase64: String?
  ) throws -> MobileTodayAppendSessionResult {
    let res = try mapThrow {
      try client.todayAppendSession(
        workspaceId: workspaceId,
        userId: userId,
        date: date,
        sessionId: sessionId,
        cachedSnapshotBase64: cachedSnapshotBase64
      )
    }
    return MobileTodayAppendSessionResult(nodeId: res.nodeId, snapshotBase64: res.snapshotBase64)
  }

  private func mapThrow<T>(_ body: () throws -> T) throws -> T {
    do {
      return try body()
    } catch let err as LodyMobileUniffi.MobileClientError {
      throw Self.mapError(err)
    }
  }

  private static func mapError(_ err: LodyMobileUniffi.MobileClientError) -> MobileClientError {
    switch err {
    case .Failed(let code, let message):
      return .failed(code: code, message: message)
    }
  }

  private static func mapStatus(_ status: LodyMobileUniffi.MobileClientStatus) -> MobileClientStatus {
    switch status {
    case .stopped: return .stopped
    case .starting: return .starting
    case .ready(let activeWorkspace): return .ready(activeWorkspace: activeWorkspace)
    case .suspended: return .suspended
    case .degraded(let reason): return .degraded(reason: reason)
    }
  }

  private static func mapSecurityMode(_ mode: LodyMobileUniffi.MobileWorkspaceSecurityMode) -> MobileWorkspaceSecurityMode {
    switch mode {
    case .unknown: return .unknown
    case .plaintext: return .plaintext
    case .encrypted(let genesisHash): return .encrypted(genesisHash: genesisHash)
    }
  }

  private static func mapE2eeState(_ state: LodyMobileUniffi.MobileE2eeState) -> MobileE2eeState {
    switch state {
    case .locked(let workspaceId): return .locked(workspaceId: workspaceId)
    case .unlocked(let workspaceId, let genesisHash): return .unlocked(workspaceId: workspaceId, genesisHash: genesisHash)
    case .pairing(let workspaceId, let lookupId): return .pairing(workspaceId: workspaceId, lookupId: lookupId)
    case .pendingApproval(let workspaceId, let requestId): return .pendingApproval(workspaceId: workspaceId, requestId: requestId)
    case .upgradeBlocked(let workspaceId, let requiredAtMs, let reason):
      return .upgradeBlocked(workspaceId: workspaceId, requiredAtMs: requiredAtMs, reason: reason)
    case .pinRejected(let workspaceId, let reason): return .pinRejected(workspaceId: workspaceId, reason: reason)
    }
  }

  private static func mapEvent(_ event: LodyMobileUniffi.MobileClientEvent) -> MobileClientEvent {
    let kind: MobileClientEventKind
    switch event.kind {
    case .runtime(let eventJson):
      kind = .runtime(eventJson: eventJson)
    case .catalog(let catalogEvent):
      switch catalogEvent {
      case .workspaceAttached(let workspaceId, let securityMode):
        kind = .catalog(event: .workspaceAttached(workspaceId: workspaceId, securityMode: mapSecurityMode(securityMode)))
      case .workspaceDetached(let workspaceId):
        kind = .catalog(event: .workspaceDetached(workspaceId: workspaceId))
      case .sessionListUpdated(let workspaceId):
        kind = .catalog(event: .sessionListUpdated(workspaceId: workspaceId))
      }
    case .session(let sessionEvent):
      switch sessionEvent {
      case .activityChanged(let workspaceId, let sessionId, let state):
        kind = .session(event: .activityChanged(workspaceId: workspaceId, sessionId: sessionId, state: state))
      case .historyAppended(let workspaceId, let sessionId, let revision):
        kind = .session(event: .historyAppended(workspaceId: workspaceId, sessionId: sessionId, revision: revision))
      }
    case .e2ee(let state):
      kind = .e2ee(state: mapE2eeState(state))
    case .status(let status):
      kind = .status(status: mapStatus(status))
    }
    return MobileClientEvent(seq: event.seq, timestampMs: event.timestampMs, kind: kind)
  }

  private final class AuthAdapter: LodyMobileUniffi.MobileAuthBridge, @unchecked Sendable {
    private let inner: any MobileAuthBridge
    init(_ inner: any MobileAuthBridge) { self.inner = inner }
    func currentAuthToken(serverId: String) throws -> String? {
      do { return try inner.currentAuthToken(serverId: serverId) }
      catch MobileClientError.failed(let code, let message) {
        throw LodyMobileUniffi.MobileClientError.Failed(code: code, message: message)
      }
    }
  }

  private final class KekAdapter: LodyMobileUniffi.MobileKekCustodyBridge, @unchecked Sendable {
    private let inner: any MobileKekCustodyBridge
    init(_ inner: any MobileKekCustodyBridge) { self.inner = inner }
    func wrapKek(namespace: String, keyId: String, plaintextKek: Data) throws -> Data {
      do { return try inner.wrapKek(namespace: namespace, keyId: keyId, plaintextKek: plaintextKek) }
      catch MobileClientError.failed(let code, let message) {
        throw LodyMobileUniffi.MobileClientError.Failed(code: code, message: message)
      }
    }
    func unwrapKek(namespace: String, keyId: String, wrappedKek: Data) throws -> Data {
      do { return try inner.unwrapKek(namespace: namespace, keyId: keyId, wrappedKek: wrappedKek) }
      catch MobileClientError.failed(let code, let message) {
        throw LodyMobileUniffi.MobileClientError.Failed(code: code, message: message)
      }
    }
    func deleteKek(namespace: String, keyId: String) throws {
      do { try inner.deleteKek(namespace: namespace, keyId: keyId) }
      catch MobileClientError.failed(let code, let message) {
        throw LodyMobileUniffi.MobileClientError.Failed(code: code, message: message)
      }
    }
  }

  private final class PasskeyAdapter: LodyMobileUniffi.MobilePasskeyBridge, @unchecked Sendable {
    private let inner: any MobilePasskeyBridge
    init(_ inner: any MobilePasskeyBridge) { self.inner = inner }
    func createCredential(challenge: Data, rpId: String, userId: String) throws -> Data {
      do { return try inner.createCredential(challenge: challenge, rpId: rpId, userId: userId) }
      catch MobileClientError.failed(let code, let message) {
        throw LodyMobileUniffi.MobileClientError.Failed(code: code, message: message)
      }
    }
    func getAssertion(challenge: Data, rpId: String, allowCredentialIds: [Data]) throws -> Data {
      do { return try inner.getAssertion(challenge: challenge, rpId: rpId, allowCredentialIds: allowCredentialIds) }
      catch MobileClientError.failed(let code, let message) {
        throw LodyMobileUniffi.MobileClientError.Failed(code: code, message: message)
      }
    }
  }

  private final class ListenerAdapter: LodyMobileUniffi.MobileEventListener, @unchecked Sendable {
    private let inner: any MobileEventListener
    init(_ inner: any MobileEventListener) { self.inner = inner }
    func onClientEvent(event: LodyMobileUniffi.MobileClientEvent) {
      inner.onClientEvent(event: UniffiMobileLodyClientAdapter.mapEvent(event))
    }
    func onExternalDocUpdate(update: LodyMobileUniffi.MobileExternalDocUpdate) {
      inner.onExternalDocUpdate(update: MobileExternalDocUpdate(
        handleId: update.handleId,
        workspaceId: update.workspaceId,
        docId: update.docId,
        seq: update.seq,
        updateBytes: update.updateBytes
      ))
    }
  }

  private final class TodayEventListenerAdapter: LodyMobileUniffi.MobileTodayEventListener, @unchecked Sendable {
    private let inner: any MobileTodayEventListener
    init(_ inner: any MobileTodayEventListener) { self.inner = inner }
    func onTodayEvent(event: LodyMobileUniffi.MobileTodayEvent) {
      switch event {
      case .todayPageUpdated(let payload):
        inner.onTodayEvent(event: .todayPageUpdated(payload: UniffiMobileLodyClientAdapter.mapTodayPage(payload)))
      case .todayDatesChanged(let ev):
        inner.onTodayEvent(event: .todayDatesChanged(
          event: MobileTodayDatesChangedEvent(workspaceId: ev.workspaceId, userId: ev.userId, dates: ev.dates)
        ))
      }
    }
  }

  private static func mapTodayMention(_ m: LodyMobileUniffi.MobileTodayMention) -> MobileTodayMention {
    MobileTodayMention(start: m.start, kind: m.kind, id: m.id)
  }

  private static func toFfiTodayMention(_ m: MobileTodayMention) -> LodyMobileUniffi.MobileTodayMention {
    LodyMobileUniffi.MobileTodayMention(start: m.start, kind: m.kind, id: m.id)
  }

  private static func mapTodayTodoState(_ todo: LodyMobileUniffi.MobileTodayTodoState) -> MobileTodayTodoState {
    switch todo {
    case .todo: return .todo
    case .done: return .done
    }
  }

  private static func mapTodaySyncState(_ state: LodyMobileUniffi.MobileTodaySyncState) -> MobileTodaySyncState {
    switch state {
    case .idle: return .idle
    case .syncing: return .syncing
    case .live: return .live
    case .offline: return .offline
    }
  }

  private static func mapTodayRow(_ row: LodyMobileUniffi.MobileTodayRow) -> MobileTodayRow {
    MobileTodayRow(
      id: row.id,
      parentId: row.parentId,
      depth: row.depth,
      text: row.text,
      mentions: row.mentions.map(mapTodayMention),
      collapsed: row.collapsed,
      hasChildren: row.hasChildren,
      descendantCount: row.descendantCount,
      todo: row.todo.map(mapTodayTodoState)
    )
  }

  private static func mapTodayFocusIntent(_ intent: LodyMobileUniffi.MobileTodayFocusIntent) -> MobileTodayFocusIntent {
    switch intent {
    case .caret(let nodeId, let offset, let toEnd):
      return .caret(nodeId: nodeId, offset: offset, toEnd: toEnd)
    case .blockSelect(let nodeIds):
      return .blockSelect(nodeIds: nodeIds)
    }
  }

  private static func mapTodayPage(_ page: LodyMobileUniffi.MobileTodayPageSnapshotPayload) -> MobileTodayPageSnapshotPayload {
    MobileTodayPageSnapshotPayload(
      workspaceId: page.workspaceId,
      userId: page.userId,
      date: page.date,
      visible: page.visible.map(mapTodayRow),
      isEmpty: page.isEmpty,
      canUndo: page.canUndo,
      canRedo: page.canRedo,
      syncState: mapTodaySyncState(page.syncState),
      revision: page.revision,
      focusIntent: page.focusIntent.map(mapTodayFocusIntent),
      snapshotBase64: page.snapshotBase64
    )
  }

  private static func toFfiPasteKind(_ kind: MobileTodayPasteKind) -> LodyMobileUniffi.MobileTodayPasteKind {
    switch kind {
    case .pageStart: return .pageStart
    case .pageEnd: return .pageEnd
    case .after: return .after
    case .text: return .text
    }
  }

  private static func toFfiTodayCommand(_ cmd: MobileTodayCommand) -> LodyMobileUniffi.MobileTodayCommand {
    switch cmd {
    case .setSelection(let nodeId, let anchor, let focus, let blockSelect):
      return .setSelection(nodeId: nodeId, anchor: anchor, focus: focus, blockSelect: blockSelect)
    case .editText(let nodeId, let text, let mentions, let caretOffset):
      return .editText(nodeId: nodeId, text: text, mentions: mentions.map(toFfiTodayMention), caretOffset: caretOffset)
    case .insertFirst(let text, let parentId):
      return .insertFirst(text: text, parentId: parentId)
    case .split(let nodeId, let offset, let intoChildren):
      return .split(nodeId: nodeId, offset: offset, intoChildren: intoChildren)
    case .enterOnEmpty(let nodeId, let within):
      return .enterOnEmpty(nodeId: nodeId, within: within)
    case .mergeWithPrevious(let nodeId, let within):
      return .mergeWithPrevious(nodeId: nodeId, within: within)
    case .mergeWithNext(let nodeId, let within):
      return .mergeWithNext(nodeId: nodeId, within: within)
    case .indent(let ids):
      return .indent(ids: ids)
    case .outdent(let ids, let within):
      return .outdent(ids: ids, within: within)
    case .moveUp(let ids):
      return .moveUp(ids: ids)
    case .moveDown(let ids):
      return .moveDown(ids: ids)
    case .moveTo(let ids, let parentId, let index):
      return .moveTo(ids: ids, parentId: parentId, index: index)
    case .moveAcross(let ids, let targetDate, let parentId, let index, let within):
      return .moveAcross(ids: ids, targetDate: targetDate, parentId: parentId, index: index, within: within)
    case .cycleTodo(let ids):
      return .cycleTodo(ids: ids)
    case .setTodo(let ids, let state):
      let ffiState: LodyMobileUniffi.MobileTodaySetTodoState
      switch state {
      case .todo: ffiState = .todo
      case .done: ffiState = .done
      case .none: ffiState = .none
      }
      return .setTodo(ids: ids, state: ffiState)
    case .setCollapsed(let nodeId, let collapsed):
      return .setCollapsed(nodeId: nodeId, collapsed: collapsed)
    case .deleteNodes(let ids, let within):
      return .deleteNodes(ids: ids, within: within)
    case .insertMention(let nodeId, let offset, let deleteCount, let kind, let id):
      return .insertMention(nodeId: nodeId, offset: offset, deleteCount: deleteCount, kind: kind, id: id)
    case .insertMentionNode(let parentId, let index, let kind, let id):
      return .insertMentionNode(parentId: parentId, index: index, kind: kind, id: id)
    case .convertToMention(let nodeId, let kind, let id, let expectedText, let expectedMentions):
      return .convertToMention(
        nodeId: nodeId,
        kind: kind,
        id: id,
        expectedText: expectedText,
        expectedMentions: expectedMentions.map(toFfiTodayMention)
      )
    case .pasteText(let positionKind, let nodeId, let offset, let text):
      return .pasteText(positionKind: toFfiPasteKind(positionKind), nodeId: nodeId, offset: offset, text: text)
    case .pasteFragments(let positionKind, let nodeId, let offset, let fragmentsJson):
      return .pasteFragments(
        positionKind: toFfiPasteKind(positionKind),
        nodeId: nodeId,
        offset: offset,
        fragmentsJson: fragmentsJson
      )
    case .undo:
      return .undo
    case .redo:
      return .redo
    }
  }
}
#endif

// MARK: - RuntimeContract Bidirectional Conversions

extension MobileE2eeState {
  var workspaceId: String {
    switch self {
    case .locked(let ws), .unlocked(let ws, _), .pairing(let ws, _),
         .pendingApproval(let ws, _), .upgradeBlocked(let ws, _, _), .pinRejected(let ws, _):
      return ws
    }
  }

  func toRuntimeEvent() -> RuntimeContract.E2eeStateEvent {
    switch self {
    case .locked(let wsId):
      return .init(workspaceId: wsId, state: .locked)
    case .unlocked(let wsId, let genesisHash):
      return .init(workspaceId: wsId, state: .unlocked, genesisHash: genesisHash)
    case .pairing(let wsId, let lookupId):
      return .init(workspaceId: wsId, state: .awaitingApproval, reason: lookupId.map { "pairing:\($0)" } ?? "pairing")
    case .pendingApproval(let wsId, let requestId):
      return .init(workspaceId: wsId, state: .awaitingApproval, reason: requestId)
    case .upgradeBlocked(let wsId, _, let reason):
      return .init(workspaceId: wsId, state: .upgradeRequired, reason: reason)
    case .pinRejected(let wsId, let reason):
      if reason.hasPrefix("upgrade_required:") {
        return .init(workspaceId: wsId, state: .upgradeRequired, reason: reason)
      }
      if reason.hasPrefix("revoked:") || reason.hasPrefix("pending_wipe:") {
        return .init(workspaceId: wsId, state: .revoked, reason: reason)
      }
      if reason.hasPrefix("sealing_held:") {
        return .init(workspaceId: wsId, state: .locked, reason: reason)
      }
      if reason.hasPrefix("awaiting_keys:") {
        return .init(workspaceId: wsId, state: .awaitingKeys, reason: reason)
      }
      if reason.hasPrefix("awaiting_approval:") || reason.hasPrefix("pairing:") {
        return .init(workspaceId: wsId, state: .awaitingApproval, reason: reason)
      }
      return .init(workspaceId: wsId, state: .error, reason: reason)
    }
  }
}

extension MobileTodayMention {
  func toContract() -> RuntimeContract.TodayMention {
    .init(start: Int(start), kind: kind, id: id)
  }

  static func fromContract(_ value: RuntimeContract.TodayMention) -> MobileTodayMention {
    .init(start: UInt32(max(0, value.start)), kind: value.kind, id: value.id)
  }
}

extension MobileTodayRow {
  func toContract() -> RuntimeContract.TodayRow {
    let mappedTodo: RuntimeContract.TodayTodoState?
    switch todo {
    case .todo: mappedTodo = .todo
    case .done: mappedTodo = .done
    case .none: mappedTodo = nil
    }
    return .init(
      id: id,
      parentId: parentId,
      depth: Int(depth),
      text: text,
      mentions: mentions.map { $0.toContract() },
      collapsed: collapsed,
      hasChildren: hasChildren,
      descendantCount: Int(descendantCount),
      todo: mappedTodo
    )
  }
}

extension MobileTodaySyncState {
  func toContract() -> RuntimeContract.TodaySyncState {
    switch self {
    case .idle: return .idle
    case .syncing: return .syncing
    case .live: return .live
    case .offline: return .offline
    }
  }
}

extension MobileTodayFocusIntent {
  func toContract() -> RuntimeContract.TodayFocusIntent {
    switch self {
    case .caret(let nodeId, let offset, let toEnd):
      return .caret(.init(nodeId: nodeId, offset: offset.map { Int($0) }, toEnd: toEnd))
    case .blockSelect(let nodeIds):
      return .blockSelect(.init(nodeIds: nodeIds))
    }
  }
}

extension MobileTodayPageSnapshotPayload {
  func toContract() -> RuntimeContract.TodayPageSnapshotPayload {
    .init(
      workspaceId: workspaceId,
      userId: userId,
      date: date,
      visible: visible.map { $0.toContract() },
      isEmpty: isEmpty,
      canUndo: canUndo,
      canRedo: canRedo,
      syncState: syncState.toContract(),
      revision: Int(revision),
      focusIntent: focusIntent?.toContract(),
      snapshotBase64: snapshotBase64
    )
  }
}

extension MobileTodaySubtreePayload {
  func toContract() -> RuntimeContract.TodaySubtreePayload {
    .init(
      workspaceId: workspaceId,
      userId: userId,
      date: date,
      rootId: rootId,
      exists: exists,
      root: root?.toContract(),
      breadcrumbs: breadcrumbs.map { .init(id: $0.id, text: $0.text, mentions: $0.mentions.map { $0.toContract() }) },
      visible: visible.map { $0.toContract() },
      isEmpty: isEmpty,
      canUndo: canUndo,
      canRedo: canRedo,
      syncState: syncState.toContract(),
      revision: Int(revision)
    )
  }
}

extension MobileTodayListDatesResult {
  func toContract() -> RuntimeContract.TodayListDatesResult {
    .init(workspaceId: workspaceId, userId: userId, dates: dates)
  }
}

extension MobileTodayDatesChangedEvent {
  func toContract() -> RuntimeContract.TodayDatesChangedEvent {
    .init(workspaceId: workspaceId, userId: userId, dates: dates)
  }
}

extension MobileTodayExtractResult {
  func toContract() -> RuntimeContract.TodayExtractResult {
    .init(fragmentsJson: fragmentsJson, markdown: markdown, markdownWithAncestors: markdownWithAncestors)
  }
}

extension MobileTodayAppendSessionResult {
  func toContract() -> RuntimeContract.TodayAppendSessionResult {
    .init(nodeId: nodeId, snapshotBase64: snapshotBase64)
  }
}

extension MobileTodayCommandResult {
  func toContract() -> RuntimeContract.TodayCommandResult {
    .init(changed: changed, page: page.toContract(), otherPage: otherPage?.toContract())
  }
}

extension MobileTodayPasteKind {
  static func fromContract(_ value: RuntimeContract.TodayPasteKind) -> MobileTodayPasteKind {
    switch value {
    case .pageStart: return .pageStart
    case .pageEnd: return .pageEnd
    case .after: return .after
    case .text: return .text
    }
  }
}

extension MobileTodayCommand {
  static func fromContract(_ cmd: RuntimeContract.TodayCommand) -> MobileTodayCommand {
    switch cmd {
    case .setSelection(let v):
      return .setSelection(
        nodeId: v.nodeId,
        anchor: v.anchor.map { UInt32(max(0, $0)) },
        focus: v.focus.map { UInt32(max(0, $0)) },
        blockSelect: v.blockSelect
      )
    case .editText(let v):
      return .editText(
        nodeId: v.nodeId,
        text: v.text,
        mentions: v.mentions.map(MobileTodayMention.fromContract),
        caretOffset: v.caretOffset.map { UInt32(max(0, $0)) }
      )
    case .insertFirst(let v):
      return .insertFirst(text: v.text, parentId: v.parentId)
    case .split(let v):
      return .split(nodeId: v.nodeId, offset: UInt32(max(0, v.offset)), intoChildren: v.intoChildren)
    case .enterOnEmpty(let v):
      return .enterOnEmpty(nodeId: v.nodeId, within: v.within)
    case .mergeWithPrevious(let v):
      return .mergeWithPrevious(nodeId: v.nodeId, within: v.within)
    case .mergeWithNext(let v):
      return .mergeWithNext(nodeId: v.nodeId, within: v.within)
    case .indent(let v):
      return .indent(ids: v.ids)
    case .outdent(let v):
      return .outdent(ids: v.ids, within: v.within)
    case .moveUp(let v):
      return .moveUp(ids: v.ids)
    case .moveDown(let v):
      return .moveDown(ids: v.ids)
    case .moveTo(let v):
      return .moveTo(ids: v.ids, parentId: v.parentId, index: UInt32(max(0, v.index)))
    case .moveAcross(let v):
      return .moveAcross(
        ids: v.ids,
        targetDate: v.targetDate,
        parentId: v.parentId,
        index: v.index.map { UInt32(max(0, $0)) },
        within: v.within
      )
    case .cycleTodo(let v):
      return .cycleTodo(ids: v.ids)
    case .setTodo(let v):
      let mapped: MobileTodaySetTodoState
      switch v.state {
      case .todo: mapped = .todo
      case .done: mapped = .done
      case .none: mapped = .none
      }
      return .setTodo(ids: v.ids, state: mapped)
    case .setCollapsed(let v):
      return .setCollapsed(nodeId: v.nodeId, collapsed: v.collapsed)
    case .deleteNodes(let v):
      return .deleteNodes(ids: v.ids, within: v.within)
    case .insertMention(let v):
      return .insertMention(
        nodeId: v.nodeId,
        offset: UInt32(max(0, v.offset)),
        deleteCount: UInt32(max(0, v.deleteCount)),
        kind: v.kind,
        id: v.id
      )
    case .insertMentionNode(let v):
      return .insertMentionNode(parentId: v.parentId, index: UInt32(max(0, v.index)), kind: v.kind, id: v.id)
    case .convertToMention(let v):
      return .convertToMention(
        nodeId: v.nodeId,
        kind: v.kind,
        id: v.id,
        expectedText: v.expectedText,
        expectedMentions: v.expectedMentions.map(MobileTodayMention.fromContract)
      )
    case .pasteText(let v):
      return .pasteText(
        positionKind: .fromContract(v.positionKind),
        nodeId: v.nodeId,
        offset: v.offset.map { UInt32(max(0, $0)) },
        text: v.text
      )
    case .pasteFragments(let v):
      return .pasteFragments(
        positionKind: .fromContract(v.positionKind),
        nodeId: v.nodeId,
        offset: v.offset.map { UInt32(max(0, $0)) },
        fragmentsJson: v.fragmentsJson
      )
    case .undo:
      return .undo
    case .redo:
      return .redo
    }
  }
}
