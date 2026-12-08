import Foundation
import os

public final class LRUCache<Key: Hashable & Sendable, Value: Sendable>: Sendable {
    private struct State {
        var entries: [Key: Value] = [:]
        var order: [Key] = []
        var generation: UInt64 = 0
    }

    private let capacity: Int
    private let lock = OSAllocatedUnfairLock(initialState: State())

    public init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    public var generation: UInt64 {
        lock.withLock { $0.generation }
    }

    public var count: Int {
        lock.withLock { $0.entries.count }
    }

    public func value(forKey key: Key) -> Value? {
        lock.withLock { state in
            guard let val = state.entries[key] else { return nil }
            if let idx = state.order.firstIndex(of: key) {
                state.order.remove(at: idx)
                state.order.append(key)
            }
            return val
        }
    }

    @discardableResult
    public func insert(_ value: Value, forKey key: Key, ifGeneration expectedGeneration: UInt64? = nil) -> Bool {
        lock.withLock { state in
            if let expectedGeneration, state.generation != expectedGeneration {
                return false
            }
            if let idx = state.order.firstIndex(of: key) {
                state.order.remove(at: idx)
            }
            state.order.append(key)
            state.entries[key] = value
            while state.order.count > capacity {
                let oldest = state.order.removeFirst()
                state.entries.removeValue(forKey: oldest)
            }
            return true
        }
    }

    public func getOrInsert(_ key: Key, produce: () -> Value?) -> Value? {
        let (hit, startGeneration): (Value?, UInt64) = lock.withLock { state in
            if let val = state.entries[key] {
                if let idx = state.order.firstIndex(of: key) {
                    state.order.remove(at: idx)
                    state.order.append(key)
                }
                return (val, state.generation)
            }
            return (nil, state.generation)
        }
        if let hit {
            return hit
        }
        guard let created = produce() else { return nil }
        _ = insert(created, forKey: key, ifGeneration: startGeneration)
        return created
    }

    public func removeAll() {
        lock.withLock { state in
            state.generation &+= 1
            state.entries.removeAll(keepingCapacity: false)
            state.order.removeAll(keepingCapacity: false)
        }
    }
}
