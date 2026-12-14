import AppKit
import Observation

public enum DockIconStyle: String, CaseIterable, Identifiable, Sendable {
    case automatic
    case light
    case dark

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .automatic: "跟随系统"
        case .light: "浅色图标"
        case .dark: "深色图标"
        }
    }
}

@MainActor
@Observable
public final class DockIconManager {
    public static let storageKey = "aircap.dockIconStyle"
    public static let shared = DockIconManager()

    public private(set) var selectedStyle: DockIconStyle

    @ObservationIgnored
    private var observerTokens: [NSObjectProtocol] = []

    private init() {
        let raw = UserDefaults.standard.string(forKey: Self.storageKey)
        self.selectedStyle = raw.flatMap(DockIconStyle.init(rawValue:)) ?? .automatic

        let didLaunchToken = NotificationCenter.default.addObserver(
            forName: NSApplication.didFinishLaunchingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.restore()
            }
        }

        let didBecomeActiveToken = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.restore()
            }
        }

        let themeToken = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.selectedStyle == .automatic else { return }
                self.applyCurrentIcon()
            }
        }

        observerTokens = [didLaunchToken, didBecomeActiveToken, themeToken]
    }

    public static func resolvedIconName(for style: DockIconStyle, isDarkAppearance: Bool) -> String {
        switch style {
        case .automatic:
            isDarkAppearance ? "AppIconDark" : "AppIcon"
        case .light:
            "AppIcon"
        case .dark:
            "AppIconDark"
        }
    }

    public func apply(_ style: DockIconStyle) {
        UserDefaults.standard.set(style.rawValue, forKey: Self.storageKey)
        selectedStyle = style
        applyCurrentIcon()
    }

    public func restore() {
        let raw = UserDefaults.standard.string(forKey: Self.storageKey)
        selectedStyle = raw.flatMap(DockIconStyle.init(rawValue:)) ?? .automatic
        applyCurrentIcon()
    }

    private func applyCurrentIcon() {
        let app = NSApplication.shared
        let isDark = app.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let iconName = Self.resolvedIconName(for: selectedStyle, isDarkAppearance: isDark)
        app.applicationIconImage = NSImage(named: iconName) ?? NSImage(named: "AppIcon")
    }
}
