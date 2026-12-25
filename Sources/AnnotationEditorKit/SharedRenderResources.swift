import CoreFoundationKit
import CoreGraphics
import CoreImage
import Foundation
import ImageProcessingKit
import Metal

internal enum SharedRenderResources {
    struct BlurCacheKey: Hashable, Sendable {
        let imageFingerprint: CGImageContentFingerprint
        let x, y, width, height, quantizedScale: Int
        let blurStyle: BlurStyle
        let redactionNonce: UInt64
        let precision: BitmapPixelPrecision
    }

    struct TileCacheKey: Hashable, Sendable {
        let imageFingerprint: CGImageContentFingerprint
        let startY: Int
        let tileHeight: Int
    }

    static let ciContext: CIContext = MTLCreateSystemDefaultDevice().map {
        CIContext(mtlDevice: $0, options: [.cacheIntermediates: false])
    } ?? CIContext(options: nil)
    static let softwareCIContext = CIContext(options: [
        .useSoftwareRenderer: true,
        .cacheIntermediates: false
    ])
    static let ciLock = NSLock()

    private static let blurNamespace = "annotation.blur"
    private static let tileNamespace = "annotation.tile"

    private static func activeBlurStore() -> LRUCache<BlurCacheKey, CGImage> {
        SessionCacheScope.lru(namespace: blurNamespace, capacity: 32)
    }

    private static func activeTileStore() -> LRUCache<TileCacheKey, CGImage> {
        SessionCacheScope.lru(namespace: tileNamespace, capacity: 16)
    }

    static var blurEntryCount: Int {
        SessionCacheScope.existingStore(
            namespace: blurNamespace,
            as: LRUCache<BlurCacheKey, CGImage>.self
        )?.count ?? 0
    }
    static var tileEntryCount: Int {
        SessionCacheScope.existingStore(
            namespace: tileNamespace,
            as: LRUCache<TileCacheKey, CGImage>.self
        )?.count ?? 0
    }

    static func cachedVerticalTile(
        for image: CGImage,
        fingerprint: CGImageContentFingerprint? = nil,
        startY: Int,
        height: Int
    ) -> CGImage? {
        let fp = fingerprint ?? CGImageContentFingerprint.forSession(image)
        let key = TileCacheKey(imageFingerprint: fp, startY: startY, tileHeight: height)
        return activeTileStore().getOrInsert(key) {
            image.cropping(to: CGRect(x: 0, y: startY, width: image.width, height: height))
        }
    }

    static func cachedBlurImage(
        for image: CGImage,
        fingerprint: CGImageContentFingerprint? = nil,
        pixelRect: CGRect,
        scale: Double,
        blurStyle: BlurStyle,
        redactionNonce: UInt64,
        precision: BitmapPixelPrecision = .sdr8Bit,
        produce: () -> CGImage?
    ) -> CGImage? {
        let fp = fingerprint ?? CGImageContentFingerprint.forSession(image)
        let key = BlurCacheKey(
            imageFingerprint: fp,
            x: Int(pixelRect.minX.rounded()), y: Int(pixelRect.minY.rounded()),
            width: Int(pixelRect.width.rounded()), height: Int(pixelRect.height.rounded()),
            quantizedScale: Int((max(1.0, scale) * 10).rounded()),
            blurStyle: blurStyle,
            redactionNonce: redactionNonce,
            precision: precision
        )
        return activeBlurStore().getOrInsert(key, produce: produce)
    }

    static func createCGImage(_ image: CIImage, from rect: CGRect, precision: BitmapPixelPrecision = .sdr8Bit) -> CGImage? {
        ciLock.withLock {
            if precision == .hdrFloat16 {
                let cs = BitmapContextFactory.extendedLinearDisplayP3
                if let gpuImage = MetalRenderContext.shared.ciContext.createCGImage(image, from: rect, format: .RGBAh, colorSpace: cs) {
                    return gpuImage
                }
                return softwareCIContext.createCGImage(image, from: rect, format: .RGBAh, colorSpace: cs)
            }
            if let gpuImage = ciContext.createCGImage(image, from: rect) {
                return gpuImage
            }
            return softwareCIContext.createCGImage(image, from: rect)
        }
    }

    static func clear() {
        SessionCacheScope.clearNamespace(blurNamespace)
        SessionCacheScope.clearNamespace(tileNamespace)
        ciLock.withLock {
            ciContext.clearCaches()
        }
    }
}
