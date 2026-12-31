import Foundation
import LodyCore

@MainActor
final class SessionSender {
  struct Inputs: Equatable {
    var userId = ""
    var connected = false
    var session: SessionItem?
    var context = OutboxForeground()
  }

  let sessionId: String
  var changed: (() -> Void)?
  var clearDraft: ((Int, String) -> Void)?
  var cacheHandoff: ((_ id: String, _ queued: Bool) -> Void)?
  var restoreDraft: ((Int) -> Void)?
  private let store: OutboxStore?
  private let dispatcher: OutboxDispatcher
  private let inflight: OutboxInflight
  private let now: @MainActor () -> Double
  private(set) var inputs = Inputs()
  private var observers: [NSObjectProtocol] = []
  private var clearToken = 0
  private var restoreToken = 0
  private var cleared = ""
  private var previous: OutboxRecord?
  private var progress: [String: OutboxValue] = [:]
  private var progressKey = ""

  init(
    sessionId: String,
    store: OutboxStore?,
    services: OutboxServices,
    inflight: OutboxInflight
  ) {
    self.sessionId = sessionId
    self.store = store
    self.inflight = inflight
    self.now = services.now
    dispatcher = OutboxDispatcher(services: services, inflight: inflight, foreground: sessionId) { String(localized: String.LocalizationValue($0), bundle: .lody) }
    previous = record
    dispatcher.settled = { [weak self] in self?.changed?() }
    observers = [
      NotificationCenter.default.addObserver(forName: .lodyOutboxDidChange, object: store, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.storeChanged() }
      },
      NotificationCenter.default.addObserver(forName: .lodyAttachmentUploadProgress, object: nil, queue: .main) { [weak self] note in
        let event = SessionUploadProgress(note.userInfo ?? [:])
        MainActor.assumeIsolated { self?.received(event) }
      },
    ]
  }

  isolated deinit {
    for observer in observers { NotificationCenter.default.removeObserver(observer) }
    dispatcher.update(store: nil, inputs: .init())
  }

  var record: OutboxRecord? { store?.snapshot.primary(sessionId) }
  func record(for id: String) -> OutboxRecord? { store?.snapshot.record(.init(sessionId: sessionId, sendId: id)) }
  var ready: Bool { store?.snapshot.ready == true }
  private var dispatching: Bool { inflight.contains(sessionId) }

  var sending: Bool {
    guard let record else { return false }
    return record.holdsComposer
  }

  var awaitingReply: Bool {
    let timestamp = now()
    return store?.snapshot.turns(sessionId).contains { $0.isOptimisticallyWorking(now: timestamp) } == true
  }

  var composerRecord: OutboxRecord? {
    guard let record, !record.awaitingTranscript else { return nil }
    return record
  }

  var canSend: Bool {
    ready && !dispatching && !sending && !inputs.context.overflow
      && inputs.session?.archived != true && !inputs.userId.isEmpty
  }

  var pendingSendJSON: String {
    guard let turns = store?.snapshot.turns(sessionId), let primary = record else { return "" }
    let projected = turns.map { project($0, primary: $0.key == primary.key) }
    return Self.encode(projected.count == 1 ? projected[0] : .array(projected))
  }

  private func project(_ record: OutboxRecord, primary: Bool) -> OutboxValue {
    let phase = record.typedPhase, live = inputs.context.live
    let projected = (phase == .accepted && record.isRpcAccepted && !record.isOptimisticallyWorking(now: now()))
      ? record.accepting(.unconfirmed)
      : record
    var send = projected.send
    send["primary"] = .bool(primary)
    if primary && phase == .sending { send["uploadProgress"] = .object(progress) }
    let queued = phase == .queued || (phase != .accepted && phase != .uploaded && phase != .failed)
    send["queue"] = .bool(record.send["queue"] == .bool(true) && queued)
    let status: String
    if record.awaitingTranscript {
      status = String(localized: "home.status.syncing", bundle: .lody)
    } else if phase == .failed, record.creation != nil,
       let reason = record.send["reason"]?.string, !reason.isEmpty {
      status = String.localizedStringWithFormat(
        String(localized: "send.status.creationFailedEdit", bundle: .lody), reason)
    } else {
      status = String(localized: String.LocalizationValue(OutboxForeground.statusKey(record.send, live: live)), bundle: .lody)
    }
    send["status"] = .string(status)
    send["reconnect"] = .bool(phase == .waiting && !live)
    send["failed"] = .bool(phase == .failed)
    send["reconciling"] = .bool(primary && inflight.isReconciling(sessionId))
    send["creating"] = .bool(record.creation != nil)
    return .object(send)
  }

  func update(_ next: Inputs) {
    inputs = next
    dispatcher.update(store: store, inputs: .init(userId: next.userId, connected: next.connected, context: next.context))
    settle()
  }

  func submit(_ event: [String: Any], choice: [String: OutboxValue], switchAgent: CreationAgent? = nil, role: OutboxValue? = nil, mcpServerIds: [String]? = nil, submitted: OutboxDraft? = nil) {
    // A repeated delivery of the same UI event must not restore the draft
    // over a newer edit or disturb an already active turn.
    if let id = event["id"] as? String, record(for: id) != nil { return }
    let current = composerRecord
    guard let store, ready, !dispatching, !sending, !inputs.context.overflow, inputs.session?.archived != true,
          !inputs.userId.isEmpty, let session = inputs.session?.outboxValue ?? current?.session,
          var send = Self.object(event) else {
      restoreToken += 1
      restoreDraft?(restoreToken)
      return
    }
    var choice = choice
    if let switchAgent {
      send["switchAgentConfigId"] = .string(switchAgent.id)
      send["cliType"] = .string(switchAgent.cliType)
      send["agentType"] = .string(switchAgent.agentType)
    } else if choice["configOptionValues"] == nil || choice["configOptionValues"] == .null {
      choice["configOptionValues"] = current?.send["choice"]?.object?["configOptionValues"]
    }
    send["choice"] = .object(choice)
    // The turn's Agent Role (web session composer); absent inherits the latest turn's.
    send["agentRoleId"] = role
    if let mcpServerIds {
      send["mcpServerIds"] = .array(mcpServerIds.map(OutboxValue.string))
    }
    let requestedGuide = send["guide"] == .bool(true)
    let ordinaryIntent = send["queue"] == .bool(true) ? "queue" : "direct"
    send["intent"] = .string(requestedGuide ? "guide" : ordinaryIntent)
    if requestedGuide { send["steerTarget"] = inputs.context.transcript.unfinishedTurnId.map(OutboxValue.string) }
    send["guide"] = .bool(requestedGuide && inputs.context.steerable && inputs.context.transcript.unfinishedTurnId != nil)
    send["creation"] = current?.send["creation"]
    send["phase"] = .string("waiting")
    let draft = OutboxRecord(session: session, send: send)
    guard !draft.sendId.isEmpty else { return }
    let put = store.put(draft, replacing: current?.creation == nil ? nil : current, submitted: submitted)
    Task { @MainActor [weak self] in
      if case .success = await put.result {
        NotificationOfferController.offerAfterSend()
        return
      }
      guard let self, store.snapshot.record(draft.key) == nil else { return }
      // Admission failed before publication. A disk error after publication
      // instead leaves the exact bubble in the store for an explicit retry.
      self.restoreToken += 1
      self.restoreDraft?(self.restoreToken)
    }
  }

  struct QueueMove {
    let cid: String
    let revision: String?
    let finish: @MainActor () -> Void

    func bind(_ body: inout [String: Any]) {
      body["queueSourceCid"] = cid
      body["queueSourceRevision"] = revision
    }
  }

  /// The queue and the live history can be published independently. Persist a
  /// presentation-only copy before requesting the move. It must never dispatch.
  func stageQueueHandoff(_ item: QueuedMessageItem, steerTarget: String?) async throws -> QueueMove {
    guard let store, ready, let session = inputs.session, session.id == sessionId,
          !item.id.isEmpty, !inputs.userId.isEmpty else { throw OutboxError.scopeExpired }
    let source = steerTarget == nil && item.id == item.cid ? "queued-\(item.cid)" : item.id
    let id = item.paused ? "queue-resend:\(source)" : source
    let previous = record(for: id) ?? record(for: item.id)
    if let previous {
      guard previous.typedPhase == .queued, previous.sendId == item.id else { throw OutboxError.invalidRecord }
    }
    let encoder = JSONEncoder(), decoder = JSONDecoder()
    let attachments = try item.attachments.map { attachment -> OutboxValue in
      let stored = try decoder.decode(OutboxValue.self, from: encoder.encode(attachment))
      return .object([
        "id": .string(attachment.imageId ?? attachment.fileId ?? attachment.editId),
        "name": .string(attachment.displayName), "kind": .string(attachment.type),
        "queued": stored, "uri": .string(""),
      ])
    }
    let text = item.quotes.isEmpty ? item.task : item.editText
    var send: [String: OutboxValue] = [
      "id": .string(id), "queueSourceId": .string(item.id), "queueSourceCid": .string(item.cid),
      "text": .string(text), "displayText": .string(item.quotes.isEmpty ? item.displayText : text),
      "quotes": try decoder.decode(OutboxValue.self, from: encoder.encode(item.quotes)),
      "attachments": .array(attachments), "choice": previous?.send["choice"] ?? .object([:]),
      "guide": .bool(steerTarget != nil), "intent": .string(steerTarget == nil ? "queue_send" : "queue_guide"),
      "startedAt": previous?.send["startedAt"] ?? .number(now()),
    ]
    send["steerTarget"] = steerTarget.map(OutboxValue.string)
    send["queueSourceRevision"] = item.revision.map(OutboxValue.string)
    let handoff = OutboxRecord(session: session.outboxValue, send: send).awaitingTranscriptEntry()
    let finish = try store.beginQueueMove(handoff.key)
    do {
      try await store.put(handoff, replacing: previous).value
      guard store.admitted, store.snapshot.record(handoff.key) == handoff else { throw OutboxError.scopeExpired }
      return QueueMove(cid: item.cid, revision: item.revision, finish: finish)
    } catch {
      if store.snapshot.record(handoff.key) == handoff {
        if let previous { store.put(previous, replacing: handoff) } else { store.remove(handoff) }
      }
      finish()
      throw error
    }
  }

  func discardQueued(_ id: String) {
    guard let store else { return }
    for turn in store.snapshot.turns(sessionId)
      where (turn.typedPhase == .queued && turn.sendId == id) || turn.send["queueSourceId"] == .string(id) {
      store.remove(turn)
    }
  }

  private func mutateUncertain(_ inputId: String, mutation: (OutboxRecord) -> OutboxReconcileMutation) async throws {
    guard let store, let record = record(for: inputId) else { return }
    guard record.canResolve, !dispatching else { throw OutboxError.scopeExpired }
    switch mutation(record) {
    case .remove:
      try await store.remove(record).value
    case .update(let next):
      try await store.put(next, replacing: record).value
    case .unchanged:
      break
    }
  }

  func discardPending(_ inputId: String) async throws {
    try await mutateUncertain(inputId) { _ in .remove }
  }

  func discardMatching(_ inputId: String) {
    guard let store, let record = record(for: inputId), !record.holdsComposer else { return }
    store.remove(record)
  }

  func applyReconcileResult(_ result: RuntimeContract.RetryPendingInputResultState, for inputId: String) async throws {
    try await mutateUncertain(inputId) { $0.applyingReconcileResult(result) }
  }

  /// Explicitly sending another message must leave both the uncertain
  /// operation and whatever is currently in the composer alone.
  func resendAsNew(_ original: OutboxRecord) {
    guard let store, store.admitted, canSend, original.canCopySteer,
          record(for: original.sendId) == original,
          let session = inputs.session, session.id == sessionId else { return }
    let queue = inputs.context.promptBusy || inputs.context.transcript.unfinishedTurnId != nil
    var send: [String: OutboxValue] = [
      "id": .string(UUID().uuidString.lowercased()), "phase": .string("waiting"),
      "startedAt": .number(now()), "intent": .string(queue ? "queue" : "direct"),
      "queue": .bool(queue), "guide": .bool(false),
      "preserveDraft": .bool(true),
    ]
    for key in ["text", "displayText", "copyText", "references", "quotes", "attachments", "choice",
                "agentRoleId", "mcpServerIds", "switchAgentConfigId", "cliType", "agentType"] {
      send[key] = original.send[key]
    }
    store.put(OutboxRecord(session: session.outboxValue, send: send))
  }

  func retry(_ id: String) {
    guard let store, let record = record(for: id), record.typedPhase == .failed, canSend else { return }
    if cleared == id { cleared = "" }
    store.put(record.resettingToWaiting(), replacing: record)
  }

  func discardFailedCreation(_ id: String) {
    guard let store, let record, record.sendId == id, record.typedPhase == .failed, record.creation != nil, !dispatching else { return }
    store.remove(record)
  }

  private func storeChanged() {
    if let handoff = store?.cacheHandoff, handoff.key.sessionId == sessionId {
      cacheHandoff?(handoff.key.sendId, handoff.queued)
    }
    dispatcher.schedule()
    settle()
  }

  private func settle() {
    let record = record
    let key = record.map { "\($0.sendId):\($0.phase)" } ?? ""
    if key != progressKey {
      progressKey = key
      progress = [:]
    }
    if let previous, previous.creation == nil, record?.sendId != previous.sendId,
       inputs.context.transcript.replied.contains(previous.sendId)
       || inputs.context.transcript.settled.contains(previous.sendId)
       || inputs.context.transcript.queued.contains(previous.sendId) {
      clear(previous)
    }
    if let record {
      let uploadedFromSending = record.typedPhase == .uploaded && previous?.sendId == record.sendId && previous?.typedPhase == .sending
      if record.releasesComposer || uploadedFromSending { clear(record) }
    }
    previous = record
    changed?()
  }

  private func clear(_ record: OutboxRecord) {
    guard record.send["preserveDraft"]?.truthy != true, cleared != record.sendId else { return }
    cleared = record.sendId
    clearToken += 1
    clearDraft?(clearToken, record.sendId)
  }

  private func received(_ event: SessionUploadProgress) {
    guard let record, record.phase == "sending", event.sessionId == sessionId, event.sendId == record.sendId,
          case .array(let attachments)? = record.send["attachments"],
          attachments.contains(where: { $0.object?["id"]?.string == event.attachmentId }) else { return }
    var value: [String: OutboxValue] = ["phase": .string(event.phase)]
    if let percent = event.percent { value["percent"] = .number(Double(percent)) }
    guard progress[event.attachmentId] != .object(value) else { return }
    progress[event.attachmentId] = .object(value)
    changed?()
  }

  static func object(_ value: [String: Any]) -> [String: OutboxValue]? {
    guard let data = try? JSONSerialization.data(withJSONObject: value) else { return nil }
    return (try? JSONDecoder().decode(OutboxValue.self, from: data))?.object
  }

  static func encode(_ value: OutboxValue) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
    return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
  }
}

struct SessionUploadProgress: Sendable {
  var sessionId = ""
  var sendId = ""
  var attachmentId = ""
  var phase = ""
  var percent: Int?

  init(_ info: [AnyHashable: Any]) {
    sessionId = info["sessionId"] as? String ?? ""
    sendId = info["sendId"] as? String ?? ""
    attachmentId = info["attachmentId"] as? String ?? ""
    phase = info["phase"] as? String ?? ""
    percent = (info["percent"] as? NSNumber)?.intValue
  }
}

extension SessionItem {
  var outboxValue: [String: OutboxValue] {
    var value: [String: OutboxValue] = [
      "id": .string(id), "machineId": .string(machineId), "title": .string(title), "status": .string(status),
      "archived": .bool(archived), "pinned": .bool(pinned), "projectId": .string(projectId), "createdAt": .string(createdAt),
    ]
    for (key, text) in [("cliType", cliType), ("agentType", agentType), ("resume", resume ?? ""), ("branchName", branchName ?? "")]
    where !text.isEmpty {
      value[key] = .string(text)
    }
    if let lastMessageAt { value["lastMessageAt"] = .number(lastMessageAt) }
    return value
  }
}

extension Notification.Name {
  static let lodyOutboxDidChange = Notification.Name("LodyOutboxDidChange")
  static let lodyOutboxInflightReleased = Notification.Name("LodyOutboxInflightReleased")
  static let lodyAttachmentUploadProgress = Notification.Name("LodyAttachmentUploadProgress")
}
