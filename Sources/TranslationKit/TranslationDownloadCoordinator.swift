import SwiftUI
@preconcurrency import Translation

@MainActor
public final class TranslationDownloadCoordinator: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var continuation: CheckedContinuation<Bool, Never>?

    public override init() {}

    public func prepare(source: Locale.Language, target: Locale.Language) async -> Bool {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            let content = TranslationDownloadView(source: source, target: target) { [weak self] success in
                Task { @MainActor in
                    self?.complete(success)
                }
            }
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 380, height: 150),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            window.title = "准备翻译语言包"
            window.contentView = NSHostingView(rootView: content)
            window.delegate = self
            window.center()
            window.makeKeyAndOrderFront(nil)
            self.window = window
        }
    }

    private func complete(_ success: Bool) {
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume(returning: success)
        window?.close()
        window = nil
    }

    public func windowWillClose(_ notification: Notification) {
        complete(false)
    }
}

private struct TranslationDownloadView: View {
    let source: Locale.Language
    let target: Locale.Language
    let onComplete: @Sendable (Bool) -> Void
    @State private var configuration: TranslationSession.Configuration?

    var body: some View {
        VStack(spacing: 14) {
            Text("需要准备翻译语言包后才能继续")
                .font(.headline)
            Text("将使用 Apple 系统界面准备所需语言；准备完成后会自动重试翻译。")
                .font(.caption)
                .foregroundStyle(.secondary)
            ProgressView()
                .controlSize(.small)
        }
        .padding(22)
        .onAppear {
            if configuration == nil {
                configuration = TranslationSession.Configuration(
                    source: source,
                    target: target
                )
            }
        }
        .translationTask(configuration) { session in
            do {
                try await session.prepareTranslation()
                onComplete(true)
            } catch {
                onComplete(false)
            }
        }
    }
}
