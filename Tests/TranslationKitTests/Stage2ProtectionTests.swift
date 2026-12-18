import Foundation
import Testing
@testable import TranslationKit

@Test
func fullyProtectedBlocksConserveEveryCharacter() async throws {
    let inputs = [
        "https://example.com/a/b",
        "Artifacts.swift",
        "RenderLayerMask",
        "--disable-sandbox",
        "README.md",
        "v2.4.1"
    ]
    let result = try await TranslationService.translateBlocks(inputs, direction: .englishToChinese)
    #expect(result.translatedTexts == inputs)
}
