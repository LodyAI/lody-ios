import CryptoKit
import Foundation

/// Seals what an encrypted workspace keeps in `LocalStore`. The key comes from the account key in
/// the Keychain, so another account or a signed-out phone cannot open it, and nothing is opened
/// until the runtime has unlocked the workspace.
final class WorkspaceCacheVault: @unchecked Sendable {
  static let shared = WorkspaceCacheVault()
  private static let magic = Data("LSC1".utf8)

  private static let rustMagic = Data("LSC2".utf8)
  typealias CacheKey = @Sendable (_ account: String, _ workspace: String, _ create: Bool) throws -> SymmetricKey
  private var rustKey: CacheKey?
  private var rustWrites = false

  func configureRust(writes: Bool, key: @escaping CacheKey) {
    lock.withLock {
      rustKey = key
      rustWrites = writes
    }
  }

  static func isSealed(_ value: Data) -> Bool {
    value.starts(with: magic) || value.starts(with: rustMagic)
  }

  private let keychain: E2EEKeychain
  private let lock = NSLock()
  private var unlocked: Set<String> = []
  private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]

  init(keychain: E2EEKeychain = .shared) { self.keychain = keychain }

  func setUnlocked(_ workspaceIds: Set<String>) {
    let ready: [CheckedContinuation<Void, Never>] = lock.withLock {
      unlocked = workspaceIds
      return workspaceIds.flatMap { waiters.removeValue(forKey: $0) ?? [] }
    }
    for waiter in ready { waiter.resume() }
  }

  func isUnlocked(_ workspaceId: String) -> Bool {
    lock.withLock { unlocked.contains(workspaceId) }
  }

  func waitUntilUnlocked(_ workspaceId: String) async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let ready: Bool = lock.withLock {
        if unlocked.contains(workspaceId) { return true }
        waiters[workspaceId, default: []].append(continuation)
        return false
      }
      if ready { continuation.resume() }
    }
  }

  /// `name` identifies the row, so a sealed value cannot be moved to another one.
  func seal(_ value: Data, name: String, userId: String, workspaceId: String) throws -> Data {
    let provider = lock.withLock { rustWrites ? rustKey : nil }
    let derived: SymmetricKey?
    if let provider {
      derived = try provider(userId, workspaceId, true)
    } else {
      derived = try deriveKey(userId: userId, workspaceId: workspaceId)
    }
    guard let key = derived,
          let sealed = try AES.GCM.seal(value, using: key, authenticating: Data(name.utf8)).combined else {
      throw WorkspaceContentError.blocked
    }
    return (provider == nil ? Self.magic : Self.rustMagic) + sealed
  }

  /// `nil` while the workspace is locked, without the account key, or for anything not sealed here.
  func open(_ value: Data, name: String, userId: String, workspaceId: String) -> Data? {
    guard isUnlocked(workspaceId), Self.isSealed(value) else { return nil }
    // Read by format, including rows pending when the engine changed. Never try a
    // different custody key on authentication failure or create one on a read.
    let derived: SymmetricKey?
    if value.starts(with: Self.rustMagic) {
      guard let provider = lock.withLock({ rustKey }) else { return nil }
      derived = try? provider(userId, workspaceId, false)
    } else {
      derived = try? deriveKey(userId: userId, workspaceId: workspaceId)
    }
    guard let key = derived,
          let box = try? AES.GCM.SealedBox(combined: Data(value.dropFirst(Self.magic.count))) else { return nil }
    return try? AES.GCM.open(box, using: key, authenticating: Data(name.utf8))
  }

  private func deriveKey(userId: String, workspaceId: String) throws -> SymmetricKey? {
    guard let kek = try keychain.existingKek(accountId: userId) else { return nil }
    return HKDF<SHA256>.deriveKey(
      inputKeyMaterial: SymmetricKey(data: kek),
      info: Data("lody-ios-local-store-v1:\(workspaceId)".utf8),
      outputByteCount: 32
    )
  }
}
