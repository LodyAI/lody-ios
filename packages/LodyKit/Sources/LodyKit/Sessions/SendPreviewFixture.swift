import LodyCore
import UIKit

@MainActor
final class SendPreviewFixture {
  struct Options {
    var queue = false
    var steer = true
    var behavior = "queue"
    var longContext = false
    /// The first options read misses the computer's capability, as before its stream caught up.
    var lateOptions = false
    /// Reproduces a Desktop-created session with medium thinking while the machine probe defaults to low.
    var desktopMedium = false
  }

  static let sessionId = "offline-send-preview"
  static let userID = "ui-send-preview"
  static let workspace = "fixture"
  let options: Options
  let store: OutboxStore?
  var changed: (() -> Void)?
  weak var presenter: UIViewController?
  private(set) var calls = 0
  private(set) var controlRequest = ""
  private(set) var connected = false
  var contextChip = false
  private var status = "offline"
  private var revision = 0
  private(set) var entries: [[String: Any]]
  private var receive: (@MainActor (SessionRuntimeEvent) -> Void)?
  private var completion: CheckedContinuation<String, Error>?
  private var submitted: [String: OutboxValue]?
  private var guideReceipts: [String] = []
  private var optionsReads = 0
  private var control: (action: String, messageId: String?, interrupt: Bool, resume: CheckedContinuation<String, Error>?)?
  private var steeringMessageIds: Set<String> = []
  private var uploadStep = 0

  init(options: Options) {
    self.options = options
    // The synthetic send workspace explicitly admits plaintext, like the Home fixture.
    precondition(LodyUIVerify.enabled || _isDebugAssertConfiguration())
    let mode = try! WorkspaceModePins.shared.observe(Self.workspace, mode: .plaintext)
    precondition(mode == .plaintext, "Send fixtures must retain plaintext admission")
    store = OutboxSession.shared.outboxStore(user: Self.userID, workspace: Self.workspace)
    if options.desktopMedium {
      connected = true
      status = "live"
    }
    entries = Self.initialEntries(options)
    // A new process may still be restoring the previous scene's synthetic turns.
    if let store, !store.snapshot.ready {
      Task { @MainActor [weak self] in
        _ = await store.existingRecord(sessionId: Self.sessionId, sendId: "")
        self?.clearTurns()
      }
    } else {
      clearTurns()
    }
  }

  func stop() {
    completion?.resume(returning: #"{"state":"unknown"}"#)
    completion = nil
    control?.resume?.resume(returning: #"{"state":"not_applied"}"#)
    control = nil
    receive = nil
  }

  var record: OutboxRecord? { store?.snapshot.primary(Self.sessionId) }

  @discardableResult
  private func clearTurns() -> Task<Void, Error>? {
    guard let store else { return nil }
    return store.snapshot.turns(Self.sessionId).map { store.remove($0) }.last
  }

  var session: SessionItem {
    let running = entries.contains { $0["role"] as? String == "assistant" && $0["finished"] as? Bool != true }
    let agentType = (options.lateOptions || options.desktopMedium) ? "codex" : "fixture"
    return SessionItem(
      id: Self.sessionId, title: options.desktopMedium ? "Desktop medium thinking" : "Send handoff check",
      status: running ? "running" : "idle", agentConfigId: options.desktopMedium ? "a1" : nil,
      projectId: "fixture:local:project",
      createdAt: "2026-09-07T00:00:00Z", machineId: "fixture", cliType: "builtin", agentType: agentType
    )
  }

  var state: SessionListState {
    SessionListState(
      userId: Self.userID, workspaceId: Self.workspace, connected: connected,
      catalog: SessionCatalog(projects: [SessionProject(id: "fixture:local:project", name: "Fixture")], sessions: [session])
    )
  }

  var feed: SessionFeedService {
    SessionFeedService(
      watch: { [weak self] _, receive in
        self?.receive = receive
        return { [weak self] in self?.receive = nil }
      },
      reconnect: { [weak self] _, _ in self?.connect() },
      cached: { [envelope = envelope()] _, _, _ in envelope }
    )
  }

  var environment: SessionSendEnvironment {
    SessionSendEnvironment(
      store: { [store] _, _ in store },
      services: { [weak self] in self?.services ?? OutboxSession.shared.services },
      inflight: OutboxSession.inflight,
      serverCreated: { _ in false },
      foreground: { _, _ in },
      control: { [weak self] payload in
        guard let self else { throw OutboxError.scopeExpired }
        return try await self.request(payload)
      },
      composer: SessionComposerService(
        options: { [weak self, steer = options.steer] _, _ in
          guard let self else {
            return CreationOptions(sessionId: Self.sessionId, agents: [], capabilities: [
              Capability(machineId: "fixture", cliType: "builtin", agentType: "fixture", steer: steer),
            ])
          }
          if self.options.desktopMedium {
            let models = [
              CapabilityChoice(id: "gpt-5-mini", name: "GPT-5 mini"),
              CapabilityChoice(id: "gpt-5", name: "GPT-5"),
            ]
            return CreationOptions(sessionId: Self.sessionId, agents: [], capabilities: [
              Capability(
                machineId: "fixture", agentConfigId: "a1", cliType: "builtin", agentType: "codex",
                models: models,
                modes: [
                  CapabilityChoice(id: "agent-auto-review", name: "Auto"),
                  CapabilityChoice(id: "agent-full-access", name: "Full Access"),
                ],
                reasoningEfforts: [
                  "gpt-5-mini": ["low", "medium", "high"],
                  "gpt-5": ["low", "medium", "high"],
                ],
                configOptions: [
                  ConfigOption(id: "model", name: "Model", category: "model", type: "select", currentValue: .string("gpt-5-mini"), options: models),
                  ConfigOption(
                    id: "reasoning_effort", name: "Reasoning", category: "thought_level", type: "select",
                    currentValue: .string("low"),
                    options: [
                      CapabilityChoice(id: "low", name: "Low"),
                      CapabilityChoice(id: "medium", name: "Medium"),
                      CapabilityChoice(id: "high", name: "High"),
                    ]
                  ),
                  ConfigOption(
                    id: "agent_preset", name: "Preset", type: "select",
                    options: [
                      CapabilityChoice(id: "balanced", name: "Balanced"),
                      CapabilityChoice(id: "coder", name: "Coder"),
                    ]
                  ),
                ],
                steer: steer
              ),
            ])
          }
          guard self.options.lateOptions else {
            return CreationOptions(sessionId: Self.sessionId, agents: [], capabilities: [
              Capability(machineId: "fixture", cliType: "builtin", agentType: "fixture", steer: steer),
            ])
          }
          self.optionsReads += 1
          return CreationOptions(sessionId: Self.sessionId, agents: [], capabilities: self.optionsReads == 1 ? [] : [
            Capability(machineId: "fixture", cliType: "builtin", agentType: "codex",
                       models: [CapabilityChoice(id: "gpt-5", name: "GPT-5")],
                       configOptions: [ConfigOption(id: "model", name: "Model", category: "model", type: "select", currentValue: .string("gpt-5"))],
                       steer: steer),
          ])
        },
        tier: { _, _ in nil }
      ),
      retryInput: { [weak self] _, _, record in
        let inputId = record.sendId
        guard let self, self.store?.snapshot.record(record.key) == record else { throw OutboxError.scopeExpired }
        self.controlRequest = "Recovered original input: \(inputId)"
        self.changed?()
        return .init(state: record.tracksSteer ? .steerUnknown : .accepted)
      },
      forgetInput: { _, _, _, _ in }
    )
  }

  private var services: OutboxServices {
    OutboxServices(
      createSession: { [weak self] _ in try await OutboxFixture.reply(self?.wait(nil) ?? #"{"state":"unknown"}"#) },
      ensureSession: { _ in },
      sendSessionTurn: { [weak self] payload, _ in
        let turn = try OutboxFixture.submission(payload)
        let reply = try await self?.wait(turn.fields) ?? #"{"state":"unknown"}"#
        return try OutboxFixture.reply(reply, inputID: turn.id)
      },
      releaseReserve: { _ in },
      alert: { [weak self] title, message in
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "common.ok", bundle: .lody), style: .default))
        self?.presenter?.present(alert, animated: true)
      }
    )
  }

  private func wait(_ submission: [String: OutboxValue]?) async throws -> String {
    submitted = submission
    calls += 1
    return try await withCheckedThrowingContinuation {
      completion = $0
      changed?()
    }
  }

  private func request(_ payload: String) async throws -> String {
    let args = (try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]) ?? [:]
    let action = args["action"] as? String ?? "", messageId = args["messageId"] as? String
    let interrupt = args["interrupt"] as? Bool == true
    controlRequest = payload
    if action == "steer" {
      if interrupt {
        if let messageId { steeringMessageIds.insert(messageId) }
        emit()
      } else {
        if let messageId, let target = args["turnId"] as? String {
          store?.receiveSteer(.init(inputId: messageId, targetId: target, delivery: .confirming), sessionId: Self.sessionId)
        }
        mark(messageId) { $0["status"] = "pending_apply"; $0["delivery"] = "confirming" }
      }
    }
    changed?()
    return try await withCheckedThrowingContinuation { control = (action, messageId, interrupt, $0) }
  }

  func connect() {
    connected = true
    status = "live"
    emit()
  }

  func complete(failure: Bool) {
    if let control {
      if control.action == "steer" && control.interrupt {
        self.control = nil
        if let id = control.messageId { steeringMessageIds.remove(id) }
        if failure {
          emit()
          control.resume?.resume(throwing: OutboxError.scopeExpired)
        } else {
          advanceQueue(control.messageId, interrupt: true)
          control.resume?.resume(returning: SessionController.json(["state": "applied"]))
        }
        return
      }
      // A lost receipt keeps the request so a later acceptance can still settle it, as the runtime does.
      self.control = failure ? (control.action, control.messageId, control.interrupt, nil) : nil
      if control.action == "steer", let id = control.messageId,
         let target = store?.snapshot.record(.init(sessionId: Self.sessionId, sendId: id))?.steerTarget {
        store?.receiveSteer(.init(inputId: id, targetId: target, delivery: failure ? .unknown : .accepted), sessionId: Self.sessionId)
      }
      if failure, control.action == "steer" { mark(control.messageId) { $0["delivery"] = "unknown" } }
      if !failure { advanceQueue(control.messageId) }
      let outcome = ["stop": "stopped", "steer": "applied"][control.action] ?? ""
      control.resume?.resume(returning: SessionController.json(["state": failure ? "not_applied" : outcome]))
      return
    }
    if completion == nil, !guideReceipts.isEmpty {
      let id = guideReceipts[0]
      if !failure { guideReceipts.removeFirst() }
      if let store, let target = store.snapshot.record(.init(sessionId: Self.sessionId, sendId: id))?.steerTarget {
        store.receiveSteer(.init(inputId: id, targetId: target, delivery: failure ? .unknown : .accepted), sessionId: Self.sessionId)
      }
      mark(id) {
        $0["status"] = failure ? "pending_apply" : "processing"
        $0["delivery"] = failure ? "unknown" : "accepted"
      }
      return
    }
    guard let resume = completion else { return }
    completion = nil
    let sent: OutboxRecord?
    if let id = submitted?["id"]?.string {
      sent = store?.snapshot.record(.init(sessionId: Self.sessionId, sendId: id))
    } else {
      sent = record
    }
    guard let record = sent else { return resume.resume(returning: Self.result(failure ? "not_sent" : "accepted", failure)) }
    let text = submitted?["text"]?.string ?? record.send["text"]?.string ?? ""
    if failure, text.contains("$audit") {
      return resume.resume(returning: #"{"state":"not_sent","reason":"mention_expansion_failed"}"#)
    }
    if submitted?["guide"] == .bool(true) {
      if !failure, let target = entries.last(where: { $0["role"] as? String == "assistant" && $0["finished"] as? Bool != true }) {
        guideReceipts.append(record.sendId)
        controlRequest = SessionController.json(["action": "steer", "turnId": target["id"] ?? "", "messageId": record.sendId])
        append(Self.user(record.sendId, text, status: "pending_apply", extra: ["delivery": "confirming"]))
        return resume.resume(returning: #"{"state":"uploaded","awaitingGuide":true}"#)
      }
      if !failure {
        controlRequest = SessionController.json(["action": "dispatch", "messageId": record.sendId])
        append(Self.user(record.sendId, text, status: "pending"))
      }
      return resume.resume(returning: Self.result(failure ? "not_sent" : "accepted", failure))
    }
    var state = failure ? "not_sent" : "accepted"
    if record.send["queue"] == .bool(true), !failure {
      state = "queued"
      append(Self.user(record.sendId, text, status: "queued", finished: false))
    }
    if record.creation != nil { state = failure ? "rejected" : "created" }
    var reply: [String: Any] = ["state": state, "session": [
      "id": Self.sessionId, "machineId": "fixture", "projectId": "fixture:local:project", "title": "Send handoff check",
      "status": "idle", "archived": false, "pinned": false, "createdAt": "2026-09-07T00:00:00Z",
      "cliType": "builtin", "agentType": "fixture",
    ]]
    if failure { reply["reason"] = "workspace_payment_required" }
    resume.resume(returning: SessionController.json(reply))
  }

  func reply(finished: Bool) {
    if options.queue { return advanceQueue(nil) }
    guard let record else { return }
    var user = Self.user(record.sendId, record.send["text"]?.string ?? "", status: "")
    user["startedAt"] = record.send["startedAt"].flatMap(Self.any)
    var items = user["items"] as? [[String: Any]] ?? []
    if case .array(let attachments)? = record.send["attachments"] {
      for (index, value) in attachments.enumerated() {
        let attachment = value.object ?? [:], kind = attachment["kind"]?.string ?? "file"
        items.append(["itemId": "attachment-\(index)", "type": kind, "rev": 0, kind: [
          "id": "server-\(attachment["id"]?.string ?? "")", "fileName": attachment["name"]?.string ?? "", "width": 800, "height": 600,
        ]])
      }
    }
    user["items"] = items
    let answer: [String: Any] = [
      "id": "\(record.sendId):reply", "role": "assistant", "userTurnId": record.sendId, "status": "", "finished": finished,
      "startedAt": Date().timeIntervalSince1970 * 1000, "rev": 0, "items": [],
    ]
    status = "live"
    entries += record.phase == "unknown" ? [answer] : [user, answer]
    emit()
  }

  func togglePending() {
    guard let store else { return }
    if record != nil {
      clearTurns()
      return
    }
    store.put(OutboxRecord(session: session.outboxValue, send: [
      "id": .string("stale-pending"), "text": .string("Completed stale message"), "startedAt": .number(Date().timeIntervalSince1970 * 1000),
      "attachments": .array([]), "choice": .object([:]), "phase": .string("unknown"),
    ]))
  }

  func uploadProgress() {
    guard let record, record.phase == "sending", case .array(let attachments)? = record.send["attachments"] else { return }
    let step = uploadStep % 4
    uploadStep += 1
    let phase = ["uploading", "uploading", "verifying", "complete"][step]
    for (index, attachment) in attachments.enumerated() {
      let percent = step < 2 ? 25 + step * 40 + index : 100
      NotificationCenter.default.post(name: .lodyAttachmentUploadProgress, object: nil, userInfo: [
        "sessionId": Self.sessionId, "sendId": record.sendId, "attachmentId": attachment.object?["id"]?.string ?? "",
        "phase": step == 2 && index == 0 ? "complete" : phase, "percent": percent,
      ])
    }
  }

  func resetGuide() {
    let removal = clearTurns()
    Task { @MainActor [weak self] in
      _ = await removal?.result
      guard let self else { return }
      self.controlRequest = ""
      self.entries = self.entries.filter { $0["id"] as? String == "running-reply" }.map { $0.merging(["finished": false]) { $1 } }
      self.emit()
    }
  }

  private func advanceQueue(_ messageId: String?, interrupt: Bool = false) {
    let next = entries.first { entry in
      guard let messageId else { return entry["status"] as? String == "queued" }
      return entry["id"] as? String == messageId
    }
    let nextId = next?["id"] as? String
    var history = entries.filter { $0["status"] as? String != "queued" && $0["id"] as? String != nextId }
      .map { $0.merging(["finished": true]) { $1 } }
    if let next, let nextId {
      var promoted = next.merging(["status": "processing", "finished": true]) { $1 }
      if interrupt {
        promoted.removeValue(forKey: "delivery")
      } else {
        promoted["delivery"] = "accepted"
      }
      history.append(promoted)
      history.append([
        "id": nextId + ":reply", "role": "assistant", "userTurnId": nextId, "status": "processing", "finished": false, "rev": 0,
        "items": [["itemId": "text", "type": "text", "text": "Working on: " + nextId, "rev": 0]],
      ])
    }
    entries = history + entries.filter { $0["status"] as? String == "queued" && $0["id"] as? String != nextId }
    emit()
  }

  private func mark(_ id: String?, _ change: (inout [String: Any]) -> Void) {
    entries = entries.map { entry in
      guard entry["id"] as? String == id else { return entry }
      var next = entry
      change(&next)
      return next
    }
    emit()
  }

  private func append(_ entry: [String: Any]) {
    entries.append(entry)
    emit()
  }

  private func emit() {
    revision += 1
    if let session = envelope() {
      receive?(SessionRuntimeEvent(generation: 1, state: status, sessionId: Self.sessionId, session: session))
    }
    changed?()
  }

  private func envelope() -> String? {
    let queuedMessages: [[String: Any]] = entries.compactMap { entry in
      guard entry["role"] as? String == "user",
            entry["status"] as? String == "queued",
            let id = entry["id"] as? String else { return nil }
      let text = (entry["items"] as? [[String: Any]])?
        .compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
        .joined(separator: "\n") ?? ""
      let isSteering = steeringMessageIds.contains(id)
      return [
        "cid": id,
        "userId": Self.userID,
        "revision": String(repeating: "a", count: 64),
        "id": id,
        "task": text,
        "displayText": text,
        "editText": text,
        "attachments": [] as [[String: Any]],
        "steering": isSteering,
        "canSteer": !isSteering,
      ]
    }
    var object: [String: Any] = ["v": 1, "status": status, "revision": revision, "entries": entries]
    // The connected guide and queue scenes simulate a live prompt. The
    // interrupt-only scene deliberately retains an unfinished turn without presence.
    if connected, options.queue, options.steer, session.status == "running" {
      object["liveStatus"] = ["type": "running"]
    }
    if !queuedMessages.isEmpty { object["queuedMessages"] = queuedMessages }
    if options.desktopMedium {
      object["composer"] = [
        "modelId": "gpt-5",
        "effort": "medium",
        "modeId": "agent-auto-review",
        "configOptionValues": ["agent_preset": "coder"],
      ]
      object["composerTurnKey"] = "turn:desktop-1"
    }
    return (try? JSONSerialization.data(withJSONObject: object)).map { String(decoding: $0, as: UTF8.self) }
  }

  private static func result(_ state: String, _ failure: Bool) -> String {
    var value: [String: Any] = ["state": state]
    if failure { value["reason"] = "workspace_payment_required" }
    return SessionController.json(value)
  }

  private static func any(_ value: OutboxValue) -> Any? {
    guard let data = try? JSONEncoder().encode(value) else { return nil }
    return try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
  }

  static func user(_ id: String, _ text: String, status: String, finished: Bool = true, extra: [String: Any] = [:]) -> [String: Any] {
    ["id": id, "role": "user", "userId": Self.userID, "status": status, "finished": finished, "rev": 0,
     "items": [["itemId": "text", "type": "text", "text": text, "rev": 0]]].merging(extra) { $1 }
  }

  private static func initialEntries(_ options: Options) -> [[String: Any]] {
    var entries: [[String: Any]] = []
    if options.desktopMedium {
      entries.append(user("desktop-turn-1", "Created on Desktop with medium thinking", status: "handled"))
      entries.append([
        "id": "desktop-turn-1:reply", "role": "assistant", "userTurnId": "desktop-turn-1",
        "status": "completed", "finished": true, "rev": 0,
        "items": [["itemId": "text", "type": "text", "text": "Desktop session initialized with GPT-5 and medium reasoning.", "rev": 0]],
      ])
    }
    if options.longContext {
      for (index, pair) in SendPreviewText.context.enumerated() {
        entries.append(user("send-context-\(index)-user", pair.user, status: "handled"))
        entries.append([
          "id": "send-context-\(index)-reply", "rev": 0, "role": "assistant", "status": "completed", "finished": true,
          "items": [["itemId": "text", "rev": 0, "type": "text", "text": pair.reply]],
        ])
      }
      entries.append(user("send-context-current-user", "Review the remaining send interactions before we implement the plan.", status: "handled"))
    }
    if options.queue || options.longContext {
      entries.append([
        "id": "running-reply", "role": "assistant", "status": "processing", "finished": !options.queue, "rev": 0,
        "items": [["itemId": "text", "type": "text", "rev": 0,
                   "text": options.longContext ? SendPreviewText.longReply : "The current reply is still running"]],
      ])
    }
    return entries
  }
}
