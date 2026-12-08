import Foundation
import os
import Testing
@testable import TranslationKit

@Suite(.serialized)
struct TranslationCacheBarrierTests {
    @Test
    func clearCacheMidFlightPreventsStaleTranslationWriteBack() async throws {
        TranslationService.clearCache()
        defer {
            TranslationService.clearCache()
        }

        let contBox = OSAllocatedUnfairLock<CheckedContinuation<[String], Error>?>(initialState: nil)
        let started = OSAllocatedUnfairLock(initialState: false)

        let task = Task {
            try await TranslationService.$testTranslatorOverride.withValue({ _, _, _ in
                try await withCheckedThrowingContinuation { cont in
                    contBox.withLock { $0 = cont }
                    started.withLock { $0 = true }
                }
            }) {
                try await TranslationService.translateBlocks(["SecretPhrase"], direction: .englishToChinese)
            }
        }
        while !started.withLock({ $0 }) {
            await Task.yield()
        }

        TranslationService.clearCache()
        #expect(TranslationService.cacheEntryCount == 0)

        let cont = contBox.withLock { c -> CheckedContinuation<[String], Error>? in
            let current = c
            c = nil
            return current
        }
        cont?.resume(returning: ["敏感译文"])

        let result = try await task.value
        #expect(result.translatedTexts == ["敏感译文"])
        #expect(TranslationService.cacheEntryCount == 0)
    }
}
