import AppKit
import SwiftUI

@main
struct PrismShotApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private var closeAllPinnedItem: NSMenuItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        configureStatusItem()
        let arguments = CommandLine.arguments
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            if arguments.contains("--phaseb-self-test") {
                Task { await CaptureStore.shared.runPhaseBSelfTest() }
            } else if arguments.contains("--advanced-editor-self-test") {
                Task { await CaptureStore.shared.runAdvancedEditorSelfTest() }
            } else if arguments.contains("--pin-self-test") {
                Task { await CaptureStore.shared.runPinSelfTest() }
            } else if arguments.contains("--delay-self-test") {
                Task { await CaptureStore.shared.runDelaySelfTest() }
            } else if arguments.contains("--intelligence-self-test") {
                Task { await CaptureStore.shared.runIntelligenceSelfTest() }
            } else if arguments.contains("--editor-ui-test") {
                CaptureStore.shared.loadEditorUIVerification()
            } else if arguments.contains("--editor-self-test") {
                Task { await CaptureStore.shared.runEditorSelfTest() }
            } else if arguments.contains("--stage1-self-test") {
                Task { await CaptureStore.shared.captureFullScreen() }
            } else if arguments.contains("--area-self-test") {
                Task { await CaptureStore.shared.captureArea() }
            } else if arguments.contains("--window-self-test") {
                Task { await CaptureStore.shared.captureWindow() }
            } else if arguments.contains("--repeat-self-test") {
                Task { await CaptureStore.shared.repeatPreviousRegion() }
            } else {
                CaptureStore.shared.registerHotKeys()
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if CaptureStore.shared.isEditorWindowVisible && !CaptureStore.shared.hasCompletedCurrentSession {
            CaptureStore.shared.showMainWindow()
        } else {
            Task { await CaptureStore.shared.captureArea() }
        }
        return true
    }

    private func configureStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: "PrismShot")
        let menu = NSMenu()
        menu.delegate = self
        addItem(menu, "区域截图（含取色）  ⌃⌥⌘P", "crop", #selector(captureArea))
        addItem(menu, "截图识字 (OCR)  ⌃⌥⌘O", "text.viewfinder", #selector(captureQuickOCR))
        addItem(menu, "截图翻译", "translate", #selector(captureQuickTranslate))
        menu.addItem(.separator())
        addItem(menu, "全屏截图", "display", #selector(captureFullScreen))
        addItem(menu, "窗口截图", "macwindow.on.rectangle", #selector(captureWindow))
        addItem(menu, "重复上次区域", "arrow.clockwise", #selector(repeatRegion))

        let delayItem = NSMenuItem(title: "延时截图", action: nil, keyEquivalent: "")
        delayItem.image = NSImage(systemSymbolName: "timer", accessibilityDescription: nil)
        delayItem.preferredImageVisibility = .visible
        let delayMenu = NSMenu()
        addDelayItem(delayMenu, "3 秒后截图", 3)
        addDelayItem(delayMenu, "5 秒后截图", 5)
        addDelayItem(delayMenu, "10 秒后截图", 10)
        delayItem.submenu = delayMenu
        menu.addItem(delayItem)

        menu.addItem(.separator())
        addItem(menu, "打开深度编辑器", "slider.horizontal.3", #selector(openMain))
        closeAllPinnedItem = addItem(menu, "关闭全部置顶贴图", "pin.slash", #selector(closeAllPinned))
        addItem(menu, "屏幕录制设置…", "gearshape", #selector(openScreenSettings))
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.image = NSImage(systemSymbolName: "power", accessibilityDescription: nil)
        quit.preferredImageVisibility = .visible
        menu.addItem(quit)
        item.menu = menu
        statusItem = item
    }

    @discardableResult
    private func addItem(_ menu: NSMenu, _ title: String, _ symbol: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        item.preferredImageVisibility = .visible
        menu.addItem(item)
        return item
    }

    private func addDelayItem(_ menu: NSMenu, _ title: String, _ seconds: Int) {
        let item = NSMenuItem(title: title, action: #selector(captureDelayed(_:)), keyEquivalent: "")
        item.target = self
        item.tag = seconds
        menu.addItem(item)
    }

    func menuWillOpen(_ menu: NSMenu) {
        let count = CaptureStore.shared.pinnedCount
        closeAllPinnedItem?.title = count > 0 ? "关闭全部置顶贴图 (\(count))" : "关闭全部置顶贴图"
        closeAllPinnedItem?.isEnabled = count > 0
    }

    @objc private func openMain() { CaptureStore.shared.showMainWindow() }
    @objc private func closeAllPinned() { CaptureStore.shared.closeAllPinned() }
    @objc private func captureArea() { Task { await CaptureStore.shared.captureArea() } }
    @objc private func captureQuickOCR() { Task { await CaptureStore.shared.captureQuickOCR(autoTranslate: false) } }
    @objc private func captureQuickTranslate() { Task { await CaptureStore.shared.captureQuickOCR(autoTranslate: true) } }
    @objc private func captureFullScreen() { Task { await CaptureStore.shared.captureFullScreen() } }
    @objc private func captureWindow() { Task { await CaptureStore.shared.captureWindow() } }
    @objc private func repeatRegion() { Task { await CaptureStore.shared.repeatPreviousRegion() } }
    @objc private func captureDelayed(_ sender: NSMenuItem) {
        let sec = sender.tag > 0 ? sender.tag : 3
        Task { await CaptureStore.shared.captureDelayed(seconds: sec) }
    }
    @objc private func openScreenSettings() { CaptureStore.shared.openScreenRecordingSettings() }
}
