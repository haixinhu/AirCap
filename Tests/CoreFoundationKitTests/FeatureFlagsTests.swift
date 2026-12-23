import CoreFoundationKit
import Foundation
import Testing

@Suite("FeatureFlags")
struct FeatureFlagsTests {
    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suiteName = "com.aircap.tests.flags.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }

    @Test("Phase 1, 2, and 3 flags default to true and Phase 4 flags default to false")
    func allFlagsDefaultValues() {
        let defaultEnabled: Set<AirCapFeatureFlag> = [
            .zeroLeakRedactionDefault,
            .translationSceneV2,
            .translationPatchInpainting,
            .translationUnifiedStreaming,
            .scrollingSlabPieceTable,
            .scrollingStreamingExport
        ]
        let flags = FeatureFlags(environment: [:], defaults: nil)
        let snap = flags.snapshot()
        #expect(snap.count == AirCapFeatureFlag.allCases.count)
        for flag in AirCapFeatureFlag.allCases {
            let expected = defaultEnabled.contains(flag)
            #expect(flag.defaultValue == expected)
            #expect(flags.isEnabled(flag) == expected)
            #expect(snap[flag] == expected)
            #expect(flag.envKey == "AIRCAP_FLAG_\(flag.rawValue.uppercased())")
            #expect(flag.defaultsKey == "aircap.flag.\(flag.rawValue)")
        }
        for flag in defaultEnabled {
            let killSwitch = FeatureFlags(
                environment: [flag.envKey: "0"],
                defaults: nil
            )
            #expect(killSwitch.isEnabled(flag) == false)
        }
    }

    @Test("Environment parsing handles true/false variants and ignores invalid values")
    func environmentParsing() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let target = AirCapFeatureFlag.scrollingSlabPieceTable
        let trueValues = ["1", "true", "TRUE", "Yes", " oN "]
        for raw in trueValues {
            let flags = FeatureFlags(
                environment: [target.envKey: raw],
                defaults: defaults
            )
            #expect(flags.isEnabled(target) == true)
        }

        let falseValues = ["0", "false", "FALSE", "nO", " off "]
        defaults.set(true, forKey: target.defaultsKey)
        for raw in falseValues {
            let flags = FeatureFlags(
                environment: [target.envKey: raw],
                defaults: defaults
            )
            #expect(flags.isEnabled(target) == false)
        }

        for invalid in ["", "maybe", "2", "enabled"] {
            let flags = FeatureFlags(
                environment: [target.envKey: invalid],
                defaults: defaults
            )
            #expect(flags.isEnabled(target) == true)
        }

        defaults.set(false, forKey: AirCapFeatureFlag.translationSceneV2.defaultsKey)
        for invalid in ["", "maybe", "2", "enabled"] {
            let flags = FeatureFlags(
                environment: [AirCapFeatureFlag.translationSceneV2.envKey: invalid],
                defaults: defaults
            )
            #expect(flags.isEnabled(.translationSceneV2) == false)
        }
    }

    @Test("Precedence is override > env > defaults > defaultValue")
    func precedenceOrder() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let flag = AirCapFeatureFlag.sessionScopedCaches
        let flagsDefault = FeatureFlags(environment: [:], defaults: defaults)
        #expect(flagsDefault.isEnabled(flag) == false)

        defaults.set(true, forKey: flag.defaultsKey)
        #expect(flagsDefault.isEnabled(flag) == true)

        let flagsEnv = FeatureFlags(environment: [flag.envKey: "false"], defaults: defaults)
        #expect(flagsEnv.isEnabled(flag) == false)

        flagsEnv.setOverride(true, for: flag)
        #expect(flagsEnv.isEnabled(flag) == true)

        flagsEnv.setOverride(false, for: flag)
        #expect(flagsEnv.isEnabled(flag) == false)

        flagsEnv.setOverride(nil, for: flag)
        #expect(flagsEnv.isEnabled(flag) == false)

        flagsEnv.setOverride(true, for: flag)
        flagsEnv.resetOverrides()
        #expect(flagsEnv.isEnabled(flag) == false)
    }

    @Test("Concurrent reads and overrides are safe under TaskGroup")
    func concurrentAccessSafety() async {
        let flags = FeatureFlags(environment: [:], defaults: nil)
        let targetFlags = Array(AirCapFeatureFlag.allCases)

        await withTaskGroup(of: Int.self) { group in
            for worker in 0..<8 {
                group.addTask {
                    var reads = 0
                    for step in 0..<200 {
                        let flag = targetFlags[(worker + step) % targetFlags.count]
                        if step % 3 == 0 {
                            flags.setOverride((worker + step) % 2 == 0, for: flag)
                        } else if step % 5 == 0 {
                            flags.setOverride(nil, for: flag)
                        }
                        _ = flags.isEnabled(flag)
                        reads += 1
                    }
                    return reads
                }
            }
            var total = 0
            for await count in group {
                total += count
            }
            #expect(total == 1600)
        }

        flags.resetOverrides()
        for flag in AirCapFeatureFlag.allCases {
            #expect(flags.isEnabled(flag) == flag.defaultValue)
        }
    }
}
