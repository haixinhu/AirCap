import AnnotationEditorKit
import AppKit
import CoreFoundationKit
import OutputAndCloudKit
import SwiftUI
import VisionKit

struct EditorCanvasRepresentable: NSViewRepresentable {
    @ObservedObject var store: EditorStore
    let renderRevision: Int

    func makeNSView(context: Context) -> NSScrollView {
        let canvas = EditorCanvasView(); canvas.clipsToBounds = true; canvas.store = store; wire(canvas)
        if CommandLine.arguments.contains("--editor-ui-test") || CommandLine.arguments.contains("--advanced-editor-self-test") {
            EditorCanvasView.verificationCanvas = canvas
        }
        let scroll = ZoomableScrollView(); scroll.editorStore = store
        let clip = CenteringClipView(); clip.drawsBackground = false; clip.automaticallyAdjustsContentInsets = false
        clip.postsBoundsChangedNotifications = true
        clip.postsFrameChangedNotifications = true
        clip.contentInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12); scroll.contentView = clip
        scroll.automaticallyAdjustsContentInsets = false; scroll.contentInsets = clip.contentInsets
        scroll.borderType = .noBorder; scroll.scrollerStyle = .overlay; scroll.drawsBackground = false
        scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true; scroll.autohidesScrollers = true
        scroll.documentView = canvas
        canvas.observeScrollClipView(clip)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        (scroll as? ZoomableScrollView)?.editorStore = store
        guard let canvas = scroll.documentView as? EditorCanvasView else { return }
        canvas.store = store; wire(canvas); canvas.syncInlineEditorLifecycle()
        let revisionChanged = canvas.lastRenderedRevision != renderRevision
        canvas.lastRenderedRevision = renderRevision
        let size = store.document.canvasSize, target = NSRect(x: 0, y: 0, width: size.width * store.zoom, height: size.height * store.zoom)
        let frameChanged = canvas.frame.size != target.size
        if frameChanged {
            let clip = scroll.contentView, old = canvas.frame.size, ob = clip.bounds
            let isInitialSize = old.width <= 1 && old.height <= 1
            canvas.frame = target
            var prop = clip.bounds
            if isInitialSize && store.isTallImage {
                prop.origin = NSPoint(
                    x: target.width * 0.5 - prop.width / 2,
                    y: max(0, target.height - prop.height + clip.contentInsets.top)
                )
            } else {
                prop.origin = NSPoint(x: target.width * (old.width > 0 ? ob.midX / old.width : 0.5) - prop.width / 2, y: target.height * (old.height > 0 ? ob.midY / old.height : 0.5) - prop.height / 2)
            }
            clip.setBoundsOrigin(clip.constrainBoundsRect(prop).origin); scroll.reflectScrolledClipView(clip); clip.needsDisplay = true
        }
        canvas.syncLayerMode(); canvas.syncLiveTextOverlay()
        if revisionChanged || frameChanged {
            canvas.invalidateCanvas()
        }
    }

    private func wire(_ canvas: EditorCanvasView) {
        store.onCommitInlineText = { [weak canvas] in canvas?.commitInlineTextEditing() }
        store.onCancelInlineText = { [weak canvas] in canvas?.cancelInlineTextEditing() }
        store.onUndoInlineText = { [weak canvas] in canvas?.undoInlineTextEditing() ?? false }
    }
}

private final class CenteringClipView: NSClipView {
    override var isOpaque: Bool { false }
    override func draw(_ dirtyRect: NSRect) {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        guard let docFrame = documentView?.frame, docFrame.width > 0, docFrame.height > 0 else { return }
        let canvas = documentView as? EditorCanvasView, backdrop = canvas?.store?.document.backdrop, zoom = canvas?.store?.zoom ?? 1.0
        let outerR = backdrop.map { $0.outerCornerRadius > 0.5 ? min($0.outerCornerRadius * zoom, min(docFrame.width, docFrame.height) * 0.45) : 0 } ?? 0
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow(); shadow.shadowColor = NSColor.black.withAlphaComponent(isDark ? 0.45 : 0.16); shadow.shadowBlurRadius = 24; shadow.shadowOffset = NSSize(width: 0, height: -6); shadow.set()
        NSColor.white.setFill(); (outerR > 0 ? NSBezierPath(roundedRect: docFrame, xRadius: outerR, yRadius: outerR) : NSBezierPath(rect: docFrame)).fill()
        NSGraphicsContext.restoreGraphicsState()
        (isDark ? NSColor.white.withAlphaComponent(0.14) : NSColor.black.withAlphaComponent(0.10)).setStroke()
        let insetFrame = docFrame.insetBy(dx: -0.25, dy: -0.25)
        let border = outerR > 0 ? NSBezierPath(roundedRect: insetFrame, xRadius: outerR, yRadius: outerR) : NSBezierPath(rect: insetFrame)
        border.lineWidth = 0.5; border.stroke()
    }

    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var r = super.constrainBoundsRect(proposedBounds); guard let f = documentView?.frame else { return r }
        r.origin.x = ViewportCenteringGeometry.constrainOrigin(proposed: r.origin.x, documentLength: f.width, visibleLength: r.width, leadingInset: contentInsets.left, trailingInset: contentInsets.right)
        r.origin.y = ViewportCenteringGeometry.constrainOrigin(proposed: r.origin.y, documentLength: f.height, visibleLength: r.height, leadingInset: contentInsets.bottom, trailingInset: contentInsets.top)
        return r
    }
}

private final class ZoomableScrollView: NSScrollView {
    weak var editorStore: EditorStore?
    override func magnify(with event: NSEvent) { editorStore?.multiplyZoom(by: 1.0 + Double(event.magnification)) }
}

@MainActor
public final class EditorCanvasView: NSView, ImageAnalysisOverlayViewDelegate {
    public static weak var verificationCanvas: EditorCanvasView?
    var store: EditorStore!
    var lastRenderedRevision: Int?
    private let liveTextController = LiveTextOverlayController()
    private let translationInspector = TranslationInspectorPanelController()
    private var hoveredTranslationBlockID: UUID?, hoverTrackingArea: NSTrackingArea?
    private var hoveredHandleCursor = false
    private var hoveredAnnotationCursor = false
    private var viewportCanvasView: ViewportCanvasView?
    private var dualLayerController: InteractiveCanvasLayerController?
    private var activeDragVectorID: UUID?
    private var boundsObserver: NSObjectProtocol?
    private var frameObserver: NSObjectProtocol?
    private var hasAppliedInitialTallScroll = false

    private var shouldUseDualLayerCanvas: Bool {
        FeatureFlags.shared.isEnabled(.dualLayerInteractiveCanvas) && store?.isTallImage != true
    }

    internal var dualLayerDrawCountsForTesting: (staticDraws: Int, overlayDraws: Int)? {
        guard let ctrl = dualLayerController else { return nil }
        return (ctrl.staticLayerDrawCount, ctrl.overlayLayerDrawCount)
    }

    internal func resetDualLayerDrawCountersForTesting() {
        dualLayerController?.resetDrawCounters()
    }
    private lazy var interactionEngine = CanvasInteractionEngine(supportsCropAndEffects: true, docToView: { [weak self] in self?.viewPoint($0) ?? .zero }, docRectToView: { [weak self] in self?.viewRect($0) ?? .zero }, zoomProvider: { [weak self] in self?.store?.zoom ?? 1.0 }, onCanvasNeedsDisplay: { [weak self] in self?.invalidateCanvas() })
    private lazy var textSession = InlineTextSession(hostView: self, storeProvider: { [weak self] in self?.store }, docToView: { [weak self] in self?.viewPoint($0) ?? .zero }, containerBounds: { [weak self] in self?.bounds ?? .zero }, zoomProvider: { [weak self] in self?.store?.zoom ?? 1.0 }, onNeedsDisplay: { [weak self] in self?.invalidateCanvas() })

    isolated deinit {
        translationInspector.close()
        dualLayerController?.tearDown()
        dualLayerController = nil
        if let boundsObserver {
            NotificationCenter.default.removeObserver(boundsObserver)
        }
        if let frameObserver {
            NotificationCenter.default.removeObserver(frameObserver)
        }
    }

    public override var acceptsFirstResponder: Bool { true }
    public override var isOpaque: Bool { store?.document.backdrop == nil && store?.isTallImage != true }
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    func syncInlineEditorLifecycle() { textSession.syncLifecycle() }
    func commitInlineTextEditing() { textSession.commit() }
    func cancelInlineTextEditing() { textSession.cancel() }
    func undoInlineTextEditing() -> Bool { textSession.undoTyping() }

    public override func layout() {
        super.layout()
        syncViewportCanvas()
        if shouldUseDualLayerCanvas, let store, let ctrl = dualLayerController {
            let backingScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            ctrl.syncBounds(bounds, backingScale: backingScale, isOpaqueStatic: store.document.backdrop == nil)
        }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncViewportCanvas()
        if shouldUseDualLayerCanvas, let store, let ctrl = dualLayerController {
            let backingScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            ctrl.syncBounds(bounds, backingScale: backingScale, isOpaqueStatic: store.document.backdrop == nil)
        }
    }

    func observeScrollClipView(_ clip: NSClipView) {
        if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
        if let frameObserver { NotificationCenter.default.removeObserver(frameObserver) }
        boundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: clip,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncViewportCanvas()
            }
        }
        frameObserver = NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification,
            object: clip,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncViewportCanvas()
            }
        }
    }

    func syncLayerMode() {
        guard let store else { return }
        if store.isTallImage {
            dualLayerController?.tearDown()
            dualLayerController = nil
            let viewport: ViewportCanvasView
            if let existing = viewportCanvasView {
                viewport = existing
            } else {
                let created = ViewportCanvasView(frame: enclosingScrollView?.documentVisibleRect ?? bounds)
                created.drawContents = { [weak self] canvasRect, dirtyRect in
                    self?.drawViewportContents(in: canvasRect, dirtyRect: dirtyRect)
                }
                addSubview(created, positioned: .below, relativeTo: subviews.first)
                viewportCanvasView = created
                viewport = created
            }
            viewport.drawsOpaqueBackground = (store.document.backdrop == nil)
            syncViewportCanvas()
        } else if shouldUseDualLayerCanvas {
            hasAppliedInitialTallScroll = false
            viewportCanvasView?.removeFromSuperview(); viewportCanvasView = nil
            let ctrl: InteractiveCanvasLayerController
            if let existing = dualLayerController {
                ctrl = existing
            } else {
                let created = InteractiveCanvasLayerController()
                created.drawStatic = { [weak self] rect, _ in
                    self?.drawStaticCanvasLayer(in: rect)
                }
                created.drawOverlay = { [weak self] rect, _ in
                    self?.drawOverlayCanvasLayer(in: rect)
                }
                addSubview(created.hostView, positioned: .below, relativeTo: subviews.first)
                dualLayerController = created
                ctrl = created
            }
            let backingScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            ctrl.syncBounds(bounds, backingScale: backingScale, isOpaqueStatic: store.document.backdrop == nil)
        } else {
            hasAppliedInitialTallScroll = false
            viewportCanvasView?.removeFromSuperview(); viewportCanvasView = nil
            dualLayerController?.tearDown(); dualLayerController = nil
        }
    }

    private func drawStaticCanvasLayer(in rect: NSRect) {
        guard let store else { return }
        if store.document.backdrop == nil { NSColor.white.setFill(); rect.fill() }
        let hiddenID = textSession.activeAnnotationID ?? activeDragVectorID
        AnnotationRenderer.draw(
            document: store.document,
            in: rect,
            zoom: store.zoom,
            selectedID: nil,
            hiddenID: hiddenID,
            visibleRect: rect
        )
    }

    private func drawOverlayCanvasLayer(in rect: NSRect) {
        guard let store else { return }
        if let dragID = activeDragVectorID,
           let ann = store.document.annotations.first(where: { $0.id == dragID }) {
            var singleDoc = store.document
            singleDoc.annotations = [ann]
            AnnotationRenderer.drawVectorOverlay(
                document: singleDoc,
                in: rect,
                zoom: store.zoom,
                selectedID: nil,
                hiddenID: nil,
                visibleRect: rect
            )
        }
        drawVectorOverlaysAfterBase()
    }

    private func isVectorOnlyAnnotation(_ id: UUID?) -> Bool {
        guard let id, let ann = store?.document.annotations.first(where: { $0.id == id }) else {
            return false
        }
        switch ann.kind {
        case .blur, .magnifier, .spotlight:
            return false
        default:
            return true
        }
    }

    private func invalidateInteractiveOverlay(dirtyRect: NSRect? = nil) {
        if shouldUseDualLayerCanvas, let ctrl = dualLayerController {
            ctrl.invalidateOverlayLayer(dirtyRect: dirtyRect)
            return
        }
        invalidateCanvas(dirtyRect: dirtyRect)
    }

    func syncViewportCanvas() {
        guard let viewportCanvasView else { return }
        if store?.isTallImage == true, !hasAppliedInitialTallScroll,
           let scroll = enclosingScrollView, bounds.height > 1 {
            let clip = scroll.contentView
            if clip.bounds.height > 1 {
                var prop = clip.bounds
                prop.origin = NSPoint(
                    x: bounds.width * 0.5 - prop.width / 2,
                    y: max(0, bounds.height - prop.height + clip.contentInsets.top)
                )
                clip.setBoundsOrigin(clip.constrainBoundsRect(prop).origin)
                scroll.reflectScrolledClipView(clip)
                hasAppliedInitialTallScroll = true
            }
        }
        let vis = enclosingScrollView?.documentVisibleRect ?? bounds
        let clamped = vis.intersection(bounds)
        if !clamped.isNull, clamped.width > 0, clamped.height > 0, viewportCanvasView.frame != clamped {
            viewportCanvasView.frame = clamped
        }
        viewportCanvasView.needsDisplay = true
    }

    func invalidateCanvas(dirtyRect: NSRect? = nil) {
        if store?.isTallImage == true {
            syncLayerMode()
            guard let viewportCanvasView else { return }
            if let dirtyRect {
                viewportCanvasView.setNeedsDisplay(viewportCanvasView.convert(dirtyRect, from: self))
            } else {
                viewportCanvasView.needsDisplay = true
            }
        } else if shouldUseDualLayerCanvas {
            syncLayerMode()
            dualLayerController?.invalidateBoth()
        } else if let dirtyRect {
            setNeedsDisplay(dirtyRect)
        } else {
            needsDisplay = true
        }
    }

    private var shouldEnablePassiveLiveText: Bool {
        guard let store else { return false }
        return store.tool == .select
            && !store.isTranslationActive
            && !store.isBackdropPanelActive
            && !store.isTallImage
            && !textSession.isActive
    }

    func syncLiveTextOverlay() {
        guard let store else { return }
        if store.document.image.height > AnnotationRenderer.metalTextureSafeLimit {
            if !store.liveTextSelectedText.isEmpty { store.liveTextSelectedText = "" }
            liveTextController.sync(in: self, active: false, image: store.document.image, delegate: self) { _ in }
            return
        }
        let active = store.isLiveTextActive || shouldEnablePassiveLiveText
        if !active && !store.liveTextSelectedText.isEmpty { store.liveTextSelectedText = "" }
        liveTextController.sync(in: self, active: active, image: store.document.image, delegate: self) { [weak self] analyzing in
            if self?.store?.isLiveTextAnalyzing != analyzing { self?.store?.isLiveTextAnalyzing = analyzing }
        }
    }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        guard let store, !store.isLiveTextActive, shouldEnablePassiveLiveText else {
            return super.hitTest(point)
        }
        let local = convert(point, from: superview)
        guard bounds.contains(local) else {
            return super.hitTest(point)
        }
        if store.selectedID != nil {
            return self
        }
        if let sel = store.selectedAnnotation, interactionEngine.hasSelectedHandle(at: local, for: sel) {
            return self
        }
        let s = store.document.canvasSize
        let docPt = CGPoint(
            x: max(0, min(s.width, local.x / store.zoom)),
            y: max(0, min(s.height, (bounds.height - local.y) / store.zoom))
        )
        if store.document.hitTestAnnotation(at: docPt) != nil {
            return self
        }
        return super.hitTest(point)
    }

    public override func draw(_ dirtyRect: NSRect) {
        guard store?.isTallImage != true else { return }
        if shouldUseDualLayerCanvas && dualLayerController != nil { return }
        PerfMetrics.measure("canvas.draw") {
            if store.document.backdrop == nil { NSColor.white.setFill(); bounds.fill() }
            let effectiveSelectedID = interactionEngine.creating ? nil : store.selectedID
            AnnotationRenderer.draw(document: store.document, in: bounds, zoom: store.zoom, selectedID: effectiveSelectedID, hiddenID: textSession.activeAnnotationID, visibleRect: dirtyRect)
            drawVectorOverlaysAfterBase()
        }
    }

    private func drawViewportContents(in canvasRect: NSRect, dirtyRect: NSRect) {
        guard let store else { return }
        if store.document.backdrop == nil {
            NSColor.white.setFill()
            dirtyRect.fill()
        }
        let effectiveSelectedID = interactionEngine.creating ? nil : store.selectedID
        AnnotationRenderer.draw(
            document: store.document,
            in: canvasRect,
            zoom: store.zoom,
            selectedID: effectiveSelectedID,
            hiddenID: textSession.activeAnnotationID,
            visibleRect: dirtyRect
        )
        NSGraphicsContext.saveGraphicsState()
        let xform = NSAffineTransform()
        xform.translateX(by: canvasRect.minX, yBy: canvasRect.minY)
        xform.concat()
        drawVectorOverlaysAfterBase()
        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawVectorOverlaysAfterBase() {
        if store.isTranslationActive, !store.translationStore.showingOriginal, !store.translationStore.blocks.isEmpty {
            TranslationOverlayRenderer.draw(blocks: store.translationStore.blocks, in: baseImageViewRect(), hoveredID: hoveredTranslationBlockID)
        } else {
            if let rect = interactionEngine.dragRect ?? store.pendingCrop {
                NSColor.systemGreen.withAlphaComponent(0.12).setFill(); viewRect(rect).fill()
                NSColor.systemGreen.setStroke(); let p = NSBezierPath(rect: viewRect(rect)); p.lineWidth = 2; p.setLineDash([6, 4], count: 2, phase: 0); p.stroke()
            }
            if !textSession.isActive, store.tool != .crop { interactionEngine.drawHandles(for: store) }
        }
    }

    private func baseImageViewRect() -> NSRect {
        let p = store.document.backdrop?.padding ?? 0
        return viewRect(CGRect(origin: CGPoint(x: p, y: p), size: store.document.baseCanvasSize))
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas(); if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area); hoverTrackingArea = area
    }

    public override func mouseMoved(with event: NSEvent) {
        guard let store else { return }
        if store.isTranslationActive && !store.translationStore.showingOriginal && !store.translationStore.blocks.isEmpty {
            let hit = TranslationOverlayRenderer.hitTestRendered(at: convert(event.locationInWindow, from: nil), blocks: store.translationStore.blocks, in: baseImageViewRect())
            if hit?.block.id != hoveredTranslationBlockID {
                hoveredTranslationBlockID = hit?.block.id
                window?.invalidateCursorRects(for: self)
                invalidateInteractiveOverlay()
            }
            if let hit, let window {
                let blockScreenRect = window.convertToScreen(convert(hit.cardRect, to: nil))
                translationInspector.update(
                    block: hit.block,
                    anchorScreenRect: blockScreenRect,
                    avoidScreenRect: blockScreenRect,
                    pointerScreenPoint: NSEvent.mouseLocation,
                    level: .floating
                )
            } else {
                translationInspector.hide()
            }
            return
        }
        clearHoveredTranslationBlock()
        guard !store.isLiveTextActive, !store.isBackdropPanelActive, store.tool != .crop, !textSession.isActive else {
            if hoveredHandleCursor || hoveredAnnotationCursor {
                hoveredHandleCursor = false
                hoveredAnnotationCursor = false
                window?.invalidateCursorRects(for: self)
            }
            return
        }
        let local = convert(event.locationInWindow, from: nil)
        let onHandle = store.selectedAnnotation.map { interactionEngine.hasSelectedHandle(at: local, for: $0) } ?? false
        let onAnnotation = !onHandle && store.document.hitTestAnnotation(at: documentPoint(event)) != nil
        if onHandle != hoveredHandleCursor || onAnnotation != hoveredAnnotationCursor {
            hoveredHandleCursor = onHandle
            hoveredAnnotationCursor = onAnnotation
            window?.invalidateCursorRects(for: self)
        }
    }
    public override func mouseExited(with event: NSEvent) {
        clearHoveredTranslationBlock()
        if hoveredHandleCursor || hoveredAnnotationCursor {
            hoveredHandleCursor = false
            hoveredAnnotationCursor = false
            window?.invalidateCursorRects(for: self)
        }
    }
    private func clearHoveredTranslationBlock() {
        translationInspector.hide()
        guard hoveredTranslationBlockID != nil else { return }; hoveredTranslationBlockID = nil; window?.invalidateCursorRects(for: self); needsDisplay = true
    }
    public override func resetCursorRects() {
        if store?.isTranslationActive == true && hoveredTranslationBlockID != nil {
            addCursorRect(bounds, cursor: .pointingHand)
        } else if hoveredHandleCursor {
            addCursorRect(bounds, cursor: .pointingHand)
        } else if hoveredAnnotationCursor {
            addCursorRect(bounds, cursor: .openHand)
        }
    }

    public override func mouseDown(with event: NSEvent) {
        if store.isLiveTextActive { return }
        if store.isTranslationActive {
            if !store.translationStore.showingOriginal, !store.translationStore.blocks.isEmpty,
               let hit = TranslationOverlayRenderer.hitTest(at: convert(event.locationInWindow, from: nil), blocks: store.translationStore.blocks, in: baseImageViewRect()) {
                store.translationStore.copyBlock(hit)
            }
            return
        }
        if textSession.isActive { textSession.commit() }
        window?.makeFirstResponder(self); if store.isBackdropPanelActive { return }
        let pt = documentPoint(event)
        if event.clickCount == 2, store.tool != .crop, let text = store.document.hitTestAnnotation(at: pt, matching: .text) {
            store.selectAnnotation(id: text.id); textSession.begin(text, isDraft: false); return
        }
        if event.clickCount == 2, interactionEngine.handleDoubleClick(at: pt, in: store) {
            invalidateCanvas(); return
        }
        interactionEngine.begin(at: pt, in: store, optionClone: event.modifierFlags.contains(.option)) { [weak self] in self?.textSession.begin($0, isDraft: true) }
        if shouldUseDualLayerCanvas {
            syncLayerMode()
            if isVectorOnlyAnnotation(interactionEngine.draggingID) {
                activeDragVectorID = interactionEngine.draggingID
                dualLayerController?.invalidateBoth()
            } else if store.tool == .crop {
                activeDragVectorID = nil
                dualLayerController?.invalidateOverlayLayer()
            } else {
                activeDragVectorID = nil
                dualLayerController?.invalidateBoth()
            }
        } else {
            needsDisplay = true
        }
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

    private func currentInteractionBounds() -> NSRect? {
        var rect = interactionEngine.dragRect ?? store.pendingCrop ?? store.selectedAnnotation?.visualBounds
        for guide in interactionEngine.activeSnapGuides {
            rect = Self.combinedDirtyRect(rect, Self.snapGuideDirtyRect(for: guide))
        }
        return rect
    }

    public override func mouseDragged(with event: NSEvent) {
        guard !store.isLiveTextActive && !store.isTranslationActive else { return }
        let oldSelectionRect = currentInteractionBounds()
        interactionEngine.update(
            to: documentPoint(event),
            square: event.modifierFlags.contains(.shift),
            fromCenter: event.modifierFlags.contains(.option),
            bypassSnap: event.modifierFlags.contains(.command),
            in: store
        )
        let newSelectionRect = currentInteractionBounds()
        let affected = Self.combinedDirtyRect(oldSelectionRect, newSelectionRect)
        let dirty = affected.map { viewRect($0).insetBy(dx: -64, dy: -64) }
        if shouldUseDualLayerCanvas, (store.tool == .crop || activeDragVectorID != nil) {
            invalidateInteractiveOverlay(dirtyRect: dirty)
        } else {
            invalidateCanvas(dirtyRect: dirty)
        }
    }
    public override func mouseUp(with event: NSEvent) {
        guard !store.isLiveTextActive && !store.isTranslationActive else { return }
        activeDragVectorID = nil
        interactionEngine.finish(in: store, isInlineTextActive: textSession.isActive); invalidateCanvas()
    }

    internal func performDualLayerDragBenchmark(from start: CGPoint, to end: CGPoint, steps: Int = 60, tool: EditorTool) {
        store.selectTool(tool)
        syncLayerMode()
        interactionEngine.begin(at: start, in: store) { [weak self] in self?.textSession.begin($0, isDraft: true) }
        let legacyRep: NSBitmapImageRep?
        let legacyCtx: NSGraphicsContext?
        if shouldUseDualLayerCanvas {
            legacyRep = nil
            legacyCtx = nil
            if isVectorOnlyAnnotation(interactionEngine.draggingID) {
                activeDragVectorID = interactionEngine.draggingID
                dualLayerController?.invalidateBoth()
            } else {
                activeDragVectorID = nil
                dualLayerController?.invalidateOverlayLayer()
            }
            dualLayerController?.displayIfNeededForTesting()
            dualLayerController?.resetDrawCounters()
        } else {
            let scale = max(1.0, window?.backingScaleFactor ?? 2.0)
            let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: max(1, Int((bounds.width * scale).rounded())),
                pixelsHigh: max(1, Int((bounds.height * scale).rounded())),
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            )
            legacyRep = rep
            legacyCtx = rep.flatMap { NSGraphicsContext(bitmapImageRep: $0) }
            if let legacyCtx {
                displayIgnoringOpacity(bounds, in: legacyCtx)
            }
        }
        _ = legacyRep
        let denom = CGFloat(max(1, steps))
        for step in 1...max(1, steps) {
            let t = CGFloat(step) / denom
            let pt = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
            let oldRect = currentInteractionBounds()
            interactionEngine.update(to: pt, square: false, in: store)
            let newRect = currentInteractionBounds()
            let dirty = Self.combinedDirtyRect(oldRect, newRect).map { viewRect($0).insetBy(dx: -64, dy: -64) }
            if shouldUseDualLayerCanvas, (tool == .crop || activeDragVectorID != nil) {
                dualLayerController?.invalidateOverlayLayer(dirtyRect: dirty)
                dualLayerController?.displayIfNeededForTesting()
            } else if let legacyCtx {
                displayIgnoringOpacity(dirty ?? bounds, in: legacyCtx)
            }
        }
        activeDragVectorID = nil
        interactionEngine.finish(in: store, isInlineTextActive: textSession.isActive)
        invalidateCanvas()
        if shouldUseDualLayerCanvas {
            dualLayerController?.displayIfNeededForTesting()
        } else if let legacyCtx {
            displayIgnoringOpacity(bounds, in: legacyCtx)
        }
    }

    public func performVerificationDrag(from start: CGPoint, to end: CGPoint) { runVerificationStroke(from: start, to: end) }
    public func performVerificationClick(at point: CGPoint) { runVerificationStroke(from: point, to: nil) }
    public func performVerificationResizeSouthEast(to point: CGPoint) {
        guard let sel = store.document.annotations.first(where: { $0.id == store.selectedID }) else { return }
        runVerificationStroke(from: CGPoint(x: sel.visualBounds.maxX, y: sel.visualBounds.maxY), to: point)
    }
    private func runVerificationStroke(from start: CGPoint, to end: CGPoint?) {
        interactionEngine.begin(at: start, in: store) { [weak self] in self?.textSession.begin($0, isDraft: true) }
        if let end { interactionEngine.update(to: end, square: false, in: store) }
        interactionEngine.finish(in: store, isInlineTextActive: textSession.isActive); needsDisplay = true
    }

    public func performInlineTextEdit(id: UUID, text: String) {
        guard let ann = store.document.annotations.first(where: { $0.id == id && $0.kind == .text }) else { return }
        textSession.begin(ann, isDraft: false); textSession.setTextForVerification(text); textSession.commit()
    }

    public func performDraftTextInputForVerification(at point: CGPoint, text: String, styleMutation: (() -> Void)? = nil, commitViaStore: Bool = false, cancel: Bool = false) {
        store.selectTool(.text)
        interactionEngine.begin(at: point, in: store) { [weak self] in self?.textSession.begin($0, isDraft: true) }
        textSession.setTextForVerification(text); styleMutation?(); syncInlineEditorLifecycle()
        if cancel { textSession.cancel() } else if commitViaStore { store.commitPendingInlineTextIfNeeded() } else { textSession.commit() }
    }

    public override func keyDown(with event: NSEvent) {
        if textSession.isActive { return }
        if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "d" {
            _ = store.duplicateSelectedAnnotation(); invalidateCanvas(); return
        }
        if store.selectedID != nil {
            let step = event.modifierFlags.contains(.shift) ? 10.0 : 1.0
            let delta: (Double, Double)? = switch event.keyCode {
            case 123: (-step, 0)
            case 124: (step, 0)
            case 125: (0, step)
            case 126: (0, -step)
            default: nil
            }
            if let delta { store.nudgeSelectedAnnotation(dx: delta.0, dy: delta.1); invalidateCanvas(); return }
        }
        if let sel = store.document.annotations.first(where: { $0.id == store.selectedID }), sel.kind == .spotlight, let ch = event.charactersIgnoringModifiers, ch.count == 1, let key = Int(ch) {
            store.applySpotlightOpacity(key); return
        }
        if event.keyCode == 51 || event.keyCode == 117 {
            store.deleteSelected()
        } else if event.keyCode == 53 {
            cancelOperation(nil)
        }
    }

    public override func cancelOperation(_ sender: Any?) {
        if textSession.isActive {
            textSession.cancel()
            return
        }
        if store.isTranslationActive || store.isLiveTextActive {
            clearHoveredTranslationBlock()
            store.setTranslationActive(false)
            store.setLiveTextActive(false)
            syncLiveTextOverlay()
            window?.invalidateCursorRects(for: self)
            invalidateCanvas()
            return
        }
        store.pendingCrop = nil
        interactionEngine.dragRect = nil
        if store.selectedID != nil {
            store.selectAnnotation(id: nil)
            invalidateCanvas()
            return
        }
        invalidateCanvas()
    }

    private func documentPoint(_ event: NSEvent) -> CGPoint {
        let local = convert(event.locationInWindow, from: nil), s = store.document.canvasSize
        return CGPoint(x: max(0, min(s.width, local.x / store.zoom)), y: max(0, min(s.height, (bounds.height - local.y) / store.zoom)))
    }
    private func viewPoint(_ p: CGPoint) -> NSPoint { NSPoint(x: p.x * store.zoom, y: bounds.height - p.y * store.zoom) }
    private func viewRect(_ r: CGRect) -> NSRect { NSRect(x: r.minX * store.zoom, y: bounds.height - r.maxY * store.zoom, width: r.width * store.zoom, height: r.height * store.zoom) }

    public func contentsRect(for overlayView: ImageAnalysisOverlayView) -> CGRect {
        guard let store, let b = store.document.backdrop else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
        let c = store.document.canvasSize, base = store.document.baseCanvasSize
        return CGRect(x: b.padding / max(1, c.width), y: b.padding / max(1, c.height), width: base.width / max(1, c.width), height: base.height / max(1, c.height))
    }
    public func textSelectionDidChange(_ overlayView: ImageAnalysisOverlayView) {
        let selected = overlayView.selectedText
        store?.liveTextSelectedText = selected
        if !selected.isEmpty, store?.selectedID != nil {
            store?.selectAnnotation(id: nil)
        }
    }
}

private final class ViewportCanvasView: NSView {
    var drawContents: ((NSRect, NSRect) -> Void)?
    var drawsOpaqueBackground = true
    override var isOpaque: Bool { drawsOpaqueBackground }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let superBounds = superview?.bounds, superBounds.width > 0, superBounds.height > 0 else { return }
        let canvasRect = NSRect(x: -frame.minX, y: -frame.minY, width: superBounds.width, height: superBounds.height)
        drawContents?(canvasRect, dirtyRect)
    }
}
