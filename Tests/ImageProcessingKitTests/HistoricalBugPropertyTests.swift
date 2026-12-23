import CoreGraphics
import Foundation
import Testing
@testable import ImageProcessingKit

@Suite("HistoricalBugPropertyTests.ImageProcessingKit", .serialized)
struct ImageProcessingHistoricalBugPropertyTests {
    // BEGIN_HISTORICAL_TEST:e8c5f0a
    @Test("e8c5f0a: sealed StripDiskStagingBuffer rejects all mutations and undo")
    func historical_e8c5f0a_sealedBufferRejectsMutations() throws {
        for iter in 0..<15 {
            let w = 16 + iter * 4
            let h = 10 + (iter % 5) * 4
            let buf = StripDiskStagingBuffer(width: w, spillThresholdPixels: 512)
            defer { buf.purge() }
            let strip = Data(repeating: UInt8(0x40 + iter), count: w * h * 4)
            try buf.appendStrip(rgbaPixels: strip, height: h)
            try buf.seal()

            let row = Data(repeating: 0xAA, count: w * 4)
            #expect(throws: StripStagingError.sessionSealed) { _ = try buf.trimBottomRows(1) }
            #expect(throws: StripStagingError.sessionSealed) { _ = try buf.blendTailRows(with: row, rowCount: 1) }
            #expect(throws: StripStagingError.sessionSealed) { try buf.restoreTailRows(row, rowCount: 1) }
            #expect(throws: StripStagingError.sessionSealed) { try buf.appendTailRows(row, rowCount: 1) }
            #expect(!buf.undoLastStrip())
        }
    }
    // END_HISTORICAL_TEST:e8c5f0a

    // BEGIN_HISTORICAL_TEST:4663c5e
    @Test("4663c5e: ScrollingStitcher stitches thin text with wide margins and irregular steps")
    func historical_4663c5e_thinTextIrregularSteps() async throws {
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
            let slice = try #require(master.cropping(to: CGRect(x: 0, y: off, width: width, height: viewportH)))
            let p = try stitcher.append(image: slice)
            if idx > 0 {
                if case .appended(let delta, _, _) = p.status {
                    #expect(abs(delta - (off - offsets[idx - 1])) <= 2)
                } else {
                    Issue.record("Expected .appended at step \(idx), got \(p.status)")
                }
            }
        }
        let out = try stitcher.finalize()
        #expect(out.width == width)
        #expect(abs(out.height - (1463 + viewportH)) <= 2)
        let providerA = try #require(out.dataProvider?.data)
        let providerB = try #require(master.dataProvider?.data)
        let ptrA = try #require(CFDataGetBytePtr(providerA))
        let ptrB = try #require(CFDataGetBytePtr(providerB))
        var diff = 0
        var count = 0
        let h = min(out.height, master.height)
        for ry in stride(from: 0, to: h, by: 4) {
            for rx in stride(from: 0, to: width, by: 4) {
                let a = ry * out.bytesPerRow + rx * 4
                let b = ry * master.bytesPerRow + rx * 4
                diff += abs(Int(ptrA[a]) - Int(ptrB[b]))
                diff += abs(Int(ptrA[a + 1]) - Int(ptrB[b + 1]))
                diff += abs(Int(ptrA[a + 2]) - Int(ptrB[b + 2]))
                count += 3
            }
        }
        let mae = Double(diff) / Double(max(1, count))
        #expect(mae < 2.5)
    }
    // END_HISTORICAL_TEST:4663c5e

    // BEGIN_HISTORICAL_TEST:2460c13
    @Test("2460c13: long slow sub-stride scroll keeps safeBand lowerBound at 0 without false tooFast")
    func historical_2460c13_safeBandAndNoFalseTooFast() async throws {
        let width = 800
        let totalH = 4200
        let viewportH = 700
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(CGContext(
            data: nil, width: width, height: totalH, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(srgbRed: 0.96, green: 0.97, blue: 0.98, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: totalH))
        var ry = 10
        var rowIdx = 0
        while ry < totalH - 20 {
            let barW = 140 + (rowIdx * 37) % 400
            let bx = 40 + (rowIdx * 53) % max(40, width - barW - 80)
            ctx.setFillColor(CGColor(
                srgbRed: 0.2 + 0.6 * abs(sin(Double(rowIdx) * 0.5)),
                green: 0.2 + 0.6 * abs(cos(Double(rowIdx) * 0.8)),
                blue: 0.25 + 0.5 * abs(sin(Double(rowIdx) * 1.1)),
                alpha: 1
            ))
            ctx.fill(CGRect(x: bx, y: totalH - ry - 16, width: barW, height: 16))
            ry += 28
            rowIdx += 1
        }
        let master = try #require(ctx.makeImage())
        let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(scale: 2.0, spillThresholdPixels: 2048))
        var cur = 0
        var lastSafeBand: ClosedRange<Int> = 0...0
        var sawTooFast = false
        for i in 0..<85 {
            let slice = try #require(master.cropping(to: CGRect(x: 0, y: cur, width: width, height: viewportH)))
            let p = try stitcher.append(image: slice)
            lastSafeBand = p.safeBand
            if case .tooFast = p.status { sawTooFast = true }
            cur = min(totalH - viewportH, cur + 12 + (i % 7))
        }
        for step in [140, 220, 340, 420, 260, 180] {
            cur = min(totalH - viewportH, cur + step)
            let slice = try #require(master.cropping(to: CGRect(x: 0, y: cur, width: width, height: viewportH)))
            let p = try stitcher.append(image: slice)
            lastSafeBand = p.safeBand
            if case .tooFast = p.status { sawTooFast = true }
        }
        #expect(!sawTooFast)
        #expect(lastSafeBand.lowerBound == 0)
        let out = try stitcher.finalize()
        #expect(abs(out.height - (cur + viewportH)) <= 8)
    }
    // END_HISTORICAL_TEST:2460c13

    // BEGIN_HISTORICAL_TEST:c74101f
    @Test("c74101f: tall scrolling thumbnail preserves uniform full-page aspect and top/mid/bot colors")
    func historical_c74101f_tallThumbnailUniformOverview() throws {
        let w = 1000
        let totalH = 15000
        let stripH = 1000
        let buf = StripDiskStagingBuffer(width: w, spillThresholdPixels: 2048, maxThumbnailHeight: 600)
        defer { buf.purge() }
        for s in 0..<(totalH / stripH) {
            let band: (UInt8, UInt8, UInt8) = s < 5 ? (230, 50, 50) : (s < 10 ? (50, 220, 65) : (50, 70, 230))
            var data = Data(count: w * stripH * 4)
            data.withUnsafeMutableBytes { raw in
                guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                for i in stride(from: 0, to: w * stripH * 4, by: 4) {
                    ptr[i] = band.0; ptr[i + 1] = band.1; ptr[i + 2] = band.2; ptr[i + 3] = 255
                }
            }
            try buf.appendStrip(rgbaPixels: data, height: stripH)
        }
        let thumb = try #require(buf.makeThumbnailImage())
        #expect(thumb.height <= 600 && thumb.height >= 400)
        let thumbAspect = Double(thumb.width) / Double(thumb.height)
        let expectedAspect = Double(w) / Double(totalH)
        #expect(abs(thumbAspect - expectedAspect) <= 0.025)
        let data = try #require(thumb.dataProvider?.data)
        let ptr = try #require(CFDataGetBytePtr(data))
        func avgRGB(fracY: Double) -> (r: Double, g: Double, b: Double) {
            let y = min(thumb.height - 1, max(0, Int(Double(thumb.height) * fracY)))
            var rs = 0.0, gs = 0.0, bs = 0.0, n = 0.0
            for x in stride(from: 0, to: thumb.width, by: max(1, thumb.width / 16)) {
                let o = y * thumb.bytesPerRow + x * 4
                rs += Double(ptr[o]); gs += Double(ptr[o + 1]); bs += Double(ptr[o + 2]); n += 1
            }
            return (rs / n, gs / n, bs / n)
        }
        let top = avgRGB(fracY: 0.15)
        let mid = avgRGB(fracY: 0.50)
        let bot = avgRGB(fracY: 0.85)
        #expect(top.r > top.g + 40 && top.r > top.b + 40)
        #expect(mid.g > mid.r + 40 && mid.g > mid.b + 40)
        #expect(bot.b > bot.r + 40 && bot.b > bot.g + 40)
    }
    // END_HISTORICAL_TEST:c74101f

    // BEGIN_HISTORICAL_TEST:7b21c55
    @Test("7b21c55: BackdropPalette paddingRange stays within tightened bounds across logical sizes")
    func historical_7b21c55_backdropTightPaddingRange() {
        for side in stride(from: 200, through: 1600, by: 100) {
            let range = BackdropPalette.paddingRange(for: CGSize(width: side, height: side))
            #expect(range.lowerBound <= 8.0)
            #expect(range.upperBound <= 72.0)
            #expect(range.lowerBound < range.upperBound)
        }
    }
    // END_HISTORICAL_TEST:7b21c55

    @Test("Regression: ScrollingBaselineProbe survives 25k records and detached clear without stack overflow")
    func scrollingBaselineProbeHighFrequencyClearDoesNotStackOverflow() async {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func inc() { lock.lock(); value += 1; lock.unlock() }
            var count: Int { lock.lock(); defer { lock.unlock() }; return value }
        }
        let counter = Counter()
        ScrollingBaselineProbe.setHandler { event in
            if event.phase == .registration {
                counter.inc()
            }
        }
        for _ in 0..<25_000 {
            ScrollingBaselineProbe.record(.registration, isStart: true)
        }
        await Task.detached(priority: .userInitiated) {
            ScrollingBaselineProbe.setHandler(nil)
        }.value
        #expect(counter.count >= 25_000)
    }
}
