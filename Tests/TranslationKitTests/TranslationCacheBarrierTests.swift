import AppKit
import Foundation
import os
import Testing
@testable import TranslationKit

actor TranslationCacheTestMutex {
    static let shared = TranslationCacheTestMutex()
    private var isLocked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func withLock<T: Sendable>(_ operation: @Sendable () async throws -> T) async rethrows -> T {
        while isLocked {
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        }
        isLocked = true
        defer {
            isLocked = false
            if !waiters.isEmpty {
                waiters.removeFirst().resume()
            }
        }
        return try await operation()
    }
}

@Suite(.serialized)
struct TranslationCacheBarrierTests {
    @Test
    func clearCacheMidFlightPreventsStaleTranslationWriteBack() async throws {
        try await TranslationCacheTestMutex.shared.withLock {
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

    @Test
    func fullyCachedMixedTranslationSkipsAvailabilityAndSessionCreation() async throws {
        try await TranslationCacheTestMutex.shared.withLock {
            TranslationService.clearCache()
            defer {
                TranslationService.clearCache()
            }

            try await TranslationService.$testTranslatorOverride.withValue({ texts, _, _ in
                texts.map { text in
                    switch text {
                    case "准备测试": return "Ready"
                    case "混排 Hello": return "Mixed Hello"
                    default: return text
                    }
                }
            }) {
                _ = try await TranslationService.translateBlocks(["准备测试", "混排 Hello"], direction: .chineseToEnglish)
            }

            let availabilityCalls = OSAllocatedUnfairLock(initialState: 0)
            let result = try await TranslationService.$languageAvailabilityOverride.withValue({ _, _ in
                availabilityCalls.withLock { $0 += 1 }
                return (nil, .unsupported)
            }) {
                try await TranslationService.translateBlocks(["准备测试", "混排 Hello"], direction: .chineseToEnglish)
            }
            #expect(result.translatedTexts == ["Ready", "Mixed Hello"])
            #expect(availabilityCalls.withLock { $0 } == 0)
        }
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
