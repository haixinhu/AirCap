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

    private static let tileSize = 64
    private static let maxCachedTiles = 64

    fileprivate struct TileKey: Hashable {
        let fingerprint: CGImageContentFingerprint
        let x: Int
        let y: Int
    }

    fileprivate final class SRGBTile: @unchecked Sendable {
        let width: Int
        let height: Int
        let ptr: UnsafeMutablePointer<UInt8>
        let byteCount: Int

        init(width: Int, height: Int) {
            self.width = width
            self.height = height
            self.byteCount = width * height * 4
            self.ptr = UnsafeMutablePointer<UInt8>.allocate(capacity: self.byteCount)
        }

        deinit {
            ptr.deallocate()
        }
    }

    fileprivate struct CacheState {
        struct RecentTile {
            let tileX: Int
            let tileY: Int
            let key: TileKey
            let image: CGImage
            let buffer: SRGBTile
        }

        var entries: [TileKey: SRGBTile] = [:]
        var order: [TileKey] = []
        var fastSlots = [RecentTile?](repeating: nil, count: 16)
        var fastCount = 0
        var generation: UInt64 = 0
        var contextPurged = false
    }

    internal final class TileStore: SessionPurgeableCache {
        fileprivate let lock = OSAllocatedUnfairLock(initialState: CacheState())

        var entryCount: Int {
            lock.withLock { $0.entries.count }
        }

        var byteCount: Int {
            lock.withLock { state in
                state.entries.values.reduce(0) { $0 + $1.byteCount }
            }
        }

        var hasLastTile: Bool {
            lock.withLock { $0.fastCount > 0 }
        }

        func purgeCache() {
            lock.withLock { state in
                for i in 0..<16 { state.fastSlots[i] = nil }
                state.fastCount = 0
                state.entries.removeAll(keepingCapacity: false)
                state.order.removeAll(keepingCapacity: false)
                state.generation &+= 1
            }
        }

        func markContextPurged() {
            lock.withLock { state in
                state.contextPurged = true
                for i in 0..<16 { state.fastSlots[i] = nil }
                state.fastCount = 0
                state.entries.removeAll(keepingCapacity: false)
                state.order.removeAll(keepingCapacity: false)
                state.generation &+= 1
            }
        }
    }

    internal static let storeNamespace = "pixel.colorSampler"
    internal static let decodeHookLock = OSAllocatedUnfairLock<(@Sendable (CGImage, Int, Int) -> Void)?>(initialState: nil)
    internal static let cacheCommitHookLock = OSAllocatedUnfairLock<(@Sendable (CGImage) -> Void)?>(initialState: nil)

    public static var cacheEntryCount: Int {
        SessionCacheScope.activeContext.pixelTileStore.entryCount
    }
    internal static var cacheByteCount: Int {
        SessionCacheScope.activeContext.pixelTileStore.byteCount
    }
    internal static var hasLastTile: Bool {
        SessionCacheScope.activeContext.pixelTileStore.hasLastTile
    }

    @inline(__always)
    private static func fastSlotIndex(tileX: Int, tileY: Int) -> Int {
        ((tileX &>> 6) & 3) | (((tileY &>> 6) & 3) &<< 2)
    }

    public static func clearCache() {
        SessionCacheScope.activeContext.pixelTileStore.purgeCache()
    }

    private static func touch(_ key: TileKey, in state: inout CacheState) {
        if let index = state.order.firstIndex(of: key) {
            state.order.remove(at: index)
        }
        state.order.append(key)
    }

    private static func recordRecent(_ key: TileKey, image: CGImage, tile: SRGBTile, in state: inout CacheState) {
        let slot = fastSlotIndex(tileX: key.x, tileY: key.y)
        if state.fastSlots[slot] == nil {
            state.fastCount &+= 1
        }
        state.fastSlots[slot] = CacheState.RecentTile(tileX: key.x, tileY: key.y, key: key, image: image, buffer: tile)
    }

    private static func trimCache(_ state: inout CacheState) {
        while !state.order.isEmpty && state.order.count > maxCachedTiles {
            let oldest = state.order.removeFirst()
            state.entries.removeValue(forKey: oldest)
            let slot = fastSlotIndex(tileX: oldest.x, tileY: oldest.y)
            if let existing = state.fastSlots[slot], existing.key == oldest {
                state.fastSlots[slot] = nil
                state.fastCount &-= 1
            }
        }
    }

    @inline(__always)
    private static func color(
        in tile: SRGBTile,
        pixelX: Int,
        pixelY: Int
    ) -> SampledPixelColor {
        let x = min(max(0, pixelX), tile.width - 1)
        let y = min(max(0, pixelY), tile.height - 1)
        let index = (y &* tile.width &+ x) &* 4
        let p = tile.ptr
        return SampledPixelColor(
            red: p[index],
            green: p[index &+ 1],
            blue: p[index &+ 2]
        )
    }

    public static func sample(from image: CGImage, pixelX: Int, pixelY: Int) -> SampledPixelColor? {
        guard image.width > 0, image.height > 0 else { return nil }
        let x = min(max(0, pixelX), image.width - 1)
        let y = min(max(0, pixelY), image.height - 1)
        let tileX = x & ~(tileSize &- 1)
        let tileY = y & ~(tileSize &- 1)
        let localX = x &- tileX
        let localY = y &- tileY
        let slot = fastSlotIndex(tileX: tileX, tileY: tileY)
        let activeCtx = SessionCacheScope.activeContext
        let store = activeCtx.pixelTileStore

        if let hit = store.lock.withLock({ state -> SampledPixelColor? in
            guard let recent = state.fastSlots[slot],
                  recent.tileX == tileX,
                  recent.tileY == tileY,
                  recent.image === image else {
                return nil
            }
            return color(in: recent.buffer, pixelX: localX, pixelY: localY)
        }) {
            return hit
        }

        let key = TileKey(fingerprint: CGImageContentFingerprint.forSession(image), x: tileX, y: tileY)
        let lookup: (tile: SRGBTile?, generation: UInt64, purged: Bool) = store.lock.withLock { state in
            if state.contextPurged {
                return (nil, state.generation, true)
            }
            if let tile = state.entries[key] {
                touch(key, in: &state)
                recordRecent(key, image: image, tile: tile, in: &state)
                return (tile, state.generation, false)
            }
            return (nil, state.generation, false)
        }
        if let tile = lookup.tile {
            return color(in: tile, pixelX: localX, pixelY: localY)
        }

        let width = min(tileSize, image.width - tileX)
        let height = min(tileSize, image.height - tileY)
        guard let tile = decodeTile(for: image, at: key, width: width, height: height) else {
            return sampleUncached(from: image, pixelX: x, pixelY: y)
        }
        cacheCommitHookLock.withLock { $0 }?(image)
        if !lookup.purged {
            let committed = store.lock.withLock { state -> Bool in
                guard !state.contextPurged, state.generation == lookup.generation else { return false }
                state.entries.updateValue(tile, forKey: key)
                touch(key, in: &state)
                recordRecent(key, image: image, tile: tile, in: &state)
                trimCache(&state)
                return true
            }
            if committed {
                activeCtx.registerPixelTileStoreIfNeeded()
            }
        }
        return color(in: tile, pixelX: localX, pixelY: localY)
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

    private static func decodeTile(for image: CGImage, at key: TileKey, width: Int, height: Int) -> SRGBTile? {
        decodeHookLock.withLock { $0 }?(image, width, height)
        let rect = CGRect(x: key.x, y: key.y, width: width, height: height)
        guard let cropped = image.cropping(to: rect) else { return nil }
        let tile = SRGBTile(width: width, height: height)
        guard let context = CGContext(
            data: tile.ptr,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: srgbColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: width, height: height))
        return tile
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

    public static func apcaContrast(
        text: (Double, Double, Double),
        background: (Double, Double, Double),
        isDisplayP3: Bool = false
    ) -> Double {
        let weights = isDisplayP3
            ? (0.2289829594805780, 0.6917492625852380, 0.0792677779341840)
            : (0.2126729, 0.7151522, 0.0721750)
        func luminance(_ color: (Double, Double, Double)) -> Double {
            let red = pow(min(1, max(0, color.0)), 2.4) * weights.0
            let green = pow(min(1, max(0, color.1)), 2.4) * weights.1
            let blue = pow(min(1, max(0, color.2)), 2.4) * weights.2
            let value = red + green + blue
            return value < 0.022 ? value + pow(0.022 - value, 1.414) : value
        }
        let textY = luminance(text), backgroundY = luminance(background)
        if backgroundY >= textY {
            let contrast = (pow(backgroundY, 0.56) - pow(textY, 0.57)) * 1.14
            return contrast < 0.027 ? 0 : (contrast - 0.027) * 100
        }
        let contrast = (pow(backgroundY, 0.65) - pow(textY, 0.62)) * 1.14
        return contrast > -0.027 ? 0 : (contrast + 0.027) * 100
    }

    public static func prefersDarkForegroundAPCA(
        red: Double,
        green: Double,
        blue: Double,
        isDisplayP3: Bool = false
    ) -> Bool {
        let background = (red, green, blue)
        let dark = abs(apcaContrast(text: (0.04, 0.04, 0.05), background: background, isDisplayP3: isDisplayP3))
        let light = abs(apcaContrast(text: (0.99, 0.99, 0.99), background: background, isDisplayP3: isDisplayP3))
        return dark >= light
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
