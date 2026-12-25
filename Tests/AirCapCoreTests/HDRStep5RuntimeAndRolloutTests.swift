@testable import AirCapCore
import CoreFoundationKit
import Foundation
import OutputAndCloudKit
import Testing

@Suite(.serialized)
@MainActor
struct HDRStep5RuntimeAndRolloutTests {
    @Test
    func runtimeDefaultsRespectPrecedenceAndEmergencyKillSwitch() {
        defer { HDRFeatureFlags.clearRuntimeDefaults() }
        HDRFeatureFlags.clearRuntimeDefaults()

        #expect(!HDRFeatureFlags.pipelineEnabled)
        #expect(!HDRFeatureFlags.captureEnabled)
        #expect(!HDRFeatureFlags.renderEnabled)
        #expect(!HDRFeatureFlags.displayEnabled)
        #expect(!HDRFeatureFlags.exportEnabled)
        #expect(!HDRFeatureFlags.metalBackdropEnabled)

        HDRFeatureFlags.setRuntimeDefault(true, forKey: HDRFeatureFlags.pipelineKey)
        #expect(HDRFeatureFlags.pipelineEnabled)
        #expect(HDRFeatureFlags.captureEnabled)
        #expect(HDRFeatureFlags.renderEnabled)
        #expect(HDRFeatureFlags.displayEnabled)
        #expect(HDRFeatureFlags.exportEnabled)
        #expect(HDRFeatureFlags.metalBackdropEnabled)

        HDRFeatureFlags.withOverrides([HDRFeatureFlags.captureKey: false]) {
            #expect(!HDRFeatureFlags.captureEnabled)
            #expect(HDRFeatureFlags.renderEnabled)
            #expect(HDRFeatureFlags.displayEnabled)
            #expect(HDRFeatureFlags.exportEnabled)
            #expect(HDRFeatureFlags.metalBackdropEnabled)
        }

        HDRFeatureFlags.withOverrides([HDRFeatureFlags.pipelineKey: false]) {
            #expect(!HDRFeatureFlags.pipelineEnabled)
            #expect(!HDRFeatureFlags.captureEnabled)
            #expect(!HDRFeatureFlags.renderEnabled)
            #expect(!HDRFeatureFlags.displayEnabled)
            #expect(!HDRFeatureFlags.exportEnabled)
            #expect(!HDRFeatureFlags.metalBackdropEnabled)
        }

        HDRFeatureFlags.clearRuntimeDefaults()
        #expect(!HDRFeatureFlags.pipelineEnabled)
        #expect(!HDRFeatureFlags.metalBackdropEnabled)
    }

    @Test
    func productionHDRRuntimePersistsHEICAndDowngradesCleanlyWhenDisabled() throws {
        let suiteName = "com.aircap.tests.hdr5.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer {
            AirCapAppBootstrap.shared.resetProductionHDRRuntimeForTesting()
            defaults.removePersistentDomain(forName: suiteName)
        }

        let initialPrefs = AppPreferences(defaults: defaults, manageSystemServices: false)
        #expect(initialPrefs.hdrEnabled)

        AirCapAppBootstrap.shared.configureProductionHDRRuntime(defaults: defaults)
        #expect(HDRFeatureFlags.pipelineEnabled)
        #expect(HDRFeatureFlags.metalBackdropEnabled)
        #expect(ImageExportFormat.allCases == [.png, .jpeg, .heic])

        let prefs = AppPreferences(defaults: defaults, manageSystemServices: false)
        prefs.exportFormat = .heic
        #expect(prefs.exportFormat == .heic)
        #expect(abs(prefs.exportQuality - 0.88) < 1e-6)

        let reloadedEnabled = AppPreferences(defaults: defaults, manageSystemServices: false)
        #expect(reloadedEnabled.hdrEnabled)
        #expect(reloadedEnabled.exportFormat == .heic)
        #expect(abs(reloadedEnabled.exportQuality - 0.88) < 1e-6)

        prefs.onHDREnabledChanged = { enabled in
            HDRFeatureFlags.setRuntimeDefault(enabled, forKey: HDRFeatureFlags.pipelineKey)
            if !enabled && prefs.exportFormat == .heic {
                prefs.exportFormat = .jpeg
            }
        }
        prefs.hdrEnabled = false
        #expect(!HDRFeatureFlags.pipelineEnabled)
        #expect(ImageExportFormat.allCases == [.png, .jpeg])
        #expect(prefs.exportFormat == .jpeg)
        #expect(abs(prefs.exportQuality - 0.88) < 1e-6)

        let reloadedDisabled = AppPreferences(defaults: defaults, manageSystemServices: false)
        #expect(!reloadedDisabled.hdrEnabled)
        #expect(reloadedDisabled.exportFormat == .jpeg)
    }
}
