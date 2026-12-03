import AnnotationEditorKit
import AppKit

@MainActor
final class CanvasInteractionEngine {
    private let supportsCropAndEffects: Bool
    private let docToView: (CGPoint) -> NSPoint
    private let docRectToView: (CGRect) -> NSRect
    private let zoomProvider: () -> Double

    private var dragStart: CGPoint?
    private var dragLast: CGPoint?
    private(set) var draggingID: UUID?
    private var activeResizeHandle: ResizeHandle?
    private var resizeOriginAnnotation: Annotation?
    private var draggingArrowEndpoint: Bool? // true = start, false = end
    private(set) var creating = false
    private var changed = false
    var dragRect: CGRect?

    init(
        supportsCropAndEffects: Bool,
        docToView: @escaping (CGPoint) -> NSPoint,
        docRectToView: @escaping (CGRect) -> NSRect,
        zoomProvider: @escaping () -> Double
    ) {
        self.supportsCropAndEffects = supportsCropAndEffects
        self.docToView = docToView
        self.docRectToView = docRectToView
        self.zoomProvider = zoomProvider
    }

    func reset() {
        dragStart = nil
        dragLast = nil
        draggingID = nil
        activeResizeHandle = nil
        resizeOriginAnnotation = nil
        draggingArrowEndpoint = nil
        creating = false
        changed = false
        dragRect = nil
    }

    func begin(
        at point: CGPoint,
        in store: EditorStore,
        onStartDraftText: (Annotation) -> Void
    ) {
        guard !store.isBackdropPanelActive else { return }
        store.beginGesture()
        changed = false
        dragStart = point
        dragLast = point

        if store.tool != .crop,
           let selected = store.document.annotations.first(where: { $0.id == store.selectedID }) {
            let viewPt = docToView(point)
            if selected.kind == .arrow {
                if let isStart = arrowEndpointHandle(at: viewPt, for: selected) {
                    draggingArrowEndpoint = isStart
                    draggingID = selected.id
                    return
                }
            } else if let handle = resizeHandle(at: viewPt, for: selected) {
                activeResizeHandle = handle
                resizeOriginAnnotation = selected
                draggingID = selected.id
                return
            }
        }

        if store.tool == .select {
            if let hit = store.document.hitTestAnnotation(at: point) {
                store.selectAnnotation(id: hit.id)
                draggingID = hit.id
                return
            }
            store.selectAnnotation(id: nil)
            draggingID = nil
            return
        }

        if store.tool == .text {
            if let existingText = store.document.hitTestAnnotation(at: point, matching: .text) {
                store.selectAnnotation(id: existingText.id)
                draggingID = existingText.id
                return
            }
            store.endGesture(changed: false)
            let draft = store.beginDraftTextAnnotation(at: point)
            draggingID = nil
            onStartDraftText(draft)
            return
        }

        switch store.tool {
        case .select, .text:
            break
        case .counter:
            if let existing = store.document.hitTestAnnotation(at: point, matching: .counter) {
                store.selectAnnotation(id: existing.id)
                draggingID = existing.id
                return
            }
            store.endGesture(changed: false)
            let added = store.addCounter(at: point)
            draggingID = added.id
            creating = true
        case .crop:
            guard supportsCropAndEffects else { break }
            dragRect = CGRect(origin: point, size: .zero)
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
        case .arrow, .rectangle, .ellipse, .blur, .magnifier, .spotlight:
            if !supportsCropAndEffects && (store.tool == .magnifier || store.tool == .spotlight) {
                break
            }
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
        }
    }

    func update(to point: CGPoint, square: Bool, in store: EditorStore) {
        defer { dragLast = point }

        if supportsCropAndEffects, store.tool == .crop, let dragStart {
            let inset = store.document.backdrop?.padding ?? 0
            let imageBounds = CGRect(origin: CGPoint(x: inset, y: inset), size: store.document.baseCanvasSize)
            let raw = normalizedRect(from: dragStart, to: point, square: square)
            let clamped = raw.intersection(imageBounds)
            dragRect = clamped.isNull ? nil : clamped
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
            return
        }

        if let activeResizeHandle, let draggingID,
           let origin = resizeOriginAnnotation,
           let index = store.document.annotations.firstIndex(where: { $0.id == draggingID }) {
            let resized = AnnotationResizeGeometry.resizeFromVisualPoint(
                origin,
                handle: activeResizeHandle,
                to: point
            )
            store.document.annotations[index] = resized
            if resized.kind == .text {
                store.textSize = resized.textSize
            } else if resized.kind == .counter {
                store.counterDiameter = max(24, min(64, resized.bounds.width))
            }
            changed = true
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
            }
            return
        }

        if creating, store.tool == .freehand {
            let last = store.document.annotations[index].points.last
            let threshold = max(1.0, 1.5 / max(0.25, zoomProvider()))
            if last == nil || hypot(point.x - last!.x, point.y - last!.y) >= threshold {
                store.document.annotations[index].points.append(point)
                store.document.annotations[index].end = point
                changed = true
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
    }

    func finish(in store: EditorStore, isInlineTextActive: Bool) {
        if isInlineTextActive && draggingID == nil && !creating {
            return
        }
        if supportsCropAndEffects, store.tool == .crop {
            store.pendingCrop = dragRect
            dragRect = nil
        }
        if creating, let draggingID,
           let annotation = store.document.annotations.first(where: { $0.id == draggingID }),
           annotation.kind != .arrow,
           annotation.kind != .counter,
           (annotation.kind == .magnifier
                ? (annotation.bounds.width < 16 || annotation.bounds.height < 16)
                : (annotation.bounds.width < 2 && annotation.bounds.height < 2)) {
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
        activeResizeHandle = nil
        resizeOriginAnnotation = nil
        draggingArrowEndpoint = nil
        creating = false
        changed = false
    }

    func drawHandles(for store: EditorStore) {
        guard let selected = store.document.annotations.first(where: { $0.id == store.selectedID }) else { return }
        NSColor.controlAccentColor.setFill()
        if selected.kind == .arrow {
            for pt in [docToView(selected.start), docToView(selected.end)] {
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

    func handleLocations(for annotation: Annotation) -> [ResizeHandle: NSPoint] {
        let rect = docRectToView(annotation.visualBounds)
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

    private func arrowEndpointHandle(at point: NSPoint, for annotation: Annotation) -> Bool? {
        let startPt = docToView(annotation.start)
        let endPt = docToView(annotation.end)
        if hypot(endPt.x - point.x, endPt.y - point.y) <= 12 { return false }
        if hypot(startPt.x - point.x, startPt.y - point.y) <= 12 { return true }
        return nil
    }

    private func resizeHandle(at point: NSPoint, for annotation: Annotation) -> ResizeHandle? {
        handleLocations(for: annotation).first(where: {
            hypot($0.value.x - point.x, $0.value.y - point.y) <= 12
        })?.key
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
