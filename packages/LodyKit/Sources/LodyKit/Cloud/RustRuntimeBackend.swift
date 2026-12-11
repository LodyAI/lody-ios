import Foundation
import LodyCore

@MainActor
final class RustRuntimeBackend: DataRuntimeBackend {
  typealias ClientFactory = (MobileClientConfig) throws -> any MobileLodyClientProtocol

  let kind: DataRuntimeBackendKind = .rust
  let rustRepoURL: URL

  private let kekCustody: KeychainKekCustody
  private let modePins: WorkspaceModePins
  private let clientFactory: ClientFactory
  private let authTokenProvider: @Sendable (String) throws -> String?
  private let onStatePublish: (_ state: String, _ reason: String, _ catalog: String?) -> Void
  private let onE2eeState: (_ event: MobileE2eeState) -> Void

  private var client: (any MobileLodyClientProtocol)?
  private var authBridge: HostAuthBridge?
  private var kekBridge: HostKekCustodyBridge?
  private var passkeyBridge: HostPasskeyBridge?
  private var eventListener: HostEventListener?

  private(set) var workspace: String?
  private(set) var owner = ""
  private(set) var userId = ""
  private(set) var generation = 0
  private(set) var phase = "stopped"
  private(set) var reason = ""
  private(set) var lastLockReason: E2EELockReason?
  private(set) var lockCallCount = 0
  private(set) var suspendCallCount = 0
  private(set) var resumeCallCount = 0
  private(set) var trimMemoryCallCount = 0
  private(set) var lastSuspendDrainTimeoutMs: UInt64?

  init(
    rustRepoURL: URL = StorageProtection.rustRepoDirectory(),
    kekCustody: KeychainKekCustody = .shared,
    modePins: WorkspaceModePins = .shared,
    clientFactory: @escaping ClientFactory = { try MobileLodyClientFactory.makeClient(config: $0) },
    authTokenProvider: @escaping @Sendable (String) throws -> String? = { _ in try AuthKeychain.read() },
    onStatePublish: @escaping (_ state: String, _ reason: String, _ catalog: String?) -> Void = { _, _, _ in },
    onE2eeState: @escaping (_ event: MobileE2eeState) -> Void = { _ in }
  ) {
    self.rustRepoURL = rustRepoURL
    self.kekCustody = kekCustody
    self.modePins = modePins
    self.clientFactory = clientFactory
    self.authTokenProvider = authTokenProvider
    self.onStatePublish = onStatePublish
    self.onE2eeState = onE2eeState
  }

  func start(workspace: String, owner: String, userId: String, genesisHash: String?) {
    _ = genesisHash
    guard modePins.allowsRuntime(workspace) else {
      stop(owner: nil)
      return
    }
    if client != nil {
      try? client?.stop()
      client = nil
    }
    do {
      try StorageProtection.ensureProtectedDirectory(at: rustRepoURL)
    } catch {
      publish("failed", reason: "rust_storage_unavailable")
      return
    }

    generation &+= 1
    self.workspace = workspace
    self.owner = owner
    self.userId = userId

    let config = MobileClientConfig(
      serverId: "",
      baseDataDir: rustRepoURL.path,
      initialWorkspaceId: workspace,
      readOnlyOffline: WorkspaceMembers.readOnly(userId: userId, workspaceId: workspace) == true
    )
    do {
      let nextClient = try clientFactory(config)
      let auth = HostAuthBridge(tokenProvider: authTokenProvider)
      let kek = HostKekCustodyBridge(accountId: userId, custody: kekCustody)
      let passkey = HostPasskeyBridge()
      let listener = HostEventListener { [weak self] event in
        Task { @MainActor [weak self] in
          self?.handleClientEvent(event)
        }
      }
      try nextClient.start(
        authBridge: auth,
        kekCustody: kek,
        passkeyBridge: passkey,
        eventListener: listener
      )
      if modePins.allowsPlaintextOnlyFeature(workspace) {
        try? nextClient.verifyPlaintextWorkspace(workspaceId: workspace)
      }
      self.authBridge = auth
      self.kekBridge = kek
      self.passkeyBridge = passkey
      self.eventListener = listener
      self.client = nextClient
      publish("starting", reason: "rust_start")
    } catch {
      publish("failed", reason: "rust_start_failed")
    }
  }

  func stop(owner: String?) {
    if let owner, self.owner != owner { return }
    try? client?.stop()
    client = nil
    authBridge = nil
    kekBridge = nil
    passkeyBridge = nil
    eventListener = nil
    workspace = nil
    userId = ""
    publish("stopped", reason: "unsubscribe")
  }

  func setActive(_ active: Bool) {
    try? client?.setActive(active: active)
  }

  /// D3 = 3A: Background/screen-lock only suspends and preserves in-memory E2EE keys.
  func suspend(drainTimeoutMs: UInt64) {
    guard client != nil else { return }
    suspendCallCount += 1
    lastSuspendDrainTimeoutMs = drainTimeoutMs
    try? client?.suspend(drainTimeoutMs: drainTimeoutMs)
    publish("background", reason: "suspended")
  }

  func resume() {
    guard client != nil else { return }
    resumeCallCount += 1
    try? client?.resume()
    publish("live", reason: "rust_resume")
  }

  func trimMemory() {
    guard client != nil else { return }
    trimMemoryCallCount += 1
    try? client?.trimMemory()
  }

  /// D3 = 3A: Only called on logout, account switch, device revocation, member removal, or explicit user lock.
  /// Never calls `KeychainKekCustody.deleteKek`.
  func lockE2EE(reason: E2EELockReason) {
    lastLockReason = reason
    lockCallCount += 1
    if let client {
      let command = """
      {"schemaVersion":1,"command":{"domain":"e2ee","action":"lock","payload":{"reason":"\(reason.rawValue)"}}}
      """
      _ = try? client.executeJson(commandJson: command)
    }
    kekCustody.clearMemoryCache()
    DiagnosticsStore.shared.record("e2ee", "runtime_locked", fields: ["reason": reason.rawValue])
  }

  func recoverIfRestartLimitReached() {}

  func reconnectSession(_ id: String, recoverRestartLimit: Bool) {
    _ = recoverRestartLimit
    openSession(id)
  }

  func openSession(_ id: String) {
    guard let client, let workspace, !id.isEmpty else { return }
    let command = """
    {"schemaVersion":1,"command":{"domain":"session","action":"open","workspaceId":"\(escapeJSON(workspace))","payload":{"sessionId":"\(escapeJSON(id))"}}}
    """
    _ = try? client.executeJson(commandJson: command)
  }

  func loadOlderSession(_ id: String) {
    guard let client, let workspace, !id.isEmpty else { return }
    let command = """
    {"schemaVersion":1,"command":{"domain":"session","action":"load_older","workspaceId":"\(escapeJSON(workspace))","payload":{"sessionId":"\(escapeJSON(id))"}}}
    """
    _ = try? client.executeJson(commandJson: command)
  }

  func closeSession(_ id: String) {
    guard let client, let workspace, !id.isEmpty else { return }
    let command = """
    {"schemaVersion":1,"command":{"domain":"session","action":"close","workspaceId":"\(escapeJSON(workspace))","payload":{"sessionId":"\(escapeJSON(id))"}}}
    """
    _ = try? client.executeJson(commandJson: command)
  }

  func ensureSession(_ id: String) async throws {
    guard let client, let workspace, !id.isEmpty, modePins.allowsRuntime(workspace) else {
      throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
    }
    let command = """
    {"schemaVersion":1,"command":{"domain":"session","action":"ensure","workspaceId":"\(escapeJSON(workspace))","payload":{"sessionId":"\(escapeJSON(id))"}}}
    """
    _ = try client.executeJson(commandJson: command)
  }

  func status() -> [String: any Sendable] {
    [
      "backend": kind.rawValue,
      "owner": owner,
      "generation": generation,
      "state": phase,
      "reason": reason,
      "rustActive": client?.isActive() ?? false,
    ]
  }

  // MARK: - Private

  private func publish(_ state: String, reason: String, catalog: String? = nil) {
    self.phase = state
    self.reason = reason
    onStatePublish(state, reason, catalog)
  }

  private func handleClientEvent(_ event: MobileClientEvent) {
    switch event.kind {
    case .status(let status):
      switch status {
      case .stopped:
        publish("stopped", reason: "rust_stopped")
      case .starting:
        publish("starting", reason: "rust_starting")
      case .ready:
        publish("live", reason: "rust_ready")
      case .suspended:
        publish("background", reason: "rust_suspended")
      case .degraded(let reason):
        publish("offline", reason: reason)
      }
    case .e2ee(let state):
      onE2eeState(state)
    case .catalog, .session:
      break
    }
  }

  private func escapeJSON(_ value: String) -> String {
    guard let data = try? JSONEncoder().encode(value),
          let encoded = String(data: data, encoding: .utf8),
          encoded.count >= 2 else {
      return ""
    }
    return String(encoded.dropFirst().dropLast())
  }
}

// MARK: - UniFFI Host Bridges

private final class HostAuthBridge: MobileAuthBridge, @unchecked Sendable {
  private let tokenProvider: @Sendable (String) throws -> String?

  init(tokenProvider: @escaping @Sendable (String) throws -> String?) {
    self.tokenProvider = tokenProvider
  }

  func currentAuthToken(serverId: String) throws -> String? {
    do {
      return try tokenProvider(serverId)
    } catch {
      throw MobileClientError.failed(code: "unauthorized", message: error.localizedDescription)
    }
  }
}

final class HostKekCustodyBridge: MobileKekCustodyBridge, @unchecked Sendable {
  private let accountId: String
  private let custody: KeychainKekCustody

  init(accountId: String, custody: KeychainKekCustody = .shared) {
    self.accountId = accountId
    self.custody = custody
  }

  func wrapKek(namespace: String, keyId: String, plaintextKek: Data) throws -> Data {
    let aad = Self.makeAAD(namespace: namespace, keyId: keyId)
    do {
      switch try custody.status(accountId: accountId) {
      case .missing:
        try custody.ensureKek(accountId: accountId)
      case .present:
        break
      case .installationMismatch:
        throw KeychainKekCustody.CustodyError.installationMismatch
      case .lockedBeforeFirstUnlock:
        throw KeychainKekCustody.CustodyError.lockedBeforeFirstUnlock
      }
      return try custody.wrap(accountId: accountId, aad: aad, plaintext: plaintextKek)
    } catch let error as KeychainKekCustody.CustodyError {
      throw Self.mapError(error)
    }
  }

  func unwrapKek(namespace: String, keyId: String, wrappedKek: Data) throws -> Data {
    let aad = Self.makeAAD(namespace: namespace, keyId: keyId)
    do {
      return try custody.unwrap(accountId: accountId, aad: aad, wrapped: wrappedKek)
    } catch let error as KeychainKekCustody.CustodyError {
      throw Self.mapError(error)
    }
  }

  func deleteKek(namespace: String, keyId: String) throws {
    _ = namespace
    _ = keyId
    do {
      try custody.deleteKek(accountId: accountId)
    } catch let error as KeychainKekCustody.CustodyError {
      throw Self.mapError(error)
    }
  }

  private static func makeAAD(namespace: String, keyId: String) -> Data {
    Data("lody-mobile-custody/v1\0\(namespace)\0\(keyId)".utf8)
  }

  private static func mapError(_ error: KeychainKekCustody.CustodyError) -> MobileClientError {
    MobileClientError.failed(code: error.code, message: error.code)
  }
}

private final class HostPasskeyBridge: MobilePasskeyBridge, @unchecked Sendable {
  func createCredential(challenge: Data, rpId: String, userId: String) throws -> Data {
    guard E2EEPasskey.supportsPRF(osVersion: ProcessInfo.processInfo.operatingSystemVersion) else {
      throw MobileClientError.failed(
        code: "capability_unavailable",
        message: "e2ee_recovery_prf-unavailable"
      )
    }
    guard rpId == E2EEPasskey.allowedRpId else {
      throw MobileClientError.failed(code: "invalid_input", message: "e2ee_passkey_invalid_rp")
    }
    _ = challenge
    _ = userId
    throw MobileClientError.failed(
      code: "capability_unavailable",
      message: "passkey_bridge_not_wired"
    )
  }

  func getAssertion(challenge: Data, rpId: String, allowCredentialIds: [Data]) throws -> Data {
    guard E2EEPasskey.supportsPRF(osVersion: ProcessInfo.processInfo.operatingSystemVersion) else {
      throw MobileClientError.failed(
        code: "capability_unavailable",
        message: "e2ee_recovery_prf-unavailable"
      )
    }
    guard rpId == E2EEPasskey.allowedRpId else {
      throw MobileClientError.failed(code: "invalid_input", message: "e2ee_passkey_invalid_rp")
    }
    _ = challenge
    _ = allowCredentialIds
    throw MobileClientError.failed(
      code: "capability_unavailable",
      message: "passkey_bridge_not_wired"
    )
  }
}

private final class HostEventListener: MobileEventListener, @unchecked Sendable {
  private let lock = NSLock()
  private var lastSeq: UInt64 = 0
  private let handler: @Sendable (MobileClientEvent) -> Void

  init(handler: @escaping @Sendable (MobileClientEvent) -> Void) {
    self.handler = handler
  }

  func onClientEvent(event: MobileClientEvent) {
    let accepted = lock.withLock { () -> Bool in
      guard event.seq > lastSeq else { return false }
      lastSeq = event.seq
      return true
    }
    guard accepted else { return }
    handler(event)
  }

  func onExternalDocUpdate(update: MobileExternalDocUpdate) {
    _ = update
  }
}
