import Foundation
import WebKit

enum RuntimeStorageCleanup {
  // AuthSession has already locked and stopped the engine and cleared LocalStore.
  // A normal sign-out must not use the device-reset path, which deletes identity.
  @MainActor
  static func signOut() async {
    StreamsGrantKeychain.clear()
    E2EESessionStore.shared.clearAll()
    ConvexCloud.clearCachedToken()
    await LodyImagePipeline.clearAuthenticatedCache()
    await withCheckedContinuation { continuation in
      RepoSqliteStore.queue.async {
        RepoSqliteStore.shared.clearAll()
        do { try clearSessionCaches() }
        catch { DiagnosticsStore.shared.record("runtime", "rust_cache_remove_failed") }
        continuation.resume()
      }
    }
    await clearWebStorage()
  }

  static func clearSessionCaches(
    root: URL = StorageProtection.rustRepoDirectory(),
    legacy: E2EEKeychain = .shared, custody: KeychainKekCustody = .shared
  ) throws {
    legacy.clearMemoryCache()
    custody.clearMemoryCache()
    // repo contains the replicated content. Its sibling e2ee.sqlite3 and its
    // WAL contain device material and must survive all account transitions.
    let fm = FileManager.default
    let repo = root.appendingPathComponent("repo", isDirectory: true)
    if fm.fileExists(atPath: repo.path) { try fm.removeItem(at: repo) }
    let accountsRoot = root.appendingPathComponent("accounts", isDirectory: true)
    if fm.fileExists(atPath: accountsRoot.path) {
      let entries = try fm.contentsOfDirectory(
        at: accountsRoot,
        includingPropertiesForKeys: [.isDirectoryKey],
        options: [.skipsHiddenFiles]
      )
      for accountDir in entries {
        let scopedRepo = accountDir.appendingPathComponent("repo", isDirectory: true)
        if fm.fileExists(atPath: scopedRepo.path) {
          try fm.removeItem(at: scopedRepo)
        }
      }
    }
  }

  @MainActor
  static func removeWorkspaceStorage(
    accountId: String, workspaceId: String, localStore: LocalStore = .shared,
    root: URL = StorageProtection.rustRepoDirectory(), custody: KeychainKekCustody = .shared
  ) async {
    guard !accountId.isEmpty, !workspaceId.isEmpty else { return }
    await withCheckedContinuation { continuation in
      LocalStore.queue.async {
        do { try localStore.removeWorkspace(userId: accountId, workspaceId: workspaceId) }
        catch { DiagnosticsStore.shared.record("runtime", "workspace_cache_remove_failed") }
        continuation.resume()
      }
    }
    await withCheckedContinuation { continuation in
      RepoSqliteStore.queue.async {
        do { try RepoSqliteStore.shared.removeWorkspace(accountId: accountId, workspaceId: workspaceId) }
        catch { DiagnosticsStore.shared.record("runtime", "workspace_repo_remove_failed") }
        do {
          try removeRustWorkspace(
            workspaceId,
            root: StorageProtection.rustRepoDirectory(accountId: accountId, root: root)
          )
          try removeRustWorkspace(workspaceId, root: root)
        }
        catch { DiagnosticsStore.shared.record("runtime", "rust_workspace_remove_failed") }
        do {
          try custody.deleteKek(
            accountId: accountId, namespace: KeychainKekCustody.cacheNamespace, keyId: workspaceId
          )
        } catch { DiagnosticsStore.shared.record("runtime", "workspace_cache_key_remove_failed") }
        do {
          try custody.deleteKek(
            accountId: accountId, namespace: workspaceId, keyId: "e2ee-dek-v1"
          )
        } catch { DiagnosticsStore.shared.record("runtime", "workspace_kek_remove_failed") }
        continuation.resume()
      }
    }
  }

  // RepoEngine namespaces use hex(UTF8(workspaceId)), not a path supplied by the service.
  static func removeRustWorkspace(_ workspaceId: String, root: URL = StorageProtection.rustRepoDirectory()) throws {
    guard !workspaceId.isEmpty else { return }
    let directory = root.appendingPathComponent("repo/namespaces", isDirectory: true)
    let fm = FileManager.default
    guard fm.fileExists(atPath: directory.path) else { return }
    let stem = "ns_" + workspaceId.utf8.map { String(format: "%02x", $0) }.joined()
    let files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
    for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
      let name = file.lastPathComponent
      guard ["", "-wal", "-shm", "-journal"].contains(where: { suffix in
        name == stem + ".sqlite3" + suffix || (name.hasPrefix(stem + ".search") && name.hasSuffix(".sqlite3" + suffix))
      }) else { continue }
      try fm.removeItem(at: file)
    }
  }

  @MainActor
  private static func clearWebStorage() async {
    let pending = "lody.runtime.pendingIndexedDBClear"
    UserDefaults.standard.set(true, forKey: pending)
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      var waiting = true
      let timeout = Task { @MainActor in
        try? await Task.sleep(for: .seconds(5))
        guard waiting else { return }
        waiting = false
        DiagnosticsStore.shared.record("runtime", "indexeddb_clear_timeout")
        continuation.resume()
      }
      WKWebsiteDataStore.default().removeData(
        ofTypes: [WKWebsiteDataTypeIndexedDBDatabases, WKWebsiteDataTypeLocalStorage], modifiedSince: .distantPast
      ) {
        UserDefaults.standard.removeObject(forKey: pending)
        guard waiting else { return }
        waiting = false
        timeout.cancel()
        continuation.resume()
      }
    }
  }
}
