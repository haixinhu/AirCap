import Foundation

public enum BarcodeLinkPolicy {
    public static func validatedWebURL(from payload: String) -> URL? {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.isEmpty else {
            return nil
        }
        return url
    }

    public static func displaySummary(for payload: String, maxLength: Int = 46) -> String {
        let singleLine = payload
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard singleLine.count > maxLength, maxLength > 3 else {
            return singleLine
        }
        let endIndex = singleLine.index(singleLine.startIndex, offsetBy: maxLength - 1)
        return String(singleLine[..<endIndex]) + "…"
    }
}
