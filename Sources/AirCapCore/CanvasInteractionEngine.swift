import AnnotationEditorKit
import AppKit

private func canvasControlPoint(of annotation: Annotation) -> CGPoint? {
    if case .arrow(let controlPoint, _) = annotation.payload { return controlPoint }
    return nil
}

private func canvasPoints(of annotation: Annotation) -> [CGPoint] {
    switch annotation.payload {
    case .freehand(let points, _, _), .highlighter(let points, _, _): points
    default: []
    }
}

private func canvasSetPoints(_ points: [CGPoint], on annotation: inout Annotation) {
    switch annotation.payload {
    case .freehand(_, let style, let extraStrokes):
        annotation.payload = .freehand(points: points, style: style, extraStrokes: extraStrokes)
    case .highlighter(_, let style, let highlightRects):
        annotation.payload = .highlighter(points: points, style: style, highlightRects: highlightRects)
    default: break
    }
}

private func canvasFreehandStyle(of annotation: Annotation) -> FreehandStrokeStyle {
    switch annotation.payload {
    case .freehand(_, let style, _), .highlighter(_, let style, _): style
    default: .smooth
    }
}

private func canvasSetFreehandStyle(_ style: FreehandStrokeStyle, on annotation: inout Annotation) {
    switch annotation.payload {
    case .freehand(let points, _, let extraStrokes):
        annotation.payload = .freehand(points: points, style: style, extraStrokes: extraStrokes)
    case .highlighter(let points, _, let highlightRects):
        annotation.payload = .highlighter(points: points, style: style, highlightRects: highlightRects)
    default: break
    }
}

private func canvasSetExtraStrokes(_ extraStrokes: [[CGPoint]], on annotation: inout Annotation) {
    if case .freehand(let points, let style, _) = annotation.payload {
        annotation.payload = .freehand(points: points, style: style, extraStrokes: extraStrokes)
    }
}

private func canvasHighlightRects(of annotation: Annotation) -> [CGRect] {
    if case .highlighter(_, _, let highlightRects) = annotation.payload { return highlightRects }
    return []
}

private func canvasSetHighlightRects(_ highlightRects: [CGRect], on annotation: inout Annotation) {
    if case .highlighter(let points, let style, _) = annotation.payload {
        annotation.payload = .highlighter(points: points, style: style, highlightRects: highlightRects)
    }
}

private func canvasTextSize(of annotation: Annotation) -> Double {
    if case .text(_, let size, _, _) = annotation.payload { return size }
    return 24
}

@MainActor
final class CanvasInteractionEngine {
    private enum ArrowHandle { case start, end, midpoint }
    private enum CropDragMode { case none, create(CGPoint), move(CGPoint, CGRect), resize(ResizeHandle, CGPoint, CGRect) }

    private let supportsCropAndEffects: Bool
    private let docToView: (CGPoint) -> NSPoint
    private let docRectToView: (CGRect) -> NSRect
    private let zoomProvider: () -> Double
    private let onCanvasNeedsDisplay: (() -> Void)?

    var dwellDelay: Duration = .milliseconds(450)
    private var dragStart, dragLast: CGPoint?
    private(set) var draggingID: UUID?
    private var activeResizeHandle: ResizeHandle?
    private var resizeOriginAnnotation: Annotation?
    private var dragOriginAnnotation: Annotation?
    private var draggingArrowHandle: ArrowHandle?
    private var arrowWasSnappedStraight = false
    private var cropDragMode: CropDragMode = .none
    private(set) var creating = false
    private var changed = false
    var dragRect: CGRect?
    private(set) var activeSnapGuides: [SnapGuideLine] = []
    private var lastSnappedX: Double?
    private var lastSnappedY: Double?
    private var lastDragTimestamp: ContinuousClock.Instant?
    private var smoothedDragSpeed: Double = 0
    private var dwellTask: Task<Void, Never>?
    private var dwellAnchorViewPoint: NSPoint?
    private var smartShapeSnapped = false
    private var preSnapDocument: AnnotationDocument?
    private var rawHighlighterPoints: [CGPoint] = []

    init(
        supportsCropAndEffects: Bool,
        docToView: @escaping (CGPoint) -> NSPoint,
        docRectToView: @escaping (CGRect) -> NSRect,
        zoomProvider: @escaping () -> Double,
        onCanvasNeedsDisplay: (() -> Void)? = nil
    ) {
        self.supportsCropAndEffects = supportsCropAndEffects
        self.docToView = docToView; self.docRectToView = docRectToView; self.zoomProvider = zoomProvider
        self.onCanvasNeedsDisplay = onCanvasNeedsDisplay
    }

    func reset(clearFreehandMemory: Bool = false) {
        dwellTask?.cancel(); dwellTask = nil
        dwellAnchorViewPoint = nil; smartShapeSnapped = false; preSnapDocument = nil
        if clearFreehandMemory { rawHighlighterPoints = [] }
        dragStart = nil; dragLast = nil; draggingID = nil; activeResizeHandle = nil
        rawHighlighterPoints = []
        resizeOriginAnnotation = nil; dragOriginAnnotation = nil; draggingArrowHandle = nil
        arrowWasSnappedStraight = false; cropDragMode = .none
        creating = false; changed = false; dragRect = nil
        activeSnapGuides = []; lastSnappedX = nil; lastSnappedY = nil
        lastDragTimestamp = nil; smoothedDragSpeed = 0
    }

    private func selectOrOptionClone(_ hit: Annotation, optionClone: Bool, in store: EditorStore) {
        if hit.isPositionLocked {
            store.selectAnnotation(id: hit.id)
            draggingID = nil
            dragOriginAnnotation = nil
            return
        }
        if optionClone {
            let nextNum: Int? = if case .counter = hit.payload { store.document.nextCounterNumber() } else { nil }
            let clone = hit.duplicated(counterNumber: nextNum)
            store.document.annotations.append(clone)
            store.selectAnnotation(id: clone.id)
            if clone.kind == .counter {
                store.pendingNextCounterValue = min(99, store.document.nextCounterNumber())
            }
            draggingID = clone.id
            dragOriginAnnotation = clone
            changed = true
            changed = true
        } else {
            store.selectAnnotation(id: hit.id)
            draggingID = hit.id
            dragOriginAnnotation = hit
        }
    }

    func begin(at point: CGPoint, in store: EditorStore, optionClone: Bool = false, onStartDraftText: (Annotation) -> Void) {
        guard !store.isBackdropPanelActive else { return }
        store.beginGesture(); changed = false; dragStart = point; dragLast = point
        lastDragTimestamp = .now; smoothedDragSpeed = 0

        if store.inspectorState.tool != .crop, let sel = store.document.annotations.first(where: { $0.id == store.inspectorState.selectedID }) {
            let vpt = docToView(point)
            if sel.kind == .arrow, let handle = arrowHandle(at: vpt, for: sel) {
                draggingArrowHandle = handle
                arrowWasSnappedStraight = (canvasControlPoint(of: sel) == nil)
                draggingID = sel.id
                return
            }
            if sel.kind != .arrow, let handle = resizeHandle(at: vpt, for: sel) {
                activeResizeHandle = handle; resizeOriginAnnotation = sel; draggingID = sel.id; return
            }
        }

        if store.inspectorState.tool == .select {
            if let hit = store.document.hitTestAnnotation(at: point) {
                selectOrOptionClone(hit, optionClone: optionClone, in: store)
                return
            }
            store.selectAnnotation(id: nil); draggingID = nil; return
        }
        if store.inspectorState.tool == .text {
            if let hit = store.document.hitTestForegroundAnnotation(at: point) {
                selectOrOptionClone(hit, optionClone: optionClone, in: store)
                return
            }
            store.endGesture(changed: false)
            draggingID = nil; onStartDraftText(store.beginDraftTextAnnotation(at: point)); return
        }

        switch store.inspectorState.tool {
        case .select, .text: break
        case .counter:
            if let hit = store.document.hitTestForegroundAnnotation(at: point) {
                selectOrOptionClone(hit, optionClone: optionClone, in: store)
                return
            }
            store.endGesture(changed: false)
            draggingID = store.addCounter(at: point).id; creating = true
            store.beginInteractiveDrag()
        case .crop:
            if supportsCropAndEffects {
                if let existing = store.inspectorState.pendingCrop {
                    if let h = cropHandle(at: docToView(point), for: existing) {
                        cropDragMode = .resize(h, point, existing)
                        dragRect = existing
                        return
                    }
                    if existing.contains(point) {
                        cropDragMode = .move(point, existing)
                        dragRect = existing
                        return
                    }
                }
                cropDragMode = .create(point)
                dragRect = CGRect(origin: point, size: .zero)
            }
        case .freehand:
            if let hit = store.document.hitTestForegroundAnnotation(at: point) {
                selectOrOptionClone(hit, optionClone: optionClone, in: store)
                return
            }
            store.clearSelectionAndRestorePresets()
            let ann = Annotation(kind: .freehand, start: point, end: point, color: store.rgbaColor(), lineWidth: store.inspectorState.lineWidth, points: [point], freehandStyle: .smooth)
            store.document.annotations.append(ann); store.inspectorState.selectedID = ann.id; draggingID = ann.id; creating = true
            dwellTask?.cancel(); dwellTask = nil
            dwellAnchorViewPoint = docToView(point)
            smartShapeSnapped = false
            preSnapDocument = nil
        case .highlighter:
            if let hit = store.document.hitTestForegroundAnnotation(at: point) {
                selectOrOptionClone(hit, optionClone: optionClone, in: store)
                return
            }
            store.clearSelectionAndRestorePresets()
            rawHighlighterPoints = [point]
            let resolved = HighlighterTextSnapper.resolveStroke(
                start: point,
                current: point,
                rawPoints: rawHighlighterPoints,
                textLines: store.detectedTextLines,
                fallbackLineWidth: store.inspectorState.lineWidth,
                lockStraight: false,
                forceFreehand: optionClone
            )
            let ann = Annotation(
                kind: .highlighter,
                start: resolved.start,
                end: resolved.end,
                color: store.rgbaColor(),
                lineWidth: resolved.lineWidth,
                points: resolved.points,
                freehandStyle: resolved.style,
                highlightRects: resolved.highlightRects
            )
            store.document.annotations.append(ann)
            store.inspectorState.selectedID = ann.id
            draggingID = ann.id
            creating = true
            dwellTask?.cancel()
            dwellTask = nil
            smartShapeSnapped = false
            preSnapDocument = nil
        case .arrow, .rectangle, .ellipse:
            if let hit = store.document.hitTestForegroundAnnotation(at: point) {
                selectOrOptionClone(hit, optionClone: optionClone, in: store)
                return
            }
            store.clearSelectionAndRestorePresets()
            let kind: AnnotationKind = switch store.inspectorState.tool {
            case .arrow: .arrow
            case .rectangle: .rectangle
            default: .ellipse
            }
            let ann = Annotation(
                kind: kind,
                start: point,
                end: point,
                color: store.rgbaColor(),
                lineWidth: store.inspectorState.lineWidth,
                dimOpacity: store.inspectorState.spotlightDimOpacity,
                magnification: store.inspectorState.magnification,
                effectShape: nil,
                isFilled: kind.supportsFill ? store.inspectorState.shapeFillEnabled : false,
                arrowStyle: .tapered
            )
            store.document.annotations.append(ann)
            store.inspectorState.selectedID = ann.id
            draggingID = ann.id
            creating = true
        case .blur, .magnifier, .spotlight:
            guard supportsCropAndEffects || (store.inspectorState.tool != .magnifier && store.inspectorState.tool != .spotlight) else { break }
            let kind: AnnotationKind = switch store.inspectorState.tool {
            case .blur: .blur; case .magnifier: .magnifier; default: .spotlight
            }
            if let hit = store.document.hitTestAnnotation(at: point, matching: kind) {
                selectOrOptionClone(hit, optionClone: optionClone, in: store)
                return
            }
            let shape: EffectShape? = kind == .magnifier ? store.inspectorState.magnifierShape : (kind == .spotlight ? store.inspectorState.spotlightShape : nil)
            let ann = Annotation(kind: kind, start: point, end: point, color: store.rgbaColor(), lineWidth: store.inspectorState.lineWidth, dimOpacity: store.inspectorState.spotlightDimOpacity, magnification: store.inspectorState.magnification, effectShape: shape, blurStyle: kind == .blur ? store.inspectorState.blurStyle : .cleanMatte)
            store.document.annotations.append(ann); store.inspectorState.selectedID = ann.id; draggingID = ann.id; creating = true
        }
    }

    func update(to point: CGPoint, square: Bool, fromCenter: Bool = false, bypassSnap: Bool = false, in store: EditorStore) {
        defer { dragLast = point }
        if supportsCropAndEffects, store.inspectorState.tool == .crop {
            let inset = store.document.backdrop?.padding ?? 0
            let imageBounds = CGRect(origin: CGPoint(x: inset, y: inset), size: store.document.baseCanvasSize)
            switch cropDragMode {
            case .create(let start):
                let clamped = normalizedRect(from: start, to: point, square: square).intersection(imageBounds)
                dragRect = clamped.isNull ? nil : clamped
            case .move(let start, let orig):
                let dx = point.x - start.x
                let dy = point.y - start.y
                let maxX = max(imageBounds.minX, imageBounds.maxX - orig.width)
                let maxY = max(imageBounds.minY, imageBounds.maxY - orig.height)
                let nx = min(maxX, max(imageBounds.minX, orig.minX + dx))
                let ny = min(maxY, max(imageBounds.minY, orig.minY + dy))
                dragRect = CGRect(x: nx, y: ny, width: orig.width, height: orig.height)
            case .resize(let handle, let start, let orig):
                let dx = point.x - start.x
                let dy = point.y - start.y
                var minX = orig.minX, maxX = orig.maxX, minY = orig.minY, maxY = orig.maxY
                let minSize: CGFloat = min(16.0, min(imageBounds.width, imageBounds.height))
                if handle == .northWest || handle == .west || handle == .southWest { minX = min(maxX - minSize, max(imageBounds.minX, orig.minX + dx)) }
                if handle == .northEast || handle == .east || handle == .southEast { maxX = max(minX + minSize, min(imageBounds.maxX, orig.maxX + dx)) }
                if handle == .northWest || handle == .north || handle == .northEast { minY = min(maxY - minSize, max(imageBounds.minY, orig.minY + dy)) }
                if handle == .southWest || handle == .south || handle == .southEast { maxY = max(minY + minSize, min(imageBounds.maxY, orig.maxY + dy)) }
                if square {
                    let w = maxX - minX, h = maxY - minY
                    let side = min(max(w, h), min(imageBounds.width, imageBounds.height))
                    if handle == .northWest || handle == .west || handle == .southWest { minX = max(imageBounds.minX, maxX - side) } else { maxX = min(imageBounds.maxX, minX + side) }
                    if handle == .northWest || handle == .north || handle == .northEast { minY = max(imageBounds.minY, maxY - side) } else { maxY = min(imageBounds.maxY, minY + side) }
                }
                dragRect = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
            case .none:
                if let dragStart {
                    let clamped = normalizedRect(from: dragStart, to: point, square: square).intersection(imageBounds)
                    dragRect = clamped.isNull ? nil : clamped
                }
            }
            return
        }
        if let arrowHandle = draggingArrowHandle, let draggingID, let i = store.document.annotations.firstIndex(where: { $0.id == draggingID }) {
            let current = store.document.annotations[i]
            switch arrowHandle {
            case .start:
                store.document.annotations[i] = AnnotationResizeGeometry.moveArrowEndpoint(current, isStart: true, to: point)
            case .end:
                store.document.annotations[i] = AnnotationResizeGeometry.moveArrowEndpoint(current, isStart: false, to: point)
            case .midpoint:
                let threshold = bypassSnap ? 0.0 : (6.0 / max(0.25, zoomProvider()))
                let result = AnnotationResizeGeometry.moveArrowMidpoint(current, to: point, snapThreshold: threshold)
                store.document.annotations[i] = result.annotation
                if result.snappedStraight && !arrowWasSnappedStraight {
                    HapticFeedback.alignment()
                }
                arrowWasSnappedStraight = result.snappedStraight
            }
            changed = true; return
        }
        if let h = activeResizeHandle, let origin = resizeOriginAnnotation, let draggingID, let i = store.document.annotations.firstIndex(where: { $0.id == draggingID }) {
            let resized = AnnotationResizeGeometry.resizeFromVisualPoint(origin, handle: h, to: point)
            store.document.annotations[i] = resized
            if resized.kind == .text, abs(store.inspectorState.textSize - canvasTextSize(of: resized)) > 0.001 {
                store.inspectorState.textSize = canvasTextSize(of: resized)
            } else if resized.kind == .counter {
                let d = max(24, min(64, resized.bounds.width))
                if abs(store.inspectorState.counterDiameter - d) > 0.001 { store.inspectorState.counterDiameter = d }
            }
            changed = true; return
        }
        guard let draggingID, let i = store.document.annotations.firstIndex(where: { $0.id == draggingID }) else { return }

        if creating, store.inspectorState.tool == .counter, let dragStart {
            let dist = hypot(point.x - dragStart.x, point.y - dragStart.y)
            if dist > 8.0 {
                let r = max(12.0, min(48.0, dist))
                store.document.annotations[i].start = CGPoint(x: dragStart.x - r, y: dragStart.y - r)
                store.document.annotations[i].end = CGPoint(x: dragStart.x + r, y: dragStart.y + r)
                let nextDiam = max(24.0, min(64.0, r * 2.0))
                if abs(store.inspectorState.counterDiameter - nextDiam) > 0.001 { store.inspectorState.counterDiameter = nextDiam }
            }
            return
        }
        if creating, store.inspectorState.tool == .highlighter, let dragStart {
            if let prev = rawHighlighterPoints.last {
                if hypot(point.x - prev.x, point.y - prev.y) >= 2.0 {
                    rawHighlighterPoints.append(point)
                }
            } else {
                rawHighlighterPoints = [dragStart, point]
            }
            let resolved = HighlighterTextSnapper.resolveStroke(
                start: dragStart,
                current: point,
                rawPoints: rawHighlighterPoints,
                textLines: store.detectedTextLines,
                fallbackLineWidth: store.inspectorState.lineWidth,
                lockStraight: square,
                forceFreehand: fromCenter
            )
            canvasSetPoints(resolved.points, on: &store.document.annotations[i])
            store.document.annotations[i].start = resolved.start
            store.document.annotations[i].end = resolved.end
            store.document.annotations[i].lineWidth = resolved.lineWidth
            canvasSetFreehandStyle(resolved.style, on: &store.document.annotations[i])
            canvasSetHighlightRects(resolved.highlightRects, on: &store.document.annotations[i])
            changed = true
            return
        }
        if creating, store.inspectorState.tool == .freehand {
            if smartShapeSnapped { return }
            let last = canvasPoints(of: store.document.annotations[i]).last
            let threshold = max(1.0, 1.5 / max(0.25, zoomProvider()))
            if last == nil || hypot(point.x - last!.x, point.y - last!.y) >= threshold {
                var points = canvasPoints(of: store.document.annotations[i])
                points.append(point)
                canvasSetPoints(points, on: &store.document.annotations[i])
                store.document.annotations[i].end = point
                changed = true
            }
            let vpt = docToView(point)
            if dwellAnchorViewPoint == nil || hypot(vpt.x - dwellAnchorViewPoint!.x, vpt.y - dwellAnchorViewPoint!.y) >= 4.0 {
                dwellAnchorViewPoint = vpt
                scheduleDwellRecognition(annotationID: draggingID, in: store)
            }
            return
        }
        if creating, let dragStart {
            var startPt = dragStart
            var end = point
            if square && store.inspectorState.tool != .arrow {
                let side = max(abs(point.x - dragStart.x), abs(point.y - dragStart.y))
                end = CGPoint(x: dragStart.x + (point.x >= dragStart.x ? side : -side), y: dragStart.y + (point.y >= dragStart.y ? side : -side))
            }
            if fromCenter && (store.inspectorState.tool == .rectangle || store.inspectorState.tool == .ellipse) {
                startPt = CGPoint(x: dragStart.x - (end.x - dragStart.x), y: dragStart.y - (end.y - dragStart.y))
            }
            store.document.annotations[i].start = startPt
            store.document.annotations[i].end = end
        } else if let origin = dragOriginAnnotation, let dragStart {
            var moved = origin
            moved.translate(by: CGVector(dx: point.x - dragStart.x, dy: point.y - dragStart.y))
            if let prevPt = dragLast, let prevTime = lastDragTimestamp {
                let now = ContinuousClock.now
                let comps = prevTime.duration(to: now).components
                let dt = Double(comps.seconds) + Double(comps.attoseconds) / 1e18
                if dt >= 0.004 {
                    let distViewPts = hypot(point.x - prevPt.x, point.y - prevPt.y) * max(0.25, zoomProvider())
                    let instantSpeed = distViewPts / dt
                    if dt > 0.12 {
                        smoothedDragSpeed = min(smoothedDragSpeed, instantSpeed)
                    } else {
                        smoothedDragSpeed = smoothedDragSpeed * 0.45 + instantSpeed * 0.55
                    }
                    lastDragTimestamp = now
                }
            }
            let snapSuppressed = bypassSnap || CanvasSnapGeometry.shouldSuppressSnap(speedPointsPerSecond: smoothedDragSpeed)
            if !snapSuppressed {
                let inset = store.document.backdrop?.padding ?? 0
                let contentRect = CGRect(origin: CGPoint(x: inset, y: inset), size: store.document.baseCanvasSize)
                let otherBounds = store.document.annotations.compactMap { $0.id == draggingID ? nil : $0.visualBounds }
                let threshold = 6.0 / max(0.25, zoomProvider())
                let snap = CanvasSnapGeometry.snapTranslation(for: moved.visualBounds, contentRect: contentRect, otherBounds: otherBounds, threshold: threshold, maxSiblingCandidates: 2)
                moved.translate(by: snap.delta)
                activeSnapGuides = snap.guides
                let snapX = snap.guides.first(where: { $0.axis == .vertical })?.position
                let snapY = snap.guides.first(where: { $0.axis == .horizontal })?.position
                if (snapX != nil && snapX != lastSnappedX) || (snapY != nil && snapY != lastSnappedY) {
                    HapticFeedback.alignment()
                }
                lastSnappedX = snapX
                lastSnappedY = snapY
            } else {
                activeSnapGuides = []
                lastSnappedX = nil
                lastSnappedY = nil
            }
            store.document.annotations[i] = moved
        } else if let dragLast {
            store.document.annotations[i].translate(by: CGVector(dx: point.x - dragLast.x, dy: point.y - dragLast.y))
        }
        changed = true
    }

    func finish(in store: EditorStore, isInlineTextActive: Bool) {
        if isInlineTextActive && draggingID == nil && !creating { return }
        dwellTask?.cancel(); dwellTask = nil
        if supportsCropAndEffects, store.inspectorState.tool == .crop {
            store.inspectorState.pendingCrop = dragRect.flatMap { ($0.width > 1 && $0.height > 1) ? $0 : nil }
            dragRect = nil
            cropDragMode = .none
        }
        if creating, let draggingID, let ann = store.document.annotations.first(where: { $0.id == draggingID }) {
            let tooSmall: Bool
            if ann.kind == .arrow {
                tooSmall = hypot(ann.end.x - ann.start.x, ann.end.y - ann.start.y) < 4.0
            } else if ann.kind == .counter {
                tooSmall = false
            } else if ann.kind == .magnifier {
                tooSmall = ann.bounds.width < 16 || ann.bounds.height < 16
            } else {
                tooSmall = ann.bounds.width < 2 && ann.bounds.height < 2
            }
            if tooSmall {
                store.document.annotations.removeAll { $0.id == draggingID }
                store.deselectAfterCancelledDraft()
            } else if ann.kind == .counter {
                changed = false
            } else if ann.kind == .highlighter, !canvasHighlightRects(of: ann).isEmpty {
                let targetR = Int((ann.color.red * 255.0).rounded())
                let targetG = Int((ann.color.green * 255.0).rounded())
                let targetB = Int((ann.color.blue * 255.0).rounded())
                let matchingIndices = store.document.annotations.indices.filter { idx in
                    let existing = store.document.annotations[idx]
                    guard existing.id != ann.id,
                          existing.kind == .highlighter,
                          !canvasHighlightRects(of: existing).isEmpty else {
                        return false
                    }
                    let er = Int((existing.color.red * 255.0).rounded())
                    let eg = Int((existing.color.green * 255.0).rounded())
                    let eb = Int((existing.color.blue * 255.0).rounded())
                    return er == targetR && eg == targetG && eb == targetB
                        && HighlighterTextSnapper.highlightRectsOverlapOrTouch(canvasHighlightRects(of: existing), canvasHighlightRects(of: ann))
                }
                if let primaryIdx = matchingIndices.first {
                    let previousRects = canvasHighlightRects(of: store.document.annotations[primaryIdx])
                    var combinedRects = previousRects + canvasHighlightRects(of: ann)
                    var idsToRemove: Set<UUID> = [ann.id]
                    for extraIdx in matchingIndices.dropFirst() {
                        combinedRects.append(contentsOf: canvasHighlightRects(of: store.document.annotations[extraIdx]))
                        idsToRemove.insert(store.document.annotations[extraIdx].id)
                    }
                    let mergedRects = HighlighterTextSnapper.mergeHighlightRects(combinedRects)
                    if let unionRect = mergedRects.dropFirst().reduce(mergedRects.first, { acc, r in acc?.union(r) }) {
                        canvasSetHighlightRects(mergedRects, on: &store.document.annotations[primaryIdx])
                        store.document.annotations[primaryIdx].start = CGPoint(x: unionRect.minX, y: unionRect.midY)
                        store.document.annotations[primaryIdx].end = CGPoint(x: unionRect.maxX, y: unionRect.midY)
                        canvasSetPoints([
                            CGPoint(x: unionRect.minX, y: unionRect.midY),
                            CGPoint(x: unionRect.maxX, y: unionRect.midY)
                        ], on: &store.document.annotations[primaryIdx])
                    }
                    store.document.annotations.removeAll { idsToRemove.contains($0.id) }
                    store.clearSelectionAndRestorePresets()
                    changed = mergedRects != previousRects || matchingIndices.count > 1
                } else {
                    changed = true
                    store.clearSelectionAndRestorePresets()
                }
            } else {
                changed = true
                if (ann.kind == .freehand || ann.kind == .highlighter) && !smartShapeSnapped {
                    store.clearSelectionAndRestorePresets()
                }
            }
        }
        rawHighlighterPoints = []
        store.endGesture(changed: changed, intermediateUndoSnapshot: preSnapDocument)
        reset()
    }

    func handleDoubleClick(at point: CGPoint, in store: EditorStore) -> Bool {
        guard store.inspectorState.tool != .crop,
              let sel = store.document.annotations.first(where: { $0.id == store.inspectorState.selectedID }),
              sel.kind == .arrow,
              canvasControlPoint(of: sel) != nil,
              arrowHandle(at: docToView(point), for: sel) == .midpoint else {
            return false
        }
        store.straightenArrow(id: sel.id)
        HapticFeedback.alignment()
        return true
    }

    private func scheduleDwellRecognition(annotationID: UUID, in store: EditorStore) {
        dwellTask?.cancel()
        let delay = dwellDelay
        dwellTask = Task { @MainActor [weak self, weak store] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, let store else { return }
            self.attemptSmartShapeSnap(annotationID: annotationID, in: store)
        }
    }

    private func attemptSmartShapeSnap(annotationID: UUID, in store: EditorStore) {
        guard creating, draggingID == annotationID, !smartShapeSnapped,
              let idx = store.document.annotations.firstIndex(where: { $0.id == annotationID }) else { return }
        let current = store.document.annotations[idx]
        guard current.kind == .freehand else { return }

        guard let result = FreehandShapeRecognizer.recognize(points: canvasPoints(of: current)) else {
            return
        }

        preSnapDocument = store.document
        var snapped = current
        switch result.shape {
        case .line(let s, let e):
            snapped.kind = .freehand
            canvasSetFreehandStyle(.crispPolyline, on: &snapped)
            snapped.start = s
            snapped.end = e
            canvasSetPoints([s, e], on: &snapped)
            canvasSetExtraStrokes([], on: &snapped)
        }

        store.document.annotations[idx] = snapped
        smartShapeSnapped = true
        changed = true
        HapticFeedback.alignment()
        store.bumpRevision()
        onCanvasNeedsDisplay?()
    }

    func drawHandles(for store: EditorStore) {
        if !activeSnapGuides.isEmpty {
            NSGraphicsContext.saveGraphicsState()
            for guide in activeSnapGuides {
                let p = NSBezierPath()
                switch guide.axis {
                case .vertical:
                    p.move(to: docToView(CGPoint(x: guide.position, y: guide.start)))
                    p.line(to: docToView(CGPoint(x: guide.position, y: guide.end)))
                case .horizontal:
                    p.move(to: docToView(CGPoint(x: guide.start, y: guide.position)))
                    p.line(to: docToView(CGPoint(x: guide.end, y: guide.position)))
                }
                p.lineWidth = 1.0
                if !guide.isCanvasCenter {
                    p.setLineDash([4, 3], count: 2, phase: 0)
                }
                NSColor.controlAccentColor.withAlphaComponent(guide.isCanvasCenter ? 0.85 : 0.65).setStroke()
                p.stroke()
            }
            NSGraphicsContext.restoreGraphicsState()
        }
        if creating || activeResizeHandle != nil || draggingArrowHandle != nil || draggingID != nil { return }
        guard let sel = store.document.annotations.first(where: { $0.id == store.inspectorState.selectedID }) else { return }
        if sel.kind == .arrow {
            let s = docToView(sel.start)
            let e = docToView(sel.end)
            let controlPoint = canvasControlPoint(of: sel)
            if hypot(e.x - s.x, e.y - s.y) >= 24 || controlPoint != nil {
                let mid = docToView(ArrowGeometry.curveMidpoint(start: sel.start, controlPoint: controlPoint, end: sel.end))
                let mp = NSBezierPath(ovalIn: NSRect(x: mid.x - 4.25, y: mid.y - 4.25, width: 8.5, height: 8.5))
                NSGraphicsContext.saveGraphicsState()
                let shadow = NSShadow()
                shadow.shadowColor = NSColor.black.withAlphaComponent(0.18)
                shadow.shadowBlurRadius = 2.0
                shadow.shadowOffset = NSSize(width: 0, height: -0.75)
                shadow.set()
                NSColor(srgbRed: 0.976, green: 0.145, blue: 0.380, alpha: 1.0).setFill()
                mp.fill()
                NSGraphicsContext.restoreGraphicsState()
                NSColor.white.setStroke()
                mp.lineWidth = 1.5
                mp.stroke()
            }
            for pt in [s, e] {
                let p = NSBezierPath(ovalIn: NSRect(x: pt.x - 4.0, y: pt.y - 4.0, width: 8.0, height: 8.0))
                NSGraphicsContext.saveGraphicsState()
                let shadow = NSShadow()
                shadow.shadowColor = NSColor.black.withAlphaComponent(0.18)
                shadow.shadowBlurRadius = 2.0
                shadow.shadowOffset = NSSize(width: 0, height: -0.75)
                shadow.set()
                NSColor.white.setFill()
                p.fill()
                NSGraphicsContext.restoreGraphicsState()
                NSColor.controlAccentColor.setStroke()
                p.lineWidth = 1.5
                p.stroke()
            }
            return
        }
        // Single-owner unified pixel-aligned bounding wireframe for all non-arrow annotations.
        let rawFrame = docRectToView(sel.visualBounds)
        let frameRect = NSRect(
            x: floor(rawFrame.minX) + 0.5,
            y: floor(rawFrame.minY) + 0.5,
            width: max(1, floor(rawFrame.maxX) - floor(rawFrame.minX)),
            height: max(1, floor(rawFrame.maxY) - floor(rawFrame.minY))
        )
        let wireframe = NSBezierPath(rect: frameRect)
        wireframe.lineWidth = 1.0
        NSColor.controlAccentColor.withAlphaComponent(0.52).setStroke()
        wireframe.stroke()
        for (handle, pt) in visibleHandles(for: sel) {
            let isSquareScaleHandle = sel.kind == .text && handle == .southEast
            let size: CGFloat = 7.5
            let half = size * 0.5
            let p: NSBezierPath = isSquareScaleHandle
                ? NSBezierPath(roundedRect: NSRect(x: pt.x - half, y: pt.y - half, width: size, height: size), xRadius: 1.8, yRadius: 1.8)
                : NSBezierPath(ovalIn: NSRect(x: pt.x - half, y: pt.y - half, width: size, height: size))
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.18)
            shadow.shadowBlurRadius = 2.0
            shadow.shadowOffset = NSSize(width: 0, height: -0.75)
            shadow.set()
            NSColor.white.setFill()
            p.fill()
            NSGraphicsContext.restoreGraphicsState()
            NSColor.controlAccentColor.setStroke()
            p.lineWidth = 1.5
            p.stroke()
        }
    }

    private static func isUnifiedBoxShape(_ kind: AnnotationKind) -> Bool {
        switch kind {
        case .rectangle, .ellipse, .blur, .magnifier, .spotlight, .freehand, .counter:
            return true
        case .arrow, .text, .highlighter:
            return false
        }
    }

    func hasSelectedHandle(at viewPoint: NSPoint, for annotation: Annotation) -> Bool {
        if annotation.kind == .arrow {
            return arrowHandle(at: viewPoint, for: annotation) != nil
        }
        return resizeHandle(at: viewPoint, for: annotation) != nil
    }

    func cropHandle(at pt: NSPoint, for cropRect: CGRect) -> ResizeHandle? {
        let r = docRectToView(cropRect)
        let corners: [(ResizeHandle, NSPoint)] = [
            (.northWest, .init(x: r.minX, y: r.maxY)),
            (.northEast, .init(x: r.maxX, y: r.maxY)),
            (.southEast, .init(x: r.maxX, y: r.minY)),
            (.southWest, .init(x: r.minX, y: r.minY))
        ]
        if let hit = corners
            .map({ ($0.0, hypot($0.1.x - pt.x, $0.1.y - pt.y)) })
            .filter({ $0.1 <= 12.0 })
            .min(by: { $0.1 < $1.1 }) {
            return hit.0
        }
        let edgeTol: CGFloat = 6.0
        let cornerPad: CGFloat = 12.0
        if r.width >= cornerPad * 2 {
            if abs(pt.y - r.maxY) <= edgeTol && pt.x >= r.minX + cornerPad && pt.x <= r.maxX - cornerPad { return .north }
            if abs(pt.y - r.minY) <= edgeTol && pt.x >= r.minX + cornerPad && pt.x <= r.maxX - cornerPad { return .south }
        }
        if r.height >= cornerPad * 2 {
            if abs(pt.x - r.minX) <= edgeTol && pt.y >= r.minY + cornerPad && pt.y <= r.maxY - cornerPad { return .west }
            if abs(pt.x - r.maxX) <= edgeTol && pt.y >= r.minY + cornerPad && pt.y <= r.maxY - cornerPad { return .east }
        }
        return nil
    }

    func cropCursor(at pt: NSPoint, for cropRect: CGRect?) -> NSCursor {
        guard let cropRect else { return .crosshair }
        if let handle = cropHandle(at: pt, for: cropRect) {
            return Self.cursor(for: handle)
        }
        return docRectToView(cropRect).contains(pt) ? .openHand : .crosshair
    }

    private static func cursor(for handle: ResizeHandle) -> NSCursor {
        switch handle {
        case .northWest: NSCursor.frameResize(position: .topLeft, directions: .all)
        case .north: NSCursor.frameResize(position: .top, directions: .all)
        case .northEast: NSCursor.frameResize(position: .topRight, directions: .all)
        case .east: NSCursor.frameResize(position: .right, directions: .all)
        case .southEast: NSCursor.frameResize(position: .bottomRight, directions: .all)
        case .south: NSCursor.frameResize(position: .bottom, directions: .all)
        case .southWest: NSCursor.frameResize(position: .bottomLeft, directions: .all)
        case .west: NSCursor.frameResize(position: .left, directions: .all)
        }
    }

    func cursorForSelectedHandle(at viewPoint: NSPoint, for annotation: Annotation) -> NSCursor? {
        if annotation.kind == .arrow {
            return arrowHandle(at: viewPoint, for: annotation) != nil ? .pointingHand : nil
        }
        guard let handle = resizeHandle(at: viewPoint, for: annotation) else {
            return nil
        }
        return Self.cursor(for: handle)
    }

    func visibleHandles(for annotation: Annotation) -> [ResizeHandle: NSPoint] {
        if annotation.kind == .highlighter {
            return [:]
        }
        let r = docRectToView(annotation.visualBounds)
        if annotation.kind == .text {
            return [
                .west: .init(x: r.minX, y: r.midY),
                .east: .init(x: r.maxX, y: r.midY),
                .southEast: .init(x: r.maxX, y: r.minY)
            ]
        }
        if Self.isUnifiedBoxShape(annotation.kind) {
            return [
                .northWest: .init(x: r.minX, y: r.maxY),
                .northEast: .init(x: r.maxX, y: r.maxY),
                .southEast: .init(x: r.maxX, y: r.minY),
                .southWest: .init(x: r.minX, y: r.minY)
            ]
        }
        return [:]
    }

    func handleLocations(for annotation: Annotation) -> [ResizeHandle: NSPoint] {
        if annotation.kind == .highlighter {
            return [:]
        }
        let r = docRectToView(annotation.visualBounds)
        if annotation.kind == .freehand {
            return [
                .northWest: .init(x: r.minX, y: r.maxY),
                .northEast: .init(x: r.maxX, y: r.maxY),
                .southEast: .init(x: r.maxX, y: r.minY),
                .southWest: .init(x: r.minX, y: r.minY)
            ]
        }
        if annotation.kind == .text {
            return [
                .west: .init(x: r.minX, y: r.midY),
                .east: .init(x: r.maxX, y: r.midY),
                .southEast: .init(x: r.maxX, y: r.minY)
            ]
        }
        if annotation.kind == .rectangle && r.width >= 44 && r.height >= 44 {
            return [
                .northWest: .init(x: r.minX, y: r.maxY), .north: .init(x: r.midX, y: r.maxY), .northEast: .init(x: r.maxX, y: r.maxY),
                .east: .init(x: r.maxX, y: r.midY), .southEast: .init(x: r.maxX, y: r.minY), .south: .init(x: r.midX, y: r.minY),
                .southWest: .init(x: r.minX, y: r.minY), .west: .init(x: r.minX, y: r.midY)
            ]
        }
        return [
            .northWest: .init(x: r.minX, y: r.maxY),
            .northEast: .init(x: r.maxX, y: r.maxY),
            .southEast: .init(x: r.maxX, y: r.minY),
            .southWest: .init(x: r.minX, y: r.minY)
        ]
    }

    private func arrowHandle(at pt: NSPoint, for ann: Annotation) -> ArrowHandle? {
        let s = docToView(ann.start), e = docToView(ann.end)
        if hypot(e.x - pt.x, e.y - pt.y) <= 12 { return .end }
        if hypot(s.x - pt.x, s.y - pt.y) <= 12 { return .start }
        let controlPoint = canvasControlPoint(of: ann)
        if hypot(e.x - s.x, e.y - s.y) >= 24 || controlPoint != nil {
            let mid = docToView(ArrowGeometry.curveMidpoint(start: ann.start, controlPoint: controlPoint, end: ann.end))
            if hypot(mid.x - pt.x, mid.y - pt.y) <= 12 { return .midpoint }
        }
        return nil
    }

    private func resizeHandle(at pt: NSPoint, for ann: Annotation) -> ResizeHandle? {
        let visible = visibleHandles(for: ann)
        if let closest = visible
            .map({ (handle: $0.key, dist: hypot($0.value.x - pt.x, $0.value.y - pt.y)) })
            .filter({ $0.dist <= 12 })
            .min(by: { $0.dist < $1.dist }) {
            return closest.handle
        }
        // Unified 4-edge direct dragging across all 2D box-bounded annotations.
        if Self.isUnifiedBoxShape(ann.kind) {
            let r = docRectToView(ann.visualBounds)
            let edgeTol: CGFloat = 6.0
            let cornerPad: CGFloat = 12.0
            if r.width >= cornerPad * 2 {
                if abs(pt.y - r.maxY) <= edgeTol && pt.x >= r.minX + cornerPad && pt.x <= r.maxX - cornerPad {
                    return .north
                }
                if abs(pt.y - r.minY) <= edgeTol && pt.x >= r.minX + cornerPad && pt.x <= r.maxX - cornerPad {
                    return .south
                }
            }
            if r.height >= cornerPad * 2 {
                if abs(pt.x - r.minX) <= edgeTol && pt.y >= r.minY + cornerPad && pt.y <= r.maxY - cornerPad {
                    return .west
                }
                if abs(pt.x - r.maxX) <= edgeTol && pt.y >= r.minY + cornerPad && pt.y <= r.maxY - cornerPad {
                    return .east
                }
            }
        }
        return nil
    }

    private func normalizedRect(from start: CGPoint, to end: CGPoint, square: Bool) -> CGRect {
        var w = abs(end.x - start.x), h = abs(end.y - start.y)
        if square { w = max(w, h); h = w }
        return CGRect(x: end.x >= start.x ? start.x : start.x - w, y: end.y >= start.y ? start.y : start.y - h, width: w, height: h)
    }
}
