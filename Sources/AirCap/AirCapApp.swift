import AirCapCore
import SwiftUI

@main
struct AirCapApp: App {
    @AppStorage(DockIconManager.storageKey) private var dockIconStyle: DockIconStyle = .automatic

    @MainActor
    init() {
        DockIconManager.shared.apply(dockIconStyle)
        AirCapAppBootstrap.shared.configureProductionHDRRuntime()
        AirCapAppBootstrap.shared.start()
    }

    var body: some Scene {
        MenuBarExtra {
            AirCapMenuBarContent()
        } label: {
            AirCapMenuBarLabel()
        }

        Settings {
            AirCapSettingsView()
        }
        .windowResizability(.contentSize)
    }
}
