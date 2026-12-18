import AppKit
import CoreFoundationKit
import Foundation
import os
import Testing
@testable import TranslationKit

private struct Stage0TransSplitMix64 {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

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

    mutating func pick<T>(_ values: [T]) -> T {
        values[int(0...(values.count - 1))]
    }
}

@Suite(.serialized)
struct Stage0TranslationPropertyTests {
    @Test
    func c1ProtectedURLDoesNotEraseSurroundingProse() {
        #expect(!TranslationTerminology.isEntirelyProtected("see https://example.com/a/b/c/d/e/f"))
        var rng = Stage0TransSplitMix64(seed: 0xC100)
        var failure: String?
        for iteration in 0..<200 {
            let verb = rng.pick(["see", "read", "open", "check", "review"])
            let path = (0...rng.int(1...8)).map { "segment\($0)" }.joined(separator: "/")
            let input = "\(verb) https://example.com/\(path)"
            if TranslationTerminology.isEntirelyProtected(input) {
                failure = "iteration=\(iteration) input=\(input)"

            }
        }
        #expect(failure == nil, "\(failure ?? "")")
    }

    @Test
    func c2PreparedSourcesConserveProtectedTextAndMarkTranslatableRemainder() {
        var rng = Stage0TransSplitMix64(seed: 0xC200)
        let tokens = [
            "CaptureStore.shared",
            "CaptureStore.swift",
            "RenderLayerMask",
            "--disable-sandbox",
            "https://example.com/a/b"
        ]
        for iteration in 0..<200 {
            let token = rng.pick(tokens)
            let skipInput = rng.int(0...1) == 0
                ? "已启用 \(token)"
                : "\(token) — \(iteration)"
            guard case .skip = TranslationTerminology.prepareTranslationSource(
                skipInput,
                targetIsChinese: true
            ) else {
                Issue.record("Expected skip at iteration=\(iteration) input=\(skipInput)")
                continue
            }

            let inputs = [
                ("Open \(token) before exit", true),
                ("请打开 \(token) 后退出", false)
            ]
            for (input, targetIsChinese) in inputs {
                guard case .attributed(let source) = TranslationTerminology.prepareTranslationSource(
                    input,
                    targetIsChinese: targetIsChinese
                ) else {
                    Issue.record("Expected attributed source at iteration=\(iteration) input=\(input)")
                    continue
                }
                let attributed = source.attributedText
                let skipped = attributed.runs.filter { $0.translation.skipsTranslation == true }.map {
                    String(attributed[$0.range].characters)
                }
                #expect(skipped == source.placeholders.map(\.sentinel), "iteration=\(iteration) input=\(input) skipped=\(skipped)")
            }
        }

        for input in ["已启用 CaptureStore.shared", "CaptureStore.swift — 123"] {
            guard case .skip = TranslationTerminology.prepareTranslationSource(input, targetIsChinese: true) else {
                Issue.record("Expected character-conserving skip for \(input)")
                continue
            }
        }
        guard case .plain = TranslationTerminology.prepareTranslationSource("Open settings", targetIsChinese: true) else {
            Issue.record("Expected unprotected English source to remain plain")
            return
        }
        guard case .plain = TranslationTerminology.prepareTranslationSource("打开设置", targetIsChinese: false) else {
            Issue.record("Expected unprotected Chinese source to remain plain")
            return
        }
    }

    @Test
    func c7MixedBlocksConserveOutputsAndCanonicalWhitespaceCache() async throws {
        try await TranslationCacheTestMutex.shared.withLock {
            var rng = Stage0TransSplitMix64(seed: 0xC700)
            var failure: String?
            for iteration in 0..<200 {
                TranslationService.clearCache()
                let calls = OSAllocatedUnfairLock(initialState: [[String]]())
                let direction: TranslationDirection = iteration % 2 == 0 ? .englishToChinese : .chineseToEnglish
                let inputs = (0..<rng.int(2...6)).map { _ in
                    direction == .englishToChinese
                        ? "Token\(rng.int(0...3))-\(iteration) 世界"
                        : "第\(rng.int(0...3))项 保存 Token\(iteration)"
                }
                let result = try await TranslationService.$testTranslatorOverride.withValue({ texts, _, _ in
                    calls.withLock { $0.append(texts) }
                    return texts.map { "译:\($0)" }
                }) {
                    try await TranslationService.translateBlocks(inputs, direction: direction)
                }
                let recorded = calls.withLock { $0 }
                if result.translatedTexts != inputs.map({ "译:\($0)" })
                    || recorded.count != 1
                    || recorded.first?.count != Set(inputs).count {
                    failure = "batch iteration=\(iteration) direction=\(direction) inputs=\(inputs) outputs=\(result.translatedTexts) calls=\(recorded)"
                }
            }
            #expect(failure == nil, "\(failure ?? "")")

            var cacheFailure: String?
            for iteration in 0..<200 {
                TranslationService.clearCache()
                let canonical = "Hello\(iteration) 世界"
                let padded = "  \(canonical)  "
                let requests = OSAllocatedUnfairLock(initialState: [String]())
                let result = try await TranslationService.$testTranslatorOverride.withValue({ texts, _, _ in
                    requests.withLock { $0.append(contentsOf: texts) }
                    return texts.map { "译:\($0)" }
                }) {
                    try await TranslationService.translateBlocks([padded, canonical], direction: .englishToChinese)
                }
                let recorded = requests.withLock { $0 }
                if recorded != [canonical] || result.translatedTexts != ["译:\(canonical)", "译:\(canonical)"] {
                    cacheFailure = "cache iteration=\(iteration) requests=\(recorded) outputs=\(result.translatedTexts)"
                }
            }
            #expect(cacheFailure == nil, "\(cacheFailure ?? "")")

            var skipFailure: String?
            let protectedTokens = ["CaptureStore.shared", "RenderLayerMask", "AnnotationRenderer.swift"]
            for iteration in 0..<200 {
                TranslationService.clearCache()
                let inputs = [
                    "已启用 \(rng.pick(protectedTokens))",
                    "CaptureStore.swift — \(iteration)"
                ]
                let requests = OSAllocatedUnfairLock(initialState: [String]())
                let result = try await TranslationService.$enableTerminologyWithTestOverride.withValue(true) {
                    try await TranslationService.$testTranslatorOverride.withValue({ texts, _, _ in
                        requests.withLock { $0.append(contentsOf: texts) }
                        return texts.map { "译:\($0)" }
                    }) {
                        try await TranslationService.translateBlocks(inputs, direction: .englishToChinese)
                    }
                }
                let recorded = requests.withLock { $0 }
                if !recorded.isEmpty || result.translatedTexts != inputs {
                    skipFailure = "skip iteration=\(iteration) inputs=\(inputs) outputs=\(result.translatedTexts) requests=\(recorded)"
                }
            }
            TranslationService.clearCache()
            #expect(skipFailure == nil, "\(skipFailure ?? "")")
        }
    }

    @Test @MainActor
    func c8SingleDownloadCoordinatorCoalescesTwoHundredRandomizedCallOrders() async {
        NSApplication.shared.setActivationPolicy(.accessory)
        var rng = Stage0TransSplitMix64(seed: 0xC800)
        let en = Locale.Language(identifier: "en-US")
        let zh = Locale.Language(identifier: "zh-Hans")

        for iteration in 0..<200 {
            let coordinator = TranslationDownloadCoordinator()
            let callback = OSAllocatedUnfairLock<(@Sendable (Bool) -> Void)?>(initialState: nil)
            let windows = OSAllocatedUnfairLock(initialState: 0)
            coordinator.windowFactory = { _, _, completion in
                windows.withLock { $0 += 1 }
                callback.withLock { $0 = completion }
                return NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 120, height: 80),
                    styleMask: [.titled],
                    backing: .buffered,
                    defer: false
                )
            }
            let first = Task { @MainActor in await coordinator.prepare(source: en, target: zh) }
            await Task.yield()
            let second = Task { @MainActor in await coordinator.prepare(source: en, target: zh) }
            await Task.yield()
            if rng.int(0...1) == 0 {
                let conflicting = await coordinator.prepare(source: zh, target: en)
                #expect(!conflicting)
            }
            callback.withLock { $0 }?(true)
            #expect(await first.value)
            #expect(await second.value)
            #expect(windows.withLock { $0 } == 1, "iteration=\(iteration)")
        }
    }
}
