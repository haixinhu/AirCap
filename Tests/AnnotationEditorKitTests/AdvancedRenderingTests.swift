import CoreGraphics
import Foundation
import ImageIO
import ImageProcessingKit
import Testing
import UniformTypeIdentifiers
@testable import AnnotationEditorKit

private func solidImage(width: Int, height: Int, color: CGColor) throws -> CGImage {
    let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )
    context?.setFillColor(color)
    context?.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return try #require(context?.makeImage())
}

@Test
func backdropExpandsRealOutputDimensions() async throws {
    let base = try solidImage(width: 200, height: 100, color: .white)
    let document = AnnotationDocument(
        image: base,
        scale: 1,
        backdrop: BackdropConfig(padding: 20)
    )
    #expect(document.canvasSize == CGSize(width: 240, height: 140))
    let rendered = try await AnnotationRenderer.renderOffscreen(document: document)
    #expect(rendered.width == 240 && rendered.height == 140)
    #expect(document.image.width == 200 && document.image.height == 100)
}

@Test
func spotlightKeepsCenterClearAndDimsOutside() async throws {
    let base = try solidImage(width: 64, height: 64, color: .white)
    let document = AnnotationDocument(
        image: base,
        scale: 1,
        annotations: [Annotation(
            kind: .spotlight,
            start: CGPoint(x: 16, y: 16),
            end: CGPoint(x: 48, y: 48),
            dimOpacity: 0.5
        )]
    )
    let rendered = try await AnnotationRenderer.renderOffscreen(document: document)
    let data = try #require(rendered.dataProvider?.data)
    let bytes = try #require(CFDataGetBytePtr(data))
    #expect(bytes[(32 * 64 + 32) * 4] > 240)
    #expect(bytes[(4 * 64 + 4) * 4] < 200)
}

@Test
func rotationTransformsEveryFreehandPoint() throws {
    let base = try solidImage(width: 200, height: 100, color: .white)
    var document = AnnotationDocument(
        image: base,
        scale: 1,
        annotations: [Annotation(
            kind: .freehand,
            start: CGPoint(x: 10, y: 20),
            end: CGPoint(x: 30, y: 40),
            points: [CGPoint(x: 10, y: 20), CGPoint(x: 30, y: 40)]
        )]
    )
    try document.rotateClockwise()
    #expect(document.annotations[0].points == [CGPoint(x: 80, y: 10), CGPoint(x: 60, y: 30)])
}

@Test
func textPillBackgroundRendersHighContrastCapsule() async throws {
    let base = try solidImage(width: 480, height: 220, color: CGColor(red: 0.94, green: 0.95, blue: 0.97, alpha: 1))
    let colors: [RGBAColor] = [
        RGBAColor(red: 0.92, green: 0.22, blue: 0.22), // Red pill -> white text
        RGBAColor(red: 0.16, green: 0.48, blue: 0.95), // Blue pill -> white text
        RGBAColor(red: 0.98, green: 0.84, blue: 0.20), // Bright yellow pill -> dark text
        RGBAColor(red: 0.18, green: 0.72, blue: 0.44), // Green pill -> white text
        RGBAColor(red: 0.15, green: 0.17, blue: 0.21)  // Dark pill -> white text
    ]
    let labels = ["关键步骤", "接口返回", "注意核对", "已通过", "终端输出"]
    var annotations: [Annotation] = []
    for (idx, color) in colors.enumerated() {
        let origin = CGPoint(x: 32 + (idx % 3) * 150, y: 32 + (idx / 3) * 84)
        let bounds = AnnotationRenderer.fittedTextBounds(text: labels[idx], textSize: 20, origin: origin)
        annotations.append(Annotation(
            kind: .text,
            start: bounds.origin,
            end: CGPoint(x: bounds.maxX, y: bounds.maxY),
            color: color,
            text: labels[idx],
            textSize: 20,
            textBackground: color
        ))
    }

    let document = AnnotationDocument(image: base, scale: 1, annotations: annotations)
    let rendered = try await AnnotationRenderer.renderOffscreen(document: document)
    #expect(rendered.width == 480 && rendered.height == 220)

    let url = URL(fileURLWithPath: "/tmp/prismshot-text-pill-gallery.png")
    if let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) {
        CGImageDestinationAddImage(dest, rendered, nil)
        #expect(CGImageDestinationFinalize(dest))
    }
}

@Test
func spotlightDimOpacityAndMagnifierScaleRenderVisiblyDifferentPixels() async throws {
    let base = try solidImage(width: 80, height: 80, color: .white)
    let lightSpot = AnnotationDocument(
        image: base,
        scale: 1,
        annotations: [Annotation(kind: .spotlight, start: CGPoint(x: 24, y: 24), end: CGPoint(x: 56, y: 56), dimOpacity: 0.3)]
    )
    let darkSpot = AnnotationDocument(
        image: base,
        scale: 1,
        annotations: [Annotation(kind: .spotlight, start: CGPoint(x: 24, y: 24), end: CGPoint(x: 56, y: 56), dimOpacity: 0.8)]
    )
    let lightImg = try await AnnotationRenderer.renderOffscreen(document: lightSpot)
    let darkImg = try await AnnotationRenderer.renderOffscreen(document: darkSpot)
    let lightBytes = try #require(CFDataGetBytePtr(try #require(lightImg.dataProvider?.data)))
    let darkBytes = try #require(CFDataGetBytePtr(try #require(darkImg.dataProvider?.data)))
    let cornerOffset = 4 * lightImg.bytesPerRow + 4 * 4
    #expect(lightBytes[cornerOffset] > darkBytes[cornerOffset] + 80)

    // Pattern image for magnifier 1.5x vs 3.0x
    let ctx = CGContext(
        data: nil,
        width: 100,
        height: 100,
        bitsPerComponent: 8,
        bytesPerRow: 400,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )
    let g = try #require(ctx)
    g.setFillColor(.white)
    g.fill(CGRect(x: 0, y: 0, width: 100, height: 100))
    g.setFillColor(CGColor(red: 0.9, green: 0.1, blue: 0.1, alpha: 1))
    g.fill(CGRect(x: 45, y: 45, width: 10, height: 10))
    let pattern = try #require(g.makeImage())

    let mag15 = AnnotationDocument(
        image: pattern,
        scale: 1,
        annotations: [Annotation(kind: .magnifier, start: CGPoint(x: 20, y: 20), end: CGPoint(x: 80, y: 80), magnification: 1.5)]
    )
    let mag30 = AnnotationDocument(
        image: pattern,
        scale: 1,
        annotations: [Annotation(kind: .magnifier, start: CGPoint(x: 20, y: 20), end: CGPoint(x: 80, y: 80), magnification: 3.0)]
    )
    let img15 = try await AnnotationRenderer.renderOffscreen(document: mag15)
    let img30 = try await AnnotationRenderer.renderOffscreen(document: mag30)
    let b15 = try #require(CFDataGetBytePtr(try #require(img15.dataProvider?.data)))
    let b30 = try #require(CFDataGetBytePtr(try #require(img30.dataProvider?.data)))
    // At x = 61 (11px from center): 1.5x red radius is 7.5px (white), 3.0x red radius is 15px (red)
    let probeOffset = 50 * img15.bytesPerRow + 61 * 4
    #expect(b15[probeOffset + 2] > 200)
    #expect(b30[probeOffset + 2] < 80)
}

@Test
func textPillVisualBoundsAndHitTestCoverPillPadding() {
    let plain = Annotation(
        kind: .text,
        start: CGPoint(x: 100, y: 100),
        end: CGPoint(x: 200, y: 132),
        text: "普通文字",
        textSize: 24,
        textBackground: nil
    )
    #expect(plain.textPillPadding == .zero)
    #expect(plain.visualBounds == plain.bounds)
    #expect(!plain.hitTest(CGPoint(x: 88, y: 116)))

    let pill = Annotation(
        kind: .text,
        start: CGPoint(x: 100, y: 100),
        end: CGPoint(x: 200, y: 132),
        text: "底衬文字",
        textSize: 24,
        textBackground: .red
    )
    #expect(pill.textPillPadding.width >= 10)
    #expect(pill.textPillPadding.height >= 5)
    #expect(pill.visualBounds.width > pill.bounds.width)
    #expect(pill.hitTest(CGPoint(x: 88, y: 116)))
}
