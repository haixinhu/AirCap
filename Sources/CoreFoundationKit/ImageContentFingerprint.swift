import CoreGraphics
import Foundation

/// Bounded O(1)-memory content identity for `CGImage` across caches.
/// Avoids heap-address ABA collisions (when `ObjectIdentifier` is reused after deallocation)
/// without triggering full-image `CGDataProvider` copies on tall or IOSurface-backed images.
public struct CGImageContentFingerprint: Hashable, Sendable {
    public let width: Int
    public let height: Int
    public let bitsPerComponent: Int
    public let bitsPerPixel: Int
    public let bytesPerRow: Int
    public let bitmapInfoRaw: UInt32
    public let digestLo: UInt64
    public let digestHi: UInt64

    public static func of(_ image: CGImage) -> CGImageContentFingerprint {
        let w = image.width
        let h = image.height
        let bpc = image.bitsPerComponent
        let bpp = image.bitsPerPixel
        let bpr = image.bytesPerRow
        let bitmapRaw = image.bitmapInfo.rawValue

        var h1: UInt64 = 0x243F_6A88_85A3_08D3
        var h2: UInt64 = 0x1319_8A2E_0370_7344
        mix(&h1, &h2, UInt64(bitPattern: Int64(w)))
        mix(&h1, &h2, UInt64(bitPattern: Int64(h)))
        mix(&h1, &h2, UInt64(bitPattern: Int64(bpc)))
        mix(&h1, &h2, UInt64(bitPattern: Int64(bpp)))
        mix(&h1, &h2, UInt64(bitPattern: Int64(bpr)))
        mix(&h1, &h2, UInt64(bitmapRaw))
        if let csName = image.colorSpace?.name as String? {
            for byte in csName.utf8 {
                mix(&h1, &h2, UInt64(byte))
            }
        }

        if w > 0, h > 0 {
            let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
            if w * h <= 262_144 {
                let side = 16
                var pixels = [UInt8](repeating: 0, count: side * side * 4)
                if let ctx = CGContext(
                    data: &pixels,
                    width: side,
                    height: side,
                    bitsPerComponent: 8,
                    bytesPerRow: side * 4,
                    space: srgb,
                    bitmapInfo: bitmapInfo
                ) {
                    ctx.interpolationQuality = .medium
                    ctx.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
                    mixBytes(pixels, into: &h1, &h2)
                }
            } else {
                let grid = 9
                var pixels = [UInt8](repeating: 0, count: grid * grid * 4)
                if let ctx = CGContext(
                    data: &pixels,
                    width: grid,
                    height: grid,
                    bitsPerComponent: 8,
                    bytesPerRow: grid * 4,
                    space: srgb,
                    bitmapInfo: bitmapInfo
                ) {
                    ctx.interpolationQuality = .none
                    for gy in 0..<grid {
                        let py = (gy * max(0, h - 1)) / max(1, grid - 1)
                        for gx in 0..<grid {
                            let px = (gx * max(0, w - 1)) / max(1, grid - 1)
                            if let patch = image.cropping(to: CGRect(x: px, y: py, width: 1, height: 1)) {
                                ctx.draw(patch, in: CGRect(x: gx, y: gy, width: 1, height: 1))
                            }
                        }
                    }
                    mixBytes(pixels, into: &h1, &h2)
                }
            }
        }

        return CGImageContentFingerprint(
            width: w,
            height: h,
            bitsPerComponent: bpc,
            bitsPerPixel: bpp,
            bytesPerRow: bpr,
            bitmapInfoRaw: bitmapRaw,
            digestLo: splitMix64(h1),
            digestHi: splitMix64(h2)
        )
    }

    private static func mixBytes(_ bytes: [UInt8], into h1: inout UInt64, _ h2: inout UInt64) {
        var idx = 0
        while idx + 8 <= bytes.count {
            var word: UInt64 = 0
            for shift in 0..<8 {
                word |= UInt64(bytes[idx + shift]) << (shift * 8)
            }
            mix(&h1, &h2, word)
            idx += 8
        }
        if idx < bytes.count {
            var tail: UInt64 = 0
            var shift = 0
            while idx < bytes.count {
                tail |= UInt64(bytes[idx]) << (shift * 8)
                idx += 1
                shift += 1
            }
            mix(&h1, &h2, tail)
        }
    }

    @inline(__always)
    private static func mix(_ h1: inout UInt64, _ h2: inout UInt64, _ value: UInt64) {
        h1 = splitMix64(h1 ^ value)
        h2 = splitMix64(h2 &+ value &* 0x9E37_79B9_7F4A_7C15)
    }

    @inline(__always)
    private static func splitMix64(_ x: UInt64) -> UInt64 {
        var z = x &+ 0x9E37_79B9_7F4A_7C15
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
