import AppKit
import CoreFoundationKit
import CoreImage
import Foundation
import ImageProcessingKit
import Metal

internal enum SharedRenderResources {
    private struct BlurCacheKey: Hashable {
        let imageID: ObjectIdentifier
        let x, y, width, height, quantizedIntensity: Int
    }

    static let ciContext: CIContext = MTLCreateSystemDefaultDevice().map {
        CIContext(mtlDevice: $0, options: [.cacheIntermediates: false])
    } ?? CIContext(options: nil)

    private static let blurCache = LRUCache<BlurCacheKey, CGImage>(capacity: 32)

    static func cachedBlurImage(for image: CGImage, pixelRect: CGRect, intensity: Double, produce: () -> CGImage?) -> CGImage? {
        let key = BlurCacheKey(
            imageID: ObjectIdentifier(image),
            x: Int(pixelRect.minX.rounded()), y: Int(pixelRect.minY.rounded()),
            width: Int(pixelRect.width.rounded()), height: Int(pixelRect.height.rounded()),
            quantizedIntensity: Int((intensity * 20).rounded())
        )
        return blurCache.getOrInsert(key, produce: produce)
    }

    static func clear() { blurCache.removeAll() }
}

public enum AnnotationRenderError: LocalizedError {
    case renderingFailed
    public var errorDescription: String? { "无法合成编辑后的图片" }
}

public enum AnnotationRenderer {
    public static let darkInkColor = RGBAColor(red: 0.02, green: 0.02, blue: 0.025)
    public static let lightInkColor = RGBAColor(red: 1.0, green: 1.0, blue: 1.0)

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
        hiddenID: UUID? = nil
    ) {
        if let backdrop = document.backdrop {
            BackdropRenderer.draw(image: document.image, logicalSize: document.baseCanvasSize, config: backdrop, in: rect, zoom: zoom)
        } else {
            drawCGImage(document.image, in: rect, fallbackSize: document.baseCanvasSize)
        }

        let clipPath: NSBezierPath
        if let backdrop = document.backdrop {
            let pad = backdrop.padding * zoom
            let content = rect.insetBy(dx: pad, dy: pad)
            let cr = min(backdrop.cornerRadius * zoom, min(content.width, content.height) * 0.45)
            clipPath = NSBezierPath(roundedRect: content, xRadius: cr, yRadius: cr)
        } else {
            clipPath = NSBezierPath(rect: rect)
        }

        NSGraphicsContext.saveGraphicsState()
        clipPath.addClip()
        let spotlights = document.annotations.filter { $0.kind == .spotlight && $0.id != hiddenID }
        if !spotlights.isEmpty {
            let path = NSBezierPath(rect: rect)
            spotlights.forEach { path.append(NSBezierPath(rect: appRect($0.bounds, canvasRect: rect, zoom: zoom))) }
            path.windingRule = .evenOdd
            NSColor.black.withAlphaComponent(spotlights.map(\.dimOpacity).max() ?? 0.55).setFill()
            path.fill()
        }
        for annotation in document.annotations where annotation.kind != .spotlight && annotation.id != hiddenID {
            draw(annotation, document: document, canvasRect: rect, zoom: zoom)
        }
        NSGraphicsContext.restoreGraphicsState()

        for annotation in document.annotations where annotation.id == selectedID && annotation.id != hiddenID && annotation.kind != .arrow {
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: rect).addClip()
            NSColor.controlAccentColor.setStroke()
            let path = NSBezierPath(rect: appRect(annotation.visualBounds, canvasRect: rect, zoom: zoom))
            path.lineWidth = 1.5
            path.setLineDash([5, 4], count: 2, phase: 0)
            path.stroke()
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    private static func draw(_ annotation: Annotation, document: AnnotationDocument, canvasRect: NSRect, zoom: Double) {
        let color = nsColor(from: annotation.color)
        switch annotation.kind {
        case .arrow:
            let start = appPoint(annotation.start, canvasRect: canvasRect, zoom: zoom)
            let end = appPoint(annotation.end, canvasRect: canvasRect, zoom: zoom)
            guard let head = ArrowGeometry.head(start: start, end: end, length: max(12, annotation.lineWidth * 4) * zoom) else { return }
            color.setStroke()
            let path = NSBezierPath()
            path.lineWidth = annotation.lineWidth * zoom
            path.lineCapStyle = .round
            path.move(to: start); path.line(to: end)
            path.move(to: head.left); path.line(to: end); path.line(to: head.right)
            path.stroke()

        case .rectangle, .ellipse:
            color.setStroke()
            let r = appRect(annotation.bounds, canvasRect: canvasRect, zoom: zoom)
            let path = annotation.kind == .rectangle ? NSBezierPath(rect: r) : NSBezierPath(ovalIn: r)
            path.lineWidth = annotation.lineWidth * zoom
            path.stroke()

        case .text:
            let rect = appRect(annotation.bounds, canvasRect: canvasRect, zoom: zoom)
            let font = NSFont.systemFont(ofSize: annotation.textSize * zoom, weight: .semibold)
            let nsString = NSString(string: annotation.text)
            if annotation.textBackground != nil {
                let pad = annotation.textPillPadding
                let pillRect = rect.insetBy(dx: -pad.width * zoom, dy: -pad.height * zoom)
                let radius = min(10.0 * zoom, pillRect.height * 0.38)
                let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: radius, yRadius: radius)
                withShadow(blur: max(3.0, 6.0 * zoom), offsetY: -2.0 * zoom, opacity: 0.22) {
                    nsColor(from: annotation.color).withAlphaComponent(0.94).setFill()
                    pillPath.fill()
                }
                let isLightPill = prefersDarkForeground(on: annotation.color)
                let borderInset = max(0.5, 0.5 * zoom)
                let innerRect = pillRect.insetBy(dx: borderInset, dy: borderInset)
                if innerRect.width > 2, innerRect.height > 2 {
                    let innerPath = NSBezierPath(roundedRect: innerRect, xRadius: max(0, radius - borderInset), yRadius: max(0, radius - borderInset))
                    (isLightPill ? NSColor.black.withAlphaComponent(0.10) : NSColor.white.withAlphaComponent(0.28)).setStroke()
                    innerPath.lineWidth = max(1.0, zoom)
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
                nsString.draw(in: rect, withAttributes: [.font: font, .foregroundColor: color])
            }

        case .counter:
            drawCounter(annotation, canvasRect: canvasRect, zoom: zoom)
        case .blur:
            drawBlur(annotation, document: document, canvasRect: canvasRect, zoom: zoom)
        case .freehand:
            guard !annotation.points.isEmpty else { return }
            color.setStroke()
            let path = NSBezierPath()
            path.lineWidth = annotation.lineWidth * zoom
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            path.move(to: appPoint(annotation.points[0], canvasRect: canvasRect, zoom: zoom))
            annotation.points.dropFirst().forEach { path.line(to: appPoint($0, canvasRect: canvasRect, zoom: zoom)) }
            path.stroke()
        case .magnifier:
            drawMagnifier(annotation, document: document, canvasRect: canvasRect, zoom: zoom)
        case .spotlight:
            break
        }
    }

    private static func drawCounter(_ annotation: Annotation, canvasRect: NSRect, zoom: Double) {
        let rect = appRect(annotation.bounds, canvasRect: canvasRect, zoom: zoom)
        let side = min(rect.width, rect.height)
        guard side >= 4 else { return }
        let circleRect = NSRect(x: rect.midX - side / 2, y: rect.midY - side / 2, width: side, height: side)
        let circle = NSBezierPath(ovalIn: circleRect)
        withShadow(blur: max(2, 4 * zoom), offsetY: -1 * zoom, opacity: 0.28) {
            nsColor(from: annotation.color).setFill()
            circle.fill()
        }
        let isLight = prefersDarkForeground(on: annotation.color)
        (isLight ? NSColor.black.withAlphaComponent(0.18) : NSColor.white).setStroke()
        circle.lineWidth = isLight ? max(1.0, 1.2 * zoom) : max(1.5, 2.0 * zoom)
        circle.stroke()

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

    private static func drawBlur(_ annotation: Annotation, document: AnnotationDocument, canvasRect: NSRect, zoom: Double) {
        let padding = document.backdrop?.padding ?? 0
        let baseBounds = annotation.bounds.offsetBy(dx: -padding, dy: -padding)
        let scale = document.scale
        let minX = max(0, floor(baseBounds.minX * scale)), minY = max(0, floor(baseBounds.minY * scale))
        let maxX = min(Double(document.image.width), ceil(baseBounds.maxX * scale))
        let maxY = min(Double(document.image.height), ceil(baseBounds.maxY * scale))
        let pixelRect = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        guard pixelRect.width > 0, pixelRect.height > 0 else { return }
        let clampedIntensity = min(2.5, max(0.25, annotation.blurIntensity))
        guard let outputImage = SharedRenderResources.cachedBlurImage(for: document.image, pixelRect: pixelRect, intensity: clampedIntensity, produce: {
            guard let crop = document.image.cropping(to: pixelRect) else { return nil }
            let ciInput = CIImage(cgImage: crop)
            let radius = max(2.0, min(72.0, max(10.0, min(26.0, min(pixelRect.width, pixelRect.height) * 0.18)) * pow(clampedIntensity, 1.65)))
            guard let filter = CIFilter(name: "CIGaussianBlur") else { return nil }
            filter.setValue(ciInput.clampedToExtent(), forKey: kCIInputImageKey)
            filter.setValue(radius, forKey: kCIInputRadiusKey)
            guard let blurred = filter.outputImage?.cropped(to: ciInput.extent) else { return nil }
            return SharedRenderResources.ciContext.createCGImage(blurred, from: ciInput.extent)
        }) else { return }

        let drawRect = CGRect(x: pixelRect.minX / scale + padding, y: pixelRect.minY / scale + padding, width: pixelRect.width / scale, height: pixelRect.height / scale)
        drawCGImage(outputImage, in: appRect(drawRect, canvasRect: canvasRect, zoom: zoom), fallbackSize: drawRect.size)
    }

    private static func drawMagnifier(_ annotation: Annotation, document: AnnotationDocument, canvasRect: NSRect, zoom: Double) {
        let rect = appRect(annotation.bounds, canvasRect: canvasRect, zoom: zoom)
        let side = min(rect.width, rect.height)
        guard side >= 8 else { return }
        let circleRect = NSRect(x: rect.midX - side / 2, y: rect.midY - side / 2, width: side, height: side)
        let padding = document.backdrop?.padding ?? 0
        let baseCenter = CGPoint(x: annotation.bounds.midX - padding, y: annotation.bounds.midY - padding)
        let m = max(1.5, min(4.0, annotation.magnification))
        let magWidth = document.baseCanvasSize.width * zoom * m, magHeight = document.baseCanvasSize.height * zoom * m
        let imgX = circleRect.midX - baseCenter.x * zoom * m
        let imgY = circleRect.midY - (document.baseCanvasSize.height - baseCenter.y) * zoom * m

        // Inset shadow caster so subpixel fringe never leaks around borderless oval on dark backgrounds
        let shadowInset = max(0.75, 0.75 * zoom)
        withShadow(
            blur: max(3, (annotation.magnifierBorderless ? 8.0 : 6.0) * zoom),
            offsetY: -2 * zoom,
            opacity: annotation.magnifierBorderless ? 0.22 : 0.28
        ) {
            NSColor.black.setFill()
            NSBezierPath(ovalIn: circleRect.insetBy(dx: shadowInset, dy: shadowInset)).fill()
        }

        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(ovalIn: circleRect).addClip()
        let magRect = NSRect(x: imgX, y: imgY, width: magWidth, height: magHeight)
        if !magRect.contains(circleRect) {
            NSColor(white: 0.5, alpha: 0.15).setFill()
            circleRect.fill()
        }
        drawCGImage(document.image, in: magRect, fallbackSize: document.baseCanvasSize)
        NSGraphicsContext.restoreGraphicsState()

        if !annotation.magnifierBorderless {
            let rimWidth = max(2.0, 2.5 * zoom)
            NSColor.white.setStroke()
            let whiteRing = NSBezierPath(ovalIn: circleRect)
            whiteRing.lineWidth = rimWidth
            whiteRing.stroke()

            let outerRing = NSBezierPath(ovalIn: circleRect.insetBy(dx: -rimWidth / 2, dy: -rimWidth / 2))
            NSColor.black.withAlphaComponent(0.18).setStroke()
            outerRing.lineWidth = max(0.5, 0.75 * zoom)
            outerRing.stroke()
        }
    }

    public static func fittedTextBounds(text: String, textSize: Double, origin: CGPoint, maxWidth: Double = 600) -> CGRect {
        let content = text.isEmpty ? " " : text
        let measured = (content as NSString).boundingRect(
            with: NSSize(width: max(120.0, maxWidth), height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: NSFont.systemFont(ofSize: textSize, weight: .semibold)]
        )
        return CGRect(x: origin.x, y: origin.y, width: max(60.0, ceil(measured.width) + 12.0), height: max(ceil(textSize * 1.45), ceil(measured.height) + 8.0))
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

    private static func drawCGImage(_ image: CGImage, in rect: NSRect, fallbackSize: CGSize) {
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
