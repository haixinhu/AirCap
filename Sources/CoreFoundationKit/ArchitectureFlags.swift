import Darwin
import Foundation
import os

public enum ArchitectureFlags: Sendable {
    public static let observableEditorKey = "AIRCAP_ARCH_OBSERVABLE_EDITOR"
    public static let unifiedCanvasKey = "AIRCAP_ARCH_UNIFIED_CANVAS"
    public static let scopedCachesKey = "AIRCAP_ARCH_SCOPED_CACHES"
    public static let typedAnnotationKey = "AIRCAP_ARCH_TYPED_ANNOTATION"
    public static let scrollingV3FacadeKey = "AIRCAP_ARCH_SCROLLING_V3_FACADE"

    @TaskLocal public static var overrides: [String: Bool] = [:]

    private static let runtimeDefaultsLock = OSAllocatedUnfairLock(initialState: [String: Bool]())

    public static func setRuntimeDefault(_ value: Bool?, forKey key: String) {
        runtimeDefaultsLock.withLock { state in
            if let value {
                state[key] = value
            } else {
                state.removeValue(forKey: key)
            }
        }
    }

    public static func clearRuntimeDefaults() {
        runtimeDefaultsLock.withLock { $0.removeAll() }
    }

    private static func envBool(_ key: String) -> Bool? {
        guard let cStr = getenv(key) else {
            return nil
        }
        let raw = String(cString: cStr)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        switch raw {
        case "1", "true", "yes":
            return true
        case "0", "false", "no":
            return false
        default:
            return nil
        }
    }

    private static func flagValue(_ key: String) -> Bool? {
        if let overridden = overrides[key] {
            return overridden
        }
        if let envValue = envBool(key) {
            return envValue
        }
        return runtimeDefaultsLock.withLock { $0[key] }
    }

    public static var observableEditorEnabled: Bool { flagValue(observableEditorKey) ?? true }
    public static var unifiedCanvasEnabled: Bool { flagValue(unifiedCanvasKey) ?? true }
    public static var scopedCachesEnabled: Bool { flagValue(scopedCachesKey) ?? true }
    public static var typedAnnotationEnabled: Bool { flagValue(typedAnnotationKey) ?? false }
    public static var scrollingV3FacadeEnabled: Bool { flagValue(scrollingV3FacadeKey) ?? false }

    public static func withOverrides<T>(
        _ values: [String: Bool],
        operation: () throws -> T
    ) rethrows -> T {
        var merged = overrides
        for (key, value) in values {
            merged[key] = value
        }
        return try $overrides.withValue(merged, operation: operation)
    }

    nonisolated(nonsending) public static func withOverrides<T: Sendable>(
        _ values: [String: Bool],
        operation: nonisolated(nonsending) () async throws -> T
    ) async rethrows -> T {
        var merged = overrides
        for (key, value) in values {
            merged[key] = value
        }
        return try await $overrides.withValue(merged, operation: operation)
    }
}
