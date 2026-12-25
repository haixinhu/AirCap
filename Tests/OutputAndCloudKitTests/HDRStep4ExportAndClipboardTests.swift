import CoreFoundationKit
import CoreGraphics
import Foundation
import ImageIO
import ImageProcessingKit
import Testing
@testable import OutputAndCloudKit

private func makeSyntheticHDRImage(
    width: Int,
    height: Int,
    headroom: Float = 4.0,
    fill: Float = 0.4,
    includeAlpha: Bool = true
) throws -> CGImage {
    let ctx = try #require(
        BitmapContextFactory.makeContext(
            width: width,
            height: height,
            precision: .hdrFloat16,
            alphaInfo: .premultipliedLast
        )
    )
    let data = try #require(ctx.data)
    let ptr = data.assumingMemoryBound(to: Float16.self)
    for y in 0..<height {
        let isTop = y < height / 2
        for x in 0..<width {
            let idx = (y * width + x) * 4
            let isBright = isTop && x < width / 2
            let isTranslucent = includeAlpha && !isTop && x >= width / 2
            let a: Float = isTranslucent ? 0.5 : 1.0
            let r: Float = (isBright ? headroom : fill) * a
            let g: Float = (isBright ? headroom : min(fill, 0.3)) * a
            let b: Float = (isBright ? headroom : min(fill, 0.2)) * a
            ptr[idx + 0] = Float16(r)
            ptr[idx + 1] = Float16(g)
            ptr[idx + 2] = Float16(b)
            ptr[idx + 3] = Float16(a)
        }
    }
    return try #require(BitmapContextFactory.makeCGImage(from: ctx, headroom: headroom))
}

private func makeSyntheticSDRDisplayP3Image(width: Int, height: Int) throws -> CGImage {
    let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
    let ctx = try #require(
        CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: p3,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
    )
    ctx.setFillColor(CGColor(colorSpace: p3, components: [0.2, 0.5, 0.8, 1.0])!)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return try #require(ctx.makeImage())
}

private struct LinearRGBA: Sendable {
    let r: Float
    let g: Float
    let b: Float
    let a: Float
}

private func sampleLinearQuadrants(_ image: CGImage) throws -> (topLeft: LinearRGBA, bottomRight: LinearRGBA) {
    let w = image.width
    let h = image.height
    let ctx = try #require(
        BitmapContextFactory.makeContext(
            width: w,
            height: h,
            precision: .hdrFloat16,
            alphaInfo: .premultipliedLast
        )
    )
    ctx.interpolationQuality = .none
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    let ptr = try #require(ctx.data).assumingMemoryBound(to: Float16.self)

    func pixel(x: Int, y: Int) -> LinearRGBA {
        let i = (y * w + x) * 4
        return LinearRGBA(
            r: Float(ptr[i + 0]),
            g: Float(ptr[i + 1]),
            b: Float(ptr[i + 2]),
            a: Float(ptr[i + 3])
        )
    }

    return (
        topLeft: pixel(x: w / 4, y: h / 4),
        bottomRight: pixel(x: (3 * w) / 4, y: (3 * h) / 4)
    )
}

@Test
func defaultFlagOffPreservesLegacyFormatsAndNoGainMap() throws {
    let sdr = try makeSyntheticSDRDisplayP3Image(width: 256, height: 192)
    let hdr = try makeSyntheticHDRImage(width: 256, height: 192, headroom: 4.0)

    try HDRFeatureFlags.withOverrides([HDRFeatureFlags.exportKey: false]) {
        #expect(ImageExportFormat.allCases == [.png, .jpeg])

        let sdrJPEG = try ImageOutputService.encodedData(image: sdr, scale: 2.0, format: .jpeg, quality: 0.88)
        let sdrJPEGSrc = try #require(CGImageSourceCreateWithData(sdrJPEG.data as CFData, nil))
        #expect(CGImageSourceCopyAuxiliaryDataInfoAtIndex(sdrJPEGSrc, 0, kCGImageAuxiliaryDataTypeISOGainMap) == nil)

        let sdrPNG = try ImageOutputService.encodedData(image: sdr, scale: 2.0, format: .png, quality: 1.0)
        let sdrPNGSrc = try #require(CGImageSourceCreateWithData(sdrPNG.data as CFData, nil))
        #expect(CGImageSourceCopyAuxiliaryDataInfoAtIndex(sdrPNGSrc, 0, kCGImageAuxiliaryDataTypeISOGainMap) == nil)

        let hdrJPEG = try ImageOutputService.encodedData(image: hdr, scale: 2.0, format: .jpeg, quality: 0.88)
        let hdrJPEGSrc = try #require(CGImageSourceCreateWithData(hdrJPEG.data as CFData, nil))
        #expect(CGImageSourceCopyAuxiliaryDataInfoAtIndex(hdrJPEGSrc, 0, kCGImageAuxiliaryDataTypeISOGainMap) == nil)
    }
}

@Test
@MainActor
func hdrHEICAndJPEGExportEncodeValidISOGainMapsAndPreserveDPIAndAlpha() async throws {
    let hdr = try makeSyntheticHDRImage(width: 512, height: 384, headroom: 4.0, includeAlpha: true)
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("aircap-hdr-step4-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tempDir) }

    try await HDRFeatureFlags.withOverrides([HDRFeatureFlags.exportKey: true]) {
        #expect(ImageExportFormat.allCases == [.png, .jpeg, .heic])

        let heic = try ImageOutputService.encodedData(image: hdr, scale: 2.0, format: .heic, quality: 0.88)
        #expect(heic.effectiveFormat == .heic)
        let heicSrc = try #require(CGImageSourceCreateWithData(heic.data as CFData, nil))
        let heicProps = try #require(CGImageSourceCopyPropertiesAtIndex(heicSrc, 0, nil) as? [String: Any])
        #expect(abs(((heicProps[kCGImagePropertyDPIWidth as String] as? NSNumber)?.doubleValue ?? 0) - 144.0) < 0.5)
        #expect(abs(((heicProps[kCGImagePropertyDPIHeight as String] as? NSNumber)?.doubleValue ?? 0) - 144.0) < 0.5)
        #expect(CGImageSourceCopyAuxiliaryDataInfoAtIndex(heicSrc, 0, kCGImageAuxiliaryDataTypeISOGainMap) != nil)

        let heicSDR = try #require(CGImageSourceCreateImageAtIndex(heicSrc, 0, nil))
        #expect(heicSDR.bitsPerComponent == 8)
        let heicSDRSamples = try sampleLinearQuadrants(heicSDR)
        #expect(heicSDRSamples.topLeft.r >= 0.80)

        let hdrDecodeOpts: [CFString: Any] = [kCGImageSourceDecodeRequest: kCGImageSourceDecodeToHDR]
        let heicHDR = try #require(CGImageSourceCreateImageAtIndex(heicSrc, 0, hdrDecodeOpts as CFDictionary))
        #expect(heicHDR.contentHeadroom >= 3.5)
        let heicHDRSamples = try sampleLinearQuadrants(heicHDR)
        #expect(heicHDRSamples.topLeft.r >= 3.3)
        if MetalRenderContext.shared.isMetalAvailable {
            #expect(heicHDRSamples.topLeft.r >= 3.5)
            #expect((0.35...0.65).contains(heicHDRSamples.bottomRight.a))
        }

        let jpeg = try ImageOutputService.encodedData(image: hdr, scale: 2.0, format: .jpeg, quality: 0.88)
        #expect(jpeg.effectiveFormat == .jpeg)
        let jpegSrc = try #require(CGImageSourceCreateWithData(jpeg.data as CFData, nil))
        let jpegProps = try #require(CGImageSourceCopyPropertiesAtIndex(jpegSrc, 0, nil) as? [String: Any])
        #expect(abs(((jpegProps[kCGImagePropertyDPIWidth as String] as? NSNumber)?.doubleValue ?? 0) - 144.0) < 0.5)
        #expect(abs(((jpegProps[kCGImagePropertyDPIHeight as String] as? NSNumber)?.doubleValue ?? 0) - 144.0) < 0.5)
        #expect(CGImageSourceCopyAuxiliaryDataInfoAtIndex(jpegSrc, 0, kCGImageAuxiliaryDataTypeISOGainMap) != nil)

        let jpegSDR = try #require(CGImageSourceCreateImageAtIndex(jpegSrc, 0, nil))
        #expect(jpegSDR.bitsPerComponent == 8)
        let jpegSDRSamples = try sampleLinearQuadrants(jpegSDR)
        #expect(jpegSDRSamples.topLeft.r >= 0.80)

        let jpegHDR = try #require(CGImageSourceCreateImageAtIndex(jpegSrc, 0, hdrDecodeOpts as CFDictionary))
        #expect(jpegHDR.contentHeadroom >= 3.5)
        let jpegHDRSamples = try sampleLinearQuadrants(jpegHDR)
        #expect(jpegHDRSamples.topLeft.r >= 3.3)
        #expect(jpegHDRSamples.bottomRight.a >= 0.99)
        let brLuma = 0.2126 * jpegHDRSamples.bottomRight.r + 0.7152 * jpegHDRSamples.bottomRight.g + 0.0722 * jpegHDRSamples.bottomRight.b
        #expect(brLuma >= 0.50)

        let savedURL = try await ImageOutputService.saveDirectly(
            image: hdr,
            scale: 2.0,
            format: .heic,
            quality: 0.88,
            filenameTemplate: "hdr-export-test",
            directory: tempDir
        )
        #expect(savedURL.pathExtension.lowercased() == "heic")
        let savedData = try Data(contentsOf: savedURL)
        let savedSrc = try #require(CGImageSourceCreateWithData(savedData as CFData, nil))
        #expect(CGImageSourceCopyAuxiliaryDataInfoAtIndex(savedSrc, 0, kCGImageAuxiliaryDataTypeISOGainMap) != nil)
    }
}

@Test
func hdrPNGExportPreservesPQ16LosslessPeakAndFalseHDRDowngradesToSDR() throws {
    let hdr = try makeSyntheticHDRImage(width: 512, height: 384, headroom: 4.0, includeAlpha: true)
    let sdr = try makeSyntheticSDRDisplayP3Image(width: 256, height: 192)
    let falseHDR = try makeSyntheticHDRImage(width: 256, height: 192, headroom: 0.7, fill: 0.5, includeAlpha: false)

    try HDRFeatureFlags.withOverrides([HDRFeatureFlags.exportKey: true]) {
        let png = try ImageOutputService.encodedData(image: hdr, scale: 2.0, format: .png, quality: 1.0)
        #expect(png.effectiveFormat == .png)
        let pngSrc = try #require(CGImageSourceCreateWithData(png.data as CFData, nil))
        let pngProps = try #require(CGImageSourceCopyPropertiesAtIndex(pngSrc, 0, nil) as? [String: Any])
        #expect(abs(((pngProps[kCGImagePropertyDPIWidth as String] as? NSNumber)?.doubleValue ?? 0) - 144.0) < 0.5)
        #expect(abs(((pngProps[kCGImagePropertyDPIHeight as String] as? NSNumber)?.doubleValue ?? 0) - 144.0) < 0.5)
        let pngImg = try #require(CGImageSourceCreateImageAtIndex(pngSrc, 0, nil))
        #expect(pngImg.bitsPerComponent == 16)
        let pngMeta = HDRImageInspector.inspect(pngImg)
        #expect(pngMeta.isHDR)
        #expect(pngMeta.peakLinear >= 3.8)

        for (label, img) in [("sdr", sdr), ("falseHDR", falseHDR)] {
            for fmt in [ImageExportFormat.heic, .jpeg, .png] {
                let encoded = try ImageOutputService.encodedData(image: img, scale: 2.0, format: fmt, quality: fmt.isLossy ? 0.88 : 1.0)
                let src = try #require(CGImageSourceCreateWithData(encoded.data as CFData, nil))
                #expect(
                    CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeISOGainMap) == nil,
                    "\(label) \(fmt.rawValue) must not contain ISO gain map"
                )
                if fmt == .png {
                    let dec = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
                    #expect(dec.bitsPerComponent == 8, "\(label) PNG must decode as 8bpc SDR")
                }
            }
        }
    }
}

@Test
func option1PasteboardAlwaysProducesClean8BitDisplayP3SDR() async throws {
    let hdr = try makeSyntheticHDRImage(width: 512, height: 384, headroom: 4.0, includeAlpha: true)

    let payload = try await HDRFeatureFlags.withOverrides([HDRFeatureFlags.exportKey: true]) {
        try await ImageOutputService.encodePasteboardPayload(image: hdr, scale: 2.0)
    }
    #expect(!payload.pngData.isEmpty)
    #expect(payload.tiffData != nil)

    let src = try #require(CGImageSourceCreateWithData(payload.pngData as CFData, nil))
    let props = try #require(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any])
    #expect(abs(((props[kCGImagePropertyDPIWidth as String] as? NSNumber)?.doubleValue ?? 0) - 144.0) < 0.5)
    #expect(abs(((props[kCGImagePropertyDPIHeight as String] as? NSNumber)?.doubleValue ?? 0) - 144.0) < 0.5)
    #expect(CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeISOGainMap) == nil)

    let decoded = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
    #expect(decoded.bitsPerComponent == 8)
    #expect(decoded.colorSpace?.name == CGColorSpace.displayP3)
    #expect(decoded.contentHeadroom <= 1.01)
    #expect(!HDRImageInspector.inspect(decoded).isHDR)

    let samples = try sampleLinearQuadrants(decoded)
    #expect(samples.topLeft.r >= 0.80)
}

@Test
func hdrDownscaleTo1xPreservesFloat16AndHeadroom() throws {
    let hdr = try makeSyntheticHDRImage(width: 400, height: 300, headroom: 4.0, includeAlpha: true)

    let scaled = HDRFeatureFlags.withOverrides([HDRFeatureFlags.exportKey: true]) {
        ImageOutputService.downscaleTo1xIfNeeded(image: hdr, scale: 2.0)
    }
    #expect(scaled.image.width == 200)
    #expect(scaled.image.height == 150)
    #expect(scaled.scale == 1.0)
    #expect(scaled.image.bitsPerComponent == 16)
    #expect(scaled.image.bitmapInfo.contains(.floatComponents))
    #expect(scaled.image.contentHeadroom >= 3.9)
    #expect(HDRImageInspector.inspect(scaled.image).peakLinear >= 3.8)
}
