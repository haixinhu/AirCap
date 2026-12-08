import CoreFoundationKit
import CoreGraphics
import Foundation
import ImageIO
import VisionKit

@MainActor
public enum LiveTextService {
    public static var isSupported: Bool { ImageAnalyzer.isSupported }

    private static let analyzer = ImageAnalyzer()
    private static var cache: [CGImageContentFingerprint: ImageAnalysis] = [:]
    private static var cacheOrder: [CGImageContentFingerprint] = []
    private static var cacheGenerationValue: UInt64 = 0
    private static let maxCacheEntries = 8

    public static var cacheEntryCount: Int { cache.count }
    public static var cacheGeneration: UInt64 { cacheGenerationValue }

    public static func analyze(image: CGImage) async throws -> ImageAnalysis {
        let startGen = cacheGenerationValue
        let key = CGImageContentFingerprint.strong(image)
        if let key, let cached = cache[key] {
            return cached
        }
        let start = ContinuousClock.now
        let analysis = try await analyzer.analyze(
            image,
            orientation: .up,
            configuration: ImageAnalyzer.Configuration([.text])
        )
        PerfMetrics.record("livetext.analyze", elapsed: start.duration(to: .now))
        guard cacheGenerationValue == startGen else {
            return analysis
        }
        if let key {
            cache[key] = analysis
            cacheOrder.removeAll { $0 == key }
            cacheOrder.append(key)
        }
        if cacheOrder.count > maxCacheEntries, let evicted = cacheOrder.first {
            cacheOrder.removeFirst()
            cache.removeValue(forKey: evicted)
        }
        return analysis
    }

    public static func clearCache() {
        cacheGenerationValue &+= 1
        cache.removeAll()
        cacheOrder.removeAll()
    }
}
