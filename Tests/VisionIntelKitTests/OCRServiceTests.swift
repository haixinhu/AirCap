import CoreFoundationKit
import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import VisionIntelKit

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

    let recognizeStat = PerfMetrics.stat(for: "ocr.recognize")
    #expect(recognizeStat != nil)
    if let prewarmStat, let recognizeStat {
        print("[benchmark] ocr.prewarm=\(String(format: "%.1f", prewarmStat.lastMs))ms, ocr.recognize(warm)=\(String(format: "%.1f", recognizeStat.lastMs))ms")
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
