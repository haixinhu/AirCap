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

    // W2-T1-2: Vertical macOS menu items, icons/dividers, and UI badges must stay in separate blocks
    @Test
    func verticalMenuItemsIconsDividersAndBadgesStaySeparateBlocks() {
        // 1. Stacked macOS menu items
        let menuItems = [
            "New File",
            "Open...",
            "Save As",
            "Export PDF",
            "Quit"
        ]
        let menuObs = menuItems.enumerated().map { idx, text in
            OCRTextObservation(
                text: text,
                normalizedRect: CGRect(x: 0.08, y: 0.10 + Double(idx) * 0.042, width: 0.14, height: 0.024)
            )
        }
        let menuLayout = TextLayoutAnalyzer.analyze(observations: menuObs)
        #expect(menuLayout.blocks.count == menuItems.count)
        #expect(menuLayout.blocks.allSatisfy { $0.lineCount == 1 })

        // 2. Interleaved dividers and icons
        let iconDividerObs = [
            OCRTextObservation(text: "Preferences", normalizedRect: CGRect(x: 0.08, y: 0.10, width: 0.15, height: 0.024)),
            OCRTextObservation(text: "───", normalizedRect: CGRect(x: 0.08, y: 0.140, width: 0.16, height: 0.022)),
            OCRTextObservation(text: "⚙", normalizedRect: CGRect(x: 0.08, y: 0.178, width: 0.03, height: 0.024)),
            OCRTextObservation(text: "›", normalizedRect: CGRect(x: 0.08, y: 0.218, width: 0.025, height: 0.024)),
            OCRTextObservation(text: "Shortcuts", normalizedRect: CGRect(x: 0.08, y: 0.258, width: 0.13, height: 0.024))
        ]
        let iconLayout = TextLayoutAnalyzer.analyze(observations: iconDividerObs)
        #expect(iconLayout.blocks.count == 5)
        #expect(iconLayout.blocks.allSatisfy { $0.lineCount == 1 })

        // 3. Stacked UI badges and shortcut chips
        let badgeObs = [
            OCRTextObservation(text: "NEW", normalizedRect: CGRect(x: 0.08, y: 0.10, width: 0.06, height: 0.024)),
            OCRTextObservation(text: "PRO", normalizedRect: CGRect(x: 0.08, y: 0.140, width: 0.06, height: 0.024)),
            OCRTextObservation(text: "⌘C", normalizedRect: CGRect(x: 0.08, y: 0.180, width: 0.05, height: 0.024)),
            OCRTextObservation(text: "12d", normalizedRect: CGRect(x: 0.08, y: 0.220, width: 0.05, height: 0.024)),
            OCRTextObservation(text: "Smart Highlighter", normalizedRect: CGRect(x: 0.08, y: 0.260, width: 0.18, height: 0.024))
        ]
        let badgeLayout = TextLayoutAnalyzer.analyze(observations: badgeObs)
        #expect(badgeLayout.blocks.count == 5)
        #expect(badgeLayout.blocks.allSatisfy { $0.lineCount == 1 })
    }

    private struct LayoutSplitMix64 {
        private var state: UInt64

        init(seed: UInt64) {
            self.state = seed
        }

        mutating func nextUInt64() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }

        mutating func nextInt(in range: ClosedRange<Int>) -> Int {
            let span = UInt64(range.upperBound - range.lowerBound + 1)
            return range.lowerBound + Int(nextUInt64() % span)
        }

        mutating func nextDouble(in range: ClosedRange<Double>) -> Double {
            let unit = Double(nextUInt64() >> 11) / Double(1 << 53)
            return range.lowerBound + unit * (range.upperBound - range.lowerBound)
        }

        mutating func nextBool() -> Bool {
            (nextUInt64() & 1) == 1
        }

        mutating func pick<T>(_ items: [T]) -> T {
            items[nextInt(in: 0...(items.count - 1))]
        }
    }

    // W2-T1-2 Property: 200 seeded trials verifying UI items/badges/dividers stay separate while wrapped prose merges
    @Test
    func property_uiMenuItemsAndBadgesStaySeparateWhileWrappedProseMerges() {
        var rng = LayoutSplitMix64(seed: 0x2102_0002)
        let uiTokens = [
            "New File", "Open...", "Save As", "Export PDF", "Quit",
            "NEW", "PRO", "BETA", "⌘C", "⌥⌘S", "12d", "v2.4", "99+",
            "───", "---", "⚙", "›", "✓"
        ]
        let proseLines = [
            "Automatic layout analysis aligns every column cleanly without",
            "splitting wrapped sentences across narrow sidebars while keeping",
            "adjacent buttons and shortcut badges strictly separated into",
            "distinct atomic regions."
        ]

        for _ in 0..<200 {
            let lineH = 0.022
            var obs: [OCRTextObservation] = []

            // Left column (x = 0.05..0.22): stacked UI menu items, badges & dividers at tight vertical gaps (0.5h..1.1h)
            let uiCount = rng.nextInt(in: 3...7)
            var y = 0.08
            for _ in 0..<uiCount {
                let text = rng.pick(uiTokens)
                let w = text.count <= 3 ? 0.05 : rng.nextDouble(in: 0.09...0.16)
                obs.append(OCRTextObservation(
                    text: text,
                    normalizedRect: CGRect(x: 0.05, y: y, width: w, height: lineH)
                ))
                y += lineH + lineH * rng.nextDouble(in: 0.5...1.1)
            }

            // Right column (x = 0.48..0.92): wrapped 2-4 line prose paragraph with optional short orphan tail
            let proseCount = rng.nextInt(in: 2...4)
            var py = 0.08
            for i in 0..<proseCount {
                let isLast = (i == proseCount - 1)
                let text = isLast ? proseLines[3] : proseLines[i]
                let w = isLast ? 0.16 : rng.nextDouble(in: 0.34...0.44)
                obs.append(OCRTextObservation(
                    text: text,
                    normalizedRect: CGRect(x: 0.48, y: py, width: w, height: lineH)
                ))
                py += lineH + lineH * rng.nextDouble(in: 0.45...1.05)
            }

            let layout = TextLayoutAnalyzer.analyze(observations: obs)
            let leftBlocks = layout.blocks.filter { $0.normalizedRect.maxX < 0.35 }
            let rightBlocks = layout.blocks.filter { $0.normalizedRect.minX > 0.40 }

            #expect(leftBlocks.count == uiCount)
            #expect(leftBlocks.allSatisfy { $0.lineCount == 1 })
            #expect(rightBlocks.count == 1)
            #expect(rightBlocks.first?.lineCount == proseCount)
        }
    }

    @Test
    func realSidebarCardStripsIconArtifactsDetachesTrailingBadgesAndSeparatesEveryRow() {
        let observations: [OCRTextObservation] = [
            OCRTextObservation(
                text: "Overview",
                normalizedRect: CGRect(x: 0.103, y: 0.060, width: 0.157, height: 0.030),
                tokens: [OCRTextToken(text: "Overview", normalizedRect: CGRect(x: 0.103, y: 0.060, width: 0.157, height: 0.030))],
                confidence: 1.0
            ),
            OCRTextObservation(
                text: "E Review",
                normalizedRect: CGRect(x: 0.111, y: 0.127, width: 0.181, height: 0.031),
                tokens: [
                    OCRTextToken(text: "E", normalizedRect: CGRect(x: 0.111, y: 0.127, width: 0.025, height: 0.031)),
                    OCRTextToken(text: "Review", normalizedRect: CGRect(x: 0.145, y: 0.127, width: 0.147, height: 0.031))
                ],
                confidence: 0.30
            ),
            OCRTextObservation(
                text: "Files",
                normalizedRect: CGRect(x: 0.145, y: 0.203, width: 0.103, height: 0.030),
                tokens: [OCRTextToken(text: "Files", normalizedRect: CGRect(x: 0.145, y: 0.203, width: 0.103, height: 0.030))],
                confidence: 0.50
            ),
            OCRTextObservation(
                text: "四 Terminal",
                normalizedRect: CGRect(x: 0.109, y: 0.279, width: 0.212, height: 0.030),
                tokens: [
                    OCRTextToken(text: "四", normalizedRect: CGRect(x: 0.109, y: 0.279, width: 0.026, height: 0.030)),
                    OCRTextToken(text: "Terminal", normalizedRect: CGRect(x: 0.145, y: 0.279, width: 0.176, height: 0.030))
                ],
                confidence: 0.30
            ),
            OCRTextObservation(
                text: "④ Browser",
                normalizedRect: CGRect(x: 0.106, y: 0.353, width: 0.209, height: 0.035),
                tokens: [
                    OCRTextToken(text: "④", normalizedRect: CGRect(x: 0.106, y: 0.353, width: 0.028, height: 0.035)),
                    OCRTextToken(text: "Browser", normalizedRect: CGRect(x: 0.145, y: 0.353, width: 0.170, height: 0.035))
                ],
                confidence: 0.30
            ),
            OCRTextObservation(
                text: "★ Plugins",
                normalizedRect: CGRect(x: 0.105, y: 0.429, width: 0.191, height: 0.039),
                tokens: [
                    OCRTextToken(text: "★", normalizedRect: CGRect(x: 0.105, y: 0.429, width: 0.028, height: 0.039)),
                    OCRTextToken(text: "Plugins", normalizedRect: CGRect(x: 0.145, y: 0.429, width: 0.151, height: 0.039))
                ],
                confidence: 0.30
            ),
            OCRTextObservation(
                text: "Subagents 25",
                normalizedRect: CGRect(x: 0.100, y: 0.516, width: 0.243, height: 0.037),
                tokens: [
                    OCRTextToken(text: "Subagents", normalizedRect: CGRect(x: 0.100, y: 0.516, width: 0.165, height: 0.037)),
                    OCRTextToken(text: "25", normalizedRect: CGRect(x: 0.305, y: 0.516, width: 0.038, height: 0.037))
                ],
                confidence: 0.50
            ),
            OCRTextObservation(
                text: "Background Tasks50",
                normalizedRect: CGRect(x: 0.097, y: 0.591, width: 0.368, height: 0.040),
                tokens: [
                    OCRTextToken(text: "Background", normalizedRect: CGRect(x: 0.097, y: 0.591, width: 0.180, height: 0.040)),
                    OCRTextToken(text: "Tasks", normalizedRect: CGRect(x: 0.285, y: 0.591, width: 0.095, height: 0.040)),
                    OCRTextToken(text: "50", normalizedRect: CGRect(x: 0.420, y: 0.591, width: 0.045, height: 0.040))
                ],
                confidence: 0.50
            ),
            OCRTextObservation(
                text: "Artifacts3",
                normalizedRect: CGRect(x: 0.103, y: 0.669, width: 0.193, height: 0.032),
                tokens: [
                    OCRTextToken(text: "Artifacts", normalizedRect: CGRect(x: 0.103, y: 0.669, width: 0.130, height: 0.032)),
                    OCRTextToken(text: "3", normalizedRect: CGRect(x: 0.266, y: 0.669, width: 0.030, height: 0.032))
                ],
                confidence: 0.50
            ),
            OCRTextObservation(
                text: "口 Walkthrough",
                normalizedRect: CGRect(x: 0.100, y: 0.731, width: 0.296, height: 0.043),
                tokens: [
                    OCRTextToken(text: "口", normalizedRect: CGRect(x: 0.100, y: 0.731, width: 0.030, height: 0.043)),
                    OCRTextToken(text: "Walkthrough", normalizedRect: CGRect(x: 0.145, y: 0.731, width: 0.251, height: 0.043))
                ],
                confidence: 0.50
            ),
            OCRTextObservation(
                text: "目 Implementation Plan",
                normalizedRect: CGRect(x: 0.109, y: 0.808, width: 0.426, height: 0.039),
                tokens: [
                    OCRTextToken(text: "目", normalizedRect: CGRect(x: 0.109, y: 0.808, width: 0.026, height: 0.039)),
                    OCRTextToken(text: "Implementation", normalizedRect: CGRect(x: 0.145, y: 0.808, width: 0.290, height: 0.039)),
                    OCRTextToken(text: "Plan", normalizedRect: CGRect(x: 0.445, y: 0.808, width: 0.090, height: 0.039))
                ],
                confidence: 0.50
            ),
            OCRTextObservation(
                text: "自 Learning Proposal",
                normalizedRect: CGRect(x: 0.108, y: 0.883, width: 0.383, height: 0.046),
                tokens: [
                    OCRTextToken(text: "自", normalizedRect: CGRect(x: 0.108, y: 0.883, width: 0.027, height: 0.046)),
                    OCRTextToken(text: "Learning", normalizedRect: CGRect(x: 0.145, y: 0.883, width: 0.175, height: 0.046)),
                    OCRTextToken(text: "Proposal", normalizedRect: CGRect(x: 0.330, y: 0.883, width: 0.161, height: 0.046))
                ],
                confidence: 0.50
            )
        ]

        let layout = TextLayoutAnalyzer.analyze(observations: observations)
        #expect(layout.blocks.count == 12)
        #expect(layout.blocks.map(\.sourceText) == [
            "Overview", "Review", "Files", "Terminal", "Browser", "Plugins",
            "Subagents", "Background Tasks", "Artifacts",
            "Walkthrough", "Implementation Plan", "Learning Proposal"
        ])

        for idx in [1, 3, 4, 5, 9, 10, 11] {
            #expect(layout.blocks[idx].normalizedRect.minX >= 0.14, "Icon region should not be included for \(layout.blocks[idx].sourceText)")
        }
        #expect(layout.blocks[6].normalizedRect.maxX <= 0.27)
        #expect(layout.blocks[7].normalizedRect.maxX <= 0.39)
        #expect(layout.blocks[8].normalizedRect.maxX <= 0.24)

        let legitimate = [
            OCRTextObservation(text: "X 坐标", normalizedRect: CGRect(x: 0.1, y: 0.05, width: 0.2, height: 0.025), confidence: 0.98),
            OCRTextObservation(text: "C 语言", normalizedRect: CGRect(x: 0.1, y: 0.16, width: 0.2, height: 0.025), confidence: 0.98),
            OCRTextObservation(text: "Z 序", normalizedRect: CGRect(x: 0.1, y: 0.27, width: 0.2, height: 0.025), confidence: 0.98),
            OCRTextObservation(text: "I am ready", normalizedRect: CGRect(x: 0.1, y: 0.38, width: 0.2, height: 0.025), confidence: 0.98),
            OCRTextObservation(text: "A guide", normalizedRect: CGRect(x: 0.1, y: 0.49, width: 0.2, height: 0.025), confidence: 0.98),
            OCRTextObservation(text: "Step 3", normalizedRect: CGRect(x: 0.1, y: 0.60, width: 0.15, height: 0.025),
                               tokens: [
                                   OCRTextToken(text: "Step", normalizedRect: CGRect(x: 0.1, y: 0.60, width: 0.08, height: 0.025)),
                                   OCRTextToken(text: "3", normalizedRect: CGRect(x: 0.185, y: 0.60, width: 0.025, height: 0.025))
                               ],
                               confidence: 0.95),
            OCRTextObservation(text: "PrismShot OCR 真实识别测试 12345", normalizedRect: CGRect(x: 0.1, y: 0.71, width: 0.5, height: 0.025), confidence: 0.98)
        ]
        let legitLayout = TextLayoutAnalyzer.analyze(observations: legitimate)
        #expect(legitLayout.blocks.map(\.sourceText) == [
            "X 坐标", "C 语言", "Z 序", "I am ready", "A guide", "Step 3", "PrismShot OCR 真实识别测试 12345"
        ])

        let subranges = OCRService.tokenSubranges(in: "Background Tasks50")
        #expect(subranges.map { String("Background Tasks50"[$0]) } == ["Background", "Tasks", "50"])
    }

    @Test
    func property_layoutClusteringIsInvariantToHorizontalCropPadding() {
        var rng = LayoutSplitMix64(seed: 0xC409_0010)
        let menuItems = [
            "Overview", "Review", "Files", "Terminal", "Browser", "Plugins",
            "Subagents", "Background Tasks", "Artifacts",
            "Walkthrough", "Implementation Plan", "Learning Proposal"
        ]
        let proseLines = [
            "Automatic layout analysis aligns every column cleanly without",
            "splitting wrapped sentences across narrow sidebars while keeping",
            "adjacent buttons and shortcut badges strictly separated."
        ]

        for _ in 0..<60 {
            let scaleX = rng.nextDouble(in: 0.28...1.0)
            let offsetX = rng.nextDouble(in: 0.0...(1.0 - scaleX) * 0.5)
            let scaleY = rng.nextDouble(in: 0.35...1.0)
            let offsetY = rng.nextDouble(in: 0.0...(1.0 - scaleY) * 0.5)

            func project(_ r: CGRect) -> CGRect {
                CGRect(
                    x: offsetX + r.minX * scaleX,
                    y: offsetY + r.minY * scaleY,
                    width: r.width * scaleX,
                    height: r.height * scaleY
                )
            }

            let menuObs = menuItems.enumerated().map { idx, text in
                let w = min(0.42, 0.10 + Double(text.count) * 0.016)
                return OCRTextObservation(
                    text: text,
                    normalizedRect: project(CGRect(x: 0.10, y: 0.05 + Double(idx) * 0.075, width: w, height: 0.035))
                )
            }
            let menuLayout = TextLayoutAnalyzer.analyze(observations: menuObs)
            #expect(menuLayout.blocks.count == menuItems.count)
            #expect(menuLayout.blocks.allSatisfy { $0.lineCount == 1 })

            let proseObs = proseLines.enumerated().map { idx, text in
                let w = idx == 2 ? 0.42 : 0.78
                return OCRTextObservation(
                    text: text,
                    normalizedRect: project(CGRect(x: 0.08, y: 0.10 + Double(idx) * 0.052, width: w, height: 0.030))
                )
            }
            let proseLayout = TextLayoutAnalyzer.analyze(observations: proseObs)
            #expect(proseLayout.blocks.count == 1)
            #expect(proseLayout.blocks.first?.lineCount == 3)
        }
    }

    @Test
    func contiguousVisionTokensAndSeparateBadgeRowsDetachCountsWhileTighteningIconHeight() {
        // Exact contiguous token coordinates produced by Vision on real macOS sidebar screenshot
        let observations: [OCRTextObservation] = [
            OCRTextObservation(
                text: "Overview",
                normalizedRect: CGRect(x: 0.103, y: 0.060, width: 0.157, height: 0.030),
                tokens: [OCRTextToken(text: "Overview", normalizedRect: CGRect(x: 0.103, y: 0.060, width: 0.157, height: 0.030))],
                confidence: 1.0
            ),
            OCRTextObservation(
                text: "④ Browser",
                normalizedRect: CGRect(x: 0.106, y: 0.350, width: 0.209, height: 0.042),
                tokens: [
                    OCRTextToken(text: "④", normalizedRect: CGRect(x: 0.106, y: 0.350, width: 0.038, height: 0.042)),
                    OCRTextToken(text: "Browser", normalizedRect: CGRect(x: 0.155, y: 0.355, width: 0.160, height: 0.031))
                ],
                confidence: 0.30
            ),
            OCRTextObservation(
                text: "★ Plugins",
                normalizedRect: CGRect(x: 0.105, y: 0.429, width: 0.191, height: 0.038),
                tokens: [
                    OCRTextToken(text: "★", normalizedRect: CGRect(x: 0.105, y: 0.429, width: 0.035, height: 0.038)),
                    OCRTextToken(text: "Plugins", normalizedRect: CGRect(x: 0.154, y: 0.429, width: 0.142, height: 0.038))
                ],
                confidence: 0.30
            ),
            // Contiguous Vision tokens: "Subagents" maxX == 0.291, "25" minX == 0.290 (gap == -0.001!)
            OCRTextObservation(
                text: "Subagents 25",
                normalizedRect: CGRect(x: 0.100, y: 0.516, width: 0.243, height: 0.037),
                tokens: [
                    OCRTextToken(text: "Subagents", normalizedRect: CGRect(x: 0.100, y: 0.516, width: 0.191, height: 0.037)),
                    OCRTextToken(text: "25", normalizedRect: CGRect(x: 0.290, y: 0.518, width: 0.053, height: 0.035))
                ],
                confidence: 0.90
            ),
            // Separate same-row badge observation must NOT be re-coalesced into "Side Issues 1"
            OCRTextObservation(
                text: "Side Issues",
                normalizedRect: CGRect(x: 0.100, y: 0.585, width: 0.190, height: 0.031),
                tokens: [
                    OCRTextToken(text: "Side", normalizedRect: CGRect(x: 0.100, y: 0.585, width: 0.085, height: 0.031)),
                    OCRTextToken(text: "Issues", normalizedRect: CGRect(x: 0.190, y: 0.585, width: 0.100, height: 0.031))
                ],
                confidence: 0.95
            ),
            OCRTextObservation(
                text: "1",
                normalizedRect: CGRect(x: 0.315, y: 0.587, width: 0.025, height: 0.028),
                tokens: [OCRTextToken(text: "1", normalizedRect: CGRect(x: 0.315, y: 0.587, width: 0.025, height: 0.028))],
                confidence: 0.95
            ),
            // High-confidence glued badge must still detach
            OCRTextObservation(
                text: "Background Tasks50",
                normalizedRect: CGRect(x: 0.097, y: 0.655, width: 0.368, height: 0.039),
                tokens: [
                    OCRTextToken(text: "Background", normalizedRect: CGRect(x: 0.097, y: 0.655, width: 0.180, height: 0.039)),
                    OCRTextToken(text: "Tasks", normalizedRect: CGRect(x: 0.285, y: 0.655, width: 0.095, height: 0.039)),
                    OCRTextToken(text: "50", normalizedRect: CGRect(x: 0.380, y: 0.655, width: 0.085, height: 0.039))
                ],
                confidence: 0.92
            )
        ]

        let layout = TextLayoutAnalyzer.analyze(observations: observations)
        let texts = layout.blocks.map(\.sourceText)
        #expect(texts.contains("Subagents"))
        #expect(!texts.contains("Subagents 25"))
        #expect(texts.contains("Side Issues"))
        #expect(!texts.contains("Side Issues 1"))
        #expect(texts.contains("Background Tasks"))
        #expect(!texts.contains("Background Tasks50"))

        // Browser height tightened to token height (0.031, NOT inflated 0.042) and NOT falsely promoted to .heading
        let browserBlock = layout.blocks.first { $0.sourceText == "Browser" }
        #expect(browserBlock != nil)
        #expect((browserBlock?.normalizedRect.height ?? 1.0) <= 0.033)
        #expect(browserBlock?.role == .body)

        // Plugins (descenders) must ALSO remain .body, NOT falsely promoted to .heading
        let pluginsBlock = layout.blocks.first { $0.sourceText == "Plugins" }
        #expect(pluginsBlock?.role == .body)

        // Legitimate numbered phrases stay intact
        let numbered = [
            OCRTextObservation(text: "Step 3", normalizedRect: CGRect(x: 0.1, y: 0.10, width: 0.12, height: 0.028), confidence: 0.98),
            OCRTextObservation(text: "Phase 2", normalizedRect: CGRect(x: 0.1, y: 0.18, width: 0.14, height: 0.028), confidence: 0.98),
            OCRTextObservation(text: "macOS 27", normalizedRect: CGRect(x: 0.1, y: 0.26, width: 0.16, height: 0.028), confidence: 0.98),
            OCRTextObservation(text: "Swift 6", normalizedRect: CGRect(x: 0.1, y: 0.34, width: 0.14, height: 0.028), confidence: 0.98)
        ]
        let numberedLayout = TextLayoutAnalyzer.analyze(observations: numbered)
        #expect(numberedLayout.blocks.map(\.sourceText) == ["Step 3", "Phase 2", "macOS 27", "Swift 6"])
    }
}
