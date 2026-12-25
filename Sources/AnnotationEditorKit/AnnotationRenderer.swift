import AppKit
import CoreFoundationKit
import CoreImage
import Foundation
import ImageProcessingKit
import Metal

internal enum SharedRenderResources {
    struct BlurCacheKey: Hashable {
        let imageFingerprint: CGImageContentFingerprint
        let x, y, width, height, quantizedScale, quantizedIntensity: Int
        let blurStyle: BlurStyle
        let redactionNonce: UInt64
        let precision: BitmapPixelPrecision
    }

    struct TileCacheKey: Hashable {
        let imageFingerprint: CGImageContentFingerprint
        let startY: Int
        let tileHeight: Int
    }

    static let ciContext: CIContext = MTLCreateSystemDefaultDevice().map {
        CIContext(mtlDevice: $0, options: [.cacheIntermediates: false])
    } ?? CIContext(options: nil)
    static let softwareCIContext = CIContext(options: [
        .useSoftwareRenderer: true,
        .cacheIntermediates: false
    ])
    static let ciLock = NSLock()

    static let blurCache = LRUCache<BlurCacheKey, CGImage>(capacity: 32)
    static let tileCache = LRUCache<TileCacheKey, CGImage>(capacity: 16)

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
        precision: BitmapPixelPrecision = .sdr8Bit,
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
            redactionNonce: redactionNonce,
            precision: precision
        )
        return blurCache.getOrInsert(key, produce: produce)
    }

    static func createCGImage(_ image: CIImage, from rect: CGRect, precision: BitmapPixelPrecision = .sdr8Bit) -> CGImage? {
        ciLock.withLock {
            if precision == .hdrFloat16 {
                let cs = BitmapContextFactory.extendedLinearDisplayP3
                if let gpuImage = MetalRenderContext.shared.ciContext.createCGImage(image, from: rect, format: .RGBAh, colorSpace: cs) {
                    return gpuImage
                }
                return softwareCIContext.createCGImage(image, from: rect, format: .RGBAh, colorSpace: cs)
            }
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
    static let appKitRenderLock = NSRecursiveLock()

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

    public static func clearRenderCaches() {
        SharedRenderResources.clear()
        BackdropRenderer.clearCache()
    }

    @concurrent
    public static func renderOffscreen(document: AnnotationDocument) async throws -> CGImage {
        guard let image = render(document: document) else { throw AnnotationRenderError.renderingFailed }
        return image
    }

    private static func parallelMemcpy(dst: UnsafeMutableRawPointer, src: UnsafeRawPointer, count: Int) {
        if count >= 2_000_000 {
            let dAddr = UInt(bitPattern: dst)
            let sAddr = UInt(bitPattern: src)
            DispatchQueue.concurrentPerform(iterations: 8) { stripe in
                let o0 = (stripe * count) / 8
                let o1 = ((stripe + 1) * count) / 8
                memcpy(
                    UnsafeMutableRawPointer(bitPattern: dAddr)!.advanced(by: o0),
                    UnsafeRawPointer(bitPattern: sAddr)!.advanced(by: o0),
                    o1 - o0
                )
            }
        } else {
            memcpy(dst, src, count)
        }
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
            if precision == .hdrFloat16,
               document.backdrop == nil,
               document.image.width == pixelW,
               document.image.height == pixelH {
                let order = document.image.bitmapInfo.intersection(.byteOrderMask)
                let isMatchingFloat16 = document.image.bitsPerComponent == 16
                    && document.image.bitsPerPixel == 64
                    && document.image.bitmapInfo.contains(.floatComponents)
                    && document.image.alphaInfo == .premultipliedLast
                    && (order.isEmpty || order == .byteOrder16Little)
                    && (document.image.colorSpace?.name as String?) == (CGColorSpace.extendedLinearDisplayP3 as String)
                if isMatchingFloat16,
                   let data = document.image.dataProvider?.data,
                   let srcPtr = CFDataGetBytePtr(data) {
                    let srcBPR = document.image.bytesPerRow
                    let dstBPR = pixelW * 8
                    let minNeeded = (pixelH - 1) * srcBPR + dstBPR
                    if srcBPR >= dstBPR && CFDataGetLength(data) >= minNeeded {
                        let totalBytes = dstBPR * pixelH
                        let buf = UnsafeMutableRawPointer.allocate(byteCount: totalBytes, alignment: 64)
                        if srcBPR == dstBPR {
                            parallelMemcpy(dst: buf, src: srcPtr, count: totalBytes)
                        } else {
                            for row in 0..<pixelH {
                                memcpy(buf.advanced(by: row * dstBPR), srcPtr.advanced(by: row * srcBPR), dstBPR)
                            }
                        }
                        let f16Info = CGImageAlphaInfo.premultipliedLast.rawValue
                            | CGBitmapInfo.floatComponents.rawValue
                            | CGBitmapInfo.byteOrder16Little.rawValue
                        let drewOverlay: Bool = {
                            guard let fastCG = CGContext(
                                data: buf,
                                width: pixelW,
                                height: pixelH,
                                bitsPerComponent: 16,
                                bytesPerRow: dstBPR,
                                space: outSpace,
                                bitmapInfo: f16Info
                            ) else {
                                return false
                            }
                            fastCG.interpolationQuality = .high
                            drawVectorOverlay(
                                document: document,
                                in: CGRect(x: 0, y: 0, width: pixelW, height: pixelH),
                                cg: fastCG,
                                zoom: document.scale,
                                selectedID: nil
                            )
                            return true
                        }()
                        if drewOverlay {
                            guard let provider = CGDataProvider(
                                dataInfo: buf,
                                data: buf,
                                size: totalBytes,
                                releaseData: { info, _, _ in info?.deallocate() }
                            ) else {
                                buf.deallocate()
                                return nil
                            }
                            guard let raw = CGImage(
                                width: pixelW,
                                height: pixelH,
                                bitsPerComponent: 16,
                                bitsPerPixel: 64,
                                bytesPerRow: dstBPR,
                                space: outSpace,
                                bitmapInfo: CGBitmapInfo(rawValue: f16Info),
                                provider: provider,
                                decode: nil,
                                shouldInterpolate: true,
                                intent: .defaultIntent
                            ) else {
                                return nil
                            }
                            return headroom.map { BitmapContextFactory.attachingHeadroom($0, to: raw) } ?? raw
                        }
                        buf.deallocate()
                    }
                }
            }
            if precision == .sdr8Bit,
               document.backdrop == nil,
               document.image.width == pixelW,
               document.image.height == pixelH {
                let order = document.image.bitmapInfo.intersection(.byteOrderMask)
                let isMatchingRGBA = document.image.bitsPerComponent == 8
                    && document.image.bitsPerPixel == 32
                    && document.image.alphaInfo == .premultipliedLast
                    && (order.isEmpty || order == .byteOrder32Big)
                    && document.image.colorSpace?.name == outSpace.name
                if isMatchingRGBA,
                   let data = document.image.dataProvider?.data,
                   let srcPtr = CFDataGetBytePtr(data) {
                    let srcBPR = document.image.bytesPerRow
                    let dstBPR = pixelW * 4
                    let minNeeded = (pixelH - 1) * srcBPR + dstBPR
                    if srcBPR >= dstBPR && CFDataGetLength(data) >= minNeeded {
                        let totalBytes = dstBPR * pixelH
                        let buf = UnsafeMutableRawPointer.allocate(byteCount: totalBytes, alignment: 64)
                        if srcBPR == dstBPR {
                            parallelMemcpy(dst: buf, src: srcPtr, count: totalBytes)
                        } else {
                            for row in 0..<pixelH {
                                memcpy(buf.advanced(by: row * dstBPR), srcPtr.advanced(by: row * srcBPR), dstBPR)
                            }
                        }
                        let drewOverlay: Bool = {
                            guard let fastCG = CGContext(
                                data: buf,
                                width: pixelW,
                                height: pixelH,
                                bitsPerComponent: 8,
                                bytesPerRow: dstBPR,
                                space: outSpace,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                            ) else {
                                return false
                            }
                            fastCG.interpolationQuality = .high
                            drawVectorOverlay(
                                document: document,
                                in: CGRect(x: 0, y: 0, width: pixelW, height: pixelH),
                                cg: fastCG,
                                zoom: document.scale,
                                selectedID: nil
                            )
                            return true
                        }()
                        if drewOverlay {
                            guard let provider = CGDataProvider(
                                dataInfo: buf,
                                data: buf,
                                size: totalBytes,
                                releaseData: { info, _, _ in info?.deallocate() }
                            ) else {
                                buf.deallocate()
                                return nil
                            }
                            return CGImage(
                                width: pixelW,
                                height: pixelH,
                                bitsPerComponent: 8,
                                bitsPerPixel: 32,
                                bytesPerRow: dstBPR,
                                space: outSpace,
                                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                provider: provider,
                                decode: nil,
                                shouldInterpolate: true,
                                intent: .defaultIntent
                            )
                        }
                        buf.deallocate()
                    }
                }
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

    static func drawSpotlightVeil(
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

    static func draw(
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
            let cr = min(5.0 * zoom, min(r.width, r.height) * 0.18)
            let path = cr > 0.5
                ? continuousRoundedRectPath(r, radius: cr)
                : CGPath(rect: r, transform: nil)
            if annotation.isFilled {
                drawCrispFilledAnnotation(path, color: annotation.color, cg: cg, zoom: zoom, lineJoin: .round)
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
                    lineCap: .round,
                    lineJoin: .round,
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

    static func drawTextAnnotation(_ annotation: Annotation, canvasRect: CGRect, cg: CGContext, zoom: Double) {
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

    static func drawCoreText(_ attrStr: NSAttributedString, in rect: CGRect, cg: CGContext) {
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

    static func appendSmoothQuadraticBezier(_ pts: [CGPoint], to path: CGMutablePath) {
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

    static func drawCounter(_ annotation: Annotation, canvasRect: CGRect, cg: CGContext, zoom: Double) {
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

    struct HighlighterBucketKey: Hashable {
        let isDarkSurface: Bool
        let r: Int
        let g: Int
        let b: Int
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

    static func highlighterClipPath(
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
    static func withElevationShadow(cg: CGContext, zoom: Double, _ draw: () -> Void) {
        withShadow(cg: cg, blur: max(5.0, 7.0 * zoom), offsetY: -max(1.5, 2.5 * zoom), opacity: 0.11, draw)
        withShadow(cg: cg, blur: max(1.5, 2.0 * zoom), offsetY: -max(0.5, 0.8 * zoom), opacity: 0.12, draw)
    }

    /// Builds a smooth continuous-curvature (squircle) rounded rectangle path.
    static func continuousRoundedRectPath(_ rect: CGRect, radius rawRadius: CGFloat) -> CGPath {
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

    public static func fittedTextBounds(text: String, textSize: Double, origin: CGPoint, maxWidth: Double = 600) -> CGRect {
        let content = text.isEmpty ? " " : text
        let measured = (content as NSString).boundingRect(
            with: NSSize(width: max(120.0, maxWidth), height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: NSFont.systemFont(ofSize: textSize, weight: .semibold)]
        )
        return CGRect(x: origin.x, y: origin.y, width: max(36.0, ceil(measured.width) + 6.0), height: max(ceil(textSize * 1.28), ceil(measured.height) + 4.0))
    }

    static func drawFilledWithContrastHalo(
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

    static func withDualShadow(cg: CGContext, zoom: Double, _ draw: () -> Void) {
        withShadow(cg: cg, blur: max(6.0, 10.0 * zoom), offsetY: -max(2.0, 3.0 * zoom), opacity: 0.14) {
            withShadow(cg: cg, blur: max(2.0, 2.5 * zoom), offsetY: -max(0.75, 1.0 * zoom), opacity: 0.16, draw)
        }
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

    static func drawCGImage(_ image: CGImage, in rect: CGRect, cg: CGContext, visibleRect: CGRect? = nil) {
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
