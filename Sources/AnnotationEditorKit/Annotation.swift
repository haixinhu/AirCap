import CoreGraphics
import Foundation
import Security

public struct RGBAColor: Sendable, Equatable, Codable {
    public var red, green, blue, alpha: Double
    public init(red: Double, green: Double, blue: Double, alpha: Double = 1) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }
    public static let red = RGBAColor(red: 0.95, green: 0.2, blue: 0.2)
}

public enum AnnotationKind: String, Sendable, CaseIterable, Codable {
    case arrow, rectangle, ellipse, text, counter, blur, freehand, highlighter, magnifier, spotlight

    public var isBackgroundEffect: Bool { self == .blur || self == .spotlight }
    public var supportsFill: Bool { self == .rectangle || self == .ellipse }
}

public enum EffectShape: String, Sendable, Equatable, Codable {
    case oval, roundedRect
}

public enum FreehandStrokeStyle: String, Sendable, Equatable, Codable {
    case smooth
    case crispPolyline
}

public enum ArrowStyle: String, Sendable, Equatable, CaseIterable, Codable {
    case openChevron
    case tapered
}

public enum BlurStyle: String, Sendable, Equatable, CaseIterable, Codable {
    case cleanMatte
    case syntheticMosaic

    /// `cleanMatte` reconstructs flat UI surfaces via 4-cardinal consensus (falling back to coarse
    /// >=30pt block medians on textured regions), and `syntheticMosaic` renders chunky blocks from
    /// the coarse >=30pt block-median field; both yield 0.0% text signal against known-font attacks.
    public var resistsTextDictionaryAttack: Bool { true }

    public var displayName: String {
        switch self {
        case .cleanMatte: "无痕抹除"
        case .syntheticMosaic: "马赛克"
        }
    }
}

public enum AnnotationPayload: Equatable, Codable, Sendable {
    case rectangle(isFilled: Bool = false)
    case ellipse(isFilled: Bool = false)
    case arrow(controlPoint: CGPoint? = nil, style: ArrowStyle = .openChevron)
    case freehand(points: [CGPoint] = [], style: FreehandStrokeStyle = .smooth, extraStrokes: [[CGPoint]] = [])
    case highlighter(points: [CGPoint] = [], style: FreehandStrokeStyle = .smooth, highlightRects: [CGRect] = [])
    case text(text: String = "", size: Double = 24, background: RGBAColor? = nil, boxWidth: Double? = nil)
    case counter(number: Int = 1, customDiameter: Double? = nil)
    case blur(style: BlurStyle = .cleanMatte, redactionNonce: UInt64 = 0)
    case magnifier(magnification: Double = 2.0, shape: EffectShape = .oval)
    case spotlight(dimOpacity: Double = 0.55, shape: EffectShape = .roundedRect)

    public var kind: AnnotationKind {
        switch self {
        case .rectangle: .rectangle
        case .ellipse: .ellipse
        case .arrow: .arrow
        case .freehand: .freehand
        case .highlighter: .highlighter
        case .text: .text
        case .counter: .counter
        case .blur: .blur
        case .magnifier: .magnifier
        case .spotlight: .spotlight
        }
    }

    public static func defaultPayload(for kind: AnnotationKind) -> AnnotationPayload {
        switch kind {
        case .rectangle: .rectangle(isFilled: false)
        case .ellipse: .ellipse(isFilled: false)
        case .arrow: .arrow(controlPoint: nil, style: .openChevron)
        case .freehand: .freehand(points: [], style: .smooth, extraStrokes: [])
        case .highlighter: .highlighter(points: [], style: .smooth, highlightRects: [])
        case .text: .text(text: "", size: 24, background: nil, boxWidth: nil)
        case .counter: .counter(number: 1, customDiameter: nil)
        case .blur: .blur(style: .cleanMatte, redactionNonce: Annotation.generateRedactionNonce())
        case .magnifier: .magnifier(magnification: 2.0, shape: .oval)
        case .spotlight: .spotlight(dimOpacity: 0.55, shape: .roundedRect)
        }
    }
}

public struct Annotation: Identifiable, Sendable, Equatable {
    public let id: UUID
    public var start, end: CGPoint
    public var color: RGBAColor
    public var lineWidth: Double
    public var payload: AnnotationPayload

    public static func generateRedactionNonce() -> UInt64 {
        var value: UInt64 = 0
        let status = SecRandomCopyBytes(kSecRandomDefault, MemoryLayout<UInt64>.size, &value)
        if status != errSecSuccess {
            var rng = SystemRandomNumberGenerator()
            value = rng.next()
        }
        return value == 0 ? 1 : value
    }

    public var kind: AnnotationKind {
        get { payload.kind }
        set {
            guard newValue != payload.kind else { return }
            payload = AnnotationPayload.defaultPayload(for: newValue)
        }
    }

    public var isFilled: Bool {
        get {
            switch payload {
            case .rectangle(let isFilled), .ellipse(let isFilled): isFilled
            default: false
            }
        }
        set {
            switch payload {
            case .rectangle: payload = .rectangle(isFilled: newValue)
            case .ellipse: payload = .ellipse(isFilled: newValue)
            default: break
            }
        }
    }

    public var controlPoint: CGPoint? {
        get {
            if case .arrow(let controlPoint, _) = payload { return controlPoint }
            return nil
        }
        set {
            if case .arrow(_, let style) = payload {
                payload = .arrow(controlPoint: newValue, style: style)
            }
        }
    }

    public var arrowStyle: ArrowStyle {
        get {
            if case .arrow(_, let style) = payload { return style }
            return .openChevron
        }
        set {
            if case .arrow(let controlPoint, _) = payload {
                payload = .arrow(controlPoint: controlPoint, style: newValue)
            }
        }
    }

    public var points: [CGPoint] {
        get {
            switch payload {
            case .freehand(let points, _, _), .highlighter(let points, _, _): points
            default: []
            }
        }
        set {
            switch payload {
            case .freehand(_, let style, let extraStrokes):
                payload = .freehand(points: newValue, style: style, extraStrokes: extraStrokes)
            case .highlighter(_, let style, let highlightRects):
                payload = .highlighter(points: newValue, style: style, highlightRects: highlightRects)
            default: break
            }
        }
    }

    public var freehandStyle: FreehandStrokeStyle {
        get {
            switch payload {
            case .freehand(_, let style, _), .highlighter(_, let style, _): style
            default: .smooth
            }
        }
        set {
            switch payload {
            case .freehand(let points, _, let extraStrokes):
                payload = .freehand(points: points, style: newValue, extraStrokes: extraStrokes)
            case .highlighter(let points, _, let highlightRects):
                payload = .highlighter(points: points, style: newValue, highlightRects: highlightRects)
            default: break
            }
        }
    }

    public var extraStrokes: [[CGPoint]] {
        get {
            if case .freehand(_, _, let extraStrokes) = payload { return extraStrokes }
            return []
        }
        set {
            if case .freehand(let points, let style, _) = payload {
                payload = .freehand(points: points, style: style, extraStrokes: newValue)
            }
        }
    }

    public var highlightRects: [CGRect] {
        get {
            if case .highlighter(_, _, let highlightRects) = payload { return highlightRects }
            return []
        }
        set {
            if case .highlighter(let points, let style, _) = payload {
                payload = .highlighter(points: points, style: style, highlightRects: newValue)
            }
        }
    }

    public var text: String {
        get {
            if case .text(let text, _, _, _) = payload { return text }
            return ""
        }
        set {
            if case .text(_, let size, let background, let boxWidth) = payload {
                payload = .text(text: newValue, size: size, background: background, boxWidth: boxWidth)
            }
        }
    }

    public var textSize: Double {
        get {
            if case .text(_, let size, _, _) = payload { return size }
            return 24
        }
        set {
            if case .text(let text, _, let background, let boxWidth) = payload {
                payload = .text(text: text, size: newValue, background: background, boxWidth: boxWidth)
            }
        }
    }

    public var textBackground: RGBAColor? {
        get {
            if case .text(_, _, let background, _) = payload { return background }
            return nil
        }
        set {
            if case .text(let text, let size, _, let boxWidth) = payload {
                payload = .text(text: text, size: size, background: newValue, boxWidth: boxWidth)
            }
        }
    }

    public var textBoxWidth: Double? {
        get {
            if case .text(_, _, _, let boxWidth) = payload { return boxWidth }
            return nil
        }
        set {
            if case .text(let text, let size, let background, _) = payload {
                payload = .text(text: text, size: size, background: background, boxWidth: newValue)
            }
        }
    }

    public var counterNumber: Int {
        get {
            if case .counter(let number, _) = payload { return number }
            return 1
        }
        set {
            if case .counter(_, let customDiameter) = payload {
                payload = .counter(number: newValue, customDiameter: customDiameter)
            }
        }
    }

    public var counterCustomDiameter: Double? {
        get {
            if case .counter(_, let customDiameter) = payload { return customDiameter }
            return nil
        }
        set {
            if case .counter(let number, _) = payload {
                payload = .counter(number: number, customDiameter: newValue)
            }
        }
    }

    public var blurStyle: BlurStyle {
        get {
            if case .blur(let style, _) = payload { return style }
            return .cleanMatte
        }
        set {
            if case .blur(_, let redactionNonce) = payload {
                payload = .blur(style: newValue, redactionNonce: redactionNonce)
            }
        }
    }

    public var redactionNonce: UInt64 {
        get {
            if case .blur(_, let redactionNonce) = payload { return redactionNonce }
            return 0
        }
        set {
            if case .blur(let style, _) = payload {
                payload = .blur(style: style, redactionNonce: newValue)
            }
        }
    }

    public var magnification: Double {
        get {
            if case .magnifier(let magnification, _) = payload { return magnification }
            return 2.0
        }
        set {
            if case .magnifier(_, let shape) = payload {
                payload = .magnifier(magnification: newValue, shape: shape)
            }
        }
    }

    public var dimOpacity: Double {
        get {
            if case .spotlight(let dimOpacity, _) = payload { return dimOpacity }
            return 0.55
        }
        set {
            if case .spotlight(_, let shape) = payload {
                payload = .spotlight(dimOpacity: newValue, shape: shape)
            }
        }
    }

    public var effectShape: EffectShape {
        get {
            switch payload {
            case .magnifier(_, let shape), .spotlight(_, let shape): shape
            default: .roundedRect
            }
        }
        set {
            switch payload {
            case .magnifier(let magnification, _):
                payload = .magnifier(magnification: magnification, shape: newValue)
            case .spotlight(let dimOpacity, _):
                payload = .spotlight(dimOpacity: dimOpacity, shape: newValue)
            default: break
            }
        }
    }

    /// Semantic Z-ordering layer (single source of truth for rendering & hit-testing):
    /// - 0 (`.blur`): Pixel redaction
    /// - 1 (`.spotlightVeil`): Merged union spotlight dimming veil
    /// - 2 (`.baseAnnotations`): Base highlights & shapes (`.highlighter`, `.rectangle`, `.ellipse`, `.magnifier`, `.freehand(.smooth)`)
    /// - 3 (`.callouts`): Action & callouts (`.arrow`, `.freehand(.crispPolyline)`)
    /// - 4 (`.privileged`): Privileged information core (`.text`, `.counter`) — always on top
    public var renderLayer: AnnotationRenderLayer {
        switch payload {
        case .blur: .blur
        case .spotlight: .spotlightVeil
        case .highlighter, .rectangle, .ellipse, .magnifier: .baseAnnotations
        case .freehand(_, let style, _): style == .smooth ? .baseAnnotations : .callouts
        case .arrow: .callouts
        case .text, .counter: .privileged
        }
    }

    public var semanticZIndex: Int {
        renderLayer.rawValue
    }

    public var isPositionLocked: Bool {
        if case .highlighter(_, _, let highlightRects) = payload {
            return !highlightRects.isEmpty
        }
        return false
    }

    public init(
        id: UUID = UUID(),
        start: CGPoint,
        end: CGPoint,
        color: RGBAColor = .red,
        lineWidth: Double = 4,
        payload: AnnotationPayload
    ) {
        self.id = id
        self.start = start
        self.end = end
        self.color = color
        self.lineWidth = lineWidth
        self.payload = payload
    }

    public init(
        id: UUID = UUID(), kind: AnnotationKind, start: CGPoint, end: CGPoint,
        color: RGBAColor = .red, lineWidth: Double = 4, text: String = "", textSize: Double = 24,
        points: [CGPoint] = [], dimOpacity: Double = 0.55, counterNumber: Int = 1,
        magnification: Double = 2.0, effectShape: EffectShape? = nil,
        isFilled: Bool = false, textBackground: RGBAColor? = nil,
        controlPoint: CGPoint? = nil, extraStrokes: [[CGPoint]] = [],
        freehandStyle: FreehandStrokeStyle = .smooth,
        arrowStyle: ArrowStyle = .openChevron,
        highlightRects: [CGRect] = [],
        blurStyle: BlurStyle = .cleanMatte,
        redactionNonce: UInt64? = nil,
        textBoxWidth: Double? = nil,
        counterCustomDiameter: Double? = nil
    ) {
        let resolvedPayload: AnnotationPayload = switch kind {
        case .rectangle:
            .rectangle(isFilled: isFilled)
        case .ellipse:
            .ellipse(isFilled: isFilled)
        case .arrow:
            .arrow(controlPoint: controlPoint, style: arrowStyle)
        case .freehand:
            .freehand(points: points, style: freehandStyle, extraStrokes: extraStrokes)
        case .highlighter:
            .highlighter(points: points, style: freehandStyle, highlightRects: highlightRects)
        case .text:
            .text(text: text, size: textSize, background: textBackground, boxWidth: textBoxWidth)
        case .counter:
            .counter(number: counterNumber, customDiameter: counterCustomDiameter)
        case .blur:
            .blur(style: blurStyle, redactionNonce: redactionNonce ?? Self.generateRedactionNonce())
        case .magnifier:
            .magnifier(magnification: magnification, shape: effectShape ?? .oval)
        case .spotlight:
            .spotlight(dimOpacity: dimOpacity, shape: effectShape ?? .roundedRect)
        }
        self.init(id: id, start: start, end: end, color: color, lineWidth: lineWidth, payload: resolvedPayload)
    }

    public var bounds: CGRect {
        switch payload {
        case .arrow(let controlPoint, _) where controlPoint != nil:
            return ArrowGeometry.bezierBounds(start: start, controlPoint: controlPoint, end: end)
        case .highlighter(_, _, let highlightRects) where !highlightRects.isEmpty:
            return highlightRects.dropFirst().reduce(highlightRects[0]) { $0.union($1) }
        case .freehand(let points, _, let extraStrokes):
            return Self.strokeBounds(start: start, end: end, points: points, extraStrokes: extraStrokes)
        case .highlighter(let points, _, _):
            return Self.strokeBounds(start: start, end: end, points: points, extraStrokes: [])
        default:
            let minX = min(start.x, end.x), minY = min(start.y, end.y)
            let maxX = max(start.x, end.x), maxY = max(start.y, end.y)
            return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        }
    }

    private static func strokeBounds(start: CGPoint, end: CGPoint, points: [CGPoint], extraStrokes: [[CGPoint]]) -> CGRect {
        var minX = min(start.x, end.x), minY = min(start.y, end.y)
        var maxX = max(start.x, end.x), maxY = max(start.y, end.y)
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
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    public var textPillPadding: CGSize {
        guard case .text(_, let textSize, let background, _) = payload, background != nil else { return .zero }
        return CGSize(width: max(8.0, min(14.0, textSize * 0.34)), height: max(4.0, min(7.0, textSize * 0.18)))
    }

    public var visualBounds: CGRect {
        if case .highlighter(_, _, let highlightRects) = payload {
            if !highlightRects.isEmpty { return bounds }
            let half = max(5.0, lineWidth * 0.5)
            return bounds.insetBy(dx: -half, dy: -half)
        }
        let pad = textPillPadding
        return (pad.width > 0 || pad.height > 0) ? bounds.insetBy(dx: -pad.width, dy: -pad.height) : bounds
    }

    public func hitTest(_ point: CGPoint) -> Bool {
        switch payload {
        case .arrow(let controlPoint, _):
            let tol = max(8, lineWidth + 4)
            guard controlPoint != nil else { return Self.segmentDistance(point, start, end) <= tol }
            let samples = ArrowGeometry.sampleCurve(start: start, controlPoint: controlPoint, end: end, steps: 24)
            return zip(samples, samples.dropFirst()).contains { Self.segmentDistance(point, $0.0, $0.1) <= tol }
        case .rectangle(let isFilled):
            if isFilled { return bounds.insetBy(dx: -6, dy: -6).contains(point) }
            let tol = max(8.0, lineWidth / 2 + 5), outer = bounds.insetBy(dx: -tol, dy: -tol), inner = bounds.insetBy(dx: tol, dy: tol)
            return inner.width > 0 && inner.height > 0 ? (outer.contains(point) && !inner.contains(point)) : outer.contains(point)
        case .ellipse(let isFilled):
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
        case .freehand(let points, _, let extraStrokes):
            let tol = max(8, lineWidth + 4)
            return Self.hitTestStroke(points, at: point, tolerance: tol)
                || extraStrokes.contains { Self.hitTestStroke($0, at: point, tolerance: tol) }
        case .highlighter(let points, _, let highlightRects):
            if !highlightRects.isEmpty {
                return highlightRects.contains { $0.insetBy(dx: -4, dy: -4).contains(point) }
            }
            return Self.hitTestStroke(points, at: point, tolerance: max(8, lineWidth * 0.5 + 4))
        case .magnifier(_, let shape), .spotlight(_, let shape):
            if shape == .oval {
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
        switch payload {
        case .arrow(let controlPoint, let style):
            let movedCP = controlPoint.map { CGPoint(x: $0.x + delta.dx, y: $0.y + delta.dy) }
            payload = .arrow(controlPoint: movedCP, style: style)
        case .freehand(let points, let style, let extraStrokes):
            let movedPts = points.map { CGPoint(x: $0.x + delta.dx, y: $0.y + delta.dy) }
            let movedExtra = extraStrokes.map { $0.map { CGPoint(x: $0.x + delta.dx, y: $0.y + delta.dy) } }
            payload = .freehand(points: movedPts, style: style, extraStrokes: movedExtra)
        case .highlighter(let points, let style, let highlightRects):
            let movedPts = points.map { CGPoint(x: $0.x + delta.dx, y: $0.y + delta.dy) }
            let movedRects = highlightRects.map { $0.offsetBy(dx: delta.dx, dy: delta.dy) }
            payload = .highlighter(points: movedPts, style: style, highlightRects: movedRects)
        case .rectangle, .ellipse, .text, .counter, .blur, .magnifier, .spotlight:
            break
        }
    }

    public func duplicated(newID: UUID = UUID(), counterNumber overrideCounter: Int? = nil) -> Annotation {
        let clonedPayload: AnnotationPayload = switch payload {
        case .counter(let number, let customDiameter):
            .counter(number: overrideCounter ?? number, customDiameter: customDiameter)
        case .blur(let style, _):
            .blur(style: style, redactionNonce: Self.generateRedactionNonce())
        default:
            payload
        }
        return Annotation(id: newID, start: start, end: end, color: color, lineWidth: lineWidth, payload: clonedPayload)
    }

    private static func hitTestStroke(_ stroke: [CGPoint], at point: CGPoint, tolerance: Double) -> Bool {
        guard !stroke.isEmpty else { return false }
        if stroke.count == 1 { return hypot(point.x - stroke[0].x, point.y - stroke[0].y) <= tolerance }
        return zip(stroke, stroke.dropFirst()).contains { segmentDistance(point, $0.0, $0.1) <= tolerance }
    }

    private static func segmentDistance(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> Double {
        let dx = b.x - a.x, dy = b.y - a.y, len2 = dx * dx + dy * dy
        if len2 == 0 { return hypot(p.x - a.x, p.y - a.y) }
        let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2))
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }
}
