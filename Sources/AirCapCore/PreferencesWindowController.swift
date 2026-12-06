import AppKit
import SwiftUI

@MainActor
public final class PreferencesWindowController {
    public static let shared = PreferencesWindowController()

    private var window: NSWindow?

    private init() {}

    public func show() {
        if window == nil {
            let win = NSWindow(
                contentViewController: NSHostingController(rootView: PreferencesView(preferences: AppPreferences.shared))
            )
            win.styleMask = [.titled, .closable]
            win.title = "AirCap 偏好设置"
            win.isReleasedWhenClosed = false
            win.center()
            window = win
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
