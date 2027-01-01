import Foundation

struct OutboxForeground: Equatable, Sendable {
  enum Route: Equatable { case direct, guide, queue }

  var live = false
  var overflow = false
  var serverCreated = false
  var steerable = false
  var promptBusy = false
  var queuedMessageBehavior = "queue"
  var watermarks = CatalogSessionWatermarks()
  var transcript = SessionTranscriptFacts()

  static func route(promptBusy: Bool, unfinishedTurn: Bool, behavior: String) -> Route {
    if promptBusy, behavior == "guide", unfinishedTurn { return .guide }
    if promptBusy || unfinishedTurn { return .queue }
    return .direct
  }

  func plan(_ send: [String: OutboxValue]) -> (queue: Bool, guide: Bool) {
    let busy = send["queue"] == .bool(true) || promptBusy
    let route = Self.route(promptBusy: busy, unfinishedTurn: transcript.unfinishedTurnId != nil, behavior: queuedMessageBehavior)
    // An older persisted guide without a bound target must not latch onto
    // whichever assistant happens to be active on relaunch.
    let requested = send["guide"] == .bool(true)
    let observed = send["steerTarget"]?.string
    let guide = requested && steerable && promptBusy && transcript.unfinishedTurnId != nil
      && observed == transcript.unfinishedTurnId
    return (!guide && route != .direct, guide)
  }

  static func statusKey(_ send: [String: OutboxValue], live: Bool) -> String {
    var attachments = false
    if case .array(let items)? = send["attachments"] { attachments = !items.isEmpty }
    let guide = send["guide"]?.truthy == true
    if guide, send["steerDelivery"]?.string == "accepted" { return "send.status.waiting" }
    if guide, let delivery = send["steerDelivery"]?.string {
      return "native.chat.message.guide." + delivery
    }
    if guide && send["phase"]?.string == "unknown" { return "native.chat.message.guide.unknown" }
    switch send["phase"]?.string ?? "" {
    case "failed": return "native.chat.message.retry"
    case "queued": return "native.chat.row.queued"
    case "unknown": return "send.status.unknown"
    case "creating": return "send.status.creating"
    case "sending": return attachments ? "send.status.uploading" : "send.status.sending"
    case "uploaded" where guide: return "native.chat.message.guide.confirming"
    case "accepted", "uploaded": return "send.status.waiting"
    default: return live ? "send.status.preparing" : "send.status.awaitingConnection"
    }
  }
}
