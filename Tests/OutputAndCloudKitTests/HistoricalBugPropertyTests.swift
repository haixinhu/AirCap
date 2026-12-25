import CoreGraphics
import Foundation
import Testing
@testable import IntelligenceOverlayKit

@Suite("HistoricalBugPropertyTests.OutputAndCloudKit", .serialized)
struct OutputAndCloudHistoricalBugPropertyTests {
    // BEGIN_HISTORICAL_TEST:869e26e
    @Test("869e26e: streaming terminal layout matches direct batch without leaking frozen partial layout")
    @MainActor
    func historical_869e26e_terminalLayoutMatchesDirectBatch() {
        var rngState: UInt64 = 0x869E26E
        func nextInt(_ range: ClosedRange<Int>) -> Int {
            rngState &+= 0x9E3779B97F4A7C15
            var z = rngState
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            let r = z ^ (z >> 31)
            return range.lowerBound + Int(r % UInt64(range.upperBound - range.lowerBound + 1))
        }
        let canvas = NSRect(x: 0, y: 0, width: 640, height: 360)
        for iter in 0..<25 {
            let shortW = 0.22 + Double(nextInt(0...5)) * 0.01
            let baseBlocks = [
                TranslatedTextBlock(
                    id: UUID(), sourceText: "Title \(iter)", translatedText: "This is a much longer expanded translated heading \(iter) requiring layout recalculation",
                    normalizedRect: CGRect(x: 0.08, y: 0.72, width: shortW, height: 0.06), lineCount: 1,
                    backgroundRed: 1, backgroundGreen: 1, backgroundBlue: 1, isDarkBackground: false,
                    columnNormalizedMinX: 0.08, columnNormalizedMaxX: 0.45, isPendingTranslation: false
                ),
                TranslatedTextBlock(
                    id: UUID(), sourceText: "Item \(iter)", translatedText: "Expanded body copy for streaming item \(iter) that overflows its original narrow box width",
                    normalizedRect: CGRect(x: 0.08, y: 0.56, width: shortW, height: 0.06), lineCount: 1,
                    backgroundRed: 1, backgroundGreen: 1, backgroundBlue: 1, isDarkBackground: false,
                    columnNormalizedMinX: 0.08, columnNormalizedMaxX: 0.45, isPendingTranslation: false
                )
            ]
            TranslationOverlayRenderer.clearLayoutCache()
            let direct = TranslationOverlayRenderer.layoutBlocks(baseBlocks, in: canvas)

            TranslationOverlayRenderer.clearLayoutCache()
            let partial = [
                baseBlocks[0],
                TranslatedTextBlock(
                    id: baseBlocks[1].id, sourceText: baseBlocks[1].sourceText, translatedText: baseBlocks[1].sourceText,
                    normalizedRect: baseBlocks[1].normalizedRect, lineCount: 1,
                    backgroundRed: 1, backgroundGreen: 1, backgroundBlue: 1, isDarkBackground: false,
                    columnNormalizedMinX: baseBlocks[1].columnNormalizedMinX, columnNormalizedMaxX: baseBlocks[1].columnNormalizedMaxX,
                    isPendingTranslation: true
                )
            ]
            _ = TranslationOverlayRenderer.layoutBlocks(partial, in: canvas)
            let terminal = TranslationOverlayRenderer.layoutBlocks(baseBlocks, in: canvas)
            for idx in baseBlocks.indices {
                #expect(terminal[idx].needsTailTruncation == direct[idx].needsTailTruncation)
                #expect(abs(terminal[idx].font.pointSize - direct[idx].font.pointSize) < 0.01)
                #expect(abs(terminal[idx].cardRect.height - direct[idx].cardRect.height) < 0.5)
            }
        }
    }
    // END_HISTORICAL_TEST:869e26e

    // BEGIN_HISTORICAL_TEST:386c996
    @Test("386c996: overflow layout preserves proportional non-overlapping heights")
    @MainActor
    func historical_386c996_overflowProportionalNonOverlapping() throws {
        let imageRect = NSRect(x: 0, y: 0, width: 180, height: 84)
        for iter in 0..<10 {
            let high = TranslatedTextBlock(
                sourceText: "多行正文 \(iter)",
                translatedText: "A detailed multi-line paragraph with enough translated words to require substantially more vertical space than a short label in a tight container.",
                normalizedRect: CGRect(x: 0.05, y: 0.24, width: 0.45, height: 0.20),
                lineCount: 3,
                backgroundRed: 1, backgroundGreen: 1, backgroundBlue: 1, isDarkBackground: false,
                role: .body
            )
            let labels = (0..<2).map { index in
                TranslatedTextBlock(
                    sourceText: "标签 \(index)",
                    translatedText: "Label \(index)",
                    normalizedRect: CGRect(x: 0.05, y: 0.50 + Double(index) * 0.16, width: 0.45, height: 0.10),
                    lineCount: 1,
                    backgroundRed: 1, backgroundGreen: 1, backgroundBlue: 1, isDarkBackground: false,
                    role: .caption
                )
            }
            TranslationOverlayRenderer.clearLayoutCache()
            let items = TranslationOverlayRenderer.layoutBlocks([high] + labels, in: imageRect)
            #expect(items.count == 3)
            let highResult = try #require(items.first(where: { $0.block.id == high.id }))
            for label in labels {
                let short = try #require(items.first(where: { $0.block.id == label.id }))
                #expect(highResult.cardRect.height > short.cardRect.height)
            }
            for i in items.indices {
                #expect(items[i].cardRect.minY >= imageRect.minY - 0.001)
                #expect(items[i].cardRect.maxY <= imageRect.maxY + 0.001)
                for j in items.indices where j > i {
                    #expect(!items[i].cardRect.intersects(items[j].cardRect))
                }
            }
        }
    }
    // END_HISTORICAL_TEST:386c996
}
