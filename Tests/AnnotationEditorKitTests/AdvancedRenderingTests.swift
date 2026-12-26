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
    #expect(document.annotations[0].payload == .freehand(points: [CGPoint(x: 80, y: 10), CGPoint(x: 60, y: 30)], style: .smooth, extraStrokes: []))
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
    // Scan vertically at x = 220px (logical x = 110pt) across y = 100..155px -> soft dual shadow separates silhouette without sticker white halo
    var arrowHasSoftShadow = false
    for py in 120...155 {
        let off = py * bpr + 220 * 4
        if arrowBytes[off] < 235 {
            arrowHasSoftShadow = true
            break
        }
    }
    #expect(arrowHasSoftShadow)

    // 2. Rounded rectangle + dark plain text on red base: no forced white sticker outline
    let rectAndTextDoc = AnnotationDocument(
        image: redBase,
        scale: 2,
        annotations: [
            Annotation(kind: .rectangle, start: CGPoint(x: 20, y: 20), end: CGPoint(x: 90, y: 70), color: .red, lineWidth: 4),
            Annotation(kind: .text, start: CGPoint(x: 105, y: 24), end: CGPoint(x: 190, y: 64), color: RGBAColor(red: 0.1, green: 0.1, blue: 0.1), text: "HELLO", textSize: 22)
        ]
    )
    let rtImg = try await AnnotationRenderer.renderOffscreen(document: rectAndTextDoc)
    let rtBytes = try #require(CFDataGetBytePtr(try #require(rtImg.dataProvider?.data)))
    let rtBpr = rtImg.bytesPerRow
    #expect(AnnotationRenderer.contrastHaloStyle(for: .red, zoom: 1.0).strokeWidth == 0)

    var sawDarkText = false
    for py in 55...105 {
        for px in 215...350 {
            let off = py * rtBpr + px * 4
            if rtBytes[off] < 80 && rtBytes[off + 1] < 80 {
                sawDarkText = true
                break
            }
        }
        if sawDarkText { break }
    }
    #expect(sawDarkText)

    // 3. White arrow on pure white background -> adaptive dark hairline + soft drop shadow
    let white = RGBAColor(red: 1, green: 1, blue: 1)
    #expect(AnnotationRenderer.contrastHaloStyle(for: white, zoom: 1.0).strokeWidth > 0)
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

    // 1. Red counter badge on solid red background -> soft dual drop shadow separates badge + crisp white digit inside
    let counterDoc = AnnotationDocument(
        image: redBase,
        scale: 2,
        annotations: [Annotation(kind: .counter, start: CGPoint(x: 80, y: 40), end: CGPoint(x: 112, y: 72), color: .red, counterNumber: 1)]
    )
    let counterImg = try await AnnotationRenderer.renderOffscreen(document: counterDoc)
    let cBytes = try #require(CFDataGetBytePtr(try #require(counterImg.dataProvider?.data)))
    let cBpr = counterImg.bytesPerRow
    var counterHasSoftShadow = false
    var counterHasCrispDigit = false
    let expectsDarkDigit = AnnotationRenderer.prefersDarkBadgeInk(on: .red)
    for py in 72...156 {
        let off = py * cBpr + 192 * 4
        if cBytes[off] < 235 {
            counterHasSoftShadow = true
        }
    }
    for py in 90...134 {
        for px in 182...202 {
            let off = py * cBpr + px * 4
            if expectsDarkDigit {
                if cBytes[off] < 40 && cBytes[off + 1] < 40 && cBytes[off + 2] < 40 {
                    counterHasCrispDigit = true
                    break
                }
            } else if cBytes[off + 1] > 180 && cBytes[off + 2] > 180 {
                counterHasCrispDigit = true
                break
            }
        }
        if counterHasCrispDigit { break }
    }
    #expect(counterHasSoftShadow)
    #expect(counterHasCrispDigit)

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

    let plan = doc.renderPlan(selectedID: textNewer.id, hiddenID: nil)
    #expect(doc.annotationsInSemanticDrawOrder == plan.drawOrder)
    #expect(plan.selectedOutlineAnnotation?.id == textNewer.id)
    #expect(doc.renderPlan(selectedID: rectBase.id, hiddenID: nil).selectedOutlineAnnotation == nil)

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
        .highlighter: .baseAnnotations,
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
    #expect(smoothFreehand.renderLayer == .baseAnnotations && smoothFreehand.semanticZIndex == 2)
    #expect(crispFreehand.renderLayer == .callouts && crispFreehand.semanticZIndex == 3)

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

@Test
func openChevronArrowAndWhiteInkCounterAndCrispShapesRenderCleanly() async throws {
    #expect(!AnnotationRenderer.prefersDarkBadgeInk(on: .red))
    #expect(AnnotationRenderer.prefersDarkBadgeInk(on: RGBAColor(red: 1.0, green: 0.92, blue: 0.2)))

    let base = try solidImage(width: 240, height: 180, color: .white)
    let openArrow = Annotation(
        kind: .arrow,
        start: CGPoint(x: 20, y: 40),
        end: CGPoint(x: 110, y: 40),
        color: RGBAColor(red: 0.96, green: 0.15, blue: 0.38),
        lineWidth: 4,
        controlPoint: CGPoint(x: 65, y: 15),
        arrowStyle: .openChevron
    )
    let taperedArrow = Annotation(
        kind: .arrow,
        start: CGPoint(x: 20, y: 100),
        end: CGPoint(x: 110, y: 100),
        color: RGBAColor(red: 0.96, green: 0.15, blue: 0.38),
        lineWidth: 4,
        arrowStyle: .tapered
    )
    let counter = Annotation(
        kind: .counter,
        start: CGPoint(x: 140, y: 30),
        end: CGPoint(x: 172, y: 62),
        color: RGBAColor(red: 0.96, green: 0.15, blue: 0.38),
        counterNumber: 1
    )
    let roundedRect = Annotation(
        kind: .rectangle,
        start: CGPoint(x: 130, y: 90),
        end: CGPoint(x: 210, y: 145),
        color: RGBAColor(red: 0.12, green: 0.48, blue: 0.96),
        lineWidth: 3.5
    )

    let doc = AnnotationDocument(image: base, scale: 1, annotations: [openArrow, taperedArrow, counter, roundedRect])
    let img = try await AnnotationRenderer.renderOffscreen(document: doc)
    let bytes = try #require(CFDataGetBytePtr(try #require(img.dataProvider?.data)))
    let bpr = img.bytesPerRow

    // Open chevron arrow tip (110, 40) is colored, while hollow interior behind wings (101, 45) stays white
    let tipOff = 40 * bpr + 110 * 4
    let behindWingOff = 45 * bpr + 101 * 4
    #expect(bytes[tipOff] > 180 && bytes[tipOff + 2] < 140)
    #expect(bytes[behindWingOff] > 235 && bytes[behindWingOff + 1] > 235 && bytes[behindWingOff + 2] > 235)

    // Red counter (center ~ 156, 46) renders white center digit (high R, G, B)
    var foundWhiteDigit = false
    for py in 38...54 {
        for px in 151...161 {
            let off = py * bpr + px * 4
            if bytes[off] > 215 && bytes[off + 1] > 215 && bytes[off + 2] > 215 {
                foundWhiteDigit = true
                break
            }
        }
        if foundWhiteDigit { break }
    }
    #expect(foundWhiteDigit)

    // Rounded rectangle stroke at top border (170, 90) is blue
    let rectTopOff = 90 * bpr + 170 * 4
    #expect(bytes[rectTopOff + 2] > bytes[rectTopOff] + 80)
}

@Test
func openChevronArrowHasCompactWingsRecessedShaftAndWideAngle() throws {
    let start = CGPoint(x: 20, y: 100)
    let end = CGPoint(x: 180, y: 100)
    let lineWidth = 5.5
    let geom = try #require(ArrowGeometry.openChevronGeometry(
        start: start,
        controlPoint: nil,
        end: end,
        lineWidth: lineWidth
    ))
    // Shaft stops slightly before tip so round cap never balloons the tip
    #expect(geom.shaftEnd.x < geom.tip.x)
    #expect(geom.tip.x - geom.shaftEnd.x <= lineWidth * 0.6)
    #expect(geom.shaftControlPoint == nil)

    // Compact wing length (<= 2.6x lineWidth) and wide open ~45.8 deg angle
    let leftLen = hypot(geom.leftWing.x - geom.tip.x, geom.leftWing.y - geom.tip.y)
    let rightLen = hypot(geom.rightWing.x - geom.tip.x, geom.rightWing.y - geom.tip.y)
    #expect(leftLen <= lineWidth * 2.6 && rightLen <= lineWidth * 2.6)
    let wingAngle = atan2(abs(geom.leftWing.y - geom.tip.y), geom.tip.x - geom.leftWing.x)
    #expect(wingAngle >= 0.76 && wingAngle <= 0.84)

    // Curved arrow uses de Casteljau subcurve so end tangent aligns collinearly with tip tangent
    let ctrl = CGPoint(x: 100, y: 40)
    let curved = try #require(ArrowGeometry.openChevronGeometry(
        start: start,
        controlPoint: ctrl,
        end: end,
        lineWidth: lineWidth
    ))
    let shaftCtrl = try #require(curved.shaftControlPoint)
    let tipTan = ArrowGeometry.tangent(start: start, controlPoint: ctrl, end: end, t: 1.0)
    let shaftTan = ArrowGeometry.tangent(start: start, controlPoint: shaftCtrl, end: curved.shaftEnd, t: 1.0)
    let angleDiff = abs(atan2(tipTan.dy, tipTan.dx) - atan2(shaftTan.dy, shaftTan.dx))
    #expect(angleDiff < 0.08)
}

@Test
func bareColoredTextRendersCrispSinglePassWithoutDirtyShadowSmudge() async throws {
    let whiteBase = try solidImage(width: 640, height: 360, color: .white)
    let brandRed = RGBAColor(red: 1.0, green: 0.23, blue: 0.19, alpha: 1.0)

    func scanMetrics(in image: CGImage, rect: CGRect) throws -> (redPx: Int, neutralGrayPx: Int, dirtySmudgePx: Int, minGrayLuma: Int) {
        let bytes = try #require(CFDataGetBytePtr(try #require(image.dataProvider?.data)))
        let bpr = image.bytesPerRow
        let x0 = max(0, Int(rect.minX.rounded(.down)))
        let x1 = min(image.width, Int(rect.maxX.rounded(.up)))
        let y0 = max(0, Int(rect.minY.rounded(.down)))
        let y1 = min(image.height, Int(rect.maxY.rounded(.up)))
        var redPx = 0
        var neutralGrayPx = 0
        var dirtySmudgePx = 0
        var minGrayLuma = 255
        for y in y0..<y1 {
            for x in x0..<x1 {
                let off = y * bpr + x * 4
                let r = Int(bytes[off]), g = Int(bytes[off + 1]), b = Int(bytes[off + 2])
                let luma = (299 * r + 587 * g + 114 * b) / 1000
                let chroma = max(r, max(g, b)) - min(r, min(g, b))
                if r > 165 && r - g > 40 && r - b > 40 {
                    redPx += 1
                } else if 140 <= luma && luma <= 246 && chroma <= 8 {
                    neutralGrayPx += 1
                    dirtySmudgePx += 1
                    minGrayLuma = min(minGrayLuma, luma)
                } else if 140 <= luma && luma <= 246 && chroma <= 22 && r < 252 {
                    dirtySmudgePx += 1
                    minGrayLuma = min(minGrayLuma, luma)
                }
            }
        }
        return (redPx, neutralGrayPx, dirtySmudgePx, minGrayLuma)
    }

    // 1. Bare red text at 20pt and 40pt on 2x Retina white canvas -> zero gray smudge
    let smallBounds = AnnotationRenderer.fittedTextBounds(text: "端到端", textSize: 20, origin: CGPoint(x: 40, y: 40))
    let largeBounds = AnnotationRenderer.fittedTextBounds(text: "端到端", textSize: 40, origin: CGPoint(x: 180, y: 30))
    let redDoc = AnnotationDocument(
        image: whiteBase,
        scale: 2.0,
        annotations: [
            Annotation(kind: .text, start: smallBounds.origin, end: CGPoint(x: smallBounds.maxX, y: smallBounds.maxY), color: brandRed, text: "端到端", textSize: 20, textBackground: nil),
            Annotation(kind: .text, start: largeBounds.origin, end: CGPoint(x: largeBounds.maxX, y: largeBounds.maxY), color: brandRed, text: "端到端", textSize: 40, textBackground: nil)
        ]
    )
    let redImg = try await AnnotationRenderer.renderOffscreen(document: redDoc)
    let smallRect = CGRect(x: (smallBounds.minX - 12) * 2, y: (smallBounds.minY - 12) * 2, width: (smallBounds.width + 24) * 2, height: (smallBounds.height + 24) * 2)
    let largeRect = CGRect(x: (largeBounds.minX - 12) * 2, y: (largeBounds.minY - 12) * 2, width: (largeBounds.width + 24) * 2, height: (largeBounds.height + 24) * 2)
    let smallStats = try scanMetrics(in: redImg, rect: smallRect)
    let largeStats = try scanMetrics(in: redImg, rect: largeRect)
    #expect(smallStats.redPx > 500)
    #expect(largeStats.redPx > 2000)
    #expect(smallStats.neutralGrayPx == 0)
    #expect(largeStats.neutralGrayPx == 0)
    #expect(smallStats.dirtySmudgePx == 0)
    #expect(largeStats.dirtySmudgePx == 0)

    // 2. White bare text on white -> crisp tight contrast halo near glyphs, clean white 10pt below
    let whiteColor = RGBAColor(red: 1, green: 1, blue: 1, alpha: 1)
    let whiteBounds = AnnotationRenderer.fittedTextBounds(text: "端到端", textSize: 24, origin: CGPoint(x: 40, y: 110))
    let whiteDoc = AnnotationDocument(
        image: whiteBase,
        scale: 2.0,
        annotations: [
            Annotation(kind: .text, start: whiteBounds.origin, end: CGPoint(x: whiteBounds.maxX, y: whiteBounds.maxY), color: whiteColor, text: "端到端", textSize: 24, textBackground: nil)
        ]
    )
    let whiteImg = try await AnnotationRenderer.renderOffscreen(document: whiteDoc)
    let wBytes = try #require(CFDataGetBytePtr(try #require(whiteImg.dataProvider?.data)))
    let wBpr = whiteImg.bytesPerRow
    var whiteNearMinLuma = 255
    for y in Int(whiteBounds.minY * 2)..<Int(whiteBounds.maxY * 2) {
        for x in Int(whiteBounds.minX * 2)..<Int(whiteBounds.maxX * 2) {
            let off = y * wBpr + x * 4
            let luma = (299 * Int(wBytes[off]) + 587 * Int(wBytes[off + 1]) + 114 * Int(wBytes[off + 2])) / 1000
            whiteNearMinLuma = min(whiteNearMinLuma, luma)
        }
    }
    var whiteFarMinLuma = 255
    let farY = min(whiteImg.height - 1, Int((whiteBounds.maxY + 10.0) * 2))
    for x in Int(whiteBounds.minX * 2)..<Int(whiteBounds.maxX * 2) {
        let off = farY * wBpr + x * 4
        let luma = (299 * Int(wBytes[off]) + 587 * Int(wBytes[off + 1]) + 114 * Int(wBytes[off + 2])) / 1000
        whiteFarMinLuma = min(whiteFarMinLuma, luma)
    }
    #expect(whiteNearMinLuma < 245)
    #expect(whiteFarMinLuma == 255)

    // 3. Red pill badge keeps its floating card shadow
    let pillBounds = AnnotationRenderer.fittedTextBounds(text: "端到端", textSize: 20, origin: CGPoint(x: 240, y: 110))
    let pillAnn = Annotation(kind: .text, start: pillBounds.origin, end: CGPoint(x: pillBounds.maxX, y: pillBounds.maxY), color: brandRed, text: "端到端", textSize: 20, textBackground: brandRed)
    let pillDoc = AnnotationDocument(image: whiteBase, scale: 2.0, annotations: [pillAnn])
    let pillImg = try await AnnotationRenderer.renderOffscreen(document: pillDoc)
    let pBytes = try #require(CFDataGetBytePtr(try #require(pillImg.dataProvider?.data)))
    let sampleY = Int((pillAnn.visualBounds.maxY + 6.0) * 2)
    let sampleX = Int(pillAnn.visualBounds.midX * 2)
    let pOff = sampleY * pillImg.bytesPerRow + sampleX * 4
    let pillShadowDrop = 255 - Int(pBytes[pOff])
    #expect(pillShadowDrop > 0)

    print("[text-crisp-after] small_red_px=\(smallStats.redPx) small_smudge_px=\(smallStats.dirtySmudgePx) large_red_px=\(largeStats.redPx) large_smudge_px=\(largeStats.dirtySmudgePx) white_near_min_luma=\(whiteNearMinLuma) white_far_min_luma=\(whiteFarMinLuma) pill_shadow_drop=\(pillShadowDrop)")
}
