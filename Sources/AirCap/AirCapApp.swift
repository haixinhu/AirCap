import AirCapCore
import SwiftUI

@main
struct AirCapApp: App {
    @NSApplicationDelegateAdaptor(AirCapAppDelegate.self) private var appDelegate

    @MainActor
    init() {
        DockIconManager.shared.restore()
    }

    var body: some Scene {
        Settings {
            AirCapSettingsView()
        }
    }
}
