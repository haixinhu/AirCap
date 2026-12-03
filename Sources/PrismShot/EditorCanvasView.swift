import AnnotationEditorKit
import AppKit
import SwiftUI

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
        let visibleWidth = rect.width - insets.left - insets.right
        let visibleHeight = rect.height - insets.top - insets.bottom
        if docFrame.width <= visibleWidth + 0.5 {
            rect.origin.x = (docFrame.width - visibleWidth) / 2 - insets.left
        }
        if docFrame.height <= visibleHeight + 0.5 {
            rect.origin.y = (docFrame.height - visibleHeight) / 2 - insets.bottom
        }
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
final class EditorCanvasView: NSView, NSTextFieldDelegate {
    static weak var verificationCanvas: EditorCanvasView?

    var store: EditorStore!
    private var dragStart: CGPoint?
    private var dragLast: CGPoint?
    private var draggingID: UUID?
    private var resizeHandle: ResizeHandle?
    private var resizeOriginAnnotation: Annotation?
    private var draggingArrowEndpoint: Bool? // true = start, false = end
    private var creating = false
    private var changed = false
    private var dragRect: CGRect?
    private var inlineEditorContainer: NSView?
    private var inlineEditor: NSTextField?
    private var inlineAnnotationID: UUID?
    private var isDraftInlineText = false
    private var isClosingInlineEditor = false

    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { store?.document.backdrop == nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func syncInlineEditorLifecycle() {
        guard let inlineAnnotationID else { return }
        let annotationStillExists = store.document.annotations.contains { $0.id == inlineAnnotationID && $0.kind == .text }
        if !annotationStillExists || store.isBackdropPanelActive || store.tool == .crop {
            commitInlineTextEditing()
            return
        }
        if store.selectedID != inlineAnnotationID {
            commitInlineTextEditing()
            return
        }
        if let annotation = store.document.annotations.first(where: { $0.id == inlineAnnotationID }) {
            styleInlineEditor(for: annotation)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        if store.document.backdrop == nil {
            NSColor.white.setFill()
            bounds.fill()
        }
        AnnotationRenderer.draw(
            document: store.document,
            in: bounds,
            zoom: store.zoom,
            selectedID: store.selectedID,
            hiddenID: inlineAnnotationID
        )
        if let rect = dragRect ?? store.pendingCrop {
            NSColor.systemGreen.withAlphaComponent(0.12).setFill()
            viewRect(rect).fill()
            NSColor.systemGreen.setStroke()
            let path = NSBezierPath(rect: viewRect(rect))
            path.lineWidth = 2
            path.setLineDash([6, 4], count: 2, phase: 0)
            path.stroke()
        }
        if inlineEditor == nil, store.tool != .crop {
            drawResizeHandles()
        }
    }

    override func mouseDown(with event: NSEvent) {
        if inlineEditor != nil {
            commitInlineTextEditing()
        }
        window?.makeFirstResponder(self)
        if store.isBackdropPanelActive { return }
        let point = documentPoint(event)
        if event.clickCount == 2, store.tool != .crop,
           let text = store.document.annotations.reversed().first(where: {
            $0.kind == .text && $0.hitTest(point)
           }) {
            store.selectAnnotation(id: text.id)
            beginInlineTextEditing(text, isDraft: false)
            return
        }
        begin(at: point)
    }

    override func mouseDragged(with event: NSEvent) {
        update(to: documentPoint(event), square: event.modifierFlags.contains(.shift))
    }

    override func mouseUp(with event: NSEvent) {
        finish()
    }

    func performVerificationDrag(from start: CGPoint, to end: CGPoint) {
        begin(at: start)
        update(to: end, square: false)
        finish()
    }

    func performVerificationClick(at point: CGPoint) {
        begin(at: point)
        finish()
    }

    func performInlineTextEdit(id: UUID, text: String) {
        guard let annotation = store.document.annotations.first(where: {
            $0.id == id && $0.kind == .text
        }) else { return }
        beginInlineTextEditing(annotation, isDraft: false)
        if let fieldEditor = inlineEditor?.currentEditor() {
            fieldEditor.string = text
        } else {
            inlineEditor?.stringValue = text
        }
        commitInlineTextEditing()
    }

    func performVerificationResizeSouthEast(to point: CGPoint) {
        guard let selected = store.document.annotations.first(where: {
            $0.id == store.selectedID
        }) else { return }
        let handleDocPt = CGPoint(x: selected.visualBounds.maxX, y: selected.visualBounds.maxY)
        begin(at: handleDocPt)
        update(to: point, square: false)
        finish()
    }

    func performDraftTextInputForVerification(at point: CGPoint, text: String, styleMutation: (() -> Void)? = nil, commitViaStore: Bool = false, cancel: Bool = false) {
        store.selectTool(.text)
        begin(at: point)
        if let fieldEditor = inlineEditor?.currentEditor() {
            fieldEditor.string = text
        } else {
            inlineEditor?.stringValue = text
        }
        styleMutation?()
        syncInlineEditorLifecycle()
        if cancel {
            cancelInlineTextEditing()
        } else if commitViaStore {
            store.commitPendingInlineTextIfNeeded()
        } else {
            commitInlineTextEditing()
        }
    }

    private func hitTestAnnotation(at point: CGPoint) -> Annotation? {
        if let foreground = store.document.annotations.reversed().first(where: {
            $0.kind != .spotlight && $0.hitTest(point)
        }) {
            return foreground
        }
        return store.document.annotations.reversed().first(where: {
            $0.kind == .spotlight && $0.hitTest(point)
        })
    }

    private func begin(at point: CGPoint) {
        guard !store.isBackdropPanelActive else { return }
        store.beginGesture()
        changed = false
        dragStart = point
        dragLast = point

        if store.tool != .crop,
           let selected = store.document.annotations.first(where: { $0.id == store.selectedID }) {
            let viewPoint = NSPoint(x: point.x * store.zoom, y: bounds.height - point.y * store.zoom)
            if selected.kind == .arrow {
                if let isStart = arrowEndpointHandle(at: viewPoint, for: selected) {
                    draggingArrowEndpoint = isStart
                    draggingID = selected.id
                    needsDisplay = true
                    return
                }
            } else if let handle = resizeHandle(at: viewPoint, for: selected) {
                resizeHandle = handle
                resizeOriginAnnotation = selected
                draggingID = selected.id
                needsDisplay = true
                return
            }
        }

        if store.tool == .select {
            if let hit = hitTestAnnotation(at: point) {
                store.selectAnnotation(id: hit.id)
                draggingID = hit.id
                needsDisplay = true
                return
            }
            store.selectAnnotation(id: nil)
            draggingID = nil
            needsDisplay = true
            return
        }

        if store.tool == .text {
            if let existingText = store.document.annotations.reversed().first(where: {
                $0.kind == .text && $0.hitTest(point)
            }) {
                store.selectAnnotation(id: existingText.id)
                draggingID = existingText.id
                needsDisplay = true
                return
            }
            store.endGesture(changed: false)
            let draft = store.beginDraftTextAnnotation(at: point)
            draggingID = nil
            beginInlineTextEditing(draft, isDraft: true)
            needsDisplay = true
            return
        }

        switch store.tool {
        case .select, .text:
            break
        case .counter:
            if let existing = store.document.annotations.reversed().first(where: {
                $0.kind == .counter && $0.hitTest(point)
            }) {
                store.selectAnnotation(id: existing.id)
                draggingID = existing.id
                needsDisplay = true
                return
            }
            store.endGesture(changed: false)
            let added = store.addCounter(at: point)
            draggingID = added.id
            creating = true
        case .crop:
            dragRect = CGRect(origin: point, size: .zero)
        case .arrow, .rectangle, .ellipse, .blur, .magnifier, .spotlight:
            let kind: AnnotationKind = switch store.tool {
            case .arrow: .arrow
            case .rectangle: .rectangle
            case .ellipse: .ellipse
            case .blur: .blur
            case .magnifier: .magnifier
            default: .spotlight
            }
            let annotation = Annotation(
                kind: kind,
                start: point,
                end: point,
                color: store.rgbaColor(),
                lineWidth: store.lineWidth,
                dimOpacity: store.spotlightDimOpacity,
                blurIntensity: store.blurIntensity,
                magnification: store.magnification
            )
            store.document.annotations.append(annotation)
            store.selectedID = annotation.id
            draggingID = annotation.id
            creating = true
        case .freehand:
            let annotation = Annotation(
                kind: .freehand,
                start: point,
                end: point,
                color: store.rgbaColor(),
                lineWidth: store.lineWidth,
                points: [point]
            )
            store.document.annotations.append(annotation)
            store.selectedID = annotation.id
            draggingID = annotation.id
            creating = true
        }
        needsDisplay = true
    }

    private func update(to point: CGPoint, square: Bool) {
        defer { dragLast = point }
        if store.tool == .crop, let dragStart {
            let inset = store.document.backdrop?.padding ?? 0
            let imageBounds = CGRect(origin: CGPoint(x: inset, y: inset), size: store.document.baseCanvasSize)
            let raw = normalizedRect(from: dragStart, to: point, square: square)
            let clamped = raw.intersection(imageBounds)
            dragRect = clamped.isNull ? nil : clamped
            needsDisplay = true
            return
        }
        if let isStart = draggingArrowEndpoint, let draggingID,
           let index = store.document.annotations.firstIndex(where: { $0.id == draggingID }) {
            store.document.annotations[index] = AnnotationResizeGeometry.moveArrowEndpoint(
                store.document.annotations[index],
                isStart: isStart,
                to: point
            )
            changed = true
            needsDisplay = true
            return
        }
        if let resizeHandle, let draggingID,
           let origin = resizeOriginAnnotation,
           let index = store.document.annotations.firstIndex(where: { $0.id == draggingID }) {
            let resized = AnnotationResizeGeometry.resizeFromVisualPoint(
                origin,
                handle: resizeHandle,
                to: point
            )
            store.document.annotations[index] = resized
            if resized.kind == .text {
                store.textSize = resized.textSize
            } else if resized.kind == .counter {
                store.counterDiameter = max(24, min(64, resized.bounds.width))
            }
            changed = true
            needsDisplay = true
            return
        }
        guard let draggingID,
              let index = store.document.annotations.firstIndex(where: { $0.id == draggingID }) else { return }
        if creating, store.tool == .counter, let dragStart {
            let dist = hypot(point.x - dragStart.x, point.y - dragStart.y)
            if dist > 8.0 {
                let radius = max(12.0, min(48.0, dist))
                store.document.annotations[index].start = CGPoint(x: dragStart.x - radius, y: dragStart.y - radius)
                store.document.annotations[index].end = CGPoint(x: dragStart.x + radius, y: dragStart.y + radius)
                store.counterDiameter = max(24.0, min(64.0, radius * 2.0))
                needsDisplay = true
            }
            return
        }
        if creating, store.tool == .freehand {
            let last = store.document.annotations[index].points.last
            if last == nil || hypot(point.x - last!.x, point.y - last!.y) >= max(1, 1.5 / store.zoom) {
                store.document.annotations[index].points.append(point)
                store.document.annotations[index].end = point
                changed = true
                needsDisplay = true
            }
            return
        }
        if creating, let dragStart {
            var end = point
            let forceSquare = (square && store.tool != .arrow) || store.tool == .magnifier
            if forceSquare {
                let side = max(abs(point.x - dragStart.x), abs(point.y - dragStart.y))
                end = CGPoint(
                    x: dragStart.x + (point.x >= dragStart.x ? side : -side),
                    y: dragStart.y + (point.y >= dragStart.y ? side : -side)
                )
            }
            store.document.annotations[index].end = end
        } else if let dragLast {
            store.document.annotations[index].translate(by: CGVector(
                dx: point.x - dragLast.x,
                dy: point.y - dragLast.y
            ))
        }
        changed = true
        needsDisplay = true
    }

    private func finish() {
        if inlineEditor != nil && draggingID == nil && !creating {
            return
        }
        if store.tool == .crop {
            store.pendingCrop = dragRect
            dragRect = nil
        }
        if creating, let draggingID,
           let annotation = store.document.annotations.first(where: { $0.id == draggingID }),
           annotation.kind != .arrow,
           annotation.kind != .counter,
           (annotation.kind == .magnifier ? (annotation.bounds.width < 16 || annotation.bounds.height < 16) : (annotation.bounds.width < 2 && annotation.bounds.height < 2)) {
            store.document.annotations.removeAll { $0.id == draggingID }
            store.selectedID = nil
        } else if creating, let draggingID,
                  store.document.annotations.first(where: { $0.id == draggingID })?.kind == .counter {
            changed = false
        } else {
            changed = changed || creating
        }
        store.endGesture(changed: changed)
        dragStart = nil
        dragLast = nil
        draggingID = nil
        resizeHandle = nil
        resizeOriginAnnotation = nil
        draggingArrowEndpoint = nil
        creating = false
        changed = false
        needsDisplay = true
    }

    override func keyDown(with event: NSEvent) {
        if inlineEditor != nil { return }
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
            dragRect = nil
            needsDisplay = true
        }
    }

    // MARK: - Inline Text Editing (IME-safe via NSTextFieldDelegate)

    private func beginInlineTextEditing(_ annotation: Annotation, isDraft: Bool) {
        closeInlineEditor()
        isDraftInlineText = isDraft
        inlineAnnotationID = annotation.id

        let layout = inlineEditorLayout(for: annotation, text: annotation.text)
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
        inlineEditorContainer = container
        inlineEditor = field
        styleInlineEditor(for: annotation)
        addSubview(container)
        store.isEditingInlineText = true
        window?.makeFirstResponder(field)
        styleInlineEditor(for: annotation)
        if !annotation.text.isEmpty {
            field.currentEditor()?.selectAll(nil)
        }
        needsDisplay = true
    }

    private func styleInlineEditor(for annotation: Annotation) {
        guard let container = inlineEditorContainer, let field = inlineEditor else { return }
        let targetFont = NSFont.systemFont(ofSize: annotation.textSize * store.zoom, weight: .semibold)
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
            container.layer?.borderWidth = 1.5
            container.layer?.borderColor = NSColor.controlAccentColor.cgColor
        } else {
            targetTextColor = color
            targetAlignment = .left
            container.layer?.backgroundColor = (lum > 0.60
                ? NSColor.black.withAlphaComponent(0.72)
                : NSColor.white.withAlphaComponent(0.90)).cgColor
            container.layer?.borderWidth = 1.5
            container.layer?.borderColor = NSColor.controlAccentColor.cgColor
        }

        let liveText = field.currentEditor()?.string ?? field.stringValue
        let layout = inlineEditorLayout(for: annotation, text: liveText)
        container.frame = layout.containerFrame
        field.frame = layout.fieldFrame
        container.layer?.cornerRadius = annotation.textBackground != nil
            ? min(10.0 * store.zoom, layout.containerFrame.height * 0.38)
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

    private func inlineEditorLayout(for annotation: Annotation, text: String) -> (containerFrame: NSRect, fieldFrame: NSRect) {
        let displayText = text.isEmpty ? "输入文字…" : text
        let zoom = max(0.25, store.zoom)
        let font = NSFont.systemFont(ofSize: annotation.textSize * zoom, weight: .semibold)
        let padX: CGFloat = annotation.textBackground != nil
            ? max(8, annotation.textPillPadding.width * zoom)
            : 6
        let padY: CGFloat = annotation.textBackground != nil
            ? max(4, annotation.textPillPadding.height * zoom)
            : 4
        let originView = viewPoint(annotation.bounds.origin)
        let maxFieldW = max(120, bounds.width - originView.x - padX * 2 - 12)
        let measured = (displayText as NSString).boundingRect(
            with: NSSize(width: maxFieldW, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        )
        let fieldW = max(92, ceil(measured.width) + 20)
        let fieldH = max(ceil(annotation.textSize * zoom * 1.4), ceil(measured.height) + 6)
        let containerW = fieldW + padX * 2
        let containerH = fieldH + padY * 2
        var containerFrame = NSRect(
            x: originView.x - padX,
            y: originView.y - containerH + padY,
            width: containerW,
            height: containerH
        )
        if containerFrame.maxX > bounds.width - 4 {
            containerFrame.origin.x = max(4, bounds.width - 4 - containerFrame.width)
        }
        if containerFrame.minX < 4 {
            containerFrame.origin.x = 4
        }
        if containerFrame.minY < 4 {
            containerFrame.origin.y = 4
        }
        if containerFrame.maxY > bounds.height - 4 {
            containerFrame.origin.y = max(4, bounds.height - 4 - containerFrame.height)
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
        guard let container = inlineEditorContainer,
              let field = inlineEditor,
              let id = inlineAnnotationID,
              let annotation = store.document.annotations.first(where: { $0.id == id }) else { return }
        let liveText = field.currentEditor()?.string ?? field.stringValue
        let layout = inlineEditorLayout(for: annotation, text: liveText)
        container.frame = layout.containerFrame
        field.frame = layout.fieldFrame
        if annotation.textBackground != nil {
            container.layer?.cornerRadius = min(10.0 * store.zoom, layout.containerFrame.height * 0.38)
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            let flags = NSApp.currentEvent?.modifierFlags ?? []
            if flags.contains(.shift) || flags.contains(.option) {
                textView.insertNewlineIgnoringFieldEditor(nil)
                return true
            }
            commitInlineTextEditing()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            cancelInlineTextEditing()
            return true
        }
        return false
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard !isClosingInlineEditor else { return }
        commitInlineTextEditing()
    }

    func commitInlineTextEditing() {
        guard !isClosingInlineEditor, let field = inlineEditor, let id = inlineAnnotationID else { return }
        isClosingInlineEditor = true
        let value = field.currentEditor()?.string ?? field.stringValue
        let wasDraft = isDraftInlineText
        closeInlineEditor()
        if wasDraft {
            store.commitDraftTextAnnotation(id: id, text: value)
        } else {
            store.updateText(id: id, text: value)
        }
        isClosingInlineEditor = false
    }

    func cancelInlineTextEditing() {
        guard !isClosingInlineEditor else { return }
        isClosingInlineEditor = true
        let id = inlineAnnotationID
        let wasDraft = isDraftInlineText
        closeInlineEditor()
        if wasDraft, let id {
            store.discardDraftTextAnnotation(id: id)
        }
        isClosingInlineEditor = false
    }

    private func closeInlineEditor() {
        inlineEditor?.delegate = nil
        inlineEditor?.removeFromSuperview()
        inlineEditorContainer?.removeFromSuperview()
        inlineEditorContainer = nil
        inlineEditor = nil
        inlineAnnotationID = nil
        isDraftInlineText = false
        store?.isEditingInlineText = false
        window?.makeFirstResponder(self)
        needsDisplay = true
    }

    private func drawResizeHandles() {
        guard let selected = store.document.annotations.first(where: { $0.id == store.selectedID }) else { return }
        NSColor.controlAccentColor.setFill()
        if selected.kind == .arrow {
            let endpoints = [viewPoint(selected.start), viewPoint(selected.end)]
            for pt in endpoints {
                let rect = NSRect(x: pt.x - 5, y: pt.y - 5, width: 10, height: 10)
                let path = NSBezierPath(ovalIn: rect)
                path.fill()
                NSColor.white.setStroke()
                path.lineWidth = 1.5
                path.stroke()
            }
            return
        }
        for point in handleLocations(for: selected).values {
            let rect = NSRect(x: point.x - 4, y: point.y - 4, width: 8, height: 8)
            let path = NSBezierPath(rect: rect)
            path.fill()
            NSColor.white.setStroke()
            path.lineWidth = 1
            path.stroke()
        }
    }

    private func arrowEndpointHandle(at point: NSPoint, for annotation: Annotation) -> Bool? {
        let startPt = viewPoint(annotation.start)
        let endPt = viewPoint(annotation.end)
        if hypot(endPt.x - point.x, endPt.y - point.y) <= 12 { return false }
        if hypot(startPt.x - point.x, startPt.y - point.y) <= 12 { return true }
        return nil
    }

    private func resizeHandle(at point: NSPoint, for annotation: Annotation) -> ResizeHandle? {
        handleLocations(for: annotation).first(where: {
            hypot($0.value.x - point.x, $0.value.y - point.y) <= 12
        })?.key
    }

    private func handleLocations(for annotation: Annotation) -> [ResizeHandle: NSPoint] {
        let rect = viewRect(annotation.visualBounds)
        let midX = rect.midX
        let midY = rect.midY
        return [
            .northWest: NSPoint(x: rect.minX, y: rect.maxY),
            .north: NSPoint(x: midX, y: rect.maxY),
            .northEast: NSPoint(x: rect.maxX, y: rect.maxY),
            .east: NSPoint(x: rect.maxX, y: midY),
            .southEast: NSPoint(x: rect.maxX, y: rect.minY),
            .south: NSPoint(x: midX, y: rect.minY),
            .southWest: NSPoint(x: rect.minX, y: rect.minY),
            .west: NSPoint(x: rect.minX, y: midY)
        ]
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

    private func normalizedRect(from start: CGPoint, to end: CGPoint, square: Bool) -> CGRect {
        var width = abs(end.x - start.x)
        var height = abs(end.y - start.y)
        if square { width = max(width, height); height = width }
        return CGRect(
            x: end.x >= start.x ? start.x : start.x - width,
            y: end.y >= start.y ? start.y : start.y - height,
            width: width,
            height: height
        )
    }
}
