import Accelerate
import AppKit
import CoreFoundationKit
import CoreGraphics
import Foundation

public struct BackdropColor: Sendable, Equatable, Hashable {
    public var red, green, blue, alpha: Double
    public init(red: Double, green: Double, blue: Double, alpha: Double = 1) {
        self.red = red; self.green = green; self.blue = blue; self.alpha = alpha
    }
    var nsColor: NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }

    var cgColor: CGColor {
        CGColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }
}

public struct BackdropGlow: Sendable, Equatable, Hashable {
    public var color: BackdropColor
    public var center: CGPoint
    public var radius: Double
    public init(color: BackdropColor, center: CGPoint, radius: Double) {
        self.color = color; self.center = center; self.radius = radius
    }
    public func hash(into hasher: inout Hasher) {
        hasher.combine(color); hasher.combine(center.x); hasher.combine(center.y); hasher.combine(radius)
    }
}

public struct BackdropConfig: Sendable, Equatable, Hashable {
    public var padding, cornerRadius, shadowRadius, shadowOpacity: Double
    public var topColor, bottomColor: BackdropColor
    public var glows: [BackdropGlow]
    public var gradientAngle, borderOpacity, outerHairlineOpacity, outerCornerRadius: Double

    public init(
        padding: Double = 40, cornerRadius: Double = 18, shadowRadius: Double = 28, shadowOpacity: Double = 0.28,
        topColor: BackdropColor = BackdropColor(red: 0.97, green: 0.98, blue: 0.99),
        bottomColor: BackdropColor = BackdropColor(red: 0.91, green: 0.93, blue: 0.96),
        glows: [BackdropGlow] = [], gradientAngle: Double = -45, borderOpacity: Double = 0.5,
        outerHairlineOpacity: Double = 0.1, outerCornerRadius: Double = 0
    ) {
        self.padding = padding; self.cornerRadius = cornerRadius; self.shadowRadius = shadowRadius
        self.shadowOpacity = shadowOpacity; self.topColor = topColor; self.bottomColor = bottomColor
        self.glows = glows; self.gradientAngle = gradientAngle; self.borderOpacity = borderOpacity
        self.outerHairlineOpacity = outerHairlineOpacity; self.outerCornerRadius = outerCornerRadius
    }

    public func adapted(for logicalSize: CGSize) -> BackdropConfig {
        let range = BackdropPalette.paddingRange(for: logicalSize)
        let clampedPadding = min(range.upperBound, max(range.lowerBound, padding))
        let radii = BackdropPalette.radii(padding: clampedPadding, shortSide: Double(min(logicalSize.width, logicalSize.height)), outerRounded: outerCornerRadius > 0.5)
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
    public static var builtInPresets: [BackdropStylePreset] { [.adaptive, .studioLight, .obsidianDark, .warmSunset, .oceanTeal] }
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
        case .adaptive: (BackdropColor(red: 0.45, green: 0.65, blue: 0.98), BackdropColor(red: 0.78, green: 0.55, blue: 0.96))
        case .studioLight: (BackdropColor(red: 0.98, green: 0.984, blue: 0.992), BackdropColor(red: 0.89, green: 0.905, blue: 0.93))
        case .obsidianDark: (BackdropColor(red: 0.14, green: 0.145, blue: 0.155), BackdropColor(red: 0.045, green: 0.048, blue: 0.055))
        case .warmSunset: (BackdropColor(red: 1.0, green: 0.604, blue: 0.384), BackdropColor(red: 0.914, green: 0.365, blue: 0.471))
        case .oceanTeal: (BackdropColor(red: 0.220, green: 0.639, blue: 0.910), BackdropColor(red: 0.071, green: 0.431, blue: 0.510))
        case .custom: (BackdropColor(red: 0.38, green: 0.48, blue: 0.92), BackdropColor(red: 0.52, green: 0.36, blue: 0.82))
        }
    }
}

public enum BackdropPalette {
    private struct PresetSpec {
        let shadowOpacity: Double
        let top, bottom: BackdropColor
        let glows: [BackdropGlow]
        let gradientAngle, borderOpacity, outerHairlineOpacity: Double
    }

    private static let specs: [BackdropStylePreset: PresetSpec] = [
        .studioLight: PresetSpec(shadowOpacity: 0.18, top: .init(red: 0.980, green: 0.984, blue: 0.992), bottom: .init(red: 0.925, green: 0.937, blue: 0.957), glows: [.init(color: .init(red: 1, green: 1, blue: 1, alpha: 0.70), center: CGPoint(x: 0.22, y: 0.84), radius: 0.65)], gradientAngle: -35, borderOpacity: 0.85, outerHairlineOpacity: 0.08),
        .obsidianDark: PresetSpec(shadowOpacity: 0.58, top: .init(red: 0.110, green: 0.114, blue: 0.125), bottom: .init(red: 0.043, green: 0.047, blue: 0.055), glows: [.init(color: .init(red: 1, green: 1, blue: 1, alpha: 0.09), center: CGPoint(x: 0.24, y: 0.86), radius: 0.60)], gradientAngle: -45, borderOpacity: 0.22, outerHairlineOpacity: 0.30),
        .warmSunset: PresetSpec(shadowOpacity: 0.34, top: .init(red: 1.0, green: 0.604, blue: 0.384), bottom: .init(red: 0.914, green: 0.365, blue: 0.471), glows: [.init(color: .init(red: 1.0, green: 0.824, blue: 0.490, alpha: 0.52), center: CGPoint(x: 0.20, y: 0.84), radius: 0.66), .init(color: .init(red: 0.722, green: 0.231, blue: 0.435, alpha: 0.38), center: CGPoint(x: 0.84, y: 0.18), radius: 0.68)], gradientAngle: -40, borderOpacity: 0.45, outerHairlineOpacity: 0.12),
        .oceanTeal: PresetSpec(shadowOpacity: 0.36, top: .init(red: 0.220, green: 0.639, blue: 0.910), bottom: .init(red: 0.071, green: 0.431, blue: 0.510), glows: [.init(color: .init(red: 0.486, green: 0.906, blue: 0.961, alpha: 0.46), center: CGPoint(x: 0.20, y: 0.84), radius: 0.65), .init(color: .init(red: 0.055, green: 0.231, blue: 0.400, alpha: 0.46), center: CGPoint(x: 0.84, y: 0.18), radius: 0.70)], gradientAngle: -42, borderOpacity: 0.44, outerHairlineOpacity: 0.14)
    ]

    public static func config(for preset: BackdropStylePreset, image: CGImage? = nil, customColor: BackdropColor? = nil, padding: Double = 40, logicalSize: CGSize? = nil, outerRounded: Bool = false) -> BackdropConfig {
        switch preset {
        case .adaptive:
            if let image { return adaptiveConfig(for: image, padding: padding, logicalSize: logicalSize, outerRounded: outerRounded) }
            return makeConfig(spec: specs[.oceanTeal]!, padding: padding, shortSide: shortSide(logicalSize, nil), outerRounded: outerRounded)
        case .custom:
            return customConfig(seedColor: customColor ?? BackdropColor(red: 0.38, green: 0.48, blue: 0.92), padding: padding, logicalSize: logicalSize, outerRounded: outerRounded)
        default:
            return makeConfig(spec: specs[preset] ?? specs[.oceanTeal]!, padding: padding, shortSide: shortSide(logicalSize, image), outerRounded: outerRounded)
        }
    }

    public static func paddingRange(for logicalSize: CGSize) -> ClosedRange<Double> {
        let s = max(1.0, Double(min(logicalSize.width, logicalSize.height)))
        return max(4.0, min(8.0, (s * 0.015).rounded()))...max(32.0, min(72.0, (s * 0.14).rounded()))
    }

    public static func radii(padding: Double, shortSide: Double, outerRounded: Bool) -> (inner: Double, outer: Double) {
        let inner = min(16.0, max(4.0, min(shortSide * 0.08, padding * 0.48)))
        return (inner, outerRounded ? min(24.0, inner + padding * 0.45) : 0.0)
    }

    public static func adaptiveConfig(for image: CGImage, padding: Double = 40, logicalSize: CGSize? = nil, outerRounded: Bool = false) -> BackdropConfig {
        let (p, sec, lum) = samplePalette(from: image)
        let dark = lum < 0.42
        let top = dark ? mixC(p, 0.14, 0.16, 0.24, 0.55) : mixC(p, 0.96, 0.97, 0.99, 0.68)
        let bottom = dark ? mixC(sec, 0.07, 0.08, 0.13, 0.65) : mixC(sec, 0.84, 0.88, 0.94, 0.58)
        let glowA = dark ? BackdropColor(red: min(1, p.red * 0.7 + 0.30), green: min(1, p.green * 0.7 + 0.35), blue: min(1, p.blue * 0.7 + 0.42), alpha: 0.34) : mixC(p, 0.98, 0.98, 1.0, 0.45, alpha: 0.52)
        let glowB = dark ? BackdropColor(red: min(1, sec.red * 0.7 + 0.25), green: min(1, sec.green * 0.7 + 0.22), blue: min(1, sec.blue * 0.7 + 0.38), alpha: 0.28) : mixC(sec, 0.72, 0.80, 0.92, 0.45, alpha: 0.42)
        return makeConfig(spec: PresetSpec(shadowOpacity: dark ? 0.52 : 0.24, top: top, bottom: bottom, glows: [.init(color: glowA, center: CGPoint(x: 0.20, y: 0.84), radius: 0.68), .init(color: glowB, center: CGPoint(x: 0.82, y: 0.20), radius: 0.70)], gradientAngle: -40, borderOpacity: dark ? 0.28 : 0.70, outerHairlineOpacity: dark ? 0.26 : 0.08), padding: padding, shortSide: shortSide(logicalSize, image), outerRounded: outerRounded)
    }

    public static func customConfig(seedColor: BackdropColor, padding: Double = 40, logicalSize: CGSize? = nil, outerRounded: Bool = false) -> BackdropConfig {
        let srgb = seedColor.nsColor.usingColorSpace(.sRGB) ?? NSColor(calibratedRed: 0.38, green: 0.48, blue: 0.92, alpha: 1)
        var rawH: CGFloat = 0, rawS: CGFloat = 0, rawB: CGFloat = 0, rawA: CGFloat = 1
        srgb.getHue(&rawH, saturation: &rawS, brightness: &rawB, alpha: &rawA)
        let hue = rawH.isFinite ? Double(rawH) : 0.6, sat = rawS.isFinite ? Double(rawS) : 0.0, bri = rawB.isFinite ? Double(rawB) : 0.5
        if sat < 0.08 {
            return config(for: bri >= 0.45 ? .studioLight : .obsidianDark, padding: padding, logicalSize: logicalSize, outerRounded: outerRounded)
        }
        let cSat = min(0.72, max(0.18, sat * 0.82)), topBri = min(0.90, max(0.36, bri)), botBri = max(0.22, topBri * 0.72)
        let top = hsb(hue, cSat, topBri), bot = hsb(wrap(hue + 0.067), min(0.78, cSat * 1.08), botBri)
        let dark = (0.2126 * top.red + 0.7152 * top.green + 0.0722 * top.blue) < 0.42
        return makeConfig(spec: PresetSpec(shadowOpacity: dark ? 0.46 : 0.26, top: top, bottom: bot, glows: [
            .init(color: hsb(wrap(hue - 0.05), max(0.10, cSat * 0.55), min(0.98, topBri + 0.22), alpha: 0.44), center: CGPoint(x: 0.20, y: 0.84), radius: 0.66),
            .init(color: hsb(wrap(hue + 0.10), min(0.76, cSat * 0.95), max(0.18, botBri * 0.85), alpha: 0.36), center: CGPoint(x: 0.84, y: 0.18), radius: 0.68)
        ], gradientAngle: -42, borderOpacity: dark ? 0.30 : 0.60, outerHairlineOpacity: dark ? 0.20 : 0.10), padding: padding, shortSide: shortSide(logicalSize, nil), outerRounded: outerRounded)
    }

    private static func makeConfig(spec: PresetSpec, padding: Double, shortSide: Double, outerRounded: Bool) -> BackdropConfig {
        let r = radii(padding: padding, shortSide: shortSide, outerRounded: outerRounded)
        return BackdropConfig(padding: padding, cornerRadius: r.inner, shadowRadius: min(32, max(4, padding * 0.55)), shadowOpacity: spec.shadowOpacity, topColor: spec.top, bottomColor: spec.bottom, glows: spec.glows, gradientAngle: spec.gradientAngle, borderOpacity: spec.borderOpacity, outerHairlineOpacity: spec.outerHairlineOpacity, outerCornerRadius: r.outer)
    }

    private static func shortSide(_ logicalSize: CGSize?, _ image: CGImage?) -> Double {
        logicalSize.map { Double(min($0.width, $0.height)) } ?? image.map { Double(min($0.width, $0.height)) } ?? 400.0
    }
    private static func mixC(_ b: BackdropColor, _ r: Double, _ g: Double, _ bl: Double, _ t: Double, alpha: Double = 1) -> BackdropColor {
        BackdropColor(red: mix(b.red, r, t), green: mix(b.green, g, t), blue: mix(b.blue, bl, t), alpha: alpha)
    }
    private static func wrap(_ h: Double) -> Double { let m = h.truncatingRemainder(dividingBy: 1.0); return m < 0 ? m + 1.0 : m }
    private static func hsb(_ h: Double, _ s: Double, _ b: Double, alpha: Double = 1.0) -> BackdropColor {
        let c = NSColor(calibratedHue: h, saturation: s, brightness: b, alpha: alpha).usingColorSpace(.sRGB) ?? .systemBlue
        return BackdropColor(red: Double(c.redComponent), green: Double(c.greenComponent), blue: Double(c.blueComponent), alpha: alpha)
    }
    private static func mix(_ a: Double, _ b: Double, _ t: Double) -> Double { a * (1 - t) + b * t }

    private struct PaletteResult: Sendable {
        let primary: BackdropColor
        let secondary: BackdropColor
        let luminance: Double
    }
    private static let paletteCache = LRUCache<CGImageContentFingerprint, PaletteResult>(capacity: 16)
    public static func clearCache() { paletteCache.removeAll() }

    private static func samplePalette(from image: CGImage) -> (BackdropColor, BackdropColor, Double) {
        let fingerprint = CGImageContentFingerprint.forSession(image)
        let res = paletteCache.getOrInsert(fingerprint) {
            let side = 16
            var pixels = [UInt8](repeating: 0, count: side * side * 4)
            guard let ctx = CGContext(data: &pixels, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                return PaletteResult(primary: .init(red: 0.45, green: 0.62, blue: 0.92), secondary: .init(red: 0.58, green: 0.46, blue: 0.86), luminance: 0.65)
            }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            var sr = 0.0, sg = 0.0, sb = 0.0, ar = 0.0, ag = 0.0, ab = 0.0, aw = 0.0
            for i in stride(from: 0, to: pixels.count, by: 4) {
                let r = Double(pixels[i]) / 255, g = Double(pixels[i + 1]) / 255, b = Double(pixels[i + 2]) / 255
                sr += r; sg += g; sb += b
                let mx = max(r, max(g, b)), mn = min(r, min(g, b))
                let w = 0.15 + (mx > 0 ? (mx - mn) / mx : 0) * 2.5
                ar += r * w; ag += g * w; ab += b * w; aw += w
            }
            let cnt = Double(side * side), avgR = sr / cnt, avgG = sg / cnt, avgB = sb / cnt
            let prim = BackdropColor(red: ar / max(0.01, aw), green: ag / max(0.01, aw), blue: ab / max(0.01, aw))
            let sec = BackdropColor(red: mix(prim.red, 1.0 - avgR * 0.35, 0.25), green: mix(prim.green, 0.55, 0.20), blue: mix(prim.blue, 0.85, 0.28))
            return PaletteResult(primary: prim, secondary: sec, luminance: 0.2126 * avgR + 0.7152 * avgG + 0.0722 * avgB)
        }!
        return (res.primary, res.secondary, res.luminance)
    }
}

public enum BackdropRenderer {
    private struct RenderCacheKey: Hashable {
        let imageFingerprint: CGImageContentFingerprint
        let config: BackdropConfig
        let pixelWidth: Int
        let pixelHeight: Int
        let precision: BitmapPixelPrecision
        let usesMetal: Bool
    }

    private static let renderCache = LRUCache<RenderCacheKey, CGImage>(capacity: 8)
    private static let opacityCache = LRUCache<CGImageContentFingerprint, Bool>(capacity: 16)
    public static func clearCache() {
        renderCache.removeAll()
        opacityCache.removeAll()
        BackdropPalette.clearCache()
        MetalRenderContext.shared.clearTransientBuffers()
    }

    private static func shouldUseMetalBackdrop(
        image: CGImage,
        config: BackdropConfig,
        pixelWidth: Int,
        pixelHeight: Int
    ) -> Bool {
        guard HDRFeatureFlags.metalBackdropEnabled,
              MetalRenderContext.shared.isMetalAvailable,
              pixelWidth <= 8192,
              pixelHeight <= 8192,
              config.glows.count <= 4,
              image.height <= 16_384 else {
            return false
        }
        return isImageEffectivelyOpaque(image)
    }

    public static func renderedImage(
        image: CGImage,
        logicalSize: CGSize,
        config: BackdropConfig,
        pixelWidth: Int,
        pixelHeight: Int,
        zoom: Double
    ) -> CGImage? {
        let pw = max(1, pixelWidth)
        let ph = max(1, pixelHeight)
        let targetSize = CGSize(width: pw, height: ph)
        let precision = BitmapContextFactory.resolvedPrecision(for: image)
        let usesMetal = shouldUseMetalBackdrop(image: image, config: config, pixelWidth: pw, pixelHeight: ph)
        if pw <= 4096 && ph <= 4096 {
            return renderCache.getOrInsert(
                RenderCacheKey(
                    imageFingerprint: CGImageContentFingerprint.forSession(image),
                    config: config,
                    pixelWidth: pw,
                    pixelHeight: ph,
                    precision: precision,
                    usesMetal: usesMetal
                ),
                produce: {
                    renderCompositeOffscreen(
                        image: image,
                        logicalSize: logicalSize,
                        config: config,
                        pixelW: pw,
                        pixelH: ph,
                        targetSize: targetSize,
                        zoom: zoom,
                        precision: precision,
                        usesMetal: usesMetal
                    )
                }
            )
        }
        return renderCompositeOffscreen(
            image: image,
            logicalSize: logicalSize,
            config: config,
            pixelW: pw,
            pixelH: ph,
            targetSize: targetSize,
            zoom: zoom,
            precision: precision,
            usesMetal: usesMetal
        )
    }

    public static func draw(image: CGImage, logicalSize: CGSize, config: BackdropConfig, in rect: NSRect, zoom: Double) {
        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        draw(image: image, logicalSize: logicalSize, config: config, in: rect, cg: cg, zoom: zoom)
    }

    public static func draw(
        image: CGImage,
        logicalSize: CGSize,
        config: BackdropConfig,
        in rect: CGRect,
        cg: CGContext,
        zoom: Double
    ) {
        let dev = cg.convertToDeviceSpace(rect.size)
        let pw = max(1, Int(abs(dev.width).rounded()))
        let ph = max(1, Int(abs(dev.height).rounded()))
        let precision = BitmapContextFactory.resolvedPrecision(for: image)
        let usesMetal = shouldUseMetalBackdrop(image: image, config: config, pixelWidth: pw, pixelHeight: ph)
        if pw <= 4096 && ph <= 4096,
           let cached = renderCache.getOrInsert(
               RenderCacheKey(
                   imageFingerprint: CGImageContentFingerprint.forSession(image),
                   config: config,
                   pixelWidth: pw,
                   pixelHeight: ph,
                   precision: precision,
                   usesMetal: usesMetal
               ),
               produce: {
                   renderCompositeOffscreen(
                       image: image,
                       logicalSize: logicalSize,
                       config: config,
                       pixelW: pw,
                       pixelH: ph,
                       targetSize: rect.size,
                       zoom: zoom,
                       precision: precision,
                       usesMetal: usesMetal
                   )
               }
           ) {
            cg.saveGState()
            cg.interpolationQuality = .high
            cg.draw(cached, in: rect)
            cg.restoreGState()
            return
        }
        drawDirect(image: image, logicalSize: logicalSize, config: config, in: rect, cg: cg, zoom: zoom)
    }

    private static func resolvedColorSpace(for image: CGImage) -> CGColorSpace {
        let deviceName = CGColorSpaceCreateDeviceRGB().name
        if let cs = image.colorSpace, cs.model == .rgb, cs.supportsOutput, cs.name != deviceName {
            if let name = cs.name as String? {
                if name == (CGColorSpace.extendedLinearDisplayP3 as String)
                    || name == (CGColorSpace.extendedDisplayP3 as String)
                    || name == (CGColorSpace.itur_2100_PQ as String)
                    || name == (CGColorSpace.itur_2100_HLG as String) {
                    return CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
                }
                if name == (CGColorSpace.extendedLinearSRGB as String)
                    || name == (CGColorSpace.extendedSRGB as String) {
                    return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
                }
            }
            return cs
        }
        return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    }

    private static func renderCompositeOffscreen(
        image: CGImage,
        logicalSize: CGSize,
        config: BackdropConfig,
        pixelW: Int,
        pixelH: Int,
        targetSize: CGSize,
        zoom: Double,
        precision: BitmapPixelPrecision,
        usesMetal: Bool
    ) -> CGImage? {
        guard targetSize.width > 0, targetSize.height > 0 else { return nil }
        let outSpace: CGColorSpace = precision == .hdrFloat16
            ? BitmapContextFactory.extendedLinearDisplayP3
            : resolvedColorSpace(for: image)
        if usesMetal,
           let metalImage = MetalRenderContext.shared.renderBackdrop(
               image: image,
               config: config,
               pixelWidth: pixelW,
               pixelHeight: pixelH,
               zoom: zoom,
               precision: precision,
               outputColorSpace: outSpace,
               sourceKnownOpaque: true
           ) {
            return metalImage
        }
        guard let cg = BitmapContextFactory.makeContext(
            width: pixelW,
            height: pixelH,
            precision: precision,
            colorSpace: outSpace
        ) else { return nil }
        cg.interpolationQuality = .high
        cg.scaleBy(x: CGFloat(pixelW) / targetSize.width, y: CGFloat(pixelH) / targetSize.height)
        drawDirect(
            image: image,
            logicalSize: logicalSize,
            config: config,
            in: CGRect(origin: .zero, size: targetSize),
            cg: cg,
            zoom: zoom
        )
        let headroom: Float? = (precision == .hdrFloat16 && image.contentHeadroom > 1.001)
            ? image.contentHeadroom
            : nil
        return BitmapContextFactory.makeCGImage(from: cg, headroom: headroom)
    }

    private static func isImageEffectivelyOpaque(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipLast, .noneSkipFirst:
            return true
        default:
            break
        }
        let fp = CGImageContentFingerprint.forSession(image)
        return opacityCache.getOrInsert(fp) {
            computeIsImageEffectivelyOpaque(image)
        } ?? false
    }

    private static func computeIsImageEffectivelyOpaque(_ image: CGImage) -> Bool {
        if image.bitsPerComponent == 16,
           image.bitsPerPixel == 64,
           image.bitmapInfo.contains(.floatComponents) {
            let order = image.bitmapInfo.intersection(.byteOrderMask)
            guard (order == .byteOrder16Little || order.isEmpty),
                  (image.alphaInfo == .premultipliedLast || image.alphaInfo == .last) else {
                return false
            }
            let w = image.width
            let h = image.height
            let bpr = image.bytesPerRow
            guard w > 0, h > 0, bpr >= w * 8,
                  let data = image.dataProvider?.data,
                  let ptr = CFDataGetBytePtr(data),
                  CFDataGetLength(data) >= (h - 1) * bpr + w * 8 else {
                return false
            }
            let stripes = min(8, max(1, h))
            let flags = UnsafeMutablePointer<UInt8>.allocate(capacity: stripes)
            flags.initialize(repeating: 1, count: stripes)
            defer {
                flags.deinitialize(count: stripes)
                flags.deallocate()
            }
            let srcAddr = UInt(bitPattern: ptr)
            let fAddr = UInt(bitPattern: flags)
            let vecCount = (w &* 4) / 8
            let hasOdd = (w & 1) != 0
            let oddIdx = (w &- 1) &* 4 + 3
            DispatchQueue.concurrentPerform(iterations: stripes) { stripe in
                let y0 = (stripe * h) / stripes
                let y1 = ((stripe + 1) * h) / stripes
                let base = UnsafePointer<UInt8>(bitPattern: srcAddr)!
                let alphaMask = SIMD8<UInt16>(0, 0, 0, 0xFFFF, 0, 0, 0, 0xFFFF)
                let expected = SIMD8<UInt16>(0, 0, 0, 0x3C00, 0, 0, 0, 0x3C00)
                for y in y0..<y1 {
                    let row = UnsafeRawPointer(base.advanced(by: y &* bpr))
                    var v = 0
                    while v &+ 3 < vecCount {
                        let c0 = (row.loadUnaligned(fromByteOffset: v &* 16, as: SIMD8<UInt16>.self) & alphaMask) ^ expected
                        let c1 = (row.loadUnaligned(fromByteOffset: (v &+ 1) &* 16, as: SIMD8<UInt16>.self) & alphaMask) ^ expected
                        let c2 = (row.loadUnaligned(fromByteOffset: (v &+ 2) &* 16, as: SIMD8<UInt16>.self) & alphaMask) ^ expected
                        let c3 = (row.loadUnaligned(fromByteOffset: (v &+ 3) &* 16, as: SIMD8<UInt16>.self) & alphaMask) ^ expected
                        if (c0 | c1 | c2 | c3) != .zero {
                            UnsafeMutablePointer<UInt8>(bitPattern: fAddr)![stripe] = 0
                            return
                        }
                        v &+= 4
                    }
                    while v < vecCount {
                        let cx = (row.loadUnaligned(fromByteOffset: v &* 16, as: SIMD8<UInt16>.self) & alphaMask) ^ expected
                        if cx != .zero {
                            UnsafeMutablePointer<UInt8>(bitPattern: fAddr)![stripe] = 0
                            return
                        }
                        v &+= 1
                    }
                    if hasOdd && row.assumingMemoryBound(to: UInt16.self)[oddIdx] != 0x3C00 {
                        UnsafeMutablePointer<UInt8>(bitPattern: fAddr)![stripe] = 0
                        return
                    }
                }
            }
            for s in 0..<stripes where flags[s] == 0 {
                _ = data
                return false
            }
            _ = data
            return true
        }
        guard image.bitsPerComponent == 8, image.bitsPerPixel == 32 else { return false }
        let order = image.bitmapInfo.intersection(.byteOrderMask)
        let alphaOffset: Int
        let alphaMaskVec: SIMD16<UInt8>
        if (image.alphaInfo == .premultipliedLast || image.alphaInfo == .last)
            && (order.isEmpty || order == .byteOrder32Big) {
            alphaOffset = 3
            alphaMaskVec = SIMD16<UInt8>(0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255)
        } else if (image.alphaInfo == .premultipliedFirst || image.alphaInfo == .first)
            && order == .byteOrder32Little {
            alphaOffset = 3
            alphaMaskVec = SIMD16<UInt8>(0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255)
        } else if (image.alphaInfo == .premultipliedFirst || image.alphaInfo == .first)
            && (order.isEmpty || order == .byteOrder32Big) {
            alphaOffset = 0
            alphaMaskVec = SIMD16<UInt8>(255, 0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0)
        } else {
            return false
        }
        let w = image.width
        let h = image.height
        let bpr = image.bytesPerRow
        guard w > 0, h > 0, bpr >= w * 4,
              let data = image.dataProvider?.data,
              let ptr = CFDataGetBytePtr(data),
              CFDataGetLength(data) >= (h - 1) * bpr + w * 4 else {
            return false
        }
        let stripes = min(8, max(1, h))
        let flags = UnsafeMutablePointer<UInt8>.allocate(capacity: stripes)
        flags.initialize(repeating: 1, count: stripes)
        defer {
            flags.deinitialize(count: stripes)
            flags.deallocate()
        }
        let srcAddr = UInt(bitPattern: ptr)
        let fAddr = UInt(bitPattern: flags)
        let vecCount = w / 4
        let tailStart = vecCount * 4
        DispatchQueue.concurrentPerform(iterations: stripes) { stripe in
            let y0 = (stripe * h) / stripes
            let y1 = ((stripe + 1) * h) / stripes
            let base = UnsafePointer<UInt8>(bitPattern: srcAddr)!
            for y in y0..<y1 {
                let rowPtr = base.advanced(by: y &* bpr)
                let rowRaw = UnsafeRawPointer(rowPtr)
                var v = 0
                while v &+ 1 < vecCount {
                    let v0 = rowRaw.loadUnaligned(fromByteOffset: v &* 16, as: SIMD16<UInt8>.self)
                    let v1 = rowRaw.loadUnaligned(fromByteOffset: (v &+ 1) &* 16, as: SIMD16<UInt8>.self)
                    if ((v0 & v1) & alphaMaskVec) != alphaMaskVec {
                        UnsafeMutablePointer<UInt8>(bitPattern: fAddr)![stripe] = 0
                        return
                    }
                    v &+= 2
                }
                while v < vecCount {
                    let vx = rowRaw.loadUnaligned(fromByteOffset: v &* 16, as: SIMD16<UInt8>.self)
                    if (vx & alphaMaskVec) != alphaMaskVec {
                        UnsafeMutablePointer<UInt8>(bitPattern: fAddr)![stripe] = 0
                        return
                    }
                    v &+= 1
                }
                var x = tailStart
                while x < w {
                    if rowPtr[x &* 4 &+ alphaOffset] != 255 {
                        UnsafeMutablePointer<UInt8>(bitPattern: fAddr)![stripe] = 0
                        return
                    }
                    x &+= 1
                }
            }
        }
        for s in 0..<stripes where flags[s] == 0 {
            _ = data
            return false
        }
        _ = data
        return true
    }

    private static func drawGradientAndGlows(
        config: BackdropConfig,
        in rect: CGRect,
        cg: CGContext,
        srgbSpace: CGColorSpace
    ) {
        if let linear = CGGradient(
            colorsSpace: srgbSpace,
            colors: [config.topColor.cgColor, config.bottomColor.cgColor] as CFArray,
            locations: [0, 1]
        ) {
            let radians = config.gradientAngle * .pi / 180.0
            let dx = cos(radians) * rect.width * 0.5
            let dy = sin(radians) * rect.height * 0.5
            let center = CGPoint(x: rect.midX, y: rect.midY)
            cg.drawLinearGradient(
                linear,
                start: CGPoint(x: center.x - dx, y: center.y - dy),
                end: CGPoint(x: center.x + dx, y: center.y + dy),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }

        if !config.glows.isEmpty {
            cg.saveGState()
            cg.clip(to: rect)
            let maxSide = max(rect.width, rect.height)
            for glow in config.glows {
                let c = CGPoint(x: rect.minX + rect.width * glow.center.x, y: rect.minY + rect.height * glow.center.y)
                let clear = CGColor(srgbRed: glow.color.red, green: glow.color.green, blue: glow.color.blue, alpha: 0)
                if let g = CGGradient(colorsSpace: srgbSpace, colors: [glow.color.cgColor, clear] as CFArray, locations: [0, 1]) {
                    cg.drawRadialGradient(g, startCenter: c, startRadius: 0, endCenter: c, endRadius: maxSide * glow.radius, options: [.drawsAfterEndLocation])
                }
            }
            cg.restoreGState()
        }
    }

    private static func drawDirect(
        image: CGImage,
        logicalSize _: CGSize,
        config: BackdropConfig,
        in rect: CGRect,
        cg: CGContext,
        zoom: Double
    ) {
        let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        cg.saveGState()
        defer { cg.restoreGState() }

        let hasOuterCorner = config.outerCornerRadius > 0.5
        if hasOuterCorner {
            let outerRadius = min(config.outerCornerRadius * zoom, min(rect.width, rect.height) * 0.45)
            cg.addPath(CGPath(roundedRect: rect, cornerWidth: outerRadius, cornerHeight: outerRadius, transform: nil))
            cg.clip()
        }

        let content = rect.insetBy(dx: config.padding * zoom, dy: config.padding * zoom)
        let hasContent = content.width > 0 && content.height > 0
        let cr = hasContent ? min(config.cornerRadius * zoom, min(content.width, content.height) * 0.45) : 0
        let roundedPath = hasContent ? CGPath(roundedRect: content, cornerWidth: cr, cornerHeight: cr, transform: nil) : nil

        let devSize = cg.convertToDeviceSpace(rect.size)
        let devW = max(1.0, abs(devSize.width))
        let devH = max(1.0, abs(devSize.height))
        let hasShadow = config.shadowOpacity > 0.001 && config.shadowRadius * zoom > 0.5
        let useDownscaledBackdrop = (devW * devH > 160_000.0) && rect.width > 0 && rect.height > 0

        let drawImageClipped: (CGContext, CGInterpolationQuality) -> Void = { targetCtx, quality in
            guard let roundedPath else { return }
            targetCtx.saveGState()
            targetCtx.addPath(roundedPath)
            targetCtx.clip()
            targetCtx.interpolationQuality = quality
            if image.height > 16_384 {
                let totalH = Double(image.height)
                var y = 0
                while y < image.height {
                    let tileH = min(4096, image.height - y)
                    let fracTop = Double(y) / totalH
                    let fracHeight = Double(tileH) / totalH
                    let tileRect = CGRect(
                        x: content.minX,
                        y: content.maxY - (fracTop + fracHeight) * content.height,
                        width: content.width,
                        height: fracHeight * content.height
                    )
                    if let tile = image.cropping(to: CGRect(x: 0, y: y, width: image.width, height: tileH)) {
                        targetCtx.draw(tile, in: tileRect)
                    }
                    y += tileH
                }
            } else {
                targetCtx.draw(image, in: content)
            }
            targetCtx.restoreGState()
        }

        if useDownscaledBackdrop {
            let bgScale = min(0.25, 1024.0 / max(devW, devH))
            let bw = max(16, Int((devW * bgScale).rounded()))
            let bh = max(16, Int((devH * bgScale).rounded()))
            let bgSpace: CGColorSpace
            if cg.bitsPerComponent > 8 {
                bgSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? srgbSpace
            } else if cg.colorSpace?.model == .rgb, cg.colorSpace?.supportsOutput == true {
                bgSpace = cg.colorSpace!
            } else {
                bgSpace = srgbSpace
            }
            let bgOpaque = config.topColor.alpha >= 0.999 && config.bottomColor.alpha >= 0.999
            let bgBitmapInfo = (bgOpaque ? CGImageAlphaInfo.noneSkipLast : CGImageAlphaInfo.premultipliedLast).rawValue
            if let bgCtx = CGContext(
                data: nil,
                width: bw,
                height: bh,
                bitsPerComponent: 8,
                bytesPerRow: bw * 4,
                space: bgSpace,
                bitmapInfo: bgBitmapInfo
            ) {
                let scaleX = CGFloat(bw) / rect.width
                let scaleY = CGFloat(bh) / rect.height
                bgCtx.scaleBy(x: scaleX, y: scaleY)
                bgCtx.translateBy(x: -rect.minX, y: -rect.minY)
                drawGradientAndGlows(config: config, in: rect, cg: bgCtx, srgbSpace: srgbSpace)

                if hasShadow, let roundedPath,
                   let sctx = CGContext(
                       data: nil,
                       width: bw,
                       height: bh,
                       bitsPerComponent: 8,
                       bytesPerRow: bw * 4,
                       space: srgbSpace,
                       bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                   ) {
                    sctx.scaleBy(x: scaleX, y: scaleY)
                    sctx.translateBy(x: -rect.minX, y: -rect.minY)
                    let baseBlur = config.shadowRadius * zoom * 1.15
                    let baseOffsetY = -config.shadowRadius * zoom * 0.28
                    let shadowBlur = baseBlur * (CGFloat(bw) / devW)
                    let shadowOffsetY = baseOffsetY * (CGFloat(bh) / devH)
                    let isOpaqueImage = isImageEffectivelyOpaque(image)
                    sctx.saveGState()
                    sctx.setShadow(
                        offset: CGSize(width: 0, height: shadowOffsetY),
                        blur: shadowBlur,
                        color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: config.shadowOpacity)
                    )
                    if isOpaqueImage {
                        sctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
                        sctx.addPath(roundedPath)
                        sctx.fillPath()
                        sctx.restoreGState()
                        sctx.saveGState()
                        sctx.setBlendMode(.clear)
                        sctx.addPath(roundedPath)
                        sctx.fillPath()
                        sctx.restoreGState()
                    } else if let maskCtx = CGContext(
                        data: nil,
                        width: bw,
                        height: bh,
                        bitsPerComponent: 8,
                        bytesPerRow: bw,
                        space: CGColorSpaceCreateDeviceGray(),
                        bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue
                    ) {
                        maskCtx.scaleBy(x: scaleX, y: scaleY)
                        maskCtx.translateBy(x: -rect.minX, y: -rect.minY)
                        drawImageClipped(maskCtx, .medium)
                        if let maskImage = maskCtx.makeImage() {
                            sctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
                            sctx.draw(maskImage, in: rect)
                            sctx.restoreGState()
                            sctx.saveGState()
                            sctx.setBlendMode(.destinationOut)
                            sctx.draw(maskImage, in: rect)
                            sctx.restoreGState()
                        } else {
                            sctx.beginTransparencyLayer(auxiliaryInfo: nil)
                            drawImageClipped(sctx, .medium)
                            sctx.endTransparencyLayer()
                            sctx.restoreGState()
                            sctx.saveGState()
                            sctx.setBlendMode(.destinationOut)
                            drawImageClipped(sctx, .medium)
                            sctx.restoreGState()
                        }
                    } else {
                        sctx.beginTransparencyLayer(auxiliaryInfo: nil)
                        drawImageClipped(sctx, .medium)
                        sctx.endTransparencyLayer()
                        sctx.restoreGState()
                        sctx.saveGState()
                        sctx.setBlendMode(.destinationOut)
                        drawImageClipped(sctx, .medium)
                        sctx.restoreGState()
                    }
                    if let shadowImage = sctx.makeImage() {
                        bgCtx.saveGState()
                        bgCtx.interpolationQuality = .high
                        bgCtx.draw(shadowImage, in: rect)
                        bgCtx.restoreGState()
                    }
                }

                let outW = max(1, Int(devW.rounded()))
                let outH = max(1, Int(devH.rounded()))
                var drewFastBackdrop = false
                if let srcData = bgCtx.data, outW <= 8192, outH <= 8192, outW * outH <= 36_000_000 {
                    let dstBPR = outW * 4
                    let dstBytes = dstBPR * outH
                    let dstBuf = UnsafeMutableRawPointer.allocate(byteCount: dstBytes, alignment: 64)
                    var srcV = vImage_Buffer(data: srcData, height: vImagePixelCount(bh), width: vImagePixelCount(bw), rowBytes: bw * 4)
                    var dstV = vImage_Buffer(data: dstBuf, height: vImagePixelCount(outH), width: vImagePixelCount(outW), rowBytes: dstBPR)
                    let err = vImageScale_ARGB8888(&srcV, &dstV, nil, vImage_Flags(kvImageNoFlags))
                    if err == kvImageNoError,
                       let provider = CGDataProvider(
                           dataInfo: dstBuf,
                           data: dstBuf,
                           size: dstBytes,
                           releaseData: { info, _, _ in info?.deallocate() }
                       ) {
                        if let scaledImage = CGImage(
                            width: outW,
                            height: outH,
                            bitsPerComponent: 8,
                            bitsPerPixel: 32,
                            bytesPerRow: dstBPR,
                            space: bgSpace,
                            bitmapInfo: CGBitmapInfo(rawValue: bgBitmapInfo),
                            provider: provider,
                            decode: nil,
                            shouldInterpolate: false,
                            intent: .defaultIntent
                        ) {
                            cg.saveGState()
                            cg.interpolationQuality = .none
                            cg.draw(scaledImage, in: rect)
                            cg.restoreGState()
                            drewFastBackdrop = true
                        }
                    } else {
                        dstBuf.deallocate()
                    }
                }
                if !drewFastBackdrop, let backdropImage = bgCtx.makeImage() {
                    cg.saveGState()
                    cg.interpolationQuality = .low
                    cg.draw(backdropImage, in: rect)
                    cg.restoreGState()
                }
                guard hasContent else { return }
                drawImageClipped(cg, .high)
            } else {
                drawGradientAndGlows(config: config, in: rect, cg: cg, srgbSpace: srgbSpace)
                guard hasContent else { return }
                if hasShadow {
                    cg.saveGState()
                    cg.setShadow(
                        offset: CGSize(width: 0, height: -config.shadowRadius * zoom * 0.28),
                        blur: config.shadowRadius * zoom * 1.15,
                        color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: config.shadowOpacity)
                    )
                    cg.beginTransparencyLayer(auxiliaryInfo: nil)
                    drawImageClipped(cg, .high)
                    cg.endTransparencyLayer()
                    cg.restoreGState()
                } else {
                    drawImageClipped(cg, .high)
                }
            }
        } else {
            drawGradientAndGlows(config: config, in: rect, cg: cg, srgbSpace: srgbSpace)
            guard hasContent else { return }
            if hasShadow {
                cg.saveGState()
                cg.setShadow(
                    offset: CGSize(width: 0, height: -config.shadowRadius * zoom * 0.28),
                    blur: config.shadowRadius * zoom * 1.15,
                    color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: config.shadowOpacity)
                )
                cg.beginTransparencyLayer(auxiliaryInfo: nil)
                drawImageClipped(cg, .high)
                cg.endTransparencyLayer()
                cg.restoreGState()
            } else {
                drawImageClipped(cg, .high)
            }
        }

        let hw = max(0.75, 1.0 * zoom)
        if config.outerHairlineOpacity > 0 {
            strokeRoundedRect(
                content,
                radius: cr,
                color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: config.outerHairlineOpacity),
                lineWidth: hw,
                in: cg
            )
        }
        if config.borderOpacity > 0 {
            let inner = content.insetBy(dx: hw, dy: hw)
            if inner.width > 4, inner.height > 4 {
                strokeRoundedRect(
                    inner,
                    radius: max(0, cr - hw),
                    color: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: config.borderOpacity),
                    lineWidth: hw,
                    in: cg
                )
            }
        }
    }

    private static func strokeRoundedRect(
        _ rect: CGRect,
        radius: CGFloat,
        color: CGColor,
        lineWidth: CGFloat,
        in cg: CGContext
    ) {
        cg.saveGState()
        cg.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
        cg.setStrokeColor(color)
        cg.setLineWidth(lineWidth)
        cg.strokePath()
        cg.restoreGState()
    }
}
