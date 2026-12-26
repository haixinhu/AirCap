import AppKit
import Carbon.HIToolbox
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
public final class GlobalEscapeHotKeyMonitor {
    private nonisolated let signature: OSType
    private nonisolated let hotKeyID: UInt32
    private let onEscape: @MainActor () -> Void
    private var globalMonitor: Any?
    private var hotKeyRef: EventHotKeyRef?
    private var eventHandler: EventHandlerRef?

    public var isActive: Bool {
        hotKeyRef != nil || globalMonitor != nil || eventHandler != nil
    }

    public init(
        signature: OSType,
        hotKeyID: UInt32 = 1,
        onEscape: @escaping @MainActor () -> Void
    ) {
        self.signature = signature
        self.hotKeyID = hotKeyID
        self.onEscape = onEscape
    }

    isolated deinit {
        uninstall()
    }

    public func install() {
        guard !isActive else { return }
        var spec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        var handlerRef: EventHandlerRef?
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, ctx in
                guard let ctx, let event else { return OSStatus(eventNotHandledErr) }
                var eventHotKeyID = EventHotKeyID()
                let paramStatus = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &eventHotKeyID
                )
                let owner = Unmanaged<GlobalEscapeHotKeyMonitor>.fromOpaque(ctx).takeUnretainedValue()
                guard paramStatus == noErr,
                      eventHotKeyID.signature == owner.signature,
                      eventHotKeyID.id == owner.hotKeyID else {
                    return OSStatus(eventNotHandledErr)
                }
                Task { @MainActor [weak owner] in
                    owner?.onEscape()
                }
                return noErr
            },
            1,
            &spec,
            Unmanaged.passUnretained(self).toOpaque(),
            &handlerRef
        )

        var registeredRef: EventHotKeyRef?
        let regStatus: OSStatus
        if installStatus == noErr {
            let id = EventHotKeyID(signature: signature, id: hotKeyID)
            regStatus = RegisterEventHotKey(
                UInt32(kVK_Escape),
                0,
                id,
                GetApplicationEventTarget(),
                0,
                &registeredRef
            )
        } else {
            regStatus = installStatus
        }

        if installStatus == noErr, regStatus == noErr, let registeredRef {
            eventHandler = handlerRef
            hotKeyRef = registeredRef
        } else {
            if let handlerRef {
                RemoveEventHandler(handlerRef)
            }
            globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard event.keyCode == UInt16(kVK_Escape) else { return }
                Task { @MainActor [weak self] in
                    self?.onEscape()
                }
            }
        }
    }

    public func uninstall() {
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
            self.globalMonitor = nil
        }
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        if let eventHandler {
            RemoveEventHandler(eventHandler)
            self.eventHandler = nil
        }
    }
}

@MainActor
public final class DelayedCaptureCoordinator {
    private var panel: CountdownPanel?
    private var borderPanel: DelayedRegionBorderPanel?
    private var localKeyMonitor: Any?
    private lazy var globalEscapeMonitor = GlobalEscapeHotKeyMonitor(
        signature: Self.escapeHotKeySignature,
        hotKeyID: Self.escapeHotKeyID
    ) { [weak self] in
        _ = self?.handleEscapeKeyEvent()
    }
    private var sleepTask: Task<Void, any Error>?
    private var isSessionActive = false
    private var isCountdownActive = false
    private var cancelled = false
    private var sessionToken: UInt64 = 0

    private nonisolated static let escapeHotKeySignature = OSType(0x41434443)
    private nonisolated static let escapeHotKeyID: UInt32 = 1

    public init() {}

    #if DEBUG
    var hasActiveEscapeMonitorsForTesting: Bool {
        localKeyMonitor != nil || globalEscapeMonitor.isActive
    }
    #endif

    isolated deinit {
        cleanupPanelsAndMonitor()
    }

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
        guard !isSessionActive else { throw CaptureError.sessionAlreadyActive }
        guard seconds > 0 else { throw CaptureError.invalidDelay }
        isSessionActive = true
        sessionToken &+= 1
        let activeToken = sessionToken
        defer { isSessionActive = false }
        cleanupPanelsAndMonitor()
        cancelled = false
        isCountdownActive = true

        if let selectionScreenRect {
            let border = DelayedRegionBorderPanel(selectionScreenRect: selectionScreenRect)
            borderPanel = border
            border.orderFrontRegardless()
        }

        let panel = CountdownPanel(screen: screen, selectionRect: selectionScreenRect) { [weak self] in self?.cancel() }
        self.panel = panel
        panel.orderFrontRegardless()

        installEscapeMonitors()

        let targetDisplayID = displayID
            ?? ((screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0)

        return try await withTaskCancellationHandler {
            do {
                for rem in stride(from: seconds, through: 1, by: -1) {
                    if cancelled || Task.isCancelled { throw CaptureError.cancelled }
                    panel.updateRemaining(rem)
                    let stepSleep = Task { try await Task.sleep(for: .seconds(1)) }
                    sleepTask = stepSleep
                    do {
                        try await stepSleep.value
                    } catch {
                        sleepTask = nil
                        if cancelled || Task.isCancelled || error is CancellationError {
                            throw CaptureError.cancelled
                        }
                        throw error
                    }
                    sleepTask = nil
                }
                if cancelled || Task.isCancelled { throw CaptureError.cancelled }
                cleanupPanelsAndMonitor()
                try await Task.sleep(for: .milliseconds(200))
                if cancelled || Task.isCancelled { throw CaptureError.cancelled }
                return try await CaptureService.captureDisplayRegion(id: targetDisplayID, localRect: localRect)
            } catch is CancellationError {
                cleanupPanelsAndMonitor()
                throw CaptureError.cancelled
            } catch {
                cleanupPanelsAndMonitor()
                throw error
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelIfMatching(token: activeToken)
            }
        }
    }

    private func cancelIfMatching(token: UInt64) {
        guard sessionToken == token, isSessionActive else { return }
        cancel()
    }

    @discardableResult
    func handleEscapeKeyEvent() -> Bool {
        guard isCountdownActive, !cancelled else { return false }
        cancel()
        return true
    }

    public func cancel() {
        cancelled = true
        cleanupPanelsAndMonitor()
    }

    private func installEscapeMonitors() {
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == UInt16(kVK_Escape), self?.handleEscapeKeyEvent() == true {
                return nil
            }
            return event
        }
        globalEscapeMonitor.install()
    }

    private func cleanupPanelsAndMonitor() {
        isCountdownActive = false
        sleepTask?.cancel()
        sleepTask = nil
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
        globalEscapeMonitor.uninstall()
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
