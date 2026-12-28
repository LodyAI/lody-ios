import Foundation
import LodyCore
import UIKit

final class OutboxPublished: @unchecked Sendable {
  private let lock = NSLock()
  private var generation = 0
  private var values: [String: String] = [:]
  let inflight = OutboxInflight()

  func json(_ key: String, generation current: Int) -> String? {
    lock.withLock { generation == current ? values[key] : nil }
  }

  func set(_ key: String, _ json: String, generation current: Int) {
    lock.withLock {
      guard current >= generation else { return }
      if current > generation {
        values = [:]
        generation = current
      }
      values[key] = json
    }
  }
}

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
      generation: { store.generation },
      // Treating a locked workspace as empty would overwrite its unsent messages.
      read: { await store.readWhenUnlocked($0) },
      write: { key, value, generation, submitted in
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
          LocalStore.asyncInteractive {
            continuation.resume(with: Result {
              guard try store.commit(key, value, generation: generation, clearing: submitted) else { throw OutboxError.scopeExpired }
            })
          }
        }
      })
  }
}

@MainActor
final class OutboxSession {
  static let shared = OutboxSession()
  nonisolated static let published = OutboxPublished()
  private nonisolated static let empty = #"{"ready":true,"records":[]}"#
  private nonisolated static let loading = #"{"ready":false,"records":[]}"#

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

  var presenter: (() -> UIViewController?)?
  private weak var runtime: DataRuntime?
  private let stores = OutboxStores(persistence: .local, admit: {
    guard OutboxSession.allowsSend($0) else { throw WorkspaceContentError.blocked }
  }) { String(localized: "send.reason.awaitingConfirmation", bundle: .lody) }
  private lazy var dispatcher = OutboxDispatcher(services: services, inflight: Self.published.inflight) { String(localized: String.LocalizationValue($0), bundle: .lody) }
  private var scope = (user: "", workspace: "")
  private var inputs = OutboxDispatcher.Inputs()
  private var fixture: OutboxFixture?
  private var alertWindows: [UIWindow] = []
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

  nonisolated static func read(user: String, workspace: String) -> String {
    let key = OutboxStores.key(user: user, workspace: workspace)
    guard !key.isEmpty else { return empty }
    if let json = published.json(key, generation: LocalStore.shared.generation) { return json }
    DispatchQueue.main.async {
      MainActor.assumeIsolated { _ = OutboxSession.shared.store(user: user, workspace: workspace) }
    }
    return loading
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

  /// Delegates to `OutboxStore.existingRecord` so Share handoff waits for SQLite restore before deduplicating.
  func existingRecord(user: String, workspace: String, sessionId: String, sendId: String) async -> OutboxRecord? {
    guard let store = store(user: user, workspace: workspace) else { return nil }
    return await store.existingRecord(sessionId: sessionId, sendId: sendId)
  }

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
      fixture = OutboxFixture(store: store, alert: { [weak self] in self?.alert($0, $1) }) {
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
    guard let store = stores.store(user: user, workspace: workspace) else { return nil }
    if Self.published.json(store.key, generation: store.generation) == nil {
      Self.published.set(store.key, store.json, generation: store.generation)
    }
    return store
  }

  private func changed(_ store: OutboxStore) {
    Self.published.set(store.key, store.json, generation: store.generation)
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
      sendSessionTurn: { [weak self] payload in
        guard let runtime = self?.runtime else { throw OutboxError.scopeExpired }
        return try await runtime.sendTurn(payload)
      },
      reconcilePendingInput: { [weak self] request in
        guard let runtime = self?.runtime else { throw OutboxError.scopeExpired }
        let result = try await runtime.workspaceCall(RuntimeContract.Calls.RetryPendingInput.self) { _, _ in request }
        return result.state
      },
      probeBackgroundInput: { [weak self] request in
        guard let runtime = self?.runtime, runtime.sessionCallsReady,
              !runtime.quarantinedSessions.contains(request.sessionId) else { throw OutboxError.scopeExpired }
        guard runtime.backendKind == .webview else { return nil }
        let result = try await runtime.workspaceCall(RuntimeContract.Calls.RetryPendingInput.self) { _, _ in
          var probe = request
          probe.background = true
          return probe
        }
        return result.state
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
      alert: { [weak self] title, message in self?.alert(title, message) })
  }

  private func alert(_ title: String, _ message: String) {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    guard let scene = presenter?()?.view.window?.windowScene ?? scenes.first(where: { $0.activationState == .foregroundActive })
    else { return }
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    window.windowLevel = .alert
    window.backgroundColor = .clear
    window.rootViewController = UIViewController()
    window.rootViewController?.view.backgroundColor = .clear
    alertWindows.append(window)
    let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: String(localized: "common.ok", bundle: .lody), style: .default) { [weak self, weak window, weak previous] _ in
      window?.isHidden = true
      self?.alertWindows.removeAll { $0 === window }
      previous?.makeKey()
    })
    window.makeKeyAndVisible()
    window.rootViewController?.present(alert, animated: true)
  }
}
