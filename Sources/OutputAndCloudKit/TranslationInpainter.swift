import CoreFoundationKit
import CoreGraphics
import Foundation

enum TranslationInpainter {
    static func makeInpaintedSurfacePatch(
        image: CGImage,
        normalizedRect: CGRect,
        tightRect: CGRect?,
        protectedBoxes: [CGRect],
        bgRGB: (r: Double, g: Double, b: Double),
        fgRGB: (r: Double, g: Double, b: Double)?,
        scale: CGFloat
    ) -> SurfaceBackdropPatch? {
        let anchor = tightRect ?? normalizedRect
        let padNormX = min(5.0 * max(1.0, scale) / CGFloat(max(1, image.width)), 0.03)
        let padNormY = min(5.0 * max(1.0, scale) / CGFloat(max(1, image.height)), 0.03)
        let padded = anchor.insetBy(dx: -padNormX, dy: -padNormY)
            .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !padded.isNull, !padded.isEmpty else { return nil }

        let cropRect = CGRect(
            x: padded.minX * CGFloat(image.width),
            y: padded.minY * CGFloat(image.height),
            width: padded.width * CGFloat(image.width),
            height: padded.height * CGFloat(image.height)
        ).integral
        guard let roi = image.cropping(to: cropRect), roi.width >= 2, roi.height >= 2 else { return nil }

        // Keep retained patch strictly within cache budget and at 1x for normal text blocks.
        // Large ROIs (> 400k px) use at most 0.5 downscale (so 2K matches legacy 2.71 MB sizing)
        // and further cap 4K/5K full-screen ROIs under the 4.5 MB cache budget.
        let maxPixels = 400_000.0
        let rawPixels = Double(roi.width * roi.height)
        let downscale: Double = rawPixels <= maxPixels ? 1.0 : min(0.5, sqrt(800_000.0 / rawPixels))
        let width = max(2, Int((Double(roi.width) * downscale).rounded()))
        let height = max(2, Int((Double(roi.height) * downscale).rounded()))

        let sourceSpace = image.colorSpace?.model == .rgb
            ? image.colorSpace!
            : CGColorSpace(name: CGColorSpace.displayP3)!
        var srcBytes = [UInt8](repeating: 0, count: width * height * 4)
        var renderSpace = sourceSpace
        var context = CGContext(
            data: &srcBytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: sourceSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        if context == nil, sourceSpace.name != CGColorSpace.displayP3 {
            renderSpace = CGColorSpace(name: CGColorSpace.displayP3)!
            context = CGContext(
                data: &srcBytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: renderSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        }
        guard let context else { return nil }
        context.interpolationQuality = downscale < 1.0 ? .high : .none
        context.draw(roi, in: CGRect(x: 0, y: 0, width: width, height: height))

        // Map protected boxes into patch pixel space (excluded strictly from erasure).
        var protectedMask = [Bool](repeating: false, count: width * height)
        for box in protectedBoxes {
            let inter = box.intersection(padded)
            guard !inter.isNull, !inter.isEmpty else { continue }
            let x0 = max(0, Int(((inter.minX - padded.minX) / padded.width * CGFloat(width)).rounded(.down)) - 1)
            let x1 = min(width, Int(((inter.maxX - padded.minX) / padded.width * CGFloat(width)).rounded(.up)) + 1)
            let y0 = max(0, Int(((inter.minY - padded.minY) / padded.height * CGFloat(height)).rounded(.down)) - 1)
            let y1 = min(height, Int(((inter.maxY - padded.minY) / padded.height * CGFloat(height)).rounded(.up)) + 1)
            guard x0 < x1, y0 < y1 else { continue }
            for y in y0..<y1 {
                let rowBase = y * width
                for x in x0..<x1 {
                    protectedMask[rowBase + x] = true
                }
            }
        }

        let border = min(3, max(1, min(width, height) / 6))
        @inline(__always)
        func rgb(_ x: Int, _ y: Int) -> (Double, Double, Double) {
            let off = (y &* width &+ x) &* 4
            return (Double(srcBytes[off]) / 255.0, Double(srcBytes[off + 1]) / 255.0, Double(srcBytes[off + 2]) / 255.0)
        }
        @inline(__always)
        func luma(_ c: (Double, Double, Double)) -> Double {
            0.2126 * c.0 + 0.7152 * c.1 + 0.0722 * c.2
        }
        @inline(__always)
        func colorL1(_ a: (Double, Double, Double), _ b: (Double, Double, Double)) -> Double {
            abs(a.0 - b.0) + abs(a.1 - b.1) + abs(a.2 - b.2)
        }
        @inline(__always)
        func lerp(_ a: (Double, Double, Double), _ b: (Double, Double, Double), _ t: Double) -> (Double, Double, Double) {
            (a.0 + (b.0 - a.0) * t, a.1 + (b.1 - a.1) * t, a.2 + (b.2 - a.2) * t)
        }

        // Estimate dominant stroke polarity (bright strokes on dark/colorful surface vs dark strokes on light surface).
        let bgLum = 0.2126 * bgRGB.r + 0.7152 * bgRGB.g + 0.0722 * bgRGB.b
        let targetFg: (r: Double, g: Double, b: Double)?
        let lightStrokeMode: Bool
        if let fgRGB {
            targetFg = fgRGB
            lightStrokeMode = luma(fgRGB) >= bgLum
        } else {
            // Compute border luminance median to decide polarity when fgRGB is unavailable (complex backgrounds).
            var borderLums: [Double] = []
            borderLums.reserveCapacity(width * 2 + height * 2)
            for x in 0..<width {
                borderLums.append(luma(rgb(x, 0)))
                borderLums.append(luma(rgb(x, height - 1)))
            }
            for y in 0..<height {
                borderLums.append(luma(rgb(0, y)))
                borderLums.append(luma(rgb(width - 1, y)))
            }
            borderLums.sort()
            let medBorderLum = borderLums.isEmpty ? bgLum : borderLums[borderLums.count / 2]
            lightStrokeMode = medBorderLum < 0.52
            targetFg = nil
        }

        // Step 1: Build pixel-accurate strokeMask strictly inside the border ring and outside protected boxes.
        var rawStroke = [Bool](repeating: false, count: width * height)
        let neighborOff = max(3, min(6, min(width, height) / 6))

        // Per-column border average helps ignore continuous vertical stripes passing right through the patch!
        var colTop = [(Double, Double, Double)](repeating: (0, 0, 0), count: width)
        var colBot = [(Double, Double, Double)](repeating: (0, 0, 0), count: width)
        for x in 0..<width {
            colTop[x] = rgb(x, 0)
            colBot[x] = rgb(x, height - 1)
        }

        let innerMinX = border
        let innerMaxX = max(innerMinX, width - border)
        let innerMinY = border
        let innerMaxY = max(innerMinY, height - border)

        for y in innerMinY..<innerMaxY {
            let rowBase = y * width
            let upY = max(0, y - neighborOff)
            let dnY = min(height - 1, y + neighborOff)
            let t = Double(y) / Double(max(1, height - 1))
            for x in innerMinX..<innerMaxX {
                let idx = rowBase + x
                if protectedMask[idx] { continue }
                let c = rgb(x, y)
                let topC = colTop[x]
                let botC = colBot[x]
                let expBg = lerp(topC, botC, t)
                let colConsistent = colorL1(topC, botC) < 0.28
                let distExp = colorL1(c, expBg)

                // Protect unchanged continuous vertical stripes and smooth gradients passing straight through the patch.
                if colConsistent && distExp < 0.08 {
                    continue
                }

                let lumC = luma(c)
                let lumDelta = lumC - luma(expBg)
                let chromaC = max(c.0, max(c.1, c.2)) - min(c.0, min(c.1, c.2))
                let chromaExp = max(expBg.0, max(expBg.1, expBg.2)) - min(expBg.0, min(expBg.1, expBg.2))
                let chromaDrop = chromaExp - chromaC

                if colConsistent {
                    if lightStrokeMode {
                        if (lumDelta > 0.09 && distExp > 0.14) || (lumDelta > 0.06 && chromaDrop > 0.09 && distExp > 0.13) {
                            rawStroke[idx] = true
                        }
                    } else {
                        if (lumDelta < -0.09 && distExp > 0.14) || (lumDelta < -0.06 && chromaDrop > 0.09 && distExp > 0.13) {
                            rawStroke[idx] = true
                        }
                    }
                    continue
                }

                let borderMid = ((topC.0 + botC.0) * 0.5, (topC.1 + botC.1) * 0.5, (topC.2 + botC.2) * 0.5)
                let distToBorderCol = colorL1(c, borderMid)
                let borderConsistent = colorL1(topC, botC) < 0.14

                let leftX = max(0, x - neighborOff)
                let rightX = min(width - 1, x + neighborOff)
                let cL = rgb(leftX, y), cR = rgb(rightX, y), cU = rgb(x, upY), cD = rgb(x, dnY)
                let minNeighborDist = min(
                    colorL1(c, cL),
                    min(colorL1(c, cR), min(colorL1(c, cU), colorL1(c, cD)))
                )
                let maxNeighborDist = max(
                    colorL1(c, cL),
                    max(colorL1(c, cR), max(colorL1(c, cU), colorL1(c, cD)))
                )

                if let tfg = targetFg {
                    let distFg = colorL1(c, tfg)
                    if distFg < 0.56 && (maxNeighborDist > 0.12 || (borderConsistent && distToBorderCol > 0.14)) {
                        rawStroke[idx] = true
                    } else if distFg < 0.76 && minNeighborDist > 0.16 {
                        rawStroke[idx] = true
                    }
                } else if lightStrokeMode {
                    if lumC >= 0.58 && chromaC <= 0.34 && (maxNeighborDist > 0.12 || (borderConsistent && distToBorderCol > 0.14)) {
                        rawStroke[idx] = true
                    } else if lumC >= 0.66 && chromaC <= 0.48 && maxNeighborDist > 0.12 {
                        rawStroke[idx] = true
                    } else if lumC >= 0.48 && chromaC <= 0.28 && borderConsistent && distToBorderCol > 0.18 && maxNeighborDist > 0.14 {
                        rawStroke[idx] = true
                    }
                } else {
                    if lumC <= 0.38 && chromaC <= 0.34 && (maxNeighborDist > 0.12 || (borderConsistent && distToBorderCol > 0.14)) {
                        rawStroke[idx] = true
                    } else if lumC <= 0.32 && chromaC <= 0.48 && maxNeighborDist > 0.12 {
                        rawStroke[idx] = true
                    } else if lumC <= 0.46 && chromaC <= 0.28 && borderConsistent && distToBorderCol > 0.18 && maxNeighborDist > 0.14 {
                        rawStroke[idx] = true
                    }
                }
            }
        }

        // Dilate stroke mask adaptively to erase antialiased fringes and faint display-header halos completely.
        let dilateRadius = downscale < 1.0 ? 2 : max(2, min(4, height / 24))
        var strokeCore = [Bool](repeating: false, count: width * height)
        var horizDil = [Bool](repeating: false, count: width * height)
        for y in innerMinY..<innerMaxY {
            let rowBase = y * width
            for x in innerMinX..<innerMaxX where rawStroke[rowBase + x] {
                let x0 = max(1, x - dilateRadius)
                let x1 = min(width - 2, x + dilateRadius)
                for nx in x0...x1 where !protectedMask[rowBase + nx] {
                    horizDil[rowBase + nx] = true
                }
            }
        }
        var maskedCount = 0
        for y in 1..<(height - 1) {
            let rowBase = y * width
            for x in 1..<(width - 1) where horizDil[rowBase + x] {
                let y0 = max(1, y - dilateRadius)
                let y1 = min(height - 2, y + dilateRadius)
                for ny in y0...y1 {
                    let nIdx = ny * width + x
                    if !protectedMask[nIdx] && !strokeCore[nIdx] {
                        strokeCore[nIdx] = true
                        maskedCount += 1
                    }
                }
            }
        }

        // Step 2: 4-level masked pull-push initialization (O(N), seamlessly seeds masked pixels from unmasked ring).
        var filled = srcBytes
        if maskedCount > 0 {
            let initRGB = pullPushInitialize(srcBytes: srcBytes, mask: strokeCore, width: width, height: height)
            for idx in 0..<(width * height) where strokeCore[idx] {
                let off = idx * 4
                filled[off] = UInt8(min(255, max(0, (initRGB[idx * 3] * 255.0).rounded())))
                filled[off + 1] = UInt8(min(255, max(0, (initRGB[idx * 3 + 1] * 255.0).rounded())))
                filled[off + 2] = UInt8(min(255, max(0, (initRGB[idx * 3 + 2] * 255.0).rounded())))
                filled[off + 3] = 255
            }

            // Step 2b: Exact vertical-continuity reconstruction for stripes & smooth radial gradients.
            var resolvedVertically = [Bool](repeating: false, count: width * height)
            for x in 1..<(width - 1) {
                var y = 1
                while y < height - 1 {
                    if strokeCore[y * width + x] {
                        let yStart = y
                        while y + 1 < height - 1 && strokeCore[(y + 1) * width + x] {
                            y += 1
                        }
                        let yEnd = y
                        let yUp = yStart - 1
                        let yDn = yEnd + 1
                        let idxUp = yUp * width + x
                        let idxDn = yDn * width + x
                        if !strokeCore[idxUp] && !strokeCore[idxDn] && !protectedMask[idxUp] && !protectedMask[idxDn] {
                            let cUp = rgb(x, yUp)
                            let cDn = rgb(x, yDn)
                            if colorL1(cUp, cDn) < 0.28 {
                                let span = Double(yDn - yUp)
                                for ry in yStart...yEnd {
                                    let frac = Double(ry - yUp) / span
                                    let interp = lerp(cUp, cDn, frac)
                                    let rIdx = ry * width + x
                                    let rOff = rIdx * 4
                                    filled[rOff] = UInt8(min(255, max(0, (interp.0 * 255.0).rounded())))
                                    filled[rOff + 1] = UInt8(min(255, max(0, (interp.1 * 255.0).rounded())))
                                    filled[rOff + 2] = UInt8(min(255, max(0, (interp.2 * 255.0).rounded())))
                                    filled[rOff + 3] = 255
                                    resolvedVertically[rIdx] = true
                                }
                            }
                        }
                    }
                    y += 1
                }
            }

            // Step 3: Fast directional patch-based refinement (reconstructs remaining complex regions).
            let candidateOffsets: [(Int, Int)] = [
                (0, -4), (0, 4), (0, -7), (0, 7), (0, -11), (0, 11), (0, -15), (0, 15),
                (-5, 0), (5, 0), (-9, 0), (9, 0)
            ]
            var work = filled
            for y in 1..<(height - 1) {
                let rowBase = y * width
                for x in 1..<(width - 1) {
                    let idx = rowBase + x
                    if !strokeCore[idx] || resolvedVertically[idx] { continue }
                    var bestScore = Int.max
                    var bestR = filled[idx * 4]
                    var bestG = filled[idx * 4 + 1]
                    var bestB = filled[idx * 4 + 2]
                    var foundUnmasked = false

                    for (ox, oy) in candidateOffsets {
                        let sx = x + ox
                        let sy = y + oy
                        guard sx >= 0, sx < width, sy >= 0, sy < height else { continue }
                        let sIdx = sy * width + sx
                        if strokeCore[sIdx] || protectedMask[sIdx] { continue }

                        // Compare 5x5 sparse ring around (x, y) vs (sx, sy) using only known/initialized pixels.
                        var score = 0
                        var samples = 0
                        for ry in [-2, 0, 2] {
                            let ty = y + ry
                            let cy = sy + ry
                            guard ty >= 0, ty < height, cy >= 0, cy < height else { continue }
                            for rx in [-2, 0, 2] where !(rx == 0 && ry == 0) {
                                let tx = x + rx
                                let cx = sx + rx
                                guard tx >= 0, tx < width, cx >= 0, cx < width else { continue }
                                let tIdx = ty * width + tx
                                let cIdx = cy * width + cx
                                if strokeCore[tIdx] || strokeCore[cIdx] { continue }
                                let tOff = tIdx * 4
                                let cOff = cIdx * 4
                                score += abs(Int(srcBytes[tOff]) - Int(srcBytes[cOff]))
                                    + abs(Int(srcBytes[tOff + 1]) - Int(srcBytes[cOff + 1]))
                                    + abs(Int(srcBytes[tOff + 2]) - Int(srcBytes[cOff + 2]))
                                samples += 1
                            }
                        }
                        if samples >= 4 {
                            let weightedScore = score / samples + (abs(ox) + abs(oy)) * 2
                            if weightedScore < bestScore {
                                bestScore = weightedScore
                                let sOff = sIdx * 4
                                bestR = srcBytes[sOff]
                                bestG = srcBytes[sOff + 1]
                                bestB = srcBytes[sOff + 2]
                                foundUnmasked = true
                            }
                        }
                    }
                    if foundUnmasked {
                        let off = idx * 4
                        work[off] = bestR
                        work[off + 1] = bestG
                        work[off + 2] = bestB
                    }
                }
            }

            // Gentle 3x3 smoothing strictly on masked non-vertical-continuity pixels (never smudges stripes/gradients).
            filled = work
            for y in 1..<(height - 1) {
                let rowBase = y * width
                for x in 1..<(width - 1) {
                    let idx = rowBase + x
                    if !strokeCore[idx] || resolvedVertically[idx] { continue }
                    var sr = 0, sg = 0, sb = 0, sw = 0
                    for dy in -1...1 {
                        let ny = y + dy
                        let nRow = ny * width
                        for dx in -1...1 {
                            let w = (dx == 0 && dy == 0) ? 4 : ((dx == 0 || dy == 0) ? 2 : 1)
                            let nOff = (nRow + x + dx) * 4
                            sr += Int(work[nOff]) * w
                            sg += Int(work[nOff + 1]) * w
                            sb += Int(work[nOff + 2]) * w
                            sw += w
                        }
                    }
                    let off = idx * 4
                    filled[off] = UInt8(sr / sw)
                    filled[off + 1] = UInt8(sg / sw)
                    filled[off + 2] = UInt8(sb / sw)
                }
            }
        }

        // Step 4: Stroke-mask-only premultiplied alpha (non-stroke pixels have alpha = 0 -> 100% untouched!).
        var outBytes = [UInt8](repeating: 0, count: width * height * 4)
        var meanR = 0.0, meanG = 0.0, meanB = 0.0
        var bgSampleCount = 0

        for y in 0..<height {
            let rowBase = y * width
            for x in 0..<width {
                let idx = rowBase + x
                let off = idx * 4
                let r = filled[off]
                let g = filled[off + 1]
                let b = filled[off + 2]

                meanR += Double(r)
                meanG += Double(g)
                meanB += Double(b)
                bgSampleCount += 1

                if protectedMask[idx] {
                    continue
                }
                let alpha: Int
                if strokeCore[idx] {
                    alpha = 255
                } else if (x > 0 && strokeCore[idx - 1])
                    || (x + 1 < width && strokeCore[idx + 1])
                    || (y > 0 && strokeCore[idx - width])
                    || (y + 1 < height && strokeCore[idx + width]) {
                    alpha = 128
                } else {
                    alpha = 0
                }
                if alpha == 0 { continue }
                outBytes[off] = UInt8((Int(r) * alpha + 127) / 255)
                outBytes[off + 1] = UInt8((Int(g) * alpha + 127) / 255)
                outBytes[off + 2] = UInt8((Int(b) * alpha + 127) / 255)
                outBytes[off + 3] = UInt8(alpha)
            }
        }

        guard let provider = CGDataProvider(data: Data(outBytes) as CFData),
              let patchImage = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: renderSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
              ) else { return nil }

        let norm = Double(max(1, bgSampleCount) * 255)
        let isDisplayP3 = renderSpace.name == CGColorSpace.displayP3
        let isDark = !PixelColorSampler.prefersDarkForegroundAPCA(
            red: meanR / norm,
            green: meanG / norm,
            blue: meanB / norm,
            isDisplayP3: isDisplayP3
        )
        return SurfaceBackdropPatch(
            image: patchImage,
            normalizedRect: padded,
            isDark: isDark,
            retainedBytes: width * height * 4
        )
    }

    private struct Level {
        let width: Int
        let height: Int
        var rgb: [Float]
        var weight: [Float]
    }

    private static func pullPushInitialize(
        srcBytes: [UInt8],
        mask: [Bool],
        width: Int,
        height: Int
    ) -> [Float] {
        var rgb0 = [Float](repeating: 0, count: width * height * 3)
        var w0 = [Float](repeating: 0, count: width * height)
        for i in 0..<(width * height) where !mask[i] {
            let off = i * 4
            rgb0[i * 3] = Float(srcBytes[off]) / 255.0
            rgb0[i * 3 + 1] = Float(srcBytes[off + 1]) / 255.0
            rgb0[i * 3 + 2] = Float(srcBytes[off + 2]) / 255.0
            w0[i] = 1.0
        }

        var levels: [Level] = [Level(width: width, height: height, rgb: rgb0, weight: w0)]
        for _ in 0..<4 {
            let prev = levels[levels.count - 1]
            guard prev.width > 2 && prev.height > 2 else { break }
            let nw = (prev.width + 1) / 2
            let nh = (prev.height + 1) / 2
            var nrgb = [Float](repeating: 0, count: nw * nh * 3)
            var nwArr = [Float](repeating: 0, count: nw * nh)
            for y in 0..<nh {
                for x in 0..<nw {
                    var sr: Float = 0, sg: Float = 0, sb: Float = 0, sw: Float = 0
                    for dy in 0..<2 {
                        let py = y * 2 + dy
                        if py >= prev.height { continue }
                        for dx in 0..<2 {
                            let px = x * 2 + dx
                            if px >= prev.width { continue }
                            let pi = py * prev.width + px
                            let w = prev.weight[pi]
                            if w > 0 {
                                sr += prev.rgb[pi * 3] * w
                                sg += prev.rgb[pi * 3 + 1] * w
                                sb += prev.rgb[pi * 3 + 2] * w
                                sw += w
                            }
                        }
                    }
                    let ni = y * nw + x
                    if sw > 0 {
                        let inv = 1.0 / sw
                        nrgb[ni * 3] = sr * inv
                        nrgb[ni * 3 + 1] = sg * inv
                        nrgb[ni * 3 + 2] = sb * inv
                        nwArr[ni] = 1.0
                    }
                }
            }
            levels.append(Level(width: nw, height: nh, rgb: nrgb, weight: nwArr))
        }

        // Seed any completely empty coarsest pixels with average of known pixels.
        let lastIdx = levels.count - 1
        var avgR: Float = 0.5, avgG: Float = 0.5, avgB: Float = 0.5
        var knownCount = 0
        var sumR: Float = 0, sumG: Float = 0, sumB: Float = 0
        for i in 0..<(levels[lastIdx].width * levels[lastIdx].height) where levels[lastIdx].weight[i] > 0 {
            sumR += levels[lastIdx].rgb[i * 3]
            sumG += levels[lastIdx].rgb[i * 3 + 1]
            sumB += levels[lastIdx].rgb[i * 3 + 2]
            knownCount += 1
        }
        if knownCount > 0 {
            avgR = sumR / Float(knownCount)
            avgG = sumG / Float(knownCount)
            avgB = sumB / Float(knownCount)
        }
        for i in 0..<(levels[lastIdx].width * levels[lastIdx].height) where levels[lastIdx].weight[i] == 0 {
            levels[lastIdx].rgb[i * 3] = avgR
            levels[lastIdx].rgb[i * 3 + 1] = avgG
            levels[lastIdx].rgb[i * 3 + 2] = avgB
            levels[lastIdx].weight[i] = 1.0
        }

        // Pull back up from coarse to fine using bilinear sampling of the coarser level.
        for li in stride(from: lastIdx - 1, through: 0, by: -1) {
            let coarse = levels[li + 1]
            var fine = levels[li]
            for y in 0..<fine.height {
                let cyF = Float(y) * 0.5
                let cy0 = min(coarse.height - 1, Int(cyF))
                let cy1 = min(coarse.height - 1, cy0 + 1)
                let fy = cyF - Float(cy0)
                for x in 0..<fine.width {
                    let fi = y * fine.width + x
                    if fine.weight[fi] > 0 { continue }
                    let cxF = Float(x) * 0.5
                    let cx0 = min(coarse.width - 1, Int(cxF))
                    let cx1 = min(coarse.width - 1, cx0 + 1)
                    let fx = cxF - Float(cx0)
                    let i00 = (cy0 * coarse.width + cx0) * 3
                    let i10 = (cy0 * coarse.width + cx1) * 3
                    let i01 = (cy1 * coarse.width + cx0) * 3
                    let i11 = (cy1 * coarse.width + cx1) * 3
                    for c in 0..<3 {
                        let top = coarse.rgb[i00 + c] * (1 - fx) + coarse.rgb[i10 + c] * fx
                        let bot = coarse.rgb[i01 + c] * (1 - fx) + coarse.rgb[i11 + c] * fx
                        fine.rgb[fi * 3 + c] = top * (1 - fy) + bot * fy
                    }
                    fine.weight[fi] = 1.0
                }
            }
            levels[li] = fine
        }
        return levels[0].rgb
    }
}
