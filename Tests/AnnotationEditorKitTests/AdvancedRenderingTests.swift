import CoreGraphics
import Foundation
import ImageIO
import ImageProcessingKit
import Testing
import UniformTypeIdentifiers
@testable import AnnotationEditorKit

private func solidImage(width: Int, height: Int, color: CGColor) throws -> CGImage {
    let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )
    context?.setFillColor(color)
    context?.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return try #require(context?.makeImage())
}

@Test
func backdropExpandsRealOutputDimensions() async throws {
    let base = try solidImage(width: 200, height: 100, color: .white)
    let document = AnnotationDocument(
        image: base,
        scale: 1,
        backdrop: BackdropConfig(padding: 20)
    )
    #expect(document.canvasSize == CGSize(width: 240, height: 140))
    let rendered = try await AnnotationRenderer.renderOffscreen(document: document)
    #expect(rendered.width == 240 && rendered.height == 140)
    #expect(document.image.width == 200 && document.image.height == 100)
}

@Test
func spotlightKeepsCenterClearAndDimsOutside() async throws {
    let base = try solidImage(width: 64, height: 64, color: .white)
    let document = AnnotationDocument(
        image: base,
        scale: 1,
        annotations: [Annotation(
            kind: .spotlight,
            start: CGPoint(x: 16, y: 16),
            end: CGPoint(x: 48, y: 48),
            dimOpacity: 0.5
        )]
    )
    let rendered = try await AnnotationRenderer.renderOffscreen(document: document)
    let data = try #require(rendered.dataProvider?.data)
    let bytes = try #require(CFDataGetBytePtr(data))
    #expect(bytes[(32 * 64 + 32) * 4] > 240)
    #expect(bytes[(4 * 64 + 4) * 4] < 200)
}

@Test
func rotationTransformsEveryFreehandPoint() throws {
    let base = try solidImage(width: 200, height: 100, color: .white)
    var document = AnnotationDocument(
        image: base,
        scale: 1,
        annotations: [Annotation(
            kind: .freehand,
            start: CGPoint(x: 10, y: 20),
            end: CGPoint(x: 30, y: 40),
            points: [CGPoint(x: 10, y: 20), CGPoint(x: 30, y: 40)]
        )]
    )
    try document.rotateClockwise()
    #expect(document.annotations[0].points == [CGPoint(x: 80, y: 10), CGPoint(x: 60, y: 30)])
}

@Test
func textPillBackgroundRendersHighContrastCapsule() async throws {
    let base = try solidImage(width: 480, height: 220, color: CGColor(red: 0.94, green: 0.95, blue: 0.97, alpha: 1))
    let colors: [RGBAColor] = [
        RGBAColor(red: 0.92, green: 0.22, blue: 0.22), // Red pill -> white text
        RGBAColor(red: 0.16, green: 0.48, blue: 0.95), // Blue pill -> white text
        RGBAColor(red: 0.98, green: 0.84, blue: 0.20), // Bright yellow pill -> dark text
        RGBAColor(red: 0.18, green: 0.72, blue: 0.44), // Green pill -> white text
        RGBAColor(red: 0.15, green: 0.17, blue: 0.21)  // Dark pill -> white text
    ]
    let labels = ["关键步骤", "接口返回", "注意核对", "已通过", "终端输出"]
    var annotations: [Annotation] = []
    for (idx, color) in colors.enumerated() {
        let origin = CGPoint(x: 32 + (idx % 3) * 150, y: 32 + (idx / 3) * 84)
        let bounds = AnnotationRenderer.fittedTextBounds(text: labels[idx], textSize: 20, origin: origin)
        annotations.append(Annotation(
            kind: .text,
            start: bounds.origin,
            end: CGPoint(x: bounds.maxX, y: bounds.maxY),
            color: color,
            text: labels[idx],
            textSize: 20,
            textBackground: color
        ))
    }

    let document = AnnotationDocument(image: base, scale: 1, annotations: annotations)
    let rendered = try await AnnotationRenderer.renderOffscreen(document: document)
    #expect(rendered.width == 480 && rendered.height == 220)

    let url = URL(fileURLWithPath: "/tmp/prismshot-text-pill-gallery.png")
    if let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) {
        CGImageDestinationAddImage(dest, rendered, nil)
        #expect(CGImageDestinationFinalize(dest))
    }
}

@Test
func spotlightDimOpacityAndMagnifierScaleRenderVisiblyDifferentPixels() async throws {
    let base = try solidImage(width: 80, height: 80, color: .white)
    let lightSpot = AnnotationDocument(
        image: base,
        scale: 1,
        annotations: [Annotation(kind: .spotlight, start: CGPoint(x: 24, y: 24), end: CGPoint(x: 56, y: 56), dimOpacity: 0.3)]
    )
    let darkSpot = AnnotationDocument(
        image: base,
        scale: 1,
        annotations: [Annotation(kind: .spotlight, start: CGPoint(x: 24, y: 24), end: CGPoint(x: 56, y: 56), dimOpacity: 0.8)]
    )
    let lightImg = try await AnnotationRenderer.renderOffscreen(document: lightSpot)
    let darkImg = try await AnnotationRenderer.renderOffscreen(document: darkSpot)
    let lightBytes = try #require(CFDataGetBytePtr(try #require(lightImg.dataProvider?.data)))
    let darkBytes = try #require(CFDataGetBytePtr(try #require(darkImg.dataProvider?.data)))
    let cornerOffset = 4 * lightImg.bytesPerRow + 4 * 4
    #expect(lightBytes[cornerOffset] > darkBytes[cornerOffset] + 80)

    // Pattern image for magnifier 1.5x vs 3.0x
    let ctx = CGContext(
        data: nil,
        width: 100,
        height: 100,
        bitsPerComponent: 8,
        bytesPerRow: 400,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )
    let g = try #require(ctx)
    g.setFillColor(.white)
    g.fill(CGRect(x: 0, y: 0, width: 100, height: 100))
    g.setFillColor(CGColor(red: 0.9, green: 0.1, blue: 0.1, alpha: 1))
    g.fill(CGRect(x: 45, y: 45, width: 10, height: 10))
    let pattern = try #require(g.makeImage())

    let mag15 = AnnotationDocument(
        image: pattern,
        scale: 1,
        annotations: [Annotation(kind: .magnifier, start: CGPoint(x: 20, y: 20), end: CGPoint(x: 80, y: 80), magnification: 1.5)]
    )
    let mag30 = AnnotationDocument(
        image: pattern,
        scale: 1,
        annotations: [Annotation(kind: .magnifier, start: CGPoint(x: 20, y: 20), end: CGPoint(x: 80, y: 80), magnification: 3.0)]
    )
    let img15 = try await AnnotationRenderer.renderOffscreen(document: mag15)
    let img30 = try await AnnotationRenderer.renderOffscreen(document: mag30)
    let b15 = try #require(CFDataGetBytePtr(try #require(img15.dataProvider?.data)))
    let b30 = try #require(CFDataGetBytePtr(try #require(img30.dataProvider?.data)))
    // At x = 61 (11px from center): 1.5x red radius is 7.5px (white), 3.0x red radius is 15px (red)
    let probeOffset = 50 * img15.bytesPerRow + 61 * 4
    #expect(b15[probeOffset + 2] > 200)
    #expect(b30[probeOffset + 2] < 80)
}

@Test
func textPillVisualBoundsAndHitTestCoverPillPadding() {
    let plain = Annotation(
        kind: .text,
        start: CGPoint(x: 100, y: 100),
        end: CGPoint(x: 200, y: 132),
        text: "普通文字",
        textSize: 24,
        textBackground: nil
    )
    #expect(plain.textPillPadding == .zero)
    #expect(plain.visualBounds == plain.bounds)
    #expect(!plain.hitTest(CGPoint(x: 88, y: 116)))

    let pill = Annotation(
        kind: .text,
        start: CGPoint(x: 100, y: 100),
        end: CGPoint(x: 200, y: 132),
        text: "底衬文字",
        textSize: 24,
        textBackground: .red
    )
    #expect(pill.textPillPadding.width >= 6)
    #expect(pill.textPillPadding.height >= 3)
    #expect(pill.visualBounds.width > pill.bounds.width)
    #expect(pill.hitTest(CGPoint(x: 92, y: 116)))
}

@Test
func adaptiveContrastHaloSeparatesSameColorAnnotationsFromBackground() async throws {
    let redCG = CGColor(srgbRed: RGBAColor.red.red, green: RGBAColor.red.green, blue: RGBAColor.red.blue, alpha: 1.0)
    let redBase = try solidImage(width: 400, height: 240, color: redCG)

    // 1. Red arrow on identical solid red background -> white translucent halo band separates shaft from background
    let arrowDoc = AnnotationDocument(
        image: redBase,
        scale: 2,
        annotations: [Annotation(
            kind: .arrow,
            start: CGPoint(x: 20, y: 60),
            end: CGPoint(x: 180, y: 60),
            color: .red,
            lineWidth: 5
        )]
    )
    let arrowImg = try await AnnotationRenderer.renderOffscreen(document: arrowDoc)
    let arrowBytes = try #require(CFDataGetBytePtr(try #require(arrowImg.dataProvider?.data)))
    let bpr = arrowImg.bytesPerRow
    // Scan vertically at x = 220px (logical x = 110pt) across y = 100..140px (logical y = 50..70pt)
    var maxHaloGreen = UInt8(0)
    var maxHaloBlue = UInt8(0)
    for py in 100...140 {
        let off = py * bpr + 220 * 4
        maxHaloGreen = max(maxHaloGreen, arrowBytes[off + 1])
        maxHaloBlue = max(maxHaloBlue, arrowBytes[off + 2])
    }
    #expect(maxHaloGreen > 120)
    #expect(maxHaloBlue > 120)

    // 2. Red hollow rectangle & red plain text on identical solid red background
    let rectAndTextDoc = AnnotationDocument(
        image: redBase,
        scale: 2,
        annotations: [
            Annotation(kind: .rectangle, start: CGPoint(x: 20, y: 20), end: CGPoint(x: 90, y: 70), color: .red, lineWidth: 4),
            Annotation(kind: .text, start: CGPoint(x: 105, y: 24), end: CGPoint(x: 190, y: 64), color: .red, text: "HELLO", textSize: 22)
        ]
    )
    let rtImg = try await AnnotationRenderer.renderOffscreen(document: rectAndTextDoc)
    let rtBytes = try #require(CFDataGetBytePtr(try #require(rtImg.dataProvider?.data)))
    let rtBpr = rtImg.bytesPerRow

    var rectHasBrightHalo = false
    for py in 30...50 {
        let off = py * rtBpr + 110 * 4
        if rtBytes[off + 1] > 110 && rtBytes[off + 2] > 110 {
            rectHasBrightHalo = true
            break
        }
    }
    #expect(rectHasBrightHalo)

    var textHasBrightHalo = false
    for py in 48...120 {
        for px in 210...370 {
            let off = py * rtBpr + px * 4
            if rtBytes[off + 1] > 110 && rtBytes[off + 2] > 110 {
                textHasBrightHalo = true
                break
            }
        }
        if textHasBrightHalo { break }
    }
    #expect(textHasBrightHalo)

    // 3. White arrow on pure white background -> adaptive dark hairline + soft drop shadow
    let white = RGBAColor(red: 1, green: 1, blue: 1)
    #expect(AnnotationRenderer.contrastHaloStyle(for: white, zoom: 1.0).strokeColor.red < 0.1)

    let whiteBase = try solidImage(width: 400, height: 240, color: .white)
    let whiteArrowDoc = AnnotationDocument(
        image: whiteBase,
        scale: 2,
        annotations: [Annotation(kind: .arrow, start: CGPoint(x: 20, y: 60), end: CGPoint(x: 180, y: 60), color: white, lineWidth: 5)]
    )
    let whiteImg = try await AnnotationRenderer.renderOffscreen(document: whiteArrowDoc)
    let whiteBytes = try #require(CFDataGetBytePtr(try #require(whiteImg.dataProvider?.data)))
    let wBpr = whiteImg.bytesPerRow
    var minPerimeterLuminance = UInt8(255)
    for py in 100...140 {
        let off = py * wBpr + 220 * 4
        minPerimeterLuminance = min(minPerimeterLuminance, whiteBytes[off])
    }
    #expect(minPerimeterLuminance < 235)

    // 4. Red arrow on pure white background -> subtle elevation shadow below shaft (never heavy black)
    let redOnWhiteDoc = AnnotationDocument(
        image: whiteBase,
        scale: 2,
        annotations: [Annotation(kind: .arrow, start: CGPoint(x: 20, y: 60), end: CGPoint(x: 180, y: 60), color: .red, lineWidth: 5)]
    )
    let rowImg = try await AnnotationRenderer.renderOffscreen(document: redOnWhiteDoc)
    let rowBytes = try #require(CFDataGetBytePtr(try #require(rowImg.dataProvider?.data)))
    let rBpr = rowImg.bytesPerRow
    // Scan 2..6px below shaft (py = 128..136) at px = 220; shadow softly tints white without crushing to black
    var foundSoftShadow = false
    for py in 128...136 {
        let off = py * rBpr + 220 * 4
        let r = rowBytes[off], g = rowBytes[off + 1], b = rowBytes[off + 2]
        if r < 252 && r > 160 && g > 160 && b > 160 {
            foundSoftShadow = true
            break
        }
    }
    #expect(foundSoftShadow)
}

@Test
func counterBadgeHaloSmoothBezierAndSculptedCrossRenderCleanly() async throws {
    let redCG = CGColor(srgbRed: RGBAColor.red.red, green: RGBAColor.red.green, blue: RGBAColor.red.blue, alpha: 1.0)
    let redBase = try solidImage(width: 400, height: 240, color: redCG)

    // 1. Red counter badge on solid red background -> bright white halo rim separates badge
    let counterDoc = AnnotationDocument(
        image: redBase,
        scale: 2,
        annotations: [Annotation(kind: .counter, start: CGPoint(x: 80, y: 40), end: CGPoint(x: 112, y: 72), color: .red, counterNumber: 1)]
    )
    let counterImg = try await AnnotationRenderer.renderOffscreen(document: counterDoc)
    let cBytes = try #require(CFDataGetBytePtr(try #require(counterImg.dataProvider?.data)))
    let cBpr = counterImg.bytesPerRow
    var counterHasHalo = false
    for py in 72...152 {
        let off = py * cBpr + 192 * 4
        if cBytes[off + 1] > 120 && cBytes[off + 2] > 120 {
            counterHasHalo = true
            break
        }
    }
    #expect(counterHasHalo)

    // 2. White counter badge on pure white background -> adaptive darker perimeter shadow/halo
    let white = RGBAColor(red: 1, green: 1, blue: 1)
    let whiteBase = try solidImage(width: 400, height: 240, color: .white)
    let whiteCounterDoc = AnnotationDocument(
        image: whiteBase,
        scale: 2,
        annotations: [Annotation(kind: .counter, start: CGPoint(x: 80, y: 40), end: CGPoint(x: 112, y: 72), color: white, counterNumber: 2)]
    )
    let wcImg = try await AnnotationRenderer.renderOffscreen(document: whiteCounterDoc)
    let wcBytes = try #require(CFDataGetBytePtr(try #require(wcImg.dataProvider?.data)))
    var minWhiteRim = UInt8(255)
    for py in 72...152 {
        let off = py * wcImg.bytesPerRow + 192 * 4
        minWhiteRim = min(minWhiteRim, wcBytes[off])
    }
    #expect(minWhiteRim < 235)

    // 3. Smooth quadratic Bezier freehand stroke curves past sharp V-corner (midpoint pulls inward)
    let vStroke = Annotation(
        kind: .freehand,
        start: CGPoint(x: 40, y: 80),
        end: CGPoint(x: 160, y: 80),
        color: .red,
        lineWidth: 4,
        points: [CGPoint(x: 40, y: 80), CGPoint(x: 100, y: 20), CGPoint(x: 160, y: 80)],
        freehandStyle: .smooth
    )
    let smoothImg = try await AnnotationRenderer.renderOffscreen(document: AnnotationDocument(image: whiteBase, scale: 2, annotations: [vStroke]))
    let sBytes = try #require(CFDataGetBytePtr(try #require(smoothImg.dataProvider?.data)))
    // At exact corner vertex (100, 20) -> pixel (200, 40), smoothed quadratic Bezier curves below it (stays white)
    let apexOff = 40 * smoothImg.bytesPerRow + 200 * 4
    #expect(sBytes[apexOff + 1] > 200)

    // 4. Sculpted Bezier Cross (✕) on solid red background: center stays pure red (no white seam), outer rim has bright halo
    let cross = Annotation(
        kind: .freehand,
        start: CGPoint(x: 60, y: 30),
        end: CGPoint(x: 140, y: 110),
        color: .red,
        lineWidth: 5,
        points: [CGPoint(x: 60, y: 30), CGPoint(x: 140, y: 110)],
        extraStrokes: [[CGPoint(x: 140, y: 30), CGPoint(x: 60, y: 110)]],
        freehandStyle: .sculptedCross
    )
    let crossImg = try await AnnotationRenderer.renderOffscreen(document: AnnotationDocument(image: redBase, scale: 2, annotations: [cross]))
    let xBytes = try #require(CFDataGetBytePtr(try #require(crossImg.dataProvider?.data)))
    let xBpr = crossImg.bytesPerRow
    // Center at (100, 70) -> pixel (200, 140) must remain pure red (no white seam!)
    let centerOff = 140 * xBpr + 200 * 4
    #expect(xBytes[centerOff] > 200 && xBytes[centerOff + 1] < 90)

    // Outer edge of cross arm near (80, 50) -> pixel x=160, scan y=80..120 has bright white halo
    var crossHasOuterHalo = false
    for py in 80...120 {
        let off = py * xBpr + 160 * 4
        if xBytes[off + 1] > 120 && xBytes[off + 2] > 120 {
            crossHasOuterHalo = true
            break
        }
    }
    #expect(crossHasOuterHalo)
}

@Test
func semanticZOrderingAlwaysPlacesTextAndCountersAboveArrowsAndShapes() async throws {
    let base = try solidImage(width: 240, height: 180, color: .white)
    let blueCounter = Annotation(
        kind: .counter,
        start: CGPoint(x: 40, y: 40),
        end: CGPoint(x: 80, y: 80),
        color: RGBAColor(red: 0.1, green: 0.35, blue: 0.95),
        counterNumber: 1
    )
    let blackText = Annotation(
        kind: .text,
        start: CGPoint(x: 110, y: 46),
        end: CGPoint(x: 190, y: 76),
        color: RGBAColor(red: 0.05, green: 0.05, blue: 0.08),
        text: "TOP",
        textSize: 22
    )
    let redArrow = Annotation(
        kind: .arrow,
        start: CGPoint(x: 30, y: 120),
        end: CGPoint(x: 200, y: 120),
        color: .red,
        lineWidth: 6
    )
    // Added LAST, overlapping all 3 earlier annotations!
    let yellowFillRect = Annotation(
        kind: .rectangle,
        start: CGPoint(x: 20, y: 20),
        end: CGPoint(x: 220, y: 150),
        color: RGBAColor(red: 0.98, green: 0.88, blue: 0.12),
        lineWidth: 4,
        isFilled: true
    )

    let doc = AnnotationDocument(
        image: base,
        scale: 1,
        annotations: [blueCounter, blackText, redArrow, yellowFillRect]
    )

    // Semantic hit-test: overlapping point at (60, 60) hits blueCounter (Z=3), NOT newer yellowFillRect (Z=1)
    #expect(doc.hitTestForegroundAnnotation(at: CGPoint(x: 60, y: 60))?.id == blueCounter.id)
    // Overlapping point on arrow shaft (120, 120) hits redArrow (Z=2), NOT newer yellowFillRect (Z=1)
    #expect(doc.hitTestForegroundAnnotation(at: CGPoint(x: 120, y: 120))?.id == redArrow.id)

    let rendered = try await AnnotationRenderer.renderOffscreen(document: doc)
    let bytes = try #require(CFDataGetBytePtr(try #require(rendered.dataProvider?.data)))
    let bpr = rendered.bytesPerRow

    // Counter circle body at (48, 60) (left of centered white "1") must remain distinctly blue (not covered by yellow)
    let counterOff = 60 * bpr + 48 * 4
    #expect(bytes[counterOff + 2] > 170)
    #expect(bytes[counterOff] < 90)

    // Arrow shaft at (140, 120) must remain distinctly red (not covered by yellow)
    let arrowOff = 120 * bpr + 140 * 4
    #expect(bytes[arrowOff] > 180)
    #expect(bytes[arrowOff + 1] < 90)
}

@Test
func trueRetinaLoupeSamplingMetricsAndLanczosRendering() async throws {
    let w = 240, h = 240
    let ctx = try #require(CGContext(
        data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    ctx.setFillColor(.white)
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    ctx.setFillColor(CGColor(red: 0.1, green: 0.2, blue: 0.9, alpha: 1))
    ctx.fill(CGRect(x: 112, y: 112, width: 16, height: 16))
    let retinaImg = try #require(ctx.makeImage())

    let mag2x = Annotation(kind: .magnifier, start: CGPoint(x: 30, y: 30), end: CGPoint(x: 90, y: 90), magnification: 2.0)
    let doc2x = AnnotationDocument(image: retinaImg, scale: 2.0, annotations: [mag2x])
    let metrics1to1 = AnnotationRenderer.magnifierSamplingMetrics(for: mag2x, document: doc2x, zoom: 1.0)
    #expect(abs(metrics1to1.effectiveRetinaRatio - 1.0) < 1e-6)
    #expect(!metrics1to1.usesMetalLanczosUpscale)

    let mag3x = Annotation(kind: .magnifier, start: CGPoint(x: 30, y: 30), end: CGPoint(x: 90, y: 90), magnification: 3.0)
    let doc3x = AnnotationDocument(image: retinaImg, scale: 2.0, annotations: [mag3x])
    let metricsLanczos = AnnotationRenderer.magnifierSamplingMetrics(for: mag3x, document: doc3x, zoom: 1.0)
    #expect(metricsLanczos.effectiveRetinaRatio > 1.4)
    #expect(metricsLanczos.usesMetalLanczosUpscale)

    let rendered = try await AnnotationRenderer.renderOffscreen(document: doc3x)
    let bytes = try #require(CFDataGetBytePtr(try #require(rendered.dataProvider?.data)))
    let centerOff = 120 * rendered.bytesPerRow + 120 * 4
    #expect(bytes[centerOff + 2] > 150)
}

@Test
func magnifierOverSpotlightDimmedRegionIsNeverDimmed() async throws {
    let w = 200
    let h = 200
    let ctx = try #require(CGContext(
        data: nil,
        width: w,
        height: h,
        bitsPerComponent: 8,
        bytesPerRow: w * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    ctx.setFillColor(.white)
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    // Blue patch centered at (140, 90) in CGImage top-down coords -> CGContext Y-up is y = 200 - 90 = 110
    ctx.setFillColor(CGColor(srgbRed: 0.1, green: 0.25, blue: 0.92, alpha: 1))
    ctx.fill(CGRect(x: 130, y: 100, width: 20, height: 20))
    // Blue patch centered at (75, 70) -> CGContext y = 130
    ctx.fill(CGRect(x: 68, y: 123, width: 14, height: 14))
    let base = try #require(ctx.makeImage())

    let spotlight = Annotation(kind: .spotlight, start: CGPoint(x: 10, y: 10), end: CGPoint(x: 70, y: 70), dimOpacity: 0.75)
    let dimmedMag = Annotation(kind: .magnifier, start: CGPoint(x: 110, y: 60), end: CGPoint(x: 170, y: 120), magnification: 2.0)
    let overlapMag = Annotation(kind: .magnifier, start: CGPoint(x: 45, y: 40), end: CGPoint(x: 105, y: 100), magnification: 2.0)

    let refDoc = AnnotationDocument(image: base, scale: 1, annotations: [dimmedMag, overlapMag])
    let spotDoc = AnnotationDocument(image: base, scale: 1, annotations: [spotlight, dimmedMag, overlapMag])

    let refImg = try await AnnotationRenderer.renderOffscreen(document: refDoc)
    let spotImg = try await AnnotationRenderer.renderOffscreen(document: spotDoc)
    let refBytes = try #require(CFDataGetBytePtr(try #require(refImg.dataProvider?.data)))
    let spotBytes = try #require(CFDataGetBytePtr(try #require(spotImg.dataProvider?.data)))
    let bpr = spotImg.bytesPerRow

    // Background outside spotlight & magnifier at (185, 185) must be heavily dimmed
    let bgOff = 185 * bpr + 185 * 4
    #expect(spotBytes[bgOff] < 90)

    // Inside magnifier in the dimmed region (140, 90) -> blue channel remains vivid and undimmed vs reference
    let dimmedMagCenter = 90 * bpr + 140 * 4
    #expect(spotBytes[dimmedMagCenter + 2] > 180)
    #expect(abs(Int(spotBytes[dimmedMagCenter + 2]) - Int(refBytes[dimmedMagCenter + 2])) <= 6)

    // White ring inside magnifier at (115, 90) (25px from center, outside 20px magnified blue square) stays bright white
    let dimmedMagWhite = 90 * bpr + 115 * 4
    #expect(spotBytes[dimmedMagWhite] > 215)
    #expect(abs(Int(spotBytes[dimmedMagWhite]) - Int(refBytes[dimmedMagWhite])) <= 8)

    // Overlapping magnifier at (95, 70) (outside spotlight hole, inside dimmed region) stays bright white
    let overlapMagOutsideSpot = 70 * bpr + 95 * 4
    #expect(spotBytes[overlapMagOutsideSpot] > 215)
    #expect(abs(Int(spotBytes[overlapMagOutsideSpot]) - Int(refBytes[overlapMagOutsideSpot])) <= 8)
}

@Test
func smoothFreehandCrossingSpotlightBoundaryIsNotDimmed() async throws {
    let base = try solidImage(width: 200, height: 120, color: .white)
    let spotlight = Annotation(kind: .spotlight, start: CGPoint(x: 10, y: 10), end: CGPoint(x: 90, y: 110), dimOpacity: 0.75)
    let stroke = Annotation(
        kind: .freehand,
        start: CGPoint(x: 20, y: 60),
        end: CGPoint(x: 180, y: 60),
        color: .red,
        lineWidth: 6,
        points: [CGPoint(x: 20, y: 60), CGPoint(x: 100, y: 60), CGPoint(x: 180, y: 60)],
        freehandStyle: .smooth
    )
    let doc = AnnotationDocument(image: base, scale: 1, annotations: [spotlight, stroke])
    let rendered = try await AnnotationRenderer.renderOffscreen(document: doc)
    let bytes = try #require(CFDataGetBytePtr(try #require(rendered.dataProvider?.data)))
    let bpr = rendered.bytesPerRow

    // Background outside spotlight at (140, 20) is heavily dimmed
    let bgOff = 20 * bpr + 140 * 4
    #expect(bytes[bgOff] < 90)

    // Stroke inside spotlight (50, 60) vs outside spotlight in dimmed zone (140, 60) must both be bright red & identical
    let inSpotOff = 60 * bpr + 50 * 4
    let outSpotOff = 60 * bpr + 140 * 4
    #expect(bytes[inSpotOff] > 200)
    #expect(bytes[outSpotOff] > 200)
    #expect(bytes[outSpotOff + 1] < 90)
    #expect(abs(Int(bytes[inSpotOff]) - Int(bytes[outSpotOff])) <= 12)
}

@Test
func overlappingSpotlightsPreserveUnionDimmingWithoutDarkeningOverlap() async throws {
    let base = try solidImage(width: 200, height: 120, color: .white)
    let s1 = Annotation(kind: .spotlight, start: CGPoint(x: 20, y: 20), end: CGPoint(x: 120, y: 100), dimOpacity: 0.7)
    let s2 = Annotation(kind: .spotlight, start: CGPoint(x: 80, y: 20), end: CGPoint(x: 180, y: 100), dimOpacity: 0.7)
    let rectDoc = AnnotationDocument(image: base, scale: 1, annotations: [s1, s2])

    let rendered = try await AnnotationRenderer.renderOffscreen(document: rectDoc)
    let bytes = try #require(CFDataGetBytePtr(try #require(rendered.dataProvider?.data)))
    let bpr = rendered.bytesPerRow

    // Outside both spotlights (5, 5): dimmed
    #expect(bytes[5 * bpr + 5 * 4] < 110)
    // Exclusive S1 (40, 60): clear white
    #expect(bytes[60 * bpr + 40 * 4] > 240)
    // Exclusive S2 (160, 60): clear white
    #expect(bytes[60 * bpr + 160 * 4] > 240)
    // Overlapping S1 ∩ S2 (100, 60): clear white (union cutout, never darkened)
    #expect(bytes[60 * bpr + 100 * 4] > 240)

    // Mixed shapes (.oval + .roundedRect) overlap also stays clear white
    let ovalSpot = Annotation(kind: .spotlight, start: CGPoint(x: 20, y: 20), end: CGPoint(x: 120, y: 100), dimOpacity: 0.7, effectShape: .oval)
    let roundSpot = Annotation(kind: .spotlight, start: CGPoint(x: 70, y: 20), end: CGPoint(x: 170, y: 100), dimOpacity: 0.7, effectShape: .roundedRect)
    let mixedDoc = AnnotationDocument(image: base, scale: 1, annotations: [ovalSpot, roundSpot])
    let mixedImg = try await AnnotationRenderer.renderOffscreen(document: mixedDoc)
    let mixedBytes = try #require(CFDataGetBytePtr(try #require(mixedImg.dataProvider?.data)))
    #expect(mixedBytes[5 * mixedImg.bytesPerRow + 5 * 4] < 110)
    #expect(mixedBytes[60 * mixedImg.bytesPerRow + 95 * 4] > 240)
}

@Test
func rectangleAndEllipseOverSpotlightDimmedRegionAreNeverDimmed() async throws {
    let base = try solidImage(width: 200, height: 200, color: .white)
    let spotlight = Annotation(kind: .spotlight, start: CGPoint(x: 10, y: 10), end: CGPoint(x: 70, y: 70), dimOpacity: 0.75)
    let rect = Annotation(kind: .rectangle, start: CGPoint(x: 100, y: 20), end: CGPoint(x: 140, y: 60), color: .red, isFilled: true)
    let ellipse = Annotation(kind: .ellipse, start: CGPoint(x: 100, y: 80), end: CGPoint(x: 140, y: 120), color: .red, isFilled: true)

    let doc = AnnotationDocument(image: base, scale: 1, annotations: [spotlight, rect, ellipse])
    let rendered = try await AnnotationRenderer.renderOffscreen(document: doc)
    let bytes = try #require(CFDataGetBytePtr(try #require(rendered.dataProvider?.data)))
    let bpr = rendered.bytesPerRow

    // Background outside spotlight at (175, 175) is heavily dimmed
    #expect(bytes[175 * bpr + 175 * 4] < 90)
    // Both rectangle center (120, 40) and ellipse center (120, 100) stay vivid red above the veil
    let rectOff = 40 * bpr + 120 * 4
    let ellipseOff = 100 * bpr + 120 * 4
    #expect(bytes[rectOff] > 200 && bytes[rectOff + 1] < 90)
    #expect(bytes[ellipseOff] > 200 && bytes[ellipseOff + 1] < 90)
}

@Test
func hitTestOrderMatchesSemanticDrawOrderAcrossAllLayers() throws {
    let base = try solidImage(width: 240, height: 240, color: .white)
    let center = CGPoint(x: 120, y: 120)

    let counterTop = Annotation(kind: .counter, start: CGPoint(x: 100, y: 100), end: CGPoint(x: 140, y: 140), counterNumber: 1)
    let textOlder = Annotation(kind: .text, start: CGPoint(x: 90, y: 104), end: CGPoint(x: 150, y: 136), text: "HI", textSize: 24)
    let textNewer = Annotation(kind: .text, start: CGPoint(x: 90, y: 104), end: CGPoint(x: 150, y: 136), text: "TOP", textSize: 24)
    let arrowCallout = Annotation(kind: .arrow, start: CGPoint(x: 80, y: 120), end: CGPoint(x: 160, y: 120), lineWidth: 6)
    let crispFreehand = Annotation(
        kind: .freehand,
        start: CGPoint(x: 80, y: 120),
        end: CGPoint(x: 160, y: 120),
        lineWidth: 6,
        points: [CGPoint(x: 80, y: 120), CGPoint(x: 160, y: 120)],
        freehandStyle: .crispPolyline
    )
    let smoothFreehand = Annotation(
        kind: .freehand,
        start: CGPoint(x: 80, y: 120),
        end: CGPoint(x: 160, y: 120),
        lineWidth: 6,
        points: [CGPoint(x: 80, y: 120), CGPoint(x: 160, y: 120)],
        freehandStyle: .smooth
    )
    let magnifierBase = Annotation(kind: .magnifier, start: CGPoint(x: 80, y: 80), end: CGPoint(x: 160, y: 160), magnification: 2.0)
    let rectBase = Annotation(kind: .rectangle, start: CGPoint(x: 70, y: 70), end: CGPoint(x: 170, y: 170), isFilled: true)
    let spotlightVeil = Annotation(kind: .spotlight, start: CGPoint(x: 60, y: 60), end: CGPoint(x: 180, y: 180))
    let blurBottom = Annotation(kind: .blur, start: CGPoint(x: 50, y: 50), end: CGPoint(x: 190, y: 190))

    // Intentionally scrambled insertion order
    var doc = AnnotationDocument(
        image: base,
        scale: 1,
        annotations: [
            counterTop,
            textOlder,
            arrowCallout,
            smoothFreehand,
            spotlightVeil,
            crispFreehand,
            magnifierBase,
            blurBottom,
            textNewer,
            rectBase
        ]
    )

    let plan = doc.renderPlan(selectedID: rectBase.id, hiddenID: nil)
    #expect(doc.annotationsInSemanticDrawOrder == plan.drawOrder)
    #expect(plan.selectedOutlineAnnotation?.id == rectBase.id)

    // Hidden annotation is excluded from both draw layers and activeBlurs / selection
    let hiddenBlurPlan = doc.renderPlan(selectedID: blurBottom.id, hiddenID: blurBottom.id)
    #expect(hiddenBlurPlan.activeBlurs.isEmpty)
    #expect(hiddenBlurPlan.visibleBlurs.isEmpty)
    #expect(hiddenBlurPlan.selectedOutlineAnnotation == nil)

    // Progressive hit-test must match exact reverse drawOrder
    let expectedReverseIDs = plan.drawOrder.reversed().map(\.id)
    var actualHitIDs: [UUID] = []
    while let hit = doc.hitTestAnnotation(at: center) {
        actualHitIDs.append(hit.id)
        doc.annotations.removeAll { $0.id == hit.id }
    }
    #expect(actualHitIDs == expectedReverseIDs)
}

@Test
func fiveLayerSemanticZOrderBoundariesAndForegroundHitTestIsolation() throws {
    // 1. Exhaustive layer mapping across all AnnotationKind + FreehandStrokeStyle cases
    let expectedLayerForKind: [AnnotationKind: AnnotationRenderLayer] = [
        .blur: .blur,
        .spotlight: .spotlightVeil,
        .rectangle: .baseAnnotations,
        .ellipse: .baseAnnotations,
        .magnifier: .baseAnnotations,
        .freehand: .baseAnnotations,
        .arrow: .callouts,
        .text: .privileged,
        .counter: .privileged
    ]
    for kind in AnnotationKind.allCases {
        let ann = Annotation(kind: kind, start: .zero, end: CGPoint(x: 40, y: 40), freehandStyle: .smooth)
        let expected = try #require(expectedLayerForKind[kind])
        #expect(ann.renderLayer == expected)
        #expect(ann.semanticZIndex == expected.rawValue)
    }

    let smoothFreehand = Annotation(kind: .freehand, start: .zero, end: CGPoint(x: 40, y: 40), freehandStyle: .smooth)
    let crispFreehand = Annotation(kind: .freehand, start: .zero, end: CGPoint(x: 40, y: 40), freehandStyle: .crispPolyline)
    let crossFreehand = Annotation(kind: .freehand, start: .zero, end: CGPoint(x: 40, y: 40), freehandStyle: .sculptedCross)
    #expect(smoothFreehand.renderLayer == .baseAnnotations && smoothFreehand.semanticZIndex == 2)
    #expect(crispFreehand.renderLayer == .callouts && crispFreehand.semanticZIndex == 3)
    #expect(crossFreehand.renderLayer == .callouts && crossFreehand.semanticZIndex == 3)

    // 2. Unfilled rectangle & ellipse borders inside spotlight cutout are hit before spotlight
    let base = try solidImage(width: 240, height: 240, color: .white)
    let spotlight = Annotation(kind: .spotlight, start: CGPoint(x: 20, y: 20), end: CGPoint(x: 220, y: 220))
    let rectBorder = Annotation(kind: .rectangle, start: CGPoint(x: 60, y: 60), end: CGPoint(x: 160, y: 160), lineWidth: 4, isFilled: false)
    let ellipseBorder = Annotation(kind: .ellipse, start: CGPoint(x: 70, y: 70), end: CGPoint(x: 170, y: 170), lineWidth: 4, isFilled: false)
    let docWithSpotlight = AnnotationDocument(image: base, scale: 1, annotations: [rectBorder, ellipseBorder, spotlight])

    #expect(docWithSpotlight.hitTestAnnotation(at: CGPoint(x: 110, y: 60))?.id == rectBorder.id)
    #expect(docWithSpotlight.hitTestAnnotation(at: CGPoint(x: 120, y: 70))?.id == ellipseBorder.id)

    // 3. hitTestForegroundAnnotation(at:) hits layers 2..4 and returns nil on background effects only
    #expect(docWithSpotlight.hitTestForegroundAnnotation(at: CGPoint(x: 110, y: 60))?.id == rectBorder.id)
    #expect(docWithSpotlight.hitTestForegroundAnnotation(at: CGPoint(x: 110, y: 110)) == nil)

    let blur = Annotation(kind: .blur, start: CGPoint(x: 20, y: 20), end: CGPoint(x: 220, y: 220))
    let bgOnlyDoc = AnnotationDocument(image: base, scale: 1, annotations: [blur, spotlight])
    #expect(bgOnlyDoc.hitTestForegroundAnnotation(at: CGPoint(x: 120, y: 120)) == nil)
    #expect(bgOnlyDoc.hitTestAnnotation(at: CGPoint(x: 120, y: 120))?.id == spotlight.id)

    // 4. With backdrop != nil, points outside contentBounds return nil for both hit-test methods
    let paddedDoc = AnnotationDocument(
        image: base,
        scale: 1,
        annotations: [
            Annotation(kind: .rectangle, start: CGPoint(x: 10, y: 10), end: CGPoint(x: 200, y: 200), isFilled: true)
        ],
        backdrop: BackdropConfig(
            padding: 40,
            topColor: BackdropColor(red: 0.2, green: 0.3, blue: 0.4),
            bottomColor: BackdropColor(red: 0.2, green: 0.3, blue: 0.4)
        )
    )
    let outsidePoint = CGPoint(x: 15, y: 15)
    #expect(!paddedDoc.contentBounds.contains(outsidePoint))
    #expect(paddedDoc.hitTestAnnotation(at: outsidePoint) == nil)
    #expect(paddedDoc.hitTestForegroundAnnotation(at: outsidePoint) == nil)
}
