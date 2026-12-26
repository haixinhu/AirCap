import CoreGraphics
import Foundation
import ImageProcessingKit
import Testing
@testable import AnnotationEditorKit

private func makePatternImage(width: Int, height: Int) throws -> CGImage {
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
    graphics.setFillColor(.white)
    graphics.fill(CGRect(x: 0, y: 0, width: width, height: height))
    // Draw a small red square at the exact center (width/2 - 6 ... width/2 + 6)
    graphics.setFillColor(CGColor(red: 0.95, green: 0.1, blue: 0.1, alpha: 1))
    graphics.fill(CGRect(x: width / 2 - 6, y: height / 2 - 6, width: 12, height: 12))
    return try #require(graphics.makeImage())
}

@Test
func counterIncrementsAutomaticallyAndKeepsCircularResize() throws {
    let base = try makePatternImage(width: 200, height: 200)
    var document = AnnotationDocument(image: base, scale: 1)
    #expect(document.nextCounterNumber() == 1)

    let first = Annotation(
        kind: .counter,
        start: CGPoint(x: 20, y: 20),
        end: CGPoint(x: 52, y: 52),
        counterNumber: document.nextCounterNumber()
    )
    document.annotations.append(first)
    #expect(document.nextCounterNumber() == 2)

    let resized = AnnotationResizeGeometry.resize(
        first,
        handle: .southEast,
        to: CGPoint(x: 80, y: 60)
    )
    #expect(resized.bounds.width == resized.bounds.height)
    #expect(resized.bounds.width == 60)

    let tooSmall = AnnotationResizeGeometry.resize(
        first,
        handle: .southEast,
        to: CGPoint(x: 25, y: 25)
    )
    #expect(tooSmall.bounds.width == 24 && tooSmall.bounds.height == 24)
}

@Test
func magnifierAllowsFreeAspectOvalResizeAndMagnifiesCenterPixels() async throws {
    let base = try makePatternImage(width: 120, height: 120)
    let magnifier = Annotation(
        kind: .magnifier,
        start: CGPoint(x: 30, y: 30),
        end: CGPoint(x: 90, y: 90),
        magnification: 2.0
    )
    let resized = AnnotationResizeGeometry.resize(
        magnifier,
        handle: .southEast,
        to: CGPoint(x: 40, y: 40)
    )
    #expect(resized.bounds.width == 32 && resized.bounds.height == 32)

    let ovalResized = AnnotationResizeGeometry.resize(
        magnifier,
        handle: .east,
        to: CGPoint(x: 110, y: 90)
    )
    #expect(ovalResized.bounds.width == 80 && ovalResized.bounds.height == 60)

    let document = AnnotationDocument(
        image: base,
        scale: 1,
        annotations: [magnifier]
    )
    let rendered = try await AnnotationRenderer.renderOffscreen(document: document)
    let data = try #require(rendered.dataProvider?.data)
    let bytes = try #require(CFDataGetBytePtr(data))
    let bpr = rendered.bytesPerRow

    // Original red square radius is 6 px around (60, 60).
    // At 2x magnification, red expands to 12 px radius, so (69, 60) becomes red instead of white.
    let expandedOffset = 60 * bpr + 69 * 4
    #expect(bytes[expandedOffset] > 180)
    #expect(bytes[expandedOffset + 1] < 80)
    #expect(bytes[expandedOffset + 2] < 80)
}

@Test
func counterMagnifierAndBlurSurviveFourRotationsAndCrop() throws {
    let base = try makePatternImage(width: 200, height: 100)
    var document = AnnotationDocument(
        image: base,
        scale: 1,
        annotations: [
            Annotation(kind: .counter, start: CGPoint(x: 20, y: 20), end: CGPoint(x: 52, y: 52), counterNumber: 1),
            Annotation(kind: .magnifier, start: CGPoint(x: 80, y: 20), end: CGPoint(x: 130, y: 70), magnification: 2.0),
            Annotation(kind: .blur, start: CGPoint(x: 140, y: 10), end: CGPoint(x: 180, y: 40))
        ]
    )
    for _ in 0..<4 {
        try document.rotateClockwise()
    }
    #expect(document.canvasSize == CGSize(width: 200, height: 100))
    #expect(document.annotations[0].bounds == CGRect(x: 20, y: 20, width: 32, height: 32))
    #expect(document.annotations[1].bounds == CGRect(x: 80, y: 20, width: 50, height: 50))
    #expect(document.annotations[2].bounds == CGRect(x: 140, y: 10, width: 40, height: 30))

    try document.crop(to: CGRect(x: 10, y: 10, width: 130, height: 80))
    #expect(document.annotations.count == 2)
    #expect(document.annotations[0].bounds == CGRect(x: 10, y: 10, width: 32, height: 32))
    #expect(document.annotations[1].bounds == CGRect(x: 70, y: 10, width: 50, height: 50))
}

@Test
func lightAndWhiteCounterRendersHighContrastDarkDigit() async throws {
    let base = try makePatternImage(width: 100, height: 100)
    let whiteCounter = Annotation(
        kind: .counter,
        start: CGPoint(x: 26, y: 26),
        end: CGPoint(x: 74, y: 74),
        color: RGBAColor(red: 0.98, green: 0.98, blue: 0.99),
        counterNumber: 1
    )
    let document = AnnotationDocument(image: base, scale: 1, annotations: [whiteCounter])
    let rendered = try await AnnotationRenderer.renderOffscreen(document: document)
    let data = try #require(rendered.dataProvider?.data)
    let bytes = try #require(CFDataGetBytePtr(data))
    let bpr = rendered.bytesPerRow

    var hasDarkDigitPixel = false
    for y in 36...64 {
        for x in 36...64 {
            let offset = y * bpr + x * 4
            if bytes[offset] < 120 && bytes[offset + 1] < 120 && bytes[offset + 2] < 120 {
                hasDarkDigitPixel = true
                break
            }
        }
        if hasDarkDigitPixel { break }
    }
    #expect(hasDarkDigitPixel)
}

@Test
func magnifierAndSpotlightSupportOvalAndRoundedRectShapes() async throws {
    let width = 120
    let height = 120
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let ctx = try #require(CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    ctx.setFillColor(red: 0.08, green: 0.1, blue: 0.14, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let darkBase = try #require(ctx.makeImage())

    let ovalMag = Annotation(kind: .magnifier, start: CGPoint(x: 20, y: 30), end: CGPoint(x: 100, y: 90), magnification: 2.0)
    #expect(ovalMag.payload == .magnifier(magnification: 2.0, shape: .oval))
    let rectMag = Annotation(kind: .magnifier, start: CGPoint(x: 20, y: 30), end: CGPoint(x: 100, y: 90), magnification: 2.0, effectShape: .roundedRect)
    #expect(rectMag.payload == .magnifier(magnification: 2.0, shape: .roundedRect))

    let ovalMagImg = try await AnnotationRenderer.renderOffscreen(document: AnnotationDocument(image: darkBase, scale: 1, annotations: [ovalMag]))
    let rectMagImg = try await AnnotationRenderer.renderOffscreen(document: AnnotationDocument(image: darkBase, scale: 1, annotations: [rectMag]))
    let ovalBytes = try #require(CFDataGetBytePtr(#require(ovalMagImg.dataProvider?.data)))
    let rectBytes = try #require(CFDataGetBytePtr(#require(rectMagImg.dataProvider?.data)))

    // Borderless floating lens on dark background must NOT draw a bright white rim at the edge
    let edgeOff = 60 * ovalMagImg.bytesPerRow + 21 * 4
    #expect(ovalBytes[edgeOff] < 90 && rectBytes[edgeOff] < 90)

    let rectSpot = Annotation(kind: .spotlight, start: CGPoint(x: 20, y: 20), end: CGPoint(x: 100, y: 100), dimOpacity: 0.6)
    #expect(rectSpot.payload == .spotlight(dimOpacity: 0.6, shape: .roundedRect))
    let ovalSpot = Annotation(kind: .spotlight, start: CGPoint(x: 20, y: 20), end: CGPoint(x: 100, y: 100), dimOpacity: 0.6, effectShape: .oval)
    #expect(ovalSpot.payload == .spotlight(dimOpacity: 0.6, shape: .oval))
}

@Test
func magnifierNeverLeaksBlurredRegionRegardlessOfOrderOrBackdrop() async throws {
    let width = 160
    let height = 160
    let ctx = try #require(CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    ctx.setFillColor(.white)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    // Dense 2px secret red stripes on white at top-left (CGImage y: 20..60 -> CGContext y: 100..140);
    // x = 40 lies inside a red stripe so raw unredacted center pixel (40, 40) is bright red (242, 25, 25).
    ctx.setFillColor(CGColor(red: 0.95, green: 0.1, blue: 0.1, alpha: 1))
    for x in stride(from: 20, to: 60, by: 4) {
        ctx.fill(CGRect(x: x, y: 100, width: 2, height: 40))
    }
    let base = try #require(ctx.makeImage())

    for style in BlurStyle.allCases {
        let blur = Annotation(kind: .blur, start: CGPoint(x: 10, y: 10), end: CGPoint(x: 70, y: 70), blurStyle: style)
        let magnifier = Annotation(kind: .magnifier, start: CGPoint(x: 16, y: 16), end: CGPoint(x: 64, y: 64), magnification: 2.5)

        for annotations in [[blur, magnifier], [magnifier, blur]] {
            let doc = AnnotationDocument(image: base, scale: 1, annotations: annotations)
            let rendered = try await AnnotationRenderer.renderOffscreen(document: doc)
            let bytes = try #require(CFDataGetBytePtr(try #require(rendered.dataProvider?.data)))
            let centerOffset = 40 * rendered.bytesPerRow + 40 * 4
            // Raw secret pixel at (40, 40) was (242, 25, 25); sampling sanitized blurred base eliminates red stripes.
            #expect(bytes[centerOffset + 1] > 90, "\(style) leaked raw red stripe G=\(bytes[centerOffset + 1])")
            #expect(bytes[centerOffset + 2] > 90, "\(style) leaked raw red stripe B=\(bytes[centerOffset + 2])")
        }

        let padding = 20.0
        let paddedBlur = Annotation(kind: .blur, start: CGPoint(x: padding + 10, y: padding + 10), end: CGPoint(x: padding + 70, y: padding + 70), blurStyle: style)
        let paddedMag = Annotation(kind: .magnifier, start: CGPoint(x: padding + 16, y: padding + 16), end: CGPoint(x: padding + 64, y: padding + 64), magnification: 2.5)
        let paddedDoc = AnnotationDocument(
            image: base,
            scale: 1,
            annotations: [paddedMag, paddedBlur],
            backdrop: BackdropConfig(padding: padding, cornerRadius: 0, shadowRadius: 0)
        )
        let paddedRendered = try await AnnotationRenderer.renderOffscreen(document: paddedDoc)
        let paddedBytes = try #require(CFDataGetBytePtr(try #require(paddedRendered.dataProvider?.data)))
        let paddedCenter = 60 * paddedRendered.bytesPerRow + 60 * 4
        #expect(paddedBytes[paddedCenter + 1] > 90, "\(style) padded leaked raw red stripe G=\(paddedBytes[paddedCenter + 1])")
        #expect(paddedBytes[paddedCenter + 2] > 90, "\(style) padded leaked raw red stripe B=\(paddedBytes[paddedCenter + 2])")
    }
}
