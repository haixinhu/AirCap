import CoreGraphics
import Foundation

public enum ResizeHandle: String, Sendable, CaseIterable {
    case northWest, north, northEast, east, southEast, south, southWest, west
}

public enum AnnotationResizeGeometry {
    public static func moveArrowEndpoint(
        _ annotation: Annotation,
        isStart: Bool,
        to point: CGPoint
    ) -> Annotation {
        var updated = annotation
        if isStart {
            updated.start = point
        } else {
            updated.end = point
        }
        return updated
    }

    public static func resizeFromVisualPoint(
        _ annotation: Annotation,
        handle: ResizeHandle,
        to visualPoint: CGPoint
    ) -> Annotation {
        let pad = annotation.textPillPadding
        guard pad.width > 0 || pad.height > 0 else {
            return resize(annotation, handle: handle, to: visualPoint)
        }
        var adjusted = visualPoint
        switch handle {
        case .northWest:
            adjusted.x += pad.width
            adjusted.y += pad.height
        case .north:
            adjusted.y += pad.height
        case .northEast:
            adjusted.x -= pad.width
            adjusted.y += pad.height
        case .east:
            adjusted.x -= pad.width
        case .southEast:
            adjusted.x -= pad.width
            adjusted.y -= pad.height
        case .south:
            adjusted.y -= pad.height
        case .southWest:
            adjusted.x += pad.width
            adjusted.y -= pad.height
        case .west:
            adjusted.x += pad.width
        }
        return resize(annotation, handle: handle, to: adjusted)
    }

    public static func resize(
        _ annotation: Annotation,
        handle: ResizeHandle,
        to point: CGPoint
    ) -> Annotation {
        var updated = annotation
        let original = annotation.bounds
        var rect = original
        switch handle {
        case .northWest:
            let maxX = rect.maxX
            let maxY = rect.maxY
            rect.origin = point
            rect.size = CGSize(width: maxX - point.x, height: maxY - point.y)
        case .north:
            let maxY = rect.maxY
            rect.origin.y = point.y
            rect.size.height = maxY - point.y
        case .northEast:
            let maxY = rect.maxY
            rect.origin.y = point.y
            rect.size = CGSize(width: point.x - rect.minX, height: maxY - point.y)
        case .east:
            rect.size.width = point.x - rect.minX
        case .southEast:
            rect.size = CGSize(width: point.x - rect.minX, height: point.y - rect.minY)
        case .south:
            rect.size.height = point.y - rect.minY
        case .southWest:
            let maxX = rect.maxX
            rect.origin.x = point.x
            rect.size = CGSize(width: maxX - point.x, height: point.y - rect.minY)
        case .west:
            let maxX = rect.maxX
            rect.origin.x = point.x
            rect.size.width = maxX - point.x
        }

        if annotation.kind == .counter || annotation.kind == .magnifier {
            let minDiameter: Double = annotation.kind == .counter ? 24 : 48
            let side = max(minDiameter, max(rect.width, rect.height))
            if [.northWest, .southWest, .west].contains(handle) {
                rect.origin.x = original.maxX - side
            } else if [.north, .south].contains(handle) {
                rect.origin.x = original.midX - side / 2
            } else {
                rect.origin.x = original.minX
            }
            if [.northWest, .north, .northEast].contains(handle) {
                rect.origin.y = original.maxY - side
            } else if [.east, .west].contains(handle) {
                rect.origin.y = original.midY - side / 2
            } else {
                rect.origin.y = original.minY
            }
            rect.size = CGSize(width: side, height: side)
        } else if annotation.kind != .arrow {
            if rect.size.width < 4 {
                if [.northWest, .southWest, .west].contains(handle) {
                    rect.origin.x = original.maxX - 4
                }
                rect.size.width = 4
            }
            if rect.size.height < 4 {
                if [.northWest, .north, .northEast].contains(handle) {
                    rect.origin.y = original.maxY - 4
                }
                rect.size.height = 4
            }
        }

        if annotation.kind == .arrow {
            let startLeft = annotation.start.x <= annotation.end.x
            let startTop = annotation.start.y <= annotation.end.y
            updated.start = CGPoint(
                x: startLeft ? rect.minX : rect.maxX,
                y: startTop ? rect.minY : rect.maxY
            )
            updated.end = CGPoint(
                x: startLeft ? rect.maxX : rect.minX,
                y: startTop ? rect.maxY : rect.minY
            )
        } else {
            updated.start = rect.origin
            updated.end = CGPoint(x: rect.maxX, y: rect.maxY)
        }

        if annotation.kind == .text {
            let ratio = rect.height / max(original.height, 1)
            updated.textSize = min(144, max(8, annotation.textSize * ratio))
        }
        if annotation.kind == .freehand {
            let xScale = rect.width / max(original.width, 1)
            let yScale = rect.height / max(original.height, 1)
            updated.points = annotation.points.map { point in
                CGPoint(
                    x: rect.minX + (point.x - original.minX) * xScale,
                    y: rect.minY + (point.y - original.minY) * yScale
                )
            }
        }
        return updated
    }
}
