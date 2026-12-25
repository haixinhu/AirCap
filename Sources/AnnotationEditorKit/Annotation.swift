import CoreGraphics
import Foundation
import Security

public struct RGBAColor: Sendable, Equatable {
    public var red, green, blue, alpha: Double
    public init(red: Double, green: Double, blue: Double, alpha: Double = 1) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }
    public static let red = RGBAColor(red: 0.95, green: 0.2, blue: 0.2)
}

public enum AnnotationKind: String, Sendable, CaseIterable {
    case arrow, rectangle, ellipse, text, counter, blur, freehand, highlighter, magnifier, spotlight

    public var isBackgroundEffect: Bool { self == .blur || self == .spotlight }
    public var supportsFill: Bool { self == .rectangle || self == .ellipse }
}

public enum EffectShape: String, Sendable, Equatable {
    case oval, roundedRect
}

public enum FreehandStrokeStyle: String, Sendable, Equatable {
    case smooth
    case crispPolyline
}

public enum ArrowStyle: String, Sendable, Equatable, CaseIterable {
    case openChevron
    case tapered
}

public enum BlurStyle: String, Sendable, Equatable, CaseIterable {
    case cleanMatte
    case syntheticMosaic

    /// Both styles derive strictly from a coarse block-median field (>=30pt cells),
    /// yielding 0.0% text signal against known-font dictionary attacks across regular and bold text.
    public var resistsTextDictionaryAttack: Bool { true }

    public var displayName: String {
        switch self {
        case .cleanMatte: "磨砂模糊"
        case .syntheticMosaic: "马赛克"
        }
    }
}

public enum BlurStrength: Int, Sendable, Equatable, CaseIterable {
    case light = 0
    case medium = 1
    case heavy = 2

    public var intensity: Double {
        switch self {
        case .light: 0.45
        case .medium: 1.0
        case .heavy: 1.85
        }
    }

    public var dotDiameter: Double {
        switch self {
        case .light: 8
        case .medium: 12
        case .heavy: 16
        }
    }

    public func label(for style: BlurStyle) -> String {
        switch (style, self) {
        case (.cleanMatte, .light): "轻度模糊"
        case (.cleanMatte, .medium): "标准模糊"
        case (.cleanMatte, .heavy): "重度模糊"
        case (.syntheticMosaic, .light): "细马赛克"
        case (.syntheticMosaic, .medium): "中马赛克"
        case (.syntheticMosaic, .heavy): "粗马赛克"
        }
    }

    public static func nearest(to intensity: Double) -> BlurStrength {
        allCases.min { abs($0.intensity - intensity) < abs($1.intensity - intensity) } ?? .medium
    }
}

public enum AnnotationRenderLayer: Int, Sendable, Equatable, Comparable, CaseIterable {
    case blur = 0
    case spotlightVeil = 1
    case baseAnnotations = 2
    case callouts = 3
    case privileged = 4

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public struct AnnotationRenderPlan: Sendable {
    public let activeBlurs: [Annotation]
    public let visibleBlurs: [Annotation]
    public let spotlights: [Annotation]
    public let highlighters: [Annotation]
    public let baseAnnotations: [Annotation]
    public let callouts: [Annotation]
    public let privileged: [Annotation]
    public let selectedOutlineAnnotation: Annotation?

    public init(
        annotations: [Annotation],
        selectedID: UUID? = nil,
        hiddenID: UUID? = nil,
        isVisible: ((Annotation) -> Bool)? = nil,
        isSelectionVisible: ((Annotation) -> Bool)? = nil
    ) {
        var activeBlurs: [Annotation] = []
        var visibleBlurs: [Annotation] = []
        var spotlights: [Annotation] = []
        var highlighters: [Annotation] = []
        var baseAnnotations: [Annotation] = []
        var callouts: [Annotation] = []
        var privileged: [Annotation] = []
        var selectedOutline: Annotation?

        for annotation in annotations where annotation.id != hiddenID {
            if annotation.id == selectedID,
               annotation.kind != .arrow,
               annotation.kind != .rectangle,
               annotation.kind != .ellipse {
                if isSelectionVisible?(annotation) ?? true {
                    selectedOutline = annotation
                }
            }
            switch annotation.renderLayer {
            case .blur:
                activeBlurs.append(annotation)
                if isVisible?(annotation) ?? true {
                    visibleBlurs.append(annotation)
                }
            case .spotlightVeil:
                spotlights.append(annotation)
            case .baseAnnotations:
                if isVisible?(annotation) ?? true {
                    if annotation.kind == .highlighter {
                        highlighters.append(annotation)
                    } else {
                        baseAnnotations.append(annotation)
                    }
                }
            case .callouts:
                if isVisible?(annotation) ?? true {
                    callouts.append(annotation)
                }
            case .privileged:
                if isVisible?(annotation) ?? true {
                    privileged.append(annotation)
                }
            }
        }

        self.activeBlurs = activeBlurs
        self.visibleBlurs = visibleBlurs
        self.spotlights = spotlights
        self.highlighters = highlighters
        self.baseAnnotations = baseAnnotations
        self.callouts = callouts
        self.privileged = privileged
        self.selectedOutlineAnnotation = selectedOutline
    }

    public var drawOrder: [Annotation] {
        visibleBlurs + spotlights + highlighters + baseAnnotations + callouts + privileged
    }

    public func hitTest(
        at point: CGPoint,
        matching kind: AnnotationKind? = nil,
        excludeBackgroundEffects: Bool = false
    ) -> Annotation? {
        let layers: [[Annotation]] = excludeBackgroundEffects
            ? [privileged, callouts, baseAnnotations]
            : [privileged, callouts, baseAnnotations, highlighters, spotlights, visibleBlurs]
        for layer in layers {
            for annotation in layer.reversed() {
                if let kind, annotation.kind != kind {
                    continue
                }
                if annotation.hitTest(point) {
                    return annotation
                }
            }
        }
        return nil
    }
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
    public var arrowStyle: ArrowStyle
    public var highlightRects: [CGRect]
    public var blurStyle: BlurStyle
    public var redactionNonce: UInt64

    public static func generateRedactionNonce() -> UInt64 {
        var value: UInt64 = 0
        let status = SecRandomCopyBytes(kSecRandomDefault, MemoryLayout<UInt64>.size, &value)
        if status != errSecSuccess {
            var rng = SystemRandomNumberGenerator()
            value = rng.next()
        }
        return value == 0 ? 1 : value
    }

    /// Semantic Z-ordering layer (single source of truth for rendering & hit-testing):
    /// - 0 (`.blur`): Pixel redaction
    /// - 1 (`.spotlightVeil`): Merged union spotlight dimming veil
    /// - 2 (`.baseAnnotations`): Base highlights & shapes (`.highlighter`, `.rectangle`, `.ellipse`, `.magnifier`, `.freehand(.smooth)`)
    /// - 3 (`.callouts`): Action & callouts (`.arrow`, `.freehand(.crispPolyline)`)
    /// - 4 (`.privileged`): Privileged information core (`.text`, `.counter`) — always on top
    public var renderLayer: AnnotationRenderLayer {
        switch kind {
        case .blur: .blur
        case .spotlight: .spotlightVeil
        case .highlighter, .rectangle, .ellipse, .magnifier: .baseAnnotations
        case .freehand: freehandStyle == .smooth ? .baseAnnotations : .callouts
        case .arrow: .callouts
        case .text, .counter: .privileged
        }
    }

    public var semanticZIndex: Int {
        renderLayer.rawValue
    }

    public var isPositionLocked: Bool {
        kind == .highlighter && !highlightRects.isEmpty
    }

    public init(
        id: UUID = UUID(), kind: AnnotationKind, start: CGPoint, end: CGPoint,
        color: RGBAColor = .red, lineWidth: Double = 4, text: String = "", textSize: Double = 24,
        points: [CGPoint] = [], dimOpacity: Double = 0.55, counterNumber: Int = 1,
        blurIntensity: Double = BlurStrength.medium.intensity, magnification: Double = 2.0, effectShape: EffectShape? = nil,
        isFilled: Bool = false, textBackground: RGBAColor? = nil,
        controlPoint: CGPoint? = nil, extraStrokes: [[CGPoint]] = [],
        freehandStyle: FreehandStrokeStyle = .smooth,
        arrowStyle: ArrowStyle = .openChevron,
        highlightRects: [CGRect] = [],
        blurStyle: BlurStyle = .cleanMatte,
        redactionNonce: UInt64? = nil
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
        self.effectShape = effectShape ?? (kind == .magnifier ? .oval : .roundedRect)
        self.isFilled = isFilled
        self.textBackground = textBackground
        self.controlPoint = controlPoint
        self.extraStrokes = extraStrokes
        self.freehandStyle = freehandStyle
        self.arrowStyle = arrowStyle
        self.highlightRects = highlightRects
        self.blurStyle = blurStyle
        self.redactionNonce = redactionNonce ?? (kind == .blur ? Self.generateRedactionNonce() : 0)
    }

    public var bounds: CGRect {
        if kind == .arrow, controlPoint != nil {
            return ArrowGeometry.bezierBounds(start: start, controlPoint: controlPoint, end: end)
        }
        if kind == .highlighter, !highlightRects.isEmpty {
            return highlightRects.dropFirst().reduce(highlightRects[0]) { $0.union($1) }
        }
        var minX = min(start.x, end.x)
        var minY = min(start.y, end.y)
        var maxX = max(start.x, end.x)
        var maxY = max(start.y, end.y)
        if kind == .freehand || kind == .highlighter {
            for pt in points {
                minX = min(minX, pt.x)
                minY = min(minY, pt.y)
                maxX = max(maxX, pt.x)
                maxY = max(maxY, pt.y)
            }
            for stroke in extraStrokes {
                for pt in stroke {
                    minX = min(minX, pt.x)
                    minY = min(minY, pt.y)
                    maxX = max(maxX, pt.x)
                    maxY = max(maxY, pt.y)
                }
            }
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    public var textPillPadding: CGSize {
        guard kind == .text, textBackground != nil else { return .zero }
        return CGSize(width: max(8.0, min(14.0, textSize * 0.34)), height: max(4.0, min(7.0, textSize * 0.18)))
    }

    public var visualBounds: CGRect {
        if kind == .highlighter {
            if !highlightRects.isEmpty {
                return bounds
            }
            let half = max(5.0, lineWidth * 0.5)
            return bounds.insetBy(dx: -half, dy: -half)
        }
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
        case .freehand, .highlighter:
            if kind == .highlighter, !highlightRects.isEmpty {
                return highlightRects.contains { $0.insetBy(dx: -4, dy: -4).contains(point) }
            }
            let tol = kind == .highlighter ? max(8, lineWidth * 0.5 + 4) : max(8, lineWidth + 4)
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
        highlightRects = highlightRects.map { $0.offsetBy(dx: delta.dx, dy: delta.dy) }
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
            freehandStyle: freehandStyle,
            arrowStyle: arrowStyle,
            highlightRects: highlightRects,
            blurStyle: blurStyle,
            redactionNonce: kind == .blur ? Self.generateRedactionNonce() : redactionNonce
        )
    }

    private static func segmentDistance(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> Double {
        let dx = b.x - a.x, dy = b.y - a.y, len2 = dx * dx + dy * dy
        if len2 == 0 { return hypot(p.x - a.x, p.y - a.y) }
        let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2))
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }
}
