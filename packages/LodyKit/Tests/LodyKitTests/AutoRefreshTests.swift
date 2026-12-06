import LodyCore
import UIKit
import XCTest
@testable import LodyKit

@MainActor
final class AutoRefreshTests: XCTestCase {
  private struct TransientFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
  }

  private actor DelayRecorder {
    private(set) var values: [Duration] = []
    func record(_ value: Duration) { values.append(value) }
    func reset() { values.removeAll() }
  }

  private final class SleepGate: @unchecked Sendable {
    private let lock = NSLock()
    private var waiters: [CheckedContinuation<Void, Error>] = []
    private var startedHandlers: [CheckedContinuation<Void, Never>] = []
    private var startedCount = 0

    func sleep(_ duration: Duration) async throws {
      try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
          lock.lock()
          startedCount += 1
          let handlers = startedHandlers
          startedHandlers.removeAll()
          waiters.append(continuation)
          lock.unlock()
          for handler in handlers { handler.resume() }
        }
      } onCancel: {
        lock.lock()
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        for waiter in pending { waiter.resume(throwing: CancellationError()) }
      }
    }

    func waitUntilSleeping() async {
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        lock.lock()
        if startedCount > 0 {
          startedCount -= 1
          lock.unlock()
          continuation.resume()
        } else {
          startedHandlers.append(continuation)
          lock.unlock()
        }
      }
    }

    func releaseNext() {
      lock.lock()
      let waiter = waiters.isEmpty ? nil : waiters.removeFirst()
      lock.unlock()
      waiter?.resume()
    }
  }

  private static func validPNGData() -> Data {
    let image = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { context in
      UIColor.systemBlue.setFill()
      context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
    }
    return image.pngData()!
  }

  private nonisolated static func httpResponse(url: URL, statusCode: Int) -> HTTPURLResponse {
    HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: nil, headerFields: nil)!
  }

  // MARK: - AutoRefreshLoader

  func testLoaderRetriesRetryableOutcomeAndTransientErrorWithTransientReadDelays() async {
    let recorder = DelayRecorder()
    let loader = AutoRefreshLoader(policy: .transientRead) { duration in
      await recorder.record(duration)
    }

    var attempts = 0
    let finished = expectation(description: "loader recovers")
    var delivered: Result<String, Error>?
    var deliveredRetryable: Bool?

    loader.load(
      run: {
        attempts += 1
        if attempts == 1 { return .retryable("stale") }
        if attempts == 2 { throw TransientFailure(message: "timeout") }
        return .complete("fresh")
      },
      onComplete: { result, retryable in
        delivered = result
        deliveredRetryable = retryable
        finished.fulfill()
      }
    )

    await fulfillment(of: [finished], timeout: 5)
    let delays = await recorder.values
    XCTAssertEqual(attempts, 3)
    XCTAssertEqual(delays, [.seconds(1), .seconds(2)])
    XCTAssertEqual(try? delivered?.get(), "fresh")
    XCTAssertEqual(deliveredRetryable, false)
    XCTAssertFalse(loader.isLoading)
  }

  func testLoaderFailsImmediatelyOnTerminalOutcomeAndTypedDownloadErrorWithoutForegroundRearm() async {
    let recorder = DelayRecorder()
    let loader = AutoRefreshLoader(policy: .transientRead) { duration in
      await recorder.record(duration)
    }

    // 1. Terminal outcome does not retry and does not re-arm on foreground.
    var terminalAttempts = 0
    let terminalDone = expectation(description: "terminal outcome finishes")
    var terminalRetryable: Bool?
    loader.load(
      run: { () async throws -> AutoRefreshOutcome<String> in
        terminalAttempts += 1
        return .terminal("base_unavailable")
      },
      onComplete: { _, retryable in
        terminalRetryable = retryable
        terminalDone.fulfill()
      }
    )
    await fulfillment(of: [terminalDone], timeout: 5)
    XCTAssertEqual(terminalAttempts, 1)
    XCTAssertEqual(terminalRetryable, false)
    NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    XCTAssertEqual(terminalAttempts, 1, "Terminal outcome must never re-arm on foreground")

    // 2. Typed non-retryable SessionAttachments.DownloadError (e.g. 404/403) fails in 1 attempt and never re-arms.
    var downloadAttempts = 0
    let downloadDone = expectation(description: "download error finishes")
    var downloadRetryable: Bool?
    loader.load(
      run: { () async throws -> AutoRefreshOutcome<String> in
        downloadAttempts += 1
        throw SessionAttachments.DownloadError(message: "Permission denied", isAutoRefreshRetryable: false)
      },
      onComplete: { _, retryable in
        downloadRetryable = retryable
        downloadDone.fulfill()
      }
    )
    await fulfillment(of: [downloadDone], timeout: 5)
    let delays = await recorder.values
    XCTAssertEqual(downloadAttempts, 1)
    XCTAssertTrue(delays.isEmpty)
    XCTAssertEqual(downloadRetryable, false)
    NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    XCTAssertEqual(downloadAttempts, 1, "Non-retryable DownloadError must never re-arm on foreground")
  }

  func testLoaderExhaustedRetryableFailureRearmsOnForegroundAndRecovers() async {
    let recorder = DelayRecorder()
    let loader = AutoRefreshLoader(policy: .transientRead) { duration in
      await recorder.record(duration)
    }

    var attempts = 0
    var shouldSucceed = false
    let exhausted = expectation(description: "initial retry budget exhausted")
    let recovered = expectation(description: "foreground rearm recovers")
    var exhaustedRetryable: Bool?
    var recoveredValue: String?

    loader.load(
      run: { () async throws -> AutoRefreshOutcome<String> in
        attempts += 1
        if shouldSucceed { return .complete("recovered") }
        throw TransientFailure(message: "network offline")
      },
      onComplete: { result, retryable in
        if !shouldSucceed {
          exhaustedRetryable = retryable
          exhausted.fulfill()
        } else {
          recoveredValue = try? result.get()
          recovered.fulfill()
        }
      }
    )

    await fulfillment(of: [exhausted], timeout: 5)
    let initialDelays = await recorder.values
    XCTAssertEqual(attempts, 5)
    XCTAssertEqual(initialDelays, [.seconds(1), .seconds(2), .seconds(4), .seconds(8)])
    XCTAssertEqual(exhaustedRetryable, true)

    shouldSucceed = true
    NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    await fulfillment(of: [recovered], timeout: 5)
    XCTAssertEqual(attempts, 6)
    XCTAssertEqual(recoveredValue, "recovered")

    // Once recovered, subsequent foreground notifications must not reload.
    NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    XCTAssertEqual(attempts, 6)
  }

  func testLoaderCancelAndDeallocationPreventRetriesAndCallbacks() async {
    let cancelGate = SleepGate()
    let cancelledLoader = AutoRefreshLoader(policy: .transientRead) { duration in
      try await cancelGate.sleep(duration)
    }

    var cancelledCallbacks = 0
    cancelledLoader.load(
      run: { () async throws -> AutoRefreshOutcome<String> in
        throw TransientFailure(message: "offline")
      },
      onComplete: { _, _ in
        cancelledCallbacks += 1
      }
    )
    await cancelGate.waitUntilSleeping()
    cancelledLoader.cancel()
    NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    XCTAssertEqual(cancelledCallbacks, 0)
    XCTAssertFalse(cancelledLoader.isLoading)

    let deinitGate = SleepGate()
    var deinitCallbacks = 0
    var ephemeral: AutoRefreshLoader? = AutoRefreshLoader(policy: .transientRead) { duration in
      try await deinitGate.sleep(duration)
    }
    ephemeral?.load(
      run: { () async throws -> AutoRefreshOutcome<String> in
        throw TransientFailure(message: "offline")
      },
      onComplete: { _, _ in
        deinitCallbacks += 1
      }
    )
    await deinitGate.waitUntilSleeping()
    ephemeral = nil
    NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    XCTAssertEqual(deinitCallbacks, 0)
  }

  // MARK: - ChatRemoteImageLoader

  func testRemoteImageLoaderFallsBackImmediatelyOnThumbnail404WithoutBackoff() async {
    let recorder = DelayRecorder()
    let png = Self.validPNGData()
    let thumbnail = URL(string: "https://example.test/thumb.png")!
    let original = URL(string: "https://example.test/orig.png")!
    var requested: [URL] = []

    let loader = ChatRemoteImageLoader(
      policy: .media,
      sleep: { duration in await recorder.record(duration) },
      fetch: { request in
        let url = request.url!
        await MainActor.run { requested.append(url) }
        if url == thumbnail {
          return (Data(), Self.httpResponse(url: url, statusCode: 404))
        }
        return (png, Self.httpResponse(url: url, statusCode: 200))
      },
      tokenProvider: { "test-token" }
    )

    let loaded = expectation(description: "original fallback loaded")
    loader.load(urls: [thumbnail, original]) { state in
      if case .loaded = state { loaded.fulfill() }
    }

    await fulfillment(of: [loaded], timeout: 5)
    let delays = await recorder.values
    XCTAssertEqual(requested, [thumbnail, original])
    XCTAssertTrue(delays.isEmpty, "Thumbnail 404 must fall back to original immediately without backoff")
  }

  func testRemoteImageLoaderRetries503WithMediaBackoffAndRecovers() async {
    let recorder = DelayRecorder()
    let png = Self.validPNGData()
    let thumbnail = URL(string: "https://example.test/thumb.png")!
    let original = URL(string: "https://example.test/orig.png")!
    var calls = 0

    let loader = ChatRemoteImageLoader(
      policy: .media,
      sleep: { duration in await recorder.record(duration) },
      fetch: { request in
        let url = request.url!
        let call = await MainActor.run { () -> Int in
          calls += 1
          return calls
        }
        if call <= 2 {
          return (Data(), Self.httpResponse(url: url, statusCode: 503))
        }
        return (png, Self.httpResponse(url: url, statusCode: 200))
      },
      tokenProvider: { "test-token" }
    )

    let loaded = expectation(description: "503 recovers after media backoff")
    loader.load(urls: [thumbnail, original]) { state in
      if case .loaded = state { loaded.fulfill() }
    }

    await fulfillment(of: [loaded], timeout: 5)
    let delays = await recorder.values
    XCTAssertEqual(calls, 3)
    XCTAssertEqual(delays, [.seconds(1)])
  }

  func testRemoteImageLoaderFailsTerminallyOn403AndInvalidBytesWithoutForegroundRearm() async {
    let recorder = DelayRecorder()
    let url = URL(string: "https://example.test/image.png")!

    // 1. HTTP 403 fails terminally in 1 attempt and does not re-arm on foreground.
    var forbiddenCalls = 0
    let forbiddenLoader = ChatRemoteImageLoader(
      policy: .media,
      sleep: { duration in await recorder.record(duration) },
      fetch: { request in
        await MainActor.run { forbiddenCalls += 1 }
        return (Data(), Self.httpResponse(url: request.url!, statusCode: 403))
      },
      tokenProvider: { "test-token" }
    )
    let forbiddenDone = expectation(description: "403 fails terminally")
    var forbiddenRetryable: Bool?
    forbiddenLoader.load(urls: [url]) { state in
      if case .failed(let retryable) = state {
        forbiddenRetryable = retryable
        forbiddenDone.fulfill()
      }
    }
    await fulfillment(of: [forbiddenDone], timeout: 5)
    XCTAssertEqual(forbiddenCalls, 1)
    XCTAssertEqual(forbiddenRetryable, false)
    NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    XCTAssertEqual(forbiddenCalls, 1)

    // 2. HTTP 200 with invalid image bytes fails terminally without retry or foreground re-arm.
    var corruptCalls = 0
    let corruptLoader = ChatRemoteImageLoader(
      policy: .media,
      sleep: { duration in await recorder.record(duration) },
      fetch: { request in
        await MainActor.run { corruptCalls += 1 }
        return (Data("not-an-image".utf8), Self.httpResponse(url: request.url!, statusCode: 200))
      },
      tokenProvider: { "test-token" }
    )
    let corruptDone = expectation(description: "corrupt bytes fail terminally")
    var corruptRetryable: Bool?
    corruptLoader.load(urls: [url]) { state in
      if case .failed(let retryable) = state {
        corruptRetryable = retryable
        corruptDone.fulfill()
      }
    }
    await fulfillment(of: [corruptDone], timeout: 5)
    let delays = await recorder.values
    XCTAssertEqual(corruptCalls, 1)
    XCTAssertEqual(corruptRetryable, false)
    XCTAssertTrue(delays.isEmpty)
    NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    XCTAssertEqual(corruptCalls, 1)
  }

  func testRemoteImageLoaderCancelClearsPendingRetrySoForegroundDoesNotOverwriteState() async {
    let url = URL(string: "https://example.test/retryable.png")!
    var calls = 0

    let loader = ChatRemoteImageLoader(
      policy: .media,
      sleep: { _ in },
      fetch: { request in
        await MainActor.run { calls += 1 }
        return (Data(), Self.httpResponse(url: request.url!, statusCode: 503))
      },
      tokenProvider: { "test-token" }
    )

    let exhausted = expectation(description: "media retry budget exhausted")
    var postCancelEvents = 0
    var cancelled = false
    loader.load(urls: [url]) { state in
      if cancelled {
        postCancelEvents += 1
        return
      }
      if case .failed(let retryable) = state {
        XCTAssertTrue(retryable)
        exhausted.fulfill()
      }
    }
    await fulfillment(of: [exhausted], timeout: 5)
    let callsBeforeCancel = calls
    XCTAssertEqual(callsBeforeCancel, 6)

    cancelled = true
    loader.cancel()
    NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    XCTAssertEqual(calls, callsBeforeCancel)
    XCTAssertEqual(postCancelEvents, 0)
  }

  // MARK: - MentionCatalogStore

  func testMentionCatalogStoreAutoRetriesFailedAndIncompleteCategories() async {
    MentionFileCache.clear()
    let recorder = DelayRecorder()
    var calls = 0
    let completed = expectation(description: "role category completes")

    let service = MentionService { _, category in
      guard category == "role" else {
        return MentionCatalog(items: [], truncated: false, incomplete: false)
      }
      calls += 1
      if calls == 1 {
        throw TransientFailure(message: "not_ready")
      }
      if calls == 2 {
        return MentionCatalog(items: [], truncated: false, incomplete: true)
      }
      return MentionCatalog(
        items: [MentionItem(path: "role-1", name: "Reviewer", kind: .role, subtitle: "", insertText: "@role:role-1", emoji: "🔍", revision: nil)],
        truncated: false,
        incomplete: false
      )
    }

    let store = MentionCatalogStore(
      source: MentionSource(workspaceId: "ws-1", sessionId: "s-1"),
      service: service,
      retrySleep: { duration in await recorder.record(duration) },
      runtimeWorkspace: { "ws-1" }
    )
    store.changed = {
      if store.catalog("role")?.incomplete == false, !store.isRetrying("role") {
        completed.fulfill()
      }
    }

    _ = try? await store.load("role")
    await fulfillment(of: [completed], timeout: 5)

    let delays = await recorder.values
    XCTAssertEqual(calls, 3)
    XCTAssertEqual(delays, [.seconds(1), .seconds(2)])
    XCTAssertEqual(store.catalog("role")?.items.map(\.path), ["role-1"])
    XCTAssertEqual(store.catalog("role")?.incomplete, false)
    XCTAssertFalse(store.isRetrying("role"))
  }

  func testMentionCatalogStoreDoesNotAutoRetryIncompleteFileCatalog() async {
    MentionFileCache.clear()
    let recorder = DelayRecorder()
    var fileCalls = 0

    let service = MentionService { _, category in
      if category == "file" {
        fileCalls += 1
        return MentionCatalog(
          items: [MentionItem(path: "README.md", name: "README.md", kind: .file, subtitle: "", insertText: "@README.md", emoji: nil, revision: nil)],
          truncated: false,
          incomplete: true
        )
      }
      return MentionCatalog(items: [], truncated: false, incomplete: false)
    }

    let store = MentionCatalogStore(
      source: MentionSource(workspaceId: "ws-1", sessionId: "s-1"),
      service: service,
      retrySleep: { duration in await recorder.record(duration) },
      runtimeWorkspace: { "ws-1" }
    )

    let result = try? await store.load("file")
    XCTAssertEqual(result?.incomplete, true)
    XCTAssertEqual(fileCalls, 1)
    XCTAssertFalse(store.isRetrying("file"))

    // Runtime events and foreground resume must never re-fetch deterministic incomplete file catalogs.
    NotificationCenter.default.post(name: .lodyDataRuntimeEvent, object: nil, userInfo: ["state": "offline"])
    NotificationCenter.default.post(name: .lodyDataRuntimeEvent, object: nil, userInfo: ["state": "live", "reason": "synced"])
    NotificationCenter.default.post(name: .lodyDataRuntimeEvent, object: nil, userInfo: ["state": "live", "creationOptionsChanged": true])
    NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    try? await Task.sleep(for: .milliseconds(50))

    let delays = await recorder.values
    XCTAssertEqual(fileCalls, 1)
    XCTAssertTrue(delays.isEmpty)
  }

  func testMentionCatalogStoreIgnoresSessionCatalogAndRepeatedLiveEventsAndRearmsOnlyOnTransition() async {
    MentionFileCache.clear()
    let recorder = DelayRecorder()
    var permissionCalls = 0
    var invalidFileCalls = 0
    var roleCalls = 0
    var roleShouldComplete = false
    let roleExhausted = expectation(description: "incomplete role category exhausts initial retries")
    let roleRecovered = expectation(description: "offline to live transition rearms exhausted incomplete category")

    let service = MentionService { _, category in
      if category == "issue" {
        permissionCalls += 1
        throw TransientFailure(message: "permission_denied")
      }
      if category == "file" {
        invalidFileCalls += 1
        throw TransientFailure(message: "invalid_file_list")
      }
      if category == "role" {
        roleCalls += 1
        if roleShouldComplete {
          return MentionCatalog(
            items: [MentionItem(path: "role-1", name: "Reviewer", kind: .role, subtitle: "", insertText: "@role:role-1", emoji: "🔍", revision: nil)],
            truncated: false,
            incomplete: false
          )
        }
        return MentionCatalog(items: [], truncated: false, incomplete: true)
      }
      return MentionCatalog(items: [], truncated: false, incomplete: false)
    }

    let store = MentionCatalogStore(
      source: MentionSource(workspaceId: "ws-1", sessionId: "s-1"),
      service: service,
      retrySleep: { duration in await recorder.record(duration) },
      runtimeWorkspace: { "ws-1" }
    )

    // Non-retryable failures fail once and never re-arm.
    _ = try? await store.load("issue")
    _ = try? await store.load("file")
    XCTAssertEqual(permissionCalls, 1)
    XCTAssertEqual(invalidFileCalls, 1)
    XCTAssertFalse(store.isRetrying("issue"))
    XCTAssertFalse(store.isRetrying("file"))

    // Seed runtime phase as already live via a routine catalog event.
    NotificationCenter.default.post(name: .lodyDataRuntimeEvent, object: nil, userInfo: ["state": "live", "reason": "catalog"])

    store.changed = {
      if !roleShouldComplete, roleCalls == 5, !store.isRetrying("role") {
        roleExhausted.fulfill()
      } else if roleShouldComplete, store.catalog("role")?.incomplete == false, !store.isRetrying("role") {
        roleRecovered.fulfill()
      }
    }

    _ = try? await store.load("role")
    await fulfillment(of: [roleExhausted], timeout: 5)
    XCTAssertEqual(roleCalls, 5)
    XCTAssertFalse(store.isRetrying("role"))

    // High-frequency session flushes, routine catalog updates while already live, and repeated live events must NOT re-arm.
    NotificationCenter.default.post(name: .lodyDataRuntimeEvent, object: nil, userInfo: ["state": "live", "sessionId": "s-1", "session": "{}"])
    NotificationCenter.default.post(name: .lodyDataRuntimeEvent, object: nil, userInfo: ["state": "live", "reason": "catalog"])
    NotificationCenter.default.post(name: .lodyDataRuntimeEvent, object: nil, userInfo: ["state": "live"])
    try? await Task.sleep(for: .milliseconds(50))
    XCTAssertEqual(roleCalls, 5, "Session flushes, routine catalog publishes, and repeated live events must not re-arm")

    // A genuine offline -> live transition via catalog (reason == "catalog") MUST still re-arm.
    roleShouldComplete = true
    NotificationCenter.default.post(name: .lodyDataRuntimeEvent, object: nil, userInfo: ["state": "offline"])
    NotificationCenter.default.post(name: .lodyDataRuntimeEvent, object: nil, userInfo: ["state": "live", "reason": "catalog"])
    await fulfillment(of: [roleRecovered], timeout: 5)
    XCTAssertEqual(roleCalls, 6)
    XCTAssertEqual(permissionCalls, 1, "Non-retryable permission_denied must never re-arm")
    XCTAssertEqual(invalidFileCalls, 1, "Non-retryable invalid_file_list must never re-arm")
    XCTAssertEqual(store.catalog("role")?.items.map(\.path), ["role-1"])
  }

  func testMentionCatalogStoreRearmsOnCreationOptionsChangedEvenWithStickyCatalogReasonAndGuardsEnsureFileAfterFailure() async {
    MentionFileCache.clear()
    var roleCalls = 0
    var fileCalls = 0
    var roleShouldComplete = false
    let roleExhausted = expectation(description: "role exhausts initial retries")
    let roleRecovered = expectation(description: "creationOptionsChanged with sticky catalog reason rearms role")

    let service = MentionService { _, category in
      if category == "file" {
        fileCalls += 1
        throw TransientFailure(message: "invalid_file_list")
      }
      if category == "role" {
        roleCalls += 1
        if roleShouldComplete {
          return MentionCatalog(
            items: [MentionItem(path: "role-2", name: "Builder", kind: .role, subtitle: "", insertText: "@role:role-2", emoji: nil, revision: nil)],
            truncated: false,
            incomplete: false
          )
        }
        return MentionCatalog(items: [], truncated: false, incomplete: true)
      }
      return MentionCatalog(items: [], truncated: false, incomplete: false)
    }

    let store = MentionCatalogStore(
      source: MentionSource(workspaceId: "ws-1", sessionId: "s-1"),
      service: service,
      retrySleep: { _ in },
      runtimeWorkspace: { "ws-1" },
      runtimePhase: { "live" }
    )

    // Non-retryable file failure must NOT be re-triggered by subsequent ensureFileCatalogLoaded() calls.
    _ = try? await store.load("file")
    XCTAssertEqual(fileCalls, 1)
    store.ensureFileCatalogLoaded()
    await Task.yield()
    XCTAssertEqual(fileCalls, 1, "ensureFileCatalogLoaded() must not re-fire after a non-retryable failure")

    store.changed = {
      if !roleShouldComplete, roleCalls == 5, !store.isRetrying("role") {
        roleExhausted.fulfill()
      } else if roleShouldComplete, store.catalog("role")?.incomplete == false, !store.isRetrying("role") {
        roleRecovered.fulfill()
      }
    }
    _ = try? await store.load("role")
    await fulfillment(of: [roleExhausted], timeout: 5)

    // DataRuntime.emitStatus(["creationOptionsChanged": true]) inherits sticky reason == "catalog" from status().
    roleShouldComplete = true
    NotificationCenter.default.post(
      name: .lodyDataRuntimeEvent,
      object: nil,
      userInfo: ["state": "live", "reason": "catalog", "creationOptionsChanged": true]
    )
    await fulfillment(of: [roleRecovered], timeout: 5)
    XCTAssertEqual(roleCalls, 6)
    XCTAssertEqual(store.catalog("role")?.items.map(\.path), ["role-2"])
  }

  func testMentionCatalogStorePreloadSkipsFileAndLazyLoadUsesCache() async {
    MentionFileCache.clear()
    var requested: [String] = []
    let fileLoaded = expectation(description: "file loaded on demand")

    let service = MentionService { _, category in
      requested.append(category)
      if category == "file" {
        return MentionCatalog(
          items: [MentionItem(path: "App.swift", name: "App.swift", kind: .file, subtitle: "", insertText: "@App.swift", emoji: nil, revision: nil)],
          truncated: false,
          incomplete: false
        )
      }
      return MentionCatalog(items: [], truncated: false, incomplete: false)
    }

    let source = MentionSource(workspaceId: "ws-1", sessionId: "s-1")
    let store = MentionCatalogStore(
      source: source,
      userId: "user-1",
      service: service,
      retrySleep: { _ in },
      runtimeWorkspace: { "ws-1" }
    )
    store.preload()
    try? await Task.sleep(for: .milliseconds(50))
    XCTAssertFalse(requested.contains("file"), "preload() must not eagerly fetch the file catalog")

    store.changed = {
      if store.catalog("file")?.items.map(\.path) == ["App.swift"] {
        fileLoaded.fulfill()
      }
    }
    store.ensureFileCatalogLoaded()
    await fulfillment(of: [fileLoaded], timeout: 5)
    XCTAssertEqual(requested.filter { $0 == "file" }.count, 1)

    // A second store for the same scope reuses MentionFileCache without another RPC.
    let second = MentionCatalogStore(
      source: source,
      userId: "user-1",
      service: service,
      retrySleep: { _ in },
      runtimeWorkspace: { "ws-1" }
    )
    second.ensureFileCatalogLoaded()
    XCTAssertEqual(second.catalog("file")?.items.map(\.path), ["App.swift"])
    XCTAssertEqual(requested.filter { $0 == "file" }.count, 1)
  }
}
