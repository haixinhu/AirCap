import AppKit
import CaptureKitEngine
import ImageProcessingKit
import VisionIntelKit

@MainActor
open class AirCapAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem?, closeAllPinnedItem: NSMenuItem?
    private var permissionWarningItem: NSMenuItem?, permissionWarningSeparator: NSMenuItem?
    private var hotKeyMenuItems: [HotKeyAction: NSMenuItem] = [:]
    private var appearanceObservation: NSKeyValueObservation?
    public var launchSelfTestHandler: (([String]) -> Bool)?

    public override init() { super.init() }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        StripDiskStagingBuffer.cleanupLegacyStagingDirectories()
        let prefs = AppPreferences.shared
        NSApp.setActivationPolicy(prefs.hideDockIcon ? .accessory : .regular)
        prefs.onDockVisibilityChanged = { hide in
            NSApp.setActivationPolicy(hide ? .accessory : .regular)
        }
        prefs.onHotKeysChanged = { [weak self] in
            CaptureStore.shared.registerHotKeys()
            self?.syncMenuHotKeys()
        }
        configureStatusItem()
        syncMenuHotKeys()
        syncAppIconForAppearance()
        appearanceObservation = NSApp.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.syncAppIconForAppearance() }
        }
        let args = CommandLine.arguments
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            if self?.launchSelfTestHandler?(args) == true { return }
            CaptureStore.shared.registerHotKeys()
            Task(priority: .utility) { try? await Task.sleep(for: .seconds(1.5)); await OCRService.prewarm() }
        }
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if CaptureStore.shared.isEditorWindowVisible && !CaptureStore.shared.hasCompletedCurrentSession { CaptureStore.shared.showMainWindow() }
        else { Task { await CaptureStore.shared.captureArea() } }
        return true
    }

    private func syncAppIconForAppearance() {
        let isDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let name = isDark ? "AppIconDark" : "AppIcon"
        if let url = Bundle.main.url(forResource: name, withExtension: "icns") ?? Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let icon = NSImage(contentsOf: url) {
            NSApp.applicationIconImage = icon
        }
    }

    private func loadMenuBarIcon() -> NSImage? {
        let targetSize = NSSize(width: 18, height: 18)
        let composite = NSImage(size: targetSize)
        for name in ["MenuBarIcon", "MenuBarIcon@2x", "MenuBarIcon@3x"] {
            if let url = Bundle.main.url(forResource: name, withExtension: "png"),
               let data = try? Data(contentsOf: url),
               let rep = NSBitmapImageRep(data: data) {
                rep.size = targetSize
                composite.addRepresentation(rep)
            }
        }
        if !composite.representations.isEmpty {
            composite.isTemplate = true
            composite.accessibilityDescription = "AirCap 轻截"
            return composite
        }
        return NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: "AirCap 轻截")
    }

    private func configureStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = loadMenuBarIcon()
        let menu = NSMenu(); menu.delegate = self

        let warn = NSMenuItem(title: "需要开启屏幕录制权限…", action: #selector(openPermissionGuide), keyEquivalent: "")
        warn.target = self
        let warnConfig = NSImage.SymbolConfiguration(paletteColors: [.systemOrange])
        warn.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(warnConfig)
        warn.preferredImageVisibility = .visible
        warn.isHidden = CaptureService.preflight()
        menu.addItem(warn)
        permissionWarningItem = warn

        let warnSep = NSMenuItem.separator()
        warnSep.isHidden = warn.isHidden
        menu.addItem(warnSep)
        permissionWarningSeparator = warnSep

        hotKeyMenuItems[.captureArea] = addItem(menu, "区域截图（含取色）", "crop", #selector(captureArea))
        hotKeyMenuItems[.quickOCR] = addItem(menu, "截图识字 / 翻译", "text.viewfinder", #selector(captureQuickOCR))
        menu.addItem(.separator())
        hotKeyMenuItems[.captureFullScreen] = addItem(menu, "全屏截图", "display", #selector(captureFullScreen))
        hotKeyMenuItems[.captureWindow] = addItem(menu, "窗口截图", "macwindow.on.rectangle", #selector(captureWindow))
        hotKeyMenuItems[.captureScrolling] = addItem(menu, "滚动长截图", "arrow.up.and.down.text.horizontal", #selector(captureScrolling))

        let delayItem = NSMenuItem(title: "延时截图", action: nil, keyEquivalent: "")
        delayItem.image = NSImage(systemSymbolName: "timer", accessibilityDescription: nil); delayItem.preferredImageVisibility = .visible
        let delayMenu = NSMenu()
        for sec in [3, 5, 10] {
            let sub = NSMenuItem(title: "\(sec) 秒后截图", action: #selector(captureDelayed(_:)), keyEquivalent: "")
            sub.target = self; sub.tag = sec; delayMenu.addItem(sub)
        }
        delayItem.submenu = delayMenu; menu.addItem(delayItem); menu.addItem(.separator())
        addItem(menu, "打开深度编辑器", "slider.horizontal.3", #selector(openMain))
        closeAllPinnedItem = addItem(menu, "关闭全部置顶贴图", "pin.slash", #selector(closeAllPinned))
        closeAllPinnedItem?.isHidden = true
        addItem(menu, "偏好设置…", "gearshape", #selector(openPreferences), key: ",", modifiers: [.command])
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit); item.menu = menu; statusItem = item
    }

    @discardableResult
    private func addItem(_ menu: NSMenu, _ title: String, _ symbol: String, _ action: Selector, key: String = "", modifiers: NSEvent.ModifierFlags = []) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers; item.target = self
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil); item.preferredImageVisibility = .visible
        menu.addItem(item); return item
    }

    private func syncMenuHotKeys() {
        let bindings = AppPreferences.shared.hotKeys
        for (action, item) in hotKeyMenuItems {
            if let binding = bindings[action], !binding.menuKeyEquivalent.isEmpty {
                item.keyEquivalent = binding.menuKeyEquivalent
                item.keyEquivalentModifierMask = binding.menuModifierFlags
            } else {
                item.keyEquivalent = ""
                item.keyEquivalentModifierMask = []
            }
        }
    }

    public func menuWillOpen(_ menu: NSMenu) {
        let hasPermission = CaptureService.preflight()
        permissionWarningItem?.isHidden = hasPermission
        permissionWarningSeparator?.isHidden = hasPermission

        let count = CaptureStore.shared.pinnedCount
        closeAllPinnedItem?.isHidden = (count == 0)
        if count > 0 {
            closeAllPinnedItem?.title = "关闭全部置顶贴图 (\(count))"
        }
    }

    @objc private func openMain() { CaptureStore.shared.showMainWindow() }
    @objc private func closeAllPinned() { CaptureStore.shared.closeAllPinned() }
    @objc private func captureArea() { Task { await CaptureStore.shared.captureArea() } }
    @objc private func captureQuickOCR() { Task { await CaptureStore.shared.captureQuickOCR(autoTranslate: false) } }
    @objc private func captureFullScreen() { Task { await CaptureStore.shared.captureFullScreen() } }
    @objc private func captureWindow() { Task { await CaptureStore.shared.captureWindow() } }
    @objc private func captureScrolling() { Task { await CaptureStore.shared.captureScrolling() } }
    @objc private func captureDelayed(_ sender: NSMenuItem) { Task { await CaptureStore.shared.captureDelayed(seconds: sender.tag > 0 ? sender.tag : 3) } }
    @objc private func openPreferences() { PreferencesWindowController.shared.show() }
    @objc private func openPermissionGuide() { PermissionOnboardingWindowController.shared.show() }
}
