import CoreFoundationKit
import CoreGraphics
import CoreImage
import Foundation
@testable import ImageProcessingKit
import Testing

private func makeFloat16LinearImage(
    width: Int,
    height: Int,
    fill: Float16 = 1.0,
    mutate: ((UnsafeMutablePointer<Float16>) -> Void)? = nil
) throws -> CGImage {
    let bpr = width * 8
    var bytes = Data(count: bpr * height)
    bytes.withUnsafeMutableBytes { raw in
        guard let base = raw.baseAddress else { return }
        let fp = base.assumingMemoryBound(to: Float16.self)
        let total = width * height * 4
        for i in 0..<total {
            fp[i] = fill
        }
        mutate?(fp)
    }
    let provider = try #require(CGDataProvider(data: bytes as CFData))
    let bitmapInfo = CGBitmapInfo(
        rawValue: CGImageAlphaInfo.premultipliedLast.rawValue
            | CGBitmapInfo.floatComponents.rawValue
            | CGBitmapInfo.byteOrder16Little.rawValue
    )
    return try #require(CGImage(
        width: width,
        height: height,
        bitsPerComponent: 16,
        bitsPerPixel: 64,
        bytesPerRow: bpr,
        space: BitmapContextFactory.extendedLinearDisplayP3,
        bitmapInfo: bitmapInfo,
        provider: provider,
        decode: nil,
        shouldInterpolate: true,
        intent: .defaultIntent
    ))
}

private func makeSDR8BitImage(width: Int, height: Int, colorSpace: CGColorSpace) throws -> CGImage {
    let ctx = try #require(CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.95, 0.96, 0.98, 1.0])!)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return try #require(ctx.makeImage())
}

@Test
func hdrFeatureFlagsDefaultOffAndSupportIsolatedTaskLocalOverridesAndRollback() {
    #expect(!HDRFeatureFlags.pipelineEnabled)
    #expect(!HDRFeatureFlags.captureEnabled)
    #expect(!HDRFeatureFlags.renderEnabled)
    #expect(!HDRFeatureFlags.displayEnabled)
    #expect(!HDRFeatureFlags.exportEnabled)
    #expect(!HDRFeatureFlags.metalBackdropEnabled)

    HDRFeatureFlags.withOverrides([HDRFeatureFlags.pipelineKey: true]) {
        #expect(HDRFeatureFlags.pipelineEnabled)
        #expect(HDRFeatureFlags.captureEnabled)
        #expect(HDRFeatureFlags.renderEnabled)
        #expect(HDRFeatureFlags.displayEnabled)
        #expect(HDRFeatureFlags.exportEnabled)
        #expect(HDRFeatureFlags.metalBackdropEnabled)

        HDRFeatureFlags.withOverrides([HDRFeatureFlags.renderKey: false]) {
            #expect(HDRFeatureFlags.pipelineEnabled)
            #expect(!HDRFeatureFlags.renderEnabled)
            #expect(HDRFeatureFlags.captureEnabled)
        }
        #expect(HDRFeatureFlags.renderEnabled)
    }
    #expect(!HDRFeatureFlags.pipelineEnabled)
}

@Test
func hdrImageInspectorFastPathsSDRAndDetectsSinglePixelPeakAcrossRandomCoordinates() throws {
    let srgb = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))

    for cs in [srgb, p3] {
        let sdr = try makeSDR8BitImage(width: 128, height: 96, colorSpace: cs)
        let meta = HDRImageInspector.inspect(sdr)
        #expect(!meta.isHDR)
        #expect(meta.peakLinear == 1.0)
        #expect(meta.contentHeadroom == 1.0)
        #expect(meta.bitsPerComponent == 8)
        #expect(!meta.isFloatComponents)
    }

    let flatF16 = try makeFloat16LinearImage(width: 129, height: 97, fill: 1.0)
    let flatMeta = HDRImageInspector.inspect(flatF16)
    #expect(!flatMeta.isHDR)
    #expect(abs(flatMeta.peakLinear - 1.0) < 0.01)

    let dims = [(257, 131), (256, 128)]
    var state: UInt64 = 0x51A7_E9C3_1234_ABCD
    func nextInt(_ upper: Int) -> Int {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Int((state >> 33) % UInt64(upper))
    }

    for i in 0..<10 {
        let (w, h) = dims[i % dims.count]
        let px = nextInt(w)
        let py = nextInt(h)
        let img = try makeFloat16LinearImage(width: w, height: h, fill: 0.8) { fp in
            let off = (py * w + px) * 4
            fp[off] = 4.0
            fp[off + 1] = 0.5
            fp[off + 2] = 0.5
            fp[off + 3] = 1.0
        }
        let meta = HDRImageInspector.inspect(img)
        #expect(meta.isHDR, "Failed to detect single HDR pixel at (\(px), \(py)) in \(w)x\(h)")
        #expect(abs(meta.peakLinear - 4.0) < 0.01)
        #expect(meta.contentHeadroom >= 3.99)
        #expect(abs(meta.peakEV - 2.0) < 0.02)
    }

    let nonFinite = try makeFloat16LinearImage(width: 64, height: 64, fill: 0.5) { fp in
        fp[0] = .nan
        fp[4] = .infinity
        fp[8] = -.infinity
        fp[12] = -0.5
        fp[13] = -0.25
        fp[14] = -1.0
    }
    let nfMeta = HDRImageInspector.inspect(nonFinite)
    #expect(!nfMeta.isHDR)
    #expect(nfMeta.peakLinear.isFinite)
    #expect(nfMeta.peakLinear >= 0.0)
}

@Test
func bitmapContextFactoryRespectsFeatureFlagAndConservesContentHeadroom() throws {
    let hdrInput = try makeFloat16LinearImage(width: 64, height: 64, fill: 1.0) { fp in
        fp[0] = 3.5
    }
    #expect(BitmapContextFactory.resolvedPrecision(for: hdrInput) == .sdr8Bit)
    #expect(BitmapContextFactory.resolvedPrecision(for: hdrInput, forceHDR: true) == .hdrFloat16)

    HDRFeatureFlags.withOverrides([HDRFeatureFlags.renderKey: true]) {
        #expect(BitmapContextFactory.resolvedPrecision(for: hdrInput) == .hdrFloat16)
    }

    let ctx = try #require(BitmapContextFactory.makeContext(width: 64, height: 64, precision: .hdrFloat16))
    ctx.draw(hdrInput, in: CGRect(x: 0, y: 0, width: 64, height: 64))
    let output = try #require(BitmapContextFactory.makeCGImage(from: ctx, headroom: 4.0))
    #expect(output.bitsPerComponent == 16)
    #expect(output.colorSpace?.name == CGColorSpace.extendedLinearDisplayP3)
    #expect(abs(output.contentHeadroom - 4.0) < 0.01)

    let sdrCtx = try #require(BitmapContextFactory.makeContext(
        width: 32,
        height: 32,
        precision: .sdr8Bit,
        colorSpace: CGColorSpaceCreateDeviceRGB()
    ))
    let sdrOut = try #require(BitmapContextFactory.makeCGImage(from: sdrCtx))
    #expect(sdrOut.bitsPerComponent == 8)
    #expect(sdrOut.colorSpace?.name == CGColorSpace.sRGB)
}

@Test
func metalRenderContextInitializesGracefullyAndPreservesFloat16PeakWhenGPUAvailable() throws {
    let ctx = MetalRenderContext.shared
    let src = try makeFloat16LinearImage(width: 32, height: 32, fill: 0.75) { fp in
        fp[(10 * 32 + 12) * 4] = 4.0
    }
    let ci = CIImage(cgImage: src)
    let filter = try #require(CIFilter(
        name: "CIAreaMaximum",
        parameters: [kCIInputImageKey: ci, kCIInputExtentKey: CIVector(cgRect: ci.extent)]
    ))
    let out = try #require(filter.outputImage)
    var px = [Float](repeating: 0, count: 4)
    ctx.ciContext.render(
        out,
        toBitmap: &px,
        rowBytes: 16,
        bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
        format: .RGBAf,
        colorSpace: BitmapContextFactory.extendedLinearDisplayP3
    )
    #expect(abs(px[0] - 4.0) < 0.02)

    if ctx.isMetalAvailable {
        let pso = try #require(ctx.computePipeline(named: "aircap_passthrough_half"))
        #expect(pso.maxTotalThreadsPerThreadgroup >= 64)
        let bpr = 32 * 8
        var srcBytes = Data(count: bpr * 32)
        srcBytes.withUnsafeMutableBytes { raw in
            let fp = raw.baseAddress!.assumingMemoryBound(to: Float16.self)
            for i in 0..<(32 * 32 * 4) { fp[i] = 0.5 }
            fp[(10 * 32 + 12) * 4] = 4.0
        }
        let result = try #require(srcBytes.withUnsafeBytes { raw in
            ctx.runFloat16Passthrough(
                width: 32,
                height: 32,
                sourceBytes: raw.baseAddress!,
                sourceBytesPerRow: bpr
            )
        })
        result.data.withUnsafeBytes { rawOut in
            let fp = rawOut.baseAddress!.assumingMemoryBound(to: Float16.self)
            #expect(fp[(10 * 32 + 12) * 4] == 4.0)
            #expect(fp[0] == 0.5)
        }
    }
}
