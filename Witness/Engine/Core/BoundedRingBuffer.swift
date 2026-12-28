import Foundation
import os

/// Thread-safe bounded circular buffer backed by `OSAllocatedUnfairLock`.
/// Supports either rejecting new items when full (default, returning `false`) or overwriting the oldest item.
final class BoundedRingBuffer<Element>: @unchecked Sendable {
    enum OverflowPolicy: Sendable {
        case dropNewest
        case dropOldest
    }

    private struct State {
        var storage: [Element?]
        var head: Int = 0
        var count: Int = 0
        var overflowCount: Int = 0
        let capacity: Int
        let policy: OverflowPolicy
    }

    private let lock: OSAllocatedUnfairLock<State>
    let capacity: Int
    let policy: OverflowPolicy

    init(capacity: Int, policy: OverflowPolicy = .dropNewest) {
        let cap = max(1, capacity)
        self.capacity = cap
        self.policy = policy
        self.lock = OSAllocatedUnfairLock(initialState: State(
            storage: Array(repeating: nil, count: cap),
            capacity: cap,
            policy: policy
        ))
    }

    /// Pushes an element. Returns `true` if inserted without overflow, `false` if an overflow occurred
    /// (the element was dropped for `.dropNewest`, or the oldest element was evicted for `.dropOldest`).
    @discardableResult
    func push(_ element: Element) -> Bool {
        lock.withLockUnchecked { s in
            if s.count < s.capacity {
                let tail = (s.head + s.count) % s.capacity
                s.storage[tail] = element
                s.count += 1
                return true
            }
            s.overflowCount += 1
            switch s.policy {
            case .dropNewest:
                return false
            case .dropOldest:
                s.storage[s.head] = element
                s.head = (s.head + 1) % s.capacity
                return false
            }
        }
    }

    /// Pops the oldest element, or `nil` when empty.
    func pop() -> Element? {
        lock.withLockUnchecked { s in
            guard s.count > 0 else { return nil }
            let item = s.storage[s.head]
            s.storage[s.head] = nil
            s.head = (s.head + 1) % s.capacity
            s.count -= 1
            return item
        }
    }

    /// Removes and returns all queued elements in FIFO order (up to `maxCount` if given).
    func drain(maxCount: Int? = nil) -> [Element] {
        lock.withLockUnchecked { s in
            let n = maxCount.map { min(max(0, $0), s.count) } ?? s.count
            guard n > 0 else { return [] }
            var out: [Element] = []
            out.reserveCapacity(n)
            for _ in 0..<n {
                if let item = s.storage[s.head] {
                    out.append(item)
                }
                s.storage[s.head] = nil
                s.head = (s.head + 1) % s.capacity
            }
            s.count -= n
            return out
        }
    }

    /// Non-destructive snapshot in FIFO order.
    func snapshot() -> [Element] {
        lock.withLockUnchecked { s in
            guard s.count > 0 else { return [] }
            var out: [Element] = []
            out.reserveCapacity(s.count)
            for i in 0..<s.count {
                if let item = s.storage[(s.head + i) % s.capacity] {
                    out.append(item)
                }
            }
            return out
        }
    }

    func clear(resetOverflow: Bool = false) {
        lock.withLockUnchecked { s in
            for i in 0..<s.capacity { s.storage[i] = nil }
            s.head = 0
            s.count = 0
            if resetOverflow { s.overflowCount = 0 }
        }
    }

    var count: Int { lock.withLockUnchecked { $0.count } }
    var isEmpty: Bool { lock.withLockUnchecked { $0.count == 0 } }
    var isFull: Bool { lock.withLockUnchecked { $0.count == $0.capacity } }
    var overflowCount: Int { lock.withLockUnchecked { $0.overflowCount } }

    /// Fill fraction clamped to `0...1`.
    var pressure: Double {
        lock.withLockUnchecked { min(1.0, max(0.0, Double($0.count) / Double($0.capacity))) }
    }
}
