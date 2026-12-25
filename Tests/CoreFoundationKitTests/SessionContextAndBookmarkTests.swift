import CoreFoundationKit
import Foundation
import Testing
import os

@Suite("SessionContextAndBookmarkTests")
struct SessionContextAndBookmarkTests {
    @Test("CaptureSessionContext enforces RAII deinit purge, idempotence, and namespace isolation")
    func sessionContextLifecycleAndIsolation() async {
        let cleanupHits = OSAllocatedUnfairLock(initialState: 0)
        do {
            let scoped = CaptureSessionContext()
            scoped.registerCleanup { cleanupHits.withLock { $0 += 1 } }
            let c1: LRUCache<String, Int> = scoped.cache(namespace: "ns.a", capacity: 4)
            c1.insert(42, forKey: "k")
            #expect(scoped.activeCacheNamespaceCount == 1)
            #expect(scoped.isPurged == false)
        }
        #expect(cleanupHits.withLock { $0 } == 1)

        let ctxA = CaptureSessionContext()
        let ctxB = CaptureSessionContext()
        let explicitHits = OSAllocatedUnfairLock(initialState: 0)
        ctxA.registerCleanup { explicitHits.withLock { $0 += 1 } }

        let cacheA: LRUCache<String, String> = ctxA.cache(namespace: "ocr.result", capacity: 4)
        let cacheB: LRUCache<String, String> = ctxB.cache(namespace: "ocr.result", capacity: 4)
        cacheA.insert("alpha", forKey: "same")
        #expect(cacheA.value(forKey: "same") == "alpha")
        #expect(cacheB.value(forKey: "same") == nil)

        await withTaskGroup(of: String?.self) { group in
            group.addTask {
                CaptureSessionContext.$current.withValue(ctxA) {
                    CaptureSessionContext.current?.cache(namespace: "ocr.result", capacity: 4).value(forKey: "same")
                }
            }
            group.addTask {
                CaptureSessionContext.$current.withValue(ctxB) {
                    CaptureSessionContext.current?.cache(namespace: "ocr.result", capacity: 4).value(forKey: "same")
                }
            }
            var seen: [String?] = []
            for await val in group { seen.append(val) }
            #expect(seen.contains("alpha"))
            #expect(seen.contains(nil))
        }

        ctxA.purge()
        ctxA.purge()
        #expect(ctxA.isPurged == true)
        #expect(ctxA.purgeCount == 2)
        #expect(ctxA.activeCacheNamespaceCount == 0)
        #expect(explicitHits.withLock { $0 } == 1)

        // Cleanup registered after purge executes immediately.
        let postPurgeHit = OSAllocatedUnfairLock(initialState: false)
        ctxA.registerCleanup { postPurgeHit.withLock { $0 = true } }
        #expect(postPurgeHit.withLock { $0 } == true)
    }

    @Test("SecurityScopedBookmarkStore round-trips, tracks moved directory, and pairs scoped access")
    func bookmarkRoundTripAndMoveTracking() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("aircap-bm-\(UUID().uuidString)", isDirectory: true)
        let original = root.appendingPathComponent("ExportsA", isDirectory: true)
        let moved = root.appendingPathComponent("ExportsB", isDirectory: true)
        try fm.createDirectory(at: original, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let data = try SecurityScopedBookmarkStore.createBookmarkData(for: original)
        let resolvedOriginal = try SecurityScopedBookmarkStore.resolveBookmarkData(data)
        #expect(resolvedOriginal.url.standardizedFileURL == original.standardizedFileURL)

        try fm.moveItem(at: original, to: moved)
        let resolvedMoved = try SecurityScopedBookmarkStore.resolveBookmarkData(data)
        #expect(resolvedMoved.url.standardizedFileURL == moved.standardizedFileURL)

        let syncValue = SecurityScopedBookmarkStore.withScopedAccess(to: resolvedMoved.url) { $0.lastPathComponent }
        #expect(syncValue == "ExportsB")
        let asyncValue = await SecurityScopedBookmarkStore.withScopedAccess(to: resolvedMoved.url) { url in
            await Task.yield()
            return url.lastPathComponent
        }
        #expect(asyncValue == "ExportsB")
    }
}

@Suite("ArchitectureFlagsTests", .serialized)
struct ArchitectureFlagsTests {
    @Test("ArchitectureFlags defaults, runtime defaults, and TaskLocal overrides follow precedence")
    func architectureFlagsPrecedence() {
        defer { ArchitectureFlags.clearRuntimeDefaults() }
        ArchitectureFlags.clearRuntimeDefaults()

        #expect(ArchitectureFlags.observableEditorEnabled == true)
        #expect(ArchitectureFlags.unifiedCanvasEnabled == true)
        #expect(ArchitectureFlags.scopedCachesEnabled == false)
        #expect(ArchitectureFlags.typedAnnotationEnabled == false)
        #expect(ArchitectureFlags.scrollingV3FacadeEnabled == false)

        ArchitectureFlags.setRuntimeDefault(false, forKey: ArchitectureFlags.observableEditorKey)
        ArchitectureFlags.setRuntimeDefault(false, forKey: ArchitectureFlags.unifiedCanvasKey)
        ArchitectureFlags.setRuntimeDefault(true, forKey: ArchitectureFlags.scopedCachesKey)
        #expect(ArchitectureFlags.observableEditorEnabled == false)
        #expect(ArchitectureFlags.unifiedCanvasEnabled == false)
        #expect(ArchitectureFlags.scopedCachesEnabled == true)

        ArchitectureFlags.withOverrides([
            ArchitectureFlags.observableEditorKey: true,
            ArchitectureFlags.unifiedCanvasKey: true,
            ArchitectureFlags.scopedCachesKey: false
        ]) {
            #expect(ArchitectureFlags.observableEditorEnabled == true)
            #expect(ArchitectureFlags.unifiedCanvasEnabled == true)
            #expect(ArchitectureFlags.scopedCachesEnabled == false)
        }

        ArchitectureFlags.clearRuntimeDefaults()
        #expect(ArchitectureFlags.observableEditorEnabled == true)
        #expect(ArchitectureFlags.unifiedCanvasEnabled == true)
        #expect(ArchitectureFlags.scopedCachesEnabled == false)
    }
}
