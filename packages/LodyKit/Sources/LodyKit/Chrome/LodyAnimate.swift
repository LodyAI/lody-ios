import Foundation
import UIKit

enum LodyFrameRate {
  /// Explicit 120Hz ProMotion frame rate range for interactive scroll links and short UI transitions.
  /// Without an explicit range, iOS may pace CADisplayLink and CAAnimation below 120Hz.
  static let high = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
}

/// Main-actor bounded dictionary cache with O(1) lookup and cap-based reset.
@MainActor
struct BoundedCache<Key: Hashable, Value> {
  private let limit: Int
  private var storage: [Key: Value] = [:]

  init(limit: Int) {
    self.limit = max(1, limit)
  }

  subscript(key: Key) -> Value? {
    get { storage[key] }
    set {
      if let newValue {
        if storage.count >= limit && storage[key] == nil {
          storage.removeAll(keepingCapacity: true)
        }
        storage[key] = newValue
      } else {
        storage.removeValue(forKey: key)
      }
    }
  }

  mutating func getOrInsert(_ key: Key, create: () -> Value) -> Value {
    if let existing = storage[key] { return existing }
    let value = create()
    self[key] = value
    return value
  }

  mutating func removeAll(keepingCapacity: Bool = true) {
    storage.removeAll(keepingCapacity: keepingCapacity)
  }
}

/// Thread-safe bounded dictionary cache backed by `NSLock.withLock` with O(1) amortized
/// FIFO eviction so hitting capacity never wipes the entire working set at once.
final class LockedBoundedCache<Key: Hashable & Sendable, Value: Sendable>: @unchecked Sendable {
  private let limit: Int
  private let lock = NSLock()
  private var storage: [Key: Value] = [:]
  private var order: [Key] = []
  private var head = 0

  init(limit: Int) {
    self.limit = max(1, limit)
  }

  func value(for key: Key) -> Value? {
    lock.withLock { storage[key] }
  }

  func set(_ value: Value, for key: Key) {
    lock.withLock {
      if storage[key] != nil {
        storage[key] = value
        return
      }
      while storage.count >= limit, head < order.count {
        let oldest = order[head]
        head += 1
        storage.removeValue(forKey: oldest)
      }
      if head >= limit && head <= order.count {
        order.removeFirst(head)
        head = 0
      }
      storage[key] = value
      order.append(key)
    }
  }
}

/// Deduplicates view renders keyed on an `Equatable` snapshot of all inputs affecting appearance.
struct RenderMemo<Key: Equatable> {
  private(set) var lastKey: Key?

  mutating func shouldUpdate(_ key: Key) -> Bool {
    guard lastKey != key else { return false }
    lastKey = key
    return true
  }

  mutating func reset() {
    lastKey = nil
  }
}

extension UIView {
  /// Updates `layer.shadowPath` to a capsule matching `bounds` only when bounds changed,
  /// avoiding offscreen shadow rasterization and redundant `UIBezierPath` allocations.
  func updateCapsuleShadowPathIfNeeded() {
    guard !bounds.isEmpty else { return }
    if let existing = layer.shadowPath, existing.boundingBoxOfPath == bounds { return }
    layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: bounds.height / 2).cgPath
  }

  /// `UIView.animate(springDuration:bounce:)` is iOS 17. Earlier systems use
  /// the damping-based spring API; a zero bounce maps to a critical damp.
  static func lodySpring(
    duration: TimeInterval,
    bounce: CGFloat,
    initialSpringVelocity: CGFloat = 0,
    delay: TimeInterval = 0,
    options: UIView.AnimationOptions = [],
    animations: @escaping () -> Void,
    completion: ((Bool) -> Void)? = nil
  ) {
    if #available(iOS 17.0, *) {
      animate(springDuration: duration, bounce: bounce, initialSpringVelocity: initialSpringVelocity,
              delay: delay, options: options, animations: animations, completion: completion)
    } else {
      animate(withDuration: duration, delay: delay,
              usingSpringWithDamping: max(0.01, 1 - bounce), initialSpringVelocity: initialSpringVelocity,
              options: options, animations: animations, completion: completion)
    }
  }
}
