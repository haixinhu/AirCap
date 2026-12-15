import AppKit
import CoreGraphics
import Foundation
import ImageProcessingKit
import Testing
@testable import AnnotationEditorKit

private func makeGradientPatternImage(width: Int, height: Int) throws -> CGImage {
    let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )
    let graphics = try #require(context)
    graphics.setFillColor(CGColor(red: 0.94, green: 0.96, blue: 0.98, alpha: 1))
    graphics.fill(CGRect(x: 0, y: 0, width: width, height: height))
    graphics.setFillColor(CGColor(red: 0.12, green: 0.38, blue: 0.85, alpha: 1))
    graphics.fill(CGRect(x: 40, y: 30, width: 120, height: 60))
    return try #require(graphics.makeImage())
}

@Test
func cachedBackdropAndBlurRenderMatchesColdRenderPixelForPixel() throws {
    AnnotationRenderer.clearRenderCaches()

    let base = try makeGradientPatternImage(width: 240, height: 160)
    let backdrop = BackdropPalette.config(
        for: .adaptive,
        image: base,
        padding: 36,
        logicalSize: CGSize(width: 240, height: 160),
        outerRounded: true
    )
    let blur = Annotation(
        kind: .blur,
        start: CGPoint(x: 70, y: 60),
        end: CGPoint(x: 150, y: 120),
        blurIntensity: 1.4
    )
    let doc = AnnotationDocument(
        image: base,
        scale: 1,
        annotations: [blur],
        backdrop: backdrop
    )

    let cold = try #require(AnnotationRenderer.render(document: doc))
    let warm = try #require(AnnotationRenderer.render(document: doc))

    #expect(cold.width == warm.width && cold.height == warm.height)
    let coldData = try #require(cold.dataProvider?.data) as Data
    let warmData = try #require(warm.dataProvider?.data) as Data
    #expect(coldData == warmData)

    // Verify 20 consecutive cached renders complete rapidly
    let start = ContinuousClock.now
    for _ in 0..<20 {
        let hit = AnnotationRenderer.render(document: doc)
        #expect(hit != nil)
    }
    let elapsed = start.duration(to: .now)
    #expect(elapsed < .seconds(2))
}

@Test
func tallImageExceeding16384PxSlicesInto4096PxTilesAndRendersVisibleViewport() throws {
    let tallH = 17_000
    let w = 64
    let ranges = AnnotationRenderer.verticalTileRanges(forHeight: tallH)
    #expect(ranges.count == 5)
    #expect(ranges.allSatisfy { $0.count <= AnnotationRenderer.verticalTileHeight })
    #expect(ranges.reduce(0) { $0 + $1.count } == tallH)

    let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let ctx = try #require(CGContext(
        data: nil, width: w, height: tallH, bitsPerComponent: 8, bytesPerRow: w * 4,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    // Bottom in CGContext Y-up corresponds to bottom of image; top corresponds to top of image
    ctx.setFillColor(CGColor(srgbRed: 0.1, green: 0.3, blue: 0.9, alpha: 1))
    ctx.fill(CGRect(x: 0, y: tallH - 2000, width: w, height: 2000))
    ctx.setFillColor(CGColor(srgbRed: 0.9, green: 0.2, blue: 0.2, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: 2000))
    let tallImage = try #require(ctx.makeImage())

    let doc = AnnotationDocument(image: tallImage, scale: 1)
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: 400,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    ), let gctx = NSGraphicsContext(bitmapImageRep: rep) else {
        Issue.record("Failed to allocate viewport test context")
        return
    }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = gctx
    let canvasRect = NSRect(x: 0, y: 0, width: w, height: 400)
    AnnotationRenderer.draw(document: doc, in: canvasRect, zoom: 400.0 / Double(tallH), selectedID: nil, visibleRect: canvasRect)
    gctx.flushGraphics()
    NSGraphicsContext.restoreGraphicsState()

    let out = try #require(rep.cgImage)
    let bytes = try #require(CFDataGetBytePtr(try #require(out.dataProvider?.data)))
    // Top of output (y = 10) should be blue; bottom of output (y = 390) should be red
    let topOff = 10 * out.bytesPerRow + 32 * 4
    let botOff = 390 * out.bytesPerRow + 32 * 4
    #expect(bytes[topOff + 2] > bytes[topOff] + 40)
    #expect(bytes[botOff] > bytes[botOff + 2] + 40)
}

@Test
func renderPreservesDisplayP3AndFallsBackToSRGBInsteadOfDeviceRGB() throws {
    let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
    let p3Ctx = try #require(CGContext(
        data: nil,
        width: 120,
        height: 80,
        bitsPerComponent: 8,
        bytesPerRow: 120 * 4,
        space: p3,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    p3Ctx.setFillColor(CGColor(colorSpace: p3, components: [0.95, 0.25, 0.15, 1.0])!)
    p3Ctx.fill(CGRect(x: 0, y: 0, width: 120, height: 80))
    let p3Image = try #require(p3Ctx.makeImage())

    let p3Doc = AnnotationDocument(
        image: p3Image,
        scale: 1,
        annotations: [
            Annotation(kind: .rectangle, start: CGPoint(x: 10, y: 10), end: CGPoint(x: 60, y: 50)),
            Annotation(kind: .text, start: CGPoint(x: 20, y: 20), end: CGPoint(x: 100, y: 44), text: "P3")
        ]
    )
    let renderedP3 = try #require(AnnotationRenderer.render(document: p3Doc))
    #expect(renderedP3.colorSpace?.name == CGColorSpace.displayP3)

    let deviceRGBImage = try makeGradientPatternImage(width: 120, height: 80)
    let srgbFallbackDoc = AnnotationDocument(image: deviceRGBImage, scale: 1)
    let renderedSRGB = try #require(AnnotationRenderer.render(document: srgbFallbackDoc))
    #expect(renderedSRGB.colorSpace?.name == CGColorSpace.sRGB)
}

@Test
func concurrentOffscreenRendersAndContextDrawsDoNotDeadlock() async throws {
    let base = try makeGradientPatternImage(width: 320, height: 220)
    let doc = AnnotationDocument(
        image: base,
        scale: 2,
        annotations: [
            Annotation(kind: .blur, start: CGPoint(x: 20, y: 20), end: CGPoint(x: 90, y: 70)),
            Annotation(kind: .arrow, start: CGPoint(x: 40, y: 40), end: CGPoint(x: 220, y: 160)),
            Annotation(kind: .counter, start: CGPoint(x: 100, y: 80), end: CGPoint(x: 132, y: 112), counterNumber: 3),
            Annotation(kind: .text, start: CGPoint(x: 140, y: 120), end: CGPoint(x: 260, y: 150), text: "Concurrent")
        ]
    )

    try await withThrowingTaskGroup(of: Bool.self) { group in
        for _ in 0..<4 {
            group.addTask {
                let img = try await AnnotationRenderer.renderOffscreen(document: doc)
                return img.width == 320 && img.height == 220
            }
        }
        group.addTask {
            for _ in 0..<6 {
                let cs = CGColorSpace(name: CGColorSpace.sRGB)!
                guard let cg = CGContext(
                    data: nil,
                    width: 320,
                    height: 220,
                    bitsPerComponent: 8,
                    bytesPerRow: 320 * 4,
                    space: cs,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ) else { return false }
                AnnotationRenderer.draw(
                    document: doc,
                    in: CGRect(x: 0, y: 0, width: 320, height: 220),
                    cg: cg,
                    zoom: 1.0,
                    selectedID: nil
                )
            }
            return true
        }
        for try await ok in group {
            #expect(ok)
        }
    }
}

@Test
func renderPassesThroughUnannotatedDisplayP3ImageWithoutResampling() throws {
    let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
    let ctx = try #require(CGContext(
        data: nil,
        width: 80,
        height: 60,
        bitsPerComponent: 8,
        bytesPerRow: 80 * 4,
        space: p3,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    let p3Image = try #require(ctx.makeImage())
    let doc = AnnotationDocument(image: p3Image, scale: 2)
    let out = try #require(AnnotationRenderer.render(document: doc))
    #expect(out === p3Image)
}
