import Foundation
import UIKit

@MainActor
protocol BackgroundTaskManaging: AnyObject, Sendable {
  func beginBackgroundTask(
    withName name: String?,
    expirationHandler handler: (@Sendable () -> Void)?
  ) -> UIBackgroundTaskIdentifier
  func endBackgroundTask(_ identifier: UIBackgroundTaskIdentifier)
}

final class UIApplicationBackgroundTaskManager: BackgroundTaskManaging {
  static let shared = UIApplicationBackgroundTaskManager()

  func beginBackgroundTask(
    withName name: String?,
    expirationHandler handler: (@Sendable () -> Void)?
  ) -> UIBackgroundTaskIdentifier {
    UIApplication.shared.beginBackgroundTask(withName: name, expirationHandler: handler)
  }

  func endBackgroundTask(_ identifier: UIBackgroundTaskIdentifier) {
    UIApplication.shared.endBackgroundTask(identifier)
  }
}

/// Coordinates anti-`0xdead10cc` background suspension, foreground resume serialization,
/// and memory-pressure trimming independently of `"Session send"` background tasks.
/// Before ending the background task, drain work and suspend Rust RepoEngine
/// and SqliteE2eeStore so SQLite WAL locks and files.lock are released.
/// Expiration shortens the drain budget but must preserve that ordering.
@MainActor
final class RuntimeLifecycleCoordinator {
  enum State: String, Equatable, Sendable {
    case foreground
    case draining
    case suspending
    case suspended
  }

  struct Scope: Equatable, Sendable {
    let owner: String
    let generation: Int
  }

  static let suspendTaskName = "lody-repo-suspend"
  static let defaultSendDrainTimeoutNanoseconds: UInt64 = 12_000_000_000
  static let defaultNormalSuspendDrainTimeoutMs: UInt64 = 4_000
  static let defaultExpiredSuspendDrainTimeoutMs: UInt64 = 500
  static let defaultPollIntervalNanoseconds: UInt64 = 50_000_000

  @MainActor private final class Drain {
    var id: UIBackgroundTaskIdentifier = .invalid
    var task: Task<Void, Never>?
  }

  private enum LifecycleState {
    case foreground
    case draining(Drain)
    case suspending
    case suspended
  }

  private let backgroundTaskManager: any BackgroundTaskManaging
  private let sendDrainTimeoutNanoseconds: UInt64
  private let normalSuspendDrainTimeoutMs: UInt64
  private let expiredSuspendDrainTimeoutMs: UInt64
  private let pollIntervalNanoseconds: UInt64

  private let hasInFlightSends: @MainActor () -> Bool
  private let onBeforeSuspend: @MainActor () -> Void
  private let onRestoreFromDrain: @MainActor () -> Void
  private let performSuspend: @MainActor (UInt64) -> Void
  private let performResume: @MainActor () -> Void
  private let performTrimMemory: @MainActor () -> Void

  private var state: LifecycleState = .foreground
  private var boundScope: Scope?

  private(set) var suspendCount = 0
  private(set) var resumeCount = 0
  private(set) var drainRestoreCount = 0

  init(
    backgroundTaskManager: any BackgroundTaskManaging = UIApplicationBackgroundTaskManager.shared,
    sendDrainTimeoutNanoseconds: UInt64 = defaultSendDrainTimeoutNanoseconds,
    normalSuspendDrainTimeoutMs: UInt64 = defaultNormalSuspendDrainTimeoutMs,
    expiredSuspendDrainTimeoutMs: UInt64 = defaultExpiredSuspendDrainTimeoutMs,
    pollIntervalNanoseconds: UInt64 = defaultPollIntervalNanoseconds,
    hasInFlightSends: @escaping @MainActor () -> Bool,
    onBeforeSuspend: @escaping @MainActor () -> Void,
    onRestoreFromDrain: @escaping @MainActor () -> Void = {},
    performSuspend: @escaping @MainActor (UInt64) -> Void,
    performResume: @escaping @MainActor () -> Void,
    performTrimMemory: @escaping @MainActor () -> Void
  ) {
    self.backgroundTaskManager = backgroundTaskManager
    self.sendDrainTimeoutNanoseconds = sendDrainTimeoutNanoseconds
    self.normalSuspendDrainTimeoutMs = normalSuspendDrainTimeoutMs
    self.expiredSuspendDrainTimeoutMs = expiredSuspendDrainTimeoutMs
    self.pollIntervalNanoseconds = pollIntervalNanoseconds
    self.hasInFlightSends = hasInFlightSends
    self.onBeforeSuspend = onBeforeSuspend
    self.onRestoreFromDrain = onRestoreFromDrain
    self.performSuspend = performSuspend
    self.performResume = performResume
    self.performTrimMemory = performTrimMemory
  }

  var currentState: State {
    switch state {
    case .foreground: .foreground
    case .draining: .draining
    case .suspending: .suspending
    case .suspended: .suspended
    }
  }

  var hasActiveSuspendTask: Bool { currentState == .draining }

  func bindScope(owner: String, generation: Int, isBackground: Bool = false) {
    resetForStop()
    boundScope = Scope(owner: owner, generation: generation)
    state = .foreground
    if isBackground {
      handleDidEnterBackground(owner: owner, generation: generation)
    }
  }

  func syncScope(owner: String, generation: Int) {
    boundScope = Scope(owner: owner, generation: generation)
  }

  func resetForStop(owner: String? = nil, generation: Int? = nil) {
    if let owner, let boundScope, boundScope.owner != owner { return }
    if let generation, let boundScope, boundScope.generation != generation { return }
    let previous = state
    state = .foreground
    boundScope = nil
    if case .draining(let drain) = previous { end(drain) }
  }

  func handleWillResignActive() {} // Only didEnterBackground suspends the runtime.

  func handleDidEnterBackground(owner: String = "", generation: Int = 0) {
    let scope = Scope(owner: owner, generation: generation)
    guard case .foreground = state, boundScope == nil || boundScope == scope else { return }
    boundScope = scope
    let drain = Drain()
    state = .draining(drain)
    onBeforeSuspend()
    guard owns(drain) else { return }

    // Expiration may race the return of beginBackgroundTask. Claim the drain
    // on MainActor and complete suspension synchronously before ending the task.
    drain.id = backgroundTaskManager.beginBackgroundTask(withName: Self.suspendTaskName) { [weak self, weak drain] in
      let expire: @MainActor @Sendable () -> Void = { [weak self, weak drain] in
        guard let self, let drain else { return }
        self.finishSuspend(drain, timeout: self.expiredSuspendDrainTimeoutMs)
      }
      if Thread.isMainThread { MainActor.assumeIsolated(expire) }
      else { DispatchQueue.main.sync { expire() } }
    }
    guard owns(drain) else { end(drain); return }
    guard hasInFlightSends(), drain.id != .invalid else {
      finishSuspend(drain, timeout: drain.id == .invalid ? expiredSuspendDrainTimeoutMs : normalSuspendDrainTimeoutMs)
      return
    }

    let deadline = ContinuousClock.now + .nanoseconds(sendDrainTimeoutNanoseconds)
    drain.task = Task { [weak self, weak drain] in
      while let self, let drain, self.owns(drain) {
        let remaining = ContinuousClock.now.duration(to: deadline)
        guard remaining > .zero, self.hasInFlightSends() else {
          self.finishSuspend(drain, timeout: self.normalSuspendDrainTimeoutMs)
          return
        }
        do { try await Task.sleep(for: min(remaining, .nanoseconds(self.pollIntervalNanoseconds))) }
        catch { return }
      }
    }
  }

  func notifyInFlightSendsChanged() {
    guard case .draining(let drain) = state, drain.id != .invalid, !hasInFlightSends() else { return }
    finishSuspend(drain, timeout: normalSuspendDrainTimeoutMs)
  }

  func handleForegroundSignal(owner: String = "", generation: Int = 0) {
    if let boundScope, boundScope != Scope(owner: owner, generation: generation) { return }
    switch state {
    case .foreground, .suspending: return
    case .draining(let drain):
      state = .foreground
      drainRestoreCount += 1
      end(drain)
      onRestoreFromDrain()
    case .suspended:
      state = .foreground
      resumeCount += 1
      performResume()
    }
  }

  func handleDidReceiveMemoryWarning() {
    performTrimMemory()
  }

  private func owns(_ drain: Drain) -> Bool {
    guard case .draining(let current) = state else { return false }
    return current === drain
  }

  private func finishSuspend(_ drain: Drain, timeout: UInt64) {
    guard owns(drain) else { return }
    state = .suspending
    suspendCount += 1
    performSuspend(timeout)
    if case .suspending = state { state = .suspended }
    end(drain)
  }

  private func end(_ drain: Drain) {
    drain.task?.cancel()
    guard drain.id != .invalid else { return }
    backgroundTaskManager.endBackgroundTask(drain.id)
    drain.id = .invalid
  }
}
