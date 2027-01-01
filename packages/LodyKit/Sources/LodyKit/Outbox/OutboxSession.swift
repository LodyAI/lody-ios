import Foundation
import LodyCore

extension OutboxPersistence {
  static let local = stored(in: .shared)

  static func stored(in store: LocalStore, diagnostics: DiagnosticsStore = .shared) -> OutboxPersistence {
    OutboxPersistence(
      trace: { record, stage in
        diagnostics.record("outbox", "transition", fields: [
          "session": DiagnosticsStore.correlation(record.sessionId),
          "turn": DiagnosticsStore.correlation(record.sendId), "outboxPhase": stage,
        ])
      },
      generation: { store.inputGeneration($0) },
      // Treating a locked workspace as empty would overwrite its unsent messages.
      read: { try await store.loadOutbox($0) },
      write: { key, change, generation, submitted in
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
          LocalStore.asyncInteractive {
            continuation.resume(with: Result {
              try store.commitOutbox(key, change, generation: generation, clearing: submitted)
            })
          }
        }
      })
  }
}

@MainActor
final class OutboxSession {
  static let shared = OutboxSession()
  nonisolated static let inflight = OutboxInflight()

  /// Plaintext workspaces are always admitted; `.e2ee` workspaces are admitted only when unlocked
  /// in `E2EESessionStore`; `.unknown` remains fail-closed.
  static func allowsSend(_ workspace: String) -> Bool {
    guard !workspace.isEmpty else { return false }
    switch WorkspaceModePins.shared.mode(workspace) {
    case .plaintext:
      return true
    case .e2ee:
      return E2EESessionStore.shared.isUnlocked(workspace)
    case .unknown:
      return false
    }
  }

  private weak var runtime: DataRuntime?
  private let stores = OutboxStores(persistence: .local, admit: {
    guard OutboxSession.allowsSend($0) else { throw WorkspaceContentError.blocked }
  }) { String(localized: "send.reason.awaitingConfirmation", bundle: .lody) }
  private lazy var dispatcher = OutboxDispatcher(services: services, inflight: Self.inflight) { String(localized: String.LocalizationValue($0), bundle: .lody) }
  private var scope = (user: "", workspace: "")
  private var inputs = OutboxDispatcher.Inputs()
  private var fixture: OutboxFixture?
  private var e2eeObserver: NSObjectProtocol?

  private init() {
    stores.onChange = { [weak self] store in self?.changed(store) }
    e2eeObserver = NotificationCenter.default.addObserver(
      forName: .lodyE2EESessionStoreDidChange,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, !self.scope.workspace.isEmpty else { return }
        CatalogSession.shared.outboxChanged()
        self.dispatcher.update(store: self.store(user: self.scope.user, workspace: self.scope.workspace), inputs: self.inputs)
      }
    }
  }

  func attach(_ runtime: DataRuntime) {
    self.runtime = runtime
  }

  func cacheTarget(runtime: DataRuntime, user: String, workspace: String) -> OutboxStore? {
    guard self.runtime === runtime else { return nil }
    return stores.existing(user: user, workspace: workspace)
  }

  func catalogChanged(
    _ snapshot: CatalogSnapshot,
    sessionWatermarks: [String: CatalogSessionWatermarks]
  ) {
    scope = (snapshot.userId, snapshot.workspaceId)
    inputs.userId = snapshot.userId
    inputs.connected = snapshot.connected && !snapshot.loading
    let presence = snapshot.presence
    inputs.presenceLive = presence.workspaceId == snapshot.workspaceId && presence.presence.state == .live
    inputs.onlineMachines = inputs.presenceLive ? Set(presence.presence.onlineMachineIds) : []
    inputs.sessionWatermarks = sessionWatermarks
    inputs.catalogRevision = snapshot.catalogRevision
    dispatcher.update(store: store(user: scope.user, workspace: scope.workspace), inputs: inputs)
  }

  func setForeground(_ id: String) {
    guard inputs.foregroundSessionId != id else { return }
    inputs.foregroundSessionId = id
    dispatcher.update(store: store(user: scope.user, workspace: scope.workspace), inputs: inputs)
  }

  func leaveForeground(_ id: String) {
    if inputs.foregroundSessionId == id { setForeground("") }
  }

  func serverCreated(_ sessionId: String) -> Bool { inputs.sessionWatermarks[sessionId] != nil }

  func outboxStore(user: String, workspace: String) -> OutboxStore? { store(user: user, workspace: workspace) }

  func pendingSessions(user: String, workspace: String, excluding serverIds: some Collection<String>) -> [OutboxValue] {
    guard let store = store(user: user, workspace: workspace) else { return [] }
    return store.snapshot.pendingSessions(excluding: serverIds)
  }

  func allowsDeletion(_ payload: String) -> Bool {
    guard let args = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any],
          let workspace = args["workspaceId"] as? String, let ids = args["sessionIds"] as? [String],
          workspace == scope.workspace, let store = store(user: scope.user, workspace: workspace),
          store.snapshot.ready else { return false }
    return !store.snapshot.records.contains { (!$0.awaitingTranscript || $0.needsHandoffRecovery) && ids.contains($0.sessionId) }
  }

  func put(user: String, workspace: String, json: String, submitted: OutboxDraft? = nil) -> Task<Void, Error> {
    guard Self.allowsSend(workspace) else { return Task { throw WorkspaceContentError.blocked } }
    guard let store = store(user: user, workspace: workspace) else { return Task { throw OutboxError.scopeExpired } }
    guard let record = OutboxRecord.decode(json), !record.sessionId.isEmpty else { return Task { throw OutboxError.invalidRecord } }
    return store.put(record, submitted: submitted)
  }

  func debugFixture(_ action: String) -> String {
    switch action {
    case "start":
      fixture?.stop()
      guard let store = store(user: OutboxFixture.user, workspace: OutboxFixture.workspace) else { return "{}" }
      fixture = OutboxFixture(store: store, alert: { Self.reportFailure($0, $1) }) {
        NotificationCenter.default.post(name: .lodyOutboxDidChange, object: store)
      }
    case "stop":
      fixture?.stop()
      fixture = nil
    default:
      fixture?.perform(action)
    }
    return fixture?.state ?? "{}"
  }

  private func store(user: String, workspace: String) -> OutboxStore? {
    guard WorkspaceModePins.shared.allowsRuntime(workspace) else { return nil }
    return stores.store(user: user, workspace: workspace)
  }

  private func changed(_ store: OutboxStore) {
    NotificationCenter.default.post(name: .lodyOutboxDidChange, object: store)
    if store.key == OutboxStores.key(user: scope.user, workspace: scope.workspace) {
      CatalogSession.shared.outboxChanged()
      dispatcher.schedule()
    }
    fixture?.changed(store)
  }

  var services: OutboxServices {
    OutboxServices(
      createSession: { [weak self] payload in
        guard let runtime = self?.runtime else { throw OutboxError.scopeExpired }
        return try await runtime.createSession(payload)
      },
      ensureSession: { [weak self] id in
        guard let runtime = self?.runtime else { throw OutboxError.scopeExpired }
        try await runtime.ensureSession(id)
      },
      sendSessionTurn: { [weak self] payload, uploaded in
        guard let runtime = self?.runtime else { throw OutboxError.scopeExpired }
        return try await runtime.sendTurn(payload, uploaded: uploaded)
      },
      reconcilePendingInput: { [weak self] request in
        guard let runtime = self?.runtime else { throw OutboxError.scopeExpired }
        return try await runtime.workspaceCall(RuntimeContract.Calls.RetryPendingInput.self) { _, _ in request }
      },
      probeBackgroundInput: { [weak self] request in
        guard let runtime = self?.runtime, runtime.sessionCallsReady,
              !runtime.quarantinedSessions.contains(request.sessionId) else { throw OutboxError.scopeExpired }
        guard runtime.backendKind == .webview else { return nil }
        return try await runtime.workspaceCall(RuntimeContract.Calls.RetryPendingInput.self) { _, _ in
          var probe = request
          probe.background = true
          return probe
        }
      },
      canAccess: { [weak self] store in
        guard let runtime = self?.runtime, let workspace = runtime.workspace else { return false }
        return store.key == OutboxStores.key(user: runtime.userId, workspace: workspace)
      },
      releaseReserve: { [weak self] id in self?.runtime?.releaseReserve(id) },
      releaseIdleReserve: { [weak self] id in
        guard let runtime = self?.runtime, runtime.externalReserveCounts[id] == nil,
              runtime.reservedSessions.contains(id) else { return }
        runtime.releaseReserve(id)
      },
      alert: Self.reportFailure)
  }

  private static func reportFailure(_ title: String, _ message: String) {
    LodyToastOverlay.shared.show(message: message.isEmpty ? title : message, kind: .error)
  }
}
