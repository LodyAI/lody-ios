import Foundation

struct SessionRuntimeEvent: Sendable {
  var generation = -1
  var state = ""
  var reason = ""
  var sessionId: String?
  var session: String?

  init(generation: Int = -1, state: String = "", reason: String = "", sessionId: String? = nil, session: String? = nil) {
    (self.generation, self.state, self.reason, self.sessionId, self.session) = (generation, state, reason, sessionId, session)
  }

  init(_ info: [AnyHashable: Any]) {
    self.init(
      generation: (info["generation"] as? NSNumber)?.intValue ?? -1,
      state: info["state"] as? String ?? "",
      reason: info["reason"] as? String ?? "",
      sessionId: info["sessionId"] as? String,
      session: info["session"] as? String
    )
  }
}

enum SessionComposerFeedState: Equatable, Sendable {
  case unloaded
  case loaded(json: String?, turnKey: String?)

  var isLoaded: Bool {
    if case .loaded = self { return true }
    return false
  }

  var json: String? {
    if case .loaded(let json, _) = self { return json }
    return nil
  }

  var turnKey: String? {
    if case .loaded(_, let turnKey) = self { return turnKey }
    return nil
  }
}

struct SessionFeedState: Equatable, Sendable {
  var status = "syncing"
  var liveStatus: SessionLiveStatus?
  var revision = -1
  var overflow = false
  var sendReady = false
  var controlReady = false
  var entriesJSON = "[]"
  var queuedMessages: [QueuedMessageItem] = []
  var billableTurnCount: Int?
  var historyHasMore = false
  var historyLoading = false
  var composer: SessionComposerFeedState = .unloaded
  var usageJSON: String?
  var preview: SessionBrowserPreview?
  var transcript = SessionTranscriptFacts()
  var isLiveUpdate = false

  var composerJSON: String? { composer.json }
  var composerTurnKey: String? { composer.turnKey }
  var composerLoaded: Bool { composer.isLoaded }
}

@MainActor
struct SessionFeedService {
  var watch: @MainActor (_ sessionId: String, _ receive: @escaping @MainActor (SessionRuntimeEvent) -> Void) -> @MainActor () -> Void
  var reconnect: @MainActor (_ sessionId: String, _ recoverRestartLimit: Bool) -> Void
  var cached: @Sendable (_ userId: String, _ workspaceId: String, _ sessionId: String) -> String?
  /// Whether the runtime still serves this conversation; it keeps one open at a time.
  var isOpen: @MainActor (_ sessionId: String) -> Bool = { _ in true }

  static let live = SessionFeedService(
    watch: { sessionId, receive in
      let observer = NotificationCenter.default.addObserver(forName: .lodyDataRuntimeEvent, object: nil, queue: .main) { note in
        let event = SessionRuntimeEvent(note.userInfo ?? [:])
        MainActor.assumeIsolated { receive(event) }
      }
      let runtime = DataRuntime.current
      runtime?.watchSession(sessionId)
      return {
        NotificationCenter.default.removeObserver(observer)
        runtime?.unwatchSession(sessionId)
      }
    },
    reconnect: { DataRuntime.current?.reconnectSession($0, recoverRestartLimit: $1) },
    cached: { userId, workspaceId, sessionId in
      guard let data = try? JSONSerialization.data(withJSONObject: [userId, workspaceId, sessionId], options: .withoutEscapingSlashes)
      else { return nil }
      return try? LocalStore.shared.read("session:" + String(decoding: data, as: UTF8.self))
    },
    isOpen: { sessionId in DataRuntime.current.map { $0.sessionId == sessionId } ?? true }
  )
}

@MainActor
final class SessionFeed {
  private(set) var state = SessionFeedState()
  var changed: (() -> Void)?
  private let service: SessionFeedService
  private let sessionId: String
  private let userId: String
  private let workspaceId: String
  private let reconnectScheduler: AutoRefreshScheduler
  private var autoReconnectActive = false
  private var lastStatusReason = ""
  private var cursor = (generation: -1, revision: -1)
  private var received = false
  private var awaitingSnapshot = true
  private var reportedStatus = ""
  private var unwatch: (@MainActor () -> Void)?
  private var starting = false
  private var token = 0
  /// Use `.default` so steady-state streaming parses do not pin P-cores while opening stays responsive.
  private static let parsing = DispatchQueue(label: "ai.lody.mobile.session-feed", qos: .default)

  init(
    sessionId: String,
    userId: String,
    workspaceId: String,
    service: SessionFeedService = .live,
    retrySleep: @escaping AutoRefreshSleep = AutoRefresh.defaultSleep
  ) {
    self.sessionId = sessionId
    self.userId = userId
    self.workspaceId = workspaceId
    self.service = service
    self.reconnectScheduler = AutoRefreshScheduler(policy: .connection, sleep: retrySleep)
  }

  var watching: Bool { unwatch != nil || starting }
  var generation: Int { cursor.generation }

  /// Automatic backoff reconnects run on `offline` and retryable `failed` states,
  /// never bypassing watchdog fencing (`restart_limit`, `protocol_mismatch`), `overflow`, or `stopped`.
  private var canScheduleAutoReconnect: Bool {
    guard unwatch != nil, autoReconnectActive, !state.overflow else { return false }
    if state.status == "offline" { return true }
    if state.status == "failed" {
      return lastStatusReason != "restart_limit" && lastStatusReason != "protocol_mismatch"
    }
    return false
  }

  /// Foreground resume or conversation revisit triggers one bounded recovery attempt when disconnected,
  /// including a single recovery from `restart_limit`, while fencing `overflow`, `protocol_mismatch`, and `unsubscribe`.
  private var canRecoverOnForeground: Bool {
    guard unwatch != nil, !state.overflow else { return false }
    if state.status == "offline" { return true }
    if state.status == "failed" {
      return lastStatusReason != "protocol_mismatch"
    }
    if state.status == "stopped" {
      return lastStatusReason != "unsubscribe"
    }
    return false
  }

  func start() {
    guard !watching, !userId.isEmpty, !workspaceId.isEmpty else { return }
    starting = true
    defer { starting = false }
    token += 1
    cursor = (-1, -1)
    received = false
    awaitingSnapshot = true
    lastStatusReason = ""
    reconnectScheduler.reset()
    state = SessionFeedState()
    changed?()
    guard starting else { return }
    let token = token
    let (cached, userId, workspaceId, sessionId) = (service.cached, userId, workspaceId, sessionId)
    LocalStore.queue.async {
      let saved = cached(userId, workspaceId, sessionId).flatMap(SessionEnvelope.prepare)
      DispatchQueue.main.async {
        MainActor.assumeIsolated { [weak self] in
          guard let self, self.token == token, !self.received, let saved, saved.version == 1 else { return }
          self.state.entriesJSON = saved.entriesJSON
          self.state.queuedMessages = saved.queuedMessages
          self.state.transcript = saved.transcript
          self.state.preview = saved.preview
          self.state.historyHasMore = saved.historyHasMore
          // Legacy conversational caches predating `composerJSON` stay `.unloaded` until a live
          // snapshot arrives so probed defaults never masquerade as the session's persisted settings.
          // Empty (non-conversational) cached sessions have no prior turns and resolve immediately.
          self.state.composer = (saved.composerJSON != nil || !saved.transcript.conversational)
            ? .loaded(json: saved.composerJSON, turnKey: saved.composerTurnKey)
            : .unloaded
          self.changed?()
        }
      }
    }
    let stop = service.watch(sessionId) { [weak self] event in self?.receive(event) }
    if starting {
      unwatch = stop
    } else {
      stop()
    }
  }

  func finish() {
    starting = false
    token += 1
    reconnectScheduler.reset()
    unwatch?()
    unwatch = nil
  }

  func setAutoReconnectActive(_ active: Bool) {
    autoReconnectActive = active
    if !active {
      reconnectScheduler.cancel()
      return
    }
    guard canRecoverOnForeground else { return }
    reconnectScheduler.rearm { [weak self] in
      self?.reconnect(recoverRestartLimit: true)
    }
  }

  /// Back on top of a page that had opened another conversation: reopen this one and keep the
  /// shown transcript until its live snapshot arrives.
  func resume() {
    guard unwatch != nil, !state.overflow, !service.isOpen(sessionId) else { return }
    // The runtime counts a reopened conversation's revisions from the start.
    cursor = (-1, -1)
    reconnect()
  }

  func reconnect(recoverRestartLimit: Bool = false) {
    guard unwatch != nil else { return }
    awaitingSnapshot = true
    state.sendReady = false
    state.controlReady = false
    changed?()
    service.reconnect(sessionId, recoverRestartLimit)
    syncAutoReconnect()
  }

  private func syncAutoReconnect() {
    if state.overflow || state.status == "live" {
      reconnectScheduler.reset()
      return
    }
    guard canScheduleAutoReconnect else {
      reconnectScheduler.cancel()
      return
    }
    reconnectScheduler.schedule { [weak self] in
      guard let self, self.canScheduleAutoReconnect else { return }
      self.reconnect(recoverRestartLimit: false)
    }
  }

  private func receive(_ event: SessionRuntimeEvent) {
    let token = token
    let generation = event.generation
    let session = event.sessionId == sessionId ? event.session : nil
    let phase = event.state
    let reason = event.reason
    // Parsing runs off the main thread; status-only events take the same queue to keep arrival order.
    Self.parsing.async {
      let envelope = session.map(SessionEnvelope.prepare)
      DispatchQueue.main.async {
        MainActor.assumeIsolated { [weak self] in
          guard let self, self.token == token else { return }
          if let envelope {
            self.lastStatusReason = reason
            self.apply(envelope, generation: generation)
            self.syncAutoReconnect()
          } else if ["starting", "background", "offline", "failed", "stopped"].contains(phase) {
            self.lastStatusReason = reason
            self.state.status = phase
            self.state.liveStatus = nil
            self.state.sendReady = false
            self.state.controlReady = false
            self.state.isLiveUpdate = false
            self.awaitingSnapshot = true
            self.changed?()
            self.syncAutoReconnect()
          }
          self.reportStatus()
        }
      }
    }
  }

  private func reportStatus() {
    guard state.status != reportedStatus else { return }
    reportedStatus = state.status
    DiagnosticsStore.shared.record("session-sync", "feed_status", fields: [
      "session": DiagnosticsStore.correlation(sessionId), "syncStatus": state.status,
    ])
  }

  private func apply(_ envelope: SessionEnvelope?, generation: Int) {
    guard let envelope else {
      state.status = "offline"
      state.liveStatus = nil
      state.sendReady = false
      state.controlReady = false
      state.isLiveUpdate = false
      awaitingSnapshot = true
      changed?()
      return
    }
    if envelope.overflow, envelope.version == 1 {
      state.overflow = true
      state.liveStatus = nil
      state.sendReady = false
      state.controlReady = false
      state.isLiveUpdate = false
      awaitingSnapshot = true
      changed?()
      return
    }
    guard envelope.accepted(generation: generation, after: cursor), let revision = envelope.revision else { return }
    let live = envelope.status == "live"
    let sendReady = envelope.sendReady ?? live
    let controlReady = envelope.controlReady ?? live
    let isLiveUpdate = live && !awaitingSnapshot && state.status == "live" && cursor.generation == generation
    cursor = (generation, revision)
    state.overflow = false
    if live || controlReady {
      received = true
      awaitingSnapshot = !live
      if live { lastStatusReason = "" }
      state = SessionFeedState(
        status: envelope.status, liveStatus: envelope.liveStatus, revision: revision, sendReady: sendReady, controlReady: controlReady,
        entriesJSON: envelope.entriesJSON, queuedMessages: envelope.queuedMessages,
        billableTurnCount: envelope.billableTurnCount, historyHasMore: envelope.historyHasMore,
        historyLoading: envelope.historyLoading,
        composer: .loaded(json: envelope.composerJSON, turnKey: envelope.composerTurnKey),
        usageJSON: envelope.usageJSON, preview: envelope.preview, transcript: envelope.transcript
      )
      state.isLiveUpdate = isLiveUpdate
    } else {
      state.isLiveUpdate = false
      awaitingSnapshot = true
      state.status = envelope.status
      state.liveStatus = envelope.liveStatus
      state.sendReady = false
      state.controlReady = false
    }
    changed?()
  }
}

extension Notification.Name {
  static let lodyDataRuntimeEvent = Notification.Name("LodyDataRuntimeEvent")
}
