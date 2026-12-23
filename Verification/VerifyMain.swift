import AirCapCore
import SwiftUI

@main
struct AirCapVerifyApp: App {
    @MainActor
    init() {
        AirCapAppBootstrap.shared.start { arguments in
            if arguments.contains("--perf-benchmark") {
                Task { await runPerfBenchmark() }
                return true
            } else if arguments.contains("--scrolling-memory-audit") {
                Task { await runScrollingMemoryAuditCLI() }
                return true
            } else if arguments.contains("--build-real-corpus") {
                Task { await runBuildRealCorpus() }
                return true
            } else if arguments.contains("--translation-stage50-probe") {
                Task { await runStage50VisualProbe() }
                return true
            } else if arguments.contains("--translation-stage35-calibration") {
                Task { await runStage35SentinelCalibration() }
                return true
            } else if arguments.contains("--translation-stage3-probe") {
                Task { await runStage3TranslationProbe() }
                return true
            } else if arguments.contains("--translation-stage2-probe") {
                Task { await runStage2TranslationProbe() }
                return true
            } else if arguments.contains("--translation-stage0-probe") {
                Task { await runStage0TranslationProbe() }
                return true
            } else if arguments.contains("--phaseb-self-test") {
                Task { await CaptureStore.shared.runPhaseBSelfTest() }
                return true
            } else if arguments.contains("--advanced-editor-self-test") {
                Task { await CaptureStore.shared.runAdvancedEditorSelfTest() }
                return true
            } else if arguments.contains("--pin-self-test") {
                Task { await CaptureStore.shared.runPinSelfTest() }
                return true
            } else if arguments.contains("--delay-self-test") {
                Task { await CaptureStore.shared.runDelaySelfTest() }
                return true
            } else if arguments.contains("--intelligence-self-test") {
                Task { await CaptureStore.shared.runIntelligenceSelfTest() }
                return true
            } else if arguments.contains("--scrolling-production-baseline") {
                Task { await CaptureStore.shared.runScrollingProductionBaseline() }
                return true
            } else if arguments.contains("--scrolling-benchmark") {
                Task { await CaptureStore.shared.runScrollingBenchmarkSelfTest() }
                return true
            } else if arguments.contains("--strip-sigkill-helper") {
                Task { await runStripSigkillHelper() }
                return true
            }
            return false
        }
    }

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}
