import Foundation

public struct ResolvedBookmark: Sendable {
    public let url: URL
    public let isStale: Bool
    public let usedSecurityScope: Bool

    public init(url: URL, isStale: Bool, usedSecurityScope: Bool) {
        self.url = url
        self.isStale = isStale
        self.usedSecurityScope = usedSecurityScope
    }
}

public enum SecurityScopedBookmarkStore {
    public static func createBookmarkData(for url: URL) throws -> Data {
        do {
            return try url.bookmarkData(
                options: .withSecurityScope,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        } catch {
            return try url.bookmarkData(
                options: [],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        }
    }

    public static func resolveBookmarkData(_ data: Data) throws -> ResolvedBookmark {
        var isStale = false
        do {
            let url = try URL(
                resolvingBookmarkData: data,
                options: .withSecurityScope,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            return ResolvedBookmark(url: url, isStale: isStale, usedSecurityScope: true)
        } catch {
            var fallbackStale = false
            let url = try URL(
                resolvingBookmarkData: data,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &fallbackStale
            )
            return ResolvedBookmark(url: url, isStale: fallbackStale, usedSecurityScope: false)
        }
    }

    public static func withScopedAccess<T>(to url: URL, _ body: (URL) throws -> T) rethrows -> T {
        let started = url.startAccessingSecurityScopedResource()
        defer {
            if started {
                url.stopAccessingSecurityScopedResource()
            }
        }
        return try body(url)
    }

    public static func withScopedAccess<T>(
        to url: URL,
        isolation: isolated (any Actor)? = #isolation,
        _ body: (URL) async throws -> T
    ) async rethrows -> T {
        let started = url.startAccessingSecurityScopedResource()
        defer {
            if started {
                url.stopAccessingSecurityScopedResource()
            }
        }
        return try await body(url)
    }
}
