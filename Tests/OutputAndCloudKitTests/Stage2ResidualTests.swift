import CoreGraphics
import Foundation
import Testing
@testable import OutputAndCloudKit

@Test
func surfaceFallbackHandlesEmptyAndExtremeInputsWithoutRecursion() async throws {
    let size = 4096
    let context = try #require(CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: size * 4,
        space: CGColorSpace(name: CGColorSpace.displayP3),
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
    ))
    context.setFillColor(CGColor(srgbRed: 0.98, green: 0.98, blue: 0.98, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: size, height: size))
    let image = try #require(context.makeImage())

    let empty = await TranslationOverlayRenderer.sampleBlockSurfaceProfiles(image: image, rects: [])
    #expect(empty.isEmpty)

    let rect = CGRect(x: 0.2, y: 0.2, width: 0, height: 0)
    let single = TranslationOverlayRenderer.sampleBlockSurfaceProfile(image: image, normalizedRect: rect)
    let quantizedLight = 250.0 / 255.0
    #expect(single.startR == quantizedLight)
    #expect(single.startG == quantizedLight)
    #expect(single.startB == quantizedLight)
    #expect(single.isComplex == BlockSurfaceProfile.defaultLight.isComplex)

    let batch = await TranslationOverlayRenderer.sampleBlockSurfaceProfiles(image: image, rects: [rect])
    #expect(batch.count == 1)
    #expect(batch[0].startR == quantizedLight)
    #expect(batch[0].isComplex == BlockSurfaceProfile.defaultLight.isComplex)
}

@Test @MainActor
func overflowLayoutPreservesProportionalHeightWithoutOverlap() throws {
    let imageRect = NSRect(x: 0, y: 0, width: 420, height: 180)
    let high = TranslatedTextBlock(
        sourceText: "多行正文",
        translatedText: "A detailed multi-line paragraph with enough translated words to require substantially more vertical space than a short label.",
        normalizedRect: CGRect(x: 0.05, y: 0.05, width: 0.8, height: 0.32),
        lineCount: 6,
        backgroundRed: 1,
        backgroundGreen: 1,
        backgroundBlue: 1,
        isDarkBackground: false,
        role: .body
    )
    let labels = (0..<2).map { index in
        TranslatedTextBlock(
            sourceText: "标签 \(index)",
            translatedText: "Label \(index)",
            normalizedRect: CGRect(x: 0.05, y: 0.46 + Double(index) * 0.12, width: 0.25, height: 0.06),
            lineCount: 1,
            backgroundRed: 1,
            backgroundGreen: 1,
            backgroundBlue: 1,
            isDarkBackground: false,
            role: .caption
        )
    }
    let items = TranslationOverlayRenderer.layoutBlocks([high] + labels, in: imageRect)
    #expect(items.count == 3)
    let highResult = try #require(items.first(where: { $0.block.id == high.id }))
    for label in labels {
        let short = items.first(where: { $0.block.id == label.id })
        #expect(short != nil)
        if let short {
            #expect(highResult.cardRect.height > short.cardRect.height)
        }
    }
    for index in items.indices {
        #expect(items[index].cardRect.minY >= imageRect.minY - 0.001)
        #expect(items[index].cardRect.maxY <= imageRect.maxY + 0.001)
        for other in items.indices where other > index {
            #expect(!items[index].cardRect.intersects(items[other].cardRect))
        }
    }
}
