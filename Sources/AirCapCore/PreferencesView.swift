import AppKit
import CaptureKitEngine
import Carbon.HIToolbox
import OutputAndCloudKit
import SwiftUI

public enum PreferencesTab: String, CaseIterable, Identifiable, Sendable {
    case general
    case hotKeys
    case captureAndExport

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .general: "通用"
        case .hotKeys: "快捷键"
        case .captureAndExport: "截图与导出"
        }
    }

    public var symbolName: String {
        switch self {
        case .general: "gearshape"
        case .hotKeys: "keyboard"
        case .captureAndExport: "photo"
        }
    }

}

public struct AirCapSettingsView: View {
    public static let currentTabStorageKey = "aircap.settings.currentTab"

    @AppStorage(AirCapSettingsView.currentTabStorageKey) public var currentTab: PreferencesTab = .general
    @ObservedObject var preferences: AppPreferences

    public init(preferences: AppPreferences = .shared) {
        self.preferences = preferences
    }

    public var body: some View {
        TabView(selection: $currentTab) {
            GeneralSettingsView(preferences: preferences)
                .tabItem { Label(PreferencesTab.general.title, systemImage: PreferencesTab.general.symbolName) }
                .tag(PreferencesTab.general)

            HotKeysSettingsView(preferences: preferences)
                .tabItem { Label(PreferencesTab.hotKeys.title, systemImage: PreferencesTab.hotKeys.symbolName) }
                .tag(PreferencesTab.hotKeys)

            CaptureExportSettingsView(preferences: preferences)
                .tabItem { Label(PreferencesTab.captureAndExport.title, systemImage: PreferencesTab.captureAndExport.symbolName) }
                .tag(PreferencesTab.captureAndExport)
        }
        .formStyle(.grouped)
        .frame(minWidth: 450, idealWidth: 468, maxWidth: 500)
    }
}

public struct GeneralSettingsView: View {
    @ObservedObject var preferences: AppPreferences
    @AppStorage(DockIconManager.storageKey) private var dockIconStyle: DockIconStyle = .automatic
    @State private var hasScreenPermission = CaptureService.preflight()

    public init(preferences: AppPreferences) {
        self.preferences = preferences
    }

    public var body: some View {
        Form {
            Section("外观与启动") {
                Toggle("纯菜单栏模式（隐藏 Dock 图标）", isOn: $preferences.hideDockIcon)
                Picker("Dock 图标", selection: $dockIconStyle) {
                    ForEach(DockIconStyle.allCases) { style in
                        Text(style.title).tag(style)
                    }
                }
                .pickerStyle(.menu)
                .onChange(of: dockIconStyle) { _, newValue in
                    DockIconManager.shared.apply(newValue)
                }
                Toggle("开机自动启动", isOn: $preferences.launchAtLogin)
                if let err = preferences.launchAtLoginError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            Section("系统权限") {
                HStack(spacing: 10) {
                    Circle()
                        .fill(hasScreenPermission ? Color.green : Color.orange)
                        .frame(width: 8, height: 8)
                    Text(hasScreenPermission ? "屏幕录制权限已开启" : "尚未开启屏幕录制权限")
                        .font(.callout)
                        .foregroundStyle(hasScreenPermission ? Color.primary : Color.orange)
                    Spacer()
                    if !hasScreenPermission {
                        Button("查看引导…") {
                            PermissionOnboardingWindowController.shared.show()
                        }
                        .buttonStyle(.bordered)
                    }
                    Button("打开系统设置…") {
                        CaptureStore.shared.openScreenRecordingSettings()
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            hasScreenPermission = CaptureService.preflight()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            hasScreenPermission = CaptureService.preflight()
        }
    }
}

public struct HotKeysSettingsView: View {
    @ObservedObject var preferences: AppPreferences
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var recordingAction: HotKeyAction?
    @State private var errorAction: HotKeyAction?
    @State private var errorMessage: String?
    @State private var shakeTrigger = 0

    public init(preferences: AppPreferences) {
        self.preferences = preferences
    }

    public var body: some View {
        Form {
            Section {
                ForEach(HotKeyAction.configurableActions) { action in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text(action.displayTitle)
                            Spacer()
                            if let st = preferences.hotKeyStatuses[action], st != noErr {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                    .help("系统热键注册冲突 (OSStatus \(st))，可能已被其他应用占用")
                            }
                            HotKeyRecorderControl(
                                binding: preferences.hotKeys[action],
                                isRecording: recordingAction == action,
                                hasError: errorAction == action,
                                shakeTrigger: errorAction == action ? shakeTrigger : 0,
                                onStartRecording: {
                                    errorAction = nil
                                    errorMessage = nil
                                    recordingAction = action
                                },
                                onCancelRecording: {
                                    recordingAction = nil
                                },
                                onRecorded: { binding in
                                    if let err = preferences.setHotKey(binding, for: action) {
                                        if reduceMotion {
                                            withAnimation(.easeInOut(duration: 0.2)) {
                                                errorAction = action
                                                errorMessage = err
                                            }
                                        } else {
                                            errorAction = action
                                            errorMessage = err
                                            withAnimation(.easeInOut(duration: 0.28)) {
                                                shakeTrigger += 1
                                            }
                                        }
                                    } else {
                                        errorAction = nil
                                        errorMessage = nil
                                    }
                                    recordingAction = nil
                                },
                                onClear: {
                                    _ = preferences.setHotKey(nil, for: action)
                                    errorAction = nil
                                    errorMessage = nil
                                    recordingAction = nil
                                }
                            )
                        }

                        if errorAction == action, let errorMessage {
                            Text(errorMessage)
                                .font(.caption)
                                .foregroundStyle(.red)
                                .transition(.opacity)
                        }
                    }
                }
            } header: {
                Text("全局快捷键")
            }

            Section {
                HStack {
                    Text("点按右侧胶囊录入 · Esc 取消 · Delete 清除")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("恢复默认快捷键") {
                        recordingAction = nil
                        errorAction = nil
                        errorMessage = nil
                        preferences.resetHotKeysToDefaults()
                    }
                    .buttonStyle(.bordered)
                    .disabled(preferences.hotKeys == AppPreferences.defaultHotKeys)
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: recordingAction) { _, newValue in
            preferences.setHotKeyRecordingActive(newValue != nil)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            recordingAction = nil
            preferences.setHotKeyRecordingActive(false)
        }
        .onDisappear {
            recordingAction = nil
            preferences.setHotKeyRecordingActive(false)
        }
    }
}

public struct CaptureExportSettingsView: View {
    @ObservedObject var preferences: AppPreferences
    @State private var showCustomTemplate: Bool

    public init(preferences: AppPreferences) {
        self.preferences = preferences
        _showCustomTemplate = State(initialValue: preferences.filenameNamingPreset == .custom)
    }

    private var namingPresetBinding: Binding<FilenameNamingPreset> {
        Binding(
            get: {
                showCustomTemplate ? .custom : preferences.filenameNamingPreset
            },
            set: { newValue in
                switch newValue {
                case .dateTime, .dateTimeDimensions:
                    showCustomTemplate = false
                    if let template = newValue.template {
                        preferences.filenameTemplate = template
                    }
                case .custom:
                    showCustomTemplate = true
                }
            }
        )
    }

    public var body: some View {
        Form {
            Section("截图识字") {
                Toggle("截图识字成功后显示轻提示", isOn: $preferences.showQuickOCRToast)
                Text("默认静默复制到剪贴板；识别失败或未识别到文字时仍会提示")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("导出画质与格式") {
                Picker("画质预设", selection: $preferences.exportQualityPreset) {
                    ForEach(ExportQualityPreset.allCases) { preset in
                        Text(preset.displayName).tag(preset)
                    }
                }
                .pickerStyle(.menu)

                Text("超长滚动截图将自动安全降级为无损 PNG")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("保存与命名") {
                Toggle("保存时直接写入目录（跳过保存弹窗）", isOn: $preferences.autoSaveEnabled)

                HStack {
                    Text("默认目录")
                    Spacer()
                    Text((preferences.autoSaveDirectoryPath as NSString).abbreviatingWithTildeInPath)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Button("选择目录…") {
                        chooseSaveDirectory()
                    }
                    .buttonStyle(.bordered)
                }

                Picker("文件命名", selection: namingPresetBinding) {
                    ForEach(FilenameNamingPreset.allCases) { preset in
                        Text(preset.displayName).tag(preset)
                    }
                }
                .pickerStyle(.menu)

                if showCustomTemplate {
                    TextField("自定义模板", text: $preferences.filenameTemplate)
                    Text("可用变量：{date} {time} {width} {height}")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                let preview = ImageFilenameFormatter.format(
                    template: preferences.filenameTemplate,
                    width: 1920,
                    height: 1080,
                    format: preferences.exportFormat
                )
                Text("预览：\(preview)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func chooseSaveDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        if let url = preferences.autoSaveDirectoryURL {
            panel.directoryURL = url
        }
        if panel.runModal() == .OK, let url = panel.url {
            preferences.autoSaveDirectoryPath = url.path
        }
    }
}

private struct ShakeGeometryEffect: GeometryEffect {
    var animatableData: CGFloat

    func effectValue(size: CGSize) -> ProjectionTransform {
        let offset = sin(animatableData * .pi * 3) * 6
        return ProjectionTransform(CGAffineTransform(translationX: offset, y: 0))
    }
}

private struct HotKeyRecorderControl: View {
    let binding: HotKeyBinding?
    let isRecording: Bool
    let hasError: Bool
    let shakeTrigger: Int
    let onStartRecording: () -> Void
    let onCancelRecording: () -> Void
    let onRecorded: (HotKeyBinding) -> Void
    let onClear: () -> Void

    @State private var monitor: Any?

    var body: some View {
        HStack(spacing: 6) {
            recorderButton
                .modifier(ShakeGeometryEffect(animatableData: CGFloat(shakeTrigger)))

            let canClear = binding != nil && !isRecording
            Button(action: onClear) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .frame(width: 18, height: 18)
            .opacity(canClear ? 1 : 0)
            .allowsHitTesting(canClear)
            .help("清除快捷键")
        }
        .onChange(of: isRecording) { _, active in
            if active {
                installMonitor()
            } else {
                removeMonitor()
            }
        }
        .onDisappear {
            removeMonitor()
        }
    }

    @ViewBuilder
    private var recorderButton: some View {
        let borderColor: Color = hasError
            ? .red.opacity(0.85)
            : (isRecording ? Color.accentColor : Color.primary.opacity(0.16))
        let fillColor: Color = hasError
            ? .red.opacity(0.10)
            : (isRecording ? Color.accentColor.opacity(0.12) : Color(nsColor: .controlBackgroundColor))

        Button {
            if isRecording { onCancelRecording() } else { onStartRecording() }
        } label: {
            Text(isRecording ? "请按下快捷键…" : (binding?.displayString ?? "未设置"))
                .font(.system(size: 12, weight: .medium).monospaced())
                .foregroundStyle(hasError ? Color.red : (isRecording ? Color.accentColor : (binding == nil ? .secondary : .primary)))
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .frame(minWidth: 112)
                .background(fillColor, in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(borderColor, lineWidth: isRecording || hasError ? 1.2 : 0.75)
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func installMonitor() {
        removeMonitor()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == UInt16(kVK_Escape) {
                onCancelRecording()
                return nil
            }
            if event.keyCode == UInt16(kVK_Delete) || event.keyCode == UInt16(kVK_ForwardDelete) {
                onClear()
                return nil
            }
            let carbonMods = HotKeyBinding.carbonModifiers(from: event.modifierFlags)
            let candidate = HotKeyBinding(keyCode: UInt32(event.keyCode), carbonModifiers: carbonMods)
            onRecorded(candidate)
            return nil
        }
    }

    private func removeMonitor() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }
}
