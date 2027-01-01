import Foundation

@MainActor
final class SessionControl {
  struct State: Equatable {
    var running = false
    var canStop = false
    var canSteer = false
    var controlling = false
    var stopping = false
    var steerID = ""
  }

  typealias Request = @MainActor (_ payload: String) async throws -> String

  var changed: (() -> Void)?
  var prepareSteer: (@MainActor (_ messageId: String, _ target: String, _ cid: String?) async throws -> SessionSender.QueueMove)?
  private let request: Request
  private struct Operation: Equatable {
    let token = UUID()
    let messageId: String?
    let interrupt: Bool
  }

  private var inFlight: Operation?

  init(request: @escaping Request) {
    self.request = request
  }

  static let live: Request = { payload in
    guard let runtime = DataRuntime.current else { throw OutboxError.scopeExpired }
    return try await RuntimeJSON.string(runtime.controlTurn(payload))
  }

  func state(session: SessionItem, transcript: SessionTranscriptFacts, promptBusy: Bool, live: Bool, overflow: Bool, steerable: Bool) -> State {
    releaseTransferredSteer(in: transcript)
    let canStop = canControl(session: session, transcript: transcript, live: live, overflow: overflow)
    return State(
      running: transcript.unfinishedTurnId != nil || promptBusy,
      canStop: canStop, canSteer: canStop && steerable && promptBusy,
      controlling: inFlight != nil,
      stopping: inFlight != nil && inFlight?.messageId == nil,
      steerID: inFlight?.messageId ?? ""
    )
  }

  func act(_ action: String, messageId: String? = nil, session: SessionItem, transcript: SessionTranscriptFacts,
           live: Bool, overflow: Bool, interruptTurnID: String? = nil, source: QueuedMessageItem? = nil) {
    releaseTransferredSteer(in: transcript)
    guard canControl(session: session, transcript: transcript, live: live, overflow: overflow),
          let turn = transcript.unfinishedTurnId else { return }
    if let interruptTurnID {
      guard action == "steer", let messageId, !messageId.isEmpty, turn == interruptTurnID else { return }
    }
    let operation = Operation(messageId: messageId, interrupt: interruptTurnID != nil)
    inFlight = operation
    changed?()
    var payload: [String: Any] = [
      "action": action, "sessionId": session.id, "machineId": session.machineId, "turnId": turn,
      "interrupt": interruptTurnID != nil,
    ]
    payload["messageId"] = messageId
    if interruptTurnID != nil, let source, source.cid.hasPrefix("qr1:") {
      payload["queueSourceCid"] = source.cid
      payload["queueSourceRevision"] = source.revision
    }
    let request = request, prepareSteer = prepareSteer
    Task { @MainActor [weak self] in
      do {
        // Interrupt-and-send stays in the queue until the ordinary FIFO drain.
        var move: SessionSender.QueueMove?
        if action == "steer", let messageId, interruptTurnID == nil {
          move = try await prepareSteer?(messageId, turn, source?.cid)
          move?.bind(&payload)
        }
        defer { move?.finish() }
        let result = try await request(SessionController.json(payload))
        guard self?.inFlight == operation else { return }
        let state = (try? JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any])?["state"] as? String
        if action == "steer", state != "applied", state != "waiting", state != "unknown" {
          LodyToastOverlay.shared.show(message: String(localized: "native.chat.composer.controlError", bundle: .lody), kind: .error)
        }
      } catch {
        guard self?.inFlight == operation else { return }
        LodyToastOverlay.shared.show(message: String(localized: "native.chat.composer.controlError", bundle: .lody), kind: .error)
      }
      self?.inFlight = nil
      self?.changed?()
    }
  }

  /// The queue write and the provider response have different lifetimes.
  /// Once the exact input has moved, only its bubble waits for delivery.
  /// Interrupt & Send still belongs to the FIFO drain, and Stop to its RPC.
  private func releaseTransferredSteer(in transcript: SessionTranscriptFacts) {
    guard let operation = inFlight, !operation.interrupt, let id = operation.messageId,
          !transcript.queued.contains(id),
          transcript.delivered.contains(id) || transcript.delivered.contains("queue-resend:\(id)") else { return }
    inFlight = nil
  }

  private func canControl(session: SessionItem, transcript: SessionTranscriptFacts, live: Bool, overflow: Bool) -> Bool {
    guard transcript.unfinishedTurnId != nil else { return false }
    return live && !session.archived && !overflow && inFlight == nil
  }
}
