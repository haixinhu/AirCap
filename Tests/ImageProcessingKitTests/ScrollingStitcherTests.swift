import CoreGraphics
import Foundation
import Testing
@testable import ImageProcessingKit

private func makeRichPageMaster(width: Int, height: Int) throws -> CGImage {
    let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let ctx = try #require(CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    // White background
    ctx.setFillColor(CGColor(srgbRed: 0.96, green: 0.97, blue: 0.99, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

    // Draw varied asymmetric blocks/bars/stripes across the full height so every vertical window is uniquely textured
    var y = 12
    var idx = 0
    while y < height - 24 {
        let hue = Double((idx * 47) % 360) / 360.0
        let barW = 60 + ((idx * 53) % max(80, width - 160))
        let xOffset = 20 + ((idx * 79) % max(20, width - barW - 40))
        let r = 0.25 + 0.65 * abs(sin(hue * .pi * 2))
        let g = 0.25 + 0.65 * abs(sin((hue + 0.33) * .pi * 2))
        let b = 0.25 + 0.65 * abs(sin((hue + 0.66) * .pi * 2))
        // CGContext is Y-up, so flip Y for intuitive top-to-bottom layout
        let cgY = height - y - 18
        ctx.setFillColor(CGColor(srgbRed: r, green: g, blue: b, alpha: 1))
        ctx.fill(CGRect(x: xOffset, y: cgY, width: barW, height: 18))

        // Add high-contrast sub-blocks inside each row for crisp multi-column gradient features
        ctx.setFillColor(CGColor(srgbRed: 0.12, green: 0.14, blue: 0.18, alpha: 1))
        ctx.fill(CGRect(x: 24 + ((idx * 31) % 60), y: cgY + 4, width: 12, height: 10))
        ctx.fill(CGRect(x: width - 90 - ((idx * 19) % 40), y: cgY + 4, width: 16, height: 10))
        y += 28
        idx += 1
    }
    return try #require(ctx.makeImage())
}

private func cropTopDown(_ image: CGImage, y: Int, height: Int) throws -> CGImage {
    try #require(image.cropping(to: CGRect(x: 0, y: y, width: image.width, height: height)))
}

private func overlayChrome(
    frame: CGImage,
    headerHeight: Int,
    footerHeight: Int,
    scrollbarFraction: Double?,
    translucentHeader: Bool = false
) throws -> CGImage {
    let w = frame.width, h = frame.height
    let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let ctx = try #require(CGContext(
        data: nil,
        width: w,
        height: h,
        bitsPerComponent: 8,
        bytesPerRow: w * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    ctx.draw(frame, in: CGRect(x: 0, y: 0, width: w, height: h))

    if headerHeight > 0 {
        if translucentHeader {
            ctx.setFillColor(CGColor(srgbRed: 0.92, green: 0.94, blue: 0.98, alpha: 0.72))
        } else {
            ctx.setFillColor(CGColor(srgbRed: 0.16, green: 0.18, blue: 0.22, alpha: 1.0))
        }
        ctx.fill(CGRect(x: 0, y: h - headerHeight, width: w, height: headerHeight))
        ctx.setFillColor(CGColor(srgbRed: 0.98, green: 0.98, blue: 1.0, alpha: 0.9))
        ctx.fill(CGRect(x: 24, y: h - headerHeight / 2 - 6, width: 120, height: 12))
    }

    if footerHeight > 0 {
        ctx.setFillColor(CGColor(srgbRed: 0.14, green: 0.16, blue: 0.20, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: footerHeight))
        ctx.setFillColor(CGColor(srgbRed: 0.3, green: 0.65, blue: 0.95, alpha: 1.0))
        ctx.fill(CGRect(x: w / 2 - 40, y: footerHeight / 2 - 5, width: 80, height: 10))
    }

    if let frac = scrollbarFraction {
        let trackTop = h - headerHeight - 8
        let trackBottom = footerHeight + 8
        let thumbH = 44.0
        let usable = max(1.0, Double(trackTop - trackBottom) - thumbH)
        let thumbY = Double(trackTop) - thumbH - frac * usable
        ctx.setFillColor(CGColor(srgbRed: 0.45, green: 0.47, blue: 0.52, alpha: 0.85))
        ctx.fill(CGRect(x: Double(w - 10), y: thumbY, width: 6, height: thumbH))
    }
    return try #require(ctx.makeImage())
}

private func meanAbsoluteError(_ a: CGImage, _ b: CGImage, insetX: Int = 20) throws -> Double {
    #expect(a.width == b.width && a.height == b.height)
    guard a.width == b.width, a.height == b.height else { return 999.0 }
    let w = a.width, h = a.height
    let dataA = try #require(CFDataGetBytePtr(try #require(a.dataProvider?.data)))
    let dataB = try #require(CFDataGetBytePtr(try #require(b.dataProvider?.data)))
    let bprA = a.bytesPerRow, bprB = b.bytesPerRow
    var totalDiff = 0
    var count = 0
    for y in 0..<h {
        for x in insetX..<(w - insetX) {
            let oA = y * bprA + x * 4
            let oB = y * bprB + x * 4
            totalDiff += abs(Int(dataA[oA]) - Int(dataB[oB]))
            totalDiff += abs(Int(dataA[oA + 1]) - Int(dataB[oB + 1]))
            totalDiff += abs(Int(dataA[oA + 2]) - Int(dataB[oB + 2]))
            count += 3
        }
    }
    return Double(totalDiff) / Double(max(1, count))
}

@Test
func stitchesIrregularManualScrollAccuratelyAgainstGroundTruth() async throws {
    let width = 480
    let totalH = 2400
    let viewportH = 540
    let master = try makeRichPageMaster(width: width, height: totalH)
    let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(scale: 2.0))

    let offsets = [0, 110, 255, 380, 560, 740, 895, 1080, 1265, 1450, 1630, 1810, 1860]
    var confidences: [Double] = []
    for offset in offsets {
        let frame = try cropTopDown(master, y: offset, height: viewportH)
        let progress = try stitcher.append(image: frame)
        confidences.append(progress.confidence)
    }

    let result = try stitcher.finalize()
    #expect(result.width == width)
    #expect(result.height == totalH)
    #expect(confidences.dropFirst().allSatisfy { $0 > 0.92 })

    let mae = try meanAbsoluteError(result, master, insetX: 0)
    #expect(mae < 2.5)
}

@Test
func stripsOpaqueStickyHeaderFooterAndMovingScrollbar() async throws {
    let width = 480
    let contentH = 1800
    let viewportH = 520
    let headerH = 64
    let footerH = 48
    let contentMaster = try makeRichPageMaster(width: width, height: contentH)
    let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(scale: 1.0))

    let scrollStep = 140
    var y = 0
    var stepIndex = 0
    while y + viewportH <= contentH {
        let rawSlice = try cropTopDown(contentMaster, y: y, height: viewportH)
        let frac = Double(stepIndex) / 10.0
        let frame = try overlayChrome(frame: rawSlice, headerHeight: headerH, footerHeight: footerH, scrollbarFraction: frac)
        let progress = try stitcher.append(image: frame)
        if stepIndex > 0 {
            if case .appended(let delta, _, _) = progress.status {
                #expect(abs(delta - scrollStep) <= 1)
            } else {
                Issue.record("Expected appended status at step \(stepIndex), got \(progress.status)")
            }
        }
        y += scrollStep
        stepIndex += 1
    }

    let stitched = try stitcher.finalize()
    let expectedHeight = viewportH + (stepIndex - 1) * scrollStep
    #expect(abs(stitched.height - expectedHeight) <= 2)
}

@Test
func stripsTranslucentLiquidGlassHeaderWithPersistenceGate() async throws {
    let width = 480
    let contentH = 1600
    let viewportH = 520
    let glassHeaderH = 64
    let master = try makeRichPageMaster(width: width, height: contentH)
    let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(scale: 1.0))

    let offsets = [0, 120, 240, 360, 480, 600, 720, 840]
    var lastSafeTop = 0
    for (i, offset) in offsets.enumerated() {
        let raw = try cropTopDown(master, y: offset, height: viewportH)
        let frame = try overlayChrome(frame: raw, headerHeight: glassHeaderH, footerHeight: 0, scrollbarFraction: nil, translucentHeader: true)
        let progress = try stitcher.append(image: frame)
        lastSafeTop = progress.safeBand.lowerBound
        if i >= 2 {
            #expect(lastSafeTop >= glassHeaderH - 4)
        }
    }
    let stitched = try stitcher.finalize()
    #expect(stitched.height == viewportH + 7 * 120)
}

@Test
func guardsAgainstStationaryRollbackTooFastAndLowTextureWithRecovery() async throws {
    let width = 440
    let master = try makeRichPageMaster(width: width, height: 1800)
    let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(scale: 1.0, allowBidirectional: false))

    let f0 = try cropTopDown(master, y: 0, height: 500)
    let p0 = try stitcher.append(image: f0)
    #expect(p0.status == .initialized)

    // Stationary
    let pStat = try stitcher.append(image: f0)
    #expect(pStat.status == .stationary)

    // Valid forward scroll
    let f1 = try cropTopDown(master, y: 120, height: 500)
    let p1 = try stitcher.append(image: f1)
    if case .appended(let d, _, let h) = p1.status {
        #expect(d == 120 && h == 620)
    } else {
        Issue.record("Expected .appended, got \(p1.status)")
    }

    // Too fast (no overlap): 2 recovering grace frames, then 3rd escalates to .tooFast
    let fFar = try cropTopDown(master, y: 1100, height: 500)
    let pGrace1 = try stitcher.append(image: fFar)
    if case .recovering(_, let miss1) = pGrace1.status {
        #expect(miss1 == 1 && !pGrace1.isPaused)
    } else {
        Issue.record("Expected .recovering(missCount: 1), got \(pGrace1.status)")
    }
    let pGrace2 = try stitcher.append(image: fFar)
    if case .recovering(_, let miss2) = pGrace2.status {
        #expect(miss2 == 2 && !pGrace2.isPaused)
    } else {
        Issue.record("Expected .recovering(missCount: 2), got \(pGrace2.status)")
    }
    let pFar = try stitcher.append(image: fFar)
    if case .tooFast = pFar.status {
        #expect(pFar.isPaused)
    } else {
        Issue.record("Expected .tooFast on 3rd miss, got \(pFar.status)")
    }

    // Rollback (user scrolled back up)
    let fBack = try cropTopDown(master, y: 40, height: 500)
    let pBack = try stitcher.append(image: fBack)
    if case .rolledBack = pBack.status {
        #expect(pBack.isPaused)
    } else {
        Issue.record("Expected .rolledBack, got \(pBack.status)")
    }

    // Low texture (blank white frame)
    let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let blankCtx = try #require(CGContext(data: nil, width: width, height: 500, bitsPerComponent: 8, bytesPerRow: width * 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    blankCtx.setFillColor(.white)
    blankCtx.fill(CGRect(x: 0, y: 0, width: width, height: 500))
    let blank = try #require(blankCtx.makeImage())
    let pBlank = try stitcher.append(image: blank)
    #expect(pBlank.status == .lowTexture)

    // Automatic recovery once user returns to overlapping scroll position
    let f2 = try cropTopDown(master, y: 240, height: 500)
    let p2 = try stitcher.append(image: f2)
    if case .appended(let d2, _, let h2) = p2.status {
        #expect(d2 == 120 && h2 == 740 && !p2.isPaused)
    } else {
        Issue.record("Expected automatic recovery .appended, got \(p2.status)")
    }
    stitcher.cancel()
}

@Test
func undoLastSegmentRevertsHeightAndAllowsContinuedStitching() async throws {
    let width = 440
    let master = try makeRichPageMaster(width: width, height: 1400)
    let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(scale: 1.0))

    _ = try stitcher.append(image: try cropTopDown(master, y: 0, height: 480))
    _ = try stitcher.append(image: try cropTopDown(master, y: 120, height: 480))
    let p2 = try stitcher.append(image: try cropTopDown(master, y: 240, height: 480))
    #expect(p2.totalHeight == 720)

    let undone = try #require(stitcher.undoLastSegment())
    #expect(undone.totalHeight == 600)

    let pNext = try stitcher.append(image: try cropTopDown(master, y: 260, height: 480))
    #expect(pNext.totalHeight == 740)

    let result = try stitcher.finalize()
    #expect(result.height == 740)
}

@Test
func diskSpillEnforcesPermissionsThumbnailCapTileAssemblyAndZeroResidueCleanup() async throws {
    let width = 320
    let spillThreshold = 8192
    let totalH = 9600
    let master = try makeRichPageMaster(width: width, height: totalH)
    let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(scale: 1.0, spillThresholdPixels: spillThreshold))

    var y = 0
    let step = 450
    let viewport = 720
    while y + viewport <= totalH {
        let frame = try cropTopDown(master, y: y, height: viewport)
        _ = try stitcher.append(image: frame)
        y += step
    }

    for _ in 0..<100 where !stitcher.hasSpilledToDisk {
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(stitcher.hasSpilledToDisk)
    let stagingDir = try #require(stitcher.stagingDirectoryURL)
    #expect(!FileManager.default.fileExists(atPath: stagingDir.path))

    let thumb = try #require(stitcher.previewThumbnail())
    #expect(thumb.height <= 600)

    let tiles = try stitcher.finalizeTiles(tileHeight: 4096)
    #expect(tiles.count == 3)
    #expect(tiles.allSatisfy { $0.height <= 4096 })
    let combinedTileHeight = tiles.reduce(0) { $0 + $1.height }
    #expect(combinedTileHeight > spillThreshold)
    #expect(!FileManager.default.fileExists(atPath: stagingDir.path))

    // Also verify cancel() cleans up spilled directory
    let stitcher2 = ScrollingStitcher(config: ScrollingStitchConfig(scale: 1.0, spillThresholdPixels: spillThreshold))
    var y2 = 0
    while y2 + viewport <= totalH {
        _ = try stitcher2.append(image: try cropTopDown(master, y: y2, height: viewport))
        y2 += step
    }
    let dir2 = try #require(stitcher2.stagingDirectoryURL)
    #expect(!FileManager.default.fileExists(atPath: dir2.path))
    stitcher2.cancel()
    #expect(!FileManager.default.fileExists(atPath: dir2.path))
}

@Test
func manualScrollPerFrameLatencyMeetsRealtimeBudget() async throws {
    let width = 800
    let viewport = 600
    let master = try makeRichPageMaster(width: width, height: 3000)
    let offsets = stride(from: 0, through: 2200, by: 160).map { $0 }
    let frames = try offsets.map { try cropTopDown(master, y: $0, height: viewport) }

    func measure() throws -> Double {
        let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(scale: 2.0))
        defer { stitcher.cancel() }
        let start = ContinuousClock.now
        for frame in frames {
            _ = try stitcher.append(image: frame)
        }
        let elapsed = start.duration(to: .now)
        return (Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15) / Double(frames.count)
    }

    var samples: [Double] = []
    for _ in 0..<7 {
        samples.append(try measure())
    }
    let median = samples.sorted()[samples.count / 2]
    let sampleText = samples.map { String(format: "%.2f", $0) }.joined(separator: ", ")
    print("[benchmark] scrolling.stitch median=\(String(format: "%.2f", median))ms samples=[\(sampleText)]")
    #expect(median < 33.0)
}

private func overlayAnimatedPatch(on frame: CGImage, rect: CGRect, phase: Int) throws -> CGImage {
    let w = frame.width, h = frame.height
    let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let ctx = try #require(CGContext(
        data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    ctx.draw(frame, in: CGRect(x: 0, y: 0, width: w, height: h))
    let r = 0.2 + 0.7 * abs(sin(Double(phase) * 0.9))
    let g = 0.2 + 0.7 * abs(cos(Double(phase) * 1.3))
    let b = 0.2 + 0.7 * abs(sin(Double(phase) * 1.7 + 0.8))
    ctx.setFillColor(CGColor(srgbRed: r, green: g, blue: b, alpha: 1))
    ctx.fill(rect)
    ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.9))
    ctx.fill(CGRect(x: rect.minX + CGFloat((phase * 17) % max(10, Int(rect.width) - 24)), y: rect.midY - 8, width: 16, height: 16))
    return try #require(ctx.makeImage())
}

@Test
func animatedGIFDoesNotCauseFalseAppendsOrCorruptScroll() async throws {
    let width = 640
    let viewportH = 600
    let master = try makeRichPageMaster(width: width, height: 1800)
    let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(scale: 2.0))

    let base = try cropTopDown(master, y: 0, height: viewportH)
    #expect(try stitcher.append(image: base).status == .initialized)

    // Stationary page with 6 animating GIF frames in a 160x160 corner patch
    let gifRect = CGRect(x: 40, y: 220, width: 160, height: 160)
    for phase in 1...6 {
        let animFrame = try overlayAnimatedPatch(on: base, rect: gifRect, phase: phase)
        let p = try stitcher.append(image: animFrame)
        #expect(p.status == .stationary)
        #expect(p.totalHeight == viewportH)
    }

    // Scroll 4 steps while GIF continues animating
    let offsets = [140, 280, 420, 560]
    for (i, off) in offsets.enumerated() {
        let raw = try cropTopDown(master, y: off, height: viewportH)
        let anim = try overlayAnimatedPatch(on: raw, rect: gifRect, phase: i + 10)
        let p = try stitcher.append(image: anim)
        if case .appended(let delta, _, _) = p.status {
            #expect(abs(delta - 140) <= 2)
        } else {
            Issue.record("Expected .appended with animated GIF, got \(p.status)")
        }
    }
    let stitched = try stitcher.finalize()
    #expect(abs(stitched.height - (viewportH + 560)) <= 2)
}

@Test
func repeatedLayoutTableDisambiguatesAndPurePeriodicStripesDoNotHallucinate() async throws {
    let width = 600
    let totalH = 1800
    let viewportH = 600
    let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    // 1. Repeated-layout UI table: identical 80px row chrome, unique subtle marker per row
    let tableCtx = try #require(CGContext(
        data: nil, width: width, height: totalH, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    tableCtx.setFillColor(CGColor(srgbRed: 0.97, green: 0.97, blue: 0.98, alpha: 1))
    tableCtx.fill(CGRect(x: 0, y: 0, width: width, height: totalH))
    for row in 0..<(totalH / 80) {
        let cgY = totalH - (row + 1) * 80
        tableCtx.setFillColor(CGColor(srgbRed: 0.88, green: 0.90, blue: 0.93, alpha: 1))
        tableCtx.fill(CGRect(x: 24, y: cgY + 2, width: width - 48, height: 2))
        tableCtx.setFillColor(CGColor(srgbRed: 0.25, green: 0.30, blue: 0.38, alpha: 1))
        tableCtx.fill(CGRect(x: 36, y: cgY + 28, width: 80, height: 14))
        // Unique row-specific payload on the right half
        tableCtx.setFillColor(CGColor(srgbRed: 0.15, green: 0.45, blue: 0.85, alpha: 1))
        tableCtx.fill(CGRect(x: 220 + ((row * 37) % 240), y: cgY + 26, width: 32 + (row % 5) * 14, height: 18))
    }
    let tableMaster = try #require(tableCtx.makeImage())
    let tableStitcher = ScrollingStitcher(config: ScrollingStitchConfig(scale: 2.0))
    for off in [0, 160, 320, 480, 640, 800] {
        _ = try tableStitcher.append(image: try cropTopDown(tableMaster, y: off, height: viewportH))
    }
    let tableOut = try tableStitcher.finalize()
    #expect(abs(tableOut.height - (viewportH + 800)) <= 2)

    // 2. Pure identical periodic stripes (period = 40px): never hallucinate wild append
    let stripeCtx = try #require(CGContext(
        data: nil, width: width, height: totalH, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    stripeCtx.setFillColor(.white)
    stripeCtx.fill(CGRect(x: 0, y: 0, width: width, height: totalH))
    for row in 0..<(totalH / 40) {
        let cgY = totalH - (row + 1) * 40
        stripeCtx.setFillColor(CGColor(srgbRed: 0.2, green: 0.25, blue: 0.35, alpha: 1))
        stripeCtx.fill(CGRect(x: 40, y: cgY + 8, width: width - 80, height: 12))
    }
    let stripeMaster = try #require(stripeCtx.makeImage())
    let stripeStitcher = ScrollingStitcher(config: ScrollingStitchConfig(scale: 2.0))
    _ = try stripeStitcher.append(image: try cropTopDown(stripeMaster, y: 0, height: viewportH))
    let pStripe = try stripeStitcher.append(image: try cropTopDown(stripeMaster, y: 120, height: viewportH))
    if case .appended = pStripe.status {
        Issue.record("Pure identical periodic stripes should not commit an unverified ambiguous append")
    }
    stripeStitcher.cancel()
}

@Test
func multiAnchorRecoveryMatchesEarlierAnchorWhenLatestIsSkipped() async throws {
    let width = 480
    let viewportH = 520
    let master = try makeRichPageMaster(width: width, height: 2200)
    let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(scale: 2.0))

    _ = try stitcher.append(image: try cropTopDown(master, y: 0, height: viewportH))
    _ = try stitcher.append(image: try cropTopDown(master, y: 140, height: viewportH))
    // Frame 2 scrolls to y=280; then a transient far frame occurs (recovering), then a frame matching y=340 (still well overlapped with both anchor 1 and 2)
    _ = try stitcher.append(image: try cropTopDown(master, y: 280, height: viewportH))
    let pMiss = try stitcher.append(image: try cropTopDown(master, y: 1500, height: viewportH))
    if case .recovering = pMiss.status {} else {
        Issue.record("Expected .recovering on transient far frame, got \(pMiss.status)")
    }
    let pRecovered = try stitcher.append(image: try cropTopDown(master, y: 340, height: viewportH))
    if case .appended(let delta, _, let totalH) = pRecovered.status {
        #expect(abs(delta - 60) <= 2)
        #expect(abs(totalH - (viewportH + 340)) <= 2)
    } else {
        Issue.record("Expected recovery append, got \(pRecovered.status)")
    }
    stitcher.cancel()
}

@Test
func bidirectionalPrependAppendAndLoopClosureSnapWithoutDrift() async throws {
    let width = 520
    let totalH = 2600
    let viewportH = 560
    let master = try makeRichPageMaster(width: width, height: totalH)
    let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(scale: 2.0, allowBidirectional: true))

    let offsets = [800, 960, 1120, 960, 800, 620, 420, 200, 420, 620, 800, 1120, 1300]
    var sawPrepend = false
    var sawInCapturedRange = false
    for off in offsets {
        let p = try stitcher.append(image: try cropTopDown(master, y: off, height: viewportH))
        if case .prepended = p.status { sawPrepend = true }
        if case .inCapturedRange = p.status { sawInCapturedRange = true }
    }
    #expect(sawPrepend)
    #expect(sawInCapturedRange)
    #expect(stitcher.telemetry.loopClosureSnaps > 0)

    let stitched = try stitcher.finalize()
    let expectedH = (1300 + viewportH) - 200
    #expect(abs(stitched.height - expectedH) <= 2)

    let groundTruth = try cropTopDown(master, y: 200, height: stitched.height)
    let mae = try meanAbsoluteError(stitched, groundTruth, insetX: 20)
    #expect(mae < 2.5)
}

@Test
func provisionalSafeBandDelaysDiskSpillAndPromotesOrDiscardsCleanly() async throws {
    let width = 520
    let viewportH = 560
    let headerH = 84
    let master = try makeRichPageMaster(width: width, height: 2200)

    let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(scale: 2.0, spillThresholdPixels: 600))
    let f0 = try overlayChrome(frame: try cropTopDown(master, y: 0, height: viewportH), headerHeight: headerH, footerHeight: 0, scrollbarFraction: nil)
    let f1 = try overlayChrome(frame: try cropTopDown(master, y: 260, height: viewportH), headerHeight: headerH, footerHeight: 0, scrollbarFraction: nil)
    let f2 = try overlayChrome(frame: try cropTopDown(master, y: 480, height: viewportH), headerHeight: headerH, footerHeight: 0, scrollbarFraction: nil)

    _ = try stitcher.append(image: f0)
    let p1 = try stitcher.append(image: f1)
    #expect(!stitcher.hasSpilledToDisk)
    if case .appended = p1.status {} else {
        Issue.record("Expected provisional or committed append on f1, got \(p1.status)")
    }
    _ = try stitcher.append(image: f2)
    let result = try stitcher.finalize()
    #expect(abs(result.height - (viewportH + 480)) <= 4)
}

@Test
func shadowModeMotionPredictorRecordsHitAndFallbackTelemetry() async throws {
    let width = 520
    let viewportH = 560
    let master = try makeRichPageMaster(width: width, height: 2400)
    let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(scale: 2.0))

    for off in [0, 120, 260, 420, 600, 780, 960, 1020, 1280] {
        _ = try stitcher.append(image: try cropTopDown(master, y: off, height: viewportH))
    }
    let tel = stitcher.telemetry
    #expect(tel.predictionAttempts > 0)
    #expect(abs((tel.hitRate + tel.fallbackRate) - 1.0) < 1e-6)
    stitcher.cancel()
}

@Test
func oddPixelDimensionsStitchCleanly() async throws {
    let width = 801
    let height = 1401
    let viewportH = 601
    let master = try makeRichPageMaster(width: width, height: height)
    let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(scale: 2.0))
    for off in [0, 180, 360, 540, 800] {
        _ = try stitcher.append(image: try cropTopDown(master, y: off, height: viewportH))
    }
    let out = try stitcher.finalize()
    #expect(out.width == width)
    #expect(abs(out.height - height) <= 2)
}

@Test
func stitchesThinTextWithWideMarginsAndIrregularNonMultipleOf4Steps() async throws {
    let width = 1200
    let totalH = 2400
    let viewportH = 900
    let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let ctx = try #require(CGContext(
        data: nil, width: width, height: totalH, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    ctx.setFillColor(CGColor(srgbRed: 0.99, green: 0.99, blue: 0.99, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: totalH))

    // Left-aligned 2px thin text-like strokes occupying <40% width, leaving >55% right whitespace
    var y = 16
    var lineIdx = 0
    while y < totalH - 24 {
        let cgY = totalH - y - 4
        ctx.setFillColor(CGColor(srgbRed: 0.10, green: 0.12, blue: 0.16, alpha: 1))
        let wordCount = 3 + (lineIdx % 4)
        var x = 48 + ((lineIdx * 23) % 40)
        for w in 0..<wordCount {
            let wordW = 18 + ((lineIdx * 17 + w * 29) % 52)
            ctx.fill(CGRect(x: x, y: cgY, width: wordW, height: 2))
            if (lineIdx + w) % 2 == 0 {
                ctx.fill(CGRect(x: x + 4, y: cgY - 6, width: 2, height: 8))
            }
            x += wordW + 10
        }
        y += 19
        lineIdx += 1
    }

    let master = try #require(ctx.makeImage())
    let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(scale: 2.0))
    let offsets = [0, 17, 59, 113, 182, 267, 361, 478, 603, 745, 902, 1089, 1277, 1463]

    for (idx, off) in offsets.enumerated() {
        let frame = try cropTopDown(master, y: off, height: viewportH)
        let progress = try stitcher.append(image: frame)
        if idx == 0 {
            #expect(progress.status == .initialized)
        } else if case .appended(let delta, _, _) = progress.status {
            let expectedDelta = off - offsets[idx - 1]
            #expect(abs(delta - expectedDelta) <= 2)
        } else {
            Issue.record("Expected .appended at step \(idx) (offset \(off)), got \(progress.status)")
        }
    }

    let result = try stitcher.finalize()
    #expect(abs(result.height - (1463 + viewportH)) <= 2)
    let groundTruth = try cropTopDown(master, y: 0, height: result.height)
    let mae = try meanAbsoluteError(result, groundTruth, insetX: 0)
    #expect(mae < 2.5)
}

@Test
func longScrollWithDynamicMidScreenWidgetAndSlowSubStrideNeverTriggersFalseTooFast() async throws {
    let width = 1000
    let totalH = 8000
    let viewportH = 800
    let master = try makeRichPageMaster(width: width, height: totalH)
    let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(
        scale: 2.0,
        spillThresholdPixels: 2048,
        minCommitStridePixels: 48
    ))

    // Dynamic 120x36 widget inside top 30% of viewport (y=180..216 in top-down = CG y=584..620)
    let widgetRect = CGRect(x: 80, y: 584, width: 120, height: 36)

    // 130+ slow frames (12..18 px/frame) -> brisk frames (140..580 px, including ~82% step = 650px) -> 22px final step + 4 still frames
    var offsets: [Int] = [0]
    var cur = 0
    for i in 0..<130 {
        cur += 12 + (i % 7)
        offsets.append(cur)
    }
    for step in [140, 220, 340, 480, 650, 280, 190] {
        cur += step
        offsets.append(cur)
    }
    let finalOffset = cur + 22
    offsets.append(contentsOf: [finalOffset, finalOffset, finalOffset, finalOffset])

    var lastSafeBand: ClosedRange<Int> = 0...0
    for (idx, off) in offsets.enumerated() {
        let raw = try cropTopDown(master, y: off, height: viewportH)
        let frame = try overlayAnimatedPatch(on: raw, rect: widgetRect, phase: idx + 1)
        let progress = try stitcher.append(image: frame)
        lastSafeBand = progress.safeBand
        switch progress.status {
        case .tooFast, .recovering:
            Issue.record("Unexpected miss status \(progress.status) at step \(idx) offset \(off)")
        default:
            break
        }
    }

    #expect(lastSafeBand.lowerBound == 0)
    #expect(lastSafeBand.upperBound >= viewportH - 1)
    for _ in 0..<100 where !stitcher.hasSpilledToDisk {
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(stitcher.hasSpilledToDisk)
    let stagingDir = try #require(stitcher.stagingDirectoryURL)
    #expect(!FileManager.default.fileExists(atPath: stagingDir.path))

    let thumb = try #require(stitcher.previewThumbnail())
    #expect(thumb.height <= 600)

    let result = try stitcher.finalize()
    #expect(abs(result.height - (finalOffset + viewportH)) <= 4)
}

@Test
func thumbnailPreservesUniformFullPageOverviewAcrossVeryTallCapture() async throws {
    let width = 1000
    let totalH = 15000
    let viewportH = 900
    let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let ctx = try #require(CGContext(
        data: nil, width: width, height: totalH, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    // Top 1/3 red-tinted, middle 1/3 green-tinted, bottom 1/3 blue-tinted
    let bandH = totalH / 3
    ctx.setFillColor(CGColor(srgbRed: 0.92, green: 0.25, blue: 0.25, alpha: 1))
    ctx.fill(CGRect(x: 0, y: totalH - bandH, width: width, height: bandH))
    ctx.setFillColor(CGColor(srgbRed: 0.25, green: 0.88, blue: 0.30, alpha: 1))
    ctx.fill(CGRect(x: 0, y: totalH - 2 * bandH, width: width, height: bandH))
    ctx.setFillColor(CGColor(srgbRed: 0.25, green: 0.32, blue: 0.92, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: bandH))

    // Unique high-contrast text-like stripes along full height so every step registers cleanly
    var y = 16
    var idx = 0
    while y < totalH - 24 {
        let cgY = totalH - y - 10
        ctx.setFillColor(CGColor(srgbRed: 0.10, green: 0.10, blue: 0.12, alpha: 0.85))
        let barW = 140 + ((idx * 67) % 420)
        let xOff = 40 + ((idx * 89) % 300)
        ctx.fill(CGRect(x: xOff, y: cgY, width: barW, height: 8))
        y += 26
        idx += 1
    }
    let master = try #require(ctx.makeImage())
    let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(
        scale: 2.0,
        spillThresholdPixels: 2048,
        minCommitStridePixels: 48
    ))

    var off = 0
    while off + viewportH <= totalH {
        _ = try stitcher.append(image: try cropTopDown(master, y: off, height: viewportH))
        off += 280
    }
    _ = try stitcher.append(image: try cropTopDown(master, y: totalH - viewportH, height: viewportH))

    let thumb = try #require(stitcher.previewThumbnail())
    #expect(thumb.height <= 600 && thumb.height >= 400)
    let thumbAspect = Double(thumb.width) / Double(thumb.height)
    let expectedAspect = Double(width) / Double(totalH)
    #expect(abs(thumbAspect - expectedAspect) <= 0.025)

    // Render thumb into known RGBA buffer and verify top/middle/bottom bands appear at exact proportional Y
    var rgba = [UInt8](repeating: 0, count: thumb.width * thumb.height * 4)
    let normCtx = try #require(CGContext(
        data: &rgba, width: thumb.width, height: thumb.height, bitsPerComponent: 8, bytesPerRow: thumb.width * 4,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    normCtx.draw(thumb, in: CGRect(x: 0, y: 0, width: thumb.width, height: thumb.height))

    func avgRGB(fractionY: Double) -> (r: Double, g: Double, b: Double) {
        let row = min(thumb.height - 1, max(0, Int(Double(thumb.height) * fractionY)))
        var rSum = 0.0, gSum = 0.0, bSum = 0.0
        for x in 0..<thumb.width {
            let idx = (row * thumb.width + x) * 4
            rSum += Double(rgba[idx])
            gSum += Double(rgba[idx + 1])
            bSum += Double(rgba[idx + 2])
        }
        let n = Double(thumb.width)
        return (rSum / n, gSum / n, bSum / n)
    }

    let topRGB = avgRGB(fractionY: 0.16)
    let midRGB = avgRGB(fractionY: 0.50)
    let botRGB = avgRGB(fractionY: 0.84)
    #expect(topRGB.r > topRGB.g + 40 && topRGB.r > topRGB.b + 40)
    #expect(midRGB.g > midRGB.r + 40 && midRGB.g > midRGB.b + 40)
    #expect(botRGB.b > botRGB.r + 40 && botRGB.b > botRGB.g + 40)

    stitcher.cancel()
}

@Test
func tailPreviewKeepsFullTargetWidthAndFlagsTopCropOnTallScroll() throws {
    // 1. Tall 1000 x 6000 -> full 380px width, 640px height, cropped top = true
    let tallBuf = StripDiskStagingBuffer(width: 1000, spillThresholdPixels: 2048)
    let tallStrip = Data(repeating: 0xAB, count: 1000 * 3000 * 4)
    _ = try tallBuf.appendStrip(rgbaPixels: tallStrip, height: 3000)
    _ = try tallBuf.appendStrip(rgbaPixels: tallStrip, height: 3000)

    let tallResult = try #require(tallBuf.makeTailPreviewImage(maxWidth: 380, maxHeight: 640))
    #expect(tallResult.image.width == 380)
    #expect(tallResult.image.height == 640)
    #expect(tallResult.isCroppedTop && !tallResult.isCroppedBottom)

    // Prepend a distinct bright-red top strip and verify focusEdge: .top updates the top preview
    var redTopStrip = Data(count: 1000 * 600 * 4)
    redTopStrip.withUnsafeMutableBytes { raw in
        guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
        for i in stride(from: 0, to: 1000 * 600 * 4, by: 4) {
            base[i] = 250
            base[i + 1] = 20
            base[i + 2] = 20
            base[i + 3] = 255
        }
    }
    _ = try tallBuf.prependStrip(rgbaPixels: redTopStrip, height: 600)
    let topResult = try #require(tallBuf.makeTailPreviewImage(maxWidth: 380, maxHeight: 640, focusEdge: .top))
    #expect(topResult.image.width == 380)
    #expect(topResult.image.height == 640)
    #expect(!topResult.isCroppedTop && topResult.isCroppedBottom)

    var pixel = [UInt8](repeating: 0, count: 4)
    let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let ctx = try #require(CGContext(
        data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    ctx.draw(topResult.image, in: CGRect(x: 0, y: -Double(topResult.image.height - 10), width: Double(topResult.image.width), height: Double(topResult.image.height)))
    #expect(pixel[0] > 200 && pixel[1] < 80)
    tallBuf.purge()

    // 2. Short 1000 x 600 -> full 380px width, < 640px height, no cropping
    let shortBuf = StripDiskStagingBuffer(width: 1000, spillThresholdPixels: 2048)
    let shortStrip = Data(repeating: 0xCD, count: 1000 * 600 * 4)
    _ = try shortBuf.appendStrip(rgbaPixels: shortStrip, height: 600)

    let shortResult = try #require(shortBuf.makeTailPreviewImage(maxWidth: 380, maxHeight: 640))
    #expect(shortResult.image.width == 380)
    #expect(shortResult.image.height < 640)
    #expect(!shortResult.isCroppedTop && !shortResult.isCroppedBottom)
    shortBuf.purge()
}


@Test
func backpressureDropGateRejectsHighResidualCompetingPeaksAndInsufficientOverlap() {
    func result(
        deltaY: Int = 360,
        p85: Double = 4,
        secondPeak: Double = 0.80,
        margin: Double = 0.10,
        ambiguous: Bool = false
    ) -> ScrollingStitcher.RegistrationResult {
        ScrollingStitcher.RegistrationResult(
            deltaY: deltaY,
            confidence: 0.97,
            p25AlignedMAD: 1,
            p60AlignedMAD: 2,
            isAmbiguousPeriodic: ambiguous,
            residualsReadyForDeltaY: true,
            coarseSearchMs: 1,
            p85AlignedMAD: p85,
            secondPeakZNCC: secondPeak,
            peakZNCCMargin: margin
        )
    }

    #expect(ScrollingStitcher.passesBackpressureDropGate(result(), safeHeight: 1400))
    #expect(!ScrollingStitcher.passesBackpressureDropGate(result(p85: 8.01), safeHeight: 1400))
    #expect(!ScrollingStitcher.passesBackpressureDropGate(result(secondPeak: 0.96, margin: 0.039), safeHeight: 1400))
    #expect(ScrollingStitcher.passesBackpressureDropGate(result(secondPeak: 0.96, margin: 0.04), safeHeight: 1400))
    #expect(!ScrollingStitcher.passesBackpressureDropGate(result(deltaY: 1200), safeHeight: 1400))
    #expect(!ScrollingStitcher.passesBackpressureDropGate(result(deltaY: 1400), safeHeight: 1400))
    #expect(!ScrollingStitcher.passesBackpressureDropGate(result(ambiguous: true), safeHeight: 1400))
}


private func appendBGRAImageForBackpressureTest(
    _ image: CGImage,
    to stitcher: ScrollingStitcher,
    hadDrop: Bool
) throws -> ScrollingStitchProgress {
    let width = image.width
    let height = image.height
    var pixels = Data(count: width * height * 4)
    try pixels.withUnsafeMutableBytes { raw in
        let context = try #require(CGContext(
            data: raw.baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
    return try pixels.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { throw ScrollingStitchError.invalidImage }
        return try stitcher.appendBGRA(
            base,
            width: width,
            height: height,
            bytesPerRow: width * 4,
            hadBackpressureDrop: hadDrop
        )
    }
}

@Test
func backpressureDropWithZeroOverlapPausesInsteadOfAppendingAcrossGap() throws {
    let width = 440
    let viewportHeight = 500
    let master = try makeRichPageMaster(width: width, height: 1800)
    let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(
        scale: 1,
        recoveryGraceFrames: 1,
        allowBidirectional: false
    ))
    defer { stitcher.cancel() }

    _ = try appendBGRAImageForBackpressureTest(
        try cropTopDown(master, y: 0, height: viewportHeight),
        to: stitcher,
        hadDrop: false
    )
    _ = try appendBGRAImageForBackpressureTest(
        try cropTopDown(master, y: 120, height: viewportHeight),
        to: stitcher,
        hadDrop: false
    )

    let farFrame = try cropTopDown(master, y: 1100, height: viewportHeight)
    let recovering = try appendBGRAImageForBackpressureTest(farFrame, to: stitcher, hadDrop: true)
    guard case .recovering(_, let missCount) = recovering.status else {
        Issue.record("Expected recovering after a dropped zero-overlap frame, got \(recovering.status)")
        return
    }
    #expect(missCount == 1)
    #expect(recovering.totalHeight == 620)

    let paused = try appendBGRAImageForBackpressureTest(farFrame, to: stitcher, hadDrop: true)
    guard case .tooFast = paused.status else {
        Issue.record("Expected tooFast after repeated zero-overlap misses, got \(paused.status)")
        return
    }
    #expect(paused.isPaused)
    #expect(paused.totalHeight == 620)
}

@Test("ProvisionalSafeBand trims initial sticky footer without ghost bar and supports clean rollback")
func provisionalSafeBandTrimsInitialStickyFooterWithoutGhostBarAndSupportsCleanRollback() throws {
    let width = 480
    let viewportH = 1000
    let footerH = 80
    let master = try makeRichPageMaster(width: width, height: 1800)

    func overlayTranslucentFooter(_ base: CGImage, height footerH: Int) throws -> CGImage {
        let w = base.width, h = base.height
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try #require(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(base, in: CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setFillColor(CGColor(srgbRed: 0.95, green: 0.96, blue: 0.98, alpha: 0.72))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: footerH))
        return try #require(ctx.makeImage())
    }

    let f0 = try overlayTranslucentFooter(try cropTopDown(master, y: 0, height: viewportH), height: footerH)
    let f1 = try overlayTranslucentFooter(try cropTopDown(master, y: 200, height: viewportH), height: footerH)
    let f2 = try overlayTranslucentFooter(try cropTopDown(master, y: 400, height: viewportH), height: footerH)

    // 1. Promotion path: f1 enters provisionalMode and trims Frame 0's 80px sticky footer on promotion.
    let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(scale: 1, minCommitStridePixels: 0))
    defer { stitcher.cancel() }
    let p0 = try stitcher.append(image: f0)
    let p1 = try stitcher.append(image: f1)
    let p2 = try stitcher.append(image: f2)
    let result = try stitcher.finalize()
    let masterData = try #require(master.dataProvider?.data)
    let mPtr = try #require(CFDataGetBytePtr(masterData))
    let resData = try #require(result.dataProvider?.data)
    let rPtr = try #require(CFDataGetBytePtr(resData))
    var diffSum = 0.0
    var diffCount = 0
    for y in 920..<1000 {
        for x in stride(from: 20, to: width - 20, by: 4) {
            let mOff = y * master.bytesPerRow + x * 4
            let rOff = y * result.bytesPerRow + x * 4
            diffSum += abs(Double(rPtr[rOff]) - Double(mPtr[mOff]))
                + abs(Double(rPtr[rOff + 1]) - Double(mPtr[mOff + 1]))
                + abs(Double(rPtr[rOff + 2]) - Double(mPtr[mOff + 2]))
            diffCount += 3
        }
    }
    let mad = diffSum / Double(max(1, diffCount))
    #expect(p1.isProvisional)
    #expect(stitcher.telemetry.provisionalPromotions == 1)
    #expect(result.height == 1400)
    #expect(mad < 1.0)

    // 2. Rollback path: invalid Frame 2 restores exact Frame 0 height 1000 with untouched sticky footer.
    let rbStitcher = ScrollingStitcher(config: ScrollingStitchConfig(scale: 1, minCommitStridePixels: 0))
    defer { rbStitcher.cancel() }
    _ = try rbStitcher.append(image: f0)
    let rb1 = try rbStitcher.append(image: f1)
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let blankCtx = try #require(CGContext(data: nil, width: width, height: viewportH, bitsPerComponent: 8, bytesPerRow: width * 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    blankCtx.setFillColor(CGColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1))
    blankCtx.fill(CGRect(x: 0, y: 0, width: width, height: viewportH))
    let blank = try #require(blankCtx.makeImage())
    _ = try rbStitcher.append(image: blank)
    let rbResult = try rbStitcher.finalize()
    #expect(rb1.isProvisional)
    #expect(rbStitcher.telemetry.provisionalRollbacks == 1)
    #expect(rbResult.height == viewportH)

    print(String(format: "[root-cause-after] provisional_footer_finalH=%d expected=1400 rows920_999_mad=%.2f p0=%d p1=%d p2=%d rollbackH=%d p1Prov=%d prom=%d rb=%d",
                 result.height, mad, p0.totalHeight, p1.totalHeight, p2.totalHeight, rbResult.height,
                 p1.isProvisional ? 1 : 0, stitcher.telemetry.provisionalPromotions, rbStitcher.telemetry.provisionalRollbacks))
}
