import AppKit
import Foundation

@MainActor
public final class DelayedCaptureCoordinator {
    private var panel: CountdownPanel?
    private var cancelled = false

    public init() {}

    public func capture(after seconds: Int, screen: NSScreen) async throws -> CapturedImage {
        guard seconds > 0 else { throw CaptureError.invalidDelay }
        cancelled = false
        let panel = CountdownPanel(screen: screen) { [weak self] in self?.cancel() }
        self.panel = panel
        panel.orderFrontRegardless()

        do {
            for remaining in stride(from: seconds, through: 1, by: -1) {
                try checkCancellation()
                panel.updateRemaining(remaining)
                try await Task.sleep(for: .seconds(1))
            }
            try checkCancellation()
            panel.close()
            self.panel = nil
            try await Task.sleep(for: .milliseconds(200))
            try checkCancellation()
            return try await CaptureService.captureDisplay(id: displayID(for: screen))
        } catch {
            panel.close()
            self.panel = nil
            throw error
        }
    }

    public func cancel() {
        cancelled = true
        panel?.close()
        panel = nil
    }

    private func checkCancellation() throws {
        if cancelled { throw CaptureError.cancelled }
    }

    private func displayID(for screen: NSScreen) -> CGDirectDisplayID {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }
}

@MainActor
private final class CountdownPanel: NSPanel {
    private let label = NSTextField(labelWithString: "")
    private let onCancel: () -> Void

    init(screen: NSScreen, onCancel: @escaping () -> Void) {
        self.onCancel = onCancel
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 150),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isOpaque = false
        backgroundColor = .clear

        let glass = NSGlassEffectView()
        glass.style = .regular
        glass.cornerRadius = 22
        let container = NSView()
        glass.contentView = container
        contentView = glass

        label.font = .systemFont(ofSize: 22, weight: .semibold)
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        let cancel = NSButton(title: "取消截图", target: self, action: #selector(cancelTapped))
        cancel.bezelStyle = .rounded
        cancel.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(label)
        container.addSubview(cancel)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            label.topAnchor.constraint(equalTo: container.topAnchor, constant: 32),
            cancel.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            cancel.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -24)
        ])
        setFrameCentered(on: screen)
    }

    func updateRemaining(_ seconds: Int) {
        label.stringValue = "\(seconds) 秒后截图"
    }

    @objc private func cancelTapped() {
        onCancel()
    }

    private func setFrameCentered(on screen: NSScreen) {
        let size = frame.size
        setFrameOrigin(NSPoint(
            x: screen.visibleFrame.midX - size.width / 2,
            y: screen.visibleFrame.midY - size.height / 2
        ))
    }
}
