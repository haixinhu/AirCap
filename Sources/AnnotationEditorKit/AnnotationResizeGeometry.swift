import CoreGraphics
import Foundation

public enum ResizeHandle: String, Sendable, CaseIterable {
    case northWest, north, northEast, east, southEast, south, southWest, west
}

public enum AnnotationResizeGeometry {
    public static func moveArrowEndpoint(_ annotation: Annotation, isStart: Bool, to point: CGPoint) -> Annotation {
        var updated = annotation
        if isStart { updated.start = point } else { updated.end = point }
        return updated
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

        if movesWest { rect.origin.x = point.x; rect.size.width = orig.maxX - point.x }
        else if movesEast { rect.size.width = point.x - orig.minX }
        if movesNorth { rect.origin.y = point.y; rect.size.height = orig.maxY - point.y }
        else if movesSouth { rect.size.height = point.y - orig.minY }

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
        } else if annotation.kind != .arrow {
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
            let startLeft = annotation.start.x <= annotation.end.x
            let startTop = annotation.start.y <= annotation.end.y
            updated.start = CGPoint(x: startLeft ? rect.minX : rect.maxX, y: startTop ? rect.minY : rect.maxY)
            updated.end = CGPoint(x: startLeft ? rect.maxX : rect.minX, y: startTop ? rect.maxY : rect.minY)
        } else {
            updated.start = rect.origin
            updated.end = CGPoint(x: rect.maxX, y: rect.maxY)
        }

        if annotation.kind == .text {
            updated.textSize = min(144, max(8, annotation.textSize * rect.height / max(orig.height, 1)))
        } else if annotation.kind == .freehand {
            let xs = rect.width / max(orig.width, 1), ys = rect.height / max(orig.height, 1)
            updated.points = annotation.points.map { CGPoint(x: rect.minX + ($0.x - orig.minX) * xs, y: rect.minY + ($0.y - orig.minY) * ys) }
        }
        return updated
    }
}
