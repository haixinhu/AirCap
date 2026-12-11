import AirCapCore
import SwiftUI

@main
struct AirCapVerifyApp: App {
    @NSApplicationDelegateAdaptor(VerifyAppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}

@MainActor
final class VerifyAppDelegate: AirCapAppDelegate {
    override init() {
        super.init()
        launchSelfTestHandler = { arguments in
            if arguments.contains("--phaseb-self-test") {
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
}
