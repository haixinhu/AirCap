import AirCapCore
import AnnotationEditorKit
import AppKit
import CaptureKitEngine
import CoreFoundationKit
import CoreGraphics
import CoreImage
import CoreVideo
import Darwin
import Foundation
import ImageIO
import ImageProcessingKit
import IOSurface
import os
import OutputAndCloudKit
import QuartzCore
import UniformTypeIdentifiers
import VisionIntelKit

struct ScrollingSingleMetrics: Sendable, Codable {
    let scenario: String
    let width: Int
    let frames: Int
    let frameP50Ms: Double
    let frameP95Ms: Double
    let frameP99Ms: Double
    let frameMaxMs: Double
    let registrationTotalMs: Double
    let finalizeMs: Double
    let finalizeStartFootprintMiB: Double
    let finalizePeakFootprintMiB: Double
    let finalizeDeltaFootprintMiB: Double
    let outputHeight: Int
    let expectedHeight: Int
    let ringDropped: UInt64
    let tooFastCount: Int
    let mae: Double?
}

struct ScrollingMutationBenchMetrics: Sendable, Codable {
    let operation: String
    let width: Int
    let initialHeightPx: Int
    let initialStripCount: Int
    let spilledStripCount: Int
    let iterations: Int
    let p50Ms: Double
    let p95Ms: Double
    let maxMs: Double
    let footprintDeltaMiB: Double
}

struct ScrollingBenchSummary: Sendable, Codable {
    let continuous: [ScrollingSingleMetrics]
    let diskSpilledMutations: [ScrollingMutationBenchMetrics]
}

struct RealTranslationItemMetrics: Sendable, Codable {
    let file: String
    let width: Int
    let height: Int
    let ocrBlocks: Int
    let complexBlocks: Int
    let truncatedBlocks: Int
    let outsideOCRCollateralPx: Int
    let ocrMs: Double
    let sampleMs: Double
    let patchMs: Double
    let layoutMs: Double
    let compMs: Double
    let renderTotalMs: Double
    let usedDocumentEngine: Bool
    let p3Required: Bool
    let p3Verified: Bool
}

struct RealTranslationSummary: Sendable, Codable {
    let count: Int
    let totalOCRBlocks: Int
    let totalComplexBlocks: Int
    let totalTruncatedBlocks: Int
    let totalOutsideOCRCollateralPx: Int
    let p50SampleMs: Double
    let p95SampleMs: Double
    let p50PatchMs: Double
    let p95PatchMs: Double
    let p50LayoutMs: Double
    let p95LayoutMs: Double
    let p50CompMs: Double
    let p95CompMs: Double
    let p50RenderTotalMs: Double
    let p95RenderTotalMs: Double
    let docEngineSuccessCount: Int
    let docEngineFallbackCount: Int
    let p3PreservedRate: Double
    let items: [RealTranslationItemMetrics]
}

struct RealScrollingManifest: Sendable, Codable {
    let id: String
    let category: String
    let frameFiles: [String]
    let expectedHeightPx: Int
    let scale: Double
    let stickyHeaderHeightPx: Int
    let offsetsPx: [Int]
    let hasReversal: Bool
    let hasLazySwap: Bool
    let expectedCapHit: Bool
}

struct RealScrollingItemMetrics: Sendable, Codable {
    let id: String
    let category: String
    let frameCount: Int
    let outputWidth: Int
    let outputHeight: Int
    let expectedHeightPx: Int
    let heightErrorPx: Int
    let hit32768Cap: Bool
    let expectedCapHit: Bool
    let completed: Bool
    let seamResidualMAE: Double
    let stickyHeaderDuplicateCount: Int
    let falseTooFastCount: Int
    let frameP99Ms: Double
    let finalizeMs: Double
    let finalizeDeltaFootprintMiB: Double
    let error: String?
}

struct RealScrollingSummary: Sendable, Codable {
    let count: Int
    let completedCount: Int
    let successRate: Double
    let totalFalseTooFast: Int
    let totalStickyDuplicates: Int
    let capHits: Int
    let meanHeightErrorPx: Double
    let meanSeamResidualMAE: Double
    let p95FrameP99Ms: Double
    let p95FinalizeMs: Double
    let p95FinalizeDeltaFootprintMiB: Double
    let items: [RealScrollingItemMetrics]
}

struct MemoryAuditSessionSample: Sendable, Codable {
    let mode: String
    let session: Int
    let beforeResidentMiB: Double
    let beforeFootprintMiB: Double
    let afterAppendFootprintMiB: Double
    let afterFinalizeHoldingFootprintMiB: Double
    let afterReleaseFootprintMiB: Double
    let afterSettleFootprintMiB: Double
    let openFDCount: Int
}

struct MemoryAuditSummary: Sendable, Codable {
    let samples: [MemoryAuditSessionSample]
    let modeAGrowthMiB: Double
    let modeBGrowthMiB: Double
    let modeCGrowthMiB: Double
    let fdDelta: Int
}

struct HDRBenchSummary: Sendable, Codable {
    let sdrFastPathMedianMs: Double
    let float16PeakScanMedianMs: Double
    let float16SinglePixelDetected: Bool
    let float16DetectedPeak: Float
    let falseHDRDetectedAsSDR: Bool
    let pqInspectorMedianMs: Double
    let pqDetectedPeak: Float
    let headroomRoundTripPreserved: Bool
    let metalAvailable: Bool
    let metalDeviceName: String?
    let metalLibraryCompileMs: Double
    let metalPSOColdMs: Double
    let metalPSOArchiveMs: Double
    let metalFloat16PassthroughMedianMs: Double?
    let metalFloat16PeakPreserved: Bool
    let toneMap3024x1964MedianMs: Double?
    let liveCaptureSDRFlagOffMs: Double?
    let liveCaptureSDRFlagOnMs: Double?
    let liveCaptureEDRWindowMs: Double?
    let liveCaptureEDRWindowBPC: Int?
    let liveCaptureEDRWindowHeadroom: Float?
    let liveCaptureEDRWindowPeak: Float?
    let liveCaptureEDRWindowSDRRefBPC: Int?
    let backdropSDRCPUMedianMs: Double?
    let backdropSDRMetalMedianMs: Double?
    let backdropHDRCPUMedianMs: Double?
    let backdropHDRMetalMedianMs: Double?
    let backdropHDRPeakPreserved: Bool?
    let renderHDR4KAnnotationsMedianMs: Double?
    let rotateHDR4KMedianMs: Double?
    let livePinnedEDRCapturedPeak: Float?
    let livePinnedEDRCapturedBPC: Int?
    let liveEditorCanvasEDRCapturedPeak: Float?
    let liveEditorCanvasEDRCapturedBPC: Int?
    let liveEditorCanvasSDRPreviewCapturedPeak: Float?
    let exportHEICGainMap3KMs: Double?
    let exportHEICGainMap3KBytes: Int?
    let exportHEICGainMapISOValid: Bool?
    let exportHEICGainMapHDRPeak: Float?
    let exportJPEGGainMap3KMs: Double?
    let exportJPEGGainMap3KBytes: Int?
    let exportJPEGGainMapISOValid: Bool?
    let exportJPEGGainMapHDRPeak: Float?
    let exportPNGPQ163KMs: Double?
    let exportPNGPQ163KBytes: Int?
    let exportPNGPQ16HDRPeak: Float?
    let exportSDRJPEG3KMs: Double?
    let exportSDRHEIC3KMs: Double?
    let exportClipboardOption1HDR3KMs: Double?
    let exportClipboardOption1HDRBPC: Int?
    let exportClipboardOption1HDRIsSDR: Bool?
}

struct PerfBenchmarkReport: Sendable, Codable {
    let timestamp: String
    let suite: String
    let translation: TranslationScorecardSummary?
    let scrolling: ScrollingBenchSummary?
    let realTranslation: RealTranslationSummary?
    let realScrolling: RealScrollingSummary?
    let memoryAudit: MemoryAuditSummary?
    let hdr: HDRBenchSummary?
}

private nonisolated func benchMs(_ start: ContinuousClock.Instant) -> Double {
    let d = start.duration(to: .now)
    return Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
}

private nonisolated func benchPercentile(_ values: [Double], _ fraction: Double) -> Double {
    guard !values.isEmpty else { return 0 }
    let sorted = values.sorted()
    let idx = min(sorted.count - 1, max(0, Int(Double(sorted.count) * fraction)))
    return sorted[idx]
}

private nonisolated func benchProcessBytes() -> (resident: Int, footprint: Int) {
    var info = rusage_info_current()
    let status = withUnsafeMutablePointer(to: &info) { pointer -> Int32 in
        pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rebound in
            proc_pid_rusage(getpid(), RUSAGE_SELF, rebound)
        }
    }
    guard status == 0 else { return (0, 0) }
    return (Int(info.ri_resident_size), Int(info.ri_phys_footprint))
}

private nonisolated func benchMiB(_ bytes: Int) -> Double {
    Double(bytes) / 1_048_576.0
}

private nonisolated func benchOpenFDCount() -> Int {
    guard let entries = try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd") else {
        return -1
    }
    return entries.count
}

private nonisolated func benchRepoRoot() -> URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
}

private nonisolated func benchLoadPNG(at url: URL) -> CGImage? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(source, 0, nil)
}

private nonisolated func benchRaster(_ image: CGImage, colorSpace: CGColorSpace) -> (width: Int, height: Int, bytesPerRow: Int, bytes: [UInt8])? {
    let w = image.width
    let h = image.height
    guard w > 0, h > 0 else { return nil }
    var bytes = [UInt8](repeating: 0, count: w * h * 4)
    let ok = bytes.withUnsafeMutableBytes { raw -> Bool in
        guard let base = raw.baseAddress,
              let ctx = CGContext(
                data: base, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return false }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return true
    }
    return ok ? (w, h, w * 4, bytes) : nil
}

private nonisolated func benchMakeScrollingMaster(width: Int, height: Int) throws -> CGImage {
    guard let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw CocoaError(.fileWriteUnknown)
    }
    for row in 0..<height {
        let r = 0.94 + 0.03 * sin(Double(row) * 0.037)
        let g = 0.95 + 0.025 * sin(Double(row) * 0.043 + 0.7)
        let b = 0.96 + 0.02 * sin(Double(row) * 0.059 + 1.3)
        context.setFillColor(CGColor(srgbRed: r, green: g, blue: b, alpha: 1))
        context.fill(CGRect(x: 0, y: row, width: width, height: 1))
    }
    var y = 12
    var idx = 0
    while y < height - 24 {
        let barW = 120 + ((idx * 41) % max(120, width - 260))
        let x = 36 + ((idx * 53) % max(40, width - barW - 72))
        let cgY = height - y - 20
        context.setFillColor(CGColor(
            srgbRed: 0.2 + 0.65 * abs(sin(Double(idx) * 0.55)),
            green: 0.2 + 0.65 * abs(sin(Double(idx) * 0.95 + 1.1)),
            blue: 0.2 + 0.65 * abs(sin(Double(idx) * 1.35 + 2.2)),
            alpha: 1
        ))
        context.fill(CGRect(x: x, y: cgY, width: barW, height: 20))
        context.setFillColor(CGColor(srgbRed: 0.12, green: 0.14, blue: 0.18, alpha: 1))
        context.fill(CGRect(x: 42 + ((idx * 31) % 90), y: cgY + 4, width: 18, height: 12))
        context.fill(CGRect(x: width - 150 - ((idx * 19) % 80), y: cgY + 4, width: 24, height: 12))
        y += 32
        idx += 1
    }
    guard let image = context.makeImage() else { throw CocoaError(.fileWriteUnknown) }
    return image
}

private nonisolated func benchMakePixelBufferBox(data: Data, width: Int, height: Int) throws -> UncheckedPixelBufferBox {
    var pb: CVPixelBuffer?
    let attrs: [CFString: Any] = [
        kCVPixelBufferBytesPerRowAlignmentKey: 64,
        kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
    ]
    guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb) == kCVReturnSuccess,
          let pb,
          CVPixelBufferLockBaseAddress(pb, []) == kCVReturnSuccess,
          let base = CVPixelBufferGetBaseAddress(pb) else {
        throw CocoaError(.fileWriteUnknown)
    }
    let bpr = CVPixelBufferGetBytesPerRow(pb)
    data.withUnsafeBytes { raw in
        guard let src = raw.baseAddress else { return }
        for row in 0..<height {
            memcpy(base.advanced(by: row * bpr), src.advanced(by: row * width * 4), width * 4)
        }
    }
    CVPixelBufferUnlockBaseAddress(pb, [])
    return UncheckedPixelBufferBox(pb)
}

private nonisolated func benchMAE(_ lhs: CGImage, _ rhs: CGImage, insetX: Int) -> Double? {
    guard lhs.width == rhs.width, lhs.height == rhs.height,
          let providerA = lhs.dataProvider?.data,
          let providerB = rhs.dataProvider?.data,
          let dataA = CFDataGetBytePtr(providerA),
          let dataB = CFDataGetBytePtr(providerB) else {
        return nil
    }
    let w = lhs.width
    let h = lhs.height
    var diff = 0
    var count = 0
    for y in stride(from: 0, to: h, by: 2) {
        for x in stride(from: insetX, to: w - insetX, by: 2) {
            let a = y * lhs.bytesPerRow + x * 4
            let b = y * rhs.bytesPerRow + x * 4
            diff += abs(Int(dataA[a]) - Int(dataB[b]))
            diff += abs(Int(dataA[a + 1]) - Int(dataB[b + 1]))
            diff += abs(Int(dataA[a + 2]) - Int(dataB[b + 2]))
            count += 3
        }
    }
    withExtendedLifetime((providerA, providerB)) {}
    return Double(diff) / Double(max(1, count))
}

private nonisolated final class BenchRegTimer: @unchecked Sendable {
    private struct State {
        var start: ContinuousClock.Instant?
        var totalMs: Double = 0.0
    }
    private let lock = OSAllocatedUnfairLock(initialState: State())

    func record(_ event: ScrollingBaselineEvent) {
        guard event.phase == .registration else { return }
        let now = ContinuousClock.now
        lock.withLock { state in
            if event.isStart {
                state.start = now
            } else if let s = state.start {
                let d = s.duration(to: now)
                state.totalMs += Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
                state.start = nil
            }
        }
    }

    var totalMs: Double {
        lock.withLock { $0.totalMs }
    }
}

private nonisolated func runSingleScrollingContinuous(width: Int) async throws -> ScrollingSingleMetrics {
    let viewportHeight = 1400
    let offsets = (0..<60).map { $0 * 360 }
    let expectedHeight = viewportHeight + offsets.last!
    let master = try benchMakeScrollingMaster(width: width, height: expectedHeight)
    let ring = ScrollingCaptureFrameRing(capacity: 5)
    let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(
        scale: 2.0,
        spillThresholdPixels: 4096,
        recoveryGraceFrames: 4,
        minCommitStridePixels: 48
    ))
    let regTimer = BenchRegTimer()
    ScrollingBaselineProbe.setHandler { event in
        regTimer.record(event)
    }
    defer { ScrollingBaselineProbe.setHandler(nil) }

    let consumer = Task.detached(priority: .userInitiated) { () throws -> ([Double], [ScrollingStitchStatus], Int, Int, Double, Int, Int, Int, Double?) in
        var frameMs: [Double] = []
        var statuses: [ScrollingStitchStatus] = []
        while true {
            await stitcher.waitForMemoryCapacity()
            guard let active = await ring.nextAdaptiveFrameWithBackpressure(maxSkip: 1, minimumBuffered: 5) else { break }
            let hadDrop = active.droppedBeforeFrame > 0
            defer { active.frame.pooledBuffer?.release() }
            let t0 = ContinuousClock.now
            let progress = try active.frame.withBGRABytes { ptr, bpr in
                try stitcher.appendBGRA(ptr, width: active.frame.width, height: active.frame.height, bytesPerRow: bpr, hadBackpressureDrop: hadDrop)
            }
            frameMs.append(benchMs(t0))
            statuses.append(progress.status)
        }
        let startBytes = benchProcessBytes().footprint
        var peakBytes = startBytes
        let sampler = Task.detached(priority: .userInitiated) { () -> Int in
            var localPeak = startBytes
            while !Task.isCancelled {
                localPeak = max(localPeak, benchProcessBytes().footprint)
                try? await Task.sleep(for: .milliseconds(1))
            }
            localPeak = max(localPeak, benchProcessBytes().footprint)
            return localPeak
        }
        let f0 = ContinuousClock.now
        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("aircap-bench-stream-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: tmpURL) }
        let res = try stitcher.finalizeStreamingPNG(to: tmpURL, scale: 2.0)
        let finalizeMs = benchMs(f0)
        sampler.cancel()
        peakBytes = max(peakBytes, await sampler.value)
        let outW = res.width
        let outH = res.height
        let maeValue: Double?
        if outW == width, abs(outH - expectedHeight) <= 2,
           let src = CGImageSourceCreateWithURL(tmpURL as CFURL, nil),
           let decoded = CGImageSourceCreateImageAtIndex(src, 0, nil) {
            maeValue = benchMAE(decoded, master, insetX: 32)
        } else {
            maeValue = nil
        }
        return (frameMs, statuses, outW, outH, finalizeMs, startBytes, peakBytes, peakBytes - startBytes, maeValue)
    }

    let start = ContinuousClock.now
    for (index, offset) in offsets.enumerated() {
        guard let slice = master.cropping(to: CGRect(x: 0, y: offset, width: width, height: viewportHeight)),
              let bgra = ScrollingFrameStreamEngine.convertCGImageToTightBGRA(slice) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let box = try benchMakePixelBufferBox(data: bgra.data, width: width, height: viewportHeight)
        let deadline = start + .microseconds(16_700 * index)
        let now = ContinuousClock.now
        if now < deadline { try await Task.sleep(for: now.duration(to: deadline)) }
        ring.push(ScrollingCapturedFrame(
            sequence: UInt64(index + 1),
            timestampSeconds: Double(index) * 0.0167,
            width: width,
            height: viewportHeight,
            bytesPerRow: bgra.bytesPerRow,
            scale: 2.0,
            bgraPixels: Data(),
            pixelBufferBox: box
        ))
    }
    ring.finish()
    let (frameMs, statuses, outWidth, outHeight, finalizeMs, startFoot, peakFoot, deltaFoot, mae) = try await consumer.value
    let stats = ring.stats
    let tooFast = statuses.reduce(into: 0) { if case .tooFast = $1 { $0 += 1 } }
    let finalRegMs = regTimer.totalMs
    return ScrollingSingleMetrics(
        scenario: "continuous60_60fps",
        width: outWidth,
        frames: frameMs.count,
        frameP50Ms: benchPercentile(frameMs, 0.50),
        frameP95Ms: benchPercentile(frameMs, 0.95),
        frameP99Ms: benchPercentile(frameMs, 0.99),
        frameMaxMs: frameMs.max() ?? 0,
        registrationTotalMs: finalRegMs,
        finalizeMs: finalizeMs,
        finalizeStartFootprintMiB: benchMiB(startFoot),
        finalizePeakFootprintMiB: benchMiB(peakFoot),
        finalizeDeltaFootprintMiB: benchMiB(deltaFoot),
        outputHeight: outHeight,
        expectedHeight: expectedHeight,
        ringDropped: stats.droppedCount,
        tooFastCount: tooFast,
        mae: mae
    )
}

private func makeSyntheticStripData(width: Int, height: Int, seed: UInt8) -> Data {
    var data = Data(count: width * height * 4)
    data.withUnsafeMutableBytes { raw in
        guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
        for y in 0..<height {
            let val = UInt8((Int(seed) * 17 + y) & 0xFF)
            memset(ptr.advanced(by: y * width * 4), Int32(val), width * 4)
        }
    }
    return data
}

private func runDiskSpilledMutationBenchmarks() throws -> [ScrollingMutationBenchMetrics] {
    let width = 1600
    let stripHeight = 2000
    let initialStrips = 12
    var results: [ScrollingMutationBenchMetrics] = []

    func makeSpilledBuffer() throws -> StripDiskStagingBuffer {
        let buf = StripDiskStagingBuffer(width: width, spillThresholdPixels: 4096)
        for i in 0..<initialStrips {
            try buf.appendStrip(rgbaPixels: makeSyntheticStripData(width: width, height: stripHeight, seed: UInt8(i + 1)), height: stripHeight)
        }
        return buf
    }

    // 1. trimBottomRows(150) x 10 on spilled 2000-row tail strip
    do {
        let buf = try makeSpilledBuffer()
        defer { buf.purge() }
        let startHeight = buf.totalHeight
        let startCount = buf.stripCount
        let startSpilled = buf.spilledStripCount
        let f0 = benchProcessBytes().footprint
        var peakF = f0
        var times: [Double] = []
        for _ in 0..<10 {
            let t0 = ContinuousClock.now
            _ = try buf.trimBottomRows(150)
            times.append(benchMs(t0))
            peakF = max(peakF, benchProcessBytes().footprint)
        }
        results.append(ScrollingMutationBenchMetrics(
            operation: "StripDiskStagingBuffer.trimBottomRows(150)",
            width: width,
            initialHeightPx: startHeight,
            initialStripCount: startCount,
            spilledStripCount: startSpilled,
            iterations: times.count,
            p50Ms: benchPercentile(times, 0.50),
            p95Ms: benchPercentile(times, 0.95),
            maxMs: times.max() ?? 0,
            footprintDeltaMiB: benchMiB(peakF - f0)
        ))
    } catch {
        print("[mutation] trimBottomRows error: \(error)")
    }

    // 2. trimTopRows(150) x 10 on spilled 2000-row top strip
    do {
        let buf = try makeSpilledBuffer()
        defer { buf.purge() }
        let startHeight = buf.totalHeight
        let startCount = buf.stripCount
        let startSpilled = buf.spilledStripCount
        let f0 = benchProcessBytes().footprint
        var peakF = f0
        var times: [Double] = []
        for _ in 0..<10 {
            let t0 = ContinuousClock.now
            _ = try buf.trimTopRows(150)
            times.append(benchMs(t0))
            peakF = max(peakF, benchProcessBytes().footprint)
        }
        results.append(ScrollingMutationBenchMetrics(
            operation: "StripDiskStagingBuffer.trimTopRows(150)",
            width: width,
            initialHeightPx: startHeight,
            initialStripCount: startCount,
            spilledStripCount: startSpilled,
            iterations: times.count,
            p50Ms: benchPercentile(times, 0.50),
            p95Ms: benchPercentile(times, 0.95),
            maxMs: times.max() ?? 0,
            footprintDeltaMiB: benchMiB(peakF - f0)
        ))
    } catch {
        print("[mutation] trimTopRows error: \(error)")
    }

    // 3. undoLastStrip() x 10
    do {
        let buf = try makeSpilledBuffer()
        defer { buf.purge() }
        let startHeight = buf.totalHeight
        let startCount = buf.stripCount
        let startSpilled = buf.spilledStripCount
        let f0 = benchProcessBytes().footprint
        var peakF = f0
        var times: [Double] = []
        for _ in 0..<10 {
            let t0 = ContinuousClock.now
            _ = buf.undoLastStrip()
            times.append(benchMs(t0))
            peakF = max(peakF, benchProcessBytes().footprint)
        }
        results.append(ScrollingMutationBenchMetrics(
            operation: "StripDiskStagingBuffer.undoLastStrip()",
            width: width,
            initialHeightPx: startHeight,
            initialStripCount: startCount,
            spilledStripCount: startSpilled,
            iterations: times.count,
            p50Ms: benchPercentile(times, 0.50),
            p95Ms: benchPercentile(times, 0.95),
            maxMs: times.max() ?? 0,
            footprintDeltaMiB: benchMiB(peakF - f0)
        ))
    } catch {
        print("[mutation] undoLastStrip error: \(error)")
    }

    // 4. ScrollingStitcher.undoLastSegment() x 10 on spilled session
    do {
        let viewportHeight = 1400
        let offsets = (0..<24).map { $0 * 800 }
        let master = try benchMakeScrollingMaster(width: width, height: viewportHeight + offsets.last!)
        let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(
            scale: 2.0,
            spillThresholdPixels: 4096,
            recoveryGraceFrames: 4,
            minCommitStridePixels: 48
        ))
        var startHeight = 0
        var startCount = 0
        for offset in offsets {
            if let slice = master.cropping(to: CGRect(x: 0, y: offset, width: width, height: viewportHeight)) {
                let p = try stitcher.append(image: slice)
                startHeight = p.totalHeight
                startCount = p.stripCount
            }
        }
        let f0 = benchProcessBytes().footprint
        var peakF = f0
        var times: [Double] = []
        for _ in 0..<10 {
            let t0 = ContinuousClock.now
            let undone = stitcher.undoLastSegment()
            times.append(benchMs(t0))
            peakF = max(peakF, benchProcessBytes().footprint)
            if undone == nil { break }
        }
        results.append(ScrollingMutationBenchMetrics(
            operation: "ScrollingStitcher.undoLastSegment()",
            width: width,
            initialHeightPx: startHeight,
            initialStripCount: startCount,
            spilledStripCount: startCount,
            iterations: times.count,
            p50Ms: benchPercentile(times, 0.50),
            p95Ms: benchPercentile(times, 0.95),
            maxMs: times.max() ?? 0,
            footprintDeltaMiB: benchMiB(peakF - f0)
        ))
    } catch {
        print("[mutation] undoLastSegment error: \(error)")
    }

    return results
}

private func runRealTranslationCorpusBench(corpusRoot: URL, outputDir: URL) async -> RealTranslationSummary {
    let transDir = corpusRoot.appendingPathComponent("translation", isDirectory: true)
    let dropDir = transDir.appendingPathComponent("user_drop", isDirectory: true)
    var pngURLs: [URL] = []
    for dir in [transDir, dropDir] {
        if let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            pngURLs.append(contentsOf: items.filter { $0.pathExtension.lowercased() == "png" })
        }
    }
    pngURLs.sort { $0.path < $1.path }
    try? FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

    let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    var items: [RealTranslationItemMetrics] = []
    var sampleTimes: [Double] = []
    var patchTimes: [Double] = []
    var layoutTimes: [Double] = []
    var compTimes: [Double] = []
    var renderTimes: [Double] = []
    var p3Total = 0
    var p3OK = 0

    for url in pngURLs {
        guard let image = benchLoadPNG(at: url) else { continue }
        do {
            OCRService.clearCache()
            let ocrT0 = ContinuousClock.now
            let ocr = try await OCRService.recognize(image: image)
            let ocrMs = benchMs(ocrT0)
            let rawBlocks = ocr.blocks.isEmpty
                ? ocr.observations.map { OCRTextBlock(sourceText: $0.text, normalizedRect: $0.normalizedRect, lineCount: 1) }
                : ocr.blocks
            guard !rawBlocks.isEmpty else {
                items.append(RealTranslationItemMetrics(
                    file: url.lastPathComponent, width: image.width, height: image.height,
                    ocrBlocks: 0, complexBlocks: 0, truncatedBlocks: 0, outsideOCRCollateralPx: 0,
                    ocrMs: ocrMs, sampleMs: 0, patchMs: 0, layoutMs: 0, compMs: 0, renderTotalMs: 0,
                    usedDocumentEngine: ocr.usedDocumentEngine,
                    p3Required: image.colorSpace?.name == CGColorSpace.displayP3, p3Verified: true
                ))
                continue
            }
            TranslationOverlayRenderer.clearLayoutCache()
            let sampleT0 = ContinuousClock.now
            let profiles = await TranslationOverlayRenderer.sampleBlockSurfaceProfiles(image: image, rects: rawBlocks.map(\.normalizedRect))
            let sampleMs = benchMs(sampleT0)
            let blocks = rawBlocks.enumerated().map { idx, src -> TranslatedTextBlock in
                let p = profiles.indices.contains(idx) ? profiles[idx] : .defaultLight
                let hasCJK = src.sourceText.unicodeScalars.contains { ("\u{4e00}"..."\u{9fff}").contains($0) }
                let mock = hasCJK ? "UI Label \(idx + 1)" : "界面文本 \(idx + 1)"
                return TranslatedTextBlock(
                    id: src.id, sourceText: src.sourceText, translatedText: mock,
                    normalizedRect: src.normalizedRect, lineCount: src.lineCount,
                    backgroundRed: p.startR, backgroundGreen: p.startG, backgroundBlue: p.startB,
                    gradientEndRed: p.endR, gradientEndGreen: p.endG, gradientEndBlue: p.endB,
                    gradientIsHorizontal: p.isHorizontal, isDarkBackground: p.isDark, isComplexBackground: p.isComplex,
                    columnNormalizedMinX: src.columnNormalizedMinX, columnNormalizedMaxX: src.columnNormalizedMaxX,
                    freeLeftNormalized: p.freeLeftNormalized, freeRightNormalized: p.freeRightNormalized,
                    freeBottomNormalized: p.freeBottomNormalized, hasMeasuredFreeSpace: p.hasMeasuredFreeSpace,
                    bottomBlockedByPixelBorder: p.bottomBlockedByPixelBorder, lineRects: src.lineRects,
                    foregroundRed: p.fgR, foregroundGreen: p.fgG, foregroundBlue: p.fgB,
                    isBoldSource: p.isBoldSource, role: src.role, sourceAlignment: p.sourceAlignment,
                    tightInkRectNormalized: p.tightInkRectNormalized, isDisplayP3: p.isDisplayP3,
                    protectedBoxesNormalized: p.protectedBoxesNormalized,
                    measuredContainerMinX: p.measuredContainerMinX,
                    measuredContainerMaxX: p.measuredContainerMaxX,
                    isCleanUniformSurface: p.isCleanUniformSurface,
                    strokeInkConfidence: p.strokeInkConfidence
                )
            }
            let patchT0 = ContinuousClock.now
            TranslationOverlayRenderer.prewarmSurfacePatches(image: image, blocks: blocks, scale: 2.0)
            let patchMs = benchMs(patchT0)
            let layoutT0 = ContinuousClock.now
            let layouts = TranslationOverlayRenderer.layoutBlocks(blocks, in: CGRect(x: 0, y: 0, width: image.width / 2, height: image.height / 2))
            let layoutMs = benchMs(layoutT0)
            let compT0 = ContinuousClock.now
            let rendered = try TranslationOverlayRenderer.renderCompositeImage(base: image, blocks: blocks, scale: 2.0)
            let compMs = benchMs(compT0)
            let totalMs = sampleMs + patchMs + layoutMs + compMs
            sampleTimes.append(sampleMs)
            patchTimes.append(patchMs)
            layoutTimes.append(layoutMs)
            compTimes.append(compMs)
            renderTimes.append(totalMs)

            var outsideCollateral = 0
            if let srcR = benchRaster(image, colorSpace: srgb), let outR = benchRaster(rendered, colorSpace: srgb),
               srcR.width == outR.width, srcR.height == outR.height {
                var inside = [Bool](repeating: false, count: srcR.width * srcR.height)
                for b in blocks {
                    let minX = max(0, Int((b.normalizedRect.minX * Double(srcR.width)).rounded(.down)) - 2)
                    let maxX = min(srcR.width, Int((b.normalizedRect.maxX * Double(srcR.width)).rounded(.up)) + 2)
                    let minY = max(0, Int((b.normalizedRect.minY * Double(srcR.height)).rounded(.down)) - 2)
                    let maxY = min(srcR.height, Int((b.normalizedRect.maxY * Double(srcR.height)).rounded(.up)) + 2)
                    guard minX < maxX, minY < maxY else { continue }
                    for y in minY..<maxY {
                        let base = y * srcR.width
                        for x in minX..<maxX { inside[base + x] = true }
                    }
                }
                for y in 0..<srcR.height {
                    let rowOff = y * srcR.bytesPerRow
                    let base = y * srcR.width
                    for x in 0..<srcR.width where !inside[base + x] {
                        let o = rowOff + x * 4
                        let d = max(
                            max(abs(Int(outR.bytes[o]) - Int(srcR.bytes[o])), abs(Int(outR.bytes[o + 1]) - Int(srcR.bytes[o + 1]))),
                            max(abs(Int(outR.bytes[o + 2]) - Int(srcR.bytes[o + 2])), abs(Int(outR.bytes[o + 3]) - Int(srcR.bytes[o + 3])))
                        )
                        if d > 8 { outsideCollateral += 1 }
                    }
                }
            }

            let p3Req = image.colorSpace?.name == CGColorSpace.displayP3
            let p3Pass = !p3Req || rendered.colorSpace?.name == CGColorSpace.displayP3
            if p3Req { p3Total += 1; if p3Pass { p3OK += 1 } }

            // Save rendered preview for visual inspection in Build/Benchmarks/real-translation/
            let stem = url.deletingPathExtension().lastPathComponent
            let outURL = outputDir.appendingPathComponent(stem + "_proto.png")
            if let dest = CGImageDestinationCreateWithURL(outURL as CFURL, UTType.png.identifier as CFString, 1, nil) {
                CGImageDestinationAddImage(dest, rendered, nil)
                CGImageDestinationFinalize(dest)
            }
            if ProcessInfo.processInfo.environment["AIRCAP_SAVE_REAL_VISUALS"] == "1" {
                let wanted: Set<String> = ["native_settings_dark", "ui_complex_poster_overlay", "web_macos27_light", "code_swift_dark"]
                if wanted.contains(stem) || items.count < 4 {
                    let realVisualDir = corpusRoot
                        .deletingLastPathComponent()
                        .appendingPathComponent("Stage50VisualProbe/phase2-v2/real", isDirectory: true)
                    try? FileManager.default.createDirectory(at: realVisualDir, withIntermediateDirectories: true)
                    let dst = realVisualDir.appendingPathComponent(stem + "_after.png")
                    try? FileManager.default.removeItem(at: dst)
                    try? FileManager.default.copyItem(at: outURL, to: dst)
                }
            }

            items.append(RealTranslationItemMetrics(
                file: url.lastPathComponent,
                width: image.width,
                height: image.height,
                ocrBlocks: blocks.count,
                complexBlocks: blocks.filter(\.isComplexBackground).count,
                truncatedBlocks: layouts.filter(\.needsTailTruncation).count,
                outsideOCRCollateralPx: outsideCollateral,
                ocrMs: ocrMs,
                sampleMs: sampleMs,
                patchMs: patchMs,
                layoutMs: layoutMs,
                compMs: compMs,
                renderTotalMs: totalMs,
                usedDocumentEngine: ocr.usedDocumentEngine,
                p3Required: p3Req,
                p3Verified: p3Pass
            ))
        } catch {
            print("[real-translation] ERROR on \(url.lastPathComponent): \(error)")
        }
    }

    let docOK = items.filter { $0.ocrBlocks > 0 && $0.usedDocumentEngine }.count
    let docFallback = items.filter { $0.ocrBlocks > 0 && !$0.usedDocumentEngine }.count
    return RealTranslationSummary(
        count: items.count,
        totalOCRBlocks: items.reduce(0) { $0 + $1.ocrBlocks },
        totalComplexBlocks: items.reduce(0) { $0 + $1.complexBlocks },
        totalTruncatedBlocks: items.reduce(0) { $0 + $1.truncatedBlocks },
        totalOutsideOCRCollateralPx: items.reduce(0) { $0 + $1.outsideOCRCollateralPx },
        p50SampleMs: benchPercentile(sampleTimes, 0.50),
        p95SampleMs: benchPercentile(sampleTimes, 0.95),
        p50PatchMs: benchPercentile(patchTimes, 0.50),
        p95PatchMs: benchPercentile(patchTimes, 0.95),
        p50LayoutMs: benchPercentile(layoutTimes, 0.50),
        p95LayoutMs: benchPercentile(layoutTimes, 0.95),
        p50CompMs: benchPercentile(compTimes, 0.50),
        p95CompMs: benchPercentile(compTimes, 0.95),
        p50RenderTotalMs: benchPercentile(renderTimes, 0.50),
        p95RenderTotalMs: benchPercentile(renderTimes, 0.95),
        docEngineSuccessCount: docOK,
        docEngineFallbackCount: docFallback,
        p3PreservedRate: p3Total == 0 ? 1.0 : Double(p3OK) / Double(p3Total),
        items: items
    )
}

private func benchStickyDuplicateCount(firstFrame: CGImage, stitched: CGImage, stickyHeight: Int) -> Int {
    guard stickyHeight >= 16, stitched.height > stickyHeight * 2, firstFrame.height >= stickyHeight,
          let srgb = CGColorSpace(name: CGColorSpace.sRGB),
          let headerCrop = firstFrame.cropping(to: CGRect(x: 0, y: 0, width: min(firstFrame.width, stitched.width), height: stickyHeight)),
          let headerR = benchRaster(headerCrop, colorSpace: srgb),
          let outR = benchRaster(stitched, colorSpace: srgb) else {
        return 0
    }
    let w = min(headerR.width, outR.width)
    let startY = stickyHeight + 16
    guard startY + stickyHeight < outR.height else { return 0 }
    var duplicates = 0
    var lastMatchY = -stickyHeight
    let xInset = min(40, w / 8)
    let stepX = max(4, (w - xInset * 2) / 64)
    let stepY = max(2, stickyHeight / 10)
    var y = startY
    while y + stickyHeight < outR.height {
        var diff = 0
        var count = 0
        var hy = 2
        while hy < stickyHeight - 2 {
            let hRow = hy * headerR.bytesPerRow
            let oRow = (y + hy) * outR.bytesPerRow
            var x = xInset
            while x < w - xInset {
                let ho = hRow + x * 4
                let oo = oRow + x * 4
                diff += abs(Int(headerR.bytes[ho]) - Int(outR.bytes[oo]))
                diff += abs(Int(headerR.bytes[ho + 1]) - Int(outR.bytes[oo + 1]))
                diff += abs(Int(headerR.bytes[ho + 2]) - Int(outR.bytes[oo + 2]))
                count += 3
                x += stepX
            }
            hy += stepY
        }
        let mae = Double(diff) / Double(max(1, count))
        if mae < 10.0, y - lastMatchY > stickyHeight / 2 {
            duplicates += 1
            lastMatchY = y
        }
        y += 8
    }
    return duplicates
}

private func benchSeamResidualMAE(stitched: CGImage, expectedHeight: Int, frameCount: Int) -> Double {
    guard frameCount >= 2, let srgb = CGColorSpace(name: CGColorSpace.sRGB),
          let raster = benchRaster(stitched, colorSpace: srgb), raster.height > 16 else {
        return 0
    }
    let approxStep = max(16, stitched.height / frameCount)
    let w = raster.width
    let xInset = min(32, w / 8)
    var seamDiffs: [Double] = []
    var y = approxStep
    while y + 2 < raster.height {
        var best = Double.greatestFiniteMagnitude
        for dy in -4...4 {
            let ry = y + dy
            guard ry >= 1, ry + 1 < raster.height else { continue }
            var diff = 0
            var count = 0
            var x = xInset
            while x < w - xInset {
                let o1 = (ry - 1) * raster.bytesPerRow + x * 4
                let o2 = ry * raster.bytesPerRow + x * 4
                diff += abs(Int(raster.bytes[o1]) - Int(raster.bytes[o2]))
                diff += abs(Int(raster.bytes[o1 + 1]) - Int(raster.bytes[o2 + 1]))
                diff += abs(Int(raster.bytes[o1 + 2]) - Int(raster.bytes[o2 + 2]))
                count += 3
                x += 4
            }
            best = min(best, Double(diff) / Double(max(1, count)))
        }
        if best.isFinite { seamDiffs.append(best) }
        y += approxStep
    }
    return seamDiffs.isEmpty ? 0 : seamDiffs.reduce(0, +) / Double(seamDiffs.count)
}

private func runRealScrollingCorpusBench(corpusRoot: URL) -> RealScrollingSummary {
    let scrollDir = corpusRoot.appendingPathComponent("scrolling", isDirectory: true)
    let dirs = ((try? FileManager.default.contentsOfDirectory(
        at: scrollDir,
        includingPropertiesForKeys: [.isDirectoryKey],
        options: [.skipsHiddenFiles]
    )) ?? []).sorted { $0.lastPathComponent < $1.lastPathComponent }

    var items: [RealScrollingItemMetrics] = []
    let decoder = JSONDecoder()

    for dir in dirs {
        let manifestURL = dir.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: manifestURL),
              let manifest = try? decoder.decode(RealScrollingManifest.self, from: data) else {
            continue
        }
        let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(
            scale: manifest.scale,
            spillThresholdPixels: 4096,
            recoveryGraceFrames: 4,
            minCommitStridePixels: 48
        ))
        var frameMs: [Double] = []
        var falseTooFast = 0
        var hitCap = false
        var firstFrame: CGImage?
        var errorMsg: String?

        for (idx, file) in manifest.frameFiles.enumerated() {
            guard let img = benchLoadPNG(at: dir.appendingPathComponent(file)) else {
                errorMsg = "missing_frame:\(file)"
                break
            }
            if idx == 0 { firstFrame = img }
            guard let bgra = ScrollingFrameStreamEngine.convertCGImageToTightBGRA(img),
                  let pbBox = try? benchMakePixelBufferBox(data: bgra.data, width: img.width, height: img.height) else {
                errorMsg = "bgra_convert_failed:\(file)"
                break
            }
            do {
                let t0 = ContinuousClock.now
                let progress = try pbBox.pixelBuffer.withUnsafeLockedBGRAReadOnly { ptr, bpr in
                    try stitcher.appendBGRA(ptr, width: img.width, height: img.height, bytesPerRow: bpr, hadBackpressureDrop: false)
                }
                frameMs.append(benchMs(t0))
                if case .tooFast = progress.status { falseTooFast += 1 }
                if case .heightLimitReached = progress.status { hitCap = true }
            } catch {
                errorMsg = error.localizedDescription
                break
            }
        }

        if let errorMsg {
            items.append(RealScrollingItemMetrics(
                id: manifest.id, category: manifest.category, frameCount: manifest.frameFiles.count,
                outputWidth: 0, outputHeight: 0, expectedHeightPx: manifest.expectedHeightPx,
                heightErrorPx: manifest.expectedHeightPx, hit32768Cap: hitCap, expectedCapHit: manifest.expectedCapHit,
                completed: false, seamResidualMAE: 0, stickyHeaderDuplicateCount: 0,
                falseTooFastCount: falseTooFast, frameP99Ms: benchPercentile(frameMs, 0.99),
                finalizeMs: 0, finalizeDeltaFootprintMiB: 0, error: errorMsg
            ))
            continue
        }

        let actualStickyH = manifest.stickyHeaderHeightPx > 0
            ? Int((Double(manifest.stickyHeaderHeightPx) * manifest.scale / 2.0).rounded())
            : 0
        let startF = benchProcessBytes().footprint
        let finT0 = ContinuousClock.now
        do {
            let tmpURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("aircap-real-stream-\(UUID().uuidString).png")
            defer {
                try? FileManager.default.removeItem(at: tmpURL)
            }
            let streamed = try stitcher.finalizeStreamingPNG(to: tmpURL, scale: manifest.scale)
            let finMs = benchMs(finT0)
            let endF = benchProcessBytes().footprint
            let outWidth = streamed.width
            let outHeight = streamed.height
            let decodedForChecks: CGImage?
            if outHeight <= 32768, let src = CGImageSourceCreateWithURL(tmpURL as CFURL, nil) {
                let opts = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
                decodedForChecks = CGImageSourceCreateImageAtIndex(src, 0, opts)
            } else {
                decodedForChecks = nil
            }
            let stickyDup: Int
            let seamMAE: Double
            if let decodedForChecks {
                stickyDup = (actualStickyH > 0 && firstFrame != nil)
                    ? benchStickyDuplicateCount(firstFrame: firstFrame!, stitched: decodedForChecks, stickyHeight: actualStickyH)
                    : 0
                seamMAE = benchSeamResidualMAE(stitched: decodedForChecks, expectedHeight: manifest.expectedHeightPx, frameCount: manifest.frameFiles.count)
            } else {
                stickyDup = 0
                seamMAE = 0
            }
            let errPx = abs(outHeight - manifest.expectedHeightPx)
            let reachedCap = hitCap
            items.append(RealScrollingItemMetrics(
                id: manifest.id,
                category: manifest.category,
                frameCount: manifest.frameFiles.count,
                outputWidth: outWidth,
                outputHeight: outHeight,
                expectedHeightPx: manifest.expectedHeightPx,
                heightErrorPx: errPx,
                hit32768Cap: reachedCap,
                expectedCapHit: manifest.expectedCapHit,
                completed: true,
                seamResidualMAE: seamMAE,
                stickyHeaderDuplicateCount: stickyDup,
                falseTooFastCount: falseTooFast,
                frameP99Ms: benchPercentile(frameMs, 0.99),
                finalizeMs: finMs,
                finalizeDeltaFootprintMiB: benchMiB(max(0, endF - startF)),
                error: nil
            ))
        } catch {
            items.append(RealScrollingItemMetrics(
                id: manifest.id, category: manifest.category, frameCount: manifest.frameFiles.count,
                outputWidth: 0, outputHeight: 0, expectedHeightPx: manifest.expectedHeightPx,
                heightErrorPx: manifest.expectedHeightPx, hit32768Cap: hitCap, expectedCapHit: manifest.expectedCapHit,
                completed: false, seamResidualMAE: 0, stickyHeaderDuplicateCount: 0,
                falseTooFastCount: falseTooFast, frameP99Ms: benchPercentile(frameMs, 0.99),
                finalizeMs: benchMs(finT0), finalizeDeltaFootprintMiB: 0, error: error.localizedDescription
            ))
        }
    }

    let completed = items.filter(\.completed)
    let nonCapCompleted = completed.filter { !$0.expectedCapHit }
    return RealScrollingSummary(
        count: items.count,
        completedCount: completed.count,
        successRate: items.isEmpty ? 0 : Double(completed.count) / Double(items.count),
        totalFalseTooFast: items.reduce(0) { $0 + $1.falseTooFastCount },
        totalStickyDuplicates: items.reduce(0) { $0 + $1.stickyHeaderDuplicateCount },
        capHits: items.filter(\.hit32768Cap).count,
        meanHeightErrorPx: nonCapCompleted.isEmpty ? 0 : Double(nonCapCompleted.reduce(0) { $0 + $1.heightErrorPx }) / Double(nonCapCompleted.count),
        meanSeamResidualMAE: completed.isEmpty ? 0 : completed.reduce(0) { $0 + $1.seamResidualMAE } / Double(completed.count),
        p95FrameP99Ms: benchPercentile(items.map(\.frameP99Ms), 0.95),
        p95FinalizeMs: benchPercentile(completed.map(\.finalizeMs), 0.95),
        p95FinalizeDeltaFootprintMiB: benchPercentile(completed.map(\.finalizeDeltaFootprintMiB), 0.95),
        items: items
    )
}

private extension CVPixelBuffer {
    func withUnsafeLockedBGRAReadOnly<T>(_ body: (UnsafeRawPointer, Int) throws -> T) rethrows -> T {
        CVPixelBufferLockBaseAddress(self, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(self, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(self) else {
            fatalError("CVPixelBuffer has nil baseAddress")
        }
        return try body(base, CVPixelBufferGetBytesPerRow(self))
    }
}

func runScrollingMemoryAudit() async -> MemoryAuditSummary {
    let width = 1600
    let viewportHeight = 1400
    let offsets = (0..<60).map { $0 * 360 }
    let totalHeight = viewportHeight + offsets.last!
    var samples: [MemoryAuditSessionSample] = []
    let initialFDs = benchOpenFDCount()

    func runMode(name: String, sharedMaster: CGImage?, usePool: Bool, callMAE: Bool) -> [MemoryAuditSessionSample] {
        var modeSamples: [MemoryAuditSessionSample] = []
        for s in 1...5 {
            var afterAppend = 0
            var afterFinalize = 0
            var afterRelease = 0
            let before = benchProcessBytes()

            let body: () -> Void = {
                do {
                    let master = try (sharedMaster ?? benchMakeScrollingMaster(width: width, height: totalHeight))
                    let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(
                        scale: 2.0,
                        spillThresholdPixels: 4096,
                        recoveryGraceFrames: 4,
                        minCommitStridePixels: 48
                    ))
                    for offset in offsets {
                        autoreleasepool {
                            if let slice = master.cropping(to: CGRect(x: 0, y: offset, width: width, height: viewportHeight)) {
                                _ = try? stitcher.append(image: slice)
                            }
                        }
                    }
                    afterAppend = benchProcessBytes().footprint
                    do {
                        let out = try stitcher.finalize()
                        afterFinalize = benchProcessBytes().footprint
                        if callMAE {
                            _ = benchMAE(out, master, insetX: 32)
                        }
                    }
                    afterRelease = benchProcessBytes().footprint
                } catch {
                    print("[memory-audit] \(name) s\(s) error: \(error)")
                }
            }

            if usePool {
                autoreleasepool(invoking: body)
            } else {
                body()
            }
            Thread.sleep(forTimeInterval: 0.5)
            let settled = benchProcessBytes()
            let fds = benchOpenFDCount()
            let sample = MemoryAuditSessionSample(
                mode: name,
                session: s,
                beforeResidentMiB: benchMiB(before.resident),
                beforeFootprintMiB: benchMiB(before.footprint),
                afterAppendFootprintMiB: benchMiB(afterAppend),
                afterFinalizeHoldingFootprintMiB: benchMiB(afterFinalize),
                afterReleaseFootprintMiB: benchMiB(afterRelease),
                afterSettleFootprintMiB: benchMiB(settled.footprint),
                openFDCount: fds
            )
            modeSamples.append(sample)
            print(String(
                format: "[MEM] mode=%@ s=%d before=%.1fMiB(res=%.1f) append=%.1f finalize=%.1f release=%.1f settle=%.1f fds=%d",
                name, s, sample.beforeFootprintMiB, sample.beforeResidentMiB,
                sample.afterAppendFootprintMiB, sample.afterFinalizeHoldingFootprintMiB,
                sample.afterReleaseFootprintMiB, sample.afterSettleFootprintMiB, fds
            ))
        }
        return modeSamples
    }

    let modeA = runMode(name: "A_pool_no_mae", sharedMaster: nil, usePool: true, callMAE: false)
    let modeB = runMode(name: "B_pool_with_mae", sharedMaster: nil, usePool: true, callMAE: true)
    let shared = try? benchMakeScrollingMaster(width: width, height: totalHeight)
    let modeC = runMode(name: "C_shared_no_pool_mae", sharedMaster: shared, usePool: false, callMAE: true)
    samples = modeA + modeB + modeC
    let endFDs = benchOpenFDCount()

    func growth(_ list: [MemoryAuditSessionSample]) -> Double {
        guard let first = list.first, let last = list.last else { return 0 }
        return last.afterSettleFootprintMiB - first.beforeFootprintMiB
    }
    return MemoryAuditSummary(
        samples: samples,
        modeAGrowthMiB: growth(modeA),
        modeBGrowthMiB: growth(modeB),
        modeCGrowthMiB: growth(modeC),
        fdDelta: endFDs - initialFDs
    )
}

private nonisolated func makeBenchFloat16Image(
    width: Int,
    height: Int,
    fill: Float16 = 1.0,
    peakPixel: (x: Int, y: Int, value: Float16)? = nil
) -> (image: CGImage, buffer: Data) {
    let bpr = width * 8
    var data = Data(count: bpr * height)
    data.withUnsafeMutableBytes { raw in
        guard let base = raw.baseAddress else { return }
        let fp = base.assumingMemoryBound(to: Float16.self)
        let pixelCount = width * height
        for p in 0..<pixelCount {
            let off = p * 4
            fp[off] = fill
            fp[off + 1] = fill
            fp[off + 2] = fill
            fp[off + 3] = 1.0
        }
        if let peakPixel {
            let off = (peakPixel.y * width + peakPixel.x) * 4
            fp[off] = peakPixel.value
            fp[off + 1] = 1.0
            fp[off + 2] = 1.0
            fp[off + 3] = 1.0
        }
    }
    let bitmapInfo = CGBitmapInfo(
        rawValue: CGImageAlphaInfo.premultipliedLast.rawValue
            | CGBitmapInfo.floatComponents.rawValue
            | CGBitmapInfo.byteOrder16Little.rawValue
    )
    let img = CGImage(
        width: width,
        height: height,
        bitsPerComponent: 16,
        bitsPerPixel: 64,
        bytesPerRow: bpr,
        space: BitmapContextFactory.extendedLinearDisplayP3,
        bitmapInfo: bitmapInfo,
        provider: CGDataProvider(data: data as CFData)!,
        decode: nil,
        shouldInterpolate: true,
        intent: .defaultIntent
    )!
    return (img, data)
}

@MainActor
private func runHDRBenchmarkSuite() async -> HDRBenchSummary {
    let w = 3024, h = 1964
    let sdrP3 = CGColorSpace(name: CGColorSpace.displayP3)!
    let sdrCtx = CGContext(
        data: nil,
        width: w,
        height: h,
        bitsPerComponent: 8,
        bytesPerRow: w * 4,
        space: sdrP3,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    sdrCtx.setFillColor(CGColor(colorSpace: sdrP3, components: [0.95, 0.96, 0.98, 1.0])!)
    sdrCtx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    let sdrImg = sdrCtx.makeImage()!

    var sdrTimes: [Double] = []
    for _ in 0..<15 {
        let t0 = ContinuousClock.now
        let meta = HDRImageInspector.inspect(sdrImg)
        precondition(!meta.isHDR)
        sdrTimes.append(benchMs(t0))
    }

    let (flatF16Img, _) = makeBenchFloat16Image(width: w, height: h, fill: 1.0)
    let flatMeta = HDRImageInspector.inspect(flatF16Img)
    let falseHDRDetectedAsSDR = !flatMeta.isHDR

    let (peakF16Img, peakF16Data) = makeBenchFloat16Image(
        width: w,
        height: h,
        fill: 1.0,
        peakPixel: (x: 1511, y: 983, value: 4.0)
    )
    _ = HDRImageInspector.inspect(peakF16Img)
    var f16Times: [Double] = []
    var lastF16Meta = HDRSurfaceMetadata.sdr
    for _ in 0..<9 {
        let t0 = ContinuousClock.now
        lastF16Meta = HDRImageInspector.inspect(peakF16Img)
        f16Times.append(benchMs(t0))
    }
    let float16SinglePixelDetected = lastF16Meta.isHDR && abs(lastF16Meta.peakLinear - 4.0) < 0.01

    let (pqSrcImg, _) = makeBenchFloat16Image(
        width: 1440,
        height: 900,
        fill: 1.0,
        peakPixel: (x: 320, y: 240, value: 4.0)
    )
    let pqCS = CGColorSpace(name: CGColorSpace.itur_2100_PQ)!
    let pqCI = CIImage(cgImage: pqSrcImg)
    let pqCG = MetalRenderContext.shared.ciContext.createCGImage(
        pqCI,
        from: pqCI.extent,
        format: .RGBA16,
        colorSpace: pqCS
    )!
    _ = HDRImageInspector.inspect(pqCG)
    var pqTimes: [Double] = []
    var lastPQMeta = HDRSurfaceMetadata.sdr
    for _ in 0..<5 {
        let t0 = ContinuousClock.now
        lastPQMeta = HDRImageInspector.inspect(pqCG)
        pqTimes.append(benchMs(t0))
    }

    let hrCtx = BitmapContextFactory.makeContext(width: 64, height: 64, precision: .hdrFloat16)!
    let hrImg = BitmapContextFactory.makeCGImage(from: hrCtx, headroom: 4.0)!
    let headroomRoundTripPreserved = abs(hrImg.contentHeadroom - 4.0) < 0.01

    let metal = MetalRenderContext.shared
    var metalPSOColdMs = 0.0
    var metalPSOArchiveMs = 0.0
    var metalPassthroughMs: Double? = nil
    var metalFloat16PeakPreserved = false

    if metal.isMetalAvailable {
        _ = metal.computePipeline(named: "aircap_passthrough_half", bypassArchive: true)
        metalPSOColdMs = metal.currentTelemetry().pipelineCreateMs

        let tArch0 = ContinuousClock.now
        _ = metal.computePipeline(named: "aircap_passthrough_half", bypassArchive: false)
        metalPSOArchiveMs = benchMs(tArch0)

        let bpr = w * 8
        _ = peakF16Data.withUnsafeBytes { raw in
            metal.runFloat16Passthrough(
                width: w,
                height: h,
                sourceBytes: raw.baseAddress!,
                sourceBytesPerRow: bpr
            )
        }
        var ptTimes: [Double] = []
        var preserved = true
        for _ in 0..<7 {
            let result = peakF16Data.withUnsafeBytes { raw in
                metal.runFloat16Passthrough(
                    width: w,
                    height: h,
                    sourceBytes: raw.baseAddress!,
                    sourceBytesPerRow: bpr
                )
            }
            if let result {
                ptTimes.append(result.gpuMs)
                result.data.withUnsafeBytes { outRaw in
                    let fp = outRaw.baseAddress!.assumingMemoryBound(to: Float16.self)
                    let off = (983 * w + 1511) * 4
                    if fp[off] != 4.0 || fp[0] != 1.0 {
                        preserved = false
                    }
                }
            } else {
                preserved = false
            }
        }
        if !ptTimes.isEmpty {
            metalPassthroughMs = benchPercentile(ptTimes, 0.5)
            metalFloat16PeakPreserved = preserved
        }
    }

    let telemetry = metal.currentTelemetry()

    _ = HDRToneMapper.toneMapToSDRDisplayP3(peakF16Img, sourceHeadroom: 4.0)
    var toneMapTimes: [Double] = []
    for _ in 0..<7 {
        let t0 = ContinuousClock.now
        _ = HDRToneMapper.toneMapToSDRDisplayP3(peakF16Img, sourceHeadroom: 4.0)
        toneMapTimes.append(benchMs(t0))
    }
    let toneMapMedianMs: Double? = toneMapTimes.isEmpty ? nil : benchPercentile(toneMapTimes, 0.5)

    var sdrFlagOffMs: Double? = nil
    var sdrFlagOnMs: Double? = nil
    var edrWinMs: Double? = nil
    var edrWinBPC: Int? = nil
    var edrWinHeadroom: Float? = nil
    var edrWinPeak: Float? = nil
    var edrWinSDRRefBPC: Int? = nil
    var pinnedEDRPeak: Float? = nil
    var pinnedEDRBPC: Int? = nil
    var canvasEDRPeak: Float? = nil
    var canvasEDRBPC: Int? = nil
    var canvasSDRPreviewPeak: Float? = nil

    if CaptureService.preflight() {
        let targetScreen = NSScreen.screens.max(by: {
            $0.maximumPotentialExtendedDynamicRangeColorComponentValue < $1.maximumPotentialExtendedDynamicRangeColorComponentValue
        }) ?? NSScreen.main
        let displayID = (targetScreen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
            .map { CGDirectDisplayID($0.uint32Value) } ?? CGMainDisplayID()

        if let targetScreen {
            print(String(
                format: "  [Display capture] id=%u curEDR=%.2f potEDR=%.2f",
                displayID,
                Double(targetScreen.maximumExtendedDynamicRangeColorComponentValue),
                Double(targetScreen.maximumPotentialExtendedDynamicRangeColorComponentValue)
            ))
        }
        if let offResult = await measureDisplayCaptureMs(displayID: displayID, captureFlag: false) {
            sdrFlagOffMs = benchPercentile(offResult.times, 0.5)
            print(String(format: "  [Display capture] flagOff -> bpc=%d isHDR=%@ peak=%.2f", offResult.lastBPC, String(offResult.lastIsHDR), offResult.lastPeak))
        }
        if let onResult = await measureDisplayCaptureMs(displayID: displayID, captureFlag: true) {
            sdrFlagOnMs = benchPercentile(onResult.times, 0.5)
            print(String(format: "  [Display capture] flagOn  -> bpc=%d isHDR=%@ peak=%.2f", onResult.lastBPC, String(onResult.lastIsHDR), onResult.lastPeak))
        }

        if let targetScreen {
            let winSize: CGFloat = 240
            let origin = NSPoint(
                x: targetScreen.frame.midX - winSize / 2,
                y: targetScreen.frame.midY - winSize / 2
            )
            let testWindow = NSWindow(
                contentRect: NSRect(origin: origin, size: NSSize(width: winSize, height: winSize)),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            testWindow.title = "AirCapEDRProbe"
            testWindow.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            testWindow.level = .floating
            testWindow.isOpaque = true
            testWindow.colorSpace = NSColorSpace(cgColorSpace: BitmapContextFactory.extendedLinearDisplayP3)
            testWindow.isReleasedWhenClosed = false
            let hostView = NSView(frame: NSRect(x: 0, y: 0, width: winSize, height: winSize))
            hostView.wantsLayer = true
            let (edrPatch, _) = makeBenchFloat16Image(width: Int(winSize), height: Int(winSize), fill: 3.5)
            let taggedPatch = BitmapContextFactory.attachingHeadroom(4.0, to: edrPatch)
            hostView.layer?.preferredDynamicRange = .high
            hostView.layer?.contentsFormat = .RGBA16Float
            hostView.layer?.contents = taggedPatch
            testWindow.contentView = hostView
            testWindow.orderFrontRegardless()
            testWindow.displayIfNeeded()
            CATransaction.flush()
            defer {
                testWindow.orderOut(nil)
                testWindow.close()
            }
            for step in 0..<20 {
                try? await Task.sleep(for: .milliseconds(50))
                if step >= 2 && targetScreen.maximumExtendedDynamicRangeColorComponentValue > 1.05 {
                    break
                }
            }
            let winID = CGWindowID(testWindow.windowNumber)
            let edrBefore = Double(targetScreen.maximumExtendedDynamicRangeColorComponentValue)
            let potEDR = Double(targetScreen.maximumPotentialExtendedDynamicRangeColorComponentValue)
            do {
                let captured = try await HDRFeatureFlags.withOverrides(["AIRCAP_HDR_CAPTURE": true]) {
                    try await CaptureService.captureWindow(id: winID, ignoreShadows: true)
                }
                if let dur = captured.elapsed {
                    edrWinMs = Double(dur.components.seconds) * 1000.0 + Double(dur.components.attoseconds) / 1e15
                }
                edrWinBPC = captured.image.bitsPerComponent
                edrWinHeadroom = captured.hdrMetadata.contentHeadroom
                edrWinPeak = captured.hdrMetadata.peakLinear
                edrWinSDRRefBPC = captured.sdrReferenceImage?.bitsPerComponent
                print(String(
                    format: "  [EDR probe] screen curEDR=%.2f potEDR=%.2f -> bpc=%d peak=%.2f headroom=%.2f sdrRefBPC=%@ cs=%@",
                    edrBefore, potEDR, captured.image.bitsPerComponent,
                    captured.hdrMetadata.peakLinear, captured.hdrMetadata.contentHeadroom,
                    captured.sdrReferenceImage.map { "\($0.bitsPerComponent)" } ?? "nil",
                    (captured.image.colorSpace?.name as String?) ?? "nil"
                ))
            } catch {
                print(String(
                    format: "  [EDR probe] screen curEDR=%.2f potEDR=%.2f winID=%u -> error=%@",
                    edrBefore, potEDR, winID, String(describing: error)
                ))
            }

            // Close bare probe window before Step 3 surface probes so desktop EDR settles cleanly
            testWindow.orderOut(nil)
            testWindow.close()

            func captureLiveWindowPeak(
                windowNumber: Int,
                screen: NSScreen,
                label: String,
                settleMinSteps: Int = 3
            ) async -> (peak: Float, bpc: Int)? {
                for step in 0..<20 {
                    try? await Task.sleep(for: .milliseconds(50))
                    if step >= settleMinSteps && screen.maximumExtendedDynamicRangeColorComponentValue > 1.05 {
                        break
                    }
                }
                let wID = CGWindowID(windowNumber)
                let curEDR = Double(screen.maximumExtendedDynamicRangeColorComponentValue)
                do {
                    let cap = try await HDRFeatureFlags.withOverrides(["AIRCAP_HDR_CAPTURE": true]) {
                        try await CaptureService.captureWindow(id: wID, ignoreShadows: true)
                    }
                    print(String(
                        format: "  [%@] curEDR=%.2f -> bpc=%d peak=%.2f headroom=%.2f isHDR=%@",
                        label, curEDR, cap.image.bitsPerComponent, cap.hdrMetadata.peakLinear,
                        cap.hdrMetadata.contentHeadroom, String(cap.isHDR)
                    ))
                    return (cap.hdrMetadata.peakLinear, cap.image.bitsPerComponent)
                } catch {
                    print(String(format: "  [%@] curEDR=%.2f winID=%u -> error=%@", label, curEDR, wID, String(describing: error)))
                    return nil
                }
            }

            // Step 3 Probe 1: Live PinnedImagePanel
            let anchorRect = NSRect(origin: origin, size: NSSize(width: winSize, height: winSize))
            let pinnedPanel = HDRFeatureFlags.withOverrides([HDRFeatureFlags.displayKey: true]) {
                PinnedImagePanel(image: taggedPatch, scale: 1.0, anchorRect: anchorRect)
            }
            pinnedPanel.orderFrontRegardless()
            pinnedPanel.displayIfNeeded()
            CATransaction.flush()
            if let res = await captureLiveWindowPeak(windowNumber: pinnedPanel.windowNumber, screen: targetScreen, label: "Step3 PinnedImagePanel EDR") {
                pinnedEDRPeak = res.peak
                pinnedEDRBPC = res.bpc
            }
            pinnedPanel.orderOut(nil)
            pinnedPanel.close()

            // Step 3 Probe 2: Live EditorCanvasView (HDR + SDR preview toggle)
            let canvasWindow = NSWindow(
                contentRect: anchorRect,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            canvasWindow.title = "AirCapEditorCanvasEDRProbe"
            canvasWindow.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            canvasWindow.level = .floating
            canvasWindow.isOpaque = true
            canvasWindow.isReleasedWhenClosed = false
            let (canvasStore, canvasView) = HDRFeatureFlags.withOverrides([HDRFeatureFlags.displayKey: true]) {
                let s = EditorStore(document: AnnotationDocument(image: taggedPatch, scale: 1.0))
                s.zoom = 1.0
                let v = EditorCanvasView(frame: NSRect(x: 0, y: 0, width: winSize, height: winSize))
                v.configureForVerification(store: s)
                canvasWindow.contentView = v
                canvasWindow.orderFrontRegardless()
                canvasWindow.displayIfNeeded()
                CATransaction.flush()
                return (s, v)
            }
            if let res = await captureLiveWindowPeak(windowNumber: canvasWindow.windowNumber, screen: targetScreen, label: "Step3 EditorCanvasView EDR") {
                canvasEDRPeak = res.peak
                canvasEDRBPC = res.bpc
            }

            HDRFeatureFlags.withOverrides([HDRFeatureFlags.displayKey: true]) {
                canvasStore.isHDRPreviewEnabled = false
                canvasView.refreshEDRForVerification()
                canvasWindow.displayIfNeeded()
                CATransaction.flush()
            }
            try? await Task.sleep(for: .milliseconds(250))
            if let res = await captureLiveWindowPeak(windowNumber: canvasWindow.windowNumber, screen: targetScreen, label: "Step3 EditorCanvasView SDR preview", settleMinSteps: 1) {
                canvasSDRPreviewPeak = res.peak
            }
            canvasWindow.orderOut(nil)
            canvasWindow.close()
        }
    }

    let sdrBackdropW = 2880, sdrBackdropH = 1800
    let sdrBDSrcCtx = CGContext(
        data: nil,
        width: sdrBackdropW,
        height: sdrBackdropH,
        bitsPerComponent: 8,
        bytesPerRow: sdrBackdropW * 4,
        space: sdrP3,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    sdrBDSrcCtx.setFillColor(CGColor(colorSpace: sdrP3, components: [0.18, 0.42, 0.78, 1.0])!)
    sdrBDSrcCtx.fill(CGRect(x: 0, y: 0, width: sdrBackdropW, height: sdrBackdropH))
    let sdrBDSrc = sdrBDSrcCtx.makeImage()!
    let sdrBDCfg = BackdropPalette.config(
        for: .oceanTeal,
        padding: 40,
        logicalSize: CGSize(width: sdrBackdropW, height: sdrBackdropH)
    )
    let sdrBDOutW = sdrBackdropW + 80
    let sdrBDOutH = sdrBackdropH + 80

    func benchBackdrop(image: CGImage, cfg: BackdropConfig, outW: Int, outH: Int, hdr: Bool, useMetal: Bool, iters: Int = 7) -> (medianMs: Double?, lastImage: CGImage?) {
        var times: [Double] = []
        var last: CGImage?
        BackdropRenderer.clearCache()
        _ = HDRFeatureFlags.withOverrides([
            HDRFeatureFlags.renderKey: hdr,
            HDRFeatureFlags.metalBackdropKey: useMetal
        ]) {
            BackdropRenderer.renderedImage(
                image: image,
                logicalSize: CGSize(width: image.width, height: image.height),
                config: cfg,
                pixelWidth: outW,
                pixelHeight: outH,
                zoom: 1.0
            )
        }
        for _ in 0..<iters {
            BackdropRenderer.clearCache()
            let t0 = ContinuousClock.now
            let img = HDRFeatureFlags.withOverrides([
                HDRFeatureFlags.renderKey: hdr,
                HDRFeatureFlags.metalBackdropKey: useMetal
            ]) {
                BackdropRenderer.renderedImage(
                    image: image,
                    logicalSize: CGSize(width: image.width, height: image.height),
                    config: cfg,
                    pixelWidth: outW,
                    pixelHeight: outH,
                    zoom: 1.0
                )
            }
            if let img {
                times.append(benchMs(t0))
                last = img
            }
        }
        return (times.isEmpty ? nil : benchPercentile(times, 0.5), last)
    }

    let backdropSDRCPU = benchBackdrop(image: sdrBDSrc, cfg: sdrBDCfg, outW: sdrBDOutW, outH: sdrBDOutH, hdr: false, useMetal: false)
    let backdropSDRMetal: (medianMs: Double?, lastImage: CGImage?) = metal.isMetalAvailable
        ? benchBackdrop(image: sdrBDSrc, cfg: sdrBDCfg, outW: sdrBDOutW, outH: sdrBDOutH, hdr: false, useMetal: true)
        : (nil, nil)

    let hdrTagged = BitmapContextFactory.attachingHeadroom(4.0, to: peakF16Img)
    let hdrBDCfg = BackdropPalette.config(
        for: .oceanTeal,
        padding: 40,
        logicalSize: CGSize(width: w, height: h)
    )
    let hdrBDOutW = w + 80
    let hdrBDOutH = h + 80
    let backdropHDRCPU = benchBackdrop(image: hdrTagged, cfg: hdrBDCfg, outW: hdrBDOutW, outH: hdrBDOutH, hdr: true, useMetal: false, iters: 5)
    let backdropHDRMetal: (medianMs: Double?, lastImage: CGImage?) = metal.isMetalAvailable
        ? benchBackdrop(image: hdrTagged, cfg: hdrBDCfg, outW: hdrBDOutW, outH: hdrBDOutH, hdr: true, useMetal: true, iters: 5)
        : (nil, nil)
    let backdropHDRPeakPreserved: Bool? = backdropHDRMetal.lastImage.map { out in
        out.bitsPerComponent == 16 && HDRImageInspector.inspect(out).peakLinear >= 3.95
    }

    let hdrAnnotDoc = AnnotationDocument(
        image: hdrTagged,
        scale: 1.0,
        annotations: [
            Annotation(kind: .rectangle, start: CGPoint(x: 120, y: 120), end: CGPoint(x: 920, y: 620), color: .red, lineWidth: 6),
            Annotation(kind: .arrow, start: CGPoint(x: 180, y: 800), end: CGPoint(x: 1200, y: 980), color: RGBAColor(red: 0.1, green: 0.6, blue: 1.0), lineWidth: 8),
            Annotation(kind: .blur, start: CGPoint(x: 1380, y: 880), end: CGPoint(x: 1620, y: 1080), blurIntensity: 0.8, blurStyle: .aestheticBlur),
            Annotation(kind: .spotlight, start: CGPoint(x: 1200, y: 760), end: CGPoint(x: 1820, y: 1220), dimOpacity: 0.45),
            Annotation(kind: .magnifier, start: CGPoint(x: 2000, y: 300), end: CGPoint(x: 2440, y: 740), magnification: 2.0)
        ]
    )
    _ = HDRFeatureFlags.withOverrides([HDRFeatureFlags.renderKey: true]) {
        AnnotationRenderer.render(document: hdrAnnotDoc)
    }
    var hdrRenderTimes: [Double] = []
    for _ in 0..<5 {
        AnnotationRenderer.clearRenderCaches()
        let t0 = ContinuousClock.now
        let out = HDRFeatureFlags.withOverrides([HDRFeatureFlags.renderKey: true]) {
            AnnotationRenderer.render(document: hdrAnnotDoc)
        }
        if out != nil { hdrRenderTimes.append(benchMs(t0)) }
    }
    let renderHDR4KMs: Double? = hdrRenderTimes.isEmpty ? nil : benchPercentile(hdrRenderTimes, 0.5)

    var hdrRotTimes: [Double] = []
    for _ in 0..<5 {
        var copy = AnnotationDocument(image: hdrTagged, scale: 1.0)
        let t0 = ContinuousClock.now
        try? HDRFeatureFlags.withOverrides([HDRFeatureFlags.renderKey: true]) {
            try copy.rotateClockwise()
        }
        hdrRotTimes.append(benchMs(t0))
    }
    let rotateHDR4KMs: Double? = hdrRotTimes.isEmpty ? nil : benchPercentile(hdrRotTimes, 0.5)

    // Step 4: HDR ISO 21496-1 Gain Map Export (HEIC / JPEG), PQ16 PNG & Option 1 Clipboard
    let exportHDRCtx = BitmapContextFactory.makeContext(width: w, height: h, precision: .hdrFloat16, alphaInfo: .premultipliedLast)!
    let exportHDRPtr = exportHDRCtx.data!.assumingMemoryBound(to: Float16.self)
    for y in 0..<h {
        let isTop = y < h / 2
        for x in 0..<w {
            let idx = (y * w + x) * 4
            let isBright = isTop && x < w / 2
            let isTranslucent = !isTop && x >= w / 2
            let a: Float = isTranslucent ? 0.5 : 1.0
            let r: Float = (isBright ? 4.0 : 0.4) * a
            let g: Float = (isBright ? 4.0 : 0.3) * a
            let b: Float = (isBright ? 4.0 : 0.2) * a
            exportHDRPtr[idx + 0] = Float16(r)
            exportHDRPtr[idx + 1] = Float16(g)
            exportHDRPtr[idx + 2] = Float16(b)
            exportHDRPtr[idx + 3] = Float16(a)
        }
    }
    let exportHDRImg = BitmapContextFactory.makeCGImage(from: exportHDRCtx, headroom: 4.0)!

    func benchExport(_ img: CGImage, format: ImageExportFormat, quality: Double) -> (medianMs: Double?, lastData: Data?) {
        _ = try? HDRFeatureFlags.withOverrides([HDRFeatureFlags.exportKey: true]) {
            try ImageOutputService.encodedData(image: img, scale: 2.0, format: format, quality: quality)
        }
        var times: [Double] = []
        var lastData: Data?
        for _ in 0..<5 {
            let t0 = ContinuousClock.now
            if let encoded = try? HDRFeatureFlags.withOverrides([HDRFeatureFlags.exportKey: true], operation: {
                try ImageOutputService.encodedData(image: img, scale: 2.0, format: format, quality: quality)
            }) {
                times.append(benchMs(t0))
                lastData = encoded.data
            }
        }
        return (times.isEmpty ? nil : benchPercentile(times, 0.5), lastData)
    }

    let heicRes = benchExport(exportHDRImg, format: .heic, quality: 0.88)
    let jpegRes = benchExport(exportHDRImg, format: .jpeg, quality: 0.88)
    let pngRes = benchExport(exportHDRImg, format: .png, quality: 1.0)
    let sdrJPEGRes = benchExport(sdrImg, format: .jpeg, quality: 0.88)
    let sdrHEICRes = benchExport(sdrImg, format: .heic, quality: 0.88)

    func inspectGainMapData(_ data: Data?) -> (isoValid: Bool?, hdrPeak: Float?) {
        guard let data, let src = CGImageSourceCreateWithData(data as CFData, nil) else {
            return (nil, nil)
        }
        let isoValid = CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeISOGainMap) != nil
        let hdrOpts: [CFString: Any] = [kCGImageSourceDecodeRequest: kCGImageSourceDecodeToHDR]
        let hdrPeak = CGImageSourceCreateImageAtIndex(src, 0, hdrOpts as CFDictionary).map {
            HDRImageInspector.inspect($0).peakLinear
        }
        return (isoValid, hdrPeak)
    }

    let heicInfo = inspectGainMapData(heicRes.lastData)
    let jpegInfo = inspectGainMapData(jpegRes.lastData)
    let pngHDRPeak: Float? = pngRes.lastData.flatMap { data in
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let dec = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return nil
        }
        return HDRImageInspector.inspect(dec).peakLinear
    }

    _ = try? await HDRFeatureFlags.withOverrides([HDRFeatureFlags.exportKey: true]) {
        try await ImageOutputService.encodePasteboardPayload(image: exportHDRImg, scale: 2.0)
    }
    var clipTimes: [Double] = []
    var lastClipPayload: PasteboardEncodedPayload?
    for _ in 0..<5 {
        let t0 = ContinuousClock.now
        if let payload = try? await HDRFeatureFlags.withOverrides([HDRFeatureFlags.exportKey: true], operation: {
            try await ImageOutputService.encodePasteboardPayload(image: exportHDRImg, scale: 2.0)
        }) {
            clipTimes.append(benchMs(t0))
            lastClipPayload = payload
        }
    }
    let clipMs: Double? = clipTimes.isEmpty ? nil : benchPercentile(clipTimes, 0.5)
    var clipBPC: Int?
    var clipIsSDR: Bool?
    if let pngData = lastClipPayload?.pngData,
       let src = CGImageSourceCreateWithData(pngData as CFData, nil),
       let dec = CGImageSourceCreateImageAtIndex(src, 0, nil) {
        clipBPC = dec.bitsPerComponent
        clipIsSDR = !HDRImageInspector.inspect(dec).isHDR
    }

    return HDRBenchSummary(
        sdrFastPathMedianMs: benchPercentile(sdrTimes, 0.5),
        float16PeakScanMedianMs: benchPercentile(f16Times, 0.5),
        float16SinglePixelDetected: float16SinglePixelDetected,
        float16DetectedPeak: lastF16Meta.peakLinear,
        falseHDRDetectedAsSDR: falseHDRDetectedAsSDR,
        pqInspectorMedianMs: benchPercentile(pqTimes, 0.5),
        pqDetectedPeak: lastPQMeta.peakLinear,
        headroomRoundTripPreserved: headroomRoundTripPreserved,
        metalAvailable: metal.isMetalAvailable,
        metalDeviceName: telemetry.deviceName,
        metalLibraryCompileMs: telemetry.libraryCompileMs,
        metalPSOColdMs: metalPSOColdMs,
        metalPSOArchiveMs: metalPSOArchiveMs,
        metalFloat16PassthroughMedianMs: metalPassthroughMs,
        metalFloat16PeakPreserved: metalFloat16PeakPreserved,
        toneMap3024x1964MedianMs: toneMapMedianMs,
        liveCaptureSDRFlagOffMs: sdrFlagOffMs,
        liveCaptureSDRFlagOnMs: sdrFlagOnMs,
        liveCaptureEDRWindowMs: edrWinMs,
        liveCaptureEDRWindowBPC: edrWinBPC,
        liveCaptureEDRWindowHeadroom: edrWinHeadroom,
        liveCaptureEDRWindowPeak: edrWinPeak,
        liveCaptureEDRWindowSDRRefBPC: edrWinSDRRefBPC,
        backdropSDRCPUMedianMs: backdropSDRCPU.medianMs,
        backdropSDRMetalMedianMs: backdropSDRMetal.medianMs,
        backdropHDRCPUMedianMs: backdropHDRCPU.medianMs,
        backdropHDRMetalMedianMs: backdropHDRMetal.medianMs,
        backdropHDRPeakPreserved: backdropHDRPeakPreserved,
        renderHDR4KAnnotationsMedianMs: renderHDR4KMs,
        rotateHDR4KMedianMs: rotateHDR4KMs,
        livePinnedEDRCapturedPeak: pinnedEDRPeak,
        livePinnedEDRCapturedBPC: pinnedEDRBPC,
        liveEditorCanvasEDRCapturedPeak: canvasEDRPeak,
        liveEditorCanvasEDRCapturedBPC: canvasEDRBPC,
        liveEditorCanvasSDRPreviewCapturedPeak: canvasSDRPreviewPeak,
        exportHEICGainMap3KMs: heicRes.medianMs,
        exportHEICGainMap3KBytes: heicRes.lastData?.count,
        exportHEICGainMapISOValid: heicInfo.isoValid,
        exportHEICGainMapHDRPeak: heicInfo.hdrPeak,
        exportJPEGGainMap3KMs: jpegRes.medianMs,
        exportJPEGGainMap3KBytes: jpegRes.lastData?.count,
        exportJPEGGainMapISOValid: jpegInfo.isoValid,
        exportJPEGGainMapHDRPeak: jpegInfo.hdrPeak,
        exportPNGPQ163KMs: pngRes.medianMs,
        exportPNGPQ163KBytes: pngRes.lastData?.count,
        exportPNGPQ16HDRPeak: pngHDRPeak,
        exportSDRJPEG3KMs: sdrJPEGRes.medianMs,
        exportSDRHEIC3KMs: sdrHEICRes.medianMs,
        exportClipboardOption1HDR3KMs: clipMs,
        exportClipboardOption1HDRBPC: clipBPC,
        exportClipboardOption1HDRIsSDR: clipIsSDR
    )
}

@MainActor
private func measureDisplayCaptureMs(
    displayID: CGDirectDisplayID,
    captureFlag: Bool
) async -> (times: [Double], lastBPC: Int, lastIsHDR: Bool, lastPeak: Float)? {
    _ = try? await HDRFeatureFlags.withOverrides(["AIRCAP_HDR_CAPTURE": captureFlag]) {
        try await CaptureService.captureDisplay(id: displayID)
    }
    var times: [Double] = []
    var lastBPC = 0
    var lastIsHDR = false
    var lastPeak: Float = 1.0
    for _ in 0..<5 {
        let t0 = ContinuousClock.now
        guard let shot = try? await HDRFeatureFlags.withOverrides(["AIRCAP_HDR_CAPTURE": captureFlag], operation: {
            try await CaptureService.captureDisplay(id: displayID)
        }) else {
            return nil
        }
        times.append(benchMs(t0))
        lastBPC = shot.image.bitsPerComponent
        lastIsHDR = shot.isHDR
        lastPeak = shot.hdrMetadata.peakLinear
    }
    return times.isEmpty ? nil : (times, lastBPC, lastIsHDR, lastPeak)
}

@MainActor
func runPerfBenchmark() async {
    let args = CommandLine.arguments
    func argValue(_ flag: String) -> String? {
        guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
        return args[idx + 1]
    }
    let suite = argValue("--suite") ?? "all"
    let includeStreaming = args.contains("--include-streaming")
    let root = benchRepoRoot()
    let benchDir = root.appendingPathComponent("Build/Benchmarks", isDirectory: true)
    try? FileManager.default.createDirectory(at: benchDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let outputJSON = argValue("--output-json").map { URL(fileURLWithPath: $0) }
        ?? benchDir.appendingPathComponent("latest.json")
    let corpusRoot = root.appendingPathComponent("Build/RealCorpus", isDirectory: true)

    var transSummary: TranslationScorecardSummary?
    var scrollSummary: ScrollingBenchSummary?
    var realTransSummary: RealTranslationSummary?
    var realScrollSummary: RealScrollingSummary?
    var memSummary: MemoryAuditSummary?
    var hdrSummary: HDRBenchSummary?

    if suite == "all" || suite == "translation" {
        print("\n=== Suite: Translation Scorecard (Synthetic 8 + 4K96) ===")
        let summary = await runTranslationScorecard(
            includeStreaming: includeStreaming,
            includeRealInputs: false,
            outputDirectory: root.appendingPathComponent("Build/Stage50VisualProbe", isDirectory: true)
        )
        transSummary = summary
        print("| Case | Authored | Blocks | OutsideColPx | ProtDmgPx | IconDmgPx | SibSpreadPt | Polarity | UnexpFrost | RenderMs |")
        print("|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|")
        for c in summary.cases {
            print(String(
                format: "| %@ | %d | %d | %d | %d | %d | %.2f | %d/%d | %d | %.2f |",
                c.name, c.authoredItems, c.renderedBlocks, c.outsideOCRCollateralPx,
                c.protectedElementDamagePx, c.iconDamagePx, c.siblingGroupFontSpreadPt,
                c.buttonPolarityCorrect, c.buttonPolarityTotal, c.unexpectedFrostedBlocks, c.renderTotalMs
            ))
        }
        if let m = summary.benchmark4K96 {
            print(String(format: "4K96: total=%.2f ms (sample=%.2f patch=%.2f layout=%.2f comp=%.2f) retained=%.1f KB complex=%d",
                         m.renderTotalMs, m.samplingMs, m.patchBuildMs, m.layoutMs, m.compositeMs, Double(m.retainedPatchBytes) / 1024.0, m.complexPatches))
        }
    }

    if suite == "all" || suite == "scrolling" {
        print("\n=== Suite: Scrolling (Continuous 60fps + Disk-Spilled Trim/Undo) ===")
        var cont: [ScrollingSingleMetrics] = []
        for w in [1600, 2560] {
            do {
                let m = try await runSingleScrollingContinuous(width: w)
                cont.append(m)
                print(String(
                    format: "continuous60 w=%d: frame p50=%.3f p95=%.3f p99=%.3f ms | reg=%.2f ms | fin=%.2f ms | finDeltaFootprint=+%.2f MiB | drop=%llu tooFast=%d mae=%@",
                    m.width, m.frameP50Ms, m.frameP95Ms, m.frameP99Ms, m.registrationTotalMs, m.finalizeMs,
                    m.finalizeDeltaFootprintMiB, m.ringDropped, m.tooFastCount,
                    m.mae.map { String(format: "%.4f", $0) } ?? "N/A"
                ))
            } catch {
                print("continuous60 w=\(w) ERROR: \(error)")
            }
        }
        let mutations = (try? runDiskSpilledMutationBenchmarks()) ?? []
        for m in mutations {
            print(String(
                format: "mutation %@ (h=%d, strips=%d, spilled=%d): p50=%.3f p95=%.3f max=%.3f ms | footprintDelta=%.2f MiB",
                m.operation, m.initialHeightPx, m.initialStripCount, m.spilledStripCount,
                m.p50Ms, m.p95Ms, m.maxMs, m.footprintDeltaMiB
            ))
        }
        scrollSummary = ScrollingBenchSummary(continuous: cont, diskSpilledMutations: mutations)
    }

    if suite == "all" || suite == "real-corpus" {
        print("\n=== Suite: Real-World Corpus ===")
        let rt = await runRealTranslationCorpusBench(corpusRoot: corpusRoot, outputDir: benchDir.appendingPathComponent("real-translation", isDirectory: true))
        realTransSummary = rt
        print(String(
            format: "real-translation: n=%d blocks=%d complex=%d truncated=%d outsideColPx=%d docOCR=%d/%d (fallback=%d) p50=%.2fms p95=%.2fms [sample=%.2f/%.2f patch=%.2f/%.2f layout=%.2f/%.2f comp=%.2f/%.2f] p3=%.0f%%",
            rt.count, rt.totalOCRBlocks, rt.totalComplexBlocks, rt.totalTruncatedBlocks,
            rt.totalOutsideOCRCollateralPx, rt.docEngineSuccessCount, rt.docEngineSuccessCount + rt.docEngineFallbackCount,
            rt.docEngineFallbackCount, rt.p50RenderTotalMs, rt.p95RenderTotalMs,
            rt.p50SampleMs, rt.p95SampleMs, rt.p50PatchMs, rt.p95PatchMs,
            rt.p50LayoutMs, rt.p95LayoutMs, rt.p50CompMs, rt.p95CompMs, rt.p3PreservedRate * 100
        ))
        let rs = runRealScrollingCorpusBench(corpusRoot: corpusRoot)
        realScrollSummary = rs
        print(String(
            format: "real-scrolling: n=%d completed=%d (%.1f%%) capHits=%d falseTooFast=%d stickyDup=%d meanHeightErr=%.1fpx meanSeamMAE=%.2f p95FrameP99=%.2fms p95Fin=%.2fms p95FinDelta=%.2fMiB",
            rs.count, rs.completedCount, rs.successRate * 100, rs.capHits, rs.totalFalseTooFast,
            rs.totalStickyDuplicates, rs.meanHeightErrorPx, rs.meanSeamResidualMAE,
            rs.p95FrameP99Ms, rs.p95FinalizeMs, rs.p95FinalizeDeltaFootprintMiB
        ))
        for item in rs.items where !item.completed || item.stickyHeaderDuplicateCount > 0 || item.falseTooFastCount > 0 || item.hit32768Cap || item.heightErrorPx > 120 {
            print(String(
                format: "  [note] %@ (%@): h=%d/%d err=%d cap=%@ tooFast=%d stickyDup=%d seamMAE=%.2f err=%@",
                item.id, item.category, item.outputHeight, item.expectedHeightPx, item.heightErrorPx,
                String(item.hit32768Cap), item.falseTooFastCount, item.stickyHeaderDuplicateCount,
                item.seamResidualMAE, item.error ?? "none"
            ))
        }
    }

    if suite == "memory-audit" {
        print("\n=== Suite: Scrolling Cross-Session Memory Audit ===")
        let mem = await runScrollingMemoryAudit()
        memSummary = mem
        print(String(format: "growth: A=%.2f MiB, B=%.2f MiB, C=%.2f MiB, fdDelta=%d",
                     mem.modeAGrowthMiB, mem.modeBGrowthMiB, mem.modeCGrowthMiB, mem.fdDelta))
    }

    if suite == "all" || suite == "hdr" {
        print("\n=== Suite: HDR Step 0 - Step 4 (Contracts, Capture, Metal Render, EDR Display & Gain Map Export) ===")
        let h = await runHDRBenchmarkSuite()
        hdrSummary = h
        print(String(
            format: "HDRInspector SDR 8-bit fast path (3024x1964): median=%.4f ms",
            h.sdrFastPathMedianMs
        ))
        print(String(
            format: "HDRInspector Float16 8-core bit-max (3024x1964): median=%.3f ms | singlePixel4x=%@ (peak=%.2f) | falseHDR->SDR=%@",
            h.float16PeakScanMedianMs, String(h.float16SinglePixelDetected), h.float16DetectedPeak, String(h.falseHDRDetectedAsSDR)
        ))
        print(String(
            format: "HDRInspector PQ16 CIAreaMaximum (1440x900): median=%.3f ms | peak=%.2f",
            h.pqInspectorMedianMs, h.pqDetectedPeak
        ))
        print("BitmapContextFactory headroom 4.0 round-trip: \(h.headroomRoundTripPreserved)")
        print(String(
            format: "Metal: avail=%@ device=%@ libCompile=%.2f ms psoCold=%.2f ms psoArchive=%.2f ms passthrough3024x1964=%@ peakPreserved=%@",
            String(h.metalAvailable),
            h.metalDeviceName ?? "nil",
            h.metalLibraryCompileMs,
            h.metalPSOColdMs,
            h.metalPSOArchiveMs,
            h.metalFloat16PassthroughMedianMs.map { String(format: "%.3f ms", $0) } ?? "N/A",
            String(h.metalFloat16PeakPreserved)
        ))
        print(String(
            format: "Step1 HDRToneMapper (3024x1964): median=%@",
            h.toneMap3024x1964MedianMs.map { String(format: "%.3f ms", $0) } ?? "N/A"
        ))
        print(String(
            format: "Step1 Live Capture Display: flagOff=%@ | flagOn=%@ | delta=%@",
            h.liveCaptureSDRFlagOffMs.map { String(format: "%.2f ms", $0) } ?? "N/A",
            h.liveCaptureSDRFlagOnMs.map { String(format: "%.2f ms", $0) } ?? "N/A",
            (h.liveCaptureSDRFlagOffMs != nil && h.liveCaptureSDRFlagOnMs != nil)
                ? String(format: "%+.2f ms", h.liveCaptureSDRFlagOnMs! - h.liveCaptureSDRFlagOffMs!)
                : "N/A"
        ))
        print(String(
            format: "Step1 Live EDR Window: ms=%@ BPC=%@ Headroom=%@ Peak=%@ SDRRefBPC=%@",
            h.liveCaptureEDRWindowMs.map { String(format: "%.2f ms", $0) } ?? "N/A",
            h.liveCaptureEDRWindowBPC.map(String.init) ?? "N/A",
            h.liveCaptureEDRWindowHeadroom.map { String(format: "%.2f", $0) } ?? "N/A",
            h.liveCaptureEDRWindowPeak.map { String(format: "%.2f", $0) } ?? "N/A",
            h.liveCaptureEDRWindowSDRRefBPC.map(String.init) ?? "N/A"
        ))
        print(String(
            format: "Step2 Backdrop SDR (2880x1800 cold): CPU=%@ | Metal=%@",
            h.backdropSDRCPUMedianMs.map { String(format: "%.3f ms", $0) } ?? "N/A",
            h.backdropSDRMetalMedianMs.map { String(format: "%.3f ms", $0) } ?? "N/A"
        ))
        print(String(
            format: "Step2 Backdrop HDR (3024x1964 cold): CPU=%@ | Metal=%@ | peakPreserved=%@",
            h.backdropHDRCPUMedianMs.map { String(format: "%.3f ms", $0) } ?? "N/A",
            h.backdropHDRMetalMedianMs.map { String(format: "%.3f ms", $0) } ?? "N/A",
            h.backdropHDRPeakPreserved.map(String.init) ?? "N/A"
        ))
        print(String(
            format: "Step2 HDR 4K Render+Rotate (3024x1964): annotatedRender=%@ | rotateClockwise=%@",
            h.renderHDR4KAnnotationsMedianMs.map { String(format: "%.3f ms", $0) } ?? "N/A",
            h.rotateHDR4KMedianMs.map { String(format: "%.3f ms", $0) } ?? "N/A"
        ))
        print(String(
            format: "Step3 Live EDR Surfaces: pinnedPeak=%@ (bpc=%@) | canvasPeak=%@ (bpc=%@) | canvasSDRPreviewPeak=%@",
            h.livePinnedEDRCapturedPeak.map { String(format: "%.2f", $0) } ?? "N/A",
            h.livePinnedEDRCapturedBPC.map(String.init) ?? "N/A",
            h.liveEditorCanvasEDRCapturedPeak.map { String(format: "%.2f", $0) } ?? "N/A",
            h.liveEditorCanvasEDRCapturedBPC.map(String.init) ?? "N/A",
            h.liveEditorCanvasSDRPreviewCapturedPeak.map { String(format: "%.2f", $0) } ?? "N/A"
        ))
        print(String(
            format: "Step4 HDR Export (3024x1964): HEIC=%@ (%@B isoGM=%@ peak=%@) | JPEG=%@ (%@B isoGM=%@ peak=%@) | PNG-PQ16=%@ (%@B peak=%@)",
            h.exportHEICGainMap3KMs.map { String(format: "%.2f ms", $0) } ?? "N/A",
            h.exportHEICGainMap3KBytes.map(String.init) ?? "N/A",
            h.exportHEICGainMapISOValid.map(String.init) ?? "N/A",
            h.exportHEICGainMapHDRPeak.map { String(format: "%.2f", $0) } ?? "N/A",
            h.exportJPEGGainMap3KMs.map { String(format: "%.2f ms", $0) } ?? "N/A",
            h.exportJPEGGainMap3KBytes.map(String.init) ?? "N/A",
            h.exportJPEGGainMapISOValid.map(String.init) ?? "N/A",
            h.exportJPEGGainMapHDRPeak.map { String(format: "%.2f", $0) } ?? "N/A",
            h.exportPNGPQ163KMs.map { String(format: "%.2f ms", $0) } ?? "N/A",
            h.exportPNGPQ163KBytes.map(String.init) ?? "N/A",
            h.exportPNGPQ16HDRPeak.map { String(format: "%.2f", $0) } ?? "N/A"
        ))
        print(String(
            format: "Step4 SDR Export (3024x1964): JPEG=%@ | HEIC=%@",
            h.exportSDRJPEG3KMs.map { String(format: "%.2f ms", $0) } ?? "N/A",
            h.exportSDRHEIC3KMs.map { String(format: "%.2f ms", $0) } ?? "N/A"
        ))
        print(String(
            format: "Step4 Option 1 Clipboard (3024x1964 HDR->SDR): median=%@ | bpc=%@ | isSDR=%@",
            h.exportClipboardOption1HDR3KMs.map { String(format: "%.2f ms", $0) } ?? "N/A",
            h.exportClipboardOption1HDRBPC.map(String.init) ?? "N/A",
            h.exportClipboardOption1HDRIsSDR.map(String.init) ?? "N/A"
        ))
    }

    let report = PerfBenchmarkReport(
        timestamp: ISO8601DateFormatter().string(from: Date()),
        suite: suite,
        translation: transSummary,
        scrolling: scrollSummary,
        realTranslation: realTransSummary,
        realScrolling: realScrollSummary,
        memoryAudit: memSummary,
        hdr: hdrSummary
    )
    do {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(report)
        try FileManager.default.createDirectory(at: outputJSON.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try data.write(to: outputJSON, options: .atomic)
        print("Wrote benchmark JSON: \(outputJSON.path)")
    } catch {
        print("Failed writing benchmark JSON: \(error)")
    }
    NSApp.terminate(nil)
}

@MainActor
func runScrollingMemoryAuditCLI() async {
    let mem = await runScrollingMemoryAudit()
    print(String(format: "SUMMARY modeA_growth=%.2fMiB modeB_growth=%.2fMiB modeC_growth=%.2fMiB fdDelta=%d",
                 mem.modeAGrowthMiB, mem.modeBGrowthMiB, mem.modeCGrowthMiB, mem.fdDelta))
    let proc = Process()
    let pipe = Pipe()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/vmmap")
    proc.arguments = ["-summary", "\(getpid())"]
    proc.standardOutput = pipe
    proc.standardError = pipe
    do {
        try proc.run()
        let outData = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        if let text = String(data: outData, encoding: .utf8) {
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            if let headerIdx = lines.firstIndex(where: { $0.contains("REGION TYPE") }) {
                print("\n--- vmmap -summary (top region lines) ---")
                let slice = lines[headerIdx...].prefix(26)
                for line in slice { print(line) }
            } else {
                print("\n--- vmmap -summary (tail) ---")
                for line in lines.suffix(20) { print(line) }
            }
        }
    } catch {
        print("vmmap invocation failed: \(error)")
    }
    NSApp.terminate(nil)
}
