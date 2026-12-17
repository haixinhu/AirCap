import CoreGraphics
import Foundation
import Testing
@testable import VisionIntelKit

private struct Gate2LayoutSplitMix64 {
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

    mutating func pick<T>(_ items: [T]) -> T {
        items[nextInt(in: 0...(items.count - 1))]
    }

    mutating func shuffled<T>(_ items: [T]) -> [T] {
        var copy = items
        guard copy.count > 1 else { return copy }
        for i in stride(from: copy.count - 1, through: 1, by: -1) {
            let j = nextInt(in: 0...i)
            if i != j {
                copy.swapAt(i, j)
            }
        }
        return copy
    }
}

@Suite("Wave2Gate2LayoutRegressionTests")
struct Wave2Gate2RegressionTests {
    private func makeStack(
        _ texts: [String],
        x: Double = 0.08,
        w: Double = 0.24,
        h: Double = 0.024,
        gap: Double = 0.016
    ) -> [OCRTextObservation] {
        texts.enumerated().map { idx, text in
            OCRTextObservation(
                text: text,
                normalizedRect: CGRect(x: x, y: 0.10 + Double(idx) * (h + gap), width: w, height: h)
            )
        }
    }

    @Test
    func fourWordAndLongerStackedMenuItemsStaySeparateBlocks() {
        let fourWordMenu = makeStack([
            "Open in New Window",
            "Save As New Template",
            "Add to Reading List",
            "Reset to Default Settings"
        ], w: 0.25)
        let fourWordLayout = TextLayoutAnalyzer.analyze(observations: fourWordMenu)
        #expect(fourWordLayout.blocks.count == 4)

        let mixedMenu = makeStack([
            "New File",
            "Open in New Window",
            "Save As",
            "Configure Keyboard Shortcuts"
        ], w: 0.24)
        let mixedLayout = TextLayoutAnalyzer.analyze(observations: mixedMenu)
        #expect(mixedLayout.blocks.count == 4)

        let chineseLongMenu = makeStack([
            "开启自动保存并同步到云端",
            "将当前页面导出为 PDF 文档",
            "关闭通知"
        ], w: 0.26)
        let chineseLayout = TextLayoutAnalyzer.analyze(observations: chineseLongMenu)
        #expect(chineseLayout.blocks.count == 3)
    }

    @Test
    func narrowChineseWrappedProseAndBulletContinuationsStillMerge() {
        let chineseProse = [
            OCRTextObservation(text: "这是一个很长的中", normalizedRect: CGRect(x: 0.08, y: 0.10, width: 0.20, height: 0.024)),
            OCRTextObservation(text: "文句子。", normalizedRect: CGRect(x: 0.08, y: 0.138, width: 0.10, height: 0.024))
        ]
        let proseLayout = TextLayoutAnalyzer.analyze(observations: chineseProse)
        #expect(proseLayout.blocks.count == 1)

        let chineseBullet = [
            OCRTextObservation(text: "• 这是一条列表项目第一", normalizedRect: CGRect(x: 0.08, y: 0.10, width: 0.21, height: 0.024)),
            OCRTextObservation(text: "行换行继续。", normalizedRect: CGRect(x: 0.10, y: 0.138, width: 0.13, height: 0.024))
        ]
        let bulletLayout = TextLayoutAnalyzer.analyze(observations: chineseBullet)
        #expect(bulletLayout.blocks.count == 1)
    }

    @Test
    func wrappedProseEndingWithUppercaseVersionOrDecimalContinuationStillMerges() {
        let pdfTail = [
            OCRTextObservation(text: "Export your screenshot directly as", normalizedRect: CGRect(x: 0.08, y: 0.10, width: 0.45, height: 0.024)),
            OCRTextObservation(text: "PDF", normalizedRect: CGRect(x: 0.08, y: 0.138, width: 0.06, height: 0.024))
        ]
        #expect(TextLayoutAnalyzer.analyze(observations: pdfTail).blocks.count == 1)

        let versionTail = [
            OCRTextObservation(text: "Please upgrade your application to", normalizedRect: CGRect(x: 0.08, y: 0.10, width: 0.45, height: 0.024)),
            OCRTextObservation(text: "v2.4", normalizedRect: CGRect(x: 0.08, y: 0.138, width: 0.06, height: 0.024))
        ]
        #expect(TextLayoutAnalyzer.analyze(observations: versionTail).blocks.count == 1)

        let decimalWrap = [
            OCRTextObservation(text: "Set zoom scale factor to", normalizedRect: CGRect(x: 0.08, y: 0.10, width: 0.42, height: 0.024)),
            OCRTextObservation(text: "1.5x for crisp retina output.", normalizedRect: CGRect(x: 0.08, y: 0.138, width: 0.36, height: 0.024))
        ]
        #expect(TextLayoutAnalyzer.analyze(observations: decimalWrap).blocks.count == 1)
    }

    @Test
    func property_gate2MenuStackVsWrappedProseLayoutInvariant() {
        var rng = Gate2LayoutSplitMix64(seed: 0x6A7E_0202)
        let coreMenuItems: [(text: String, width: Double)] = [
            ("Open in New Window", 0.25),
            ("开启自动保存并同步到云端", 0.25),
            ("NEW!", 0.09)
        ]
        let extraMenuItems: [(text: String, width: Double)] = [
            ("Save As New Template", 0.25),
            ("Add to Reading List", 0.24),
            ("Reset to Default Settings", 0.25),
            ("将当前页面导出为 PDF 文档", 0.25),
            ("关闭通知", 0.14)
        ]
        let chineseProsePairs: [(first: String, w1: Double, second: String, w2: Double, indent2: Double)] = [
            ("这是一个很长的中", 0.20, "文句子。", 0.10, 0.0),
            ("这是一段需要换行的", 0.21, "中文说明。", 0.11, 0.0),
            ("• 这是一条列表项目第一", 0.21, "行换行继续。", 0.13, 0.02)
        ]
        let englishWrapPairs: [(first: String, w1: Double, second: String, w2: Double)] = [
            ("Export your screenshot directly as", 0.45, "PDF", 0.06),
            ("Please upgrade your application to", 0.45, "v2.4", 0.06),
            ("Set zoom scale factor to", 0.42, "1.5x for crisp retina output.", 0.36)
        ]

        for trial in 0..<150 {
            let h = rng.nextDouble(in: 0.022...0.025)
            let menuGap = rng.nextDouble(in: 0.014...0.018)
            let proseGap = rng.nextDouble(in: 0.012...0.016)

            let extras = rng.shuffled(extraMenuItems)
            let extraCount = rng.nextInt(in: 1...2)
            let chosenMenu = rng.shuffled(coreMenuItems + Array(extras.prefix(extraCount)))

            var observations: [OCRTextObservation] = []
            for (idx, item) in chosenMenu.enumerated() {
                observations.append(
                    OCRTextObservation(
                        text: item.text,
                        normalizedRect: CGRect(
                            x: 0.04,
                            y: 0.08 + Double(idx) * (h + menuGap),
                            width: item.width,
                            height: h
                        )
                    )
                )
            }

            let zhPair = rng.pick(chineseProsePairs)
            observations.append(
                OCRTextObservation(
                    text: zhPair.first,
                    normalizedRect: CGRect(x: 0.38, y: 0.08, width: zhPair.w1, height: h)
                )
            )
            observations.append(
                OCRTextObservation(
                    text: zhPair.second,
                    normalizedRect: CGRect(
                        x: 0.38 + zhPair.indent2,
                        y: 0.08 + h + proseGap,
                        width: zhPair.w2,
                        height: h
                    )
                )
            )

            let enPair = rng.pick(englishWrapPairs)
            observations.append(
                OCRTextObservation(
                    text: enPair.first,
                    normalizedRect: CGRect(x: 0.38, y: 0.32, width: enPair.w1, height: h)
                )
            )
            observations.append(
                OCRTextObservation(
                    text: enPair.second,
                    normalizedRect: CGRect(
                        x: 0.38,
                        y: 0.32 + h + proseGap,
                        width: enPair.w2,
                        height: h
                    )
                )
            )

            let layout = TextLayoutAnalyzer.analyze(observations: rng.shuffled(observations))
            #expect(layout.columns.count == 2, "Trial \(trial) expected 2 columns, got \(layout.columns.count)")

            let leftBlocks = layout.blocks.filter { $0.normalizedRect.maxX < 0.34 }
            #expect(
                leftBlocks.count == chosenMenu.count,
                "Trial \(trial) expected \(chosenMenu.count) separate menu blocks, got \(leftBlocks.count)"
            )
            #expect(leftBlocks.map(\.sourceText) == chosenMenu.map(\.text))

            let rightBlocks = layout.blocks.filter { $0.normalizedRect.minX > 0.34 }
            #expect(rightBlocks.count == 2, "Trial \(trial) expected 2 merged prose blocks, got \(rightBlocks.count)")
            if rightBlocks.count == 2 {
                #expect(rightBlocks[0].lineCount == 2)
                #expect(rightBlocks[0].sourceText == zhPair.first + zhPair.second)
                #expect(rightBlocks[1].lineCount == 2)
                #expect(rightBlocks[1].sourceText == "\(enPair.first) \(enPair.second)")
            }

            for i in layout.blocks.indices {
                for j in (i + 1)..<layout.blocks.count {
                    #expect(!layout.blocks[i].normalizedRect.intersects(layout.blocks[j].normalizedRect))
                }
            }
        }
    }
}
