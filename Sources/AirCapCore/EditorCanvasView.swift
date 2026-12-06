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
        canvas.store = store; wire(canvas); canvas.syncInlineEditorLifecycle(); canvas.syncLayerMode()
        let size = store.document.canvasSize, target = NSRect(x: 0, y: 0, width: size.width * store.zoom, height: size.height * store.zoom)
        if canvas.frame.size != target.size {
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
        canvas.syncLiveTextOverlay(); canvas.invalidateCanvas()
    }

    private func wire(_ canvas: EditorCanvasView) {
        store.onCommitInlineText = { [weak canvas] in canvas?.commitInlineTextEditing() }
        store.onCancelInlineText = { [weak canvas] in canvas?.cancelInlineTextEditing() }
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
    private let liveTextController = LiveTextOverlayController()
    private let translationInspector = TranslationInspectorPanelController()
    private var hoveredTranslationBlockID: UUID?, hoverTrackingArea: NSTrackingArea?
    private var tiledBaseView: TiledBaseImageView?
    private var vectorOverlayView: ViewportVectorOverlayView?
    private var boundsObserver: NSObjectProtocol?
    private lazy var interactionEngine = CanvasInteractionEngine(supportsCropAndEffects: true, docToView: { [weak self] in self?.viewPoint($0) ?? .zero }, docRectToView: { [weak self] in self?.viewRect($0) ?? .zero }, zoomProvider: { [weak self] in self?.store?.zoom ?? 1.0 }, onCanvasNeedsDisplay: { [weak self] in self?.invalidateCanvas() })
    private lazy var textSession = InlineTextSession(hostView: self, storeProvider: { [weak self] in self?.store }, docToView: { [weak self] in self?.viewPoint($0) ?? .zero }, containerBounds: { [weak self] in self?.bounds ?? .zero }, zoomProvider: { [weak self] in self?.store?.zoom ?? 1.0 }, onNeedsDisplay: { [weak self] in self?.invalidateCanvas() })

    isolated deinit {
        translationInspector.close()
        if let boundsObserver {
            NotificationCenter.default.removeObserver(boundsObserver)
        }
    }

    public override var acceptsFirstResponder: Bool { true }
    public override var isOpaque: Bool { store?.document.backdrop == nil }
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    func syncInlineEditorLifecycle() { textSession.syncLifecycle() }
    func commitInlineTextEditing() { textSession.commit() }
    func cancelInlineTextEditing() { textSession.cancel() }

    func observeScrollClipView(_ clip: NSClipView) {
        if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
        boundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: clip,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncVectorOverlayViewport()
            }
        }
    }

    func syncLayerMode() {
        guard let store else { return }
        if store.isTallImage {
            let base: TiledBaseImageView
            if let existing = tiledBaseView {
                base = existing
            } else {
                let created = TiledBaseImageView(frame: bounds)
                created.autoresizingMask = [.width, .height]
                addSubview(created, positioned: .below, relativeTo: subviews.first)
                tiledBaseView = created
                base = created
            }
            base.updateImage(store.document.image, boundsSize: bounds.size)

            if vectorOverlayView == nil {
                let overlay = ViewportVectorOverlayView(frame: enclosingScrollView?.documentVisibleRect ?? bounds)
                overlay.drawOverlay = { [weak self] canvasRect, visibleRect in
                    self?.drawVectorContents(in: canvasRect, visibleRect: visibleRect)
                }
                addSubview(overlay, positioned: .above, relativeTo: base)
                vectorOverlayView = overlay
            }
            syncVectorOverlayViewport()
        } else {
            tiledBaseView?.removeFromSuperview(); tiledBaseView = nil
            vectorOverlayView?.removeFromSuperview(); vectorOverlayView = nil
        }
    }

    func syncVectorOverlayViewport() {
        guard let vectorOverlayView else { return }
        let vis = enclosingScrollView?.documentVisibleRect ?? bounds
        let clamped = vis.intersection(bounds)
        if !clamped.isNull, clamped.width > 0, clamped.height > 0, vectorOverlayView.frame != clamped {
            vectorOverlayView.frame = clamped
        }
        vectorOverlayView.needsDisplay = true
    }

    func invalidateCanvas() {
        if store?.isTallImage == true {
            syncLayerMode()
            vectorOverlayView?.needsDisplay = true
        } else {
            needsDisplay = true
        }
    }

    func syncLiveTextOverlay() {
        guard let store else { return }
        if store.document.image.height > AnnotationRenderer.metalTextureSafeLimit {
            if !store.liveTextSelectedText.isEmpty { store.liveTextSelectedText = "" }
            liveTextController.sync(in: self, active: false, image: store.document.image, delegate: self) { _ in }
            return
        }
        if !store.isLiveTextActive && !store.liveTextSelectedText.isEmpty { store.liveTextSelectedText = "" }
        liveTextController.sync(in: self, active: store.isLiveTextActive, image: store.document.image, delegate: self) { [weak self] analyzing in
            if self?.store?.isLiveTextAnalyzing != analyzing { self?.store?.isLiveTextAnalyzing = analyzing }
        }
    }

    public override func draw(_ dirtyRect: NSRect) {
        guard store?.isTallImage != true else { return }
        PerfMetrics.measure("canvas.draw") {
            if store.document.backdrop == nil { NSColor.white.setFill(); bounds.fill() }
            AnnotationRenderer.draw(document: store.document, in: bounds, zoom: store.zoom, selectedID: store.selectedID, hiddenID: textSession.activeAnnotationID, visibleRect: dirtyRect)
            drawVectorOverlaysAfterBase()
        }
    }

    private func drawVectorContents(in canvasRect: NSRect, visibleRect: NSRect) {
        AnnotationRenderer.drawVectorOverlay(
            document: store.document,
            in: canvasRect,
            zoom: store.zoom,
            selectedID: store.selectedID,
            hiddenID: textSession.activeAnnotationID,
            visibleRect: visibleRect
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
        guard store?.isTranslationActive == true, !store.translationStore.showingOriginal, !store.translationStore.blocks.isEmpty else { clearHoveredTranslationBlock(); return }
        let hit = TranslationOverlayRenderer.hitTestRendered(at: convert(event.locationInWindow, from: nil), blocks: store.translationStore.blocks, in: baseImageViewRect())
        if hit?.block.id != hoveredTranslationBlockID { hoveredTranslationBlockID = hit?.block.id; window?.invalidateCursorRects(for: self); needsDisplay = true }
        if let hit, let window {
            let blockScreenRect = window.convertToScreen(convert(hit.cardRect, to: nil))
            translationInspector.update(block: hit.block, anchorScreenRect: blockScreenRect, avoidScreenRect: blockScreenRect, level: .floating)
        } else {
            translationInspector.hide()
        }
    }
    public override func mouseExited(with event: NSEvent) { clearHoveredTranslationBlock() }
    private func clearHoveredTranslationBlock() {
        translationInspector.hide()
        guard hoveredTranslationBlockID != nil else { return }; hoveredTranslationBlockID = nil; window?.invalidateCursorRects(for: self); needsDisplay = true
    }
    public override func resetCursorRects() { if store?.isTranslationActive == true && hoveredTranslationBlockID != nil { addCursorRect(bounds, cursor: .pointingHand) } }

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
        needsDisplay = true
    }

    public override func mouseDragged(with event: NSEvent) {
        guard !store.isLiveTextActive && !store.isTranslationActive else { return }
        interactionEngine.update(to: documentPoint(event), square: event.modifierFlags.contains(.shift), bypassSnap: event.modifierFlags.contains(.command), in: store); invalidateCanvas()
    }
    public override func mouseUp(with event: NSEvent) {
        guard !store.isLiveTextActive && !store.isTranslationActive else { return }
        interactionEngine.finish(in: store, isInlineTextActive: textSession.isActive); invalidateCanvas()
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
        if event.keyCode == 51 || event.keyCode == 117 { store.deleteSelected() }
        else if event.keyCode == 53 { store.pendingCrop = nil; interactionEngine.dragRect = nil; needsDisplay = true }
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
    public func textSelectionDidChange(_ overlayView: ImageAnalysisOverlayView) { store?.liveTextSelectedText = overlayView.selectedText }
}

private final class TiledBaseLayerDelegate: NSObject, CALayerDelegate {
    var image: CGImage?

    func draw(_ layer: CALayer, in ctx: CGContext) {
        guard let image else { return }
        let bounds = layer.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }
        let clipBox = ctx.boundingBoxOfClipPath
        let totalH = Double(image.height)
        ctx.saveGState()
        ctx.interpolationQuality = .high
        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx
        for range in AnnotationRenderer.verticalTileRanges(forHeight: image.height) {
            let fracTop = Double(range.lowerBound) / totalH
            let fracH = Double(range.count) / totalH
            let tileRect = NSRect(
                x: 0,
                y: bounds.height - (fracTop + fracH) * bounds.height,
                width: bounds.width,
                height: fracH * bounds.height
            )
            if tileRect.intersects(clipBox) {
                AnnotationRenderer.drawVerticalTileSlice(image: image, startY: range.lowerBound, height: range.count, in: tileRect)
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        ctx.restoreGState()
    }
}

private final class TiledBaseImageView: NSView {
    private let tiledDelegate = TiledBaseLayerDelegate()
    private var lastImageID: ObjectIdentifier?
    private var lastBoundsSize: CGSize = .zero

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { nil }

    override func makeBackingLayer() -> CALayer {
        let tiled = CATiledLayer()
        tiled.tileSize = CGSize(width: 1024, height: 1024)
        tiled.levelsOfDetail = 4
        tiled.levelsOfDetailBias = 2
        tiled.delegate = tiledDelegate
        tiled.backgroundColor = NSColor.white.cgColor
        return tiled
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func updateImage(_ image: CGImage, boundsSize: CGSize) {
        let id = ObjectIdentifier(image)
        tiledDelegate.image = image
        if lastImageID != id || lastBoundsSize != boundsSize {
            lastImageID = id
            lastBoundsSize = boundsSize
            layer?.setNeedsDisplay()
        }
    }
}

private final class ViewportVectorOverlayView: NSView {
    var drawOverlay: ((NSRect, NSRect) -> Void)?
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let superBounds = superview?.bounds, superBounds.width > 0, superBounds.height > 0 else { return }
        let canvasRect = NSRect(x: -frame.minX, y: -frame.minY, width: superBounds.width, height: superBounds.height)
        drawOverlay?(canvasRect, bounds)
    }
}
