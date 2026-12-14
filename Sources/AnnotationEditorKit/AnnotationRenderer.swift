import AppKit
import CoreFoundationKit
import CoreImage
import Foundation
import ImageProcessingKit
import Metal

internal enum SharedRenderResources {
    private struct BlurCacheKey: Hashable {
        let imageFingerprint: CGImageContentFingerprint
        let x, y, width, height, quantizedScale, quantizedIntensity: Int
    }

    private struct TileCacheKey: Hashable {
        let imageFingerprint: CGImageContentFingerprint
        let startY: Int
        let tileHeight: Int
    }

    static let ciContext: CIContext = MTLCreateSystemDefaultDevice().map {
        CIContext(mtlDevice: $0, options: [.cacheIntermediates: false])
    } ?? CIContext(options: nil)

    private static let blurCache = LRUCache<BlurCacheKey, CGImage>(capacity: 32)
    private static let tileCache = LRUCache<TileCacheKey, CGImage>(capacity: 16)

    static var blurEntryCount: Int { blurCache.count }
    static var tileEntryCount: Int { tileCache.count }

    static func cachedVerticalTile(
        for image: CGImage,
        fingerprint: CGImageContentFingerprint? = nil,
        startY: Int,
        height: Int
    ) -> CGImage? {
        let fp = fingerprint ?? CGImageContentFingerprint.forSession(image)
        let key = TileCacheKey(imageFingerprint: fp, startY: startY, tileHeight: height)
        return tileCache.getOrInsert(key) {
            image.cropping(to: CGRect(x: 0, y: startY, width: image.width, height: height))
        }
    }

    static func cachedBlurImage(
        for image: CGImage,
        fingerprint: CGImageContentFingerprint? = nil,
        pixelRect: CGRect,
        scale: Double,
        intensity: Double,
        produce: () -> CGImage?
    ) -> CGImage? {
        let fp = fingerprint ?? CGImageContentFingerprint.forSession(image)
        let key = BlurCacheKey(
            imageFingerprint: fp,
            x: Int(pixelRect.minX.rounded()), y: Int(pixelRect.minY.rounded()),
            width: Int(pixelRect.width.rounded()), height: Int(pixelRect.height.rounded()),
            quantizedScale: Int((max(1.0, scale) * 10).rounded()),
            quantizedIntensity: Int((intensity * 40).rounded())
        )
        return blurCache.getOrInsert(key, produce: produce)
    }

    static func clear() {
        blurCache.removeAll()
        tileCache.removeAll()
        ciContext.clearCaches()
    }
}

public enum AnnotationRenderError: LocalizedError {
    case renderingFailed
    public var errorDescription: String? { "无法合成编辑后的图片" }
}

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

public enum AnnotationRenderer {
    private static let appKitRenderLock = NSRecursiveLock()

    public static let metalTextureSafeLimit = 16_384
    public static let verticalTileHeight = 4_096
    public static let darkInkColor = RGBAColor(red: 0.02, green: 0.02, blue: 0.025)
    public static let lightInkColor = RGBAColor(red: 1.0, green: 1.0, blue: 1.0)

    public static func verticalTileRanges(forHeight pixelHeight: Int, tileHeight: Int = verticalTileHeight) -> [Range<Int>] {
        guard pixelHeight > 0 else { return [] }
        let step = max(256, tileHeight)
        var ranges: [Range<Int>] = []
        var y = 0
        while y < pixelHeight {
            let end = min(pixelHeight, y + step)
            ranges.append(y..<end)
            y = end
        }
        return ranges
    }

    public static func relativeLuminance(of color: RGBAColor) -> Double {
        PixelColorSampler.relativeLuminance(red: color.red, green: color.green, blue: color.blue)
    }

    public static func contrastRatio(between a: RGBAColor, and b: RGBAColor) -> Double {
        let la = relativeLuminance(of: a), lb = relativeLuminance(of: b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    public static func prefersDarkForeground(on background: RGBAColor) -> Bool {
        PixelColorSampler.prefersDarkForeground(red: background.red, green: background.green, blue: background.blue)
    }

    public static func contrastHaloStyle(for color: RGBAColor, zoom: Double, textSize: Double? = nil) -> ContrastHaloStyle {
        let isUltraLightInk = relativeLuminance(of: color) > 0.85
        let strokeWidth: Double
        if isUltraLightInk {
            strokeWidth = textSize != nil ? max(0.55, min(0.85, (textSize ?? 24) * 0.03)) * zoom : max(0.6, 0.7 * zoom)
        } else {
            strokeWidth = 0.0
        }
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

    public static var blurCacheEntryCount: Int { SharedRenderResources.blurEntryCount }
    public static var tileCacheEntryCount: Int { SharedRenderResources.tileEntryCount }

    public static func clearRenderCaches() {
        appKitRenderLock.lock()
        defer { appKitRenderLock.unlock() }
        SharedRenderResources.clear()
        BackdropRenderer.clearCache()
    }

    @concurrent
    public static func renderOffscreen(document: AnnotationDocument) async throws -> CGImage {
        guard let image = render(document: document) else { throw AnnotationRenderError.renderingFailed }
        return image
    }

    public static func render(document: AnnotationDocument) -> CGImage? {
        appKitRenderLock.lock()
        defer { appKitRenderLock.unlock() }
        return PerfMetrics.measure("render.export") {
            let pixelW = max(1, Int((document.canvasSize.width * document.scale).rounded()))
            let pixelH = max(1, Int((document.canvasSize.height * document.scale).rounded()))
            guard let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: pixelW, pixelsHigh: pixelH,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            ), let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            ctx.imageInterpolation = .high
            draw(document: document, in: NSRect(x: 0, y: 0, width: pixelW, height: pixelH), zoom: document.scale, selectedID: nil)
            ctx.flushGraphics()
            NSGraphicsContext.restoreGraphicsState()
            return rep.cgImage
        }
    }

    public static func draw(
        document: AnnotationDocument,
        in rect: NSRect,
        zoom: Double,
        selectedID: UUID?,
        hiddenID: UUID? = nil,
        visibleRect: NSRect? = nil
    ) {
        appKitRenderLock.lock()
        defer { appKitRenderLock.unlock() }
        if let backdrop = document.backdrop {
            BackdropRenderer.draw(image: document.image, logicalSize: document.baseCanvasSize, config: backdrop, in: rect, zoom: zoom)
        } else {
            drawCGImage(document.image, in: rect, fallbackSize: document.baseCanvasSize, visibleRect: visibleRect)
        }
        drawVectorOverlay(document: document, in: rect, zoom: zoom, selectedID: selectedID, hiddenID: hiddenID, visibleRect: visibleRect)
    }

    public static func drawVectorOverlay(
        document: AnnotationDocument,
        in rect: NSRect,
        zoom: Double,
        selectedID: UUID?,
        hiddenID: UUID? = nil,
        visibleRect: NSRect? = nil
    ) {
        let clipPath: NSBezierPath
        if let backdrop = document.backdrop {
            let pad = backdrop.padding * zoom
            let content = rect.insetBy(dx: pad, dy: pad)
            let cr = min(backdrop.cornerRadius * zoom, min(content.width, content.height) * 0.45)
            clipPath = NSBezierPath(roundedRect: content, xRadius: cr, yRadius: cr)
        } else {
            clipPath = NSBezierPath(rect: rect)
        }

        let cullRect = visibleRect?.insetBy(dx: -64, dy: -64)
        let plan = document.renderPlan(
            selectedID: selectedID,
            hiddenID: hiddenID,
            isVisible: { annotation in
                guard let cullRect else { return true }
                let r = appRect(annotation.visualBounds, canvasRect: rect, zoom: zoom)
                if annotation.kind == .blur {
                    return r.intersects(cullRect)
                }
                let pad = max(16.0, annotation.lineWidth * 4.5 * zoom)
                let padded = NSRect(x: r.minX - pad, y: r.minY - pad, width: r.width + pad * 2, height: r.height + pad * 2)
                return padded.intersects(cullRect)
            },
            isSelectionVisible: { annotation in
                guard let cullRect else { return true }
                return appRect(annotation.visualBounds, canvasRect: rect, zoom: zoom).intersects(cullRect)
            }
        )

        NSGraphicsContext.saveGraphicsState()
        clipPath.addClip()
        let needsImageFingerprint = !plan.activeBlurs.isEmpty
        let imageFingerprint = needsImageFingerprint ? CGImageContentFingerprint.forSession(document.image) : nil

        // Z = 0: Pixel redactions (.blur)
        for blurAnnotation in plan.visibleBlurs {
            drawBlur(blurAnnotation, document: document, imageFingerprint: imageFingerprint, canvasRect: rect, zoom: zoom)
        }

        // Z = 1: Merged union spotlight dimming veil (cutout union across all spotlights)
        if !plan.spotlights.isEmpty {
            drawSpotlightVeil(plan.spotlights, canvasRect: rect, visibleRect: visibleRect, zoom: zoom)
        }

        // Z = 2a: Text highlighters (multiply blend, beneath shapes and text)
        for highlighter in plan.highlighters {
            drawHighlighter(highlighter, canvasRect: rect, zoom: zoom)
        }

        // Z = 2b: Base shapes & magnifier (rectangle, ellipse, magnifier, smooth freehand)
        for annotation in plan.baseAnnotations {
            draw(annotation, document: document, activeBlurs: plan.activeBlurs, imageFingerprint: imageFingerprint, canvasRect: rect, zoom: zoom)
        }

        // Z = 3: Action & callouts (arrow, crisp recognized lines)
        for annotation in plan.callouts {
            draw(annotation, document: document, activeBlurs: plan.activeBlurs, imageFingerprint: imageFingerprint, canvasRect: rect, zoom: zoom)
        }

        // Z = 4: Privileged information core (text, counter) — always on absolute top
        for annotation in plan.privileged {
            draw(annotation, document: document, activeBlurs: plan.activeBlurs, imageFingerprint: imageFingerprint, canvasRect: rect, zoom: zoom)
        }
        NSGraphicsContext.restoreGraphicsState()

        if let selected = plan.selectedOutlineAnnotation {
            let selRect = appRect(selected.visualBounds, canvasRect: rect, zoom: zoom)
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: visibleRect ?? rect).addClip()
            NSColor.controlAccentColor.withAlphaComponent(0.75).setStroke()
            let path = NSBezierPath(roundedRect: selRect, xRadius: 4, yRadius: 4)
            path.lineWidth = 1.0
            path.setLineDash([4, 3], count: 2, phase: 0)
            path.stroke()
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    private static func drawSpotlightVeil(
        _ spotlights: [Annotation],
        canvasRect: NSRect,
        visibleRect: NSRect?,
        zoom: Double
    ) {
        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        let veilRect = visibleRect ?? canvasRect
        guard veilRect.width > 0, veilRect.height > 0 else { return }
        let maxOpacity = spotlights.map(\.dimOpacity).max() ?? 0.55

        cg.saveGState()
        cg.beginTransparencyLayer(in: veilRect, auxiliaryInfo: nil)
        cg.setFillColor(NSColor.black.withAlphaComponent(maxOpacity).cgColor)
        cg.fill(veilRect)
        cg.setBlendMode(.clear)
        for spot in spotlights {
            let sr = appRect(spot.bounds, canvasRect: canvasRect, zoom: zoom)
            guard sr.width > 0.5, sr.height > 0.5 else { continue }
            let holePath: CGPath
            if spot.effectShape == .oval {
                holePath = CGPath(ellipseIn: sr, transform: nil)
            } else {
                let cr = max(0, min(12.0 * zoom, min(sr.width, sr.height) * 0.25))
                holePath = CGPath(roundedRect: sr, cornerWidth: cr, cornerHeight: cr, transform: nil)
            }
            cg.addPath(holePath)
            cg.fillPath()
        }
        cg.endTransparencyLayer()
        cg.restoreGState()
    }

    public static func drawVerticalTileSlice(image: CGImage, startY: Int, height: Int, in tileRect: NSRect) {
        guard let tile = SharedRenderResources.cachedVerticalTile(for: image, startY: startY, height: height),
              let cg = NSGraphicsContext.current?.cgContext else { return }
        cg.saveGState()
        cg.interpolationQuality = .high
        cg.draw(tile, in: tileRect)
        cg.restoreGState()
    }

    private static func draw(_ annotation: Annotation, document: AnnotationDocument, activeBlurs: [Annotation], imageFingerprint: CGImageContentFingerprint?, canvasRect: NSRect, zoom: Double) {
        let color = nsColor(from: annotation.color)
        switch annotation.kind {
        case .arrow:
            let start = appPoint(annotation.start, canvasRect: canvasRect, zoom: zoom)
            let end = appPoint(annotation.end, canvasRect: canvasRect, zoom: zoom)
            let control = annotation.controlPoint.map { appPoint($0, canvasRect: canvasRect, zoom: zoom) }
            guard let outline = ArrowGeometry.taperedOutline(
                start: start,
                controlPoint: control,
                end: end,
                lineWidth: annotation.lineWidth * zoom
            ), let first = outline.contour.first else { return }
            let path = NSBezierPath()
            path.move(to: first)
            for pt in outline.contour.dropFirst() {
                path.line(to: pt)
            }
            path.close()
            drawFilledWithContrastHalo(path, color: annotation.color, zoom: zoom, lineJoin: .round)

        case .rectangle:
            let r = appRect(annotation.bounds, canvasRect: canvasRect, zoom: zoom)
            let cr = min(max(4.0, annotation.lineWidth * 1.4) * zoom, min(r.width, r.height) * 0.25)
            let path = NSBezierPath(roundedRect: r, xRadius: cr, yRadius: cr)
            if annotation.isFilled {
                drawFilledWithContrastHalo(path, color: annotation.color, zoom: zoom, lineJoin: .round)
                let borderInset = max(0.5, 0.5 * zoom)
                let innerRect = r.insetBy(dx: borderInset, dy: borderInset)
                if innerRect.width > 4, innerRect.height > 4 {
                    let isLightFill = prefersDarkForeground(on: annotation.color)
                    let innerPath = NSBezierPath(roundedRect: innerRect, xRadius: max(0, cr - borderInset), yRadius: max(0, cr - borderInset))
                    (isLightFill ? NSColor.black.withAlphaComponent(0.08) : NSColor.white.withAlphaComponent(0.22)).setStroke()
                    innerPath.lineWidth = max(0.75, 0.75 * zoom)
                    innerPath.stroke()
                }
            } else {
                drawStrokedWithContrastHalo(path, lineWidth: annotation.lineWidth * zoom, color: annotation.color, zoom: zoom, lineCap: .round, lineJoin: .round)
            }

        case .ellipse:
            let r = appRect(annotation.bounds, canvasRect: canvasRect, zoom: zoom)
            let path = NSBezierPath(ovalIn: r)
            if annotation.isFilled {
                drawFilledWithContrastHalo(path, color: annotation.color, zoom: zoom, lineJoin: .round)
            } else {
                drawStrokedWithContrastHalo(path, lineWidth: annotation.lineWidth * zoom, color: annotation.color, zoom: zoom, lineCap: .round, lineJoin: .round)
            }

        case .text:
            let rect = appRect(annotation.bounds, canvasRect: canvasRect, zoom: zoom)
            let font = NSFont.systemFont(ofSize: annotation.textSize * zoom, weight: .semibold)
            let nsString = NSString(string: annotation.text)
            if annotation.textBackground != nil {
                let pad = annotation.textPillPadding
                let pillRect = rect.insetBy(dx: -pad.width * zoom, dy: -pad.height * zoom)
                let radius = min(11.0 * zoom, pillRect.height * 0.40)
                let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: radius, yRadius: radius)
                withDualShadow(zoom: zoom) {
                    nsColor(from: annotation.color).withAlphaComponent(0.96).setFill()
                    pillPath.fill()
                }
                let isLightPill = prefersDarkForeground(on: annotation.color)
                let borderInset = max(0.5, 0.5 * zoom)
                let innerRect = pillRect.insetBy(dx: borderInset, dy: borderInset)
                if innerRect.width > 2, innerRect.height > 2 {
                    let innerPath = NSBezierPath(roundedRect: innerRect, xRadius: max(0, radius - borderInset), yRadius: max(0, radius - borderInset))
                    (isLightPill ? NSColor.black.withAlphaComponent(0.08) : NSColor.white.withAlphaComponent(0.22)).setStroke()
                    innerPath.lineWidth = max(0.75, 0.75 * zoom)
                    innerPath.stroke()
                }
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor: nsColor(from: isLightPill ? darkInkColor : lightInkColor)
                ]
                let measured = nsString.boundingRect(with: NSSize(width: max(1, rect.width), height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attrs)
                let centered = NSRect(x: rect.minX + max(0, (rect.width - ceil(measured.width)) / 2), y: pillRect.midY - measured.height / 2, width: ceil(measured.width) + 2, height: ceil(measured.height) + 2)
                nsString.draw(in: centered, withAttributes: attrs)
            } else {
                let halo = contrastHaloStyle(for: annotation.color, zoom: zoom, textSize: annotation.textSize)
                if halo.strokeWidth > 0 {
                    let strokeWidthPercent = (halo.strokeWidth * 2.0) / max(1.0, font.pointSize) * 100.0
                    withShadow(blur: halo.shadowBlur, offsetY: halo.shadowOffsetY, opacity: halo.shadowOpacity) {
                        if let cg = NSGraphicsContext.current?.cgContext {
                            cg.setLineJoin(.round)
                            cg.setLineCap(.round)
                        }
                        nsString.draw(in: rect, withAttributes: [
                            .font: font,
                            .strokeColor: nsColor(from: halo.strokeColor),
                            .strokeWidth: strokeWidthPercent
                        ])
                    }
                    nsString.draw(in: rect, withAttributes: [.font: font, .foregroundColor: color])
                } else {
                    withDualShadow(zoom: zoom) {
                        nsString.draw(in: rect, withAttributes: [.font: font, .foregroundColor: color])
                    }
                }
            }

        case .counter:
            drawCounter(annotation, canvasRect: canvasRect, zoom: zoom)
        case .blur:
            drawBlur(annotation, document: document, imageFingerprint: imageFingerprint, canvasRect: canvasRect, zoom: zoom)
        case .highlighter:
            drawHighlighter(annotation, canvasRect: canvasRect, zoom: zoom)
        case .freehand:
            let allStrokes = ([annotation.points] + annotation.extraStrokes).filter { !$0.isEmpty }
            guard !allStrokes.isEmpty else { return }
            let path = NSBezierPath()
            switch annotation.freehandStyle {
            case .crispPolyline:
                for stroke in allStrokes {
                    let p0 = appPoint(stroke[0], canvasRect: canvasRect, zoom: zoom)
                    path.move(to: p0)
                    if stroke.count == 1 {
                        path.line(to: p0)
                    } else {
                        for pt in stroke.dropFirst() {
                            path.line(to: appPoint(pt, canvasRect: canvasRect, zoom: zoom))
                        }
                    }
                }
            case .smooth:
                for stroke in allStrokes {
                    let viewPts = stroke.map { appPoint($0, canvasRect: canvasRect, zoom: zoom) }
                    appendSmoothQuadraticBezier(viewPts, to: path)
                }
            }
            drawStrokedWithContrastHalo(path, lineWidth: annotation.lineWidth * zoom, color: annotation.color, zoom: zoom, lineCap: .round, lineJoin: .round)
        case .magnifier:
            drawMagnifier(annotation, document: document, activeBlurs: activeBlurs, imageFingerprint: imageFingerprint, canvasRect: canvasRect, zoom: zoom)
        case .spotlight:
            break
        }
    }

    private static func appendSmoothQuadraticBezier(_ pts: [NSPoint], to path: NSBezierPath) {
        guard let first = pts.first else { return }
        if pts.count == 1 {
            path.move(to: first)
            path.line(to: first)
            return
        }
        if pts.count == 2 {
            path.move(to: first)
            path.line(to: pts[1])
            return
        }
        let mid: (NSPoint, NSPoint) -> NSPoint = { a, b in
            NSPoint(x: (a.x + b.x) * 0.5, y: (a.y + b.y) * 0.5)
        }
        path.move(to: first)
        var current = mid(first, pts[1])
        path.line(to: current)
        for idx in 1..<(pts.count - 1) {
            let q = pts[idx]
            let p2 = mid(q, pts[idx + 1])
            let c1 = NSPoint(x: current.x + (2.0 / 3.0) * (q.x - current.x), y: current.y + (2.0 / 3.0) * (q.y - current.y))
            let c2 = NSPoint(x: p2.x + (2.0 / 3.0) * (q.x - p2.x), y: p2.y + (2.0 / 3.0) * (q.y - p2.y))
            path.curve(to: p2, controlPoint1: c1, controlPoint2: c2)
            current = p2
        }
        if let last = pts.last {
            path.line(to: last)
        }
    }

    private static func drawCounter(_ annotation: Annotation, canvasRect: NSRect, zoom: Double) {
        let rect = appRect(annotation.bounds, canvasRect: canvasRect, zoom: zoom)
        let side = min(rect.width, rect.height)
        guard side >= 4 else { return }
        let circleRect = NSRect(x: rect.midX - side / 2, y: rect.midY - side / 2, width: side, height: side)
        let circle = NSBezierPath(ovalIn: circleRect)
        let halo = contrastHaloStyle(for: annotation.color, zoom: zoom)
        let isLight = prefersDarkForeground(on: annotation.color)

        if halo.strokeWidth > 0 {
            withShadow(blur: halo.shadowBlur, offsetY: halo.shadowOffsetY, opacity: halo.shadowOpacity) {
                let haloCircle = NSBezierPath(ovalIn: circleRect)
                haloCircle.lineWidth = halo.strokeWidth * 2.0
                nsColor(from: halo.strokeColor).setStroke()
                haloCircle.stroke()
            }
            nsColor(from: annotation.color).setFill()
            circle.fill()
        } else {
            withDualShadow(zoom: zoom) {
                nsColor(from: annotation.color).setFill()
                circle.fill()
            }
        }

        let inset = max(0.5, 0.5 * zoom)
        let innerRect = circleRect.insetBy(dx: inset, dy: inset)
        if innerRect.width > 4, innerRect.height > 4 {
            let innerCircle = NSBezierPath(ovalIn: innerRect)
            (isLight ? NSColor.black.withAlphaComponent(0.10) : NSColor.white.withAlphaComponent(0.24)).setStroke()
            innerCircle.lineWidth = max(0.75, 0.75 * zoom)
            innerCircle.stroke()
        }

        let label = "\(annotation.counterNumber)" as NSString
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: max(10, side * 0.54), weight: .bold),
            .foregroundColor: nsColor(from: isLight ? darkInkColor : lightInkColor),
            .paragraphStyle: style
        ]
        let textSize = label.size(withAttributes: attrs)
        label.draw(in: NSRect(x: circleRect.minX, y: circleRect.midY - textSize.height / 2, width: circleRect.width, height: textSize.height), withAttributes: attrs)
    }

    private static func drawHighlighter(_ annotation: Annotation, canvasRect: NSRect, zoom: Double) {
        let allStrokes = ([annotation.points] + annotation.extraStrokes).filter { !$0.isEmpty }
        guard !allStrokes.isEmpty, let cg = NSGraphicsContext.current?.cgContext else { return }

        let path = NSBezierPath()
        switch annotation.freehandStyle {
        case .crispPolyline:
            for stroke in allStrokes {
                let p0 = appPoint(stroke[0], canvasRect: canvasRect, zoom: zoom)
                path.move(to: p0)
                if stroke.count == 1 {
                    path.line(to: p0)
                } else {
                    for pt in stroke.dropFirst() {
                        path.line(to: appPoint(pt, canvasRect: canvasRect, zoom: zoom))
                    }
                }
            }
            path.lineCapStyle = .butt
            path.lineJoinStyle = .miter
        case .smooth:
            for stroke in allStrokes {
                let viewPts = stroke.map { appPoint($0, canvasRect: canvasRect, zoom: zoom) }
                appendSmoothQuadraticBezier(viewPts, to: path)
            }
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
        }
        path.lineWidth = annotation.lineWidth * zoom

        cg.saveGState()
        cg.setBlendMode(.multiply)
        cg.setAlpha(0.46)
        cg.beginTransparencyLayer(auxiliaryInfo: nil)
        nsColor(from: annotation.color).withAlphaComponent(1.0).setStroke()
        path.stroke()
        cg.endTransparencyLayer()
        cg.restoreGState()
    }

    private static func blurPixelRectAndImage(
        for annotation: Annotation,
        document: AnnotationDocument,
        imageFingerprint: CGImageContentFingerprint? = nil
    ) -> (CGRect, CGImage)? {
        let padding = document.backdrop?.padding ?? 0
        let baseBounds = annotation.bounds.offsetBy(dx: -padding, dy: -padding)
        let scale = document.scale
        let minX = max(0, floor(baseBounds.minX * scale))
        let minY = max(0, floor(baseBounds.minY * scale))
        let maxX = min(Double(document.image.width), ceil(baseBounds.maxX * scale))
        let maxY = min(Double(document.image.height), ceil(baseBounds.maxY * scale))
        let pixelRect = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        guard pixelRect.width > 0, pixelRect.height > 0 else { return nil }
        let clampedIntensity = min(2.5, max(0.25, annotation.blurIntensity))
        guard let outputImage = SharedRenderResources.cachedBlurImage(
            for: document.image,
            fingerprint: imageFingerprint,
            pixelRect: pixelRect,
            scale: scale,
            intensity: clampedIntensity,
            produce: {
                makeIrreversibleBlurImage(for: document.image, pixelRect: pixelRect, scale: scale, intensity: clampedIntensity)
            }
        ) else { return nil }
        return (pixelRect, outputImage)
    }

    private static func makeIrreversibleBlurImage(for image: CGImage, pixelRect: CGRect, scale: Double, intensity: Double) -> CGImage? {
        guard let crop = image.cropping(to: pixelRect) else { return nil }
        let effectiveScale = max(1.0, scale)
        let clampedIntensity = min(2.5, max(0.25, intensity))
        let t = min(1.0, max(0.0, (clampedIntensity - 0.25) / 1.95))
        let blockSize = (3.8 * pow(22.0 / 3.8, t)) * effectiveScale
        let downW = max(1, Int((pixelRect.width / blockSize).rounded(.down)))
        let downH = max(1, Int((pixelRect.height / blockSize).rounded(.down)))

        var downPixels = [UInt8](repeating: 0, count: downW * downH * 4)
        let colorSpace = (image.colorSpace?.model == .rgb ? image.colorSpace : nil) ?? CGColorSpaceCreateDeviceRGB()
        guard let downCtx = CGContext(
            data: &downPixels,
            width: downW,
            height: downH,
            bitsPerComponent: 8,
            bytesPerRow: downW * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        downCtx.interpolationQuality = .high
        downCtx.draw(crop, in: CGRect(x: 0, y: 0, width: downW, height: downH))

        let regionSeed: UInt64 =
            UInt64(bitPattern: Int64(Int(pixelRect.minX.rounded()))) &* 0x9E3779B97F4A7C15 ^
            UInt64(bitPattern: Int64(Int(pixelRect.minY.rounded()))) &* 0xBF58476D1CE4E5B9 ^
            UInt64(downW &<< 16 | downH) &* 0x94D049BB133111EB ^
            UInt64(Int((clampedIntensity * 20).rounded()))

        for y in 0..<downH {
            for x in 0..<downW {
                var z = regionSeed ^ (UInt64(y &* downW &+ x) &* 0x9E3779B97F4A7C15)
                z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
                z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
                z = z ^ (z >> 31)
                let baseIdx = (y * downW + x) * 4
                let a = Int(downPixels[baseIdx + 3])
                for c in 0..<3 {
                    let delta = Int((z >> (c * 8)) % 21) - 10
                    let v = Int(downPixels[baseIdx + c]) + delta
                    downPixels[baseIdx + c] = UInt8(min(a, max(0, v)))
                }
            }
        }
        guard let downImage = downCtx.makeImage() else { return nil }

        let targetExtent = CGRect(origin: .zero, size: pixelRect.size)
        let scaledInput = CIImage(cgImage: downImage).transformed(by: CGAffineTransform(
            scaleX: pixelRect.width / Double(downW),
            y: pixelRect.height / Double(downH)
        ))
        let radius = min(96.0 * effectiveScale, (3.2 * pow(42.0 / 3.2, t)) * effectiveScale)
        guard let filter = CIFilter(name: "CIGaussianBlur") else { return nil }
        filter.setValue(scaledInput.clampedToExtent(), forKey: kCIInputImageKey)
        filter.setValue(radius, forKey: kCIInputRadiusKey)
        guard let blurred = filter.outputImage?.cropped(to: targetExtent) else { return nil }
        return SharedRenderResources.ciContext.createCGImage(blurred, from: targetExtent)
    }

    private static func drawBlur(
        _ annotation: Annotation,
        document: AnnotationDocument,
        imageFingerprint: CGImageContentFingerprint? = nil,
        canvasRect: NSRect,
        zoom: Double
    ) {
        let padding = document.backdrop?.padding ?? 0
        let scale = document.scale
        guard let (pixelRect, outputImage) = blurPixelRectAndImage(for: annotation, document: document, imageFingerprint: imageFingerprint) else { return }
        let drawRect = CGRect(x: pixelRect.minX / scale + padding, y: pixelRect.minY / scale + padding, width: pixelRect.width / scale, height: pixelRect.height / scale)
        drawCGImage(outputImage, in: appRect(drawRect, canvasRect: canvasRect, zoom: zoom), fallbackSize: drawRect.size)
    }

    public struct MagnifierSamplingMetrics: Sendable, Equatable {
        public let sourcePixelRect: CGRect
        public let effectiveRetinaRatio: Double
        public let usesMetalLanczosUpscale: Bool

        public init(sourcePixelRect: CGRect, effectiveRetinaRatio: Double, usesMetalLanczosUpscale: Bool) {
            self.sourcePixelRect = sourcePixelRect
            self.effectiveRetinaRatio = effectiveRetinaRatio
            self.usesMetalLanczosUpscale = usesMetalLanczosUpscale
        }
    }

    public static func magnifierSamplingMetrics(
        for annotation: Annotation,
        document: AnnotationDocument,
        zoom: Double
    ) -> MagnifierSamplingMetrics {
        let padding = document.backdrop?.padding ?? 0
        let baseCenter = CGPoint(x: annotation.bounds.midX - padding, y: annotation.bounds.midY - padding)
        let m = max(1.5, min(4.0, annotation.magnification))
        let halfSrcW = (annotation.bounds.width / m) / 2.0
        let halfSrcH = (annotation.bounds.height / m) / 2.0
        let srcDocRect = CGRect(x: baseCenter.x - halfSrcW, y: baseCenter.y - halfSrcH, width: halfSrcW * 2.0, height: halfSrcH * 2.0)

        let scale = max(1.0, document.scale)
        let imgW = Double(document.image.width), imgH = Double(document.image.height)
        let cropMinX = max(0, Int(floor(srcDocRect.minX * scale)))
        let cropMinY = max(0, Int(floor(srcDocRect.minY * scale)))
        let cropMaxX = min(Int(imgW), Int(ceil(srcDocRect.maxX * scale)))
        let cropMaxY = min(Int(imgH), Int(ceil(srcDocRect.maxY * scale)))
        let sourcePixelRect = CGRect(x: cropMinX, y: cropMinY, width: max(0, cropMaxX - cropMinX), height: max(0, cropMaxY - cropMinY))
        let effectiveRetinaRatio = (zoom * m) / scale
        return MagnifierSamplingMetrics(
            sourcePixelRect: sourcePixelRect,
            effectiveRetinaRatio: effectiveRetinaRatio,
            usesMetalLanczosUpscale: effectiveRetinaRatio > 1.01
        )
    }

    private static func drawMagnifier(
        _ annotation: Annotation,
        document: AnnotationDocument,
        activeBlurs: [Annotation],
        imageFingerprint: CGImageContentFingerprint?,
        canvasRect: NSRect,
        zoom: Double
    ) {
        let rect = appRect(annotation.bounds, canvasRect: canvasRect, zoom: zoom)
        guard rect.width >= 8, rect.height >= 8 else { return }
        let padding = document.backdrop?.padding ?? 0
        let baseCenter = CGPoint(x: annotation.bounds.midX - padding, y: annotation.bounds.midY - padding)
        let m = max(1.5, min(4.0, annotation.magnification))
        let metrics = magnifierSamplingMetrics(for: annotation, document: document, zoom: zoom)
        let cropPixelRect = metrics.sourcePixelRect
        let scale = max(1.0, document.scale)

        let cr = min(14.0 * zoom, min(rect.width, rect.height) * 0.25)
        let lensPath: NSBezierPath = annotation.effectShape == .oval
            ? NSBezierPath(ovalIn: rect)
            : NSBezierPath(roundedRect: rect, xRadius: cr, yRadius: cr)

        let shadowInset = max(0.75, 0.75 * zoom)
        let shadowRect = rect.insetBy(dx: shadowInset, dy: shadowInset)
        let shadowPath: NSBezierPath = annotation.effectShape == .oval
            ? NSBezierPath(ovalIn: shadowRect)
            : NSBezierPath(roundedRect: shadowRect, xRadius: max(0, cr - shadowInset), yRadius: max(0, cr - shadowInset))

        withShadow(blur: max(6, 16.0 * zoom), offsetY: -4.0 * zoom, opacity: 0.20) {
            NSColor.black.setFill()
            shadowPath.fill()
        }
        withShadow(blur: max(2, 3.5 * zoom), offsetY: -1.0 * zoom, opacity: 0.24) {
            NSColor.black.setFill()
            shadowPath.fill()
        }

        NSGraphicsContext.saveGraphicsState()
        lensPath.addClip()

        let magWidth = document.baseCanvasSize.width * zoom * m, magHeight = document.baseCanvasSize.height * zoom * m
        let imgX = rect.midX - baseCenter.x * zoom * m
        let imgY = rect.midY - (document.baseCanvasSize.height - baseCenter.y) * zoom * m
        let magRect = NSRect(x: imgX, y: imgY, width: magWidth, height: magHeight)
        if !magRect.contains(rect) {
            NSColor(white: 0.5, alpha: 0.15).setFill()
            rect.fill()
        }

        if cropPixelRect.width >= 1, cropPixelRect.height >= 1,
           let localCrop = document.image.cropping(to: cropPixelRect) {
            // Composite only intersecting blur stickers into this small local patch (O(lensArea), zero full-image allocation)
            var patchImage: CGImage = localCrop
            let intersectingBlurs = activeBlurs.compactMap { blur -> (CGRect, CGImage)? in
                guard let result = blurPixelRectAndImage(for: blur, document: document, imageFingerprint: imageFingerprint),
                      result.0.intersects(cropPixelRect) else { return nil }
                return result
            }
            if !intersectingBlurs.isEmpty {
                let cs = (document.image.colorSpace?.model == .rgb ? document.image.colorSpace : nil) ?? CGColorSpaceCreateDeviceRGB()
                let pw = Int(cropPixelRect.width), ph = Int(cropPixelRect.height)
                if let ctx = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: pw * 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                    ctx.interpolationQuality = .high
                    ctx.draw(localCrop, in: CGRect(x: 0, y: 0, width: pw, height: ph))
                    for (blurPxRect, blurImg) in intersectingBlurs {
                        let relX = blurPxRect.minX - cropPixelRect.minX
                        let relYTop = blurPxRect.minY - cropPixelRect.minY
                        let flippedY = Double(ph) - (relYTop + blurPxRect.height)
                        ctx.draw(blurImg, in: CGRect(x: relX, y: flippedY, width: blurPxRect.width, height: blurPxRect.height))
                    }
                    if let sanitized = ctx.makeImage() { patchImage = sanitized }
                }
            }

            if metrics.usesMetalLanczosUpscale, cropPixelRect.width >= 2, cropPixelRect.height >= 2 {
                let lanczosScale = min(4.0, max(1.05, metrics.effectiveRetinaRatio))
                if let lanczos = CIFilter(name: "CILanczosScaleTransform") {
                    lanczos.setValue(CIImage(cgImage: patchImage), forKey: kCIInputImageKey)
                    lanczos.setValue(lanczosScale, forKey: kCIInputScaleKey)
                    lanczos.setValue(1.0, forKey: kCIInputAspectRatioKey)
                    if var upscaled = lanczos.outputImage {
                        if let sharpen = CIFilter(name: "CISharpenLuminance") {
                            sharpen.setValue(upscaled.clampedToExtent(), forKey: kCIInputImageKey)
                            sharpen.setValue(0.25, forKey: kCIInputSharpnessKey)
                            sharpen.setValue(1.0, forKey: kCIInputRadiusKey)
                            if let crisp = sharpen.outputImage?.cropped(to: upscaled.extent) {
                                upscaled = crisp
                            }
                        }
                        if let cgUpscaled = SharedRenderResources.ciContext.createCGImage(upscaled, from: upscaled.extent) {
                            patchImage = cgUpscaled
                        }
                    }
                }
            }

            let drawLeft = rect.midX + (cropPixelRect.minX / scale - baseCenter.x) * zoom * m
            let drawBottom = rect.midY + (baseCenter.y - cropPixelRect.maxY / scale) * zoom * m
            let drawRect = NSRect(x: drawLeft, y: drawBottom, width: (cropPixelRect.width / scale) * zoom * m, height: (cropPixelRect.height / scale) * zoom * m)
            drawCGImage(patchImage, in: drawRect, fallbackSize: cropPixelRect.size)
        }
        if let gloss = NSGradient(colorsAndLocations:
            (NSColor.white.withAlphaComponent(0.20), 0.0),
            (NSColor.white.withAlphaComponent(0.04), 0.28),
            (NSColor.clear, 0.44),
            (NSColor.clear, 0.88),
            (NSColor.white.withAlphaComponent(0.07), 1.0)
        ) {
            gloss.draw(in: rect, angle: -55)
        }
        NSColor(white: 0.85, alpha: 0.24).setStroke()
        lensPath.lineWidth = max(1.0, 1.25 * zoom)
        lensPath.stroke()
        NSGraphicsContext.restoreGraphicsState()

        NSColor.black.withAlphaComponent(0.20).setStroke()
        lensPath.lineWidth = max(0.5, 0.65 * zoom)
        lensPath.stroke()
    }

    public static func fittedTextBounds(text: String, textSize: Double, origin: CGPoint, maxWidth: Double = 600) -> CGRect {
        let content = text.isEmpty ? " " : text
        let measured = (content as NSString).boundingRect(
            with: NSSize(width: max(120.0, maxWidth), height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: NSFont.systemFont(ofSize: textSize, weight: .semibold)]
        )
        return CGRect(x: origin.x, y: origin.y, width: max(36.0, ceil(measured.width) + 6.0), height: max(ceil(textSize * 1.28), ceil(measured.height) + 4.0))
    }

    private static func drawFilledWithContrastHalo(
        _ path: NSBezierPath,
        color: RGBAColor,
        zoom: Double,
        lineJoin: NSBezierPath.LineJoinStyle = .round
    ) {
        let halo = contrastHaloStyle(for: color, zoom: zoom)
        if halo.strokeWidth > 0 {
            withShadow(blur: halo.shadowBlur, offsetY: halo.shadowOffsetY, opacity: halo.shadowOpacity) {
                if let haloPath = path.copy() as? NSBezierPath {
                    haloPath.lineWidth = halo.strokeWidth * 2.0
                    haloPath.lineJoinStyle = lineJoin
                    haloPath.lineCapStyle = .round
                    haloPath.miterLimit = 2.5
                    nsColor(from: halo.strokeColor).setStroke()
                    haloPath.stroke()
                }
            }
            nsColor(from: color).setFill()
            path.fill()
        } else {
            withDualShadow(zoom: zoom) {
                nsColor(from: color).setFill()
                path.fill()
            }
        }
    }

    private static func drawStrokedWithContrastHalo(
        _ path: NSBezierPath,
        lineWidth: Double,
        color: RGBAColor,
        zoom: Double,
        lineCap: NSBezierPath.LineCapStyle = .round,
        lineJoin: NSBezierPath.LineJoinStyle = .round
    ) {
        let halo = contrastHaloStyle(for: color, zoom: zoom)
        path.lineWidth = lineWidth
        path.lineCapStyle = lineCap
        path.lineJoinStyle = lineJoin
        if halo.strokeWidth > 0 {
            withShadow(blur: halo.shadowBlur, offsetY: halo.shadowOffsetY, opacity: halo.shadowOpacity) {
                if let haloPath = path.copy() as? NSBezierPath {
                    haloPath.lineWidth = lineWidth + halo.strokeWidth * 2.0
                    haloPath.lineCapStyle = lineCap
                    haloPath.lineJoinStyle = lineJoin
                    haloPath.miterLimit = 4.0
                    nsColor(from: halo.strokeColor).setStroke()
                    haloPath.stroke()
                }
            }
            nsColor(from: color).setStroke()
            path.stroke()
        } else {
            withDualShadow(zoom: zoom) {
                nsColor(from: color).setStroke()
                path.stroke()
            }
        }
    }

    private static func withDualShadow(zoom: Double, _ draw: () -> Void) {
        withShadow(blur: max(6.0, 10.0 * zoom), offsetY: -max(2.0, 3.0 * zoom), opacity: 0.14) {
            withShadow(blur: max(2.0, 2.5 * zoom), offsetY: -max(0.75, 1.0 * zoom), opacity: 0.16, draw)
        }
    }

    private static func withShadow(blur: CGFloat, offsetY: CGFloat, opacity: CGFloat, _ draw: () -> Void) {
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(opacity)
        shadow.shadowBlurRadius = blur
        shadow.shadowOffset = NSSize(width: 0, height: offsetY)
        shadow.set()
        draw()
        NSGraphicsContext.restoreGraphicsState()
    }

    private static func drawCGImage(_ image: CGImage, in rect: NSRect, fallbackSize: CGSize, visibleRect: NSRect? = nil) {
        if (image.height > metalTextureSafeLimit || (visibleRect != nil && image.height > verticalTileHeight)), let cg = NSGraphicsContext.current?.cgContext {
            let totalH = Double(image.height)
            let imageFingerprint = CGImageContentFingerprint.forSession(image)
            cg.saveGState()
            cg.interpolationQuality = .high
            for range in verticalTileRanges(forHeight: image.height) {
                let tileH = range.count
                // CGImage is top-down while AppKit rect is Y-up
                let fracTop = Double(range.lowerBound) / totalH
                let fracHeight = Double(tileH) / totalH
                let tileRect = NSRect(
                    x: rect.minX,
                    y: rect.maxY - (fracTop + fracHeight) * rect.height,
                    width: rect.width,
                    height: fracHeight * rect.height
                )
                if let visibleRect, !tileRect.intersects(visibleRect) {
                    continue
                }
                if let tile = SharedRenderResources.cachedVerticalTile(for: image, fingerprint: imageFingerprint, startY: range.lowerBound, height: tileH) {
                    cg.draw(tile, in: tileRect)
                }
            }
            cg.restoreGState()
            return
        }
        if let cg = NSGraphicsContext.current?.cgContext {
            cg.saveGState()
            cg.interpolationQuality = .high
            cg.draw(image, in: rect)
            cg.restoreGState()
        } else {
            NSImage(cgImage: image, size: fallbackSize).draw(in: rect)
        }
    }

    private static func nsColor(from c: RGBAColor) -> NSColor {
        NSColor(calibratedRed: c.red, green: c.green, blue: c.blue, alpha: c.alpha)
    }

    private static func appPoint(_ pt: CGPoint, canvasRect: NSRect, zoom: Double) -> NSPoint {
        NSPoint(x: canvasRect.minX + pt.x * zoom, y: canvasRect.minY + canvasRect.height - pt.y * zoom)
    }

    private static func appRect(_ r: CGRect, canvasRect: NSRect, zoom: Double) -> NSRect {
        NSRect(x: canvasRect.minX + r.minX * zoom, y: canvasRect.minY + canvasRect.height - r.maxY * zoom, width: r.width * zoom, height: r.height * zoom)
    }
}
