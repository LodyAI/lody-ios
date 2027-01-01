import Foundation

/// A conversation's unsent text in `LocalStore`. An encrypted workspace may still be locked, and then
/// its stored draft cannot be read. Text typed meanwhile is sealed in a row of its own, so it survives
/// the app being killed without replacing a draft the user has not seen; both are joined after the unlock.
@MainActor
final class StoredDraft {
  private let key: String
  private let store: LocalStore
  private let generation: Int
  /// Sorted by time, and new for every page: an earlier row may hold text nobody has seen yet.
  private let typedKey: String
  private var restored = false
  private var typed = ""
  private var typedRowExists = false

  init(key: String, store: LocalStore = .shared, now: Date = Date()) {
    self.key = key
    self.store = store
    generation = store.generation
    typedKey = Self.typedPrefix(key) + String(format: "%015.0f:", now.timeIntervalSince1970 * 1000) + UUID().uuidString
  }

  private nonisolated static func typedPrefix(_ key: String) -> String { key + ":typed:" }

  func save(_ text: String) {
    if !restored {
      guard text != typed else { return }
      typed = text
      typedRowExists = true
    }
    let key = restored ? key : typedKey, store = store, generation = generation
    LocalStore.queue.async { try? store.write(key, text, generation: generation) }
  }

  /// Flush typing before the bubble takes over. During restore, unseen
  /// text still belongs to the original draft and must stay independent.
  func submitting(_ text: String) -> OutboxDraft? {
    guard !text.isEmpty else { return nil }
    let draft = OutboxDraft(key: restored ? key : typedKey, text: text)
    let store = store, generation = generation
    LocalStore.queue.async { try? store.stageDraft(draft, generation: generation) }
    if !restored {
      typed = ""
      typedRowExists = false
    }
    return draft
  }

  /// `apply` gets the text the user has not seen; it belongs before anything already in the composer.
  @discardableResult
  func restore(_ apply: @escaping @MainActor (String) -> Void) -> Task<Void, Never> {
    Task {
      let saved = await store.readWhenUnlocked(key) ?? ""
      let earlier = await earlierTyped()
      restored = true
      let unseen = ChatDraftEnvelope.joined([saved] + earlier.map { $0.text })
      let all = ChatDraftEnvelope.joined([unseen, typed])
      // The joined draft is stored before the rows it came from are removed.
      let key = key, store = store, generation = generation
      let rows = earlier.map { $0.key } + (typedRowExists ? [typedKey] : [])
      if !rows.isEmpty {
        LocalStore.queue.async {
          guard (try? store.commit(key, all, generation: generation)) == true, store.generation == generation else { return }
          for row in rows { try? store.remove(row) }
        }
      }
      if !unseen.isEmpty { apply(unseen) }
    }
  }

  private func earlierTyped() async -> [(key: String, text: String)] {
    let prefix = Self.typedPrefix(key), own = typedKey, store = store
    return await withCheckedContinuation { continuation in
      LocalStore.asyncInteractive {
        let keys = ((try? store.keys(withPrefix: prefix)) ?? []).filter { $0 != own }
        // A row that cannot be read stays for the next time.
        continuation.resume(returning: keys.compactMap { key in
          ((try? store.read(key)) ?? nil).map { (key: key, text: $0) }
        })
      }
    }
  }
}
