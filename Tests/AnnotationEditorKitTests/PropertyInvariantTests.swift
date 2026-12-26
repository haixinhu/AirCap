import CoreGraphics
import Foundation
import ImageProcessingKit
import Testing
@testable import AnnotationEditorKit

private struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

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

    mutating func nextBool() -> Bool {
        (nextUInt64() & 1) == 1
    }

    mutating func pick<T>(_ items: [T]) -> T {
        items[nextInt(in: 0...(items.count - 1))]
    }
}

private func makeSolidCGImage(width: Int, height: Int) throws -> CGImage {
    let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )
    let graphics = try #require(context)
    graphics.setFillColor(CGColor(red: 0.92, green: 0.94, blue: 0.97, alpha: 1))
    graphics.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return try #require(graphics.makeImage())
}

// Property 1: Crop geometry containment, zero sub-pixel drift, backdrop adaptation, and invalid crop immutability
@Test
func property1_cropGeometryZeroDriftAndBackdropAdaptation() throws {
    var rng = SplitMix64(seed: 0xA11C_A901)

    for _ in 0..<200 {
        let scale = rng.pick([1.0, 2.0])
        let baseW = rng.nextInt(in: 120...420)
        let baseH = rng.nextInt(in: 90...320)
        let image = try makeSolidCGImage(width: baseW * Int(scale), height: baseH * Int(scale))

        let withBackdrop = rng.nextBool()
        let backdrop = withBackdrop
            ? BackdropPalette.config(
                for: .oceanTeal,
                image: image,
                padding: rng.nextDouble(in: 16...60),
                logicalSize: CGSize(width: baseW, height: baseH),
                outerRounded: true
            )
            : nil
        let oldInset = backdrop?.padding ?? 0
        let contentW = Double(baseW)
        let contentH = Double(baseH)

        let p0 = CGPoint(x: oldInset + rng.nextDouble(in: 5...(contentW - 5)), y: oldInset + rng.nextDouble(in: 5...(contentH - 5)))
        let p1 = CGPoint(x: oldInset + rng.nextDouble(in: 5...(contentW - 5)), y: oldInset + rng.nextDouble(in: 5...(contentH - 5)))
        let rectStart = CGPoint(x: oldInset + rng.nextDouble(in: 10...(contentW * 0.7)), y: oldInset + rng.nextDouble(in: 10...(contentH * 0.7)))
        let rectEnd = CGPoint(x: rectStart.x + 24, y: rectStart.y + 20)

        var doc = AnnotationDocument(
            image: image,
            scale: scale,
            annotations: [
                Annotation(kind: .freehand, start: p0, end: p1, points: [p0, p1]),
                Annotation(kind: .arrow, start: p0, end: p1),
                Annotation(kind: .rectangle, start: rectStart, end: rectEnd),
                Annotation(kind: .counter, start: CGPoint(x: oldInset + 20, y: oldInset + 20), end: CGPoint(x: oldInset + 52, y: oldInset + 52), counterNumber: 1)
            ],
            backdrop: backdrop
        )

        // Invalid crop must leave document completely unchanged
        let beforeInvalid = doc
        let invalidRect = CGRect(x: oldInset - 20, y: oldInset, width: 40, height: 40)
        #expect(throws: AnnotationDocumentError.self) {
            try doc.crop(to: invalidRect)
        }
        #expect(doc.annotations == beforeInvalid.annotations)
        #expect(doc.canvasSize == beforeInvalid.canvasSize)

        // Valid crop with fractional origin to test zero sub-pixel drift
        let cropX = oldInset + rng.nextDouble(in: 5.1...(contentW * 0.35))
        let cropY = oldInset + rng.nextDouble(in: 5.1...(contentH * 0.35))
        let cropW = rng.nextDouble(in: 30...(contentW * 0.5))
        let cropH = rng.nextDouble(in: 30...(contentH * 0.5))
        let cropRect = CGRect(x: cropX, y: cropY, width: cropW, height: cropH)

        try doc.crop(to: cropRect)

        let newContent = doc.contentBounds
        for ann in doc.annotations {
            if case .freehand(let points, _, _) = ann.payload {
                for pt in points {
                    #expect(pt.x >= newContent.minX - 1e-6 && pt.x <= newContent.maxX + 1e-6)
                    #expect(pt.y >= newContent.minY - 1e-6 && pt.y <= newContent.maxY + 1e-6)
                }
            } else if ann.kind == .arrow {
                #expect(ann.start.x >= newContent.minX - 1e-6 && ann.start.x <= newContent.maxX + 1e-6)
                #expect(ann.end.y >= newContent.minY - 1e-6 && ann.end.y <= newContent.maxY + 1e-6)
            }
        }

        if let adapted = doc.backdrop {
            let validRange = BackdropPalette.paddingRange(for: doc.baseCanvasSize)
            #expect(validRange.contains(adapted.padding))
            #expect(adapted.outerCornerRadius > adapted.cornerRadius)
        }
    }
}

// Property 2: 8-handle resize zero-jump, anchored opposite edge conservation, and reversibility
@Test
func property2_resizeZeroJumpAnchorConservationAndReversibility() {
    var rng = SplitMix64(seed: 0xA11C_A902)

    for _ in 0..<300 {
        let x = rng.nextDouble(in: 40...220)
        let y = rng.nextDouble(in: 40...220)
        let w = rng.nextDouble(in: 24...160)
        let h = rng.nextDouble(in: 24...160)
        let kind: AnnotationKind = rng.pick([.rectangle, .ellipse, .blur, .spotlight, .text])
        let pad = (kind == .text && rng.nextBool()) ? RGBAColor(red: 0.2, green: 0.5, blue: 0.9) : nil
        let ann = Annotation(
            kind: kind,
            start: CGPoint(x: x, y: y),
            end: CGPoint(x: x + w, y: y + h),
            text: "Test",
            textSize: 20,
            textBackground: pad
        )
        let orig = ann.bounds

        // 0px drag at exact handle point must not jump
        let handle = rng.pick(ResizeHandle.allCases)
        let handleVisualPt: CGPoint = switch handle {
        case .northWest: CGPoint(x: ann.visualBounds.minX, y: ann.visualBounds.minY)
        case .north: CGPoint(x: ann.visualBounds.midX, y: ann.visualBounds.minY)
        case .northEast: CGPoint(x: ann.visualBounds.maxX, y: ann.visualBounds.minY)
        case .east: CGPoint(x: ann.visualBounds.maxX, y: ann.visualBounds.midY)
        case .southEast: CGPoint(x: ann.visualBounds.maxX, y: ann.visualBounds.maxY)
        case .south: CGPoint(x: ann.visualBounds.midX, y: ann.visualBounds.maxY)
        case .southWest: CGPoint(x: ann.visualBounds.minX, y: ann.visualBounds.maxY)
        case .west: CGPoint(x: ann.visualBounds.minX, y: ann.visualBounds.midY)
        }
        let zeroMoved = AnnotationResizeGeometry.resizeFromVisualPoint(ann, handle: handle, to: handleVisualPt)
        #expect(abs(zeroMoved.bounds.minX - orig.minX) < 1e-6)
        #expect(abs(zeroMoved.bounds.minY - orig.minY) < 1e-6)
        #expect(abs(zeroMoved.bounds.maxX - orig.maxX) < 1e-6)
        #expect(abs(zeroMoved.bounds.maxY - orig.maxY) < 1e-6)

        // Dragging .west / .north / .northWest past opposite edge must preserve anchored maxX/maxY (Counterexample 1)
        let overshotX = orig.maxX + rng.nextDouble(in: 5...60)
        let overshotY = orig.maxY + rng.nextDouble(in: 5...60)
        let westOvershot = AnnotationResizeGeometry.resize(ann, handle: .west, to: CGPoint(x: overshotX, y: orig.midY))
        #expect(abs(westOvershot.bounds.maxX - orig.maxX) < 1e-6)
        #expect(westOvershot.bounds.width >= 4.0)

        let northOvershot = AnnotationResizeGeometry.resize(ann, handle: .north, to: CGPoint(x: orig.midX, y: overshotY))
        #expect(abs(northOvershot.bounds.maxY - orig.maxY) < 1e-6)
        #expect(northOvershot.bounds.height >= 4.0)

        let nwOvershot = AnnotationResizeGeometry.resize(ann, handle: .northWest, to: CGPoint(x: overshotX, y: overshotY))
        #expect(abs(nwOvershot.bounds.maxX - orig.maxX) < 1e-6)
        #expect(abs(nwOvershot.bounds.maxY - orig.maxY) < 1e-6)

        // Shrinking to floor and dragging back restores exact bounds for non-text shapes
        if kind != .text {
            let shrunk = AnnotationResizeGeometry.resize(ann, handle: .southEast, to: CGPoint(x: orig.minX + 1, y: orig.minY + 1))
            #expect(abs(shrunk.bounds.width - 4) < 1e-6 && abs(shrunk.bounds.height - 4) < 1e-6)
            let restored = AnnotationResizeGeometry.resize(shrunk, handle: .southEast, to: CGPoint(x: orig.maxX, y: orig.maxY))
            #expect(abs(restored.bounds.width - orig.width) < 1e-6)
            #expect(abs(restored.bounds.height - orig.height) < 1e-6)
        }
    }
}

// Property 3: Bounded undo/redo history algebraic invariants (Counterexample 6A)
@Test
func property3_boundedHistoryAlgebraicInvariants() throws {
    var rng = SplitMix64(seed: 0xA11C_A903)
    let maxCount = 12
    let maxBytes = 64 * 1024 * 1024
    let minRetained = 4
    var history = AnnotationHistory(maxCount: maxCount, maxUniqueImageBytes: maxBytes, minRetainedCount: minRetained)
    var current = AnnotationDocument(image: try makeSolidCGImage(width: 2048, height: 1024), scale: 1)

    for step in 0..<300 {
        let op = rng.nextInt(in: 0...9)
        if op <= 5 {
            let previous = current
            if rng.nextBool() {
                // Allocate distinct CGImage (~8MB each for 2048x1024)
                current = AnnotationDocument(image: try makeSolidCGImage(width: 2048, height: 1024), scale: 1)
            } else {
                current.annotations.append(
                    Annotation(kind: .rectangle, start: CGPoint(x: Double(step), y: 10), end: CGPoint(x: Double(step + 20), y: 40))
                )
            }
            history.push(previous)
            #expect(!history.canRedo)
            #expect(history.undoCount <= maxCount)
            #expect(history.redoCount <= maxCount)
            if history.undoCount + history.redoCount > minRetained {
                #expect(history.estimatedUniqueImageBytes <= maxBytes)
            }
        } else if op <= 7 {
            let expectedTop = current
            if let prev = history.undo(current: current) {
                current = prev
                #expect(history.canRedo)
                #expect(history.undoCount <= maxCount)
                #expect(history.redoCount <= maxCount)
                if history.undoCount + history.redoCount > minRetained {
                    #expect(history.estimatedUniqueImageBytes <= maxBytes)
                }
                if let redone = history.redo(current: current), rng.nextBool() {
                    #expect(redone.annotations == expectedTop.annotations)
                    current = redone
                    #expect(history.undoCount <= maxCount)
                    #expect(history.redoCount <= maxCount)
                    if history.undoCount + history.redoCount > minRetained {
                        #expect(history.estimatedUniqueImageBytes <= maxBytes)
                    }
                }
            }
        } else if op == 8 {
            if let next = history.redo(current: current) {
                current = next
                #expect(history.undoCount <= maxCount)
                #expect(history.redoCount <= maxCount)
                if history.undoCount + history.redoCount > minRetained {
                    #expect(history.estimatedUniqueImageBytes <= maxBytes)
                }
            }
        } else {
            history.clear()
            #expect(!history.canUndo && !history.canRedo)
            #expect(history.undoCount == 0 && history.redoCount == 0)
        }
    }
}

// Property 4: 4x clockwise rotation cyclic group R^4 = I and horizontal text preservation
@Test
func property4_rotationCyclicGroupAndHorizontalTextPreservation() throws {
    var rng = SplitMix64(seed: 0xA11C_A904)

    for _ in 0..<40 {
        let w = rng.nextInt(in: 120...260)
        let h = rng.nextInt(in: 80...220)
        let base = try makeSolidCGImage(width: w, height: h)
        let textAnn = Annotation(
            kind: .text,
            start: CGPoint(x: 20, y: 20),
            end: CGPoint(x: 110, y: 48),
            text: "Horizontal"
        )
        let arrowAnn = Annotation(
            kind: .arrow,
            start: CGPoint(x: rng.nextDouble(in: 10...Double(w - 10)), y: rng.nextDouble(in: 10...Double(h - 10))),
            end: CGPoint(x: rng.nextDouble(in: 10...Double(w - 10)), y: rng.nextDouble(in: 10...Double(h - 10)))
        )
        var doc = AnnotationDocument(image: base, scale: 1, annotations: [textAnn, arrowAnn])
        let origCanvas = doc.canvasSize
        let origArrowStart = arrowAnn.start
        let origArrowEnd = arrowAnn.end
        let origTextBounds = textAnn.bounds

        try doc.rotateClockwise()
        // Text annotation must remain wider than tall (horizontal) after 90-degree rotation
        #expect(abs(doc.annotations[0].bounds.width - origTextBounds.width) < 1e-6)
        #expect(abs(doc.annotations[0].bounds.height - origTextBounds.height) < 1e-6)

        for _ in 0..<3 {
            try doc.rotateClockwise()
        }
        #expect(doc.canvasSize == origCanvas)
        #expect(abs(doc.annotations[0].bounds.minX - origTextBounds.minX) < 1e-6)
        #expect(abs(doc.annotations[0].bounds.minY - origTextBounds.minY) < 1e-6)
        #expect(abs(doc.annotations[1].start.x - origArrowStart.x) < 1e-6)
        #expect(abs(doc.annotations[1].start.y - origArrowStart.y) < 1e-6)
        #expect(abs(doc.annotations[1].end.x - origArrowEnd.x) < 1e-6)
        #expect(abs(doc.annotations[1].end.y - origArrowEnd.y) < 1e-6)
    }
}

// Property 5: Full-gamut WCAG AA contrast >= 4.5:1 (Counterexample 3 regression)
@Test
func property5_wcagContrastInvariantAcrossGamut() {
    var rng = SplitMix64(seed: 0xA11C_A905)
    let explicitBoundaryColors: [RGBAColor] = [
        RGBAColor(red: 1.0, green: 0.65, blue: 0.0), // #FFA600 counterexample
        RGBAColor(red: 1.0, green: 1.0, blue: 0.0),  // #FFFF00
        RGBAColor(red: 1.0, green: 1.0, blue: 1.0),  // #FFFFFF
        RGBAColor(red: 0.0, green: 0.0, blue: 0.0),  // #000000
        RGBAColor(red: 0.0, green: 0.85, blue: 0.45)
    ]

    for color in explicitBoundaryColors {
        let ink = AnnotationRenderer.prefersDarkForeground(on: color)
            ? AnnotationRenderer.darkInkColor
            : AnnotationRenderer.lightInkColor
        let ratio = AnnotationRenderer.contrastRatio(between: color, and: ink)
        #expect(ratio >= 4.5)
    }

    for _ in 0..<500 {
        let bg = RGBAColor(
            red: rng.nextDouble(in: 0...1),
            green: rng.nextDouble(in: 0...1),
            blue: rng.nextDouble(in: 0...1)
        )
        let ink = AnnotationRenderer.prefersDarkForeground(on: bg)
            ? AnnotationRenderer.darkInkColor
            : AnnotationRenderer.lightInkColor
        let ratio = AnnotationRenderer.contrastRatio(between: bg, and: ink)
        #expect(ratio >= 4.5)
    }
}

// Property 8: WYSIWYG hit-testing clipped to contentBounds + counter idempotency & unique increment
@Test
func property8_wysiwygHitTestingAndCounterIdempotency() throws {
    var rng = SplitMix64(seed: 0xA11C_A908)
    let image = try makeSolidCGImage(width: 300, height: 200)
    let backdrop = BackdropPalette.config(for: .studioLight, image: image, padding: 48, logicalSize: CGSize(width: 300, height: 200), outerRounded: true)

    for _ in 0..<200 {
        let c1 = Annotation(kind: .counter, start: CGPoint(x: 40, y: 40), end: CGPoint(x: 72, y: 72), counterNumber: rng.nextInt(in: 1...40))
        let c2 = Annotation(kind: .counter, start: CGPoint(x: 120, y: 90), end: CGPoint(x: 152, y: 122), counterNumber: rng.nextInt(in: 1...40))
        // Partially overflowing into left backdrop padding
        let overflowRect = Annotation(kind: .rectangle, start: CGPoint(x: 10, y: 100), end: CGPoint(x: 90, y: 150))
        let doc = AnnotationDocument(image: image, scale: 1, annotations: [c1, c2, overflowRect], backdrop: backdrop)

        // Any click in backdrop margin must NEVER hit an annotation (Counterexample 5)
        let marginPt = CGPoint(x: rng.nextDouble(in: 2...46), y: rng.nextDouble(in: 2...240))
        #expect(doc.hitTestAnnotation(at: marginPt) == nil)

        // Clicking inside existing counter must hit it
        let hitCounter = doc.hitTestAnnotation(at: CGPoint(x: 136, y: 106), matching: .counter)
        #expect(hitCounter?.id == c2.id)

        // Next counter number must strictly exceed all existing counter numbers
        let nextNum = doc.nextCounterNumber()
        guard case .counter(let firstNumber, _) = c1.payload,
              case .counter(let secondNumber, _) = c2.payload else {
            Issue.record("Expected counter payloads")
            return
        }
        #expect(nextNum > max(firstNumber, secondNumber))
    }
}

// Property 15: Magnifier borderless & magnification conservation across resize, rotation & crop
@Test
func property15_magnifierConservationAndRimRendering() throws {
    var rng = SplitMix64(seed: 0xA11C_A915)
    let base = try makeSolidCGImage(width: 240, height: 180)

    for _ in 0..<200 {
        let shape: EffectShape = rng.nextBool() ? .oval : .roundedRect
        let scaleFactor = rng.nextDouble(in: 1.5...4.0)
        let mag = Annotation(
            kind: .magnifier,
            start: CGPoint(x: 60, y: 40),
            end: CGPoint(x: 132, y: 112),
            magnification: scaleFactor,
            effectShape: shape
        )
        let handle = rng.pick(ResizeHandle.allCases)
        let target = CGPoint(x: rng.nextDouble(in: 10...220), y: rng.nextDouble(in: 10...160))
        let resized = AnnotationResizeGeometry.resize(mag, handle: handle, to: target)
        #expect(resized.payload == .magnifier(magnification: scaleFactor, shape: shape))
        #expect(resized.bounds.width >= 32.0 - 1e-6)
        #expect(resized.bounds.height >= 32.0 - 1e-6)

        var doc = AnnotationDocument(image: base, scale: 1, annotations: [resized])
        let origBounds = resized.bounds
        for _ in 0..<4 { try doc.rotateClockwise() }
        #expect(doc.annotations.count == 1)
        #expect(doc.annotations[0].payload == .magnifier(magnification: scaleFactor, shape: shape))
        #expect(abs(doc.annotations[0].bounds.minX - origBounds.minX) < 1e-6)
        #expect(abs(doc.annotations[0].bounds.minY - origBounds.minY) < 1e-6)

        try doc.crop(to: CGRect(x: 20, y: 15, width: 200, height: 150))
        if let kept = doc.annotations.first {
            #expect(kept.payload == .magnifier(magnification: scaleFactor, shape: shape))
        }
    }
}

private func rotateRectCW(_ rect: CGRect, canvasSize: CGSize) -> CGRect {
    CGRect(
        x: canvasSize.height - rect.maxY,
        y: rect.minX,
        width: rect.height,
        height: rect.width
    )
}

// Property 16 (W1-T3-1): Non-destructive crop & resetCrop privacy conservation across rotations, backdrops, and splits
@Test
func property16_resetCropRestoresPreCropBlurPrivacyAndPostCropAnnotations() throws {
    var rng = SplitMix64(seed: 0xA11C_A916)

    for _ in 0..<150 {
        let scale = rng.pick([1.0, 2.0])
        let baseW = rng.nextInt(in: 180...340)
        let baseH = rng.nextInt(in: 140...260)
        let image = try makeSolidCGImage(width: baseW * Int(scale), height: baseH * Int(scale))

        let withBackdrop = rng.nextBool()
        let backdrop = withBackdrop
            ? BackdropPalette.config(
                for: .oceanTeal,
                image: image,
                padding: rng.nextDouble(in: 16...40),
                logicalSize: CGSize(width: baseW, height: baseH),
                outerRounded: true
            )
            : nil
        let inset = backdrop?.padding ?? 0
        let contentW = Double(baseW)
        let contentH = Double(baseH)

        // Generate 3 blur redactions (outside, partially overlapping, and inside crop) plus a zigzag freehand
        let outsideBlur = Annotation(
            kind: .blur,
            start: CGPoint(x: inset + 4, y: inset + 4),
            end: CGPoint(x: inset + 32, y: inset + 28)
        )
        let partialBlur = Annotation(
            kind: .blur,
            start: CGPoint(x: inset + 24, y: inset + contentH * 0.45),
            end: CGPoint(x: inset + contentW * 0.55, y: inset + contentH * 0.65)
        )
        let insideBlur = Annotation(
            kind: .blur,
            start: CGPoint(x: inset + contentW * 0.4, y: inset + contentH * 0.3),
            end: CGPoint(x: inset + contentW * 0.65, y: inset + contentH * 0.5)
        )
        let zigzag = Annotation(
            kind: .freehand,
            start: CGPoint(x: inset + 10, y: inset + 80),
            end: CGPoint(x: inset + 10, y: inset + 120),
            points: [
                CGPoint(x: inset + 10, y: inset + 80),
                CGPoint(x: inset + contentW * 0.75, y: inset + 85),
                CGPoint(x: inset + 10, y: inset + 110),
                CGPoint(x: inset + contentW * 0.75, y: inset + 115)
            ]
        )

        let preBlurs = [outsideBlur, partialBlur, insideBlur]
        var doc = AnnotationDocument(
            image: image,
            scale: scale,
            annotations: preBlurs + [zigzag],
            backdrop: backdrop
        )

        let cropX = inset + contentW * rng.nextDouble(in: 0.25...0.35)
        let cropY = inset + contentH * rng.nextDouble(in: 0.12...0.22)
        let cropW = contentW * rng.nextDouble(in: 0.42...0.55)
        let cropH = contentH * rng.nextDouble(in: 0.45...0.6)
        try doc.crop(to: CGRect(x: cropX, y: cropY, width: cropW, height: cropH))

        let postCropRect = Annotation(
            kind: .rectangle,
            start: CGPoint(x: doc.contentBounds.minX + 6, y: doc.contentBounds.minY + 6),
            end: CGPoint(x: doc.contentBounds.minX + 26, y: doc.contentBounds.minY + 22)
        )
        doc.annotations.append(postCropRect)

        let rotations = rng.nextInt(in: 0...3)
        var expectedBaseSize = CGSize(width: baseW, height: baseH)
        var expectedBaseBlurBounds = preBlurs.map { ($0.id, $0.bounds.offsetBy(dx: -inset, dy: -inset)) }
        for _ in 0..<rotations {
            try doc.rotateClockwise()
            expectedBaseBlurBounds = expectedBaseBlurBounds.map { id, r in
                (id, rotateRectCW(r, canvasSize: expectedBaseSize))
            }
            expectedBaseSize = CGSize(width: expectedBaseSize.height, height: expectedBaseSize.width)
        }

        if rng.nextBool() {
            let innerW = max(12.0, doc.contentBounds.width * 0.6)
            let innerH = max(12.0, doc.contentBounds.height * 0.6)
            try doc.crop(to: CGRect(
                x: doc.contentBounds.minX + 4,
                y: doc.contentBounds.minY + 4,
                width: innerW,
                height: innerH
            ))
        }

        doc.resetCrop()

        let finalInset = doc.backdrop?.padding ?? 0
        #expect(!doc.canResetCrop)
        #expect(abs(doc.baseCanvasSize.width - expectedBaseSize.width) < 1e-6)
        #expect(abs(doc.baseCanvasSize.height - expectedBaseSize.height) < 1e-6)
        #expect(Set(doc.annotations.map(\.id)).count == doc.annotations.count)
        #expect(doc.annotations.contains(where: { $0.id == postCropRect.id }))
        #expect(doc.annotations.filter { $0.id == zigzag.id }.count == 1)

        for (blurID, expectedBaseRect) in expectedBaseBlurBounds {
            let restored = try #require(doc.annotations.first(where: { $0.id == blurID }))
            let restoredBaseRect = restored.bounds.offsetBy(dx: -finalInset, dy: -finalInset)
            let intersection = restoredBaseRect.intersection(expectedBaseRect)
            #expect(abs(intersection.width - expectedBaseRect.width) < 1e-4)
            #expect(abs(intersection.height - expectedBaseRect.height) < 1e-4)
        }
    }
}
