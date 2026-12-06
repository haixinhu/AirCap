import CoreGraphics
import Foundation

public struct RGBAColor: Sendable, Equatable {
    public var red, green, blue, alpha: Double
    public init(red: Double, green: Double, blue: Double, alpha: Double = 1) {
        self.red = red; self.green = green; self.blue = blue; self.alpha = alpha
    }
    public static let red = RGBAColor(red: 0.95, green: 0.2, blue: 0.2)
}

public enum AnnotationKind: String, Sendable, CaseIterable {
    case arrow, rectangle, ellipse, text, counter, blur, freehand, magnifier, spotlight

    public var isBackgroundEffect: Bool { self == .blur || self == .spotlight }
    public var supportsFill: Bool { self == .rectangle || self == .ellipse }
}

public enum EffectShape: String, Sendable, Equatable {
    case oval, roundedRect
}

public enum FreehandStrokeStyle: String, Sendable, Equatable {
    case smooth
    case crispPolyline
    case sculptedCross
}

public struct Annotation: Identifiable, Sendable, Equatable {
    public let id: UUID
    public var kind: AnnotationKind
    public var start, end: CGPoint
    public var color: RGBAColor
    public var lineWidth, textSize, dimOpacity, blurIntensity, magnification: Double
    public var text: String
    public var points: [CGPoint]
    public var counterNumber: Int
    public var effectShape: EffectShape
    public var isFilled: Bool
    public var textBackground: RGBAColor?
    public var controlPoint: CGPoint?
    public var extraStrokes: [[CGPoint]]
    public var freehandStyle: FreehandStrokeStyle

    /// Semantic Z-ordering tier:
    /// - 0: Pixel redaction (`.blur`)
    /// - 1: Base highlights & shapes (`.rectangle`, `.ellipse`, `.magnifier`, `.freehand(.smooth)`)
    /// - 2: Action & callouts (`.spotlight`, `.arrow`, `.freehand(.crispPolyline/.sculptedCross)`)
    /// - 3: Privileged information core (`.text`, `.counter`) — always on top
    public var semanticZIndex: Int {
        switch kind {
        case .blur: 0
        case .rectangle, .ellipse, .magnifier: 1
        case .freehand: freehandStyle == .smooth ? 1 : 2
        case .spotlight, .arrow: 2
        case .text, .counter: 3
        }
    }

    public init(
        id: UUID = UUID(), kind: AnnotationKind, start: CGPoint, end: CGPoint,
        color: RGBAColor = .red, lineWidth: Double = 4, text: String = "", textSize: Double = 24,
        points: [CGPoint] = [], dimOpacity: Double = 0.55, counterNumber: Int = 1,
        blurIntensity: Double = 1.0, magnification: Double = 2.0, effectShape: EffectShape? = nil,
        isFilled: Bool = false, textBackground: RGBAColor? = nil,
        controlPoint: CGPoint? = nil, extraStrokes: [[CGPoint]] = [],
        freehandStyle: FreehandStrokeStyle = .smooth
    ) {
        self.id = id; self.kind = kind; self.start = start; self.end = end; self.color = color
        self.lineWidth = lineWidth; self.text = text; self.textSize = textSize; self.points = points
        self.dimOpacity = dimOpacity; self.counterNumber = counterNumber; self.blurIntensity = blurIntensity
        self.magnification = magnification
        self.effectShape = effectShape ?? (kind == .magnifier ? .oval : .roundedRect)
        self.isFilled = isFilled
        self.textBackground = textBackground
        self.controlPoint = controlPoint
        self.extraStrokes = extraStrokes
        self.freehandStyle = freehandStyle
    }

    public var bounds: CGRect {
        if kind == .arrow, controlPoint != nil {
            return ArrowGeometry.bezierBounds(start: start, controlPoint: controlPoint, end: end)
        }
        var minX = min(start.x, end.x), minY = min(start.y, end.y), maxX = max(start.x, end.x), maxY = max(start.y, end.y)
        if kind == .freehand {
            for pt in points {
                minX = min(minX, pt.x); minY = min(minY, pt.y)
                maxX = max(maxX, pt.x); maxY = max(maxY, pt.y)
            }
            for stroke in extraStrokes {
                for pt in stroke {
                    minX = min(minX, pt.x); minY = min(minY, pt.y)
                    maxX = max(maxX, pt.x); maxY = max(maxY, pt.y)
                }
            }
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    public var textPillPadding: CGSize {
        guard kind == .text, textBackground != nil else { return .zero }
        return CGSize(width: max(6.0, min(10.0, textSize * 0.25)), height: max(3.0, min(5.0, textSize * 0.12)))
    }

    public var visualBounds: CGRect {
        let pad = textPillPadding
        return (pad.width > 0 || pad.height > 0) ? bounds.insetBy(dx: -pad.width, dy: -pad.height) : bounds
    }

    public func hitTest(_ point: CGPoint) -> Bool {
        switch kind {
        case .arrow:
            let tol = max(8, lineWidth + 4)
            guard controlPoint != nil else {
                return Self.segmentDistance(point, start, end) <= tol
            }
            let samples = ArrowGeometry.sampleCurve(start: start, controlPoint: controlPoint, end: end, steps: 24)
            return zip(samples, samples.dropFirst()).contains { Self.segmentDistance(point, $0.0, $0.1) <= tol }
        case .rectangle:
            if isFilled { return bounds.insetBy(dx: -6, dy: -6).contains(point) }
            let tol = max(8.0, lineWidth / 2 + 5), outer = bounds.insetBy(dx: -tol, dy: -tol), inner = bounds.insetBy(dx: tol, dy: tol)
            return inner.width > 0 && inner.height > 0 ? (outer.contains(point) && !inner.contains(point)) : outer.contains(point)
        case .ellipse:
            let rx = bounds.width / 2, ry = bounds.height / 2
            guard rx > 2, ry > 2 else { return bounds.insetBy(dx: -8, dy: -8).contains(point) }
            let dx = point.x - bounds.midX, dy = point.y - bounds.midY, tol = max(8.0, lineWidth / 2 + 5)
            let outer = (dx * dx) / ((rx + tol) * (rx + tol)) + (dy * dy) / ((ry + tol) * (ry + tol))
            if isFilled { return outer <= 1.0 }
            let irx = max(1.0, rx - tol), iry = max(1.0, ry - tol)
            let inner = (dx * dx) / (irx * irx) + (dy * dy) / (iry * iry)
            return outer <= 1.0 && (rx <= tol || ry <= tol || inner >= 1.0)
        case .counter:
            return hypot(point.x - bounds.midX, point.y - bounds.midY) <= max(bounds.width, bounds.height) / 2 + 6
        case .freehand:
            let tol = max(8, lineWidth + 4)
            let hitStroke: ([CGPoint]) -> Bool = { stroke in
                guard !stroke.isEmpty else { return false }
                if stroke.count == 1 { return hypot(point.x - stroke[0].x, point.y - stroke[0].y) <= tol }
                return zip(stroke, stroke.dropFirst()).contains { Self.segmentDistance(point, $0.0, $0.1) <= tol }
            }
            return hitStroke(points) || extraStrokes.contains(where: hitStroke)
        case .magnifier, .spotlight:
            if effectShape == .oval {
                let rx = max(1.0, bounds.width / 2 + 6), ry = max(1.0, bounds.height / 2 + 6)
                let dx = point.x - bounds.midX, dy = point.y - bounds.midY
                return (dx * dx) / (rx * rx) + (dy * dy) / (ry * ry) <= 1.0
            }
            return visualBounds.insetBy(dx: -6, dy: -6).contains(point)
        case .text, .blur:
            return visualBounds.insetBy(dx: -6, dy: -6).contains(point)
        }
    }

    public mutating func translate(by delta: CGVector) {
        start = CGPoint(x: start.x + delta.dx, y: start.y + delta.dy)
        end = CGPoint(x: end.x + delta.dx, y: end.y + delta.dy)
        if let cp = controlPoint {
            controlPoint = CGPoint(x: cp.x + delta.dx, y: cp.y + delta.dy)
        }
        points = points.map { CGPoint(x: $0.x + delta.dx, y: $0.y + delta.dy) }
        extraStrokes = extraStrokes.map { $0.map { CGPoint(x: $0.x + delta.dx, y: $0.y + delta.dy) } }
    }

    public func duplicated(newID: UUID = UUID(), counterNumber overrideCounter: Int? = nil) -> Annotation {
        Annotation(
            id: newID,
            kind: kind,
            start: start,
            end: end,
            color: color,
            lineWidth: lineWidth,
            text: text,
            textSize: textSize,
            points: points,
            dimOpacity: dimOpacity,
            counterNumber: overrideCounter ?? counterNumber,
            blurIntensity: blurIntensity,
            magnification: magnification,
            effectShape: effectShape,
            isFilled: isFilled,
            textBackground: textBackground,
            controlPoint: controlPoint,
            extraStrokes: extraStrokes,
            freehandStyle: freehandStyle
        )
    }

    private static func segmentDistance(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> Double {
        let dx = b.x - a.x, dy = b.y - a.y, len2 = dx * dx + dy * dy
        if len2 == 0 { return hypot(p.x - a.x, p.y - a.y) }
        let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2))
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }
}
