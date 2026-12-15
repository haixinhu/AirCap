import AppKit
import CaptureKitEngine
import SwiftUI

@MainActor
public final class PermissionOnboardingWindowController {
    public static let shared = PermissionOnboardingWindowController()

    private var window: NSWindow?
    var captureExemptWindow: NSWindow? { window }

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
            win.setContentSize(NSSize(width: 540, height: 356))
            win.center()
            window = win
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    public func close() {
        window?.close()
        window = nil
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

            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 12) {
                    stepRow(
                        number: 1,
                        text: "点击「前往系统设置」，进入「隐私与安全性 → 屏幕与系统音频录制」",
                        note: nil
                    )
                    stepRow(
                        number: 2,
                        text: "打开「AirCap」右侧开关，即可开始截图",
                        note: "若系统提示需要重启，点击「退出并重新打开」即可"
                    )
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                PermissionToggleDemoCard(isAlreadyGranted: hasPermission)
                    .frame(width: 168)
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

            HStack(spacing: 10) {
                Spacer()
                Button("稍后再说") {
                    onDismiss()
                }
                .buttonStyle(.bordered)
                .keyboardShortcut(.cancelAction)

                Button("前往系统设置") {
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
        .frame(width: 540, height: 356)
        .onAppear {
            startPolling()
        }
        .onDisappear {
            pollTask?.cancel()
            pollTask = nil
        }
    }

    private func stepRow(number: Int, text: String, note: String?) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(number)")
                .font(.caption.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(Color.accentColor, in: Circle())
            VStack(alignment: .leading, spacing: 3) {
                Text(text)
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                if let note {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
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

private struct PermissionToggleDemoCard: View {
    let isAlreadyGranted: Bool

    @State private var isDemoOn = false
    @State private var animTask: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var effectiveOn: Bool {
        isAlreadyGranted || isDemoOn
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("屏幕与系统音频录制")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Divider()
                .opacity(0.6)

            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.accentColor.opacity(0.18))
                        .frame(width: 22, height: 22)
                    Image(systemName: "camera.viewfinder")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                }

                Text("AirCap")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary)

                Spacer(minLength: 4)

                ZStack(alignment: effectiveOn ? .trailing : .leading) {
                    Capsule()
                        .fill(effectiveOn ? Color.green : Color.primary.opacity(0.18))
                        .frame(width: 34, height: 20)

                    Circle()
                        .fill(.white)
                        .shadow(color: .black.opacity(0.22), radius: 1.5, y: 0.5)
                        .overlay(
                            Circle()
                                .strokeBorder(effectiveOn && !isAlreadyGranted ? Color.accentColor.opacity(0.6) : .clear, lineWidth: 1.5)
                        )
                        .frame(width: 16, height: 16)
                        .padding(2)
                }
                .animation(
                    reduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.45, dampingFraction: 0.78),
                    value: effectiveOn
                )
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("AirCap 屏幕录制权限示例")
                .accessibilityValue(effectiveOn ? "已开启" : "已关闭")
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 10)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
        )
        .onAppear {
            startDemoLoop()
        }
        .onDisappear {
            animTask?.cancel()
            animTask = nil
        }
        .onChange(of: reduceMotion) { _, reduce in
            if reduce {
                animTask?.cancel()
                animTask = nil
                isDemoOn = true
            } else {
                startDemoLoop()
            }
        }
    }

    private func startDemoLoop() {
        animTask?.cancel()
        isDemoOn = false
        guard !reduceMotion else {
            isDemoOn = true
            return
        }
        animTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(650))
                guard !Task.isCancelled else { break }
                if !isAlreadyGranted {
                    withAnimation(.spring(response: 0.45, dampingFraction: 0.78)) {
                        isDemoOn = true
                    }
                }
                try? await Task.sleep(for: .milliseconds(1600))
                guard !Task.isCancelled else { break }
                if !isAlreadyGranted {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                        isDemoOn = false
                    }
                }
            }
        }
    }
}
