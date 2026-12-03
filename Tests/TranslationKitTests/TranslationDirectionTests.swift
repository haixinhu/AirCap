import Foundation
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
    do {
        _ = try await TranslationService.translate("  \n ", direction: .automatic)
        Issue.record("空文本没有被拒绝")
    } catch TranslationServiceError.emptyText {
    } catch {
        Issue.record("返回了非预期错误：\(error)")
    }
}
