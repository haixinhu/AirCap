import AnnotationEditorKit
import AppKit
import CoreGraphics
import Foundation

/// Explicit verification/automation surface for driving `EditorCanvasView`
/// from out-of-target release verification harnesses (`AirCapVerify`) without
/// polluting `EditorCanvasView` with CLI flags, global static references, or
/// ad-hoc verification hooks.
@MainActor
public struct EditorCanvasVerificationDriver {
    public let canvas: EditorCanvasView

    public init(canvas: EditorCanvasView) {
        self.canvas = canvas
    }

    public static func locateCanvas(in windows: [NSWindow]) -> EditorCanvasView? {
        func search(in view: NSView) -> EditorCanvasView? {
            if let canvas = view as? EditorCanvasView {
                return canvas
            }
            if let scroll = view as? NSScrollView,
               let doc = scroll.documentView,
               let found = search(in: doc) {
                return found
            }
            for subview in view.subviews {
                if let found = search(in: subview) {
                    return found
                }
            }
            return nil
        }
        for window in windows {
            if let content = window.contentView, let found = search(in: content) {
                return found
            }
        }
        return nil
    }

    public func attach(store: EditorStore) {
        canvas.store = store
        canvas.syncLayerMode()
        canvas.syncEDRDisplayState()
    }

    public func refreshEDR() {
        canvas.syncEDRDisplayState()
        canvas.invalidateCanvas()
    }

    public func click(at point: CGPoint) {
        runStroke(from: point, to: nil)
    }

    public func drag(from start: CGPoint, to end: CGPoint) {
        runStroke(from: start, to: end)
    }

    public func resizeSelectedSouthEast(to point: CGPoint) {
        guard let store = canvas.store,
              let selected = store.document.annotations.first(where: { $0.id == store.inspectorState.selectedID }) else {
            return
        }
        runStroke(from: CGPoint(x: selected.visualBounds.maxX, y: selected.visualBounds.maxY), to: point)
    }

    public func editInlineText(id: UUID, text: String) {
        guard let store = canvas.store,
              let annotation = store.document.annotations.first(where: { $0.id == id && $0.kind == .text }) else {
            return
        }
        canvas.annotationController.textSession.begin(annotation, isDraft: false)
        canvas.annotationController.textSession.replaceText(text)
        canvas.annotationController.textSession.commit()
    }

    public func inputDraftText(
        at point: CGPoint,
        text: String,
        styleMutation: (() -> Void)? = nil,
        commitViaStore: Bool = false,
        cancel: Bool = false
    ) {
        guard let store = canvas.store else { return }
        let ctrl = canvas.annotationController
        store.selectTool(.text)
        ctrl.interactionEngine.begin(at: point, in: store) { [weak ctrl] in
            ctrl?.textSession.begin($0, isDraft: true)
        }
        ctrl.textSession.replaceText(text)
        styleMutation?()
        canvas.syncInlineEditorLifecycle()
        if cancel {
            ctrl.textSession.cancel()
        } else if commitViaStore {
            store.commitPendingInlineTextIfNeeded()
        } else {
            ctrl.textSession.commit()
        }
    }

    private func runStroke(from start: CGPoint, to end: CGPoint?) {
        guard let store = canvas.store else { return }
        let ctrl = canvas.annotationController
        ctrl.interactionEngine.begin(at: start, in: store) { [weak ctrl] in
            ctrl?.textSession.begin($0, isDraft: true)
        }
        if let end {
            ctrl.interactionEngine.update(to: end, square: false, in: store)
        }
        ctrl.interactionEngine.finish(in: store, isInlineTextActive: ctrl.isInlineTextActive)
        canvas.needsDisplay = true
    }
}
