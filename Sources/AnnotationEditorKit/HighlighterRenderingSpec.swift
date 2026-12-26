import CoreFoundationKit
import CoreGraphics
import Foundation

/// Luminance- and chroma-calibrated compositing parameters for highlighter strokes.
///
/// Naive fixed-alpha blending fails across hues and surface polarities:
/// - On light surfaces (`.multiply`), a single high alpha makes medium/dark hues heavy and crushes
///   black-text readability, while a single low alpha washes out luminous highlighter yellow.
/// - On dark surfaces (`.screen`), any achromatic base `min(r, g, b)` lifts all three channels
///   equally, pouring gray fog onto dark UI surfaces and lowering white-text contrast.
///
/// Resolving `(fillColor, alpha, blendMode)` per surface polarity keeps swatches crisp and vivid
/// (CleanShot X marker aesthetic) while preserving WCAG AAA text legibility on both light and dark
/// surfaces and exact parity between `CGContext` rendering and `AreaSelectionView`'s CoreImage
/// `CIMultiplyBlendMode` / `CIScreenBlendMode` overlays (`rawHighlighterFill: true`).
public struct HighlighterRenderingSpec: Sendable, Equatable {
    public let fillColor: RGBAColor
    public let alpha: Double
    public let blendMode: CGBlendMode

    public init(fillColor: RGBAColor, alpha: Double, blendMode: CGBlendMode) {
        self.fillColor = fillColor
        self.alpha = alpha
        self.blendMode = blendMode
    }

    public static let lightMaxAlpha: Double = 0.80
    public static let lightMinAlpha: Double = 0.38
    /// Target relative luminance on pure white paper (`#FFFFFF`), maintaining >= 11.6:1 vs `#000000`
    /// and >= 8.5:1 on macOS light UI (`#F5F5F7` vs `#1D1D1F`).
    public static let lightTargetWhitePaperLuminance: Double = 0.53

    public static let darkMinAlpha: Double = 0.28
    public static let darkMaxAlpha: Double = 0.48
    /// Target relative luminance on `#1E1E1E` dark UI, maintaining >= 7.1:1 (WCAG AAA) vs `#FFFFFF`.
    public static let darkTargetSurfaceLuminance: Double = 0.097
    public static let darkReferenceSurfaceChannel: Double = 30.0 / 255.0

    public var cgFillColor: CGColor {
        CGColor(srgbRed: fillColor.red, green: fillColor.green, blue: fillColor.blue, alpha: 1.0)
    }

    public static func resolve(for color: RGBAColor, isDarkSurface: Bool) -> HighlighterRenderingSpec {
        let clamped = RGBAColor(
            red: clamp01(color.red),
            green: clamp01(color.green),
            blue: clamp01(color.blue),
            alpha: 1.0
        )
        if isDarkSurface {
            let pigment = darkScreenPigment(from: clamped)
            let alpha = calibratedDarkAlpha(for: pigment)
            return HighlighterRenderingSpec(fillColor: pigment, alpha: alpha, blendMode: .screen)
        } else {
            let alpha = calibratedLightAlpha(for: clamped)
            return HighlighterRenderingSpec(fillColor: clamped, alpha: alpha, blendMode: .multiply)
        }
    }

    private static func calibratedLightAlpha(for color: RGBAColor) -> Double {
        func whitePaperLuminance(at alpha: Double) -> Double {
            let r = 1.0 - alpha * (1.0 - color.red)
            let g = 1.0 - alpha * (1.0 - color.green)
            let b = 1.0 - alpha * (1.0 - color.blue)
            return PixelColorSampler.relativeLuminance(red: r, green: g, blue: b)
        }

        if whitePaperLuminance(at: lightMaxAlpha) >= lightTargetWhitePaperLuminance {
            return lightMaxAlpha
        }
        if whitePaperLuminance(at: lightMinAlpha) <= lightTargetWhitePaperLuminance {
            return lightMinAlpha
        }

        var lo = lightMinAlpha
        var hi = lightMaxAlpha
        for _ in 0..<24 {
            let mid = 0.5 * (lo + hi)
            if whitePaperLuminance(at: mid) >= lightTargetWhitePaperLuminance {
                lo = mid
            } else {
                hi = mid
            }
        }
        return lo
    }

    private static func darkScreenPigment(from color: RGBAColor) -> RGBAColor {
        let maxChannel = max(color.red, max(color.green, color.blue))
        let minChannel = min(color.red, min(color.green, color.blue))
        let saturation = maxChannel > 1e-4 ? (maxChannel - minChannel) / maxChannel : 0.0
        let chromaWeight = smoothstep(edge0: 0.04, edge1: 0.36, x: saturation)
        guard chromaWeight > 0 else { return color }

        let achromaticStrip = minChannel * chromaWeight * 0.90
        let pr = max(0.0, color.red - achromaticStrip)
        let pg = max(0.0, color.green - achromaticStrip)
        let pb = max(0.0, color.blue - achromaticStrip)
        let peak = max(pr, max(pg, pb))
        let fullLift = peak > 1e-4 ? min(1.0 / peak, 1.35) : 1.0
        let scale = 1.0 + chromaWeight * (fullLift - 1.0)
        return RGBAColor(
            red: clamp01(pr * scale),
            green: clamp01(pg * scale),
            blue: clamp01(pb * scale),
            alpha: 1.0
        )
    }

    private static func calibratedDarkAlpha(for pigment: RGBAColor) -> Double {
        let bg = darkReferenceSurfaceChannel
        let invBg = 1.0 - bg
        func darkSurfaceLuminance(at alpha: Double) -> Double {
            let r = bg + alpha * invBg * pigment.red
            let g = bg + alpha * invBg * pigment.green
            let b = bg + alpha * invBg * pigment.blue
            return PixelColorSampler.relativeLuminance(red: r, green: g, blue: b)
        }

        if darkSurfaceLuminance(at: darkMinAlpha) >= darkTargetSurfaceLuminance {
            return darkMinAlpha
        }
        if darkSurfaceLuminance(at: darkMaxAlpha) <= darkTargetSurfaceLuminance {
            return darkMaxAlpha
        }

        var lo = darkMinAlpha
        var hi = darkMaxAlpha
        for _ in 0..<24 {
            let mid = 0.5 * (lo + hi)
            if darkSurfaceLuminance(at: mid) <= darkTargetSurfaceLuminance {
                lo = mid
            } else {
                hi = mid
            }
        }
        return lo
    }

    @inline(__always)
    private static func clamp01(_ value: Double) -> Double {
        min(1.0, max(0.0, value))
    }

    @inline(__always)
    private static func smoothstep(edge0: Double, edge1: Double, x: Double) -> Double {
        let t = clamp01((x - edge0) / (edge1 - edge0))
        return t * t * (3.0 - 2.0 * t)
    }
}
