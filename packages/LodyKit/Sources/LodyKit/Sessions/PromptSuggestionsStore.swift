import Foundation
import LodyCore

/// Validated key scoping one session's advisory prompt suggestion and answered suppression.
struct PromptSuggestionKey: Hashable, Sendable {
  let workspaceId: String
  let machineId: String
  let sessionId: String

  init?(workspaceId: String, machineId: String, sessionId: String) {
    guard !workspaceId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          !machineId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          machineId.count <= PromptSuggestionsStore.maxIDLength,
          !sessionId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          sessionId.count <= PromptSuggestionsStore.maxIDLength
    else { return nil }
    self.workspaceId = workspaceId
    self.machineId = machineId
    self.sessionId = sessionId
  }
}

/// Validated non-blank, length-bounded advisory prompt suggestion text.
struct PromptSuggestionText: Hashable, Sendable {
  let rawValue: String

  init?(_ raw: String) {
    guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          raw.count <= PromptSuggestionsStore.maxTextLength
    else { return nil }
    self.rawValue = raw
  }
}

/// App-scoped in-memory store for workspace prompt suggestions and per-session answered marks.
///
/// Invariants (matching web `use-session-prompt-suggestion.ts`):
/// - Plaintext workspaces only: callers must gate ingest on `modePins.allowsPlaintextOnlyFeature`.
/// - Keeps the latest valid non-blank upstream suggestion per `(workspaceId, machineId, sessionId)`,
///   capped at `maxEntries` per snapshot.
/// - Retires the active suggestion text on user send so the old hint does not reappear in the
///   emptied composer while the agent works on the new turn.
/// - Transient disconnects, empty snapshots, and `clearLatest()` preserve answered marks; only a
///   different non-blank upstream suggestion or `clearAll()` (logout/account switch) clears them.
@MainActor
final class PromptSuggestionsStore {
  static let shared = PromptSuggestionsStore()
  nonisolated static let maxIDLength = 256
  nonisolated static let maxTextLength = 16_384
  nonisolated static let maxEntries = 512

  private var latest: [PromptSuggestionKey: PromptSuggestionText] = [:]
  private var answered: [PromptSuggestionKey: PromptSuggestionText] = [:]

  init() {}

  func suggestion(workspaceId: String, machineId: String, sessionId: String) -> PromptSuggestionText? {
    guard let key = PromptSuggestionKey(workspaceId: workspaceId, machineId: machineId, sessionId: sessionId),
          let value = latest[key],
          answered[key] != value
    else { return nil }
    return value
  }

  func apply(workspaceId: String, entries: [RuntimeContract.PromptSuggestionEntry]) {
    guard !workspaceId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    var nextLatest: [PromptSuggestionKey: PromptSuggestionText] = [:]
    nextLatest.reserveCapacity(min(entries.count, Self.maxEntries))
    for entry in entries.prefix(Self.maxEntries) {
      guard let key = PromptSuggestionKey(workspaceId: workspaceId, machineId: entry.machineId, sessionId: entry.sessionId),
            let text = PromptSuggestionText(entry.text)
      else { continue }
      nextLatest[key] = text
    }

    let nextAnswered: [PromptSuggestionKey: PromptSuggestionText]
    if answered.isEmpty {
      nextAnswered = answered
    } else {
      nextAnswered = answered.filter { key, answeredText in
        guard key.workspaceId == workspaceId else { return true }
        guard let upstream = nextLatest[key] else { return true }
        return upstream == answeredText
      }
    }

    guard nextLatest != latest || nextAnswered != answered else { return }
    latest = nextLatest
    answered = nextAnswered
    NotificationCenter.default.post(
      name: .lodyPromptSuggestionsChanged,
      object: self,
      userInfo: ["workspaceId": workspaceId]
    )
  }

  func markAnswered(workspaceId: String, machineId: String, sessionId: String, text: PromptSuggestionText) {
    guard let key = PromptSuggestionKey(workspaceId: workspaceId, machineId: machineId, sessionId: sessionId),
          answered[key] != text
    else { return }
    answered[key] = text
    NotificationCenter.default.post(
      name: .lodyPromptSuggestionsChanged,
      object: self,
      userInfo: ["workspaceId": workspaceId]
    )
  }

  func clearLatest() {
    guard !latest.isEmpty else { return }
    latest.removeAll()
    NotificationCenter.default.post(name: .lodyPromptSuggestionsChanged, object: self)
  }

  func clearAll() {
    guard !latest.isEmpty || !answered.isEmpty else { return }
    latest.removeAll()
    answered.removeAll()
    NotificationCenter.default.post(name: .lodyPromptSuggestionsChanged, object: self)
  }
}

extension Notification.Name {
  static let lodyPromptSuggestionsChanged = Notification.Name("LodyPromptSuggestionsChanged")
}
