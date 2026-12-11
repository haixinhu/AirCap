import AppKit
import SwiftUI

@MainActor
public final class PreferencesWindowController: NSObject, NSToolbarDelegate {
    public static let shared = PreferencesWindowController()

    private var window: NSWindow?
    private var hostingController: NSHostingController<AnyView>?
    public private(set) var activeTab: PreferencesTab = .general

    public var windowForTesting: NSWindow? { window }
    var captureExemptWindow: NSWindow? { window }

    private override init() {
        super.init()
    }

    @discardableResult
    public func configureWindowIfNeeded() -> NSWindow {
        if let window {
            return window
        }
        let host = NSHostingController(rootView: makeView(for: activeTab))
        let win = NSWindow(contentViewController: host)
        win.styleMask = [.titled, .closable]
        win.toolbarStyle = .preference
        win.isReleasedWhenClosed = false

        let toolbar = NSToolbar(identifier: "AirCapPreferencesToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        win.toolbar = toolbar

        self.window = win
        self.hostingController = host

        selectTab(.general, animated: false)
        win.center()
        return win
    }

    public func show() {
        let isNew = (window == nil)
        let win = configureWindowIfNeeded()
        if isNew {
            selectTab(.general, animated: false)
        }
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    public func close() {
        window?.close()
        window = nil
        hostingController = nil
    }

    public func selectTab(_ tab: PreferencesTab, animated: Bool = true) {
        let win = configureWindowIfNeeded()
        activeTab = tab
        win.title = tab.title
        win.toolbar?.selectedItemIdentifier = tab.toolbarIdentifier
        hostingController?.rootView = makeView(for: tab)

        let targetContentSize = tab.contentSize
        let currentFrame = win.frame
        let newFrameSize = win.frameRect(forContentRect: NSRect(origin: .zero, size: targetContentSize)).size
        let newOriginY = currentFrame.maxY - newFrameSize.height
        let targetFrame = NSRect(
            x: currentFrame.origin.x,
            y: newOriginY,
            width: newFrameSize.width,
            height: newFrameSize.height
        )
        win.setFrame(targetFrame, display: true, animate: animated && win.isVisible)
    }

    private func makeView(for tab: PreferencesTab) -> AnyView {
        switch tab {
        case .general:
            AnyView(GeneralSettingsView(preferences: AppPreferences.shared))
        case .hotKeys:
            AnyView(HotKeysSettingsView(preferences: AppPreferences.shared))
        case .captureAndExport:
            AnyView(CaptureExportSettingsView(preferences: AppPreferences.shared))
        }
    }

    @objc private func selectTabFromToolbar(_ sender: NSToolbarItem) {
        guard let tab = PreferencesTab.allCases.first(where: { $0.toolbarIdentifier == sender.itemIdentifier }) else {
            return
        }
        selectTab(tab, animated: true)
    }

    public func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        PreferencesTab.allCases.map(\.toolbarIdentifier)
    }

    public func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        PreferencesTab.allCases.map(\.toolbarIdentifier)
    }

    public func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        PreferencesTab.allCases.map(\.toolbarIdentifier)
    }

    public func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        guard let tab = PreferencesTab.allCases.first(where: { $0.toolbarIdentifier == itemIdentifier }) else {
            return nil
        }
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        item.label = tab.title
        item.paletteLabel = tab.title
        item.image = NSImage(systemSymbolName: tab.symbolName, accessibilityDescription: tab.title)
        item.target = self
        item.action = #selector(selectTabFromToolbar(_:))
        return item
    }
}
