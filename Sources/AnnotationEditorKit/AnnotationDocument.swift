import Accelerate
import CoreFoundationKit
import CoreGraphics
import CoreImage
import Foundation
import ImageProcessingKit

public enum AnnotationDocumentError: LocalizedError {
    case invalidCrop, renderingFailed
    public var errorDescription: String? { self == .invalidCrop ? "裁剪区域无效" : "图像变换失败" }
}

public struct AnnotationDocument: Sendable {
    public struct UncroppedSourceState: Sendable {
        public let image: CGImage
        public let scale: Double
        public let cropOriginInSource: CGPoint
        public let preCropAnnotations: [Annotation]
        public let cropGeneratedSplitIDs: Set<UUID>

        public init(
            image: CGImage,
            scale: Double,
            cropOriginInSource: CGPoint,
            preCropAnnotations: [Annotation] = [],
            cropGeneratedSplitIDs: Set<UUID> = []
        ) {
            self.image = image
            self.scale = scale
            self.cropOriginInSource = cropOriginInSource
            self.preCropAnnotations = preCropAnnotations
            self.cropGeneratedSplitIDs = cropGeneratedSplitIDs
        }
    }

    public var image: CGImage
    public let scale: Double
    public var annotations: [Annotation]
    public var backdrop: BackdropConfig?
    public private(set) var uncroppedSource: UncroppedSourceState?

    public var canResetCrop: Bool { uncroppedSource != nil }

    public init(image: CGImage, scale: Double, annotations: [Annotation] = [], backdrop: BackdropConfig? = nil) {
        self.image = image
        self.scale = scale
        self.annotations = annotations
        self.backdrop = backdrop
    }

    public var baseCanvasSize: CGSize { CGSize(width: Double(image.width) / scale, height: Double(image.height) / scale) }
    public var canvasSize: CGSize {
        let pad = backdrop?.padding ?? 0
        return CGSize(width: baseCanvasSize.width + pad * 2, height: baseCanvasSize.height + pad * 2)
    }
    public var contentBounds: CGRect {
        let inset = backdrop?.padding ?? 0
        return CGRect(origin: CGPoint(x: inset, y: inset), size: baseCanvasSize)
    }

    public func renderPlan(
        selectedID: UUID? = nil,
        hiddenID: UUID? = nil,
        isVisible: ((Annotation) -> Bool)? = nil,
        isSelectionVisible: ((Annotation) -> Bool)? = nil
    ) -> AnnotationRenderPlan {
        AnnotationRenderPlan(
            annotations: annotations,
            selectedID: selectedID,
            hiddenID: hiddenID,
            isVisible: isVisible,
            isSelectionVisible: isSelectionVisible
        )
    }

    public var annotationsInSemanticDrawOrder: [Annotation] {
        renderPlan().drawOrder
    }

    public func hitTestAnnotation(at point: CGPoint, matching kind: AnnotationKind? = nil) -> Annotation? {
        if backdrop != nil, !contentBounds.contains(point) { return nil }
        return renderPlan().hitTest(at: point, matching: kind, excludeBackgroundEffects: false)
    }

    public func hitTestForegroundAnnotation(at point: CGPoint) -> Annotation? {
        if backdrop != nil, !contentBounds.contains(point) { return nil }
        return renderPlan().hitTest(at: point, matching: nil, excludeBackgroundEffects: true)
    }

    public func nextCounterNumber() -> Int {
        (annotations.compactMap { if case .counter(let number, _) = $0.payload { number } else { nil } }.max() ?? 0) + 1
    }

    @discardableResult
    public mutating func removeAnnotationAndCompactCounters(id: UUID) -> Annotation? {
        guard let idx = annotations.firstIndex(where: { $0.id == id }) else { return nil }
        let removed = annotations[idx]
        let removedNumber = if case .counter(let number, _) = removed.payload { number } else { 0 }
        var shouldCompact = false
        if removed.kind == .counter {
            let nums = annotations.compactMap { if case .counter(let number, _) = $0.payload { number } else { nil } }
            if let minVal = nums.min(), let maxVal = nums.max() {
                let unique = Set(nums)
                shouldCompact = unique.count == nums.count && (maxVal - minVal + 1 == nums.count)
            }
        }
        annotations.remove(at: idx)
        if shouldCompact {
            for i in annotations.indices {
                guard case .counter(let number, let diameter) = annotations[i].payload, number > removedNumber else { continue }
                annotations[i].payload = .counter(number: max(1, number - 1), customDiameter: diameter)
            }
        }
        return removed
    }

    public mutating func rotateClockwise() throws {
        try rotateClockwise(using: Self.defaultRotateCGImage)
    }

    internal mutating func rotateClockwise(using rotateImage: (CGImage) -> CGImage?) throws {
        let oldSize = canvasSize
        let oldCroppedH = Double(image.height) / scale
        guard let rotated = rotateImage(image) else {
            throw AnnotationDocumentError.renderingFailed
        }

        let rotatedUncroppedSource: UncroppedSourceState?
        if let src = uncroppedSource {
            guard let rotatedSrc = rotateImage(src.image) else {
                throw AnnotationDocumentError.renderingFailed
            }
            let srcBaseSize = CGSize(
                width: Double(src.image.width) / src.scale,
                height: Double(src.image.height) / src.scale
            )
            let rotatedOrigin = CGPoint(
                x: max(0, srcBaseSize.height - (src.cropOriginInSource.y + oldCroppedH)),
                y: max(0, src.cropOriginInSource.x)
            )
            let rotatedPreCropAnnotations = src.preCropAnnotations.map {
                Self.rotatedAnnotation($0, canvasSize: srcBaseSize)
            }
            rotatedUncroppedSource = UncroppedSourceState(
                image: rotatedSrc,
                scale: src.scale,
                cropOriginInSource: rotatedOrigin,
                preCropAnnotations: rotatedPreCropAnnotations,
                cropGeneratedSplitIDs: src.cropGeneratedSplitIDs
            )
        } else {
            rotatedUncroppedSource = nil
        }

        let rotatedAnnotations = annotations.map {
            Self.rotatedAnnotation($0, canvasSize: oldSize)
        }

        self.image = rotated
        self.uncroppedSource = rotatedUncroppedSource
        self.annotations = rotatedAnnotations
    }

    private static func rotatedAnnotation(_ ann: Annotation, canvasSize oldSize: CGSize) -> Annotation {
        var copy = ann
        if ann.kind == .text {
            let b = ann.bounds
            let nc = CGPoint(x: oldSize.height - b.midY, y: b.midX)
            copy.start = CGPoint(x: nc.x - b.width / 2, y: nc.y - b.height / 2)
            copy.end = CGPoint(x: nc.x + b.width / 2, y: nc.y + b.height / 2)
        } else {
            copy.start = CGPoint(x: oldSize.height - ann.start.y, y: ann.start.x)
            copy.end = CGPoint(x: oldSize.height - ann.end.y, y: ann.end.x)
        }
        let rotatedPoint = { (point: CGPoint) in CGPoint(x: oldSize.height - point.y, y: point.x) }
        switch ann.payload {
        case .arrow(let controlPoint, let style):
            copy.payload = .arrow(controlPoint: controlPoint.map(rotatedPoint), style: style)
        case .freehand(let points, let style, let extraStrokes):
            copy.payload = .freehand(
                points: points.map(rotatedPoint), style: style,
                extraStrokes: extraStrokes.map { $0.map(rotatedPoint) }
            )
        case .highlighter(let points, let style, let highlightRects):
            copy.payload = .highlighter(
                points: points.map(rotatedPoint), style: style,
                highlightRects: highlightRects.map {
                    CGRect(x: oldSize.height - $0.maxY, y: $0.minX, width: $0.height, height: $0.width)
                }
            )
        case .rectangle, .ellipse, .text, .counter, .blur, .magnifier, .spotlight:
            break
        }
        return copy
    }

    private static func defaultRotateCGImage(_ source: CGImage) -> CGImage? {
        let srcW = source.width
        let srcH = source.height
        guard srcW > 0, srcH > 0 else { return nil }
        let newW = srcH
        let newH = srcW
        let precision = BitmapContextFactory.resolvedPrecision(for: source)
        let cs = precision == .hdrFloat16
            ? BitmapContextFactory.extendedLinearDisplayP3
            : AnnotationRenderer.resolvedOutputColorSpace(for: source)

        if precision == .hdrFloat16 {
            let order = source.bitmapInfo.intersection(.byteOrderMask)
            if source.bitsPerComponent == 16,
               source.bitsPerPixel == 64,
               source.bitmapInfo.contains(.floatComponents),
               (order == .byteOrder16Little || order.isEmpty),
               let srcData = source.dataProvider?.data,
               let srcBase = CFDataGetBytePtr(srcData) {
                let srcBPR = source.bytesPerRow
                let needed = (srcH - 1) * srcBPR + srcW * 8
                if srcBPR >= srcW * 8, CFDataGetLength(srcData) >= needed {
                    let dstBPR = newW * 8
                    let dstBytes = dstBPR * newH
                    let dstPtr = UnsafeMutableRawPointer.allocate(byteCount: dstBytes, alignment: 64)
                    let tile = 16
                    if srcW &* srcH >= 262_144 {
                        let tilesY = (srcH + tile - 1) / tile
                        let stripes = min(8, max(1, tilesY))
                        let srcAddr = UInt(bitPattern: srcBase)
                        let dstAddr = UInt(bitPattern: dstPtr)
                        DispatchQueue.concurrentPerform(iterations: stripes) { stripe in
                            let ti0 = (stripe * tilesY) / stripes
                            let ti1 = ((stripe + 1) * tilesY) / stripes
                            let sBase = UnsafePointer<UInt8>(bitPattern: srcAddr)!
                            let d64 = UnsafeMutablePointer<UInt64>(bitPattern: dstAddr)!
                            for ti in ti0..<ti1 {
                                let by = ti &* tile
                                let yEnd = min(srcH, by &+ tile)
                                var bx = 0
                                while bx < srcW {
                                    let xEnd = min(srcW, bx &+ tile)
                                    for y in by..<yEnd {
                                        let srcRow = UnsafeRawPointer(sBase.advanced(by: y &* srcBPR))
                                            .assumingMemoryBound(to: UInt64.self)
                                        let dstX = srcH &- 1 &- y
                                        for x in bx..<xEnd {
                                            d64[x &* newW &+ dstX] = srcRow[x]
                                        }
                                    }
                                    bx &+= tile
                                }
                            }
                        }
                    } else {
                        let dst64 = dstPtr.assumingMemoryBound(to: UInt64.self)
                        var by = 0
                        while by < srcH {
                            let yEnd = min(srcH, by &+ tile)
                            var bx = 0
                            while bx < srcW {
                                let xEnd = min(srcW, bx &+ tile)
                                for y in by..<yEnd {
                                    let srcRow = UnsafeRawPointer(srcBase.advanced(by: y &* srcBPR))
                                        .assumingMemoryBound(to: UInt64.self)
                                    let dstX = srcH &- 1 &- y
                                    for x in bx..<xEnd {
                                        dst64[x &* newW &+ dstX] = srcRow[x]
                                    }
                                }
                                bx &+= tile
                            }
                            by &+= tile
                        }
                    }
                    _ = srcData
                    if let provider = CGDataProvider(
                        dataInfo: dstPtr,
                        data: dstPtr,
                        size: dstBytes,
                        releaseData: { info, _, _ in info?.deallocate() }
                    ),
                    let rotated = CGImage(
                        width: newW,
                        height: newH,
                        bitsPerComponent: 16,
                        bitsPerPixel: 64,
                        bytesPerRow: dstBPR,
                        space: source.colorSpace ?? cs,
                        bitmapInfo: source.bitmapInfo,
                        provider: provider,
                        decode: nil,
                        shouldInterpolate: true,
                        intent: source.renderingIntent
                    ) {
                        return source.contentHeadroom > 1.001
                            ? BitmapContextFactory.attachingHeadroom(source.contentHeadroom, to: rotated)
                            : rotated
                    }
                    dstPtr.deallocate()
                }
            }
            guard let cg = BitmapContextFactory.makeContext(width: newW, height: newH, precision: .hdrFloat16) else {
                return nil
            }
            cg.interpolationQuality = .high
            cg.translateBy(x: 0, y: CGFloat(newH))
            cg.rotate(by: -.pi / 2)
            cg.draw(source, in: CGRect(x: 0, y: 0, width: srcW, height: srcH))
            return BitmapContextFactory.makeCGImage(
                from: cg,
                headroom: source.contentHeadroom > 1.001 ? source.contentHeadroom : nil
            )
        }

        if source.bitsPerComponent == 8,
           source.bitsPerPixel == 32,
           source.colorSpace?.model == .rgb,
           let srcData = source.dataProvider?.data,
           let srcBase = CFDataGetBytePtr(srcData) {
            let srcBPR = source.bytesPerRow
            let needed = (srcH - 1) * srcBPR + srcW * 4
            if srcBPR >= srcW * 4, CFDataGetLength(srcData) >= needed {
                let dstBPR = newW * 4
                let dstBytes = dstBPR * newH
                let dstPtr = UnsafeMutableRawPointer.allocate(byteCount: dstBytes, alignment: 64)
                var srcBuf = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: srcBase),
                    height: vImagePixelCount(srcH),
                    width: vImagePixelCount(srcW),
                    rowBytes: srcBPR
                )
                var dstBuf = vImage_Buffer(
                    data: dstPtr,
                    height: vImagePixelCount(newH),
                    width: vImagePixelCount(newW),
                    rowBytes: dstBPR
                )
                var bg: [UInt8] = [0, 0, 0, 0]
                let err = vImageRotate90_ARGB8888(
                    &srcBuf,
                    &dstBuf,
                    UInt8(kRotate90DegreesClockwise),
                    &bg,
                    vImage_Flags(kvImageNoFlags)
                )
                if err == kvImageNoError,
                   let provider = CGDataProvider(
                       dataInfo: nil,
                       data: dstPtr,
                       size: dstBytes,
                       releaseData: { _, ptr, _ in ptr.deallocate() }
                   ),
                   let rotated = CGImage(
                       width: newW,
                       height: newH,
                       bitsPerComponent: 8,
                       bitsPerPixel: 32,
                       bytesPerRow: dstBPR,
                       space: cs,
                       bitmapInfo: source.bitmapInfo,
                       provider: provider,
                       decode: nil,
                       shouldInterpolate: true,
                       intent: source.renderingIntent
                   ) {
                    return rotated
                }
                if err != kvImageNoError {
                    dstPtr.deallocate()
                }
            }
        }

        guard let cg = CGContext(
            data: nil,
            width: newW,
            height: newH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        cg.interpolationQuality = .high
        cg.translateBy(x: 0, y: CGFloat(newH))
        cg.rotate(by: -.pi / 2)
        cg.draw(source, in: CGRect(x: 0, y: 0, width: srcW, height: srcH))
        return cg.makeImage()
    }

    public mutating func crop(to rect: CGRect) throws {
        let oldInset = backdrop?.padding ?? 0
        let baseRect = rect.offsetBy(dx: -oldInset, dy: -oldInset)
        guard baseRect.width > 1, baseRect.height > 1, baseRect.minX >= 0, baseRect.minY >= 0,
              baseRect.maxX <= baseCanvasSize.width + 0.5, baseRect.maxY <= baseCanvasSize.height + 0.5,
              let crop = PixelCropper.cropRect(localRect: ScreenRect(x: baseRect.minX, y: baseRect.minY, width: baseRect.width, height: baseRect.height), scale: scale, imageWidth: image.width, imageHeight: image.height),
              let cropped = image.cropping(to: CGRect(x: crop.x, y: crop.y, width: crop.width, height: crop.height)) else {
            throw AnnotationDocumentError.invalidCrop
        }
        let newBase = CGSize(width: Double(cropped.width) / scale, height: Double(cropped.height) / scale)
        let adaptedBackdrop = backdrop?.adapted(for: newBase)
        let delta = CGVector(dx: (adaptedBackdrop?.padding ?? 0) - oldInset - Double(crop.x) / scale, dy: (adaptedBackdrop?.padding ?? 0) - oldInset - Double(crop.y) / scale)

        let nextPreCropAnnotations: [Annotation]
        let existingSplitIDs: Set<UUID>
        if let existing = uncroppedSource {
            let existingPreIDs = Set(existing.preCropAnnotations.map(\.id))
            let toBaseDelta = CGVector(
                dx: existing.cropOriginInSource.x - oldInset,
                dy: existing.cropOriginInSource.y - oldInset
            )
            let newlyCaptured = annotations.compactMap { ann -> Annotation? in
                guard !existingPreIDs.contains(ann.id),
                      !existing.cropGeneratedSplitIDs.contains(ann.id) else {
                    return nil
                }
                var copy = ann
                copy.translate(by: toBaseDelta)
                return copy
            }
            nextPreCropAnnotations = existing.preCropAnnotations + newlyCaptured
            existingSplitIDs = existing.cropGeneratedSplitIDs
        } else {
            let toBaseDelta = CGVector(dx: -oldInset, dy: -oldInset)
            nextPreCropAnnotations = annotations.map { ann in
                var copy = ann
                copy.translate(by: toBaseDelta)
                return copy
            }
            existingSplitIDs = []
        }

        var newlyGeneratedSplitIDs: Set<UUID> = []
        let croppedAnnotations: [Annotation] = annotations.flatMap { ann -> [Annotation] in
            switch ann.kind {
            case .freehand, .highlighter:
                if case .highlighter(let points, let style, let highlightRects) = ann.payload, !highlightRects.isEmpty {
                    let survivingRects = highlightRects.compactMap { r -> CGRect? in
                        let clipped = r.intersection(rect)
                        guard !clipped.isNull, clipped.width > 1, clipped.height > 1 else { return nil }
                        return clipped.offsetBy(dx: delta.dx, dy: delta.dy)
                    }
                    guard !survivingRects.isEmpty else { return [] }
                    var c = ann
                    c.payload = .highlighter(points: points, style: style, highlightRects: survivingRects)
                    let u = survivingRects.dropFirst().reduce(survivingRects[0]) { $0.union($1) }
                    c.start = u.origin
                    c.end = CGPoint(x: u.maxX, y: u.maxY)
                    return [c]
                }
                let points: [CGPoint] = switch ann.payload {
                case .freehand(let points, _, _), .highlighter(let points, _, _): points
                default: []
                }
                let extraStrokes: [[CGPoint]] = if case .freehand(_, _, let strokes) = ann.payload { strokes } else { [] }
                if extraStrokes.isEmpty {
                    guard !points.isEmpty else { return [] }
                    if points.count == 1 {
                        guard rect.contains(points[0]) else { return [] }
                        var c = ann
                        c.translate(by: delta)
                        return [c]
                    }
                    let segments = Self.clipPolyline(points, to: rect, delta: delta)
                    return segments.enumerated().map { idx, t in
                        let segID: UUID
                        if idx == 0 {
                            segID = ann.id
                        } else {
                            segID = UUID()
                            newlyGeneratedSplitIDs.insert(segID)
                        }
                        let payload: AnnotationPayload = switch ann.payload {
                        case .freehand(_, let style, _):
                            .freehand(points: t, style: style, extraStrokes: [])
                        case .highlighter(_, let style, _):
                            .highlighter(points: t, style: style, highlightRects: [])
                        default:
                            ann.payload
                        }
                        return Annotation(
                            id: segID,
                            start: t[0],
                            end: t[t.count - 1],
                            color: ann.color,
                            lineWidth: ann.lineWidth,
                            payload: payload
                        )
                    }
                } else {
                    let allStrokes = ([points] + extraStrokes).filter { !$0.isEmpty }
                    let surviving = allStrokes.flatMap { stroke -> [[CGPoint]] in
                        if stroke.count == 1 {
                            return rect.contains(stroke[0]) ? [[CGPoint(x: stroke[0].x + delta.dx, y: stroke[0].y + delta.dy)]] : []
                        }
                        return Self.clipPolyline(stroke, to: rect, delta: delta)
                    }
                    guard let firstStroke = surviving.first, let firstPt = firstStroke.first, let lastPt = surviving.last?.last else { return [] }
                    var c = ann
                    if case .freehand(_, let style, _) = c.payload {
                        c.payload = .freehand(points: firstStroke, style: style, extraStrokes: Array(surviving.dropFirst()))
                    }
                    c.start = firstPt
                    c.end = lastPt
                    return [c]
                }
            case .arrow:
                if case .arrow(let cp, _) = ann.payload, let cp {
                    let steps = 64
                    let samples = ArrowGeometry.sampleCurve(start: ann.start, controlPoint: cp, end: ann.end, steps: steps)
                    var tMin: Double?
                    var tMax: Double?
                    for idx in 0..<steps {
                        let p0 = samples[idx], p1 = samples[idx + 1]
                        guard let clipped = Self.clipSegment(p0, p1, to: rect) else { continue }
                        let segDx = p1.x - p0.x, segDy = p1.y - p0.y
                        let segLenSq = segDx * segDx + segDy * segDy
                        let u0 = segLenSq > 1e-12 ? max(0, min(1, ((clipped.0.x - p0.x) * segDx + (clipped.0.y - p0.y) * segDy) / segLenSq)) : 0
                        let u1 = segLenSq > 1e-12 ? max(0, min(1, ((clipped.1.x - p0.x) * segDx + (clipped.1.y - p0.y) * segDy) / segLenSq)) : 1
                        let gt0 = (Double(idx) + u0) / Double(steps)
                        let gt1 = (Double(idx) + u1) / Double(steps)
                        tMin = tMin.map { min($0, gt0) } ?? gt0
                        tMax = tMax.map { max($0, gt1) } ?? gt1
                    }
                    guard let a = tMin, let b = tMax, b > a + 1e-4 else { return [] }
                    let sub = ArrowGeometry.subcurve(start: ann.start, controlPoint: cp, end: ann.end, t0: a, t1: b)
                    let clampedStart = CGPoint(x: max(rect.minX, min(rect.maxX, sub.start.x)), y: max(rect.minY, min(rect.maxY, sub.start.y)))
                    let clampedEnd = CGPoint(x: max(rect.minX, min(rect.maxX, sub.end.x)), y: max(rect.minY, min(rect.maxY, sub.end.y)))
                    guard hypot(clampedEnd.x - clampedStart.x, clampedEnd.y - clampedStart.y) >= 1.0 else { return [] }
                    var c = ann
                    c.start = CGPoint(x: clampedStart.x + delta.dx, y: clampedStart.y + delta.dy)
                    if case .arrow(_, let style) = c.payload {
                        c.payload = .arrow(
                            controlPoint: CGPoint(x: sub.controlPoint.x + delta.dx, y: sub.controlPoint.y + delta.dy),
                            style: style
                        )
                    }
                    c.end = CGPoint(x: clampedEnd.x + delta.dx, y: clampedEnd.y + delta.dy)
                    return [c]
                }
                guard let clipped = Self.clipSegment(ann.start, ann.end, to: rect), hypot(clipped.1.x - clipped.0.x, clipped.1.y - clipped.0.y) >= 1.0 else { return [] }
                var c = ann
                c.start = CGPoint(x: clipped.0.x + delta.dx, y: clipped.0.y + delta.dy)
                c.end = CGPoint(x: clipped.1.x + delta.dx, y: clipped.1.y + delta.dy)
                return [c]
            case .blur, .spotlight:
                let clipped = ann.bounds.intersection(rect)
                guard !clipped.isNull, clipped.width >= 1, clipped.height >= 1 else { return [] }
                var c = ann
                c.start = CGPoint(x: clipped.minX + delta.dx, y: clipped.minY + delta.dy)
                c.end = CGPoint(x: clipped.maxX + delta.dx, y: clipped.maxY + delta.dy)
                return [c]
            case .counter, .magnifier:
                let b = ann.bounds, r = min(b.width, b.height) / 2
                let cx = max(rect.minX, min(b.midX, rect.maxX)), cy = max(rect.minY, min(b.midY, rect.maxY))
                guard ((b.midX - cx) * (b.midX - cx) + (b.midY - cy) * (b.midY - cy)) <= r * r else { return [] }
                var c = ann
                c.translate(by: delta)
                return [c]
            case .rectangle, .ellipse, .text:
                guard ann.bounds.intersects(rect) else { return [] }
                var c = ann
                c.translate(by: delta)
                return [c]
            }
        }
        let stepOrigin = CGPoint(x: Double(crop.x) / scale, y: Double(crop.y) / scale)
        let mergedOrigin = uncroppedSource.map {
            CGPoint(x: $0.cropOriginInSource.x + stepOrigin.x, y: $0.cropOriginInSource.y + stepOrigin.y)
        } ?? stepOrigin
        uncroppedSource = UncroppedSourceState(
            image: uncroppedSource?.image ?? image,
            scale: uncroppedSource?.scale ?? scale,
            cropOriginInSource: mergedOrigin,
            preCropAnnotations: nextPreCropAnnotations,
            cropGeneratedSplitIDs: existingSplitIDs.union(newlyGeneratedSplitIDs)
        )
        annotations = croppedAnnotations
        image = cropped
        backdrop = adaptedBackdrop
    }

    public mutating func resetCrop() {
        guard let src = uncroppedSource else { return }
        let oldInset = backdrop?.padding ?? 0
        let restoredBase = CGSize(width: Double(src.image.width) / src.scale, height: Double(src.image.height) / src.scale)
        let adaptedBackdrop = backdrop?.adapted(for: restoredBase)
        let newInset = adaptedBackdrop?.padding ?? 0
        let delta = CGVector(
            dx: src.cropOriginInSource.x + (newInset - oldInset),
            dy: src.cropOriginInSource.y + (newInset - oldInset)
        )
        let translatedPost = annotations.map { ann in
            var c = ann
            c.translate(by: delta)
            return c
        }
        let preCropIDs = Set(src.preCropAnnotations.map(\.id))
        let preOffset = CGVector(dx: newInset, dy: newInset)
        let restoredPre = src.preCropAnnotations.map { ann in
            var c = ann
            c.translate(by: preOffset)
            return c
        }
        let survivingPost = translatedPost.filter {
            !preCropIDs.contains($0.id) && !src.cropGeneratedSplitIDs.contains($0.id)
        }
        annotations = restoredPre + survivingPost
        image = src.image
        backdrop = adaptedBackdrop
        uncroppedSource = nil
    }

    private static func clipPolyline(_ pts: [CGPoint], to rect: CGRect, delta: CGVector) -> [[CGPoint]] {
        guard pts.count >= 2 else { return [] }
        var segments: [[CGPoint]] = [], run: [CGPoint] = []
        for idx in 0..<(pts.count - 1) {
            if let clipped = clipSegment(pts[idx], pts[idx + 1], to: rect) {
                if let last = run.last, hypot(last.x - clipped.0.x, last.y - clipped.0.y) < 0.001 {
                    run.append(clipped.1)
                } else {
                    if run.count >= 2 { segments.append(run) }
                    run = [clipped.0, clipped.1]
                }
            } else {
                if run.count >= 2 { segments.append(run) }
                run = []
            }
        }
        if run.count >= 2 { segments.append(run) }
        return segments.map { seg in
            seg.map { CGPoint(x: $0.x + delta.dx, y: $0.y + delta.dy) }
        }
    }

    private static func clipSegment(_ p0: CGPoint, _ p1: CGPoint, to rect: CGRect) -> (CGPoint, CGPoint)? {
        let dx = p1.x - p0.x, dy = p1.y - p0.y
        var t0 = 0.0, t1 = 1.0
        for (p, q) in [(-dx, p0.x - rect.minX), (dx, rect.maxX - p0.x), (-dy, p0.y - rect.minY), (dy, rect.maxY - p0.y)] {
            if abs(p) < 1e-12 { if q < 0 { return nil } }
            else {
                let r = q / p
                if p < 0 {
                    if r > t1 { return nil }
                    if r > t0 { t0 = r }
                } else {
                    if r < t0 { return nil }
                    if r < t1 { t1 = r }
                }
            }
        }
        return (CGPoint(x: p0.x + t0 * dx, y: p0.y + t0 * dy), CGPoint(x: p0.x + t1 * dx, y: p0.y + t1 * dy))
    }
}
