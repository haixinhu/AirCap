import AppKit
import CoreFoundationKit
import Foundation
import SwiftUI

public struct DelayedCaptureTarget: Sendable, Equatable {
    public let displayID: CGDirectDisplayID
    public let localCGRect: ScreenRect?
    public let screenRect: NSRect?
    public let scale: Double

    public init(displayID: CGDirectDisplayID, localCGRect: ScreenRect?, screenRect: NSRect?, scale: Double) {
        self.displayID = displayID
        self.localCGRect = localCGRect
        self.screenRect = screenRect
        self.scale = scale
    }
}

@MainActor
public final class DelayedCaptureCoordinator {
    private var panel: CountdownPanel?
    private var borderPanel: DelayedRegionBorderPanel?
    private var keyMonitor: Any?
    private var cancelled = false

    public init() {}

    public static func hudOrigin(hudSize: NSSize, selectionRect: NSRect?, visibleFrame: NSRect) -> NSPoint {
        let margin: CGFloat = 8
        let minX = visibleFrame.minX + margin
        let maxX = max(minX, visibleFrame.maxX - hudSize.width - margin)
        let minY = visibleFrame.minY + margin
        let maxY = max(minY, visibleFrame.maxY - hudSize.height - margin)

        guard let sel = selectionRect else {
            return NSPoint(
                x: max(minX, min(maxX, visibleFrame.midX - hudSize.width / 2)),
                y: max(minY, min(maxY, visibleFrame.midY - hudSize.height / 2))
            )
        }

        let gap: CGFloat = 12
        let x = max(minX, min(maxX, sel.midX - hudSize.width / 2))
        let aboveY = sel.maxY + gap
        if aboveY + hudSize.height <= visibleFrame.maxY - margin {
            return NSPoint(x: x, y: aboveY)
        }
        let belowY = sel.minY - hudSize.height - gap
        if belowY >= visibleFrame.minY + margin {
            return NSPoint(x: x, y: belowY)
        }
        return NSPoint(
            x: max(minX, min(maxX, visibleFrame.midX - hudSize.width / 2)),
            y: max(minY, min(maxY, visibleFrame.midY - hudSize.height / 2))
        )
    }

    public func capture(after seconds: Int, screen: NSScreen) async throws -> CapturedImage {
        try await capture(after: seconds, screen: screen, displayID: nil, localRect: nil, selectionScreenRect: nil)
    }

    public func capture(
        after seconds: Int,
        screen: NSScreen,
        displayID: CGDirectDisplayID? = nil,
        localRect: ScreenRect? = nil,
        selectionScreenRect: NSRect? = nil
    ) async throws -> CapturedImage {
        guard seconds > 0 else { throw CaptureError.invalidDelay }
        cancelled = false

        if let selectionScreenRect {
            let border = DelayedRegionBorderPanel(selectionScreenRect: selectionScreenRect)
            borderPanel = border
            border.orderFrontRegardless()
        }

        let panel = CountdownPanel(screen: screen, selectionRect: selectionScreenRect) { [weak self] in self?.cancel() }
        self.panel = panel
        panel.orderFrontRegardless()

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                self?.cancel()
                return nil
            }
            return event
        }

        let targetDisplayID = displayID
            ?? ((screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0)

        do {
            for rem in stride(from: seconds, through: 1, by: -1) {
                if cancelled { throw CaptureError.cancelled }
                panel.updateRemaining(rem)
                try await Task.sleep(for: .seconds(1))
            }
            if cancelled { throw CaptureError.cancelled }
            cleanupPanelsAndMonitor()
            try await Task.sleep(for: .milliseconds(200))
            if cancelled { throw CaptureError.cancelled }
            return try await CaptureService.captureDisplayRegion(id: targetDisplayID, localRect: localRect)
        } catch {
            cleanupPanelsAndMonitor()
            throw error
        }
    }

    public func cancel() {
        cancelled = true
        cleanupPanelsAndMonitor()
    }

    private func cleanupPanelsAndMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        panel?.close()
        panel = nil
        borderPanel?.close()
        borderPanel = nil
    }
}

@MainActor
private final class CountdownModel: ObservableObject {
    @Published var remainingSeconds = 0
}

private struct CountdownHUDView: View {
    @ObservedObject var model: CountdownModel
    let onCancel: () -> Void

    var body: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 12) {
                Image(systemName: "timer")
                    .font(.system(size: 15.5, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text("\(model.remainingSeconds) 秒后截图")
                    .font(.system(size: 14, weight: .semibold).monospacedDigit())
                Button("取消", action: onCancel)
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.primary.opacity(0.10), in: Capsule())
                    .contentShape(Capsule())
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .glassEffect(.regular, in: .capsule)
        }
        .padding(6)
        .fixedSize()
    }
}

private final class DelayedRegionBorderView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let insetRect = bounds.insetBy(dx: 2, dy: 2)
        guard insetRect.width > 2, insetRect.height > 2 else { return }
        let path = NSBezierPath(roundedRect: insetRect, xRadius: 4, yRadius: 4)
        NSColor.controlAccentColor.withAlphaComponent(0.92).setStroke()
        path.lineWidth = 2.0
        path.setLineDash([6, 4], count: 2, phase: 0)
        path.stroke()
    }
}

@MainActor
private final class DelayedRegionBorderPanel: NSPanel {
    init(selectionScreenRect: NSRect) {
        let frame = selectionScreenRect.insetBy(dx: -3, dy: -3)
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        contentView = DelayedRegionBorderView()
    }
}

@MainActor
private final class CountdownPanel: NSPanel {
    private let model = CountdownModel()
    private let targetScreen: NSScreen
    private let selectionRect: NSRect?

    init(screen: NSScreen, selectionRect: NSRect?, onCancel: @escaping () -> Void) {
        self.targetScreen = screen
        self.selectionRect = selectionRect
        let hosting = NSHostingView(rootView: CountdownHUDView(model: model, onCancel: onCancel))
        hosting.wantsLayer = true; hosting.layer?.backgroundColor = NSColor.clear.cgColor
        super.init(contentRect: NSRect(origin: .zero, size: hosting.fittingSize), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .floating; collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        contentView = hosting
        reposition()
    }

    func updateRemaining(_ seconds: Int) {
        model.remainingSeconds = seconds
        contentView?.layoutSubtreeIfNeeded()
        if let size = contentView?.fittingSize { setContentSize(size) }
        reposition()
    }

    private func reposition() {
        let origin = DelayedCaptureCoordinator.hudOrigin(
            hudSize: frame.size,
            selectionRect: selectionRect,
            visibleFrame: targetScreen.visibleFrame
        )
        setFrameOrigin(origin)
    }
}
