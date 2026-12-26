import Foundation
import os

public final class LRUCache<Key: Hashable & Sendable, Value: Sendable>: Sendable {
    private final class Node: @unchecked Sendable {
        let key: Key
        var value: Value
        weak var prev: Node?
        var next: Node?

        init(key: Key, value: Value) {
            self.key = key
            self.value = value
        }
    }

    private struct State {
        var nodes: [Key: Node] = [:]
        var head: Node?
        var tail: Node?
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
        lock.withLock { $0.nodes.count }
    }

    public func value(forKey key: Key) -> Value? {
        lock.withLock { state in
            guard let node = state.nodes[key] else { return nil }
            moveToHead(node, in: &state)
            return node.value
        }
    }

    @discardableResult
    public func insert(_ value: Value, forKey key: Key, ifGeneration expectedGeneration: UInt64? = nil) -> Bool {
        lock.withLock { state in
            if let expectedGeneration, state.generation != expectedGeneration {
                return false
            }
            if let node = state.nodes[key] {
                node.value = value
                moveToHead(node, in: &state)
            } else {
                let node = Node(key: key, value: value)
                node.next = state.head
                state.head?.prev = node
                state.head = node
                if state.tail == nil {
                    state.tail = node
                }
                state.nodes[key] = node
            }
            while state.nodes.count > capacity, let oldest = state.tail {
                unlink(oldest, in: &state)
                state.nodes.removeValue(forKey: oldest.key)
            }
            return true
        }
    }

    public func getOrInsert(_ key: Key, produce: () -> Value?) -> Value? {
        let (hit, startGeneration): (Value?, UInt64) = lock.withLock { state in
            guard let node = state.nodes[key] else { return (nil, state.generation) }
            moveToHead(node, in: &state)
            return (node.value, state.generation)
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
            state.nodes.removeAll(keepingCapacity: false)
            state.head = nil
            state.tail = nil
        }
    }

    private func moveToHead(_ node: Node, in state: inout State) {
        guard node !== state.head else { return }
        unlink(node, in: &state)
        node.next = state.head
        state.head?.prev = node
        state.head = node
        if state.tail == nil {
            state.tail = node
        }
    }

    private func unlink(_ node: Node, in state: inout State) {
        node.prev?.next = node.next
        node.next?.prev = node.prev
        if state.head === node {
            state.head = node.next
        }
        if state.tail === node {
            state.tail = node.prev
        }
        node.prev = nil
        node.next = nil
    }
}

extension LRUCache: SessionPurgeableCache {
    public func purgeCache() {
        removeAll()
    }
}
