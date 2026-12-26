import AppKit
import CaptureKitEngine
import Carbon.HIToolbox
import CoreFoundationKit
import ImageProcessingKit
import OutputAndCloudKit
import SwiftUI

@MainActor
public final class AirCapAppBootstrap {
    public static let shared = AirCapAppBootstrap(environment: .shared)

    public let environment: AppEnvironment
    private var hasStarted = false
    private var isProductionHDRRuntimeConfigured = false
    private var didLaunchObserver: NSObjectProtocol?

    public init(environment: AppEnvironment) {
        self.environment = environment
    }

    isolated deinit {
        if let didLaunchObserver {
            NotificationCenter.default.removeObserver(didLaunchObserver)
        }
    }

    public func configureProductionHDRRuntime(defaults: UserDefaults = .standard) {
        isProductionHDRRuntimeConfigured = true
        let hdrEnabled = defaults.object(forKey: AppPreferences.hdrEnabledStorageKey) as? Bool ?? true
        HDRPolicy.setRuntimeEnabled(hdrEnabled)
        HDRPolicy.setRuntimeMetalBackdropEnabled(true)
        if HDRPolicy.current.allowsMetalBackdrop {
            MetalRenderContext.shared.prewarmAsync()
        }
    }

    #if DEBUG
    internal func resetProductionHDRRuntimeForTesting() {
        isProductionHDRRuntimeConfigured = false
        HDRPolicy.clearRuntimeDefaults()
    }
    #endif

    public func start(launchSelfTestHandler: (@MainActor @Sendable ([String]) -> Bool)? = nil) {
        guard !hasStarted else { return }
        hasStarted = true

        didLaunchObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didFinishLaunchingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleDidFinishLaunching(launchSelfTestHandler: launchSelfTestHandler)
            }
        }
    }

    private func handleDidFinishLaunching(launchSelfTestHandler: (@MainActor @Sendable ([String]) -> Bool)?) {
        if let didLaunchObserver {
            NotificationCenter.default.removeObserver(didLaunchObserver)
            self.didLaunchObserver = nil
        }

        StripDiskStagingBuffer.cleanupLegacyStagingDirectories()

        let prefs = environment.preferences
        let captureStore = environment.captureStore
        NSApp.setActivationPolicy(prefs.hideDockIcon ? .accessory : .regular)
        prefs.onDockVisibilityChanged = { hide in
            NSApp.setActivationPolicy(hide ? .accessory : .regular)
        }
        if isProductionHDRRuntimeConfigured {
            prefs.onHDREnabledChanged = { [weak prefs] enabled in
                HDRPolicy.setRuntimeEnabled(enabled)
                if enabled && HDRPolicy.current.allowsMetalBackdrop {
                    MetalRenderContext.shared.prewarmAsync()
                } else if !enabled && prefs?.exportFormat == .heic {
                    prefs?.exportFormat = .jpeg
                }
            }
        }
        prefs.onHotKeysChanged = { [weak captureStore] in
            captureStore?.registerHotKeys()
        }

        environment.dockIconManager.restore()

        let args = CommandLine.arguments
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak captureStore] in
            if launchSelfTestHandler?(args) == true {
                return
            }
            captureStore?.registerHotKeys()
        }
    }
}

public extension HotKeyBinding {
    var swiftUIKeyboardShortcut: KeyboardShortcut? {
        let equivalent = menuKeyEquivalent
        guard equivalent.count == 1, let character = equivalent.first else {
            return nil
        }
        var modifiers: SwiftUI.EventModifiers = []
        if (carbonModifiers & UInt32(controlKey)) != 0 {
            modifiers.insert(.control)
        }
        if (carbonModifiers & UInt32(optionKey)) != 0 {
            modifiers.insert(.option)
        }
        if (carbonModifiers & UInt32(shiftKey)) != 0 {
            modifiers.insert(.shift)
        }
        if (carbonModifiers & UInt32(cmdKey)) != 0 {
            modifiers.insert(.command)
        }
        return KeyboardShortcut(KeyEquivalent(character), modifiers: modifiers)
    }
}

public struct AirCapMenuBarLabel: View {
    public init() {}

    public var body: some View {
        Group {
            if let image = Self.loadMenuBarIcon() {
                Image(nsImage: image)
            } else {
                Image(systemName: "camera.viewfinder")
            }
        }
        .accessibilityLabel("AirCap · 轻截")
    }

    private static func loadMenuBarIcon() -> NSImage? {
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
            composite.accessibilityDescription = "AirCap · 轻截"
            return composite
        }
        return nil
    }
}

public struct AirCapMenuBarContent: View {
    private let environment: AppEnvironment
    @ObservedObject private var captureStore: CaptureStore
    @ObservedObject private var preferences: AppPreferences
    @Environment(\.openSettings) private var openSettings
    @State private var hasScreenPermission = CaptureService.preflight()

    public init(environment: AppEnvironment = .shared) {
        self.environment = environment
        self._captureStore = ObservedObject(wrappedValue: environment.captureStore)
        self._preferences = ObservedObject(wrappedValue: environment.preferences)
    }

    public var body: some View {
        Group {
            if !hasScreenPermission {
                Button {
                    environment.onboarding.show()
                } label: {
                    Label("需要开启屏幕录制权限…", systemImage: "exclamationmark.triangle.fill")
                }
                Divider()
            }

            hotKeyMenuButton("区域截图", systemImage: "rectangle.dashed", action: .captureArea) {
                Task { await captureStore.captureArea() }
            }
            hotKeyMenuButton("截图识字", systemImage: "text.viewfinder", action: .quickOCR) {
                Task { await captureStore.captureQuickOCR() }
            }
            hotKeyMenuButton("截图翻译", systemImage: "translate", action: .quickTranslate) {
                Task { await captureStore.captureQuickTranslate() }
            }

            Divider()

            hotKeyMenuButton("全屏截图", systemImage: "display", action: .captureFullScreen) {
                Task { await captureStore.captureFullScreen() }
            }
            hotKeyMenuButton("窗口截图", systemImage: "macwindow.on.rectangle", action: .captureWindow) {
                Task { await captureStore.captureWindow() }
            }
            hotKeyMenuButton("滚动长截图", systemImage: "arrow.up.and.down.text.horizontal", action: .captureScrolling) {
                Task { await captureStore.captureScrolling() }
            }

            Menu {
                ForEach([3, 5, 10], id: \.self) { sec in
                    Button("\(sec) 秒后截图") {
                        Task { await captureStore.captureDelayed(seconds: sec) }
                    }
                }
            } label: {
                Label("延时截图", systemImage: "timer")
            }

            Divider()

            Button {
                captureStore.showMainWindow()
            } label: {
                Label("打开编辑器", systemImage: "slider.horizontal.3")
            }

            if captureStore.pinnedCount > 0 {
                Button {
                    captureStore.closeAllPinned()
                } label: {
                    Label("关闭全部置顶贴图 (\(captureStore.pinnedCount))", systemImage: "pin.slash")
                }
            }

            Button {
                NSApp.activate(ignoringOtherApps: true)
                openSettings()
            } label: {
                Label("设置…", systemImage: "gearshape")
            }
            .keyboardShortcut(",", modifiers: .command)

            Divider()

            Button {
                NSApplication.shared.terminate(nil)
            } label: {
                Text("退出")
            }
            .keyboardShortcut("q", modifiers: .command)
        }
        .onAppear {
            hasScreenPermission = CaptureService.preflight()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            hasScreenPermission = CaptureService.preflight()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            hasScreenPermission = CaptureService.preflight()
        }
    }

    @ViewBuilder
    private func hotKeyMenuButton(
        _ title: String,
        systemImage: String,
        action: HotKeyAction,
        perform: @escaping () -> Void
    ) -> some View {
        let button = Button(action: perform) {
            Label(title, systemImage: systemImage)
        }
        if let shortcut = preferences.hotKeys[action]?.swiftUIKeyboardShortcut {
            button.keyboardShortcut(shortcut)
        } else {
            button
        }
    }
}
