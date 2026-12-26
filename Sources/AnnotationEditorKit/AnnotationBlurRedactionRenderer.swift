import CoreFoundationKit
import CoreGraphics
import Foundation
import ImageProcessingKit

internal enum AnnotationBlurRedactionRenderer {
    private typealias RGBTriplet = AnnotationRedactionSampling.RGBTriplet

    static func blurPixelRectAndImage(
        for annotation: Annotation,
        document: AnnotationDocument,
        imageFingerprint: CGImageContentFingerprint? = nil
    ) -> (CGRect, CGImage)? {
        if ArchitectureFlags.typedAnnotationEnabled, case .blur(let style, let nonce) = annotation.payload {
            return blurPixelRectAndImage(
                bounds: annotation.bounds,
                style: style,
                redactionNonce: nonce,
                document: document,
                imageFingerprint: imageFingerprint
            )
        }
        return blurPixelRectAndImage(
            bounds: annotation.bounds,
            style: annotation.blurStyle,
            redactionNonce: annotation.redactionNonce,
            document: document,
            imageFingerprint: imageFingerprint
        )
    }

    static func blurPixelRectAndImage(
        bounds: CGRect,
        style: BlurStyle,
        redactionNonce: UInt64,
        document: AnnotationDocument,
        imageFingerprint: CGImageContentFingerprint? = nil
    ) -> (CGRect, CGImage)? {
        let padding = document.backdrop?.padding ?? 0
        let baseBounds = bounds.offsetBy(dx: -padding, dy: -padding)
        let scale = document.scale
        let minX = max(0, floor(baseBounds.minX * scale))
        let minY = max(0, floor(baseBounds.minY * scale))
        let maxX = min(Double(document.image.width), ceil(baseBounds.maxX * scale))
        let maxY = min(Double(document.image.height), ceil(baseBounds.maxY * scale))
        let pixelRect = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        guard pixelRect.width > 0, pixelRect.height > 0 else { return nil }
        let precision = BitmapContextFactory.resolvedPrecision(for: document.image)
        let cacheNonce: UInt64 = style == .syntheticMosaic ? redactionNonce : 0
        guard let outputImage = SharedRenderResources.cachedBlurImage(
            for: document.image,
            fingerprint: imageFingerprint,
            pixelRect: pixelRect,
            scale: scale,
            blurStyle: style,
            redactionNonce: cacheNonce,
            precision: precision,
            produce: {
                makeZeroLeakRedactionImage(
                    for: document.image,
                    pixelRect: pixelRect,
                    scale: scale,
                    style: style,
                    nonce: redactionNonce
                )
            }
        ) else { return nil }
        return (pixelRect, outputImage)
    }

    static func drawBlurLegacy(
        _ annotation: Annotation,
        document: AnnotationDocument,
        imageFingerprint: CGImageContentFingerprint? = nil,
        canvasRect: CGRect,
        cg: CGContext,
        zoom: Double
    ) {
        drawBlur(
            bounds: annotation.bounds,
            style: annotation.blurStyle,
            redactionNonce: annotation.redactionNonce,
            document: document,
            imageFingerprint: imageFingerprint,
            canvasRect: canvasRect,
            cg: cg,
            zoom: zoom
        )
    }

    static func drawBlur(
        bounds: CGRect,
        style: BlurStyle,
        redactionNonce: UInt64,
        document: AnnotationDocument,
        imageFingerprint: CGImageContentFingerprint? = nil,
        canvasRect: CGRect,
        cg: CGContext,
        zoom: Double
    ) {
        let padding = document.backdrop?.padding ?? 0
        let scale = document.scale
        guard let (pixelRect, outputImage) = blurPixelRectAndImage(
            bounds: bounds,
            style: style,
            redactionNonce: redactionNonce,
            document: document,
            imageFingerprint: imageFingerprint
        ) else { return }
        let drawRect = CGRect(
            x: pixelRect.minX / scale + padding,
            y: pixelRect.minY / scale + padding,
            width: pixelRect.width / scale,
            height: pixelRect.height / scale
        )
        AnnotationRenderer.drawCGImage(outputImage, in: AnnotationRenderer.appRect(drawRect, canvasRect: canvasRect, zoom: zoom), cg: cg)
    }

    static func makeZeroLeakRedactionImage(
        for image: CGImage,
        pixelRect: CGRect,
        scale: Double,
        style: BlurStyle,
        nonce: UInt64
    ) -> CGImage? {
        let outW = max(1, Int(pixelRect.width.rounded()))
        let outH = max(1, Int(pixelRect.height.rounded()))
        let precision = BitmapContextFactory.resolvedPrecision(for: image)
        let isHDR = (precision == .hdrFloat16)
        let colorSpace = isHDR ? BitmapContextFactory.extendedLinearDisplayP3 : AnnotationRenderer.resolvedOutputColorSpace(for: image)
        guard let ctx = BitmapContextFactory.makeContext(
            width: outW,
            height: outH,
            precision: precision,
            colorSpace: colorSpace,
            alphaInfo: .premultipliedLast
        ), let rawData = ctx.data else { return nil }

        let effectiveScale = max(1.0, scale)
        let logW = Double(outW) / effectiveScale
        let logH = Double(outH) / effectiveScale
        let minDim = min(logW, logH)
        let maxDim = max(logW, logH)
        let isCompactSquare = (minDim >= 32.0 && maxDim / max(1.0, minDim) <= 1.65)
        let safeBasePx = 30.0 * effectiveScale
        var cols = max(1, Int(floor(Double(outW) / safeBasePx)))
        var rows = max(1, Int(floor(Double(outH) / safeBasePx)))
        if isCompactSquare {
            cols = max(2, cols)
            rows = max(2, rows)
        }

        switch style {
        case .syntheticMosaic:
            renderSyntheticMosaic(
                from: image, pixelRect: pixelRect, cols: cols, rows: rows,
                outW: outW, outH: outH, logW: logW, logH: logH, minDim: minDim,
                nonce: nonce, isHDR: isHDR, ctx: ctx, rawData: rawData
            )
        case .cleanMatte:
            renderCleanMatte(
                from: image, pixelRect: pixelRect, cols: cols, rows: rows,
                outW: outW, outH: outH, logW: logW, logH: logH,
                effectiveScale: effectiveScale, isHDR: isHDR, ctx: ctx, rawData: rawData
            )
        }

        let headroom: Float? = (isHDR && image.contentHeadroom > 1.001) ? image.contentHeadroom : nil
        return BitmapContextFactory.makeCGImage(from: ctx, headroom: headroom)
    }

    private static func renderSyntheticMosaic(
        from image: CGImage,
        pixelRect: CGRect,
        cols: Int,
        rows: Int,
        outW: Int,
        outH: Int,
        logW: Double,
        logH: Double,
        minDim: Double,
        nonce: UInt64,
        isHDR: Bool,
        ctx: CGContext,
        rawData: UnsafeMutableRawPointer
    ) {
        let sampled = AnnotationRedactionSampling.computeBlockMedianColors(from: image, pixelRect: pixelRect, cols: cols, rows: rows)
        let grid: [RGBTriplet] = sampled.tiles.map {
            AnnotationRedactionSampling.convertColor($0, sourceLinear: sampled.isLinear, targetHDR: isHDR)
        }
        let targetTilePt = min(32.0, max(12.0, minDim * 0.52))
        let mosaicCols = max(logW >= 24.0 ? 2 : 1, Int((logW / targetTilePt).rounded()))
        let mosaicRows = max(logH >= 24.0 ? 2 : 1, Int((logH / targetTilePt).rounded()))
        let seed = nonce == 0 ? 1 : nonce
        let invOutW = 1.0 / Double(outW)
        let invOutH = 1.0 / Double(outH)

        @inline(__always)
        func shadeMosaicTile(u: Double, v: Double, xi: Int, yi: Int) -> RGBTriplet {
            let bg = AnnotationRedactionSampling.sampleNearest(grid, cols: cols, rows: rows, u: u, v: v)
            let h = AnnotationRedactionSampling.hash2D(seed, xi, yi)
            let lum = 0.2126 * bg.r + 0.7152 * bg.g + 0.0722 * bg.b
            if isHDR {
                let hiPull = AnnotationRedactionSampling.smoothstep(0.55, 1.0, lum)
                let loPush = AnnotationRedactionSampling.smoothstep(0.03, 0.0, lum)
                let scaleFactor = 1.0 - 0.08 * hiPull + h * (0.068 + 0.015 * hiPull)
                let neutralLift = (0.014 + h * 0.009) * loPush
                return (max(0.0, bg.r * scaleFactor + neutralLift), max(0.0, bg.g * scaleFactor + neutralLift), max(0.0, bg.b * scaleFactor + neutralLift))
            }
            let hiPull = AnnotationRedactionSampling.smoothstep(0.72, 1.0, lum)
            let loPush = AnnotationRedactionSampling.smoothstep(0.18, 0.0, lum)
            let scaleFactor = 1.0 - 0.10 * hiPull + h * (0.068 + 0.018 * hiPull)
            let neutralLift = (0.055 + h * 0.035) * loPush
            return (max(0.0, bg.r * scaleFactor + neutralLift), max(0.0, bg.g * scaleFactor + neutralLift), max(0.0, bg.b * scaleFactor + neutralLift))
        }

        if isHDR {
            let rowWords = ctx.bytesPerRow / 2
            let outWords = rawData.assumingMemoryBound(to: UInt16.self)
            let alphaBits = Float16(1.0).bitPattern
            for yi in 0..<mosaicRows {
                let y0 = (yi * outH) / mosaicRows, y1 = ((yi + 1) * outH) / mosaicRows
                let v = (Double(y0 + y1) * 0.5) * invOutH
                for xi in 0..<mosaicCols {
                    let x0 = (xi * outW) / mosaicCols, x1 = ((xi + 1) * outW) / mosaicCols
                    let u = (Double(x0 + x1) * 0.5) * invOutW
                    let c = shadeMosaicTile(u: u, v: v, xi: xi, yi: yi)
                    let rBits = Float16(max(0.0, c.r)).bitPattern
                    let gBits = Float16(max(0.0, c.g)).bitPattern
                    let bBits = Float16(max(0.0, c.b)).bitPattern
                    for y in y0..<y1 {
                        let rowOff = y &* rowWords
                        for x in x0..<x1 {
                            let off = rowOff &+ x &* 4
                            outWords[off] = rBits; outWords[off &+ 1] = gBits; outWords[off &+ 2] = bBits; outWords[off &+ 3] = alphaBits
                        }
                    }
                }
            }
        } else {
            let bpr = ctx.bytesPerRow
            let outBytes = rawData.assumingMemoryBound(to: UInt8.self)
            for yi in 0..<mosaicRows {
                let y0 = (yi * outH) / mosaicRows, y1 = ((yi + 1) * outH) / mosaicRows
                let v = (Double(y0 + y1) * 0.5) * invOutH
                for xi in 0..<mosaicCols {
                    let x0 = (xi * outW) / mosaicCols, x1 = ((xi + 1) * outW) / mosaicCols
                    let u = (Double(x0 + x1) * 0.5) * invOutW
                    let c = shadeMosaicTile(u: u, v: v, xi: xi, yi: yi)
                    let rByte = UInt8(min(255.0, max(0.0, (c.r * 255.0).rounded())))
                    let gByte = UInt8(min(255.0, max(0.0, (c.g * 255.0).rounded())))
                    let bByte = UInt8(min(255.0, max(0.0, (c.b * 255.0).rounded())))
                    for y in y0..<y1 {
                        let rowOff = y &* bpr
                        for x in x0..<x1 {
                            let off = rowOff &+ x &* 4
                            outBytes[off] = rByte; outBytes[off &+ 1] = gByte; outBytes[off &+ 2] = bByte; outBytes[off &+ 3] = 255
                        }
                    }
                }
            }
        }
    }

    private static func renderCleanMatte(
        from image: CGImage,
        pixelRect: CGRect,
        cols: Int,
        rows: Int,
        outW: Int,
        outH: Int,
        logW: Double,
        logH: Double,
        effectiveScale: Double,
        isHDR: Bool,
        ctx: CGContext,
        rawData: UnsafeMutableRawPointer
    ) {
        // .cleanMatte (无痕抹除, F1): Flat-Surface 4-Cardinal Consensus + crisp 1.5pt anti-alias + subtle micro-grain.
        let stepPt = max(2.0, max(logW, logH) / 400.0)
        let stepPx = max(2, Int((stepPt * effectiveScale).rounded()))
        let fCols = max(1, Int(ceil(Double(outW) / Double(stepPx))))
        let fRows = max(1, Int(ceil(Double(outH) / Double(stepPx))))
        let cellCount = fCols * fRows

        let flatSample = AnnotationRedactionSampling.computeFlatSurfaceGrid(
            from: image, pixelRect: pixelRect, scale: effectiveScale, cols: fCols, rows: fRows
        )
        let cellColors: [RGBTriplet] = flatSample.colors.map {
            AnnotationRedactionSampling.convertColor($0, sourceLinear: flatSample.isLinear, targetHDR: isHDR)
        }
        var isFlat = flatSample.isFlat

        @inline(__always)
        func normDistSq(_ a: RGBTriplet, _ b: RGBTriplet) -> Double {
            let dr = a.r - b.r, dg = a.g - b.g, db = a.b - b.b
            let d2 = dr * dr + dg * dg + db * db
            if isHDR {
                let lumA = 0.2126 * a.r + 0.7152 * a.g + 0.0722 * a.b
                let lumB = 0.2126 * b.r + 0.7152 * b.g + 0.0722 * b.b
                let denom = max(1.0, max(lumA, lumB))
                return d2 / (denom * denom)
            }
            return d2
        }

        let minCompCells = max(12, Int((Double(cellCount) * 0.08).rounded()))
        let maxInteriorMergeCells = Int((Double(cellCount) * 0.25).rounded())
        let mergeDistSq = 0.0009
        struct FlatComponent {
            var cells: [Int]
            var touchesBorder: Bool
            var median: RGBTriplet
            var span: Double
        }
        var visited = [Bool](repeating: false, count: cellCount)
        var queue: [Int] = [], comp: [Int] = []
        queue.reserveCapacity(cellCount); comp.reserveCapacity(cellCount)
        var surviving: [FlatComponent] = []
        var sampleR: [Double] = [], sampleG: [Double] = [], sampleB: [Double] = []
        var adjustedColors = cellColors

        for i in 0..<cellCount where isFlat[i] && !visited[i] {
            queue.removeAll(keepingCapacity: true); comp.removeAll(keepingCapacity: true)
            visited[i] = true; queue.append(i)
            var touchesBorder = false
            var head = 0
            while head < queue.count {
                let cur = queue[head]; head += 1; comp.append(cur)
                let cx = cur % fCols, cy = cur / fCols, c0 = cellColors[cur]
                if cx == 0 || cx == fCols - 1 || cy == 0 || cy == fRows - 1 { touchesBorder = true }
                if cx > 0, isFlat[cur - 1], !visited[cur - 1], normDistSq(c0, cellColors[cur - 1]) < mergeDistSq {
                    visited[cur - 1] = true; queue.append(cur - 1)
                }
                if cx + 1 < fCols, isFlat[cur + 1], !visited[cur + 1], normDistSq(c0, cellColors[cur + 1]) < mergeDistSq {
                    visited[cur + 1] = true; queue.append(cur + 1)
                }
                if cy > 0, isFlat[cur - fCols], !visited[cur - fCols], normDistSq(c0, cellColors[cur - fCols]) < mergeDistSq {
                    visited[cur - fCols] = true; queue.append(cur - fCols)
                }
                if cy + 1 < fRows, isFlat[cur + fCols], !visited[cur + fCols], normDistSq(c0, cellColors[cur + fCols]) < mergeDistSq {
                    visited[cur + fCols] = true; queue.append(cur + fCols)
                }
            }
            if comp.count < minCompCells {
                for idx in comp { isFlat[idx] = false }
                continue
            }
            let sampleStep = max(1, comp.count / 512)
            sampleR.removeAll(keepingCapacity: true); sampleG.removeAll(keepingCapacity: true); sampleB.removeAll(keepingCapacity: true)
            var minR = cellColors[comp[0]].r, maxR = minR, minG = cellColors[comp[0]].g, maxG = minG, minB = cellColors[comp[0]].b, maxB = minB
            var sIdx = 0
            while sIdx < comp.count {
                let c = cellColors[comp[sIdx]]
                sampleR.append(c.r); sampleG.append(c.g); sampleB.append(c.b)
                if c.r < minR { minR = c.r }; if c.r > maxR { maxR = c.r }
                if c.g < minG { minG = c.g }; if c.g > maxG { maxG = c.g }
                if c.b < minB { minB = c.b }; if c.b > maxB { maxB = c.b }
                sIdx += sampleStep
            }
            sampleR.sort(); sampleG.sort(); sampleB.sort()
            let mid = sampleR.count / 2
            let median: RGBTriplet = (sampleR[mid], sampleG[mid], sampleB[mid])
            let span = max(maxR - minR, max(maxG - minG, maxB - minB))
            surviving.append(FlatComponent(cells: comp, touchesBorder: touchesBorder, median: median, span: span))
        }

        // Reject interior low-contrast badges/code pills that sit inside the dominant page background,
        // while keeping high-contrast distinct surfaces (e.g. emerald chat bubbles on dark backgrounds).
        var flatCount = 0
        if let dominant = surviving.max(by: { $0.cells.count < $1.cells.count }) {
            for component in surviving {
                if !component.touchesBorder
                    && component.cells.count < maxInteriorMergeCells
                    && normDistSq(component.median, dominant.median) < 0.02 {
                    for idx in component.cells { isFlat[idx] = false }
                    continue
                }
                let lum = 0.2126 * component.median.r + 0.7152 * component.median.g + 0.0722 * component.median.b
                let flatSpanCap = isHDR ? 0.04 * max(1.0, lum) : 0.04
                if component.span <= flatSpanCap {
                    for idx in component.cells { adjustedColors[idx] = component.median }
                }
                flatCount += component.cells.count
            }
        }

        var cachedFallback: [RGBTriplet]?
        func coarseFallbackField() -> [RGBTriplet] {
            if let existing = cachedFallback { return existing }
            let sampled = AnnotationRedactionSampling.computeBlockMedianColors(from: image, pixelRect: pixelRect, cols: cols, rows: rows)
            let converted = sampled.tiles.map {
                AnnotationRedactionSampling.convertColor($0, sourceLinear: sampled.isLinear, targetHDR: isHDR)
            }
            let smoothed = AnnotationRedactionSampling.separableGaussian(converted, cols: cols, rows: rows, sigma: 0.75)
            cachedFallback = smoothed
            return smoothed
        }

        let flatRatio = Double(flatCount) / Double(max(1, cellCount))
        var filled = [RGBTriplet](repeating: (0.0, 0.0, 0.0), count: cellCount)

        if flatRatio >= 0.05 {
            let inf = 1_000_000
            var leftIdx = [Int](repeating: -1, count: cellCount), leftDist = [Int](repeating: inf, count: cellCount)
            var rightIdx = [Int](repeating: -1, count: cellCount), rightDist = [Int](repeating: inf, count: cellCount)
            var upIdx = [Int](repeating: -1, count: cellCount), upDist = [Int](repeating: inf, count: cellCount)
            var downIdx = [Int](repeating: -1, count: cellCount), downDist = [Int](repeating: inf, count: cellCount)

            for y in 0..<fRows {
                let rb = y * fCols
                var last = -1, d = inf
                for x in 0..<fCols {
                    let i = rb + x
                    if isFlat[i] { last = i; d = 0 } else if last >= 0 { d += 1 }
                    leftIdx[i] = last; leftDist[i] = d
                }
                last = -1; d = inf
                for x in stride(from: fCols - 1, through: 0, by: -1) {
                    let i = rb + x
                    if isFlat[i] { last = i; d = 0 } else if last >= 0 { d += 1 }
                    rightIdx[i] = last; rightDist[i] = d
                }
            }
            for x in 0..<fCols {
                var last = -1, d = inf
                for y in 0..<fRows {
                    let i = y * fCols + x
                    if isFlat[i] { last = i; d = 0 } else if last >= 0 { d += 1 }
                    upIdx[i] = last; upDist[i] = d
                }
                last = -1; d = inf
                for y in stride(from: fRows - 1, through: 0, by: -1) {
                    let i = y * fCols + x
                    if isFlat[i] { last = i; d = 0 } else if last >= 0 { d += 1 }
                    downIdx[i] = last; downDist[i] = d
                }
            }

            let isDocumentLike = flatRatio >= 0.16
            let photoBlend = AnnotationRedactionSampling.smoothstep(0.05, 0.16, flatRatio)
            let invVoteDenom = 1.0 / (2.0 * 0.06 * 0.06)
            for y in 0..<fRows {
                let v = (Double(y) + 0.5) / Double(fRows)
                for x in 0..<fCols {
                    let u = (Double(x) + 0.5) / Double(fCols)
                    let i = y * fCols + x
                    var recon: RGBTriplet
                    var minD: Double
                    var hasRecon = true
                    if isFlat[i] {
                        recon = adjustedColors[i]; minD = 0.0
                    } else if upIdx[i] >= 0, downIdx[i] >= 0, normDistSq(adjustedColors[upIdx[i]], adjustedColors[downIdx[i]]) < 0.005 {
                        let uc = adjustedColors[upIdx[i]], dc = adjustedColors[downIdx[i]]
                        recon = ((uc.r + dc.r) * 0.5, (uc.g + dc.g) * 0.5, (uc.b + dc.b) * 0.5)
                        minD = Double(min(min(upDist[i], downDist[i]), min(leftDist[i], rightDist[i])))
                    } else if leftIdx[i] >= 0, rightIdx[i] >= 0, normDistSq(adjustedColors[leftIdx[i]], adjustedColors[rightIdx[i]]) < 0.005 {
                        let lc = adjustedColors[leftIdx[i]], rc = adjustedColors[rightIdx[i]]
                        recon = ((lc.r + rc.r) * 0.5, (lc.g + rc.g) * 0.5, (lc.b + rc.b) * 0.5)
                        minD = Double(min(min(upDist[i], downDist[i]), min(leftDist[i], rightDist[i])))
                    } else {
                        var cands: [(c: RGBTriplet, d: Int)] = []
                        cands.reserveCapacity(4)
                        if upIdx[i] >= 0 { cands.append((adjustedColors[upIdx[i]], upDist[i])) }
                        if downIdx[i] >= 0 { cands.append((adjustedColors[downIdx[i]], downDist[i])) }
                        if leftIdx[i] >= 0 { cands.append((adjustedColors[leftIdx[i]], leftDist[i])) }
                        if rightIdx[i] >= 0 { cands.append((adjustedColors[rightIdx[i]], rightDist[i])) }
                        if !cands.isEmpty {
                            var bestScore = -1.0, bestC = cands[0].c, bestMinDist = cands[0].d
                            for a in 0..<cands.count {
                                var votes = 0.0
                                for b in 0..<cands.count where a != b {
                                    votes += exp(-normDistSq(cands[a].c, cands[b].c) * invVoteDenom)
                                }
                                let score = votes + 0.05 / (1.0 + Double(cands[a].d))
                                if score > bestScore { bestScore = score; bestC = cands[a].c }
                                if cands[a].d < bestMinDist { bestMinDist = cands[a].d }
                            }
                            recon = bestC; minD = Double(bestMinDist)
                        } else {
                            recon = (0.0, 0.0, 0.0); minD = 999.0; hasRecon = false
                        }
                    }
                    let localConf: Double = if isDocumentLike {
                        hasRecon ? 1.0 : 0.0
                    } else {
                        hasRecon ? photoBlend * (1.0 - AnnotationRedactionSampling.smoothstep(14.0, 26.0, minD)) : 0.0
                    }
                    if localConf >= 0.9999 {
                        filled[i] = recon
                    } else {
                        let fbC = AnnotationRedactionSampling.sampleBilinear(coarseFallbackField(), cols: cols, rows: rows, u: u, v: v)
                        filled[i] = (
                            recon.r * localConf + fbC.r * (1.0 - localConf),
                            recon.g * localConf + fbC.g * (1.0 - localConf),
                            recon.b * localConf + fbC.b * (1.0 - localConf)
                        )
                    }
                }
            }
        } else {
            let coarseFallback = coarseFallbackField()
            for y in 0..<fRows {
                let v = (Double(y) + 0.5) / Double(fRows)
                for x in 0..<fCols {
                    let u = (Double(x) + 0.5) / Double(fCols)
                    filled[y * fCols + x] = AnnotationRedactionSampling.sampleBilinear(coarseFallback, cols: cols, rows: rows, u: u, v: v)
                }
            }
        }

        let smooth = AnnotationRedactionSampling.separableGaussian(filled, cols: fCols, rows: fRows, sigma: 1.5 / stepPt)
        let grainStep = max(1, Int(effectiveScale.rounded()))
        let grainSeed: UInt64 = 0xA5A5_1F1F_7E3D_9C2B
        let grainAmp = 0.004
        let invOutW = 1.0 / Double(outW)
        let invOutH = 1.0 / Double(outH)

        if isHDR {
            let rowWords = ctx.bytesPerRow / 2
            let outWords = rawData.assumingMemoryBound(to: UInt16.self)
            let alphaBits = Float16(1.0).bitPattern
            for y in 0..<outH {
                let rowOff = y &* rowWords
                let gy = y / grainStep
                let v = (Double(y) + 0.5) * invOutH
                for x in 0..<outW {
                    let u = (Double(x) + 0.5) * invOutW
                    let bg = AnnotationRedactionSampling.sampleBilinear(smooth, cols: fCols, rows: fRows, u: u, v: v)
                    let scaleNorm = max(1.0, 0.2126 * bg.r + 0.7152 * bg.g + 0.0722 * bg.b)
                    let lift = AnnotationRedactionSampling.hash2D(grainSeed, x / grainStep, gy) * grainAmp * scaleNorm
                    let off = rowOff &+ x &* 4
                    outWords[off] = Float16(max(0.0, bg.r + lift)).bitPattern
                    outWords[off &+ 1] = Float16(max(0.0, bg.g + lift)).bitPattern
                    outWords[off &+ 2] = Float16(max(0.0, bg.b + lift)).bitPattern
                    outWords[off &+ 3] = alphaBits
                }
            }
        } else {
            let bpr = ctx.bytesPerRow
            let outBytes = rawData.assumingMemoryBound(to: UInt8.self)
            for y in 0..<outH {
                let rowOff = y &* bpr
                let gy = y / grainStep
                let v = (Double(y) + 0.5) * invOutH
                for x in 0..<outW {
                    let u = (Double(x) + 0.5) * invOutW
                    let bg = AnnotationRedactionSampling.sampleBilinear(smooth, cols: fCols, rows: fRows, u: u, v: v)
                    let lift = AnnotationRedactionSampling.hash2D(grainSeed, x / grainStep, gy) * grainAmp
                    let off = rowOff &+ x &* 4
                    outBytes[off] = UInt8(min(255.0, max(0.0, ((bg.r + lift) * 255.0).rounded())))
                    outBytes[off &+ 1] = UInt8(min(255.0, max(0.0, ((bg.g + lift) * 255.0).rounded())))
                    outBytes[off &+ 2] = UInt8(min(255.0, max(0.0, ((bg.b + lift) * 255.0).rounded())))
                    outBytes[off &+ 3] = 255
                }
            }
        }
    }
}
