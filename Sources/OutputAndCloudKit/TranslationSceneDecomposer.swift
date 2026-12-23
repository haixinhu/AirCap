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
                isCleanUniformSurface: false
            )
        }

        // Exterior ring uniformity check: solid buttons / cards / clean pages stay cleanly un-frosted.
        let isCleanUniformSurface: Bool
        if exteriorSamples.count >= 6 {
            let matching = exteriorSamples.filter {
                abs($0.0 - midBg.0) + abs($0.1 - midBg.1) + abs($0.2 - midBg.2) <= 0.10
            }.count
            isCleanUniformSurface = Double(matching) / Double(exteriorSamples.count) >= 0.72
        } else {
            isCleanUniformSurface = false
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
                isCleanUniformSurface: isCleanUniformSurface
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
            isCleanUniformSurface: isCleanUniformSurface
        )
    }
}
