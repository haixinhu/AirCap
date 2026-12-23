import Foundation
import os

public final class CaptureSessionContext: Sendable {
    @TaskLocal public static var current: CaptureSessionContext?

    public let id: UUID

    private struct State {
        var isPurged = false
        var purgeCount = 0
        var cleanups: [@Sendable () -> Void] = []
        var caches: [String: any Sendable] = [:]
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: State())

    public init(id: UUID = UUID()) {
        self.id = id
    }

    deinit {
        purge()
    }

    public var isPurged: Bool {
        stateLock.withLock { $0.isPurged }
    }

    public var purgeCount: Int {
        stateLock.withLock { $0.purgeCount }
    }

    public var activeCacheNamespaceCount: Int {
        stateLock.withLock { $0.caches.count }
    }

    public func registerCleanup(_ handler: @escaping @Sendable () -> Void) {
        let runImmediately = stateLock.withLock { state -> Bool in
            if state.isPurged {
                return true
            }
            state.cleanups.append(handler)
            return false
        }
        if runImmediately {
            handler()
        }
    }

    public func cache<Key: Hashable & Sendable, Value: Sendable>(
        namespace: String,
        capacity: Int
    ) -> LRUCache<Key, Value> {
        stateLock.withLock { state in
            if state.isPurged {
                return LRUCache<Key, Value>(capacity: capacity)
            }
            if let existing = state.caches[namespace] as? LRUCache<Key, Value> {
                return existing
            }
            let created = LRUCache<Key, Value>(capacity: capacity)
            state.caches[namespace] = created
            return created
        }
    }

    public func purge() {
        let handlers = stateLock.withLock { state -> [@Sendable () -> Void] in
            state.isPurged = true
            state.purgeCount &+= 1
            state.caches.removeAll(keepingCapacity: false)
            let drained = state.cleanups
            state.cleanups.removeAll(keepingCapacity: false)
            return drained
        }
        for handler in handlers {
            handler()
        }
    }
}
