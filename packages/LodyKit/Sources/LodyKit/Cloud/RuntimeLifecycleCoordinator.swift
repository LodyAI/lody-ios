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
final class RuntimeLifecycleCoordinator: @unchecked Sendable {
  static let suspendTaskName = "lody-repo-suspend"
  static let defaultSendDrainTimeoutNanoseconds: UInt64 = 12_000_000_000
  static let defaultNormalSuspendDrainTimeoutMs: UInt64 = 4_000
  static let defaultExpiredSuspendDrainTimeoutMs: UInt64 = 500
  static let defaultPollIntervalNanoseconds: UInt64 = 50_000_000

  private struct ActiveSuspend {
    let epoch: UInt64
    var taskIdentifier: UIBackgroundTaskIdentifier
    var drainTask: Task<Void, Never>?
    var finished = false
  }

  private let backgroundTaskManager: any BackgroundTaskManaging
  private let sendDrainTimeoutNanoseconds: UInt64
  private let normalSuspendDrainTimeoutMs: UInt64
  private let expiredSuspendDrainTimeoutMs: UInt64
  private let pollIntervalNanoseconds: UInt64

  private let hasInFlightSends: @MainActor () -> Bool
  private let onBeforeSuspend: @MainActor () -> Void
  private let performSuspend: @Sendable (UInt64) -> Void
  private let performResume: @MainActor () -> Void
  private let performTrimMemory: @MainActor () -> Void

  private let stateLock = NSLock()
  private var epoch: UInt64 = 0
  private var activeSuspend: ActiveSuspend?
  private var suspended = false
  private var resumeGeneration: UInt64 = 0
  private var activeResumeTask: Task<Void, Never>?
  private var drainSignalContinuation: CheckedContinuation<Void, Never>?

  private(set) var lastSuspendDrainTimeoutMs: UInt64?
  private(set) var suspendCount = 0
  private(set) var resumeCount = 0
  private(set) var trimMemoryCount = 0

  init(
    backgroundTaskManager: any BackgroundTaskManaging = UIApplicationBackgroundTaskManager.shared,
    sendDrainTimeoutNanoseconds: UInt64 = defaultSendDrainTimeoutNanoseconds,
    normalSuspendDrainTimeoutMs: UInt64 = defaultNormalSuspendDrainTimeoutMs,
    expiredSuspendDrainTimeoutMs: UInt64 = defaultExpiredSuspendDrainTimeoutMs,
    pollIntervalNanoseconds: UInt64 = defaultPollIntervalNanoseconds,
    hasInFlightSends: @escaping @MainActor () -> Bool,
    onBeforeSuspend: @escaping @MainActor () -> Void,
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
    self.performSuspend = performSuspend
    self.performResume = performResume
    self.performTrimMemory = performTrimMemory
  }

  var isSuspended: Bool {
    stateLock.withLock { suspended }
  }

  var hasActiveSuspendTask: Bool {
    stateLock.withLock { activeSuspend != nil && activeSuspend?.finished == false }
  }

  /// `willResignActive` only pauses UI animations; it never triggers `suspend()`.
  @MainActor
  func handleWillResignActive() {
    // Intentionally a no-op for runtime suspension.
  }

  @MainActor
  func handleDidEnterBackground() {
    onBeforeSuspend()

    let currentEpoch: UInt64 = stateLock.withLock {
      epoch &+= 1
      let previousTask = activeSuspend?.drainTask
      let previousIdentifier = activeSuspend?.taskIdentifier ?? .invalid
      activeSuspend = ActiveSuspend(epoch: epoch, taskIdentifier: .invalid, drainTask: nil, finished: false)
      previousTask?.cancel()
      if previousIdentifier != .invalid {
        backgroundTaskManager.endBackgroundTask(previousIdentifier)
      }
      return epoch
    }

    let taskId = backgroundTaskManager.beginBackgroundTask(withName: Self.suspendTaskName) { [weak self] in
      self?.handleExpiration(epoch: currentEpoch)
    }

    let stillCurrent = stateLock.withLock { () -> Bool in
      guard activeSuspend?.epoch == currentEpoch, activeSuspend?.finished == false else { return false }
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
      finishSuspend(epoch: currentEpoch, drainTimeoutMs: normalSuspendDrainTimeoutMs)
      return
    }

    let drainTask = Task { @MainActor [weak self] in
      guard let self else { return }
      await self.waitForSendsToDrain(epoch: currentEpoch)
    }
    stateLock.withLock {
      if activeSuspend?.epoch == currentEpoch, activeSuspend?.finished == false {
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
  func handleForegroundSignal() {
    let pending = stateLock.withLock { () -> (drain: Task<Void, Never>?, id: UIBackgroundTaskIdentifier, needResume: Bool, nextGen: UInt64) in
      epoch &+= 1
      let drain = activeSuspend?.drainTask
      let id = (activeSuspend?.finished == false) ? (activeSuspend?.taskIdentifier ?? .invalid) : .invalid
      activeSuspend?.finished = true
      activeSuspend = nil
      let cont = drainSignalContinuation
      drainSignalContinuation = nil
      cont?.resume()

      let needResume = suspended
      resumeGeneration &+= 1
      return (drain, id, needResume, resumeGeneration)
    }
    pending.drain?.cancel()
    if pending.id != .invalid {
      backgroundTaskManager.endBackgroundTask(pending.id)
    }

    guard pending.needResume else { return }

    // Serialize resume calls so back-to-back willEnterForeground + didBecomeActive run once in order.
    let previousResume = stateLock.withLock { activeResumeTask }
    if previousResume == nil {
      executeResumeIfNeeded()
      return
    }

    let gen = pending.nextGen
    let nextTask = Task { @MainActor [weak self] in
      await previousResume?.value
      guard let self else { return }
      let isLatest = self.stateLock.withLock { self.resumeGeneration == gen }
      guard isLatest else { return }
      self.executeResumeIfNeeded()
    }
    stateLock.withLock { activeResumeTask = nextTask }
  }

  @MainActor
  func handleDidReceiveMemoryWarning() {
    stateLock.withLock { trimMemoryCount += 1 }
    performTrimMemory()
  }

  func resetForStop() {
    let cleanup = stateLock.withLock { () -> (drain: Task<Void, Never>?, id: UIBackgroundTaskIdentifier, resume: Task<Void, Never>?) in
      epoch &+= 1
      let drain = activeSuspend?.drainTask
      let id = (activeSuspend?.finished == false) ? (activeSuspend?.taskIdentifier ?? .invalid) : .invalid
      activeSuspend?.finished = true
      activeSuspend = nil
      suspended = false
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

  // MARK: - Private

  @MainActor
  private func executeResumeIfNeeded() {
    let shouldRun = stateLock.withLock { () -> Bool in
      guard suspended else { return false }
      suspended = false
      resumeCount += 1
      activeResumeTask = nil
      return true
    }
    if shouldRun {
      performResume()
    }
  }

  @MainActor
  private func waitForSendsToDrain(epoch currentEpoch: UInt64) async {
    let start = ContinuousClock.now
    let timeout = Duration.nanoseconds(sendDrainTimeoutNanoseconds)
    while hasInFlightSends() {
      if Task.isCancelled { return }
      let active = stateLock.withLock { activeSuspend?.epoch == currentEpoch && activeSuspend?.finished == false }
      guard active else { return }
      let elapsed = start.duration(to: .now)
      if elapsed >= timeout { break }
      let remaining = timeout - elapsed
      let step = min(remaining, Duration.nanoseconds(pollIntervalNanoseconds))
      try? await Task.sleep(for: step)
    }
    guard !Task.isCancelled else { return }
    finishSuspend(epoch: currentEpoch, drainTimeoutMs: normalSuspendDrainTimeoutMs)
  }

  private func handleExpiration(epoch currentEpoch: UInt64) {
    finishSuspend(epoch: currentEpoch, drainTimeoutMs: expiredSuspendDrainTimeoutMs)
  }

  private func finishSuspend(epoch currentEpoch: UInt64, drainTimeoutMs: UInt64) {
    let claim = stateLock.withLock { () -> (drain: Task<Void, Never>?, id: UIBackgroundTaskIdentifier)? in
      guard var current = activeSuspend, current.epoch == currentEpoch, !current.finished else {
        return nil
      }
      current.finished = true
      activeSuspend = nil
      suspended = true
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
    if claim.id != .invalid {
      backgroundTaskManager.endBackgroundTask(claim.id)
    }
  }
}
