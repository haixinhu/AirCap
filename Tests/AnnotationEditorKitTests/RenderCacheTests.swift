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
