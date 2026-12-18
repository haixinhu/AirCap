import CoreFoundationKit
import Foundation
import os
import Testing
@testable import TranslationKit

private struct Stage35SplitMix64 {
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

    mutating func shuffled<T>(_ values: [T]) -> [T] {
        var result = values
        for index in result.indices.reversed() {
            let other = int(0...index)
            result.swapAt(index, other)
        }
        return result
    }
}

private func stage35OccurrenceCount(of token: String, in text: String) -> Int {
    guard !token.isEmpty else { return 0 }
    var count = 0
    var cursor = text.startIndex
    while let range = text.range(of: token, range: cursor..<text.endIndex) {
        count += 1
        cursor = range.upperBound
    }
    return count
}

@Test
func sentinelLiteralCollisionsRoundTripWithoutCorruption() {
    var rng = Stage35SplitMix64(seed: 0x35A1)
    let paths = ["CaptureStore.swift", "Sources/AirCapCore/CaptureStore.swift", "Build/AirCap.app"]
    let identifiers = ["RenderLayerMask", "CaptureStore.shared", "ImageOutputService"]
    for iteration in 0..<200 {
        let path = rng.pick(paths)
        let identifier = rng.pick(identifiers)
        let source = "Open ⟪\(iteration)⟫ \(path) and \(identifier)"
        guard case .attributed(let encoded) = TranslationTerminology.prepareTranslationSource(
            source,
            targetIsChinese: true
        ) else {
            Issue.record("Expected attributed source at iteration=\(iteration)")
            continue
        }
        let sentinels = encoded.placeholders.map(\.sentinel)
        #expect(Set(sentinels).count == sentinels.count)
        #expect(sentinels.allSatisfy { !source.contains($0) })
        #expect(!encoded.encodedText.contains(path))
        #expect(!encoded.encodedText.contains(identifier))
        #expect(
            TranslationTerminology.restoreProtectedPlaceholders(
                in: encoded.encodedText,
                placeholders: encoded.placeholders
            ) == source,
            "iteration=\(iteration) encoded=\(encoded.encodedText)"
        )
        let attributed = encoded.attributedText
        let skipped = attributed.runs.filter { $0.translation.skipsTranslation == true }.map {
            String(attributed[$0.range].characters)
        }
        #expect(skipped == sentinels)
    }
}

@Test
func reorderedSentinelsUseSinglePassWithoutSecondReplacement() {
    var rng = Stage35SplitMix64(seed: 0x35B2)
    let placeholders = [
        ProtectedPlaceholder(sentinel: "⟪0⟫", original: "literal ⟪1⟫ remains literal"),
        ProtectedPlaceholder(sentinel: "⟪1⟫", original: "CaptureStore.swift"),
        ProtectedPlaceholder(sentinel: "⟪2⟫", original: "https://example.com/a/b")
    ]
    for iteration in 0..<200 {
        let reordered = rng.shuffled(placeholders)
        let translated = reordered.map(\.sentinel).joined(separator: " / ")
        let expected = reordered.map(\.original).joined(separator: " / ")
        let restored = TranslationTerminology.restoreProtectedPlaceholders(
            in: translated,
            placeholders: placeholders
        )
        #expect(restored == expected, "iteration=\(iteration) translated=\(translated)")
        #expect(restored?.contains("literal ⟪1⟫ remains literal") == true)
    }
}

@Test
func sentinelFailuresFuseToOriginalAndNeverPolluteCache() async throws {
    try await TranslationCacheTestMutex.shared.withLock {
        var rng = Stage35SplitMix64(seed: 0x35C3)
        let sources = [
            "Open Sources/AirCapCore/CaptureStore.swift in AirCap",
            "Close Build/AirCap.app now",
            "Show System/Library/CoreServices in Finder"
        ]
        for iteration in 0..<200 {
            TranslationService.clearCache()
            let source = rng.pick(sources)
            let fault = rng.int(0...2)
            let shouldFail = OSAllocatedUnfairLock(initialState: true)
            let calls = OSAllocatedUnfairLock(initialState: 0)
            let outputs = try await TranslationService.$enableTerminologyWithTestOverride.withValue(true) {
                try await TranslationService.$testTranslatorOverride.withValue({ texts, _, _ in
                    calls.withLock { $0 += 1 }
                    let encoded = texts[0]
                    guard shouldFail.withLock({ $0 }) else { return [encoded] }
                    let sentinel = encoded.range(of: "⟪0⟫").map { String(encoded[$0]) }
                    switch fault {
                    case 0:
                        return ["missing"]
                    case 1:
                        return [encoded + " " + (sentinel ?? "")]
                    default:
                        return [encoded.replacingOccurrences(of: "⟪", with: "[[")]
                    }
                }) {
                    let failed = try await TranslationService.translateBlocks(
                        [source],
                        direction: .englishToChinese
                    )
                    #expect(failed.translatedTexts == [source], "fault=\(fault) iteration=\(iteration)")
                    #expect(TranslationService.cacheEntryCount == 0)

                    shouldFail.withLock { $0 = false }
                    let normal = try await TranslationService.translateBlocks(
                        [source],
                        direction: .englishToChinese
                    )
                    let cached = try await TranslationService.translateBlocks(
                        [source],
                        direction: .englishToChinese
                    )
                    #expect(normal.translatedTexts == [source])
                    #expect(cached.translatedTexts == [source])
                    return (normal.translatedTexts, cached.translatedTexts)
                }
            }
            #expect(outputs.0 == [source] && outputs.1 == [source])
            #expect(calls.withLock { $0 } == 2, "iteration=\(iteration) fault=\(fault)")
            #expect(TranslationService.cacheEntryCount == 1)
        }
        TranslationService.clearCache()
    }
}

@Test
func c3PathSamplesKeepSourcesOutOfLeadingVerbPositionAndRestoreExactly() {
    var rng = Stage35SplitMix64(seed: 0x35D4)
    let samples = [
        "Open Sources/AirCapCore/CaptureStore.swift in AirCap",
        "Close Build/AirCap.app now",
        "Show System/Library/CoreServices in Finder"
    ]
    for iteration in 0..<200 {
        let source = iteration == 0 ? samples[0] : rng.pick(samples)
        guard case .attributed(let encoded) = TranslationTerminology.prepareTranslationSource(
            source,
            targetIsChinese: true
        ) else {
            Issue.record("Expected attributed C3 regression source at iteration=\(iteration)")
            continue
        }
        let protected = encoded.placeholders.map(\.original)
        #expect(protected.allSatisfy { !encoded.encodedText.contains($0) })
        #expect(!encoded.encodedText.contains("Open Sources/"))

        let translated = encoded.placeholders.reversed().map(\.sentinel).joined(separator: " 中 ")
        guard let restored = TranslationTerminology.restoreProtectedPlaceholders(
            in: translated,
            placeholders: encoded.placeholders
        ) else {
            Issue.record("Unexpected C3 restoration fuse at iteration=\(iteration)")
            continue
        }
        for token in protected {
            #expect(
                stage35OccurrenceCount(of: token, in: restored)
                    == stage35OccurrenceCount(of: token, in: source),
                "iteration=\(iteration) token=\(token) restored=\(restored)"
            )
        }
        if source == samples[0] {
            #expect(encoded.encodedText == "Open ⟪0⟫ in ⟪1⟫")
            #expect(restored == "AirCap 中 Sources/AirCapCore/CaptureStore.swift")
        }
    }
}
