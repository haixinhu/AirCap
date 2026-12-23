import CoreFoundationKit
import Foundation
import Testing
@testable import TranslationKit

@Suite("HistoricalBugPropertyTests.TranslationKit")
struct TranslationHistoricalBugPropertyTests {
    // BEGIN_HISTORICAL_TEST:3d6942a
    @Test("3d6942a: automatic direction chooses en-US->zh-Hans for English prose with stray single Han")
    func historical_3d6942a_directionPrefersDominantProseScript() {
        let strayHan = ["的", "一", "中", "文", "图", "帧"]
        let englishTemplates = [
            "Open the settings window and configure automatic screenshot capture for ",
            "Build succeeded without warnings while checking render pipeline latency on ",
            "Run swift test across all packages to verify strict concurrency safety in ",
            "Disable legacy fallback behavior when exporting lossless images with tag ",
            "Check display scale consistency between primary and external monitors for "
        ]
        for i in 0..<30 {
            let text = englishTemplates[i % englishTemplates.count] + strayHan[i % strayHan.count]
            let pair = TranslationDirection.automatic.languages(for: text)
            #expect(pair.source.languageCode?.identifier == "en")
            #expect(pair.target.languageCode?.identifier == "zh")
        }
        for i in 0..<10 {
            let zh = "这是一个包含足够多中文字符的完整界面说明句子第\(i)条用于测试自动方向识别。"
            let pair = TranslationDirection.automatic.languages(for: zh)
            #expect(pair.source.languageCode?.identifier == "zh")
            #expect(pair.target.languageCode?.identifier == "en")
        }
    }
    // END_HISTORICAL_TEST:3d6942a

    // BEGIN_HISTORICAL_TEST:a246581
    @Test("a246581: protectedSpans protects backtick/CJK-adjacent code and flags while excluding U.S.A")
    func historical_a246581_protectedSpansMixedScriptCode() {
        let codeTokens = ["CaptureStore.shared", "AnnotationRenderer.swift", "--disable-sandbox", "iOS", "gRPC"]
        for i in 0..<30 {
            let token = codeTokens[i % codeTokens.count]
            let backtickText = "请检查 `\(token)` 是否正常工作"
            let extractedBacktick = TranslationTerminology.protectedSpans(in: backtickText).map { String(backtickText[$0]) }
            #expect(extractedBacktick.contains(token))

            let cjkText = "已启用\(token)选项"
            let extractedCJK = TranslationTerminology.protectedSpans(in: cjkText).map { String(cjkText[$0]) }
            #expect(extractedCJK.contains(token))

            let abbrText = "Shipped across U.S.A region \(i)"
            let extractedAbbr = TranslationTerminology.protectedSpans(in: abbrText).map { String(abbrText[$0]) }
            #expect(!extractedAbbr.contains("U.S.A"))
        }
    }
    // END_HISTORICAL_TEST:a246581
}
