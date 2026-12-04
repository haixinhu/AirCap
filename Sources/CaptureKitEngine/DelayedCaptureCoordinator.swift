import AppKit
import Foundation
import SwiftUI

@MainActor
public final class DelayedCaptureCoordinator {
    private var panel: CountdownPanel?, cancelled = false
    public init() {}

    public func capture(after seconds: Int, screen: NSScreen) async throws -> CapturedImage {
        guard seconds > 0 else { throw CaptureError.invalidDelay }
        cancelled = false
        let panel = CountdownPanel(screen: screen) { [weak self] in self?.cancel() }
        self.panel = panel; panel.orderFrontRegardless()
        do {
            for rem in stride(from: seconds, through: 1, by: -1) {
                if cancelled { throw CaptureError.cancelled }
                panel.updateRemaining(rem); try await Task.sleep(for: .seconds(1))
            }
            if cancelled { throw CaptureError.cancelled }
            panel.close(); self.panel = nil; try await Task.sleep(for: .milliseconds(200))
            if cancelled { throw CaptureError.cancelled }
            return try await CaptureService.captureDisplay(id: (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0)
        } catch { panel.close(); self.panel = nil; throw error }
    }

    public func cancel() { cancelled = true; panel?.close(); panel = nil }
}

@MainActor
private final class CountdownModel: ObservableObject {
    @Published var remainingSeconds = 0
}

private struct CountdownHUDView: View {
    @ObservedObject var model: CountdownModel
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "timer").font(.system(size: 15.5, weight: .semibold)).foregroundStyle(Color.accentColor)
            Text("\(model.remainingSeconds) 秒后截图")
                .font(.system(size: 14, weight: .semibold).monospacedDigit())
            Button("取消", action: onCancel).buttonStyle(.glass).controlSize(.small)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .glassEffect(.regular, in: .capsule)
        .padding(6)
        .fixedSize()
    }
}

@MainActor
private final class CountdownPanel: NSPanel {
    private let model = CountdownModel()
    private let targetScreen: NSScreen

    init(screen: NSScreen, onCancel: @escaping () -> Void) {
        self.targetScreen = screen
        let hosting = NSHostingView(rootView: CountdownHUDView(model: model, onCancel: onCancel))
        hosting.wantsLayer = true; hosting.layer?.backgroundColor = NSColor.clear.cgColor
        super.init(contentRect: NSRect(origin: .zero, size: hosting.fittingSize), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .floating; collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isOpaque = false; backgroundColor = .clear; hasShadow = true; contentView = hosting
        reposition()
    }

    func updateRemaining(_ seconds: Int) {
        model.remainingSeconds = seconds
        contentView?.layoutSubtreeIfNeeded()
        if let size = contentView?.fittingSize { setContentSize(size) }
        reposition()
    }

    private func reposition() {
        let vis = targetScreen.visibleFrame
        setFrameOrigin(NSPoint(x: vis.midX - frame.width / 2, y: vis.midY - frame.height / 2))
    }
}
