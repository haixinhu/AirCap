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
    private var lastSelectedRange: NSRange?

    var isActive: Bool { field != nil }
    var hasMarkedText: Bool { (field?.currentEditor() as? NSTextView)?.hasMarkedText() == true }

    init(hostView: NSView, storeProvider: @escaping () -> EditorStore?, docToView: @escaping (CGPoint) -> NSPoint, containerBounds: @escaping () -> NSRect, zoomProvider: @escaping () -> Double, onNeedsDisplay: @escaping () -> Void) {
        self.hostView = hostView; self.storeProvider = storeProvider; self.docToView = docToView
        self.containerBounds = containerBounds; self.zoomProvider = zoomProvider; self.onNeedsDisplay = onNeedsDisplay
        super.init()
    }

    func begin(_ annotation: Annotation, isDraft: Bool) {
        close()
        guard let hostView, let store = storeProvider(),
              case .text(let text, _, _, _) = annotation.payload else { return }
        if !isDraft {
            store.beginExistingTextEdit(id: annotation.id)
        }
        self.isDraft = isDraft
        activeAnnotationID = annotation.id
        lastSelectedRange = nil
        let layout = computeLayout(for: annotation, text: text)
        let containerView = NSView(frame: layout.containerFrame)
        containerView.wantsLayer = true

        let tf = NSTextField(frame: layout.fieldFrame)
        tf.delegate = self
        tf.stringValue = text
        tf.placeholderString = "输入文字…"
        tf.isBordered = false
        tf.isBezeled = false
        tf.focusRingType = .none
        tf.drawsBackground = false
        tf.backgroundColor = .clear
        tf.lineBreakMode = .byWordWrapping
        tf.usesSingleLineMode = false
        tf.cell?.wraps = true
        tf.cell?.isScrollable = false
        tf.isEditable = true
        tf.isSelectable = true
        containerView.addSubview(tf)
        container = containerView
        field = tf
        styleEditor(for: annotation)
        hostView.addSubview(containerView)
        store.overlayState.isEditingInlineText = true
        hostView.window?.makeFirstResponder(tf)
        tf.currentEditor()?.undoManager?.removeAllActions()
        styleEditor(for: annotation)
        if !text.isEmpty {
            tf.currentEditor()?.selectAll(nil)
        }
        onNeedsDisplay()
    }

    func undoTyping() -> Bool {
        guard let um = field?.currentEditor()?.undoManager, um.canUndo else {
            return false
        }
        um.undo()
        return true
    }

    func replaceText(_ text: String) {
        if let ed = field?.currentEditor() { ed.string = text } else { field?.stringValue = text }
    }

    func syncLifecycle() {
        guard let id = activeAnnotationID, let store = storeProvider() else { return }
        guard let ann = store.document.annotations.first(where: { $0.id == id && $0.kind == .text }),
              !store.isBackdropPanelActive, store.inspectorState.tool != .crop, store.inspectorState.selectedID == id else {
            commit()
            return
        }
        styleEditor(for: ann)
        if store.overlayState.isEditingInlineText,
           !store.overlayState.isEditingHexField,
           let win = hostView?.window,
           win.isKeyWindow,
           (win.childWindows?.isEmpty ?? true),
           win.attachedSheet == nil,
           let field,
           win.firstResponder !== field,
           win.firstResponder !== field.currentEditor() {
            let currentRange = (field.currentEditor() as? NSTextView)?.selectedRange() ?? lastSelectedRange
            win.makeFirstResponder(field)
            if let currentRange, let tv = field.currentEditor() as? NSTextView {
                let len = (tv.string as NSString).length
                let loc = min(currentRange.location, len)
                let rLen = min(currentRange.length, len - loc)
                tv.setSelectedRange(NSRange(location: loc, length: rLen))
            }
            lastSelectedRange = nil
        }
    }

    func commit() {
        guard !isClosing, let field, let id = activeAnnotationID else { return }
        isClosing = true
        let value = field.currentEditor()?.string ?? field.stringValue
        let store = storeProvider()
        close()
        store?.commitInlineTextEdit(id: id, text: value)
        isClosing = false
    }

    func cancel() {
        guard !isClosing else { return }
        isClosing = true
        let id = activeAnnotationID
        let store = storeProvider()
        close()
        if let id {
            store?.cancelInlineTextEdit(id: id)
        }
        isClosing = false
    }

    func close() {
        field?.currentEditor()?.undoManager?.removeAllActions()
        field?.delegate = nil
        field?.removeFromSuperview()
        container?.removeFromSuperview()
        container = nil
        field = nil
        activeAnnotationID = nil
        isDraft = false
        lastSelectedRange = nil
        storeProvider()?.overlayState.isEditingInlineText = false
        if let hostView {
            hostView.window?.makeFirstResponder(hostView)
        }
        onNeedsDisplay()
    }

    private func styleEditor(for annotation: Annotation) {
        guard let container, let field,
              case .text(_, let textSize, let textBackground, _) = annotation.payload else { return }
        let zoom = max(0.25, zoomProvider())
        let targetFont = NSFont.systemFont(ofSize: textSize * zoom, weight: .semibold)
        let color = NSColor(srgbRed: annotation.color.red, green: annotation.color.green, blue: annotation.color.blue, alpha: annotation.color.alpha)
        let prefersDark = AnnotationRenderer.prefersDarkBadgeInk(on: annotation.color)
        let targetTextColor: NSColor
        let targetAlignment: NSTextAlignment
        if textBackground != nil {
            container.layer?.backgroundColor = color.withAlphaComponent(0.94).cgColor
            let ink = prefersDark ? AnnotationRenderer.darkInkColor : AnnotationRenderer.lightInkColor
            targetTextColor = NSColor(srgbRed: ink.red, green: ink.green, blue: ink.blue, alpha: ink.alpha)
            targetAlignment = .center
        } else {
            targetTextColor = color
            targetAlignment = .left
            let lum = AnnotationRenderer.relativeLuminance(of: annotation.color)
            container.layer?.backgroundColor = (lum > 0.85
                ? NSColor.black.withAlphaComponent(0.28)
                : NSColor.white.withAlphaComponent(0.16)).cgColor
        }
        container.layer?.borderWidth = 1.5; container.layer?.borderColor = NSColor.controlAccentColor.cgColor

        let liveText = field.currentEditor()?.string ?? field.stringValue
        let layout = computeLayout(for: annotation, text: liveText)
        container.frame = layout.containerFrame; field.frame = layout.fieldFrame
        container.layer?.cornerRadius = textBackground != nil ? min(10.0 * zoom, layout.containerFrame.height * 0.38) : 6.0

        let pStyle = NSMutableParagraphStyle(); pStyle.alignment = targetAlignment
        let placeholderAttr = NSAttributedString(string: "输入文字…", attributes: [.font: targetFont, .foregroundColor: targetTextColor.withAlphaComponent(0.58), .paragraphStyle: pStyle])

        if let tv = field.currentEditor() as? NSTextView {
            tv.font = targetFont; tv.textColor = targetTextColor; tv.insertionPointColor = targetTextColor; tv.alignment = targetAlignment
            tv.typingAttributes[.font] = targetFont; tv.typingAttributes[.foregroundColor] = targetTextColor
            if !tv.hasMarkedText(), let st = tv.textStorage, st.length > 0 {
                let r = NSRange(location: 0, length: st.length)
                st.beginEditing(); st.addAttribute(.font, value: targetFont, range: r); st.addAttribute(.foregroundColor, value: targetTextColor, range: r); st.endEditing()
            }
            if tv.string.isEmpty { field.placeholderAttributedString = placeholderAttr }
        } else {
            field.font = targetFont; field.textColor = targetTextColor; field.alignment = targetAlignment; field.placeholderAttributedString = placeholderAttr
        }
    }

    private func computeLayout(for annotation: Annotation, text: String) -> (containerFrame: NSRect, fieldFrame: NSRect) {
        guard case .text(_, let textSize, let textBackground, _) = annotation.payload else { return (.zero, .zero) }
        let displayText = text.isEmpty ? "输入文字…" : text, zoom = max(0.25, zoomProvider()), bounds = containerBounds()
        let font = NSFont.systemFont(ofSize: textSize * zoom, weight: .semibold)
        let padX: CGFloat = textBackground != nil ? max(6, annotation.textPillPadding.width * zoom) : 4
        let padY: CGFloat = textBackground != nil ? max(3, annotation.textPillPadding.height * zoom) : 2
        let originView = docToView(annotation.bounds.origin)
        let measured = (displayText as NSString).boundingRect(with: NSSize(width: max(120, bounds.maxX - originView.x - padX * 2 - 12), height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font])
        let cw = max(56, ceil(measured.width) + 10) + padX * 2, ch = max(ceil(textSize * zoom * 1.28), ceil(measured.height) + 4) + padY * 2
        var cf = NSRect(x: originView.x - padX, y: originView.y - ch + padY, width: cw, height: ch)
        cf.origin.x = max(bounds.minX + 4, min(bounds.maxX - 4 - cf.width, cf.origin.x))
        cf.origin.y = max(bounds.minY + 4, min(bounds.maxY - 4 - cf.height, cf.origin.y))
        return (cf, NSRect(x: padX, y: padY, width: max(24, cf.width - padX * 2), height: max(18, cf.height - padY * 2)))
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let container, let field, let id = activeAnnotationID, let ann = storeProvider()?.document.annotations.first(where: { $0.id == id }) else { return }
        let layout = computeLayout(for: ann, text: field.currentEditor()?.string ?? field.stringValue)
        container.frame = layout.containerFrame; field.frame = layout.fieldFrame
        if case .text(_, _, let background, _) = ann.payload, background != nil {
            container.layer?.cornerRadius = min(10.0 * max(0.25, zoomProvider()), layout.containerFrame.height * 0.38)
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        if sel == #selector(NSResponder.insertNewline(_:)) {
            let flags = NSApp.currentEvent?.modifierFlags ?? []
            if flags.contains(.shift) || flags.contains(.option) { textView.insertNewlineIgnoringFieldEditor(nil); return true }
            commit(); return true
        }
        if sel == #selector(NSResponder.cancelOperation(_:)) { cancel(); return true }
        return false
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard !isClosing else { return }
        if storeProvider()?.overlayState.isEditingHexField == true {
            if let tv = field?.currentEditor() as? NSTextView {
                lastSelectedRange = tv.selectedRange()
            }
            return
        }
        if let win = hostView?.window, !(win.childWindows?.isEmpty ?? true) || win.attachedSheet != nil {
            if let tv = field?.currentEditor() as? NSTextView {
                lastSelectedRange = tv.selectedRange()
            }
            return
        }
        commit()
    }
}
