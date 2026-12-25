import Foundation
import Testing
@testable import TranslationKit
import os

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

private struct Gate2TransSplitMix64 {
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

    mutating func pick<T>(_ items: [T]) -> T {
        items[nextInt(in: 0...(items.count - 1))]
    }
}

@Suite(.serialized)
struct TranslationDirectionRegressionTests {
    @Test
    func singleAndPairedHanIconArtifactsBeforeShortEnglishLabelsSelectEnglishToChinese() {
        let englishLabelsWithIconNoise = [
            "口 OK",
            "一 Go",
            "十 UI",
            "口 OK\n一 Go\n十 Up",
            "口 OK\n一 Go\n十 Run\n日 New\n工 Tab",
            "口口 File",
            "口口 Settings"
        ]

        for sample in englishLabelsWithIconNoise {
            let pair = TranslationDirection.automatic.languages(for: sample)
            #expect(
                pair.source == Locale.Language(identifier: "en-US"),
                "Expected en-US source for \(sample.debugDescription), got \(pair.source.minimalIdentifier)"
            )
            #expect(pair.target == Locale.Language(identifier: "zh-Hans"))
        }
    }

    @Test
    func chineseProseWithLongSwiftIdentifiersOrURLsSelectsChineseToEnglish() {
        let chineseTechnicalLines = [
            "请检查 https://developer.apple.com/documentation/screencapturekit/scstreamconfiguration",
            "请打开 SettingsViewController.updateNavigationBarAppearanceIfNeeded()",
            "请参考 https://github.com/haixinhu/AirCap/blob/main/Sources/TranslationKit/TranslationService.swift",
            "点击 Cancel / Confirm / Continue / Dismiss / Settings / Preferences"
        ]

        for sample in chineseTechnicalLines {
            let pair = TranslationDirection.automatic.languages(for: sample)
            #expect(
                pair.source == Locale.Language(identifier: "zh-Hans"),
                "Expected zh-Hans source for \(sample.debugDescription), got \(pair.source.minimalIdentifier)"
            )
            #expect(pair.target == Locale.Language(identifier: "en-US"))
        }
    }

    @Test
    func property_gate2IconNoiseVsChineseTechnicalPayloadsDirectionInvariant() {
        var rng = Gate2TransSplitMix64(seed: 0x6A7E_0201)
        let artifacts = ["口", "一", "十", "口口"]
        let shortLabels = ["OK", "Go", "UI", "File", "Settings"]

        let instructions = [
            "请检查",
            "请打开",
            "请参考",
            "点击",
            "请确认配置",
            "同步更新"
        ]
        let urlHosts = [
            "developer.apple.com",
            "github.com",
            "docs.swift.org"
        ]
        let urlSegments = [
            "documentation",
            "screencapturekit",
            "scstreamconfiguration",
            "translationkit",
            "annotationrenderer",
            "TranslationService.swift",
            "releases",
            "overview"
        ]
        let swiftTypes = [
            "SettingsViewController",
            "TranslationService",
            "AnnotationRenderer",
            "TextLayoutAnalyzer",
            "EditorStore"
        ]
        let swiftMembers = [
            "updateNavigationBarAppearanceIfNeeded()",
            "renderHighlightMask(for:)",
            "clusterParagraphBlocks(from:)",
            "applyLiveColor()",
            "shared.clearCache()"
        ]
        let uiButtons = [
            "Cancel",
            "Confirm",
            "Continue",
            "Dismiss",
            "Settings",
            "Preferences",
            "Export",
            "Apply"
        ]

        for trial in 0..<200 {
            // (a) Single/paired Han icon artifacts before short English UI labels -> en-US -> zh-Hans
            let lineCount = rng.nextInt(in: 1...4)
            var enLines: [String] = []
            for _ in 0..<lineCount {
                let artifact = rng.pick(artifacts)
                let label = rng.pick(shortLabels)
                enLines.append("\(artifact) \(label)")
            }
            let enDoc = enLines.joined(separator: "\n")
            let enPair = TranslationDirection.automatic.languages(for: enDoc)
            #expect(
                enPair.source == Locale.Language(identifier: "en-US"),
                "Trial \(trial) expected en-US for \(enDoc.debugDescription), got \(enPair.source.minimalIdentifier)"
            )
            #expect(enPair.target == Locale.Language(identifier: "zh-Hans"))

            // (b) Chinese instructions paired with randomized long URLs, dotted Swift identifiers, and slash-separated buttons -> zh-Hans -> en-US
            let instruction = rng.pick(instructions)
            let payloadKind = trial % 3
            let payload: String
            switch payloadKind {
            case 0:
                let segCount = rng.nextInt(in: 3...5)
                var pathParts: [String] = []
                for _ in 0..<segCount {
                    pathParts.append(rng.pick(urlSegments))
                }
                payload = "https://\(rng.pick(urlHosts))/\(pathParts.joined(separator: "/"))"
            case 1:
                payload = "\(rng.pick(swiftTypes)).\(rng.pick(swiftMembers))"
            default:
                let btnCount = rng.nextInt(in: 3...6)
                var pickedButtons: [String] = []
                for _ in 0..<btnCount {
                    pickedButtons.append(rng.pick(uiButtons))
                }
                payload = pickedButtons.joined(separator: " / ")
            }
            let zhDoc = "\(instruction) \(payload)"
            let zhPair = TranslationDirection.automatic.languages(for: zhDoc)
            #expect(
                zhPair.source == Locale.Language(identifier: "zh-Hans"),
                "Trial \(trial) expected zh-Hans for \(zhDoc.debugDescription), got \(zhPair.source.minimalIdentifier)"
            )
            #expect(zhPair.target == Locale.Language(identifier: "en-US"))
        }
    }
}
