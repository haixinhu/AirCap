import AppKit
import CoreFoundationKit
import CoreImage
import Foundation
import ImageProcessingKit

public enum AnnotationRenderError: LocalizedError {
    case renderingFailed
    public var errorDescription: String? { "无法合成编辑后的图片" }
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
    static let appKitRenderLock = NSRecursiveLock()

    public static let metalTextureSafeLimit = 16_384
    public static let verticalTileHeight = 4_096
    public static let darkInkColor = AnnotationRenderStyle.darkInkColor
    public static let lightInkColor = AnnotationRenderStyle.lightInkColor

    public static func relativeLuminance(of color: RGBAColor) -> Double {
        AnnotationRenderStyle.relativeLuminance(of: color)
    }

    public static func contrastRatio(between a: RGBAColor, and b: RGBAColor) -> Double {
        AnnotationRenderStyle.contrastRatio(between: a, and: b)
    }

    public static func prefersDarkForeground(on background: RGBAColor) -> Bool {
        AnnotationRenderStyle.prefersDarkForeground(on: background)
    }

    /// Saturated editorial ink rule for counters & text pills:
    /// white digits/text stay crisp on red, pink, orange, green, blue, purple;
    /// dark ink is used only on bright yellow/white surfaces (luminance > 0.48).
    public static func prefersDarkBadgeInk(on background: RGBAColor) -> Bool {
        AnnotationRenderStyle.prefersDarkBadgeInk(on: background)
    }

    public static func contrastHaloStyle(for color: RGBAColor, zoom: Double, textSize: Double? = nil) -> ContrastHaloStyle {
        AnnotationRenderStyle.contrastHaloStyle(for: color, zoom: zoom, textSize: textSize)
    }

    public static func wrappedTextHeight(text: String, textSize: Double, constrainedWidth: Double) -> Double {
        AnnotationVectorRenderer.wrappedTextHeight(text: text, textSize: textSize, constrainedWidth: constrainedWidth)
    }

    public static func fittedTextBounds(text: String, textSize: Double, origin: CGPoint, maxWidth: Double = 600) -> CGRect {
        AnnotationVectorRenderer.fittedTextBounds(text: text, textSize: textSize, origin: origin, maxWidth: maxWidth)
    }

    public static var blurCacheEntryCount: Int { SharedRenderResources.blurEntryCount }
    public static var tileCacheEntryCount: Int { SharedRenderResources.tileEntryCount }

    public static func resolvedOutputColorSpace(for image: CGImage) -> CGColorSpace {
        BitmapContextFactory.resolvedSDRColorSpace(for: image)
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
            if document.annotations.isEmpty,
               let backdrop = document.backdrop,
               let direct = BackdropRenderer.renderedImage(
                   image: document.image,
                   logicalSize: document.baseCanvasSize,
                   config: backdrop,
                   pixelWidth: pixelW,
                   pixelHeight: pixelH,
                   zoom: document.scale
               ) {
                return direct
            }
            let precision = BitmapContextFactory.resolvedPrecision(for: document.image)
            let outSpace = precision == .hdrFloat16
                ? BitmapContextFactory.extendedLinearDisplayP3
                : resolvedOutputColorSpace(for: document.image)
            let headroom: Float? = (precision == .hdrFloat16 && document.image.contentHeadroom > 1.001)
                ? document.image.contentHeadroom
                : nil
            if let fast = renderDirectCopyFastPath(
                document: document,
                pixelW: pixelW,
                pixelH: pixelH,
                precision: precision,
                outSpace: outSpace,
                headroom: headroom
            ) {
                return fast
            }
            guard let cg = BitmapContextFactory.makeContext(
                width: pixelW,
                height: pixelH,
                precision: precision,
                colorSpace: outSpace
            ) else { return nil }
            cg.interpolationQuality = .high
            draw(
                document: document,
                in: CGRect(x: 0, y: 0, width: pixelW, height: pixelH),
                cg: cg,
                zoom: document.scale,
                selectedID: nil
            )
            return BitmapContextFactory.makeCGImage(from: cg, headroom: headroom)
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

        let useTypedDispatch = ArchitectureFlags.typedAnnotationEnabled

        cg.saveGState()
        cg.addPath(clipPath)
        cg.clip()
        let needsImageFingerprint = layers.contains(.blurs) && !plan.activeBlurs.isEmpty
        let imageFingerprint = needsImageFingerprint ? CGImageContentFingerprint.forSession(document.image) : nil

        // Z = 0: Pixel redactions (.blur)
        if layers.contains(.blurs) {
            for blurAnnotation in plan.visibleBlurs {
                if useTypedDispatch {
                    if case .blur(let style, let nonce) = blurAnnotation.payload {
                        AnnotationBlurRedactionRenderer.drawBlur(
                            bounds: blurAnnotation.bounds,
                            style: style,
                            redactionNonce: nonce,
                            document: document,
                            imageFingerprint: imageFingerprint,
                            canvasRect: rect,
                            cg: cg,
                            zoom: zoom
                        )
                    }
                } else {
                    AnnotationBlurRedactionRenderer.drawBlurLegacy(
                        blurAnnotation,
                        document: document,
                        imageFingerprint: imageFingerprint,
                        canvasRect: rect,
                        cg: cg,
                        zoom: zoom
                    )
                }
            }
        }

        // Z = 1: Merged union spotlight dimming veil (cutout union across all spotlights)
        if layers.contains(.spotlights) && !plan.spotlights.isEmpty {
            if useTypedDispatch {
                AnnotationSpotlightRenderer.drawSpotlightVeil(
                    plan.spotlights,
                    canvasRect: rect,
                    visibleRect: visibleRect,
                    cg: cg,
                    zoom: zoom
                )
            } else {
                AnnotationSpotlightRenderer.drawSpotlightVeilLegacy(
                    plan.spotlights,
                    canvasRect: rect,
                    visibleRect: visibleRect,
                    cg: cg,
                    zoom: zoom
                )
            }
        }

        // Z = 2a: Text highlighters (bucketed by surface polarity & color for idempotent same-color compositing)
        if layers.contains(.lightHighlighters) || layers.contains(.darkHighlighters) {
            if useTypedDispatch {
                AnnotationHighlighterRenderer.drawHighlighters(
                    plan.highlighters,
                    document: document,
                    canvasRect: rect,
                    cg: cg,
                    zoom: zoom,
                    layers: layers,
                    rawHighlighterFill: rawHighlighterFill
                )
            } else {
                AnnotationHighlighterRenderer.drawHighlightersLegacy(
                    plan.highlighters,
                    document: document,
                    canvasRect: rect,
                    cg: cg,
                    zoom: zoom,
                    layers: layers,
                    rawHighlighterFill: rawHighlighterFill
                )
            }
        }

        if layers.contains(.foreground) {
            for annotation in plan.baseAnnotations + plan.callouts + plan.privileged {
                draw(
                    annotation,
                    document: document,
                    activeBlurs: plan.activeBlurs,
                    imageFingerprint: imageFingerprint,
                    canvasRect: rect,
                    cg: cg,
                    zoom: zoom,
                    useTypedDispatch: useTypedDispatch
                )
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

    static func draw(
        _ annotation: Annotation,
        document: AnnotationDocument,
        activeBlurs: [Annotation],
        imageFingerprint: CGImageContentFingerprint?,
        canvasRect: CGRect,
        cg: CGContext,
        zoom: Double,
        useTypedDispatch: Bool = ArchitectureFlags.typedAnnotationEnabled
    ) {
        if useTypedDispatch {
            drawTyped(
                annotation,
                document: document,
                activeBlurs: activeBlurs,
                imageFingerprint: imageFingerprint,
                canvasRect: canvasRect,
                cg: cg,
                zoom: zoom
            )
        } else {
            drawLegacy(
                annotation,
                document: document,
                activeBlurs: activeBlurs,
                imageFingerprint: imageFingerprint,
                canvasRect: canvasRect,
                cg: cg,
                zoom: zoom
            )
        }
    }

    private static func drawTyped(
        _ annotation: Annotation,
        document: AnnotationDocument,
        activeBlurs: [Annotation],
        imageFingerprint: CGImageContentFingerprint?,
        canvasRect: CGRect,
        cg: CGContext,
        zoom: Double
    ) {
        switch annotation.payload {
        case .arrow(let controlPoint, let style):
            AnnotationVectorRenderer.drawArrow(
                start: annotation.start,
                end: annotation.end,
                controlPoint: controlPoint,
                style: style,
                color: annotation.color,
                lineWidth: annotation.lineWidth,
                canvasRect: canvasRect,
                cg: cg,
                zoom: zoom
            )
        case .rectangle(let isFilled):
            AnnotationVectorRenderer.drawRectangle(
                bounds: annotation.bounds,
                isFilled: isFilled,
                color: annotation.color,
                lineWidth: annotation.lineWidth,
                canvasRect: canvasRect,
                cg: cg,
                zoom: zoom
            )
        case .ellipse(let isFilled):
            AnnotationVectorRenderer.drawEllipse(
                bounds: annotation.bounds,
                isFilled: isFilled,
                color: annotation.color,
                lineWidth: annotation.lineWidth,
                canvasRect: canvasRect,
                cg: cg,
                zoom: zoom
            )
        case .text(let text, let size, let background, let boxWidth):
            AnnotationVectorRenderer.drawText(
                bounds: annotation.bounds,
                text: text,
                size: size,
                background: background,
                boxWidth: boxWidth,
                textPillPadding: annotation.textPillPadding,
                color: annotation.color,
                canvasRect: canvasRect,
                cg: cg,
                zoom: zoom
            )
        case .counter(let number, let customDiameter):
            AnnotationVectorRenderer.drawCounter(
                bounds: annotation.bounds,
                number: number,
                customDiameter: customDiameter,
                color: annotation.color,
                canvasRect: canvasRect,
                cg: cg,
                zoom: zoom
            )
        case .blur(let style, let redactionNonce):
            AnnotationBlurRedactionRenderer.drawBlur(
                bounds: annotation.bounds,
                style: style,
                redactionNonce: redactionNonce,
                document: document,
                imageFingerprint: imageFingerprint,
                canvasRect: canvasRect,
                cg: cg,
                zoom: zoom
            )
        case .highlighter:
            AnnotationHighlighterRenderer.drawHighlighters(
                [annotation],
                document: document,
                canvasRect: canvasRect,
                cg: cg,
                zoom: zoom,
                layers: .all,
                rawHighlighterFill: false
            )
        case .freehand(let points, let style, let extraStrokes):
            AnnotationVectorRenderer.drawFreehand(
                points: points,
                style: style,
                extraStrokes: extraStrokes,
                color: annotation.color,
                lineWidth: annotation.lineWidth,
                canvasRect: canvasRect,
                cg: cg,
                zoom: zoom
            )
        case .magnifier(let magnification, let shape):
            AnnotationMagnifierRenderer.drawMagnifier(
                bounds: annotation.bounds,
                magnification: magnification,
                shape: shape,
                document: document,
                activeBlurs: activeBlurs,
                imageFingerprint: imageFingerprint,
                canvasRect: canvasRect,
                cg: cg,
                zoom: zoom
            )
        case .spotlight:
            break
        }
    }

    static func drawTextAnnotation(_ annotation: Annotation, canvasRect: CGRect, cg: CGContext, zoom: Double) {
        AnnotationVectorRenderer.drawTextAnnotation(annotation, canvasRect: canvasRect, cg: cg, zoom: zoom)
    }

    static func makeZeroLeakRedactionImage(
        for image: CGImage,
        pixelRect: CGRect,
        scale: Double,
        style: BlurStyle,
        nonce: UInt64
    ) -> CGImage? {
        AnnotationBlurRedactionRenderer.makeZeroLeakRedactionImage(
            for: image,
            pixelRect: pixelRect,
            scale: scale,
            style: style,
            nonce: nonce
        )
    }

    static func cgColor(from c: RGBAColor) -> CGColor {
        CGColor(srgbRed: c.red, green: c.green, blue: c.blue, alpha: c.alpha)
    }

    static func appPoint(_ pt: CGPoint, canvasRect: CGRect, zoom: Double) -> CGPoint {
        CGPoint(x: canvasRect.minX + pt.x * zoom, y: canvasRect.minY + canvasRect.height - pt.y * zoom)
    }

    static func appRect(_ r: CGRect, canvasRect: CGRect, zoom: Double) -> CGRect {
        CGRect(x: canvasRect.minX + r.minX * zoom, y: canvasRect.minY + canvasRect.height - r.maxY * zoom, width: r.width * zoom, height: r.height * zoom)
    }
}
