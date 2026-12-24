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
        let blurStyle: BlurStyle
        let redactionNonce: UInt64
    }

    private struct TileCacheKey: Hashable {
        let imageFingerprint: CGImageContentFingerprint
        let startY: Int
        let tileHeight: Int
    }

    private static let ciContext: CIContext = MTLCreateSystemDefaultDevice().map {
        CIContext(mtlDevice: $0, options: [.cacheIntermediates: false])
    } ?? CIContext(options: nil)
    private static let softwareCIContext = CIContext(options: [
        .useSoftwareRenderer: true,
        .cacheIntermediates: false
    ])
    private static let ciLock = NSLock()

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
        blurStyle: BlurStyle,
        redactionNonce: UInt64,
        produce: () -> CGImage?
    ) -> CGImage? {
        let fp = fingerprint ?? CGImageContentFingerprint.forSession(image)
        let key = BlurCacheKey(
            imageFingerprint: fp,
            x: Int(pixelRect.minX.rounded()), y: Int(pixelRect.minY.rounded()),
            width: Int(pixelRect.width.rounded()), height: Int(pixelRect.height.rounded()),
            quantizedScale: Int((max(1.0, scale) * 10).rounded()),
            quantizedIntensity: Int((intensity * 40).rounded()),
            blurStyle: blurStyle,
            redactionNonce: redactionNonce
        )
        return blurCache.getOrInsert(key, produce: produce)
    }

    static func createCGImage(_ image: CIImage, from rect: CGRect) -> CGImage? {
        ciLock.withLock {
            if let gpuImage = ciContext.createCGImage(image, from: rect) {
                return gpuImage
            }
            return softwareCIContext.createCGImage(image, from: rect)
        }
    }

    static func clear() {
        blurCache.removeAll()
        tileCache.removeAll()
        ciLock.withLock {
            ciContext.clearCaches()
        }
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

public struct RenderLayerMask: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let blurs = RenderLayerMask(rawValue: 1 << 0)
    public static let spotlights = RenderLayerMask(rawValue: 1 << 1)
    public static let lightHighlighters = RenderLayerMask(rawValue: 1 << 2)
    public static let darkHighlighters = RenderLayerMask(rawValue: 1 << 3)
    public static let foreground = RenderLayerMask(rawValue: 1 << 4)
    public static let all: RenderLayerMask = [.blurs, .spotlights, .lightHighlighters, .darkHighlighters, .foreground]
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

    /// Saturated editorial ink rule for counters & text pills:
    /// white digits/text stay crisp on red, pink, orange, green, blue, purple;
    /// dark ink is used only on bright yellow/white surfaces (luminance > 0.48).
    public static func prefersDarkBadgeInk(on background: RGBAColor) -> Bool {
        relativeLuminance(of: background) > 0.48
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

    public static func resolvedOutputColorSpace(for image: CGImage) -> CGColorSpace {
        let deviceName = CGColorSpaceCreateDeviceRGB().name
        if let cs = image.colorSpace, cs.model == .rgb, cs.supportsOutput, cs.name != deviceName {
            return cs
        }
        return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    }

    public static func clearRenderCaches() {
        SharedRenderResources.clear()
        BackdropRenderer.clearCache()
    }

    @concurrent
    public static func renderOffscreen(document: AnnotationDocument) async throws -> CGImage {
        guard let image = render(document: document) else { throw AnnotationRenderError.renderingFailed }
        return image
    }

    public static func render(document: AnnotationDocument) -> CGImage? {
        PerfMetrics.measure("render.export") {
            let deviceName = CGColorSpaceCreateDeviceRGB().name
            if document.annotations.isEmpty,
               document.backdrop == nil,
               let cs = document.image.colorSpace,
               cs.model == .rgb,
               cs.supportsOutput,
               cs.name != deviceName {
                return document.image
            }
            let pixelW = max(1, Int((document.canvasSize.width * document.scale).rounded()))
            let pixelH = max(1, Int((document.canvasSize.height * document.scale).rounded()))
            guard let cg = CGContext(
                data: nil,
                width: pixelW,
                height: pixelH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: resolvedOutputColorSpace(for: document.image),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
            cg.interpolationQuality = .high
            draw(
                document: document,
                in: CGRect(x: 0, y: 0, width: pixelW, height: pixelH),
                cg: cg,
                zoom: document.scale,
                selectedID: nil
            )
            return cg.makeImage()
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
        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        draw(
            document: document,
            in: rect,
            cg: cg,
            zoom: zoom,
            selectedID: selectedID,
            hiddenID: hiddenID,
            visibleRect: visibleRect
        )
    }

    public static func draw(
        document: AnnotationDocument,
        in rect: CGRect,
        cg: CGContext,
        zoom: Double,
        selectedID: UUID?,
        hiddenID: UUID? = nil,
        visibleRect: CGRect? = nil
    ) {
        if let backdrop = document.backdrop {
            BackdropRenderer.draw(
                image: document.image,
                logicalSize: document.baseCanvasSize,
                config: backdrop,
                in: rect,
                cg: cg,
                zoom: zoom
            )
        } else {
            drawCGImage(document.image, in: rect, cg: cg, visibleRect: visibleRect)
        }
        drawVectorOverlay(
            document: document,
            in: rect,
            cg: cg,
            zoom: zoom,
            selectedID: selectedID,
            hiddenID: hiddenID,
            visibleRect: visibleRect
        )
    }

    public static func drawVectorOverlay(
        document: AnnotationDocument,
        in rect: NSRect,
        zoom: Double,
        selectedID: UUID?,
        hiddenID: UUID? = nil,
        visibleRect: NSRect? = nil,
        layers: RenderLayerMask = .all,
        rawHighlighterFill: Bool = false
    ) {
        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        drawVectorOverlay(
            document: document,
            in: rect,
            cg: cg,
            zoom: zoom,
            selectedID: selectedID,
            hiddenID: hiddenID,
            visibleRect: visibleRect,
            layers: layers,
            rawHighlighterFill: rawHighlighterFill
        )
    }

    public static func drawVectorOverlay(
        document: AnnotationDocument,
        in rect: CGRect,
        cg: CGContext,
        zoom: Double,
        selectedID: UUID?,
        hiddenID: UUID? = nil,
        visibleRect: CGRect? = nil,
        layers: RenderLayerMask = .all,
        rawHighlighterFill: Bool = false
    ) {
        let clipPath: CGPath
        if let backdrop = document.backdrop {
            let pad = backdrop.padding * zoom
            let content = rect.insetBy(dx: pad, dy: pad)
            let cr = min(backdrop.cornerRadius * zoom, min(content.width, content.height) * 0.45)
            clipPath = CGPath(roundedRect: content, cornerWidth: cr, cornerHeight: cr, transform: nil)
        } else {
            clipPath = CGPath(rect: rect, transform: nil)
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
                let padded = CGRect(x: r.minX - pad, y: r.minY - pad, width: r.width + pad * 2, height: r.height + pad * 2)
                return padded.intersects(cullRect)
            },
            isSelectionVisible: { annotation in
                guard let cullRect else { return true }
                return appRect(annotation.visualBounds, canvasRect: rect, zoom: zoom).intersects(cullRect)
            }
        )

        cg.saveGState()
        cg.addPath(clipPath)
        cg.clip()
        let needsImageFingerprint = layers.contains(.blurs) && !plan.activeBlurs.isEmpty
        let imageFingerprint = needsImageFingerprint ? CGImageContentFingerprint.forSession(document.image) : nil

        // Z = 0: Pixel redactions (.blur)
        if layers.contains(.blurs) {
            for blurAnnotation in plan.visibleBlurs {
                drawBlur(blurAnnotation, document: document, imageFingerprint: imageFingerprint, canvasRect: rect, cg: cg, zoom: zoom)
            }
        }

        // Z = 1: Merged union spotlight dimming veil (cutout union across all spotlights)
        if layers.contains(.spotlights) && !plan.spotlights.isEmpty {
            drawSpotlightVeil(plan.spotlights, canvasRect: rect, visibleRect: visibleRect, cg: cg, zoom: zoom)
        }

        // Z = 2a: Text highlighters (bucketed by surface polarity & color for idempotent same-color compositing)
        if layers.contains(.lightHighlighters) || layers.contains(.darkHighlighters) {
            drawHighlighters(
                plan.highlighters,
                document: document,
                canvasRect: rect,
                cg: cg,
                zoom: zoom,
                layers: layers,
                rawHighlighterFill: rawHighlighterFill
            )
        }

        if layers.contains(.foreground) {
            // Z = 2b: Base shapes & magnifier (rectangle, ellipse, magnifier, smooth freehand)
            for annotation in plan.baseAnnotations {
                draw(annotation, document: document, activeBlurs: plan.activeBlurs, imageFingerprint: imageFingerprint, canvasRect: rect, cg: cg, zoom: zoom)
            }

            // Z = 3: Action & callouts (arrow, crisp recognized lines)
            for annotation in plan.callouts {
                draw(annotation, document: document, activeBlurs: plan.activeBlurs, imageFingerprint: imageFingerprint, canvasRect: rect, cg: cg, zoom: zoom)
            }

            // Z = 4: Privileged information core (text, counter) — always on absolute top
            for annotation in plan.privileged {
                draw(annotation, document: document, activeBlurs: plan.activeBlurs, imageFingerprint: imageFingerprint, canvasRect: rect, cg: cg, zoom: zoom)
            }
        }
        cg.restoreGState()

        if layers.contains(.foreground), let selected = plan.selectedOutlineAnnotation {
            let selRect = appRect(selected.visualBounds, canvasRect: rect, zoom: zoom)
            cg.saveGState()
            cg.clip(to: visibleRect ?? rect)
            cg.setStrokeColor(NSColor.controlAccentColor.withAlphaComponent(0.75).cgColor)
            cg.setLineWidth(1.0)
            cg.setLineDash(phase: 0, lengths: [4, 3])
            cg.addPath(CGPath(roundedRect: selRect, cornerWidth: 4, cornerHeight: 4, transform: nil))
            cg.strokePath()
            cg.restoreGState()
        }
    }

    private static func drawSpotlightVeil(
        _ spotlights: [Annotation],
        canvasRect: CGRect,
        visibleRect: CGRect?,
        cg: CGContext,
        zoom: Double
    ) {
        let veilRect = visibleRect ?? canvasRect
        guard veilRect.width > 0, veilRect.height > 0 else { return }
        let maxOpacity = spotlights.map(\.dimOpacity).max() ?? 0.55

        cg.saveGState()
        cg.beginTransparencyLayer(in: veilRect, auxiliaryInfo: nil)
        cg.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: maxOpacity))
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

    private static func draw(
        _ annotation: Annotation,
        document: AnnotationDocument,
        activeBlurs: [Annotation],
        imageFingerprint: CGImageContentFingerprint?,
        canvasRect: CGRect,
        cg: CGContext,
        zoom: Double
    ) {
        switch annotation.kind {
        case .arrow:
            let start = appPoint(annotation.start, canvasRect: canvasRect, zoom: zoom)
            let end = appPoint(annotation.end, canvasRect: canvasRect, zoom: zoom)
            let control = annotation.controlPoint.map { appPoint($0, canvasRect: canvasRect, zoom: zoom) }
            guard let chevron = ArrowGeometry.openChevronGeometry(
                start: start,
                controlPoint: control,
                end: end,
                lineWidth: annotation.lineWidth * zoom
            ) else { return }
            let path = CGMutablePath()
            path.move(to: start)
            if let shaftCtrl = chevron.shaftControlPoint {
                path.addQuadCurve(to: chevron.shaftEnd, control: shaftCtrl)
            } else {
                path.addLine(to: chevron.shaftEnd)
            }
            path.move(to: chevron.leftWing)
            path.addLine(to: chevron.tip)
            path.addLine(to: chevron.rightWing)
            drawCrispStrokedAnnotation(
                path,
                lineWidth: annotation.lineWidth * zoom,
                color: annotation.color,
                cg: cg,
                zoom: zoom,
                lineCap: .round,
                lineJoin: .round
            )

        case .rectangle:
            let r = appRect(annotation.bounds, canvasRect: canvasRect, zoom: zoom)
            let cr = annotation.isRounded ? min(5.0 * zoom, min(r.width, r.height) * 0.18) : 0
            let path = cr > 0.5
                ? continuousRoundedRectPath(r, radius: cr)
                : CGPath(rect: r, transform: nil)
            if annotation.isFilled {
                drawCrispFilledAnnotation(path, color: annotation.color, cg: cg, zoom: zoom, lineJoin: annotation.isRounded ? .round : .miter)
                if relativeLuminance(of: annotation.color) > 0.85 {
                    let borderInset = max(0.5, 0.5 * zoom)
                    let innerRect = r.insetBy(dx: borderInset, dy: borderInset)
                    if innerRect.width > 4, innerRect.height > 4 {
                        let innerRadius = max(0, cr - borderInset)
                        cg.saveGState()
                        cg.addPath(innerRadius > 0.5 ? continuousRoundedRectPath(innerRect, radius: innerRadius) : CGPath(rect: innerRect, transform: nil))
                        cg.setStrokeColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.10))
                        cg.setLineWidth(max(0.75, 0.75 * zoom))
                        cg.strokePath()
                        cg.restoreGState()
                    }
                }
            } else {
                drawCrispStrokedAnnotation(
                    path,
                    lineWidth: annotation.lineWidth * zoom,
                    color: annotation.color,
                    cg: cg,
                    zoom: zoom,
                    lineCap: annotation.isRounded ? .round : .square,
                    lineJoin: annotation.isRounded ? .round : .miter,
                    useElevationShadow: true
                )
            }

        case .ellipse:
            let r = appRect(annotation.bounds, canvasRect: canvasRect, zoom: zoom)
            let path = CGPath(ellipseIn: r, transform: nil)
            if annotation.isFilled {
                drawCrispFilledAnnotation(path, color: annotation.color, cg: cg, zoom: zoom, lineJoin: .round)
            } else {
                drawCrispStrokedAnnotation(
                    path,
                    lineWidth: annotation.lineWidth * zoom,
                    color: annotation.color,
                    cg: cg,
                    zoom: zoom,
                    lineCap: .round,
                    lineJoin: .round,
                    useElevationShadow: true
                )
            }

        case .text:
            drawTextAnnotation(annotation, canvasRect: canvasRect, cg: cg, zoom: zoom)

        case .counter:
            drawCounter(annotation, canvasRect: canvasRect, cg: cg, zoom: zoom)
        case .blur:
            drawBlur(annotation, document: document, imageFingerprint: imageFingerprint, canvasRect: canvasRect, cg: cg, zoom: zoom)
        case .highlighter:
            drawHighlighters([annotation], document: document, canvasRect: canvasRect, cg: cg, zoom: zoom, layers: .all, rawHighlighterFill: false)
        case .freehand:
            let allStrokes = ([annotation.points] + annotation.extraStrokes).filter { !$0.isEmpty }
            guard !allStrokes.isEmpty else { return }
            let path = CGMutablePath()
            switch annotation.freehandStyle {
            case .crispPolyline:
                for stroke in allStrokes {
                    let p0 = appPoint(stroke[0], canvasRect: canvasRect, zoom: zoom)
                    path.move(to: p0)
                    if stroke.count == 1 {
                        path.addLine(to: p0)
                    } else {
                        for pt in stroke.dropFirst() {
                            path.addLine(to: appPoint(pt, canvasRect: canvasRect, zoom: zoom))
                        }
                    }
                }
            case .smooth:
                for stroke in allStrokes {
                    let viewPts = stroke.map { appPoint($0, canvasRect: canvasRect, zoom: zoom) }
                    appendSmoothQuadraticBezier(viewPts, to: path)
                }
            }
            drawStrokedWithContrastHalo(path, lineWidth: annotation.lineWidth * zoom, color: annotation.color, cg: cg, zoom: zoom, lineCap: .round, lineJoin: .round)
        case .magnifier:
            drawMagnifier(annotation, document: document, activeBlurs: activeBlurs, imageFingerprint: imageFingerprint, canvasRect: canvasRect, cg: cg, zoom: zoom)
        case .spotlight:
            break
        }
    }

    private static func drawTextAnnotation(_ annotation: Annotation, canvasRect: CGRect, cg: CGContext, zoom: Double) {
        let rect = appRect(annotation.bounds, canvasRect: canvasRect, zoom: zoom)
        let nsFont = NSFont.systemFont(ofSize: annotation.textSize * zoom, weight: .semibold)

        if annotation.textBackground != nil {
            let pad = annotation.textPillPadding
            let pillRect = rect.insetBy(dx: -pad.width * zoom, dy: -pad.height * zoom)
            let radius = min(11.0 * zoom, pillRect.height * 0.40)
            let pillPath = CGPath(roundedRect: pillRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
            withDualShadow(cg: cg, zoom: zoom) {
                cg.addPath(pillPath)
                cg.setFillColor(cgColor(from: annotation.color).copy(alpha: 0.96) ?? cgColor(from: annotation.color))
                cg.fillPath()
            }
            let isLightPill = prefersDarkBadgeInk(on: annotation.color)
            let borderInset = max(0.5, 0.5 * zoom)
            let innerRect = pillRect.insetBy(dx: borderInset, dy: borderInset)
            if innerRect.width > 2, innerRect.height > 2 {
                let ir = max(0, radius - borderInset)
                cg.saveGState()
                cg.addPath(CGPath(roundedRect: innerRect, cornerWidth: ir, cornerHeight: ir, transform: nil))
                cg.setStrokeColor(isLightPill
                    ? CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.08)
                    : CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.22))
                cg.setLineWidth(max(0.75, 0.75 * zoom))
                cg.strokePath()
                cg.restoreGState()
            }
            let fgColor = cgColor(from: isLightPill ? darkInkColor : lightInkColor)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: nsFont,
                .foregroundColor: fgColor
            ]
            let attrStr = NSAttributedString(string: annotation.text, attributes: attrs)
            let framesetter = CTFramesetterCreateWithAttributedString(attrStr)
            let fitSize = CTFramesetterSuggestFrameSizeWithConstraints(
                framesetter,
                CFRange(location: 0, length: 0),
                nil,
                CGSize(width: max(1, rect.width), height: .greatestFiniteMagnitude),
                nil
            )
            let centered = CGRect(
                x: rect.minX + max(0, (rect.width - ceil(fitSize.width)) / 2),
                y: pillRect.midY - ceil(fitSize.height) / 2,
                width: ceil(fitSize.width) + 2,
                height: ceil(fitSize.height) + 2
            )
            drawCoreText(attrStr, in: centered, cg: cg)
        } else {
            let halo = contrastHaloStyle(for: annotation.color, zoom: zoom, textSize: annotation.textSize)
            if halo.strokeWidth > 0 {
                let strokeWidthPercent = (halo.strokeWidth * 2.0) / max(1.0, nsFont.pointSize) * 100.0
                let strokeAttrs: [NSAttributedString.Key: Any] = [
                    .font: nsFont,
                    .strokeColor: cgColor(from: halo.strokeColor),
                    .strokeWidth: strokeWidthPercent
                ]
                withShadow(cg: cg, blur: halo.shadowBlur, offsetY: halo.shadowOffsetY, opacity: halo.shadowOpacity) {
                    cg.setLineJoin(.round)
                    cg.setLineCap(.round)
                    drawCoreText(NSAttributedString(string: annotation.text, attributes: strokeAttrs), in: rect, cg: cg)
                }
                let fillAttrs: [NSAttributedString.Key: Any] = [
                    .font: nsFont,
                    .foregroundColor: cgColor(from: annotation.color)
                ]
                drawCoreText(NSAttributedString(string: annotation.text, attributes: fillAttrs), in: rect, cg: cg)
            } else {
                let fillAttrs: [NSAttributedString.Key: Any] = [
                    .font: nsFont,
                    .foregroundColor: cgColor(from: annotation.color)
                ]
                withDualShadow(cg: cg, zoom: zoom) {
                    drawCoreText(NSAttributedString(string: annotation.text, attributes: fillAttrs), in: rect, cg: cg)
                }
            }
        }
    }

    private static func drawCoreText(_ attrStr: NSAttributedString, in rect: CGRect, cg: CGContext) {
        guard rect.width > 0.5, rect.height > 0.5 else { return }
        let framesetter = CTFramesetterCreateWithAttributedString(attrStr)
        let frameRect = CGRect(x: rect.minX, y: rect.minY - 4, width: rect.width + 2, height: rect.height + 4)
        let path = CGPath(rect: frameRect, transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
        cg.saveGState()
        cg.textMatrix = .identity
        CTFrameDraw(frame, cg)
        cg.restoreGState()
    }

    private static func appendSmoothQuadraticBezier(_ pts: [CGPoint], to path: CGMutablePath) {
        guard let first = pts.first else { return }
        if pts.count == 1 {
            path.move(to: first)
            path.addLine(to: first)
            return
        }
        if pts.count == 2 {
            path.move(to: first)
            path.addLine(to: pts[1])
            return
        }
        let mid: (CGPoint, CGPoint) -> CGPoint = { a, b in
            CGPoint(x: (a.x + b.x) * 0.5, y: (a.y + b.y) * 0.5)
        }
        path.move(to: first)
        var current = mid(first, pts[1])
        path.addLine(to: current)
        for idx in 1..<(pts.count - 1) {
            let q = pts[idx]
            let p2 = mid(q, pts[idx + 1])
            let c1 = CGPoint(x: current.x + (2.0 / 3.0) * (q.x - current.x), y: current.y + (2.0 / 3.0) * (q.y - current.y))
            let c2 = CGPoint(x: p2.x + (2.0 / 3.0) * (q.x - p2.x), y: p2.y + (2.0 / 3.0) * (q.y - p2.y))
            path.addCurve(to: p2, control1: c1, control2: c2)
            current = p2
        }
        if let last = pts.last {
            path.addLine(to: last)
        }
    }

    private static func drawCounter(_ annotation: Annotation, canvasRect: CGRect, cg: CGContext, zoom: Double) {
        let rect = appRect(annotation.bounds, canvasRect: canvasRect, zoom: zoom)
        let side = min(rect.width, rect.height)
        guard side >= 4 else { return }
        let circleRect = CGRect(x: rect.midX - side / 2, y: rect.midY - side / 2, width: side, height: side)
        let circle = CGPath(ellipseIn: circleRect, transform: nil)
        let halo = contrastHaloStyle(for: annotation.color, zoom: zoom)
        let isLight = prefersDarkBadgeInk(on: annotation.color)

        if halo.strokeWidth > 0 {
            withShadow(cg: cg, blur: max(3, 4.5 * zoom), offsetY: -max(1, 1.5 * zoom), opacity: 0.16) {
                cg.addPath(circle)
                cg.setStrokeColor(cgColor(from: halo.strokeColor))
                cg.setLineWidth(halo.strokeWidth * 2.0)
                cg.strokePath()
            }
            cg.saveGState()
            cg.addPath(circle)
            cg.setFillColor(cgColor(from: annotation.color))
            cg.fillPath()
            cg.restoreGState()
        } else {
            withShadow(cg: cg, blur: max(3, 4.5 * zoom), offsetY: -max(1, 1.5 * zoom), opacity: 0.16) {
                cg.addPath(circle)
                cg.setFillColor(cgColor(from: annotation.color))
                cg.fillPath()
            }
        }

        let label = "\(annotation.counterNumber)"
        let font = NSFont.monospacedDigitSystemFont(ofSize: max(10, side * 0.54), weight: .bold)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: cgColor(from: isLight ? darkInkColor : lightInkColor)
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: label, attributes: attrs))
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let width = CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
        cg.saveGState()
        cg.textMatrix = .identity
        cg.textPosition = CGPoint(
            x: circleRect.midX - width * 0.5,
            y: circleRect.midY - (ascent - descent) * 0.5
        )
        CTLineDraw(line, cg)
        cg.restoreGState()
    }

    private struct HighlighterBucketKey: Hashable {
        let isDarkSurface: Bool
        let r: Int
        let g: Int
        let b: Int
    }

    private static func drawHighlighters(
        _ highlighters: [Annotation],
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

        for annotation in highlighters {
            let sampleDocBounds = annotation.visualBounds.offsetBy(dx: -padding, dy: -padding)
            let normRect = CGRect(
                x: max(0, min(1, sampleDocBounds.minX / max(1, baseSize.width))),
                y: max(0, min(1, sampleDocBounds.minY / max(1, baseSize.height))),
                width: max(0.005, min(1, sampleDocBounds.width / max(1, baseSize.width))),
                height: max(0.005, min(1, sampleDocBounds.height / max(1, baseSize.height)))
            )
            let isDarkSurface = isHighlighterRegionDark(image: document.image, normalizedRect: normRect)
            if isDarkSurface && !layers.contains(.darkHighlighters) { continue }
            if !isDarkSurface && !layers.contains(.lightHighlighters) { continue }

            guard let clipPath = highlighterClipPath(for: annotation, canvasRect: canvasRect, zoom: zoom) else {
                continue
            }
            let key = HighlighterBucketKey(
                isDarkSurface: isDarkSurface,
                r: Int((annotation.color.red * 255.0).rounded()),
                g: Int((annotation.color.green * 255.0).rounded()),
                b: Int((annotation.color.blue * 255.0).rounded())
            )
            if bucketPaths[key] == nil {
                bucketOrder.append(key)
                bucketPaths[key] = [clipPath]
                bucketColors[key] = cgColor(from: annotation.color).copy(alpha: 1.0) ?? cgColor(from: annotation.color)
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
                cg.setBlendMode(key.isDarkSurface ? .screen : .multiply)
            }
            cg.setAlpha(key.isDarkSurface ? 0.32 : 0.78)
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

    private static func highlighterClipPath(
        for annotation: Annotation,
        canvasRect: CGRect,
        zoom: Double
    ) -> CGPath? {
        let clipPath: CGPath
        if !annotation.highlightRects.isEmpty {
            let viewRects = annotation.highlightRects.map { appRect($0, canvasRect: canvasRect, zoom: zoom) }
            let cornerRadius = max(2.5, min(5.0, 4.0 * zoom))
            clipPath = SelectionContourBuilder.buildPath(rects: viewRects, cornerRadius: cornerRadius)
        } else {
            let allStrokes = ([annotation.points] + annotation.extraStrokes).filter { !$0.isEmpty }
            guard !allStrokes.isEmpty else { return nil }
            let stroked = CGMutablePath()
            for stroke in allStrokes {
                if stroke.count == 1 {
                    let p0 = appPoint(stroke[0], canvasRect: canvasRect, zoom: zoom)
                    let radius = max(1.0, annotation.lineWidth * zoom * 0.5)
                    stroked.addEllipse(in: CGRect(x: p0.x - radius, y: p0.y - radius, width: radius * 2, height: radius * 2))
                    continue
                }
                let raw = CGMutablePath()
                switch annotation.freehandStyle {
                case .crispPolyline:
                    let p0 = appPoint(stroke[0], canvasRect: canvasRect, zoom: zoom)
                    raw.move(to: p0)
                    for pt in stroke.dropFirst() {
                        raw.addLine(to: appPoint(pt, canvasRect: canvasRect, zoom: zoom))
                    }
                case .smooth:
                    let viewPts = stroke.map { appPoint($0, canvasRect: canvasRect, zoom: zoom) }
                    appendSmoothQuadraticBezier(viewPts, to: raw)
                }
                let outline = raw.copy(
                    strokingWithWidth: max(1.0, annotation.lineWidth * zoom),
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

    private static func isHighlighterRegionDark(image: CGImage, normalizedRect: CGRect) -> Bool {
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

    private static func drawCrispFilledAnnotation(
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
                cg.setStrokeColor(cgColor(from: halo.strokeColor))
                cg.strokePath()
            }
            cg.saveGState()
            cg.addPath(path)
            cg.setFillColor(cgColor(from: color))
            cg.fillPath()
            cg.restoreGState()
        } else {
            withElevationShadow(cg: cg, zoom: zoom) {
                cg.addPath(path)
                cg.setFillColor(cgColor(from: color))
                cg.fillPath()
            }
        }
    }

    private static func drawCrispStrokedAnnotation(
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
                cg.setStrokeColor(cgColor(from: halo.strokeColor))
                cg.strokePath()
            }
            cg.saveGState()
            cg.addPath(path)
            cg.setLineWidth(lineWidth)
            cg.setLineCap(lineCap)
            cg.setLineJoin(lineJoin)
            cg.setStrokeColor(cgColor(from: color))
            cg.strokePath()
            cg.restoreGState()
        } else if useElevationShadow {
            let strokeDraw = {
                cg.addPath(path)
                cg.setLineWidth(lineWidth)
                cg.setLineCap(lineCap)
                cg.setLineJoin(lineJoin)
                cg.setStrokeColor(cgColor(from: color))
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
                cg.setStrokeColor(cgColor(from: color))
                cg.strokePath()
            }
        }
    }

    /// True 2-pass CleanShot X elevation shadow for filled shapes (soft ambient + crisp contact).
    private static func withElevationShadow(cg: CGContext, zoom: Double, _ draw: () -> Void) {
        withShadow(cg: cg, blur: max(5.0, 7.0 * zoom), offsetY: -max(1.5, 2.5 * zoom), opacity: 0.11, draw)
        withShadow(cg: cg, blur: max(1.5, 2.0 * zoom), offsetY: -max(0.5, 0.8 * zoom), opacity: 0.12, draw)
    }

    /// Builds a smooth continuous-curvature (squircle) rounded rectangle path.
    private static func continuousRoundedRectPath(_ rect: CGRect, radius rawRadius: CGFloat) -> CGPath {
        let maxR = min(rect.width, rect.height) * 0.5
        let r = min(maxR, max(0, rawRadius))
        guard r > 0.5 else { return CGPath(rect: rect, transform: nil) }
        // Pull tangent slightly further along edges for smooth optical curvature continuity.
        let p = min(maxR, r * 1.28)
        let c1 = p * 0.42
        let c2 = r * 0.44
        let minX = rect.minX, maxX = rect.maxX, minY = rect.minY, maxY = rect.maxY
        let path = CGMutablePath()
        path.move(to: CGPoint(x: minX + p, y: minY))
        path.addLine(to: CGPoint(x: maxX - p, y: minY))
        path.addCurve(
            to: CGPoint(x: maxX, y: minY + p),
            control1: CGPoint(x: maxX - c1, y: minY),
            control2: CGPoint(x: maxX, y: minY + c2)
        )
        path.addLine(to: CGPoint(x: maxX, y: maxY - p))
        path.addCurve(
            to: CGPoint(x: maxX - p, y: maxY),
            control1: CGPoint(x: maxX, y: maxY - c1),
            control2: CGPoint(x: maxX - c2, y: maxY)
        )
        path.addLine(to: CGPoint(x: minX + p, y: maxY))
        path.addCurve(
            to: CGPoint(x: minX, y: maxY - p),
            control1: CGPoint(x: minX + c1, y: maxY),
            control2: CGPoint(x: minX, y: maxY - c2)
        )
        path.addLine(to: CGPoint(x: minX, y: minY + p))
        path.addCurve(
            to: CGPoint(x: minX + p, y: minY),
            control1: CGPoint(x: minX, y: minY + c1),
            control2: CGPoint(x: minX + c2, y: minY)
        )
        path.closeSubpath()
        return path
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
        let style = annotation.blurStyle
        let cacheNonce: UInt64 = style == .syntheticMosaic ? annotation.redactionNonce : 0
        guard let outputImage = SharedRenderResources.cachedBlurImage(
            for: document.image,
            fingerprint: imageFingerprint,
            pixelRect: pixelRect,
            scale: scale,
            intensity: clampedIntensity,
            blurStyle: style,
            redactionNonce: cacheNonce,
            produce: {
                switch style {
                case .solidMask:
                    makeSolidMaskRedactionImage(for: document.image, pixelRect: pixelRect)
                case .syntheticMosaic:
                    makeSyntheticMosaicRedactionImage(
                        for: document.image,
                        pixelRect: pixelRect,
                        scale: scale,
                        intensity: clampedIntensity,
                        nonce: annotation.redactionNonce
                    )
                case .aestheticBlur:
                    makeIrreversibleBlurImage(for: document.image, pixelRect: pixelRect, scale: scale, intensity: clampedIntensity)
                }
            }
        ) else { return nil }
        return (pixelRect, outputImage)
    }

    /// Reads ONLY pixels strictly outside `[floor(minX)-1, ceil(maxX)+1) × [floor(minY)-1, ceil(maxY)+1)`.
    /// Never crops or samples any interior pixel of the redacted region.
    private static func sampleExteriorBorderColor(
        from image: CGImage,
        excluding pixelRect: CGRect
    ) -> (r: Double, g: Double, b: Double, luminance: Double) {
        let imgW = image.width
        let imgH = image.height
        let guardMinX = Int(floor(pixelRect.minX)) - 1
        let guardMinY = Int(floor(pixelRect.minY)) - 1
        let guardMaxX = Int(ceil(pixelRect.maxX)) + 1
        let guardMaxY = Int(ceil(pixelRect.maxY)) + 1

        func isStrictlyExterior(_ px: Int, _ py: Int) -> Bool {
            guard px >= 0, px < imgW, py >= 0, py < imgH else { return false }
            let insideGuard = px >= guardMinX && px < guardMaxX && py >= guardMinY && py < guardMaxY
            return !insideGuard
        }

        let startX = max(0, min(imgW - 1, Int(floor(pixelRect.minX))))
        let endX = max(startX, min(imgW - 1, Int(ceil(pixelRect.maxX)) - 1))
        let startY = max(0, min(imgH - 1, Int(floor(pixelRect.minY))))
        let endY = max(startY, min(imgH - 1, Int(ceil(pixelRect.maxY)) - 1))

        let horizontalSteps = 6
        let verticalSteps = 6
        var coords: [(Int, Int)] = []
        coords.reserveCapacity(48)

        for i in 0..<horizontalSteps {
            let t = Double(i) / Double(horizontalSteps - 1)
            let px = Int((Double(startX) + t * Double(endX - startX)).rounded())
            for offset in [2, 4] {
                let topY = Int(floor(pixelRect.minY)) - offset
                let botY = Int(ceil(pixelRect.maxY)) - 1 + offset
                if isStrictlyExterior(px, topY) { coords.append((px, topY)) }
                if isStrictlyExterior(px, botY) { coords.append((px, botY)) }
            }
        }
        for i in 0..<verticalSteps {
            let t = Double(i) / Double(verticalSteps - 1)
            let py = Int((Double(startY) + t * Double(endY - startY)).rounded())
            for offset in [2, 4] {
                let leftX = Int(floor(pixelRect.minX)) - offset
                let rightX = Int(ceil(pixelRect.maxX)) - 1 + offset
                if isStrictlyExterior(leftX, py) { coords.append((leftX, py)) }
                if isStrictlyExterior(rightX, py) { coords.append((rightX, py)) }
            }
        }

        var reds: [Double] = []
        var greens: [Double] = []
        var blues: [Double] = []
        reds.reserveCapacity(coords.count)
        greens.reserveCapacity(coords.count)
        blues.reserveCapacity(coords.count)

        for (px, py) in coords where isStrictlyExterior(px, py) {
            if let sample = PixelColorSampler.sample(from: image, pixelX: px, pixelY: py) {
                reds.append(Double(sample.red) / 255.0)
                greens.append(Double(sample.green) / 255.0)
                blues.append(Double(sample.blue) / 255.0)
            }
        }

        guard !reds.isEmpty else {
            return (r: 0.16, g: 0.17, b: 0.20, luminance: 0.024)
        }
        func median(_ values: inout [Double]) -> Double {
            values.sort()
            let mid = values.count / 2
            return values.count.isMultiple(of: 2) ? (values[mid - 1] + values[mid]) * 0.5 : values[mid]
        }
        let mr = median(&reds)
        let mg = median(&greens)
        let mb = median(&blues)
        let lum = PixelColorSampler.relativeLuminance(red: mr, green: mg, blue: mb)
        return (r: mr, g: mg, b: mb, luminance: lum)
    }

    private struct ExteriorEdgeColors {
        let top: (r: Double, g: Double, b: Double)
        let bottom: (r: Double, g: Double, b: Double)
        let left: (r: Double, g: Double, b: Double)
        let right: (r: Double, g: Double, b: Double)
        let median: (r: Double, g: Double, b: Double)
        let luminance: Double
    }

    private static func sampleExteriorEdgeColors(
        from image: CGImage,
        excluding pixelRect: CGRect
    ) -> ExteriorEdgeColors {
        let imgW = image.width
        let imgH = image.height
        let guardMinX = Int(floor(pixelRect.minX)) - 1
        let guardMinY = Int(floor(pixelRect.minY)) - 1
        let guardMaxX = Int(ceil(pixelRect.maxX)) + 1
        let guardMaxY = Int(ceil(pixelRect.maxY)) + 1

        func isStrictlyExterior(_ px: Int, _ py: Int) -> Bool {
            guard px >= 0, px < imgW, py >= 0, py < imgH else { return false }
            let insideGuard = px >= guardMinX && px < guardMaxX && py >= guardMinY && py < guardMaxY
            return !insideGuard
        }

        let startX = max(0, min(imgW - 1, Int(floor(pixelRect.minX))))
        let endX = max(startX, min(imgW - 1, Int(ceil(pixelRect.maxX)) - 1))
        let startY = max(0, min(imgH - 1, Int(floor(pixelRect.minY))))
        let endY = max(startY, min(imgH - 1, Int(ceil(pixelRect.maxY)) - 1))

        func samplePoints(_ coords: [(Int, Int)]) -> [(r: Double, g: Double, b: Double)] {
            var result: [(r: Double, g: Double, b: Double)] = []
            result.reserveCapacity(coords.count)
            for (px, py) in coords where isStrictlyExterior(px, py) {
                if let sample = PixelColorSampler.sample(from: image, pixelX: px, pixelY: py) {
                    result.append((Double(sample.red) / 255.0, Double(sample.green) / 255.0, Double(sample.blue) / 255.0))
                }
            }
            return result
        }

        func medianColor(_ list: [(r: Double, g: Double, b: Double)]) -> (r: Double, g: Double, b: Double)? {
            guard !list.isEmpty else { return nil }
            func med(_ values: inout [Double]) -> Double {
                values.sort()
                let mid = values.count / 2
                return values.count.isMultiple(of: 2) ? (values[mid - 1] + values[mid]) * 0.5 : values[mid]
            }
            var rs = list.map(\.r)
            var gs = list.map(\.g)
            var bs = list.map(\.b)
            return (med(&rs), med(&gs), med(&bs))
        }

        let horizontalSteps = 6
        let verticalSteps = 6
        var topCoords: [(Int, Int)] = []
        var botCoords: [(Int, Int)] = []
        var leftCoords: [(Int, Int)] = []
        var rightCoords: [(Int, Int)] = []
        topCoords.reserveCapacity(horizontalSteps * 2)
        botCoords.reserveCapacity(horizontalSteps * 2)
        leftCoords.reserveCapacity(verticalSteps * 2)
        rightCoords.reserveCapacity(verticalSteps * 2)

        for i in 0..<horizontalSteps {
            let t = Double(i) / Double(horizontalSteps - 1)
            let px = Int((Double(startX) + t * Double(endX - startX)).rounded())
            for offset in [2, 4] {
                topCoords.append((px, Int(floor(pixelRect.minY)) - offset))
                botCoords.append((px, Int(ceil(pixelRect.maxY)) - 1 + offset))
            }
        }
        for i in 0..<verticalSteps {
            let t = Double(i) / Double(verticalSteps - 1)
            let py = Int((Double(startY) + t * Double(endY - startY)).rounded())
            for offset in [2, 4] {
                leftCoords.append((Int(floor(pixelRect.minX)) - offset, py))
                rightCoords.append((Int(ceil(pixelRect.maxX)) - 1 + offset, py))
            }
        }

        let topSamples = samplePoints(topCoords)
        let botSamples = samplePoints(botCoords)
        let leftSamples = samplePoints(leftCoords)
        let rightSamples = samplePoints(rightCoords)
        let allSamples = topSamples + botSamples + leftSamples + rightSamples
        let fallback = (r: 0.16, g: 0.17, b: 0.20)
        let med = medianColor(allSamples) ?? fallback
        let lum = PixelColorSampler.relativeLuminance(red: med.r, green: med.g, blue: med.b)
        return ExteriorEdgeColors(
            top: medianColor(topSamples) ?? med,
            bottom: medianColor(botSamples) ?? med,
            left: medianColor(leftSamples) ?? med,
            right: medianColor(rightSamples) ?? med,
            median: med,
            luminance: lum
        )
    }

    private static func redactionBaseMatteColor(
        exterior: (r: Double, g: Double, b: Double, luminance: Double)
    ) -> (r: Double, g: Double, b: Double) {
        if exterior.luminance >= 0.45 {
            return (
                r: 0.82 * 0.11 + 0.18 * exterior.r,
                g: 0.82 * 0.12 + 0.18 * exterior.g,
                b: 0.82 * 0.14 + 0.18 * exterior.b
            )
        }
        return (
            r: 0.80 * 0.24 + 0.20 * exterior.r,
            g: 0.80 * 0.25 + 0.20 * exterior.g,
            b: 0.80 * 0.29 + 0.20 * exterior.b
        )
    }

    private static func makeSolidMaskRedactionImage(for image: CGImage, pixelRect: CGRect) -> CGImage? {
        let outW = max(1, Int(pixelRect.width.rounded()))
        let outH = max(1, Int(pixelRect.height.rounded()))
        let exterior = sampleExteriorBorderColor(from: image, excluding: pixelRect)
        let base = redactionBaseMatteColor(exterior: exterior)
        let colorSpace = resolvedOutputColorSpace(for: image)
        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: outW * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.setFillColor(red: base.r, green: base.g, blue: base.b, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: outW, height: outH))
        return ctx.makeImage()
    }

    private static func makeSyntheticMosaicRedactionImage(
        for image: CGImage,
        pixelRect: CGRect,
        scale: Double,
        intensity: Double,
        nonce: UInt64
    ) -> CGImage? {
        let outW = max(1, Int(pixelRect.width.rounded()))
        let outH = max(1, Int(pixelRect.height.rounded()))
        let edges = sampleExteriorEdgeColors(from: image, excluding: pixelRect)
        let isLightSurface = edges.luminance >= 0.45
        let clampedIntensity = min(2.5, max(0.25, intensity))
        let t = min(1.0, max(0.0, (clampedIntensity - 0.25) / 1.95))
        let tilePx = max(6, Int(((6.0 + 12.0 * t) * max(1.0, scale)).rounded()))
        let colorSpace = resolvedOutputColorSpace(for: image)
        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: outW * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        func hashUnit(_ seed: UInt64, _ x: Int, _ y: Int) -> Double {
            var z = seed
                ^ (UInt64(x) &* 0x9E3779B97F4A7C15)
                ^ (UInt64(y) &* 0xBF58476D1CE4E5B9)
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            z = z ^ (z >> 31)
            return Double(z & 0xFFFF) / 65535.0 - 0.5
        }

        // Paint entire backing rect with smooth exterior background so even rounded corners leak 0 bytes.
        ctx.setFillColor(red: edges.median.r, green: edges.median.g, blue: edges.median.b, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: outW, height: outH))

        let fullRect = CGRect(x: 0, y: 0, width: outW, height: outH)
        let cr = min(4.0 * max(1.0, scale), min(Double(outW), Double(outH)) * 0.25)
        let clipPath = CGPath(roundedRect: fullRect, cornerWidth: cr, cornerHeight: cr, transform: nil)
        ctx.saveGState()
        ctx.addPath(clipPath)
        ctx.clip()

        let seed = nonce == 0 ? 1 : nonce
        let tilesX = (outW + tilePx - 1) / tilePx
        let tilesY = (outH + tilePx - 1) / tilePx
        // Refined CleanShot X-style contextual monochromatic mosaic (never harsh charcoal or RGB snow).
        let targetNeutral: Double = isLightSurface ? 0.90 : 0.23
        let exteriorBlend: Double = 0.55

        for ty in 0..<tilesY {
            let py = ty * tilePx
            let ph = min(tilePx, outH - py)
            let v = tilesY > 1 ? Double(ty) / Double(tilesY - 1) : 0.5
            for tx in 0..<tilesX {
                let px = tx * tilePx
                let pw = min(tilePx, outW - px)
                let u = tilesX > 1 ? Double(tx) / Double(tilesX - 1) : 0.5
                // Bilinear blend from strictly exterior edges (CGContext Y=0 is bottom).
                let hR = edges.left.r * (1.0 - u) + edges.right.r * u
                let hG = edges.left.g * (1.0 - u) + edges.right.g * u
                let hB = edges.left.b * (1.0 - u) + edges.right.b * u
                let vR = edges.bottom.r * (1.0 - v) + edges.top.r * v
                let vG = edges.bottom.g * (1.0 - v) + edges.top.g * v
                let vB = edges.bottom.b * (1.0 - v) + edges.top.b * v
                let extR = (hR + vR) * 0.5
                let extG = (hG + vG) * 0.5
                let extB = (hB + vB) * 0.5

                let baseR = extR * exteriorBlend + targetNeutral * (1.0 - exteriorBlend)
                let baseG = extG * exteriorBlend + targetNeutral * (1.0 - exteriorBlend)
                let baseB = extB * exteriorBlend + targetNeutral * (1.0 - exteriorBlend)

                // Coherent monochromatic luminance variation (70% fine + 30% coarse 2x2 neighborhood).
                let fine = hashUnit(seed, tx, ty)
                let coarse = hashUnit(seed ^ 0x517CC1B727220A95, tx / 2, ty / 2)
                let jitter = (fine * 0.70 + coarse * 0.30) * 0.11

                let r = min(1.0, max(0.0, baseR + jitter))
                let g = min(1.0, max(0.0, baseG + jitter))
                let b = min(1.0, max(0.0, baseB + jitter))
                ctx.setFillColor(red: r, green: g, blue: b, alpha: 1.0)
                ctx.fill(CGRect(x: px, y: py, width: pw, height: ph))
            }
        }
        ctx.restoreGState()

        // Hairline inner contour for crisp integration on light and dark surfaces.
        let lineW = max(0.5, 0.5 * max(1.0, scale))
        let insetRect = fullRect.insetBy(dx: lineW * 0.5, dy: lineW * 0.5)
        if insetRect.width > 2, insetRect.height > 2 {
            let innerCR = max(0, cr - lineW * 0.5)
            ctx.saveGState()
            ctx.addPath(CGPath(roundedRect: insetRect, cornerWidth: innerCR, cornerHeight: innerCR, transform: nil))
            ctx.setStrokeColor(
                isLightSurface
                    ? CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.06)
                    : CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.08)
            )
            ctx.setLineWidth(lineW)
            ctx.strokePath()
            ctx.restoreGState()
        }
        return ctx.makeImage()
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
        let colorSpace = (image.colorSpace?.model == .rgb ? image.colorSpace : nil)
            ?? CGColorSpace(name: CGColorSpace.sRGB)
            ?? CGColorSpaceCreateDeviceRGB()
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
        return SharedRenderResources.createCGImage(blurred, from: targetExtent)
    }

    private static func drawBlur(
        _ annotation: Annotation,
        document: AnnotationDocument,
        imageFingerprint: CGImageContentFingerprint? = nil,
        canvasRect: CGRect,
        cg: CGContext,
        zoom: Double
    ) {
        let padding = document.backdrop?.padding ?? 0
        let scale = document.scale
        guard let (pixelRect, outputImage) = blurPixelRectAndImage(for: annotation, document: document, imageFingerprint: imageFingerprint) else { return }
        let drawRect = CGRect(x: pixelRect.minX / scale + padding, y: pixelRect.minY / scale + padding, width: pixelRect.width / scale, height: pixelRect.height / scale)
        drawCGImage(outputImage, in: appRect(drawRect, canvasRect: canvasRect, zoom: zoom), cg: cg)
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
        canvasRect: CGRect,
        cg: CGContext,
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
        let lensPath: CGPath = annotation.effectShape == .oval
            ? CGPath(ellipseIn: rect, transform: nil)
            : CGPath(roundedRect: rect, cornerWidth: cr, cornerHeight: cr, transform: nil)

        let shadowInset = max(0.75, 0.75 * zoom)
        let shadowRect = rect.insetBy(dx: shadowInset, dy: shadowInset)
        let shadowRadius = max(0, cr - shadowInset)
        let shadowPath: CGPath = annotation.effectShape == .oval
            ? CGPath(ellipseIn: shadowRect, transform: nil)
            : CGPath(roundedRect: shadowRect, cornerWidth: shadowRadius, cornerHeight: shadowRadius, transform: nil)

        withShadow(cg: cg, blur: max(6, 16.0 * zoom), offsetY: -4.0 * zoom, opacity: 0.20) {
            cg.addPath(shadowPath)
            cg.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
            cg.fillPath()
        }
        withShadow(cg: cg, blur: max(2, 3.5 * zoom), offsetY: -1.0 * zoom, opacity: 0.24) {
            cg.addPath(shadowPath)
            cg.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
            cg.fillPath()
        }

        cg.saveGState()
        cg.addPath(lensPath)
        cg.clip()

        let magWidth = document.baseCanvasSize.width * zoom * m
        let magHeight = document.baseCanvasSize.height * zoom * m
        let imgX = rect.midX - baseCenter.x * zoom * m
        let imgY = rect.midY - (document.baseCanvasSize.height - baseCenter.y) * zoom * m
        let magRect = CGRect(x: imgX, y: imgY, width: magWidth, height: magHeight)
        if !magRect.contains(rect) {
            cg.setFillColor(CGColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 0.15))
            cg.fill(rect)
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
                let cs = resolvedOutputColorSpace(for: document.image)
                let pw = Int(cropPixelRect.width)
                let ph = Int(cropPixelRect.height)
                if let ctx = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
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
                        if let cgUpscaled = SharedRenderResources.createCGImage(upscaled, from: upscaled.extent) {
                            patchImage = cgUpscaled
                        }
                    }
                }
            }

            let drawLeft = rect.midX + (cropPixelRect.minX / scale - baseCenter.x) * zoom * m
            let drawBottom = rect.midY + (baseCenter.y - cropPixelRect.maxY / scale) * zoom * m
            let drawRect = CGRect(x: drawLeft, y: drawBottom, width: (cropPixelRect.width / scale) * zoom * m, height: (cropPixelRect.height / scale) * zoom * m)
            drawCGImage(patchImage, in: drawRect, cg: cg)
        }

        let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let glossColors: [CGColor] = [
            CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.20),
            CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.04),
            CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.0),
            CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.0),
            CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.07)
        ]
        if let gloss = CGGradient(colorsSpace: srgbSpace, colors: glossColors as CFArray, locations: [0.0, 0.28, 0.44, 0.88, 1.0]) {
            let radians = -55.0 * .pi / 180.0
            let dx = cos(radians) * rect.width * 0.5
            let dy = sin(radians) * rect.height * 0.5
            let center = CGPoint(x: rect.midX, y: rect.midY)
            cg.drawLinearGradient(
                gloss,
                start: CGPoint(x: center.x - dx, y: center.y - dy),
                end: CGPoint(x: center.x + dx, y: center.y + dy),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }

        cg.addPath(lensPath)
        cg.setStrokeColor(CGColor(srgbRed: 0.85, green: 0.85, blue: 0.85, alpha: 0.24))
        cg.setLineWidth(max(1.0, 1.25 * zoom))
        cg.strokePath()
        cg.restoreGState()

        cg.saveGState()
        cg.addPath(lensPath)
        cg.setStrokeColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.20))
        cg.setLineWidth(max(0.5, 0.65 * zoom))
        cg.strokePath()
        cg.restoreGState()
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
        _ path: CGPath,
        color: RGBAColor,
        cg: CGContext,
        zoom: Double,
        lineJoin: CGLineJoin = .round
    ) {
        let halo = contrastHaloStyle(for: color, zoom: zoom)
        if halo.strokeWidth > 0 {
            withShadow(cg: cg, blur: halo.shadowBlur, offsetY: halo.shadowOffsetY, opacity: halo.shadowOpacity) {
                cg.addPath(path)
                cg.setLineWidth(halo.strokeWidth * 2.0)
                cg.setLineJoin(lineJoin)
                cg.setLineCap(.round)
                cg.setMiterLimit(2.5)
                cg.setStrokeColor(cgColor(from: halo.strokeColor))
                cg.strokePath()
            }
            cg.saveGState()
            cg.addPath(path)
            cg.setFillColor(cgColor(from: color))
            cg.fillPath()
            cg.restoreGState()
        } else {
            withDualShadow(cg: cg, zoom: zoom) {
                cg.addPath(path)
                cg.setFillColor(cgColor(from: color))
                cg.fillPath()
            }
        }
    }

    private static func drawStrokedWithContrastHalo(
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
                cg.setStrokeColor(cgColor(from: halo.strokeColor))
                cg.strokePath()
            }
            cg.saveGState()
            cg.addPath(path)
            cg.setLineWidth(lineWidth)
            cg.setLineCap(lineCap)
            cg.setLineJoin(lineJoin)
            cg.setStrokeColor(cgColor(from: color))
            cg.strokePath()
            cg.restoreGState()
        } else {
            withDualShadow(cg: cg, zoom: zoom) {
                cg.addPath(path)
                cg.setLineWidth(lineWidth)
                cg.setLineCap(lineCap)
                cg.setLineJoin(lineJoin)
                cg.setStrokeColor(cgColor(from: color))
                cg.strokePath()
            }
        }
    }

    private static func withDualShadow(cg: CGContext, zoom: Double, _ draw: () -> Void) {
        withShadow(cg: cg, blur: max(6.0, 10.0 * zoom), offsetY: -max(2.0, 3.0 * zoom), opacity: 0.14) {
            withShadow(cg: cg, blur: max(2.0, 2.5 * zoom), offsetY: -max(0.75, 1.0 * zoom), opacity: 0.16, draw)
        }
    }

    private static func withShadow(cg: CGContext, blur: CGFloat, offsetY: CGFloat, opacity: CGFloat, _ draw: () -> Void) {
        cg.saveGState()
        cg.setShadow(
            offset: CGSize(width: 0, height: offsetY),
            blur: blur,
            color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: opacity)
        )
        draw()
        cg.restoreGState()
    }

    private static func drawCGImage(_ image: CGImage, in rect: CGRect, cg: CGContext, visibleRect: CGRect? = nil) {
        if image.height > metalTextureSafeLimit || (visibleRect != nil && image.height > verticalTileHeight) {
            let totalH = Double(image.height)
            let imageFingerprint = CGImageContentFingerprint.forSession(image)
            cg.saveGState()
            cg.interpolationQuality = .high
            for range in verticalTileRanges(forHeight: image.height) {
                let tileH = range.count
                // CGImage is top-down while CGContext rect is Y-up
                let fracTop = Double(range.lowerBound) / totalH
                let fracHeight = Double(tileH) / totalH
                let tileRect = CGRect(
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
        cg.saveGState()
        cg.interpolationQuality = .high
        cg.draw(image, in: rect)
        cg.restoreGState()
    }

    private static func cgColor(from c: RGBAColor) -> CGColor {
        CGColor(srgbRed: c.red, green: c.green, blue: c.blue, alpha: c.alpha)
    }

    private static func appPoint(_ pt: CGPoint, canvasRect: CGRect, zoom: Double) -> CGPoint {
        CGPoint(x: canvasRect.minX + pt.x * zoom, y: canvasRect.minY + canvasRect.height - pt.y * zoom)
    }

    private static func appRect(_ r: CGRect, canvasRect: CGRect, zoom: Double) -> CGRect {
        CGRect(x: canvasRect.minX + r.minX * zoom, y: canvasRect.minY + canvasRect.height - r.maxY * zoom, width: r.width * zoom, height: r.height * zoom)
    }
}
