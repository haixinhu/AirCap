import Foundation
import Testing
@testable import TranslationKit

private struct Gate2TransSplitMix64 {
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

@Suite(.serialized)
struct Wave2Gate2RegressionTests {
    @Test
    func singleAndPairedHanIconArtifactsBeforeShortEnglishLabelsSelectEnglishToChinese() {
        let englishLabelsWithIconNoise = [
            "口 OK",
            "一 Go",
            "十 UI",
            "口 OK\n一 Go\n十 Up",
            "口 OK\n一 Go\n十 Run\n日 New\n工 Tab",
            "口口 File",
            "口口 Settings"
        ]

        for sample in englishLabelsWithIconNoise {
            let pair = TranslationDirection.automatic.languages(for: sample)
            #expect(
                pair.source == Locale.Language(identifier: "en-US"),
                "Expected en-US source for \(sample.debugDescription), got \(pair.source.minimalIdentifier)"
            )
            #expect(pair.target == Locale.Language(identifier: "zh-Hans"))
        }
    }

    @Test
    func chineseProseWithLongSwiftIdentifiersOrURLsSelectsChineseToEnglish() {
        let chineseTechnicalLines = [
            "请检查 https://developer.apple.com/documentation/screencapturekit/scstreamconfiguration",
            "请打开 SettingsViewController.updateNavigationBarAppearanceIfNeeded()",
            "请参考 https://github.com/haixinhu/AirCap/blob/main/Sources/TranslationKit/TranslationService.swift",
            "点击 Cancel / Confirm / Continue / Dismiss / Settings / Preferences"
        ]

        for sample in chineseTechnicalLines {
            let pair = TranslationDirection.automatic.languages(for: sample)
            #expect(
                pair.source == Locale.Language(identifier: "zh-Hans"),
                "Expected zh-Hans source for \(sample.debugDescription), got \(pair.source.minimalIdentifier)"
            )
            #expect(pair.target == Locale.Language(identifier: "en-US"))
        }
    }

    @Test
    func property_gate2IconNoiseVsChineseTechnicalPayloadsDirectionInvariant() {
        var rng = Gate2TransSplitMix64(seed: 0x6A7E_0201)
        let artifacts = ["口", "一", "十", "口口"]
        let shortLabels = ["OK", "Go", "UI", "File", "Settings"]

        let instructions = [
            "请检查",
            "请打开",
            "请参考",
            "点击",
            "请确认配置",
            "同步更新"
        ]
        let urlHosts = [
            "developer.apple.com",
            "github.com",
            "docs.swift.org"
        ]
        let urlSegments = [
            "documentation",
            "screencapturekit",
            "scstreamconfiguration",
            "translationkit",
            "annotationrenderer",
            "TranslationService.swift",
            "releases",
            "overview"
        ]
        let swiftTypes = [
            "SettingsViewController",
            "TranslationService",
            "AnnotationRenderer",
            "TextLayoutAnalyzer",
            "EditorStore"
        ]
        let swiftMembers = [
            "updateNavigationBarAppearanceIfNeeded()",
            "renderHighlightMask(for:)",
            "clusterParagraphBlocks(from:)",
            "applyLiveColor()",
            "shared.clearCache()"
        ]
        let uiButtons = [
            "Cancel",
            "Confirm",
            "Continue",
            "Dismiss",
            "Settings",
            "Preferences",
            "Export",
            "Apply"
        ]

        for trial in 0..<200 {
            // (a) Single/paired Han icon artifacts before short English UI labels -> en-US -> zh-Hans
            let lineCount = rng.nextInt(in: 1...4)
            var enLines: [String] = []
            for _ in 0..<lineCount {
                let artifact = rng.pick(artifacts)
                let label = rng.pick(shortLabels)
                enLines.append("\(artifact) \(label)")
            }
            let enDoc = enLines.joined(separator: "\n")
            let enPair = TranslationDirection.automatic.languages(for: enDoc)
            #expect(
                enPair.source == Locale.Language(identifier: "en-US"),
                "Trial \(trial) expected en-US for \(enDoc.debugDescription), got \(enPair.source.minimalIdentifier)"
            )
            #expect(enPair.target == Locale.Language(identifier: "zh-Hans"))

            // (b) Chinese instructions paired with randomized long URLs, dotted Swift identifiers, and slash-separated buttons -> zh-Hans -> en-US
            let instruction = rng.pick(instructions)
            let payloadKind = trial % 3
            let payload: String
            switch payloadKind {
            case 0:
                let segCount = rng.nextInt(in: 3...5)
                var pathParts: [String] = []
                for _ in 0..<segCount {
                    pathParts.append(rng.pick(urlSegments))
                }
                payload = "https://\(rng.pick(urlHosts))/\(pathParts.joined(separator: "/"))"
            case 1:
                payload = "\(rng.pick(swiftTypes)).\(rng.pick(swiftMembers))"
            default:
                let btnCount = rng.nextInt(in: 3...6)
                var pickedButtons: [String] = []
                for _ in 0..<btnCount {
                    pickedButtons.append(rng.pick(uiButtons))
                }
                payload = pickedButtons.joined(separator: " / ")
            }
            let zhDoc = "\(instruction) \(payload)"
            let zhPair = TranslationDirection.automatic.languages(for: zhDoc)
            #expect(
                zhPair.source == Locale.Language(identifier: "zh-Hans"),
                "Trial \(trial) expected zh-Hans for \(zhDoc.debugDescription), got \(zhPair.source.minimalIdentifier)"
            )
            #expect(zhPair.target == Locale.Language(identifier: "en-US"))
        }
    }
}
