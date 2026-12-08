import SwiftUI
@preconcurrency import Translation

@MainActor
public final class TranslationDownloadCoordinator: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var continuations: [CheckedContinuation<Bool, Never>] = []
    private var activePair: (source: String, target: String)?
    internal var windowFactory: ((Locale.Language, Locale.Language, @escaping @Sendable (Bool) -> Void) -> NSWindow)?

    public override init() {}

    public func prepare(source: Locale.Language, target: Locale.Language) async -> Bool {
        let pair = (source: source.minimalIdentifier, target: target.minimalIdentifier)
        if let activePair {
            if activePair == pair {
                window?.makeKeyAndOrderFront(nil)
                return await withCheckedContinuation { continuation in
                    continuations.append(continuation)
                }
            }
            window?.makeKeyAndOrderFront(nil)
            return false
        }

        return await withCheckedContinuation { continuation in
            self.activePair = pair
            self.continuations.append(continuation)
            let onComplete: @Sendable (Bool) -> Void = { [weak self] success in
                Task { @MainActor in
                    self?.complete(success)
                }
            }
            let created = windowFactory?(source, target, onComplete)
                ?? Self.makeDefaultWindow(source: source, target: target, onComplete: onComplete)
            created.isReleasedWhenClosed = false
            created.delegate = self
            created.makeKeyAndOrderFront(nil)
            self.window = created
        }
    }

    private static func makeDefaultWindow(
        source: Locale.Language,
        target: Locale.Language,
        onComplete: @escaping @Sendable (Bool) -> Void
    ) -> NSWindow {
        let content = TranslationDownloadView(source: source, target: target, onComplete: onComplete)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 150),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "准备翻译语言包"
        window.contentView = NSHostingView(rootView: content)
        window.center()
        return window
    }

    private func complete(_ success: Bool) {
        guard !continuations.isEmpty || window != nil || activePair != nil else { return }
        let pending = continuations
        continuations.removeAll()
        activePair = nil

        let existingWindow = window
        window = nil
        existingWindow?.delegate = nil
        existingWindow?.close()

        for continuation in pending {
            continuation.resume(returning: success)
        }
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
