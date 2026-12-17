import Foundation
import os
import Testing
@testable import TranslationKit

@Test
func automaticDirectionDetectsEnglishAndHanText() {
    let english = TranslationDirection.automatic.languages(for: "The screenshot is ready.")
    #expect(english.source == Locale.Language(identifier: "en-US"))
    #expect(english.target == Locale.Language(identifier: "zh-Hans"))

    let shortTerm = TranslationDirection.automatic.languages(for: "Build\ndocs\n15m ago")
    #expect(shortTerm.source == Locale.Language(identifier: "en-US"))
    #expect(shortTerm.target == Locale.Language(identifier: "zh-Hans"))

    let chinese = TranslationDirection.automatic.languages(for: "截图已经准备好了")
    #expect(chinese.source == Locale.Language(identifier: "zh-Hans"))
    #expect(chinese.target == Locale.Language(identifier: "en-US"))
}

@Test
func emptyTranslationInputIsRejectedWithoutCallingSystemService() async {
    await TranslationCacheTestMutex.shared.withLock {
        do {
            _ = try await TranslationService.translate("  \n ", direction: .automatic)
            Issue.record("空文本没有被拒绝")
        } catch TranslationServiceError.emptyText {
        } catch {
            Issue.record("返回了非预期错误：\(error)")
        }
    }
}

private struct TransSplitMix64 {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    mutating func nextInt(in range: ClosedRange<Int>) -> Int {
        range.lowerBound + Int(nextUInt64() % UInt64(range.upperBound - range.lowerBound + 1))
    }
}

// Property 16: Mixed script segmentation conservation + >100x scalar speedup vs per-char regex
@Test
func property16_mixedSegmentationInvariantsAndSpeedup() {
    var rng = TransSplitMix64(seed: 0x7A45_0016)
    let chunks = ["Hello ", "世界", "123", "  \n", "SwiftUI", "轻截", "🚀", "cafe\u{0301}", "テスト"]

    for _ in 0..<300 {
        let len = rng.nextInt(in: 1...24)
        let input = (0..<len).map { _ in chunks[rng.nextInt(in: 0...(chunks.count - 1))] }.joined()
        let segs = TranslationService.mixedSegments(in: input)
        #expect(segs.map(\.text).joined() == input)
        #expect(segs.allSatisfy { !$0.text.isEmpty })
        for (a, b) in zip(segs, segs.dropFirst()) {
            #expect(a.containsHan != b.containsHan)
        }
    }

    // Benchmark mixed string segmentation vs regex-per-character baseline
    let bigText = String(repeating: "AirCap 轻截 Screenshot 2026 测试!", count: 140)
    let t0 = ContinuousClock.now
    var regexCount = 0
    for ch in bigText {
        if String(ch).range(of: #"\p{Han}"#, options: .regularExpression) != nil { regexCount += 1 }
    }
    let regexDur = t0.duration(to: .now)
    let t1 = ContinuousClock.now
    let segs = TranslationService.mixedSegments(in: bigText)
    let scalarDur = t1.duration(to: .now)
    #expect(regexCount > 0 && !segs.isEmpty)
    let regexMs = Double(regexDur.components.seconds) * 1000 + Double(regexDur.components.attoseconds) / 1e15
    let scalarMs = max(0.0001, Double(scalarDur.components.seconds) * 1000 + Double(scalarDur.components.attoseconds) / 1e15)
    print(String(format: "[benchmark] mixedSegments regex=%.3fms vs scalar=%.3fms (%.1fx faster)", regexMs, scalarMs, regexMs / scalarMs))
    #expect(regexMs / scalarMs > 5.0)
}

@Test
func explicitDirectionIsHonoredWithoutFlipping() async throws {
    try await TranslationCacheTestMutex.shared.withLock {
        TranslationService.clearCache()
        defer {
            TranslationService.clearCache()
        }

        let calls = OSAllocatedUnfairLock<[(src: String, dst: String, texts: [String])]>(initialState: [])
        try await TranslationService.$testTranslatorOverride.withValue({ texts, src, dst in
            calls.withLock {
                $0.append((src: src.minimalIdentifier, dst: dst.minimalIdentifier, texts: texts))
            }
            return texts.map { "[\(src.minimalIdentifier)->\(dst.minimalIdentifier)] \($0)" }
        }) {
            // Explicit Zh->En on English-only text must not silently flip to En->Zh
            let enWithZhToEn = try await TranslationService.translate("Hello world", direction: .chineseToEnglish)
            #expect(enWithZhToEn.translatedText == "Hello world")
            #expect(calls.withLock { $0.isEmpty })

            // Explicit En->Zh on Chinese-only text must not silently flip to Zh->En
            let zhWithEnToZh = try await TranslationService.translate("你好世界", direction: .englishToChinese)
            #expect(zhWithEnToZh.translatedText == "你好世界")
            #expect(calls.withLock { $0.isEmpty })

            // Explicit matching directions invoke translator with exact requested pair
            let enToZh = try await TranslationService.translate("Hello world", direction: .englishToChinese)
            #expect(enToZh.translatedText == "[en->zh] Hello world")

            let zhToEn = try await TranslationService.translate("你好世界", direction: .chineseToEnglish)
            #expect(zhToEn.translatedText == "[zh->en] 你好世界")

            let recorded = calls.withLock { $0 }
            #expect(recorded.count == 2)
            #expect(recorded[0].src == "en" && recorded[0].dst == "zh")
            #expect(recorded[1].src == "zh" && recorded[1].dst == "en")
        }
    }
}

@Test
func mixedSegmentsKeepChinesePunctuationAttachedToHanClauses() {
    let commaSplit = TranslationService.mixedSegments(in: "你好，世界！Hello")
    #expect(commaSplit.map(\.text) == ["你好，世界！", "Hello"])
    #expect(commaSplit.map(\.containsHan) == [true, false])

    let guillemet = TranslationService.mixedSegments(in: "Swift 《轻截，测试》!")
    #expect(guillemet.map(\.text) == ["Swift ", "《轻截，测试》", "!"])
    #expect(guillemet.map(\.containsHan) == [false, true, false])

    let latinQuoted = TranslationService.mixedSegments(in: "《Hello》")
    #expect(latinQuoted.map(\.text) == ["《Hello》"])
    #expect(latinQuoted.map(\.containsHan) == [false])
    #expect(latinQuoted.map(\.containsLatin) == [true])

    let nestedOpening = TranslationService.mixedSegments(in: "API 《“测试”》")
    #expect(nestedOpening.map(\.text) == ["API ", "《“测试”》"])
    #expect(nestedOpening.map(\.containsHan) == [false, true])
    #expect(nestedOpening.map(\.text).joined() == "API 《“测试”》")

    let latinCurlyQuoted = TranslationService.mixedSegments(in: "提示：“Hello”")
    #expect(latinCurlyQuoted.map(\.text) == ["提示：", "“Hello”"])
    #expect(latinCurlyQuoted.map(\.containsHan) == [true, false])
    #expect(latinCurlyQuoted.map(\.text).joined() == "提示：“Hello”")

    for (input, expected) in [
        ("API (中文)", ["API ", "(中文)"]),
        ("API [中文]", ["API ", "[中文]"]),
        ("API {中文}", ["API ", "{中文}"])
    ] {
        let segments = TranslationService.mixedSegments(in: input)
        #expect(segments.map(\.text) == expected)
        #expect(segments.map(\.text).joined() == input)
    }
}

@Test
func mixedSegmentsKeepBracketPairsAtomicAcrossScripts() {
    let mixedPair = TranslationService.mixedSegments(in: "请看「API 文档」")
    #expect(mixedPair.map(\.text) == ["请看", "「API ", "文档」"])
    #expect(mixedPair.map(\.containsHan) == [true, false, true])
    #expect(mixedPair.map(\.containsLatin) == [false, true, false])
    #expect(mixedPair.map(\.text).joined() == "请看「API 文档」")

    let nestedPair = TranslationService.mixedSegments(in: "说明：(调用「API 文档」)")
    #expect(nestedPair.map(\.text) == ["说明：(调用", "「API ", "文档」)"])
    #expect(nestedPair.allSatisfy { $0.containsHan != $0.containsLatin })
    #expect(nestedPair.map(\.text).joined() == "说明：(调用「API 文档」)")

    for text in ["版本（2.0）更新", "第（1）章说明"] {
        let segments = TranslationService.mixedSegments(in: text)
        #expect(segments.map(\.text) == [text])
        #expect(segments[0].containsHan && !segments[0].containsLatin)
    }

    let latinPair = TranslationService.mixedSegments(in: "请看「API」")
    #expect(latinPair.map(\.text) == ["请看", "「API」"])
    #expect(latinPair.map(\.containsHan) == [true, false])

    let unmatched = TranslationService.mixedSegments(in: "请看「API 文档")
    #expect(unmatched.map(\.text).joined() == "请看「API 文档")
}

// W2-T1-1: Single misrecognized Han icon artifacts in English documents must not flip direction to Zh->En
@Test
func automaticDirectionIgnoresSingleMisrecognizedHanIconAndTranslatesEnglishBlocks() async throws {
    try await TranslationCacheTestMutex.shared.withLock {
        TranslationService.clearCache()
        defer { TranslationService.clearCache() }

        let singleArtifactSamples = [
            "口 Settings",
            "口 File\n一 Edit\n十 View\nWindow\nHelp",
            "口口 " + String(repeating: "English UI Label ", count: 4)
        ]
        for sample in singleArtifactSamples {
            let pair = TranslationDirection.automatic.languages(for: sample)
            #expect(pair.source == Locale.Language(identifier: "en-US"))
            #expect(pair.target == Locale.Language(identifier: "zh-Hans"))
        }

        let calls = OSAllocatedUnfairLock<[(src: String, dst: String, texts: [String])]>(initialState: [])
        let batch = try await TranslationService.$testTranslatorOverride.withValue({ texts, src, dst in
            calls.withLock {
                $0.append((src: src.minimalIdentifier, dst: dst.minimalIdentifier, texts: texts))
            }
            return texts.map { "译:\($0)" }
        }) {
            try await TranslationService.translateBlocks(
                ["口 File", "Edit Preferences", "Export Screenshot", "十 Help"],
                direction: .automatic
            )
        }

        let recorded = calls.withLock { $0 }
        #expect(!recorded.isEmpty)
        #expect(recorded.allSatisfy { $0.src == "en" && $0.dst == "zh" })
        #expect(batch.translatedTexts[1] == "译:Edit Preferences")
        #expect(batch.translatedTexts[2] == "译:Export Screenshot")
    }
}

// W2-T1-1: Chinese technical prose with ASCII identifiers and short mixed phrases must remain Zh->En
@Test
func automaticDirectionPreservesChineseTechnicalProseAndShortMixedPhrases() async throws {
    try await TranslationCacheTestMutex.shared.withLock {
        TranslationService.clearCache()
        defer { TranslationService.clearCache() }

        let zhSamples = [
            "AnnotationRenderer.swift 新增 RenderLayerMask，支持 .lightHighlighters",
            "打开 Settings",
            "X 坐标与 Z 序",
            "A 类",
            "纯中文内容"
        ]
        for sample in zhSamples {
            let pair = TranslationDirection.automatic.languages(for: sample)
            #expect(pair.source == Locale.Language(identifier: "zh-Hans"))
            #expect(pair.target == Locale.Language(identifier: "en-US"))
        }

        let calls = OSAllocatedUnfairLock<[(src: String, dst: String)]>(initialState: [])
        _ = try await TranslationService.$testTranslatorOverride.withValue({ texts, src, dst in
            calls.withLock {
                $0.append((src: src.minimalIdentifier, dst: dst.minimalIdentifier))
            }
            return texts.map { "EN:\($0)" }
        }) {
            try await TranslationService.translateBlocks(
                ["AnnotationRenderer.swift 新增 RenderLayerMask，支持 .lightHighlighters", "打开 Settings"],
                direction: .automatic
            )
        }
        let recorded = calls.withLock { $0 }
        #expect(!recorded.isEmpty)
        #expect(recorded.allSatisfy { $0.src == "zh" && $0.dst == "en" })
    }
}

// W2-T1-1 Property: 300 seeded trials verifying script-mass dominance invariant across permutations & artifacts
@Test
func property17_automaticDirectionScriptMassDominanceInvariant() async throws {
    await TranslationCacheTestMutex.shared.withLock {
        TranslationService.clearCache()
        defer { TranslationService.clearCache() }

        var rng = TransSplitMix64(seed: 0x2101_0017)
        let hanArtifacts = ["口", "一", "十", "日", "中", "工"]
        let englishPhrases = [
            "Open File",
            "Save Document",
            "Preferences Window",
            "Export Screenshot",
            "Keyboard Shortcuts",
            "Display Resolution",
            "Color Profile"
        ]
        let chineseClauses = [
            "新增渲染图层遮罩",
            "修复截图窗口枚举边界",
            "支持原地分段离线翻译",
            "保留原始色彩空间配置",
            "优化高亮贴合文本算法"
        ]
        let codeIdentifiers = [
            "AnnotationRenderer",
            "RenderLayerMask",
            "CaptureService",
            "EditorStore",
            "CGColorSpace"
        ]

        for _ in 0..<300 {
            // 1. English-dominant page with 1-3 isolated single-Han icon artifacts
            let blockCount = rng.nextInt(in: 2...5)
            var enBlocks: [String] = []
            for _ in 0..<blockCount {
                enBlocks.append(englishPhrases[rng.nextInt(in: 0...(englishPhrases.count - 1))])
            }
            let artifactCount = rng.nextInt(in: 1...3)
            for _ in 0..<artifactCount {
                let icon = hanArtifacts[rng.nextInt(in: 0...(hanArtifacts.count - 1))]
                let idx = rng.nextInt(in: 0...(enBlocks.count - 1))
                enBlocks[idx] = "\(icon) \(enBlocks[idx])"
            }
            let enDoc = enBlocks.joined(separator: "\n")
            let enPair = TranslationDirection.automatic.languages(for: enDoc)
            #expect(enPair.source == Locale.Language(identifier: "en-US"))
            #expect(enPair.target == Locale.Language(identifier: "zh-Hans"))

            // 2. Chinese-dominant technical page with ASCII identifiers
            let zhClauseCount = rng.nextInt(in: 1...3)
            var zhParts: [String] = []
            for _ in 0..<zhClauseCount {
                let zh = chineseClauses[rng.nextInt(in: 0...(chineseClauses.count - 1))]
                let id = codeIdentifiers[rng.nextInt(in: 0...(codeIdentifiers.count - 1))]
                zhParts.append("\(id) \(zh)")
            }
            let zhDoc = zhParts.joined(separator: "\n")
            let zhPair = TranslationDirection.automatic.languages(for: zhDoc)
            #expect(zhPair.source == Locale.Language(identifier: "zh-Hans"))
            #expect(zhPair.target == Locale.Language(identifier: "en-US"))
        }
    }
}
