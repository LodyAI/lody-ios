import Foundation

/// A conversation's unsent text in `LocalStore`. Nothing is saved until the stored text has been read,
/// because an encrypted workspace may still be locked and an empty composer must not replace its draft.
@MainActor
final class StoredDraft {
  private let key: String
  private let store: LocalStore
  private let generation: Int
  private var restored = false
  private var held = ""

  init(key: String, store: LocalStore = .shared) {
    self.key = key
    self.store = store
    generation = store.generation
  }

  func save(_ text: String) {
    guard restored else { held = text; return }
    let key = key, store = store, generation = generation
    LocalStore.queue.async { try? store.write(key, text, generation: generation) }
  }

  /// Text typed before the read finished wins over the stored one.
  @discardableResult
  func restore(_ apply: @escaping @MainActor (String) -> Void) -> Task<Void, Never> {
    Task {
      let saved = await store.readWhenUnlocked(key) ?? ""
      restored = true
      if !held.isEmpty { save(held) } else if !saved.isEmpty { apply(saved) }
    }
  }
}
