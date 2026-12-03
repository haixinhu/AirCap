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
private final class AreaSelectionView: FrozenImageView, NSTextFieldDelegate {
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

    // Annotation gesture state
    private var dragStartDoc: CGPoint?
    private var dragLastDoc: CGPoint?
    private var draggingID: UUID?
    private var resizeHandle: ResizeHandle?
    private var resizeOriginAnnotation: Annotation?
    private var draggingArrowEndpoint: Bool?
    private var creating = false
    private var changed = false
    private var inlineTextContainer: NSView?
    private var inlineTextField: NSTextField?
    private var inlineTextID: UUID?
    private var isDraftInlineText = false
    private var isClosingInlineText = false

    var isInlineTextActive: Bool { inlineTextField != nil }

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
                hiddenID: inlineTextID
            )
            drawSelectionHandles(editor: editor, in: selection)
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
        inlineTextField?.delegate = nil
        inlineTextField?.removeFromSuperview()
        inlineTextContainer?.removeFromSuperview()
        inlineTextContainer = nil
        inlineTextField = nil
        inlineTextID = nil
        editor?.onCommitInlineText = nil
        editor?.onCancelInlineText = nil
        toolbarHost?.removeFromSuperview()
        toolbarHost = nil
    }

    private func syncInlineEditorLifecycle() {
        guard let inlineTextID, let editor, let selection else { return }
        let exists = editor.document.annotations.contains { $0.id == inlineTextID && $0.kind == .text }
        if !exists || editor.selectedID != inlineTextID {
            commitInlineText()
            return
        }
        if let annotation = editor.document.annotations.first(where: { $0.id == inlineTextID }) {
            styleInlineTextField(for: annotation, in: selection)
        }
    }

    var isEditingHexField: Bool { editor?.isEditingHexField == true }

    func handleKeyboardShortcut(event: NSEvent) -> Bool {
        if inlineTextField != nil || isEditingHexField {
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
        if inlineTextField != nil { commitInlineText() }
        guard let selection, let editor, let capturedResult else { return }
        let localInView = convert(event.locationInWindow, from: nil)
        guard selection.contains(localInView) else { return }
        let point = docPoint(fromViewPoint: localInView, selection: selection, docSize: editor.document.canvasSize)

        if event.clickCount == 2 {
            if let textAnn = editor.document.annotations.reversed().first(where: {
                $0.kind == .text && $0.hitTest(point)
            }) {
                editor.selectAnnotation(id: textAnn.id)
                beginInlineText(textAnn, in: selection)
                return
            }
            if editor.tool == .select {
                // Double-click empty area in select mode copies & finishes
                onCompleteOutcome?(.copy(capturedResult, editor))
                return
            }
        }

        editor.beginGesture()
        changed = false
        dragStartDoc = point
        dragLastDoc = point

        if let selected = editor.document.annotations.first(where: { $0.id == editor.selectedID }) {
            let viewPt = viewPoint(forDocPoint: point, selection: selection)
            if selected.kind == .arrow {
                let sPt = viewPoint(forDocPoint: selected.start, selection: selection)
                let ePt = viewPoint(forDocPoint: selected.end, selection: selection)
                if hypot(ePt.x - viewPt.x, ePt.y - viewPt.y) <= 12 {
                    draggingArrowEndpoint = false
                    draggingID = selected.id
                    needsDisplay = true
                    return
                }
                if hypot(sPt.x - viewPt.x, sPt.y - viewPt.y) <= 12 {
                    draggingArrowEndpoint = true
                    draggingID = selected.id
                    needsDisplay = true
                    return
                }
            } else if let handle = resizeHandle(at: viewPt, for: selected, in: selection) {
                resizeHandle = handle
                resizeOriginAnnotation = selected
                draggingID = selected.id
                needsDisplay = true
                return
            }
        }

        if editor.tool == .select {
            if let hit = editor.document.annotations.reversed().first(where: { $0.hitTest(point) }) {
                editor.selectAnnotation(id: hit.id)
                draggingID = hit.id
                layoutToolbar(for: selection)
                needsDisplay = true
                return
            }
            editor.selectAnnotation(id: nil)
            draggingID = nil
            layoutToolbar(for: selection)
            needsDisplay = true
            return
        }

        if editor.tool == .text {
            if let existing = editor.document.annotations.reversed().first(where: { $0.kind == .text && $0.hitTest(point) }) {
                editor.selectAnnotation(id: existing.id)
                draggingID = existing.id
                layoutToolbar(for: selection)
                needsDisplay = true
                return
            }
            editor.endGesture(changed: false)
            let draft = editor.beginDraftTextAnnotation(at: point)
            draggingID = nil
            beginInlineText(draft, in: selection, isDraft: true)
            layoutToolbar(for: selection)
            needsDisplay = true
            return
        }

        switch editor.tool {
        case .select, .text:
            break
        case .counter:
            if let existing = editor.document.annotations.reversed().first(where: {
                $0.kind == .counter && $0.hitTest(point)
            }) {
                editor.selectAnnotation(id: existing.id)
                draggingID = existing.id
                layoutToolbar(for: selection)
                needsDisplay = true
                return
            }
            editor.endGesture(changed: false)
            let added = editor.addCounter(at: point)
            draggingID = added.id
            creating = true
        case .freehand:
            let ann = Annotation(
                kind: .freehand,
                start: point,
                end: point,
                color: editor.rgbaColor(),
                lineWidth: editor.lineWidth,
                points: [point]
            )
            editor.document.annotations.append(ann)
            editor.selectedID = ann.id
            draggingID = ann.id
            creating = true
        case .arrow, .rectangle, .ellipse, .blur:
            let kind: AnnotationKind = switch editor.tool {
            case .arrow: .arrow
            case .rectangle: .rectangle
            case .ellipse: .ellipse
            default: .blur
            }
            let ann = Annotation(
                kind: kind,
                start: point,
                end: point,
                color: editor.rgbaColor(),
                lineWidth: editor.lineWidth,
                blurIntensity: editor.blurIntensity
            )
            editor.document.annotations.append(ann)
            editor.selectedID = ann.id
            draggingID = ann.id
            creating = true
        default:
            break
        }
        layoutToolbar(for: selection)
        needsDisplay = true
    }

    private func handleAnnotatingMouseDragged(_ event: NSEvent) {
        guard let selection, let editor else { return }
        let local = convert(event.locationInWindow, from: nil)
        let point = docPoint(fromViewPoint: local, selection: selection, docSize: editor.document.canvasSize)
        defer { dragLastDoc = point }

        if let isStart = draggingArrowEndpoint, let draggingID,
           let idx = editor.document.annotations.firstIndex(where: { $0.id == draggingID }) {
            editor.document.annotations[idx] = AnnotationResizeGeometry.moveArrowEndpoint(
                editor.document.annotations[idx],
                isStart: isStart,
                to: point
            )
            changed = true
            needsDisplay = true
            return
        }
        if let resizeHandle, let draggingID,
           let origin = resizeOriginAnnotation,
           let idx = editor.document.annotations.firstIndex(where: { $0.id == draggingID }) {
            let resized = AnnotationResizeGeometry.resizeFromVisualPoint(
                origin,
                handle: resizeHandle,
                to: point
            )
            editor.document.annotations[idx] = resized
            if resized.kind == .text {
                editor.textSize = resized.textSize
            } else if resized.kind == .counter {
                editor.counterDiameter = max(24, min(64, resized.bounds.width))
            }
            changed = true
            needsDisplay = true
            return
        }
        guard let draggingID,
              let idx = editor.document.annotations.firstIndex(where: { $0.id == draggingID }) else { return }

        if creating, editor.tool == .counter, let dragStartDoc {
            let dist = hypot(point.x - dragStartDoc.x, point.y - dragStartDoc.y)
            if dist > 8.0 {
                let radius = max(12.0, min(48.0, dist))
                editor.document.annotations[idx].start = CGPoint(x: dragStartDoc.x - radius, y: dragStartDoc.y - radius)
                editor.document.annotations[idx].end = CGPoint(x: dragStartDoc.x + radius, y: dragStartDoc.y + radius)
                editor.counterDiameter = max(24.0, min(64.0, radius * 2.0))
                needsDisplay = true
            }
            return
        }

        if creating, editor.tool == .freehand {
            let last = editor.document.annotations[idx].points.last
            if last == nil || hypot(point.x - last!.x, point.y - last!.y) >= 1.5 {
                editor.document.annotations[idx].points.append(point)
                editor.document.annotations[idx].end = point
                changed = true
                needsDisplay = true
            }
            return
        }
        if creating, let dragStartDoc {
            var end = point
            if event.modifierFlags.contains(.shift), editor.tool != .arrow {
                let side = max(abs(point.x - dragStartDoc.x), abs(point.y - dragStartDoc.y))
                end = CGPoint(
                    x: dragStartDoc.x + (point.x >= dragStartDoc.x ? side : -side),
                    y: dragStartDoc.y + (point.y >= dragStartDoc.y ? side : -side)
                )
            }
            editor.document.annotations[idx].end = end
        } else if let dragLastDoc {
            editor.document.annotations[idx].translate(by: CGVector(
                dx: point.x - dragLastDoc.x,
                dy: point.y - dragLastDoc.y
            ))
        }
        changed = true
        needsDisplay = true
    }

    private func handleAnnotatingMouseUp() {
        if inlineTextField != nil && draggingID == nil && !creating { return }
        guard let editor, let selection else { return }
        if creating, let draggingID,
           let ann = editor.document.annotations.first(where: { $0.id == draggingID }),
           ann.kind != .arrow, ann.kind != .counter, ann.bounds.width < 2 && ann.bounds.height < 2 {
            editor.document.annotations.removeAll { $0.id == draggingID }
            editor.selectedID = nil
        } else if creating, let draggingID,
                  editor.document.annotations.first(where: { $0.id == draggingID })?.kind == .counter {
            changed = false
        } else {
            changed = changed || creating
        }
        editor.endGesture(changed: changed)
        dragStartDoc = nil
        dragLastDoc = nil
        draggingID = nil
        resizeHandle = nil
        resizeOriginAnnotation = nil
        draggingArrowEndpoint = nil
        creating = false
        changed = false
        layoutToolbar(for: selection)
        needsDisplay = true
    }

    private func beginInlineText(_ annotation: Annotation, in selection: NSRect, isDraft: Bool = false) {
        closeInlineTextField()
        isDraftInlineText = isDraft
        inlineTextID = annotation.id

        let layout = inlineTextLayout(for: annotation, text: annotation.text, in: selection)
        let container = NSView(frame: layout.containerFrame)
        container.wantsLayer = true

        let field = NSTextField(frame: layout.fieldFrame)
        field.delegate = self
        field.stringValue = annotation.text
        field.placeholderString = "输入文字…"
        field.isBordered = false
        field.isBezeled = false
        field.focusRingType = .none
        field.drawsBackground = false
        field.backgroundColor = .clear
        field.lineBreakMode = .byWordWrapping
        field.usesSingleLineMode = false
        field.cell?.wraps = true
        field.cell?.isScrollable = false

        field.isEditable = true
        field.isSelectable = true
        container.addSubview(field)
        inlineTextContainer = container
        inlineTextField = field
        styleInlineTextField(for: annotation, in: selection)
        addSubview(container)
        editor?.isEditingInlineText = true
        window?.makeFirstResponder(field)
        styleInlineTextField(for: annotation, in: selection)
        if !annotation.text.isEmpty {
            field.currentEditor()?.selectAll(nil)
        }
        needsDisplay = true
    }

    private func styleInlineTextField(for annotation: Annotation, in selection: NSRect) {
        guard let container = inlineTextContainer, let field = inlineTextField else { return }
        let targetFont = NSFont.systemFont(ofSize: annotation.textSize, weight: .semibold)
        let color = NSColor(
            srgbRed: annotation.color.red,
            green: annotation.color.green,
            blue: annotation.color.blue,
            alpha: annotation.color.alpha
        )
        let lum = 0.2126 * annotation.color.red + 0.7152 * annotation.color.green + 0.0722 * annotation.color.blue
        let targetTextColor: NSColor
        let targetAlignment: NSTextAlignment
        if annotation.textBackground != nil {
            container.layer?.backgroundColor = color.withAlphaComponent(0.94).cgColor
            targetTextColor = lum > 0.68
                ? NSColor(srgbRed: 0.10, green: 0.11, blue: 0.14, alpha: 1.0)
                : NSColor.white
            targetAlignment = .center
        } else {
            targetTextColor = color
            targetAlignment = .left
            container.layer?.backgroundColor = (lum > 0.60
                ? NSColor.black.withAlphaComponent(0.72)
                : NSColor.white.withAlphaComponent(0.92)).cgColor
        }
        container.layer?.borderWidth = 1.5
        container.layer?.borderColor = NSColor.controlAccentColor.cgColor

        let liveText = field.currentEditor()?.string ?? field.stringValue
        let layout = inlineTextLayout(for: annotation, text: liveText, in: selection)
        container.frame = layout.containerFrame
        field.frame = layout.fieldFrame
        container.layer?.cornerRadius = annotation.textBackground != nil
            ? min(10.0, layout.containerFrame.height * 0.38)
            : 6.0

        let placeholderStyle = NSMutableParagraphStyle()
        placeholderStyle.alignment = targetAlignment
        let placeholderAttr = NSAttributedString(
            string: "输入文字…",
            attributes: [
                .font: targetFont,
                .foregroundColor: targetTextColor.withAlphaComponent(0.58),
                .paragraphStyle: placeholderStyle
            ]
        )

        if let textView = field.currentEditor() as? NSTextView {
            textView.font = targetFont
            textView.textColor = targetTextColor
            textView.insertionPointColor = targetTextColor
            textView.alignment = targetAlignment
            var typing = textView.typingAttributes
            typing[.font] = targetFont
            typing[.foregroundColor] = targetTextColor
            textView.typingAttributes = typing
            if !textView.hasMarkedText(), let storage = textView.textStorage, storage.length > 0 {
                let fullRange = NSRange(location: 0, length: storage.length)
                storage.beginEditing()
                storage.addAttribute(.font, value: targetFont, range: fullRange)
                storage.addAttribute(.foregroundColor, value: targetTextColor, range: fullRange)
                storage.endEditing()
            }
            if textView.string.isEmpty {
                field.placeholderAttributedString = placeholderAttr
            }
        } else {
            field.font = targetFont
            field.textColor = targetTextColor
            field.alignment = targetAlignment
            field.placeholderAttributedString = placeholderAttr
        }
    }

    private func inlineTextLayout(for annotation: Annotation, text: String, in selection: NSRect) -> (containerFrame: NSRect, fieldFrame: NSRect) {
        let displayText = text.isEmpty ? "输入文字…" : text
        let font = NSFont.systemFont(ofSize: annotation.textSize, weight: .semibold)
        let padX: CGFloat = annotation.textBackground != nil
            ? max(8, annotation.textPillPadding.width)
            : 6
        let padY: CGFloat = annotation.textBackground != nil
            ? max(4, annotation.textPillPadding.height)
            : 4
        let originView = viewPoint(forDocPoint: annotation.bounds.origin, selection: selection)
        let maxFieldW = max(120, selection.maxX - originView.x - padX * 2 - 12)
        let measured = (displayText as NSString).boundingRect(
            with: NSSize(width: maxFieldW, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        )
        let fieldW = max(92, ceil(measured.width) + 20)
        let fieldH = max(ceil(annotation.textSize * 1.4), ceil(measured.height) + 6)
        let containerW = fieldW + padX * 2
        let containerH = fieldH + padY * 2
        var containerFrame = NSRect(
            x: originView.x - padX,
            y: originView.y - containerH + padY,
            width: containerW,
            height: containerH
        )
        if containerFrame.maxX > selection.maxX - 4 {
            containerFrame.origin.x = max(selection.minX + 4, selection.maxX - 4 - containerFrame.width)
        }
        if containerFrame.minX < selection.minX + 4 {
            containerFrame.origin.x = selection.minX + 4
        }
        if containerFrame.minY < selection.minY + 4 {
            containerFrame.origin.y = selection.minY + 4
        }
        if containerFrame.maxY > selection.maxY - 4 {
            containerFrame.origin.y = max(selection.minY + 4, selection.maxY - 4 - containerFrame.height)
        }
        let fieldFrame = NSRect(
            x: padX,
            y: padY,
            width: max(24, containerFrame.width - padX * 2),
            height: max(18, containerFrame.height - padY * 2)
        )
        return (containerFrame, fieldFrame)
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let container = inlineTextContainer,
              let field = inlineTextField,
              let id = inlineTextID,
              let selection,
              let annotation = editor?.document.annotations.first(where: { $0.id == id }) else { return }
        let liveText = field.currentEditor()?.string ?? field.stringValue
        let layout = inlineTextLayout(for: annotation, text: liveText, in: selection)
        container.frame = layout.containerFrame
        field.frame = layout.fieldFrame
        if annotation.textBackground != nil {
            container.layer?.cornerRadius = min(10.0, layout.containerFrame.height * 0.38)
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            let flags = NSApp.currentEvent?.modifierFlags ?? []
            if flags.contains(.shift) || flags.contains(.option) {
                textView.insertNewlineIgnoringFieldEditor(nil)
                return true
            }
            commitInlineText()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            cancelInlineText()
            return true
        }
        return false
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard !isClosingInlineText else { return }
        commitInlineText()
    }

    private func commitInlineText() {
        guard !isClosingInlineText, let field = inlineTextField, let id = inlineTextID else { return }
        isClosingInlineText = true
        let value = field.currentEditor()?.string ?? field.stringValue
        let wasDraft = isDraftInlineText
        closeInlineTextField()
        if wasDraft {
            editor?.commitDraftTextAnnotation(id: id, text: value)
        } else {
            editor?.updateText(id: id, text: value)
        }
        isClosingInlineText = false
    }

    private func cancelInlineText() {
        guard !isClosingInlineText else { return }
        isClosingInlineText = true
        let id = inlineTextID
        let wasDraft = isDraftInlineText
        closeInlineTextField()
        if wasDraft, let id {
            editor?.discardDraftTextAnnotation(id: id)
        }
        isClosingInlineText = false
    }

    private func closeInlineTextField() {
        inlineTextField?.delegate = nil
        inlineTextField?.removeFromSuperview()
        inlineTextContainer?.removeFromSuperview()
        inlineTextContainer = nil
        inlineTextField = nil
        inlineTextID = nil
        isDraftInlineText = false
        editor?.isEditingInlineText = false
        window?.makeFirstResponder(self)
        needsDisplay = true
    }

    // MARK: - Loupe & Handles Drawing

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

    private func drawSelectionHandles(editor: EditorStore, in selection: NSRect) {
        guard inlineTextField == nil,
              let selected = editor.document.annotations.first(where: { $0.id == editor.selectedID }) else { return }
        NSColor.controlAccentColor.setFill()
        if selected.kind == .arrow {
            for pt in [viewPoint(forDocPoint: selected.start, selection: selection),
                       viewPoint(forDocPoint: selected.end, selection: selection)] {
                let path = NSBezierPath(ovalIn: NSRect(x: pt.x - 5, y: pt.y - 5, width: 10, height: 10))
                path.fill()
                NSColor.white.setStroke()
                path.lineWidth = 1.5
                path.stroke()
            }
            return
        }
        for pt in handleLocations(for: selected, in: selection).values {
            let path = NSBezierPath(rect: NSRect(x: pt.x - 4, y: pt.y - 4, width: 8, height: 8))
            path.fill()
            NSColor.white.setStroke()
            path.lineWidth = 1
            path.stroke()
        }
    }

    private func resizeHandle(at point: NSPoint, for annotation: Annotation, in selection: NSRect) -> ResizeHandle? {
        handleLocations(for: annotation, in: selection).first(where: {
            hypot($0.value.x - point.x, $0.value.y - point.y) <= 12
        })?.key
    }

    private func handleLocations(for annotation: Annotation, in selection: NSRect) -> [ResizeHandle: NSPoint] {
        let b = annotation.visualBounds
        let rect = NSRect(
            x: selection.minX + b.minX,
            y: selection.maxY - b.maxY,
            width: b.width,
            height: b.height
        )
        return [
            .northWest: NSPoint(x: rect.minX, y: rect.maxY),
            .north: NSPoint(x: rect.midX, y: rect.maxY),
            .northEast: NSPoint(x: rect.maxX, y: rect.maxY),
            .east: NSPoint(x: rect.maxX, y: rect.midY),
            .southEast: NSPoint(x: rect.maxX, y: rect.minY),
            .south: NSPoint(x: rect.midX, y: rect.minY),
            .southWest: NSPoint(x: rect.minX, y: rect.minY),
            .west: NSPoint(x: rect.minX, y: rect.midY)
        ]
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
