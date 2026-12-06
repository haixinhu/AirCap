import AirCapCore
import SwiftUI

@main
struct AirCapApp: App {
    @NSApplicationDelegateAdaptor(AirCapAppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            PreferencesView(preferences: AppPreferences.shared)
        }
    }
}
