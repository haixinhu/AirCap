import CoreFoundationKit
import CoreGraphics
import CoreML
import CoreText
import Foundation
import Vision

public struct OCRPOCResult: Sendable {
    public let lines: [String]
    public let elapsed: Duration
    public let usedFallback: Bool
    public let accurateTimedOut: Bool
}

private enum OCRPOCError: Error {
    case timedOut
}

public enum OCRService {
    @MainActor
    private static var prewarmTask: Task<Void, Never>?

    @MainActor
    public static func prewarm() async {
        if let existing = prewarmTask {
            await existing.value
            return
        }
        let task = Task { @MainActor in
            let start = ContinuousClock.now
            if let warmImage = makeWarmupImage() {
                _ = try? await performAccurate(image: warmImage)
            }
            PerfMetrics.record("ocr.prewarm", elapsed: start.duration(to: .now))
        }
        prewarmTask = task
        await task.value
    }

    @MainActor
    public static func recognize(
        image: CGImage,
        timeoutSeconds: Double = 25
    ) async throws -> OCRPOCResult {
        let start = ContinuousClock.now
        defer { PerfMetrics.record("ocr.recognize", elapsed: start.duration(to: .now)) }
        var timedOut = false

        do {
            let lines = try await withThrowingTaskGroup(
                of: [String].self,
                returning: [String].self
            ) { group in
                group.addTask {
                    try await performAccurate(image: image)
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(timeoutSeconds))
                    throw OCRPOCError.timedOut
                }
                let first = try await group.next() ?? []
                group.cancelAll()
                return first
            }
            if !lines.isEmpty {
                return OCRPOCResult(
                    lines: lines,
                    elapsed: start.duration(to: .now),
                    usedFallback: false,
                    accurateTimedOut: false
                )
            }
        } catch OCRPOCError.timedOut {
            timedOut = true
        }

        let languages = [
            Locale.Language(identifier: "zh-Hans"),
            Locale.Language(identifier: "en-US")
        ]
        var request = RecognizeTextRequest()
        request.recognitionLevel = .fast
        let supportsAllLanguages = languages.allSatisfy {
            request.supportedRecognitionLanguages.contains($0)
        }
        guard supportsAllLanguages else {
            return OCRPOCResult(
                lines: [],
                elapsed: start.duration(to: .now),
                usedFallback: false,
                accurateTimedOut: timedOut
            )
        }

        request.recognitionLanguages = languages
        let observations = try await request.perform(on: image)
        return OCRPOCResult(
            lines: observations.compactMap { $0.topCandidates(1).first?.string },
            elapsed: start.duration(to: .now),
            usedFallback: true,
            accurateTimedOut: timedOut
        )
    }

    @MainActor
    private static func performAccurate(image: CGImage) async throws -> [String] {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = [
            Locale.Language(identifier: "zh-Hans"),
            Locale.Language(identifier: "en-US")
        ]
        if let devices = request.supportedComputeStageDevices[.main],
           let gpu = devices.first(where: {
               if case .gpu = $0 { return true }
               return false
           }) {
            request.setComputeDevice(gpu, for: .main)
        }
        let observations = try await request.perform(on: image)
        try Task.checkCancellation()
        return observations.compactMap { $0.topCandidates(1).first?.string }
    }

    private static func makeWarmupImage() -> CGImage? {
        let width = 160
        let height = 48
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let font = CTFontCreateWithName("Helvetica" as CFString, 18, nil)
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: CGColor(red: 0, green: 0, blue: 0, alpha: 1)
        ]
        let attrString = CFAttributedStringCreate(nil, "AirCap 轻截 123" as CFString, attrs as CFDictionary)!
        let line = CTLineCreateWithAttributedString(attrString)
        ctx.textPosition = CGPoint(x: 10, y: 16)
        CTLineDraw(line, ctx)
        return ctx.makeImage()
    }
}
