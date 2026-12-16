import CoreGraphics
import Foundation
import Testing
@testable import VisionIntelKit

@Suite("TextLayoutAnalyzer")
struct TextLayoutAnalyzerTests {
    @Test
    func recursiveXYCutSeparatesThreeColumnsAndPreservesColumnBoundsEvenWhenAdjacentColumnIsSparse() {
        let observations: [OCRTextObservation] = [
            // Left sidebar (0.02..0.18)
            OCRTextObservation(text: "Overview", normalizedRect: CGRect(x: 0.03, y: 0.10, width: 0.12, height: 0.025)),
            OCRTextObservation(text: "Analytics", normalizedRect: CGRect(x: 0.03, y: 0.16, width: 0.12, height: 0.025)),
            OCRTextObservation(text: "Settings", normalizedRect: CGRect(x: 0.03, y: 0.22, width: 0.12, height: 0.025)),

            // Main column (0.22..0.70) — including bullet hanging indent and a line at y=0.55 where right column is empty
            OCRTextObservation(text: "• Primary paragraph line one", normalizedRect: CGRect(x: 0.23, y: 0.10, width: 0.44, height: 0.024)),
            OCRTextObservation(text: "continuation wrapped nicely", normalizedRect: CGRect(x: 0.25, y: 0.132, width: 0.36, height: 0.024)),
            OCRTextObservation(text: "Wide bottom main column text", normalizedRect: CGRect(x: 0.23, y: 0.55, width: 0.46, height: 0.024)),

            // Right sidebar (0.78..0.96) — only at top, empty at y=0.55
            OCRTextObservation(text: "Recent Activity", normalizedRect: CGRect(x: 0.78, y: 0.10, width: 0.16, height: 0.025)),
            OCRTextObservation(text: "Amara upgraded", normalizedRect: CGRect(x: 0.78, y: 0.16, width: 0.17, height: 0.024))
        ]

        let layout = TextLayoutAnalyzer.analyze(observations: observations)
        #expect(layout.columns.count == 3)
        #expect(layout.columns[0].bounds.maxX < 0.20)
        #expect(layout.columns[1].bounds.minX > 0.20)
        #expect(layout.columns[1].bounds.maxX < 0.75)
        #expect(layout.columns[2].bounds.minX > 0.75)

        // Main column bullet + continuation merged, and bottom line carries main column's maxX (< 0.75)
        let mainBlocks = layout.blocks.filter { $0.normalizedRect.minX > 0.20 && $0.normalizedRect.maxX < 0.75 }
        #expect(mainBlocks.count == 2)
        if let bottomMain = mainBlocks.first(where: { $0.sourceText.contains("Wide bottom") }) {
            #expect(bottomMain.columnNormalizedMaxX < 0.75)
            #expect(bottomMain.columnNormalizedMinX > 0.20)
        } else {
            Issue.record("Expected bottom main column block")
        }
    }

    @Test
    func tokenSegmentationSplitsWordsAndCJKWithoutDroppingCharacters() {
        let english = OCRService.tokenSubranges(in: "Rowan Bhatt exported Q3")
        let englishJoined = english.map { String("Rowan Bhatt exported Q3"[$0]) }.joined(separator: " ")
        #expect(english.count == 4)
        #expect(englishJoined == "Rowan Bhatt exported Q3")

        let cjk = OCRService.tokenSubranges(in: "高亮识别A1")
        #expect(!cjk.isEmpty)
        let cjkJoined = cjk.map { String("高亮识别A1"[$0]) }.joined()
        #expect(cjkJoined == "高亮识别A1")
    }

    @Test
    func sameRowDistantLabelIsNotMergedAndLineRectsArePreserved() {
        let observations = [
            OCRTextObservation(text: "Fix Card Layout Bug Page", normalizedRect: CGRect(x: 0.05, y: 0.20, width: 0.42, height: 0.028)),
            OCRTextObservation(text: "indicator card debugging", normalizedRect: CGRect(x: 0.05, y: 0.235, width: 0.36, height: 0.028)),
            OCRTextObservation(text: "12d", normalizedRect: CGRect(x: 0.72, y: 0.20, width: 0.06, height: 0.028))
        ]
        let layout = TextLayoutAnalyzer.analyze(observations: observations)
        let titleBlock = layout.blocks.first { $0.sourceText.contains("Fix Card Layout") }
        #expect(titleBlock != nil)
        #expect(titleBlock?.sourceText.contains("12d") == false)
        #expect(titleBlock?.lineRects.count == 2)
    }

    @Test
    func proseWithGenerousLineHeightAndOrphanTailLineMergesCoherentlyWhileHeadingStaysSeparate() {
        let observations = [
            // Heading (1.35x taller)
            OCRTextObservation(text: "8. 无卡片感原地无缝翻译算法重构", normalizedRect: CGRect(x: 0.05, y: 0.08, width: 0.50, height: 0.036)),
            // 3-line prose with 1.15x maxH inter-line gap + 2-char orphan tail line "迹。"
            OCRTextObservation(text: "边缘采样并裁剪 20% 亮度离群点以防邻近分割线误判复杂", normalizedRect: CGRect(x: 0.06, y: 0.145, width: 0.72, height: 0.024)),
            OCRTextObservation(text: "背景；采集原文文字主色与笔画密度字重，按行精确擦除原墨", normalizedRect: CGRect(x: 0.06, y: 0.197, width: 0.72, height: 0.024)),
            OCRTextObservation(text: "迹。", normalizedRect: CGRect(x: 0.06, y: 0.249, width: 0.05, height: 0.024))
        ]
        let layout = TextLayoutAnalyzer.analyze(observations: observations)
        #expect(layout.blocks.count == 2)
        #expect(layout.blocks[0].lineCount == 1)
        #expect(layout.blocks[1].lineCount == 3)
        #expect(layout.blocks[1].lineRects.count == 3)
        #expect(layout.blocks[1].sourceText.contains("迹。"))
    }

    @Test
    func noLeapfrogMergingAndZeroBlockOverlapOnThreeLineOrphanScenario() {
        let observations = [
            OCRTextObservation(text: "• AnnotationRenderer.swift 新增 RenderLayerMask", normalizedRect: CGRect(x: 0.08, y: 0.12, width: 0.72, height: 0.028)),
            OCRTextObservation(text: ".lightHighlighters / .darkHighlighters / .foreground），完全不重绘原图", normalizedRect: CGRect(x: 0.14, y: 0.18, width: 0.76, height: 0.026)),
            OCRTextObservation(text: "黑字误判。", normalizedRect: CGRect(x: 0.08, y: 0.24, width: 0.16, height: 0.026))
        ]
        let layout = TextLayoutAnalyzer.analyze(observations: observations)
        for i in layout.blocks.indices {
            for j in (i + 1)..<layout.blocks.count {
                #expect(!layout.blocks[i].normalizedRect.intersects(layout.blocks[j].normalizedRect))
            }
        }
    }

    @Test
    func sameRowFragmentsCoalesceWhileDistantSidebarColumnStaysSeparate() {
        let observations = [
            OCRTextObservation(text: "•", normalizedRect: CGRect(x: 0.05, y: 0.20, width: 0.015, height: 0.026)),
            OCRTextObservation(text: "AnnotationRenderer.swift", normalizedRect: CGRect(x: 0.075, y: 0.20, width: 0.24, height: 0.026)),
            OCRTextObservation(text: "新增功能", normalizedRect: CGRect(x: 0.325, y: 0.20, width: 0.12, height: 0.026)),
            OCRTextObservation(text: "12d", normalizedRect: CGRect(x: 0.80, y: 0.20, width: 0.05, height: 0.026))
        ]
        let layout = TextLayoutAnalyzer.analyze(observations: observations)
        let leftBlock = layout.blocks.first { $0.sourceText.contains("AnnotationRenderer.swift") }
        #expect(leftBlock != nil)
        #expect(leftBlock?.sourceText.contains("新增功能") == true)
        #expect(leftBlock?.sourceText.contains("12d") == false)
    }

    @Test
    func lowConfidenceIconNoiseFilteredWithoutTouchingNormalWords() {
        let observations = [
            OCRTextObservation(text: "S", normalizedRect: CGRect(x: 0.06, y: 0.20, width: 0.018, height: 0.024), confidence: 0.35),
            OCRTextObservation(text: "AnnotationRenderer.swift", normalizedRect: CGRect(x: 0.09, y: 0.20, width: 0.32, height: 0.024), confidence: 0.96),
            OCRTextObservation(text: "A", normalizedRect: CGRect(x: 0.06, y: 0.26, width: 0.016, height: 0.024), confidence: 0.95),
            OCRTextObservation(text: "clean summary", normalizedRect: CGRect(x: 0.085, y: 0.26, width: 0.20, height: 0.024), confidence: 0.96)
        ]
        let layout = TextLayoutAnalyzer.analyze(observations: observations)
        #expect(!layout.orderedPlainText.contains("S AnnotationRenderer.swift"))
        #expect(layout.orderedPlainText.contains("AnnotationRenderer.swift"))
        #expect(layout.orderedPlainText.contains("A clean summary"))
    }

    @Test
    func orderedPlainTextFollowsColumnReadingOrder() {
        let observations = [
            OCRTextObservation(text: "Left Top", normalizedRect: CGRect(x: 0.05, y: 0.10, width: 0.25, height: 0.03)),
            OCRTextObservation(text: "Right Top", normalizedRect: CGRect(x: 0.65, y: 0.10, width: 0.25, height: 0.03)),
            OCRTextObservation(text: "Left Bottom", normalizedRect: CGRect(x: 0.05, y: 0.22, width: 0.25, height: 0.03)),
            OCRTextObservation(text: "Right Bottom", normalizedRect: CGRect(x: 0.65, y: 0.22, width: 0.25, height: 0.03))
        ]
        let layout = TextLayoutAnalyzer.analyze(observations: observations)
        let text = layout.orderedPlainText
        let leftBottomIdx = text.range(of: "Left Bottom")?.lowerBound
        let rightTopIdx = text.range(of: "Right Top")?.lowerBound
        #expect(leftBottomIdx != nil && rightTopIdx != nil)
        if let l = leftBottomIdx, let r = rightTopIdx {
            #expect(l < r)
        }
    }

    @Test
    func threeFragmentSingleLineHeadingKeepsLineCountOneAndHeadingRole() {
        let observations = [
            OCRTextObservation(text: "1.", normalizedRect: CGRect(x: 0.05, y: 0.08, width: 0.03, height: 0.042)),
            OCRTextObservation(text: "Architecture", normalizedRect: CGRect(x: 0.09, y: 0.08, width: 0.18, height: 0.042)),
            OCRTextObservation(text: "Overview", normalizedRect: CGRect(x: 0.28, y: 0.08, width: 0.14, height: 0.042)),
            OCRTextObservation(text: "Regular body line one with standard height.", normalizedRect: CGRect(x: 0.05, y: 0.16, width: 0.60, height: 0.024)),
            OCRTextObservation(text: "Regular body line two with standard height.", normalizedRect: CGRect(x: 0.05, y: 0.20, width: 0.55, height: 0.024))
        ]
        let layout = TextLayoutAnalyzer.analyze(observations: observations)
        let heading = layout.blocks.first { $0.sourceText.contains("Architecture") }
        #expect(heading != nil)
        #expect(heading?.lineCount == 1)
        #expect(heading?.sourceObservationCount == 3)
        #expect(heading?.role == .heading)
    }

    @Test
    func highConfidenceSingleLettersBeforeChineseArePreserved() {
        let observations = [
            OCRTextObservation(text: "X", normalizedRect: CGRect(x: 0.05, y: 0.10, width: 0.02, height: 0.025), confidence: 1.0),
            OCRTextObservation(text: "坐标与", normalizedRect: CGRect(x: 0.08, y: 0.10, width: 0.08, height: 0.025), confidence: 1.0),
            OCRTextObservation(text: "Z", normalizedRect: CGRect(x: 0.17, y: 0.10, width: 0.02, height: 0.025), confidence: 1.0),
            OCRTextObservation(text: "序以及", normalizedRect: CGRect(x: 0.20, y: 0.10, width: 0.08, height: 0.025), confidence: 1.0),
            OCRTextObservation(text: "C", normalizedRect: CGRect(x: 0.29, y: 0.10, width: 0.02, height: 0.025), confidence: 1.0),
            OCRTextObservation(text: "语言", normalizedRect: CGRect(x: 0.32, y: 0.10, width: 0.06, height: 0.025), confidence: 1.0)
        ]
        let layout = TextLayoutAnalyzer.analyze(observations: observations)
        #expect(layout.orderedPlainText.contains("X 坐标"))
        #expect(layout.orderedPlainText.contains("Z 序"))
        #expect(layout.orderedPlainText.contains("C 语言"))
    }
}
