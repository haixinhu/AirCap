import CoreGraphics
import Foundation

extension Annotation: Codable {
    private enum CodingKeys: String, CodingKey {
        // Canonical typed schema keys
        case id, start, end, color, lineWidth, payload
        // Legacy flat JSON schema keys (read-only migration fallback)
        case kind
        case text, textSize, textBackground, textBoxWidth
        case points, extraStrokes, freehandStyle, highlightRects
        case dimOpacity, magnification, effectShape
        case counterNumber, counterCustomDiameter
        case isFilled, controlPoint, arrowStyle
        case blurStyle, redactionNonce
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(start, forKey: .start)
        try container.encode(end, forKey: .end)
        try container.encode(color, forKey: .color)
        try container.encode(lineWidth, forKey: .lineWidth)
        try container.encode(payload, forKey: .payload)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(UUID.self, forKey: .id)
        let start = try container.decode(CGPoint.self, forKey: .start)
        let end = try container.decode(CGPoint.self, forKey: .end)
        let color = try container.decodeIfPresent(RGBAColor.self, forKey: .color) ?? .red
        let lineWidth = try container.decodeIfPresent(Double.self, forKey: .lineWidth) ?? 4

        if container.contains(.payload) {
            let payload = try container.decode(AnnotationPayload.self, forKey: .payload)
            self.init(id: id, start: start, end: end, color: color, lineWidth: lineWidth, payload: payload)
            return
        }

        // Legacy flat JSON migration: decode strictly the fields belonging to `kind`,
        // dropping any cross-kind garbage so invalid states cannot survive decoding.
        let kind = try container.decode(AnnotationKind.self, forKey: .kind)
        let payload: AnnotationPayload
        switch kind {
        case .rectangle:
            let isFilled = try container.decodeIfPresent(Bool.self, forKey: .isFilled) ?? false
            payload = .rectangle(isFilled: isFilled)
        case .ellipse:
            let isFilled = try container.decodeIfPresent(Bool.self, forKey: .isFilled) ?? false
            payload = .ellipse(isFilled: isFilled)
        case .arrow:
            let controlPoint = try container.decodeIfPresent(CGPoint.self, forKey: .controlPoint)
            let arrowStyle = try container.decodeIfPresent(ArrowStyle.self, forKey: .arrowStyle) ?? .openChevron
            payload = .arrow(controlPoint: controlPoint, style: arrowStyle)
        case .freehand:
            let points = try container.decodeIfPresent([CGPoint].self, forKey: .points) ?? []
            let style = try container.decodeIfPresent(FreehandStrokeStyle.self, forKey: .freehandStyle) ?? .smooth
            let extraStrokes = try container.decodeIfPresent([[CGPoint]].self, forKey: .extraStrokes) ?? []
            payload = .freehand(points: points, style: style, extraStrokes: extraStrokes)
        case .highlighter:
            let points = try container.decodeIfPresent([CGPoint].self, forKey: .points) ?? []
            let style = try container.decodeIfPresent(FreehandStrokeStyle.self, forKey: .freehandStyle) ?? .smooth
            let highlightRects = try container.decodeIfPresent([CGRect].self, forKey: .highlightRects) ?? []
            payload = .highlighter(points: points, style: style, highlightRects: highlightRects)
        case .text:
            let text = try container.decodeIfPresent(String.self, forKey: .text) ?? ""
            let size = try container.decodeIfPresent(Double.self, forKey: .textSize) ?? 24
            let background = try container.decodeIfPresent(RGBAColor.self, forKey: .textBackground)
            let boxWidth = try container.decodeIfPresent(Double.self, forKey: .textBoxWidth)
            payload = .text(text: text, size: size, background: background, boxWidth: boxWidth)
        case .counter:
            let number = try container.decodeIfPresent(Int.self, forKey: .counterNumber) ?? 1
            let customDiameter = try container.decodeIfPresent(Double.self, forKey: .counterCustomDiameter)
            payload = .counter(number: number, customDiameter: customDiameter)
        case .blur:
            let style = try container.decodeIfPresent(BlurStyle.self, forKey: .blurStyle) ?? .cleanMatte
            let nonce = try container.decodeIfPresent(UInt64.self, forKey: .redactionNonce) ?? Self.generateRedactionNonce()
            payload = .blur(style: style, redactionNonce: nonce)
        case .magnifier:
            let magnification = try container.decodeIfPresent(Double.self, forKey: .magnification) ?? 2.0
            let shape = try container.decodeIfPresent(EffectShape.self, forKey: .effectShape) ?? .oval
            payload = .magnifier(magnification: magnification, shape: shape)
        case .spotlight:
            let dimOpacity = try container.decodeIfPresent(Double.self, forKey: .dimOpacity) ?? 0.55
            let shape = try container.decodeIfPresent(EffectShape.self, forKey: .effectShape) ?? .roundedRect
            payload = .spotlight(dimOpacity: dimOpacity, shape: shape)
        }

        self.init(id: id, start: start, end: end, color: color, lineWidth: lineWidth, payload: payload)
    }
}
