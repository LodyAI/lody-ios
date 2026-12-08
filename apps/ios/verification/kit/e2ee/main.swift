import Foundation
import LodyCore

private final class MemoryKeychainBackend: E2EEKeychain.Backend, @unchecked Sendable {
  private let lock = NSLock()
  private var storage: [String: Data] = [:]

  func read(service: String, account: String) throws -> Data? {
    lock.withLock { storage["\(service)|\(account)"] }
  }

  func write(service: String, account: String, data: Data) throws {
    lock.withLock { storage["\(service)|\(account)"] = data }
  }

  func delete(service: String, account: String) throws {
    lock.withLock { _ = storage.removeValue(forKey: "\(service)|\(account)") }
  }

  func deleteMatching(service: String, accountPrefix: String?) throws {
    lock.withLock {
      let servicePrefix = "\(service)|"
      let fullPrefix = servicePrefix + (accountPrefix ?? "")
      for key in storage.keys where key.hasPrefix(fullPrefix) {
        storage.removeValue(forKey: key)
      }
    }
  }

  var count: Int { lock.withLock { storage.count } }
}

func checkKeychain() throws {
  let backend = MemoryKeychainBackend()
  let keychain = E2EEKeychain(service: "ai.lody.verify.e2ee", backend: backend)

  let kek1 = try keychain.getOrCreateKek(accountId: "user-a")
  let kek1Again = try keychain.getOrCreateKek(accountId: "user-a")
  let kek2 = try keychain.getOrCreateKek(accountId: "user-b")
  precondition(kek1 == kek1Again, "KEK must remain stable per account")
  precondition(Data(base64Encoded: kek1)?.count == 32, "KEK must be 32 bytes")
  precondition(kek1 != kek2, "KEK must be isolated per account")

  let payload = Data("sealed-state".utf8).base64EncodedString()
  try keychain.writeSlot(accountId: "user-a", workspaceId: "ws-1", slot: "device.state", dataBase64: payload)
  try keychain.writeSlot(accountId: "user-a", workspaceId: "ws-2", slot: "device.state", dataBase64: payload)
  let readA1 = try keychain.readSlot(accountId: "user-a", workspaceId: "ws-1", slot: "device.state")
  let readB1 = try keychain.readSlot(accountId: "user-b", workspaceId: "ws-1", slot: "device.state")
  precondition(readA1 == payload)
  precondition(readB1 == nil)

  try keychain.clearScope(accountId: "user-a", workspaceId: "ws-1")
  let afterClearA1 = try keychain.readSlot(accountId: "user-a", workspaceId: "ws-1", slot: "device.state")
  let afterClearA2 = try keychain.readSlot(accountId: "user-a", workspaceId: "ws-2", slot: "device.state")
  precondition(afterClearA1 == nil)
  precondition(afterClearA2 == payload)

  var rejectedBadScope = false
  do { try keychain.writeSlot(accountId: "user:bad", workspaceId: nil, slot: "x", dataBase64: payload) } catch { rejectedBadScope = true }
  precondition(rejectedBadScope, "Invalid account scope must be rejected")

  var rejectedOversize = false
  let oversized = Data(repeating: 9, count: E2EEKeychain.maxSlotBytes + 1).base64EncodedString()
  do { try keychain.writeSlot(accountId: "user-a", workspaceId: nil, slot: "big", dataBase64: oversized) } catch { rejectedOversize = true }
  precondition(rejectedOversize, "Oversized slot must be rejected")

  keychain.clearAll()
  precondition(backend.count == 0, "clearAll must remove all E2EE keychain items")
  print("PASS: E2EEKeychain KEK stability, per-account/workspace isolation, bounds, and wipe")
}

@MainActor
func checkCloudAllowlist() {
  precondition(E2EECloud.isAllowedConvexCall(kind: "query", path: "e2eeWorkspaces:describe"))
  precondition(E2EECloud.isAllowedConvexCall(kind: "action", path: "e2eeWorkspaces:appendRecord"))
  precondition(E2EECloud.isAllowedConvexCall(kind: "mutation", path: "e2eeMembers:revoke"))
  precondition(E2EECloud.isAllowedConvexCall(kind: "mutation", path: "e2eeAccountPairing:publish"))
  precondition(E2EECloud.isAllowedConvexCall(kind: "mutation", path: "e2eeMachinePairing:complete"))
  precondition(E2EECloud.isAllowedConvexCall(kind: "mutation", path: "e2eeEpochStaging:releaseGroupCapacity"))
  precondition(E2EECloud.isAllowedConvexCall(kind: "mutation", path: "e2eeWorkspaces:reportDeviceProfile"))
  precondition(E2EECloud.isAllowedConvexCall(kind: "action", path: "e2eeWorkspaces:deleteWorkspace"))
  precondition(E2EECloud.isAllowedConvexCall(kind: "query", path: "e2eeRecoveryVault:readEntries"))

  precondition(!E2EECloud.isAllowedConvexCall(kind: "mutation", path: "e2eeWorkspaces:describe"))
  precondition(!E2EECloud.isAllowedConvexCall(kind: "query", path: "github:getWorkspaceRepositories"))
  precondition(!E2EECloud.isAllowedConvexCall(kind: "mutation", path: "admin:deleteEverything"))

  let digest = String(repeating: "a", count: 64)
  let manifest = E2EECloud.snapshotURL(origin: "https://backend.lody.ai", workspaceId: "ws_123", stateDigest: digest, target: .manifest, chunkIndex: nil)
  precondition(manifest?.absoluteString == "https://backend.lody.ai/e2ee/workspaces/ws_123/snapshots/\(digest)/manifest")
  let chunk = E2EECloud.snapshotURL(origin: "https://backend.lody.ai", workspaceId: "ws_123", stateDigest: digest, target: .chunk, chunkIndex: 0)
  precondition(chunk?.absoluteString == "https://backend.lody.ai/e2ee/workspaces/ws_123/snapshots/\(digest)/chunks/0")
  precondition(E2EECloud.snapshotURL(origin: "https://backend.lody.ai", workspaceId: "../evil", stateDigest: digest, target: .manifest, chunkIndex: nil) == nil)
  precondition(E2EECloud.snapshotURL(origin: "http://backend.lody.ai", workspaceId: "ws_123", stateDigest: digest, target: .manifest, chunkIndex: nil) == nil)
  precondition(E2EECloud.snapshotURL(origin: "https://backend.lody.ai", workspaceId: "ws_123", stateDigest: "bad", target: .manifest, chunkIndex: nil) == nil)
  print("PASS: E2EECloud Convex allowlist and snapshot URL validation")
}

@MainActor
func checkSessionStoreGates() {
  let tmp = FileManager.default.temporaryDirectory
    .appendingPathComponent("e2ee-pins-\(UUID().uuidString).json")
  defer { try? FileManager.default.removeItem(at: tmp) }
  let pins = WorkspaceModePins(file: tmp)
  let store = E2EESessionStore(pins: pins)

  // Unknown workspace fails closed.
  precondition(!store.allowsWorkspaceContent("ws-unknown", mode: .unknown))

  // Plaintext workspace allowed.
  precondition(store.allowsWorkspaceContent("ws-plain", mode: .plaintext))

  // All 5 non-unlocked E2EE states block content while isolating healthy workspaces.
  let nonUnlocked: [RuntimeContract.E2eeWorkspaceStateKind] = [
    .locked, .awaitingApproval, .awaitingKeys, .revoked, .upgradeRequired,
  ]
  for kind in nonUnlocked {
    store.apply(RuntimeContract.E2eeStateEvent(
      workspaceId: "ws-e2ee-a",
      state: kind,
      genesisHash: String(repeating: "a", count: 64)
    ))
    precondition(!store.isUnlocked("ws-e2ee-a"), "State \(kind) must not be unlocked")
    precondition(!store.allowsWorkspaceContent("ws-e2ee-a", mode: .e2ee))
    precondition(store.allowsWorkspaceContent("ws-plain", mode: .plaintext))
  }

  // Unlocked E2EE workspace passes content gate without affecting another revoked workspace.
  store.apply(RuntimeContract.E2eeStateEvent(
    workspaceId: "ws-e2ee-b",
    state: .unlocked,
    genesisHash: String(repeating: "b", count: 64),
    epoch: 2
  ))
  precondition(store.isUnlocked("ws-e2ee-b"))
  precondition(store.allowsWorkspaceContent("ws-e2ee-b", mode: .e2ee))
  precondition(!store.allowsWorkspaceContent("ws-e2ee-a", mode: .e2ee))

  // Deleting a workspace clears transient session state but MUST preserve the persisted .e2ee
  // non-downgrade pin so the workspace ID can never be downgraded to .plaintext.
  store.clearWorkspace("ws-e2ee-a")
  precondition(store.state(for: "ws-e2ee-a") == nil)
  precondition(pins.mode("ws-e2ee-a") == .e2ee, "Persisted .e2ee pin must survive workspace deletion")
  precondition((try? pins.observe("ws-e2ee-a", mode: .plaintext)) == .e2ee, "Deleted .e2ee workspace must refuse downgrade to .plaintext")

  // Re-observing encryption while already unlocked keeps allowsWorkspaceContent == true,
  // while transitioning to .revoked flips it back to false.
  final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = 0
    var value: Int { lock.withLock { _value } }
    func increment() { lock.withLock { _value += 1 } }
  }
  let observedNotifications = AtomicCounter()
  let stateNotifications = AtomicCounter()
  let obs1 = NotificationCenter.default.addObserver(forName: .lodyWorkspaceEncryptionObserved, object: nil, queue: nil) { note in
    if (note.object as? String) == "ws-e2ee-b" { observedNotifications.increment() }
  }
  let obs2 = NotificationCenter.default.addObserver(forName: .lodyE2EESessionStoreDidChange, object: nil, queue: nil) { note in
    if (note.userInfo?["workspaceId"] as? String) == "ws-e2ee-b" { stateNotifications.increment() }
  }
  defer {
    NotificationCenter.default.removeObserver(obs1)
    NotificationCenter.default.removeObserver(obs2)
  }
  store.apply(RuntimeContract.E2eeStateEvent(
    workspaceId: "ws-e2ee-b",
    state: .unlocked,
    genesisHash: String(repeating: "b", count: 64),
    epoch: 3
  ))
  precondition(observedNotifications.value >= 1 && stateNotifications.value >= 1)
  precondition(store.allowsWorkspaceContent("ws-e2ee-b", mode: .e2ee), "Unlocked .e2ee must remain allowed after encryption observation")

  store.apply(RuntimeContract.E2eeStateEvent(
    workspaceId: "ws-e2ee-b",
    state: .revoked,
    genesisHash: String(repeating: "b", count: 64)
  ))
  precondition(!store.allowsWorkspaceContent("ws-e2ee-b", mode: .e2ee), "Revoked .e2ee must block workspace content")

  print("PASS: E2EESessionStore 5-state non-unlocked gates, .unlocked pass-through, .unknown fail-closed, and multi-workspace isolation")
}

try checkKeychain()
MainActor.assumeIsolated {
  checkCloudAllowlist()
  checkSessionStoreGates()
}
