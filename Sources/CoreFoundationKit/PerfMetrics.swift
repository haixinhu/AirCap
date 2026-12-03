import Foundation
import os

public struct PerfStat: Sendable, Equatable {
    public var count: Int
    public var lastMs: Double
    public var maxMs: Double
    public var avgMs: Double
}

public enum PerfMetrics {
    private struct Entry: Sendable {
        var count = 0
        var totalMs = 0.0
        var lastMs = 0.0
        var maxMs = 0.0
    }

    private static let logger = Logger(subsystem: "com.aircap.app", category: "perf")
    private static let storage = OSAllocatedUnfairLock<[String: Entry]>(initialState: [:])

    public static func record(_ label: String, elapsed: Duration) {
        let components = elapsed.components
        let ms = Double(components.seconds) * 1_000.0 + Double(components.attoseconds) / 1e15
        storage.withLock { map in
            var entry = map[label, default: Entry()]
            entry.count += 1
            entry.totalMs += ms
            entry.lastMs = ms
            entry.maxMs = max(entry.maxMs, ms)
            map[label] = entry
        }
        logger.debug("[perf] \(label, privacy: .public): \(String(format: "%.2f", ms), privacy: .public) ms")
    }

    public static func measure<T>(_ label: String, _ work: () throws -> T) rethrows -> T {
        let start = ContinuousClock.now
        defer { record(label, elapsed: start.duration(to: .now)) }
        return try work()
    }

    public static func measureAsync<T>(_ label: String, _ work: () async throws -> T) async rethrows -> T {
        let start = ContinuousClock.now
        defer { record(label, elapsed: start.duration(to: .now)) }
        return try await work()
    }

    public static func stat(for label: String) -> PerfStat? {
        storage.withLock { map in
            guard let entry = map[label], entry.count > 0 else { return nil }
            return PerfStat(
                count: entry.count,
                lastMs: entry.lastMs,
                maxMs: entry.maxMs,
                avgMs: entry.totalMs / Double(entry.count)
            )
        }
    }

    public static func snapshot() -> [String: PerfStat] {
        storage.withLock { map in
            map.compactMapValues { entry in
                guard entry.count > 0 else { return nil }
                return PerfStat(
                    count: entry.count,
                    lastMs: entry.lastMs,
                    maxMs: entry.maxMs,
                    avgMs: entry.totalMs / Double(entry.count)
                )
            }
        }
    }

    public static func reset() {
        storage.withLock { $0.removeAll() }
    }
}
