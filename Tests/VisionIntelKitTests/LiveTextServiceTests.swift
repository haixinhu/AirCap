import CoreFoundationKit
import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import VisionIntelKit

@Test @MainActor
func liveTextServiceAnalyzesSyntheticTextAndCaches() async throws {
    guard LiveTextService.isSupported else { return }

    LiveTextService.clearCache()
    PerfMetrics.reset()

    let image = try makeSampleLiveTextImage("AirCap LiveText 2026")
    let first = try await LiveTextService.analyze(image: image)
    #expect(first.transcript.localizedCaseInsensitiveContains("AirCap"))

    let second = try await LiveTextService.analyze(image: image)
    #expect(second.transcript == first.transcript)
    #expect(PerfMetrics.stat(for: "livetext.analyze")?.count == 1)
}

private func makeSampleLiveTextImage(_ text: String) throws -> CGImage {
    let width = 360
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
    ctx.textPosition = CGPoint(x: 20, y: 36)
    CTLineDraw(line, ctx)
    return try #require(ctx.makeImage())
}
