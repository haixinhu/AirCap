import AppKit
import Foundation
import Translation
import TranslationKit

private enum Stage35Strategy: String, Sendable {
    case highFidelity, lowLatency

    nonisolated var translationStrategy: TranslationSession.Strategy {
        self == .highFidelity ? .highFidelity : .lowLatency
    }
}

private struct Stage35Candidate: Sendable {
    let name: String
    let sentinel: @Sendable (Int) -> String
}

private struct Stage35Placeholder: Sendable {
    let sentinel: String
    let original: String
}

private let stage35Candidates = [
    Stage35Candidate(name: "double-angle", sentinel: { "⟪\($0)⟫" }),
    Stage35Candidate(name: "double-bracket", sentinel: { "⟦\($0)⟧" }),
    Stage35Candidate(name: "section", sentinel: { "§\($0)§" })
]

private let stage35English = [
    "Artifacts",
    "Terminal",
    "Running background tasks.",
    "Open Terminal to inspect logs",
    "Open Settings and push main to origin",
    "Run swift test --disable-sandbox in Terminal",
    "Put OutputAndCloudKit.framework into Build",
    "已启用 CaptureStore.shared",
    "CaptureStore.swift — 123",
    "Open Sources/AirCapCore/CaptureStore.swift in AirCap",
    "Inspect https://github.com/haixinhu/AirCap with RenderLayerMask",
    "Save AirCap.png using ImageOutputService",
    "Run git -C /Users/huhaixin/AirCap status",
    "Enable .lightHighlighters for TranslationOverlayRenderer",
    "Upload Build/AirCap.app to https://example.com/releases"
]

private let stage35Chinese = [
    "第0项 保存 document0 到 folder0",
    "请用 Terminal 执行 git status",
    "把 main 分支推送到 origin",
    "使用 RenderLayerMask 渲染文本",
    "保存 CaptureStore.swift 到 Desktop",
    "打开 https://example.com/a/b",
    "将 OutputAndCloudKit.framework 放入 Build 目录",
    "点击 Settings 后打开 Privacy & Security",
    "请检查 Sources/AirCapCore/CaptureStore.swift 并运行 swift test",
    "把 AirCap.png 上传到 https://example.com/releases"
]

private func stage35Occurrences(of needle: String, in text: String) -> Int {
    guard !needle.isEmpty else { return 0 }
    var count = 0
    var start = text.startIndex
    while let range = text.range(of: needle, range: start..<text.endIndex) {
        count += 1
        start = range.upperBound
    }
    return count
}

private func stage35Restore(
    _ translated: String,
    placeholders: [Stage35Placeholder]
) -> String? {
    var replacements: [(range: Range<String.Index>, original: String)] = []
    for placeholder in placeholders {
        guard stage35Occurrences(of: placeholder.sentinel, in: translated) == 1,
              let range = translated.range(of: placeholder.sentinel) else {
            return nil
        }
        replacements.append((range, placeholder.original))
    }
    replacements.sort { $0.range.lowerBound < $1.range.lowerBound }
    var output = ""
    var cursor = translated.startIndex
    for replacement in replacements {
        guard cursor <= replacement.range.lowerBound else { return nil }
        output += translated[cursor..<replacement.range.lowerBound]
        output += replacement.original
        cursor = replacement.range.upperBound
    }
    output += translated[cursor..<translated.endIndex]
    return output
}

nonisolated private func stage35EncodedRequest(
    _ source: String,
    targetIsChinese: Bool,
    candidate: Stage35Candidate,
    identifier: String
) -> (request: TranslationSession.Request, placeholders: [Stage35Placeholder])? {
    let prepared = TranslationTerminology.prepareTranslationSource(source, targetIsChinese: targetIsChinese)
    if case .skip = prepared { return nil }
    let spans = TranslationTerminology.protectedSpans(in: source)
    guard !spans.isEmpty else {
        return (TranslationSession.Request(sourceText: source, clientIdentifier: identifier), [])
    }

    var encoded = ""
    var cursor = source.startIndex
    var markedRanges: [Range<String.Index>] = []
    var placeholders: [Stage35Placeholder] = []
    for (index, span) in spans.enumerated() {
        encoded += source[cursor..<span.lowerBound]
        let sentinel = candidate.sentinel(index)
        let start = encoded.endIndex
        encoded += sentinel
        markedRanges.append(start..<encoded.endIndex)
        placeholders.append(Stage35Placeholder(sentinel: sentinel, original: String(source[span])))
        cursor = span.upperBound
    }
    encoded += source[cursor..<source.endIndex]
    var attributed = AttributedString(encoded)
    for range in markedRanges {
        guard let start = AttributedString.Index(range.lowerBound, within: attributed),
              let end = AttributedString.Index(range.upperBound, within: attributed) else {
            return nil
        }
        attributed[start..<end].translation.skipsTranslation = true
    }
    return (TranslationSession.Request(sourceText: attributed, clientIdentifier: identifier), placeholders)
}

nonisolated private func stage35Translate(
    sources: [String],
    source: Locale.Language,
    target: Locale.Language,
    strategy: Stage35Strategy,
    candidate: Stage35Candidate
) async throws -> (outputs: [String], placeholders: [Int: [Stage35Placeholder]], skipped: Set<Int>) {
        var requests: [TranslationSession.Request] = []
        var placeholdersByIndex: [Int: [Stage35Placeholder]] = [:]
        var skipped: Set<Int> = []
        for (index, text) in sources.enumerated() {
            if let encoded = stage35EncodedRequest(
                text,
                targetIsChinese: target == Locale.Language(identifier: "zh-Hans"),
                candidate: candidate,
                identifier: String(index)
            ) {
                requests.append(encoded.request)
                placeholdersByIndex[index] = encoded.placeholders
            } else {
                skipped.insert(index)
            }
        }
        let session = TranslationSession(
            installedSource: source,
            target: target,
            preferredStrategy: strategy.translationStrategy
        )
        let responses = try await session.translations(from: requests)
        let byID = Dictionary(responses.compactMap { response in
            response.clientIdentifier.map { ($0, response.targetText) }
        }, uniquingKeysWith: { $1 })
        let outputs = sources.indices.map { index in
            byID[String(index)] ?? sources[index]
        }
        return (outputs, placeholdersByIndex, skipped)
}

@MainActor
private func stage35RunDirection(
    name: String,
    sources: [String],
    source: Locale.Language,
    target: Locale.Language,
    strategy: Stage35Strategy,
    strategyName: String,
    candidate: Stage35Candidate,
    log: (String) -> Void
) async -> Bool {
    do {
        let result = try await stage35Translate(
            sources: sources,
            source: source,
            target: target,
            strategy: strategy,
            candidate: candidate
        )
        var passed = true
        var protectedPreserved = 0
        var protectedTotal = 0
        for (index, sourceText) in sources.enumerated() {
            let raw = result.outputs[index]
            let placeholders = result.placeholders[index] ?? []
            let restored = stage35Restore(raw, placeholders: placeholders)
            let sentinelOK = restored != nil
            let output = restored ?? sourceText
            let tokens = TranslationTerminology.protectedSpans(in: sourceText).map { String(sourceText[$0]) }
            let exact = tokens.allSatisfy {
                stage35Occurrences(of: $0, in: sourceText) == stage35Occurrences(of: $0, in: output)
            }
            protectedPreserved += tokens.filter { stage35Occurrences(of: $0, in: sourceText) == stage35Occurrences(of: $0, in: output) }.count
            protectedTotal += tokens.count
            if !sentinelOK || !exact { passed = false }
            log("CAL strategy=\(strategyName) candidate=\(candidate.name) direction=\(name) index=\(index) SOURCE=\(sourceText)")
            log("CAL RAW=\(raw)")
            log("CAL RESTORED=\(output)")
            log("CAL SENTINEL_OK=\(sentinelOK) TOKEN_EXACT=\(exact) SKIPPED=\(result.skipped.contains(index))")
        }
        log("CAL_SUMMARY strategy=\(strategyName) candidate=\(candidate.name) direction=\(name) passed=\(passed) protected_exact=\(protectedPreserved)/\(protectedTotal)")
        return passed
    } catch {
        log("CAL_SUMMARY strategy=\(strategyName) candidate=\(candidate.name) direction=\(name) ERROR=\(error)")
        return false
    }
}

@MainActor
func runStage35SentinelCalibration() async {
    var lines: [String] = []
    func log(_ line: String) {
        print(line)
        lines.append(line)
    }
    let en = Locale.Language(identifier: "en-US")
    let zh = Locale.Language(identifier: "zh-Hans")
    let strategies: [(String, Stage35Strategy)] = [
        ("highFidelity", .highFidelity),
        ("lowLatency", .lowLatency)
    ]
    var installed: [(String, Stage35Strategy)] = []
    for (name, strategy) in strategies {
        let enZh = await LanguageAvailability(preferredStrategy: strategy.translationStrategy).status(from: en, to: zh)
        let zhEn = await LanguageAvailability(preferredStrategy: strategy.translationStrategy).status(from: zh, to: en)
        log("CAL_AVAILABILITY strategy=\(name) en_zh=\(enZh) zh_en=\(zhEn)")
        if enZh == .installed && zhEn == .installed {
            installed.append((name, strategy))
        }
    }

    var passes: [String: Bool] = [:]
    for candidate in stage35Candidates {
        for (strategyName, strategy) in installed {
            let enZhPassed = await stage35RunDirection(
                name: "en-zh",
                sources: stage35English,
                source: en,
                target: zh,
                strategy: strategy,
                strategyName: strategyName,
                candidate: candidate,
                log: log
            )
            let zhEnPassed = await stage35RunDirection(
                name: "zh-en",
                sources: stage35Chinese,
                source: zh,
                target: en,
                strategy: strategy,
                strategyName: strategyName,
                candidate: candidate,
                log: log
            )
            passes["\(candidate.name)/\(strategyName)"] = enZhPassed && zhEnPassed
        }
    }
    let winners = stage35Candidates.map(\.name).filter { candidate in
        !installed.isEmpty && installed.allSatisfy { passes["\(candidate)/\($0.0)"] == true }
    }
    log("CAL_WINNERS=\(winners)")
    if winners.isEmpty { log("CAL_VETO=no_candidate_passed_every_installed_strategy") }

    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    let output = root.appendingPathComponent("Build/Stage35SentinelCalibration.log")
    do {
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        try lines.joined(separator: "\n").write(to: output, atomically: true, encoding: .utf8)
        print("Stage35 calibration log=\(output.path)")
    } catch {
        print("Stage35 calibration log write ERROR=\(error)")
    }
    NSApp.terminate(nil)
}
