import AnnotationEditorKit
import AppKit
import CaptureKitEngine
import Combine
import CoreFoundationKit
import Foundation
import SwiftUI
import VisionIntelKit

enum InteractiveCaptureOutcome {
    case copy(CapturedImage, EditorStore)
    case save(CapturedImage, EditorStore)
    case pin(CapturedImage, EditorStore)
    case deepEdit(CapturedImage, EditorStore, [BarcodeResult])
    case copiedColor(String)
    case cancelled
}

struct QuickRegionResult {
    let captured: CapturedImage
    let screenRect: NSRect
}

@MainActor
final class CaptureSessionController {
    private var panels: [NSPanel] = []
    private var snapshots: [DisplaySnapshot] = []
    private var windows: [CaptureWindowDescriptor] = []
    private var hoveredWindow: CaptureWindowDescriptor?
    private var keyMonitor: Any?
    private var quickContinuation: CheckedContinuation<QuickRegionResult, Error>?
    private var interactiveContinuation: CheckedContinuation<InteractiveCaptureOutcome, Error>?
    private var windowViews: [WindowSelectionView] = []
    private var areaViews: [AreaSelectionView] = []
    private var activeAnnotatingView: AreaSelectionView?
    private var useRGBColorFormat = false

    func captureInteractiveSession() async throws -> InteractiveCaptureOutcome {
        guard quickContinuation == nil && interactiveContinuation == nil else {
            throw CaptureError.sessionAlreadyActive
        }
        async let snapshotsTask = CaptureService.captureAllDisplays()
        async let windowsTask = CaptureService.availableWindows()
        let (snapshots, windows) = try await (snapshotsTask, windowsTask)
        self.snapshots = snapshots
        self.windows = windows
        return try await withCheckedThrowingContinuation { continuation in
            self.interactiveContinuation = continuation
            showInteractiveAreaPanels()
        }
    }

    func captureQuickRegion() async throws -> QuickRegionResult {
        guard quickContinuation == nil && interactiveContinuation == nil else {
            throw CaptureError.sessionAlreadyActive
        }
        let snapshots = try await CaptureService.captureAllDisplays()
        self.snapshots = snapshots
        self.windows = []
        return try await withCheckedThrowingContinuation { continuation in
            self.quickContinuation = continuation
            showQuickAreaPanels()
        }
    }

    func captureRegion() async throws -> CapturedImage {
        try await captureQuickRegion().captured
    }

    func captureWindowSelection() async throws -> CapturedImage {
        guard quickContinuation == nil && interactiveContinuation == nil else {
            throw CaptureError.sessionAlreadyActive
        }
        async let snapshotsTask = CaptureService.captureAllDisplays()
        async let windowsTask = CaptureService.availableWindows()
        let (snapshots, windows) = try await (snapshotsTask, windowsTask)
        self.snapshots = snapshots
        self.windows = windows
        let result = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<QuickRegionResult, Error>) in
            self.quickContinuation = continuation
            showWindowPanels()
        }
        return result.captured
    }

    func cancel() {
        if quickContinuation != nil {
            resumeQuick(.failure(CaptureError.cancelled))
        } else if interactiveContinuation != nil {
            resumeInteractive(.success(.cancelled))
        }
    }

    private func showQuickAreaPanels() {
        var views: [AreaSelectionView] = []
        for snapshot in snapshots {
            guard let screen = screen(for: snapshot.displayID) else { continue }
            let view = AreaSelectionView(snapshot: snapshot, allowInlineEdit: false)
            view.onQuickFinish = { [weak self] localRect in
                self?.finishQuickRegion(snapshot: snapshot, screen: screen, viewRect: localRect)
            }
            view.onCancel = { [weak self] in self?.cancel() }
            views.append(view)
            let panel = CapturePanel(screen: screen, contentView: view)
            panels.append(panel)
            panel.orderFrontRegardless()
        }
        guard !views.isEmpty else {
            resumeQuick(.failure(CaptureError.noDisplay))
            return
        }
        areaViews = views
        beginOverlaySession()
    }

    private func showInteractiveAreaPanels() {
        var views: [AreaSelectionView] = []
        for snapshot in snapshots {
            guard let screen = screen(for: snapshot.displayID) else { continue }
            let view = AreaSelectionView(snapshot: snapshot, allowInlineEdit: true)
            view.onHoverSelecting = { [weak self] in
                self?.updateInteractiveHover()
            }
            view.onEnterInlineEdit = { [weak self, weak view] localRect in
                guard let self, let view else { return }
                self.enterInlineEdit(view: view, snapshot: snapshot, viewRect: localRect)
            }
            view.onCompleteOutcome = { [weak self] outcome in
                self?.resumeInteractive(.success(outcome))
            }
            view.onCancel = { [weak self] in self?.cancel() }
            views.append(view)
            let panel = CapturePanel(screen: screen, contentView: view)
            panels.append(panel)
            panel.orderFrontRegardless()
        }
        guard !views.isEmpty else {
            resumeInteractive(.failure(CaptureError.noDisplay))
            return
        }
        areaViews = views
        beginOverlaySession()
        updateInteractiveHover()
    }

    private func showWindowPanels() {
        var views: [WindowSelectionView] = []
        for snapshot in snapshots {
            guard let screen = screen(for: snapshot.displayID) else { continue }
            let view = WindowSelectionView(snapshot: snapshot)
            view.onHover = { [weak self] in self?.updateHoveredWindow() }
            view.onSelect = { [weak self] in
                guard let window = self?.hoveredWindow else { return }
                self?.finishWindow(window)
            }
            view.onCancel = { [weak self] in self?.cancel() }
            views.append(view)
            let panel = CapturePanel(screen: screen, contentView: view)
            panels.append(panel)
            panel.orderFrontRegardless()
        }
        guard !views.isEmpty else {
            resumeQuick(.failure(CaptureError.noDisplay))
            return
        }
        windowViews = views
        beginOverlaySession()
    }

    private func beginOverlaySession() {
        NSApp.presentationOptions = [.disableScreenCornerInteractions]
        panels.first?.makeKeyAndOrderFront(nil)
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if event.keyCode == 53 {
                if let active = self.activeAnnotatingView, active.isInlineTextActive || active.isEditingHexField {
                    return event
                }
                self.cancel()
                return nil
            }
            if let active = self.activeAnnotatingView {
                if active.isEditingHexField {
                    return event
                }
                if active.handleKeyboardShortcut(event: event) {
                    return nil
                }
                return event
            }
            // Selecting phase shortcuts: C = copy pixel color, Tab = toggle HEX/RGB
            if event.keyCode == 8, event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
                if self.copyHoveredPixelColor() {
                    return nil
                }
            } else if event.keyCode == 48 {
                self.useRGBColorFormat.toggle()
                for view in self.areaViews {
                    view.useRGBFormat = self.useRGBColorFormat
                    view.needsDisplay = true
                }
                return nil
            } else if self.handleWASDNudge(event: event) {
                return nil
            }
            return event
        }
    }

    private func handleWASDNudge(event: NSEvent) -> Bool {
        let delta: CGPoint? = switch event.keyCode {
        case 13: CGPoint(x: 0, y: 1)   // W up
        case 1: CGPoint(x: 0, y: -1)   // S down
        case 0: CGPoint(x: -1, y: 0)   // A left
        case 2: CGPoint(x: 1, y: 0)    // D right
        default: nil
        }
        guard let delta else { return false }
        for view in areaViews where view.nudgeSelection(dx: delta.x, dy: delta.y) {
            return true
        }
        return false
    }

    private func copyHoveredPixelColor() -> Bool {
        let mouse = NSEvent.mouseLocation
        guard let view = areaViews.first(where: { view in
            view.window?.frame.contains(mouse) == true
        }), let color = view.sampleColorAtCursor() else {
            return false
        }
        let text = useRGBColorFormat ? color.rgbString : color.hexString
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        if interactiveContinuation != nil {
            resumeInteractive(.success(.copiedColor(text)))
        }
        return true
    }

    private func updateInteractiveHover() {
        let mouse = NSEvent.mouseLocation
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let point = CGPoint(x: mouse.x, y: primaryHeight - mouse.y)
        hoveredWindow = windows.first { descriptor in
            CGRect(
                x: descriptor.frame.x,
                y: descriptor.frame.y,
                width: descriptor.frame.width,
                height: descriptor.frame.height
            ).contains(point)
        }
        for view in areaViews {
            view.hoveredWindowRect = highlightRect(for: hoveredWindow, snapshot: view.snapshot)
            view.useRGBFormat = useRGBColorFormat
            view.needsDisplay = true
        }
    }

    private func enterInlineEdit(view: AreaSelectionView, snapshot: DisplaySnapshot, viewRect: NSRect) {
        let localCG = ScreenRect(
            x: viewRect.origin.x,
            y: snapshot.cgFrame.height - viewRect.origin.y - viewRect.height,
            width: viewRect.width,
            height: viewRect.height
        )
        do {
            let captured = try CaptureService.crop(snapshot: snapshot, localRect: localCG)
            activeAnnotatingView = view
            // Hide other panels so focus stays cleanly on the edited region
            for other in panels where other !== view.window {
                other.orderOut(nil)
            }
            view.window?.makeKeyAndOrderFront(nil)
            view.beginInlineAnnotation(captured: captured, rect: viewRect)
        } catch {
            resumeInteractive(.failure(error))
        }
    }

    private func finishQuickRegion(snapshot: DisplaySnapshot, screen: NSScreen, viewRect: NSRect) {
        let localCG = ScreenRect(
            x: viewRect.origin.x,
            y: snapshot.cgFrame.height - viewRect.origin.y - viewRect.height,
            width: viewRect.width,
            height: viewRect.height
        )
        let globalRect = NSRect(
            x: screen.frame.origin.x + viewRect.origin.x,
            y: screen.frame.origin.y + viewRect.origin.y,
            width: viewRect.width,
            height: viewRect.height
        )
        do {
            let captured = try CaptureService.crop(snapshot: snapshot, localRect: localCG)
            resumeQuick(.success(QuickRegionResult(captured: captured, screenRect: globalRect)))
        } catch {
            resumeQuick(.failure(error))
        }
    }

    private func updateHoveredWindow() {
        let mouse = NSEvent.mouseLocation
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let point = CGPoint(x: mouse.x, y: primaryHeight - mouse.y)
        hoveredWindow = windows.first { descriptor in
            CGRect(
                x: descriptor.frame.x,
                y: descriptor.frame.y,
                width: descriptor.frame.width,
                height: descriptor.frame.height
            ).contains(point)
        }
        for view in windowViews {
            view.highlightedRect = highlightRect(for: hoveredWindow, snapshot: view.snapshot)
            view.needsDisplay = true
        }
    }

    private func highlightRect(
        for window: CaptureWindowDescriptor?,
        snapshot: DisplaySnapshot
    ) -> NSRect? {
        guard let window else { return nil }
        let localX = window.frame.x - snapshot.cgFrame.x
        let localY = window.frame.y - snapshot.cgFrame.y
        return NSRect(
            x: localX,
            y: snapshot.cgFrame.height - localY - window.frame.height,
            width: window.frame.width,
            height: window.frame.height
        )
    }

    private func finishWindow(_ window: CaptureWindowDescriptor) {
        clearPanels()
        Task { @MainActor in
            do {
                let captured = try await CaptureService.captureWindow(id: window.id)
                resumeQuick(.success(QuickRegionResult(captured: captured, screenRect: .zero)))
            } catch {
                resumeQuick(.failure(error))
            }
        }
    }

    private func screen(for displayID: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { screen in
            (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
        }
    }

    private func resumeQuick(_ result: Result<QuickRegionResult, Error>) {
        guard let continuation = quickContinuation else { return }
        quickContinuation = nil
        cleanupSession()
        switch result {
        case .success(let value): continuation.resume(returning: value)
        case .failure(let error): continuation.resume(throwing: error)
        }
    }

    private func resumeInteractive(_ result: Result<InteractiveCaptureOutcome, Error>) {
        guard let continuation = interactiveContinuation else { return }
        interactiveContinuation = nil
        cleanupSession()
        switch result {
        case .success(let value): continuation.resume(returning: value)
        case .failure(let error): continuation.resume(throwing: error)
        }
    }

    private func cleanupSession() {
        activeAnnotatingView?.teardownInlineAnnotation()
        activeAnnotatingView = nil
        clearPanels()
        snapshots = []
        windows = []
        hoveredWindow = nil
    }

    private func clearPanels() {
        panels.forEach { $0.close() }
        panels = []
        windowViews = []
        areaViews = []
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        NSApp.presentationOptions = []
    }
}

private final class CapturePanel: NSPanel {
    init(screen: NSScreen, contentView: NSView) {
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.contentView = contentView
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        isOpaque = false
        backgroundColor = .clear
        acceptsMouseMovedEvents = true
    }

    override var canBecomeKey: Bool { true }
}

private class FrozenImageView: NSView {
    let snapshot: DisplaySnapshot
    let image: NSImage

    init(snapshot: DisplaySnapshot) {
        self.snapshot = snapshot
        let logical = ScreenCoordinateMapper.logicalSize(
            pixelWidth: snapshot.image.width,
            pixelHeight: snapshot.image.height,
            scale: snapshot.scale
        )
        self.image = NSImage(
            cgImage: snapshot.image,
            size: NSSize(width: logical.width, height: logical.height)
        )
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        image.draw(in: bounds)
    }
}

@MainActor
private final class AreaSelectionView: FrozenImageView {
    var onQuickFinish: ((NSRect) -> Void)?
    var onHoverSelecting: (() -> Void)?
    var onEnterInlineEdit: ((NSRect) -> Void)?
    var onCompleteOutcome: ((InteractiveCaptureOutcome) -> Void)?
    var onCancel: (() -> Void)?

    var hoveredWindowRect: NSRect?
    var useRGBFormat = false

    private let allowInlineEdit: Bool
    private var tracking: NSTrackingArea?
    private var start: NSPoint?
    private var selection: NSRect?
    private var cursorPoint: NSPoint?

    // Inline editing state
    private var isAnnotating = false
    private var capturedResult: CapturedImage?
    private var editor: EditorStore?
    private var toolbarModel = InlineSelectionToolbarModel()
    private var toolbarHost: NSHostingView<InlineSelectionToolbar>?
    private var qrTask: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []

    private lazy var interactionEngine = CanvasInteractionEngine(
        supportsCropAndEffects: false,
        docToView: { [weak self] point in
            guard let self, let selection = self.selection else { return .zero }
            return self.viewPoint(forDocPoint: point, selection: selection)
        },
        docRectToView: { [weak self] rect in
            guard let self, let selection = self.selection else { return .zero }
            return NSRect(
                x: selection.minX + rect.minX,
                y: selection.maxY - rect.maxY,
                width: rect.width,
                height: rect.height
            )
        },
        zoomProvider: { 1.0 }
    )
    private lazy var textSession = InlineTextSession(
        hostView: self,
        storeProvider: { [weak self] in self?.editor },
        docToView: { [weak self] point in
            guard let self, let selection = self.selection else { return .zero }
            return self.viewPoint(forDocPoint: point, selection: selection)
        },
        containerBounds: { [weak self] in self?.selection ?? .zero },
        zoomProvider: { 1.0 },
        onNeedsDisplay: { [weak self] in self?.needsDisplay = true }
    )

    var isInlineTextActive: Bool { textSession.isActive }

    init(snapshot: DisplaySnapshot, allowInlineEdit: Bool) {
        self.allowInlineEdit = allowInlineEdit
        super.init(snapshot: snapshot)
    }

    required init?(coder: NSCoder) { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: isAnnotating ? .arrow : .crosshair)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let shade = NSBezierPath(rect: bounds)
        if let activeRect = selection ?? (start == nil && allowInlineEdit ? hoveredWindowRect?.intersection(bounds) : nil) {
            shade.append(NSBezierPath(rect: activeRect))
        }
        shade.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(isAnnotating ? 0.42 : 0.28).setFill()
        shade.fill()

        if isAnnotating, let selection, let editor {
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: selection).addClip()
            AnnotationRenderer.draw(
                document: editor.document,
                in: selection,
                zoom: 1.0,
                selectedID: editor.selectedID,
                hiddenID: textSession.activeAnnotationID
            )
            if !textSession.isActive {
                interactionEngine.drawHandles(for: editor)
            }
            NSGraphicsContext.restoreGraphicsState()

            NSColor.white.withAlphaComponent(0.9).setStroke()
            let border = NSBezierPath(rect: selection)
            border.lineWidth = 1.5
            border.stroke()
            return
        }

        if let selection {
            NSColor.systemBlue.setStroke()
            let border = NSBezierPath(rect: selection)
            border.lineWidth = 2
            border.stroke()
        } else if allowInlineEdit, start == nil, let hovered = hoveredWindowRect?.intersection(bounds) {
            NSColor.systemBlue.setStroke()
            let border = NSBezierPath(rect: hovered)
            border.lineWidth = 2.5
            border.stroke()
        }

        if let cursorPoint, window?.frame.contains(NSEvent.mouseLocation) == true {
            drawLoupe(at: cursorPoint)
        }
    }

    override func mouseMoved(with event: NSEvent) {
        guard !isAnnotating else { return }
        cursorPoint = convert(event.locationInWindow, from: nil)
        onHoverSelecting?()
        needsDisplay = true
    }

    override func mouseEntered(with event: NSEvent) {
        guard !isAnnotating else { return }
        cursorPoint = convert(event.locationInWindow, from: nil)
        onHoverSelecting?()
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        if isAnnotating {
            handleAnnotatingMouseDown(event)
            return
        }
        start = convert(event.locationInWindow, from: nil)
        cursorPoint = start
        selection = nil
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        if isAnnotating {
            handleAnnotatingMouseDragged(event)
            return
        }
        guard let start else { return }
        let current = convert(event.locationInWindow, from: nil)
        cursorPoint = current
        selection = normalizedRect(from: start, to: current, square: event.modifierFlags.contains(.shift))
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        if isAnnotating {
            handleAnnotatingMouseUp()
            return
        }
        if let selection, selection.width >= 4, selection.height >= 4 {
            if allowInlineEdit {
                self.selection = selection
                onEnterInlineEdit?(selection)
            } else {
                onQuickFinish?(selection)
            }
            return
        }
        if allowInlineEdit, let hovered = hoveredWindowRect?.intersection(bounds), hovered.width >= 8, hovered.height >= 8 {
            self.selection = hovered
            onEnterInlineEdit?(hovered)
            return
        }
        start = nil
        selection = nil
        needsDisplay = true
    }

    func nudgeSelection(dx: CGFloat, dy: CGFloat) -> Bool {
        guard !isAnnotating, var rect = selection else { return false }
        rect.origin.x = max(0, min(bounds.width - rect.width, rect.origin.x + dx))
        rect.origin.y = max(0, min(bounds.height - rect.height, rect.origin.y + dy))
        selection = rect
        needsDisplay = true
        return true
    }

    func sampleColorAtCursor() -> SampledPixelColor? {
        guard let point = cursorPoint ?? (window.map { convert($0.mouseLocationOutsideOfEventStream, from: nil) }) else {
            return nil
        }
        let px = Int((point.x * snapshot.scale).rounded(.down))
        let py = Int(((snapshot.cgFrame.height - point.y) * snapshot.scale).rounded(.down))
        return PixelColorSampler.sample(from: snapshot.image, pixelX: px, pixelY: py)
    }

    func beginInlineAnnotation(captured: CapturedImage, rect: NSRect) {
        self.isAnnotating = true
        self.capturedResult = captured
        self.selection = rect
        let store = EditorStore(document: AnnotationDocument(image: captured.image, scale: captured.scale))
        store.zoom = 1.0
        store.onCommitInlineText = { [weak self] in self?.commitInlineText() }
        store.onCancelInlineText = { [weak self] in self?.cancelInlineText() }
        self.editor = store

        let toolbar = InlineSelectionToolbar(
            editor: store,
            model: toolbarModel,
            onPin: { [weak self] in
                guard let self, let captured = self.capturedResult, let editor = self.editor else { return }
                self.commitInlineText()
                self.onCompleteOutcome?(.pin(captured, editor))
            },
            onSave: { [weak self] in
                guard let self, let captured = self.capturedResult, let editor = self.editor else { return }
                self.commitInlineText()
                self.onCompleteOutcome?(.save(captured, editor))
            },
            onOpenDeepEditor: { [weak self] in
                guard let self, let captured = self.capturedResult, let editor = self.editor else { return }
                self.commitInlineText()
                self.onCompleteOutcome?(.deepEdit(captured, editor, self.toolbarModel.qrResults))
            },
            onCopyAndClose: { [weak self] in
                guard let self, let captured = self.capturedResult, let editor = self.editor else { return }
                self.commitInlineText()
                self.onCompleteOutcome?(.copy(captured, editor))
            },
            onCancel: { [weak self] in
                self?.cancelInlineText()
                self?.onCancel?()
            },
            onCopyQR: { result in
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(result.payload, forType: .string)
            },
            onOpenQR: { [weak self] result in
                guard let url = BarcodeLinkPolicy.validatedWebURL(from: result.payload) else { return }
                NSWorkspace.shared.open(url)
                self?.onCancel?()
            }
        )
        let host = NSHostingView(rootView: toolbar)
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        addSubview(host)
        toolbarHost = host
        layoutToolbar(for: rect)
        window?.invalidateCursorRects(for: self)
        needsDisplay = true

        cancellables.removeAll()
        store.$renderRevision
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.syncInlineEditorLifecycle()
                self?.needsDisplay = true
            }
            .store(in: &cancellables)
        store.$tool
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.syncInlineEditorLifecycle()
                self.needsDisplay = true
                if let selection = self.selection {
                    DispatchQueue.main.async { [weak self] in
                        self?.layoutToolbar(for: selection)
                    }
                }
            }
            .store(in: &cancellables)
        store.$selectedID
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.syncInlineEditorLifecycle()
                self.needsDisplay = true
                if let selection = self.selection {
                    DispatchQueue.main.async { [weak self] in
                        self?.layoutToolbar(for: selection)
                    }
                }
            }
            .store(in: &cancellables)

        // Silent background QR scan
        qrTask?.cancel()
        let imageToScan = captured.image
        qrTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            let results = (try? await BarcodeService.detect(image: imageToScan)) ?? []
            guard !Task.isCancelled, let self else { return }
            self.toolbarModel.qrResults = results
            if let selection = self.selection {
                self.layoutToolbar(for: selection)
            }
        }
    }

    func teardownInlineAnnotation() {
        cancellables.removeAll()
        qrTask?.cancel()
        qrTask = nil
        textSession.close()
        interactionEngine.reset()
        editor?.onCommitInlineText = nil
        editor?.onCancelInlineText = nil
        toolbarHost?.removeFromSuperview()
        toolbarHost = nil
    }

    private func syncInlineEditorLifecycle() {
        textSession.syncLifecycle()
    }

    var isEditingHexField: Bool { editor?.isEditingHexField == true }

    func handleKeyboardShortcut(event: NSEvent) -> Bool {
        if textSession.isActive || isEditingHexField {
            // Let NSTextField + NSTextFieldDelegate handle all keys (IME-safe Enter/Esc/Delete)
            return false
        }
        guard let editor, let capturedResult else { return false }
        if event.keyCode == 36 || event.keyCode == 76 {
            onCompleteOutcome?(.copy(capturedResult, editor))
            return true
        }
        if event.modifierFlags.contains(.command),
           let chars = event.charactersIgnoringModifiers?.lowercased() {
            if chars == "z" {
                if event.modifierFlags.contains(.shift) { editor.redo() } else { editor.undo() }
                needsDisplay = true
                return true
            }
            if chars == "s" {
                onCompleteOutcome?(.save(capturedResult, editor))
                return true
            }
        }
        if event.keyCode == 51 || event.keyCode == 117 {
            editor.deleteSelected()
            needsDisplay = true
            return true
        }
        return false
    }

    private func layoutToolbar(for rect: NSRect) {
        guard let toolbarHost else { return }
        toolbarHost.layoutSubtreeIfNeeded()
        let fitting = toolbarHost.fittingSize
        let width = max(480, fitting.width)
        let height = max(56, fitting.height)
        var x = rect.midX - width / 2
        x = max(12, min(bounds.width - width - 12, x))
        var y = rect.minY - height - 10
        if y < 12 {
            y = rect.maxY + 10
            if y + height > bounds.height - 12 {
                y = max(12, rect.minY + 12)
            }
        }
        toolbarHost.frame = NSRect(x: x, y: y, width: width, height: height)
    }

    // MARK: - Inline Annotation Canvas Mouse Handling

    private func handleAnnotatingMouseDown(_ event: NSEvent) {
        if textSession.isActive { commitInlineText() }
        guard let selection, let editor, let capturedResult else { return }
        let localInView = convert(event.locationInWindow, from: nil)
        guard selection.contains(localInView) else { return }
        let point = docPoint(fromViewPoint: localInView, selection: selection, docSize: editor.document.canvasSize)

        if event.clickCount == 2 {
            if let textAnn = editor.document.hitTestAnnotation(at: point, matching: .text) {
                editor.selectAnnotation(id: textAnn.id)
                textSession.begin(textAnn, isDraft: false)
                return
            }
            if editor.tool == .select {
                // Double-click empty area in select mode copies & finishes
                onCompleteOutcome?(.copy(capturedResult, editor))
                return
            }
        }

        interactionEngine.begin(at: point, in: editor) { [weak self] draft in
            self?.textSession.begin(draft, isDraft: true)
        }
        layoutToolbar(for: selection)
        needsDisplay = true
    }

    private func handleAnnotatingMouseDragged(_ event: NSEvent) {
        guard let selection, let editor else { return }
        let local = convert(event.locationInWindow, from: nil)
        let point = docPoint(fromViewPoint: local, selection: selection, docSize: editor.document.canvasSize)
        interactionEngine.update(to: point, square: event.modifierFlags.contains(.shift), in: editor)
        needsDisplay = true
    }

    private func handleAnnotatingMouseUp() {
        guard let editor, let selection else { return }
        interactionEngine.finish(in: editor, isInlineTextActive: textSession.isActive)
        layoutToolbar(for: selection)
        needsDisplay = true
    }

    private func commitInlineText() {
        textSession.commit()
    }

    private func cancelInlineText() {
        textSession.cancel()
    }

    // MARK: - Loupe & Helpers

    private func drawLoupe(at point: NSPoint) {
        let loupeSize: CGFloat = 120
        let infoHeight: CGFloat = 38
        let totalHeight = loupeSize + infoHeight
        var originX = point.x + 18
        var originY = point.y - totalHeight - 18
        if originX + loupeSize > bounds.width - 8 {
            originX = point.x - loupeSize - 18
        }
        if originY < 8 {
            originY = point.y + 18
        }
        let loupeRect = NSRect(x: originX, y: originY + infoHeight, width: loupeSize, height: loupeSize)
        let infoRect = NSRect(x: originX, y: originY, width: loupeSize, height: infoHeight)
        let cardRect = NSRect(x: originX, y: originY, width: loupeSize, height: totalHeight)

        let px = Int((point.x * snapshot.scale).rounded(.down))
        let py = Int(((snapshot.cgFrame.height - point.y) * snapshot.scale).rounded(.down))
        let gridRadius = 5 // 11x11 pixels
        let sampleSide = gridRadius * 2 + 1
        let cell = loupeSize / CGFloat(sampleSide)

        NSGraphicsContext.saveGraphicsState()
        let cardPath = NSBezierPath(roundedRect: cardRect, xRadius: 8, yRadius: 8)
        cardPath.addClip()

        NSColor(white: 0.12, alpha: 0.92).setFill()
        cardRect.fill()

        let srcX = max(0, min(snapshot.image.width - sampleSide, px - gridRadius))
        let srcY = max(0, min(snapshot.image.height - sampleSide, py - gridRadius))
        if let patch = snapshot.image.cropping(to: CGRect(x: srcX, y: srcY, width: sampleSide, height: sampleSide)),
           let cgContext = NSGraphicsContext.current?.cgContext {
            cgContext.saveGState()
            cgContext.interpolationQuality = .none
            cgContext.draw(patch, in: loupeRect)
            cgContext.restoreGState()
        }

        // Crosshair on center pixel
        let centerRect = NSRect(
            x: loupeRect.minX + CGFloat(gridRadius) * cell,
            y: loupeRect.minY + CGFloat(gridRadius) * cell,
            width: cell,
            height: cell
        )
        NSColor.white.setStroke()
        let cross = NSBezierPath(rect: centerRect)
        cross.lineWidth = 1.5
        cross.stroke()

        // Info panel
        let sampled = sampleColorAtCursor() ?? SampledPixelColor(red: 0, green: 0, blue: 0)
        let swatchRect = NSRect(x: infoRect.minX + 7, y: infoRect.maxY - 17, width: 11, height: 11)
        NSColor(
            calibratedRed: Double(sampled.red) / 255,
            green: Double(sampled.green) / 255,
            blue: Double(sampled.blue) / 255,
            alpha: 1
        ).setFill()
        NSBezierPath(roundedRect: swatchRect, xRadius: 2, yRadius: 2).fill()

        let colorLabel = useRGBFormat ? sampled.rgbString : sampled.hexString
        (colorLabel as NSString).draw(
            at: NSPoint(x: swatchRect.maxX + 5, y: infoRect.maxY - 18),
            withAttributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 10, weight: .semibold),
                .foregroundColor: NSColor.white
            ]
        )

        let subText: String
        if let selection {
            let pw = Int((selection.width * snapshot.scale).rounded())
            let ph = Int((selection.height * snapshot.scale).rounded())
            subText = "\(pw)×\(ph) px"
        } else {
            subText = "C 复制 · Tab 切换"
        }
        (subText as NSString).draw(
            at: NSPoint(x: infoRect.minX + 7, y: infoRect.minY + 5),
            withAttributes: [
                .font: NSFont.systemFont(ofSize: 9.5),
                .foregroundColor: NSColor.white.withAlphaComponent(0.75)
            ]
        )
        NSGraphicsContext.restoreGraphicsState()

        NSColor.white.withAlphaComponent(0.35).setStroke()
        cardPath.lineWidth = 1
        cardPath.stroke()
    }

    private func docPoint(fromViewPoint point: NSPoint, selection: NSRect, docSize: CGSize) -> CGPoint {
        CGPoint(
            x: max(0, min(docSize.width, point.x - selection.minX)),
            y: max(0, min(docSize.height, selection.maxY - point.y))
        )
    }

    private func viewPoint(forDocPoint point: CGPoint, selection: NSRect) -> NSPoint {
        NSPoint(x: selection.minX + point.x, y: selection.maxY - point.y)
    }

    private func normalizedRect(from start: NSPoint, to end: NSPoint, square: Bool) -> NSRect {
        var width = abs(end.x - start.x)
        var height = abs(end.y - start.y)
        if square { width = max(width, height); height = width }
        let x = end.x >= start.x ? start.x : start.x - width
        let y = end.y >= start.y ? start.y : start.y - height
        return NSRect(x: x, y: y, width: width, height: height).intersection(bounds)
    }
}

private final class WindowSelectionView: FrozenImageView {
    var highlightedRect: NSRect?
    var onHover: (() -> Void)?
    var onSelect: (() -> Void)?
    var onCancel: (() -> Void)?
    private var tracking: NSTrackingArea?

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        NSColor.black.withAlphaComponent(0.12).setFill()
        bounds.fill()
        if let highlightedRect {
            NSColor.systemBlue.withAlphaComponent(0.18).setFill()
            highlightedRect.fill()
            NSColor.systemBlue.setStroke()
            let border = NSBezierPath(rect: highlightedRect)
            border.lineWidth = 3
            border.stroke()
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseMoved(with event: NSEvent) { onHover?() }
    override func mouseEntered(with event: NSEvent) { onHover?() }
    override func mouseDown(with event: NSEvent) { onSelect?() }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onCancel?() }
    }
}
