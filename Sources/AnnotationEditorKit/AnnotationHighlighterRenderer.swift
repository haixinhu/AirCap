import CoreFoundationKit
import CoreGraphics
import Foundation

internal enum AnnotationHighlighterRenderer {
    struct HighlighterBucketKey: Hashable {
        let isDarkSurface: Bool
        let r: Int
        let g: Int
        let b: Int
    }

    private struct HighlighterRenderItem {
        let visualBounds: CGRect
        let color: RGBAColor
        let lineWidth: Double
        let points: [CGPoint]
        let style: FreehandStrokeStyle
        let extraStrokes: [[CGPoint]]
        let highlightRects: [CGRect]
    }

    static func drawHighlighters(
        _ highlighters: [Annotation],
        document: AnnotationDocument,
        canvasRect: CGRect,
        cg: CGContext,
        zoom: Double,
        layers: RenderLayerMask,
        rawHighlighterFill: Bool
    ) {
        let items: [HighlighterRenderItem] = highlighters.compactMap { annotation in
            guard case .highlighter(let points, let style, let highlightRects) = annotation.payload else {
                return nil
            }
            return HighlighterRenderItem(
                visualBounds: annotation.visualBounds,
                color: annotation.color,
                lineWidth: annotation.lineWidth,
                points: points,
                style: style,
                extraStrokes: [],
                highlightRects: highlightRects
            )
        }
        renderHighlighters(
            items,
            document: document,
            canvasRect: canvasRect,
            cg: cg,
            zoom: zoom,
            layers: layers,
            rawHighlighterFill: rawHighlighterFill
        )
    }

    static func drawHighlightersLegacy(
        _ highlighters: [Annotation],
        document: AnnotationDocument,
        canvasRect: CGRect,
        cg: CGContext,
        zoom: Double,
        layers: RenderLayerMask,
        rawHighlighterFill: Bool
    ) {
        let items = highlighters.map { annotation in
            HighlighterRenderItem(
                visualBounds: annotation.visualBounds,
                color: annotation.color,
                lineWidth: annotation.lineWidth,
                points: annotation.points,
                style: annotation.freehandStyle,
                extraStrokes: annotation.extraStrokes,
                highlightRects: annotation.highlightRects
            )
        }
        renderHighlighters(
            items,
            document: document,
            canvasRect: canvasRect,
            cg: cg,
            zoom: zoom,
            layers: layers,
            rawHighlighterFill: rawHighlighterFill
        )
    }

    private static func renderHighlighters(
        _ items: [HighlighterRenderItem],
        document: AnnotationDocument,
        canvasRect: CGRect,
        cg: CGContext,
        zoom: Double,
        layers: RenderLayerMask,
        rawHighlighterFill: Bool
    ) {
        var bucketOrder: [HighlighterBucketKey] = []
        var bucketPaths: [HighlighterBucketKey: [CGPath]] = [:]
        var bucketColors: [HighlighterBucketKey: CGColor] = [:]

        let padding = document.backdrop?.padding ?? 0
        let baseSize = document.baseCanvasSize

        for item in items {
            let sampleDocBounds = item.visualBounds.offsetBy(dx: -padding, dy: -padding)
            let normRect = CGRect(
                x: max(0, min(1, sampleDocBounds.minX / max(1, baseSize.width))),
                y: max(0, min(1, sampleDocBounds.minY / max(1, baseSize.height))),
                width: max(0.005, min(1, sampleDocBounds.width / max(1, baseSize.width))),
                height: max(0.005, min(1, sampleDocBounds.height / max(1, baseSize.height)))
            )
            let isDarkSurface = isHighlighterRegionDark(image: document.image, normalizedRect: normRect)
            if isDarkSurface && !layers.contains(.darkHighlighters) { continue }
            if !isDarkSurface && !layers.contains(.lightHighlighters) { continue }

            guard let clipPath = highlighterClipPath(for: item, canvasRect: canvasRect, zoom: zoom) else {
                continue
            }
            let key = HighlighterBucketKey(
                isDarkSurface: isDarkSurface,
                r: Int((item.color.red * 255.0).rounded()),
                g: Int((item.color.green * 255.0).rounded()),
                b: Int((item.color.blue * 255.0).rounded())
            )
            if bucketPaths[key] == nil {
                bucketOrder.append(key)
                bucketPaths[key] = [clipPath]
                bucketColors[key] = AnnotationRenderer.cgColor(from: item.color).copy(alpha: 1.0)
                    ?? AnnotationRenderer.cgColor(from: item.color)
            } else {
                bucketPaths[key]?.append(clipPath)
            }
        }

        for key in bucketOrder {
            guard let paths = bucketPaths[key], let fillColor = bucketColors[key], !paths.isEmpty else {
                continue
            }
            cg.saveGState()
            if !rawHighlighterFill {
                cg.setBlendMode(blendMode(isDarkSurface: key.isDarkSurface))
            }
            cg.setAlpha(opacity(isDarkSurface: key.isDarkSurface))
            cg.beginTransparencyLayer(auxiliaryInfo: nil)
            cg.setFillColor(fillColor)
            for path in paths {
                cg.addPath(path)
            }
            cg.fillPath()
            cg.endTransparencyLayer()
            cg.restoreGState()
        }
    }

    static func blendMode(isDarkSurface: Bool) -> CGBlendMode {
        isDarkSurface ? .screen : .multiply
    }

    static func opacity(isDarkSurface: Bool) -> CGFloat {
        isDarkSurface ? 0.32 : 0.78
    }

    private static func highlighterClipPath(
        for item: HighlighterRenderItem,
        canvasRect: CGRect,
        zoom: Double
    ) -> CGPath? {
        let clipPath: CGPath
        if !item.highlightRects.isEmpty {
            let viewRects = item.highlightRects.map { AnnotationRenderer.appRect($0, canvasRect: canvasRect, zoom: zoom) }
            let cornerRadius = max(2.5, min(5.0, 4.0 * zoom))
            clipPath = SelectionContourBuilder.buildPath(rects: viewRects, cornerRadius: cornerRadius)
        } else {
            let allStrokes = ([item.points] + item.extraStrokes).filter { !$0.isEmpty }
            guard !allStrokes.isEmpty else { return nil }
            let stroked = CGMutablePath()
            for stroke in allStrokes {
                if stroke.count == 1 {
                    let p0 = AnnotationRenderer.appPoint(stroke[0], canvasRect: canvasRect, zoom: zoom)
                    let radius = max(1.0, item.lineWidth * zoom * 0.5)
                    stroked.addEllipse(in: CGRect(x: p0.x - radius, y: p0.y - radius, width: radius * 2, height: radius * 2))
                    continue
                }
                let raw = CGMutablePath()
                switch item.style {
                case .crispPolyline:
                    let p0 = AnnotationRenderer.appPoint(stroke[0], canvasRect: canvasRect, zoom: zoom)
                    raw.move(to: p0)
                    for pt in stroke.dropFirst() {
                        raw.addLine(to: AnnotationRenderer.appPoint(pt, canvasRect: canvasRect, zoom: zoom))
                    }
                case .smooth:
                    let viewPts = stroke.map { AnnotationRenderer.appPoint($0, canvasRect: canvasRect, zoom: zoom) }
                    AnnotationVectorRenderer.appendSmoothQuadraticBezier(viewPts, to: raw)
                }
                let outline = raw.copy(
                    strokingWithWidth: max(1.0, item.lineWidth * zoom),
                    lineCap: .round,
                    lineJoin: .round,
                    miterLimit: 4.0
                )
                stroked.addPath(outline)
            }
            clipPath = stroked
        }
        let highlightBounds = clipPath.boundingBoxOfPath
        guard highlightBounds.width > 0.5, highlightBounds.height > 0.5 else { return nil }
        return clipPath
    }

    static func isHighlighterRegionDark(image: CGImage, normalizedRect: CGRect) -> Bool {
        let w = Double(image.width)
        let h = Double(image.height)
        guard w > 0, h > 0 else { return false }
        // Sample along top/bottom/left/right perimeter of the highlight so bold black text on white paper
        // reads the white paper background rather than mistaking the text strokes for dark mode.
        let xs = [0.05, 0.25, 0.50, 0.75, 0.95].map {
            max(0, min(image.width - 1, Int(((normalizedRect.minX + normalizedRect.width * $0) * w).rounded())))
        }
        let ys = [0.05, 0.50, 0.95].map {
            max(0, min(image.height - 1, Int(((normalizedRect.minY + normalizedRect.height * $0) * h).rounded())))
        }
        let topY = ys[0]
        let midY = ys[1]
        let botY = ys[2]
        let sampleCoords: [(Int, Int)] =
            xs.map { ($0, topY) }
            + xs.map { ($0, botY) }
            + [(xs[0], midY), (xs[4], midY)]

        var darkVotes = 0
        var totalVotes = 0
        for (px, py) in sampleCoords {
            if let c = PixelColorSampler.sample(from: image, pixelX: px, pixelY: py) {
                totalVotes += 1
                let lum = PixelColorSampler.relativeLuminance(
                    red: Double(c.red) / 255.0,
                    green: Double(c.green) / 255.0,
                    blue: Double(c.blue) / 255.0
                )
                if lum < 0.36 {
                    darkVotes += 1
                }
            }
        }
        return totalVotes > 0 && darkVotes * 2 > totalVotes
    }
}
