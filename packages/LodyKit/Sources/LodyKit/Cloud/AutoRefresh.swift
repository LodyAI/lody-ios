import Foundation
#if canImport(UIKit)
import UIKit
#endif

typealias AutoRefreshSleep = @Sendable (Duration) async throws -> Void

/// Owns `NotificationCenter` tokens and removes them automatically on deallocation.
final class NotificationObservers {
  private var tokens: [NSObjectProtocol] = []

  func add(_ token: NSObjectProtocol) {
    tokens.append(token)
  }

  @MainActor
  func observe(
    _ name: Notification.Name,
    object: Any? = nil,
    using handler: @escaping @MainActor () -> Void
  ) {
    tokens.append(
      NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { _ in
        MainActor.assumeIsolated { handler() }
      }
    )
  }

  deinit {
    for token in tokens {
      NotificationCenter.default.removeObserver(token)
    }
  }
}

enum AutoRefreshPolicy: Equatable, Sendable {
  /// Ongoing live conversation reconnection while foreground-visible: 1s → 2s → 4s → 8s → 16s → 30s (capped).
  case connection
  /// Bounded retries for transient RPC/data reads in conversation sheets & mentions: 1s → 2s → 4s → 8s.
  case transientRead
  /// Bounded retries for transient conversation image/media fetches: 1s → 2s → 4s → 8s → 16s.
  case media

  var delays: [Duration] {
    switch self {
    case .connection:
      return [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(30)]
    case .transientRead:
      return [.seconds(1), .seconds(2), .seconds(4), .seconds(8)]
    case .media:
      return [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(16)]
    }
  }

  var repeatsLastDelay: Bool {
    self == .connection
  }

  /// Delay before retry `attempt` (0-based), or `nil` when bounded retries are exhausted.
  func delay(forAttempt attempt: Int) -> Duration? {
    let schedule = delays
    guard attempt >= 0, !schedule.isEmpty else { return nil }
    if attempt < schedule.count { return schedule[attempt] }
    if repeatsLastDelay { return schedule.last }
    return nil
  }
}

enum AutoRefresh {
  static let defaultSleep: AutoRefreshSleep = { duration in
    try await Task.sleep(for: duration)
  }
}

/// Domain errors that declare their own auto-refresh retryability instead of relying on message scanning.
protocol AutoRefreshClassifiableError: Error {
  var isAutoRefreshRetryable: Bool { get }
}

/// Typed outcome returned by a single read attempt inside `AutoRefreshLoader`.
enum AutoRefreshOutcome<Value> {
  case complete(Value)
  case retryable(Value)
  case terminal(Value)
}

enum AutoRefreshClassifier {
  private static let nonRetryableCodes: [String] = [
    "permission_denied",
    "unauthorized",
    "authorization_required",
    "forbidden",
    "session_archived",
    "not_found",
    "file_not_found",
    "session_not_found",
    "path_not_allowed",
    "not_a_file",
    "invalid_path",
    "too_large",
    "decode_error",
    "unsupported_protocol",
    "unsupported_binary",
    "not_changed",
    "base_unavailable",
    "not_a_git_worktree",
    "no_commits",
    "not_tracked",
    "rate_limited",
    "rate_limit",
    "not_text",
    "comment_unknown",
    "invalid_file_list",
    "invalid_skill_list",
    "invalid_skill_group",
    "invalid_project_response",
    "invalid_mention_category",
    "invalid_result",
    "invalid_params",
    "unsupported_method",
  ]

  static func isRetryableHTTPStatus(_ statusCode: Int) -> Bool {
    statusCode == 408 || statusCode == 429 || (500..<600).contains(statusCode)
  }

  static func isRetryable(_ error: Error) -> Bool {
    if error is CancellationError { return false }
    if let typed = error as? AutoRefreshClassifiableError {
      return typed.isAutoRefreshRetryable
    }
    let nsError = error as NSError
    if nsError.domain == NSURLErrorDomain {
      switch nsError.code {
      case NSURLErrorCancelled, NSURLErrorBadURL, NSURLErrorUnsupportedURL,
           NSURLErrorUserAuthenticationRequired, NSURLErrorNoPermissionsToReadFile,
           NSURLErrorFileDoesNotExist, NSURLErrorCannotDecodeRawData,
           NSURLErrorCannotDecodeContentData:
        return false
      default:
        return true
      }
    }
    let haystack = "\(error.localizedDescription) \(String(describing: error))".lowercased()
    return !containsNonRetryableCode(in: haystack)
  }

  static func containsToken(_ token: String, in text: String) -> Bool {
    let textBytes = Array(text.utf8)
    let tokenBytes = Array(token.utf8)
    guard !tokenBytes.isEmpty, textBytes.count >= tokenBytes.count else { return false }
    let limit = textBytes.count - tokenBytes.count
    var index = 0
    while index <= limit {
      var matched = true
      for offset in 0..<tokenBytes.count where textBytes[index + offset] != tokenBytes[offset] {
        matched = false
        break
      }
      if matched {
        let beforeOk = index == 0 || !isIdentifierByte(textBytes[index - 1])
        let afterIndex = index + tokenBytes.count
        let afterOk = afterIndex == textBytes.count || !isIdentifierByte(textBytes[afterIndex])
        if beforeOk && afterOk { return true }
      }
      index += 1
    }
    return false
  }

  private static func containsNonRetryableCode(in text: String) -> Bool {
    for code in nonRetryableCodes where containsToken(code, in: text) {
      return true
    }
    return false
  }

  private static func isIdentifierByte(_ byte: UInt8) -> Bool {
    (97...122).contains(byte) || (48...57).contains(byte) || byte == 95
  }
}

/// Schedules backed-off callbacks for event-driven retry loops (e.g. `SessionFeed`, `displayError`).
@MainActor
final class AutoRefreshScheduler {
  let policy: AutoRefreshPolicy
  private let sleep: AutoRefreshSleep
  private var task: Task<Void, Never>?
  private(set) var attemptCount = 0

  var isScheduled: Bool { task != nil }

  init(policy: AutoRefreshPolicy, sleep: @escaping AutoRefreshSleep = AutoRefresh.defaultSleep) {
    self.policy = policy
    self.sleep = sleep
  }

  isolated deinit {
    task?.cancel()
  }

  /// Schedules the next backed-off retry if one is not already pending and the policy has remaining attempts.
  @discardableResult
  func schedule(action: @escaping @MainActor () -> Void) -> Bool {
    guard task == nil else { return true }
    guard let wait = policy.delay(forAttempt: attemptCount) else {
      return false
    }
    attemptCount += 1
    let sleeper = sleep
    task = Task { @MainActor [weak self] in
      do {
        try await sleeper(wait)
      } catch {
        return
      }
      guard let self, !Task.isCancelled else { return }
      self.task = nil
      action()
    }
    return true
  }

  /// Cancels any pending retry without clearing the attempt counter (e.g. entering background).
  func cancel() {
    task?.cancel()
    task = nil
  }

  /// Cancels any pending retry and resets the attempt counter to zero (e.g. recovered or foreground resume).
  func reset() {
    cancel()
    attemptCount = 0
  }

  /// Resets backoff and immediately triggers `action`.
  func rearm(action: @escaping @MainActor () -> Void) {
    reset()
    action()
  }
}

/// Single-resource read loader with bounded exponential backoff and automatic foreground re-arm.
///
/// Non-type-enforced invariants:
/// - `run` must be a read-only, idempotent operation; never pass mutating writes.
/// - `onComplete` is never invoked after `cancel()` or deallocation.
/// - Foreground re-arm (`UIApplication.didBecomeActiveNotification`) only fires after a retryable failure
///   whose backoff schedule exhausted, never after `.complete`, `.terminal`, or a non-retryable error.
@MainActor
final class AutoRefreshLoader {
  private let policy: AutoRefreshPolicy
  private let sleep: AutoRefreshSleep
  private let observers = NotificationObservers()
  private var task: Task<Void, Never>?
  private var generation: UInt64 = 0
  private var needsForegroundRearm = false
  private var rearmAction: (@MainActor () -> Void)?

  var isLoading: Bool { task != nil }

  init(
    policy: AutoRefreshPolicy = .transientRead,
    sleep: @escaping AutoRefreshSleep = AutoRefresh.defaultSleep
  ) {
    self.policy = policy
    self.sleep = sleep
    #if canImport(UIKit)
    observers.observe(UIApplication.didBecomeActiveNotification) { [weak self] in
      self?.rearmIfNeeded()
    }
    #endif
  }

  isolated deinit {
    task?.cancel()
  }

  func load<Value>(
    canStart: @escaping @MainActor () -> Bool = { true },
    run: @escaping @MainActor () async throws -> AutoRefreshOutcome<Value>,
    onLoading: (@MainActor () -> Void)? = nil,
    onComplete: @escaping @MainActor (Result<Value, Error>, _ retryableFailure: Bool) -> Void
  ) {
    guard canStart() else { return }
    task?.cancel()
    generation &+= 1
    let currentGeneration = generation
    needsForegroundRearm = false
    rearmAction = { [weak self] in
      self?.load(canStart: canStart, run: run, onLoading: onLoading, onComplete: onComplete)
    }
    onLoading?()
    let policy = policy
    let sleep = sleep
    task = Task { @MainActor [weak self] in
      var attempt = 0
      while true {
        guard !Task.isCancelled, let self, self.generation == currentGeneration, canStart() else { return }
        do {
          let outcome = try await run()
          guard !Task.isCancelled, self.generation == currentGeneration, canStart() else { return }
          switch outcome {
          case .complete(let value):
            self.finish(retryableFailure: false)
            onComplete(.success(value), false)
            return
          case .terminal(let value):
            self.finish(retryableFailure: false)
            onComplete(.success(value), false)
            return
          case .retryable(let value):
            if let wait = policy.delay(forAttempt: attempt) {
              attempt += 1
              do {
                try await sleep(wait)
                continue
              } catch {
                return
              }
            }
            self.finish(retryableFailure: true)
            onComplete(.success(value), true)
            return
          }
        } catch is CancellationError {
          return
        } catch {
          guard !Task.isCancelled, self.generation == currentGeneration, canStart() else { return }
          let retryable = AutoRefreshClassifier.isRetryable(error)
          if retryable, let wait = policy.delay(forAttempt: attempt) {
            attempt += 1
            do {
              try await sleep(wait)
              continue
            } catch {
              return
            }
          }
          self.finish(retryableFailure: retryable)
          onComplete(.failure(error), retryable)
          return
        }
      }
    }
  }

  func cancel() {
    generation &+= 1
    task?.cancel()
    task = nil
    needsForegroundRearm = false
    rearmAction = nil
  }

  func waitUntilIdle() async {
    await task?.value
  }

  func rearmIfNeeded() {
    guard needsForegroundRearm, task == nil, let action = rearmAction else { return }
    action()
  }

  private func finish(retryableFailure: Bool) {
    task = nil
    needsForegroundRearm = retryableFailure
    if !retryableFailure {
      rearmAction = nil
    }
  }
}

/// Manages per-key bounded backoff schedules and tracks which keys have retryable failures eligible for re-arm.
@MainActor
final class KeyedAutoRefresh<Key: Hashable> {
  private let policy: AutoRefreshPolicy
  private let sleep: AutoRefreshSleep
  private var schedulers: [Key: AutoRefreshScheduler] = [:]
  private var retryableKeys: Set<Key> = []

  init(
    policy: AutoRefreshPolicy = .transientRead,
    sleep: @escaping AutoRefreshSleep = AutoRefresh.defaultSleep
  ) {
    self.policy = policy
    self.sleep = sleep
  }

  isolated deinit {
    for scheduler in schedulers.values {
      scheduler.cancel()
    }
  }

  func isScheduled(for key: Key) -> Bool {
    schedulers[key]?.isScheduled == true
  }

  func isRetryable(for key: Key) -> Bool {
    retryableKeys.contains(key)
  }

  /// Marks `key` as retryable and schedules its next backed-off attempt.
  /// Returns `false` once the bounded schedule is exhausted while keeping `key` eligible for re-arm.
  @discardableResult
  func schedule(for key: Key, action: @escaping @MainActor () -> Void) -> Bool {
    retryableKeys.insert(key)
    let scheduler = schedulers[key] ?? AutoRefreshScheduler(policy: policy, sleep: sleep)
    schedulers[key] = scheduler
    return scheduler.schedule(action: action)
  }

  /// Cancels any pending timer for `key`. Pass `resetAttempts: true` for fresh user/explicit reloads.
  func cancel(for key: Key, resetAttempts: Bool = false) {
    if resetAttempts {
      schedulers[key]?.reset()
      retryableKeys.remove(key)
    } else {
      schedulers[key]?.cancel()
    }
  }

  /// Clears backoff state and retryable eligibility after a successful or terminal completion.
  func clear(for key: Key) {
    schedulers[key]?.reset()
    schedulers.removeValue(forKey: key)
    retryableKeys.remove(key)
  }

  /// Resets backoff and re-runs every key in `keys` that is currently eligible for re-arm and not active.
  func rearmRetryable(
    keys: [Key],
    isActive: (Key) -> Bool,
    action: @escaping @MainActor (Key) -> Void
  ) {
    for key in keys where retryableKeys.contains(key) && !isActive(key) {
      schedulers[key]?.reset()
      retryableKeys.remove(key)
      action(key)
    }
  }

  func resetAll() {
    for scheduler in schedulers.values {
      scheduler.reset()
    }
    schedulers.removeAll()
    retryableKeys.removeAll()
  }
}
