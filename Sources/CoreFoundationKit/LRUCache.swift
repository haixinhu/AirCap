import Foundation
import os

public final class LRUCache<Key: Hashable & Sendable, Value: Sendable>: Sendable {
    private struct State {
        var entries: [Key: Value] = [:]
        var order: [Key] = []
    }

    private let capacity: Int
    private let lock = OSAllocatedUnfairLock(initialState: State())

    public init(capacity: Int) {
        self.capacity = max(1, capacity)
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

    public func insert(_ value: Value, forKey key: Key) {
        lock.withLock { state in
            if let idx = state.order.firstIndex(of: key) {
                state.order.remove(at: idx)
            }
            state.order.append(key)
            state.entries[key] = value
            while state.order.count > capacity {
                let oldest = state.order.removeFirst()
                state.entries.removeValue(forKey: oldest)
            }
        }
    }

    public func getOrInsert(_ key: Key, produce: () -> Value?) -> Value? {
        if let hit = value(forKey: key) {
            return hit
        }
        guard let created = produce() else { return nil }
        insert(created, forKey: key)
        return created
    }

    public func removeAll() {
        lock.withLock { state in
            state.entries.removeAll(keepingCapacity: false)
            state.order.removeAll(keepingCapacity: false)
        }
    }
}
