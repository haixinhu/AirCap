import Foundation
import Testing
@testable import TranslationKit

private struct QualitySplitMix64 {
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

@Suite("TranslationQualityAndTerminology")
struct TranslationQualityTests {
    @Test
    func domainDetectorDistinguishesSoftwareUIFromGeneralProse() {
        let ideSidebar = [
            "Overview",
            "Review",
            "Files",
            "Terminal",
            "Browser",
            "Plugins",
            "Subagents",
            "Background Tasks",
            "Artifacts",
            "Walkthrough",
            "Implementation Plan",
            "Learning Proposal"
        ]
        #expect(TranslationTerminology.detectDomain(blocks: ideSidebar) == .softwareUI)

        let codeDoc = [
            "Use AnnotationRenderer.swift to configure RenderLayerMask",
            "Run swift test --disable-sandbox in Terminal"
        ]
        #expect(TranslationTerminology.detectDomain(blocks: codeDoc) == .softwareUI)

        let airportProse = [
            "The international flight departs from Terminal 3 at Heathrow Airport.",
            "Passengers are advised to arrive two hours before boarding closes.",
            "Luggage carts are available near the main entrance hall."
        ]
        #expect(TranslationTerminology.detectDomain(blocks: airportProse) == .generalProse)
    }

    @Test
    func glossaryProducesIdiomaticSoftwareAndMacOSChineseTranslations() {
        let expectedPairs: [(String, String)] = [
            ("Overview", "概览"),
            ("Review", "审查"),
            ("Files", "文件"),
            ("Terminal", "终端"),
            ("Browser", "浏览器"),
            ("Plugins", "插件"),
            ("Subagents", "子代理"),
            ("Side Issues", "衍生问题"),
            ("Background Tasks", "后台任务"),
            ("Artifacts", "产物"),
            ("Walkthrough", "操作指南"),
            ("Implementation Plan", "实施计划"),
            ("Learning Proposal", "学习提案"),
            ("Build", "构建"),
            ("Commit", "提交"),
            ("Branch", "分支"),
            ("Stage", "暂存"),
            ("Push", "推送"),
            ("Pull", "拉取"),
            ("Run", "运行"),
            ("Debug", "调试"),
            ("Memory", "内存"),
            ("Watch", "监视"),
            ("Logs", "日志"),
            ("Console", "控制台"),
            ("Explorer", "资源管理器"),
            ("Playground", "演练场"),
            ("Preferences", "偏好设置"),
            ("Settings", "设置")
        ]

        for (source, expected) in expectedPairs {
            let resolved = TranslationTerminology.resolveGlossary(
                text: source,
                targetIsChinese: true,
                domain: .softwareUI
            )
            #expect(resolved == expected, "Expected \(source) -> \(expected), got \(String(describing: resolved))")
        }

        // Preserves leading bullets and trailing ellipses/colons
        #expect(
            TranslationTerminology.resolveGlossary(text: "• Terminal", targetIsChinese: true, domain: .softwareUI)
                == "• 终端"
        )
        #expect(
            TranslationTerminology.resolveGlossary(text: "Settings...", targetIsChinese: true, domain: .softwareUI)
                == "设置…"
        )
        #expect(
            TranslationTerminology.resolveGlossary(text: "Overview:", targetIsChinese: true, domain: .softwareUI)
                == "概览："
        )

        // Ambiguous software terms do NOT override general non-technical prose context
        #expect(
            TranslationTerminology.resolveGlossary(text: "Terminal", targetIsChinese: true, domain: .generalProse)
                == nil
        )
        #expect(
            TranslationTerminology.resolveGlossary(text: "Branch", targetIsChinese: true, domain: .generalProse)
                == nil
        )
    }

    @Test
    func protectedSpansDetectsURLsFilenamesIdentifiersFlagsAndShortcutsWithoutOverlap() {
        let sentence = "Check https://github.com/haixinhu/AirCap and AnnotationRenderer.swift with RenderLayerMask, .lightHighlighters, --disable-sandbox, #3F3F47, v2.4.1, ⌃⌥⌘T."
        let spans = TranslationTerminology.protectedSpans(in: sentence)
        let extracted = spans.map { String(sentence[$0]) }

        #expect(extracted.contains("https://github.com/haixinhu/AirCap"))
        #expect(extracted.contains("AnnotationRenderer.swift"))
        #expect(extracted.contains("RenderLayerMask"))
        #expect(extracted.contains(".lightHighlighters"))
        #expect(extracted.contains("--disable-sandbox"))
        #expect(extracted.contains("#3F3F47"))
        #expect(extracted.contains("v2.4.1"))
        #expect(extracted.contains("⌃⌥⌘T"))

        // Plain English words must NOT be marked as protected code spans
        #expect(!extracted.contains("Check"))
        #expect(!extracted.contains("and"))
        #expect(!extracted.contains("with"))

        for (lhs, rhs) in zip(spans, spans.dropFirst()) {
            #expect(lhs.upperBound <= rhs.lowerBound)
        }
    }

    @Test
    func postProcessorStripsSpuriousPunctuationAndRepairsLiteralNMTMistakes() {
        #expect(
            TranslationTerminology.postProcess(
                translated: "工件；",
                source: "Artifacts",
                targetIsChinese: true,
                domain: .softwareUI
            ) == "产物"
        )
        #expect(
            TranslationTerminology.postProcess(
                translated: "操作指南。",
                source: "Walkthrough",
                targetIsChinese: true,
                domain: .softwareUI
            ) == "操作指南"
        )
        #expect(
            TranslationTerminology.postProcess(
                translated: "正在运行背景任务。",
                source: "Running background tasks.",
                targetIsChinese: true,
                domain: .softwareUI
            ) == "正在运行后台任务。"
        )
        #expect(
            TranslationTerminology.postProcess(
                translated: "打开终点站查看原木",
                source: "Open Terminal to inspect logs",
                targetIsChinese: true,
                domain: .softwareUI
            ) == "打开终端查看日志"
        )
        #expect(
            TranslationTerminology.postProcess(
                translated: "人工制品已生成",
                source: "Artifacts generated",
                targetIsChinese: true,
                domain: .softwareUI
            ) == "产物已生成"
        )
        // Must NOT rewrite "终点站" in non-software general prose
        #expect(
            TranslationTerminology.postProcess(
                translated: "航班从终点站出发。",
                source: "The flight departs from the terminal.",
                targetIsChinese: true,
                domain: .generalProse
            ) == "航班从终点站出发。"
        )
    }

    @Test
    func property_protectedSpansAreSortedNonOverlappingAndNeverCrash() {
        var rng = QualitySplitMix64(seed: 0x7A91_0042)
        let pieces = [
            "Open ",
            "AnnotationRenderer.swift ",
            "https://apple.com/macos ",
            "RenderLayerMask ",
            ".lightHighlighters ",
            "--disable-sandbox ",
            "#3F3F47 ",
            "v27.3.1 ",
            "⌃⌥⌘T ",
            "请检查 ",
            "渲染效果，",
            "hello world ",
            "snake_case_id ",
            "🚀 "
        ]

        for _ in 0..<250 {
            let count = rng.nextInt(in: 1...12)
            let input = (0..<count).map { _ in rng.pick(pieces) }.joined()
            let spans = TranslationTerminology.protectedSpans(in: input)
            for span in spans {
                #expect(span.lowerBound < span.upperBound)
                #expect(span.lowerBound >= input.startIndex)
                #expect(span.upperBound <= input.endIndex)
            }
            for (a, b) in zip(spans, spans.dropFirst()) {
                #expect(a.upperBound <= b.lowerBound)
            }
        }
    }

    @Test
    func translationServiceTimesOutCleanlyWhenBackendHangs() async throws {
        TranslationService.clearCache()
        defer { TranslationService.clearCache() }

        do {
            _ = try await TranslationService.$translationTimeoutOverride.withValue(.milliseconds(80)) {
                try await TranslationService.$testTranslatorOverride.withValue({ _, _, _ in
                    try await Task.sleep(for: .seconds(5))
                    return ["never"]
                }) {
                    try await TranslationService.translateBlocks(["Hello world"], direction: .englishToChinese)
                }
            }
            Issue.record("Expected TranslationServiceError.timedOut when translation backend hangs")
        } catch let error as TranslationServiceError {
            if case .timedOut = error {
                #expect(error.errorDescription?.contains("超时") == true)
            } else {
                Issue.record("Expected .timedOut, got \(error)")
            }
        }
    }

    @Test
    func translationServiceTimeoutUnblocksImmediatelyOnNonCancellableXPCHang() async throws {
        let leaked = UncheckedContinuationBox()
        defer { leaked.release() }

        let clock = ContinuousClock()
        let start = clock.now
        do {
            _ = try await TranslationService.withTranslationTimeout(.milliseconds(70)) {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
                    leaked.store(cont)
                }
            }
            Issue.record("Expected TranslationServiceError.timedOut on non-cancellable hang")
        } catch let error as TranslationServiceError {
            if case .timedOut = error {
                let elapsed = start.duration(to: clock.now)
                #expect(elapsed < .seconds(2))
            } else {
                Issue.record("Expected .timedOut, got \(error)")
            }
        }
    }

    @Test
    func transientXPCDetectionUnwrapsNestedUnderlyingCocoaErrors() {
        let innerXPC = NSError(domain: NSCocoaErrorDomain, code: 4097, userInfo: nil)
        let wrapped = NSError(
            domain: "com.apple.Translation.Error",
            code: 12,
            userInfo: [NSUnderlyingErrorKey: innerXPC]
        )
        #expect(TranslationService.isTransientXPCInterruption(wrapped))

        let nonTransient = NSError(
            domain: "com.apple.Translation.Error",
            code: 99,
            userInfo: [NSLocalizedDescriptionKey: "Language pack missing"]
        )
        #expect(!TranslationService.isTransientXPCInterruption(nonTransient))
    }

    @Test
    func protectedSpansAndDomainDetectionHandleBackticksCJKAdjacencyShortBrandsAndAbbreviations() async throws {
        // Backticks, CJK-adjacent tokens, and short brand identifiers
        let backtickSentence = "Modify `AnnotationRenderer.swift` for iOS and gRPC support."
        let backtickExtracted = TranslationTerminology.protectedSpans(in: backtickSentence).map { String(backtickSentence[$0]) }
        #expect(backtickExtracted.contains("AnnotationRenderer.swift"))
        #expect(backtickExtracted.contains("iOS"))
        #expect(backtickExtracted.contains("gRPC"))

        let cjkAdjacent = "修改CaptureStore.shared并运行--disable-sandbox后按⌘C完成"
        let cjkExtracted = TranslationTerminology.protectedSpans(in: cjkAdjacent).map { String(cjkAdjacent[$0]) }
        #expect(cjkExtracted.contains("CaptureStore.shared"))
        #expect(cjkExtracted.contains("--disable-sandbox"))
        #expect(cjkExtracted.contains("⌘C"))

        // Single-letter abbreviations like U.S.A. must NOT be protected as code identifiers
        let usaSentence = "Manufactured in the U.S.A. for everyday use."
        let usaExtracted = TranslationTerminology.protectedSpans(in: usaSentence).map { String(usaSentence[$0]) }
        #expect(!usaExtracted.contains("U.S.A"))

        // Generic consumer URLs / YouTube / iPhone prose must NOT flip domain to .softwareUI
        let consumerProse = [
            "Watch our vacation vlog on YouTube at https://example.com/vlog",
            "Shot entirely on iPhone during our trip to Kyoto."
        ]
        #expect(TranslationTerminology.detectDomain(blocks: consumerProse) == .generalProse)

        // wordBoundaryContains finds later whole-word match even after a non-boundary prefix match
        let reviewDoc = ["unreviewable code review checklist"]
        #expect(TranslationTerminology.detectDomain(blocks: reviewDoc) == .softwareUI)

        // Mixed-language translation with terminology enabled preserves embedded code identifiers verbatim
        try await TranslationCacheTestMutex.shared.withLock {
            TranslationService.clearCache()
            defer { TranslationService.clearCache() }

            let result = try await TranslationService.$enableTerminologyWithTestOverride.withValue(true) {
                try await TranslationService.$testTranslatorOverride.withValue({ texts, _, _ in
                    texts.map { "译:\($0)" }
                }) {
                    try await TranslationService.translateBlocks(
                        ["Overview", "已启用 CaptureStore.shared"],
                        direction: .englishToChinese
                    )
                }
            }
            #expect(result.translatedTexts[0] == "概览")
            #expect(result.translatedTexts[1] == "已启用 CaptureStore.shared")
        }
    }
}

private final class UncheckedContinuationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<String, Error>?

    func store(_ cont: CheckedContinuation<String, Error>) {
        lock.lock()
        continuation = cont
        lock.unlock()
    }

    func release() {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(throwing: CancellationError())
    }
}
