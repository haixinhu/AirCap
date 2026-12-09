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

        if annotation.kind == .counter {
            let side = max(24.0, max(rect.width, rect.height))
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
            if annotation.controlPoint != nil {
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
            } else {
                let minW = (movesWest || movesEast) ? 4.0 : min(4.0, orig.width)
                let minH = (movesNorth || movesSouth) ? 4.0 : min(4.0, orig.height)
                if rect.size.width < 0 {
                    if minW > 0 {
                        rect.origin.x = movesWest ? orig.maxX : orig.minX
                        rect.size.width = -minW
                    }
                } else if rect.size.width < minW {
                    if movesWest { rect.origin.x = orig.maxX - minW }
                    rect.size.width = minW
                }
                if rect.size.height < 0 {
                    if minH > 0 {
                        rect.origin.y = movesNorth ? orig.maxY : orig.minY
                        rect.size.height = -minH
                    }
                } else if rect.size.height < minH {
                    if movesNorth { rect.origin.y = orig.maxY - minH }
                    rect.size.height = minH
                }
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
        } else {
            updated.start = rect.origin
            updated.end = CGPoint(x: rect.maxX, y: rect.maxY)
        }

        if annotation.kind == .text {
            updated.textSize = min(144, max(8, annotation.textSize * rect.height / max(orig.height, 1)))
        } else if annotation.kind == .freehand {
            let xs = rect.width / max(orig.width, 1), ys = rect.height / max(orig.height, 1)
            let map: (CGPoint) -> CGPoint = { CGPoint(x: rect.minX + ($0.x - orig.minX) * xs, y: rect.minY + ($0.y - orig.minY) * ys) }
            updated.points = annotation.points.map(map)
            updated.extraStrokes = annotation.extraStrokes.map { $0.map(map) }
        }
        return updated
    }
}
