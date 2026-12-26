import CoreFoundationKit
import CoreGraphics
import Foundation

public struct ContrastHaloStyle: Sendable, Equatable {
    public let strokeWidth: Double
    public let strokeColor: RGBAColor
    public let shadowBlur: Double
    public let shadowOffsetY: Double
    public let shadowOpacity: Double

    public init(strokeWidth: Double, strokeColor: RGBAColor, shadowBlur: Double, shadowOffsetY: Double, shadowOpacity: Double) {
        self.strokeWidth = strokeWidth
        self.strokeColor = strokeColor
        self.shadowBlur = shadowBlur
        self.shadowOffsetY = shadowOffsetY
        self.shadowOpacity = shadowOpacity
    }
}

internal enum AnnotationRenderStyle {
    static let darkInkColor = RGBAColor(red: 0.02, green: 0.02, blue: 0.025)
    static let lightInkColor = RGBAColor(red: 1.0, green: 1.0, blue: 1.0)

    static func relativeLuminance(of color: RGBAColor) -> Double {
        PixelColorSampler.relativeLuminance(red: color.red, green: color.green, blue: color.blue)
    }

    static func contrastRatio(between a: RGBAColor, and b: RGBAColor) -> Double {
        let la = relativeLuminance(of: a), lb = relativeLuminance(of: b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    static func prefersDarkForeground(on background: RGBAColor) -> Bool {
        PixelColorSampler.prefersDarkForeground(red: background.red, green: background.green, blue: background.blue)
    }

    static func prefersDarkBadgeInk(on background: RGBAColor) -> Bool {
        relativeLuminance(of: background) > 0.48
    }

    static func contrastHaloStyle(for color: RGBAColor, zoom: Double, textSize: Double? = nil) -> ContrastHaloStyle {
        let isUltraLightInk = relativeLuminance(of: color) > 0.85
        if let textSize {
            if isUltraLightInk {
                let strokeWidth = max(0.45, min(0.75, textSize * 0.024)) * zoom
                return ContrastHaloStyle(
                    strokeWidth: strokeWidth,
                    strokeColor: RGBAColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.20),
                    shadowBlur: max(1.5, 2.0 * zoom),
                    shadowOffsetY: -max(0.5, 0.75 * zoom),
                    shadowOpacity: 0.18
                )
            }
            return ContrastHaloStyle(
                strokeWidth: 0.0,
                strokeColor: RGBAColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.0),
                shadowBlur: 0.0,
                shadowOffsetY: 0.0,
                shadowOpacity: 0.0
            )
        }
        let strokeWidth = isUltraLightInk ? max(0.6, 0.7 * zoom) : 0.0
        let strokeColor = isUltraLightInk
            ? RGBAColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.18)
            : RGBAColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.0)
        return ContrastHaloStyle(
            strokeWidth: strokeWidth,
            strokeColor: strokeColor,
            shadowBlur: max(6.0, 10.0 * zoom),
            shadowOffsetY: -max(2.0, 3.0 * zoom),
            shadowOpacity: isUltraLightInk ? 0.22 : 0.14
        )
    }

    static func drawCrispFilledAnnotation(
        _ path: CGPath,
        color: RGBAColor,
        cg: CGContext,
        zoom: Double,
        lineJoin: CGLineJoin = .round
    ) {
        let halo = contrastHaloStyle(for: color, zoom: zoom)
        if halo.strokeWidth > 0 {
            withShadow(cg: cg, blur: max(3.0, 4.5 * zoom), offsetY: -max(1.0, 1.5 * zoom), opacity: 0.16) {
                cg.addPath(path)
                cg.setLineWidth(halo.strokeWidth * 2.0)
                cg.setLineJoin(lineJoin)
                cg.setLineCap(.round)
                cg.setStrokeColor(AnnotationRenderer.cgColor(from: halo.strokeColor))
                cg.strokePath()
            }
            cg.saveGState()
            cg.addPath(path)
            cg.setFillColor(AnnotationRenderer.cgColor(from: color))
            cg.fillPath()
            cg.restoreGState()
        } else {
            withElevationShadow(cg: cg, zoom: zoom) {
                cg.addPath(path)
                cg.setFillColor(AnnotationRenderer.cgColor(from: color))
                cg.fillPath()
            }
        }
    }

    static func drawCrispStrokedAnnotation(
        _ path: CGPath,
        lineWidth: Double,
        color: RGBAColor,
        cg: CGContext,
        zoom: Double,
        lineCap: CGLineCap = .round,
        lineJoin: CGLineJoin = .round,
        useElevationShadow: Bool = false
    ) {
        let halo = contrastHaloStyle(for: color, zoom: zoom)
        if halo.strokeWidth > 0 {
            withShadow(cg: cg, blur: max(2.5, 3.5 * zoom), offsetY: -max(0.8, 1.2 * zoom), opacity: 0.14) {
                cg.addPath(path)
                cg.setLineWidth(lineWidth + halo.strokeWidth * 2.0)
                cg.setLineCap(lineCap)
                cg.setLineJoin(lineJoin)
                cg.setStrokeColor(AnnotationRenderer.cgColor(from: halo.strokeColor))
                cg.strokePath()
            }
            cg.saveGState()
            cg.addPath(path)
            cg.setLineWidth(lineWidth)
            cg.setLineCap(lineCap)
            cg.setLineJoin(lineJoin)
            cg.setStrokeColor(AnnotationRenderer.cgColor(from: color))
            cg.strokePath()
            cg.restoreGState()
        } else if useElevationShadow {
            let strokeDraw = {
                cg.addPath(path)
                cg.setLineWidth(lineWidth)
                cg.setLineCap(lineCap)
                cg.setLineJoin(lineJoin)
                cg.setStrokeColor(AnnotationRenderer.cgColor(from: color))
                cg.strokePath()
            }
            // True 2-pass CleanShot X elevation shadow: soft ambient + crisp contact.
            withShadow(cg: cg, blur: max(5.0, 7.0 * zoom), offsetY: -max(1.5, 2.5 * zoom), opacity: 0.11, strokeDraw)
            withShadow(cg: cg, blur: max(1.5, 2.0 * zoom), offsetY: -max(0.5, 0.8 * zoom), opacity: 0.12, strokeDraw)
        } else {
            withShadow(cg: cg, blur: max(2.5, 3.5 * zoom), offsetY: -max(0.8, 1.2 * zoom), opacity: 0.09) {
                cg.addPath(path)
                cg.setLineWidth(lineWidth)
                cg.setLineCap(lineCap)
                cg.setLineJoin(lineJoin)
                cg.setStrokeColor(AnnotationRenderer.cgColor(from: color))
                cg.strokePath()
            }
        }
    }

    static func drawStrokedWithContrastHalo(
        _ path: CGPath,
        lineWidth: Double,
        color: RGBAColor,
        cg: CGContext,
        zoom: Double,
        lineCap: CGLineCap = .round,
        lineJoin: CGLineJoin = .round
    ) {
        let halo = contrastHaloStyle(for: color, zoom: zoom)
        if halo.strokeWidth > 0 {
            withShadow(cg: cg, blur: halo.shadowBlur, offsetY: halo.shadowOffsetY, opacity: halo.shadowOpacity) {
                cg.addPath(path)
                cg.setLineWidth(lineWidth + halo.strokeWidth * 2.0)
                cg.setLineCap(lineCap)
                cg.setLineJoin(lineJoin)
                cg.setMiterLimit(4.0)
                cg.setStrokeColor(AnnotationRenderer.cgColor(from: halo.strokeColor))
                cg.strokePath()
            }
            cg.saveGState()
            cg.addPath(path)
            cg.setLineWidth(lineWidth)
            cg.setLineCap(lineCap)
            cg.setLineJoin(lineJoin)
            cg.setStrokeColor(AnnotationRenderer.cgColor(from: color))
            cg.strokePath()
            cg.restoreGState()
        } else {
            withElevationShadow(cg: cg, zoom: zoom) {
                cg.addPath(path)
                cg.setLineWidth(lineWidth)
                cg.setLineCap(lineCap)
                cg.setLineJoin(lineJoin)
                cg.setStrokeColor(AnnotationRenderer.cgColor(from: color))
                cg.strokePath()
            }
        }
    }

    static func withElevationShadow(cg: CGContext, zoom: Double, _ draw: () -> Void) {
        withShadow(cg: cg, blur: max(5.0, 7.0 * zoom), offsetY: -max(1.5, 2.5 * zoom), opacity: 0.11, draw)
        withShadow(cg: cg, blur: max(1.5, 2.0 * zoom), offsetY: -max(0.5, 0.8 * zoom), opacity: 0.12, draw)
    }

    static func withDualShadow(cg: CGContext, zoom: Double, _ draw: () -> Void) {
        withShadow(cg: cg, blur: max(6.0, 10.0 * zoom), offsetY: -max(2.0, 3.0 * zoom), opacity: 0.14, draw)
        withShadow(cg: cg, blur: max(2.0, 2.5 * zoom), offsetY: -max(0.75, 1.0 * zoom), opacity: 0.16, draw)
    }

    static func withShadow(cg: CGContext, blur: CGFloat, offsetY: CGFloat, opacity: CGFloat, _ draw: () -> Void) {
        cg.saveGState()
        cg.setShadow(
            offset: CGSize(width: 0, height: offsetY),
            blur: blur,
            color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: opacity)
        )
        draw()
        cg.restoreGState()
    }

    /// Builds a smooth continuous-curvature (squircle) rounded rectangle path.
    static func continuousRoundedRectPath(_ rect: CGRect, radius rawRadius: CGFloat) -> CGPath {
        let maxR = min(rect.width, rect.height) * 0.5
        let r = min(maxR, max(0, rawRadius))
        guard r > 0.5 else { return CGPath(rect: rect, transform: nil) }
        let p = min(maxR, r * 1.28)
        let c1 = p * 0.42
        let c2 = r * 0.44
        let minX = rect.minX, maxX = rect.maxX, minY = rect.minY, maxY = rect.maxY
        let path = CGMutablePath()
        path.move(to: CGPoint(x: minX + p, y: minY))
        path.addLine(to: CGPoint(x: maxX - p, y: minY))
        path.addCurve(to: CGPoint(x: maxX, y: minY + p), control1: CGPoint(x: maxX - c1, y: minY), control2: CGPoint(x: maxX, y: minY + c2))
        path.addLine(to: CGPoint(x: maxX, y: maxY - p))
        path.addCurve(to: CGPoint(x: maxX - p, y: maxY), control1: CGPoint(x: maxX, y: maxY - c1), control2: CGPoint(x: maxX - c2, y: maxY))
        path.addLine(to: CGPoint(x: minX + p, y: maxY))
        path.addCurve(to: CGPoint(x: minX, y: maxY - p), control1: CGPoint(x: minX + c1, y: maxY), control2: CGPoint(x: minX, y: maxY - c2))
        path.addLine(to: CGPoint(x: minX, y: minY + p))
        path.addCurve(to: CGPoint(x: minX + p, y: minY), control1: CGPoint(x: minX, y: minY + c1), control2: CGPoint(x: minX + c2, y: minY))
        path.closeSubpath()
        return path
    }
}
