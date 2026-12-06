import AppKit
import CaptureKitEngine
import SwiftUI

@MainActor
public final class PermissionOnboardingWindowController {
    public static let shared = PermissionOnboardingWindowController()

    private var window: NSWindow?

    private init() {}

    public func show() {
        if window == nil {
            let view = PermissionOnboardingView(
                onDismiss: { [weak self] in self?.close() }
            )
            let host = NSHostingController(rootView: view)
            let win = NSWindow(contentViewController: host)
            win.styleMask = [.titled, .closable, .fullSizeContentView]
            win.titlebarAppearsTransparent = true
            win.titleVisibility = .hidden
            win.isReleasedWhenClosed = false
            win.setContentSize(NSSize(width: 460, height: 350))
            win.center()
            window = win
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    public func close() {
        window?.close()
    }
}

private struct PermissionOnboardingView: View {
    let onDismiss: () -> Void

    @State private var hasPermission = CaptureService.preflight()
    @State private var pollTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color.accentColor.opacity(0.16))
                        .frame(width: 52, height: 52)
                    Image(systemName: "camera.viewfinder")
                        .font(.system(size: 26, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("开启屏幕录制权限")
                        .font(.title2.weight(.semibold))
                    Text("AirCap 100% 本地离线运行，截图与识字仅在你的 Mac 上处理，绝不上传任何图像数据。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                stepRow(number: 1, text: "点击下方按钮前往「系统设置 → 隐私与安全性 → 屏幕与系统音频录制」")
                stepRow(number: 2, text: "开启「AirCap」开关即可立即开始截图")
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
            )

            HStack(spacing: 8) {
                Circle()
                    .fill(hasPermission ? Color.green : Color.orange)
                    .frame(width: 8, height: 8)
                Text(hasPermission ? "已获得权限，现在可以开始截图" : "等待在系统设置中开启权限…")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(hasPermission ? .green : .secondary)
                Spacer()
            }

            Spacer(minLength: 4)

            HStack {
                Spacer()
                Button("稍后再说") {
                    onDismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button("开启屏幕录制权限") {
                    _ = CaptureService.requestPermission()
                    CaptureStore.shared.openScreenRecordingSettings()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 28)
        .padding(.bottom, 22)
        .frame(width: 460, height: 350)
        .onAppear {
            startPolling()
        }
        .onDisappear {
            pollTask?.cancel()
            pollTask = nil
        }
    }

    private func stepRow(number: Int, text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(number)")
                .font(.caption.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(Color.accentColor, in: Circle())
            Text(text)
                .font(.callout)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func startPolling() {
        pollTask?.cancel()
        hasPermission = CaptureService.preflight()
        pollTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { break }
                let granted = CaptureService.preflight()
                if granted != hasPermission {
                    hasPermission = granted
                }
                if granted {
                    try? await Task.sleep(for: .milliseconds(800))
                    guard !Task.isCancelled else { break }
                    onDismiss()
                    break
                }
            }
        }
    }
}
