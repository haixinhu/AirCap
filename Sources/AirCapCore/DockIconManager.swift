import AppKit
import SwiftUI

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
public final class DockIconManager {
    static let storageKey = "aircap.dockIconStyle"
    public static let shared = DockIconManager()

    @AppStorage(DockIconManager.storageKey) public private(set) var selectedStyle: DockIconStyle = .automatic
    private var activationObserver: NSObjectProtocol?

    private init() {
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.restore()
            }
        }
    }

    public func set(_ style: DockIconStyle) {
        selectedStyle = style
        restore()
    }

    public func restore() {
        let isDark = selectedStyle == .dark || (selectedStyle == .automatic
            && NSApplication.shared.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
        NSApplication.shared.applicationIconImage = NSImage(named: isDark ? "AppIconDark" : "AppIcon")
            ?? NSImage(named: "AppIcon")
    }
}
