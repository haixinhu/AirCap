import Foundation
import SwiftUI

@MainActor
public final class AppEnvironment {
    public static let shared: AppEnvironment = {
        let env = AppEnvironment(
            preferences: .shared,
            dockIconManager: .shared,
            onboarding: .shared,
            captureStore: .shared
        )
        env.onboarding.onOpenScreenRecordingSettings = { [weak store = env.captureStore] in
            store?.openScreenRecordingSettings()
        }
        return env
    }()

    public let preferences: AppPreferences
    public let dockIconManager: DockIconManager
    public let onboarding: PermissionOnboardingWindowController
    public let captureStore: CaptureStore

    public init(
        preferences: AppPreferences,
        dockIconManager: DockIconManager,
        onboarding: PermissionOnboardingWindowController,
        captureStore: CaptureStore
    ) {
        self.preferences = preferences
        self.dockIconManager = dockIconManager
        self.onboarding = onboarding
        self.captureStore = captureStore
    }

    public convenience init(
        defaults: UserDefaults = .standard,
        manageSystemServices: Bool = true
    ) {
        let preferences = AppPreferences(defaults: defaults, manageSystemServices: manageSystemServices)
        let dockIconManager = DockIconManager(defaults: defaults, manageSystemAppearance: manageSystemServices)
        let onboarding = PermissionOnboardingWindowController()
        let captureStore = CaptureStore(preferences: preferences, onboarding: onboarding)
        onboarding.onOpenScreenRecordingSettings = { [weak captureStore] in
            captureStore?.openScreenRecordingSettings()
        }
        self.init(
            preferences: preferences,
            dockIconManager: dockIconManager,
            onboarding: onboarding,
            captureStore: captureStore
        )
    }
}

private struct AppEnvironmentKey: EnvironmentKey {
    nonisolated static let defaultValue: AppEnvironment? = nil
}

public extension EnvironmentValues {
    @MainActor
    var appEnvironment: AppEnvironment {
        get { self[AppEnvironmentKey.self] ?? .shared }
        set { self[AppEnvironmentKey.self] = newValue }
    }
}
