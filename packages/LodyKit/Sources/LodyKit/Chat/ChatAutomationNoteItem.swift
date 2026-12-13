import Foundation
import LodyCore

/// Auto delivery progress for a conversation's pull request (`SessionMeta.autoDelivery`).
struct SessionAutoDelivery: Decodable, Equatable, Sendable {
  enum State: Equatable, Sendable, Decodable {
    case pr
    case ci
    case fix
    case conflict
    case merge
    case ready
    case merged
    case stalled
    case unknown(String)

    init(rawValue: String) {
      switch rawValue {
      case "pr": self = .pr
      case "ci": self = .ci
      case "fix": self = .fix
      case "conflict": self = .conflict
      case "merge": self = .merge
      case "ready": self = .ready
      case "merged": self = .merged
      case "stalled": self = .stalled
      default: self = .unknown(rawValue)
      }
    }

    init(from decoder: Decoder) throws {
      let container = try decoder.singleValueContainer()
      self.init(rawValue: try container.decode(String.self))
    }

    var rawValue: String {
      switch self {
      case .pr: return "pr"
      case .ci: return "ci"
      case .fix: return "fix"
      case .conflict: return "conflict"
      case .merge: return "merge"
      case .ready: return "ready"
      case .merged: return "merged"
      case .stalled: return "stalled"
      case .unknown(let value): return value
      }
    }
  }

  var state: State
  var attempt: Int?
  var reason: String?
  var blockReason: String?
  var prUrl: String?
  var prIndex: Int?
  var prTotal: Int?
  var updatedAt: Double = 0

  var isStalled: Bool { state == .stalled }
  var isMerged: Bool { state == .merged }
  var isStoppedNudge: Bool { state == .stalled && reason == "stopped" }
}

/// Visual tone for an in-conversation automation status chip (matches Web `SessionContinuationTone`).
enum ChatAutomationTone: String, Equatable, Sendable {
  case calm
  case active
  case attention
}

/// One visible automation status note rendered at the tail of a conversation transcript.
struct ChatAutomationNoteItem: Equatable, Sendable {
  enum Kind: Equatable, Sendable {
    case autoDelivery(SessionAutoDelivery)
    case continuation(RuntimeContract.AutomationWait, statusUnavailable: Bool)
  }

  let id: String
  let kind: Kind
  let tone: ChatAutomationTone
  let symbolName: String
  let title: String
  let detail: String
  let timeText: String?
  let isStoppedNudge: Bool
  let canCancel: Bool
  let busy: Bool

  init(
    id: String,
    kind: Kind,
    tone: ChatAutomationTone,
    symbolName: String,
    title: String,
    detail: String,
    timeText: String?,
    isStoppedNudge: Bool = false,
    canCancel: Bool = false,
    busy: Bool = false
  ) {
    self.id = id
    self.kind = kind
    self.tone = tone
    self.symbolName = symbolName
    self.title = title
    self.detail = detail
    self.timeText = timeText
    self.isStoppedNudge = isStoppedNudge
    self.canCancel = canCancel
    self.busy = busy
  }
}
