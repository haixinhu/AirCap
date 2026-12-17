import AirCapCore
import AppKit
import CaptureKitEngine
import CoreGraphics
import Foundation
import ImageProcessingKit
import OutputAndCloudKit

extension CaptureStore {
    func runScrollingBenchmarkSelfTest() async {
        do {
            // Suite 1: Realistic 1600x1400 (2x Retina), 7-screen continuous irregular scroll -> 1600x9800
            let w = 1600
            let vpH = 1400
            let totalH = 9800
            let normalMaster = try makeBenchmarkMaster(width: w, height: totalH)
            var normalOffsets = stride(from: 0, to: totalH - vpH, by: 220).map { $0 }
            normalOffsets.append(totalH - vpH)
            let normalRes = try await runBGRASession(master: normalMaster, offsets: normalOffsets, viewportH: vpH)
            guard normalRes.stitched.width == w,
                  abs(normalRes.stitched.height - totalH) <= 2 else {
                throw ScrollingBenchmarkError.accuracyFailed("尺寸不匹配 \(normalRes.stitched.width)×\(normalRes.stitched.height) statuses=\(normalRes.statuses.prefix(5))")
            }
            let normalMAE = try meanAbsoluteError(normalRes.stitched, normalMaster, insetX: 32)
            guard normalMAE < 2.5 else {
                throw ScrollingBenchmarkError.accuracyFailed("1600x9800 常规滚动 MAE=\(String(format: "%.2f", normalMAE))")
            }
            guard normalRes.p50Ms < 10.0, normalRes.p95Ms < 16.0 else {
                throw ScrollingBenchmarkError.latencyBudgetExceeded("1600x1400 P50=\(String(format: "%.2f", normalRes.p50Ms))ms P95=\(String(format: "%.2f", normalRes.p95Ms))ms")
            }

            // Suite 2: Stationary (20 frames at 1600x1400)
            let statOffsets = Array(repeating: 0, count: 20)
            let statRes = try await runBGRASession(master: normalMaster, offsets: statOffsets, viewportH: vpH)
            guard statRes.stitched.height == vpH,
                  statRes.statuses.dropFirst().allSatisfy({ $0 == .stationary }),
                  statRes.steadyP95Ms < 1.0 else {
                throw ScrollingBenchmarkError.accuracyFailed("1600x1400 静止帧异常 steadyP95=\(String(format: "%.2f", statRes.steadyP95Ms))ms")
            }

            // Suite 3: Slow scroll (24-48 px/frame at 1600x1400)
            let slowMaster = try makeBenchmarkMaster(width: w, height: 2200)
            let slowOffsets = [0, 28, 60, 102, 138, 180, 224, 260, 308, 356, 400, 444, 492, 540, 588, 636, 684, 732, 780, 800]
            let slowRes = try await runBGRASession(master: slowMaster, offsets: slowOffsets, viewportH: vpH)
            guard abs(slowRes.stitched.height - 2200) <= 2,
                  try meanAbsoluteError(slowRes.stitched, slowMaster, insetX: 32) < 2.5 else {
                throw ScrollingBenchmarkError.accuracyFailed("1600x1400 慢滚拼接误差超标")
            }

            // Suite 4: Fast scroll (420-680 px/frame across 1600x9800)
            let fastOffsets = [0, 480, 1020, 1600, 2220, 2860, 3500, 4120, 4760, 5400, 6040, 6680, 7300, 7900, 8400]
            let fastRes = try await runBGRASession(master: normalMaster, offsets: fastOffsets, viewportH: vpH)
            let hasFalseTooFast = fastRes.statuses.contains {
                if case .tooFast = $0 { return true }
                return false
            }
            guard !hasFalseTooFast,
                  abs(fastRes.stitched.height - totalH) <= 2,
                  try meanAbsoluteError(fastRes.stitched, normalMaster, insetX: 32) < 2.5 else {
                throw ScrollingBenchmarkError.accuracyFailed("1600x1400 快滚误报或拼接超标")
            }

            // Suite 5: Animated GIF (320x320 animated patch at 1600x1400, both stationary & scrolling)
            let gifRect = CGRect(x: 90, y: 520, width: 320, height: 320)
            let gifStatStitcher = ScrollingStitcher(config: ScrollingStitchConfig(scale: 2.0))
            let gifBase = try cropTopDown(normalMaster, y: 0, height: vpH)
            _ = try appendBGRAFrame(gifBase, to: gifStatStitcher)
            for phase in 1...10 {
                let anim = try overlayAnimatedPatch(on: gifBase, rect: gifRect, phase: phase)
                let p = try appendBGRAFrame(anim, to: gifStatStitcher)
                guard p.status == .stationary, p.totalHeight == vpH else {
                    throw ScrollingBenchmarkError.accuracyFailed("静止+GIF 误触发拼接：\(p.status)")
                }
            }
            gifStatStitcher.cancel()

            let gifScrollMaster = try makeBenchmarkMaster(width: w, height: 3400)
            let gifScrollStitcher = ScrollingStitcher(config: ScrollingStitchConfig(scale: 2.0))
            let gifOffsets = [0, 280, 560, 840, 1120, 1400, 1680, 1960]
            for (idx, off) in gifScrollOffsets(offsets: gifOffsets).enumerated() {
                let slice = try cropTopDown(gifScrollMaster, y: off, height: vpH)
                let anim = try overlayAnimatedPatch(on: slice, rect: gifRect, phase: idx + 1)
                _ = try appendBGRAFrame(anim, to: gifScrollStitcher)
            }
            let gifStitched = try gifScrollStitcher.finalize()
            guard abs(gifStitched.height - (vpH + 1960)) <= 2 else {
                throw ScrollingBenchmarkError.accuracyFailed("滚动+GIF 高度误差：\(gifStitched.height)")
            }

            // Suite 6: Large blank area (1600x1400 pure blank mid-scroll + recovery)
            let blankStitcher = ScrollingStitcher(config: ScrollingStitchConfig(scale: 2.0))
            _ = try appendBGRAFrame(try cropTopDown(slowMaster, y: 0, height: vpH), to: blankStitcher)
            _ = try appendBGRAFrame(try cropTopDown(slowMaster, y: 200, height: vpH), to: blankStitcher)
            let blankImg = try makeSolidImage(width: w, height: vpH)
            let pBlank = try appendBGRAFrame(blankImg, to: blankStitcher)
            guard pBlank.status == .lowTexture else {
                throw ScrollingBenchmarkError.accuracyFailed("大片留白未触发 lowTexture：\(pBlank.status)")
            }
            let pBlankRec = try appendBGRAFrame(try cropTopDown(slowMaster, y: 400, height: vpH), to: blankStitcher)
            guard case .appended = pBlankRec.status else {
                throw ScrollingBenchmarkError.accuracyFailed("留白后恢复失败：\(pBlankRec.status)")
            }
            blankStitcher.cancel()

            // Suite 7: Repeated texture (UI table disambiguation + pure periodic stripe guard)
            let tableMaster = try makeRepeatedTableMaster(width: w, height: 3600)
            let tableOffsets = [0, 240, 480, 720, 960, 1200, 1440]
            let tableRes = try await runBGRASession(master: tableMaster, offsets: tableOffsets, viewportH: vpH)
            guard abs(tableRes.stitched.height - (vpH + 1440)) <= 2 else {
                throw ScrollingBenchmarkError.accuracyFailed("重复UI列表高度误差：\(tableRes.stitched.height)")
            }

            let stripeMaster = try makePureStripeMaster(width: w, height: 2400)
            let stripeStitcher = ScrollingStitcher(config: ScrollingStitchConfig(scale: 2.0))
            _ = try appendBGRAFrame(try cropTopDown(stripeMaster, y: 0, height: vpH), to: stripeStitcher)
            let pStripe = try appendBGRAFrame(try cropTopDown(stripeMaster, y: 200, height: vpH), to: stripeStitcher)
            if case .appended = pStripe.status {
                throw ScrollingBenchmarkError.accuracyFailed("纯周期纹理误拼接")
            }
            stripeStitcher.cancel()

            // Suite 8: recovering(2) -> tooFast(3rd) + recovery + rollback (unidirectional mode)
            let guardStitcher = ScrollingStitcher(config: ScrollingStitchConfig(scale: 2.0, allowBidirectional: false))
            _ = try appendBGRAFrame(try cropTopDown(normalMaster, y: 0, height: vpH), to: guardStitcher)
            _ = try appendBGRAFrame(try cropTopDown(normalMaster, y: 240, height: vpH), to: guardStitcher)
            let farImg = try cropTopDown(normalMaster, y: 7800, height: vpH)
            let g1 = try appendBGRAFrame(farImg, to: guardStitcher)
            let g2 = try appendBGRAFrame(farImg, to: guardStitcher)
            let g3 = try appendBGRAFrame(farImg, to: guardStitcher)
            guard case .recovering = g1.status, !g1.isPaused,
                  case .recovering = g2.status, !g2.isPaused,
                  case .tooFast = g3.status, g3.isPaused else {
                throw ScrollingBenchmarkError.accuracyFailed("recovering 宽限状态机异常: g1=\(g1.status) paused=\(g1.isPaused)")
            }
            let pRec = try appendBGRAFrame(try cropTopDown(normalMaster, y: 480, height: vpH), to: guardStitcher)
            guard case .appended(_, _, let recH) = pRec.status, abs(recH - (vpH + 480)) <= 2 else {
                throw ScrollingBenchmarkError.accuracyFailed("恢复后拼接高度异常：\(pRec.status)")
            }
            let pRoll = try appendBGRAFrame(try cropTopDown(normalMaster, y: 100, height: vpH), to: guardStitcher)
            guard case .rolledBack = pRoll.status, pRoll.isPaused else {
                throw ScrollingBenchmarkError.accuracyFailed("回滚未拦截：\(pRoll.status)")
            }
            guardStitcher.cancel()

            // Suite 9: > 16,384 px tall image disk spill + 4096 px tiled assembly + export routing + zero-residue cleanup
            let tallW = 320
            let tallH = 18_000
            let tallMaster = try makeBenchmarkMaster(width: tallW, height: tallH)
            let tallStitcher = ScrollingStitcher(config: ScrollingStitchConfig(scale: 2.0, spillThresholdPixels: 8192))
            var ty = 0
            while ty + 720 <= tallH {
                _ = try tallStitcher.append(image: try cropTopDown(tallMaster, y: ty, height: 720))
                ty += 360
            }
            if ty - 360 < tallH - 720 {
                _ = try tallStitcher.append(image: try cropTopDown(tallMaster, y: tallH - 720, height: 720))
            }

            for _ in 0..<100 where !tallStitcher.hasSpilledToDisk {
                try await Task.sleep(for: .milliseconds(5))
            }
            guard tallStitcher.hasSpilledToDisk,
                  let spillDir = tallStitcher.stagingDirectoryURL,
                  let thumb = tallStitcher.previewThumbnail(),
                  thumb.height <= 600 else {
                throw ScrollingBenchmarkError.diskSpillFailed
            }
            let tiles = try tallStitcher.finalizeTiles(tileHeight: 4096)
            guard tiles.count == 5,
                  tiles.allSatisfy({ $0.height <= 4096 }),
                  tiles.reduce(0, { $0 + $1.height }) == tallH,
                  !FileManager.default.fileExists(atPath: spillDir.path) else {
                throw ScrollingBenchmarkError.tileAssemblyFailed
            }

            let pngRoute = ImageExportRoutingPolicy.resolve(pixelWidth: tallW, pixelHeight: tallH, scale: 2.0, requestedFormat: .png)
            let jpegRoute = ImageExportRoutingPolicy.resolve(pixelWidth: tallW, pixelHeight: tallH, scale: 2.0, requestedFormat: .jpeg)
            guard pngRoute.effectiveFormat == .png,
                  jpegRoute.effectiveFormat == .jpeg,
                  !pngRoute.includeTIFFInPasteboard,
                  !jpegRoute.includeTIFFInPasteboard else {
                throw ScrollingBenchmarkError.routingFailed
            }

            // Suite 10: Bi-directional (down -> up past origin -> Loop Closure snap) + Shadow Mode Telemetry at 1600x1400
            let biMaster = try makeBenchmarkMaster(width: w, height: 5600)
            let biOffsets = [1400, 1760, 2120, 1760, 1400, 1040, 680, 320, 680, 1040, 1400, 2120, 2600]
            let biStitcher = ScrollingStitcher(config: ScrollingStitchConfig(scale: 2.0, allowBidirectional: true))
            for off in biOffsets {
                _ = try appendBGRAFrame(try cropTopDown(biMaster, y: off, height: vpH), to: biStitcher)
            }
            let biTel = biStitcher.telemetry
            let biOut = try biStitcher.finalize()
            let biExpectedH = (2600 + vpH) - 320
            guard abs(biOut.height - biExpectedH) <= 2, biTel.loopClosureSnaps > 0 else {
                throw ScrollingBenchmarkError.accuracyFailed("双向+闭环校正异常: h=\(biOut.height) expected=\(biExpectedH) snaps=\(biTel.loopClosureSnaps)")
            }

            // Suite 11: Odd-pixel 1599x1399 (2x Retina)
            let oddMaster = try makeBenchmarkMaster(width: 1599, height: 3201)
            let oddStitcher = ScrollingStitcher(config: ScrollingStitchConfig(scale: 2.0))
            for off in [0, 340, 680, 1020, 1360, 1802] {
                _ = try appendBGRAFrame(try cropTopDown(oddMaster, y: off, height: 1399), to: oddStitcher)
            }
            let oddOut = try oddStitcher.finalize()
            guard oddOut.width == 1599, abs(oddOut.height - 3201) <= 2 else {
                throw ScrollingBenchmarkError.accuracyFailed("奇数像素选区异常: \(oddOut.width)x\(oddOut.height)")
            }

            // Suite 12: Zero-Copy CVPixelBuffer vs Small BufferPool A/B benchmark at 1600x1400
            let abResult = try runBufferPoolVsZeroCopyAB(master: normalMaster, offsets: [0, 220, 440, 660, 880, 1100, 1320], viewportH: vpH)

            let msg = String(
                format: "滚动长截图离线压测通过：1600×1400 2× P50 %.2f ms / P95 %.2f ms；静止 P95 %.2f ms；快滚 P95 %.2f ms；BufferPool %.2f ms vs ZeroCopy %.2f ms；Shadow命中率 %.0f%%；12 项全场景与 18000 px 磁盘分片清理通过\n",
                normalRes.p50Ms, normalRes.p95Ms, statRes.steadyP95Ms, fastRes.p95Ms, abResult.poolP50Ms, abResult.zeroCopyP50Ms, biTel.hitRate * 100.0
            )
            try msg.write(to: VerificationPaths.outputURL(filename: "prismshot-scrolling-benchmark.log"), atomically: true, encoding: .utf8)
        } catch {
            try? "滚动长截图离线压测失败：\(error.localizedDescription)\n".write(
                to: VerificationPaths.outputURL(filename: "prismshot-scrolling-benchmark.log"),
                atomically: true,
                encoding: .utf8
            )
        }
        NSApp.terminate(nil)
    }

    private func runBufferPoolVsZeroCopyAB(master: CGImage, offsets: [Int], viewportH: Int) throws -> (poolP50Ms: Double, zeroCopyP50Ms: Double) {
        let w = master.width
        let bprTight = w * 4
        var rawSlices: [Data] = []
        rawSlices.reserveCapacity(offsets.count)
        for off in offsets {
            let slice = try cropTopDown(master, y: off, height: viewportH)
            guard let bgra = ScrollingFrameStreamEngine.convertCGImageToTightBGRA(slice) else {
                throw ScrollingBenchmarkError.frameGenerationFailed
            }
            rawSlices.append(bgra.data)
        }

        // A: Small BufferPool (capacity 8)
        let pool = ScrollingFrameBufferPool(capacity: 8)
        let poolStitcher = ScrollingStitcher(config: ScrollingStitchConfig(scale: 2.0))
        var poolTimes: [Double] = []
        for (idx, data) in rawSlices.enumerated() {
            let t0 = ContinuousClock.now
            guard let buf = pool.acquire(byteCount: bprTight * viewportH) else { throw ScrollingBenchmarkError.frameGenerationFailed }
            try buf.withMutableBytes { destination in
                data.withUnsafeBytes { raw in
                    if let src = raw.baseAddress {
                        memcpy(destination, src, bprTight * viewportH)
                    }
                }
            }
            let frame = ScrollingCapturedFrame(
                sequence: UInt64(idx + 1), timestampSeconds: Double(idx) * 0.016,
                width: w, height: viewportH, bytesPerRow: bprTight, scale: 2.0,
                bgraPixels: Data(), pooledBuffer: buf
            )
            _ = try frame.withBGRABytes { ptr, bpr in
                try poolStitcher.appendBGRA(ptr, width: w, height: viewportH, bytesPerRow: bpr)
            }
            frame.pooledBuffer?.release()
            let dt = t0.duration(to: .now)
            poolTimes.append(Double(dt.components.seconds) * 1000.0 + Double(dt.components.attoseconds) / 1e15)
        }
        poolStitcher.cancel()

        // B: Zero-Copy CVPixelBuffer
        let zcStitcher = ScrollingStitcher(config: ScrollingStitchConfig(scale: 2.0))
        var zcTimes: [Double] = []
        for (idx, data) in rawSlices.enumerated() {
            var pb: CVPixelBuffer?
            let attrs: [CFString: Any] = [kCVPixelBufferBytesPerRowAlignmentKey: 64]
            guard CVPixelBufferCreate(kCFAllocatorDefault, w, viewportH, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb) == kCVReturnSuccess,
                  let pixelBuffer = pb else { throw ScrollingBenchmarkError.frameGenerationFailed }
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            if let dst = CVPixelBufferGetBaseAddress(pixelBuffer) {
                let dstBPR = CVPixelBufferGetBytesPerRow(pixelBuffer)
                data.withUnsafeBytes { raw in
                    if let src = raw.baseAddress {
                        for r in 0..<viewportH {
                            memcpy(dst.advanced(by: r * dstBPR), src.advanced(by: r * bprTight), bprTight)
                        }
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

            let t0 = ContinuousClock.now
            let frame = ScrollingCapturedFrame(
                sequence: UInt64(idx + 1), timestampSeconds: Double(idx) * 0.016,
                width: w, height: viewportH, bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer), scale: 2.0,
                bgraPixels: Data(), pixelBufferBox: UncheckedPixelBufferBox(pixelBuffer)
            )
            _ = try frame.withBGRABytes { ptr, bpr in
                try zcStitcher.appendBGRA(ptr, width: w, height: viewportH, bytesPerRow: bpr)
            }
            let dt = t0.duration(to: .now)
            zcTimes.append(Double(dt.components.seconds) * 1000.0 + Double(dt.components.attoseconds) / 1e15)
        }
        zcStitcher.cancel()

        let sortedPool = poolTimes.sorted()
        let sortedZC = zcTimes.sorted()
        return (sortedPool[sortedPool.count / 2], sortedZC[sortedZC.count / 2])
    }

    private func gifScrollOffsets(offsets: [Int]) -> [Int] { offsets }

    private struct SessionBenchmarkResult {
        let stitched: CGImage
        let statuses: [ScrollingStitchStatus]
        let p50Ms: Double
        let p95Ms: Double
        let steadyP95Ms: Double
    }

    private func runBGRASession(master: CGImage, offsets: [Int], viewportH: Int) async throws -> SessionBenchmarkResult {
        let ring = ScrollingCaptureFrameRing(capacity: 24)
        let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(scale: 2.0))
        let w = master.width

        var bgras: [(data: Data, bpr: Int)] = []
        bgras.reserveCapacity(offsets.count)
        for off in offsets {
            let slice = try cropTopDown(master, y: off, height: viewportH)
            guard let bgra = ScrollingFrameStreamEngine.convertCGImageToTightBGRA(slice) else {
                throw ScrollingBenchmarkError.frameGenerationFailed
            }
            bgras.append((bgra.data, bgra.bytesPerRow))
        }

        let consumer = Task.detached(priority: .userInitiated) { () throws -> ([Double], [ScrollingStitchStatus], CGImage) in
            var frameTimesMs: [Double] = []
            frameTimesMs.reserveCapacity(offsets.count)
            var statuses: [ScrollingStitchStatus] = []
            statuses.reserveCapacity(offsets.count)
            while let popped = await ring.nextFrameWithBackpressure() {
                let t0 = ContinuousClock.now
                let prog = try popped.frame.bgraPixels.withUnsafeBytes { raw -> ScrollingStitchProgress in
                    guard let base = raw.baseAddress else { throw ScrollingBenchmarkError.stitchFailed }
                    return try stitcher.appendBGRA(
                        base,
                        width: popped.frame.width,
                        height: popped.frame.height,
                        bytesPerRow: popped.frame.bytesPerRow,
                        hadBackpressureDrop: popped.droppedBeforeFrame > 0
                    )
                }
                let dt = t0.duration(to: .now)
                let ms = Double(dt.components.seconds) * 1000.0 + Double(dt.components.attoseconds) / 1e15
                frameTimesMs.append(ms)
                statuses.append(prog.status)
            }
            return (frameTimesMs, statuses, try stitcher.finalize())
        }

        for (idx, item) in bgras.enumerated() {
            ring.push(ScrollingCapturedFrame(
                sequence: UInt64(idx + 1),
                timestampSeconds: Double(idx) * 0.016,
                width: w,
                height: viewportH,
                bytesPerRow: item.bpr,
                scale: 2.0,
                bgraPixels: item.data
            ))
            if idx + 1 < bgras.count {
                try await Task.sleep(for: .milliseconds(6))
            }
        }
        ring.finish()

        let (times, statuses, finalImage) = try await consumer.value
        let sorted = times.sorted()
        let p50 = sorted[min(sorted.count - 1, sorted.count / 2)]
        let p95 = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        let steadySorted = Array(times.dropFirst()).sorted()
        let steadyP95 = steadySorted.isEmpty ? p95 : steadySorted[min(steadySorted.count - 1, Int(Double(steadySorted.count) * 0.95))]
        return SessionBenchmarkResult(stitched: finalImage, statuses: statuses, p50Ms: p50, p95Ms: p95, steadyP95Ms: steadyP95)
    }

    private func appendBGRAFrame(_ image: CGImage, to stitcher: ScrollingStitcher) throws -> ScrollingStitchProgress {
        guard let bgra = ScrollingFrameStreamEngine.convertCGImageToTightBGRA(image) else {
            throw ScrollingBenchmarkError.frameGenerationFailed
        }
        return try bgra.data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { throw ScrollingBenchmarkError.stitchFailed }
            return try stitcher.appendBGRA(base, width: bgra.width, height: bgra.height, bytesPerRow: bgra.bytesPerRow)
        }
    }

    private func cropTopDown(_ image: CGImage, y: Int, height: Int) throws -> CGImage {
        guard let cropped = image.cropping(to: CGRect(x: 0, y: y, width: image.width, height: height)) else {
            throw ScrollingBenchmarkError.frameGenerationFailed
        }
        return cropped
    }

    private func makeBenchmarkMaster(width: Int, height: Int) throws -> CGImage {
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { throw ScrollingBenchmarkError.frameGenerationFailed }
        ctx.setFillColor(CGColor(srgbRed: 0.96, green: 0.97, blue: 0.99, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        var y = 12
        var idx = 0
        while y < height - 24 {
            let barW = 120 + ((idx * 41) % max(120, width - 260))
            let xOff = 36 + ((idx * 53) % max(40, width - barW - 72))
            let cgY = height - y - 20
            ctx.setFillColor(CGColor(
                srgbRed: 0.2 + 0.65 * abs(sin(Double(idx) * 0.55)),
                green: 0.2 + 0.65 * abs(sin(Double(idx) * 0.95 + 1.1)),
                blue: 0.2 + 0.65 * abs(sin(Double(idx) * 1.35 + 2.2)),
                alpha: 1
            ))
            ctx.fill(CGRect(x: xOff, y: cgY, width: barW, height: 20))
            ctx.setFillColor(CGColor(srgbRed: 0.12, green: 0.14, blue: 0.18, alpha: 1))
            ctx.fill(CGRect(x: 42 + ((idx * 31) % 90), y: cgY + 4, width: 18, height: 12))
            ctx.fill(CGRect(x: width - 150 - ((idx * 19) % 80), y: cgY + 4, width: 24, height: 12))
            y += 32
            idx += 1
        }
        guard let img = ctx.makeImage() else { throw ScrollingBenchmarkError.frameGenerationFailed }
        return img
    }

    private func makeSolidImage(width: Int, height: Int) throws -> CGImage {
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { throw ScrollingBenchmarkError.frameGenerationFailed }
        ctx.setFillColor(.white)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let img = ctx.makeImage() else { throw ScrollingBenchmarkError.frameGenerationFailed }
        return img
    }

    private func makeRepeatedTableMaster(width: Int, height: Int) throws -> CGImage {
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { throw ScrollingBenchmarkError.frameGenerationFailed }
        ctx.setFillColor(CGColor(srgbRed: 0.97, green: 0.97, blue: 0.98, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for row in 0..<(height / 96) {
            let cgY = height - (row + 1) * 96
            ctx.setFillColor(CGColor(srgbRed: 0.88, green: 0.90, blue: 0.93, alpha: 1))
            ctx.fill(CGRect(x: 32, y: cgY + 2, width: width - 64, height: 3))
            ctx.setFillColor(CGColor(srgbRed: 0.25, green: 0.30, blue: 0.38, alpha: 1))
            ctx.fill(CGRect(x: 56, y: cgY + 34, width: 140, height: 18))
            ctx.setFillColor(CGColor(srgbRed: 0.15, green: 0.45, blue: 0.85, alpha: 1))
            ctx.fill(CGRect(x: 340 + ((row * 67) % (width - 520)), y: cgY + 32, width: 48 + (row % 5) * 20, height: 22))
        }
        guard let img = ctx.makeImage() else { throw ScrollingBenchmarkError.frameGenerationFailed }
        return img
    }

    private func makePureStripeMaster(width: Int, height: Int) throws -> CGImage {
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { throw ScrollingBenchmarkError.frameGenerationFailed }
        ctx.setFillColor(.white)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for row in 0..<(height / 48) {
            let cgY = height - (row + 1) * 48
            ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.25, blue: 0.35, alpha: 1))
            ctx.fill(CGRect(x: 48, y: cgY + 12, width: width - 96, height: 16))
        }
        guard let img = ctx.makeImage() else { throw ScrollingBenchmarkError.frameGenerationFailed }
        return img
    }

    private func overlayAnimatedPatch(on frame: CGImage, rect: CGRect, phase: Int) throws -> CGImage {
        let w = frame.width, h = frame.height
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { throw ScrollingBenchmarkError.frameGenerationFailed }
        ctx.draw(frame, in: CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setFillColor(CGColor(
            srgbRed: 0.2 + 0.7 * abs(sin(Double(phase) * 0.9)),
            green: 0.2 + 0.7 * abs(cos(Double(phase) * 1.3)),
            blue: 0.2 + 0.7 * abs(sin(Double(phase) * 1.7 + 0.8)),
            alpha: 1
        ))
        ctx.fill(rect)
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.92))
        ctx.fill(CGRect(x: rect.minX + CGFloat((phase * 29) % max(20, Int(rect.width) - 40)), y: rect.midY - 12, width: 24, height: 24))
        guard let img = ctx.makeImage() else { throw ScrollingBenchmarkError.frameGenerationFailed }
        return img
    }

    private func meanAbsoluteError(_ a: CGImage, _ b: CGImage, insetX: Int = 20) throws -> Double {
        guard a.width == b.width, a.height == b.height else { return 999.0 }
        let w = a.width, h = a.height
        guard let dataA = CFDataGetBytePtr(a.dataProvider?.data),
              let dataB = CFDataGetBytePtr(b.dataProvider?.data) else { return 999.0 }
        let bprA = a.bytesPerRow, bprB = b.bytesPerRow
        var totalDiff = 0
        var count = 0
        for y in stride(from: 0, to: h, by: 2) {
            for x in stride(from: insetX, to: w - insetX, by: 2) {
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
}

private enum ScrollingBenchmarkError: LocalizedError {
    case frameGenerationFailed
    case stitchFailed
    case dimensionMismatch(Int, Int)
    case latencyBudgetExceeded(String)
    case accuracyFailed(String)
    case diskSpillFailed
    case tileAssemblyFailed
    case routingFailed

    var errorDescription: String? {
        switch self {
        case .frameGenerationFailed: "无法生成压测合成帧"
        case .stitchFailed: "BGRA 拼接失败"
        case .dimensionMismatch(let w, let h): "输出尺寸不匹配：\(w)×\(h)"
        case .latencyBudgetExceeded(let detail): "Release 延迟超标：\(detail)"
        case .accuracyFailed(let detail): "正确性校验失败：\(detail)"
        case .diskSpillFailed: "磁盘溢出分片或 600px 缩略图约束失败"
        case .tileAssemblyFailed: "4096px 切片输出或零残留清理失败"
        case .routingFailed: "WebP/HEIC/TIFF 尺寸路由拦截失败"
        }
    }
}
