import AppKit
import Foundation
import IntelligenceOverlayKit

@MainActor
enum TranslationHoverHelper {
    /// Hit-tests translation blocks, updates the floating inspector panel, and returns whether hover ID changed.
    static func updateHover(
        at localPoint: NSPoint,
        blocks: [TranslatedTextBlock],
        imageRect: NSRect,
        in view: NSView,
        inspector: TranslationInspectorPanelController,
        level: NSWindow.Level,
        currentHoveredID: UUID?
    ) -> (hoveredID: UUID?, changed: Bool) {
        let hit = TranslationOverlayRenderer.hitTestRendered(at: localPoint, blocks: blocks, in: imageRect)
        let nextID = hit?.block.id
        let changed = nextID != currentHoveredID
        if changed {
            view.window?.invalidateCursorRects(for: view)
        }
        if let hit, let window = view.window {
            let blockScreenRect = window.convertToScreen(view.convert(hit.cardRect, to: nil))
            inspector.update(
                block: hit.block,
                anchorScreenRect: blockScreenRect,
                avoidScreenRect: blockScreenRect,
                pointerScreenPoint: NSEvent.mouseLocation,
                level: level
            )
        } else {
            inspector.hide()
        }
        return (nextID, changed)
    }

    @discardableResult
    static func handleClickCopy(
        at localPoint: NSPoint,
        store: EditorStore,
        imageRect: NSRect
    ) -> Bool {
        guard store.isTranslationActive else { return false }
        if !store.translationStore.showingOriginal,
           !store.translationStore.blocks.isEmpty,
           let hit = TranslationOverlayRenderer.hitTest(at: localPoint, blocks: store.translationStore.blocks, in: imageRect) {
            store.translationStore.copyBlock(hit)
        }
        return true
    }
}

enum CanvasNudgeKeyHelper {
    static func nudgeDelta(for keyCode: UInt16, shift: Bool) -> (Double, Double)? {
        let step = shift ? 10.0 : 1.0
        return switch keyCode {
        case 123: (-step, 0)
        case 124: (step, 0)
        case 125: (0, step)
        case 126: (0, -step)
        default: nil
        }
    }
}
