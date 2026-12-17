import AnnotationEditorKit
import AppKit
import CaptureKitEngine
import Carbon.HIToolbox
import Combine
import CoreFoundationKit
import CoreImage
import Foundation
import OutputAndCloudKit
import QuartzCore
import SwiftUI
import VisionIntelKit
import VisionKit

enum InteractiveCaptureOutcome {
    case copy(CapturedImage, EditorStore), save(CapturedImage, EditorStore), pin(CapturedImage, EditorStore, NSRect)
    case deepEdit(CapturedImage, EditorStore), startScrolling(ScrollingCaptureTarget), copiedColor(String), cancelled
}

struct QuickRegionResult { let captured: CapturedImage; let screenRect: NSRect }

struct QuickTranslateOverlayResult: Sendable {
    let blocks: [TranslatedTextBlock]
    let translatedText: String
}

enum QuickTranslateOutcome: Sendable {
    case dismissed
    case copied(String)
    case copiedImage(CGImage, Double)
    case empty
    case failed(String)
}

@MainActor
final class CaptureSessionController {
    struct ColorCopyPanelState: Sendable {
        let isVisible: Bool
        let containsMouse: Bool
        let isAnnotating: Bool
        let isQuickTranslating: Bool
        let isWindowMode: Bool
        let hasSelection: Bool
    }

    enum TestSessionMode: Sendable {
        case scrolling
        case quickArea
        case quickTranslate
        case delayedArea
        case interactiveArea
    }

    nonisolated static func shouldShowLoupe(
        isAnnotating: Bool,
        isQuickTranslating: Bool,
        isWindowMode: Bool
    ) -> Bool {
        !isAnnotating && !isQuickTranslating && !isWindowMode
    }

    nonisolated static func shouldAllowColorCopyShortcut(
        isAnnotating: Bool,
        isQuickTranslating: Bool,
        isWindowMode: Bool,
        hasSelection: Bool
    ) -> Bool {
        shouldShowLoupe(
            isAnnotating: isAnnotating,
            isQuickTranslating: isQuickTranslating,
            isWindowMode: isWindowMode
        ) && !hasSelection
    }

    nonisolated static func activeColorCopyPanelIndex(in panels: [ColorCopyPanelState]) -> Int? {
        guard !panels.contains(where: { $0.isAnnotating || $0.isQuickTranslating }) else {
            return nil
        }
        return panels.firstIndex { panel in
            panel.isVisible
                && panel.containsMouse
                && shouldAllowColorCopyShortcut(
                    isAnnotating: panel.isAnnotating,
                    isQuickTranslating: panel.isQuickTranslating,
                    isWindowMode: panel.isWindowMode,
                    hasSelection: panel.hasSelection
                )
        }
    }

    nonisolated static func validIntersection(_ rect: CGRect?, with bounds: CGRect) -> CGRect? {
        guard let rect,
              !rect.isNull,
              !rect.isInfinite,
              !bounds.isNull,
              !bounds.isInfinite,
              rect.origin.x.isFinite,
              rect.origin.y.isFinite,
              rect.width.isFinite,
              rect.height.isFinite,
              bounds.origin.x.isFinite,
              bounds.origin.y.isFinite,
              bounds.width.isFinite,
              bounds.height.isFinite else {
            return nil
        }
        let inter = rect.intersection(bounds)
        guard !inter.isNull,
              !inter.isEmpty,
              inter.origin.x.isFinite,
              inter.origin.y.isFinite,
              inter.width.isFinite,
              inter.height.isFinite,
              inter.width > 0,
              inter.height > 0 else {
            return nil
        }
        return inter
    }

    func makeInlineEditorViewForTesting(image: CGImage, scale: Double) -> (view: AreaSelectionView, editor: EditorStore) {
        let normalizedScale = max(1.0, scale)
        let frame = ScreenRect(
            x: 0,
            y: 0,
            width: Double(image.width) / normalizedScale,
            height: Double(image.height) / normalizedScale
        )
        let view = AreaSelectionView(
            snapshot: nil,
            image: image,
            scale: normalizedScale,
            cgFrame: frame,
            displayID: 0,
            mode: .interactiveArea
        )
        let rect = NSRect(x: 0, y: 0, width: frame.width, height: frame.height)
        view.frame = rect
        let captured = CapturedImage(image: image, scale: normalizedScale, displayID: nil, sourceName: "选区截图", elapsed: nil)
        view.beginInlineAnnotation(captured: captured, rect: rect)
        let store = view.editor!
        return (view, store)
    }

    nonisolated static var isRunningUnderAutomatedTests: Bool {
        let info = ProcessInfo.processInfo
        let name = info.processName.lowercased()
        if name.contains("testing-helper") || name == "xctest" || name.contains("swiftpm-testing") {
            return true
        }
        return info.environment["XCTestConfigurationFilePath"] != nil
            || info.environment["AIRCAP_DISABLE_LIVE_CAPTURE_OVERLAY"] == "1"
    }

    static var overlayLevelForTesting: NSWindow.Level { CapturePanel.overlayLevel }
    static var inspectorLevelForTesting: NSWindow.Level { CapturePanel.inspectorLevel }

    static func makeCapturePanelForTesting(screen: NSScreen, contentView: NSView, onCancel: @escaping () -> Void) -> NSPanel {
        let panel = CapturePanel(screen: screen, contentView: contentView)
        panel.onCancel = onCancel
        return panel
    }

    private nonisolated static let escapeHotKeySignature = OSType(0x41435343)
    private nonisolated static let escapeHotKeyID: UInt32 = 1

    private var panels: [NSPanel] = []
    private var areaViews: [AreaSelectionView] = []
    private var snapshots: [DisplaySnapshot] = []
    private var windows: [CaptureWindowDescriptor] = []
    private var hoveredWindow: CaptureWindowDescriptor?
    private var activeAnnotatingView: AreaSelectionView?
    private var keyMonitor: Any?
    private var globalEscapeMonitor: Any?
    private var escapeHotKeyRef: EventHotKeyRef?
    private var escapeEventHandler: EventHandlerRef?
    private var keyWindowObservers: [NSObjectProtocol] = []
    private var useRGBColorFormat = false
    private var baseWindowIgnoreShadows = true
    private var quickCont: CheckedContinuation<QuickRegionResult, Error>?
    private var quickTranslateCont: CheckedContinuation<QuickTranslateOutcome, Error>?
    private var scrollingCont: CheckedContinuation<ScrollingCaptureTarget, Error>?
    private var delayedCont: CheckedContinuation<DelayedCaptureTarget, Error>?
    private var interactiveCont: CheckedContinuation<InteractiveCaptureOutcome, Error>?
    private var quickTranslateHandler: (@MainActor (CGImage) async throws -> QuickTranslateOverlayResult)?
    private var quickTranslateTask: Task<Void, Never>?
    private var quickTranslateTaskToken = 0

    var hasActiveSession: Bool {
        quickCont != nil
            || quickTranslateCont != nil
            || scrollingCont != nil
            || delayedCont != nil
            || interactiveCont != nil
    }

    var hasActiveEscapeMonitorsForTesting: Bool {
        keyMonitor != nil
            || globalEscapeMonitor != nil
            || escapeHotKeyRef != nil
            || escapeEventHandler != nil
            || !keyWindowObservers.isEmpty
    }

    var hasActiveGlobalEscapeHotKeyForTesting: Bool {
        escapeHotKeyRef != nil || globalEscapeMonitor != nil
    }

    isolated deinit {
        cleanupSession()
    }

    private func ensureIdle() throws {
        guard !hasActiveSession else {
            throw CaptureError.sessionAlreadyActive
        }
    }

    func captureInteractiveSession() async throws -> InteractiveCaptureOutcome {
        try ensureIdle()
        guard !Self.isRunningUnderAutomatedTests else {
            throw CaptureError.cancelled
        }
        async let s = CaptureService.captureAllDisplays()
        async let w = CaptureService.availableWindows()
        (snapshots, windows) = try await (s, w)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                interactiveCont = cont
                showPanels(mode: .interactiveArea)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancel()
            }
        }
    }

    func captureQuickRegion() async throws -> QuickRegionResult {
        try ensureIdle()
        guard !Self.isRunningUnderAutomatedTests else {
            throw CaptureError.cancelled
        }
        snapshots = try await CaptureService.captureAllDisplays()
        windows = []
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                quickCont = cont
                showPanels(mode: .quickArea)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancel()
            }
        }
    }

    func captureQuickTranslateSession(
        translator: @escaping @MainActor (CGImage) async throws -> QuickTranslateOverlayResult
    ) async throws -> QuickTranslateOutcome {
        try ensureIdle()
        guard !Self.isRunningUnderAutomatedTests else {
            throw CaptureError.cancelled
        }
        snapshots = try await CaptureService.captureAllDisplays()
        windows = []
        quickTranslateHandler = translator
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                quickTranslateCont = cont
                showPanels(mode: .quickTranslate)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancel()
            }
        }
    }

    func captureWindowSelection(ignoreShadows: Bool = true) async throws -> CapturedImage {
        try ensureIdle()
        guard !Self.isRunningUnderAutomatedTests else {
            throw CaptureError.cancelled
        }
        baseWindowIgnoreShadows = ignoreShadows
        async let s = CaptureService.captureAllDisplays()
        async let w = CaptureService.availableWindows()
        (snapshots, windows) = try await (s, w)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                quickCont = cont
                showPanels(mode: .window)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancel()
            }
        }.captured
    }

    func captureScrollingRegion() async throws -> ScrollingCaptureTarget {
        try ensureIdle()
        guard !Self.isRunningUnderAutomatedTests else {
            throw CaptureError.cancelled
        }
        snapshots = try await CaptureService.captureAllDisplays()
        windows = []
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                scrollingCont = cont
                showPanels(mode: .quickArea)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancel()
            }
        }
    }

    func captureDelayedTarget(seconds: Int) async throws -> DelayedCaptureTarget {
        try ensureIdle()
        guard !Self.isRunningUnderAutomatedTests else {
            throw CaptureError.cancelled
        }
        async let s = CaptureService.captureAllDisplays()
        async let w = CaptureService.availableWindows()
        (snapshots, windows) = try await (s, w)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                delayedCont = cont
                showPanels(mode: .delayedArea(seconds: seconds))
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancel()
            }
        }
    }

    func runNonEmptyDisplayGuardForTesting(mode: TestSessionMode, image: CGImage) async throws {
        try ensureIdle()
        let fakeDisplayID = CGMainDisplayID()
        snapshots = [
            DisplaySnapshot(
                displayID: fakeDisplayID,
                cgFrame: ScreenRect(x: 0, y: 0, width: Double(image.width), height: Double(image.height)),
                scale: 1.0,
                image: image,
                elapsed: .zero
            )
        ]
        windows = []
        switch mode {
        case .scrolling:
            _ = try await withCheckedThrowingContinuation { cont in
                scrollingCont = cont
                showPanels(mode: .quickArea)
            }
        case .quickArea:
            _ = try await withCheckedThrowingContinuation { cont in
                quickCont = cont
                showPanels(mode: .quickArea)
            }
        case .quickTranslate:
            quickTranslateHandler = { _ in
                QuickTranslateOverlayResult(blocks: [], translatedText: "")
            }
            _ = try await withCheckedThrowingContinuation { cont in
                quickTranslateCont = cont
                showPanels(mode: .quickTranslate)
            }
        case .delayedArea:
            _ = try await withCheckedThrowingContinuation { cont in
                delayedCont = cont
                showPanels(mode: .delayedArea(seconds: 3))
            }
        case .interactiveArea:
            _ = try await withCheckedThrowingContinuation { cont in
                interactiveCont = cont
                showPanels(mode: .interactiveArea)
            }
        }
    }

    func runHeadlessEscapeSessionForTesting(
        mode: TestSessionMode,
        annotatingView: AreaSelectionView? = nil
    ) async throws -> String {
        try ensureIdle()
        activeAnnotatingView = annotatingView
        installEscapeMonitors()
        return try await withTaskCancellationHandler {
            switch mode {
            case .scrolling:
                _ = try await withCheckedThrowingContinuation { cont in
                    scrollingCont = cont
                }
                return "scrolling"
            case .quickArea:
                _ = try await withCheckedThrowingContinuation { cont in
                    quickCont = cont
                }
                return "quickArea"
            case .quickTranslate:
                let outcome = try await withCheckedThrowingContinuation { cont in
                    quickTranslateCont = cont
                }
                if case .dismissed = outcome {
                    return "dismissed"
                }
                return "quickTranslate"
            case .delayedArea:
                _ = try await withCheckedThrowingContinuation { cont in
                    delayedCont = cont
                }
                return "delayedArea"
            case .interactiveArea:
                let outcome = try await withCheckedThrowingContinuation { cont in
                    interactiveCont = cont
                }
                if case .cancelled = outcome {
                    return "cancelled"
                }
                return "interactiveArea"
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancel()
            }
        }
    }

    func runQuickTranslateSessionForTesting(
        image: CGImage,
        translator: @escaping @MainActor (CGImage) async throws -> QuickTranslateOverlayResult
    ) async throws -> QuickTranslateOutcome {
        try ensureIdle()
        quickTranslateHandler = translator
        return try await withCheckedThrowingContinuation {
            quickTranslateCont = $0
            launchQuickTranslateTask(image: image, handler: translator, view: nil)
        }
    }

    func runEmptyDisplaySessionForTesting(mode: TestSessionMode) async throws {
        try ensureIdle()
        snapshots = []
        windows = []
        switch mode {
        case .scrolling:
            _ = try await withCheckedThrowingContinuation {
                scrollingCont = $0
                showPanels(mode: .quickArea)
            }
        case .quickArea:
            _ = try await withCheckedThrowingContinuation {
                quickCont = $0
                showPanels(mode: .quickArea)
            }
        case .quickTranslate:
            quickTranslateHandler = { _ in
                QuickTranslateOverlayResult(blocks: [], translatedText: "")
            }
            _ = try await withCheckedThrowingContinuation {
                quickTranslateCont = $0
                showPanels(mode: .quickTranslate)
            }
        case .delayedArea:
            _ = try await withCheckedThrowingContinuation {
                delayedCont = $0
                showPanels(mode: .delayedArea(seconds: 3))
            }
        case .interactiveArea:
            _ = try await withCheckedThrowingContinuation {
                interactiveCont = $0
                showPanels(mode: .interactiveArea)
            }
        }
    }

    @discardableResult
    func handleEscapeKeyEvent() -> Bool {
        guard hasActiveSession || !panels.isEmpty else {
            return false
        }
        if let active = activeAnnotatingView {
            if active.cancelInlineTextOrHexForEscape() {
                return true
            }
            if active.exitIntelligenceModeIfActive() {
                return true
            }
        }
        cancel()
        return true
    }

    func cancel() {
        if quickCont != nil {
            resumeQuick(.failure(CaptureError.cancelled))
        } else if quickTranslateCont != nil {
            resumeQuickTranslate(.success(.dismissed))
        } else if scrollingCont != nil {
            resumeScrolling(.failure(CaptureError.cancelled))
        } else if delayedCont != nil {
            resumeDelayed(.failure(CaptureError.cancelled))
        } else if interactiveCont != nil {
            resumeInteractive(.success(.cancelled))
        } else {
            cleanupSession()
        }
    }

    private func showPanels(mode: AreaSelectionView.Mode) {
        guard !snapshots.isEmpty else {
            resumeActiveContinuation(withError: CaptureError.noDisplay)
            return
        }
        guard !Self.isRunningUnderAutomatedTests else {
            resumeActiveContinuation(withError: CaptureError.cancelled)
            return
        }
        areaViews = snapshots.compactMap { snap in
            guard let scr = NSScreen.screens.first(where: { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == snap.displayID }) else { return nil }
            let view = AreaSelectionView(snapshot: snap, mode: mode)
            view.onHoverSelecting = { [weak self] in self?.updateHoveredWindow() }
            view.onQuickFinish = { [weak self] in self?.finishQuickRegion(snapshot: snap, screen: scr, viewRect: $0) }
            view.onEnterInlineEdit = { [weak self, weak view] r in
                guard let self, let view else { return }
                self.enterInlineEdit(view: view, snapshot: snap, viewRect: r)
            }
            view.onBeginQuickTranslate = { [weak self, weak view] r in
                guard let self, let view else { return }
                self.beginQuickTranslate(view: view, snapshot: snap, viewRect: r)
            }
            view.onFinishQuickTranslate = { [weak self] outcome in
                self?.resumeQuickTranslate(.success(outcome))
            }
            view.onCompleteOutcome = { [weak self] in self?.resumeInteractive(.success($0)) }
            view.onWindowSelect = { [weak self] in if let win = self?.hoveredWindow { self?.finishWindow(win) } }
            view.onCancel = { [weak self] in self?.cancel() }
            view.onTextInputFocusChanged = { [weak self] in self?.syncGlobalEscapeHotKeySuspension() }
            let panel = CapturePanel(screen: scr, contentView: view)
            panel.onCancel = { [weak self] in self?.cancel() }
            panels.append(panel)
            panel.orderFrontRegardless()
            return view
        }
        guard !areaViews.isEmpty else {
            resumeActiveContinuation(withError: CaptureError.noDisplay)
            return
        }
        let mouse = NSEvent.mouseLocation
        if case .delayedArea(let seconds) = mode {
            let targetView = areaViews.first(where: { $0.window?.frame.contains(mouse) == true }) ?? areaViews.first
            targetView?.showDelayedModeHint(seconds: seconds)
        }
        NSApp.presentationOptions = [.disableScreenCornerInteractions]
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        NSApp.activate(ignoringOtherApps: true)
        let activePanel = panels.first(where: { $0.frame.contains(mouse) }) ?? panels.first
        activePanel?.makeKeyAndOrderFront(nil)
        installEscapeMonitors()
        if mode != .quickArea {
            updateHoveredWindow()
        }
    }

    private func installEscapeMonitors() {
        removeEscapeMonitors()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if event.keyCode == UInt16(kVK_Escape) {
                if self.activeAnnotatingView?.hasActiveMarkedText == true {
                    return event
                }
                if self.handleEscapeKeyEvent() {
                    return nil
                }
                return event
            }
            if let a = self.activeAnnotatingView {
                return a.isEditingHexField ? event : (a.handleKeyboardShortcut(event: event) ? nil : event)
            }
            if self.quickTranslateCont != nil,
               let qView = self.areaViews.first(where: { $0.hasQuickTranslateOverlay }),
               qView.handleQuickTranslateKeyDown(event: event) {
                return nil
            }
            if self.delayedCont != nil, (event.keyCode == 49 || event.keyCode == 36 || event.keyCode == 76) {
                let mouse = NSEvent.mouseLocation
                let snap = self.areaViews.first(where: { $0.window?.frame.contains(mouse) == true })?.snapshot ?? self.snapshots.first
                if let snap {
                    self.resumeDelayed(.success(DelayedCaptureTarget(displayID: snap.displayID, localCGRect: nil, screenRect: nil, scale: snap.scale)))
                }
                return nil
            }
            if event.keyCode == 8, event.modifierFlags.intersection([.command, .control, .option]).isEmpty, self.copyHoveredPixelColor() {
                return nil
            }
            if event.keyCode == 48 {
                self.useRGBColorFormat.toggle()
                self.areaViews.forEach {
                    $0.useRGBFormat = self.useRGBColorFormat
                    $0.needsDisplay = true
                }
                return nil
            }
            let delta: CGPoint? = switch event.keyCode {
            case 13: CGPoint(x: 0, y: 1)
            case 1: CGPoint(x: 0, y: -1)
            case 0: CGPoint(x: -1, y: 0)
            case 2: CGPoint(x: 1, y: 0)
            default: nil
            }
            return delta.map { d in self.areaViews.contains { $0.nudgeSelection(dx: d.x, dy: d.y) } } == true ? nil : event
        }

        let nc = NotificationCenter.default
        let becameKey = nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncGlobalEscapeHotKeySuspension()
            }
        }
        let resignedKey = nc.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncGlobalEscapeHotKeySuspension()
            }
        }
        keyWindowObservers = [becameKey, resignedKey]
        syncGlobalEscapeHotKeySuspension()
    }

    func syncGlobalEscapeHotKeySuspension(assumeKeyWindowForTesting: Bool = false) {
        guard keyMonitor != nil else {
            removeGlobalEscapeFallback()
            return
        }
        let isEditingTextInKeyPanel: Bool
        if let active = activeAnnotatingView,
           active.isInlineTextActive || active.isEditingHexField {
            isEditingTextInKeyPanel = assumeKeyWindowForTesting || (active.window?.isKeyWindow == true)
        } else {
            isEditingTextInKeyPanel = false
        }
        if isEditingTextInKeyPanel {
            // Yield global Esc while the capture panel is key and actively editing inline text/hex
            // so macOS IME candidate windows consume Esc natively; local keyMonitor + NSTextField
            // still handle Esc, and didResignKeyNotification restores global Esc if focus leaves.
            removeGlobalEscapeFallback()
        } else if escapeHotKeyRef == nil && globalEscapeMonitor == nil {
            installGlobalEscapeFallback()
        }
    }

    private func installGlobalEscapeFallback() {
        var spec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        var handlerRef: EventHandlerRef?
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, ctx in
                guard let ctx, let event else { return OSStatus(eventNotHandledErr) }
                var hotKeyID = EventHotKeyID()
                let paramStatus = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard paramStatus == noErr,
                      hotKeyID.signature == CaptureSessionController.escapeHotKeySignature,
                      hotKeyID.id == CaptureSessionController.escapeHotKeyID else {
                    return OSStatus(eventNotHandledErr)
                }
                let owner = Unmanaged<CaptureSessionController>.fromOpaque(ctx).takeUnretainedValue()
                Task { @MainActor [weak owner] in
                    _ = owner?.handleEscapeKeyEvent()
                }
                return noErr
            },
            1,
            &spec,
            Unmanaged.passUnretained(self).toOpaque(),
            &handlerRef
        )

        var hotKeyRef: EventHotKeyRef?
        let regStatus: OSStatus
        if installStatus == noErr {
            let id = EventHotKeyID(signature: Self.escapeHotKeySignature, id: Self.escapeHotKeyID)
            regStatus = RegisterEventHotKey(
                UInt32(kVK_Escape),
                0,
                id,
                GetApplicationEventTarget(),
                0,
                &hotKeyRef
            )
        } else {
            regStatus = installStatus
        }

        if installStatus == noErr, regStatus == noErr, let hotKeyRef {
            escapeEventHandler = handlerRef
            escapeHotKeyRef = hotKeyRef
        } else {
            if let handlerRef {
                RemoveEventHandler(handlerRef)
            }
            globalEscapeMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard event.keyCode == UInt16(kVK_Escape) else { return }
                Task { @MainActor [weak self] in
                    _ = self?.handleEscapeKeyEvent()
                }
            }
        }
    }

    private func removeGlobalEscapeFallback() {
        if let globalEscapeMonitor {
            NSEvent.removeMonitor(globalEscapeMonitor)
            self.globalEscapeMonitor = nil
        }
        if let escapeHotKeyRef {
            UnregisterEventHotKey(escapeHotKeyRef)
            self.escapeHotKeyRef = nil
        }
        if let escapeEventHandler {
            RemoveEventHandler(escapeEventHandler)
            self.escapeEventHandler = nil
        }
    }

    private func removeEscapeMonitors() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        for observer in keyWindowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        keyWindowObservers.removeAll()
        removeGlobalEscapeFallback()
    }

    private func copyHoveredPixelColor() -> Bool {
        guard !areaViews.contains(where: { $0.isAnnotating || $0.hasQuickTranslateOverlay }) else {
            return false
        }
        let mouse = NSEvent.mouseLocation
        guard let view = areaViews.first(where: {
            $0.window?.isVisible == true
                && $0.window?.frame.contains(mouse) == true
                && $0.canSampleColorShortcut
        }), let c = view.sampleColorAtCursor() else {
            return false
        }
        let text = useRGBColorFormat ? c.rgbString : c.hexString
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        if interactiveCont != nil {
            resumeInteractive(.success(.copiedColor(text)))
        }
        return true
    }

    private func updateHoveredWindow() {
        let mouse = NSEvent.mouseLocation, ph = NSScreen.screens.first?.frame.height ?? 0, pt = CGPoint(x: mouse.x, y: ph - mouse.y)
        hoveredWindow = windows.first { CGRect(x: $0.frame.x, y: $0.frame.y, width: $0.frame.width, height: $0.frame.height).contains(pt) }
        for view in areaViews {
            view.hoveredWindowRect = hoveredWindow.map {
                NSRect(
                    x: $0.frame.x - view.snapshotCGFrame.x,
                    y: view.snapshotCGFrame.height - ($0.frame.y - view.snapshotCGFrame.y) - $0.frame.height,
                    width: $0.frame.width,
                    height: $0.frame.height
                )
            }
            view.useRGBFormat = useRGBColorFormat
            view.needsDisplay = true
        }
    }

    private func localCGRect(from viewRect: NSRect, in snapshot: DisplaySnapshot) -> ScreenRect {
        ScreenRect(x: viewRect.origin.x, y: snapshot.cgFrame.height - viewRect.origin.y - viewRect.height, width: viewRect.width, height: viewRect.height)
    }

    private func enterInlineEdit(view: AreaSelectionView, snapshot: DisplaySnapshot, viewRect: NSRect) {
        do {
            let captured = try CaptureService.crop(snapshot: snapshot, localRect: localCGRect(from: viewRect, in: snapshot))
            activeAnnotatingView = view
            panels.filter { $0 !== view.window }.forEach { $0.orderOut(nil) }
            view.window?.makeKeyAndOrderFront(nil); view.beginInlineAnnotation(captured: captured, rect: viewRect)
        } catch { resumeInteractive(.failure(error)) }
    }

    private func launchQuickTranslateTask(
        image: CGImage,
        handler: @escaping @MainActor (CGImage) async throws -> QuickTranslateOverlayResult,
        view: AreaSelectionView?
    ) {
        quickTranslateTask?.cancel()
        quickTranslateTaskToken &+= 1
        let token = quickTranslateTaskToken
        quickTranslateTask = Task { @MainActor [weak self, weak view] in
            defer {
                if self?.quickTranslateTaskToken == token {
                    self?.quickTranslateTask = nil
                }
            }
            guard let self, !Task.isCancelled, self.quickTranslateCont != nil else { return }
            do {
                let result = try await handler(image)
                guard !Task.isCancelled, self.quickTranslateCont != nil else { return }
                if result.blocks.isEmpty {
                    self.resumeQuickTranslate(.success(.empty))
                } else if let view {
                    view.applyQuickTranslateResult(result)
                } else {
                    self.resumeQuickTranslate(.success(.copied(result.translatedText)))
                }
            } catch is CancellationError {
                self.resumeQuickTranslate(.success(.dismissed))
            } catch {
                self.resumeQuickTranslate(.success(.failed(error.localizedDescription)))
            }
        }
    }

    private func beginQuickTranslate(view: AreaSelectionView, snapshot: DisplaySnapshot, viewRect: NSRect) {
        guard let handler = quickTranslateHandler else {
            resumeQuickTranslate(.success(.dismissed))
            return
        }
        do {
            let captured = try CaptureService.crop(snapshot: snapshot, localRect: localCGRect(from: viewRect, in: snapshot))
            panels.filter { $0 !== view.window }.forEach { $0.orderOut(nil) }
            view.window?.makeKeyAndOrderFront(nil)
            view.beginQuickTranslate(captured: captured, rect: viewRect)
            launchQuickTranslateTask(image: captured.image, handler: handler, view: view)
        } catch {
            resumeQuickTranslate(.success(.failed(error.localizedDescription)))
        }
    }

    private func finishQuickRegion(snapshot: DisplaySnapshot, screen: NSScreen, viewRect: NSRect) {
        let local = localCGRect(from: viewRect, in: snapshot)
        let global = NSRect(x: screen.frame.origin.x + viewRect.origin.x, y: screen.frame.origin.y + viewRect.origin.y, width: viewRect.width, height: viewRect.height)
        if scrollingCont != nil {
            resumeScrolling(.success(ScrollingCaptureTarget(displayID: snapshot.displayID, localCGRect: local, screenRect: global, scale: snapshot.scale)))
            return
        }
        if delayedCont != nil {
            resumeDelayed(.success(DelayedCaptureTarget(displayID: snapshot.displayID, localCGRect: local, screenRect: global, scale: snapshot.scale)))
            return
        }
        do { resumeQuick(.success(QuickRegionResult(captured: try CaptureService.crop(snapshot: snapshot, localRect: local), screenRect: global))) }
        catch { resumeQuick(.failure(error)) }
    }

    private func finishWindow(_ window: CaptureWindowDescriptor) {
        let ignoreShadows = baseWindowIgnoreShadows
        clearPanels()
        Task { @MainActor in
            do { resumeQuick(.success(QuickRegionResult(captured: try await CaptureService.captureWindow(id: window.id, ignoreShadows: ignoreShadows), screenRect: .zero))) }
            catch { resumeQuick(.failure(error)) }
        }
    }

    private func resumeActiveContinuation(withError error: Error) {
        if quickCont != nil {
            resumeQuick(.failure(error))
        } else if quickTranslateCont != nil {
            resumeQuickTranslate(.failure(error))
        } else if scrollingCont != nil {
            resumeScrolling(.failure(error))
        } else if delayedCont != nil {
            resumeDelayed(.failure(error))
        } else if interactiveCont != nil {
            resumeInteractive(.failure(error))
        }
    }

    private func resumeQuick(_ result: Result<QuickRegionResult, Error>) {
        guard let c = quickCont else { return }; quickCont = nil; cleanupSession(); c.resume(with: result)
    }
    private func resumeQuickTranslate(_ result: Result<QuickTranslateOutcome, Error>) {
        quickTranslateHandler = nil
        quickTranslateTask?.cancel()
        quickTranslateTask = nil
        guard let c = quickTranslateCont else { return }
        quickTranslateCont = nil
        cleanupSession()
        c.resume(with: result)
    }
    private func resumeScrolling(_ result: Result<ScrollingCaptureTarget, Error>) {
        guard let c = scrollingCont else { return }; scrollingCont = nil; cleanupSession(); c.resume(with: result)
    }
    private func resumeDelayed(_ result: Result<DelayedCaptureTarget, Error>) {
        guard let c = delayedCont else { return }; delayedCont = nil; cleanupSession(); c.resume(with: result)
    }
    private func resumeInteractive(_ result: Result<InteractiveCaptureOutcome, Error>) {
        let preserveTranslation: Bool
        if case .success(let outcome) = result {
            switch outcome {
            case .copy, .save, .pin, .deepEdit:
                preserveTranslation = true
            case .cancelled, .copiedColor, .startScrolling:
                preserveTranslation = false
            }
        } else {
            preserveTranslation = false
        }
        guard let c = interactiveCont else { return }
        interactiveCont = nil
        cleanupSession(preserveInlineTranslation: preserveTranslation)
        c.resume(with: result)
    }
    private func cleanupSession(preserveInlineTranslation: Bool = false) {
        quickTranslateTask?.cancel()
        quickTranslateTask = nil
        activeAnnotatingView?.teardownInlineAnnotation(preserveTranslation: preserveInlineTranslation)
        activeAnnotatingView = nil
        clearPanels()
        snapshots = []
        windows = []
        hoveredWindow = nil
    }
    private func clearPanels() {
        areaViews.forEach { $0.teardownForDealloc() }
        panels.forEach {
            $0.contentView = nil
            $0.close()
        }
        panels = []
        areaViews = []
        removeEscapeMonitors()
        if !Self.isRunningUnderAutomatedTests {
            NSApp?.presentationOptions = []
        }
    }
}

private final class CapturePanel: NSPanel {
    static let overlayLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 1)
    static let inspectorLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 2)

    var onCancel: (() -> Void)?

    init(screen: NSScreen, contentView: NSView) {
        super.init(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        self.contentView = contentView
        level = Self.overlayLevel
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        colorSpace = screen.colorSpace
        isOpaque = false
        backgroundColor = .clear
        acceptsMouseMovedEvents = true
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func cancelOperation(_ sender: Any?) { onCancel?() }
}

@MainActor
final class AreaSelectionView: NSView, ImageAnalysisOverlayViewDelegate {
    enum Mode: Equatable { case quickArea, quickTranslate, interactiveArea, window, delayedArea(seconds: Int) }

    private var isDelayedMode: Bool {
        if case .delayedArea = mode { return true }
        return false
    }

    let snapshot: DisplaySnapshot?
    private let snapshotImage: CGImage
    private let snapshotScale: Double
    let snapshotCGFrame: ScreenRect
    private let snapshotDisplayID: CGDirectDisplayID
    private let mode: Mode
    var onQuickFinish: ((NSRect) -> Void)?, onHoverSelecting: (() -> Void)?, onEnterInlineEdit: ((NSRect) -> Void)?
    var onBeginQuickTranslate: ((NSRect) -> Void)?, onFinishQuickTranslate: ((QuickTranslateOutcome) -> Void)?
    var onCompleteOutcome: ((InteractiveCaptureOutcome) -> Void)?
    var onWindowSelect: (() -> Void)?
    var onCancel: (() -> Void)?
    var onTextInputFocusChanged: (() -> Void)?
    var hoveredWindowRect: NSRect?
    private var isQuickTranslating = false
    private var quickTranslateCaptured: CapturedImage?
    private var quickTranslateResult: QuickTranslateOverlayResult?
    private let quickTranslatePillModel = QuickTranslatePillModel()
    private var quickTranslatePillHost: NSHostingView<QuickTranslateStatusPillView>?
    private var quickTranslateDismissTask: Task<Void, Never>?
    var hasQuickTranslateOverlay: Bool { isQuickTranslating }
    var useRGBFormat = false {
        didSet {
            if oldValue != useRGBFormat { updateLoupeOverlay() }
        }
    }

    private var tracking: NSTrackingArea?
    private var start: NSPoint?
    private var cursorPoint: NSPoint?
    private var selection: NSRect?
    private(set) var isAnnotating = false
    var canSampleColorShortcut: Bool {
        CaptureSessionController.shouldAllowColorCopyShortcut(
            isAnnotating: isAnnotating,
            isQuickTranslating: isQuickTranslating,
            isWindowMode: mode == .window,
            hasSelection: selection != nil
        )
    }
    private var quickTranslateDisplayRect: NSRect?
    private var quickTranslateMaxAllowedHeight: CGFloat?
    private var capturedResult: CapturedImage?
    private(set) var editor: EditorStore?
    private var toolbarModel = InlineSelectionToolbarModel()
    private var toolbarHost: NSHostingView<InlineSelectionToolbar>?
    private var cancellables: Set<AnyCancellable> = []
    private let loupeModel = LoupeCardModel()
    private var loupeHost: PassthroughLoupeHost?
    private let sizeBadgeModel = SizeBadgeModel()
    private var sizeBadgeHost: PassthroughSizeBadgeHost?
    private var delayedHintHost: PassthroughDelayedBadgeHost?
    private let liveTextController = LiveTextOverlayController()
    private let translationInspector = TranslationInspectorPanelController()
    private var hoveredTranslationBlockID: UUID?
    private enum DragMode { case none, move(NSPoint, NSRect), resize(SelectionEdgeHandle, NSPoint, NSRect) }
    private var dragMode: DragMode = .none
    private var hoveredHandle: SelectionEdgeHandle?
    private var isInsideSelection = false

    private var canAdjustSelection: Bool { isAnnotating && editor?.isIntelligenceActive == false && editor?.tool == .select && editor?.document.annotations.isEmpty == true && !textSession.isActive }
    private var isDragNone: Bool {
        if case .none = dragMode { return true }
        return false
    }
    private let snapshotLayerView = PassthroughLayerView()
    private let selectionChromeView = PassthroughLayerView()
    private let dimMaskLayer = CAShapeLayer()
    private let selectionBorderLayer = CAShapeLayer()
    private let handlesLayer = CAShapeLayer()
    private lazy var blurOverlayView = InlineAnnotationOverlayView { [weak self] in
        self?.drawInlineBlurAndSpotlight()
    }
    private lazy var highlighterMultiplyView = InlineAnnotationOverlayView { [weak self] in
        self?.drawInlineHighlighters(layers: [.lightHighlighters])
    }
    private lazy var highlighterScreenView = InlineAnnotationOverlayView { [weak self] in
        self?.drawInlineHighlighters(layers: [.darkHighlighters])
    }
    private lazy var annotationOverlayView = InlineAnnotationOverlayView { [weak self] in
        self?.drawInlineAnnotations()
    }
    private var cachedToolbarSize: NSSize = .zero
    private var lastSizeBadgeLabel = ""
    private var cachedSizeBadgeSize: NSSize = .zero
    private lazy var interactionEngine = CanvasInteractionEngine(
        supportsCropAndEffects: false,
        docToView: { [weak self] p in guard let self, let s = self.selection else { return .zero }; return NSPoint(x: s.minX + p.x, y: s.maxY - p.y) },
        docRectToView: { [weak self] r in guard let self, let s = self.selection else { return .zero }; return NSRect(x: s.minX + r.minX, y: s.maxY - r.maxY, width: r.width, height: r.height) },
        zoomProvider: { 1.0 },
        onCanvasNeedsDisplay: { [weak self] in self?.invalidateAnnotationOverlay() }
    )
    private lazy var textSession = InlineTextSession(
        hostView: self, storeProvider: { [weak self] in self?.editor },
        docToView: { [weak self] p in guard let self, let s = self.selection else { return .zero }; return NSPoint(x: s.minX + p.x, y: s.maxY - p.y) },
        containerBounds: { [weak self] in self?.selection ?? .zero }, zoomProvider: { 1.0 },
        onNeedsDisplay: { [weak self] in self?.invalidateAnnotationOverlay() }
    )

    var isInlineTextActive: Bool { textSession.isActive }
    var hasActiveMarkedText: Bool { textSession.hasMarkedText }
    var isEditingHexField: Bool { editor?.isEditingHexField == true }
    convenience init(snapshot: DisplaySnapshot, mode: Mode) {
        self.init(
            snapshot: snapshot,
            image: snapshot.image,
            scale: snapshot.scale,
            cgFrame: snapshot.cgFrame,
            displayID: snapshot.displayID,
            mode: mode
        )
    }

    init(
        snapshot: DisplaySnapshot?,
        image: CGImage,
        scale: Double,
        cgFrame: ScreenRect,
        displayID: CGDirectDisplayID,
        mode: Mode
    ) {
        self.snapshot = snapshot
        self.snapshotImage = image
        self.snapshotScale = scale
        self.snapshotCGFrame = cgFrame
        self.snapshotDisplayID = displayID
        self.mode = mode
        super.init(frame: .zero)
        wantsLayer = true
        layerUsesCoreImageFilters = true

        snapshotLayerView.wantsLayer = true
        snapshotLayerView.layer?.contents = image
        snapshotLayerView.layer?.contentsScale = CGFloat(max(1.0, scale))
        snapshotLayerView.layer?.contentsGravity = .resize
        snapshotLayerView.autoresizingMask = [.width, .height]
        addSubview(snapshotLayerView)

        blurOverlayView.autoresizingMask = [.width, .height]
        blurOverlayView.isHidden = true
        addSubview(blurOverlayView)

        highlighterMultiplyView.wantsLayer = true
        highlighterMultiplyView.layerUsesCoreImageFilters = true
        highlighterMultiplyView.layer?.compositingFilter = CIFilter(name: "CIMultiplyBlendMode")
        highlighterMultiplyView.autoresizingMask = [.width, .height]
        highlighterMultiplyView.isHidden = true
        addSubview(highlighterMultiplyView)

        highlighterScreenView.wantsLayer = true
        highlighterScreenView.layerUsesCoreImageFilters = true
        highlighterScreenView.layer?.compositingFilter = CIFilter(name: "CIScreenBlendMode")
        highlighterScreenView.autoresizingMask = [.width, .height]
        highlighterScreenView.isHidden = true
        addSubview(highlighterScreenView)

        annotationOverlayView.autoresizingMask = [.width, .height]
        annotationOverlayView.isHidden = true
        addSubview(annotationOverlayView)

        selectionChromeView.wantsLayer = true
        selectionChromeView.autoresizingMask = [.width, .height]
        dimMaskLayer.fillRule = .evenOdd
        selectionBorderLayer.fillColor = nil
        handlesLayer.fillColor = NSColor.white.cgColor
        handlesLayer.strokeColor = NSColor.black.withAlphaComponent(0.35).cgColor
        handlesLayer.lineWidth = 0.8
        selectionChromeView.layer?.addSublayer(dimMaskLayer)
        selectionChromeView.layer?.addSublayer(selectionBorderLayer)
        selectionChromeView.layer?.addSublayer(handlesLayer)
        addSubview(selectionChromeView)
    }
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        snapshotLayerView.frame = bounds
        blurOverlayView.frame = bounds
        highlighterMultiplyView.frame = bounds
        highlighterScreenView.frame = bounds
        annotationOverlayView.frame = bounds
        selectionChromeView.frame = bounds
        syncSelectionLayers(redrawAnnotations: false)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas(); if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.activeAlways, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect], owner: self)
        addTrackingArea(area); tracking = area
    }

    override func resetCursorRects() {
        if isQuickTranslating {
            addCursorRect(bounds, cursor: .arrow)
            return
        }
        if editor?.isTranslationActive == true && hoveredTranslationBlockID != nil { addCursorRect(bounds, cursor: .pointingHand); return }
        if canAdjustSelection {
            let cur: NSCursor = hoveredHandle.map { ($0 == .left || $0 == .right) ? .resizeLeftRight : (($0 == .top || $0 == .bottom) ? .resizeUpDown : .crosshair) } ?? (isInsideSelection ? .openHand : .arrow)
            addCursorRect(bounds, cursor: cur); return
        }
        addCursorRect(bounds, cursor: (isAnnotating || mode == .window) ? .arrow : .crosshair)
    }

    private func invalidateAnnotationOverlay() {
        syncSelectionLayers(redrawAnnotations: true)
    }

    private func syncSelectionLayers(redrawAnnotations: Bool = false) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dimMaskLayer.frame = bounds
        selectionBorderLayer.frame = bounds
        handlesLayer.frame = bounds

        if mode == .window {
            dimMaskLayer.path = CGPath(rect: bounds, transform: nil)
            dimMaskLayer.fillColor = NSColor.black.withAlphaComponent(0.12).cgColor
            if let h = CaptureSessionController.validIntersection(hoveredWindowRect, with: bounds) {
                selectionBorderLayer.path = CGPath(rect: h, transform: nil)
                selectionBorderLayer.fillColor = NSColor.systemBlue.withAlphaComponent(0.18).cgColor
                selectionBorderLayer.strokeColor = NSColor.systemBlue.cgColor
                selectionBorderLayer.lineWidth = 3
                selectionBorderLayer.shadowColor = NSColor.black.cgColor
                selectionBorderLayer.shadowOpacity = 0
                selectionBorderLayer.shadowRadius = 12
                selectionBorderLayer.shadowOffset = CGSize(width: 0, height: -4)
            } else {
                selectionBorderLayer.path = nil
                selectionBorderLayer.fillColor = nil
                selectionBorderLayer.shadowOpacity = 0
            }
            handlesLayer.path = nil
            blurOverlayView.isHidden = true
            highlighterMultiplyView.isHidden = true
            highlighterScreenView.isHidden = true
            annotationOverlayView.isHidden = true
            CATransaction.commit()
            return
        }

        let shade = CGMutablePath()
        shade.addRect(bounds)
        let activeCutout: NSRect?
        if isQuickTranslating {
            activeCutout = quickTranslateDisplayRect ?? selection
        } else {
            let hovered = (start == nil && (mode == .interactiveArea || isDelayedMode))
                ? CaptureSessionController.validIntersection(hoveredWindowRect, with: bounds)
                : nil
            activeCutout = selection ?? hovered
        }
        if let active = activeCutout {
            shade.addRect(active)
        }
        dimMaskLayer.path = shade
        dimMaskLayer.fillColor = NSColor.black.withAlphaComponent(isAnnotating || isQuickTranslating ? 0.42 : 0.28).cgColor

        if isQuickTranslating, let selection {
            let displayRect = quickTranslateDisplayRect ?? selection
            selectionBorderLayer.fillColor = nil
            selectionBorderLayer.path = CGPath(rect: displayRect, transform: nil)
            selectionBorderLayer.strokeColor = (quickTranslateResult == nil
                ? NSColor.controlAccentColor.withAlphaComponent(0.9)
                : NSColor.white.withAlphaComponent(0.55)).cgColor
            selectionBorderLayer.lineWidth = quickTranslateResult == nil ? 2 : 1
            handlesLayer.path = nil
            let showOverlay = quickTranslateResult != nil
            blurOverlayView.isHidden = true
            highlighterMultiplyView.isHidden = true
            highlighterScreenView.isHidden = true
            annotationOverlayView.isHidden = !showOverlay
            CATransaction.commit()
            if showOverlay && redrawAnnotations {
                annotationOverlayView.needsDisplay = true
            }
            return
        }

        if isAnnotating, let selection, let editor {
            selectionBorderLayer.fillColor = nil
            selectionBorderLayer.path = CGPath(rect: selection, transform: nil)
            selectionBorderLayer.strokeColor = (editor.isIntelligenceActive ? NSColor.controlAccentColor.withAlphaComponent(0.9) : NSColor.white.withAlphaComponent(0.9)).cgColor
            selectionBorderLayer.lineWidth = editor.isIntelligenceActive ? 2 : 1.5

            if canAdjustSelection {
                let hp = CGMutablePath()
                for (_, c) in selectionHandlePoints(for: selection) {
                    hp.addEllipse(in: CGRect(x: c.x - 3.5, y: c.y - 3.5, width: 7, height: 7))
                }
                handlesLayer.path = hp
            } else {
                handlesLayer.path = nil
            }
            let showOverlay = isDragNone
            blurOverlayView.isHidden = !showOverlay
            highlighterMultiplyView.isHidden = !showOverlay
            highlighterScreenView.isHidden = !showOverlay
            annotationOverlayView.isHidden = !showOverlay
            CATransaction.commit()
            if showOverlay && redrawAnnotations {
                blurOverlayView.needsDisplay = true
                highlighterMultiplyView.needsDisplay = true
                highlighterScreenView.needsDisplay = true
                annotationOverlayView.needsDisplay = true
            }
            return
        }

        blurOverlayView.isHidden = true
        highlighterMultiplyView.isHidden = true
        highlighterScreenView.isHidden = true
        annotationOverlayView.isHidden = true
        handlesLayer.path = nil
        selectionBorderLayer.fillColor = nil
        if let selection {
            selectionBorderLayer.path = CGPath(rect: selection, transform: nil)
            selectionBorderLayer.strokeColor = NSColor.systemBlue.cgColor
            selectionBorderLayer.lineWidth = 2
        } else if (mode == .interactiveArea || isDelayedMode),
                  start == nil,
                  let h = CaptureSessionController.validIntersection(hoveredWindowRect, with: bounds) {
            selectionBorderLayer.path = CGPath(rect: h, transform: nil)
            selectionBorderLayer.strokeColor = NSColor.systemBlue.cgColor
            selectionBorderLayer.lineWidth = 2.5
        } else {
            selectionBorderLayer.path = nil
        }
        CATransaction.commit()
    }

    private func drawInlineBlurAndSpotlight() {
        guard isAnnotating, isDragNone, let selection, let editor else { return }
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: selection).addClip()
        let effectiveSelectedID = interactionEngine.creating ? nil : editor.selectedID
        AnnotationRenderer.drawVectorOverlay(
            document: editor.document,
            in: selection,
            zoom: 1.0,
            selectedID: effectiveSelectedID,
            hiddenID: textSession.activeAnnotationID,
            layers: [.blurs, .spotlights]
        )
        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawInlineHighlighters(layers: RenderLayerMask) {
        guard isAnnotating, isDragNone, let selection, let editor else { return }
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: selection).addClip()
        let effectiveSelectedID = interactionEngine.creating ? nil : editor.selectedID
        AnnotationRenderer.drawVectorOverlay(
            document: editor.document,
            in: selection,
            zoom: 1.0,
            selectedID: effectiveSelectedID,
            hiddenID: textSession.activeAnnotationID,
            layers: layers,
            rawHighlighterFill: true
        )
        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawInlineAnnotations() {
        if isQuickTranslating, let selection, let result = quickTranslateResult, !result.blocks.isEmpty {
            let displayRect = quickTranslateDisplayRect ?? selection
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: displayRect).addClip()
            if displayRect.height > selection.height + 0.5,
               let surfaceBlock = result.blocks
                .filter({ $0.role == .body })
                .max(by: { $0.normalizedRect.width < $1.normalizedRect.width })
                ?? result.blocks.max(by: { $0.normalizedRect.width < $1.normalizedRect.width }) {
                let extRect = NSRect(
                    x: displayRect.minX,
                    y: displayRect.minY,
                    width: displayRect.width,
                    height: selection.minY - displayRect.minY + 2
                )
                NSColor(
                    srgbRed: surfaceBlock.backgroundRed,
                    green: surfaceBlock.backgroundGreen,
                    blue: surfaceBlock.backgroundBlue,
                    alpha: 1.0
                ).setFill()
                extRect.fill()
            }
            TranslationOverlayRenderer.draw(
                blocks: result.blocks,
                in: selection,
                allowVerticalGrowth: true,
                maxDisplayHeight: quickTranslateMaxAllowedHeight ?? displayRect.height,
                hoveredID: nil
            )
            NSGraphicsContext.restoreGraphicsState()
            return
        }
        guard isAnnotating, isDragNone, let selection, let editor else { return }
        NSGraphicsContext.saveGraphicsState(); NSBezierPath(rect: selection).addClip()
        let effectiveSelectedID = interactionEngine.creating ? nil : editor.selectedID
        AnnotationRenderer.drawVectorOverlay(
            document: editor.document,
            in: selection,
            zoom: 1.0,
            selectedID: effectiveSelectedID,
            hiddenID: textSession.activeAnnotationID,
            layers: [.foreground]
        )
        if editor.isTranslationActive && !editor.translationStore.showingOriginal && !editor.translationStore.blocks.isEmpty {
            TranslationOverlayRenderer.draw(blocks: editor.translationStore.blocks, in: selection, hoveredID: hoveredTranslationBlockID)
        } else if !textSession.isActive && !editor.isIntelligenceActive {
            interactionEngine.drawHandles(for: editor)
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    override func mouseExited(with event: NSEvent) {
        if !isAnnotating && !isQuickTranslating { loupeHost?.isHidden = true }
    }

    override func mouseMoved(with event: NSEvent) { handleHover(event) }
    override func mouseEntered(with event: NSEvent) { handleHover(event) }
    private func handleHover(_ event: NSEvent) {
        if isQuickTranslating {
            loupeHost?.isHidden = true
            return
        }
        let local = convert(event.locationInWindow, from: nil)
        if isAnnotating {
            if let editor, let selection, editor.isTranslationActive, !editor.translationStore.showingOriginal, !editor.translationStore.blocks.isEmpty {
                let hit = TranslationOverlayRenderer.hitTestRendered(at: local, blocks: editor.translationStore.blocks, in: selection)
                if hit?.block.id != hoveredTranslationBlockID { hoveredTranslationBlockID = hit?.block.id; window?.invalidateCursorRects(for: self); invalidateAnnotationOverlay() }
                if let hit, let window {
                    let blockScreenRect = window.convertToScreen(convert(hit.cardRect, to: nil))
                    translationInspector.update(
                        block: hit.block,
                        anchorScreenRect: blockScreenRect,
                        avoidScreenRect: blockScreenRect,
                        pointerScreenPoint: NSEvent.mouseLocation,
                        level: CapturePanel.inspectorLevel
                    )
                } else {
                    translationInspector.hide()
                }
                return
            }
            translationInspector.hide()
            if hoveredTranslationBlockID != nil { hoveredTranslationBlockID = nil; window?.invalidateCursorRects(for: self); invalidateAnnotationOverlay() }
            guard canAdjustSelection, let selection else {
                if hoveredHandle != nil || isInsideSelection { hoveredHandle = nil; isInsideSelection = false; window?.invalidateCursorRects(for: self) }
                return
            }
            let h = selectionHandlePoints(for: selection).first { hypot(local.x - $0.1.x, local.y - $0.1.y) <= 8.0 }?.0
            let inside = h == nil && selection.contains(local)
            if h != hoveredHandle || inside != isInsideSelection { hoveredHandle = h; isInsideSelection = inside; window?.invalidateCursorRects(for: self) }
            return
        }
        cursorPoint = local; onHoverSelecting?(); updateLoupeOverlay(); syncSelectionLayers()
    }

    override func rightMouseDown(with event: NSEvent) {
        if isQuickTranslating {
            onFinishQuickTranslate?(.dismissed)
            return
        }
        if isAnnotating {
            if textSession.isActive {
                textSession.cancel()
                return
            }
            let local = convert(event.locationInWindow, from: nil)
            if let selection, !selection.contains(local) {
                onCancel?()
            }
            return
        }
        onCancel?()
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeKeyAndOrderFront(nil)
        if mode == .window { onWindowSelect?(); return }
        if isQuickTranslating {
            let local = convert(event.locationInWindow, from: nil)
            if let pillFrame = quickTranslatePillHost?.frame, pillFrame.contains(local) {
                return
            }
            let activeRect = quickTranslateDisplayRect ?? selection
            if let activeRect, !activeRect.contains(local) {
                onFinishQuickTranslate?(.dismissed)
            }
            return
        }
        if isAnnotating { handleAnnotatingMouseDown(event); return }
        start = convert(event.locationInWindow, from: nil); cursorPoint = start; selection = nil; updateLoupeOverlay(); syncSelectionLayers()
    }

    override func mouseDragged(with event: NSEvent) {
        guard mode != .window, !isQuickTranslating else { return }
        if isAnnotating { handleAnnotatingMouseDragged(event); return }
        guard let start else { return }
        let cur = convert(event.locationInWindow, from: nil); cursorPoint = cur
        var w = abs(cur.x - start.x), h = abs(cur.y - start.y)
        if event.modifierFlags.contains(.shift) { w = max(w, h); h = w }
        let rawRect = NSRect(
            x: cur.x >= start.x ? start.x : start.x - w,
            y: cur.y >= start.y ? start.y : start.y - h,
            width: w,
            height: h
        )
        if let raw = CaptureSessionController.validIntersection(rawRect, with: bounds) {
            selection = SelectionRectGeometry.snapToPixels(raw, scale: CGFloat(snapshotScale), in: bounds)
        } else {
            selection = nil
        }
        updateLoupeOverlay()
        syncSelectionLayers()
    }

    override func mouseUp(with event: NSEvent) {
        guard mode != .window, !isQuickTranslating else { return }
        if isAnnotating { handleAnnotatingMouseUp(); return }
        if let selection, selection.width >= 4, selection.height >= 4 {
            let snapped = SelectionRectGeometry.snapToPixels(selection, scale: CGFloat(snapshotScale), in: bounds)
            self.selection = snapped
            if mode == .interactiveArea {
                onEnterInlineEdit?(snapped)
            } else if mode == .quickTranslate {
                onBeginQuickTranslate?(snapped)
            } else {
                onQuickFinish?(snapped)
            }
            return
        }
        if (mode == .interactiveArea || isDelayedMode),
           let h = CaptureSessionController.validIntersection(hoveredWindowRect, with: bounds),
           h.width >= 8,
           h.height >= 8 {
            let snapped = SelectionRectGeometry.snapToPixels(h, scale: CGFloat(snapshotScale), in: bounds)
            selection = snapped
            if mode == .interactiveArea { onEnterInlineEdit?(snapped) } else { onQuickFinish?(snapped) }
            return
        }
        start = nil; selection = nil; syncSelectionLayers()
    }

    func beginQuickTranslate(captured: CapturedImage, rect: NSRect) {
        isQuickTranslating = true
        quickTranslateCaptured = captured
        selection = rect
        quickTranslateDisplayRect = rect
        quickTranslateMaxAllowedHeight = rect.height
        loupeHost?.isHidden = true
        quickTranslatePillModel.phase = .translating
        layoutQuickTranslatePill(for: rect)
        syncSelectionLayers(redrawAnnotations: false)
    }

    func applyQuickTranslateResult(_ result: QuickTranslateOverlayResult) {
        quickTranslateResult = result
        quickTranslatePillModel.phase = .ready
        if let selection {
            let maxAllowedH = max(selection.height, selection.maxY - 62.0)
            quickTranslateMaxAllowedHeight = maxAllowedH
            let layout = TranslationOverlayRenderer.layoutBlocksWithFlow(
                result.blocks,
                in: selection,
                allowVerticalGrowth: true,
                maxDisplayHeight: maxAllowedH
            )
            let displayH = min(maxAllowedH, max(selection.height, layout.requiredDisplayHeight))
            let displayRect = NSRect(
                x: selection.minX,
                y: selection.maxY - displayH,
                width: selection.width,
                height: displayH
            )
            quickTranslateDisplayRect = displayRect
            layoutQuickTranslatePill(for: displayRect)
        }
        syncSelectionLayers(redrawAnnotations: true)
    }

    func handleQuickTranslateKeyDown(event: NSEvent) -> Bool {
        guard isQuickTranslating, quickTranslatePillModel.phase == .ready else { return false }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if mods.contains(.command),
           let chars = event.charactersIgnoringModifiers?.lowercased(),
           chars == "c" {
            if mods.contains(.shift) {
                triggerQuickTranslateCopyImage()
            } else {
                triggerQuickTranslateCopy()
            }
            return true
        }
        return false
    }

    private func triggerQuickTranslateCopy() {
        guard let text = quickTranslateResult?.translatedText, !text.isEmpty else {
            onFinishQuickTranslate?(.dismissed)
            return
        }
        quickTranslatePillModel.phase = .copied
        if let rect = quickTranslateDisplayRect ?? selection {
            layoutQuickTranslatePill(for: rect)
        }
        quickTranslateDismissTask?.cancel()
        quickTranslateDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(320))
            guard !Task.isCancelled else { return }
            self?.onFinishQuickTranslate?(.copied(text))
        }
    }

    private func triggerQuickTranslateCopyImage() {
        guard let captured = quickTranslateCaptured,
              let result = quickTranslateResult,
              !result.blocks.isEmpty else {
            onFinishQuickTranslate?(.dismissed)
            return
        }
        do {
            let composited = try TranslationOverlayRenderer.renderCompositeImage(
                base: captured.image,
                blocks: result.blocks,
                imageInset: 0,
                scale: captured.scale,
                allowVerticalGrowth: true,
                maxDisplayHeight: quickTranslateMaxAllowedHeight
            )
            quickTranslatePillModel.phase = .copiedImage
            if let rect = quickTranslateDisplayRect ?? selection {
                layoutQuickTranslatePill(for: rect)
            }
            quickTranslateDismissTask?.cancel()
            quickTranslateDismissTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(320))
                guard !Task.isCancelled else { return }
                self?.onFinishQuickTranslate?(.copiedImage(composited, captured.scale))
            }
        } catch {
            onFinishQuickTranslate?(.failed(error.localizedDescription))
        }
    }

    private func layoutQuickTranslatePill(for rect: NSRect) {
        let host: NSHostingView<QuickTranslateStatusPillView>
        if let existing = quickTranslatePillHost {
            host = existing
        } else {
            let view = QuickTranslateStatusPillView(
                model: quickTranslatePillModel,
                onCopyText: { [weak self] in self?.triggerQuickTranslateCopy() },
                onCopyImage: { [weak self] in self?.triggerQuickTranslateCopyImage() },
                onClose: { [weak self] in self?.onFinishQuickTranslate?(.dismissed) }
            )
            let created = NSHostingView(rootView: view)
            created.wantsLayer = true
            created.layer?.backgroundColor = NSColor.clear.cgColor
            addSubview(created)
            quickTranslatePillHost = created
            host = created
        }
        host.layoutSubtreeIfNeeded()
        let fit = host.fittingSize
        let w = max(120, fit.width)
        let h = max(34, fit.height)
        let x = max(12, min(bounds.width - w - 12, rect.midX - w / 2))
        var y = rect.minY - h - 10
        if y < 12 {
            y = rect.maxY + 10
            if y + h > bounds.height - 12 {
                y = max(12, rect.minY + 12)
            }
        }
        host.frame = NSRect(x: x, y: y, width: w, height: h)
        host.isHidden = false
    }

    func nudgeSelection(dx: CGFloat, dy: CGFloat) -> Bool {
        guard !isAnnotating, let rect = selection else { return false }
        selection = SelectionRectGeometry.move(rect, delta: CGPoint(x: dx, y: dy), in: bounds); syncSelectionLayers(); return true
    }

    func sampleColorAtCursor() -> SampledPixelColor? {
        guard let pt = cursorPoint ?? (window.map { convert($0.mouseLocationOutsideOfEventStream, from: nil) }) else { return nil }
        return PixelColorSampler.sample(
            from: snapshotImage,
            pixelX: Int((pt.x * snapshotScale).rounded(.down)),
            pixelY: Int(((snapshotCGFrame.height - pt.y) * snapshotScale).rounded(.down))
        )
    }

    func beginInlineAnnotation(captured: CapturedImage, rect: NSRect) {
        isAnnotating = true; capturedResult = captured; selection = rect
        loupeHost?.isHidden = true
        let store = EditorStore(document: AnnotationDocument(image: captured.image, scale: captured.scale))
        store.zoom = 1.0
        store.onCommitInlineText = { [weak self] in
            self?.textSession.commit()
        }
        store.onCancelInlineText = { [weak self] in
            self?.textSession.cancel()
        }
        store.onUndoInlineText = { [weak self] in
            self?.textSession.undoTyping() ?? false
        }
        editor = store
        let toolbar = InlineSelectionToolbar(
            editor: store, model: toolbarModel,
            onPin: { [weak self] in
                self?.finishInline { img, ed in
                    let screenRect: NSRect
                    if let rect = self?.selection, let scr = self?.window?.screen ?? NSScreen.main {
                        screenRect = NSRect(x: scr.frame.origin.x + rect.origin.x, y: scr.frame.origin.y + rect.origin.y, width: rect.width, height: rect.height)
                    } else {
                        screenRect = .zero
                    }
                    return .pin(img, ed, screenRect)
                }
            }, onSave: { [weak self] in self?.finishInline { .save($0, $1) } },
            onOpenDeepEditor: { [weak self] in guard let self else { return }; self.finishInline { .deepEdit($0, $1) } },
            onCopyAndClose: { [weak self] in self?.finishInline { .copy($0, $1) } }, onCancel: { [weak self] in self?.textSession.cancel(); self?.onCancel?() },
            onStartScrolling: { [weak self] in
                guard let self, let rect = self.selection, let scr = self.window?.screen ?? NSScreen.main else { return }
                let local = ScreenRect(
                    x: rect.origin.x,
                    y: self.snapshotCGFrame.height - rect.origin.y - rect.height,
                    width: rect.width,
                    height: rect.height
                )
                let global = NSRect(x: scr.frame.origin.x + rect.origin.x, y: scr.frame.origin.y + rect.origin.y, width: rect.width, height: rect.height)
                self.onCompleteOutcome?(.startScrolling(ScrollingCaptureTarget(displayID: self.snapshotDisplayID, localCGRect: local, screenRect: global, scale: self.snapshotScale)))
            }
        )
        let host = NSHostingView(rootView: toolbar); host.wantsLayer = true; host.layer?.backgroundColor = NSColor.clear.cgColor
        addSubview(host); toolbarHost = host; layoutToolbar(for: rect, recomputeSize: true); window?.invalidateCursorRects(for: self); invalidateAnnotationOverlay()

        cancellables.removeAll()
        store.$renderRevision.sink { [weak self] _ in
            self?.textSession.syncLifecycle(); self?.syncLiveTextOverlay(); self?.invalidateAnnotationOverlay()
        }.store(in: &cancellables)
        Publishers.Merge4(store.$tool.map { _ in () }, store.$selectedID.map { _ in () }, store.$isLiveTextActive.map { _ in () }, store.$isTranslationActive.map { _ in () })
            .sink { [weak self] in
                guard let self else { return }
                if self.editor?.isTranslationActive != true { self.hoveredTranslationBlockID = nil }
                self.textSession.syncLifecycle()
                self.syncLiveTextOverlay()
                self.window?.invalidateCursorRects(for: self)
                self.invalidateAnnotationOverlay()
                if let sel = self.selection {
                    DispatchQueue.main.async { [weak self] in
                        self?.layoutToolbar(for: sel, recomputeSize: true)
                    }
                }
            }.store(in: &cancellables)
        Publishers.Merge(
            store.$isEditingInlineText.removeDuplicates().map { _ in () },
            store.$isEditingHexField.removeDuplicates().map { _ in () }
        )
        .sink { [weak self] in
            self?.onTextInputFocusChanged?()
        }
        .store(in: &cancellables)
    }

    func contentsRect(for overlayView: ImageAnalysisOverlayView) -> CGRect { CGRect(x: 0, y: 0, width: 1, height: 1) }

    func textSelectionDidChange(_ overlayView: ImageAnalysisOverlayView) {
        editor?.liveTextSelectedText = overlayView.selectedText
    }

    func cancelInlineTextOrHexForEscape() -> Bool {
        if textSession.isActive {
            textSession.cancel()
            return true
        }
        if isEditingHexField {
            editor?.isEditingHexField = false
            window?.makeFirstResponder(self)
            return true
        }
        return false
    }

    func exitIntelligenceModeIfActive() -> Bool {
        guard let editor, editor.isIntelligenceActive || editor.isTranslationActive else { return false }
        translationInspector.hide()
        editor.setTranslationActive(false)
        editor.setIntelligenceActive(false)
        syncLiveTextOverlay()
        window?.invalidateCursorRects(for: self)
        invalidateAnnotationOverlay()
        return true
    }

    private func syncLiveTextOverlay() {
        guard let editor, let selection else { return }
        if !editor.isLiveTextActive && !editor.liveTextSelectedText.isEmpty {
            editor.liveTextSelectedText = ""
        }
        liveTextController.sync(in: self, below: toolbarHost, frame: selection, active: editor.isLiveTextActive, image: editor.document.image, delegate: self) { [weak self] analyzing in
            self?.toolbarModel.isAnalyzingLiveText = analyzing
        }
    }

    private func finishInline(_ make: (CapturedImage, EditorStore) -> InteractiveCaptureOutcome) {
        guard let captured = capturedResult, let editor else { return }; textSession.commit(); onCompleteOutcome?(make(captured, editor))
    }
    func setEditorForTesting(_ editor: EditorStore) {
        self.editor = editor
    }

    func teardownInlineAnnotation(preserveTranslation: Bool = false) {
        cancellables.removeAll()
        liveTextController.tearDown()
        translationInspector.close()
        if !preserveTranslation {
            editor?.translationStore.reset()
        }
        textSession.close()
        interactionEngine.reset(clearFreehandMemory: true)
        editor?.onCommitInlineText = nil
        editor?.onCancelInlineText = nil
        editor?.onUndoInlineText = nil
        toolbarHost?.removeFromSuperview()
        toolbarHost = nil
        sizeBadgeHost?.removeFromSuperview()
        sizeBadgeHost = nil
        editor = nil
        capturedResult = nil
    }
    func teardownForDealloc() {
        teardownInlineAnnotation(preserveTranslation: false)
        quickTranslateCaptured = nil
        quickTranslateResult = nil
        quickTranslateDisplayRect = nil
        quickTranslateMaxAllowedHeight = nil
        quickTranslateDismissTask?.cancel()
        quickTranslateDismissTask = nil
        quickTranslatePillHost?.removeFromSuperview()
        quickTranslatePillHost = nil
        snapshotLayerView.layer?.contents = nil
        loupeModel.patchImage = nil
        loupeHost?.removeFromSuperview()
        loupeHost = nil
        delayedHintHost?.removeFromSuperview()
        delayedHintHost = nil
        editor = nil
        capturedResult = nil
    }

    func handleKeyboardShortcut(event: NSEvent) -> Bool {
        if textSession.isActive || isEditingHexField { return false }
        guard let editor, let capturedResult else { return false }
        if event.keyCode == 36 || event.keyCode == 76 { onCompleteOutcome?(.copy(capturedResult, editor)); return true }
        let baseMods = event.modifierFlags.intersection([.command, .control, .option])
        if let chars = event.charactersIgnoringModifiers?.lowercased() {
            if baseMods == .command, chars == "c" {
                guard !editor.shouldYieldCopyShortcut else {
                    return false
                }
                finishInline { .copy($0, $1) }
                return true
            }
            if event.modifierFlags.contains(.command) {
                if chars == "z" {
                    if event.modifierFlags.contains(.shift) {
                        editor.redo()
                    } else {
                        editor.undo()
                    }
                    invalidateAnnotationOverlay()
                    return true
                }
                if chars == "d" {
                    _ = editor.duplicateSelectedAnnotation()
                    invalidateAnnotationOverlay()
                    return true
                }
                if chars == "s" {
                    onCompleteOutcome?(.save(capturedResult, editor))
                    return true
                }
            }
        }
        if event.keyCode == 51 || event.keyCode == 117 { editor.deleteSelected(); invalidateAnnotationOverlay(); return true }
        if editor.selectedID != nil {
            let step = event.modifierFlags.contains(.shift) ? 10.0 : 1.0
            let delta: (Double, Double)? = switch event.keyCode {
            case 123: (-step, 0)
            case 124: (step, 0)
            case 125: (0, step)
            case 126: (0, -step)
            default: nil
            }
            if let delta {
                editor.nudgeSelectedAnnotation(dx: delta.0, dy: delta.1)
                invalidateAnnotationOverlay()
                return true
            }
        }
        if canAdjustSelection, let selection {
            let step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
            let delta: CGPoint? = switch event.keyCode { case 123, 0: CGPoint(x: -step, y: 0); case 124, 2: CGPoint(x: step, y: 0); case 125, 1: CGPoint(x: 0, y: -step); case 126, 13: CGPoint(x: 0, y: step); default: nil }
            if let delta {
                let moved = SelectionRectGeometry.snapToPixels(
                    SelectionRectGeometry.move(selection, delta: delta, in: bounds),
                    scale: CGFloat(snapshotScale),
                    in: bounds
                )
                self.selection = moved; applyRecroppedSelection(moved); layoutToolbar(for: moved, recomputeSize: false); invalidateAnnotationOverlay(); return true
            }
        }
        return false
    }

    private func layoutToolbar(for rect: NSRect, recomputeSize: Bool = true) {
        guard let toolbarHost else { return }
        if recomputeSize || cachedToolbarSize == .zero {
            toolbarHost.layoutSubtreeIfNeeded()
            let f = toolbarHost.fittingSize
            cachedToolbarSize = NSSize(width: max(480, f.width), height: max(56, f.height))
        }
        let w = cachedToolbarSize.width, h = cachedToolbarSize.height
        let x = max(12, min(bounds.width - w - 12, rect.midX - w / 2))
        var y = rect.minY - h - 10; if y < 12 { y = rect.maxY + 10; if y + h > bounds.height - 12 { y = max(12, rect.minY + 12) } }
        toolbarHost.frame = NSRect(x: x, y: y, width: w, height: h)
    }

    private func handleAnnotatingMouseDown(_ event: NSEvent) {
        if textSession.isActive { textSession.commit() }
        guard let selection, let editor, let capturedResult else { return }
        if editor.isLiveTextActive { return }
        let local = convert(event.locationInWindow, from: nil)
        if editor.isTranslationActive {
            if !editor.translationStore.showingOriginal, !editor.translationStore.blocks.isEmpty,
               let hit = TranslationOverlayRenderer.hitTest(at: local, blocks: editor.translationStore.blocks, in: selection) {
                editor.translationStore.copyBlock(hit)
            }
            return
        }
        if canAdjustSelection {
            if let h = selectionHandlePoints(for: selection).first(where: { hypot(local.x - $0.1.x, local.y - $0.1.y) <= 8.0 })?.0 {
                dragMode = .resize(h, local, selection)
                toolbarHost?.isHidden = true
                return
            }
            if selection.contains(local) {
                if event.clickCount == 2 {
                    onCompleteOutcome?(.copy(capturedResult, editor))
                    return
                }
                dragMode = .move(local, selection)
                toolbarHost?.isHidden = true
                return
            }
        }
        guard selection.contains(local) else { return }
        let pt = docPoint(local, in: selection, docSize: editor.document.canvasSize)
        if event.clickCount == 2 {
            if let textAnn = editor.document.hitTestAnnotation(at: pt, matching: .text) { editor.selectAnnotation(id: textAnn.id); textSession.begin(textAnn, isDraft: false); return }
            if interactionEngine.handleDoubleClick(at: pt, in: editor) { invalidateAnnotationOverlay(); return }
            if editor.tool == .select { onCompleteOutcome?(.copy(capturedResult, editor)); return }
        }
        interactionEngine.begin(at: pt, in: editor, optionClone: event.modifierFlags.contains(.option)) { [weak self] in self?.textSession.begin($0, isDraft: true) }
        layoutToolbar(for: selection, recomputeSize: true); invalidateAnnotationOverlay()
    }

    private func handleAnnotatingMouseDragged(_ event: NSEvent) {
        guard let selection, let editor, !editor.isIntelligenceActive else { return }
        let local = convert(event.locationInWindow, from: nil)
        switch dragMode {
        case .move(let sm, let sr):
            let moved = SelectionRectGeometry.move(sr, delta: CGPoint(x: local.x - sm.x, y: local.y - sm.y), in: bounds)
            let next = SelectionRectGeometry.snapToPixels(moved, scale: CGFloat(snapshotScale), in: bounds)
            self.selection = next
            updateSizeBadgeOverlay(for: next)
            syncSelectionLayers(redrawAnnotations: false)
            return
        case .resize(let h, let sm, let sr):
            let resized = SelectionRectGeometry.resize(sr, handle: h, delta: CGPoint(x: local.x - sm.x, y: local.y - sm.y), in: bounds)
            let next = SelectionRectGeometry.snapToPixels(resized, scale: CGFloat(snapshotScale), in: bounds)
            self.selection = next
            updateSizeBadgeOverlay(for: next)
            syncSelectionLayers(redrawAnnotations: false)
            return
        case .none: break
        }
        interactionEngine.update(
            to: docPoint(local, in: selection, docSize: editor.document.canvasSize),
            square: event.modifierFlags.contains(.shift),
            fromCenter: event.modifierFlags.contains(.option),
            bypassSnap: event.modifierFlags.contains(.command),
            in: editor
        )
        invalidateAnnotationOverlay()
    }

    private func handleAnnotatingMouseUp() {
        guard let editor, let selection, !editor.isIntelligenceActive else { return }
        if case .none = dragMode { interactionEngine.finish(in: editor, isInlineTextActive: textSession.isActive); layoutToolbar(for: selection, recomputeSize: true); invalidateAnnotationOverlay(); return }
        dragMode = .none
        updateSizeBadgeOverlay(for: nil)
        applyRecroppedSelection(selection)
        layoutToolbar(for: selection, recomputeSize: false)
        toolbarHost?.isHidden = false
        window?.invalidateCursorRects(for: self)
        invalidateAnnotationOverlay()
    }

    private func applyRecroppedSelection(_ rect: NSRect) {
        guard let editor, let snapshot else { return }
        let localCG = ScreenRect(x: rect.origin.x, y: snapshotCGFrame.height - rect.origin.y - rect.height, width: rect.width, height: rect.height)
        guard let recropped = try? CaptureService.crop(snapshot: snapshot, localRect: localCG) else { return }
        capturedResult = recropped
        editor.replaceBaseImage(recropped.image, scale: recropped.scale)
    }

    private func selectionHandlePoints(for r: NSRect) -> [(SelectionEdgeHandle, NSPoint)] {
        [(.topLeft, .init(x: r.minX, y: r.maxY)), (.top, .init(x: r.midX, y: r.maxY)), (.topRight, .init(x: r.maxX, y: r.maxY)), (.right, .init(x: r.maxX, y: r.midY)),
         (.bottomRight, .init(x: r.maxX, y: r.minY)), (.bottom, .init(x: r.midX, y: r.minY)), (.bottomLeft, .init(x: r.minX, y: r.minY)), (.left, .init(x: r.minX, y: r.midY))]
    }

    private func updateSizeBadgeOverlay(for rect: NSRect?) {
        guard isAnnotating, let rect, !isDragNone else {
            sizeBadgeHost?.isHidden = true
            return
        }
        let nextLabel = "\(Int((rect.width * snapshotScale).rounded())) × \(Int((rect.height * snapshotScale).rounded())) px"
        let host: PassthroughSizeBadgeHost
        if let existing = sizeBadgeHost {
            host = existing
        } else {
            let created = PassthroughSizeBadgeHost(rootView: SelectionSizeBadgeGlassView(model: sizeBadgeModel))
            created.wantsLayer = true
            created.layer?.backgroundColor = NSColor.clear.cgColor
            addSubview(created)
            sizeBadgeHost = created
            host = created
        }
        if nextLabel != lastSizeBadgeLabel || cachedSizeBadgeSize == .zero {
            lastSizeBadgeLabel = nextLabel
            sizeBadgeModel.label = nextLabel
            host.layoutSubtreeIfNeeded()
            let fit = host.fittingSize
            cachedSizeBadgeSize = NSSize(width: max(72, fit.width), height: max(24, fit.height))
        }
        let bw = cachedSizeBadgeSize.width, bh = cachedSizeBadgeSize.height
        var y = rect.maxY + 6
        if y + bh > bounds.height - 6 { y = max(6, rect.maxY - bh - 6) }
        let x = max(6, min(bounds.width - bw - 6, rect.minX))
        host.frame = NSRect(x: x, y: y, width: bw, height: bh)
        host.isHidden = false
    }

    private func updateLoupeOverlay() {
        guard CaptureSessionController.shouldShowLoupe(
            isAnnotating: isAnnotating,
            isQuickTranslating: isQuickTranslating,
            isWindowMode: mode == .window
        ), let point = cursorPoint,
              window?.frame.contains(NSEvent.mouseLocation) == true else {
            loupeHost?.isHidden = true
            return
        }
        let sampled = sampleColorAtCursor() ?? SampledPixelColor(red: 0, green: 0, blue: 0)
        let isDragging = selection != nil
        let label = selection.map { "\(Int(($0.width * snapshotScale).rounded())) × \(Int(($0.height * snapshotScale).rounded())) px" }
            ?? (useRGBFormat ? sampled.rgbString : sampled.hexString)
        let px = Int((point.x * snapshotScale).rounded(.down))
        let py = Int(((snapshotCGFrame.height - point.y) * snapshotScale).rounded(.down))
        var patchImage: CGImage?
        if let loupe = SelectionRectGeometry.loupeSample(pixelX: px, pixelY: py, imageWidth: snapshotImage.width, imageHeight: snapshotImage.height, radius: 5) {
            patchImage = snapshotImage.cropping(to: CGRect(x: loupe.cropX, y: loupe.cropY, width: loupe.sampleWidth, height: loupe.sampleHeight))
        }

        loupeModel.patchImage = patchImage
        loupeModel.swatchColor = Color(.sRGB, red: Double(sampled.red) / 255, green: Double(sampled.green) / 255, blue: Double(sampled.blue) / 255, opacity: 1)
        loupeModel.label = label
        loupeModel.showHint = !isDragging

        let host: PassthroughLoupeHost
        if let existing = loupeHost {
            host = existing
        } else {
            let created = PassthroughLoupeHost(rootView: LoupeGlassCardView(model: loupeModel))
            created.wantsLayer = true
            created.layer?.backgroundColor = NSColor.clear.cgColor
            addSubview(created)
            loupeHost = created
            host = created
        }
        host.layoutSubtreeIfNeeded()
        let fit = host.fittingSize
        let cardW = max(132, fit.width), cardH = max(140, fit.height)
        var ox = point.x + 18, oy = point.y - cardH - 18
        if ox + cardW > bounds.width - 8 { ox = point.x - cardW - 18 }
        if oy < 8 { oy = point.y + 18 }
        host.frame = NSRect(x: ox, y: oy, width: cardW, height: cardH)
        host.isHidden = false
    }

    private func docPoint(_ pt: NSPoint, in selection: NSRect, docSize: CGSize) -> CGPoint {
        CGPoint(x: max(0, min(docSize.width, pt.x - selection.minX)), y: max(0, min(docSize.height, selection.maxY - pt.y)))
    }

    func showDelayedModeHint(seconds: Int) {
        delayedHintHost?.removeFromSuperview()
        let host = PassthroughDelayedBadgeHost(rootView: DelayedModeBadgeView(seconds: seconds))
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        addSubview(host)
        host.layoutSubtreeIfNeeded()
        let fit = host.fittingSize
        let w = max(130, fit.width)
        let h = max(28, fit.height)
        let x = max(12, (bounds.width - w) / 2)
        let y = max(12, bounds.height - h - 48)
        host.frame = NSRect(x: x, y: y, width: w, height: h)
        delayedHintHost = host
    }
}

@MainActor
private final class LoupeCardModel: ObservableObject {
    @Published var patchImage: CGImage?
    @Published var swatchColor: Color = .black
    @Published var label: String = "#000000"
    @Published var showHint: Bool = true
}

private final class PassthroughLoupeHost: NSHostingView<LoupeGlassCardView> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct LoupeGlassCardView: View {
    @ObservedObject var model: LoupeCardModel

    var body: some View {
        VStack(spacing: 7) {
            ZStack {
                if let cg = model.patchImage {
                    Image(decorative: cg, scale: 1.0)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 110, height: 110)
                } else {
                    Color.black.opacity(0.2)
                        .frame(width: 110, height: 110)
                }

                // Optical-precision crosshair reticle aligned to 11x11 sampled pixels (10pt per pixel)
                Canvas { context, _ in
                    let left: CGFloat = 0, right: CGFloat = 110
                    let top: CGFloat = 0, bottom: CGFloat = 110
                    let midX: CGFloat = 55, midY: CGFloat = 55
                    let boxMin: CGFloat = 50, boxMax: CGFloat = 60

                    let segments: [(CGPoint, CGPoint)] = [
                        (CGPoint(x: left, y: midY), CGPoint(x: boxMin, y: midY)),
                        (CGPoint(x: right, y: midY), CGPoint(x: boxMax, y: midY)),
                        (CGPoint(x: midX, y: top), CGPoint(x: midX, y: boxMin)),
                        (CGPoint(x: midX, y: bottom), CGPoint(x: midX, y: boxMax))
                    ]
                    for (start, end) in segments {
                        var path = Path()
                        path.move(to: start)
                        path.addLine(to: end)
                        let darkGrad = GraphicsContext.Shading.linearGradient(
                            Gradient(colors: [.black.opacity(0.06), .black.opacity(0.20)]),
                            startPoint: start,
                            endPoint: end
                        )
                        let lightGrad = GraphicsContext.Shading.linearGradient(
                            Gradient(colors: [.white.opacity(0.06), .white.opacity(0.85)]),
                            startPoint: start,
                            endPoint: end
                        )
                        context.stroke(path, with: darkGrad, lineWidth: 1.5)
                        context.stroke(path, with: lightGrad, lineWidth: 0.5)
                    }

                    let box = Path(CGRect(x: boxMin, y: boxMin, width: 10, height: 10))
                    context.stroke(box, with: .color(.black.opacity(0.55)), lineWidth: 1.5)
                    context.stroke(box, with: .color(.white.opacity(0.95)), lineWidth: 1.0)
                }
                .frame(width: 110, height: 110)
            }
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
            )

            VStack(spacing: 2) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(model.swatchColor)
                        .frame(width: 11, height: 11)
                        .overlay(Circle().strokeBorder(Color.primary.opacity(0.24), lineWidth: 0.75))
                    Text(model.label)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                if model.showHint {
                    Text("C 复制 · Tab 切换")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(8)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(4)
    }
}

@MainActor
private final class SizeBadgeModel: ObservableObject {
    @Published var label: String = ""
}

private final class PassthroughLayerView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class InlineAnnotationOverlayView: NSView {
    private let drawBlock: () -> Void
    init(drawBlock: @escaping () -> Void) {
        self.drawBlock = drawBlock
        super.init(frame: .zero)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) { drawBlock() }
}

private final class PassthroughSizeBadgeHost: NSHostingView<SelectionSizeBadgeGlassView> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct SelectionSizeBadgeGlassView: View {
    @ObservedObject var model: SizeBadgeModel

    var body: some View {
        Text(model.label)
            .font(.system(size: 11, weight: .semibold).monospacedDigit())
            .foregroundStyle(.primary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .glassEffect(.regular, in: .capsule)
            .padding(4)
    }
}

private final class PassthroughDelayedBadgeHost: NSHostingView<DelayedModeBadgeView> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct DelayedModeBadgeView: View {
    let seconds: Int

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "timer")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Color.accentColor)
            Text("\(seconds)s · 空格全屏")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.primary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .glassEffect(.regular, in: .capsule)
    }
}

@MainActor
final class QuickTranslatePillModel: ObservableObject {
    enum Phase: Equatable {
        case translating
        case ready
        case copied
        case copiedImage
    }

    @Published var phase: Phase = .translating
}

private struct QuickTranslateStatusPillView: View {
    @ObservedObject var model: QuickTranslatePillModel
    let onCopyText: () -> Void
    let onCopyImage: () -> Void
    let onClose: () -> Void

    var body: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                switch model.phase {
                case .translating:
                    ProgressView()
                        .controlSize(.small)
                    Text("正在翻译…")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary)
                    Divider()
                        .frame(height: 14)
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 20, height: 20)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("取消翻译 (Esc)")

                case .ready:
                    Button(action: onCopyText) {
                        HStack(spacing: 5) {
                            Image(systemName: "doc.on.doc")
                                .font(.system(size: 11.5, weight: .semibold))
                            Text("复制译文")
                                .font(.system(size: 12, weight: .medium))
                            Text("⌘C")
                                .font(.system(size: 10, weight: .medium, design: .rounded))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        }
                        .foregroundStyle(.primary)
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("复制译文到剪贴板 (⌘C)")

                    Divider()
                        .frame(height: 14)

                    Button(action: onCopyImage) {
                        HStack(spacing: 5) {
                            Image(systemName: "photo")
                                .font(.system(size: 11.5, weight: .semibold))
                            Text("复制图片")
                                .font(.system(size: 12, weight: .medium))
                            Text("⇧⌘C")
                                .font(.system(size: 10, weight: .medium, design: .rounded))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        }
                        .foregroundStyle(.primary)
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("复制翻译后的图片到剪贴板 (⇧⌘C)")

                    Divider()
                        .frame(height: 14)

                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 20, height: 20)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("关闭 (Esc)")

                case .copied:
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.green)
                    Text("已复制译文")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)

                case .copiedImage:
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.green)
                    Text("已复制图片")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .glassEffect(.regular, in: .capsule)
        }
        .padding(4)
        .fixedSize()
        .animation(.easeInOut(duration: 0.16), value: model.phase)
    }
}
