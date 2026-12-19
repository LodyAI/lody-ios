import Foundation

@MainActor
final class SessionControl {
  struct State: Equatable {
    var running = false
    var canStop = false
    var controlling = false
    var stopping = false
    var steerID = ""
    var steerInterrupts = false
  }

  typealias Request = @MainActor (_ payload: String) async throws -> String

  var changed: (() -> Void)?
  var onSteerApplied: ((String) -> Void)?
  private let request: Request
  private var inFlight = false
  private var busy = ""

  init(request: @escaping Request) {
    self.request = request
  }

  static let live: Request = { payload in
    guard let runtime = DataRuntime.current else { throw OutboxError.scopeExpired }
    return try await RuntimeJSON.string(runtime.controlTurn(payload))
  }

  func state(session: SessionItem, transcript: SessionTranscriptFacts, promptBusy: Bool, live: Bool, overflow: Bool, steerable: Bool) -> State {
    // A Stop receipt can arrive without a later transcript update. Only the
    // request in flight owns the composer, never the acknowledged turn ID.
    return State(
      running: transcript.unfinishedTurnId != nil || promptBusy,
      canStop: canControl(session: session, transcript: transcript, live: live, overflow: overflow),
      controlling: !busy.isEmpty && !transcript.delivered.contains(busy),
      stopping: busy == "stop",
      steerID: busy == "stop" ? "" : busy,
      steerInterrupts: !steerable
    )
  }

  func act(_ action: String, messageId: String? = nil, session: SessionItem, transcript: SessionTranscriptFacts,
           live: Bool, overflow: Bool, steerable: Bool) {
    guard canControl(session: session, transcript: transcript, live: live, overflow: overflow), !inFlight,
          let turn = transcript.unfinishedTurnId else { return }
    inFlight = true
    busy = messageId ?? "stop"
    changed?()
    var payload: [String: Any] = [
      "action": action, "sessionId": session.id, "machineId": session.machineId, "turnId": turn,
      "interrupt": action == "steer" && !steerable,
    ]
    payload["messageId"] = messageId
    let request = request
    Task { @MainActor [weak self] in
      do {
        let result = try await request(SessionController.json(payload))
        let state = (try? JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any])?["state"] as? String
        if state == "applied", action == "steer", let messageId { self?.onSteerApplied?(messageId) }
      } catch {
        LodyToastOverlay.shared.show(message: String(localized: "native.chat.composer.controlError", bundle: .lody), kind: .error)
      }
      self?.inFlight = false
      self?.busy = ""
      self?.changed?()
    }
  }

  private func canControl(session: SessionItem, transcript: SessionTranscriptFacts, live: Bool, overflow: Bool) -> Bool {
    guard transcript.unfinishedTurnId != nil else { return false }
    return live && !session.archived && !overflow && busy.isEmpty
  }
}
