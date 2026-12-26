import CoreGraphics
import Foundation

internal enum AnnotationSpotlightRenderer {
    private struct SpotlightCutout {
        let bounds: CGRect
        let dimOpacity: Double
        let shape: EffectShape
    }

    static func drawSpotlightVeil(
        _ spotlights: [Annotation],
        canvasRect: CGRect,
        visibleRect: CGRect?,
        cg: CGContext,
        zoom: Double
    ) {
        let cutouts: [SpotlightCutout] = spotlights.compactMap { annotation in
            guard case .spotlight(let dimOpacity, let shape) = annotation.payload else { return nil }
            return SpotlightCutout(bounds: annotation.bounds, dimOpacity: dimOpacity, shape: shape)
        }
        renderSpotlightVeil(cutouts, canvasRect: canvasRect, visibleRect: visibleRect, cg: cg, zoom: zoom)
    }

    static func drawSpotlightVeilLegacy(
        _ spotlights: [Annotation],
        canvasRect: CGRect,
        visibleRect: CGRect?,
        cg: CGContext,
        zoom: Double
    ) {
        let cutouts = spotlights.map { spot in
            SpotlightCutout(bounds: spot.bounds, dimOpacity: spot.dimOpacity, shape: spot.effectShape)
        }
        renderSpotlightVeil(cutouts, canvasRect: canvasRect, visibleRect: visibleRect, cg: cg, zoom: zoom)
    }

    private static func renderSpotlightVeil(
        _ cutouts: [SpotlightCutout],
        canvasRect: CGRect,
        visibleRect: CGRect?,
        cg: CGContext,
        zoom: Double
    ) {
        let veilRect = visibleRect ?? canvasRect
        guard veilRect.width > 0, veilRect.height > 0, !cutouts.isEmpty else { return }
        let maxOpacity = cutouts.map(\.dimOpacity).max() ?? 0.55

        cg.saveGState()
        cg.beginTransparencyLayer(in: veilRect, auxiliaryInfo: nil)
        cg.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: maxOpacity))
        cg.fill(veilRect)
        cg.setBlendMode(.clear)
        for spot in cutouts {
            let sr = AnnotationRenderer.appRect(spot.bounds, canvasRect: canvasRect, zoom: zoom)
            guard sr.width > 0.5, sr.height > 0.5 else { continue }
            let holePath: CGPath
            if spot.shape == .oval {
                holePath = CGPath(ellipseIn: sr, transform: nil)
            } else {
                let cr = max(0, min(12.0 * zoom, min(sr.width, sr.height) * 0.25))
                holePath = CGPath(roundedRect: sr, cornerWidth: cr, cornerHeight: cr, transform: nil)
            }
            cg.addPath(holePath)
            cg.fillPath()
        }
        cg.endTransparencyLayer()
        cg.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.26))
        cg.setLineWidth(max(0.75, 1.0 * zoom))
        for spot in cutouts {
            let sr = AnnotationRenderer.appRect(spot.bounds, canvasRect: canvasRect, zoom: zoom)
            guard sr.width > 0.5, sr.height > 0.5 else { continue }
            let holePath: CGPath
            if spot.shape == .oval {
                holePath = CGPath(ellipseIn: sr, transform: nil)
            } else {
                let cr = max(0, min(12.0 * zoom, min(sr.width, sr.height) * 0.25))
                holePath = CGPath(roundedRect: sr, cornerWidth: cr, cornerHeight: cr, transform: nil)
            }
            cg.addPath(holePath)
            cg.strokePath()
        }
        cg.restoreGState()
    }
}
