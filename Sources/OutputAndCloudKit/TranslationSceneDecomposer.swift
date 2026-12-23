import CoreFoundationKit
import CoreGraphics
import Foundation

struct BlockSceneDecomposition: Sendable {
    let tightTextRectNormalized: CGRect?
    let protectedBoxesNormalized: [CGRect]
    let strokeInkRGB: (r: Double, g: Double, b: Double)?
    let strokeInkConfidence: Double
    let measuredContainerMinX: Double?
    let measuredContainerMaxX: Double?
    let isCleanUniformSurface: Bool
    let hasComplexBackdrop: Bool
    let cleanSurfaceRGB: (r: Double, g: Double, b: Double)?
}

enum TranslationSceneDecomposer {
    private struct Component {
        var minX: Int
        var maxX: Int
        var minY: Int
        var maxY: Int
        var count: Int
        var sumR: Double
        var sumG: Double
        var sumB: Double

        var width: Int { maxX - minX + 1 }
        var height: Int { maxY - minY + 1 }
        var fillRatio: Double { Double(count) / Double(max(1, width * height)) }
        var aspect: Double { Double(width) / Double(max(1, height)) }
        var meanRGB: (r: Double, g: Double, b: Double) {
            let inv = 1.0 / Double(max(1, count))
            return (sumR * inv, sumG * inv, sumB * inv)
        }
    }

    static func decompose(
        bytes: UnsafePointer<UInt8>,
        bytesPerRow: Int,
        isBGRA: Bool,
        alphaOffset: Int?,
        width: Int,
        height: Int,
        normalizedRect: CGRect,
        allRects: [CGRect],
        index: Int,
        midBg: (Double, Double, Double),
        exteriorSamples: [(Double, Double, Double)],
        isDisplayP3: Bool
    ) -> BlockSceneDecomposition {
        _ = isDisplayP3
        guard width > 0, height > 0 else {
            return BlockSceneDecomposition(
                tightTextRectNormalized: nil,
                protectedBoxesNormalized: [],
                strokeInkRGB: nil,
                strokeInkConfidence: 0,
                measuredContainerMinX: nil,
                measuredContainerMaxX: nil,
                isCleanUniformSurface: false,
                hasComplexBackdrop: false,
                cleanSurfaceRGB: nil
            )
        }

        let roiMinX = max(0, min(width - 1, Int((normalizedRect.minX * CGFloat(width)).rounded(.down))))
        let roiMaxX = max(roiMinX, min(width - 1, Int((normalizedRect.maxX * CGFloat(width)).rounded(.up)) - 1))
        let roiMinY = max(0, min(height - 1, Int((normalizedRect.minY * CGFloat(height)).rounded(.down))))
        let roiMaxY = max(roiMinY, min(height - 1, Int((normalizedRect.maxY * CGFloat(height)).rounded(.up)) - 1))
        let roiW = roiMaxX - roiMinX + 1
        let roiH = roiMaxY - roiMinY + 1

        @inline(__always)
        func pixel(_ x: Int, _ y: Int) -> (Double, Double, Double) {
            let cx = max(0, min(width - 1, x))
            let cy = max(0, min(height - 1, y))
            let off = cy &* bytesPerRow &+ cx &* 4
            if isBGRA {
                return (Double(bytes[off + 2]) / 255.0, Double(bytes[off + 1]) / 255.0, Double(bytes[off]) / 255.0)
            }
            return (Double(bytes[off]) / 255.0, Double(bytes[off + 1]) / 255.0, Double(bytes[off + 2]) / 255.0)
        }

        @inline(__always)
        func alpha(_ x: Int, _ y: Int) -> Double {
            guard let alphaOffset else { return 1.0 }
            let cx = max(0, min(width - 1, x))
            let cy = max(0, min(height - 1, y))
            return Double(bytes[cy &* bytesPerRow &+ cx &* 4 &+ alphaOffset]) / 255.0
        }

        @inline(__always)
        func colorL1(_ a: (Double, Double, Double), _ b: (Double, Double, Double)) -> Double {
            abs(a.0 - b.0) + abs(a.1 - b.1) + abs(a.2 - b.2)
        }

        @inline(__always)
        func lerpColor(_ a: (Double, Double, Double), _ b: (Double, Double, Double), _ t: Double) -> (Double, Double, Double) {
            (a.0 + (b.0 - a.0) * t, a.1 + (b.1 - a.1) * t, a.2 + (b.2 - a.2) * t)
        }

        func medianColor(_ samples: [(Double, Double, Double)]) -> (Double, Double, Double) {
            let m = samples.count / 2
            return (samples.map(\.0).sorted()[m], samples.map(\.1).sorted()[m], samples.map(\.2).sorted()[m])
        }

        func modeColor(_ samples: [(Double, Double, Double)]) -> (Double, Double, Double)? {
            guard !samples.isEmpty else { return nil }
            var buckets: [Int: [(Double, Double, Double)]] = [:]
            for s in samples {
                let qr = min(63, max(0, Int((s.0 * 63.0).rounded())))
                let qg = min(63, max(0, Int((s.1 * 63.0).rounded())))
                let qb = min(63, max(0, Int((s.2 * 63.0).rounded())))
                let key = (qr << 12) | (qg << 6) | qb
                buckets[key, default: []].append(s)
            }
            guard let best = buckets.values.max(by: { $0.count < $1.count }) else { return medianColor(samples) }
            return medianColor(best)
        }

        // Dense unobstructed exterior border strips (immune to sibling overlap and catches stripes/multi-stop gradients).
        let pad = max(2, Int((4.0 * Double(width) / 1024.0).rounded()))
        let topY = max(0, min(height - 1, roiMinY - pad))
        let botY = max(0, min(height - 1, roiMaxY + pad))
        let leftX = max(0, min(width - 1, roiMinX - pad))
        let rightX = max(0, min(width - 1, roiMaxX + pad))

        var siblingPxRects: [(x0: Int, x1: Int, y0: Int, y1: Int)] = []
        siblingPxRects.reserveCapacity(max(0, allRects.count - 1))
        for (j, sib) in allRects.enumerated() where j != index {
            let x0 = Int((sib.minX * CGFloat(width)).rounded(.down)) - 2
            let x1 = Int((sib.maxX * CGFloat(width)).rounded(.up)) + 2
            let y0 = Int((sib.minY * CGFloat(height)).rounded(.down)) - 2
            let y1 = Int((sib.maxY * CGFloat(height)).rounded(.up)) + 2
            siblingPxRects.append((x0, x1, y0, y1))
        }

        func isObstructed(_ px: Int, _ py: Int) -> Bool {
            if alpha(px, py) < 0.92 { return true }
            for r in siblingPxRects {
                if px >= r.x0 && px <= r.x1 && py >= r.y0 && py <= r.y1 {
                    return true
                }
            }
            return false
        }

        let stepX = max(1, min(3, max(1, roiW / 64)))
        var horizCols: [(x: Int, topColor: (Double, Double, Double), botColor: (Double, Double, Double), topValid: Bool, botValid: Bool)] = []
        horizCols.reserveCapacity((roiW + stepX - 1) / stepX + 1)
        var topStrip: [(x: Int, c: (Double, Double, Double))] = []
        var botStrip: [(x: Int, c: (Double, Double, Double))] = []
        for x in stride(from: roiMinX, through: roiMaxX, by: stepX) {
            let topValid = !isObstructed(x, topY)
            let botValid = !isObstructed(x, botY)
            let topColor = topValid ? pixel(x, topY) : (0.0, 0.0, 0.0)
            let botColor = botValid ? pixel(x, botY) : (0.0, 0.0, 0.0)
            horizCols.append((x, topColor, botColor, topValid, botValid))
            if topValid { topStrip.append((x, topColor)) }
            if botValid { botStrip.append((x, botColor)) }
        }

        let stepY = max(1, min(4, max(1, roiH / 32)))
        var leftStrip: [(Double, Double, Double)] = []
        var rightStrip: [(Double, Double, Double)] = []
        for y in stride(from: roiMinY, through: roiMaxY, by: stepY) {
            if !isObstructed(leftX, y) { leftStrip.append(pixel(leftX, y)) }
            if !isObstructed(rightX, y) { rightStrip.append(pixel(rightX, y)) }
        }

        var unobstructedAll: [(Double, Double, Double)] = []
        unobstructedAll.reserveCapacity(topStrip.count + botStrip.count + leftStrip.count + rightStrip.count)
        for s in topStrip { unobstructedAll.append(s.c) }
        for s in botStrip { unobstructedAll.append(s.c) }
        unobstructedAll.append(contentsOf: leftStrip)
        unobstructedAll.append(contentsOf: rightStrip)

        let denseModeBg: (Double, Double, Double)
        if unobstructedAll.count >= 6 {
            denseModeBg = modeColor(unobstructedAll) ?? midBg
        } else {
            denseModeBg = midBg
        }
        let matchingModeCount = unobstructedAll.filter { colorL1($0, denseModeBg) <= 0.12 }.count
        let matchingModeFraction: Double
        if !unobstructedAll.isEmpty {
            matchingModeFraction = Double(matchingModeCount) / Double(unobstructedAll.count)
        } else if exteriorSamples.count >= 6 {
            let fallbackMatch = exteriorSamples.filter { colorL1($0, midBg) <= 0.10 }.count
            matchingModeFraction = Double(fallbackMatch) / Double(exteriorSamples.count)
        } else {
            matchingModeFraction = 0.0
        }

        let sideArrays: [[(Double, Double, Double)]] = [topStrip.map(\.c), botStrip.map(\.c), leftStrip, rightStrip]
        let cleanSidesCount = sideArrays.filter { side in
            guard side.count >= 4 else { return false }
            let sideMatch = side.filter { colorL1($0, denseModeBg) <= 0.12 }.count
            return Double(sideMatch) / Double(side.count) >= 0.88
        }.count

        // Detector A: Passing vertical stripes appearing at the same X along both top & bottom borders.
        var validPairedCols = 0
        var stripeCols = 0
        var stripeTransitions = 0
        var prevIsStripe: Bool?
        for col in horizCols where col.topValid && col.botValid {
            validPairedCols += 1
            let isStripe = colorL1(col.topColor, denseModeBg) > 0.12
                && colorL1(col.botColor, denseModeBg) > 0.12
                && colorL1(col.topColor, col.botColor) < 0.18
            if isStripe { stripeCols += 1 }
            if let prev = prevIsStripe, prev != isStripe {
                stripeTransitions += 1
            }
            prevIsStripe = isStripe
        }
        let hasPassingVerticalStripes = validPairedCols >= 8
            && stripeCols >= 2
            && Double(stripeCols) / Double(validPairedCols) < 0.75
            && (stripeTransitions >= 4 || (stripeTransitions >= 2 && stripeCols >= 3 && matchingModeFraction < 0.85))

        // Detector B: Non-linear / multi-stop RGB gradient or bokeh border variation.
        func nonLinearResidualFraction(_ strip: [(x: Int, c: (Double, Double, Double))]) -> Double {
            guard strip.count >= 8 else { return 0.0 }
            let span = max(1, strip[strip.count - 1].x - strip[0].x)
            let cFirst = medianColor(Array(strip.prefix(3).map(\.c)))
            let cLast = medianColor(Array(strip.suffix(3).map(\.c)))
            let hits = strip.filter { sample in
                let t = Double(sample.x - strip[0].x) / Double(span)
                return colorL1(sample.c, lerpColor(cFirst, cLast, t)) > 0.16
            }.count
            return Double(hits) / Double(strip.count)
        }
        let topNonLin = nonLinearResidualFraction(topStrip)
        let botNonLin = nonLinearResidualFraction(botStrip)
        let hasNonLinearBorderVariation = (topNonLin >= 0.16 && botNonLin >= 0.16)
            || (max(topNonLin, botNonLin) >= 0.24 && cleanSidesCount < 2 && matchingModeFraction < 0.70)

        let hasComplexBackdrop = hasPassingVerticalStripes || hasNonLinearBorderVariation
        let isCleanUniformSurface = !hasComplexBackdrop
            && (matchingModeFraction >= 0.78 || (cleanSidesCount >= 3 && matchingModeFraction >= 0.65))

        let stridePx: Int
        if roiW * roiH > 120_000 {
            stridePx = max(2, Int((Double(roiW) / 320.0).rounded(.up)))
        } else {
            stridePx = 1
        }
        let gridW = max(1, (roiW + stridePx - 1) / stridePx)
        let gridH = max(1, (roiH + stridePx - 1) / stridePx)
        let cellCount = gridW * gridH

        var peakDist = 0.0
        var dists = [Double](repeating: 0, count: cellCount)
        var rs = [Double](repeating: 0, count: cellCount)
        var gs = [Double](repeating: 0, count: cellCount)
        var bs = [Double](repeating: 0, count: cellCount)

        for gy in 0..<gridH {
            let py = min(roiMaxY, roiMinY + gy * stridePx)
            let rowBase = gy * gridW
            for gx in 0..<gridW {
                let px = min(roiMaxX, roiMinX + gx * stridePx)
                let idx = rowBase + gx
                let c = pixel(px, py)
                rs[idx] = c.0
                gs[idx] = c.1
                bs[idx] = c.2
                let d = abs(c.0 - midBg.0) + abs(c.1 - midBg.1) + abs(c.2 - midBg.2)
                dists[idx] = d
                if d > peakDist { peakDist = d }
            }
        }

        guard peakDist > 0.14 else {
            return BlockSceneDecomposition(
                tightTextRectNormalized: nil,
                protectedBoxesNormalized: [],
                strokeInkRGB: nil,
                strokeInkConfidence: 0,
                measuredContainerMinX: nil,
                measuredContainerMaxX: nil,
                isCleanUniformSurface: isCleanUniformSurface,
                hasComplexBackdrop: hasComplexBackdrop,
                cleanSurfaceRGB: isCleanUniformSurface ? denseModeBg : nil
            )
        }

        let fgThresh = max(0.10, peakDist * 0.14)
        var visited = [Bool](repeating: false, count: cellCount)
        var queue = [Int]()
        queue.reserveCapacity(256)
        var components: [Component] = []

        for startIdx in 0..<cellCount {
            if visited[startIdx] || dists[startIdx] <= fgThresh { continue }
            visited[startIdx] = true
            let sy = startIdx / gridW
            let sx = startIdx - sy * gridW
            var comp = Component(
                minX: sx, maxX: sx, minY: sy, maxY: sy, count: 0,
                sumR: 0, sumG: 0, sumB: 0
            )
            queue.removeAll(keepingCapacity: true)
            queue.append(startIdx)
            var head = 0
            while head < queue.count {
                let cur = queue[head]
                head += 1
                let cy = cur / gridW
                let cx = cur - cy * gridW
                comp.count += 1
                comp.sumR += rs[cur]
                comp.sumG += gs[cur]
                comp.sumB += bs[cur]
                if cx < comp.minX { comp.minX = cx }
                if cx > comp.maxX { comp.maxX = cx }
                if cy < comp.minY { comp.minY = cy }
                if cy > comp.maxY { comp.maxY = cy }

                if cx > 0 {
                    let n = cur - 1
                    if !visited[n] && dists[n] > fgThresh { visited[n] = true; queue.append(n) }
                }
                if cx + 1 < gridW {
                    let n = cur + 1
                    if !visited[n] && dists[n] > fgThresh { visited[n] = true; queue.append(n) }
                }
                if cy > 0 {
                    let n = cur - gridW
                    if !visited[n] && dists[n] > fgThresh { visited[n] = true; queue.append(n) }
                }
                if cy + 1 < gridH {
                    let n = cur + gridW
                    if !visited[n] && dists[n] > fgThresh { visited[n] = true; queue.append(n) }
                }
            }
            if comp.count >= 2 {
                components.append(comp)
            }
        }

        // First pass: estimate typical text-like component height and dominant ink color (excluding huge blobs & hairlines).
        let textCandidates = components.filter { comp in
            let isHairline = (Double(comp.width) >= Double(gridW) * 0.80 && comp.height * stridePx <= 3)
                || (Double(comp.height) >= Double(gridH) * 0.80 && comp.width * stridePx <= 3)
            let isGiantFilled = comp.count > cellCount / 2 && comp.fillRatio > 0.65
            let isDenseSquareIcon = comp.fillRatio >= 0.62
                && comp.width * stridePx >= 14
                && comp.height * stridePx >= 14
                && comp.aspect >= 0.60 && comp.aspect <= 1.65
            return !isHairline && !isGiantFilled && !isDenseSquareIcon && comp.height * stridePx >= 4
        }
        let sortedHeights = (textCandidates.isEmpty ? components : textCandidates).map { $0.height * stridePx }.sorted()
        let medH = max(6.0, Double(sortedHeights[sortedHeights.count / 2]))

        let dominantBase = textCandidates.isEmpty ? components : textCandidates
        let domCount = Double(max(1, dominantBase.reduce(0) { $0 + $1.count }))
        let domR = dominantBase.reduce(0.0) { $0 + $1.sumR } / domCount
        let domG = dominantBase.reduce(0.0) { $0 + $1.sumG } / domCount
        let domB = dominantBase.reduce(0.0) { $0 + $1.sumB } / domCount

        let skipIconDetection = roiH > 120 && Double(roiH) / Double(max(1, roiW)) > 0.25 && components.count > 25
        var textComponents: [Component] = []
        var protectedComponents: [Component] = []
        for (compIdx, comp) in components.enumerated() {
            let cw = comp.width * stridePx
            let ch = comp.height * stridePx
            let isHairline = (Double(comp.width) >= Double(gridW) * 0.80 && ch <= 3)
                || (Double(comp.height) >= Double(gridH) * 0.80 && cw <= 3)
            if isHairline {
                protectedComponents.append(comp)
                continue
            }
            if skipIconDetection {
                textComponents.append(comp)
                continue
            }
            let mean = comp.meanRGB
            let chroma = max(mean.r, max(mean.g, mean.b)) - min(mean.r, min(mean.g, mean.b))
            let colorDistFromInk = abs(mean.r - domR) + abs(mean.g - domG) + abs(mean.b - domB)

            var hasLeftNeighbor = false
            var hasRightNeighbor = false
            var minGapToNearestOther = Int.max
            for (otherIdx, other) in components.enumerated() where otherIdx != compIdx {
                let vOverlap = min(other.maxY, comp.maxY) - max(other.minY, comp.minY)
                guard vOverlap >= -1 else { continue }
                let gapPx: Int
                if other.minX > comp.maxX {
                    hasRightNeighbor = true
                    gapPx = (other.minX - comp.maxX) * stridePx
                } else if comp.minX > other.maxX {
                    hasLeftNeighbor = true
                    gapPx = (comp.minX - other.maxX) * stridePx
                } else {
                    gapPx = 0
                }
                if gapPx < minGapToNearestOther {
                    minGapToNearestOther = gapPx
                }
            }
            let isLeadingEdge = comp.minX <= max(2, gridW / 16) && !hasLeftNeighbor
            let isTrailingEdge = comp.maxX >= gridW - max(3, gridW / 16) && !hasRightNeighbor
            let isIsolatedAtEdge = (isLeadingEdge || isTrailingEdge)
                && minGapToNearestOther != Int.max
                && minGapToNearestOther >= max(6, Int((medH * 0.42).rounded()))
            let isDistinctFromText = (colorDistFromInk >= 0.45 && chroma >= 0.25) || Double(ch) >= medH * 1.38
            let isSolidIcon = isIsolatedAtEdge
                && comp.fillRatio >= 0.66
                && cw >= 12 && ch >= 12
                && comp.aspect >= 0.60 && comp.aspect <= 1.65
                && isDistinctFromText

            if isSolidIcon {
                protectedComponents.append(comp)
            } else {
                textComponents.append(comp)
            }
        }

        // Convert component boxes into normalized [0, 1] top-down coords.
        func compNormRect(_ comp: Component) -> CGRect {
            let px0 = roiMinX + comp.minX * stridePx
            let py0 = roiMinY + comp.minY * stridePx
            let px1 = min(roiMaxX + 1, roiMinX + (comp.maxX + 1) * stridePx)
            let py1 = min(roiMaxY + 1, roiMinY + (comp.maxY + 1) * stridePx)
            return CGRect(
                x: Double(px0) / Double(width),
                y: Double(py0) / Double(height),
                width: Double(max(1, px1 - px0)) / Double(width),
                height: Double(max(1, py1 - py0)) / Double(height)
            )
        }

        let protectedBoxes = protectedComponents.map(compNormRect)
        let tightTextRect: CGRect?
        if let first = textComponents.first {
            var uMinX = first.minX
            var uMaxX = first.maxX
            var uMinY = first.minY
            var uMaxY = first.maxY
            for comp in textComponents.dropFirst() {
                if comp.minX < uMinX { uMinX = comp.minX }
                if comp.maxX > uMaxX { uMaxX = comp.maxX }
                if comp.minY < uMinY { uMinY = comp.minY }
                if comp.maxY > uMaxY { uMaxY = comp.maxY }
            }
            let px0 = roiMinX + uMinX * stridePx
            let py0 = roiMinY + uMinY * stridePx
            let px1 = min(roiMaxX + 1, roiMinX + (uMaxX + 1) * stridePx)
            let py1 = min(roiMaxY + 1, roiMinY + (uMaxY + 1) * stridePx)
            tightTextRect = CGRect(
                x: Double(px0) / Double(width),
                y: Double(py0) / Double(height),
                width: Double(max(1, px1 - px0)) / Double(width),
                height: Double(max(1, py1 - py0)) / Double(height)
            )
        } else {
            tightTextRect = nil
        }

        // Core text stroke RGB strictly from non-protected text components (strongest 25% distance pixels).
        var isTextCell = [Bool](repeating: false, count: cellCount)
        if !textComponents.isEmpty {
            var protectedMask = [Bool](repeating: false, count: cellCount)
            for comp in protectedComponents {
                for gy in comp.minY...comp.maxY {
                    let rowBase = gy * gridW
                    for gx in comp.minX...comp.maxX {
                        protectedMask[rowBase + gx] = true
                    }
                }
            }
            for i in 0..<cellCount where dists[i] > fgThresh && !protectedMask[i] {
                isTextCell[i] = true
            }
        }
        var inkSamples: [(d: Double, r: Double, g: Double, b: Double)] = []
        inkSamples.reserveCapacity(256)
        for i in 0..<cellCount where isTextCell[i] {
            inkSamples.append((dists[i], rs[i], gs[i], bs[i]))
        }
        let strokeInkRGB: (r: Double, g: Double, b: Double)?
        let strokeInkConfidence: Double
        if inkSamples.count >= 4 {
            func isChromatic(_ r: Double, _ g: Double, _ b: Double) -> Bool {
                let maxC = max(r, max(g, b))
                let minC = min(r, min(g, b))
                let delta = maxC - minC
                return maxC > 0.001 && delta / maxC >= 0.25 && maxC >= 0.15 && delta > 0.06
            }
            inkSamples.sort { $0.d > $1.d }
            let core = Array(inkSamples.prefix(max(4, inkSamples.count / 4)))
            let m = core.count / 2
            let mr = core.map(\.r).sorted()[m]
            let mg = core.map(\.g).sorted()[m]
            let mb = core.map(\.b).sorted()[m]
            let bgChroma = max(midBg.0, max(midBg.1, midBg.2)) - min(midBg.0, min(midBg.1, midBg.2))
            let chromaticCoreRatio = Double(core.filter { isChromatic($0.r, $0.g, $0.b) }.count) / Double(core.count)
            let chromaticAllRatio = Double(inkSamples.filter { isChromatic($0.r, $0.g, $0.b) }.count) / Double(inkSamples.count)

            if chromaticCoreRatio <= 0.15 {
                if bgChroma < 0.18 && chromaticAllRatio >= 0.12 {
                    strokeInkRGB = nil
                    strokeInkConfidence = 0.0
                } else {
                    let lums = core.map { PixelColorSampler.relativeLuminance(red: $0.r, green: $0.g, blue: $0.b) }.sorted()
                    let iqr = lums[(lums.count * 3) / 4] - lums[lums.count / 4]
                    if iqr <= 0.22 {
                        strokeInkRGB = (mr, mg, mb)
                        strokeInkConfidence = max(0.0, min(1.0, 1.0 - iqr * 2.5))
                    } else {
                        strokeInkRGB = nil
                        strokeInkConfidence = 0.0
                    }
                }
            } else if chromaticCoreRatio >= 0.75 {
                var hues: [Double] = []
                hues.reserveCapacity(core.count)
                for c in core where isChromatic(c.r, c.g, c.b) {
                    let maxC = max(c.r, max(c.g, c.b))
                    let minC = min(c.r, min(c.g, c.b))
                    let delta = maxC - minC
                    let hueDeg: Double
                    if maxC == c.r {
                        hueDeg = 60.0 * (((c.g - c.b) / delta).truncatingRemainder(dividingBy: 6.0))
                    } else if maxC == c.g {
                        hueDeg = 60.0 * (((c.b - c.r) / delta) + 2.0)
                    } else {
                        hueDeg = 60.0 * (((c.r - c.g) / delta) + 4.0)
                    }
                    let rad = ((hueDeg < 0 ? hueDeg + 360.0 : hueDeg) * .pi) / 180.0
                    hues.append(rad)
                }
                if !hues.isEmpty {
                    let meanCos = hues.reduce(0.0) { $0 + cos($1) } / Double(hues.count)
                    let meanSin = hues.reduce(0.0) { $0 + sin($1) } / Double(hues.count)
                    let resultant = hypot(meanCos, meanSin)
                    if resultant >= 0.88 {
                        strokeInkRGB = (mr, mg, mb)
                        strokeInkConfidence = resultant
                    } else {
                        strokeInkRGB = nil
                        strokeInkConfidence = 0.0
                    }
                } else {
                    strokeInkRGB = nil
                    strokeInkConfidence = 0.0
                }
            } else {
                strokeInkRGB = nil
                strokeInkConfidence = 0.0
            }
        } else {
            strokeInkRGB = nil
            strokeInkConfidence = 0.0
        }

        // Measured same-surface horizontal container corridor (ONLY on clean uniform surfaces).
        var containerMinX: Double?
        var containerMaxX: Double?
        if isCleanUniformSurface {
            let anchor = tightTextRect ?? normalizedRect
            let cMinX = max(0, min(width - 1, Int((anchor.minX * CGFloat(width)).rounded(.down))))
            let cMaxX = max(cMinX, min(width - 1, Int((anchor.maxX * CGFloat(width)).rounded(.up)) - 1))
            let cMinY = max(0, min(height - 1, Int((anchor.minY * CGFloat(height)).rounded(.down))))
            let cMaxY = max(cMinY, min(height - 1, Int((anchor.maxY * CGFloat(height)).rounded(.up)) - 1))
            let spanY = max(1, cMaxY - cMinY)
            let probeYs = [20, 50, 80].map { max(0, min(height - 1, cMinY + spanY * $0 / 100)) }
            let step = max(1, width / 1000)
            let inset = 4

            var leftLimit = 0
            var rightLimit = width
            let selfRect = allRects[index]
            for (j, sib) in allRects.enumerated() where j != index {
                let vOverlap = min(sib.maxY, selfRect.maxY) - max(sib.minY, selfRect.minY)
                if vOverlap > min(sib.height, selfRect.height) * 0.25 {
                    if sib.maxX <= selfRect.minX {
                        leftLimit = max(leftLimit, Int((Double(sib.maxX) * Double(width)).rounded(.up)) + 6)
                    }
                    if sib.minX >= selfRect.maxX {
                        rightLimit = min(rightLimit, Int((Double(sib.minX) * Double(width)).rounded(.down)) - 6)
                    }
                }
            }

            func matchesContainerBg(_ px: Int, _ py: Int) -> Bool {
                guard alpha(px, py) >= 0.90 else { return false }
                let c = pixel(px, py)
                return abs(c.0 - midBg.0) + abs(c.1 - midBg.1) + abs(c.2 - midBg.2) <= 0.06
            }

            var hitLeft = false
            var hitRight = false
            var lx = max(leftLimit, cMinX - inset)
            var x = max(0, cMinX - inset - step)
            while x >= leftLimit {
                if probeYs.contains(where: { !matchesContainerBg(x, $0) }) {
                    lx = min(cMinX, x + inset + step)
                    hitLeft = true
                    break
                }
                lx = x
                x -= step
            }

            var rx = min(rightLimit, cMaxX + inset)
            x = min(width - 1, cMaxX + inset + step)
            while x < rightLimit {
                if probeYs.contains(where: { !matchesContainerBg(x, $0) }) {
                    rx = max(cMaxX, x - inset - step)
                    hitRight = true
                    break
                }
                rx = x + 1
                x += step
            }

            // Confirm bounded container (at least one pixel wall encountered and reasonable span).
            let spanNorm = Double(max(1, rx - lx)) / Double(width)
            if (hitLeft || hitRight) && spanNorm <= 0.65 {
                containerMinX = max(0.0, min(Double(anchor.minX), Double(lx) / Double(width)))
                containerMaxX = min(1.0, max(Double(anchor.maxX), Double(rx) / Double(width)))
            }
        }

        return BlockSceneDecomposition(
            tightTextRectNormalized: tightTextRect,
            protectedBoxesNormalized: protectedBoxes,
            strokeInkRGB: strokeInkRGB,
            strokeInkConfidence: strokeInkConfidence,
            measuredContainerMinX: containerMinX,
            measuredContainerMaxX: containerMaxX,
            isCleanUniformSurface: isCleanUniformSurface,
            hasComplexBackdrop: hasComplexBackdrop,
            cleanSurfaceRGB: isCleanUniformSurface ? denseModeBg : nil
        )
    }
}
