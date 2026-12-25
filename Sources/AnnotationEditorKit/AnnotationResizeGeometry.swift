import CoreGraphics
import Foundation

public enum ResizeHandle: String, Sendable, CaseIterable {
    case northWest, north, northEast, east, southEast, south, southWest, west
}

public enum AnnotationResizeGeometry {
    public static func moveArrowEndpoint(_ annotation: Annotation, isStart: Bool, to point: CGPoint) -> Annotation {
        var updated = annotation
        let oldStart = annotation.start
        let oldEnd = annotation.end
        if isStart { updated.start = point } else { updated.end = point }

        if let cp = annotation.controlPoint {
            let vx = oldEnd.x - oldStart.x
            let vy = oldEnd.y - oldStart.y
            let oldLenSq = vx * vx + vy * vy
            let nvx = updated.end.x - updated.start.x
            let nvy = updated.end.y - updated.start.y
            let newLenSq = nvx * nvx + nvy * nvy
            if oldLenSq > 1.0 && newLenSq > 1.0 {
                let dx = cp.x - oldStart.x
                let dy = cp.y - oldStart.y
                let alpha = (dx * vx + dy * vy) / oldLenSq
                let beta = (dx * (-vy) + dy * vx) / oldLenSq
                updated.controlPoint = CGPoint(
                    x: updated.start.x + alpha * nvx + beta * (-nvy),
                    y: updated.start.y + alpha * nvy + beta * nvx
                )
            } else {
                updated.controlPoint = nil
            }
        }
        return updated
    }

    public static func moveArrowMidpoint(
        _ annotation: Annotation,
        to midpoint: CGPoint,
        snapThreshold: Double = 6.0
    ) -> (annotation: Annotation, snappedStraight: Bool) {
        var updated = annotation
        let dx = annotation.end.x - annotation.start.x
        let dy = annotation.end.y - annotation.start.y
        let len = hypot(dx, dy)
        if snapThreshold > 0 && len > 1.0 {
            let perp = abs((midpoint.x - annotation.start.x) * dy - (midpoint.y - annotation.start.y) * dx) / len
            let t = ((midpoint.x - annotation.start.x) * dx + (midpoint.y - annotation.start.y) * dy) / (len * len)
            if perp <= snapThreshold && t >= -0.25 && t <= 1.25 {
                updated.controlPoint = nil
                return (updated, true)
            }
        }
        updated.controlPoint = ArrowGeometry.controlPoint(forMidpoint: midpoint, start: annotation.start, end: annotation.end)
        return (updated, false)
    }

    public static func resizeFromVisualPoint(_ annotation: Annotation, handle: ResizeHandle, to visualPoint: CGPoint) -> Annotation {
        let pad = annotation.textPillPadding
        guard pad.width > 0 || pad.height > 0 else { return resize(annotation, handle: handle, to: visualPoint) }
        var adjusted = visualPoint
        if [.northWest, .southWest, .west].contains(handle) { adjusted.x += pad.width }
        if [.northEast, .east, .southEast].contains(handle) { adjusted.x -= pad.width }
        if [.northWest, .north, .northEast].contains(handle) { adjusted.y += pad.height }
        if [.southWest, .south, .southEast].contains(handle) { adjusted.y -= pad.height }
        return resize(annotation, handle: handle, to: adjusted)
    }

    public static func resize(_ annotation: Annotation, handle: ResizeHandle, to point: CGPoint) -> Annotation {
        var updated = annotation
        let orig = annotation.bounds
        var rect = orig
        let movesWest = [.northWest, .southWest, .west].contains(handle)
        let movesEast = [.northEast, .east, .southEast].contains(handle)
        let movesNorth = [.northWest, .north, .northEast].contains(handle)
        let movesSouth = [.southEast, .south, .southWest].contains(handle)

        if movesWest {
            rect.origin.x = point.x
            rect.size.width = orig.maxX - point.x
        } else if movesEast {
            rect.size.width = point.x - orig.minX
        }
        if movesNorth {
            rect.origin.y = point.y
            rect.size.height = orig.maxY - point.y
        } else if movesSouth {
            rect.size.height = point.y - orig.minY
        }

        let isTextWidthOnly = annotation.kind == .text && (handle == .west || handle == .east)
        if isTextWidthOnly {
            let minWidth = max(4.0, min(orig.width, max(36.0, annotation.textSize * 1.5)))
            if rect.size.width < minWidth {
                if movesWest { rect.origin.x = orig.maxX - minWidth }
                rect.size.width = minWidth
            }
            rect.origin.y = orig.origin.y
            if abs(rect.size.width - orig.width) > 1e-6 {
                rect.size.height = AnnotationRenderer.wrappedTextHeight(
                    text: annotation.text,
                    textSize: annotation.textSize,
                    constrainedWidth: rect.size.width
                )
            } else {
                rect.size.height = orig.height
            }
            updated.start = rect.origin
            updated.end = CGPoint(x: rect.maxX, y: rect.maxY)
            updated.textSize = annotation.textSize
            return updated
        }

        if annotation.kind == .counter {
            let isEdgeOnly = (movesWest || movesEast) != (movesNorth || movesSouth)
            let rawSide = isEdgeOnly ? ((movesWest || movesEast) ? rect.width : rect.height) : max(rect.width, rect.height)
            let side = max(24.0, rawSide)
            rect.origin.x = movesWest ? orig.maxX - side : (movesEast ? orig.minX : orig.midX - side / 2)
            rect.origin.y = movesNorth ? orig.maxY - side : (movesSouth ? orig.minY : orig.midY - side / 2)
            rect.size = CGSize(width: side, height: side)
        } else if annotation.kind == .magnifier {
            let minSide = 32.0
            if rect.size.width < minSide {
                if movesWest { rect.origin.x = orig.maxX - minSide }
                rect.size.width = minSide
            }
            if rect.size.height < minSide {
                if movesNorth { rect.origin.y = orig.maxY - minSide }
                rect.size.height = minSide
            }
        } else if annotation.kind == .arrow {
            let minW = (movesWest || movesEast) ? 4.0 : min(4.0, orig.width)
            let minH = (movesNorth || movesSouth) ? 4.0 : min(4.0, orig.height)
            if rect.size.width < minW {
                if movesWest { rect.origin.x = orig.maxX - minW }
                rect.size.width = minW
            }
            if rect.size.height < minH {
                if movesNorth { rect.origin.y = orig.maxY - minH }
                rect.size.height = minH
            }
        } else if annotation.kind == .freehand || annotation.kind == .highlighter {
            let minW = (movesWest || movesEast || orig.width > 1e-3) ? 4.0 : 0.0
            let minH = (movesNorth || movesSouth || orig.height > 1e-3) ? 4.0 : 0.0
            if rect.size.width < minW {
                if movesWest { rect.origin.x = orig.maxX - minW }
                rect.size.width = minW
            }
            if rect.size.height < minH {
                if movesNorth { rect.origin.y = orig.maxY - minH }
                rect.size.height = minH
            }
        } else {
            if rect.size.width < 4 {
                if movesWest { rect.origin.x = orig.maxX - 4 }
                rect.size.width = 4
            }
            if rect.size.height < 4 {
                if movesNorth { rect.origin.y = orig.maxY - 4 }
                rect.size.height = 4
            }
        }

        if annotation.kind == .arrow {
            if let cp = annotation.controlPoint {
                let xs = orig.width > 1e-6 ? rect.size.width / orig.width : 1.0
                let ys = orig.height > 1e-6 ? rect.size.height / orig.height : 1.0
                let map: (CGPoint) -> CGPoint = { pt in
                    CGPoint(
                        x: rect.origin.x + (pt.x - orig.minX) * xs,
                        y: rect.origin.y + (pt.y - orig.minY) * ys
                    )
                }
                updated.start = map(annotation.start)
                updated.end = map(annotation.end)
                updated.controlPoint = map(cp)
            } else {
                let startLeft = annotation.start.x <= annotation.end.x
                let startTop = annotation.start.y <= annotation.end.y
                updated.start = CGPoint(x: startLeft ? rect.minX : rect.maxX, y: startTop ? rect.minY : rect.maxY)
                updated.end = CGPoint(x: startLeft ? rect.maxX : rect.minX, y: startTop ? rect.maxY : rect.minY)
            }
        } else if annotation.kind == .freehand && annotation.freehandStyle == .crispPolyline && annotation.points.count == 2 && (orig.width <= 1e-3 || orig.height <= 1e-3) {
            let mapEndpoint: (CGPoint) -> CGPoint = { pt in
                let x: CGFloat
                if orig.width > 1e-3 {
                    x = rect.minX + (pt.x - orig.minX) * (rect.width / orig.width)
                } else if movesWest {
                    x = rect.minX
                } else if movesEast {
                    x = rect.maxX
                } else {
                    x = orig.minX
                }
                let y: CGFloat
                if orig.height > 1e-3 {
                    y = rect.minY + (pt.y - orig.minY) * (rect.height / orig.height)
                } else if movesNorth {
                    y = rect.minY
                } else if movesSouth {
                    y = rect.maxY
                } else {
                    y = orig.minY
                }
                return CGPoint(x: x, y: y)
            }
            let p0 = mapEndpoint(annotation.points[0])
            let p1 = mapEndpoint(annotation.points[1])
            updated.start = p0
            updated.end = p1
            updated.points = [p0, p1]
        } else {
            updated.start = rect.origin
            updated.end = CGPoint(x: rect.maxX, y: rect.maxY)
        }

        if annotation.kind == .text {
            updated.textSize = min(144, max(8, annotation.textSize * rect.height / max(orig.height, 1)))
        } else if (annotation.kind == .freehand || annotation.kind == .highlighter)
                    && !(annotation.kind == .freehand && annotation.freehandStyle == .crispPolyline && annotation.points.count == 2 && (orig.width <= 1e-3 || orig.height <= 1e-3)) {
            let map: (CGPoint) -> CGPoint = { pt in
                let x = orig.width > 1e-3
                    ? rect.minX + (pt.x - orig.minX) * (rect.width / orig.width)
                    : rect.midX
                let y = orig.height > 1e-3
                    ? rect.minY + (pt.y - orig.minY) * (rect.height / orig.height)
                    : rect.midY
                return CGPoint(x: x, y: y)
            }
            updated.points = annotation.points.map(map)
            updated.extraStrokes = annotation.extraStrokes.map { $0.map(map) }
            updated.highlightRects = annotation.highlightRects.map { r in
                CGRect(
                    x: orig.width > 1e-3 ? rect.minX + (r.minX - orig.minX) * (rect.width / orig.width) : rect.midX,
                    y: orig.height > 1e-3 ? rect.minY + (r.minY - orig.minY) * (rect.height / orig.height) : rect.midY,
                    width: max(2.0, orig.width > 1e-3 ? r.width * (rect.width / orig.width) : r.width),
                    height: max(2.0, orig.height > 1e-3 ? r.height * (rect.height / orig.height) : r.height)
                )
            }
            if let first = updated.points.first {
                var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
                for p in updated.points.dropFirst() {
                    minX = min(minX, p.x); maxX = max(maxX, p.x)
                    minY = min(minY, p.y); maxY = max(maxY, p.y)
                }
                for stroke in updated.extraStrokes {
                    for p in stroke {
                        minX = min(minX, p.x); maxX = max(maxX, p.x)
                        minY = min(minY, p.y); maxY = max(maxY, p.y)
                    }
                }
                updated.start = CGPoint(x: minX, y: minY)
                updated.end = CGPoint(x: maxX, y: maxY)
            }
        }
        return updated
    }
}
