import CoreGraphics
import Foundation
import os

public struct SampledPixelColor: Sendable, Equatable {
    public let red: UInt8
    public let green: UInt8
    public let blue: UInt8

    public init(red: UInt8, green: UInt8, blue: UInt8) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    public var hexString: String {
        String(format: "#%02X%02X%02X", red, green, blue)
    }

    public var rgbString: String {
        "rgb(\(red), \(green), \(blue))"
    }

    public static func parseHex(_ raw: String) -> SampledPixelColor? {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("#") {
            cleaned.removeFirst()
        }
        guard cleaned.allSatisfy(\.isHexDigit) else {
            return nil
        }
        if cleaned.count == 3 {
            cleaned = cleaned.map { "\($0)\($0)" }.joined()
        }
        guard cleaned.count == 6, let value = UInt32(cleaned, radix: 16) else {
            return nil
        }
        return SampledPixelColor(
            red: UInt8((value >> 16) & 0xFF),
            green: UInt8((value >> 8) & 0xFF),
            blue: UInt8(value & 0xFF)
        )
    }
}

public enum PixelColorSampler {
    private static let srgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    private final class SRGBPixelBuffer: @unchecked Sendable {
        let width: Int
        let height: Int
        let pixels: [UInt8]
        init(width: Int, height: Int, pixels: [UInt8]) {
            self.width = width
            self.height = height
            self.pixels = pixels
        }
    }

    private static let bufferCache = LRUCache<CGImageContentFingerprint, SRGBPixelBuffer>(capacity: 8)
    private static let lastLock = OSAllocatedUnfairLock<(image: CGImage, buffer: SRGBPixelBuffer)?>(initialState: nil)
    internal static let decodeHookLock = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)

    public static var cacheEntryCount: Int { bufferCache.count }
    internal static var hasLastLock: Bool { lastLock.withLock { $0 != nil } }

    public static func clearCache() {
        lastLock.withLock { $0 = nil }
        bufferCache.removeAll()
    }

    public static func sample(from image: CGImage, pixelX: Int, pixelY: Int) -> SampledPixelColor? {
        if let hit = lastLock.withLock({ $0 }), hit.image === image {
            let bw = hit.buffer.width
            let bh = hit.buffer.height
            let cx = pixelX < 0 ? 0 : (pixelX >= bw ? bw - 1 : pixelX)
            let cy = pixelY < 0 ? 0 : (pixelY >= bh ? bh - 1 : pixelY)
            let idx = (cy &* bw &+ cx) &* 4
            let px = hit.buffer.pixels
            return SampledPixelColor(red: px[idx], green: px[idx + 1], blue: px[idx + 2])
        }
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return nil }
        let clampedX = pixelX < 0 ? 0 : (pixelX >= w ? w - 1 : pixelX)
        let clampedY = pixelY < 0 ? 0 : (pixelY >= h ? h - 1 : pixelY)
        let key = CGImageContentFingerprint.forSession(image)
        let startGen = bufferCache.generation

        if let buffer = bufferCache.getOrInsert(key, produce: { decodeBuffer(for: image) }) {
            if bufferCache.generation == startGen {
                lastLock.withLock { $0 = (image, buffer) }
            }
            let idx = (clampedY &* buffer.width &+ clampedX) &* 4
            return SampledPixelColor(red: buffer.pixels[idx], green: buffer.pixels[idx + 1], blue: buffer.pixels[idx + 2])
        }
        return sampleUncached(from: image, pixelX: clampedX, pixelY: clampedY)
    }

    public static func sampleUncached(from image: CGImage, pixelX: Int, pixelY: Int) -> SampledPixelColor? {
        guard image.width > 0, image.height > 0 else { return nil }
        let clampedX = min(max(0, pixelX), image.width - 1)
        let clampedY = min(max(0, pixelY), image.height - 1)
        guard let cropped = image.cropping(to: CGRect(x: clampedX, y: clampedY, width: 1, height: 1)) else {
            return nil
        }

        var pixel = [UInt8](repeating: 0, count: 4)
        guard let context = CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: srgbColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return SampledPixelColor(red: pixel[0], green: pixel[1], blue: pixel[2])
    }

    private static func decodeBuffer(for image: CGImage) -> SRGBPixelBuffer? {
        decodeHookLock.withLock { $0 }?()
        let w = image.width
        let h = image.height
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        guard let context = CGContext(
            data: &pixels,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: srgbColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return SRGBPixelBuffer(width: w, height: h, pixels: pixels)
    }

    /// IEC 61966-2-1 sRGB relative luminance in [0, 1].
    public static func relativeLuminance(red: Double, green: Double, blue: Double) -> Double {
        @inline(__always)
        func linearize(_ c: Double) -> Double {
            let clamped = min(1.0, max(0.0, c))
            return clamped <= 0.04045 ? clamped / 12.92 : pow((clamped + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearize(red) + 0.7152 * linearize(green) + 0.0722 * linearize(blue)
    }

    /// Exact WCAG 2.1 optimal polarity switch threshold L* = sqrt((L_light + 0.05) * (L_dark + 0.05)) - 0.05
    /// (~0.182712 for default darkInk #050506 vs #FFFFFF, guaranteeing max(CR) >= 4.51:1 > WCAG AA 4.5:1;
    /// ~0.179129 and >= 4.58:1 for pure #000000 vs #FFFFFF).
    public static func prefersDarkForeground(
        red: Double,
        green: Double,
        blue: Double,
        darkInk: (red: Double, green: Double, blue: Double) = (0.02, 0.02, 0.025),
        lightInk: (red: Double, green: Double, blue: Double) = (1.0, 1.0, 1.0)
    ) -> Bool {
        let bgL = relativeLuminance(red: red, green: green, blue: blue)
        let darkL = relativeLuminance(red: darkInk.red, green: darkInk.green, blue: darkInk.blue)
        let lightL = relativeLuminance(red: lightInk.red, green: lightInk.green, blue: lightInk.blue)
        let darkCR = (max(bgL, darkL) + 0.05) / (min(bgL, darkL) + 0.05)
        let lightCR = (max(bgL, lightL) + 0.05) / (min(bgL, lightL) + 0.05)
        return darkCR >= lightCR
    }

    /// Fast inline Unicode scalar check avoiding per-character regex allocations (>100x faster).
    @inline(__always)
    public static func isHanScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x4E00...0x9FFF, 0x3400...0x4DBF, 0xF900...0xFAFF, 0x20000...0x2CEAF, 0x2F00...0x2FDF:
            return true
        default:
            return false
        }
    }

    @inline(__always)
    public static func isLatinScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0041...0x005A, 0x0061...0x007A, 0x00C0...0x00D6, 0x00D8...0x00F6, 0x00F8...0x024F, 0x1E00...0x1EFF:
            return true
        default:
            return false
        }
    }

    @inline(__always)
    public static func containsHan(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: isHanScalar)
    }

    @inline(__always)
    public static func containsLatin(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: isLatinScalar)
    }
}
