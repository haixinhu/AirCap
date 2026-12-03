import AnnotationEditorKit
import AppKit
import CoreFoundationKit
import SwiftUI
import VisionIntelKit
import VisionKit

struct EditorCanvasRepresentable: NSViewRepresentable {
    @ObservedObject var store: EditorStore
    let renderRevision: Int

    func makeNSView(context: Context) -> NSScrollView {
        let canvas = EditorCanvasView()
        canvas.clipsToBounds = true
        canvas.store = store
        store.onCommitInlineText = { [weak canvas] in canvas?.commitInlineTextEditing() }
        store.onCancelInlineText = { [weak canvas] in canvas?.cancelInlineTextEditing() }
        if CommandLine.arguments.contains("--editor-ui-test")
            || CommandLine.arguments.contains("--advanced-editor-self-test") {
            EditorCanvasView.verificationCanvas = canvas
        }
        let scroll = ZoomableScrollView()
        scroll.editorStore = store
        let clipView = CenteringClipView()
        clipView.drawsBackground = false
        clipView.automaticallyAdjustsContentInsets = false
        clipView.contentInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        scroll.contentView = clipView
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        scroll.borderType = .noBorder
        scroll.scrollerStyle = .overlay
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = canvas
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        (scroll as? ZoomableScrollView)?.editorStore = store
        guard let canvas = scroll.documentView as? EditorCanvasView else { return }
        canvas.store = store
        store.onCommitInlineText = { [weak canvas] in canvas?.commitInlineTextEditing() }
        store.onCancelInlineText = { [weak canvas] in canvas?.cancelInlineTextEditing() }
        canvas.syncInlineEditorLifecycle()
        let size = store.document.canvasSize
        let targetFrame = NSRect(
            x: 0,
            y: 0,
            width: size.width * store.zoom,
            height: size.height * store.zoom
        )
        if canvas.frame.size != targetFrame.size {
            let clipView = scroll.contentView
            let oldSize = canvas.frame.size
            let oldBounds = clipView.bounds
            let centerRatioX = oldSize.width > 0 ? oldBounds.midX / oldSize.width : 0.5
            let centerRatioY = oldSize.height > 0 ? oldBounds.midY / oldSize.height : 0.5

            canvas.frame = targetFrame
            var proposed = clipView.bounds
            proposed.origin = NSPoint(
                x: targetFrame.width * centerRatioX - proposed.width / 2,
                y: targetFrame.height * centerRatioY - proposed.height / 2
            )
            let constrained = clipView.constrainBoundsRect(proposed)
            clipView.setBoundsOrigin(constrained.origin)
            scroll.reflectScrolledClipView(clipView)
            clipView.needsDisplay = true
        }
        canvas.syncLiveTextOverlay()
        canvas.needsDisplay = true
    }
}

private final class CenteringClipView: NSClipView {
    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if let docFrame = documentView?.frame, docFrame.width > 0, docFrame.height > 0 {
            let canvas = documentView as? EditorCanvasView
            let backdrop = canvas?.store?.document.backdrop
            let zoom = canvas?.store?.zoom ?? 1.0
            let outerR: CGFloat = if let backdrop, backdrop.outerCornerRadius > 0.5 {
                min(backdrop.outerCornerRadius * zoom, min(docFrame.width, docFrame.height) * 0.45)
            } else {
                0
            }

            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(isDark ? 0.45 : 0.16)
            shadow.shadowBlurRadius = 24
            shadow.shadowOffset = NSSize(width: 0, height: -6)
            shadow.set()
            NSColor.white.setFill()
            if outerR > 0 {
                NSBezierPath(roundedRect: docFrame, xRadius: outerR, yRadius: outerR).fill()
            } else {
                NSRect(x: docFrame.minX, y: docFrame.minY, width: docFrame.width, height: docFrame.height).fill()
            }
            NSGraphicsContext.restoreGraphicsState()

            let borderColor = isDark
                ? NSColor.white.withAlphaComponent(0.14)
                : NSColor.black.withAlphaComponent(0.10)
            borderColor.setStroke()
            let insetFrame = docFrame.insetBy(dx: -0.25, dy: -0.25)
            let border = outerR > 0
                ? NSBezierPath(roundedRect: insetFrame, xRadius: outerR, yRadius: outerR)
                : NSBezierPath(rect: insetFrame)
            border.lineWidth = 0.5
            border.stroke()
        }
    }

    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        guard let documentView else { return rect }
        let docFrame = documentView.frame
        let insets = contentInsets
        rect.origin.x = ViewportCenteringGeometry.constrainOrigin(
            proposed: rect.origin.x,
            documentLength: docFrame.width,
            visibleLength: rect.width,
            leadingInset: insets.left,
            trailingInset: insets.right
        )
        rect.origin.y = ViewportCenteringGeometry.constrainOrigin(
            proposed: rect.origin.y,
            documentLength: docFrame.height,
            visibleLength: rect.height,
            leadingInset: insets.bottom,
            trailingInset: insets.top
        )
        return rect
    }
}

private final class ZoomableScrollView: NSScrollView {
    weak var editorStore: EditorStore?

    override func magnify(with event: NSEvent) {
        editorStore?.multiplyZoom(by: 1.0 + Double(event.magnification))
    }
}

@MainActor
public final class EditorCanvasView: NSView, ImageAnalysisOverlayViewDelegate {
    public static weak var verificationCanvas: EditorCanvasView?

    var store: EditorStore!
    private var liveTextOverlay: ImageAnalysisOverlayView?
    private var analyzedImageID: ObjectIdentifier?
    private var liveTextTask: Task<Void, Never>?
    private lazy var interactionEngine = CanvasInteractionEngine(
        supportsCropAndEffects: true,
        docToView: { [weak self] point in self?.viewPoint(point) ?? .zero },
        docRectToView: { [weak self] rect in self?.viewRect(rect) ?? .zero },
        zoomProvider: { [weak self] in self?.store?.zoom ?? 1.0 }
    )
    private lazy var textSession = InlineTextSession(
        hostView: self,
        storeProvider: { [weak self] in self?.store },
        docToView: { [weak self] point in self?.viewPoint(point) ?? .zero },
        containerBounds: { [weak self] in self?.bounds ?? .zero },
        zoomProvider: { [weak self] in self?.store?.zoom ?? 1.0 },
        onNeedsDisplay: { [weak self] in self?.needsDisplay = true }
    )

    public override var acceptsFirstResponder: Bool { true }
    public override var isOpaque: Bool { store?.document.backdrop == nil }
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func syncInlineEditorLifecycle() {
        textSession.syncLifecycle()
    }

    func syncLiveTextOverlay() {
        guard let store else { return }
        guard store.isLiveTextActive, LiveTextService.isSupported else {
            liveTextTask?.cancel()
            liveTextTask = nil
            liveTextOverlay?.resetSelection()
            liveTextOverlay?.isHidden = true
            if !store.liveTextSelectedText.isEmpty {
                store.liveTextSelectedText = ""
            }
            if store.isLiveTextAnalyzing {
                store.isLiveTextAnalyzing = false
            }
            return
        }

        let overlay: ImageAnalysisOverlayView
        if let existing = liveTextOverlay {
            overlay = existing
        } else {
            let created = ImageAnalysisOverlayView(frame: bounds)
            created.delegate = self
            created.autoresizingMask = [.width, .height]
            created.preferredInteractionTypes = [.textSelection]
            addSubview(created)
            liveTextOverlay = created
            overlay = created
        }
        overlay.frame = bounds
        overlay.isHidden = false

        let image = store.document.image
        let imageID = ObjectIdentifier(image)
        guard analyzedImageID != imageID else { return }
        analyzedImageID = imageID
        liveTextTask?.cancel()
        store.isLiveTextAnalyzing = true
        liveTextTask = Task { @MainActor [weak self, weak overlay] in
            defer { self?.store?.isLiveTextAnalyzing = false }
            guard let analysis = try? await LiveTextService.analyze(image: image),
                  !Task.isCancelled,
                  self?.analyzedImageID == imageID else { return }
            overlay?.analysis = analysis
        }
    }

    public override func draw(_ dirtyRect: NSRect) {
        PerfMetrics.measure("canvas.draw") {
            if store.document.backdrop == nil {
                NSColor.white.setFill()
                bounds.fill()
            }
            AnnotationRenderer.draw(
                document: store.document,
                in: bounds,
                zoom: store.zoom,
                selectedID: store.selectedID,
                hiddenID: textSession.activeAnnotationID
            )
            if let rect = interactionEngine.dragRect ?? store.pendingCrop {
                NSColor.systemGreen.withAlphaComponent(0.12).setFill()
                viewRect(rect).fill()
                NSColor.systemGreen.setStroke()
                let path = NSBezierPath(rect: viewRect(rect))
                path.lineWidth = 2
                path.setLineDash([6, 4], count: 2, phase: 0)
                path.stroke()
            }
            if !textSession.isActive, store.tool != .crop {
                interactionEngine.drawHandles(for: store)
            }
        }
    }

    public override func mouseDown(with event: NSEvent) {
        if store.isLiveTextActive { return }
        if textSession.isActive {
            textSession.commit()
        }
        window?.makeFirstResponder(self)
        if store.isBackdropPanelActive { return }
        let point = documentPoint(event)
        if event.clickCount == 2, store.tool != .crop,
           let text = store.document.hitTestAnnotation(at: point, matching: .text) {
            store.selectAnnotation(id: text.id)
            textSession.begin(text, isDraft: false)
            return
        }
        interactionEngine.begin(at: point, in: store) { [weak self] draft in
            self?.textSession.begin(draft, isDraft: true)
        }
        needsDisplay = true
    }

    public override func mouseDragged(with event: NSEvent) {
        if store.isLiveTextActive { return }
        interactionEngine.update(to: documentPoint(event), square: event.modifierFlags.contains(.shift), in: store)
        needsDisplay = true
    }

    public override func mouseUp(with event: NSEvent) {
        if store.isLiveTextActive { return }
        interactionEngine.finish(in: store, isInlineTextActive: textSession.isActive)
        needsDisplay = true
    }

    public func performVerificationDrag(from start: CGPoint, to end: CGPoint) {
        interactionEngine.begin(at: start, in: store) { [weak self] draft in
            self?.textSession.begin(draft, isDraft: true)
        }
        interactionEngine.update(to: end, square: false, in: store)
        interactionEngine.finish(in: store, isInlineTextActive: textSession.isActive)
        needsDisplay = true
    }

    public func performVerificationClick(at point: CGPoint) {
        interactionEngine.begin(at: point, in: store) { [weak self] draft in
            self?.textSession.begin(draft, isDraft: true)
        }
        interactionEngine.finish(in: store, isInlineTextActive: textSession.isActive)
        needsDisplay = true
    }

    public func performInlineTextEdit(id: UUID, text: String) {
        guard let annotation = store.document.annotations.first(where: {
            $0.id == id && $0.kind == .text
        }) else { return }
        textSession.begin(annotation, isDraft: false)
        textSession.setTextForVerification(text)
        textSession.commit()
    }

    public func performVerificationResizeSouthEast(to point: CGPoint) {
        guard let selected = store.document.annotations.first(where: {
            $0.id == store.selectedID
        }) else { return }
        let handleDocPt = CGPoint(x: selected.visualBounds.maxX, y: selected.visualBounds.maxY)
        interactionEngine.begin(at: handleDocPt, in: store) { [weak self] draft in
            self?.textSession.begin(draft, isDraft: true)
        }
        interactionEngine.update(to: point, square: false, in: store)
        interactionEngine.finish(in: store, isInlineTextActive: textSession.isActive)
        needsDisplay = true
    }

    public func performDraftTextInputForVerification(at point: CGPoint, text: String, styleMutation: (() -> Void)? = nil, commitViaStore: Bool = false, cancel: Bool = false) {
        store.selectTool(.text)
        interactionEngine.begin(at: point, in: store) { [weak self] draft in
            self?.textSession.begin(draft, isDraft: true)
        }
        textSession.setTextForVerification(text)
        styleMutation?()
        syncInlineEditorLifecycle()
        if cancel {
            textSession.cancel()
        } else if commitViaStore {
            store.commitPendingInlineTextIfNeeded()
        } else {
            textSession.commit()
        }
    }

    public override func keyDown(with event: NSEvent) {
        if textSession.isActive { return }
        if let selected = store.document.annotations.first(where: { $0.id == store.selectedID }),
           selected.kind == .spotlight,
           let characters = event.charactersIgnoringModifiers,
           characters.count == 1,
           let key = Int(characters) {
            store.applySpotlightOpacity(key)
            return
        }
        if event.keyCode == 51 || event.keyCode == 117 {
            store.deleteSelected()
        } else if event.keyCode == 53 {
            store.pendingCrop = nil
            interactionEngine.dragRect = nil
            needsDisplay = true
        }
    }

    func commitInlineTextEditing() {
        textSession.commit()
    }

    func cancelInlineTextEditing() {
        textSession.cancel()
    }

    private func documentPoint(_ event: NSEvent) -> CGPoint {
        let local = convert(event.locationInWindow, from: nil)
        let size = store.document.canvasSize
        return CGPoint(
            x: max(0, min(size.width, local.x / store.zoom)),
            y: max(0, min(size.height, (bounds.height - local.y) / store.zoom))
        )
    }

    private func viewPoint(_ point: CGPoint) -> NSPoint {
        NSPoint(
            x: point.x * store.zoom,
            y: bounds.height - point.y * store.zoom
        )
    }

    private func viewRect(_ rect: CGRect) -> NSRect {
        NSRect(
            x: rect.minX * store.zoom,
            y: bounds.height - rect.maxY * store.zoom,
            width: rect.width * store.zoom,
            height: rect.height * store.zoom
        )
    }

    // MARK: - ImageAnalysisOverlayViewDelegate

    public func contentsRect(for overlayView: ImageAnalysisOverlayView) -> CGRect {
        guard let store, let backdrop = store.document.backdrop else {
            return CGRect(x: 0, y: 0, width: 1, height: 1)
        }
        let canvas = store.document.canvasSize
        let base = store.document.baseCanvasSize
        return CGRect(
            x: backdrop.padding / max(1, canvas.width),
            y: backdrop.padding / max(1, canvas.height),
            width: base.width / max(1, canvas.width),
            height: base.height / max(1, canvas.height)
        )
    }

    public func textSelectionDidChange(_ overlayView: ImageAnalysisOverlayView) {
        store?.liveTextSelectedText = overlayView.selectedText
    }

    public func overlayView(
        _ overlayView: ImageAnalysisOverlayView,
        updatedMenuFor menu: NSMenu,
        for event: NSEvent,
        at point: CGPoint
    ) -> NSMenu {
        guard overlayView.hasActiveTextSelection else { return menu }
        let item = NSMenuItem(
            title: "用轻截翻译",
            action: #selector(translateSelectedLiveText),
            keyEquivalent: ""
        )
        item.target = self
        item.image = NSImage(systemSymbolName: "translate", accessibilityDescription: nil)
        menu.insertItem(item, at: 0)
        menu.insertItem(.separator(), at: 1)
        return menu
    }

    @objc private func translateSelectedLiveText() {
        let text = liveTextOverlay?.selectedText ?? ""
        store?.openInspector(autoTranslate: true, selectedTextOverride: text)
    }
}
