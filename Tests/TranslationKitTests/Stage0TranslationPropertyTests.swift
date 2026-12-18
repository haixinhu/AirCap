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
    func c2BracketSegmentationConservesTextAndScriptFlags() {
        var rng = Stage0TransSplitMix64(seed: 0xC200)
        let atoms = ["foo", "bar", "中文", "123", "(", ")", "[", "]", "（", "）", " ", ".", "API"]
        var failure: String?
        for iteration in 0..<200 {
            let input = (0..<rng.int(1...16)).map { _ in rng.pick(atoms) }.joined()
            let segments = TranslationService.mixedSegments(in: input)
            let joined = segments.map(\.text).joined()
            let flagsMatch = segments.allSatisfy {
                $0.containsHan == PixelColorSampler.containsHan($0.text)
                    && $0.containsLatin == PixelColorSampler.containsLatin($0.text)
            }
            if joined != input || !flagsMatch {
                failure = "iteration=\(iteration) input=\(input) segments=\(segments)"

            }
        }
        for input in ["(foo [bar)", "(123)", "版本（2.0）更新", "第（1）章说明", "中文) English"] {
            let segments = TranslationService.mixedSegments(in: input)
            #expect(segments.map(\.text).joined() == input)
        }
        #expect(TranslationService.mixedSegments(in: "(foo [bar)").map(\.text) == ["(foo [bar)"])
        #expect(TranslationService.mixedSegments(in: "版本（2.0）更新").map(\.text) == ["版本（2.0）更新"])
        #expect(failure == nil, "\(failure ?? "")")
    }

    @Test
    func c7MixedBlocksConserveOutputsAndCanonicalWhitespaceCache() async throws {
        try await TranslationCacheTestMutex.shared.withLock {
            var rng = Stage0TransSplitMix64(seed: 0xC700)
            var failure: String?
            for iteration in 0..<200 {
                TranslationService.clearCache()
                let calls = OSAllocatedUnfairLock(initialState: [[String]]())
                let inputs = (0..<rng.int(2...6)).map { "Token\($0)-\(iteration) 世界" }
                let result = try await TranslationService.$testTranslatorOverride.withValue({ texts, _, _ in
                    calls.withLock { $0.append(texts) }
                    return texts.map { "译:\($0)" }
                }) {
                    try await TranslationService.translateBlocks(inputs, direction: .englishToChinese)
                }
                if result.translatedTexts.count != inputs.count {
                    failure = "outputConservation iteration=\(iteration) outputs=\(result.translatedTexts.count) inputs=\(inputs)"

                }
                if iteration == 0 {
                    print("C7 observed_batch_calls=\(calls.withLock { $0.count }) inputs=\(inputs)")
                }
            }
            #expect(failure == nil, "\(failure ?? "")")

            var cacheFailure: String?
            for iteration in 0..<200 {
                TranslationService.clearCache()
                let token = "Hello\(iteration)"
                let requests = OSAllocatedUnfairLock(initialState: [String]())
                _ = try await TranslationService.$testTranslatorOverride.withValue({ texts, _, _ in
                    requests.withLock { $0.append(contentsOf: texts) }
                    return texts.map { "译:\($0)" }
                }) {
                    _ = try await TranslationService.translateBlocks([token], direction: .englishToChinese)
                    _ = try await TranslationService.translateBlocks(["\(token) 世界"], direction: .englishToChinese)
                }
                let recorded = requests.withLock { $0 }
                if recorded != [token] {
                    cacheFailure = "cache iteration=\(iteration) requests=\(recorded)"

                }
            }
            TranslationService.clearCache()
            #expect(cacheFailure == nil, "\(cacheFailure ?? "")")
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
