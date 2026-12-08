import AppKit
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

    @Test @MainActor
    func downloadCoordinatorCoalescesSamePairAndRejectsConflictingReentrantPrepare() async {
        NSApplication.shared.setActivationPolicy(.accessory)
        let coordinator = TranslationDownloadCoordinator()
        var windowCount = 0
        var completeCallback: (@Sendable (Bool) -> Void)?

        coordinator.windowFactory = { _, _, onComplete in
            windowCount += 1
            completeCallback = onComplete
            return NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
        }

        let en = Locale.Language(identifier: "en-US")
        let zh = Locale.Language(identifier: "zh-Hans")

        let first = Task { @MainActor in
            await coordinator.prepare(source: en, target: zh)
        }
        await Task.yield()

        // Same pair coalesces onto the single active window
        let second = Task { @MainActor in
            await coordinator.prepare(source: en, target: zh)
        }
        await Task.yield()

        // Conflicting pair is rejected immediately without disrupting active download
        let conflicting = await coordinator.prepare(source: zh, target: en)
        #expect(!conflicting)
        #expect(windowCount == 1)

        completeCallback?(true)
        #expect(await first.value)
        #expect(await second.value)

        // Window close resolves waiting caller with false
        let third = Task { @MainActor in
            await coordinator.prepare(source: en, target: zh)
        }
        await Task.yield()
        #expect(windowCount == 2)
        coordinator.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        #expect(await third.value == false)
    }
}
