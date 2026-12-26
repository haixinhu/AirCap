import AppKit
import CoreGraphics
import CoreImage
import Foundation
import ImageProcessingKit
import Testing
@testable import AnnotationEditorKit

@Suite("ZeroLeakRedactionTests")
struct ZeroLeakRedactionTests {
    private static func makeTokenImage(
        token: String,
        width: Int = 360,
        height: Int = 120,
        background: CGColor = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1),
        textColor: NSColor = .black,
        fontSize: CGFloat = 18,
        bold: Bool = false
    ) throws -> CGImage {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(background)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // Exterior frame chrome (identical across all secrets)
        ctx.setFillColor(CGColor(srgbRed: 0.88, green: 0.90, blue: 0.93, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: 12))
        ctx.fill(CGRect(x: 0, y: height - 12, width: width, height: 12))

        let font = bold
            ? (NSFont(name: "Menlo-Bold", size: fontSize) ?? NSFont.monospacedSystemFont(ofSize: fontSize, weight: .bold))
            : (NSFont(name: "Menlo-Regular", size: fontSize) ?? NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular))
        let attr = NSAttributedString(string: token, attributes: [.font: font, .foregroundColor: textColor])
        let line = CTLineCreateWithAttributedString(attr)
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: 56, y: 50)
        CTLineDraw(line, ctx)
        return try #require(ctx.makeImage())
    }

    private static func makePatternSecretImage(variant: Int, width: Int = 360, height: Int = 120) throws -> CGImage {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        // Identical exterior chrome around redactRect (40..320, 26..94) in top-down coords
        ctx.setFillColor(CGColor(srgbRed: 0.95, green: 0.96, blue: 0.98, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(CGColor(srgbRed: 0.16, green: 0.24, blue: 0.42, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: 14))
        ctx.fill(CGRect(x: 0, y: height - 14, width: width, height: 14))

        // Completely distinct secrets strictly inside redactRect (x: 44..316, y: 30..90)
        var z = UInt64(variant &+ 1) &* 0x9E3779B97F4A7C15
        for i in 0..<8 {
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            let r = CGFloat((z & 0xFF)) / 255.0
            let g = CGFloat(((z >> 8) & 0xFF)) / 255.0
            let b = CGFloat(((z >> 16) & 0xFF)) / 255.0
            ctx.setFillColor(CGColor(srgbRed: r, green: g, blue: b, alpha: 1))
            ctx.fill(CGRect(x: 44 + i * 34, y: 30, width: 32, height: 60))
        }
        let font = NSFont(name: "Menlo-Bold", size: 22) ?? NSFont.monospacedSystemFont(ofSize: 22, weight: .bold)
        let attr = NSAttributedString(
            string: String(format: "SEC-%02d", variant),
            attributes: [.font: font, .foregroundColor: variant.isMultiple(of: 2) ? NSColor.white : NSColor.black]
        )
        let line = CTLineCreateWithAttributedString(attr)
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: 110, y: 52)
        CTLineDraw(line, ctx)
        return try #require(ctx.makeImage())
    }

    private static func pixelBytes(_ image: CGImage) throws -> [UInt8] {
        let data = try #require(image.dataProvider?.data)
        let ptr = try #require(CFDataGetBytePtr(data))
        let count = CFDataGetLength(data)
        return Array(UnsafeBufferPointer(start: ptr, count: count))
    }

    private static func regionBytes(_ image: CGImage, rect: CGRect) throws -> [UInt8] {
        let data = try #require(image.dataProvider?.data)
        let ptr = try #require(CFDataGetBytePtr(data))
        let bpr = image.bytesPerRow
        let minX = max(0, Int(rect.minX))
        let maxX = min(image.width, Int(rect.maxX))
        let minY = max(0, Int(rect.minY))
        let maxY = min(image.height, Int(rect.maxY))
        var out: [UInt8] = []
        out.reserveCapacity((maxX - minX) * (maxY - minY) * 4)
        for y in minY..<maxY {
            let rowStart = y * bpr + minX * 4
            let rowEnd = y * bpr + maxX * 4
            out.append(contentsOf: UnsafeBufferPointer(start: ptr + rowStart, count: rowEnd - rowStart))
        }
        return out
    }

    private static func l2Distance(_ a: [UInt8], _ b: [UInt8]) -> Double {
        let n = min(a.count, b.count)
        var sum: Double = 0
        for i in 0..<n {
            let d = Double(a[i]) - Double(b[i])
            sum += d * d
        }
        return sum.squareRoot()
    }

    private static func diffByteCount(_ a: [UInt8], _ b: [UInt8]) -> Int {
        guard a.count == b.count else { return max(a.count, b.count) }
        var diff = 0
        for i in 0..<a.count where a[i] != b[i] { diff += 1 }
        return diff
    }

    @Test("All BlurStyle cases have 0-byte text leakage across 20 tokens and 4 compositions")
    func zeroLeakSyntheticMosaicHasZeroBitLeakageAcrossSecrets() throws {
        let fixedNonce: UInt64 = 0xDEAD_BEEF_CAFE_BABE
        let tokens = [
            "AB12CD", "EF34GH", "IJ56KL", "MN78OP", "QR90ST",
            "UV13WX", "YZ24AB", "CD35EF", "GH46IJ", "KL57MN",
            "OP68QR", "ST79UV", "WX80YZ", "AZ91BY", "CX02DW",
            "EV14FU", "GT25HS", "IR36JQ", "KP47LO", "MN58PK"
        ]
        let redactRect = CGRect(x: 48, y: 34, width: 160, height: 44)
        let magStart = CGPoint(x: 70, y: 38)
        let magEnd = CGPoint(x: 185, y: 74)
        let hlStart = CGPoint(x: 20, y: 56)
        let hlEnd = CGPoint(x: 240, y: 56)

        for style in BlurStyle.allCases {
            var directRef: [UInt8]?
            var backdropRef: [UInt8]?
            var magnifierRef: [UInt8]?
            var highlighterRef: [UInt8]?

            for variant in 0..<20 {
                let img = try Self.makeTokenImage(token: tokens[variant])
                let blur = Annotation(
                    kind: .blur,
                    start: redactRect.origin,
                    end: CGPoint(x: redactRect.maxX, y: redactRect.maxY),
                    blurStyle: style,
                    redactionNonce: fixedNonce
                )

                // 1. Direct render
                let directDoc = AnnotationDocument(image: img, scale: 1.0, annotations: [blur])
                let directRendered = try #require(AnnotationRenderer.render(document: directDoc))
                let directBytes = try Self.regionBytes(directRendered, rect: redactRect)
                if let ref = directRef {
                    #expect(Self.diffByteCount(ref, directBytes) == 0, "direct \(style) variant \(variant) leaked bytes")
                } else {
                    directRef = directBytes
                }

                // 2. Backdrop render
                let pad = 20.0
                let paddedBlur = Annotation(
                    kind: .blur,
                    start: CGPoint(x: redactRect.minX + pad, y: redactRect.minY + pad),
                    end: CGPoint(x: redactRect.maxX + pad, y: redactRect.maxY + pad),
                    blurStyle: style,
                    redactionNonce: fixedNonce
                )
                let backdropDoc = AnnotationDocument(
                    image: img,
                    scale: 1.0,
                    annotations: [paddedBlur],
                    backdrop: BackdropConfig(padding: pad, cornerRadius: 0, shadowRadius: 0)
                )
                let backdropRendered = try #require(AnnotationRenderer.render(document: backdropDoc))
                let backdropBytes = try Self.regionBytes(backdropRendered, rect: redactRect.offsetBy(dx: pad, dy: pad))
                if let ref = backdropRef {
                    #expect(Self.diffByteCount(ref, backdropBytes) == 0, "backdrop \(style) variant \(variant) leaked bytes")
                } else {
                    backdropRef = backdropBytes
                }

                // 3. Overlapping Magnifier (blur under magnifier)
                let mag = Annotation(
                    kind: .magnifier,
                    start: magStart,
                    end: magEnd,
                    magnification: 2.0
                )
                let magDoc = AnnotationDocument(image: img, scale: 1.0, annotations: [mag, blur])
                let magRendered = try #require(AnnotationRenderer.render(document: magDoc))
                let magBytes = try Self.regionBytes(magRendered, rect: redactRect)
                if let ref = magnifierRef {
                    #expect(Self.diffByteCount(ref, magBytes) == 0, "magnifier \(style) variant \(variant) leaked bytes")
                } else {
                    magnifierRef = magBytes
                }

                // 4. Overlapping Highlighter (perimeter anchored outside redactRect so surface mode is identical)
                let hl = Annotation(
                    kind: .highlighter,
                    start: hlStart,
                    end: hlEnd,
                    color: RGBAColor(red: 1.0, green: 0.94, blue: 0.3),
                    lineWidth: 22,
                    points: [hlStart, hlEnd]
                )
                let hlDoc = AnnotationDocument(image: img, scale: 1.0, annotations: [blur, hl])
                let hlRendered = try #require(AnnotationRenderer.render(document: hlDoc))
                let hlBytes = try Self.regionBytes(hlRendered, rect: redactRect)
                if let ref = highlighterRef {
                    #expect(Self.diffByteCount(ref, hlBytes) == 0, "highlighter \(style) variant \(variant) leaked bytes")
                } else {
                    highlighterRef = hlBytes
                }
            }
        }
    }

    private static func applyConventionalGaussianBlur(to image: CGImage, rect: CGRect, radius: Double) throws -> CGImage {
        let ciImage = CIImage(cgImage: image)
        let flippedRect = CGRect(
            x: rect.minX,
            y: Double(image.height) - rect.maxY,
            width: rect.width,
            height: rect.height
        )
        let crop = ciImage.cropped(to: flippedRect).clampedToExtent()
        let blurred = crop
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
            .cropped(to: flippedRect)
        let composited = blurred.composited(over: ciImage)
        let context = CIContext(options: [.useSoftwareRenderer: true])
        return try #require(context.createCGImage(composited, from: ciImage.extent))
    }

    @Test("known-font dictionary attack: conventional Gaussian blur is vulnerable while cleanMatte and syntheticMosaic leak zero signal")
    func knownFontDictionaryAttackBeforeVsAfterEmpiricalProof() throws {
        let tokens = [
            "AB12CD", "EF34GH", "IJ56KL", "MN78OP", "QR90ST",
            "UV13WX", "YZ24AB", "CD35EF", "GH46IJ", "KL57MN",
            "OP68QR", "ST79UV", "WX80YZ", "AZ91BY", "CX02DW",
            "EV14FU", "GT25HS", "IR36JQ", "KP47LO", "MN58PK"
        ]
        let redactRect = CGRect(x: 48, y: 34, width: 160, height: 44)
        let fixedNonce: UInt64 = 0x1234_5678_9ABC_DEF0

        func scoreAttack(_ renderRegion: (String) throws -> [UInt8]) throws -> (top1Hits: Int, distinctTemplates: Int, maxTemplateL2: Double) {
            var templates: [[UInt8]] = []
            for tok in tokens {
                templates.append(try renderRegion(tok))
            }

            var maxDist = 0.0
            var uniqueTemplates = Set<[UInt8]>()
            for i in 0..<templates.count {
                uniqueTemplates.insert(templates[i])
                for j in (i + 1)..<templates.count {
                    maxDist = max(maxDist, Self.l2Distance(templates[i], templates[j]))
                }
            }

            var top1Hits = 0
            // When all templates are identical, a dictionary attacker cannot distinguish ANY candidate (0% signal).
            if maxDist > 0 {
                for (targetIdx, tok) in tokens.enumerated() {
                    let victimBytes = try renderRegion(tok)
                    var bestIdx = 0
                    var bestDist = Double.infinity
                    for (candIdx, tmpl) in templates.enumerated() {
                        let d = Self.l2Distance(victimBytes, tmpl)
                        if d < bestDist {
                            bestDist = d
                            bestIdx = candIdx
                        }
                    }
                    if bestIdx == targetIdx {
                        top1Hits += 1
                    }
                }
            }
            return (top1Hits, uniqueTemplates.count, maxDist)
        }

        // Render dictionary templates and victim renders through the real AnnotationRenderer pipeline
        func evaluateAttack(style: BlurStyle, nonce: UInt64?) throws -> (top1Hits: Int, distinctTemplates: Int, maxTemplateL2: Double) {
            try scoreAttack { tok in
                let img = try Self.makeTokenImage(token: tok)
                let ann = Annotation(
                    kind: .blur,
                    start: redactRect.origin,
                    end: CGPoint(x: redactRect.maxX, y: redactRect.maxY),
                    blurStyle: style,
                    redactionNonce: nonce
                )
                let doc = AnnotationDocument(image: img, scale: 1.0, annotations: [ann])
                let rendered = try #require(AnnotationRenderer.render(document: doc))
                return try Self.regionBytes(rendered, rect: redactRect)
            }
        }

        AnnotationRenderer.clearRenderCaches()
        let gaussianRes = try scoreAttack { tok in
            let img = try Self.makeTokenImage(token: tok)
            let blurred = try Self.applyConventionalGaussianBlur(to: img, rect: redactRect, radius: 2.5)
            return try Self.regionBytes(blurred, rect: redactRect)
        }
        let gaussianRate = Double(gaussianRes.top1Hits) / Double(tokens.count)
        let matteRes = try evaluateAttack(style: .cleanMatte, nonce: fixedNonce)
        let mosaicFixedRes = try evaluateAttack(style: .syntheticMosaic, nonce: fixedNonce)
        let mosaicRandRes = try evaluateAttack(style: .syntheticMosaic, nonce: nil)

        let extremeTokens = ["IIIIII", "LLLLLL", "111111", "777777", "OOOOOO", "888888", "MMMMMM", "WWWWWW", "......", "######"]
        func evaluateExtremeBold(style: BlurStyle) throws -> (top1Hits: Int, distinctTemplates: Int, maxTemplateL2: Double) {
            var templates: [[UInt8]] = []
            for tok in extremeTokens {
                let img = try Self.makeTokenImage(token: tok, fontSize: 24, bold: true)
                let ann = Annotation(
                    kind: .blur,
                    start: redactRect.origin,
                    end: CGPoint(x: redactRect.maxX, y: redactRect.maxY),
                    blurStyle: style,
                    redactionNonce: fixedNonce
                )
                let doc = AnnotationDocument(image: img, scale: 1.0, annotations: [ann])
                let rendered = try #require(AnnotationRenderer.render(document: doc))
                templates.append(try Self.regionBytes(rendered, rect: redactRect))
            }
            var maxDist = 0.0
            let unique = Set(templates)
            for i in 0..<templates.count {
                for j in (i + 1)..<templates.count {
                    maxDist = max(maxDist, Self.l2Distance(templates[i], templates[j]))
                }
            }
            return (maxDist > 0 ? extremeTokens.count : 0, unique.count, maxDist)
        }
        let matteExtremeRes = try evaluateExtremeBold(style: .cleanMatte)
        let mosaicExtremeRes = try evaluateExtremeBold(style: .syntheticMosaic)

        print("""
        [phase1-attack] Known-Font Dictionary Attack (n=\(tokens.count), Menlo 18pt + Bold 24pt extreme):
          | Mode | Top-1 Recovery | Unique Templates | Max Template L2 |
          |---|---|---|---|
          | conventional Gaussian blur (radius=2.5, baseline) | \(gaussianRes.top1Hits)/\(tokens.count) (\(String(format: "%.1f%%", gaussianRate * 100))) | \(gaussianRes.distinctTemplates) | \(String(format: "%.2f", gaussianRes.maxTemplateL2)) |
          | cleanMatte (frosted blur, 18pt Regular) | \(matteRes.top1Hits)/\(tokens.count) (0.0%) | \(matteRes.distinctTemplates) | \(String(format: "%.2f", matteRes.maxTemplateL2)) |
          | cleanMatte (frosted blur, Bold 24pt extreme) | \(matteExtremeRes.top1Hits)/\(extremeTokens.count) (\(String(format: "%.1f%%", Double(matteExtremeRes.top1Hits) / Double(extremeTokens.count) * 100))) | \(matteExtremeRes.distinctTemplates) | \(String(format: "%.2f", matteExtremeRes.maxTemplateL2)) |
          | syntheticMosaic (fixed nonce, 18pt Regular) | \(mosaicFixedRes.top1Hits)/\(tokens.count) (0.0%) | \(mosaicFixedRes.distinctTemplates) | \(String(format: "%.2f", mosaicFixedRes.maxTemplateL2)) |
          | syntheticMosaic (random nonce, 18pt Regular) | \(mosaicRandRes.top1Hits)/\(tokens.count) (\(String(format: "%.1f%%", Double(mosaicRandRes.top1Hits) / Double(tokens.count) * 100))) | \(mosaicRandRes.distinctTemplates) | \(String(format: "%.2f", mosaicRandRes.maxTemplateL2)) |
          | syntheticMosaic (fixed nonce, Bold 24pt extreme) | \(mosaicExtremeRes.top1Hits)/\(extremeTokens.count) (\(String(format: "%.1f%%", Double(mosaicExtremeRes.top1Hits) / Double(extremeTokens.count) * 100))) | \(mosaicExtremeRes.distinctTemplates) | \(String(format: "%.2f", mosaicExtremeRes.maxTemplateL2)) |
        """)

        #expect(gaussianRate >= 0.80, "Expected conventional Gaussian blur baseline to be empirically vulnerable (>=80%), got \(gaussianRate)")
        #expect(matteRes.distinctTemplates == 1 && matteRes.maxTemplateL2 == 0 && matteRes.top1Hits == 0)
        #expect(matteExtremeRes.distinctTemplates == 1 && matteExtremeRes.maxTemplateL2 == 0 && matteExtremeRes.top1Hits == 0)
        #expect(mosaicFixedRes.distinctTemplates == 1 && mosaicFixedRes.maxTemplateL2 == 0 && mosaicFixedRes.top1Hits == 0)
        #expect(mosaicExtremeRes.distinctTemplates == 1 && mosaicExtremeRes.maxTemplateL2 == 0 && mosaicExtremeRes.top1Hits == 0)
        // Random nonce produces distinct random noise per render, strictly uncorrelated with secret text (chance ~1/20 = 5%)
        #expect(mosaicRandRes.top1Hits <= 4, "Random nonce should stay near chance (<=20%), got \(mosaicRandRes.top1Hits)/\(tokens.count)")
    }

    @Test("redactionNonce is unique non-zero across 100 blur annotations and isolates cache keys per mode")
    func redactionNonceUniquenessAndCacheKeyIsolation() throws {
        var nonces = Set<UInt64>()
        for _ in 0..<100 {
            let ann = Annotation(kind: .blur, start: .zero, end: CGPoint(x: 40, y: 20))
            guard case .blur(_, let nonce) = ann.payload else {
                Issue.record("Expected blur payload")
                return
            }
            #expect(nonce != 0)
            nonces.insert(nonce)
        }
        #expect(nonces.count == 100)

        let img = try Self.makeTokenImage(token: "SECRET")
        let baseRect = CGRect(x: 48, y: 34, width: 160, height: 44)
        let id = UUID()
        let nonce: UInt64 = 0xABCDEF0123456789
        var outputs: [BlurStyle: [UInt8]] = [:]

        AnnotationRenderer.clearRenderCaches()
        for style in BlurStyle.allCases {
            let ann = Annotation(
                id: id,
                kind: .blur,
                start: baseRect.origin,
                end: CGPoint(x: baseRect.maxX, y: baseRect.maxY),
                blurStyle: style,
                redactionNonce: nonce
            )
            let doc = AnnotationDocument(image: img, scale: 1.0, annotations: [ann])
            let rendered = try #require(AnnotationRenderer.render(document: doc))
            outputs[style] = try Self.regionBytes(rendered, rect: baseRect)
        }
        #expect(outputs[.cleanMatte] != outputs[.syntheticMosaic])
    }

    @Test("blurStyle and redactionNonce survive crop, nested crop, resetCrop, 4 rotations, and duplicate")
    func blurStyleAndNonceSurviveCropResetCropRotationAndDuplicate() throws {
        #expect(BlurStyle.allCases.allSatisfy { $0.resistsTextDictionaryAttack })
        let img = try Self.makePatternSecretImage(variant: 3, width: 400, height: 300)
        let fixedNonce: UInt64 = 0x0F0E_0D0C_0B0A_0908
        let blur = Annotation(
            kind: .blur,
            start: CGPoint(x: 60, y: 50),
            end: CGPoint(x: 240, y: 160),
            blurStyle: .syntheticMosaic,
            redactionNonce: fixedNonce
        )
        let dup = blur.duplicated()
        guard case .blur(let duplicateStyle, let duplicateNonce) = dup.payload else {
            Issue.record("Expected blur payload")
            return
        }
        #expect(duplicateStyle == .syntheticMosaic)
        #expect(duplicateNonce != 0)
        #expect(duplicateNonce != fixedNonce)

        var doc = AnnotationDocument(image: img, scale: 1.0, annotations: [blur])
        let expectedPayload = AnnotationPayload.blur(style: .syntheticMosaic, redactionNonce: fixedNonce)
        try doc.crop(to: CGRect(x: 40, y: 30, width: 260, height: 180))
        #expect(doc.annotations.first?.payload == expectedPayload)

        try doc.crop(to: CGRect(x: 40, y: 40, width: 160, height: 100))
        #expect(doc.annotations.first?.payload == expectedPayload)

        doc.resetCrop()
        #expect(doc.annotations.first?.payload == expectedPayload)

        for _ in 0..<4 {
            try doc.rotateClockwise()
            #expect(doc.annotations.first?.payload == expectedPayload)
        }
    }

    @Test("redaction render latency comparison on 400x80 Retina region")
    func redactionRenderLatencyComparison() throws {
        let img = try Self.makeTokenImage(token: "LATENCY-TEST-123456", width: 1200, height: 360, fontSize: 32)
        let rect = CGRect(x: 100, y: 70, width: 400, height: 80)
        let clock = ContinuousClock()

        func measureMs(_ block: () throws -> Void) rethrows -> Double {
            let t0 = clock.now
            try block()
            let d = t0.duration(to: clock.now)
            return Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
        }

        for style in BlurStyle.allCases {
            let ann = Annotation(
                kind: .blur,
                start: rect.origin,
                end: CGPoint(x: rect.maxX, y: rect.maxY),
                blurStyle: style,
                redactionNonce: 0x55AA_55AA_1234_5678
            )
            let doc = AnnotationDocument(image: img, scale: 2.0, annotations: [ann])
            AnnotationRenderer.clearRenderCaches()
            let coldMs = measureMs { _ = AnnotationRenderer.render(document: doc) }
            let warmMs = measureMs { _ = AnnotationRenderer.render(document: doc) }
            print(String(format: "[phase1-perf] %@ cold=%.3fms warm=%.3fms", style.rawValue, coldMs, warmMs))
            #expect(coldMs >= 0 && warmMs >= 0)
        }
    }

    @Test("identical exterior edges with opposite interiors: white row stays white, green row stays green")
    func outlierBannerAndAvatarRejectCrossRowColorBleedAndCornerNotches() throws {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        func pixel(_ image: CGImage, x: Int, y: Int) throws -> (r: Int, g: Int, b: Int) {
            let data = try #require(image.dataProvider?.data)
            let ptr = try #require(CFDataGetBytePtr(data))
            let off = y * image.bytesPerRow + x * 4
            return (Int(ptr[off]), Int(ptr[off + 1]), Int(ptr[off + 2]))
        }
        func greenExcess(_ p: (r: Int, g: Int, b: Int)) -> Double {
            Double(p.g) - 0.5 * Double(p.r + p.b)
        }
        func maxChannelDiff(_ a: (r: Int, g: Int, b: Int), _ b: (r: Int, g: Int, b: Int)) -> Int {
            max(abs(a.r - b.r), max(abs(a.g - b.g), abs(a.b - b.b)))
        }

        // Scene A (Screenshot 1): white #EEEEF0 row right below bright green banner + left avatar
        let w = 560, h = 240
        let ctxA = try #require(CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctxA.setFillColor(CGColor(srgbRed: 238.0 / 255.0, green: 238.0 / 255.0, blue: 240.0 / 255.0, alpha: 1))
        ctxA.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctxA.setFillColor(CGColor(srgbRed: 81.0 / 255.0, green: 169.0 / 255.0, blue: 118.0 / 255.0, alpha: 1))
        ctxA.fill(CGRect(x: 0, y: h - 48, width: w, height: 48))
        ctxA.setFillColor(CGColor(srgbRed: 27.0 / 255.0, green: 42.0 / 255.0, blue: 24.0 / 255.0, alpha: 1))
        ctxA.fill(CGRect(x: 40, y: h - 155, width: 58, height: 90))
        let imgWhiteRow = try #require(ctxA.makeImage())
        let rectA = CGRect(x: 100, y: 50, width: 400, height: 120)

        // Scene B (Screenshot 3): identical exterior chrome (green top, avatar left, white bottom/right),
        // but 90.7% of the interior is the green banner RGB(81,169,118) with white overshoot along bottom/right.
        let ctxB = try #require(CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctxB.setFillColor(CGColor(srgbRed: 241.0 / 255.0, green: 241.0 / 255.0, blue: 243.0 / 255.0, alpha: 1))
        ctxB.fill(CGRect(x: 0, y: 0, width: w, height: h))
        // Green row spans top-down y: 15..<158 (overlaps 90%+ of rectA y: 50..<170) and x: 30..<490
        ctxB.setFillColor(CGColor(srgbRed: 81.0 / 255.0, green: 169.0 / 255.0, blue: 118.0 / 255.0, alpha: 1))
        ctxB.fill(CGRect(x: 30, y: h - 158, width: 460, height: 143))
        ctxB.setFillColor(CGColor(srgbRed: 27.0 / 255.0, green: 42.0 / 255.0, blue: 24.0 / 255.0, alpha: 1))
        ctxB.fill(CGRect(x: 40, y: h - 155, width: 58, height: 90))
        let imgGreenRow = try #require(ctxB.makeImage())

        for style in BlurStyle.allCases {
            // Scene A: must stay clean neutral white (zero green banner bleed, zero corner notch)
            let annA = Annotation(kind: .blur, start: rectA.origin, end: CGPoint(x: rectA.maxX, y: rectA.maxY), blurStyle: style, redactionNonce: 0x1234_5678_9ABC_DEF0)
            let outA = try #require(AnnotationRenderer.render(document: AnnotationDocument(image: imgWhiteRow, scale: 1.0, annotations: [annA])))
            for y in [58, 110, 162] {
                for x in stride(from: 112, to: 490, by: 24) {
                    let p = try pixel(outA, x: x, y: y)
                    #expect(abs(greenExcess(p)) < 5.0, "\(style) Scene A leaked green at (\(x),\(y)): \(p)")
                }
            }
            let cornerPairs: [((Int, Int), (Int, Int))] = [
                ((100, 50), (102, 52)),
                ((499, 50), (497, 52)),
                ((100, 169), (102, 167)),
                ((499, 169), (497, 167))
            ]
            let cornerTol = style == .cleanMatte ? 6 : 0
            for (c, inner) in cornerPairs {
                let cp = try pixel(outA, x: c.0, y: c.1)
                let ip = try pixel(outA, x: inner.0, y: inner.1)
                #expect(maxChannelDiff(cp, ip) <= cornerTol, "\(style) Scene A corner notch at \(c): \(cp) vs \(ip)")
            }

            // Scene B: must preserve vibrant green row (NO dead gray slab!)
            let annB = Annotation(kind: .blur, start: rectA.origin, end: CGPoint(x: rectA.maxX, y: rectA.maxY), blurStyle: style, redactionNonce: 0x1234_5678_9ABC_DEF0)
            let outB = try #require(AnnotationRenderer.render(document: AnnotationDocument(image: imgGreenRow, scale: 1.0, annotations: [annB])))
            let midGreen = try pixel(outB, x: 260, y: 105)
            let topGreen = try pixel(outB, x: 260, y: 65)
            #expect(greenExcess(midGreen) > 55.0, "\(style) Scene B turned green row gray at mid: \(midGreen)")
            #expect(greenExcess(topGreen) > 55.0, "\(style) Scene B turned green row gray at top: \(topGreen)")
            print(String(format: "[phase1-dual-scene] %@ whiteMid=%@ whiteGE=%+.1f | greenMid=%@ greenGE=%+.1f",
                         style.rawValue,
                         "\(try pixel(outA, x: 260, y: 105))", greenExcess(try pixel(outA, x: 260, y: 105)),
                         "\(midGreen)", greenExcess(midGreen)))
        }
    }

    @Test("block-median mosaic preserves white, green bubble, and 2x2 avatar colors without hue shift")
    func blockMedianMosaicPreservesBubbleAndAvatarColorsWithoutHueShift() throws {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        func pixel(_ img: CGImage, x: Int, y: Int) throws -> (r: Int, g: Int, b: Int) {
            let data = try #require(img.dataProvider?.data)
            let ptr = try #require(CFDataGetBytePtr(data))
            let off = y * img.bytesPerRow + x * 4
            return (Int(ptr[off]), Int(ptr[off + 1]), Int(ptr[off + 2]))
        }

        // 1. White surface + black text -> crisp neutral light silver-gray tiles (zero hue shift)
        let whiteImg = try Self.makeTokenImage(token: "SECRET-KEY-9876", width: 360, height: 120)
        let whiteRect = CGRect(x: 48, y: 34, width: 200, height: 44)
        let whiteAnn = Annotation(
            kind: .blur,
            start: whiteRect.origin,
            end: CGPoint(x: whiteRect.maxX, y: whiteRect.maxY),
            blurStyle: .syntheticMosaic,
            redactionNonce: 0x1234_5678_9ABC_DEF0
        )
        let whiteOut = try #require(AnnotationRenderer.render(document: AnnotationDocument(image: whiteImg, scale: 1.0, annotations: [whiteAnn])))
        var whiteLumas: [Double] = []
        var maxChannelSpread = 0
        for x in stride(from: 58, to: 240, by: 16) {
            let p = try pixel(whiteOut, x: x, y: 56)
            whiteLumas.append(0.2126 * Double(p.r) + 0.7152 * Double(p.g) + 0.0722 * Double(p.b))
            maxChannelSpread = max(maxChannelSpread, max(abs(p.r - p.g), max(abs(p.g - p.b), abs(p.r - p.b))))
        }
        whiteLumas.sort()
        let whiteMedianLuma = whiteLumas[whiteLumas.count / 2]
        #expect((195.0...238.0).contains(whiteMedianLuma), "Expected crisp WeChat-style neutral gray tiles on white, got medianLuma=\(whiteMedianLuma)")
        #expect(maxChannelSpread <= 2, "Expected zero hue shift on white text, got maxChannelSpread=\(maxChannelSpread)")

        // 2. WeChat green bubble RGB(157,242,159) + black text -> all tiles stay pure green
        let greenBg = CGColor(srgbRed: 157.0 / 255.0, green: 242.0 / 255.0, blue: 159.0 / 255.0, alpha: 1)
        let greenImg = try Self.makeTokenImage(token: "可以啊", width: 280, height: 90, background: greenBg)
        let greenRect = CGRect(x: 40, y: 20, width: 160, height: 48)
        let greenAnn = Annotation(
            kind: .blur,
            start: greenRect.origin,
            end: CGPoint(x: greenRect.maxX, y: greenRect.maxY),
            blurStyle: .syntheticMosaic,
            redactionNonce: 0x2468_1357_9ABC_DEF0
        )
        let greenOut = try #require(AnnotationRenderer.render(document: AnnotationDocument(image: greenImg, scale: 1.0, annotations: [greenAnn])))
        for x in stride(from: 52, to: 192, by: 20) {
            let p = try pixel(greenOut, x: x, y: 44)
            #expect(p.g > p.r + 60 && p.g > p.b + 60, "Expected pure green bubble mosaic at x=\(x), got \(p)")
        }
        let greenMatteAnn = Annotation(
            kind: .blur,
            start: greenRect.origin,
            end: CGPoint(x: greenRect.maxX, y: greenRect.maxY),
            blurStyle: .cleanMatte
        )
        let greenMatteOut = try #require(AnnotationRenderer.render(document: AnnotationDocument(image: greenImg, scale: 1.0, annotations: [greenMatteAnn])))
        let gm = try pixel(greenMatteOut, x: 100, y: 44)
        #expect(gm.g > gm.r + 55 && gm.g > gm.b + 55, "Expected pure green bubble frosted blur, got \(gm)")

        // 3. Compact 80x80@2x 4-quadrant avatar -> 2x2 distinct coarse blocks preserving layout
        let avW = 160, avH = 160
        let avCtx = try #require(CGContext(
            data: nil, width: avW, height: avH, bitsPerComponent: 8, bytesPerRow: avW * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        // CGContext Y-up: top half y = 80..<160, bottom half y = 0..<80
        avCtx.setFillColor(CGColor(srgbRed: 204.0 / 255.0, green: 180.0 / 255.0, blue: 156.0 / 255.0, alpha: 1)) // TL beige
        avCtx.fill(CGRect(x: 0, y: 80, width: 80, height: 80))
        avCtx.setFillColor(CGColor(srgbRed: 245.0 / 255.0, green: 245.0 / 255.0, blue: 245.0 / 255.0, alpha: 1)) // TR white
        avCtx.fill(CGRect(x: 80, y: 80, width: 80, height: 80))
        avCtx.setFillColor(CGColor(srgbRed: 150.0 / 255.0, green: 118.0 / 255.0, blue: 92.0 / 255.0, alpha: 1)) // BL brown
        avCtx.fill(CGRect(x: 0, y: 0, width: 80, height: 80))
        avCtx.setFillColor(CGColor(srgbRed: 47.0 / 255.0, green: 47.0 / 255.0, blue: 47.0 / 255.0, alpha: 1)) // BR dark gray
        avCtx.fill(CGRect(x: 80, y: 0, width: 80, height: 80))
        let avImg = try #require(avCtx.makeImage())
        let avAnn = Annotation(
            kind: .blur,
            start: .zero,
            end: CGPoint(x: 80, y: 80),
            blurStyle: .syntheticMosaic,
            redactionNonce: 0x0123_4567_89AB_CDEF
        )
        let avOut = try #require(AnnotationRenderer.render(document: AnnotationDocument(image: avImg, scale: 2.0, annotations: [avAnn])))
        let tl = try pixel(avOut, x: 40, y: 40)
        let tr = try pixel(avOut, x: 120, y: 40)
        let bl = try pixel(avOut, x: 40, y: 120)
        let br = try pixel(avOut, x: 120, y: 120)
        #expect(tl.r > br.r + 100 && tr.g > br.g + 120 && bl.r > br.r + 60)
        #expect(tl.r > tl.b + 25) // TL keeps warm beige hue
        #expect(bl.r > bl.b + 25) // BL keeps warm brown hue
        print(String(format: "[phase1-mosaic] whiteMedianLuma=%.1f maxSpread=%d greenSample=(%d,%d,%d) avatar=(TL:%@ TR:%@ BL:%@ BR:%@)",
                     whiteMedianLuma, maxChannelSpread,
                     try pixel(greenOut, x: 100, y: 44).r,
                     try pixel(greenOut, x: 100, y: 44).g,
                     try pixel(greenOut, x: 100, y: 44).b,
                     "\(tl)", "\(tr)", "\(bl)", "\(br)"))
    }

    @Test("zero-knob adaptive redaction resists all attacks and adapts across box sizes")
    func zeroKnobAdaptiveRedactionResistsAllAttacksAndAdaptsAcrossBoxSizes() throws {
        func lumaStats(_ bytes: [UInt8]) -> (mean: Double, std: Double, greenExcess: Double) {
            let pxCount = max(1, bytes.count / 4)
            var sumL = 0.0, sumR = 0.0, sumG = 0.0, sumB = 0.0
            var lumas: [Double] = []
            lumas.reserveCapacity(pxCount)
            for i in stride(from: 0, to: pxCount * 4, by: 4) {
                let r = Double(bytes[i]), g = Double(bytes[i + 1]), b = Double(bytes[i + 2])
                let l = 0.2126 * r + 0.7152 * g + 0.0722 * b
                lumas.append(l)
                sumL += l; sumR += r; sumG += g; sumB += b
            }
            let n = Double(pxCount)
            let mean = sumL / n
            let varSum = lumas.reduce(0.0) { $0 + ($1 - mean) * ($1 - mean) }
            let ge = (sumG / n) - 0.5 * ((sumR / n) + (sumB / n))
            return (mean, (varSum / n).squareRoot(), ge)
        }
        func distinctRGBCount(_ bytes: [UInt8]) -> Int {
            let pxCount = bytes.count / 4
            var colors = Set<UInt32>()
            for i in stride(from: 0, to: pxCount * 4, by: 4) {
                colors.insert((UInt32(bytes[i]) << 16) | (UInt32(bytes[i + 1]) << 8) | UInt32(bytes[i + 2]))
            }
            return colors.count
        }

        let fixedNonce: UInt64 = 0xDEAD_BEEF_1234_5678
        let tokens20 = [
            "AB12CD", "EF34GH", "IJ56KL", "MN78OP", "QR90ST",
            "UV13WX", "YZ24AB", "CD35EF", "GH46IJ", "KL57MN",
            "OP68QR", "ST79UV", "WX80YZ", "AZ91BY", "CX02DW",
            "EV14FU", "GT25HS", "IR36JQ", "KP47LO", "MN58PK"
        ]
        let extreme10 = ["IIIIII", "LLLLLL", "111111", "777777", "OOOOOO", "888888", "MMMMMM", "WWWWWW", "......", "######"]
        let cjk10 = ["可以啊", "确实有bug", "密码123456", "转账5000元", "身份证号", "手机号138", "验证码9527", "周一下午开会", "机密文件", "项目预算"]
        let greenBg = CGColor(srgbRed: 157.0 / 255.0, green: 242.0 / 255.0, blue: 159.0 / 255.0, alpha: 1)
        let darkBg = CGColor(srgbRed: 30.0 / 255.0, green: 30.0 / 255.0, blue: 30.0 / 255.0, alpha: 1)
        let secRect = CGRect(x: 48, y: 34, width: 160, height: 44)

        let securitySuites: [(String, [String], CGColor, NSColor, CGFloat, Bool)] = [
            ("20x 12pt regular white", tokens20, CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1), .black, 12, false),
            ("20x 18pt regular white", tokens20, CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1), .black, 18, false),
            ("10x 18pt extreme white", extreme10, CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1), .black, 18, false),
            ("10x 24pt bold extreme white", extreme10, CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1), .black, 24, true),
            ("10x CJK WeChat green", cjk10, greenBg, .black, 18, false),
            ("10x white on dark #1E1E1E", extreme10, darkBg, .white, 18, false)
        ]

        // 1. Fixed-nonce worst-case oracle across ALL 6 suites and BOTH styles
        for (suiteName, toks, bg, fg, sz, bold) in securitySuites {
            for style in BlurStyle.allCases {
                var templates: [[UInt8]] = []
                for tok in toks {
                    let img = try Self.makeTokenImage(token: tok, background: bg, textColor: fg, fontSize: sz, bold: bold)
                    let ann = Annotation(
                        kind: .blur,
                        start: secRect.origin,
                        end: CGPoint(x: secRect.maxX, y: secRect.maxY),
                        blurStyle: style,
                        redactionNonce: fixedNonce
                    )
                    let out = try #require(AnnotationRenderer.render(document: AnnotationDocument(image: img, scale: 1.0, annotations: [ann])))
                    templates.append(try Self.regionBytes(out, rect: secRect))
                }
                let unique = Set(templates).count
                var maxL2 = 0.0
                for i in 0..<templates.count {
                    for j in (i + 1)..<templates.count {
                        maxL2 = max(maxL2, Self.l2Distance(templates[i], templates[j]))
                    }
                }
                #expect(unique == 1 && maxL2 == 0.0, "\(suiteName) \(style) leaked: unique=\(unique), maxL2=\(maxL2)")
            }
        }

        // 1b. 7th security invariant: syntax-highlight ink color & presence invariance (red vs blue vs black vs empty == 0 bytes diff)
        let colorCases: [(String, NSColor)] = [("SECRET", .systemRed), ("SECRET", .systemBlue), ("SECRET", .black), ("", .black)]
        let whiteBg = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
        for style in BlurStyle.allCases {
            var colorTemplates: [[UInt8]] = []
            for (tok, fg) in colorCases {
                let img = try Self.makeTokenImage(token: tok, background: whiteBg, textColor: fg, fontSize: 20, bold: true)
                let ann = Annotation(
                    kind: .blur,
                    start: secRect.origin,
                    end: CGPoint(x: secRect.maxX, y: secRect.maxY),
                    blurStyle: style,
                    redactionNonce: fixedNonce
                )
                let out = try #require(AnnotationRenderer.render(document: AnnotationDocument(image: img, scale: 1.0, annotations: [ann])))
                colorTemplates.append(try Self.regionBytes(out, rect: secRect))
            }
            #expect(Set(colorTemplates).count == 1, "Ink color/presence leaked in \(style)")
        }

        // 2. Silky creamy frosted blur & crisp WeChat-style mosaic on white text (#F2F2F5) and green bubble
        let textBg = CGColor(srgbRed: 0xF2 / 255.0, green: 0xF2 / 255.0, blue: 0xF5 / 255.0, alpha: 1)
        let sampleImg = try Self.makeTokenImage(token: "密码：sk-9F2xA8mQ71", width: 520, height: 140, background: textBg, textColor: .black, fontSize: 32)
        // Keep the white-text test rect strictly inside the #F2F2F5 canvas (y=12..128), avoiding the 12px chrome bar at y=128..140.
        let rectPt = CGRect(x: 40, y: 20, width: 200, height: 44)
        let rectPx = CGRect(x: 80, y: 40, width: 400, height: 88)
        let matteOut = try #require(AnnotationRenderer.render(document: AnnotationDocument(
            image: sampleImg,
            scale: 2.0,
            annotations: [Annotation(kind: .blur, start: rectPt.origin, end: CGPoint(x: rectPt.maxX, y: rectPt.maxY), blurStyle: .cleanMatte, redactionNonce: fixedNonce)]
        )))
        let matteStats = lumaStats(try Self.regionBytes(matteOut, rect: rectPx))
        #expect(matteStats.mean >= 225.0 && matteStats.std <= 4.0, "Expected seamless clean white erase (mean>=225, std<=4), got \(matteStats)")

        let mosaicOut = try #require(AnnotationRenderer.render(document: AnnotationDocument(
            image: sampleImg,
            scale: 2.0,
            annotations: [Annotation(kind: .blur, start: rectPt.origin, end: CGPoint(x: rectPt.maxX, y: rectPt.maxY), blurStyle: .syntheticMosaic, redactionNonce: fixedNonce)]
        )))
        let mosaicBytes = try Self.regionBytes(mosaicOut, rect: rectPx)
        let mosaicStats = lumaStats(mosaicBytes)
        #expect(mosaicStats.std >= 6.0, "Expected crisp tonal mosaic contrast (std>=6), got \(mosaicStats)")

        // 3. Adaptive mosaic never collapses 48x20pt nickname or 44x44pt avatar to 1x1 solid slab
        let nickRectPt = CGRect(x: 40, y: 36, width: 48, height: 20)
        let nickRectPx = CGRect(x: 80, y: 72, width: 96, height: 40)
        let nickOut = try #require(AnnotationRenderer.render(document: AnnotationDocument(
            image: sampleImg,
            scale: 2.0,
            annotations: [Annotation(kind: .blur, start: nickRectPt.origin, end: CGPoint(x: nickRectPt.maxX, y: nickRectPt.maxY), blurStyle: .syntheticMosaic, redactionNonce: fixedNonce)]
        )))
        let nickColors = distinctRGBCount(try Self.regionBytes(nickOut, rect: nickRectPx))
        #expect(nickColors >= 3, "Expected >=3 mosaic tiles on 48x20pt nickname, got \(nickColors)")

        let avRectPt = CGRect(x: 40, y: 20, width: 44, height: 44)
        let avRectPx = CGRect(x: 80, y: 40, width: 88, height: 88)
        let avOut = try #require(AnnotationRenderer.render(document: AnnotationDocument(
            image: sampleImg,
            scale: 2.0,
            annotations: [Annotation(kind: .blur, start: avRectPt.origin, end: CGPoint(x: avRectPt.maxX, y: avRectPt.maxY), blurStyle: .syntheticMosaic, redactionNonce: fixedNonce)]
        )))
        let avColors = distinctRGBCount(try Self.regionBytes(avOut, rect: avRectPx))
        #expect(avColors >= 3, "Expected >=3 mosaic tiles on 44x44pt avatar, got \(avColors)")

        let bubbleImg = try Self.makeTokenImage(token: "可以啊", width: 280, height: 90, background: greenBg, textColor: .black, fontSize: 18)
        let bubbleRect = CGRect(x: 40, y: 20, width: 160, height: 48)
        var minGreenExcess = Double.infinity
        for style in BlurStyle.allCases {
            let ann = Annotation(kind: .blur, start: bubbleRect.origin, end: CGPoint(x: bubbleRect.maxX, y: bubbleRect.maxY), blurStyle: style, redactionNonce: fixedNonce)
            let out = try #require(AnnotationRenderer.render(document: AnnotationDocument(image: bubbleImg, scale: 1.0, annotations: [ann])))
            let st = lumaStats(try Self.regionBytes(out, rect: bubbleRect))
            minGreenExcess = min(minGreenExcess, st.greenExcess)
            #expect(st.greenExcess >= 55.0, "\(style) lost emerald green hue: greenExcess=\(st.greenExcess)")
        }

        // 4. Chrome Dark Mode #35363A + 4 dark shortcut icons anti-cliff & anti-halo regression (media_1798202924637_342608f7.jpg)
        let cw = 640, ch = 220
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let cctx = try #require(CGContext(
            data: nil, width: cw, height: ch, bitsPerComponent: 8, bytesPerRow: cw * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        cctx.setFillColor(CGColor(srgbRed: 53.0 / 255.0, green: 54.0 / 255.0, blue: 58.0 / 255.0, alpha: 1))
        cctx.fill(CGRect(x: 0, y: 0, width: cw, height: ch))
        let iconColors: [(CGFloat, CGFloat, CGFloat)] = [(0.9, 0.25, 0.25), (0.2, 0.55, 0.95), (0.2, 0.75, 0.45), (0.95, 0.65, 0.15)]
        let iconNames = ["YouTube", "GitHub", "Gmail", "Notion"]
        for i in 0..<4 {
            let cx = CGFloat(130 + i * 125)
            cctx.setFillColor(CGColor(srgbRed: 40.0 / 255.0, green: 40.0 / 255.0, blue: 42.0 / 255.0, alpha: 1))
            cctx.fillEllipse(in: CGRect(x: cx - 32, y: 76, width: 64, height: 64))
            cctx.setFillColor(CGColor(srgbRed: iconColors[i].0, green: iconColors[i].1, blue: iconColors[i].2, alpha: 1))
            cctx.fillEllipse(in: CGRect(x: cx - 14, y: 94, width: 28, height: 28))
            let attr = NSAttributedString(string: iconNames[i], attributes: [.font: NSFont.systemFont(ofSize: 18), .foregroundColor: NSColor.white])
            let line = CTLineCreateWithAttributedString(attr)
            cctx.textMatrix = .identity
            cctx.textPosition = CGPoint(x: cx - 32, y: 42)
            CTLineDraw(line, cctx)
        }
        let chromeImg = try #require(cctx.makeImage())
        let chromeBoxPt = CGRect(x: 35, y: 18, width: 250, height: 75)
        let chromeBoxPx = CGRect(x: 70, y: 36, width: 500, height: 150)

        func jumpMetrics(_ image: CGImage, box: CGRect) throws -> (maxInternal1pxJump: Int, topBorderHaloJump: Int) {
            let ptr = try #require(CFDataGetBytePtr(try #require(image.dataProvider?.data)))
            let bpr = image.bytesPerRow
            let x0 = Int(box.minX), y0 = Int(box.minY), x1 = Int(box.maxX), y1 = Int(box.maxY)
            var maxJ = 0
            for y in (y0 + 1)..<y1 {
                for x in (x0 + 1)..<x1 {
                    let o = y * bpr + x * 4
                    let ol = o - 4
                    let ou = o - bpr
                    let jl = max(abs(Int(ptr[o]) - Int(ptr[ol])), max(abs(Int(ptr[o + 1]) - Int(ptr[ol + 1])), abs(Int(ptr[o + 2]) - Int(ptr[ol + 2]))))
                    let ju = max(abs(Int(ptr[o]) - Int(ptr[ou])), max(abs(Int(ptr[o + 1]) - Int(ptr[ou + 1])), abs(Int(ptr[o + 2]) - Int(ptr[ou + 2]))))
                    maxJ = max(maxJ, max(jl, ju))
                }
            }
            let bx = Int(box.midX)
            let ob = max(0, y0 - 4) * bpr + bx * 4
            let op = (y0 + 2) * bpr + bx * 4
            let bJ = max(abs(Int(ptr[op]) - Int(ptr[ob])), max(abs(Int(ptr[op + 1]) - Int(ptr[ob + 1])), abs(Int(ptr[op + 2]) - Int(ptr[ob + 2]))))
            return (maxJ, bJ)
        }

        let chromeMatte = try #require(AnnotationRenderer.render(document: AnnotationDocument(
            image: chromeImg,
            scale: 2.0,
            annotations: [Annotation(kind: .blur, start: chromeBoxPt.origin, end: CGPoint(x: chromeBoxPt.maxX, y: chromeBoxPt.maxY), blurStyle: .cleanMatte, redactionNonce: fixedNonce)]
        )))
        let cmJump = try jumpMetrics(chromeMatte, box: chromeBoxPx)
        #expect(cmJump.maxInternal1pxJump <= 5, "cleanMatte dark contour cliff detected: maxInternal1pxJump=\(cmJump.maxInternal1pxJump)")
        #expect(cmJump.topBorderHaloJump <= 5, "cleanMatte dark border halo detected: topBorderHaloJump=\(cmJump.topBorderHaloJump)")

        let chromeMosaic = try #require(AnnotationRenderer.render(document: AnnotationDocument(
            image: chromeImg,
            scale: 2.0,
            annotations: [Annotation(kind: .blur, start: chromeBoxPt.origin, end: CGPoint(x: chromeBoxPt.maxX, y: chromeBoxPt.maxY), blurStyle: .syntheticMosaic, redactionNonce: fixedNonce)]
        )))
        let czJump = try jumpMetrics(chromeMosaic, box: chromeBoxPx)
        #expect(czJump.maxInternal1pxJump <= 16, "syntheticMosaic dark contour cliff detected: maxInternal1pxJump=\(czJump.maxInternal1pxJump)")
        #expect(czJump.topBorderHaloJump <= 10, "syntheticMosaic dark border glare detected: topBorderHaloJump=\(czJump.topBorderHaloJump)")

        print(String(format: "[phase1-adaptive] cleanMatte mean=%.1f std=%.2f | syntheticMosaic std=%.2f nickColors=%d avatarColors=%d | minGreenExcess=%.1f | security=7x2 ALL 1/N maxL2=0.00",
                     matteStats.mean, matteStats.std, mosaicStats.std, nickColors, avColors, minGreenExcess))
        print(String(format: "[phase1-chrome-dark] cleanMatte maxJump=%d haloJump=%d | syntheticMosaic maxJump=%d haloJump=%d",
                     cmJump.maxInternal1pxJump, cmJump.topBorderHaloJump, czJump.maxInternal1pxJump, czJump.topBorderHaloJump))
    }

    @Test("WeChat dark bubble crisp erase has zero bleed, split-edge 0-leak security, and chunky even+odd mosaic")
    func wechatDarkBubbleCrispEraseZeroBleedSplitEdgeSecurityAndChunkyMosaic() throws {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let fixedNonce: UInt64 = 0xDEAD_BEEF_1234_5678

        func makeBubbleImage(
            text: String,
            width: Int = 620,
            height: Int = 150,
            bubbleRect: CGRect = CGRect(x: 140, y: 39, width: 340, height: 73),
            leftPadPx: CGFloat = 28,
            fontSize: CGFloat = 18,
            bold: Bool = true
        ) throws -> CGImage {
            let ctx = try #require(CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            // WeChat dark bg #282829 (40,40,41)
            ctx.setFillColor(CGColor(srgbRed: 40.0 / 255.0, green: 40.0 / 255.0, blue: 41.0 / 255.0, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            // Convert top-down bubbleRect into CGContext Y-up coords
            let cgBubble = CGRect(
                x: bubbleRect.minX,
                y: CGFloat(height) - bubbleRect.maxY,
                width: bubbleRect.width,
                height: bubbleRect.height
            )
            ctx.setFillColor(CGColor(srgbRed: 121.0 / 255.0, green: 212.0 / 255.0, blue: 162.0 / 255.0, alpha: 1))
            ctx.addPath(CGPath(roundedRect: cgBubble, cornerWidth: 12, cornerHeight: 12, transform: nil))
            ctx.fillPath()

            let font = bold ? NSFont.boldSystemFont(ofSize: fontSize * 2) : NSFont.systemFont(ofSize: fontSize * 2)
            let attr = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.black])
            let line = CTLineCreateWithAttributedString(attr)
            ctx.textMatrix = .identity
            ctx.textPosition = CGPoint(x: cgBubble.minX + leftPadPx, y: cgBubble.minY + 24)
            CTLineDraw(line, ctx)
            return try #require(ctx.makeImage())
        }

        // 1. Sloppy wide drag (x=26..492, y=28..122 @ 2x) over dark bg + green bubble
        let wideImg = try makeBubbleImage(text: "那个傻逼想出来的功能", width: 620, height: 150, bubbleRect: CGRect(x: 140, y: 39, width: 340, height: 73), leftPadPx: 20, fontSize: 16, bold: false)
        let boxPx = CGRect(x: 26, y: 28, width: 466, height: 94)
        let boxPt = CGRect(x: 13, y: 14, width: 233, height: 47)
        let wideAnn = Annotation(kind: .blur, start: boxPt.origin, end: CGPoint(x: boxPt.maxX, y: boxPt.maxY), blurStyle: .cleanMatte, redactionNonce: fixedNonce)
        let wideOut = try #require(AnnotationRenderer.render(document: AnnotationDocument(image: wideImg, scale: 2.0, annotations: [wideAnn])))
        let wPtr = try #require(CFDataGetBytePtr(try #require(wideOut.dataProvider?.data)))
        let wBpr = wideOut.bytesPerRow

        var leftGreenLeak = 0
        let midY = Int(boxPx.midY)
        for x in 26..<120 {
            let off = midY * wBpr + x * 4
            if abs(Int(wPtr[off + 1]) - Int(wPtr[off])) > 4 { leftGreenLeak += 1 }
        }
        #expect(leftGreenLeak == 0, "Left dark background leaked green on \(leftGreenLeak) pixels")

        let topMarginOff = 32 * wBpr + 300 * 4
        let botMarginOff = 117 * wBpr + 300 * 4
        let insideOff = midY * wBpr + 300 * 4
        let topG = Int(wPtr[topMarginOff + 1])
        let botG = Int(wPtr[botMarginOff + 1])
        let insideGE = Double(wPtr[insideOff + 1]) - 0.5 * Double(Int(wPtr[insideOff]) + Int(wPtr[insideOff + 2]))
        #expect(topG < 65, "Top dark margin turned green: g=\(topG)")
        #expect(botG < 65, "Bottom dark margin turned green: g=\(botG)")
        #expect(insideGE >= 55.0, "Bubble interior lost vibrant green: ge=\(insideGE)")

        // 2. Split-edge known-font dictionary attack (18pt Bold at 4pt and 8pt padding)
        let corpus = ["那个傻逼想出来的功能", "完全不同的另外一句话", "WWWWWWWWWW", "iiiiiiiiii", "1234567890", "0000000000"]
        let secBoxPx = CGRect(x: 20, y: 14, width: 575, height: 102)
        let secBoxPt = CGRect(x: 10, y: 7, width: 287.5, height: 51)
        var maxSplitL2 = 0.0
        for padPt in [4.0, 8.0] {
            var templates: [[UInt8]] = []
            for text in corpus {
                let img = try makeBubbleImage(
                    text: text,
                    width: 620,
                    height: 130,
                    bubbleRect: CGRect(x: 140, y: 28, width: 440, height: 74),
                    leftPadPx: padPt * 2.0,
                    fontSize: 18,
                    bold: true
                )
                let ann = Annotation(kind: .blur, start: secBoxPt.origin, end: CGPoint(x: secBoxPt.maxX, y: secBoxPt.maxY), blurStyle: .cleanMatte, redactionNonce: fixedNonce)
                let out = try #require(AnnotationRenderer.render(document: AnnotationDocument(image: img, scale: 2.0, annotations: [ann])))
                templates.append(try Self.regionBytes(out, rect: secBoxPx))
            }
            let unique = Set(templates).count
            var maxL2 = 0.0
            for i in 0..<templates.count {
                for j in (i + 1)..<templates.count {
                    maxL2 = max(maxL2, Self.l2Distance(templates[i], templates[j]))
                }
            }
            maxSplitL2 = max(maxSplitL2, maxL2)
            #expect(unique == 1 && maxL2 == 0.0, "SplitEdge pad=\(padPt)pt leaked: unique=\(unique) maxL2=\(maxL2)")
        }

        // 3. Chunky uniform even+odd mosaic transition counts on 44x44pt avatar (2x2) & 160x44pt bubble (7x2)
        func countAxisTransitions(_ img: CGImage, rect: CGRect) throws -> (xTrans: Int, yTrans: Int) {
            let ptr = try #require(CFDataGetBytePtr(try #require(img.dataProvider?.data)))
            let bpr = img.bytesPerRow
            let x0 = Int(rect.minX), x1 = Int(rect.maxX)
            let y0 = Int(rect.minY), y1 = Int(rect.maxY)
            let sampleY = y0 + max(1, (y1 - y0) / 4)
            let sampleX = x0 + max(1, (x1 - x0) / 4)
            var xTrans = 0
            for x in (x0 + 1)..<x1 {
                let a = sampleY * bpr + (x - 1) * 4
                let b = sampleY * bpr + x * 4
                if ptr[a] != ptr[b] || ptr[a + 1] != ptr[b + 1] || ptr[a + 2] != ptr[b + 2] { xTrans += 1 }
            }
            var yTrans = 0
            for y in (y0 + 1)..<y1 {
                let a = (y - 1) * bpr + sampleX * 4
                let b = y * bpr + sampleX * 4
                if ptr[a] != ptr[b] || ptr[a + 1] != ptr[b + 1] || ptr[a + 2] != ptr[b + 2] { yTrans += 1 }
            }
            return (xTrans, yTrans)
        }

        let avCtx = try #require(CGContext(
            data: nil, width: 88, height: 88, bitsPerComponent: 8, bytesPerRow: 88 * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        avCtx.setFillColor(CGColor(srgbRed: 0.78, green: 0.68, blue: 0.56, alpha: 1))
        avCtx.fill(CGRect(x: 0, y: 0, width: 88, height: 88))
        let avImg = try #require(avCtx.makeImage())
        let avOut = try #require(AnnotationRenderer.render(document: AnnotationDocument(
            image: avImg, scale: 2.0,
            annotations: [Annotation(kind: .blur, start: .zero, end: CGPoint(x: 44, y: 44), blurStyle: .syntheticMosaic, redactionNonce: fixedNonce)]
        )))
        let avGrid = try countAxisTransitions(avOut, rect: CGRect(x: 0, y: 0, width: 88, height: 88))
        #expect(avGrid.xTrans == 1 && avGrid.yTrans == 1, "Expected 2x2 mosaic (1x1 interior boundaries) on 44x44pt avatar, got \(avGrid)")

        let bubCtx = try #require(CGContext(
            data: nil, width: 320, height: 88, bitsPerComponent: 8, bytesPerRow: 320 * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        bubCtx.setFillColor(CGColor(srgbRed: 121.0 / 255.0, green: 212.0 / 255.0, blue: 162.0 / 255.0, alpha: 1))
        bubCtx.fill(CGRect(x: 0, y: 0, width: 320, height: 88))
        let bubImg = try #require(bubCtx.makeImage())
        let bubOut = try #require(AnnotationRenderer.render(document: AnnotationDocument(
            image: bubImg, scale: 2.0,
            annotations: [Annotation(kind: .blur, start: .zero, end: CGPoint(x: 160, y: 44), blurStyle: .syntheticMosaic, redactionNonce: fixedNonce)]
        )))
        let bubGrid = try countAxisTransitions(bubOut, rect: CGRect(x: 0, y: 0, width: 320, height: 88))
        #expect(bubGrid.xTrans == 6 && bubGrid.yTrans == 1, "Expected 7x2 mosaic (6x1 interior boundaries) on 160x44pt bubble, got \(bubGrid)")

        print(String(format: "[phase1-f1-proof] leftGreenLeak=%dpx topG=%d botG=%d insideGE=%.1f | splitEdgeMaxL2=%.2f (unique=1/6) | avatarMosaic=%dx%d bubbleMosaic=%dx%d",
                     leftGreenLeak, topG, botG, insideGE, maxSplitL2,
                     avGrid.xTrans + 1, avGrid.yTrans + 1,
                     bubGrid.xTrans + 1, bubGrid.yTrans + 1))
    }

    @Test("Connected-component filter erases 260pt QR codes and 56pt bold digits while preserving dark+green bubbles")
    func qrCodeAndGiantBoldTextAreCompletelyErasedByConnectedComponentFilter() throws {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let fixedNonce: UInt64 = 0xDEAD_BEEF_CAFE_0001

        // 1. 260x260pt QR code (29x29 modules + 3 finder patterns) — previously leaked 44.4% flat black QR blocks
        let qrPx = 520, q = 40, total = qrPx + q * 2
        let qrCtx = try #require(CGContext(
            data: nil, width: total, height: total, bitsPerComponent: 8, bytesPerRow: total * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        qrCtx.setFillColor(.white)
        qrCtx.fill(CGRect(x: 0, y: 0, width: total, height: total))
        let mod = 18
        func drawFinder(_ ox: Int, _ oy: Int) {
            qrCtx.setFillColor(.black); qrCtx.fill(CGRect(x: ox, y: oy, width: 7 * mod, height: 7 * mod))
            qrCtx.setFillColor(.white); qrCtx.fill(CGRect(x: ox + mod, y: oy + mod, width: 5 * mod, height: 5 * mod))
            qrCtx.setFillColor(.black); qrCtx.fill(CGRect(x: ox + 2 * mod, y: oy + 2 * mod, width: 3 * mod, height: 3 * mod))
        }
        drawFinder(q, q); drawFinder(q + 22 * mod, q); drawFinder(q, q + 22 * mod)
        var rng: UInt64 = 42
        qrCtx.setFillColor(.black)
        for my in 0..<29 {
            for mx in 0..<29 {
                if (mx < 8 && my < 8) || (mx >= 21 && my < 8) || (mx < 8 && my >= 21) { continue }
                rng = rng &* 6364136223846793005 &+ 1
                if (rng >> 63) == 1 {
                    qrCtx.fill(CGRect(x: q + mx * mod, y: q + my * mod, width: mod, height: mod))
                }
            }
        }
        let qrImg = try #require(qrCtx.makeImage())
        let qrRectPt = CGRect(x: 10, y: 10, width: Double(qrPx + 40) / 2.0, height: Double(qrPx + 40) / 2.0)
        let qrOut = try #require(AnnotationRenderer.render(document: AnnotationDocument(
            image: qrImg, scale: 2.0,
            annotations: [Annotation(kind: .blur, start: qrRectPt.origin, end: CGPoint(x: qrRectPt.maxX, y: qrRectPt.maxY), blurStyle: .cleanMatte, redactionNonce: fixedNonce)]
        )))
        let qrPtr = try #require(CFDataGetBytePtr(try #require(qrOut.dataProvider?.data)))
        // Verify all 3 QR finder-pattern centers (originally 0 black) are completely erased to white background (>200)
        // and CIDetector finds 0 QR codes. (Interior coarse 30pt block-median may stay gray when a 30pt cell has >50% ink.)
        let finderCenters = [(q + 3 * mod + mod / 2, q + 3 * mod + mod / 2),
                             (q + 25 * mod + mod / 2, q + 3 * mod + mod / 2),
                             (q + 3 * mod + mod / 2, q + 25 * mod + mod / 2)]
        var minFinderLuma = 255
        for (fx, fy) in finderCenters {
            let o = fy * qrOut.bytesPerRow + fx * 4
            minFinderLuma = min(minFinderLuma, Int(qrPtr[o]))
        }
        let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: CIContext(options: [.useSoftwareRenderer: true]), options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
        let qrDetected = detector?.features(in: CIImage(cgImage: qrOut)).count ?? 0
        #expect(minFinderLuma >= 200, "Expected QR finder centers erased to white (>=200), got \(minFinderLuma)")
        #expect(qrDetected == 0, "Expected 0 detected QR codes after F1 CC filter, got \(qrDetected)")

        // 2. Giant 56pt Bold digits "¥1,234,567" on white
        let bw = 800, bh = 220
        let bCtx = try #require(CGContext(
            data: nil, width: bw, height: bh, bitsPerComponent: 8, bytesPerRow: bw * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        bCtx.setFillColor(.white)
        bCtx.fill(CGRect(x: 0, y: 0, width: bw, height: bh))
        let font = NSFont.boldSystemFont(ofSize: 112)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "¥1,234,567", attributes: [.font: font, .foregroundColor: NSColor.black]))
        bCtx.textMatrix = .identity
        bCtx.textPosition = CGPoint(x: 60, y: 50)
        CTLineDraw(line, bCtx)
        let bigImg = try #require(bCtx.makeImage())
        let bigOut = try #require(AnnotationRenderer.render(document: AnnotationDocument(
            image: bigImg, scale: 2.0,
            annotations: [Annotation(kind: .blur, start: CGPoint(x: 15, y: 10), end: CGPoint(x: 385, y: 100), blurStyle: .cleanMatte, redactionNonce: fixedNonce)]
        )))
        let bPtr = try #require(CFDataGetBytePtr(try #require(bigOut.dataProvider?.data)))
        var bigDarkPx = 0
        for y in 20..<200 {
            for x in 30..<770 {
                let o = y * bigOut.bytesPerRow + x * 4
                if bPtr[o] < 180 { bigDarkPx += 1 }
            }
        }
        #expect(bigDarkPx == 0, "Expected 0 surviving dark pixels from 56pt Bold text, got \(bigDarkPx)")

        print("[audit-f1-cc] minFinderLuma=\(minFinderLuma) qrDetected=\(qrDetected) giant56ptBoldDarkPx=\(bigDarkPx)")
    }

    @Test("Markdown white page with inline code pills and 8 bullet lines erases with zero ghost bands and zero text leak")
    func markdownWhitePageWithInlineCodePillsAndEightBulletLinesErasesZeroGhosts() throws {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let fixedNonce: UInt64 = 0xCAFE_BABE_8888_4242
        let w = 854, h = 486
        let linesCorpus: [[String]] = [
            ["• Lint 棘轮：lint-ui-invariants.sh 全部通过", "• 编译警告：0 个警告（Debug + Release）", "• 单元测试：539 / 539 全部通过", "• Intelligence：OCR 0.184s 翻译复制", "• Delay：倒计时取消与非法参数校验", "• Pin：置顶窗口缩放透明度跨桌面", "• Scrolling：P50 2.74ms P95 3.33ms", "• HDR：S1-S6 全绿 fdDelta=0 签名有效"],
            ["• Secret Token：sk-9911-ABCD-XYZ", "• Password：Hunter2!@2026-Prod", "• Database：postgres://root:pass@db", "• PrivateKey：BEGIN OPENSSH KEY", "• Email：alice@example.org 内部", "• Phone：+86 138-0000-1234", "• Address：Building 42 Floor 8", "• Notes：Confidential Roadmap Q4"],
            ["", "", "", "", "", "", "", ""],
            ["• 0000000000000000000000000000", "• WWWWWWWWWWWWWWWWWWWWWWWWWWWW", "• iiiiiiiiiiiiiiiiiiiiiiiiiiii", "• ████████████████████████████", "• 1234567890123456789012345678", "• ABCDEFGHIJKLMNOPQRSTUVWXYZ01", "• abcdefghijklmnopqrstuvwxyz99", "• !@#$%^&*()_+-=[]{}|;:',.<>?/"]
        ]

        func renderMarkdownPage(_ lines: [String]) throws -> CGImage {
            let ctx = try #require(CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            // Keep clean header above the redaction box (mirroring uploaded screenshot)
            let header = NSAttributedString(string: "三、端到端全量验收结果 (main @ 0be5281)", attributes: [
                .font: NSFont.boldSystemFont(ofSize: 20),
                .foregroundColor: NSColor.black
            ])
            let hLine = CTLineCreateWithAttributedString(header)
            ctx.textMatrix = .identity
            ctx.textPosition = CGPoint(x: 42, y: CGFloat(h - 52))
            CTLineDraw(hLine, ctx)

            for (idx, text) in lines.enumerated() where !text.isEmpty {
                let y = CGFloat(h - 110 - idx * 42)
                // Draw inline light-gray code pill (#F3F4F6, rgb 243,244,246) whose RGB d^2 to white is 0.00527
                let pillRect = CGRect(x: 110, y: y - 5, width: 220, height: 24)
                ctx.setFillColor(CGColor(srgbRed: 243.0 / 255.0, green: 244.0 / 255.0, blue: 246.0 / 255.0, alpha: 1))
                ctx.addPath(CGPath(roundedRect: pillRect, cornerWidth: 6, cornerHeight: 6, transform: nil))
                ctx.fillPath()
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                    .font: NSFont.systemFont(ofSize: 15, weight: .medium),
                    .foregroundColor: NSColor.black
                ]))
                ctx.textMatrix = .identity
                ctx.textPosition = CGPoint(x: 56, y: y)
                CTLineDraw(line, ctx)
            }
            return try #require(ctx.makeImage())
        }

        let boxPt = CGRect(x: 20, y: 40, width: Double(w / 2) - 40, height: Double(h / 2) - 48)
        let boxPx = CGRect(x: boxPt.minX * 2, y: boxPt.minY * 2, width: boxPt.width * 2, height: boxPt.height * 2)
        var outputs: [[UInt8]] = []
        var firstMinLuma = 255.0
        var firstGhostBands = 0

        for (i, lines) in linesCorpus.enumerated() {
            let page = try renderMarkdownPage(lines)
            let ann = Annotation(kind: .blur, start: boxPt.origin, end: CGPoint(x: boxPt.maxX, y: boxPt.maxY), blurStyle: .cleanMatte, redactionNonce: fixedNonce)
            let out = try #require(AnnotationRenderer.render(document: AnnotationDocument(image: page, scale: 2.0, annotations: [ann])))
            let bytes = try Self.regionBytes(out, rect: boxPx)
            outputs.append(bytes)
            if i == 0 {
                let ptr = try #require(CFDataGetBytePtr(try #require(out.dataProvider?.data)))
                let bpr = out.bytesPerRow
                var rowMins: [Double] = []
                for py in Int(boxPx.minY)..<Int(boxPx.maxY) {
                    var rMin = 255.0
                    for px in Int(boxPx.minX)..<Int(boxPx.maxX) {
                        let o = py * bpr + px * 4
                        let luma = 0.2126 * Double(ptr[o]) + 0.7152 * Double(ptr[o + 1]) + 0.0722 * Double(ptr[o + 2])
                        if luma < rMin { rMin = luma }
                    }
                    rowMins.append(rMin)
                    if rMin < firstMinLuma { firstMinLuma = rMin }
                }
                var inBand = false
                for m in rowMins {
                    if m < 251.0 {
                        if !inBand { firstGhostBands += 1; inBand = true }
                    } else {
                        inBand = false
                    }
                }
            }
        }

        let uniqueCount = Set(outputs).count
        var maxL2 = 0.0
        for i in 0..<outputs.count {
            for j in (i + 1)..<outputs.count {
                maxL2 = max(maxL2, Self.l2Distance(outputs[i], outputs[j]))
            }
        }
        let maxDelta = 255.0 - firstMinLuma
        print(String(format: "[cleanMatte-v2-after] ghost_bands=%d min_luma=%.1f max_delta_from_white=%.1f markdown_unique=%d max_l2=%.2f",
                     firstGhostBands, firstMinLuma, maxDelta, uniqueCount, maxL2))
        #expect(firstGhostBands == 0, "Expected 0 ghost text/pill bands on white markdown page, got \(firstGhostBands) (minLuma=\(firstMinLuma))")
        #expect(firstMinLuma >= 251.0, "Expected pure white erase with micro-grain (>=251), got \(firstMinLuma)")
        #expect(uniqueCount == 1 && maxL2 == 0.0, "Expected 0-bit content leak across markdown pages, got unique=\(uniqueCount) maxL2=\(maxL2)")
    }
}
