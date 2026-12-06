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
                end: CGPoint(x: 70, y: 24),
                blurIntensity: 1.0
            ),
            Annotation(
                kind: .blur,
                start: CGPoint(x: 16, y: 32),
                end: CGPoint(x: 64, y: 72),
                blurIntensity: 1.4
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
                end: CGPoint(x: padding + 50, y: padding + 50),
                blurIntensity: 1.2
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
func blurIntensityChangesStrengthVisibly() async throws {
    let base = try splitImage(width: 80, height: 80)
    let lightDoc = AnnotationDocument(
        image: base,
        scale: 1,
        annotations: [Annotation(kind: .blur, start: CGPoint(x: 10, y: 10), end: CGPoint(x: 70, y: 70), blurIntensity: 0.3)]
    )
    let strongDoc = AnnotationDocument(
        image: base,
        scale: 1,
        annotations: [Annotation(kind: .blur, start: CGPoint(x: 10, y: 10), end: CGPoint(x: 70, y: 70), blurIntensity: 2.0)]
    )

    let light = try await AnnotationRenderer.renderOffscreen(document: lightDoc)
    let strong = try await AnnotationRenderer.renderOffscreen(document: strongDoc)
    let lightBytes = try #require(CFDataGetBytePtr(try #require(light.dataProvider?.data)))
    let strongBytes = try #require(CFDataGetBytePtr(try #require(strong.dataProvider?.data)))
    let bpr = light.bytesPerRow

    // At x = 25 (15px away from the x=40 seam), light blur stays mostly blue while strong blur spreads red strongly
    let offset = 40 * bpr + 25 * 4
    #expect(strongBytes[offset] > lightBytes[offset] + 20)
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
            Annotation(kind: .blur, start: CGPoint(x: 8, y: 8), end: CGPoint(x: 72, y: 52), blurIntensity: 0.25)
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

@Test
func blurMidAndHighIntensitiesProduceClearlyDistinctStrength() async throws {
    let base = try splitImage(width: 140, height: 140)
    let seventyDoc = AnnotationDocument(
        image: base,
        scale: 1,
        annotations: [Annotation(kind: .blur, start: CGPoint(x: 10, y: 10), end: CGPoint(x: 130, y: 130), blurIntensity: 1.55)]
    )
    let maxDoc = AnnotationDocument(
        image: base,
        scale: 1,
        annotations: [Annotation(kind: .blur, start: CGPoint(x: 10, y: 10), end: CGPoint(x: 130, y: 130), blurIntensity: 2.2)]
    )
    let seventy = try await AnnotationRenderer.renderOffscreen(document: seventyDoc)
    let high = try await AnnotationRenderer.renderOffscreen(document: maxDoc)
    let seventyBytes = try #require(CFDataGetBytePtr(#require(seventy.dataProvider?.data)))
    let highBytes = try #require(CFDataGetBytePtr(#require(high.dataProvider?.data)))
    // At x = 35 (35px left of seam x=70), 100% blur spreads red significantly further than 70% blur
    let off = 70 * seventy.bytesPerRow + 35 * 4
    #expect(highBytes[off] > seventyBytes[off] + 15)
}
