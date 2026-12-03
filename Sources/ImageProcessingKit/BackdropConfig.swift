import AppKit
import CoreFoundationKit
import CoreGraphics
import Foundation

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

    var nsColor: NSColor { NSColor(calibratedRed: red, green: green, blue: blue, alpha: alpha) }
    var cgColor: CGColor { CGColor(red: red, green: green, blue: blue, alpha: alpha) }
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
    case adaptive, studioLight, obsidianDark, warmSunset, oceanTeal, custom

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
            return (BackdropColor(red: 0.45, green: 0.65, blue: 0.98), BackdropColor(red: 0.78, green: 0.55, blue: 0.96))
        case .studioLight:
            return (BackdropColor(red: 0.98, green: 0.984, blue: 0.992), BackdropColor(red: 0.89, green: 0.905, blue: 0.93))
        case .obsidianDark:
            return (BackdropColor(red: 0.14, green: 0.145, blue: 0.155), BackdropColor(red: 0.045, green: 0.048, blue: 0.055))
        case .warmSunset:
            return (BackdropColor(red: 1.0, green: 0.604, blue: 0.384), BackdropColor(red: 0.914, green: 0.365, blue: 0.471))
        case .oceanTeal:
            return (BackdropColor(red: 0.220, green: 0.639, blue: 0.910), BackdropColor(red: 0.071, green: 0.431, blue: 0.510))
        case .custom:
            return (BackdropColor(red: 0.38, green: 0.48, blue: 0.92), BackdropColor(red: 0.52, green: 0.36, blue: 0.82))
        }
    }
}

public enum BackdropPalette {
    private struct PresetSpec {
        let shadowOpacity: Double
        let top: BackdropColor
        let bottom: BackdropColor
        let glows: [BackdropGlow]
        let gradientAngle: Double
        let borderOpacity: Double
        let outerHairlineOpacity: Double
    }

    private static let specs: [BackdropStylePreset: PresetSpec] = [
        .studioLight: PresetSpec(
            shadowOpacity: 0.18,
            top: BackdropColor(red: 0.980, green: 0.984, blue: 0.992),
            bottom: BackdropColor(red: 0.925, green: 0.937, blue: 0.957),
            glows: [BackdropGlow(color: BackdropColor(red: 1, green: 1, blue: 1, alpha: 0.70), center: CGPoint(x: 0.22, y: 0.84), radius: 0.65)],
            gradientAngle: -35, borderOpacity: 0.85, outerHairlineOpacity: 0.08
        ),
        .obsidianDark: PresetSpec(
            shadowOpacity: 0.58,
            top: BackdropColor(red: 0.110, green: 0.114, blue: 0.125),
            bottom: BackdropColor(red: 0.043, green: 0.047, blue: 0.055),
            glows: [BackdropGlow(color: BackdropColor(red: 1, green: 1, blue: 1, alpha: 0.09), center: CGPoint(x: 0.24, y: 0.86), radius: 0.60)],
            gradientAngle: -45, borderOpacity: 0.22, outerHairlineOpacity: 0.30
        ),
        .warmSunset: PresetSpec(
            shadowOpacity: 0.34,
            top: BackdropColor(red: 1.0, green: 0.604, blue: 0.384),
            bottom: BackdropColor(red: 0.914, green: 0.365, blue: 0.471),
            glows: [
                BackdropGlow(color: BackdropColor(red: 1.0, green: 0.824, blue: 0.490, alpha: 0.52), center: CGPoint(x: 0.20, y: 0.84), radius: 0.66),
                BackdropGlow(color: BackdropColor(red: 0.722, green: 0.231, blue: 0.435, alpha: 0.38), center: CGPoint(x: 0.84, y: 0.18), radius: 0.68)
            ],
            gradientAngle: -40, borderOpacity: 0.45, outerHairlineOpacity: 0.12
        ),
        .oceanTeal: PresetSpec(
            shadowOpacity: 0.36,
            top: BackdropColor(red: 0.220, green: 0.639, blue: 0.910),
            bottom: BackdropColor(red: 0.071, green: 0.431, blue: 0.510),
            glows: [
                BackdropGlow(color: BackdropColor(red: 0.486, green: 0.906, blue: 0.961, alpha: 0.46), center: CGPoint(x: 0.20, y: 0.84), radius: 0.65),
                BackdropGlow(color: BackdropColor(red: 0.055, green: 0.231, blue: 0.400, alpha: 0.46), center: CGPoint(x: 0.84, y: 0.18), radius: 0.70)
            ],
            gradientAngle: -42, borderOpacity: 0.44, outerHairlineOpacity: 0.14
        )
    ]

    public static func config(
        for preset: BackdropStylePreset,
        image: CGImage? = nil,
        customColor: BackdropColor? = nil,
        padding: Double = 40,
        logicalSize: CGSize? = nil,
        outerRounded: Bool = false
    ) -> BackdropConfig {
        switch preset {
        case .adaptive:
            if let image {
                return adaptiveConfig(for: image, padding: padding, logicalSize: logicalSize, outerRounded: outerRounded)
            }
            return makeConfig(spec: specs[.oceanTeal]!, padding: padding, shortSide: shortSide(logicalSize: logicalSize, image: nil), outerRounded: outerRounded)
        case .custom:
            return customConfig(
                seedColor: customColor ?? BackdropColor(red: 0.38, green: 0.48, blue: 0.92),
                padding: padding,
                logicalSize: logicalSize,
                outerRounded: outerRounded
            )
        default:
            return makeConfig(
                spec: specs[preset] ?? specs[.oceanTeal]!,
                padding: padding,
                shortSide: shortSide(logicalSize: logicalSize, image: image),
                outerRounded: outerRounded
            )
        }
    }

    public static func paddingRange(for logicalSize: CGSize) -> ClosedRange<Double> {
        let s = max(1.0, Double(min(logicalSize.width, logicalSize.height)))
        return max(6.0, min(14.0, (s * 0.04).rounded()))...max(64.0, min(120.0, (s * 0.24).rounded()))
    }

    public static func radii(padding: Double, shortSide: Double, outerRounded: Bool) -> (inner: Double, outer: Double) {
        let inner = min(16.0, max(4.0, min(shortSide * 0.08, padding * 0.48)))
        return (inner, outerRounded ? min(24.0, inner + padding * 0.45) : 0.0)
    }

    public static func adaptiveConfig(
        for image: CGImage,
        padding: Double = 40,
        logicalSize: CGSize? = nil,
        outerRounded: Bool = false
    ) -> BackdropConfig {
        let (primary, secondary, luminance) = samplePalette(from: image)
        let isDark = luminance < 0.42
        let top = isDark
            ? BackdropColor(red: mix(primary.red, 0.14, 0.55), green: mix(primary.green, 0.16, 0.55), blue: mix(primary.blue, 0.24, 0.55))
            : BackdropColor(red: mix(primary.red, 0.96, 0.68), green: mix(primary.green, 0.97, 0.68), blue: mix(primary.blue, 0.99, 0.68))
        let bottom = isDark
            ? BackdropColor(red: mix(secondary.red, 0.07, 0.65), green: mix(secondary.green, 0.08, 0.65), blue: mix(secondary.blue, 0.13, 0.65))
            : BackdropColor(red: mix(secondary.red, 0.84, 0.58), green: mix(secondary.green, 0.88, 0.58), blue: mix(secondary.blue, 0.94, 0.58))
        let glowA = isDark
            ? BackdropColor(red: min(1, primary.red * 0.7 + 0.30), green: min(1, primary.green * 0.7 + 0.35), blue: min(1, primary.blue * 0.7 + 0.42), alpha: 0.34)
            : BackdropColor(red: mix(primary.red, 0.98, 0.45), green: mix(primary.green, 0.98, 0.45), blue: mix(primary.blue, 1.0, 0.45), alpha: 0.52)
        let glowB = isDark
            ? BackdropColor(red: min(1, secondary.red * 0.7 + 0.25), green: min(1, secondary.green * 0.7 + 0.22), blue: min(1, secondary.blue * 0.7 + 0.38), alpha: 0.28)
            : BackdropColor(red: mix(secondary.red, 0.72, 0.45), green: mix(secondary.green, 0.80, 0.45), blue: mix(secondary.blue, 0.92, 0.45), alpha: 0.42)

        return makeConfig(
            spec: PresetSpec(
                shadowOpacity: isDark ? 0.52 : 0.24,
                top: top,
                bottom: bottom,
                glows: [
                    BackdropGlow(color: glowA, center: CGPoint(x: 0.20, y: 0.84), radius: 0.68),
                    BackdropGlow(color: glowB, center: CGPoint(x: 0.82, y: 0.20), radius: 0.70)
                ],
                gradientAngle: -40,
                borderOpacity: isDark ? 0.28 : 0.70,
                outerHairlineOpacity: isDark ? 0.26 : 0.08
            ),
            padding: padding,
            shortSide: shortSide(logicalSize: logicalSize, image: image),
            outerRounded: outerRounded
        )
    }

    public static func customConfig(
        seedColor: BackdropColor,
        padding: Double = 40,
        logicalSize: CGSize? = nil,
        outerRounded: Bool = false
    ) -> BackdropConfig {
        let srgb = seedColor.nsColor.usingColorSpace(.sRGB) ?? NSColor(calibratedRed: 0.38, green: 0.48, blue: 0.92, alpha: 1)
        var rawHue: CGFloat = 0, rawSat: CGFloat = 0, rawBri: CGFloat = 0, rawAlpha: CGFloat = 1
        srgb.getHue(&rawHue, saturation: &rawSat, brightness: &rawBri, alpha: &rawAlpha)
        let hue = rawHue.isFinite ? Double(rawHue) : 0.6
        let sat = rawSat.isFinite ? Double(rawSat) : 0.0
        let bri = rawBri.isFinite ? Double(rawBri) : 0.5

        if sat < 0.08 {
            return config(for: bri >= 0.45 ? .studioLight : .obsidianDark, padding: padding, logicalSize: logicalSize, outerRounded: outerRounded)
        }

        let clampedSat = min(0.72, max(0.18, sat * 0.82))
        let topBri = min(0.90, max(0.36, bri))
        let bottomBri = max(0.22, topBri * 0.72)
        let topColor = colorFromHSB(h: hue, s: clampedSat, b: topBri)
        let bottomColor = colorFromHSB(h: wrapHue(hue + 0.067), s: min(0.78, clampedSat * 1.08), b: bottomBri)
        let glowA = colorFromHSB(h: wrapHue(hue - 0.05), s: max(0.10, clampedSat * 0.55), b: min(0.98, topBri + 0.22), alpha: 0.44)
        let glowB = colorFromHSB(h: wrapHue(hue + 0.10), s: min(0.76, clampedSat * 0.95), b: max(0.18, bottomBri * 0.85), alpha: 0.36)
        let isDark = (0.2126 * topColor.red + 0.7152 * topColor.green + 0.0722 * topColor.blue) < 0.42

        return makeConfig(
            spec: PresetSpec(
                shadowOpacity: isDark ? 0.46 : 0.26,
                top: topColor,
                bottom: bottomColor,
                glows: [
                    BackdropGlow(color: glowA, center: CGPoint(x: 0.20, y: 0.84), radius: 0.66),
                    BackdropGlow(color: glowB, center: CGPoint(x: 0.84, y: 0.18), radius: 0.68)
                ],
                gradientAngle: -42,
                borderOpacity: isDark ? 0.30 : 0.60,
                outerHairlineOpacity: isDark ? 0.20 : 0.10
            ),
            padding: padding,
            shortSide: shortSide(logicalSize: logicalSize, image: nil),
            outerRounded: outerRounded
        )
    }

    private static func shortSide(logicalSize: CGSize?, image: CGImage?) -> Double {
        if let logicalSize { return Double(min(logicalSize.width, logicalSize.height)) }
        if let image { return Double(min(image.width, image.height)) }
        return 400.0
    }

    private static func makeConfig(spec: PresetSpec, padding: Double, shortSide: Double, outerRounded: Bool) -> BackdropConfig {
        let radii = Self.radii(padding: padding, shortSide: shortSide, outerRounded: outerRounded)
        return BackdropConfig(
            padding: padding,
            cornerRadius: radii.inner,
            shadowRadius: min(42, max(12, padding * 0.65)),
            shadowOpacity: spec.shadowOpacity,
            topColor: spec.top,
            bottomColor: spec.bottom,
            glows: spec.glows,
            gradientAngle: spec.gradientAngle,
            borderOpacity: spec.borderOpacity,
            outerHairlineOpacity: spec.outerHairlineOpacity,
            outerCornerRadius: radii.outer
        )
    }

    private static func wrapHue(_ h: Double) -> Double {
        let m = h.truncatingRemainder(dividingBy: 1.0)
        return m < 0 ? m + 1.0 : m
    }

    private static func colorFromHSB(h: Double, s: Double, b: Double, alpha: Double = 1.0) -> BackdropColor {
        let c = NSColor(calibratedHue: h, saturation: s, brightness: b, alpha: alpha).usingColorSpace(.sRGB) ?? .systemBlue
        return BackdropColor(red: Double(c.redComponent), green: Double(c.greenComponent), blue: Double(c.blueComponent), alpha: alpha)
    }

    private struct PaletteResult: Sendable {
        let primary: BackdropColor
        let secondary: BackdropColor
        let luminance: Double
    }

    private static let paletteCache = LRUCache<ObjectIdentifier, PaletteResult>(capacity: 16)

    private static func samplePalette(from image: CGImage) -> (BackdropColor, BackdropColor, Double) {
        let result = paletteCache.getOrInsert(ObjectIdentifier(image)) {
            let side = 16
            var pixels = [UInt8](repeating: 0, count: side * side * 4)
            guard let ctx = CGContext(
                data: &pixels, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                return PaletteResult(
                    primary: BackdropColor(red: 0.45, green: 0.62, blue: 0.92),
                    secondary: BackdropColor(red: 0.58, green: 0.46, blue: 0.86),
                    luminance: 0.65
                )
            }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))

            var sumR = 0.0, sumG = 0.0, sumB = 0.0
            var accentR = 0.0, accentG = 0.0, accentB = 0.0, accentWeight = 0.0
            let count = Double(side * side)

            for i in stride(from: 0, to: pixels.count, by: 4) {
                let r = Double(pixels[i]) / 255.0
                let g = Double(pixels[i + 1]) / 255.0
                let b = Double(pixels[i + 2]) / 255.0
                sumR += r; sumG += g; sumB += b
                let maxC = max(r, max(g, b)), minC = min(r, min(g, b))
                let sat = maxC > 0 ? (maxC - minC) / maxC : 0
                let weight = 0.15 + sat * 2.5
                accentR += r * weight; accentG += g * weight; accentB += b * weight; accentWeight += weight
            }

            let avgR = sumR / count, avgG = sumG / count, avgB = sumB / count
            let luminance = 0.2126 * avgR + 0.7152 * avgG + 0.0722 * avgB
            let primary = BackdropColor(red: accentR / max(0.01, accentWeight), green: accentG / max(0.01, accentWeight), blue: accentB / max(0.01, accentWeight))
            let secondary = BackdropColor(red: mix(primary.red, 1.0 - avgR * 0.35, 0.25), green: mix(primary.green, 0.55, 0.20), blue: mix(primary.blue, 0.85, 0.28))
            return PaletteResult(primary: primary, secondary: secondary, luminance: luminance)
        }!
        return (result.primary, result.secondary, result.luminance)
    }

    private static func mix(_ a: Double, _ b: Double, _ t: Double) -> Double { a * (1 - t) + b * t }
}

public enum BackdropRenderer {
    private struct RenderCacheKey: Hashable {
        let imageID: ObjectIdentifier
        let config: BackdropConfig
        let pixelWidth: Int
        let pixelHeight: Int
    }

    private static let renderCache = LRUCache<RenderCacheKey, CGImage>(capacity: 8)
    private static let maxCachedSidePixels = 4096

    public static func clearCache() {
        renderCache.removeAll()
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
                let key = RenderCacheKey(imageID: ObjectIdentifier(image), config: config, pixelWidth: pixelW, pixelHeight: pixelH)
                if let cached = renderCache.getOrInsert(key, produce: {
                    renderCompositeOffscreen(image: image, logicalSize: logicalSize, config: config, pixelWidth: pixelW, pixelHeight: pixelH, targetSize: rect.size, zoom: zoom)
                }) {
                    cgContext.saveGState()
                    cgContext.interpolationQuality = .high
                    cgContext.draw(cached, in: rect)
                    cgContext.restoreGState()
                    return
                }
            }
        }
        drawDirect(image: image, logicalSize: logicalSize, config: config, in: rect, zoom: zoom)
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
              let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: pixelWidth, pixelsHigh: pixelHeight,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
              ),
              let nsContext = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsContext
        nsContext.imageInterpolation = .high
        nsContext.cgContext.scaleBy(x: CGFloat(pixelWidth) / targetSize.width, y: CGFloat(pixelHeight) / targetSize.height)
        drawDirect(image: image, logicalSize: logicalSize, config: config, in: NSRect(origin: .zero, size: targetSize), zoom: zoom)
        nsContext.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        return rep.cgImage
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
        defer { if hasOuterCorner { NSGraphicsContext.restoreGraphicsState() } }

        NSGradient(colors: [config.topColor.nsColor, config.bottomColor.nsColor])?.draw(in: rect, angle: config.gradientAngle)

        if let cgContext = NSGraphicsContext.current?.cgContext, !config.glows.isEmpty {
            cgContext.saveGState()
            cgContext.clip(to: rect)
            let maxSide = max(rect.width, rect.height)
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            for glow in config.glows {
                let center = CGPoint(x: rect.minX + rect.width * glow.center.x, y: rect.minY + rect.height * glow.center.y)
                let clearColor = CGColor(red: glow.color.red, green: glow.color.green, blue: glow.color.blue, alpha: 0)
                if let gradient = CGGradient(colorsSpace: colorSpace, colors: [glow.color.cgColor, clearColor] as CFArray, locations: [0, 1]) {
                    cgContext.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center, endRadius: maxSide * glow.radius, options: [.drawsAfterEndLocation])
                }
            }
            cgContext.restoreGState()
        }

        let padding = config.padding * zoom
        let content = rect.insetBy(dx: padding, dy: padding)
        guard content.width > 0, content.height > 0 else { return }

        let cornerRadius = min(config.cornerRadius * zoom, min(content.width, content.height) * 0.45)
        let roundedPath = NSBezierPath(roundedRect: content, xRadius: cornerRadius, yRadius: cornerRadius)

        if let cgContext = NSGraphicsContext.current?.cgContext {
            cgContext.saveGState()
            cgContext.setShadow(
                offset: CGSize(width: 0, height: -config.shadowRadius * zoom * 0.28),
                blur: config.shadowRadius * zoom * 1.15,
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

        if config.outerHairlineOpacity > 0 {
            let outer = NSBezierPath(roundedRect: content, xRadius: cornerRadius, yRadius: cornerRadius)
            NSColor.black.withAlphaComponent(config.outerHairlineOpacity).setStroke()
            outer.lineWidth = max(0.75, 1.0 * zoom)
            outer.stroke()
        }

        if config.borderOpacity > 0 {
            let inset = max(0.75, 1.0 * zoom)
            let innerRect = content.insetBy(dx: inset, dy: inset)
            if innerRect.width > 4, innerRect.height > 4 {
                let innerR = max(0, cornerRadius - inset)
                let inner = NSBezierPath(roundedRect: innerRect, xRadius: innerR, yRadius: innerR)
                NSColor.white.withAlphaComponent(config.borderOpacity).setStroke()
                inner.lineWidth = max(0.75, 1.0 * zoom)
                inner.stroke()
            }
        }
    }
}
