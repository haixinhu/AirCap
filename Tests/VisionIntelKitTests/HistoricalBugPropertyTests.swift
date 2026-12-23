import CoreGraphics
import Foundation
import Testing
@testable import VisionIntelKit

private struct HistVisionSplitMix64 {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    mutating func int(_ range: ClosedRange<Int>) -> Int {
        range.lowerBound + Int(next() % UInt64(range.upperBound - range.lowerBound + 1))
    }
}

@Suite("HistoricalBugPropertyTests.VisionIntelKit")
struct VisionIntelHistoricalBugPropertyTests {
    // BEGIN_HISTORICAL_TEST:c3d29ea
    @Test("c3d29ea: OCRTextObservation semantic equality ignores mergedSourceCount")
    func historical_c3d29ea_observationEqualityIgnoresMergedSourceCount() {
        var rngState: UInt64 = 0xC3D29EA
        func nextInt(_ range: ClosedRange<Int>) -> Int {
            rngState &+= 0x9E3779B97F4A7C15
            var z = rngState
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            let r = z ^ (z >> 31)
            return range.lowerBound + Int(r % UInt64(range.upperBound - range.lowerBound + 1))
        }
        for i in 0..<50 {
            let x = Double(nextInt(1...40)) / 100.0
            let y = Double(nextInt(1...80)) / 100.0
            var lhs = OCRTextObservation(
                text: "Semantic obs \(i)",
                normalizedRect: CGRect(x: x, y: y, width: 0.35, height: 0.04),
                tokens: [],
                confidence: Float(nextInt(50...99)) / 100.0
            )
            var rhs = lhs
            lhs.mergedSourceCount = nextInt(1...3)
            rhs.mergedSourceCount = lhs.mergedSourceCount + nextInt(1...10)
            #expect(lhs == rhs)
        }
    }
    // END_HISTORICAL_TEST:c3d29ea

    // BEGIN_HISTORICAL_TEST:524cc8e
    @Test("524cc8e: TextLayoutAnalyzer weighted confidence is strictly less than max on unequal merged fragments")
    func historical_524cc8e_weightedConfidenceOnMergedFragments() {
        var rngState: UInt64 = 0x524CC8E
        func nextInt(_ range: ClosedRange<Int>) -> Int {
            rngState &+= 0x9E3779B97F4A7C15
            var z = rngState
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            let r = z ^ (z >> 31)
            return range.lowerBound + Int(r % UInt64(range.upperBound - range.lowerBound + 1))
        }
        for i in 0..<30 {
            let y = 0.50
            let lowConf = Float(nextInt(30...55)) / 100.0
            let highConf = Float(nextInt(85...99)) / 100.0
            let a = OCRTextObservation(
                text: "alpha\(i)",
                normalizedRect: CGRect(x: 0.10, y: y, width: 0.12, height: 0.03),
                tokens: [],
                confidence: lowConf
            )
            let b = OCRTextObservation(
                text: "beta\(i)",
                normalizedRect: CGRect(x: 0.23, y: y, width: 0.12, height: 0.03),
                tokens: [],
                confidence: highConf
            )
            let layout = TextLayoutAnalyzer.analyze(observations: [a, b])
            #expect(layout.blocks.count == 1)
            #expect(layout.columns.count == 1)
            #expect(layout.columns[0].observations.count == 1)
            let expected = (lowConf + highConf) * 0.5
            let actual = layout.columns[0].observations[0].confidence
            #expect(abs(actual - expected) < 0.05)
            #expect(actual < highConf - 0.05)
        }
    }
    // END_HISTORICAL_TEST:524cc8e

    // BEGIN_HISTORICAL_TEST:d0de98f
    @Test("d0de98f: TextLayoutAnalyzer preserves high-confidence single letters before CJK and lineCount conservation")
    func historical_d0de98f_singleLettersAndLineCountConservation() {
        let letters = ["X", "Y", "Z", "C", "A", "B"]
        let suffixes = ["坐标", "轴", "序", "语言", "方案", "版本"]
        for i in 0..<letters.count {
            let obs = [
                OCRTextObservation(text: letters[i], normalizedRect: CGRect(x: 0.10, y: 0.70, width: 0.025, height: 0.03), tokens: [], confidence: 0.96),
                OCRTextObservation(text: suffixes[i], normalizedRect: CGRect(x: 0.13, y: 0.70, width: 0.07, height: 0.03), tokens: [], confidence: 0.96),
                OCRTextObservation(text: "说明文字行", normalizedRect: CGRect(x: 0.10, y: 0.62, width: 0.18, height: 0.03), tokens: [], confidence: 0.95)
            ]
            let layout = TextLayoutAnalyzer.analyze(observations: obs)
            #expect(layout.orderedPlainText.contains("\(letters[i]) \(suffixes[i])"))
            #expect(layout.blocks.allSatisfy { $0.lineCount == $0.lineRects.count })
        }
    }
    // END_HISTORICAL_TEST:d0de98f

    // BEGIN_HISTORICAL_TEST:ee197df
    @Test("ee197df: TextLayoutAnalyzer detaches trailing badge counts and tightens icon-padded heights")
    func historical_ee197df_detachesBadgeCounts() {
        let obs = [
            OCRTextObservation(text: "Overview", normalizedRect: CGRect(x: 0.103, y: 0.060, width: 0.157, height: 0.030), tokens: [
                OCRTextToken(text: "Overview", normalizedRect: CGRect(x: 0.103, y: 0.060, width: 0.157, height: 0.030))
            ], confidence: 0.96),
            OCRTextObservation(text: "④ Browser", normalizedRect: CGRect(x: 0.106, y: 0.350, width: 0.209, height: 0.042), tokens: [
                OCRTextToken(text: "④", normalizedRect: CGRect(x: 0.106, y: 0.350, width: 0.038, height: 0.042)),
                OCRTextToken(text: "Browser", normalizedRect: CGRect(x: 0.155, y: 0.355, width: 0.160, height: 0.031))
            ], confidence: 0.96),
            OCRTextObservation(text: "Subagents 25", normalizedRect: CGRect(x: 0.100, y: 0.516, width: 0.243, height: 0.037), tokens: [
                OCRTextToken(text: "Subagents", normalizedRect: CGRect(x: 0.100, y: 0.516, width: 0.191, height: 0.037)),
                OCRTextToken(text: "25", normalizedRect: CGRect(x: 0.290, y: 0.518, width: 0.053, height: 0.035))
            ], confidence: 0.96),
            OCRTextObservation(text: "Side Issues", normalizedRect: CGRect(x: 0.100, y: 0.585, width: 0.190, height: 0.031), tokens: [
                OCRTextToken(text: "Side", normalizedRect: CGRect(x: 0.100, y: 0.585, width: 0.085, height: 0.031)),
                OCRTextToken(text: "Issues", normalizedRect: CGRect(x: 0.190, y: 0.585, width: 0.100, height: 0.031))
            ], confidence: 0.96),
            OCRTextObservation(text: "1", normalizedRect: CGRect(x: 0.315, y: 0.587, width: 0.025, height: 0.028), tokens: [
                OCRTextToken(text: "1", normalizedRect: CGRect(x: 0.315, y: 0.587, width: 0.025, height: 0.028))
            ], confidence: 0.96),
            OCRTextObservation(text: "Background Tasks50", normalizedRect: CGRect(x: 0.097, y: 0.655, width: 0.368, height: 0.039), tokens: [
                OCRTextToken(text: "Background", normalizedRect: CGRect(x: 0.097, y: 0.655, width: 0.180, height: 0.039)),
                OCRTextToken(text: "Tasks", normalizedRect: CGRect(x: 0.285, y: 0.655, width: 0.095, height: 0.039)),
                OCRTextToken(text: "50", normalizedRect: CGRect(x: 0.380, y: 0.655, width: 0.085, height: 0.039))
            ], confidence: 0.92)
        ]
        let layout = TextLayoutAnalyzer.analyze(observations: obs)
        let texts = layout.blocks.map(\.sourceText)
        #expect(texts.contains("Subagents"))
        #expect(!texts.contains("Subagents 25"))
        #expect(texts.contains("Side Issues"))
        #expect(!texts.contains("Side Issues 1"))
        #expect(!texts.contains("Background Tasks50"))
        let browserBlock = layout.blocks.first { $0.sourceText == "Browser" }
        #expect(browserBlock != nil)
        #expect((browserBlock?.normalizedRect.height ?? 1.0) <= 0.033)
        #expect(browserBlock?.role == .body)
    }
    // END_HISTORICAL_TEST:ee197df
}
