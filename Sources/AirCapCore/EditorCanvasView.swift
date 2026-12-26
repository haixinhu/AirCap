import AnnotationEditorKit
import AppKit
import CoreFoundationKit
import ImageProcessingKit
import OutputAndCloudKit
import SwiftUI

struct EditorCanvasRepresentable: NSViewRepresentable {
    let store: EditorStore
    let renderRevision: Int
    let zoom: Double
    let canvasSize: CGSize
    let isHDRPreviewEnabled: Bool
    let overlayMode: EditorOverlayMode
    let tool: EditorTool
    let isEditingInlineText: Bool

    func makeNSView(context: Context) -> NSScrollView {
        let canvas = EditorCanvasView(); canvas.clipsToBounds = true; canvas.store = store
        canvas.annotationController.bindInlineTextCallbacks(to: store)
        if CommandLine.arguments.contains("--editor-ui-test") || CommandLine.arguments.contains("--advanced-editor-self-test") {
            EditorCanvasView.verificationCanvas = canvas
        }
        let scroll = ZoomableScrollView(); scroll.editorStore = store
        let clip = CenteringClipView(); clip.drawsBackground = false; clip.automaticallyAdjustsContentInsets = false
        clip.postsBoundsChangedNotifications = true; clip.postsFrameChangedNotifications = true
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
        canvas.store = store
        canvas.annotationController.bindInlineTextCallbacks(to: store)
        canvas.syncInlineEditorLifecycle()
        let revisionChanged = canvas.lastRenderedRevision != renderRevision
        canvas.lastRenderedRevision = renderRevision
        let size = canvasSize, target = NSRect(x: 0, y: 0, width: size.width * zoom, height: size.height * zoom)
        let frameChanged = canvas.frame.size != target.size
        if frameChanged {
            let clip = scroll.contentView, old = canvas.frame.size, ob = clip.bounds
            let isInitialSize = old.width <= 1 && old.height <= 1
            canvas.frame = target
            var prop = clip.bounds
            if isInitialSize && store.isTallImage {
                prop.origin = NSPoint(x: target.width * 0.5 - prop.width / 2, y: max(0, target.height - prop.height + clip.contentInsets.top))
            } else {
                prop.origin = NSPoint(x: target.width * (old.width > 0 ? ob.midX / old.width : 0.5) - prop.width / 2, y: target.height * (old.height > 0 ? ob.midY / old.height : 0.5) - prop.height / 2)
            }
            clip.setBoundsOrigin(clip.constrainBoundsRect(prop).origin); scroll.reflectScrolledClipView(clip); clip.needsDisplay = true
        }
        let _ = (isHDRPreviewEnabled, overlayMode, tool, isEditingInlineText)
        canvas.syncLayerMode(); canvas.syncEDRDisplayState(); canvas.syncLiveTextOverlay()
        if revisionChanged || frameChanged { canvas.invalidateCanvas() }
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
public final class EditorCanvasView: NSView {
    public static weak var verificationCanvas: EditorCanvasView?
    var store: EditorStore!
    var lastRenderedRevision: Int?
    private var hoverTrackingArea: NSTrackingArea?
    private var dualLayerController: InteractiveCanvasLayerController?
    private var activeDragVectorID: UUID?
    private var boundsObserver: NSObjectProtocol?
    private var frameObserver: NSObjectProtocol?
    private var screenObserver: NSObjectProtocol?
    private var screenParamsObserver: NSObjectProtocol?
    private var hasAppliedInitialTallScroll = false
    private var _annotationController: UnifiedAnnotationCanvasController?

    internal var annotationController: UnifiedAnnotationCanvasController {
        if let existing = _annotationController { return existing }
        let created = UnifiedAnnotationCanvasController(
            hostView: self,
            config: .deepEditor,
            storeProvider: { [weak self] in self?.store },
            geometryProvider: { [weak self] in
                guard let self, let store = self.store else { return nil }
                return .deepEditor(bounds: self.bounds, document: store.document, zoom: store.zoom)
            },
            onInvalidateCanvas: { [weak self] rect in self?.invalidateCanvas(dirtyRect: rect) },
            onInvalidateOverlay: { [weak self] rect in self?.invalidateInteractiveOverlay(dirtyRect: rect) },
            onCursorStateChanged: { [weak self] in
                guard let self else { return }
                self.window?.invalidateCursorRects(for: self)
            }
        )
        _annotationController = created
        return created
    }

    internal var staticLayerDynamicRangeForTesting: CALayer.DynamicRange? {
        dualLayerController?.staticLayerDynamicRangeForTesting
    }
    internal var staticLayerHeadroomForTesting: CGFloat? {
        dualLayerController?.staticLayerHeadroomForTesting
    }
    internal var overlayLayerDynamicRangeForTesting: CALayer.DynamicRange? {
        dualLayerController?.overlayLayerDynamicRangeForTesting
    }
    internal var staticLayerContentsForTesting: CGImage? {
        dualLayerController?.staticLayerContentsForTesting
    }
    internal var dualLayerFrameForTesting: NSRect? {
        dualLayerController?.hostView.frame
    }
    internal var dualLayerDrawCountsForTesting: (staticDraws: Int, overlayDraws: Int)? {
        guard let ctrl = dualLayerController else { return nil }
        return (ctrl.staticLayerDrawCount, ctrl.overlayLayerDrawCount)
    }

    private var activeLayerFrame: NSRect {
        guard store?.isTallImage == true else { return bounds }
        let vis = enclosingScrollView?.documentVisibleRect ?? bounds
        let clamped = vis.intersection(bounds)
        if !clamped.isNull, clamped.width > 0, clamped.height > 0 { return clamped }
        return bounds
    }

    isolated deinit {
        _annotationController?.closeForDeinit()
        dualLayerController?.tearDown()
        dualLayerController = nil
        [boundsObserver, frameObserver, screenObserver, screenParamsObserver].compactMap { $0 }.forEach {
            NotificationCenter.default.removeObserver($0)
        }
    }

    public override var acceptsFirstResponder: Bool { true }
    public override var isOpaque: Bool { store?.document.backdrop == nil && store?.isTallImage != true }
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    func syncInlineEditorLifecycle() { annotationController.syncInlineEditorLifecycle() }
    func commitInlineTextEditing() { annotationController.commitInlineText() }
    func cancelInlineTextEditing() { annotationController.cancelInlineText() }
    func undoInlineTextEditing() -> Bool { annotationController.undoInlineText() }

    public override func layout() {
        super.layout()
        syncViewportCanvas()
        if let store, let ctrl = dualLayerController {
            let backingScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            ctrl.syncViewportFrame(activeLayerFrame, backingScale: backingScale, isOpaqueStatic: store.document.backdrop == nil)
        }
        syncEDRDisplayState()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver); self.screenObserver = nil }
        if let screenParamsObserver { NotificationCenter.default.removeObserver(screenParamsObserver); self.screenParamsObserver = nil }
        if let window {
            screenObserver = NotificationCenter.default.addObserver(forName: NSWindow.didChangeScreenNotification, object: window, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.syncEDRDisplayState() }
            }
            screenParamsObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.syncEDRDisplayState() }
            }
        }
        syncViewportCanvas()
        if let store, let ctrl = dualLayerController {
            let backingScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            ctrl.syncViewportFrame(activeLayerFrame, backingScale: backingScale, isOpaqueStatic: store.document.backdrop == nil)
        }
        syncEDRDisplayState()
    }

    func syncEDRDisplayState() {
        guard let store else { return }
        let info = HDRDisplaySurfaceConfig.screenEDRInfo(for: window)
        if abs(store.screenCurrentEDR - info.currentEDR) > 0.01 { store.screenCurrentEDR = info.currentEDR }
        if abs(store.screenPotentialEDR - info.potentialEDR) > 0.01 { store.screenPotentialEDR = info.potentialEDR }
        dualLayerController?.syncDynamicRange(
            isHDR: store.isHDRDocument,
            headroom: store.effectiveHDRHeadroom,
            previewAsSDR: !store.isHDRPreviewEnabled,
            displayEnabled: store.isHDRDisplayEnabled
        )
    }

    func observeScrollClipView(_ clip: NSClipView) {
        if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
        if let frameObserver { NotificationCenter.default.removeObserver(frameObserver) }
        boundsObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.syncViewportCanvas() }
        }
        frameObserver = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.syncViewportCanvas() }
        }
    }

    func syncLayerMode() {
        guard let store else { return }
        if !store.isTallImage { hasAppliedInitialTallScroll = false }
        let ctrl: InteractiveCanvasLayerController
        if let existing = dualLayerController {
            ctrl = existing
        } else {
            let created = InteractiveCanvasLayerController()
            created.drawStatic = { [weak self] rect, cg in self?.drawStaticCanvasLayer(in: rect, cg: cg) }
            created.renderStaticHDRImage = { [weak self] rect, backingScale in self?.renderStaticCanvasHDRImage(in: rect, backingScale: backingScale) }
            created.drawOverlay = { [weak self] rect, _ in self?.drawOverlayCanvasLayer(in: rect) }
            addSubview(created.hostView, positioned: .below, relativeTo: subviews.first)
            dualLayerController = created
            ctrl = created
        }
        applyInitialTallScrollIfNeeded()
        let backingScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        ctrl.syncViewportFrame(activeLayerFrame, backingScale: backingScale, isOpaqueStatic: store.document.backdrop == nil)
        syncEDRDisplayState()
    }

    private func applyInitialTallScrollIfNeeded() {
        guard store?.isTallImage == true, !hasAppliedInitialTallScroll,
              let scroll = enclosingScrollView, bounds.height > 1 else { return }
        let clip = scroll.contentView
        guard clip.bounds.height > 1 else { return }
        var prop = clip.bounds
        prop.origin = NSPoint(x: bounds.width * 0.5 - prop.width / 2, y: max(0, bounds.height - prop.height + clip.contentInsets.top))
        clip.setBoundsOrigin(clip.constrainBoundsRect(prop).origin)
        scroll.reflectScrolledClipView(clip)
        hasAppliedInitialTallScroll = true
    }

    private func renderStaticCanvasHDRImage(in localBounds: NSRect, backingScale: CGFloat) -> CGImage? {
        guard let store, localBounds.width > 0.5, localBounds.height > 0.5 else { return nil }
        let headroom = store.effectiveHDRHeadroom
        if store.document.backdrop == nil,
           store.document.annotations.isEmpty,
           !store.isTallImage,
           activeDragVectorID == nil,
           _annotationController?.activeInlineTextAnnotationID == nil {
            return BitmapContextFactory.attachingHeadroom(headroom, to: store.document.image)
        }
        let pw = max(1, Int((localBounds.width * backingScale).rounded()))
        let ph = max(1, Int((localBounds.height * backingScale).rounded()))
        guard let cg = BitmapContextFactory.makeContext(width: pw, height: ph, precision: .hdrFloat16) else { return nil }
        cg.interpolationQuality = .high
        cg.scaleBy(x: CGFloat(pw) / localBounds.width, y: CGFloat(ph) / localBounds.height)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: false)
        defer { NSGraphicsContext.restoreGraphicsState() }
        drawStaticCanvasLayer(in: localBounds, cg: cg)
        return BitmapContextFactory.makeCGImage(from: cg, headroom: headroom)
    }

    private func drawStaticCanvasLayer(in localBounds: NSRect, cg explicitCG: CGContext? = nil) {
        guard let store else { return }
        let origin = dualLayerController?.hostView.frame.origin ?? .zero
        let canvasRect = NSRect(x: -origin.x, y: -origin.y, width: bounds.width, height: bounds.height)
        let cg = explicitCG ?? NSGraphicsContext.current?.cgContext
        if store.document.backdrop == nil {
            if let cg {
                cg.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
                cg.fill(localBounds)
            } else {
                NSColor.white.setFill()
                localBounds.fill()
            }
        }
        let hiddenID = _annotationController?.activeInlineTextAnnotationID ?? activeDragVectorID
        var doc = store.document
        if store.isHDRDisplayEnabled && store.isHDRDocument && !store.isHDRPreviewEnabled {
            doc.image = store.intelligenceImage
        }
        SessionCacheScope.withSession(store.sessionContext) {
            if let cg {
                AnnotationRenderer.draw(document: doc, in: canvasRect, cg: cg, zoom: store.zoom, selectedID: nil, hiddenID: hiddenID, visibleRect: localBounds)
            } else {
                AnnotationRenderer.draw(document: doc, in: canvasRect, zoom: store.zoom, selectedID: nil, hiddenID: hiddenID, visibleRect: localBounds)
            }
        }
    }

    private func drawOverlayCanvasLayer(in localBounds: NSRect) {
        guard let store else { return }
        let origin = dualLayerController?.hostView.frame.origin ?? .zero
        let canvasRect = NSRect(x: -origin.x, y: -origin.y, width: bounds.width, height: bounds.height)
        SessionCacheScope.withSession(store.sessionContext) {
            if let dragID = activeDragVectorID, let ann = store.document.annotations.first(where: { $0.id == dragID }) {
                var singleDoc = store.document
                singleDoc.annotations = [ann]
                AnnotationRenderer.drawVectorOverlay(document: singleDoc, in: canvasRect, zoom: store.zoom, selectedID: nil, hiddenID: nil, visibleRect: localBounds)
            }
            NSGraphicsContext.saveGraphicsState()
            let xform = NSAffineTransform(); xform.translateX(by: -origin.x, yBy: -origin.y); xform.concat()
            _annotationController?.drawOverlays()
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    private func isVectorOnlyAnnotation(_ id: UUID?) -> Bool {
        guard let id, let ann = store?.document.annotations.first(where: { $0.id == id }) else { return false }
        switch ann.kind {
        case .blur, .magnifier, .spotlight, .highlighter: return false
        default: return true
        }
    }

    private func invalidateInteractiveOverlay(dirtyRect: NSRect? = nil) {
        if let ctrl = dualLayerController {
            ctrl.invalidateOverlayLayer(dirtyRect: dirtyRect.map { ctrl.convertToLocal($0) })
            return
        }
        invalidateCanvas(dirtyRect: dirtyRect)
    }

    func syncViewportCanvas() {
        guard let store else { return }
        applyInitialTallScrollIfNeeded()
        if let ctrl = dualLayerController {
            let backingScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            ctrl.syncViewportFrame(activeLayerFrame, backingScale: backingScale, isOpaqueStatic: store.document.backdrop == nil)
        }
    }

    func invalidateCanvas(dirtyRect: NSRect? = nil) {
        syncLayerMode()
        dualLayerController?.invalidateBoth()
    }

    func syncLiveTextOverlay() {
        annotationController.syncLiveTextOverlay { [weak self] analyzing in
            if self?.store?.isLiveTextAnalyzing != analyzing { self?.store?.isLiveTextAnalyzing = analyzing }
        }
    }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        guard let store, !store.isLiveTextActive, annotationController.shouldEnablePassiveLiveText else {
            return super.hitTest(point)
        }
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return super.hitTest(point) }
        if store.selectedID != nil || annotationController.shouldCapturePassiveLiveTextHitTest(at: local) {
            return self
        }
        return super.hitTest(point)
    }

    public override func draw(_ dirtyRect: NSRect) {
        if dualLayerController != nil { return }
        PerfMetrics.measure("canvas.draw") {
            SessionCacheScope.withSession(store.sessionContext) {
                if store.document.backdrop == nil { NSColor.white.setFill(); bounds.fill() }
                AnnotationRenderer.draw(document: store.document, in: bounds, zoom: store.zoom, selectedID: nil, hiddenID: _annotationController?.activeInlineTextAnnotationID, visibleRect: dirtyRect)
                _annotationController?.drawOverlays()
            }
        }
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas(); if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area); hoverTrackingArea = area
    }

    public override func mouseMoved(with event: NSEvent) {
        annotationController.handleMouseMoved(at: convert(event.locationInWindow, from: nil))
    }

    public override func mouseExited(with event: NSEvent) {
        _annotationController?.handleMouseExited()
    }

    public override func resetCursorRects() {
        if let cursor = _annotationController?.resolvedCursor() {
            addCursorRect(bounds, cursor: cursor)
        }
    }

    public override func mouseDown(with event: NSEvent) {
        guard let store else { return }
        let outcome = annotationController.handleMouseDown(
            localPoint: convert(event.locationInWindow, from: nil),
            clickCount: event.clickCount,
            modifierFlags: event.modifierFlags
        )
        guard case .beganInteraction(let draggingID, let isCrop) = outcome else { return }
        syncLayerMode()
        if isVectorOnlyAnnotation(draggingID) {
            activeDragVectorID = draggingID
            dualLayerController?.invalidateBoth()
        } else if isCrop {
            activeDragVectorID = nil
            dualLayerController?.invalidateOverlayLayer()
        } else {
            activeDragVectorID = nil
            dualLayerController?.invalidateBoth()
        }
        _ = store
    }

    static func combinedDirtyRect(_ oldRect: NSRect?, _ newRect: NSRect?) -> NSRect? {
        UnifiedAnnotationCanvasController.combinedDirtyRect(oldRect, newRect)
    }

    static func snapGuideDirtyRect(for guide: SnapGuideLine) -> NSRect {
        UnifiedAnnotationCanvasController.snapGuideDirtyRect(for: guide)
    }

    public override func mouseDragged(with event: NSEvent) {
        guard let store,
              let dirty = annotationController.handleMouseDragged(
                localPoint: convert(event.locationInWindow, from: nil),
                modifierFlags: event.modifierFlags
              ) else { return }
        if store.tool == .crop || activeDragVectorID != nil {
            invalidateInteractiveOverlay(dirtyRect: dirty)
        } else {
            invalidateCanvas(dirtyRect: dirty)
        }
    }

    public override func mouseUp(with event: NSEvent) {
        guard annotationController.handleMouseUp() else { return }
        activeDragVectorID = nil
        invalidateCanvas()
    }

    internal func simulateDualLayerDragForTesting(from start: CGPoint, to end: CGPoint, steps: Int = 60, tool: EditorTool) {
        let ctrl = annotationController
        store.selectTool(tool)
        syncLayerMode()
        ctrl.interactionEngine.begin(at: start, in: store) { [weak ctrl] in ctrl?.textSession.begin($0, isDraft: true) }
        if isVectorOnlyAnnotation(ctrl.interactionEngine.draggingID) {
            activeDragVectorID = ctrl.interactionEngine.draggingID
            dualLayerController?.invalidateBoth()
        } else {
            activeDragVectorID = nil
            dualLayerController?.invalidateOverlayLayer()
        }
        dualLayerController?.displayIfNeededForTesting()
        dualLayerController?.resetDrawCounters()
        let geo = AnnotationCanvasGeometry.deepEditor(bounds: bounds, document: store.document, zoom: store.zoom)
        let denom = CGFloat(max(1, steps))
        for step in 1...max(1, steps) {
            let t = CGFloat(step) / denom
            let pt = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
            let oldRect = ctrl.currentInteractionBounds(for: store)
            ctrl.interactionEngine.update(to: pt, square: false, in: store)
            let newRect = ctrl.currentInteractionBounds(for: store)
            let dirty = Self.combinedDirtyRect(oldRect, newRect).map { geo.viewRect($0).insetBy(dx: -64, dy: -64) }
            if (tool == .crop || activeDragVectorID != nil), let dual = dualLayerController {
                dual.invalidateOverlayLayer(dirtyRect: dirty.map { dual.convertToLocal($0) })
                dual.displayIfNeededForTesting()
            }
        }
        activeDragVectorID = nil
        ctrl.interactionEngine.finish(in: store, isInlineTextActive: ctrl.isInlineTextActive)
        invalidateCanvas()
        dualLayerController?.displayIfNeededForTesting()
    }

    public func performVerificationDrag(from start: CGPoint, to end: CGPoint) { runVerificationStroke(from: start, to: end) }
    public func configureForVerification(store: EditorStore) {
        self.store = store; syncLayerMode(); syncEDRDisplayState()
    }
    public func refreshEDRForVerification() {
        syncEDRDisplayState(); invalidateCanvas()
    }
    public func performVerificationClick(at point: CGPoint) { runVerificationStroke(from: point, to: nil) }
    public func performVerificationResizeSouthEast(to point: CGPoint) {
        guard let sel = store.document.annotations.first(where: { $0.id == store.selectedID }) else { return }
        runVerificationStroke(from: CGPoint(x: sel.visualBounds.maxX, y: sel.visualBounds.maxY), to: point)
    }
    private func runVerificationStroke(from start: CGPoint, to end: CGPoint?) {
        let ctrl = annotationController
        ctrl.interactionEngine.begin(at: start, in: store) { [weak ctrl] in ctrl?.textSession.begin($0, isDraft: true) }
        if let end { ctrl.interactionEngine.update(to: end, square: false, in: store) }
        ctrl.interactionEngine.finish(in: store, isInlineTextActive: ctrl.isInlineTextActive)
        needsDisplay = true
    }

    public func performInlineTextEdit(id: UUID, text: String) {
        guard let ann = store.document.annotations.first(where: { $0.id == id && $0.kind == .text }) else { return }
        annotationController.textSession.begin(ann, isDraft: false)
        annotationController.textSession.setTextForVerification(text)
        annotationController.textSession.commit()
    }

    public func performDraftTextInputForVerification(at point: CGPoint, text: String, styleMutation: (() -> Void)? = nil, commitViaStore: Bool = false, cancel: Bool = false) {
        let ctrl = annotationController
        store.selectTool(.text)
        ctrl.interactionEngine.begin(at: point, in: store) { [weak ctrl] in ctrl?.textSession.begin($0, isDraft: true) }
        ctrl.textSession.setTextForVerification(text); styleMutation?(); syncInlineEditorLifecycle()
        if cancel { ctrl.textSession.cancel() } else if commitViaStore { store.commitPendingInlineTextIfNeeded() } else { ctrl.textSession.commit() }
    }

    public override func keyDown(with event: NSEvent) {
        if annotationController.handleEditingKeyDown(event: event) { return }
        if !annotationController.isInlineTextActive, event.keyCode == 53 { cancelOperation(nil) }
    }

    public override func cancelOperation(_ sender: Any?) {
        annotationController.handleDeepEditorEscape { [weak self] analyzing in
            if self?.store?.isLiveTextAnalyzing != analyzing { self?.store?.isLiveTextAnalyzing = analyzing }
        }
    }
}
