import CoreFoundationKit
import CoreGraphics
import CoreText
import Foundation
import os
import Testing
@testable import VisionIntelKit

@Suite(.serialized)
struct OCRServiceTests {
    @Test @MainActor
    func ocrPrewarmAndRecognizeSyntheticText() async throws {
        PerfMetrics.reset()
        await OCRService.prewarm()

        let prewarmStat = PerfMetrics.stat(for: "ocr.prewarm")
        #expect(prewarmStat != nil)

        let image = try makeSampleTextImage("AirCap OCR 2026")
        let result = try await OCRService.recognize(image: image)

        let joined = result.lines.joined(separator: " ")
        #expect(!result.accurateTimedOut)
        #expect(joined.localizedCaseInsensitiveContains("AirCap"))
        #expect(!result.observations.isEmpty)
        #expect(!result.blocks.isEmpty)

        let recognizeStat = PerfMetrics.stat(for: "ocr.recognize")
        #expect(recognizeStat != nil)
        if let prewarmStat, let recognizeStat {
            print("[benchmark] ocr.prewarm=\(String(format: "%.1f", prewarmStat.lastMs))ms, ocr.recognize(warm)=\(String(format: "%.1f", recognizeStat.lastMs))ms")
        }
    }

    @Test
    func ocrTextFormatterMergesCJKAndLatinParagraphsSmartly() {
        let input = "第一行中文\n第二行中文\n\nHello\nworld\n1. First item\n2. Second item"
        let output = OCRTextFormatter.mergeNewlines(input)
        #expect(output == "第一行中文第二行中文\n\nHello world\n\n1. First item\n\n2. Second item")
    }

    @Test
    func ocrClusterParagraphBlocksSeparatesColumnsAndMergesParagraphLines() {
        let observations = [
            OCRTextObservation(text: "Hello", normalizedRect: CGRect(x: 0.05, y: 0.10, width: 0.25, height: 0.04)),
            OCRTextObservation(text: "world", normalizedRect: CGRect(x: 0.05, y: 0.15, width: 0.25, height: 0.04)),
            OCRTextObservation(text: "Sidebar", normalizedRect: CGRect(x: 0.65, y: 0.10, width: 0.20, height: 0.04))
        ]
        let blocks = OCRService.clusterParagraphBlocks(from: observations)
        #expect(blocks.count == 2)
        #expect(blocks[0].sourceText == "Hello world")
        #expect(blocks[1].sourceText == "Sidebar")
    }

    // Property 11: OCR 2-phase SWO clustering permutation-invariance, heading/list isolation & >100x cache speedup (Counterexample A)
    @Test @MainActor
    func property11_ocrClusteringSWOAndCacheSpeedup() async throws {
        // Explicit Counterexample A: non-transitive y tolerance cycle A=(0.90,0.10), B=(0.50,0.14), C=(0.10,0.18)
        let cycle = [
            OCRTextObservation(text: "A", normalizedRect: CGRect(x: 0.90, y: 0.10, width: 0.08, height: 0.10)),
            OCRTextObservation(text: "B", normalizedRect: CGRect(x: 0.50, y: 0.14, width: 0.08, height: 0.10)),
            OCRTextObservation(text: "C", normalizedRect: CGRect(x: 0.10, y: 0.18, width: 0.08, height: 0.10))
        ]
        var rng = OCRSplitMix64(seed: 0x0C80_0011)
        let baselineCycle = OCRService.clusterParagraphBlocks(from: cycle).map(\.sourceText)
        for _ in 0..<30 {
            let perm = rng.shuffled(cycle)
            #expect(OCRService.clusterParagraphBlocks(from: perm).map(\.sourceText) == baselineCycle)
        }

        for trial in 0..<300 {
            let count = rng.nextInt(in: 1...16)
            var obs: [OCRTextObservation] = []
            for i in 0..<count {
                let isHeading = (i % 5 == 0)
                let w = rng.nextDouble(in: 0.05...0.35)
                let h = isHeading ? 0.08 : 0.03
                let text = (i % 4 == 1) ? "1. Item \(i)" : (i % 2 == 0 ? "Token\(i)" : "中文\(i)")
                obs.append(OCRTextObservation(
                    text: text,
                    normalizedRect: CGRect(x: rng.nextDouble(in: 0...0.6), y: rng.nextDouble(in: 0...0.9), width: w, height: h)
                ))
            }
            let b1 = OCRService.clusterParagraphBlocks(from: obs)
            let b2 = OCRService.clusterParagraphBlocks(from: rng.shuffled(obs))
            #expect(b1.map(\.sourceText) == b2.map(\.sourceText))
            #expect(b1.map(\.normalizedRect) == b2.map(\.normalizedRect))
            #expect(b1.reduce(0) { $0 + $1.sourceObservationCount } == count)
            #expect(b1.allSatisfy { $0.lineCount == $0.lineRects.count })

            // Formatter conservation + list split
            let merged = OCRTextFormatter.mergeNewlines("标题\n正文行\n1. First\n2. Second\nHello\nWorld")
            #expect(merged.contains("1. First\n\n2. Second"))
            #expect(merged.contains("Hello World"))
            _ = trial
        }

        // Cold vs cached OCR benchmark
        OCRService.clearCache()
        let img = try makeSampleTextImage("AirCap Cache Benchmark")
        let t0 = ContinuousClock.now
        let cold = try await OCRService.recognize(image: img)
        let coldDur = t0.duration(to: .now)
        let t1 = ContinuousClock.now
        let warm = try await OCRService.recognize(image: img)
        let warmDur = t1.duration(to: .now)
        #expect(cold.lines == warm.lines)
        let coldMs = Double(coldDur.components.seconds) * 1000 + Double(coldDur.components.attoseconds) / 1e15
        let warmMs = max(0.0001, Double(warmDur.components.seconds) * 1000 + Double(warmDur.components.attoseconds) / 1e15)
        print(String(format: "[benchmark] ocr.recognize cold=%.3fms vs cached=%.3fms (%.0fx faster)", coldMs, warmMs, coldMs / warmMs))
        #expect(coldMs / warmMs > 100.0)
    }

    @Test @MainActor
    func ocrServiceDistinguishesSameSizeDifferentPixelImagesAndRejectsStaleWriteAfterClearCache() async throws {
        OCRService.clearCache()
        defer {
            OCRService.clearCache()
        }

        // 1. ABA protection: two same-size images with different pixel content never collide
        let invokeCount = OSAllocatedUnfairLock(initialState: 0)
        let imgA = try makeSolidImage(width: 120, height: 80, red: 0.9, green: 0.1, blue: 0.1)
        let imgB = try makeSolidImage(width: 120, height: 80, red: 0.1, green: 0.2, blue: 0.9)

        let (resA1, resA2, resB) = try await OCRService.$accurateRecognizeOverride.withValue({ _ in
            let n = invokeCount.withLock { c -> Int in
                c += 1
                return c
            }
            return [OCRTextObservation(text: "Text-\(n)", normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.5, height: 0.1))]
        }) {
            let a1 = try await OCRService.recognize(image: imgA)
            let a2 = try await OCRService.recognize(image: imgA)
            let b = try await OCRService.recognize(image: imgB)
            return (a1, a2, b)
        }
        #expect(resA1.lines == ["Text-1"])
        #expect(resA2.lines == ["Text-1"])
        #expect(resB.lines == ["Text-2"])
        #expect(invokeCount.withLock { $0 } == 2)

        // 2. Generation barrier: clearCache() mid-flight prevents slow result from being written back
        OCRService.clearCache()
        #expect(OCRService.cacheEntryCount == 0)

        let contBox = OSAllocatedUnfairLock<CheckedContinuation<[OCRTextObservation], Error>?>(initialState: nil)
        let started = OSAllocatedUnfairLock(initialState: false)
        let imgC = try makeSolidImage(width: 120, height: 80, red: 0.2, green: 0.8, blue: 0.3)

        let task = Task { @MainActor in
            try await OCRService.$accurateRecognizeOverride.withValue({ _ in
                try await withCheckedThrowingContinuation { cont in
                    contBox.withLock { $0 = cont }
                    started.withLock { $0 = true }
                }
            }) {
                try await OCRService.recognize(image: imgC)
            }
        }
        while !started.withLock({ $0 }) {
            await Task.yield()
        }

        OCRService.clearCache()
        let cont = contBox.withLock { c -> CheckedContinuation<[OCRTextObservation], Error>? in
            let current = c
            c = nil
            return current
        }
        cont?.resume(returning: [
            OCRTextObservation(text: "StaleSecret", normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.1))
        ])

        let returned = try await task.value
        #expect(returned.lines == ["StaleSecret"])
        #expect(OCRService.cacheEntryCount == 0)
    }

    @Test
    func ocrCancellationReleasesQueuedImageWithoutLeakingContinuation() async throws {
        let entered = OSAllocatedUnfairLock(initialState: false)
        let allowFirst = DispatchSemaphore(value: 0)
        let invocations = OSAllocatedUnfairLock(initialState: 0)
        func recognizeTask(_ image: CGImage) -> Task<OCRPOCResult, Error> {
            Task { try await OCRService.recognize(image: image) }
        }

        try await OCRService.$fingerprintOverride.withValue({ image in
            let index = invocations.withLock { count in
                count += 1
                return count
            }
            if index == 1 {
                entered.withLock { $0 = true }
                allowFirst.wait()
            }
            return CGImageContentFingerprint.strong(image)
        }) {
            let first = recognizeTask(try makeSolidImage(width: 32, height: 32, red: 0.1, green: 0.2, blue: 0.3))
            defer {
                first.cancel()
                allowFirst.signal()
            }
            while !entered.withLock({ $0 }) {
                await Task.yield()
            }

            var queuedImage: CGImage? = try makeSolidImage(width: 32, height: 32, red: 0.4, green: 0.5, blue: 0.6)
            weak let weakImage = queuedImage
            let second = recognizeTask(try #require(queuedImage))
            queuedImage = nil
            await Task.yield()
            second.cancel()
            await #expect(throws: CancellationError.self) {
                try await second.value
            }
            for _ in 0..<100 where weakImage != nil {
                await Task.yield()
            }
            #expect(weakImage == nil)
            #expect(invocations.withLock { $0 } == 1)

            first.cancel()
            allowFirst.signal()
            await #expect(throws: Error.self) {
                try await first.value
            }
        }
    }

    private func makeSampleTextImage(_ text: String) throws -> CGImage {
        let width = 320
        let height = 96
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 26, nil)
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: CGColor(red: 0, green: 0, blue: 0, alpha: 1)
        ]
        let attrString = CFAttributedStringCreate(nil, text as CFString, attrs as CFDictionary)!
        let line = CTLineCreateWithAttributedString(attrString)
        ctx.textPosition = CGPoint(x: 24, y: 36)
        CTLineDraw(line, ctx)
        return try #require(ctx.makeImage())
    }

    private func makeSolidImage(width: Int, height: Int, red: CGFloat, green: CGFloat, blue: CGFloat) throws -> CGImage {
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
        ctx.setFillColor(CGColor(srgbRed: red, green: green, blue: blue, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(ctx.makeImage())
    }
}

private struct OCRSplitMix64 {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    mutating func nextDouble(in range: ClosedRange<Double>) -> Double {
        range.lowerBound + (Double(nextUInt64() >> 11) / Double(1 << 53)) * (range.upperBound - range.lowerBound)
    }
    mutating func nextInt(in range: ClosedRange<Int>) -> Int {
        range.lowerBound + Int(nextUInt64() % UInt64(range.upperBound - range.lowerBound + 1))
    }
    mutating func shuffled<T>(_ items: [T]) -> [T] {
        var copy = items
        guard copy.count > 1 else { return copy }
        for i in stride(from: copy.count - 1, through: 1, by: -1) {
            copy.swapAt(i, nextInt(in: 0...i))
        }
        return copy
    }
}
