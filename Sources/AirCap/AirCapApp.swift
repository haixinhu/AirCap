import AirCapCore
import SwiftUI

@main
struct AirCapApp: App {
    @AppStorage(DockIconManager.storageKey) private var dockIconStyle: DockIconStyle = .automatic
    private let environment: AppEnvironment
    private let bootstrap: AirCapAppBootstrap

    @MainActor
    init() {
        let env = AppEnvironment.shared
        self.environment = env
        self.bootstrap = AirCapAppBootstrap.shared
        env.dockIconManager.apply(dockIconStyle)
        bootstrap.configureProductionHDRRuntime()
        bootstrap.start()
    }

    var body: some Scene {
        MenuBarExtra {
            AirCapMenuBarContent(environment: environment)
        } label: {
            AirCapMenuBarLabel()
        }

        Settings {
            AirCapSettingsView(environment: environment)
        }
        .windowResizability(.contentSize)
    }
}
