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
    private var quickTranslateCopyTextHandler: (@MainActor (String) -> Void)?
    private var quickTranslateCopyImageHandler: (@MainActor (CGImage, Double) async throws -> Void)?
    private var quickTranslateCopyErrorHandler: (@MainActor (String) -> Void)?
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
        translator: @escaping @MainActor (CGImage) async throws -> QuickTranslateOverlayResult,
        onCopyText: (@MainActor (String) -> Void)? = nil,
        onCopyImage: (@MainActor (CGImage, Double) async throws -> Void)? = nil,
        onCopyError: (@MainActor (String) -> Void)? = nil
    ) async throws -> QuickTranslateOutcome {
        try ensureIdle()
        guard !Self.isRunningUnderAutomatedTests else {
            throw CaptureError.cancelled
        }
        snapshots = try await CaptureService.captureAllDisplays()
        windows = []
        quickTranslateHandler = translator
        quickTranslateCopyTextHandler = onCopyText
        quickTranslateCopyImageHandler = onCopyImage
        quickTranslateCopyErrorHandler = onCopyError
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
            view.onCopyQuickTranslateText = { [weak self] text in
                self?.quickTranslateCopyTextHandler?(text)
            }
            view.onCopyQuickTranslateImage = { [weak self] image, scale in
                if let handler = self?.quickTranslateCopyImageHandler {
                    try await handler(image, scale)
                }
            }
            view.onCopyQuickTranslateError = { [weak self] message in
                self?.quickTranslateCopyErrorHandler?(message)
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
            launchQuickTranslateTask(image: captured.sdrImage, handler: handler, view: view)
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
        quickTranslateCopyTextHandler = nil
        quickTranslateCopyImageHandler = nil
        quickTranslateCopyErrorHandler = nil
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

final class CapturePanel: NSPanel {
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

