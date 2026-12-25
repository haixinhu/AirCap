import CoreFoundationKit
import CoreGraphics
import Foundation
import ImageProcessingKit
import Testing
@testable import AnnotationEditorKit

private struct Step5SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) { self.state = seed }

    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    mutating func nextDouble(in range: ClosedRange<Double>) -> Double {
        let unit = Double(nextUInt64() >> 11) / Double(1 << 53)
        return range.lowerBound + unit * (range.upperBound - range.lowerBound)
    }

    mutating func nextInt(in range: ClosedRange<Int>) -> Int {
        let span = UInt64(range.upperBound - range.lowerBound + 1)
        return range.lowerBound + Int(nextUInt64() % span)
    }

    mutating func nextBool() -> Bool { (nextUInt64() & 1) == 1 }

    mutating func pick<T>(_ items: [T]) -> T { items[nextInt(in: 0...(items.count - 1))] }
}

private func makeRichTestCanvas(width: Int, height: Int) throws -> CGImage {
    let cs = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let ctx = try #require(CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    // Left half: crisp light document page with black text-like strokes
    ctx.setFillColor(CGColor(srgbRed: 0.97, green: 0.97, blue: 0.98, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
    ctx.setFillColor(CGColor(srgbRed: 0.08, green: 0.09, blue: 0.11, alpha: 1))
    for row in stride(from: 24, to: height - 24, by: 28) {
        ctx.fill(CGRect(x: 18, y: row, width: width / 2 - 42, height: 6))
    }

    // Right half: dark IDE surface with vibrant color accents and light strokes
    ctx.setFillColor(CGColor(srgbRed: 0.12, green: 0.13, blue: 0.15, alpha: 1))
    ctx.fill(CGRect(x: width / 2, y: 0, width: width - width / 2, height: height))
    ctx.setFillColor(CGColor(srgbRed: 0.92, green: 0.94, blue: 0.98, alpha: 1))
    for row in stride(from: 24, to: height - 24, by: 28) {
        ctx.fill(CGRect(x: width / 2 + 18, y: row, width: width / 2 - 42, height: 6))
    }
    ctx.setFillColor(CGColor(srgbRed: 0.16, green: 0.52, blue: 0.96, alpha: 1))
    ctx.fill(CGRect(x: width / 2 + 24, y: height / 2 - 30, width: 64, height: 48))
    ctx.setFillColor(CGColor(srgbRed: 0.95, green: 0.36, blue: 0.24, alpha: 1))
    ctx.fill(CGRect(x: 42, y: height / 2 - 20, width: 52, height: 36))

    return try #require(ctx.makeImage())
}

private func comparePixels(_ lhs: CGImage, _ rhs: CGImage) throws -> (maxChannelDiff: Int, diffPixels: Int, totalPixels: Int) {
    #expect(lhs.width == rhs.width && lhs.height == rhs.height)
    #expect(lhs.bitsPerComponent == rhs.bitsPerComponent)
    #expect(lhs.bytesPerRow == rhs.bytesPerRow)
    let lhsData = try #require(lhs.dataProvider?.data)
    let rhsData = try #require(rhs.dataProvider?.data)
    let lhsPtr = try #require(CFDataGetBytePtr(lhsData))
    let rhsPtr = try #require(CFDataGetBytePtr(rhsData))
    let width = lhs.width
    let height = lhs.height
    let bpr = lhs.bytesPerRow

    var maxDiff = 0
    var diffPixels = 0
    for y in 0..<height {
        let rowOff = y * bpr
        for x in 0..<width {
            let off = rowOff + x * 4
            var pixelChanged = false
            for c in 0..<4 {
                let d = abs(Int(lhsPtr[off + c]) - Int(rhsPtr[off + c]))
                if d > maxDiff { maxDiff = d }
                if d > 0 { pixelChanged = true }
            }
            if pixelChanged { diffPixels += 1 }
        }
    }
    return (maxDiff, diffPixels, width * height)
}

@Suite("TypedAnnotationPayloadAndRenderSplitTests", .serialized)
struct TypedAnnotationPayloadAndRenderSplitTests {
    @Test("200-trial property test: cross-kind writes NEVER pollute unrelated AnnotationPayload cases")
    func property200TrialsCrossKindWriteIsolation() {
        var rng = Step5SplitMix64(seed: 0x57E9_0005)
        let allKinds = AnnotationKind.allCases
        var totalCrossKindWrites = 0
        var totalPollutions = 0

        for trial in 0..<200 {
            let kind = allKinds[trial % allKinds.count]
            let start = CGPoint(x: rng.nextDouble(in: 10...120), y: rng.nextDouble(in: 10...120))
            let end = CGPoint(x: start.x + rng.nextDouble(in: 24...110), y: start.y + rng.nextDouble(in: 24...110))
            let color = RGBAColor(
                red: rng.nextDouble(in: 0...1),
                green: rng.nextDouble(in: 0...1),
                blue: rng.nextDouble(in: 0...1)
            )
            let pA = CGPoint(x: rng.nextDouble(in: 10...200), y: rng.nextDouble(in: 10...200))
            let pB = CGPoint(x: rng.nextDouble(in: 10...200), y: rng.nextDouble(in: 10...200))
            let rectA = CGRect(x: start.x, y: start.y, width: 60, height: 18)

            let payload: AnnotationPayload = switch kind {
            case .rectangle:
                .rectangle(isFilled: rng.nextBool())
            case .ellipse:
                .ellipse(isFilled: rng.nextBool())
            case .arrow:
                .arrow(controlPoint: rng.nextBool() ? pA : nil, style: rng.pick(ArrowStyle.allCases))
            case .freehand:
                .freehand(
                    points: [start, pA, end],
                    style: rng.nextBool() ? .smooth : .crispPolyline,
                    extraStrokes: rng.nextBool() ? [[pA, pB]] : []
                )
            case .highlighter:
                .highlighter(
                    points: [start, end],
                    style: rng.nextBool() ? .smooth : .crispPolyline,
                    highlightRects: rng.nextBool() ? [rectA] : []
                )
            case .text:
                .text(
                    text: "Sample-\(trial)",
                    size: rng.nextDouble(in: 12...48),
                    background: rng.nextBool() ? color : nil,
                    boxWidth: rng.nextBool() ? rng.nextDouble(in: 80...240) : nil
                )
            case .counter:
                .counter(
                    number: rng.nextInt(in: 1...99),
                    customDiameter: rng.nextBool() ? rng.nextDouble(in: 24...56) : nil
                )
            case .blur:
                .blur(style: rng.pick(BlurStyle.allCases), redactionNonce: rng.nextUInt64() | 1)
            case .magnifier:
                .magnifier(magnification: rng.nextDouble(in: 1.5...4.0), shape: rng.nextBool() ? .oval : .roundedRect)
            case .spotlight:
                .spotlight(dimOpacity: rng.nextDouble(in: 0.2...0.85), shape: rng.nextBool() ? .oval : .roundedRect)
            }

            var ann = Annotation(start: start, end: end, color: color, lineWidth: 4, payload: payload)
            let baselinePayload = ann.payload
            #expect(ann.kind == kind)

            // Perform EVERY cross-kind mutation that does NOT belong to `kind`
            if kind != .rectangle && kind != .ellipse {
                ann.isFilled = true; totalCrossKindWrites += 1
                #expect(ann.isFilled == false)
            }
            if kind != .arrow {
                ann.controlPoint = CGPoint(x: 999, y: 888); totalCrossKindWrites += 1
                ann.arrowStyle = .tapered; totalCrossKindWrites += 1
                #expect(ann.controlPoint == nil)
                #expect(ann.arrowStyle == .openChevron)
            }
            if kind != .freehand && kind != .highlighter {
                ann.points = [CGPoint(x: 1, y: 2), CGPoint(x: 3, y: 4)]; totalCrossKindWrites += 1
                ann.freehandStyle = .crispPolyline; totalCrossKindWrites += 1
                #expect(ann.points.isEmpty)
                #expect(ann.freehandStyle == .smooth)
            }
            if kind != .freehand {
                ann.extraStrokes = [[CGPoint(x: 7, y: 8)]]; totalCrossKindWrites += 1
                #expect(ann.extraStrokes.isEmpty)
            }
            if kind != .highlighter {
                ann.highlightRects = [CGRect(x: 5, y: 5, width: 50, height: 20)]; totalCrossKindWrites += 1
                #expect(ann.highlightRects.isEmpty)
                #expect(ann.isPositionLocked == false)
            }
            if kind != .text {
                ann.text = "POLLUTED"; totalCrossKindWrites += 1
                ann.textSize = 77; totalCrossKindWrites += 1
                ann.textBackground = RGBAColor(red: 0.1, green: 0.2, blue: 0.3); totalCrossKindWrites += 1
                ann.textBoxWidth = 321; totalCrossKindWrites += 1
                #expect(ann.text.isEmpty)
                #expect(ann.textSize == 24)
                #expect(ann.textBackground == nil)
                #expect(ann.textBoxWidth == nil)
            }
            if kind != .counter {
                ann.counterNumber = 88; totalCrossKindWrites += 1
                ann.counterCustomDiameter = 64; totalCrossKindWrites += 1
                #expect(ann.counterNumber == 1)
                #expect(ann.counterCustomDiameter == nil)
            }
            if kind != .blur {
                ann.blurStyle = .syntheticMosaic; totalCrossKindWrites += 1
                ann.redactionNonce = 0xDEAD_BEEF; totalCrossKindWrites += 1
                #expect(ann.blurStyle == .cleanMatte)
                #expect(ann.redactionNonce == 0)
            }
            if kind != .magnifier {
                ann.magnification = 3.75; totalCrossKindWrites += 1
                #expect(ann.magnification == 2.0)
            }
            if kind != .spotlight {
                ann.dimOpacity = 0.91; totalCrossKindWrites += 1
                #expect(ann.dimOpacity == 0.55)
            }
            if kind != .magnifier && kind != .spotlight {
                ann.effectShape = .oval; totalCrossKindWrites += 1
                #expect(ann.effectShape == .roundedRect)
            }

            if ann.payload != baselinePayload {
                totalPollutions += 1
            }
            #expect(ann.payload == baselinePayload)

            // Same-kind setter preserves payload; different-kind setter transitions cleanly with zero stale fields
            ann.kind = kind
            #expect(ann.payload == baselinePayload)

            let nextKind = allKinds[(trial + 1) % allKinds.count]
            ann.kind = nextKind
            #expect(ann.kind == nextKind)
            if nextKind == .blur {
                #expect(ann.redactionNonce != 0)
            }
        }

        #expect(totalCrossKindWrites >= 2_500)
        #expect(totalPollutions == 0)
        print("[arch-step5-after] payload_isolation trials=200 cross_kind_writes=\(totalCrossKindWrites) pollutions=\(totalPollutions)")
    }

    @Test("Codable round-trip of canonical typed JSON AND legacy flat JSON migration dropping cross-kind garbage")
    func codableTypedAndLegacyFlatJSONMigration() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let samples: [Annotation] = [
            Annotation(start: CGPoint(x: 10, y: 20), end: CGPoint(x: 90, y: 70), color: .red, lineWidth: 3, payload: .rectangle(isFilled: true)),
            Annotation(start: CGPoint(x: 15, y: 25), end: CGPoint(x: 85, y: 75), color: RGBAColor(red: 0.1, green: 0.5, blue: 0.9), lineWidth: 5, payload: .ellipse(isFilled: false)),
            Annotation(start: CGPoint(x: 20, y: 30), end: CGPoint(x: 140, y: 90), color: .red, lineWidth: 4, payload: .arrow(controlPoint: CGPoint(x: 80, y: 12), style: .tapered)),
            Annotation(start: CGPoint(x: 12, y: 12), end: CGPoint(x: 64, y: 64), color: .red, lineWidth: 3, payload: .freehand(points: [CGPoint(x: 12, y: 12), CGPoint(x: 40, y: 30), CGPoint(x: 64, y: 64)], style: .crispPolyline, extraStrokes: [[CGPoint(x: 64, y: 12), CGPoint(x: 12, y: 64)]])),
            Annotation(start: CGPoint(x: 20, y: 40), end: CGPoint(x: 160, y: 60), color: RGBAColor(red: 1.0, green: 0.92, blue: 0.2), lineWidth: 22, payload: .highlighter(points: [CGPoint(x: 20, y: 50), CGPoint(x: 160, y: 50)], style: .crispPolyline, highlightRects: [CGRect(x: 20, y: 40, width: 140, height: 20)])),
            Annotation(start: CGPoint(x: 30, y: 40), end: CGPoint(x: 180, y: 76), color: RGBAColor(red: 0.2, green: 0.4, blue: 0.95), lineWidth: 4, payload: .text(text: "Algebraic", size: 22, background: RGBAColor(red: 0.2, green: 0.4, blue: 0.95), boxWidth: 150)),
            Annotation(start: CGPoint(x: 40, y: 40), end: CGPoint(x: 76, y: 76), color: .red, lineWidth: 4, payload: .counter(number: 7, customDiameter: 36)),
            Annotation(start: CGPoint(x: 50, y: 50), end: CGPoint(x: 150, y: 120), color: .red, lineWidth: 4, payload: .blur(style: .syntheticMosaic, redactionNonce: 0x1234_5678_9ABC_DEF0)),
            Annotation(start: CGPoint(x: 60, y: 60), end: CGPoint(x: 140, y: 140), color: .red, lineWidth: 4, payload: .magnifier(magnification: 2.75, shape: .oval)),
            Annotation(start: CGPoint(x: 70, y: 70), end: CGPoint(x: 190, y: 150), color: .red, lineWidth: 4, payload: .spotlight(dimOpacity: 0.65, shape: .roundedRect))
        ]
        #expect(Set(samples.map(\.kind)).count == AnnotationKind.allCases.count)

        // 1. Canonical typed JSON round-trip for all 10 cases
        for sample in samples {
            let data = try encoder.encode(sample)
            let jsonObj = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(jsonObj["payload"] != nil)
            #expect(jsonObj["kind"] == nil)

            let decoded = try decoder.decode(Annotation.self, from: data)
            #expect(decoded == sample)
            #expect(decoded.payload == sample.payload)
        }

        // 2. Legacy flat JSON migration across all 10 kinds (with cross-kind garbage injected)
        let id = UUID()
        let legacyFixtures: [(AnnotationKind, [String: Any], (Annotation) -> Bool)] = [
            (.rectangle, ["isFilled": true, "text": "LEAK", "counterNumber": 99], {
                $0.payload == .rectangle(isFilled: true) && $0.text.isEmpty && $0.counterNumber == 1
            }),
            (.ellipse, ["isFilled": false, "blurStyle": "syntheticMosaic"], {
                $0.payload == .ellipse(isFilled: false) && $0.blurStyle == .cleanMatte
            }),
            (.arrow, ["controlPoint": [60, 15], "arrowStyle": "tapered", "dimOpacity": 0.9], {
                $0.payload == .arrow(controlPoint: CGPoint(x: 60, y: 15), style: .tapered) && $0.dimOpacity == 0.55
            }),
            (.freehand, ["points": [[10, 10], [50, 50]], "freehandStyle": "crispPolyline", "extraStrokes": [[[50, 10], [10, 50]]], "highlightRects": [[[0, 0], [10, 10]]]], {
                $0.payload == .freehand(points: [CGPoint(x: 10, y: 10), CGPoint(x: 50, y: 50)], style: .crispPolyline, extraStrokes: [[CGPoint(x: 50, y: 10), CGPoint(x: 10, y: 50)]]) && $0.highlightRects.isEmpty
            }),
            (.highlighter, ["points": [[10, 20], [90, 20]], "freehandStyle": "smooth", "highlightRects": [[[10, 12], [80, 16]]], "extraStrokes": [[[1, 1], [2, 2]]]], {
                $0.payload == .highlighter(points: [CGPoint(x: 10, y: 20), CGPoint(x: 90, y: 20)], style: .smooth, highlightRects: [CGRect(x: 10, y: 12, width: 80, height: 16)]) && $0.extraStrokes.isEmpty && $0.isPositionLocked
            }),
            (.text, ["text": "LegacyText", "textSize": 28, "textBackground": ["red": 0.1, "green": 0.2, "blue": 0.3, "alpha": 1.0], "textBoxWidth": 180, "isFilled": true], {
                $0.payload == .text(text: "LegacyText", size: 28, background: RGBAColor(red: 0.1, green: 0.2, blue: 0.3), boxWidth: 180) && $0.isFilled == false
            }),
            (.counter, ["counterNumber": 5, "counterCustomDiameter": 40, "magnification": 3.5], {
                $0.payload == .counter(number: 5, customDiameter: 40) && $0.magnification == 2.0
            }),
            (.blur, ["blurStyle": "syntheticMosaic", "redactionNonce": 424242, "text": "SECRET"], {
                $0.payload == .blur(style: .syntheticMosaic, redactionNonce: 424242) && $0.text.isEmpty
            }),
            (.magnifier, ["magnification": 3.0, "effectShape": "oval", "dimOpacity": 0.88], {
                $0.payload == .magnifier(magnification: 3.0, shape: .oval) && $0.dimOpacity == 0.55
            }),
            (.spotlight, ["dimOpacity": 0.42, "effectShape": "roundedRect", "magnification": 4.0], {
                $0.payload == .spotlight(dimOpacity: 0.42, shape: .roundedRect) && $0.magnification == 2.0
            })
        ]

        for (kind, extraFields, predicate) in legacyFixtures {
            var dict: [String: Any] = [
                "id": id.uuidString,
                "kind": kind.rawValue,
                "start": [10, 20],
                "end": [110, 80],
                "color": ["red": 0.95, "green": 0.2, "blue": 0.2, "alpha": 1.0],
                "lineWidth": 4.0
            ]
            for (k, v) in extraFields { dict[k] = v }
            let jsonData = try JSONSerialization.data(withJSONObject: dict)
            let decoded = try decoder.decode(Annotation.self, from: jsonData)
            #expect(decoded.id == id)
            #expect(decoded.kind == kind)
            #expect(predicate(decoded))
        }

        // 3. Sparse legacy blur JSON without redactionNonce auto-generates a non-zero nonce
        let sparseBlur: [String: Any] = [
            "id": UUID().uuidString,
            "kind": "blur",
            "start": [10, 10],
            "end": [80, 60]
        ]
        let decodedSparseBlur = try decoder.decode(Annotation.self, from: try JSONSerialization.data(withJSONObject: sparseBlur))
        #expect(decodedSparseBlur.kind == .blur)
        #expect(decodedSparseBlur.blurStyle == .cleanMatte)
        #expect(decodedSparseBlur.redactionNonce != 0)

        print("[arch-step5-after] codable_roundtrip typed=10/10 legacy_flat=10/10 garbage_stripped=10/10")
    }

    @Test("Pixel-identical rendering (maxChannelDiff == 0) between typedAnnotationEnabled=true and =false rollback across all 10 kinds")
    func pixelIdenticalRenderingAcrossAll10KindsAndRollbackFlag() throws {
        if ProcessInfo.processInfo.environment[ArchitectureFlags.typedAnnotationKey] == nil {
            #expect(ArchitectureFlags.typedAnnotationEnabled == true)
        }
        let canvas = try makeRichTestCanvas(width: 480, height: 320)

        let perKindCases: [(String, [Annotation])] = [
            ("rectangle_stroked_and_filled", [
                Annotation(start: CGPoint(x: 20, y: 20), end: CGPoint(x: 140, y: 90), color: .red, lineWidth: 4, payload: .rectangle(isFilled: false)),
                Annotation(start: CGPoint(x: 160, y: 20), end: CGPoint(x: 260, y: 90), color: RGBAColor(red: 0.98, green: 0.98, blue: 0.98), lineWidth: 4, payload: .rectangle(isFilled: true))
            ]),
            ("ellipse_stroked_and_filled", [
                Annotation(start: CGPoint(x: 30, y: 110), end: CGPoint(x: 150, y: 190), color: RGBAColor(red: 0.15, green: 0.55, blue: 0.95), lineWidth: 4, payload: .ellipse(isFilled: false)),
                Annotation(start: CGPoint(x: 170, y: 110), end: CGPoint(x: 270, y: 190), color: RGBAColor(red: 0.95, green: 0.45, blue: 0.15), lineWidth: 4, payload: .ellipse(isFilled: true))
            ]),
            ("arrow_straight_and_curved", [
                Annotation(start: CGPoint(x: 30, y: 220), end: CGPoint(x: 180, y: 260), color: .red, lineWidth: 4.5, payload: .arrow(controlPoint: nil, style: .openChevron)),
                Annotation(start: CGPoint(x: 210, y: 260), end: CGPoint(x: 420, y: 220), color: RGBAColor(red: 0.95, green: 0.85, blue: 0.1), lineWidth: 5, payload: .arrow(controlPoint: CGPoint(x: 315, y: 165), style: .tapered))
            ]),
            ("freehand_smooth_and_polyline_multi", [
                Annotation(start: CGPoint(x: 25, y: 40), end: CGPoint(x: 180, y: 120), color: RGBAColor(red: 0.85, green: 0.15, blue: 0.55), lineWidth: 4, payload: .freehand(points: [CGPoint(x: 25, y: 40), CGPoint(x: 70, y: 95), CGPoint(x: 130, y: 55), CGPoint(x: 180, y: 120)], style: .smooth, extraStrokes: [])),
                Annotation(start: CGPoint(x: 260, y: 40), end: CGPoint(x: 390, y: 110), color: RGBAColor(red: 0.98, green: 0.98, blue: 0.98), lineWidth: 3.5, payload: .freehand(points: [CGPoint(x: 260, y: 40), CGPoint(x: 390, y: 110)], style: .crispPolyline, extraStrokes: [[CGPoint(x: 390, y: 40), CGPoint(x: 260, y: 110)]]))
            ]),
            ("highlighter_light_dark_snapped_and_freehand", [
                Annotation(start: CGPoint(x: 18, y: 50), end: CGPoint(x: 190, y: 74), color: RGBAColor(red: 1.0, green: 0.92, blue: 0.22), lineWidth: 20, payload: .highlighter(points: [], style: .crispPolyline, highlightRects: [CGRect(x: 18, y: 48, width: 172, height: 18), CGRect(x: 18, y: 76, width: 120, height: 18)])),
                Annotation(start: CGPoint(x: 260, y: 60), end: CGPoint(x: 440, y: 60), color: RGBAColor(red: 0.35, green: 0.85, blue: 1.0), lineWidth: 24, payload: .highlighter(points: [CGPoint(x: 260, y: 60), CGPoint(x: 350, y: 66), CGPoint(x: 440, y: 60)], style: .smooth, highlightRects: []))
            ]),
            ("text_plain_and_pill", [
                Annotation(start: CGPoint(x: 25, y: 130), end: CGPoint(x: 200, y: 164), color: .red, lineWidth: 4, payload: .text(text: "Plain Label", size: 22, background: nil, boxWidth: nil)),
                Annotation(start: CGPoint(x: 260, y: 130), end: CGPoint(x: 440, y: 164), color: RGBAColor(red: 0.98, green: 0.82, blue: 0.12), lineWidth: 4, payload: .text(text: "Pill Badge", size: 20, background: RGBAColor(red: 0.98, green: 0.82, blue: 0.12), boxWidth: 180))
            ]),
            ("counter_default_and_custom", [
                Annotation(start: CGPoint(x: 40, y: 200), end: CGPoint(x: 76, y: 236), color: .red, lineWidth: 4, payload: .counter(number: 1, customDiameter: nil)),
                Annotation(start: CGPoint(x: 110, y: 200), end: CGPoint(x: 152, y: 242), color: RGBAColor(red: 1.0, green: 0.95, blue: 0.25), lineWidth: 4, payload: .counter(number: 12, customDiameter: 42))
            ]),
            ("blur_cleanMatte_and_syntheticMosaic", [
                Annotation(start: CGPoint(x: 20, y: 20), end: CGPoint(x: 160, y: 110), color: .red, lineWidth: 4, payload: .blur(style: .cleanMatte, redactionNonce: 0x1111_2222)),
                Annotation(start: CGPoint(x: 260, y: 20), end: CGPoint(x: 420, y: 110), color: .red, lineWidth: 4, payload: .blur(style: .syntheticMosaic, redactionNonce: 0x3333_4444))
            ]),
            ("magnifier_oval_and_roundedRect", [
                Annotation(start: CGPoint(x: 40, y: 140), end: CGPoint(x: 140, y: 240), color: .red, lineWidth: 4, payload: .magnifier(magnification: 2.2, shape: .oval)),
                Annotation(start: CGPoint(x: 280, y: 140), end: CGPoint(x: 390, y: 240), color: .red, lineWidth: 4, payload: .magnifier(magnification: 3.0, shape: .roundedRect))
            ]),
            ("spotlight_oval_and_roundedRect", [
                Annotation(start: CGPoint(x: 35, y: 40), end: CGPoint(x: 185, y: 130), color: .red, lineWidth: 4, payload: .spotlight(dimOpacity: 0.55, shape: .roundedRect)),
                Annotation(start: CGPoint(x: 280, y: 150), end: CGPoint(x: 430, y: 270), color: .red, lineWidth: 4, payload: .spotlight(dimOpacity: 0.65, shape: .oval))
            ])
        ]

        var globalMaxChannelDiff = 0
        var globalDiffPixels = 0
        var totalPixelsCompared = 0

        for (label, annotations) in perKindCases {
            let doc = AnnotationDocument(image: canvas, scale: 1.0, annotations: annotations)
            AnnotationRenderer.clearRenderCaches()
            let typedImg = try #require(ArchitectureFlags.withOverrides([ArchitectureFlags.typedAnnotationKey: true]) {
                AnnotationRenderer.render(document: doc)
            })
            AnnotationRenderer.clearRenderCaches()
            let legacyImg = try #require(ArchitectureFlags.withOverrides([ArchitectureFlags.typedAnnotationKey: false]) {
                AnnotationRenderer.render(document: doc)
            })

            let cmp = try comparePixels(typedImg, legacyImg)
            globalMaxChannelDiff = max(globalMaxChannelDiff, cmp.maxChannelDiff)
            globalDiffPixels += cmp.diffPixels
            totalPixelsCompared += cmp.totalPixels
            #expect(cmp.maxChannelDiff == 0, "Expected maxChannelDiff == 0 for \(label), got \(cmp.maxChannelDiff)")
            #expect(cmp.diffPixels == 0, "Expected 0 differing pixels for \(label), got \(cmp.diffPixels)")
        }

        // Combined full-scene document containing ALL 10 kinds + backdrop + overlapping blur/magnifier/highlighter
        let allAnnotations = perKindCases.flatMap(\.1)
        let backdrop = BackdropPalette.config(
            for: .oceanTeal,
            image: canvas,
            padding: 24,
            logicalSize: CGSize(width: 480, height: 320),
            outerRounded: true
        )
        let combinedDoc = AnnotationDocument(image: canvas, scale: 1.0, annotations: allAnnotations, backdrop: backdrop)
        AnnotationRenderer.clearRenderCaches()
        let combinedTyped = try #require(ArchitectureFlags.withOverrides([ArchitectureFlags.typedAnnotationKey: true]) {
            AnnotationRenderer.render(document: combinedDoc)
        })
        AnnotationRenderer.clearRenderCaches()
        let combinedLegacy = try #require(ArchitectureFlags.withOverrides([ArchitectureFlags.typedAnnotationKey: false]) {
            AnnotationRenderer.render(document: combinedDoc)
        })
        let combinedCmp = try comparePixels(combinedTyped, combinedLegacy)
        globalMaxChannelDiff = max(globalMaxChannelDiff, combinedCmp.maxChannelDiff)
        globalDiffPixels += combinedCmp.diffPixels
        totalPixelsCompared += combinedCmp.totalPixels
        #expect(combinedCmp.maxChannelDiff == 0)
        #expect(combinedCmp.diffPixels == 0)

        // Direct drawVectorOverlay (including rawHighlighterFill=true and selectedID non-nil) equivalence
        let selectedID = allAnnotations.first { $0.kind == .text }?.id
        let overlayRect = CGRect(x: 0, y: 0, width: 480, height: 320)
        let srgb = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let baseDoc = AnnotationDocument(image: canvas, scale: 1.0, annotations: allAnnotations)
        func renderOverlay(typed: Bool, rawHighlighterFill: Bool) throws -> CGImage {
            let ctx = try #require(CGContext(
                data: nil, width: 480, height: 320, bitsPerComponent: 8, bytesPerRow: 480 * 4,
                space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            AnnotationRenderer.clearRenderCaches()
            ArchitectureFlags.withOverrides([ArchitectureFlags.typedAnnotationKey: typed]) {
                AnnotationRenderer.drawVectorOverlay(
                    document: baseDoc,
                    in: overlayRect,
                    cg: ctx,
                    zoom: 1.0,
                    selectedID: selectedID,
                    layers: .all,
                    rawHighlighterFill: rawHighlighterFill
                )
            }
            return try #require(ctx.makeImage())
        }
        for rawFill in [false, true] {
            let ovTyped = try renderOverlay(typed: true, rawHighlighterFill: rawFill)
            let ovLegacy = try renderOverlay(typed: false, rawHighlighterFill: rawFill)
            let ovCmp = try comparePixels(ovTyped, ovLegacy)
            globalMaxChannelDiff = max(globalMaxChannelDiff, ovCmp.maxChannelDiff)
            globalDiffPixels += ovCmp.diffPixels
            totalPixelsCompared += ovCmp.totalPixels
            #expect(ovCmp.maxChannelDiff == 0)
            #expect(ovCmp.diffPixels == 0)
        }

        print("[arch-step5-after] pixel_equivalence kinds=10/10 combined_with_backdrop=true overlay_modes=2 maxChannelDiff=\(globalMaxChannelDiff) diffPixels=\(globalDiffPixels) totalPixels=\(totalPixelsCompared)")
    }
}
