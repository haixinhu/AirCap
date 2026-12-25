import CoreFoundationKit
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import ImageProcessingKit
import UniformTypeIdentifiers

public enum HDRExportEncoder {
    private static let ciLock = NSLock()

    private static let displayP3: CGColorSpace =
        CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()

    private static let pqColorSpace: CGColorSpace =
        CGColorSpace(name: CGColorSpace.itur_2100_PQ) ?? CGColorSpaceCreateDeviceRGB()

    private static let pqICCData: Data? =
        (CGColorSpace(name: CGColorSpace.itur_2100_PQ)?.copyICCData() as Data?)

    private static let softwareCIContext = CIContext(options: [.useSoftwareRenderer: true])

    private static func activeCIContext() -> CIContext {
        MetalRenderContext.shared.isMetalAvailable
            ? MetalRenderContext.shared.ciContext
            : softwareCIContext
    }

    public static func hasAlphaChannel(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipLast, .noneSkipFirst:
            return false
        default:
            return true
        }
    }

    public static func effectiveSourceHeadroom(
        for image: CGImage,
        inspected: HDRSurfaceMetadata? = nil
    ) -> Float {
        var headroom: Float = 1.0
        let rawHeadroom = image.contentHeadroom
        if rawHeadroom.isFinite && rawHeadroom > HDRSurfaceMetadata.hdrPeakThreshold {
            headroom = max(headroom, rawHeadroom)
        }
        if let inspected {
            if inspected.contentHeadroom.isFinite {
                headroom = max(headroom, inspected.contentHeadroom)
            }
            if inspected.peakLinear.isFinite {
                headroom = max(headroom, inspected.peakLinear)
            }
        }
        return headroom.isFinite ? max(1.0, headroom) : 1.0
    }

    public static func preparePasteboardSDRImage(_ image: CGImage) -> CGImage {
        guard BitmapContextFactory.isHDRCandidate(image) else {
            return image
        }
        let rawHeadroom = image.contentHeadroom
        let sourceHeadroom: Float
        if rawHeadroom.isFinite && rawHeadroom > HDRSurfaceMetadata.hdrPeakThreshold {
            sourceHeadroom = rawHeadroom
        } else {
            let meta = HDRImageInspector.inspect(image)
            sourceHeadroom = meta.isHDR ? effectiveSourceHeadroom(for: image, inspected: meta) : 1.0
        }
        return HDRToneMapper.toneMapToSDRDisplayP3(image, sourceHeadroom: sourceHeadroom) ?? image
    }

    public static func encodeISOGainMap(
        image: CGImage,
        scale: Double,
        format: ImageExportFormat,
        quality: Double,
        sourceHeadroom: Float
    ) -> Data? {
        guard format == .heic || format == .jpeg else {
            return nil
        }
        let clampedQuality = min(1.0, max(0.1, quality))
        let clampedHeadroom: Float = sourceHeadroom.isFinite ? max(1.0, sourceHeadroom) : 1.0
        let dpi = 72.0 * max(scale, 1.0)
        let dpiProps: [String: Any] = [
            kCGImagePropertyDPIWidth as String: dpi,
            kCGImagePropertyDPIHeight as String: dpi
        ]

        let tagged: CGImage
        if image.contentHeadroom.isFinite && image.contentHeadroom >= clampedHeadroom - 0.001 {
            tagged = image
        } else {
            tagged = BitmapContextFactory.attachingHeadroom(clampedHeadroom, to: image)
        }

        if let ciEncoded = encodeISOGainMapViaCoreImage(
            tagged: tagged,
            format: format,
            quality: clampedQuality,
            sourceHeadroom: clampedHeadroom,
            dpiProps: dpiProps
        ) {
            return ciEncoded
        }

        return encodeISOGainMapViaImageIOFallback(
            tagged: tagged,
            format: format,
            quality: clampedQuality,
            sourceHeadroom: clampedHeadroom,
            dpi: dpi
        )
    }

    private static func encodeISOGainMapViaCoreImage(
        tagged: CGImage,
        format: ImageExportFormat,
        quality: Double,
        sourceHeadroom: Float,
        dpiProps: [String: Any]
    ) -> Data? {
        var hdrCI = CIImage(cgImage: tagged)
        guard !hdrCI.extent.isEmpty else {
            return nil
        }
        let isOpaque = BackdropRenderer.isImageEffectivelyOpaque(tagged)
        if format == .jpeg && !isOpaque,
           let whiteColor = CIColor(red: 1, green: 1, blue: 1, alpha: 1, colorSpace: displayP3) {
            let whiteBG = CIImage(color: whiteColor).cropped(to: hdrCI.extent)
            hdrCI = hdrCI.composited(over: whiteBG)
        }
        hdrCI = hdrCI.settingProperties(dpiProps)

        guard let filter = CIFilter(
            name: "CIToneMapHeadroom",
            parameters: [
                kCIInputImageKey: hdrCI,
                "inputSourceHeadroom": NSNumber(value: sourceHeadroom),
                "inputTargetHeadroom": NSNumber(value: Float(1.0))
            ]
        ),
        let toneMapped = filter.outputImage else {
            return nil
        }
        let sdrCI = toneMapped.settingProperties(dpiProps)

        let options: [CIImageRepresentationOption: Any] = [
            CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality,
            .hdrImage: hdrCI
        ]

        let encoded: Data?
        ciLock.lock()
        do {
            defer { ciLock.unlock() }
            let ctx = activeCIContext()
            switch format {
            case .heic:
                let heifFormat: CIFormat = isOpaque ? .RGBX8 : .RGBA8
                encoded = ctx.heifRepresentation(
                    of: sdrCI,
                    format: heifFormat,
                    colorSpace: displayP3,
                    options: options
                )
            case .jpeg:
                encoded = ctx.jpegRepresentation(
                    of: sdrCI,
                    colorSpace: displayP3,
                    options: options
                )
            case .png:
                encoded = nil
            }
        }
        guard let encoded, !encoded.isEmpty else {
            return nil
        }
        return encoded
    }

    private static func encodeISOGainMapViaImageIOFallback(
        tagged: CGImage,
        format: ImageExportFormat,
        quality: Double,
        sourceHeadroom: Float,
        dpi: Double
    ) -> Data? {
        let outputImage: CGImage
        if format == .jpeg && hasAlphaChannel(tagged),
           let ctx = BitmapContextFactory.makeContext(
               width: tagged.width,
               height: tagged.height,
               precision: .hdrFloat16,
               alphaInfo: .noneSkipLast
           ) {
            let rect = CGRect(x: 0, y: 0, width: tagged.width, height: tagged.height)
            if let ctxSpace = ctx.colorSpace,
               let white = CGColor(colorSpace: ctxSpace, components: [1, 1, 1, 1]) {
                ctx.setFillColor(white)
            } else {
                ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
            }
            ctx.fill(rect)
            ctx.draw(tagged, in: rect)
            outputImage = BitmapContextFactory.makeCGImage(from: ctx, headroom: sourceHeadroom) ?? tagged
        } else {
            outputImage = tagged
        }

        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data,
            format.utType.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let props: [CFString: Any] = [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi,
            kCGImageDestinationLossyCompressionQuality: quality,
            kCGImageDestinationEncodeRequest: kCGImageDestinationEncodeToISOGainmap
        ]
        CGImageDestinationAddImage(dest, outputImage, props as CFDictionary)
        guard CGImageDestinationFinalize(dest), data.length > 0 else {
            return nil
        }
        return data as Data
    }

    public static func encodeHDRPNG(image: CGImage, scale: Double) -> Data? {
        let ciImage = CIImage(cgImage: image)
        guard !ciImage.extent.isEmpty else {
            return nil
        }
        let pqCG: CGImage?
        ciLock.lock()
        do {
            defer { ciLock.unlock() }
            pqCG = activeCIContext().createCGImage(
                ciImage,
                from: ciImage.extent,
                format: .RGBA16,
                colorSpace: pqColorSpace
            )
        }
        guard let pqCG else {
            return nil
        }
        let order = pqCG.bitmapInfo.intersection(.byteOrderMask)
        let alpha = pqCG.alphaInfo
        let canFastEncode = pqCG.bitsPerComponent == 16
            && pqCG.bitsPerPixel == 64
            && (alpha == .premultipliedLast || alpha == .last || alpha == .noneSkipLast)
            && (order == .byteOrder16Big || order == .byteOrder16Little || order.isEmpty)
        if canFastEncode,
           let providerData = pqCG.dataProvider?.data,
           let srcPtr = CFDataGetBytePtr(providerData) {
            let rowBytes = pqCG.width &* 8
            let bpr = pqCG.bytesPerRow
            let (span, ov1) = (pqCG.height - 1).multipliedReportingOverflow(by: bpr)
            let (minLen, ov2) = span.addingReportingOverflow(rowBytes)
            if bpr >= rowBytes, !ov1, !ov2, CFDataGetLength(providerData) >= minLen,
               let fastData = try? StreamingPNGEncoder.encodePNG16Data(
                   width: pqCG.width,
                   height: pqCG.height,
                   scale: scale,
                   bytesPerRow: bpr,
                   isBigEndian: order == .byteOrder16Big,
                   isPremultiplied: alpha == .premultipliedLast,
                   forceOpaqueAlpha: alpha == .noneSkipLast,
                   iccProfileData: pqICCData,
                   cicp: (9, 16, 0, 1),
                   sourcePointer: srcPtr
               ) {
                _ = providerData
                return fastData
            }
        }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let dpi = 72.0 * max(scale, 1.0)
        let props: [CFString: Any] = [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi
        ]
        CGImageDestinationAddImage(dest, pqCG, props as CFDictionary)
        guard CGImageDestinationFinalize(dest), data.length > 0 else {
            return nil
        }
        return data as Data
    }

    public static func downscaleHDRTo1xIfNeeded(
        image: CGImage,
        scale: Double
    ) -> (image: CGImage, scale: Double) {
        guard scale > 1.0 else {
            return (image, scale)
        }
        let width = max(1, Int((Double(image.width) / scale).rounded()))
        let height = max(1, Int((Double(image.height) / scale).rounded()))
        guard let ctx = BitmapContextFactory.makeContext(
            width: width,
            height: height,
            precision: .hdrFloat16,
            alphaInfo: .premultipliedLast
        ) else {
            return (image, scale)
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let headroom: Float? = (image.contentHeadroom.isFinite && image.contentHeadroom > 1.001)
            ? image.contentHeadroom
            : nil
        guard let scaled = BitmapContextFactory.makeCGImage(from: ctx, headroom: headroom) else {
            return (image, scale)
        }
        return (scaled, 1.0)
    }
}
