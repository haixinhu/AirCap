import AnnotationEditorKit
import AppKit

@MainActor
final class InlineTextSession: NSObject, NSTextFieldDelegate {
    private weak var hostView: NSView?
    private let storeProvider: () -> EditorStore?
    private let docToView: (CGPoint) -> NSPoint
    private let containerBounds: () -> NSRect
    private let zoomProvider: () -> Double
    private let onNeedsDisplay: () -> Void

    private var container: NSView?
    private var field: NSTextField?
    private(set) var activeAnnotationID: UUID?
    private var isDraft = false
    private var isClosing = false

    var isActive: Bool { field != nil }

    init(
        hostView: NSView,
        storeProvider: @escaping () -> EditorStore?,
        docToView: @escaping (CGPoint) -> NSPoint,
        containerBounds: @escaping () -> NSRect,
        zoomProvider: @escaping () -> Double,
        onNeedsDisplay: @escaping () -> Void
    ) {
        self.hostView = hostView
        self.storeProvider = storeProvider
        self.docToView = docToView
        self.containerBounds = containerBounds
        self.zoomProvider = zoomProvider
        self.onNeedsDisplay = onNeedsDisplay
        super.init()
    }

    func begin(_ annotation: Annotation, isDraft: Bool) {
        close()
        guard let hostView, let store = storeProvider() else { return }
        self.isDraft = isDraft
        activeAnnotationID = annotation.id

        let layout = computeLayout(for: annotation, text: annotation.text)
        let containerView = NSView(frame: layout.containerFrame)
        containerView.wantsLayer = true

        let textField = NSTextField(frame: layout.fieldFrame)
        textField.delegate = self
        textField.stringValue = annotation.text
        textField.placeholderString = "输入文字…"
        textField.isBordered = false
        textField.isBezeled = false
        textField.focusRingType = .none
        textField.drawsBackground = false
        textField.backgroundColor = .clear
        textField.lineBreakMode = .byWordWrapping
        textField.usesSingleLineMode = false
        textField.cell?.wraps = true
        textField.cell?.isScrollable = false
        textField.isEditable = true
        textField.isSelectable = true
        containerView.addSubview(textField)

        container = containerView
        field = textField
        styleEditor(for: annotation)
        hostView.addSubview(containerView)
        store.isEditingInlineText = true
        hostView.window?.makeFirstResponder(textField)
        styleEditor(for: annotation)
        if !annotation.text.isEmpty {
            textField.currentEditor()?.selectAll(nil)
        }
        onNeedsDisplay()
    }

    func setTextForVerification(_ text: String) {
        if let fieldEditor = field?.currentEditor() {
            fieldEditor.string = text
        } else {
            field?.stringValue = text
        }
    }

    func syncLifecycle() {
        guard let activeAnnotationID, let store = storeProvider() else { return }
        let exists = store.document.annotations.contains { $0.id == activeAnnotationID && $0.kind == .text }
        if !exists || store.isBackdropPanelActive || store.tool == .crop || store.selectedID != activeAnnotationID {
            commit()
            return
        }
        if let annotation = store.document.annotations.first(where: { $0.id == activeAnnotationID }) {
            styleEditor(for: annotation)
        }
    }

    func commit() {
        guard !isClosing, let field, let id = activeAnnotationID else { return }
        isClosing = true
        let value = field.currentEditor()?.string ?? field.stringValue
        let wasDraft = isDraft
        let store = storeProvider()
        close()
        if wasDraft {
            store?.commitDraftTextAnnotation(id: id, text: value)
        } else {
            store?.updateText(id: id, text: value)
        }
        isClosing = false
    }

    func cancel() {
        guard !isClosing else { return }
        isClosing = true
        let id = activeAnnotationID
        let wasDraft = isDraft
        let store = storeProvider()
        close()
        if wasDraft, let id {
            store?.discardDraftTextAnnotation(id: id)
        }
        isClosing = false
    }

    func close() {
        field?.delegate = nil
        field?.removeFromSuperview()
        container?.removeFromSuperview()
        container = nil
        field = nil
        activeAnnotationID = nil
        isDraft = false
        storeProvider()?.isEditingInlineText = false
        if let hostView {
            hostView.window?.makeFirstResponder(hostView)
        }
        onNeedsDisplay()
    }

    private func styleEditor(for annotation: Annotation) {
        guard let container, let field else { return }
        let zoom = max(0.25, zoomProvider())
        let targetFont = NSFont.systemFont(ofSize: annotation.textSize * zoom, weight: .semibold)
        let color = NSColor(
            srgbRed: annotation.color.red,
            green: annotation.color.green,
            blue: annotation.color.blue,
            alpha: annotation.color.alpha
        )
        let prefersDark = AnnotationRenderer.prefersDarkForeground(on: annotation.color)
        let targetTextColor: NSColor
        let targetAlignment: NSTextAlignment
        if annotation.textBackground != nil {
            container.layer?.backgroundColor = color.withAlphaComponent(0.94).cgColor
            let ink = prefersDark ? AnnotationRenderer.darkInkColor : AnnotationRenderer.lightInkColor
            targetTextColor = NSColor(srgbRed: ink.red, green: ink.green, blue: ink.blue, alpha: ink.alpha)
            targetAlignment = .center
        } else {
            targetTextColor = color
            targetAlignment = .left
            let backdropLum = AnnotationRenderer.relativeLuminance(of: annotation.color)
            container.layer?.backgroundColor = (backdropLum > 0.35
                ? NSColor.black.withAlphaComponent(0.72)
                : NSColor.white.withAlphaComponent(0.90)).cgColor
        }
        container.layer?.borderWidth = 1.5
        container.layer?.borderColor = NSColor.controlAccentColor.cgColor

        let liveText = field.currentEditor()?.string ?? field.stringValue
        let layout = computeLayout(for: annotation, text: liveText)
        container.frame = layout.containerFrame
        field.frame = layout.fieldFrame
        container.layer?.cornerRadius = annotation.textBackground != nil
            ? min(10.0 * zoom, layout.containerFrame.height * 0.38)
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

    private func computeLayout(
        for annotation: Annotation,
        text: String
    ) -> (containerFrame: NSRect, fieldFrame: NSRect) {
        let displayText = text.isEmpty ? "输入文字…" : text
        let zoom = max(0.25, zoomProvider())
        let bounds = containerBounds()
        let font = NSFont.systemFont(ofSize: annotation.textSize * zoom, weight: .semibold)
        let padX: CGFloat = annotation.textBackground != nil
            ? max(8, annotation.textPillPadding.width * zoom)
            : 6
        let padY: CGFloat = annotation.textBackground != nil
            ? max(4, annotation.textPillPadding.height * zoom)
            : 4
        let originView = docToView(annotation.bounds.origin)
        let maxFieldW = max(120, bounds.maxX - originView.x - padX * 2 - 12)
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
        if containerFrame.maxX > bounds.maxX - 4 {
            containerFrame.origin.x = max(bounds.minX + 4, bounds.maxX - 4 - containerFrame.width)
        }
        if containerFrame.minX < bounds.minX + 4 {
            containerFrame.origin.x = bounds.minX + 4
        }
        if containerFrame.minY < bounds.minY + 4 {
            containerFrame.origin.y = bounds.minY + 4
        }
        if containerFrame.maxY > bounds.maxY - 4 {
            containerFrame.origin.y = max(bounds.minY + 4, bounds.maxY - 4 - containerFrame.height)
        }
        let fieldFrame = NSRect(
            x: padX,
            y: padY,
            width: max(24, containerFrame.width - padX * 2),
            height: max(18, containerFrame.height - padY * 2)
        )
        return (containerFrame, fieldFrame)
    }

    // MARK: - NSTextFieldDelegate

    func controlTextDidChange(_ obj: Notification) {
        guard let container,
              let field,
              let id = activeAnnotationID,
              let annotation = storeProvider()?.document.annotations.first(where: { $0.id == id }) else { return }
        let liveText = field.currentEditor()?.string ?? field.stringValue
        let layout = computeLayout(for: annotation, text: liveText)
        container.frame = layout.containerFrame
        field.frame = layout.fieldFrame
        if annotation.textBackground != nil {
            let zoom = max(0.25, zoomProvider())
            container.layer?.cornerRadius = min(10.0 * zoom, layout.containerFrame.height * 0.38)
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            let flags = NSApp.currentEvent?.modifierFlags ?? []
            if flags.contains(.shift) || flags.contains(.option) {
                textView.insertNewlineIgnoringFieldEditor(nil)
                return true
            }
            commit()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            cancel()
            return true
        }
        return false
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard !isClosing else { return }
        commit()
    }
}
