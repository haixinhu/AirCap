import CoreFoundationKit
import Foundation

public enum PreparedTranslationSource: Sendable {
    case skip, plain, attributed(AttributedString)
}

public enum TranslationTerminology {
    public static func prepareTranslationSource(
        _ text: String,
        targetIsChinese: Bool
    ) -> PreparedTranslationSource {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, containsSourceScript(trimmed, targetIsChinese: targetIsChinese) else {
            return .skip
        }
        let spans = protectedSpans(in: trimmed)
        guard !spans.isEmpty else { return .plain }
        guard !coversAllSignificantScalars(trimmed, spans: spans),
              hasTranslatableRemainder(in: trimmed, spans: spans, targetIsChinese: targetIsChinese) else {
            return .skip
        }

        var attributed = AttributedString(trimmed)
        for span in spans {
            if let attrStart = AttributedString.Index(span.lowerBound, within: attributed),
               let attrEnd = AttributedString.Index(span.upperBound, within: attributed),
               attrStart < attrEnd {
                attributed[attrStart..<attrEnd].translation.skipsTranslation = true
            }
        }
        return .attributed(attributed)
    }

    public static func isEntirelyProtected(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let spans = protectedSpans(in: trimmed)
        return coversAllSignificantScalars(trimmed, spans: spans)
    }

    private static func coversAllSignificantScalars(
        _ text: String,
        spans: [Range<String.Index>]
    ) -> Bool {
        guard !spans.isEmpty else { return false }
        var coveredScalars = 0
        for span in spans {
            coveredScalars += text[span].unicodeScalars.filter { scalar in
                !scalar.properties.isWhitespace && !CharacterSet.punctuationCharacters.contains(scalar)
            }.count
        }
        let significantScalars = text.unicodeScalars.filter { scalar in
            !scalar.properties.isWhitespace && !CharacterSet.punctuationCharacters.contains(scalar)
        }.count
        return significantScalars > 0 && coveredScalars >= significantScalars
    }

    public static func protectedSpans(in text: String) -> [Range<String.Index>] {
        guard !text.isEmpty else { return [] }
        var candidates: [Range<String.Index>] = []

        var idx = text.startIndex
        while idx < text.endIndex {
            while idx < text.endIndex, text[idx].isWhitespace {
                idx = text.index(after: idx)
            }
            guard idx < text.endIndex else { break }
            let start = idx
            while idx < text.endIndex, !text[idx].isWhitespace {
                idx = text.index(after: idx)
            }
            let rawRange = trimBoundaryPunctuation(in: text, range: start..<idx)
            guard rawRange.lowerBound < rawRange.upperBound else { continue }
            let token = String(text[rawRange])
            if !token.unicodeScalars.contains(where: PixelColorSampler.isHanScalar) && shouldProtectToken(token) {
                candidates.append(rawRange)
                continue
            }
            // Also extract embedded non-Han tokens when CJK text directly touches code/shortcuts without spaces
            if token.unicodeScalars.contains(where: PixelColorSampler.isHanScalar) {
                var subCursor = rawRange.lowerBound
                while subCursor < rawRange.upperBound {
                    while subCursor < rawRange.upperBound,
                          isCJKOrCJKPunctuation(text[subCursor]) {
                        subCursor = text.index(after: subCursor)
                    }
                    guard subCursor < rawRange.upperBound else { break }
                    let subStart = subCursor
                    while subCursor < rawRange.upperBound,
                          !isCJKOrCJKPunctuation(text[subCursor]) {
                        subCursor = text.index(after: subCursor)
                    }
                    let subTrimmed = trimBoundaryPunctuation(in: text, range: subStart..<subCursor)
                    if subTrimmed.lowerBound < subTrimmed.upperBound,
                       shouldProtectToken(String(text[subTrimmed])) {
                        candidates.append(subTrimmed)
                    }
                }
            }
        }

        guard candidates.count > 1 else { return candidates }
        let sorted = candidates.sorted { $0.lowerBound < $1.lowerBound }
        var merged: [Range<String.Index>] = [sorted[0]]
        for span in sorted.dropFirst() {
            if span.lowerBound >= merged[merged.count - 1].upperBound {
                merged.append(span)
            }
        }
        return merged
    }

    private static func isCJKOrCJKPunctuation(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else {
            return ch.unicodeScalars.contains(where: PixelColorSampler.isHanScalar)
        }
        if PixelColorSampler.isHanScalar(scalar) {
            return true
        }
        return "，。！？；：、（）《》「」『』【】“”‘’`".unicodeScalars.contains(scalar)
    }

    public static func attributedSourceForTranslation(
        _ text: String,
        targetIsChinese: Bool
    ) -> AttributedString? {
        guard case .attributed(let attributed) = prepareTranslationSource(text, targetIsChinese: targetIsChinese) else {
            return nil
        }
        return attributed
    }

    private static func hasTranslatableRemainder(
        in text: String,
        spans: [Range<String.Index>],
        targetIsChinese: Bool
    ) -> Bool {
        var cursor = text.startIndex
        for span in spans {
            if cursor < span.lowerBound,
               containsSourceScript(text[cursor..<span.lowerBound], targetIsChinese: targetIsChinese) {
                return true
            }
            cursor = span.upperBound
        }
        return cursor < text.endIndex
            && containsSourceScript(text[cursor..<text.endIndex], targetIsChinese: targetIsChinese)
    }

    public static func postProcess(
        translated: String,
        source: String,
        targetIsChinese: Bool
    ) -> String {
        var result = translated.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.isEmpty else { return result }

        if targetIsChinese {
            let trimmedSource = source.trimmingCharacters(in: .whitespacesAndNewlines)
            let sourceEndsWithPunct = trimmedSource.unicodeScalars.last.map {
                "。.!?！？;；:：,，".unicodeScalars.contains($0)
            } ?? false
            if !sourceEndsWithPunct {
                while let last = result.unicodeScalars.last,
                      "。.；;,".unicodeScalars.contains(last) {
                    result.unicodeScalars.removeLast()
                }
            }
            result = cleanChineseSpacing(result)
        } else {
            while result.contains("  ") {
                result = result.replacingOccurrences(of: "  ", with: " ")
            }
        }

        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func cleanChineseSpacing(_ text: String) -> String {
        var out = text
        for punct in ["，", "。", "：", "；", "！", "？", "）", "》", "」", "、"] {
            out = out.replacingOccurrences(of: " \(punct)", with: punct)
        }
        for punct in ["（", "《", "「"] {
            out = out.replacingOccurrences(of: "\(punct) ", with: punct)
        }
        while out.contains("  ") {
            out = out.replacingOccurrences(of: "  ", with: " ")
        }
        return out
    }

    private static func containsSourceScript(
        _ text: some StringProtocol,
        targetIsChinese: Bool
    ) -> Bool {
        if targetIsChinese {
            return text.unicodeScalars.contains(where: PixelColorSampler.isLatinScalar)
        }
        return text.unicodeScalars.contains(where: PixelColorSampler.isHanScalar)
    }

    private static let knownExtensions: Set<String> = [
        "swift", "ts", "tsx", "js", "jsx", "py", "rs", "go", "rb", "java", "kt",
        "c", "cc", "cpp", "h", "hpp", "m", "mm", "json", "yaml", "yml", "toml",
        "xml", "html", "css", "scss", "md", "txt", "sh", "zsh", "bash", "sql",
        "png", "jpg", "jpeg", "webp", "heic", "svg", "pdf", "app", "dmg", "pkg",
        "framework", "xcworkspace", "xcodeproj", "plist", "env", "lock"
    ]

    private static func shouldProtectToken(_ token: String) -> Bool {
        guard !token.isEmpty else { return false }
        let lower = token.lowercased()

        // URLs & schemes
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("file://") || lower.hasPrefix("ssh://") {
            return true
        }

        // Keyboard shortcuts containing macOS modifier glyphs (must not swallow surrounding CJK prose)
        if token.count <= 10,
           !token.unicodeScalars.contains(where: PixelColorSampler.isHanScalar),
           token.unicodeScalars.contains(where: { "⌘⌥⌃⇧⎋⏎⌫⇥".unicodeScalars.contains($0) }) {
            return true
        }

        // Hex color codes (#FFF, #3F3F47, #AABBCCDD)
        if token.hasPrefix("#") {
            let hex = token.dropFirst()
            if (hex.count == 3 || hex.count == 6 || hex.count == 8) && hex.allSatisfy(\.isHexDigit) {
                return true
            }
        }

        // CLI flags (--disable-sandbox, -rf, -O2)
        if token.hasPrefix("--") && token.count >= 4 {
            let rest = token.dropFirst(2)
            if rest.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "=") }) {
                return true
            }
        }

        // Semantic versions (v2.4, v27.3.1)
        if (token.hasPrefix("v") || token.hasPrefix("V")), token.count >= 4 {
            let rest = token.dropFirst()
            if rest.contains(".") && rest.first?.isNumber == true && rest.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == "." || $0 == "-" || $0.isLetter) }) {
                return true
            }
        }

        // Dotted leading member paths (.lightHighlighters, .swift, .env)
        if token.hasPrefix(".") && token.count >= 3 {
            let rest = token.dropFirst()
            if rest.first?.isLetter == true && rest.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }) {
                return true
            }
        }

        // File paths with slashes (Sources/AirCapCore/..., /usr/local/bin)
        if token.contains("/") && token.count >= 4 {
            let asciiSafe = token.allSatisfy { $0.isASCII }
            let hasPathChars = token.unicodeScalars.contains(where: PixelColorSampler.isLatinScalar)
            if (asciiSafe && hasPathChars && token.hasPrefix("/")) || (asciiSafe && token.filter({ $0 == "/" }).count >= 2) {
                return true
            }
            let comps = token.split(separator: "/")
            if asciiSafe && comps.count >= 2 && comps.contains(where: { $0.contains(".") }) {
                return true
            }
        }

        // Source filenames & dotted member access (AnnotationRenderer.swift, CaptureStore.shared, foo.bar())
        if token.contains(".") && !token.hasPrefix(".") && !token.hasSuffix(".") && token.allSatisfy({ $0.isASCII }) {
            let parts = token.split(separator: ".")
            if parts.count >= 2,
               let ext = parts.last?.lowercased() {
                if knownExtensions.contains(ext) {
                    return true
                }
                // Dotted code identifier (e.g. CaptureStore.shared, NSColor.white, a.b.c)
                // Reject single-letter abbreviations like U.S.A or e.g.
                let firstPart = String(parts[0])
                let isSingleLetterAbbreviation = parts.allSatisfy { $0.count == 1 }
                if !isSingleLetterAbbreviation
                    && (hasInternalCaseTransition(firstPart) || token.contains("()") || parts.count >= 3) {
                    return true
                }
            }
        }

        // snake_case identifiers (max_tokens, build_dir)
        if token.contains("_") && token.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "(" || $0 == ")") }) {
            if token.unicodeScalars.contains(where: PixelColorSampler.isLatinScalar) {
                return true
            }
        }

        // camelCase or PascalCase identifiers (RenderLayerMask, camelCase, iOS, iPad, tvOS, gRPC)
        if token.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "(" || $0 == ")" || $0 == ":") }) {
            let startsLower = token.unicodeScalars.first.map { (0x0061...0x007A).contains($0.value) } ?? false
            if hasInternalCaseTransition(token) && (token.count >= 5 || (startsLower && token.count >= 3)) {
                return true
            }
        }

        return false
    }

    private static func hasInternalCaseTransition(_ token: String) -> Bool {
        var sawLower = false
        var lowerToUpperCount = 0
        var prevWasLower = false
        for scalar in token.unicodeScalars {
            let isLower = (0x0061...0x007A).contains(scalar.value)
            let isUpper = (0x0041...0x005A).contains(scalar.value)
            if prevWasLower && isUpper {
                lowerToUpperCount += 1
            }
            if isLower {
                sawLower = true
            }
            prevWasLower = isLower
        }
        return sawLower && lowerToUpperCount >= 1
    }

    private static func trimBoundaryPunctuation(
        in text: String,
        range: Range<String.Index>
    ) -> Range<String.Index> {
        var lower = range.lowerBound
        var upper = range.upperBound

        let leadingTrim: Set<Character> = ["(", "[", "{", "\"", "'", "`", "“", "‘", "（", "「", "『", "《", "【", ","]
        let trailingTrim: Set<Character> = [",", ";", ":", "!", "?", "\"", "'", "`", "”", "’", "，", "。", "！", "？", "；", "：", "）", "」", "』", "》", "】", "]", "}"]

        while lower < upper, leadingTrim.contains(text[lower]) {
            lower = text.index(after: lower)
        }
        while upper > lower {
            let prev = text.index(before: upper)
            let ch = text[prev]
            if ch == "." {
                upper = prev
            } else if ch == ")" && !text[lower..<prev].contains("(") {
                upper = prev
            } else if trailingTrim.contains(ch) {
                upper = prev
            } else {
                break
            }
        }
        return lower..<upper
    }
}
