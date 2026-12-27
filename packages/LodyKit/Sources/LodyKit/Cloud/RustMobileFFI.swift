import Foundation
import LodyCore

#if canImport(LodyMobileUniffi)
import LodyMobileUniffi
#endif

public struct WorkspaceId: Sendable, Equatable {
  public let rawValue: String
  public init(_ rawValue: String) { self.rawValue = rawValue }
}

public enum GlobalLockReason: String, Sendable, Equatable {
  case logout
  case accountSwitch = "account_switch"
}

public enum WorkspaceLockReason: String, Sendable, Equatable {
  case deviceRevoked = "device_revoked"
  case memberRemoved = "member_removed"
  case userExplicitLock = "user_explicit_lock"
  case ledgerRejected = "ledger_rejected"
}

/// R20. A workspace refusal can never be expressed as an account-wide lock.
public enum E2EELockTarget: Sendable, Equatable {
  case allWorkspaces(GlobalLockReason)
  case workspace(WorkspaceId, WorkspaceLockReason)

  func applies(to workspace: String?) -> Bool {
    switch self {
    case .allWorkspaces: return true
    case .workspace(let id, _): return !id.rawValue.isEmpty && id.rawValue == workspace
    }
  }

  var reasonCode: String {
    switch self {
    case .allWorkspaces(let reason): return reason.rawValue
    case .workspace(_, let reason): return reason.rawValue
    }
  }
}

/// Swift contract layer matching `lody-mobile-uniffi` (#4148) exports so `LodyKit` compiles
/// cleanly without prebuilt binary artifacts and binds directly when `LodyMobileUniffi` is linked.
enum MobileClientError: Error, Equatable, Sendable {
  case failed(code: String, message: String)
}

struct MobileClientConfig: Equatable, Sendable {
  var serverId: String
  var baseDataDir: String
  var initialWorkspaceId: String?
  var readOnlyOffline: Bool
  var instanceId: String
  var controlApiUrl: String
  var authIssuerUrl: String
  var streamsSyncUrl: String?
  var userId: String?

  init(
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
    let streams = (streamsSyncUrl ?? BackendEnvironment.streamsSync).trimmingCharacters(in: .whitespacesAndNewlines)
    self.streamsSyncUrl = streams.isEmpty ? nil : streams
    self.userId = userId
  }
}

enum MobileClientStatus: Equatable, Sendable {
  case stopped
  case starting
  case ready(activeWorkspace: String?)
  case suspended
  case degraded(reason: String)
}

enum MobileWorkspaceSecurityMode: Equatable, Sendable {
  case unknown
  case plaintext
  case encrypted(genesisHash: String)
}

enum MobileCatalogEvent: Equatable, Sendable {
  case workspaceAttached(workspaceId: String, securityMode: MobileWorkspaceSecurityMode)
  case workspaceDetached(workspaceId: String)
  case sessionListUpdated(workspaceId: String)
}

enum MobileSessionEvent: Equatable, Sendable {
  case activityChanged(workspaceId: String, sessionId: String, state: String)
  case historyAppended(workspaceId: String, sessionId: String, revision: UInt64)
}

enum MobileClientEventKind: Equatable, Sendable {
  case runtime(eventJson: String)
  case catalog(event: MobileCatalogEvent)
  case session(event: MobileSessionEvent)
  case e2ee(state: RuntimeContract.E2eeStateEvent, pendingWipe: Bool = false)
  case status(status: MobileClientStatus)
}

struct MobileClientEvent: Equatable, Sendable {
  var seq: UInt64
  var timestampMs: UInt64
  var kind: MobileClientEventKind

  init(seq: UInt64, timestampMs: UInt64, kind: MobileClientEventKind) {
    self.seq = seq
    self.timestampMs = timestampMs
    self.kind = kind
  }
}

protocol MobileAuthBridge: AnyObject, Sendable {
  func currentAuthToken(serverId: String) throws -> String?
}

protocol MobileKekCustodyBridge: AnyObject, Sendable {
  func wrapKek(namespace: String, keyId: String, plaintextKek: Data) throws -> Data
  func unwrapKek(namespace: String, keyId: String, wrappedKek: Data) throws -> Data
  func deleteKek(namespace: String, keyId: String) throws
}

protocol MobilePasskeyBridge: AnyObject, Sendable {
  func createCredential(challenge: Data, rpId: String, userId: String) throws -> PasskeyRegistration
  func getAssertion(challenge: Data, rpId: String, allowCredentialIds: [Data]) throws -> PasskeyAssertion
}

protocol MobileEventListener: AnyObject, Sendable {
  func onClientEvent(event: MobileClientEvent)
}

typealias TodayEventHandler = @Sendable (RuntimeContract.Event) -> Void

enum RustE2eeCommand: String, Sendable {
  case syncLedger = "sync_ledger"
  case completePendingWipe = "complete_pending_wipe"
  case lock
  case unlock
}

protocol MobileLodyClientProtocol: AnyObject, Sendable {
  func start(
    authBridge: any MobileAuthBridge,
    kekCustody: (any MobileKekCustodyBridge)?,
    passkeyBridge: (any MobilePasskeyBridge)?,
    eventListener: any MobileEventListener
  ) throws
  func setActive(active: Bool) throws
  func setWorkspaceReadOnly(_ readOnly: Bool) throws
  func markLegacyTsE2eeWorkspace(workspaceId: String) throws
  func suspend(drainTimeoutMs: UInt64) throws
  func resume() throws
  func trimMemory(maxRooms: UInt32, maxBytes: UInt64) throws -> UInt64
  func stop() throws
  func e2eeAttachmentToken(workspaceId: String) throws -> String
  func refreshE2eeAttachmentToken(workspaceId: String, forceRefresh: Bool) throws -> String
  func exportNotificationKeys(workspaceId: String, count: UInt32?) throws -> [(epoch: UInt32, key: Data)]
  func executeJson(commandJson: String) throws -> String
  func runtimeCall(method: String, paramsJson: String) throws -> String
  func status() -> MobileClientStatus
  func isActive() -> Bool
  func verifyPlaintextWorkspace(workspaceId: String) throws
  func setTodayEventListener(listener: TodayEventHandler?)
  func todayListDates(_ params: RuntimeContract.TodayListDatesParams) throws -> RuntimeContract.TodayListDatesResult
  func todayOpenPage(_ params: RuntimeContract.TodayOpenPageParams) throws -> RuntimeContract.TodayPageSnapshotPayload
  func todayClosePage(_ params: RuntimeContract.TodayClosePageParams) throws
  func todayCloseAll() throws
  func todayGetSubtree(_ params: RuntimeContract.TodayGetSubtreeParams) throws -> RuntimeContract.TodaySubtreePayload
  func todayCommand(_ params: RuntimeContract.TodayCommandParams) throws -> RuntimeContract.TodayCommandResult
  func todayExtract(_ params: RuntimeContract.TodayExtractParams) throws -> RuntimeContract.TodayExtractResult
  func todayAppendSession(_ params: RuntimeContract.TodayAppendSessionParams) throws -> RuntimeContract.TodayAppendSessionResult
  func todayResolveImage(_ params: RuntimeContract.TodayResolveImageParams) throws -> RuntimeContract.TodayResolveImageResult
}

extension MobileLodyClientProtocol {
  func todayResolveImage(_ params: RuntimeContract.TodayResolveImageParams) throws -> RuntimeContract.TodayResolveImageResult {
    throw MobileClientError.failed(code: "unavailable", message: "Today image resolution is unavailable")
  }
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
    throw MobileClientError.failed(code: "capability_unavailable", message: "Rust runtime is not linked")
    #endif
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

  func setWorkspaceReadOnly(_ readOnly: Bool) throws {
    try mapThrow { try client.setWorkspaceReadOnly(readOnly: readOnly) }
  }

  func markLegacyTsE2eeWorkspace(workspaceId: String) throws {
    try mapThrow { try client.markLegacyTsE2eeWorkspace(workspaceId: workspaceId) }
  }

  func suspend(drainTimeoutMs: UInt64) throws {
    try mapThrow { try client.suspend(drainTimeoutMs: drainTimeoutMs) }
  }

  func resume() throws {
    try mapThrow { try client.resume() }
  }

  func trimMemory(maxRooms: UInt32, maxBytes: UInt64) throws -> UInt64 {
    try mapThrow { try client.trimMemory(maxRooms: maxRooms, maxBytes: maxBytes).evictedRooms }
  }

  func stop() throws {
    try mapThrow { try client.stop() }
  }

  func runtimeCall(method: String, paramsJson: String) throws -> String {
    try mapThrow { try client.runtimeCall(method: method, paramsJson: paramsJson) }
  }

  func e2eeAttachmentToken(workspaceId: String) throws -> String {
    try mapThrow { try client.e2eeAttachmentToken(workspaceId: workspaceId) }
  }

  func refreshE2eeAttachmentToken(workspaceId: String, forceRefresh: Bool) throws -> String {
    try mapThrow { try client.refreshE2eeAttachmentToken(workspaceId: workspaceId, forceRefresh: forceRefresh) }
  }

  func exportNotificationKeys(workspaceId: String, count: UInt32?) throws -> [(epoch: UInt32, key: Data)] {
    try mapThrow {
      try client.exportNotificationKeys(workspaceId: workspaceId, count: count).map { item in
        guard let bytes = SealedNotification.hexBytes(item.subkeyHex), bytes.count == 32 else {
          throw MobileClientError.failed(code: "invalid_notification_key", message: "Invalid notification key")
        }
        return (item.epoch, Data(bytes))
      }
    }
  }

  func executeJson(commandJson: String) throws -> String {
    try mapThrow { try client.executeJson(commandJson: commandJson) }
  }

  func status() -> MobileClientStatus {
    Self.mapStatus(client.status())
  }

  func isActive() -> Bool { client.isActive() }

  func verifyPlaintextWorkspace(workspaceId: String) throws {
    try mapThrow { try client.verifyPlaintextWorkspace(workspaceId: workspaceId) }
  }

  func setTodayEventListener(listener: TodayEventHandler?) {
    client.setTodayEventListener(listener: listener.map(TodayEventListenerAdapter.init))
  }

  func todayListDates(_ params: RuntimeContract.TodayListDatesParams) throws -> RuntimeContract.TodayListDatesResult {
    try mapThrow {
      try client.todayListDates(workspaceId: params.workspaceId, userId: params.userId).toContract()
    }
  }

  func todayOpenPage(_ params: RuntimeContract.TodayOpenPageParams) throws -> RuntimeContract.TodayPageSnapshotPayload {
    try mapThrow {
      try client.todayOpenPage(
        workspaceId: params.workspaceId,
        userId: params.userId,
        date: params.date,
        cachedSnapshotBase64: params.cachedSnapshotBase64
      ).toContract()
    }
  }

  func todayClosePage(_ params: RuntimeContract.TodayClosePageParams) throws {
    try mapThrow {
      try client.todayClosePage(
        workspaceId: params.workspaceId,
        userId: params.userId,
        date: params.date
      )
    }
  }

  func todayCloseAll() throws {
    try mapThrow {
      try client.todayCloseAll()
    }
  }

  func todayGetSubtree(_ params: RuntimeContract.TodayGetSubtreeParams) throws -> RuntimeContract.TodaySubtreePayload {
    try mapThrow {
      try client.todayGetSubtree(
        workspaceId: params.workspaceId,
        userId: params.userId,
        date: params.date,
        rootId: params.rootId
      ).toContract()
    }
  }

  func todayCommand(_ params: RuntimeContract.TodayCommandParams) throws -> RuntimeContract.TodayCommandResult {
    try mapThrow {
      try client.todayCommand(
        workspaceId: params.workspaceId,
        userId: params.userId,
        date: params.date,
        command: .fromContract(params.command)
      ).toContract()
    }
  }

  func todayExtract(_ params: RuntimeContract.TodayExtractParams) throws -> RuntimeContract.TodayExtractResult {
    try mapThrow {
      try client.todayExtract(
        workspaceId: params.workspaceId,
        userId: params.userId,
        date: params.date,
        ids: params.ids,
        includeAncestors: params.includeAncestors ?? false
      ).toContract()
    }
  }

  func todayAppendSession(_ params: RuntimeContract.TodayAppendSessionParams) throws -> RuntimeContract.TodayAppendSessionResult {
    try mapThrow {
      try client.todayAppendSession(
        workspaceId: params.workspaceId,
        userId: params.userId,
        date: params.date,
        sessionId: params.sessionId,
        cachedSnapshotBase64: params.cachedSnapshotBase64
      ).toContract()
    }
  }

  func todayResolveImage(_ params: RuntimeContract.TodayResolveImageParams) throws -> RuntimeContract.TodayResolveImageResult {
    try mapThrow {
      let path = try client.todayResolveImage(
        workspaceId: params.workspaceId,
        userId: params.userId,
        date: params.date,
        nodeId: params.nodeId
      )
      return RuntimeContract.TodayResolveImageResult(path: path)
    }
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
      if case .pendingWipe = state {
        kind = .e2ee(state: state.runtimeEvent, pendingWipe: true)
      } else {
        kind = .e2ee(state: state.runtimeEvent)
      }
    case .status(let status):
      kind = .status(status: mapStatus(status))
    }
    return MobileClientEvent(seq: event.seq, timestampMs: event.timestampMs, kind: kind)
  }

  private static func rethrowToUniffi<T>(_ body: () throws -> T) throws -> T {
    do { return try body() }
    catch MobileClientError.failed(let code, let message) {
      throw LodyMobileUniffi.MobileClientError.Failed(code: code, message: message)
    }
  }

  private final class AuthAdapter: LodyMobileUniffi.MobileAuthBridge, @unchecked Sendable {
    private let inner: any MobileAuthBridge
    init(_ inner: any MobileAuthBridge) { self.inner = inner }
    func currentAuthToken(serverId: String) throws -> String? {
      try rethrowToUniffi { try inner.currentAuthToken(serverId: serverId) }
    }
  }

  private final class KekAdapter: LodyMobileUniffi.MobileKekCustodyBridge, @unchecked Sendable {
    private let inner: any MobileKekCustodyBridge
    init(_ inner: any MobileKekCustodyBridge) { self.inner = inner }
    func wrapKek(namespace: String, keyId: String, plaintextKek: Data) throws -> Data {
      try rethrowToUniffi { try inner.wrapKek(namespace: namespace, keyId: keyId, plaintextKek: plaintextKek) }
    }
    func unwrapKek(namespace: String, keyId: String, wrappedKek: Data) throws -> Data {
      try rethrowToUniffi { try inner.unwrapKek(namespace: namespace, keyId: keyId, wrappedKek: wrappedKek) }
    }
    func deleteKek(namespace: String, keyId: String) throws {
      try rethrowToUniffi { try inner.deleteKek(namespace: namespace, keyId: keyId) }
    }
  }

  private final class PasskeyAdapter: LodyMobileUniffi.MobilePasskeyBridge, @unchecked Sendable {
    private let inner: any MobilePasskeyBridge
    init(_ inner: any MobilePasskeyBridge) { self.inner = inner }
    func createCredential(challenge: Data, rpId: String, userId: String) throws -> MobilePasskeyRegistrationOutcome {
      let result = try rethrowToUniffi { try inner.createCredential(challenge: challenge, rpId: rpId, userId: userId) }
      return .init(
        credentialId: result.id, userVerified: result.userVerified, prfEnabled: result.prfEnabled,
        prfOutput: nil, attestationObject: result.attestation, clientDataJson: result.clientData
      )
    }

    func getAssertion(challenge: Data, rpId: String, allowCredentialIds: [Data]) throws -> MobilePasskeyAssertionOutcome {
      let result = try rethrowToUniffi {
        try inner.getAssertion(challenge: challenge, rpId: rpId, allowCredentialIds: allowCredentialIds)
      }
      return .init(
        credentialId: result.id, userVerified: result.userVerified, prfEnabled: result.prfOutput != nil,
        prfOutput: result.prfOutput, authenticatorData: result.authenticatorData,
        clientDataJson: result.clientData, signature: result.signature
      )
    }
  }

  private final class ListenerAdapter: LodyMobileUniffi.MobileEventListener, @unchecked Sendable {
    private let inner: any MobileEventListener
    init(_ inner: any MobileEventListener) { self.inner = inner }
    func onClientEvent(event: LodyMobileUniffi.MobileClientEvent) {
      inner.onClientEvent(event: UniffiMobileLodyClientAdapter.mapEvent(event))
    }
  }

  private final class TodayEventListenerAdapter: LodyMobileUniffi.MobileTodayEventListener, @unchecked Sendable {
    private let handler: TodayEventHandler
    init(_ handler: @escaping TodayEventHandler) { self.handler = handler }

    func onTodayEvent(event: LodyMobileUniffi.MobileTodayEvent) {
      switch event {
      case .todayPageUpdated(let page):
        handler(.todayPageUpdated(page.toContract()))
      case .todayDatesChanged(let change):
        handler(.todayDatesChanged(change.toContract()))
      }
    }
  }
}

extension LodyMobileUniffi.MobileE2eeState {
  var runtimeEvent: RuntimeContract.E2eeStateEvent {
    switch self {
    case .plaintext(let id):
      return .init(workspaceId: id, state: .plaintext)
    case .locked(let id, let genesis):
      return .init(workspaceId: id, state: .locked, genesisHash: genesis)
    case .unlocked(let id, let genesis, let epoch, _, _, _):
      return .init(workspaceId: id, state: .unlocked, genesisHash: genesis, epoch: epoch.map(Int.init))
    case .awaitingApproval(let id, let channel):
      return .init(workspaceId: id, state: .awaitingApproval, reason: channel)
    case .awaitingKeys(let id, let epoch):
      return .init(workspaceId: id, state: .awaitingKeys, epoch: epoch.map(Int.init))
    case .sealingHeld(let id, let epoch):
      return .init(workspaceId: id, state: .locked, epoch: epoch.map(Int.init), reason: "sealing_held")
    case .pendingWipe(let id, let reason), .wiped(let id, let reason):
      return .init(workspaceId: id, state: .revoked, reason: reason)
    case .upgradeRequired(let id, let reason):
      return .init(workspaceId: id, state: .upgradeRequired, reason: reason)
    case .localDataIncompatible(let id, let reason):
      return .init(workspaceId: id, state: .error, reason: reason, requiresRecovery: true)
    }
  }
}

private extension LodyMobileUniffi.MobileTodayMention {
  func toContract() -> RuntimeContract.TodayMention {
    .init(start: Int(start), kind: kind, id: id)
  }

  static func fromContract(_ value: RuntimeContract.TodayMention) -> MobileTodayMention {
    .init(start: UInt32(clamping: value.start), kind: value.kind, id: value.id)
  }
}

private extension LodyMobileUniffi.MobileTodayNodeKind {
  func toContract() -> RuntimeContract.TodayNodeKind {
    switch self {
    case .text: return .text
    case .code: return .code
    case .table: return .table
    }
  }
}

private extension LodyMobileUniffi.MobileTodayImageTransport {
  func toContract() -> RuntimeContract.TodayImageTransport {
    switch self {
    case .cloud: return .cloud
    case .local: return .local
    }
  }
}

private extension LodyMobileUniffi.MobileTodayTableAlign {
  func toContract() -> RuntimeContract.TodayTableAlign {
    switch self {
    case .left: return .left
    case .center: return .center
    case .right: return .right
    }
  }
}

private extension LodyMobileUniffi.MobileTodayTable {
  func toContract() -> RuntimeContract.TodayTable {
    .init(
      header: header,
      align: align.map { $0?.toContract() },
      rows: rows
    )
  }
}

private extension LodyMobileUniffi.MobileTodayImage {
  func toContract() -> RuntimeContract.TodayImage {
    .init(
      assetId: assetId,
      transport: transport.toContract(),
      machineId: machineId,
      mime: mime,
      bytes: Int(clamping: bytes),
      width: Int(clamping: width),
      height: Int(clamping: height),
      displayWidth: displayWidth,
      displayHeight: displayHeight,
      alt: alt,
      encrypted: encrypted,
      thumbhash: thumbhash
    )
  }
}

private extension LodyMobileUniffi.MobileTodayRow {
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
      todo: mappedTodo,
      kind: kind.toContract(),
      lang: lang,
      table: table?.toContract(),
      image: image?.toContract()
    )
  }
}

private extension LodyMobileUniffi.MobileTodaySyncState {
  func toContract() -> RuntimeContract.TodaySyncState {
    switch self {
    case .idle: return .idle
    case .syncing: return .syncing
    case .live: return .live
    case .offline: return .offline
    }
  }
}

private extension LodyMobileUniffi.MobileTodayFocusIntent {
  func toContract() -> RuntimeContract.TodayFocusIntent {
    switch self {
    case .caret(let nodeId, let offset, let toEnd):
      return .caret(.init(nodeId: nodeId, offset: offset.map { Int($0) }, toEnd: toEnd))
    case .blockSelect(let nodeIds):
      return .blockSelect(.init(nodeIds: nodeIds))
    }
  }
}

private extension LodyMobileUniffi.MobileTodayPageSnapshotPayload {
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
      revision: Int(clamping: revision),
      focusIntent: focusIntent?.toContract(),
      snapshotBase64: snapshotBase64
    )
  }
}

private extension LodyMobileUniffi.MobileTodaySubtreePayload {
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
      revision: Int(clamping: revision)
    )
  }
}

private extension LodyMobileUniffi.MobileTodayListDatesResult {
  func toContract() -> RuntimeContract.TodayListDatesResult {
    .init(workspaceId: workspaceId, userId: userId, dates: dates)
  }
}

private extension LodyMobileUniffi.MobileTodayDatesChangedEvent {
  func toContract() -> RuntimeContract.TodayDatesChangedEvent {
    .init(workspaceId: workspaceId, userId: userId, dates: dates)
  }
}

private extension LodyMobileUniffi.MobileTodayExtractResult {
  func toContract() -> RuntimeContract.TodayExtractResult {
    .init(fragmentsJson: fragmentsJson, markdown: markdown, markdownWithAncestors: markdownWithAncestors)
  }
}

private extension LodyMobileUniffi.MobileTodayAppendSessionResult {
  func toContract() -> RuntimeContract.TodayAppendSessionResult {
    .init(nodeId: nodeId, snapshotBase64: snapshotBase64)
  }
}

private extension LodyMobileUniffi.MobileTodayCommandResult {
  func toContract() -> RuntimeContract.TodayCommandResult {
    .init(changed: changed, page: page.toContract(), otherPage: otherPage?.toContract())
  }
}

private extension LodyMobileUniffi.MobileTodayPasteKind {
  static func fromContract(_ value: RuntimeContract.TodayPasteKind) -> MobileTodayPasteKind {
    switch value {
    case .pageStart: return .pageStart
    case .pageEnd: return .pageEnd
    case .after: return .after
    case .text: return .text
    }
  }
}

private extension LodyMobileUniffi.MobileTodayCommand {
  static func fromContract(_ cmd: RuntimeContract.TodayCommand) -> MobileTodayCommand {
    switch cmd {
    case .setSelection(let v):
      return .setSelection(
        nodeId: v.nodeId,
        anchor: v.anchor.map { UInt32(clamping: $0) },
        focus: v.focus.map { UInt32(clamping: $0) },
        blockSelect: v.blockSelect
      )
    case .editText(let v):
      return .editText(
        nodeId: v.nodeId,
        text: v.text,
        mentions: v.mentions.map(MobileTodayMention.fromContract),
        caretOffset: v.caretOffset.map { UInt32(clamping: $0) }
      )
    case .insertFirst(let v):
      return .insertFirst(text: v.text, parentId: v.parentId)
    case .split(let v):
      return .split(nodeId: v.nodeId, offset: UInt32(clamping: v.offset), intoChildren: v.intoChildren)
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
      return .moveTo(ids: v.ids, parentId: v.parentId, index: UInt32(clamping: v.index))
    case .moveAcross(let v):
      return .moveAcross(
        ids: v.ids,
        targetDate: v.targetDate,
        parentId: v.parentId,
        index: v.index.map { UInt32(clamping: $0) },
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
        offset: UInt32(clamping: v.offset),
        deleteCount: UInt32(clamping: v.deleteCount),
        kind: v.kind,
        id: v.id
      )
    case .insertMentionNode(let v):
      return .insertMentionNode(parentId: v.parentId, index: UInt32(clamping: v.index), kind: v.kind, id: v.id)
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
        offset: v.offset.map { UInt32(clamping: $0) },
        text: v.text
      )
    case .pasteFragments(let v):
      return .pasteFragments(
        positionKind: .fromContract(v.positionKind),
        nodeId: v.nodeId,
        offset: v.offset.map { UInt32(clamping: $0) },
        fragmentsJson: v.fragmentsJson
      )
    case .undo:
      return .undo
    case .redo:
      return .redo
    }
  }
}
#endif
