import AnnotationEditorKit
import AppKit
import CoreFoundationKit
import Foundation
import IntelligenceOverlayKit
import VisionKit

struct AnnotationCanvasGeometry: Equatable {
    let containerRect: NSRect
    let imageRect: NSRect
    let zoom: Double

    func viewPoint(_ p: CGPoint) -> NSPoint {
        NSPoint(x: containerRect.minX + p.x * zoom, y: containerRect.maxY - p.y * zoom)
    }

    func viewRect(_ r: CGRect) -> NSRect {
        NSRect(
            x: containerRect.minX + r.minX * zoom,
            y: containerRect.maxY - r.maxY * zoom,
            width: r.width * zoom,
            height: r.height * zoom
        )
    }

    func docPoint(from localPoint: NSPoint, canvasSize: CGSize) -> CGPoint {
        let z = max(0.0001, zoom)
        return CGPoint(
            x: max(0, min(canvasSize.width, (localPoint.x - containerRect.minX) / z)),
            y: max(0, min(canvasSize.height, (containerRect.maxY - localPoint.y) / z))
        )
    }

    static func deepEditor(bounds: NSRect, document: AnnotationDocument, zoom: Double) -> AnnotationCanvasGeometry {
        let base = AnnotationCanvasGeometry(containerRect: bounds, imageRect: bounds, zoom: zoom)
        let p = document.backdrop?.padding ?? 0
        let imgRect = base.viewRect(CGRect(origin: CGPoint(x: p, y: p), size: document.baseCanvasSize))
        return AnnotationCanvasGeometry(containerRect: bounds, imageRect: imgRect, zoom: zoom)
    }

    static func inlineSelection(selection: NSRect) -> AnnotationCanvasGeometry {
        AnnotationCanvasGeometry(containerRect: selection, imageRect: selection, zoom: 1.0)
    }
}

@MainActor
struct AnnotationCanvasHostConfig {
    let supportsCropAndEffects: Bool
    let inspectorWindowLevel: NSWindow.Level
    let supportsSpotlightOpacityHotkeys: Bool
    let supportsPassiveLiveText: Bool

    static let deepEditor = AnnotationCanvasHostConfig(
        supportsCropAndEffects: true,
        inspectorWindowLevel: .floating,
        supportsSpotlightOpacityHotkeys: true,
        supportsPassiveLiveText: true
    )

    static let inlineCapture = AnnotationCanvasHostConfig(
        supportsCropAndEffects: false,
        inspectorWindowLevel: CapturePanel.inspectorLevel,
        supportsSpotlightOpacityHotkeys: false,
        supportsPassiveLiveText: false
    )
}

enum CanvasPointerDownOutcome: Equatable {
    case ignored
    case handledWithoutDrag
    case beganInteraction(draggingID: UUID?, isCrop: Bool)
    case unhandledDoubleClickInSelectMode
}

@MainActor
final class UnifiedAnnotationCanvasController: NSObject, ImageAnalysisOverlayViewDelegate {
    private weak var hostView: NSView?
    private let config: AnnotationCanvasHostConfig
    private let storeProvider: () -> EditorStore?
    private let geometryProvider: () -> AnnotationCanvasGeometry?
    private let onInvalidateCanvas: (NSRect?) -> Void
    private let onInvalidateOverlay: (NSRect?) -> Void
    private let onCursorStateChanged: () -> Void

    let interactionEngine: CanvasInteractionEngine
    let textSession: InlineTextSession
    let liveTextController = LiveTextOverlayController()
    let translationInspector = TranslationInspectorPanelController()

    private(set) var hoveredTranslationBlockID: UUID?
    private(set) var hoveredHandleCursor: NSCursor?
    private(set) var hoveredAnnotationCursor = false

    var isTranslationInspectorPresented: Bool { translationInspector.isPresented }
    var isInlineTextActive: Bool { textSession.isActive }
    var hasMarkedText: Bool { textSession.hasMarkedText }
    var activeInlineTextAnnotationID: UUID? { textSession.activeAnnotationID }

    var shouldEnablePassiveLiveText: Bool {
        guard config.supportsPassiveLiveText, let store = storeProvider() else { return false }
        return store.tool == .select
            && !store.isTranslationActive
            && !store.isBackdropPanelActive
            && !store.isTallImage
            && !textSession.isActive
    }

    init(
        hostView: NSView,
        config: AnnotationCanvasHostConfig,
        storeProvider: @escaping () -> EditorStore?,
        geometryProvider: @escaping () -> AnnotationCanvasGeometry?,
        onInvalidateCanvas: @escaping (NSRect?) -> Void,
        onInvalidateOverlay: @escaping (NSRect?) -> Void,
        onCursorStateChanged: @escaping () -> Void
    ) {
        self.hostView = hostView
        self.config = config
        self.storeProvider = storeProvider
        self.geometryProvider = geometryProvider
        self.onInvalidateCanvas = onInvalidateCanvas
        self.onInvalidateOverlay = onInvalidateOverlay
        self.onCursorStateChanged = onCursorStateChanged
        self.interactionEngine = CanvasInteractionEngine(
            supportsCropAndEffects: config.supportsCropAndEffects,
            docToView: { geometryProvider()?.viewPoint($0) ?? .zero },
            docRectToView: { geometryProvider()?.viewRect($0) ?? .zero },
            zoomProvider: { geometryProvider()?.zoom ?? 1.0 },
            onCanvasNeedsDisplay: { onInvalidateCanvas(nil) }
        )
        self.textSession = InlineTextSession(
            hostView: hostView,
            storeProvider: storeProvider,
            docToView: { geometryProvider()?.viewPoint($0) ?? .zero },
            containerBounds: { geometryProvider()?.containerRect ?? .zero },
            zoomProvider: { geometryProvider()?.zoom ?? 1.0 },
            onNeedsDisplay: { onInvalidateCanvas(nil) }
        )
        super.init()
    }

    isolated deinit {
        closeForDeinit()
    }

    func closeForDeinit() {
        translationInspector.close()
        liveTextController.tearDown()
    }

    func tearDown(preserveTranslation: Bool) {
        liveTextController.tearDown()
        translationInspector.close()
        hoveredTranslationBlockID = nil
        hoveredHandleCursor = nil
        hoveredAnnotationCursor = false
        let store = storeProvider()
        if !preserveTranslation {
            store?.translationStore.reset()
        }
        textSession.close()
        interactionEngine.reset(clearFreehandMemory: true)
        store?.resetInteractiveDrag()
        unbindInlineTextCallbacks(from: store)
    }

    func bindInlineTextCallbacks(to store: EditorStore) {
        store.onCommitInlineText = { [weak self] in self?.commitInlineText() }
        store.onCancelInlineText = { [weak self] in self?.cancelInlineText() }
        store.onUndoInlineText = { [weak self] in self?.undoInlineText() ?? false }
    }

    func unbindInlineTextCallbacks(from store: EditorStore?) {
        store?.onCommitInlineText = nil
        store?.onCancelInlineText = nil
        store?.onUndoInlineText = nil
    }

    func syncInlineEditorLifecycle() { textSession.syncLifecycle() }
    func commitInlineText() { textSession.commit() }
    func commitInlineTextIfActive() {
        if textSession.isActive {
            textSession.commit()
        }
    }
    func cancelInlineText() { textSession.cancel() }
    func undoInlineText() -> Bool { textSession.undoTyping() }

    func syncLiveTextOverlay(
        below anchorView: NSView? = nil,
        frame: NSRect? = nil,
        onAnalyzingChange: ((Bool) -> Void)? = nil
    ) {
        guard let hostView, let store = storeProvider() else { return }
        if (config.supportsCropAndEffects || ArchitectureFlags.unifiedCanvasEnabled),
           store.document.image.height > AnnotationRenderer.metalTextureSafeLimit {
            if !store.liveTextSelectedText.isEmpty { store.liveTextSelectedText = "" }
            liveTextController.sync(in: hostView, below: anchorView, frame: frame, active: false, image: store.intelligenceImage, delegate: self) { _ in }
            return
        }
        let active = store.isLiveTextActive || shouldEnablePassiveLiveText
        if !active && !store.liveTextSelectedText.isEmpty {
            store.liveTextSelectedText = ""
        }
        SessionCacheScope.withSession(store.sessionContext) {
            liveTextController.sync(
                in: hostView,
                below: anchorView,
                frame: frame,
                active: active,
                image: store.intelligenceImage,
                delegate: self,
                onAnalyzingChange: onAnalyzingChange
            )
        }
    }

    func contentsRect(for overlayView: ImageAnalysisOverlayView) -> CGRect {
        guard let store = storeProvider(), let b = store.document.backdrop else {
            return CGRect(x: 0, y: 0, width: 1, height: 1)
        }
        let c = store.document.canvasSize
        let base = store.document.baseCanvasSize
        return CGRect(
            x: b.padding / max(1, c.width),
            y: b.padding / max(1, c.height),
            width: base.width / max(1, c.width),
            height: base.height / max(1, c.height)
        )
    }

    func handleLiveTextSelectionChanged(_ selected: String) {
        guard let store = storeProvider() else { return }
        store.liveTextSelectedText = selected
        if !selected.isEmpty,
           (config.supportsCropAndEffects || ArchitectureFlags.unifiedCanvasEnabled),
           store.selectedID != nil {
            store.selectAnnotation(id: nil)
        }
    }

    func textSelectionDidChange(_ overlayView: ImageAnalysisOverlayView) {
        handleLiveTextSelectionChanged(overlayView.selectedText)
    }

    func shouldCapturePassiveLiveTextHitTest(at localPoint: NSPoint) -> Bool {
        guard let store = storeProvider(), let geo = geometryProvider() else { return false }
        if let sel = store.selectedAnnotation, interactionEngine.hasSelectedHandle(at: localPoint, for: sel) {
            return true
        }
        let docPt = geo.docPoint(from: localPoint, canvasSize: store.document.canvasSize)
        return store.document.hitTestAnnotation(at: docPt) != nil
    }

    func handleMouseMoved(at localPoint: NSPoint, suppressAnnotationHover: Bool = false) {
        guard let hostView, let store = storeProvider(), let geo = geometryProvider() else { return }
        if store.isTranslationActive && !store.translationStore.showingOriginal && !store.translationStore.blocks.isEmpty {
            let res = SessionCacheScope.withSession(store.sessionContext) {
                TranslationHoverHelper.updateHover(
                    at: localPoint,
                    blocks: store.translationStore.blocks,
                    imageRect: geo.imageRect,
                    in: hostView,
                    inspector: translationInspector,
                    level: config.inspectorWindowLevel,
                    currentHoveredID: hoveredTranslationBlockID
                )
            }
            if hoveredHandleCursor != nil || hoveredAnnotationCursor {
                hoveredHandleCursor = nil
                hoveredAnnotationCursor = false
                onCursorStateChanged()
            }
            if res.changed {
                hoveredTranslationBlockID = res.hoveredID
                onInvalidateOverlay(nil)
            }
            return
        }
        clearHoveredTranslationBlock()
        if config.supportsCropAndEffects && store.tool == .crop && !store.isLiveTextActive && !store.isBackdropPanelActive && !textSession.isActive {
            let cropCursor = interactionEngine.cropCursor(at: localPoint, for: store.pendingCrop)
            if hoveredHandleCursor !== cropCursor || hoveredAnnotationCursor {
                hoveredHandleCursor = cropCursor
                hoveredAnnotationCursor = false
                onCursorStateChanged()
            }
            return
        }
        if suppressAnnotationHover
            || store.isLiveTextActive
            || store.isBackdropPanelActive
            || (config.supportsCropAndEffects && store.tool == .crop)
            || textSession.isActive {
            if hoveredHandleCursor != nil || hoveredAnnotationCursor {
                hoveredHandleCursor = nil
                hoveredAnnotationCursor = false
                onCursorStateChanged()
            }
            return
        }
        let handleCursor = store.selectedAnnotation.flatMap {
            interactionEngine.cursorForSelectedHandle(at: localPoint, for: $0)
        }
        let allowOpenHand = config.supportsCropAndEffects || ArchitectureFlags.unifiedCanvasEnabled
        let onAnnotation = allowOpenHand
            && handleCursor == nil
            && geo.containerRect.contains(localPoint)
            && store.document.hitTestAnnotation(at: geo.docPoint(from: localPoint, canvasSize: store.document.canvasSize)) != nil
        if handleCursor !== hoveredHandleCursor || onAnnotation != hoveredAnnotationCursor {
            hoveredHandleCursor = handleCursor
            hoveredAnnotationCursor = onAnnotation
            onCursorStateChanged()
        }
    }

    func handleMouseExited() {
        if config.supportsCropAndEffects || ArchitectureFlags.unifiedCanvasEnabled {
            clearHoveredTranslationBlock()
        }
        if hoveredHandleCursor != nil || hoveredAnnotationCursor {
            hoveredHandleCursor = nil
            hoveredAnnotationCursor = false
            onCursorStateChanged()
        }
    }

    func clearHoveredTranslationBlock() {
        translationInspector.hide()
        guard hoveredTranslationBlockID != nil else { return }
        hoveredTranslationBlockID = nil
        onCursorStateChanged()
        onInvalidateOverlay(nil)
    }

    func resolvedCursor(fallback: NSCursor? = nil) -> NSCursor? {
        if storeProvider()?.isTranslationActive == true && hoveredTranslationBlockID != nil {
            return .pointingHand
        }
        if let hoveredHandleCursor {
            return hoveredHandleCursor
        }
        if hoveredAnnotationCursor {
            return .openHand
        }
        return fallback
    }

    func handleTranslationClickIfActive(at localPoint: NSPoint) -> Bool {
        guard let store = storeProvider(), let geo = geometryProvider() else { return false }
        if config.supportsCropAndEffects || ArchitectureFlags.unifiedCanvasEnabled {
            if let hostView {
                hostView.window?.makeFirstResponder(hostView)
            }
            if !store.liveTextSelectedText.isEmpty {
                liveTextController.clearSelection()
                store.liveTextSelectedText = ""
            }
        }
        return SessionCacheScope.withSession(store.sessionContext) {
            TranslationHoverHelper.handleClickCopy(at: localPoint, store: store, imageRect: geo.imageRect)
        }
    }

    func handleMouseDown(
        localPoint: NSPoint,
        clickCount: Int,
        modifierFlags: NSEvent.ModifierFlags
    ) -> CanvasPointerDownOutcome {
        guard let store = storeProvider(), !store.isLiveTextActive else { return .ignored }
        if handleTranslationClickIfActive(at: localPoint) {
            return .handledWithoutDrag
        }
        commitInlineTextIfActive()
        return handleAnnotationMouseDown(localPoint: localPoint, clickCount: clickCount, modifierFlags: modifierFlags)
    }

    func handleAnnotationMouseDown(
        localPoint: NSPoint,
        clickCount: Int,
        modifierFlags: NSEvent.ModifierFlags
    ) -> CanvasPointerDownOutcome {
        guard let store = storeProvider(),
              let geo = geometryProvider(),
              !store.isLiveTextActive,
              !store.isBackdropPanelActive else {
            return .ignored
        }
        if config.supportsCropAndEffects || ArchitectureFlags.unifiedCanvasEnabled {
            if let hostView {
                hostView.window?.makeFirstResponder(hostView)
            }
            if !store.liveTextSelectedText.isEmpty {
                liveTextController.clearSelection()
                store.liveTextSelectedText = ""
            }
        }
        let pt = geo.docPoint(from: localPoint, canvasSize: store.document.canvasSize)
        if clickCount == 2 {
            if (!config.supportsCropAndEffects || store.tool != .crop),
               let text = store.document.hitTestAnnotation(at: pt, matching: .text) {
                store.selectAnnotation(id: text.id)
                textSession.begin(text, isDraft: false)
                return .handledWithoutDrag
            }
            if interactionEngine.handleDoubleClick(at: pt, in: store) {
                onInvalidateCanvas(nil)
                return .handledWithoutDrag
            }
            if !config.supportsCropAndEffects && store.tool == .select {
                return .unhandledDoubleClickInSelectMode
            }
        }
        interactionEngine.begin(at: pt, in: store, optionClone: modifierFlags.contains(.option)) { [weak self] in
            self?.textSession.begin($0, isDraft: true)
        }
        return .beganInteraction(
            draggingID: interactionEngine.draggingID,
            isCrop: config.supportsCropAndEffects && store.tool == .crop
        )
    }

    static func combinedDirtyRect(_ oldRect: NSRect?, _ newRect: NSRect?) -> NSRect? {
        switch (oldRect, newRect) {
        case let (old?, new?): NSUnionRect(old, new)
        case let (old?, nil): old
        case let (nil, new?): new
        case (nil, nil): nil
        }
    }

    static func snapGuideDirtyRect(for guide: SnapGuideLine) -> NSRect {
        let minSpan = min(guide.start, guide.end)
        let spanLength = max(4.0, abs(guide.end - guide.start) + 4.0)
        switch guide.axis {
        case .vertical:
            return NSRect(x: guide.position - 2.0, y: minSpan - 2.0, width: 4.0, height: spanLength)
        case .horizontal:
            return NSRect(x: minSpan - 2.0, y: guide.position - 2.0, width: spanLength, height: 4.0)
        }
    }

    func currentInteractionBounds(for store: EditorStore) -> NSRect? {
        var rect = interactionEngine.dragRect ?? store.pendingCrop ?? store.selectedAnnotation?.visualBounds
        for guide in interactionEngine.activeSnapGuides {
            rect = Self.combinedDirtyRect(rect, Self.snapGuideDirtyRect(for: guide))
        }
        return rect
    }

    @discardableResult
    func handleMouseDragged(localPoint: NSPoint, modifierFlags: NSEvent.ModifierFlags) -> NSRect? {
        guard let store = storeProvider(),
              let geo = geometryProvider(),
              !store.isLiveTextActive && !store.isTranslationActive && !store.isBackdropPanelActive && !textSession.isActive else {
            return nil
        }
        let oldSelectionRect = currentInteractionBounds(for: store)
        interactionEngine.update(
            to: geo.docPoint(from: localPoint, canvasSize: store.document.canvasSize),
            square: modifierFlags.contains(.shift),
            fromCenter: modifierFlags.contains(.option),
            bypassSnap: modifierFlags.contains(.command),
            in: store
        )
        let newSelectionRect = currentInteractionBounds(for: store)
        let affected = Self.combinedDirtyRect(oldSelectionRect, newSelectionRect)
        let pad = max(64.0, (store.selectedAnnotation?.lineWidth ?? 6.0) * geo.zoom * 4.5 + 24.0)
        return affected.map { geo.viewRect($0).insetBy(dx: -pad, dy: -pad) }
    }

    @discardableResult
    func handleMouseUp() -> Bool {
        guard let store = storeProvider(),
              !store.isLiveTextActive && !store.isTranslationActive && !store.isBackdropPanelActive && !textSession.isActive else {
            return false
        }
        interactionEngine.finish(in: store, isInlineTextActive: textSession.isActive)
        return true
    }

    func handleEditingKeyDown(event: NSEvent) -> Bool {
        guard let store = storeProvider(), !textSession.isActive, !store.isEditingHexField else { return false }
        if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "d" {
            _ = store.duplicateSelectedAnnotation()
            onInvalidateCanvas(nil)
            return true
        }
        if store.selectedID != nil,
           let delta = CanvasNudgeKeyHelper.nudgeDelta(for: event.keyCode, shift: event.modifierFlags.contains(.shift)) {
            store.nudgeSelectedAnnotation(dx: delta.0, dy: delta.1)
            onInvalidateCanvas(nil)
            return true
        }
        if config.supportsSpotlightOpacityHotkeys,
           event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
           let sel = store.document.annotations.first(where: { $0.id == store.selectedID }),
           sel.kind == .spotlight,
           let ch = event.charactersIgnoringModifiers,
           ch.count == 1,
           let key = Int(ch) {
            store.applySpotlightOpacity(key)
            return true
        }
        if event.keyCode == 51 || event.keyCode == 117 {
            store.deleteSelected()
            onInvalidateCanvas(nil)
            return true
        }
        if event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
           !store.isTranslationActive,
           !store.isLiveTextActive,
           !store.isBackdropPanelActive,
           let ch = event.charactersIgnoringModifiers?.lowercased(),
           ch.count == 1,
           let mappedTool = Self.tool(forShortcutKey: ch, supportsCropAndEffects: config.supportsCropAndEffects) {
            store.selectTool(mappedTool)
            onInvalidateCanvas(nil)
            return true
        }
        return false
    }

    static func tool(forShortcutKey key: String, supportsCropAndEffects: Bool) -> EditorTool? {
        switch key {
        case "v": .select
        case "a": .arrow
        case "r": .rectangle
        case "o", "e": .ellipse
        case "t": .text
        case "n": .counter
        case "h": .highlighter
        case "d": .freehand
        case "b", "p": .blur
        case "m": supportsCropAndEffects ? .magnifier : nil
        case "s": supportsCropAndEffects ? .spotlight : nil
        case "c": supportsCropAndEffects ? .crop : nil
        default: nil
        }
    }

    func cancelInlineTextOrHexForEscape() -> Bool {
        guard let store = storeProvider() else { return false }
        if store.isEditingHexField {
            store.isEditingHexField = false
            if let hostView {
                hostView.window?.makeFirstResponder(hostView)
            }
            textSession.syncLifecycle()
            return true
        }
        if textSession.isActive {
            textSession.cancel()
            return true
        }
        return false
    }

    func exitIntelligenceModeIfActive(
        below anchorView: NSView? = nil,
        frame: NSRect? = nil,
        onAnalyzingChange: ((Bool) -> Void)? = nil
    ) -> Bool {
        guard let store = storeProvider(), store.isIntelligenceActive || store.isTranslationActive else {
            return false
        }
        if config.supportsCropAndEffects || ArchitectureFlags.unifiedCanvasEnabled {
            clearHoveredTranslationBlock()
            liveTextController.clearSelection()
            store.liveTextSelectedText = ""
            interactionEngine.dragRect = nil
            store.resetInteractiveDrag()
        } else {
            translationInspector.hide()
        }
        store.setTranslationActive(false)
        store.setIntelligenceActive(false)
        syncLiveTextOverlay(below: anchorView, frame: frame, onAnalyzingChange: onAnalyzingChange)
        onCursorStateChanged()
        onInvalidateCanvas(nil)
        return true
    }

    func handleDeepEditorEscape(onAnalyzingChange: ((Bool) -> Void)? = nil) {
        guard let store = storeProvider() else { return }
        if ArchitectureFlags.unifiedCanvasEnabled && store.isEditingHexField {
            store.isEditingHexField = false
            if let hostView {
                hostView.window?.makeFirstResponder(hostView)
            }
            textSession.syncLifecycle()
            return
        }
        if textSession.isActive {
            textSession.cancel()
            return
        }
        if store.isBackdropPanelActive {
            store.isBackdropPanelActive = false
            return
        }
        if exitIntelligenceModeIfActive(onAnalyzingChange: onAnalyzingChange) {
            return
        }
        if !store.liveTextSelectedText.isEmpty {
            liveTextController.clearSelection()
            store.liveTextSelectedText = ""
            return
        }
        store.pendingCrop = nil
        interactionEngine.dragRect = nil
        store.resetInteractiveDrag()
        if store.selectedID != nil {
            store.selectAnnotation(id: nil)
            onInvalidateCanvas(nil)
            return
        }
        onInvalidateCanvas(nil)
    }

    func drawOverlays() {
        guard let store = storeProvider(), let geo = geometryProvider() else { return }
        if store.isTranslationActive, !store.translationStore.showingOriginal, !store.translationStore.blocks.isEmpty {
            SessionCacheScope.withSession(store.sessionContext) {
                TranslationOverlayRenderer.draw(
                    blocks: store.translationStore.blocks,
                    in: geo.imageRect,
                    hoveredID: hoveredTranslationBlockID
                )
            }
        } else {
            if config.supportsCropAndEffects, let rect = interactionEngine.dragRect ?? store.pendingCrop {
                let vr = geo.viewRect(rect)
                NSGraphicsContext.saveGraphicsState()
                let mask = NSBezierPath(rect: geo.imageRect)
                mask.appendRect(vr)
                mask.windingRule = .evenOdd
                NSBezierPath(rect: geo.imageRect).addClip()
                NSColor.black.withAlphaComponent(0.48).setFill()
                mask.fill()
                NSGraphicsContext.restoreGraphicsState()

                NSGraphicsContext.saveGraphicsState()
                let thirds = NSBezierPath()
                for frac in [CGFloat(1.0 / 3.0), CGFloat(2.0 / 3.0)] {
                    thirds.move(to: NSPoint(x: vr.minX + vr.width * frac, y: vr.minY))
                    thirds.line(to: NSPoint(x: vr.minX + vr.width * frac, y: vr.maxY))
                    thirds.move(to: NSPoint(x: vr.minX, y: vr.minY + vr.height * frac))
                    thirds.line(to: NSPoint(x: vr.maxX, y: vr.minY + vr.height * frac))
                }
                thirds.lineWidth = 0.75
                NSColor.white.withAlphaComponent(0.35).setStroke()
                thirds.stroke()

                let border = NSBezierPath(rect: vr)
                border.lineWidth = 1.5
                NSColor.white.withAlphaComponent(0.95).setStroke()
                border.stroke()

                let arm = min(14.0, min(vr.width, vr.height) * 0.25)
                let midW = min(18.0, vr.width * 0.25)
                let midH = min(18.0, vr.height * 0.25)
                let handles = NSBezierPath()
                handles.lineCapStyle = .round
                handles.lineJoinStyle = .round
                handles.lineWidth = 2.5
                // 4 corner L-brackets
                handles.move(to: NSPoint(x: vr.minX, y: vr.maxY - arm)); handles.line(to: NSPoint(x: vr.minX, y: vr.maxY)); handles.line(to: NSPoint(x: vr.minX + arm, y: vr.maxY))
                handles.move(to: NSPoint(x: vr.maxX - arm, y: vr.maxY)); handles.line(to: NSPoint(x: vr.maxX, y: vr.maxY)); handles.line(to: NSPoint(x: vr.maxX, y: vr.maxY - arm))
                handles.move(to: NSPoint(x: vr.maxX, y: vr.minY + arm)); handles.line(to: NSPoint(x: vr.maxX, y: vr.minY)); handles.line(to: NSPoint(x: vr.maxX - arm, y: vr.minY))
                handles.move(to: NSPoint(x: vr.minX + arm, y: vr.minY)); handles.line(to: NSPoint(x: vr.minX, y: vr.minY)); handles.line(to: NSPoint(x: vr.minX, y: vr.minY + arm))
                // 4 edge mid-bars
                if vr.width >= 32 {
                    handles.move(to: NSPoint(x: vr.midX - midW * 0.5, y: vr.maxY)); handles.line(to: NSPoint(x: vr.midX + midW * 0.5, y: vr.maxY))
                    handles.move(to: NSPoint(x: vr.midX - midW * 0.5, y: vr.minY)); handles.line(to: NSPoint(x: vr.midX + midW * 0.5, y: vr.minY))
                }
                if vr.height >= 32 {
                    handles.move(to: NSPoint(x: vr.minX, y: vr.midY - midH * 0.5)); handles.line(to: NSPoint(x: vr.minX, y: vr.midY + midH * 0.5))
                    handles.move(to: NSPoint(x: vr.maxX, y: vr.midY - midH * 0.5)); handles.line(to: NSPoint(x: vr.maxX, y: vr.midY + midH * 0.5))
                }
                let shadow = NSShadow()
                shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
                shadow.shadowBlurRadius = 2.0
                shadow.shadowOffset = NSSize(width: 0, height: -0.5)
                shadow.set()
                NSColor.white.setStroke()
                handles.stroke()
                NSGraphicsContext.restoreGraphicsState()
            }
            if !textSession.isActive, (!config.supportsCropAndEffects || store.tool != .crop), !store.isIntelligenceActive {
                interactionEngine.drawHandles(for: store)
            }
        }
    }
}
