import AppKit
import CoreGraphics
import Foundation
import os

public struct BackdropColor: Sendable, Equatable, Hashable {
    public var red: Double
    public var green: Double
    public var blue: Double
    public var alpha: Double

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    var nsColor: NSColor {
        NSColor(calibratedRed: red, green: green, blue: blue, alpha: alpha)
    }

    var cgColor: CGColor {
        CGColor(red: red, green: green, blue: blue, alpha: alpha)
    }
}

public struct BackdropGlow: Sendable, Equatable, Hashable {
    public var color: BackdropColor
    public var center: CGPoint
    public var radius: Double

    public init(color: BackdropColor, center: CGPoint, radius: Double) {
        self.color = color
        self.center = center
        self.radius = radius
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(color)
        hasher.combine(center.x)
        hasher.combine(center.y)
        hasher.combine(radius)
    }
}

public struct BackdropConfig: Sendable, Equatable, Hashable {
    public var padding: Double
    public var cornerRadius: Double
    public var shadowRadius: Double
    public var shadowOpacity: Double
    public var topColor: BackdropColor
    public var bottomColor: BackdropColor
    public var glows: [BackdropGlow]
    public var gradientAngle: Double
    public var borderOpacity: Double
    public var outerHairlineOpacity: Double
    public var outerCornerRadius: Double

    public init(
        padding: Double = 40,
        cornerRadius: Double = 18,
        shadowRadius: Double = 28,
        shadowOpacity: Double = 0.28,
        topColor: BackdropColor = BackdropColor(red: 0.97, green: 0.98, blue: 0.99),
        bottomColor: BackdropColor = BackdropColor(red: 0.91, green: 0.93, blue: 0.96),
        glows: [BackdropGlow] = [],
        gradientAngle: Double = -45,
        borderOpacity: Double = 0.5,
        outerHairlineOpacity: Double = 0.1,
        outerCornerRadius: Double = 0
    ) {
        self.padding = padding
        self.cornerRadius = cornerRadius
        self.shadowRadius = shadowRadius
        self.shadowOpacity = shadowOpacity
        self.topColor = topColor
        self.bottomColor = bottomColor
        self.glows = glows
        self.gradientAngle = gradientAngle
        self.borderOpacity = borderOpacity
        self.outerHairlineOpacity = outerHairlineOpacity
        self.outerCornerRadius = outerCornerRadius
    }

    public func adapted(for logicalSize: CGSize) -> BackdropConfig {
        let range = BackdropPalette.paddingRange(for: logicalSize)
        let clampedPadding = min(range.upperBound, max(range.lowerBound, padding))
        let shortSide = Double(min(logicalSize.width, logicalSize.height))
        let radii = BackdropPalette.radii(
            padding: clampedPadding,
            shortSide: shortSide,
            outerRounded: outerCornerRadius > 0.5
        )
        var copy = self
        copy.padding = clampedPadding
        copy.cornerRadius = radii.inner
        copy.outerCornerRadius = radii.outer
        copy.shadowRadius = min(42, max(12, clampedPadding * 0.65))
        return copy
    }
}

public enum BackdropStylePreset: String, Sendable, CaseIterable, Identifiable {
    case adaptive
    case studioLight
    case obsidianDark
    case warmSunset
    case oceanTeal
    case custom

    public static var builtInPresets: [BackdropStylePreset] {
        [.adaptive, .studioLight, .obsidianDark, .warmSunset, .oceanTeal]
    }

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .adaptive: "智能配图"
        case .studioLight: "极简浅白"
        case .obsidianDark: "纯黑曜石"
        case .warmSunset: "落日琥珀"
        case .oceanTeal: "深海青蓝"
        case .custom: "自选配色"
        }
    }

    public var swatchColors: (top: BackdropColor, bottom: BackdropColor) {
        switch self {
        case .adaptive:
            return (
                BackdropColor(red: 0.45, green: 0.65, blue: 0.98),
                BackdropColor(red: 0.78, green: 0.55, blue: 0.96)
            )
        case .studioLight:
            return (
                BackdropColor(red: 0.98, green: 0.984, blue: 0.992),
                BackdropColor(red: 0.89, green: 0.905, blue: 0.93)
            )
        case .obsidianDark:
            return (
                BackdropColor(red: 0.14, green: 0.145, blue: 0.155),
                BackdropColor(red: 0.045, green: 0.048, blue: 0.055)
            )
        case .warmSunset:
            return (
                BackdropColor(red: 1.0, green: 0.604, blue: 0.384),
                BackdropColor(red: 0.914, green: 0.365, blue: 0.471)
            )
        case .oceanTeal:
            return (
                BackdropColor(red: 0.220, green: 0.639, blue: 0.910),
                BackdropColor(red: 0.071, green: 0.431, blue: 0.510)
            )
        case .custom:
            return (
                BackdropColor(red: 0.38, green: 0.48, blue: 0.92),
                BackdropColor(red: 0.52, green: 0.36, blue: 0.82)
            )
        }
    }
}

public enum BackdropPalette {
    public static func config(
        for preset: BackdropStylePreset,
        image: CGImage? = nil,
        customColor: BackdropColor? = nil,
        padding: Double = 40,
        logicalSize: CGSize? = nil,
        outerRounded: Bool = false
    ) -> BackdropConfig {
        let shortSide: Double = if let logicalSize {
            min(logicalSize.width, logicalSize.height)
        } else if let image {
            Double(min(image.width, image.height))
        } else {
            400.0
        }
        let radii = Self.radii(padding: padding, shortSide: shortSide, outerRounded: outerRounded)
        let cornerRadius = radii.inner
        let outerCornerRadius = radii.outer
        let shadowRadius = min(42, max(12, padding * 0.65))

        switch preset {
        case .adaptive:
            if let image {
                return adaptiveConfig(
                    for: image,
                    padding: padding,
                    logicalSize: logicalSize,
                    outerRounded: outerRounded
                )
            }
            return config(
                for: .oceanTeal,
                image: nil,
                padding: padding,
                logicalSize: logicalSize,
                outerRounded: outerRounded
            )

        case .custom:
            return customConfig(
                seedColor: customColor ?? BackdropColor(red: 0.38, green: 0.48, blue: 0.92),
                padding: padding,
                logicalSize: logicalSize,
                outerRounded: outerRounded
            )

        case .studioLight:
            return BackdropConfig(
                padding: padding,
                cornerRadius: cornerRadius,
                shadowRadius: shadowRadius,
                shadowOpacity: 0.18,
                topColor: BackdropColor(red: 0.980, green: 0.984, blue: 0.992),
                bottomColor: BackdropColor(red: 0.925, green: 0.937, blue: 0.957),
                glows: [
                    BackdropGlow(
                        color: BackdropColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.70),
                        center: CGPoint(x: 0.22, y: 0.84),
                        radius: 0.65
                    )
                ],
                gradientAngle: -35,
                borderOpacity: 0.85,
                outerHairlineOpacity: 0.08,
                outerCornerRadius: outerCornerRadius
            )

        case .obsidianDark:
            return BackdropConfig(
                padding: padding,
                cornerRadius: cornerRadius,
                shadowRadius: shadowRadius,
                shadowOpacity: 0.58,
                topColor: BackdropColor(red: 0.110, green: 0.114, blue: 0.125),
                bottomColor: BackdropColor(red: 0.043, green: 0.047, blue: 0.055),
                glows: [
                    BackdropGlow(
                        color: BackdropColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.09),
                        center: CGPoint(x: 0.24, y: 0.86),
                        radius: 0.60
                    )
                ],
                gradientAngle: -45,
                borderOpacity: 0.22,
                outerHairlineOpacity: 0.30,
                outerCornerRadius: outerCornerRadius
            )

        case .warmSunset:
            return BackdropConfig(
                padding: padding,
                cornerRadius: cornerRadius,
                shadowRadius: shadowRadius,
                shadowOpacity: 0.34,
                topColor: BackdropColor(red: 1.0, green: 0.604, blue: 0.384),
                bottomColor: BackdropColor(red: 0.914, green: 0.365, blue: 0.471),
                glows: [
                    BackdropGlow(
                        color: BackdropColor(red: 1.0, green: 0.824, blue: 0.490, alpha: 0.52),
                        center: CGPoint(x: 0.20, y: 0.84),
                        radius: 0.66
                    ),
                    BackdropGlow(
                        color: BackdropColor(red: 0.722, green: 0.231, blue: 0.435, alpha: 0.38),
                        center: CGPoint(x: 0.84, y: 0.18),
                        radius: 0.68
                    )
                ],
                gradientAngle: -40,
                borderOpacity: 0.45,
                outerHairlineOpacity: 0.12,
                outerCornerRadius: outerCornerRadius
            )

        case .oceanTeal:
            return BackdropConfig(
                padding: padding,
                cornerRadius: cornerRadius,
                shadowRadius: shadowRadius,
                shadowOpacity: 0.36,
                topColor: BackdropColor(red: 0.220, green: 0.639, blue: 0.910),
                bottomColor: BackdropColor(red: 0.071, green: 0.431, blue: 0.510),
                glows: [
                    BackdropGlow(
                        color: BackdropColor(red: 0.486, green: 0.906, blue: 0.961, alpha: 0.46),
                        center: CGPoint(x: 0.20, y: 0.84),
                        radius: 0.65
                    ),
                    BackdropGlow(
                        color: BackdropColor(red: 0.055, green: 0.231, blue: 0.400, alpha: 0.46),
                        center: CGPoint(x: 0.84, y: 0.18),
                        radius: 0.70
                    )
                ],
                gradientAngle: -42,
                borderOpacity: 0.44,
                outerHairlineOpacity: 0.14,
                outerCornerRadius: outerCornerRadius
            )
        }
    }

    public static func paddingRange(for logicalSize: CGSize) -> ClosedRange<Double> {
        let shortSide = max(1.0, Double(min(logicalSize.width, logicalSize.height)))
        let minPad = max(6.0, min(14.0, (shortSide * 0.04).rounded()))
        let maxPad = max(64.0, min(120.0, (shortSide * 0.24).rounded()))
        return minPad...maxPad
    }

    public static func radii(padding: Double, shortSide: Double, outerRounded: Bool) -> (inner: Double, outer: Double) {
        let inner = min(16.0, max(4.0, min(shortSide * 0.08, padding * 0.48)))
        let outer = outerRounded ? min(24.0, inner + padding * 0.45) : 0.0
        return (inner, outer)
    }

    public static func adaptiveConfig(
        for image: CGImage,
        padding: Double = 40,
        logicalSize: CGSize? = nil,
        outerRounded: Bool = false
    ) -> BackdropConfig {
        let shortSide = logicalSize.map { Double(min($0.width, $0.height)) } ?? Double(min(image.width, image.height))
        let radii = Self.radii(padding: padding, shortSide: shortSide, outerRounded: outerRounded)
        let cornerRadius = radii.inner
        let outerCornerRadius = radii.outer
        let shadowRadius = min(42, max(12, padding * 0.65))
        let (primary, secondary, luminance) = samplePalette(from: image)

        let isDarkImage = luminance < 0.42
        let top: BackdropColor
        let bottom: BackdropColor
        let glowA: BackdropColor
        let glowB: BackdropColor
        let shadowOpacity: Double
        let borderOpacity: Double

        if isDarkImage {
            top = BackdropColor(
                red: mix(primary.red, 0.14, 0.55),
                green: mix(primary.green, 0.16, 0.55),
                blue: mix(primary.blue, 0.24, 0.55)
            )
            bottom = BackdropColor(
                red: mix(secondary.red, 0.07, 0.65),
                green: mix(secondary.green, 0.08, 0.65),
                blue: mix(secondary.blue, 0.13, 0.65)
            )
            glowA = BackdropColor(
                red: min(1.0, primary.red * 0.7 + 0.30),
                green: min(1.0, primary.green * 0.7 + 0.35),
                blue: min(1.0, primary.blue * 0.7 + 0.42),
                alpha: 0.34
            )
            glowB = BackdropColor(
                red: min(1.0, secondary.red * 0.7 + 0.25),
                green: min(1.0, secondary.green * 0.7 + 0.22),
                blue: min(1.0, secondary.blue * 0.7 + 0.38),
                alpha: 0.28
            )
            shadowOpacity = 0.52
            borderOpacity = 0.28
        } else {
            top = BackdropColor(
                red: mix(primary.red, 0.96, 0.68),
                green: mix(primary.green, 0.97, 0.68),
                blue: mix(primary.blue, 0.99, 0.68)
            )
            bottom = BackdropColor(
                red: mix(secondary.red, 0.84, 0.58),
                green: mix(secondary.green, 0.88, 0.58),
                blue: mix(secondary.blue, 0.94, 0.58)
            )
            glowA = BackdropColor(
                red: mix(primary.red, 0.98, 0.45),
                green: mix(primary.green, 0.98, 0.45),
                blue: mix(primary.blue, 1.0, 0.45),
                alpha: 0.52
            )
            glowB = BackdropColor(
                red: mix(secondary.red, 0.72, 0.45),
                green: mix(secondary.green, 0.80, 0.45),
                blue: mix(secondary.blue, 0.92, 0.45),
                alpha: 0.42
            )
            shadowOpacity = 0.24
            borderOpacity = 0.70
        }

        return BackdropConfig(
            padding: padding,
            cornerRadius: cornerRadius,
            shadowRadius: shadowRadius,
            shadowOpacity: shadowOpacity,
            topColor: top,
            bottomColor: bottom,
            glows: [
                BackdropGlow(color: glowA, center: CGPoint(x: 0.20, y: 0.84), radius: 0.68),
                BackdropGlow(color: glowB, center: CGPoint(x: 0.82, y: 0.20), radius: 0.70)
            ],
            gradientAngle: -40,
            borderOpacity: borderOpacity,
            outerHairlineOpacity: isDarkImage ? 0.26 : 0.08,
            outerCornerRadius: outerCornerRadius
        )
    }

    public static func customConfig(
        seedColor: BackdropColor,
        padding: Double = 40,
        logicalSize: CGSize? = nil,
        outerRounded: Bool = false
    ) -> BackdropConfig {
        let srgb = seedColor.nsColor.usingColorSpace(.sRGB) ?? NSColor(calibratedRed: 0.38, green: 0.48, blue: 0.92, alpha: 1)
        var rawHue: CGFloat = 0
        var rawSat: CGFloat = 0
        var rawBri: CGFloat = 0
        var rawAlpha: CGFloat = 1
        srgb.getHue(&rawHue, saturation: &rawSat, brightness: &rawBri, alpha: &rawAlpha)

        let hue = rawHue.isFinite ? Double(rawHue) : 0.6
        let sat = rawSat.isFinite ? Double(rawSat) : 0.0
        let bri = rawBri.isFinite ? Double(rawBri) : 0.5

        if sat < 0.08 {
            return bri >= 0.45
                ? config(for: .studioLight, image: nil, padding: padding, logicalSize: logicalSize, outerRounded: outerRounded)
                : config(for: .obsidianDark, image: nil, padding: padding, logicalSize: logicalSize, outerRounded: outerRounded)
        }

        let shortSide = logicalSize.map { Double(min($0.width, $0.height)) } ?? 400.0
        let radii = Self.radii(padding: padding, shortSide: shortSide, outerRounded: outerRounded)
        let cornerRadius = radii.inner
        let outerCornerRadius = radii.outer
        let shadowRadius = min(42, max(12, padding * 0.65))

        // Soften neon/harsh saturation and constrain brightness to tasteful range
        let clampedSat = min(0.72, max(0.18, sat * 0.82))
        let topBri = min(0.90, max(0.36, bri))
        let bottomHue = wrapHue(hue + 0.067) // +24 deg
        let bottomSat = min(0.78, clampedSat * 1.08)
        let bottomBri = max(0.22, topBri * 0.72)

        let glowAHue = wrapHue(hue - 0.05) // -18 deg
        let glowASat = max(0.10, clampedSat * 0.55)
        let glowABri = min(0.98, topBri + 0.22)

        let glowBHue = wrapHue(hue + 0.10) // +36 deg
        let glowBSat = min(0.76, clampedSat * 0.95)
        let glowBBri = max(0.18, bottomBri * 0.85)

        let topColor = colorFromHSB(h: hue, s: clampedSat, b: topBri)
        let bottomColor = colorFromHSB(h: bottomHue, s: bottomSat, b: bottomBri)
        let glowA = colorFromHSB(h: glowAHue, s: glowASat, b: glowABri, alpha: 0.44)
        let glowB = colorFromHSB(h: glowBHue, s: glowBSat, b: glowBBri, alpha: 0.36)

        let lum = 0.2126 * topColor.red + 0.7152 * topColor.green + 0.0722 * topColor.blue
        let isDark = lum < 0.42

        return BackdropConfig(
            padding: padding,
            cornerRadius: cornerRadius,
            shadowRadius: shadowRadius,
            shadowOpacity: isDark ? 0.46 : 0.26,
            topColor: topColor,
            bottomColor: bottomColor,
            glows: [
                BackdropGlow(color: glowA, center: CGPoint(x: 0.20, y: 0.84), radius: 0.66),
                BackdropGlow(color: glowB, center: CGPoint(x: 0.84, y: 0.18), radius: 0.68)
            ],
            gradientAngle: -42,
            borderOpacity: isDark ? 0.30 : 0.60,
            outerHairlineOpacity: isDark ? 0.20 : 0.10,
            outerCornerRadius: outerCornerRadius
        )
    }

    private static func wrapHue(_ h: Double) -> Double {
        let m = h.truncatingRemainder(dividingBy: 1.0)
        return m < 0 ? m + 1.0 : m
    }

    private static func colorFromHSB(h: Double, s: Double, b: Double, alpha: Double = 1.0) -> BackdropColor {
        let c = NSColor(calibratedHue: h, saturation: s, brightness: b, alpha: alpha)
            .usingColorSpace(.sRGB) ?? NSColor.systemBlue
        return BackdropColor(
            red: Double(c.redComponent),
            green: Double(c.greenComponent),
            blue: Double(c.blueComponent),
            alpha: alpha
        )
    }

    private struct PaletteCacheState {
        var entries: [ObjectIdentifier: (BackdropColor, BackdropColor, Double)] = [:]
        var order: [ObjectIdentifier] = []
    }

    private static let paletteCacheLock = OSAllocatedUnfairLock(initialState: PaletteCacheState())
    private static let maxPaletteEntries = 16

    private static func samplePalette(from image: CGImage) -> (BackdropColor, BackdropColor, Double) {
        let key = ObjectIdentifier(image)
        if let hit = paletteCacheLock.withLock({ state -> (BackdropColor, BackdropColor, Double)? in
            guard let value = state.entries[key] else { return nil }
            if let idx = state.order.firstIndex(of: key) {
                state.order.remove(at: idx)
                state.order.append(key)
            }
            return value
        }) {
            return hit
        }

        let side = 16
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &pixels,
            width: side,
            height: side,
            bitsPerComponent: 8,
            bytesPerRow: side * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return (
                BackdropColor(red: 0.45, green: 0.62, blue: 0.92),
                BackdropColor(red: 0.58, green: 0.46, blue: 0.86),
                0.65
            )
        }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))

        var sumR = 0.0
        var sumG = 0.0
        var sumB = 0.0
        var accentR = 0.0
        var accentG = 0.0
        var accentB = 0.0
        var accentWeight = 0.0
        var count = 0.0

        for i in stride(from: 0, to: pixels.count, by: 4) {
            let r = Double(pixels[i]) / 255.0
            let g = Double(pixels[i + 1]) / 255.0
            let b = Double(pixels[i + 2]) / 255.0
            sumR += r
            sumG += g
            sumB += b
            count += 1

            let maxC = max(r, max(g, b))
            let minC = min(r, min(g, b))
            let sat = maxC > 0 ? (maxC - minC) / maxC : 0
            let weight = 0.15 + sat * 2.5
            accentR += r * weight
            accentG += g * weight
            accentB += b * weight
            accentWeight += weight
        }

        let avgR = sumR / max(1, count)
        let avgG = sumG / max(1, count)
        let avgB = sumB / max(1, count)
        let luminance = 0.2126 * avgR + 0.7152 * avgG + 0.0722 * avgB

        let primary = BackdropColor(
            red: accentR / max(0.01, accentWeight),
            green: accentG / max(0.01, accentWeight),
            blue: accentB / max(0.01, accentWeight)
        )
        let secondary = BackdropColor(
            red: mix(primary.red, 1.0 - avgR * 0.35, 0.25),
            green: mix(primary.green, 0.55, 0.20),
            blue: mix(primary.blue, 0.85, 0.28)
        )
        let result = (primary, secondary, luminance)
        paletteCacheLock.withLock { state in
            if state.entries[key] == nil {
                state.order.append(key)
            }
            state.entries[key] = result
            while state.order.count > maxPaletteEntries {
                let oldest = state.order.removeFirst()
                state.entries.removeValue(forKey: oldest)
            }
        }
        return result
    }

    private static func mix(_ a: Double, _ b: Double, _ t: Double) -> Double {
        a * (1 - t) + b * t
    }
}

public enum BackdropRenderer {
    private struct RenderCacheKey: Hashable {
        let imageID: ObjectIdentifier
        let config: BackdropConfig
        let pixelWidth: Int
        let pixelHeight: Int
    }

    private struct RenderCacheState {
        var entries: [RenderCacheKey: CGImage] = [:]
        var order: [RenderCacheKey] = []
    }

    private static let renderCacheLock = OSAllocatedUnfairLock(initialState: RenderCacheState())
    private static let maxRenderCacheEntries = 8
    private static let maxCachedSidePixels = 4096

    public static func clearCache() {
        renderCacheLock.withLock { state in
            state.entries.removeAll(keepingCapacity: false)
            state.order.removeAll(keepingCapacity: false)
        }
    }

    public static func draw(
        image: CGImage,
        logicalSize: CGSize,
        config: BackdropConfig,
        in rect: NSRect,
        zoom: Double
    ) {
        if let cgContext = NSGraphicsContext.current?.cgContext {
            let deviceSize = cgContext.convertToDeviceSpace(rect.size)
            let pixelW = max(1, Int(abs(deviceSize.width).rounded()))
            let pixelH = max(1, Int(abs(deviceSize.height).rounded()))
            if pixelW <= maxCachedSidePixels && pixelH <= maxCachedSidePixels {
                let key = RenderCacheKey(
                    imageID: ObjectIdentifier(image),
                    config: config,
                    pixelWidth: pixelW,
                    pixelHeight: pixelH
                )
                if let cached = cachedComposite(for: key) {
                    cgContext.saveGState()
                    cgContext.interpolationQuality = .high
                    cgContext.draw(cached, in: rect)
                    cgContext.restoreGState()
                    return
                }
                if let offscreen = renderCompositeOffscreen(
                    image: image,
                    logicalSize: logicalSize,
                    config: config,
                    pixelWidth: pixelW,
                    pixelHeight: pixelH,
                    targetSize: rect.size,
                    zoom: zoom
                ) {
                    storeComposite(offscreen, for: key)
                    cgContext.saveGState()
                    cgContext.interpolationQuality = .high
                    cgContext.draw(offscreen, in: rect)
                    cgContext.restoreGState()
                    return
                }
            }
        }
        drawDirect(image: image, logicalSize: logicalSize, config: config, in: rect, zoom: zoom)
    }

    private static func cachedComposite(for key: RenderCacheKey) -> CGImage? {
        renderCacheLock.withLock { state in
            guard let img = state.entries[key] else { return nil }
            if let idx = state.order.firstIndex(of: key) {
                state.order.remove(at: idx)
                state.order.append(key)
            }
            return img
        }
    }

    private static func storeComposite(_ image: CGImage, for key: RenderCacheKey) {
        renderCacheLock.withLock { state in
            if state.entries[key] == nil {
                state.order.append(key)
            }
            state.entries[key] = image
            while state.order.count > maxRenderCacheEntries {
                let oldest = state.order.removeFirst()
                state.entries.removeValue(forKey: oldest)
            }
        }
    }

    private static func renderCompositeOffscreen(
        image: CGImage,
        logicalSize: CGSize,
        config: BackdropConfig,
        pixelWidth: Int,
        pixelHeight: Int,
        targetSize: CGSize,
        zoom: Double
    ) -> CGImage? {
        guard targetSize.width > 0, targetSize.height > 0,
              let representation = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: pixelWidth,
                pixelsHigh: pixelHeight,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
              ),
              let nsContext = NSGraphicsContext(bitmapImageRep: representation) else {
            return nil
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsContext
        nsContext.imageInterpolation = .high
        let cg = nsContext.cgContext
        cg.scaleBy(
            x: CGFloat(pixelWidth) / targetSize.width,
            y: CGFloat(pixelHeight) / targetSize.height
        )
        drawDirect(
            image: image,
            logicalSize: logicalSize,
            config: config,
            in: NSRect(origin: .zero, size: targetSize),
            zoom: zoom
        )
        nsContext.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        return representation.cgImage
    }

    private static func drawDirect(
        image: CGImage,
        logicalSize: CGSize,
        config: BackdropConfig,
        in rect: NSRect,
        zoom: Double
    ) {
        let hasOuterCorner = config.outerCornerRadius > 0.5
        if hasOuterCorner {
            NSGraphicsContext.saveGraphicsState()
            let outerR = min(config.outerCornerRadius * zoom, min(rect.width, rect.height) * 0.45)
            NSBezierPath(roundedRect: rect, xRadius: outerR, yRadius: outerR).addClip()
        }
        defer {
            if hasOuterCorner {
                NSGraphicsContext.restoreGraphicsState()
            }
        }

        // 1. Base linear gradient
        NSGradient(colors: [config.topColor.nsColor, config.bottomColor.nsColor])?.draw(
            in: rect,
            angle: config.gradientAngle
        )

        // 2. Soft radial mesh glows clipped to background rect
        if let cgContext = NSGraphicsContext.current?.cgContext, !config.glows.isEmpty {
            cgContext.saveGState()
            cgContext.clip(to: rect)
            let maxSide = max(rect.width, rect.height)
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            for glow in config.glows {
                let center = CGPoint(
                    x: rect.minX + rect.width * glow.center.x,
                    y: rect.minY + rect.height * glow.center.y
                )
                let endRadius = maxSide * glow.radius
                let clearColor = CGColor(
                    red: glow.color.red,
                    green: glow.color.green,
                    blue: glow.color.blue,
                    alpha: 0
                )
                if let gradient = CGGradient(
                    colorsSpace: colorSpace,
                    colors: [glow.color.cgColor, clearColor] as CFArray,
                    locations: [0, 1]
                ) {
                    cgContext.drawRadialGradient(
                        gradient,
                        startCenter: center,
                        startRadius: 0,
                        endCenter: center,
                        endRadius: endRadius,
                        options: [.drawsAfterEndLocation]
                    )
                }
            }
            cgContext.restoreGState()
        }

        let padding = config.padding * zoom
        let content = rect.insetBy(dx: padding, dy: padding)
        guard content.width > 0, content.height > 0 else { return }

        let cornerRadius = min(
            config.cornerRadius * zoom,
            min(content.width, content.height) * 0.45
        )
        let roundedPath = NSBezierPath(
            roundedRect: content,
            xRadius: cornerRadius,
            yRadius: cornerRadius
        )

        // 3. Real floating drop shadow using transparency layer so addClip() does NOT clip the shadow
        if let cgContext = NSGraphicsContext.current?.cgContext {
            cgContext.saveGState()
            let blur = config.shadowRadius * zoom * 1.15
            let offsetY = -config.shadowRadius * zoom * 0.28
            cgContext.setShadow(
                offset: CGSize(width: 0, height: offsetY),
                blur: blur,
                color: CGColor(red: 0, green: 0, blue: 0, alpha: config.shadowOpacity)
            )
            cgContext.beginTransparencyLayer(auxiliaryInfo: nil)
            NSGraphicsContext.saveGraphicsState()
            roundedPath.addClip()
            cgContext.interpolationQuality = .high
            cgContext.draw(image, in: content)
            NSGraphicsContext.restoreGraphicsState()
            cgContext.endTransparencyLayer()
            cgContext.restoreGState()
        } else {
            NSGraphicsContext.saveGraphicsState()
            roundedPath.addClip()
            NSImage(cgImage: image, size: logicalSize).draw(in: content)
            NSGraphicsContext.restoreGraphicsState()
        }

        // 4. Crisp outer hairline + inner glass highlight border
        if config.outerHairlineOpacity > 0 {
            let outer = NSBezierPath(
                roundedRect: content,
                xRadius: cornerRadius,
                yRadius: cornerRadius
            )
            NSColor.black.withAlphaComponent(config.outerHairlineOpacity).setStroke()
            outer.lineWidth = max(0.5, 0.75 * zoom)
            outer.stroke()
        }

        if config.borderOpacity > 0 {
            let inset = max(0.5, 0.5 * zoom)
            let innerRect = content.insetBy(dx: inset, dy: inset)
            if innerRect.width > 2, innerRect.height > 2 {
                let inner = NSBezierPath(
                    roundedRect: innerRect,
                    xRadius: max(0, cornerRadius - inset),
                    yRadius: max(0, cornerRadius - inset)
                )
                NSColor.white.withAlphaComponent(config.borderOpacity).setStroke()
                inner.lineWidth = max(1.0, 1.0 * zoom)
                inner.stroke()
            }
        }
    }
}
