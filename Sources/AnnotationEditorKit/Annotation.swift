import CoreGraphics
import Foundation

public struct RGBAColor: Sendable, Equatable {
    public var red: Double
    public var green: Double
    public var blue: Double
    public var alpha: Double

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    public static let red = RGBAColor(red: 0.95, green: 0.2, blue: 0.2)
}

public enum AnnotationKind: String, Sendable, CaseIterable {
    case arrow
    case rectangle
    case ellipse
    case text
    case counter
    case blur
    case freehand
    case magnifier
    case spotlight
}

public struct Annotation: Identifiable, Sendable, Equatable {
    public let id: UUID
    public var kind: AnnotationKind
    public var start: CGPoint
    public var end: CGPoint
    public var color: RGBAColor
    public var lineWidth: Double
    public var text: String
    public var textSize: Double
    public var points: [CGPoint]
    public var dimOpacity: Double
    public var counterNumber: Int
    public var blurIntensity: Double
    public var magnification: Double
    public var textBackground: RGBAColor?

    public init(
        id: UUID = UUID(),
        kind: AnnotationKind,
        start: CGPoint,
        end: CGPoint,
        color: RGBAColor = .red,
        lineWidth: Double = 4,
        text: String = "",
        textSize: Double = 24,
        points: [CGPoint] = [],
        dimOpacity: Double = 0.55,
        counterNumber: Int = 1,
        blurIntensity: Double = 1.0,
        magnification: Double = 2.0,
        textBackground: RGBAColor? = nil
    ) {
        self.id = id
        self.kind = kind
        self.start = start
        self.end = end
        self.color = color
        self.lineWidth = lineWidth
        self.text = text
        self.textSize = textSize
        self.points = points
        self.dimOpacity = dimOpacity
        self.counterNumber = counterNumber
        self.blurIntensity = blurIntensity
        self.magnification = magnification
        self.textBackground = textBackground
    }

    public var bounds: CGRect {
        var minX = min(start.x, end.x)
        var minY = min(start.y, end.y)
        var maxX = max(start.x, end.x)
        var maxY = max(start.y, end.y)
        if kind == .freehand {
            for point in points {
                minX = min(minX, point.x)
                minY = min(minY, point.y)
                maxX = max(maxX, point.x)
                maxY = max(maxY, point.y)
            }
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    public var textPillPadding: CGSize {
        guard kind == .text, textBackground != nil else { return .zero }
        return CGSize(
            width: max(10.0, textSize * 0.42),
            height: max(5.0, textSize * 0.22)
        )
    }

    public var visualBounds: CGRect {
        let pad = textPillPadding
        guard pad.width > 0 || pad.height > 0 else { return bounds }
        return bounds.insetBy(dx: -pad.width, dy: -pad.height)
    }

    public func hitTest(_ point: CGPoint) -> Bool {
        if kind == .arrow {
            return distance(toSegment: point) <= max(8, lineWidth + 4)
        }
        if kind == .rectangle {
            let tolerance = max(8.0, lineWidth / 2 + 5)
            let outer = bounds.insetBy(dx: -tolerance, dy: -tolerance)
            let inner = bounds.insetBy(dx: tolerance, dy: tolerance)
            if inner.width > 0 && inner.height > 0 {
                return outer.contains(point) && !inner.contains(point)
            }
            return outer.contains(point)
        }
        if kind == .ellipse {
            let rx = bounds.width / 2
            let ry = bounds.height / 2
            guard rx > 2, ry > 2 else {
                return bounds.insetBy(dx: -8, dy: -8).contains(point)
            }
            let cx = bounds.midX
            let cy = bounds.midY
            let dx = point.x - cx
            let dy = point.y - cy
            let tolerance = max(8.0, lineWidth / 2 + 5)
            let outer = (dx * dx) / ((rx + tolerance) * (rx + tolerance)) + (dy * dy) / ((ry + tolerance) * (ry + tolerance))
            let innerRx = max(1.0, rx - tolerance)
            let innerRy = max(1.0, ry - tolerance)
            let inner = (dx * dx) / (innerRx * innerRx) + (dy * dy) / (innerRy * innerRy)
            return outer <= 1.0 && (rx <= tolerance || ry <= tolerance || inner >= 1.0)
        }
        if kind == .counter || kind == .magnifier {
            let center = CGPoint(x: bounds.midX, y: bounds.midY)
            let radius = max(bounds.width, bounds.height) / 2 + 6
            return hypot(point.x - center.x, point.y - center.y) <= radius
        }
        if kind == .freehand, !points.isEmpty {
            var previous = points[0]
            for next in points.dropFirst() {
                let start = previous
                let end = next
                previous = next
                if distance(toSegment: point, start: start, end: end) <= max(8, lineWidth + 4) {
                    return true
                }
            }
            return false
        }
        return visualBounds.insetBy(dx: -6, dy: -6).contains(point)
    }

    public mutating func translate(by delta: CGVector) {
        start = CGPoint(x: start.x + delta.dx, y: start.y + delta.dy)
        end = CGPoint(x: end.x + delta.dx, y: end.y + delta.dy)
        points = points.map { CGPoint(x: $0.x + delta.dx, y: $0.y + delta.dy) }
    }

    private func distance(toSegment point: CGPoint) -> Double {
        distance(toSegment: point, start: start, end: end)
    }

    private func distance(toSegment point: CGPoint, start: CGPoint, end: CGPoint) -> Double {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let lengthSquared = dx * dx + dy * dy
        if lengthSquared == 0 { return hypot(point.x - start.x, point.y - start.y) }
        let t = max(0, min(1, ((point.x - start.x) * dx + (point.y - start.y) * dy) / lengthSquared))
        let projection = CGPoint(x: start.x + t * dx, y: start.y + t * dy)
        return hypot(point.x - projection.x, point.y - projection.y)
    }
}
