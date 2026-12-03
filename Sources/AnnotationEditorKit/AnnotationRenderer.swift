import AppKit
import CoreImage
import Foundation
import ImageProcessingKit
import Metal
import os

internal enum SharedRenderResources {
    private struct BlurCacheKey: Hashable {
        let imageID: ObjectIdentifier
        let x: Int
        let y: Int
        let width: Int
        let height: Int
        let quantizedIntensity: Int
    }

    private struct CacheState {
        var entries: [BlurCacheKey: CGImage] = [:]
        var lruOrder: [BlurCacheKey] = []
    }

    static let ciContext: CIContext = {
        if let device = MTLCreateSystemDefaultDevice() {
            return CIContext(mtlDevice: device, options: [.cacheIntermediates: false])
        }
        return CIContext(options: nil)
    }()

    private static let cacheLock = OSAllocatedUnfairLock(initialState: CacheState())
    private static let maxBlurEntries = 32

    static func cachedBlurImage(
        for image: CGImage,
        pixelRect: CGRect,
        intensity: Double,
        produce: () -> CGImage?
    ) -> CGImage? {
        let key = BlurCacheKey(
            imageID: ObjectIdentifier(image),
            x: Int(pixelRect.minX.rounded()),
            y: Int(pixelRect.minY.rounded()),
            width: Int(pixelRect.width.rounded()),
            height: Int(pixelRect.height.rounded()),
            quantizedIntensity: Int((intensity * 20).rounded())
        )
        if let hit = cacheLock.withLock({ state -> CGImage? in
            guard let img = state.entries[key] else { return nil }
            if let idx = state.lruOrder.firstIndex(of: key) {
                state.lruOrder.remove(at: idx)
                state.lruOrder.append(key)
            }
            return img
        }) {
            return hit
        }

        guard let created = produce() else { return nil }
        cacheLock.withLock { state in
            if state.entries[key] == nil {
                state.lruOrder.append(key)
            }
            state.entries[key] = created
            while state.lruOrder.count > maxBlurEntries {
                let oldest = state.lruOrder.removeFirst()
                state.entries.removeValue(forKey: oldest)
            }
        }
        return created
    }

    static func clear() {
        cacheLock.withLock { state in
            state.entries.removeAll(keepingCapacity: false)
            state.lruOrder.removeAll(keepingCapacity: false)
        }
    }
}

public enum AnnotationRenderError: LocalizedError {
    case renderingFailed

    public var errorDescription: String? { "无法合成编辑后的图片" }
}

public enum AnnotationRenderer {
    public static let darkInkColor = RGBAColor(red: 0.02, green: 0.02, blue: 0.025)
    public static let lightInkColor = RGBAColor(red: 1.0, green: 1.0, blue: 1.0)

    public static func relativeLuminance(of color: RGBAColor) -> Double {
        func linearize(_ channel: Double) -> Double {
            let clamped = min(1.0, max(0.0, channel))
            return clamped <= 0.04045
                ? clamped / 12.92
                : pow((clamped + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearize(color.red)
            + 0.7152 * linearize(color.green)
            + 0.0722 * linearize(color.blue)
    }

    public static func contrastRatio(between a: RGBAColor, and b: RGBAColor) -> Double {
        let la = relativeLuminance(of: a)
        let lb = relativeLuminance(of: b)
        let lighter = max(la, lb)
        let darker = min(la, lb)
        return (lighter + 0.05) / (darker + 0.05)
    }

    public static func prefersDarkForeground(on background: RGBAColor) -> Bool {
        contrastRatio(between: background, and: darkInkColor)
            >= contrastRatio(between: background, and: lightInkColor)
    }

    public static func clearRenderCaches() {
        SharedRenderResources.clear()
        BackdropRenderer.clearCache()
    }

    @concurrent
    public static func renderOffscreen(document: AnnotationDocument) async throws -> CGImage {
        guard let image = render(document: document) else {
            throw AnnotationRenderError.renderingFailed
        }
        return image
    }

    public static func render(document: AnnotationDocument) -> CGImage? {
        let pixelWidth = max(1, Int((document.canvasSize.width * document.scale).rounded()))
        let pixelHeight = max(1, Int((document.canvasSize.height * document.scale).rounded()))
        guard let representation = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelWidth,
            pixelsHigh: pixelHeight,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let context = NSGraphicsContext(bitmapImageRep: representation) else {
            return nil
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        draw(
            document: document,
            in: NSRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight),
            zoom: document.scale,
            selectedID: nil
        )
        context.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        return representation.cgImage
    }

    public static func draw(
        document: AnnotationDocument,
        in rect: NSRect,
        zoom: Double,
        selectedID: UUID?,
        hiddenID: UUID? = nil
    ) {
        if let backdrop = document.backdrop {
            BackdropRenderer.draw(
                image: document.image,
                logicalSize: document.baseCanvasSize,
                config: backdrop,
                in: rect,
                zoom: zoom
            )
        } else if let cgContext = NSGraphicsContext.current?.cgContext {
            cgContext.saveGState()
            cgContext.interpolationQuality = .high
            cgContext.draw(document.image, in: rect)
            cgContext.restoreGState()
        } else {
            let base = NSImage(cgImage: document.image, size: document.baseCanvasSize)
            base.draw(in: rect)
        }
        let contentClipPath: NSBezierPath
        if let backdrop = document.backdrop {
            let padding = backdrop.padding * zoom
            let content = rect.insetBy(dx: padding, dy: padding)
            let cornerRadius = min(backdrop.cornerRadius * zoom, min(content.width, content.height) * 0.45)
            contentClipPath = NSBezierPath(roundedRect: content, xRadius: cornerRadius, yRadius: cornerRadius)
        } else {
            contentClipPath = NSBezierPath(rect: rect)
        }

        NSGraphicsContext.saveGraphicsState()
        contentClipPath.addClip()
        drawSpotlights(
            document.annotations.filter { $0.kind == .spotlight && $0.id != hiddenID },
            document: document,
            canvasRect: rect,
            zoom: zoom
        )
        for annotation in document.annotations where annotation.kind != .spotlight && annotation.id != hiddenID {
            draw(annotation, document: document, canvasRect: rect, zoom: zoom)
        }
        NSGraphicsContext.restoreGraphicsState()

        for annotation in document.annotations where annotation.id == selectedID && annotation.id != hiddenID && annotation.kind != .arrow {
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: rect).addClip()
            NSColor.controlAccentColor.setStroke()
            let selectionBounds = appRect(annotation.visualBounds, canvasRect: rect, zoom: zoom)
            let path = NSBezierPath(rect: selectionBounds)
            path.lineWidth = 1.5
            path.setLineDash([5, 4], count: 2, phase: 0)
            path.stroke()
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    private static func draw(
        _ annotation: Annotation,
        document: AnnotationDocument,
        canvasRect: NSRect,
        zoom: Double
    ) {
        let color = nsColor(from: annotation.color)
        switch annotation.kind {
        case .arrow:
            let start = appPoint(annotation.start, canvasRect: canvasRect, zoom: zoom)
            let end = appPoint(annotation.end, canvasRect: canvasRect, zoom: zoom)
            guard let head = ArrowGeometry.head(
                start: start,
                end: end,
                length: max(12, annotation.lineWidth * 4) * zoom
            ) else { return }
            color.setStroke()
            let path = NSBezierPath()
            path.lineWidth = annotation.lineWidth * zoom
            path.lineCapStyle = .round
            path.move(to: start)
            path.line(to: end)
            path.move(to: head.left)
            path.line(to: end)
            path.line(to: head.right)
            path.stroke()
        case .rectangle, .ellipse:
            color.setStroke()
            let rect = appRect(annotation.bounds, canvasRect: canvasRect, zoom: zoom)
            let path = annotation.kind == .rectangle
                ? NSBezierPath(rect: rect)
                : NSBezierPath(ovalIn: rect)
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

                NSGraphicsContext.saveGraphicsState()
                let shadow = NSShadow()
                shadow.shadowColor = NSColor.black.withAlphaComponent(0.22)
                shadow.shadowBlurRadius = max(3.0, 6.0 * zoom)
                shadow.shadowOffset = NSSize(width: 0, height: -2.0 * zoom)
                shadow.set()
                nsColor(from: annotation.color).withAlphaComponent(0.94).setFill()
                pillPath.fill()
                NSGraphicsContext.restoreGraphicsState()

                let isLightPill = prefersDarkForeground(on: annotation.color)
                let borderInset = max(0.5, 0.5 * zoom)
                let innerRect = pillRect.insetBy(dx: borderInset, dy: borderInset)
                if innerRect.width > 2, innerRect.height > 2 {
                    let innerPath = NSBezierPath(
                        roundedRect: innerRect,
                        xRadius: max(0, radius - borderInset),
                        yRadius: max(0, radius - borderInset)
                    )
                    let borderColor = isLightPill
                        ? NSColor.black.withAlphaComponent(0.10)
                        : NSColor.white.withAlphaComponent(0.28)
                    borderColor.setStroke()
                    innerPath.lineWidth = max(1.0, zoom)
                    innerPath.stroke()
                }

                let textColor = isLightPill
                    ? nsColor(from: darkInkColor)
                    : nsColor(from: lightInkColor)
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor: textColor
                ]
                let measured = nsString.boundingRect(
                    with: NSSize(width: max(1, rect.width), height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    attributes: attrs
                )
                let drawX = rect.minX + max(0, (rect.width - ceil(measured.width)) / 2)
                let drawY = pillRect.midY - measured.height / 2
                let centeredRect = NSRect(
                    x: drawX,
                    y: drawY,
                    width: ceil(measured.width) + 2,
                    height: ceil(measured.height) + 2
                )
                nsString.draw(in: centeredRect, withAttributes: attrs)
            } else {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor: color
                ]
                nsString.draw(in: rect, withAttributes: attrs)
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
            for point in annotation.points.dropFirst() {
                path.line(to: appPoint(point, canvasRect: canvasRect, zoom: zoom))
            }
            path.stroke()
        case .magnifier:
            drawMagnifier(annotation, document: document, canvasRect: canvasRect, zoom: zoom)
        case .spotlight:
            break
        }
    }

    private static func drawCounter(
        _ annotation: Annotation,
        canvasRect: NSRect,
        zoom: Double
    ) {
        let rect = appRect(annotation.bounds, canvasRect: canvasRect, zoom: zoom)
        let side = min(rect.width, rect.height)
        guard side >= 4 else { return }
        let circleRect = NSRect(
            x: rect.midX - side / 2,
            y: rect.midY - side / 2,
            width: side,
            height: side
        )

        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
        shadow.shadowBlurRadius = max(2, 4 * zoom)
        shadow.shadowOffset = NSSize(width: 0, height: -1 * zoom)
        shadow.set()

        let isLight = prefersDarkForeground(on: annotation.color)

        let circle = NSBezierPath(ovalIn: circleRect)
        nsColor(from: annotation.color).setFill()
        circle.fill()
        NSGraphicsContext.restoreGraphicsState()

        (isLight ? NSColor.black.withAlphaComponent(0.18) : NSColor.white).setStroke()
        circle.lineWidth = isLight ? max(1.0, 1.2 * zoom) : max(1.5, 2.0 * zoom)
        circle.stroke()

        let label = "\(annotation.counterNumber)" as NSString
        let font = NSFont.monospacedDigitSystemFont(ofSize: max(10, side * 0.54), weight: .bold)
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let textColor = isLight
            ? nsColor(from: darkInkColor)
            : nsColor(from: lightInkColor)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: textColor,
            .paragraphStyle: style
        ]
        let textSize = label.size(withAttributes: attributes)
        let textRect = NSRect(
            x: circleRect.minX,
            y: circleRect.midY - textSize.height / 2,
            width: circleRect.width,
            height: textSize.height
        )
        label.draw(in: textRect, withAttributes: attributes)
    }

    private static func drawBlur(
        _ annotation: Annotation,
        document: AnnotationDocument,
        canvasRect: NSRect,
        zoom: Double
    ) {
        let padding = document.backdrop?.padding ?? 0
        let baseBounds = annotation.bounds.offsetBy(dx: -padding, dy: -padding)
        let scale = document.scale
        let minX = max(0, floor(baseBounds.minX * scale))
        let minY = max(0, floor(baseBounds.minY * scale))
        let maxX = min(Double(document.image.width), ceil(baseBounds.maxX * scale))
        let maxY = min(Double(document.image.height), ceil(baseBounds.maxY * scale))
        let pixelRect = CGRect(
            x: minX,
            y: minY,
            width: maxX - minX,
            height: maxY - minY
        )
        guard pixelRect.width > 0, pixelRect.height > 0 else { return }
        let clampedIntensity = min(2.5, max(0.25, annotation.blurIntensity))
        guard let outputImage = SharedRenderResources.cachedBlurImage(
            for: document.image,
            pixelRect: pixelRect,
            intensity: clampedIntensity,
            produce: {
                guard let crop = document.image.cropping(to: pixelRect) else { return nil }
                let ciInput = CIImage(cgImage: crop)
                let shortSide = min(pixelRect.width, pixelRect.height)
                let baseRadius = max(10.0, min(26.0, shortSide * 0.18))
                let radius = max(2.0, min(72.0, baseRadius * pow(clampedIntensity, 1.65)))
                let clamped = ciInput.clampedToExtent()
                guard let filter = CIFilter(name: "CIGaussianBlur") else { return nil }
                filter.setValue(clamped, forKey: kCIInputImageKey)
                filter.setValue(radius, forKey: kCIInputRadiusKey)
                guard let blurred = filter.outputImage?.cropped(to: ciInput.extent) else { return nil }
                return SharedRenderResources.ciContext.createCGImage(blurred, from: ciInput.extent)
            }
        ) else { return }

        let drawRect = CGRect(
            x: pixelRect.minX / scale + padding,
            y: pixelRect.minY / scale + padding,
            width: pixelRect.width / scale,
            height: pixelRect.height / scale
        )
        let targetRect = appRect(drawRect, canvasRect: canvasRect, zoom: zoom)
        if let cgContext = NSGraphicsContext.current?.cgContext {
            cgContext.saveGState()
            cgContext.interpolationQuality = .high
            cgContext.draw(outputImage, in: targetRect)
            cgContext.restoreGState()
        } else {
            NSImage(cgImage: outputImage, size: drawRect.size).draw(in: targetRect)
        }
    }

    private static func drawMagnifier(
        _ annotation: Annotation,
        document: AnnotationDocument,
        canvasRect: NSRect,
        zoom: Double
    ) {
        let rect = appRect(annotation.bounds, canvasRect: canvasRect, zoom: zoom)
        let side = min(rect.width, rect.height)
        guard side >= 8 else { return }
        let circleRect = NSRect(
            x: rect.midX - side / 2,
            y: rect.midY - side / 2,
            width: side,
            height: side
        )
        let padding = document.backdrop?.padding ?? 0
        let baseCenter = CGPoint(
            x: annotation.bounds.midX - padding,
            y: annotation.bounds.midY - padding
        )
        let m = max(1.5, min(4.0, annotation.magnification))
        let magWidth = document.baseCanvasSize.width * zoom * m
        let magHeight = document.baseCanvasSize.height * zoom * m
        let imgX = circleRect.midX - baseCenter.x * zoom * m
        let imgY = circleRect.midY - (document.baseCanvasSize.height - baseCenter.y) * zoom * m

        NSGraphicsContext.saveGraphicsState()
        let clipPath = NSBezierPath(ovalIn: circleRect)
        clipPath.addClip()
        NSColor(white: 0.94, alpha: 1).setFill()
        circleRect.fill()
        let magRect = NSRect(x: imgX, y: imgY, width: magWidth, height: magHeight)
        if let cgContext = NSGraphicsContext.current?.cgContext {
            cgContext.interpolationQuality = .high
            cgContext.draw(document.image, in: magRect)
        } else {
            NSImage(cgImage: document.image, size: document.baseCanvasSize).draw(in: magRect)
        }
        NSGraphicsContext.restoreGraphicsState()

        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.32)
        shadow.shadowBlurRadius = max(3, 6 * zoom)
        shadow.shadowOffset = NSSize(width: 0, height: -2 * zoom)
        shadow.set()
        let ring = NSBezierPath(ovalIn: circleRect)
        NSColor.white.setStroke()
        ring.lineWidth = max(2, 2.5 * zoom)
        ring.stroke()
        NSGraphicsContext.restoreGraphicsState()

        NSColor.black.withAlphaComponent(0.25).setStroke()
        ring.lineWidth = max(1, zoom)
        ring.stroke()
    }

    private static func drawSpotlights(
        _ annotations: [Annotation],
        document: AnnotationDocument,
        canvasRect: NSRect,
        zoom: Double
    ) {
        guard !annotations.isEmpty else { return }
        let path = NSBezierPath(rect: canvasRect)
        for annotation in annotations {
            path.append(NSBezierPath(rect: appRect(
                annotation.bounds,
                canvasRect: canvasRect,
                zoom: zoom
            )))
        }
        path.windingRule = .evenOdd
        let opacity = annotations.map(\.dimOpacity).max() ?? 0.55
        NSColor.black.withAlphaComponent(opacity).setFill()
        path.fill()
    }

    public static func fittedTextBounds(
        text: String,
        textSize: Double,
        origin: CGPoint,
        maxWidth: Double = 600
    ) -> CGRect {
        let content = text.isEmpty ? " " : text
        let font = NSFont.systemFont(ofSize: textSize, weight: .semibold)
        let constrainedWidth = max(120.0, maxWidth)
        let measured = (content as NSString).boundingRect(
            with: NSSize(width: constrainedWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        )
        let width = max(60.0, ceil(measured.width) + 12.0)
        let height = max(ceil(textSize * 1.45), ceil(measured.height) + 8.0)
        return CGRect(x: origin.x, y: origin.y, width: width, height: height)
    }

    private static func nsColor(from color: RGBAColor) -> NSColor {
        NSColor(
            calibratedRed: color.red,
            green: color.green,
            blue: color.blue,
            alpha: color.alpha
        )
    }

    private static func appPoint(_ point: CGPoint, canvasRect: NSRect, zoom: Double) -> NSPoint {
        NSPoint(
            x: canvasRect.minX + point.x * zoom,
            y: canvasRect.minY + canvasRect.height - point.y * zoom
        )
    }

    private static func appRect(_ rect: CGRect, canvasRect: NSRect, zoom: Double) -> NSRect {
        NSRect(
            x: canvasRect.minX + rect.minX * zoom,
            y: canvasRect.minY + canvasRect.height - rect.maxY * zoom,
            width: rect.width * zoom,
            height: rect.height * zoom
        )
    }
}
