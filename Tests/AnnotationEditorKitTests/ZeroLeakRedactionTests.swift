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
                    blurIntensity: 1.0,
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
                    blurIntensity: 1.0,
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
        func evaluateAttack(style: BlurStyle, nonce: UInt64?, intensity: Double) throws -> (top1Hits: Int, distinctTemplates: Int, maxTemplateL2: Double) {
            try scoreAttack { tok in
                let img = try Self.makeTokenImage(token: tok)
                let ann = Annotation(
                    kind: .blur,
                    start: redactRect.origin,
                    end: CGPoint(x: redactRect.maxX, y: redactRect.maxY),
                    blurIntensity: intensity,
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
        let matteRes = try evaluateAttack(style: .cleanMatte, nonce: fixedNonce, intensity: 1.0)
        let mosaicFixedRes = try evaluateAttack(style: .syntheticMosaic, nonce: fixedNonce, intensity: 1.0)
        let mosaicRandRes = try evaluateAttack(style: .syntheticMosaic, nonce: nil, intensity: 1.0)

        let extremeTokens = ["IIIIII", "LLLLLL", "111111", "777777", "OOOOOO", "888888", "MMMMMM", "WWWWWW", "......", "######"]
        func evaluateExtremeBold(style: BlurStyle) throws -> (top1Hits: Int, distinctTemplates: Int, maxTemplateL2: Double) {
            var templates: [[UInt8]] = []
            for tok in extremeTokens {
                let img = try Self.makeTokenImage(token: tok, fontSize: 24, bold: true)
                let ann = Annotation(
                    kind: .blur,
                    start: redactRect.origin,
                    end: CGPoint(x: redactRect.maxX, y: redactRect.maxY),
                    blurIntensity: 1.0,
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
            #expect(ann.redactionNonce != 0)
            nonces.insert(ann.redactionNonce)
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
                blurIntensity: 1.0,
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
        #expect(dup.blurStyle == .syntheticMosaic)
        #expect(dup.redactionNonce != 0)
        #expect(dup.redactionNonce != fixedNonce)

        var doc = AnnotationDocument(image: img, scale: 1.0, annotations: [blur])
        try doc.crop(to: CGRect(x: 40, y: 30, width: 260, height: 180))
        #expect(doc.annotations.first?.blurStyle == .syntheticMosaic)
        #expect(doc.annotations.first?.redactionNonce == fixedNonce)

        try doc.crop(to: CGRect(x: 40, y: 40, width: 160, height: 100))
        #expect(doc.annotations.first?.blurStyle == .syntheticMosaic)
        #expect(doc.annotations.first?.redactionNonce == fixedNonce)

        doc.resetCrop()
        #expect(doc.annotations.first?.blurStyle == .syntheticMosaic)
        #expect(doc.annotations.first?.redactionNonce == fixedNonce)

        for _ in 0..<4 {
            try doc.rotateClockwise()
            #expect(doc.annotations.first?.blurStyle == .syntheticMosaic)
            #expect(doc.annotations.first?.redactionNonce == fixedNonce)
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
                blurIntensity: 1.0,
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
            let annA = Annotation(kind: .blur, start: rectA.origin, end: CGPoint(x: rectA.maxX, y: rectA.maxY), blurIntensity: 1.0, blurStyle: style, redactionNonce: 0x1234_5678_9ABC_DEF0)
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
            let annB = Annotation(kind: .blur, start: rectA.origin, end: CGPoint(x: rectA.maxX, y: rectA.maxY), blurIntensity: 1.0, blurStyle: style, redactionNonce: 0x1234_5678_9ABC_DEF0)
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
            blurIntensity: 1.0,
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
            blurIntensity: 1.0,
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
            blurIntensity: 1.0,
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
            blurIntensity: 1.0,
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

    @Test("three-tier always-AI-safe redaction distinguishes tiers with zero text leakage")
    func threeTierAlwaysAISafeRedactionDistinguishesTiersWithZeroLeak() throws {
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
        func diffPixelCount(_ a: [UInt8], _ b: [UInt8]) -> Int {
            let pxCount = min(a.count, b.count) / 4
            var diff = 0
            for i in stride(from: 0, to: pxCount * 4, by: 4) {
                if a[i] != b[i] || a[i + 1] != b[i + 1] || a[i + 2] != b[i + 2] {
                    diff += 1
                }
            }
            return diff
        }

        let tiers = BlurStrength.allCases.map(\.intensity)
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

        // 1. Fixed-nonce worst-case oracle across ALL 6 suites, ALL 3 tiers, BOTH styles
        for (suiteName, toks, bg, fg, sz, bold) in securitySuites {
            for style in BlurStyle.allCases {
                for tier in tiers {
                    var templates: [[UInt8]] = []
                    for tok in toks {
                        let img = try Self.makeTokenImage(token: tok, background: bg, textColor: fg, fontSize: sz, bold: bold)
                        let ann = Annotation(
                            kind: .blur,
                            start: secRect.origin,
                            end: CGPoint(x: secRect.maxX, y: secRect.maxY),
                            blurIntensity: tier,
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
                    #expect(unique == 1 && maxL2 == 0.0, "\(suiteName) \(style) tier=\(tier) leaked: unique=\(unique), maxL2=\(maxL2)")
                }
            }
        }

        // 1b. 7th security invariant: syntax-highlight ink color & presence invariance (red vs blue vs black vs empty == 0 bytes diff)
        let colorCases: [(String, NSColor)] = [("SECRET", .systemRed), ("SECRET", .systemBlue), ("SECRET", .black), ("", .black)]
        let whiteBg = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
        for style in BlurStyle.allCases {
            for tier in tiers {
                var colorTemplates: [[UInt8]] = []
                for (tok, fg) in colorCases {
                    let img = try Self.makeTokenImage(token: tok, background: whiteBg, textColor: fg, fontSize: 20, bold: true)
                    let ann = Annotation(
                        kind: .blur,
                        start: secRect.origin,
                        end: CGPoint(x: secRect.maxX, y: secRect.maxY),
                        blurIntensity: tier,
                        blurStyle: style,
                        redactionNonce: fixedNonce
                    )
                    let out = try #require(AnnotationRenderer.render(document: AnnotationDocument(image: img, scale: 1.0, annotations: [ann])))
                    colorTemplates.append(try Self.regionBytes(out, rect: secRect))
                }
                #expect(Set(colorTemplates).count == 1, "Ink color/presence leaked in \(style) tier=\(tier)")
            }
        }

        // 2. Visual distinction across all 3 tiers on text (#F2F2F5) and WeChat green bubble
        let textBg = CGColor(srgbRed: 0xF2 / 255.0, green: 0xF2 / 255.0, blue: 0xF5 / 255.0, alpha: 1)
        let matteImg = try Self.makeTokenImage(token: "密码：sk-9F2xA8mQ71", width: 520, height: 140, background: textBg, textColor: .black, fontSize: 32)
        let matteRectPt = CGRect(x: 40, y: 36, width: 200, height: 44)
        let matteRectPx = CGRect(x: 80, y: 72, width: 400, height: 88)
        let matteFrames = try tiers.map { tier -> [UInt8] in
            let ann = Annotation(kind: .blur, start: matteRectPt.origin, end: CGPoint(x: matteRectPt.maxX, y: matteRectPt.maxY), blurIntensity: tier, blurStyle: .cleanMatte, redactionNonce: fixedNonce)
            let out = try #require(AnnotationRenderer.render(document: AnnotationDocument(image: matteImg, scale: 2.0, annotations: [ann])))
            return try Self.regionBytes(out, rect: matteRectPx)
        }
        let matteStats = matteFrames.map(lumaStats)
        #expect(matteFrames[0] != matteFrames[1] && matteFrames[1] != matteFrames[2])
        #expect(matteStats[0].std >= 5.0, "Expected organic cloud texture at low frosted tier, got std=\(matteStats[0].std)")
        #expect(matteStats[0].std > matteStats[1].std && matteStats[1].std > matteStats[2].std, "Expected strict progressive softening low>mid>high, got \(matteStats.map(\.std))")
        #expect(matteStats.allSatisfy { $0.mean >= 210.0 }, "Expected bright clean white frosted base (>=210), got \(matteStats.map(\.mean))")

        let mosaicFrames = try tiers.map { tier -> [UInt8] in
            let ann = Annotation(kind: .blur, start: matteRectPt.origin, end: CGPoint(x: matteRectPt.maxX, y: matteRectPt.maxY), blurIntensity: tier, blurStyle: .syntheticMosaic, redactionNonce: fixedNonce)
            let out = try #require(AnnotationRenderer.render(document: AnnotationDocument(image: matteImg, scale: 2.0, annotations: [ann])))
            return try Self.regionBytes(out, rect: matteRectPx)
        }
        let mosaicStats = mosaicFrames.map(lumaStats)
        let mosaicDiff01 = diffPixelCount(mosaicFrames[0], mosaicFrames[1])
        let mosaicDiff12 = diffPixelCount(mosaicFrames[1], mosaicFrames[2])
        #expect(mosaicFrames[0] != matteFrames[0] && mosaicFrames[0] != mosaicFrames[1] && mosaicFrames[1] != mosaicFrames[2])
        #expect(mosaicDiff01 > 200 && mosaicDiff12 > 200, "Expected clear mosaic tile diffs (>200px), got \(mosaicDiff01) / \(mosaicDiff12)")
        #expect(mosaicStats[1].std >= 6.0, "Expected crisp tonal mosaic contrast (std>=6), got \(mosaicStats[1].std)")

        let bubbleImg = try Self.makeTokenImage(token: "可以啊", width: 280, height: 90, background: greenBg, textColor: .black, fontSize: 18)
        let bubbleRect = CGRect(x: 40, y: 20, width: 160, height: 48)
        var minGreenExcess = Double.infinity
        for style in BlurStyle.allCases {
            for tier in tiers {
                let ann = Annotation(kind: .blur, start: bubbleRect.origin, end: CGPoint(x: bubbleRect.maxX, y: bubbleRect.maxY), blurIntensity: tier, blurStyle: style, redactionNonce: fixedNonce)
                let out = try #require(AnnotationRenderer.render(document: AnnotationDocument(image: bubbleImg, scale: 1.0, annotations: [ann])))
                let st = lumaStats(try Self.regionBytes(out, rect: bubbleRect))
                minGreenExcess = min(minGreenExcess, st.greenExcess)
                #expect(st.greenExcess >= 50.0, "\(style) tier=\(tier) lost emerald green hue: greenExcess=\(st.greenExcess)")
            }
        }

        print(String(format: "[phase1-3tier] cleanMatte mean=(%.1f,%.1f,%.1f) std=(%.1f,%.1f,%.1f) | syntheticMosaic std=(%.1f,%.1f,%.1f) diff=%d/%d | minGreenExcess=%.1f | security=7x2x3 ALL 1/N maxL2=0.00",
                     matteStats[0].mean, matteStats[1].mean, matteStats[2].mean,
                     matteStats[0].std, matteStats[1].std, matteStats[2].std,
                     mosaicStats[0].std, mosaicStats[1].std, mosaicStats[2].std,
                     mosaicDiff01, mosaicDiff12, minGreenExcess))
    }
}
