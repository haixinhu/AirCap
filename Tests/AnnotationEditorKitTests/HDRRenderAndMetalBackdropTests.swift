@testable import AnnotationEditorKit
import CoreFoundationKit
import CoreGraphics
import Foundation
@testable import ImageProcessingKit
import Testing

struct HDRRenderAndMetalBackdropTests {
    private static func makeFloat16P3(
        width: Int,
        height: Int,
        fill: (Float16, Float16, Float16, Float16) = (0.35, 0.45, 0.55, 1.0),
        hotPixels: [(x: Int, y: Int, r: Float16, g: Float16, b: Float16)] = [],
        headroom: Float = 4.0,
        transparentBorder: Bool = false
    ) -> CGImage {
        let bpr = width * 8
        var data = Data(count: bpr * height)
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            let fp = base.assumingMemoryBound(to: Float16.self)
            for y in 0..<height {
                for x in 0..<width {
                    let off = (y * width + x) * 4
                    if transparentBorder && (x < 4 || y < 4 || x >= width - 4 || y >= height - 4) {
                        fp[off] = 0
                        fp[off + 1] = 0
                        fp[off + 2] = 0
                        fp[off + 3] = 0
                    } else {
                        fp[off] = fill.0
                        fp[off + 1] = fill.1
                        fp[off + 2] = fill.2
                        fp[off + 3] = fill.3
                    }
                }
            }
            for hp in hotPixels {
                guard hp.x >= 0, hp.x < width, hp.y >= 0, hp.y < height else { continue }
                let off = (hp.y * width + hp.x) * 4
                fp[off] = hp.r
                fp[off + 1] = hp.g
                fp[off + 2] = hp.b
                fp[off + 3] = 1.0
            }
        }
        let info = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedLast.rawValue
                | CGBitmapInfo.floatComponents.rawValue
                | CGBitmapInfo.byteOrder16Little.rawValue
        )
        let raw = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 16,
            bitsPerPixel: 64,
            bytesPerRow: bpr,
            space: BitmapContextFactory.extendedLinearDisplayP3,
            bitmapInfo: info,
            provider: CGDataProvider(data: data as CFData)!,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )!
        return headroom > 1.001 ? BitmapContextFactory.attachingHeadroom(headroom, to: raw) : raw
    }

    private static func makeSDRDisplayP3(width: Int, height: Int, alphaBorder: Bool = false) -> CGImage {
        let cs = CGColorSpace(name: CGColorSpace.displayP3)!
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        if alphaBorder {
            ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.setFillColor(CGColor(colorSpace: cs, components: [0.22, 0.52, 0.86, 1.0])!)
            ctx.fill(CGRect(x: 10, y: 10, width: width - 20, height: height - 20))
        } else {
            ctx.setFillColor(CGColor(colorSpace: cs, components: [0.22, 0.52, 0.86, 1.0])!)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.setFillColor(CGColor(colorSpace: cs, components: [0.95, 0.88, 0.35, 1.0])!)
            ctx.fill(CGRect(x: width / 4, y: height / 4, width: width / 2, height: height / 2))
        }
        return ctx.makeImage()!
    }

    private static func float16Pixel(_ image: CGImage, x: Int, y: Int) -> (Float, Float, Float, Float)? {
        guard image.bitsPerComponent == 16,
              image.bitsPerPixel == 64,
              let data = image.dataProvider?.data,
              let ptr = CFDataGetBytePtr(data) else { return nil }
        let row = UnsafeRawPointer(ptr.advanced(by: y * image.bytesPerRow)).assumingMemoryBound(to: Float16.self)
        let off = x * 4
        return (Float(row[off]), Float(row[off + 1]), Float(row[off + 2]), Float(row[off + 3]))
    }

    private static func meanAbsDiffRGBA8(_ a: CGImage, _ b: CGImage, inset: Int = 0) -> Double {
        let w = min(a.width, b.width)
        let h = min(a.height, b.height)
        guard let da = a.dataProvider?.data, let db = b.dataProvider?.data,
              let pa = CFDataGetBytePtr(da), let pb = CFDataGetBytePtr(db) else {
            return .infinity
        }
        var sum = 0.0
        var count = 0
        for y in inset..<(h - inset) {
            let ra = pa.advanced(by: y * a.bytesPerRow)
            let rb = pb.advanced(by: y * b.bytesPerRow)
            for x in inset..<(w - inset) {
                let off = x * 4
                for c in 0..<4 {
                    sum += abs(Double(Int(ra[off + c]) - Int(rb[off + c])))
                    count += 1
                }
            }
        }
        return count > 0 ? sum / Double(count) : 0
    }

    @Test
    func flagsOffKeepsSDR8BitRenderingUnchanged() {
        let src = Self.makeFloat16P3(
            width: 128,
            height: 96,
            hotPixels: [(x: 64, y: 48, r: 4.0, g: 2.0, b: 1.0)],
            headroom: 4.0
        )
        let backdrop = BackdropPalette.config(for: .oceanTeal, padding: 20, logicalSize: CGSize(width: 128, height: 96))
        let doc = AnnotationDocument(
            image: src,
            scale: 1.0,
            annotations: [
                Annotation(kind: .rectangle, start: CGPoint(x: 30, y: 20), end: CGPoint(x: 80, y: 60), color: .red, lineWidth: 3)
            ],
            backdrop: backdrop
        )
        let rendered = HDRFeatureFlags.withOverrides([
            HDRFeatureFlags.pipelineKey: false,
            HDRFeatureFlags.renderKey: false,
            HDRFeatureFlags.metalBackdropKey: false
        ]) {
            AnnotationRenderer.render(document: doc)
        }
        #expect(rendered != nil)
        #expect(rendered?.bitsPerComponent == 8)
    }

    @Test
    func hdrFloat16RenderPreserves4xPeakAcrossAnnotationsEffectsAndGeometry() throws {
        // Put bright 4.0x hot patch in top-left quadrant (16..<28, 16..<28) for rotation + blur + magnifier checks
        var hot: [(x: Int, y: Int, r: Float16, g: Float16, b: Float16)] = []
        for y in 16..<28 {
            for x in 16..<28 {
                hot.append((x: x, y: y, r: 4.0, g: 2.5, b: 1.5))
            }
        }
        // Single bright pixel for exact rotation coordinate verification at (x=10, y=5)
        hot.append((x: 10, y: 5, r: 4.0, g: 0.25, b: 0.5))
        // Uncovered bright pixel inside spotlight cutout at (x=80, y=60)
        hot.append((x: 80, y: 60, r: 4.0, g: 1.0, b: 1.0))

        let srcW = 120
        let srcH = 90
        let src = Self.makeFloat16P3(width: srcW, height: srcH, fill: (0.25, 0.25, 0.25, 1.0), hotPixels: hot, headroom: 4.0)

        try HDRFeatureFlags.withOverrides([
            HDRFeatureFlags.renderKey: true,
            HDRFeatureFlags.metalBackdropKey: false
        ]) {
            let doc = AnnotationDocument(
                image: src,
                scale: 1.0,
                annotations: [
                    Annotation(kind: .rectangle, start: CGPoint(x: 4, y: 4), end: CGPoint(x: 34, y: 34), color: .red, lineWidth: 2),
                    Annotation(kind: .spotlight, start: CGPoint(x: 70, y: 50), end: CGPoint(x: 92, y: 72), dimOpacity: 0.5),
                    Annotation(kind: .highlighter, start: CGPoint(x: 40, y: 75), end: CGPoint(x: 90, y: 75), color: RGBAColor(red: 1, green: 0.92, blue: 0.35), lineWidth: 10, points: [CGPoint(x: 40, y: 75), CGPoint(x: 90, y: 75)]),
                    Annotation(kind: .blur, start: CGPoint(x: 14, y: 14), end: CGPoint(x: 30, y: 30), blurStyle: .cleanMatte),
                    Annotation(kind: .magnifier, start: CGPoint(x: 70, y: 10), end: CGPoint(x: 106, y: 46), magnification: 2.0)
                ]
            )
            let rendered = try #require(AnnotationRenderer.render(document: doc))
            #expect(rendered.bitsPerComponent == 16)
            #expect(rendered.contentHeadroom >= 3.9)
            let meta = HDRImageInspector.inspect(rendered)
            #expect(meta.isHDR)
            #expect(meta.peakLinear >= 3.9)

            // Verify BOTH frosted blur and block-median mosaic never leak sparse 4.0 HDR strokes (<30% coverage)
            var sparseHDRStrokes: [(x: Int, y: Int, r: Float16, g: Float16, b: Float16)] = []
            var sparseDarkStrokes: [(x: Int, y: Int, r: Float16, g: Float16, b: Float16)] = []
            for y in 20..<60 {
                for x in 20..<60 where (x - 20) % 8 < 2 {
                    sparseHDRStrokes.append((x: x, y: y, r: 4.0, g: 4.0, b: 4.0))
                    sparseDarkStrokes.append((x: x, y: y, r: 0.0, g: 0.0, b: 0.0))
                }
            }
            let sdrWithSparseHDR = Self.makeFloat16P3(
                width: 80,
                height: 80,
                fill: (0.25, 0.25, 0.25, 1.0),
                hotPixels: sparseHDRStrokes,
                headroom: 4.0
            )
            let hdrWithSparseDark = Self.makeFloat16P3(
                width: 80,
                height: 80,
                fill: (3.0, 1.8, 1.2, 1.0),
                hotPixels: sparseDarkStrokes,
                headroom: 4.0
            )
            for style in BlurStyle.allCases {
                let sparsePatch = try #require(AnnotationRenderer.makeZeroLeakRedactionImage(
                    for: sdrWithSparseHDR,
                    pixelRect: CGRect(x: 20, y: 20, width: 40, height: 40),
                    scale: 1.0,
                    style: style,
                    nonce: 42
                ))
                #expect(sparsePatch.bitsPerComponent == 16)
                #expect(HDRImageInspector.inspect(sparsePatch).peakLinear < 1.0)

                let hdrPatch = try #require(AnnotationRenderer.makeZeroLeakRedactionImage(
                    for: hdrWithSparseDark,
                    pixelRect: CGRect(x: 20, y: 20, width: 40, height: 40),
                    scale: 1.0,
                    style: style,
                    nonce: 42
                ))
                #expect(hdrPatch.bitsPerComponent == 16)
                #expect(hdrPatch.contentHeadroom >= 3.9)
                #expect(HDRImageInspector.inspect(hdrPatch).peakLinear > 1.5)
            }

            // Verify rotateClockwise preserves exact pixel coordinate: (x=10, y=5) -> (newX = srcH - 1 - y = 84, newY = 10)
            var rotDoc = AnnotationDocument(image: src, scale: 1.0)
            try rotDoc.rotateClockwise()
            #expect(rotDoc.image.width == srcH)
            #expect(rotDoc.image.height == srcW)
            #expect(rotDoc.image.bitsPerComponent == 16)
            #expect(rotDoc.image.contentHeadroom >= 3.9)
            let moved = try #require(Self.float16Pixel(rotDoc.image, x: srcH - 1 - 5, y: 10))
            #expect(abs(moved.0 - 4.0) < 0.05)
            #expect(abs(moved.1 - 0.25) < 0.05)

            // Verify crop preserves HDR peak and headroom
            var cropDoc = AnnotationDocument(image: src, scale: 1.0)
            try cropDoc.crop(to: CGRect(x: 64, y: 44, width: 32, height: 32))
            #expect(cropDoc.image.bitsPerComponent == 16)
            #expect(cropDoc.image.contentHeadroom >= 3.9)
            #expect(HDRImageInspector.inspect(cropDoc.image).peakLinear >= 3.95)
        }
    }

    @Test
    func metalBackdropMatchesCPUSDRPreservesHDRPeakAndFallsBackForTransparency() throws {
        guard MetalRenderContext.shared.isMetalAvailable else {
            return
        }
        BackdropRenderer.clearCache()
        let sdr = Self.makeSDRDisplayP3(width: 240, height: 160)
        let pad = 28.0
        let cfg = BackdropPalette.config(for: .oceanTeal, padding: pad, logicalSize: CGSize(width: 240, height: 160))
        let outW = 240 + Int(pad * 2)
        let outH = 160 + Int(pad * 2)

        let cpuSDR = try #require(HDRFeatureFlags.withOverrides([
            HDRFeatureFlags.renderKey: false,
            HDRFeatureFlags.metalBackdropKey: false
        ]) {
            BackdropRenderer.renderedImage(
                image: sdr,
                logicalSize: CGSize(width: 240, height: 160),
                config: cfg,
                pixelWidth: outW,
                pixelHeight: outH,
                zoom: 1.0
            )
        })
        let metalSDR = try #require(HDRFeatureFlags.withOverrides([
            HDRFeatureFlags.renderKey: false,
            HDRFeatureFlags.metalBackdropKey: true
        ]) {
            BackdropRenderer.renderedImage(
                image: sdr,
                logicalSize: CGSize(width: 240, height: 160),
                config: cfg,
                pixelWidth: outW,
                pixelHeight: outH,
                zoom: 1.0
            )
        })
        #expect(metalSDR.bitsPerComponent == 8)
        #expect((metalSDR.colorSpace?.name as String?) == (CGColorSpace.displayP3 as String))
        let interiorMAE = Self.meanAbsDiffRGBA8(cpuSDR, metalSDR, inset: Int(pad) + 12)
        let overallMAE = Self.meanAbsDiffRGBA8(cpuSDR, metalSDR, inset: 0)
        #expect(interiorMAE < 2.0)
        #expect(overallMAE < 10.0)

        let hdr = Self.makeFloat16P3(
            width: 240,
            height: 160,
            fill: (0.4, 0.5, 0.6, 1.0),
            hotPixels: [(x: 120, y: 80, r: 4.0, g: 1.2, b: 1.0)],
            headroom: 4.0
        )
        let metalHDR = try #require(HDRFeatureFlags.withOverrides([
            HDRFeatureFlags.renderKey: true,
            HDRFeatureFlags.metalBackdropKey: true
        ]) {
            BackdropRenderer.renderedImage(
                image: hdr,
                logicalSize: CGSize(width: 240, height: 160),
                config: cfg,
                pixelWidth: outW,
                pixelHeight: outH,
                zoom: 1.0
            )
        })
        #expect(metalHDR.bitsPerComponent == 16)
        #expect((metalHDR.colorSpace?.name as String?) == (CGColorSpace.extendedLinearDisplayP3 as String))
        #expect(metalHDR.contentHeadroom >= 3.9)
        #expect(HDRImageInspector.inspect(metalHDR).peakLinear >= 3.95)

        // Transparent border forces CPU fallback so backdrop shows cleanly through transparent pixels
        let transparentSDR = Self.makeSDRDisplayP3(width: 120, height: 80, alphaBorder: true)
        let transCfg = BackdropPalette.config(for: .warmSunset, padding: 20, logicalSize: CGSize(width: 120, height: 80))
        let transOut = try #require(HDRFeatureFlags.withOverrides([
            HDRFeatureFlags.metalBackdropKey: true
        ]) {
            BackdropRenderer.renderedImage(
                image: transparentSDR,
                logicalSize: CGSize(width: 120, height: 80),
                config: transCfg,
                pixelWidth: 160,
                pixelHeight: 120,
                zoom: 1.0
            )
        })
        #expect(transOut.bitsPerComponent == 8)
        let pxData = try #require(transOut.dataProvider?.data)
        let ptr = try #require(CFDataGetBytePtr(pxData))
        let off = (22 * transOut.bytesPerRow) + (22 * 4)
        // Pixel (22,22) is inside transparent border of foreground, so warmSunset backdrop color must show (not black/zero)
        #expect(ptr[off + 3] == 255)
        #expect(Int(ptr[off]) > 140)
    }

    @Test
    func metalShaderLibraryCompilesBackdropKernelAndMatchesDiskFile() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let shaderURL = repoRoot.appendingPathComponent("Shaders/AirCapShaders.metal")
        let diskSource = try String(contentsOf: shaderURL, encoding: .utf8)
        #expect(diskSource.trimmingCharacters(in: .whitespacesAndNewlines) == MetalRenderContext.embeddedShaderSource.trimmingCharacters(in: .whitespacesAndNewlines))

        if MetalRenderContext.shared.isMetalAvailable {
            let pipeline = MetalRenderContext.shared.computePipeline(named: "aircap_backdrop_composite")
            #expect(pipeline != nil)
        }
    }

    @Test("audit: 2x Retina Backdrop Metal path matches CPU padding (80px), and HDRToneMapper handles noneSkipLast + +Inf")
    func retinaBackdropMetalMatchesCPUPaddingAndHDRToneMapperHandlesNoneSkipLastAndInf() throws {
        // 1. 2x Retina Metal backdrop padding must be 80px (40pt * 2x), not 40px
        let imgW = 400, imgH = 240
        let cs = CGColorSpace(name: CGColorSpace.displayP3)!
        let imgCtx = try #require(CGContext(
            data: nil, width: imgW, height: imgH, bitsPerComponent: 8, bytesPerRow: imgW * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        imgCtx.setFillColor(CGColor(red: 0.95, green: 0.15, blue: 0.15, alpha: 1))
        imgCtx.fill(CGRect(x: 0, y: 0, width: imgW, height: imgH))
        let srcImg = try #require(imgCtx.makeImage())
        let cfg = BackdropConfig(padding: 40, cornerRadius: 0, shadowRadius: 0, outerCornerRadius: 0)
        let logicalSize = CGSize(width: 200, height: 120)
        let targetRect = CGRect(x: 0, y: 0, width: 280, height: 200)
        let pw = 560, ph = 400 // 2x Retina backing pixels

        func sampleBackdrop(metal: Bool) throws -> (Int, Int, Int) {
            try HDRFeatureFlags.withOverrides([HDRFeatureFlags.metalBackdropKey: metal]) {
                let outCtx = try #require(CGContext(
                    data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: pw * 4,
                    space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ))
                // Simulate 2x Retina graphics context: user space is 280x200pt, device space is 560x400px
                outCtx.scaleBy(x: 2.0, y: 2.0)
                BackdropRenderer.draw(
                    image: srcImg,
                    logicalSize: logicalSize,
                    config: cfg,
                    in: targetRect,
                    cg: outCtx,
                    zoom: 1.0
                )
                let cg = try #require(outCtx.makeImage())
                let ptr = try #require(CFDataGetBytePtr(try #require(cg.dataProvider?.data)))
                // x=60px is inside the 80px padding band (should NOT be red!), x=100px IS inside the content image
                let padOff = 200 * cg.bytesPerRow + 60 * 4
                return (Int(ptr[padOff]), Int(ptr[padOff + 1]), Int(ptr[padOff + 2]))
            }
        }
        let cpuPad = try sampleBackdrop(metal: false)
        let metalPad = try sampleBackdrop(metal: true)
        #expect(abs(cpuPad.0 - metalPad.0) <= 6 && abs(cpuPad.1 - metalPad.1) <= 6 && abs(cpuPad.2 - metalPad.2) <= 6,
                "2x Retina Metal backdrop mismatch vs CPU at x=60px: metal=\(metalPad) cpu=\(cpuPad)")

        // 2. HDRToneMapper handles .noneSkipLast with zeroed alpha byte and +Inf channel without wiping to black
        let tw = 8, th = 8
        var f16Buf = [UInt16](repeating: 0, count: tw * th * 4)
        for i in 0..<(tw * th) {
            if i == 0 {
                f16Buf[i * 4] = Float16.infinity.bitPattern
                f16Buf[i * 4 + 1] = Float16.infinity.bitPattern
                f16Buf[i * 4 + 2] = Float16.infinity.bitPattern
            } else {
                f16Buf[i * 4] = Float16(0.5).bitPattern
                f16Buf[i * 4 + 1] = Float16(0.5).bitPattern
                f16Buf[i * 4 + 2] = Float16(0.5).bitPattern
            }
            f16Buf[i * 4 + 3] = 0 // undefined skipped alpha channel!
        }
        let f16Data = f16Buf.withUnsafeBytes { Data($0) }
        let skipInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
        let skipProvider = try #require(CGDataProvider(data: f16Data as CFData))
        let skipImg = try #require(CGImage(
            width: tw, height: th, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: tw * 8,
            space: BitmapContextFactory.extendedLinearDisplayP3, bitmapInfo: skipInfo,
            provider: skipProvider,
            decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
        let mapped = try #require(HDRToneMapper.toneMapToSDRDisplayP3(skipImg, sourceHeadroom: 2.0))
        let mPtr = try #require(CFDataGetBytePtr(try #require(mapped.dataProvider?.data)))
        // Pixel 0 (+Inf) must map to white (255,255,255,255); pixel 1 (0.5 linear) must stay opaque mid-bright (>150, alpha=255)
        #expect(mPtr[0] == 255 && mPtr[1] == 255 && mPtr[2] == 255 && mPtr[3] == 255, "+Inf pixel mapped wrong: (\(mPtr[0]),\(mPtr[1]),\(mPtr[2]),\(mPtr[3]))")
        #expect(mPtr[4] > 150 && mPtr[7] == 255, ".noneSkipLast pixel wiped: (\(mPtr[4]),\(mPtr[5]),\(mPtr[6]),\(mPtr[7]))")

        print("[audit-backdrop-hdr] metalPad=\(metalPad) cpuPad=\(cpuPad) infPx=(\(mPtr[0]),\(mPtr[3])) skipPx=(\(mPtr[4]),\(mPtr[7]))")
    }
}
