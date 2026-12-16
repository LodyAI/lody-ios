import Foundation
import UIKit

protocol BackgroundTaskManaging: AnyObject, Sendable {
  func beginBackgroundTask(
    withName name: String?,
    expirationHandler handler: (@Sendable () -> Void)?
  ) -> UIBackgroundTaskIdentifier
  func endBackgroundTask(_ identifier: UIBackgroundTaskIdentifier)
}

final class UIApplicationBackgroundTaskManager: BackgroundTaskManaging, @unchecked Sendable {
  static let shared = UIApplicationBackgroundTaskManager()

  func beginBackgroundTask(
    withName name: String?,
    expirationHandler handler: (@Sendable () -> Void)?
  ) -> UIBackgroundTaskIdentifier {
    if Thread.isMainThread {
      return MainActor.assumeIsolated {
        UIApplication.shared.beginBackgroundTask(withName: name, expirationHandler: handler)
      }
    }
    return DispatchQueue.main.sync {
      UIApplication.shared.beginBackgroundTask(withName: name, expirationHandler: handler)
    }
  }

  func endBackgroundTask(_ identifier: UIBackgroundTaskIdentifier) {
    guard identifier != .invalid else { return }
    if Thread.isMainThread {
      MainActor.assumeIsolated {
        UIApplication.shared.endBackgroundTask(identifier)
      }
      return
    }
    DispatchQueue.main.async {
      UIApplication.shared.endBackgroundTask(identifier)
    }
  }
}

/// Coordinates anti-`0xdead10cc` background suspension, foreground resume serialization,
/// and memory-pressure trimming independently of `"Session send"` background tasks.
/// Before ending the background task, drain work and suspend Rust RepoEngine
/// and SqliteE2eeStore so SQLite WAL locks and files.lock are released.
/// Expiration shortens the drain budget but must preserve that ordering.
final class RuntimeLifecycleCoordinator: @unchecked Sendable {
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

  private struct ActiveSuspend {
    let epoch: UInt64
    let scope: Scope
    var taskIdentifier: UIBackgroundTaskIdentifier
    var drainTask: Task<Void, Never>?
    var finished = false
  }

  private enum ForegroundAction {
    case ignore
    case restoreFromDrain(drain: Task<Void, Never>?, id: UIBackgroundTaskIdentifier)
    case resume(gen: UInt64, previousResume: Task<Void, Never>?, scope: Scope)
  }

  private let backgroundTaskManager: any BackgroundTaskManaging
  private let sendDrainTimeoutNanoseconds: UInt64
  private let normalSuspendDrainTimeoutMs: UInt64
  private let expiredSuspendDrainTimeoutMs: UInt64
  private let pollIntervalNanoseconds: UInt64

  private let hasInFlightSends: @MainActor () -> Bool
  private let onBeforeSuspend: @MainActor () -> Void
  private let onRestoreFromDrain: @MainActor () -> Void
  private let performSuspend: @Sendable (UInt64) -> Void
  private let performResume: @MainActor () -> Void
  private let performTrimMemory: @MainActor () -> Void

  private let stateLock = NSLock()
  private var state: State = .foreground
  private var boundScope: Scope?
  private var epoch: UInt64 = 0
  private var activeSuspend: ActiveSuspend?
  private var resumeGeneration: UInt64 = 0
  private var activeResumeTask: Task<Void, Never>?
  private var drainSignalContinuation: CheckedContinuation<Void, Never>?

  private(set) var lastSuspendDrainTimeoutMs: UInt64?
  private(set) var suspendCount = 0
  private(set) var resumeCount = 0
  private(set) var drainRestoreCount = 0
  private(set) var trimMemoryCount = 0

  init(
    backgroundTaskManager: any BackgroundTaskManaging = UIApplicationBackgroundTaskManager.shared,
    sendDrainTimeoutNanoseconds: UInt64 = defaultSendDrainTimeoutNanoseconds,
    normalSuspendDrainTimeoutMs: UInt64 = defaultNormalSuspendDrainTimeoutMs,
    expiredSuspendDrainTimeoutMs: UInt64 = defaultExpiredSuspendDrainTimeoutMs,
    pollIntervalNanoseconds: UInt64 = defaultPollIntervalNanoseconds,
    hasInFlightSends: @escaping @MainActor () -> Bool,
    onBeforeSuspend: @escaping @MainActor () -> Void,
    onRestoreFromDrain: @escaping @MainActor () -> Void = {},
    performSuspend: @escaping @Sendable (UInt64) -> Void,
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
    stateLock.withLock { state }
  }

  var isSuspended: Bool {
    stateLock.withLock { state == .suspended }
  }

  func isSuspendingOrSuspended(owner: String, generation: Int) -> Bool {
    stateLock.withLock {
      if let boundScope, boundScope != Scope(owner: owner, generation: generation) {
        return false
      }
      return state == .suspending || state == .suspended
    }
  }

  var hasActiveSuspendTask: Bool {
    stateLock.withLock { activeSuspend != nil && activeSuspend?.finished == false }
  }

  @MainActor
  func bindScope(owner: String, generation: Int, isBackground: Bool = false) {
    let cleanup = stateLock.withLock { () -> (drain: Task<Void, Never>?, id: UIBackgroundTaskIdentifier, resume: Task<Void, Never>?) in
      epoch &+= 1
      resumeGeneration &+= 1
      let drain = activeSuspend?.drainTask
      let id = Self.unfinishedTaskId(from: activeSuspend)
      activeSuspend?.finished = true
      activeSuspend = nil
      boundScope = Scope(owner: owner, generation: generation)
      state = isBackground ? .suspended : .foreground
      let cont = drainSignalContinuation
      drainSignalContinuation = nil
      cont?.resume()
      let resume = activeResumeTask
      activeResumeTask = nil
      return (drain, id, resume)
    }
    cleanup.drain?.cancel()
    cleanup.resume?.cancel()
    if cleanup.id != .invalid {
      backgroundTaskManager.endBackgroundTask(cleanup.id)
    }
  }

  @MainActor
  func syncScope(owner: String, generation: Int) {
    stateLock.withLock {
      boundScope = Scope(owner: owner, generation: generation)
    }
  }

  /// `willResignActive` only pauses UI animations; it never triggers `suspend()`.
  @MainActor
  func handleWillResignActive() {
    // Intentionally a no-op for runtime suspension.
  }

  @MainActor
  func handleDidEnterBackground(owner: String = "", generation: Int = 0) {
    let incomingScope = Scope(owner: owner, generation: generation)
    let setup = stateLock.withLock { () -> (epoch: UInt64, previousDrain: Task<Void, Never>?, previousId: UIBackgroundTaskIdentifier)? in
      if let boundScope {
        guard boundScope == incomingScope else { return nil }
      } else {
        boundScope = incomingScope
      }
      if state == .suspending || state == .suspended {
        return nil
      }
      epoch &+= 1
      let previousTask = activeSuspend?.drainTask
      let previousIdentifier = Self.unfinishedTaskId(from: activeSuspend)
      activeSuspend?.finished = true
      activeSuspend = ActiveSuspend(
        epoch: epoch,
        scope: incomingScope,
        taskIdentifier: .invalid,
        drainTask: nil,
        finished: false
      )
      state = .draining
      return (epoch, previousTask, previousIdentifier)
    }
    guard let setup else { return }
    setup.previousDrain?.cancel()
    if setup.previousId != .invalid {
      backgroundTaskManager.endBackgroundTask(setup.previousId)
    }

    onBeforeSuspend()

    let currentEpoch = setup.epoch
    let stillActiveBeforeTask = stateLock.withLock {
      state == .draining && boundScope == incomingScope && activeSuspend?.epoch == currentEpoch && activeSuspend?.finished == false
    }
    guard stillActiveBeforeTask else { return }

    let taskId = backgroundTaskManager.beginBackgroundTask(withName: Self.suspendTaskName) { [weak self] in
      self?.handleExpiration(epoch: currentEpoch, scope: incomingScope)
    }

    let stillCurrent = stateLock.withLock { () -> Bool in
      guard state == .draining,
            boundScope == incomingScope,
            activeSuspend?.epoch == currentEpoch,
            activeSuspend?.finished == false else {
        return false
      }
      activeSuspend?.taskIdentifier = taskId
      return true
    }
    guard stillCurrent else {
      if taskId != .invalid {
        backgroundTaskManager.endBackgroundTask(taskId)
      }
      return
    }

    if !hasInFlightSends() {
      finishSuspend(epoch: currentEpoch, scope: incomingScope, drainTimeoutMs: normalSuspendDrainTimeoutMs)
      return
    }

    let drainTask = Task { @MainActor [weak self] in
      guard let self else { return }
      await self.waitForSendsToDrain(epoch: currentEpoch, scope: incomingScope)
    }
    stateLock.withLock {
      if state == .draining,
         boundScope == incomingScope,
         activeSuspend?.epoch == currentEpoch,
         activeSuspend?.finished == false {
        activeSuspend?.drainTask = drainTask
      } else {
        drainTask.cancel()
      }
    }
  }

  func notifyInFlightSendsChanged() {
    let continuation: CheckedContinuation<Void, Never>? = stateLock.withLock {
      let current = drainSignalContinuation
      drainSignalContinuation = nil
      return current
    }
    continuation?.resume()
  }

  /// Serially resumes on `willEnterForeground` / `didBecomeActive`.
  @MainActor
  func handleForegroundSignal(owner: String = "", generation: Int = 0) {
    let incomingScope = Scope(owner: owner, generation: generation)
    let action = stateLock.withLock { () -> ForegroundAction in
      if let boundScope, boundScope != incomingScope {
        return .ignore
      }
      switch state {
      case .foreground:
        return .ignore
      case .draining:
        epoch &+= 1
        let drain = activeSuspend?.drainTask
        let id = Self.unfinishedTaskId(from: activeSuspend)
        activeSuspend?.finished = true
        activeSuspend = nil
        state = .foreground
        drainRestoreCount += 1
        let cont = drainSignalContinuation
        drainSignalContinuation = nil
        cont?.resume()
        return .restoreFromDrain(drain: drain, id: id)
      case .suspending, .suspended:
        epoch &+= 1
        resumeGeneration &+= 1
        return .resume(gen: resumeGeneration, previousResume: activeResumeTask, scope: incomingScope)
      }
    }

    switch action {
    case .ignore:
      return
    case .restoreFromDrain(let drain, let id):
      drain?.cancel()
      if id != .invalid {
        backgroundTaskManager.endBackgroundTask(id)
      }
      onRestoreFromDrain()
    case .resume(let gen, let previousResume, let scope):
      // Serialize resume calls so back-to-back willEnterForeground + didBecomeActive run once in order.
      if previousResume == nil {
        executeResumeIfNeeded(scope: scope)
        return
      }
      let nextTask = Task { @MainActor [weak self] in
        await previousResume?.value
        guard let self else { return }
        let isLatest = self.stateLock.withLock {
          self.resumeGeneration == gen && (self.boundScope == nil || self.boundScope == scope)
        }
        guard isLatest else { return }
        self.executeResumeIfNeeded(scope: scope)
      }
      stateLock.withLock { activeResumeTask = nextTask }
    }
  }

  @MainActor
  func handleDidReceiveMemoryWarning() {
    stateLock.withLock { trimMemoryCount += 1 }
    performTrimMemory()
  }

  func resetForStop(owner: String? = nil, generation: Int? = nil) {
    let cleanup = stateLock.withLock { () -> (drain: Task<Void, Never>?, id: UIBackgroundTaskIdentifier, resume: Task<Void, Never>?)? in
      if let owner, let boundScope, boundScope.owner != owner {
        return nil
      }
      if let generation, let boundScope, boundScope.generation != generation {
        return nil
      }
      epoch &+= 1
      resumeGeneration &+= 1
      let drain = activeSuspend?.drainTask
      let id = Self.unfinishedTaskId(from: activeSuspend)
      activeSuspend?.finished = true
      activeSuspend = nil
      state = .foreground
      boundScope = nil
      let cont = drainSignalContinuation
      drainSignalContinuation = nil
      cont?.resume()
      let resume = activeResumeTask
      activeResumeTask = nil
      return (drain, id, resume)
    }
    guard let cleanup else { return }
    cleanup.drain?.cancel()
    cleanup.resume?.cancel()
    if cleanup.id != .invalid {
      backgroundTaskManager.endBackgroundTask(cleanup.id)
    }
  }

  // MARK: - Private

  private static func unfinishedTaskId(from activeSuspend: ActiveSuspend?) -> UIBackgroundTaskIdentifier {
    guard let activeSuspend, !activeSuspend.finished else { return .invalid }
    return activeSuspend.taskIdentifier
  }

  @MainActor
  private func executeResumeIfNeeded(scope: Scope) {
    let shouldRun = stateLock.withLock { () -> Bool in
      if let boundScope, boundScope != scope { return false }
      guard state == .suspending || state == .suspended else { return false }
      state = .foreground
      resumeCount += 1
      activeResumeTask = nil
      return true
    }
    if shouldRun {
      performResume()
    }
  }

  @MainActor
  private func waitForSendsToDrain(epoch currentEpoch: UInt64, scope: Scope) async {
    let start = ContinuousClock.now
    let timeout = Duration.nanoseconds(sendDrainTimeoutNanoseconds)
    while hasInFlightSends() {
      if Task.isCancelled { return }
      let active = stateLock.withLock {
        state == .draining && boundScope == scope && activeSuspend?.epoch == currentEpoch && activeSuspend?.finished == false
      }
      guard active else { return }
      let elapsed = start.duration(to: .now)
      if elapsed >= timeout { break }
      let remaining = timeout - elapsed
      let step = min(remaining, Duration.nanoseconds(pollIntervalNanoseconds))
      try? await Task.sleep(for: step)
    }
    guard !Task.isCancelled else { return }
    finishSuspend(epoch: currentEpoch, scope: scope, drainTimeoutMs: normalSuspendDrainTimeoutMs)
  }

  private func handleExpiration(epoch currentEpoch: UInt64, scope: Scope) {
    finishSuspend(epoch: currentEpoch, scope: scope, drainTimeoutMs: expiredSuspendDrainTimeoutMs)
  }

  private func finishSuspend(epoch currentEpoch: UInt64, scope: Scope, drainTimeoutMs: UInt64) {
    let claim = stateLock.withLock { () -> (drain: Task<Void, Never>?, id: UIBackgroundTaskIdentifier)? in
      guard state == .draining,
            boundScope == scope,
            var current = activeSuspend,
            current.epoch == currentEpoch,
            !current.finished else {
        return nil
      }
      current.finished = true
      activeSuspend = nil
      state = .suspending
      lastSuspendDrainTimeoutMs = drainTimeoutMs
      suspendCount += 1
      let cont = drainSignalContinuation
      drainSignalContinuation = nil
      cont?.resume()
      return (current.drainTask, current.taskIdentifier)
    }
    guard let claim else { return }
    claim.drain?.cancel()
    performSuspend(drainTimeoutMs)
    stateLock.withLock {
      if state == .suspending, boundScope == scope, epoch == currentEpoch {
        state = .suspended
      }
    }
    if claim.id != .invalid {
      backgroundTaskManager.endBackgroundTask(claim.id)
    }
  }
}
