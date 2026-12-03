import CoreFoundationKit
import CoreGraphics
import Foundation
import ImageIO
import VisionKit

@MainActor
public enum LiveTextService {
    public static var isSupported: Bool { ImageAnalyzer.isSupported }

    private static let analyzer = ImageAnalyzer()
    private static var cache: [ObjectIdentifier: ImageAnalysis] = [:]
    private static var cacheOrder: [ObjectIdentifier] = []
    private static let maxCacheEntries = 8

    public static func analyze(image: CGImage) async throws -> ImageAnalysis {
        let key = ObjectIdentifier(image)
        if let cached = cache[key] {
            return cached
        }
        let start = ContinuousClock.now
        let analysis = try await analyzer.analyze(
            image,
            orientation: .up,
            configuration: ImageAnalyzer.Configuration([.text])
        )
        PerfMetrics.record("livetext.analyze", elapsed: start.duration(to: .now))
        cache[key] = analysis
        cacheOrder.removeAll { $0 == key }
        cacheOrder.append(key)
        if cacheOrder.count > maxCacheEntries, let evicted = cacheOrder.first {
            cacheOrder.removeFirst()
            cache.removeValue(forKey: evicted)
        }
        return analysis
    }

    public static func clearCache() {
        cache.removeAll()
        cacheOrder.removeAll()
    }
}
