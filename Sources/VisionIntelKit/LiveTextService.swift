import CoreFoundationKit
import CoreGraphics
import Foundation
import ImageIO
import VisionKit

@MainActor
public enum LiveTextService {
    public static var isSupported: Bool { ImageAnalyzer.isSupported }

    private struct CachedAnalysis: @unchecked Sendable {
        let value: ImageAnalysis
    }

    private static let analyzer = ImageAnalyzer()
    private static let storeNamespace = "vision.livetext"
    private static let maxEntries = 8

    private static func activeStore() -> LRUCache<CGImageContentFingerprint, CachedAnalysis> {
        SessionCacheScope.lru(namespace: storeNamespace, capacity: maxEntries)
    }

    public static var cacheEntryCount: Int {
        SessionCacheScope.existingStore(
            namespace: storeNamespace,
            as: LRUCache<CGImageContentFingerprint, CachedAnalysis>.self
        )?.count ?? 0
    }

    public static var cacheGeneration: UInt64 {
        activeStore().generation
    }

    public static func analyze(image: CGImage) async throws -> ImageAnalysis {
        let store = activeStore()
        let startGen = store.generation
        let key = CGImageContentFingerprint.strong(image)
        if let key, let cached = store.value(forKey: key) {
            return cached.value
        }
        let start = ContinuousClock.now
        let analysis = try await analyzer.analyze(
            image,
            orientation: .up,
            configuration: ImageAnalyzer.Configuration([.text])
        )
        PerfMetrics.record("livetext.analyze", elapsed: start.duration(to: .now))
        if let key {
            _ = store.insert(CachedAnalysis(value: analysis), forKey: key, ifGeneration: startGen)
        }
        return analysis
    }

    public static func clearCache() {
        SessionCacheScope.clearNamespace(storeNamespace)
    }
}
