import Foundation
import UIKit

/// Bounded in-memory cache keeping active device and browser previews alive across switches.
/// Capability URLs and tokens live strictly in memory — never persisted to disk.
@MainActor
final class SessionPreviewCache {
  static let shared = SessionPreviewCache()
  static let maxDevices = 4, maxBrowsers = 4
  static let defaultBrowserTTL: TimeInterval = 60 * 60

  struct SessionKey: Hashable, Sendable { let workspaceId, userId, sessionId: String }
  struct DeviceKey: Hashable, Sendable { let session: SessionKey; let platform: DevicePlatform }

  final class BrowserEntry {
    var url: URL; var expiresAt: Date; let controller: BrowserPreviewController
    init(url: URL, expiresAt: Date, controller: BrowserPreviewController) { self.url = url; self.expiresAt = expiresAt; self.controller = controller }
    func isValid(at now: Date = Date()) -> Bool { expiresAt > now }
  }

  private final class DeviceEntry {
    let store: SessionSimulator; var stream: SimulatorStreamView?
    init(store: SessionSimulator) { self.store = store }
  }

  private struct BoundedCache<Key: Hashable, Value> {
    let limit: Int
    var entries: [Key: Value] = [:], order: [Key] = []
    subscript(key: Key) -> Value? { entries[key] }
    mutating func touch(_ key: Key) { order.removeAll { $0 == key }; order.append(key) }
    mutating func get(_ key: Key) -> Value? { guard let v = entries[key] else { return nil }; touch(key); return v }
    @discardableResult mutating func remove(_ key: Key) -> Value? { order.removeAll { $0 == key }; return entries.removeValue(forKey: key) }
    mutating func set(_ value: Value, for key: Key, preferEvict: ((Value) -> Bool)? = nil, onEvict: (Value) -> Void) {
      entries[key] = value; touch(key)
      while entries.count > limit {
        let victim = preferEvict.flatMap { p in order.first { $0 != key && entries[$0].map(p) == true } } ?? order.first { $0 != key }
        guard let victim, let evicted = remove(victim) else { break }
        onEvict(evicted)
      }
    }
    mutating func removeAll(where pred: (Key) -> Bool, onEvict: (Value) -> Void) {
      for k in Array(entries.keys) where pred(k) { if let v = remove(k) { onEvict(v) } }
    }
    mutating func clear(onEvict: (Value) -> Void) { entries.values.forEach(onEvict); entries.removeAll(); order.removeAll() }
  }

  private var devices = BoundedCache<DeviceKey, DeviceEntry>(limit: maxDevices)
  private var browsers = BoundedCache<SessionKey, BrowserEntry>(limit: maxBrowsers)
  private var memoryObserver: NSObjectProtocol?

  init(observeMemoryWarning: Bool = true) {
    if observeMemoryWarning {
      memoryObserver = NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.clearAll() }
      }
    }
  }

  isolated deinit { if let memoryObserver { NotificationCenter.default.removeObserver(memoryObserver) } }

  func device(for key: DeviceKey, create: () -> SessionSimulator) -> SessionSimulator {
    if let existing = devices.get(key) { syncDeviceStream(for: key, entry: existing); return existing.store }
    let store = create(), entry = DeviceEntry(store: store)
    devices.set(entry, for: key, preferEvict: { !$0.store.running }, onEvict: teardownDevice)
    store.onStop = { [weak self] in self?.removeDevice(for: key) }
    store.watch(self) { [weak self] in if let self, let cur = devices[key] { syncDeviceStream(for: key, entry: cur) } }
    syncDeviceStream(for: key, entry: entry)
    return store
  }

  func cachedDevice(for key: DeviceKey) -> SessionSimulator? { devices[key]?.store }
  func isDeviceCached(_ store: SessionSimulator) -> Bool { devices.entries.values.contains { $0.store === store } }
  func removeDevice(for key: DeviceKey) { if let entry = devices.remove(key) { teardownDevice(entry) } }

  private func syncDeviceStream(for key: DeviceKey, entry: DeviceEntry) {
    if let source = entry.store.streamSource {
      if let next = SimulatorStreamView.shared(source), entry.stream !== next {
        releaseStream(entry.stream); next.isRetainedByCache = true; entry.stream = next
      }
      devices.touch(key)
    } else if !entry.store.running {
      releaseStream(entry.stream); entry.stream = nil
    }
  }

  private func teardownDevice(_ entry: DeviceEntry) {
    releaseStream(entry.stream); entry.stream = nil; entry.store.onStop = nil; entry.store.finish()
  }

  private func releaseStream(_ stream: SimulatorStreamView?) { stream?.isRetainedByCache = false; stream?.stop() }

  func cachedBrowser(for key: SessionKey) -> BrowserEntry? { browsers[key] }
  func browser(for key: SessionKey) -> BrowserEntry? { browsers.get(key) }
  func removeBrowser(for key: SessionKey) { browsers.remove(key)?.controller.teardown() }

  @discardableResult
  func storeBrowser(url: URL, expiresAt: Date, controller: BrowserPreviewController, for key: SessionKey) -> BrowserEntry {
    if let existing = browsers[key], existing.controller !== controller { existing.controller.teardown() }
    let entry = BrowserEntry(url: url, expiresAt: expiresAt, controller: controller)
    browsers.set(entry, for: key) { $0.controller.teardown() }
    return entry
  }

  func updateBrowser(for key: SessionKey, url: URL, expiresAt: Date) {
    guard let entry = browsers.get(key) else { return }
    entry.url = url; entry.expiresAt = expiresAt
  }

  func clearOutside(workspaceId: String, userId: String) {
    devices.removeAll(where: { $0.session.workspaceId != workspaceId || $0.session.userId != userId }, onEvict: teardownDevice)
    browsers.removeAll(where: { $0.workspaceId != workspaceId || $0.userId != userId }) { $0.controller.teardown() }
  }

  func clearAll() { devices.clear(onEvict: teardownDevice); browsers.clear { $0.controller.teardown() } }

  private static let tokenParam = "__lody_preview_token"
  private static let tunnelHostRegex = try! NSRegularExpression(pattern: "^[a-z0-9]+(?:-[a-z0-9]+)*\\.trycloudflare\\.com$")

  static func validatedPreviewURL(_ raw: String?) -> URL? {
    guard let raw, let url = URL(string: raw), url.scheme == "https",
          url.user == nil, url.password == nil, url.port == nil, let host = url.host,
          tunnelHostRegex.firstMatch(in: host, range: NSRange(host.startIndex..<host.endIndex, in: host)) != nil else { return nil }
    return url
  }

  static func resolveExpiresAt(_ expiresAtMs: Double?, now: Date = Date()) -> Date {
    if let ms = expiresAtMs, ms.isFinite, ms > 0 { return Date(timeIntervalSince1970: ms / 1000) }
    return now.addingTimeInterval(defaultBrowserTTL)
  }

  static func mergedPreviewURL(newBase: URL, previousPage: URL?) -> URL {
    guard let previousPage, var next = URLComponents(url: newBase, resolvingAgainstBaseURL: false),
          let prev = URLComponents(url: previousPage, resolvingAgainstBaseURL: false) else { return newBase }
    let path = prev.percentEncodedPath
    if !path.isEmpty, path.hasPrefix("/"), !path.hasPrefix("//") { next.percentEncodedPath = path }
    let query = (prev.queryItems ?? []).filter { $0.name != tokenParam } + (next.queryItems ?? []).filter { $0.name == tokenParam }
    next.queryItems = query.isEmpty ? nil : query
    next.fragment = prev.fragment
    guard let merged = next.url, merged.scheme == newBase.scheme, merged.host == newBase.host, merged.port == newBase.port else { return newBase }
    return merged
  }
}
