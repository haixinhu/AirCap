import CoreGraphics
import Foundation
import ImageProcessingKit
import Testing
@testable import AnnotationEditorKit

private func splitImage(width: Int, height: Int) throws -> CGImage {
    let bytesPerRow = width * 4
    let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: bytesPerRow,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )
    let graphics = try #require(context)
    graphics.setFillColor(CGColor(red: 0.1, green: 0.2, blue: 0.85, alpha: 1))
    graphics.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
    graphics.setFillColor(CGColor(red: 0.92, green: 0.25, blue: 0.2, alpha: 1))
    graphics.fill(CGRect(x: width / 2, y: 0, width: width - width / 2, height: height))
    return try #require(graphics.makeImage())
}

@Test
func blurChangesSmallAndLargeRegionsWhilePreservingOpaqueEdges() async throws {
    let width = 80
    let height = 80
    let bytesPerRow = width * 4
    let base = try splitImage(width: width, height: height)

    // Test a small strip (e.g. single-line text) and a larger region
    let document = AnnotationDocument(
        image: base,
        scale: 1,
        annotations: [
            Annotation(
                kind: .blur,
                start: CGPoint(x: 10, y: 8),
                end: CGPoint(x: 70, y: 24)
            ),
            Annotation(
                kind: .blur,
                start: CGPoint(x: 16, y: 32),
                end: CGPoint(x: 64, y: 72)
            )
        ]
    )
    let rendered = try await AnnotationRenderer.renderOffscreen(document: document)
    let originalData = try #require(base.dataProvider?.data)
    let renderedData = try #require(rendered.dataProvider?.data)
    let originalPointer = try #require(CFDataGetBytePtr(originalData))
    let renderedPointer = try #require(CFDataGetBytePtr(renderedData))

    var changedSmall = 0
    for y in 8..<24 {
        for x in 10..<70 {
            let offset = y * bytesPerRow + x * 4
            #expect(renderedPointer[offset + 3] == 255)
            if originalPointer[offset] != renderedPointer[offset]
                || originalPointer[offset + 1] != renderedPointer[offset + 1]
                || originalPointer[offset + 2] != renderedPointer[offset + 2] {
                changedSmall += 1
            }
        }
    }
    #expect(changedSmall > 50)

    var changedLarge = 0
    for y in 32..<72 {
        for x in 16..<64 {
            let offset = y * bytesPerRow + x * 4
            #expect(renderedPointer[offset + 3] == 255)
            if originalPointer[offset] != renderedPointer[offset]
                || originalPointer[offset + 1] != renderedPointer[offset + 1]
                || originalPointer[offset + 2] != renderedPointer[offset + 2] {
                changedLarge += 1
            }
        }
    }
    #expect(changedLarge > 200)

    // Outer edges must remain untouched and opaque
    for x in 0..<width {
        for y in [0, height - 1] {
            let offset = y * bytesPerRow + x * 4
            #expect(renderedPointer[offset + 3] == 255)
            #expect(originalPointer[offset] == renderedPointer[offset])
            #expect(originalPointer[offset + 1] == renderedPointer[offset + 1])
            #expect(originalPointer[offset + 2] == renderedPointer[offset + 2])
        }
    }
}

@Test
func blurRespectsBackdropPaddingOffset() async throws {
    let base = try splitImage(width: 60, height: 60)
    let padding = 20.0
    let document = AnnotationDocument(
        image: base,
        scale: 1,
        annotations: [
            Annotation(
                kind: .blur,
                start: CGPoint(x: padding + 10, y: padding + 10),
                end: CGPoint(x: padding + 50, y: padding + 50)
            )
        ],
        backdrop: BackdropConfig(padding: padding, cornerRadius: 0, shadowRadius: 0)
    )
    let rendered = try await AnnotationRenderer.renderOffscreen(document: document)
    #expect(rendered.width == 100 && rendered.height == 100)

    let bpr = rendered.bytesPerRow
    let data = try #require(rendered.dataProvider?.data)
    let bytes = try #require(CFDataGetBytePtr(data))
    // Along the seam x = padding + 30 (50) inside blur y = padding + 30 (50), blue & red should blend
    let seamOffset = 50 * bpr + 50 * 4
    #expect(bytes[seamOffset + 3] == 255)
    #expect(bytes[seamOffset] > 50 && bytes[seamOffset + 2] > 50)
}

@Test
func zeroKnobAdaptiveRedactionDistinguishesModesAndPreservesAvatarDetail() async throws {
    let base = try splitImage(width: 80, height: 80)
    let fixedNonce: UInt64 = 0x1122_3344_5566_7788
    let matteDoc = AnnotationDocument(
        image: base,
        scale: 1,
        annotations: [Annotation(kind: .blur, start: CGPoint(x: 10, y: 10), end: CGPoint(x: 70, y: 70), blurStyle: .cleanMatte, redactionNonce: fixedNonce)]
    )
    let mosaicDoc = AnnotationDocument(
        image: base,
        scale: 1,
        annotations: [Annotation(kind: .blur, start: CGPoint(x: 10, y: 10), end: CGPoint(x: 70, y: 70), blurStyle: .syntheticMosaic, redactionNonce: fixedNonce)]
    )
    let matte = try await AnnotationRenderer.renderOffscreen(document: matteDoc)
    let mosaic = try await AnnotationRenderer.renderOffscreen(document: mosaicDoc)
    let matteData = try #require(matte.dataProvider?.data) as Data
    let mosaicData = try #require(mosaic.dataProvider?.data) as Data
    #expect(matteData != mosaicData)

    // Smooth gradient across blue/red split (sigma = 0.90): left stays bluish, right stays reddish, seam blends smoothly
    let mb = try #require(CFDataGetBytePtr(try #require(matte.dataProvider?.data)))
    let bpr = matte.bytesPerRow
    let leftOff = 40 * bpr + 16 * 4
    let seamOff = 40 * bpr + 40 * 4
    let rightOff = 40 * bpr + 64 * 4
    #expect(mb[leftOff + 2] > mb[leftOff] + 40)
    #expect(mb[rightOff] > mb[rightOff + 2] + 40)
    #expect(mb[seamOff] > 50 && mb[seamOff + 2] > 50)

    // Adaptive mosaic never collapses 48x20pt nickname or 44x44pt avatar to a 1x1 solid slab
    func countDistinctRGB(_ image: CGImage, rect: CGRect) throws -> Int {
        let ptr = try #require(CFDataGetBytePtr(try #require(image.dataProvider?.data)))
        var colors = Set<UInt32>()
        for y in Int(rect.minY)..<Int(rect.maxY) {
            for x in Int(rect.minX)..<Int(rect.maxX) {
                let o = y * image.bytesPerRow + x * 4
                colors.insert((UInt32(ptr[o]) << 16) | (UInt32(ptr[o + 1]) << 8) | UInt32(ptr[o + 2]))
            }
        }
        return colors.count
    }
    let nickDoc = AnnotationDocument(
        image: base,
        scale: 2,
        annotations: [Annotation(kind: .blur, start: CGPoint(x: 4, y: 4), end: CGPoint(x: 52, y: 24), blurStyle: .syntheticMosaic, redactionNonce: fixedNonce)]
    )
    let nickOut = try await AnnotationRenderer.renderOffscreen(document: nickDoc)
    #expect(try countDistinctRGB(nickOut, rect: CGRect(x: 8, y: 8, width: 72, height: 40)) >= 3)

    let avatarBase = try splitImage(width: 88, height: 88)
    let avatarDoc = AnnotationDocument(
        image: avatarBase,
        scale: 2,
        annotations: [Annotation(kind: .blur, start: .zero, end: CGPoint(x: 44, y: 44), blurStyle: .syntheticMosaic, redactionNonce: fixedNonce)]
    )
    let avatarOut = try await AnnotationRenderer.renderOffscreen(document: avatarDoc)
    #expect(try countDistinctRGB(avatarOut, rect: CGRect(x: 0, y: 0, width: 88, height: 88)) >= 3)
}

@Test
func blurIrreversiblyDestroysHighFrequencyStripesAtMinimumIntensityAndPreservesOrientation() async throws {
    let width = 160
    let height = 120
    let ctx = try #require(CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    // Top half (in CGContext Y-up: y = height/2 .. height) blue, bottom half red
    ctx.setFillColor(red: 0.1, green: 0.25, blue: 0.85, alpha: 1)
    ctx.fill(CGRect(x: 0, y: height / 2, width: width, height: height / 2))
    ctx.setFillColor(red: 0.85, green: 0.2, blue: 0.15, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height / 2))
    // High-frequency alternating black/white 2px vertical stripes in the middle
    for x in stride(from: 20, to: 140, by: 4) {
        ctx.setFillColor(.black)
        ctx.fill(CGRect(x: x, y: 20, width: 2, height: 80))
        ctx.setFillColor(.white)
        ctx.fill(CGRect(x: x + 2, y: 20, width: 2, height: 80))
    }
    let base = try #require(ctx.makeImage())
    let doc = AnnotationDocument(
        image: base,
        scale: 2,
        annotations: [
            Annotation(kind: .blur, start: CGPoint(x: 8, y: 8), end: CGPoint(x: 72, y: 52))
        ]
    )

    AnnotationRenderer.clearRenderCaches()
    let coldA = try await AnnotationRenderer.renderOffscreen(document: doc)
    AnnotationRenderer.clearRenderCaches()
    let coldB = try await AnnotationRenderer.renderOffscreen(document: doc)

    let dataA = try #require(coldA.dataProvider?.data) as Data
    let dataB = try #require(coldB.dataProvider?.data) as Data
    #expect(dataA == dataB)

    let bytes = try #require(CFDataGetBytePtr(try #require(coldA.dataProvider?.data)))
    let bpr = coldA.bytesPerRow
    // Verify high-frequency stripe contrast across adjacent 2px columns is collapsed
    var maxAdjacentDiff = 0
    for x in stride(from: 30, to: 130, by: 2) {
        let off1 = 60 * bpr + x * 4
        let off2 = 60 * bpr + (x + 2) * 4
        let diff = abs(Int(bytes[off1]) - Int(bytes[off2]))
        maxAdjacentDiff = max(maxAdjacentDiff, diff)
    }
    #expect(maxAdjacentDiff < 25)

    // Verify vertical orientation is preserved (top-left blurred edge remains bluish, bottom-left remains reddish)
    let topOffset = 20 * bpr + 20 * 4
    let bottomOffset = 100 * bpr + 20 * 4
    #expect(bytes[topOffset + 2] > bytes[topOffset] + 20)
    #expect(bytes[bottomOffset] > bytes[bottomOffset + 2] + 20)
}

