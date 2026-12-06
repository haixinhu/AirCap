import AppKit
import Carbon.HIToolbox
import OutputAndCloudKit
import SwiftUI

public struct PreferencesView: View {
    @ObservedObject var preferences: AppPreferences
    @State private var recordingAction: HotKeyAction?
    @State private var conflictMessage: String?

    public init(preferences: AppPreferences) {
        self.preferences = preferences
    }

    public var body: some View {
        TabView {
            generalTab
                .tabItem { Label("通用", systemImage: "gearshape") }

            hotKeysTab
                .tabItem { Label("快捷键", systemImage: "command") }

            captureAndExportTab
                .tabItem { Label("截图与导出", systemImage: "square.and.arrow.down") }
        }
        .frame(width: 500, height: 390)
    }

    private var generalTab: some View {
        Form {
            Section("外观与启动") {
                Toggle("纯菜单栏模式（隐藏 Dock 图标）", isOn: $preferences.hideDockIcon)
                Toggle("开机自动启动", isOn: $preferences.launchAtLogin)
                if let err = preferences.launchAtLoginError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            Section("系统权限") {
                HStack {
                    Text("需要“屏幕与系统音频录制”权限以截取窗口与桌面内容")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("打开系统设置…") {
                        CaptureStore.shared.openScreenRecordingSettings()
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var hotKeysTab: some View {
        Form {
            Section {
                ForEach(HotKeyAction.configurableActions) { action in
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
                            onStartRecording: {
                                conflictMessage = nil
                                recordingAction = action
                            },
                            onCancelRecording: {
                                recordingAction = nil
                            },
                            onRecorded: { binding in
                                if let err = preferences.setHotKey(binding, for: action) {
                                    conflictMessage = err
                                } else {
                                    conflictMessage = nil
                                }
                                recordingAction = nil
                            },
                            onClear: {
                                _ = preferences.setHotKey(nil, for: action)
                                conflictMessage = nil
                                recordingAction = nil
                            }
                        )
                    }
                }
            } header: {
                Text("全局快捷键（点击右侧胶囊后直接按下组合键）")
            }

            if let conflictMessage {
                Section {
                    Label(conflictMessage, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                        .font(.callout)
                }
            }

            Section {
                HStack {
                    Spacer()
                    Button("恢复默认快捷键") {
                        recordingAction = nil
                        conflictMessage = nil
                        preferences.resetHotKeysToDefaults()
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onDisappear {
            recordingAction = nil
        }
    }

    private var captureAndExportTab: some View {
        Form {
            Section("窗口截图") {
                Toggle("窗口截图去除阴影", isOn: $preferences.removeWindowShadow)
            }

            Section("默认导出格式") {
                Picker("文件格式", selection: $preferences.exportFormat) {
                    Text(ImageExportFormat.png.displayName).tag(ImageExportFormat.png)
                    Text(ImageExportFormat.jpeg.displayName).tag(ImageExportFormat.jpeg)
                    Text(ImageExportFormat.heic.displayName).tag(ImageExportFormat.heic)
                }
                .pickerStyle(.menu)

                if preferences.exportFormat != .png {
                    HStack {
                        Text("压缩质量")
                        Spacer()
                        LiquidGlassCompactSlider(
                            value: $preferences.exportQuality,
                            range: 0.5...1.0,
                            symbol: "dial.medium",
                            sliderWidth: 140,
                            help: "调整 JPEG / HEIC 压缩质量",
                            readoutText: "\(Int((preferences.exportQuality * 100).rounded()))%"
                        ) { _ in }
                    }
                }
            }

            Section("自动保存与命名") {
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
                }

                TextField("文件命名模板", text: $preferences.filenameTemplate)
                let preview = ImageFilenameFormatter.format(
                    template: preferences.filenameTemplate,
                    width: 1920,
                    height: 1080,
                    format: preferences.exportFormat
                )
                Text("预览：\(preview)（支持变量 {date} {time} {width} {height}）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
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

private struct HotKeyRecorderControl: View {
    let binding: HotKeyBinding?
    let isRecording: Bool
    let onStartRecording: () -> Void
    let onCancelRecording: () -> Void
    let onRecorded: (HotKeyBinding) -> Void
    let onClear: () -> Void

    @State private var monitor: Any?

    var body: some View {
        HStack(spacing: 6) {
            Button {
                if isRecording { onCancelRecording() } else { onStartRecording() }
            } label: {
                Text(isRecording ? "请按下快捷键…" : (binding?.displayString ?? "未设置"))
                    .font(.system(size: 12, weight: .medium).monospaced())
                    .foregroundStyle(isRecording ? Color.accentColor : (binding == nil ? .secondary : .primary))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .frame(minWidth: 112)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(isRecording ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.06))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(isRecording ? Color.accentColor : Color.primary.opacity(0.14), lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)

            if binding != nil && !isRecording {
                Button(action: onClear) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("清除快捷键")
            }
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
