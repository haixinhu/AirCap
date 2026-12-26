import Foundation
import os

public protocol SessionPurgeableCache: Sendable {
    func purgeCache()
}

public final class CaptureSessionContext: Sendable {
    @TaskLocal public static var current: CaptureSessionContext?

    public let id: UUID

    private struct State {
        var isPurged = false
        var purgeCount = 0
        var cleanups: [@Sendable () -> Void] = []
        var caches: [String: any SessionPurgeableCache] = [:]
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: State())
    internal let pixelTileStore = PixelColorSampler.TileStore()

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
        store(namespace: namespace) {
            LRUCache<Key, Value>(capacity: capacity)
        }
    }

    public func store<Store: SessionPurgeableCache>(
        namespace: String,
        make: @Sendable () -> Store
    ) -> Store {
        stateLock.withLock { state in
            if state.isPurged {
                return make()
            }
            if let existing = state.caches[namespace] as? Store {
                return existing
            }
            let created = make()
            state.caches[namespace] = created
            return created
        }
    }

    public func existingStore<Store: SessionPurgeableCache>(
        namespace: String,
        as type: Store.Type = Store.self
    ) -> Store? {
        stateLock.withLock { state in
            guard !state.isPurged else { return nil }
            return state.caches[namespace] as? Store
        }
    }

    public func clearNamespace(_ namespace: String) {
        let target = stateLock.withLock { state -> (any SessionPurgeableCache)? in
            state.caches[namespace]
        }
        target?.purgeCache()
    }

    internal func registerPixelTileStoreIfNeeded() {
        stateLock.withLock { state in
            guard !state.isPurged, state.caches[PixelColorSampler.storeNamespace] == nil else { return }
            state.caches[PixelColorSampler.storeNamespace] = pixelTileStore
        }
    }

    public func clearAllCaches() {
        let snapshot = stateLock.withLock { state -> [any SessionPurgeableCache] in
            Array(state.caches.values)
        }
        for cache in snapshot {
            cache.purgeCache()
        }
        pixelTileStore.purgeCache()
    }

    public func purge() {
        let (drainedCaches, handlers) = stateLock.withLock { state -> ([any SessionPurgeableCache], [@Sendable () -> Void]) in
            state.isPurged = true
            state.purgeCount &+= 1
            let caches = Array(state.caches.values)
            state.caches.removeAll(keepingCapacity: false)
            let drained = state.cleanups
            state.cleanups.removeAll(keepingCapacity: false)
            return (caches, drained)
        }
        pixelTileStore.markContextPurged()
        for cache in drainedCaches {
            cache.purgeCache()
        }
        for handler in handlers {
            handler()
        }
    }
}

public enum SessionCacheScope: Sendable {
    /// Single central process-wide fallback container used ONLY when
    /// `ArchitectureFlags.scopedCachesEnabled == false` or when no
    /// `CaptureSessionContext.current` is bound on the current task.
    public static let processFallback = CaptureSessionContext()

    /// Resolves the active cache container for the current execution context.
    /// When `ArchitectureFlags.scopedCachesEnabled` is `true` and a
    /// `CaptureSessionContext.current` is bound, returns that session context.
    /// Otherwise routes to `processFallback` (including instant `AIRCAP_ARCH_SCOPED_CACHES=0` rollback).
    @inline(__always)
    public static var activeContext: CaptureSessionContext {
        guard let ctx = CaptureSessionContext.current else {
            return processFallback
        }
        return ArchitectureFlags.scopedCachesEnabled ? ctx : processFallback
    }

    public static var isUsingScopedSession: Bool {
        ArchitectureFlags.scopedCachesEnabled && CaptureSessionContext.current != nil
    }

    public static func lru<Key: Hashable & Sendable, Value: Sendable>(
        namespace: String,
        capacity: Int
    ) -> LRUCache<Key, Value> {
        activeContext.cache(namespace: namespace, capacity: capacity)
    }

    public static func store<Store: SessionPurgeableCache>(
        namespace: String,
        make: @Sendable () -> Store
    ) -> Store {
        activeContext.store(namespace: namespace, make: make)
    }

    public static func existingStore<Store: SessionPurgeableCache>(
        namespace: String,
        as type: Store.Type = Store.self
    ) -> Store? {
        activeContext.existingStore(namespace: namespace, as: type)
    }

    public static func clearNamespace(_ namespace: String) {
        activeContext.clearNamespace(namespace)
    }

    public static func clearProcessFallback() {
        processFallback.clearAllCaches()
    }

    public static func withSession<T>(
        _ context: CaptureSessionContext,
        operation: () throws -> T
    ) rethrows -> T {
        try CaptureSessionContext.$current.withValue(context, operation: operation)
    }

    nonisolated(nonsending) public static func withSession<T: Sendable>(
        _ context: CaptureSessionContext,
        operation: nonisolated(nonsending) () async throws -> T
    ) async rethrows -> T {
        try await CaptureSessionContext.$current.withValue(context, operation: operation)
    }
}
