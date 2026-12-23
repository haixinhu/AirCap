import Foundation
import os

public enum AirCapFeatureFlag: String, CaseIterable, Sendable {
    case zeroLeakRedactionDefault = "zero_leak_redaction_default"
    case translationSceneV2 = "translation_scene_v2"
    case translationPatchInpainting = "translation_patch_inpainting"
    case translationUnifiedStreaming = "translation_unified_streaming"
    case scrollingSlabPieceTable = "scrolling_slab_piece_table"
    case scrollingStreamingExport = "scrolling_streaming_export"
    case sessionScopedCaches = "session_scoped_caches"
    case dualLayerInteractiveCanvas = "dual_layer_interactive_canvas"
    case observableUIState = "observable_ui_state"
    case securityScopedBookmarks = "security_scoped_bookmarks"

    public var defaultValue: Bool {
        switch self {
        case .zeroLeakRedactionDefault,
             .translationSceneV2,
             .translationPatchInpainting,
             .translationUnifiedStreaming,
             .scrollingSlabPieceTable,
             .scrollingStreamingExport:
            true
        default:
            false
        }
    }

    public var envKey: String {
        "AIRCAP_FLAG_" + rawValue.uppercased()
    }

    public var defaultsKey: String {
        "aircap.flag." + rawValue
    }
}

private final class DefaultsBox: @unchecked Sendable {
    let defaults: UserDefaults

    init(_ defaults: UserDefaults) {
        self.defaults = defaults
    }
}

public final class FeatureFlags: Sendable {
    public static let shared = FeatureFlags()

    private let environment: [String: String]
    private let defaultsBox: DefaultsBox?
    private let overridesLock: OSAllocatedUnfairLock<[AirCapFeatureFlag: Bool]>

    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults? = .standard,
        overrides: [AirCapFeatureFlag: Bool] = [:]
    ) {
        self.environment = environment
        self.defaultsBox = defaults.map(DefaultsBox.init)
        self.overridesLock = OSAllocatedUnfairLock(initialState: overrides)
    }

    public func isEnabled(_ flag: AirCapFeatureFlag) -> Bool {
        if let override = overridesLock.withLock({ $0[flag] }) {
            return override
        }
        if let rawEnv = environment[flag.envKey], let parsed = Self.parseBool(rawEnv) {
            return parsed
        }
        if let stored = defaultsBox?.defaults.object(forKey: flag.defaultsKey) as? Bool {
            return stored
        }
        return flag.defaultValue
    }

    public func setOverride(_ value: Bool?, for flag: AirCapFeatureFlag) {
        overridesLock.withLock { overrides in
            if let value {
                overrides[flag] = value
            } else {
                overrides.removeValue(forKey: flag)
            }
        }
    }

    public func resetOverrides() {
        overridesLock.withLock { $0.removeAll() }
    }

    public func snapshot() -> [AirCapFeatureFlag: Bool] {
        var result: [AirCapFeatureFlag: Bool] = [:]
        result.reserveCapacity(AirCapFeatureFlag.allCases.count)
        for flag in AirCapFeatureFlag.allCases {
            result[flag] = isEnabled(flag)
        }
        return result
    }

    static func parseBool(_ raw: String) -> Bool? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "true", "yes", "on":
            true
        case "0", "false", "no", "off":
            false
        default:
            nil
        }
    }
}
