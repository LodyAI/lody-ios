import Foundation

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

  public init(
    serverId: String,
    baseDataDir: String,
    initialWorkspaceId: String? = nil,
    readOnlyOffline: Bool = false
  ) {
    self.serverId = serverId
    self.baseDataDir = baseDataDir
    self.initialWorkspaceId = initialWorkspaceId
    self.readOnlyOffline = readOnlyOffline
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
  func openExternalDoc(workspaceId: String, docId: String) throws -> MobileOpenedDoc
  func applyExternalDocUpdate(handleId: String, updateBytes: Data) throws
  func closeExternalDoc(handleId: String) throws
  func status() -> MobileClientStatus
  func isActive() -> Bool
  func serverId() -> String
  func officialCloudServerId() -> String
  func baseDataDir() -> String
  func verifyPlaintextWorkspace(workspaceId: String) throws
}

enum MobileLodyClientFactory {
  static func makeClient(config: MobileClientConfig) throws -> any MobileLodyClientProtocol {
    guard !config.baseDataDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw MobileClientError.failed(code: "invalid_input", message: "base_data_dir must not be empty")
    }
    #if canImport(LodyMobileUniffi)
    return try UniffiMobileLodyClientAdapter(config: config)
    #else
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
    let ffiConfig = LodyMobileUniffi.MobileClientConfig(
      serverId: config.serverId,
      baseDataDir: config.baseDataDir,
      initialWorkspaceId: config.initialWorkspaceId,
      readOnlyOffline: config.readOnlyOffline
    )
    do {
      self.client = try LodyMobileUniffi.createMobileLodyClient(config: ffiConfig)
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
}
#endif
