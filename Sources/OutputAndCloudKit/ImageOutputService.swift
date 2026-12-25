import AppKit
import CoreGraphics
import CoreFoundationKit
import Darwin
import Foundation
import ImageIO
import ImageProcessingKit
import UniformTypeIdentifiers

public enum ImageExportFormat: String, Sendable, Equatable, CaseIterable, Identifiable {
    case png, jpeg, heic

    public static var allCases: [ImageExportFormat] {
        HDRFeatureFlags.exportEnabled ? [.png, .jpeg, .heic] : [.png, .jpeg]
    }

    public var id: String { rawValue }

    public var fileExtension: String {
        switch self {
        case .png: "png"
        case .jpeg: "jpg"
        case .heic: "heic"
        }
    }

    public var utType: UTType {
        switch self {
        case .png: .png
        case .jpeg: .jpeg
        case .heic: .heic
        }
    }

    public var displayName: String {
        switch self {
        case .png: "PNG（无损）"
        case .jpeg: "JPEG（小体积）"
        case .heic: "HEIC（HDR / 最小体积）"
        }
    }

    public var isLossy: Bool {
        self != .png
    }
}

public enum ImageFilenameFormatter {
    public static func format(
        template: String,
        width: Int,
        height: Int,
        format: ImageExportFormat,
        date: Date = Date()
    ) -> String {
        let df = DateFormatter()
        df.calendar = Calendar(identifier: .gregorian)
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd"
        let dateStr = df.string(from: date)
        df.dateFormat = "HH.mm.ss"
        let timeStr = df.string(from: date)

        var stem = template
            .replacingOccurrences(of: "{date}", with: dateStr)
            .replacingOccurrences(of: "{time}", with: timeStr)
            .replacingOccurrences(of: "{width}", with: "\(width)")
            .replacingOccurrences(of: "{height}", with: "\(height)")

        stem = stem.components(separatedBy: .controlCharacters).joined(separator: "-")
        for ch in ["/", ":", "\\", "\n", "\r"] {
            stem = stem.replacingOccurrences(of: ch, with: "-")
        }
        stem = stem.trimmingCharacters(in: .whitespacesAndNewlines)
        while stem.hasPrefix(".") { stem.removeFirst() }
        if stem.trimmingCharacters(in: CharacterSet(charactersIn: "-_. ")).isEmpty {
            stem = "截图 \(dateStr) \(timeStr)"
        }

        let knownExts = [".png", ".jpg", ".jpeg", ".heic", ".webp"]
        let lower = stem.lowercased()
        for ext in knownExts where lower.hasSuffix(ext) {
            stem = String(stem.dropLast(ext.count))
            break
        }
        if stem.isEmpty { stem = "截图 \(dateStr) \(timeStr)" }
        return "\(stem).\(format.fileExtension)"
    }
}

public struct ImageExportRoute: Sendable, Equatable {
    public let effectiveFormat: ImageExportFormat
    public let shouldDownscaleTo1x: Bool
    public let includeTIFFInPasteboard: Bool
    public let warningMessage: String?
}

public enum ImageExportRoutingPolicy {
    public static let pasteboardTIFFMaxPixels = 8_000_000
    public static let pngRecommendedDownscaleHeight = 24_576

    public static func resolve(
        pixelWidth: Int,
        pixelHeight: Int,
        scale: Double,
        requestedFormat: ImageExportFormat = .png
    ) -> ImageExportRoute {
        guard pixelWidth > 0, pixelHeight > 0 else {
            return ImageExportRoute(
                effectiveFormat: requestedFormat,
                shouldDownscaleTo1x: false,
                includeTIFFInPasteboard: false,
                warningMessage: "图像尺寸无效"
            )
        }
        let maxSide = max(pixelWidth, pixelHeight)
        var warning: String?

        let shouldDownscale = scale > 1.0 && pixelHeight > pngRecommendedDownscaleHeight
        if shouldDownscale {
            warning = "超长截图已自动按 1× 分辨率导出以提升兼容性"
        }

        let includeTIFF = pixelWidth <= pasteboardTIFFMaxPixels / pixelHeight && maxSide <= 8192

        return ImageExportRoute(
            effectiveFormat: requestedFormat,
            shouldDownscaleTo1x: shouldDownscale,
            includeTIFFInPasteboard: includeTIFF,
            warningMessage: warning
        )
    }
}

public enum ImageOutputError: LocalizedError {
    case encodingFailed(format: String), compositionFailed, saveCancelled, pasteboardWriteFailed
    public var errorDescription: String? {
        switch self {
        case .encodingFailed(let format): "无法编码 \(format) 图像"
        case .compositionFailed: "无法合成图像"
        case .saveCancelled: "已取消保存"
        case .pasteboardWriteFailed: "系统剪贴板拒绝写入"
        }
    }
}

public struct PasteboardEncodedPayload: Sendable {
    public let pngData: Data
    public let tiffData: Data?

    public init(pngData: Data, tiffData: Data?) {
        self.pngData = pngData
        self.tiffData = tiffData
    }
}

public enum ImageOutputService {
    public static func pngData(image: CGImage, scale: Double) throws -> Data {
        try encodedData(image: image, scale: scale, format: .png, quality: 1.0).data
    }

    public static func tiffData(image: CGImage, scale: Double) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.tiff.identifier as CFString, 1, nil) else {
            throw ImageOutputError.encodingFailed(format: "TIFF")
        }
        let dpi = 72.0 * max(scale, 1)
        let props: [CFString: Any] = [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi
        ]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw ImageOutputError.encodingFailed(format: "TIFF")
        }
        return data as Data
    }

    @concurrent
    public static func encodePasteboardPayload(image: CGImage, scale: Double) async throws -> PasteboardEncodedPayload {
        let exportImage = HDRFeatureFlags.exportEnabled
            ? HDRExportEncoder.preparePasteboardSDRImage(image)
            : image
        let route = ImageExportRoutingPolicy.resolve(
            pixelWidth: exportImage.width,
            pixelHeight: exportImage.height,
            scale: scale,
            requestedFormat: .png
        )
        if route.includeTIFFInPasteboard {
            async let png = encodedPNG(image: exportImage, scale: scale)
            async let tiff = encodedTIFF(image: exportImage, scale: scale)
            return PasteboardEncodedPayload(pngData: try await png, tiffData: try await tiff)
        }
        let png = try await encodedPNG(image: exportImage, scale: scale)
        return PasteboardEncodedPayload(pngData: png, tiffData: nil)
    }

    @concurrent
    private static func encodedTIFF(image: CGImage, scale: Double) async throws -> Data {
        try tiffData(image: image, scale: scale)
    }

    private static func fastEncodedPNG(image: CGImage, scale: Double) -> Data? {
        let width = image.width
        let height = image.height
        let (pixelCount, overflow) = width.multipliedReportingOverflow(by: height)
        guard !overflow, pixelCount >= 65_536,
              image.bitsPerComponent == 8,
              image.bitsPerPixel == 32,
              image.alphaInfo == .premultipliedLast,
              image.bitmapInfo.intersection(.byteOrderMask).isEmpty,
              let cs = image.colorSpace,
              cs.model == .rgb else {
            return nil
        }
        let iccData: Data?
        if cs.name == CGColorSpace.sRGB {
            iccData = nil
        } else {
            guard let rawICC = cs.copyICCData() as Data?, !rawICC.isEmpty else {
                return nil
            }
            iccData = rawICC
        }
        let rowBytes = width &* 4
        let bpr = image.bytesPerRow
        guard bpr >= rowBytes,
              let providerData = image.dataProvider?.data,
              let basePtr = CFDataGetBytePtr(providerData) else {
            return nil
        }
        let (span, ov1) = (height - 1).multipliedReportingOverflow(by: bpr)
        let (minLen, ov2) = span.addingReportingOverflow(rowBytes)
        guard !ov1, !ov2, CFDataGetLength(providerData) >= minLen else {
            return nil
        }
        return try? StreamingPNGEncoder.encodePNGData(
            width: width,
            height: height,
            scale: scale,
            bandHeight: 256,
            iccProfileData: iccData
        ) { bandH, consumer in
            var scratch = bpr > rowBytes ? [UInt8](repeating: 0, count: bandH * rowBytes) : []
            var y = 0
            while y < height {
                let rows = min(bandH, height - y)
                if bpr == rowBytes {
                    let buf = UnsafeBufferPointer(start: basePtr.advanced(by: y &* rowBytes), count: rows &* rowBytes)
                    try consumer(y, rows, buf)
                } else {
                    try scratch.withUnsafeMutableBufferPointer { dstBuf in
                        guard let dst = dstBuf.baseAddress else { return }
                        for r in 0..<rows {
                            memcpy(dst.advanced(by: r &* rowBytes), basePtr.advanced(by: (y &+ r) &* bpr), rowBytes)
                        }
                        try consumer(y, rows, UnsafeBufferPointer(start: dst, count: rows &* rowBytes))
                    }
                }
                y += rows
            }
        }
    }

    public static func encodedData(
        image: CGImage,
        scale: Double,
        format: ImageExportFormat,
        quality: Double = 0.9
    ) throws -> (data: Data, effectiveFormat: ImageExportFormat) {
        let route = ImageExportRoutingPolicy.resolve(
            pixelWidth: image.width,
            pixelHeight: image.height,
            scale: scale,
            requestedFormat: format
        )
        let prepared = route.shouldDownscaleTo1x
            ? downscaleTo1xIfNeeded(image: image, scale: scale)
            : (image: image, scale: scale)
        var workingImage = prepared.image
        if HDRFeatureFlags.exportEnabled && BitmapContextFactory.isHDRCandidate(workingImage) {
            let meta = HDRImageInspector.inspect(workingImage)
            if meta.isHDR {
                let headroom = HDRExportEncoder.effectiveSourceHeadroom(for: workingImage, inspected: meta)
                switch route.effectiveFormat {
                case .heic, .jpeg:
                    if let data = HDRExportEncoder.encodeISOGainMap(
                        image: workingImage,
                        scale: prepared.scale,
                        format: route.effectiveFormat,
                        quality: quality,
                        sourceHeadroom: headroom
                    ) {
                        return (data, route.effectiveFormat)
                    }
                case .png:
                    if let data = HDRExportEncoder.encodeHDRPNG(image: workingImage, scale: prepared.scale) {
                        return (data, .png)
                    }
                }
            } else if let sdrClean = HDRToneMapper.toneMapToSDRDisplayP3(workingImage, sourceHeadroom: 1.0) {
                workingImage = sdrClean
            }
        }
        if route.effectiveFormat == .png, let fast = fastEncodedPNG(image: workingImage, scale: prepared.scale) {
            return (fast, .png)
        }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, route.effectiveFormat.utType.identifier as CFString, 1, nil) else {
            throw ImageOutputError.encodingFailed(format: route.effectiveFormat.rawValue.uppercased())
        }
        let dpi = 72.0 * max(prepared.scale, 1)
        var props: [CFString: Any] = [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi
        ]
        if route.effectiveFormat.isLossy {
            props[kCGImageDestinationLossyCompressionQuality] = min(1.0, max(0.1, quality))
        }
        let outputImage = route.effectiveFormat == .jpeg
            ? flattenedOpaqueImageIfNeeded(workingImage)
            : workingImage
        CGImageDestinationAddImage(dest, outputImage, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw ImageOutputError.encodingFailed(format: route.effectiveFormat.rawValue.uppercased()) }
        return (data as Data, route.effectiveFormat)
    }

    @concurrent
    private static func encodedPNG(image: CGImage, scale: Double) async throws -> Data { try pngData(image: image, scale: scale) }

    @concurrent
    private static func encodeAsync(
        image: CGImage,
        scale: Double,
        format: ImageExportFormat,
        quality: Double
    ) async throws -> (data: Data, effectiveFormat: ImageExportFormat) {
        try encodedData(image: image, scale: scale, format: format, quality: quality)
    }

    public static func downscaledDimensions(width: Int, height: Int, scale: Double) -> (width: Int, height: Int) {
        guard scale > 1.0 else { return (width, height) }
        return (
            width: max(1, Int((Double(width) / scale).rounded())),
            height: max(1, Int((Double(height) / scale).rounded()))
        )
    }

    private static let fallbackDeviceRGBColorSpaceName = CGColorSpaceCreateDeviceRGB().name as String?

    public static func resolvedRGBColorSpace(for image: CGImage) -> CGColorSpace {
        if let cs = image.colorSpace,
           cs.model == .rgb,
           cs.supportsOutput,
           (cs.name as String?) != fallbackDeviceRGBColorSpaceName {
            return cs
        }
        return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    }

    private static func make8BitRGBContext(
        width: Int,
        height: Int,
        colorSpace: CGColorSpace,
        alphaInfo: CGImageAlphaInfo
    ) -> CGContext? {
        if let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: alphaInfo.rawValue
        ) {
            return ctx
        }
        if (colorSpace.name as String?)?.contains("P3") == true,
           let p3 = CGColorSpace(name: CGColorSpace.displayP3),
           p3.name != colorSpace.name,
           let ctx = CGContext(
               data: nil,
               width: width,
               height: height,
               bitsPerComponent: 8,
               bytesPerRow: width * 4,
               space: p3,
               bitmapInfo: alphaInfo.rawValue
           ) {
            return ctx
        }
        let fallback = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard fallback.name != colorSpace.name else { return nil }
        return CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: fallback,
            bitmapInfo: alphaInfo.rawValue
        )
    }

    private static func flattenedOpaqueImageIfNeeded(_ image: CGImage) -> CGImage {
        switch image.alphaInfo {
        case .none, .noneSkipLast, .noneSkipFirst:
            return image
        default:
            break
        }
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return image }
        let colorSpace = resolvedRGBColorSpace(for: image)
        guard let ctx = make8BitRGBContext(
            width: width,
            height: height,
            colorSpace: colorSpace,
            alphaInfo: .noneSkipLast
        ) else {
            return image
        }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        if let ctxSpace = ctx.colorSpace,
           let white = CGColor(colorSpace: ctxSpace, components: [1, 1, 1, 1]) {
            ctx.setFillColor(white)
        } else {
            ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        }
        ctx.fill(rect)
        ctx.draw(image, in: rect)
        return ctx.makeImage() ?? image
    }

    public static func downscaleTo1xIfNeeded(image: CGImage, scale: Double) -> (image: CGImage, scale: Double) {
        guard scale > 1.0 else { return (image, scale) }
        if HDRFeatureFlags.exportEnabled && BitmapContextFactory.isHDRCandidate(image) {
            return HDRExportEncoder.downscaleHDRTo1xIfNeeded(image: image, scale: scale)
        }
        let target = downscaledDimensions(width: image.width, height: image.height, scale: scale)
        let colorSpace = resolvedRGBColorSpace(for: image)
        guard let ctx = make8BitRGBContext(
            width: target.width,
            height: target.height,
            colorSpace: colorSpace,
            alphaInfo: .premultipliedLast
        ) else {
            return (image, scale)
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: target.width, height: target.height))
        guard let scaled = ctx.makeImage() else { return (image, scale) }
        return (scaled, 1.0)
    }

    @MainActor
    public static func writeToPasteboard(payload: PasteboardEncodedPayload, pasteboard: NSPasteboard = .general) throws {
        let item = NSPasteboardItem()
        guard item.setData(payload.pngData, forType: .png) else {
            throw ImageOutputError.pasteboardWriteFailed
        }
        if let tiff = payload.tiffData {
            guard item.setData(tiff, forType: .tiff) else {
                throw ImageOutputError.pasteboardWriteFailed
            }
        }
        pasteboard.clearContents()
        guard pasteboard.writeObjects([item]) else {
            throw ImageOutputError.pasteboardWriteFailed
        }
    }

    @MainActor
    public static func copyToPasteboard(image: CGImage, scale: Double, pasteboard: NSPasteboard = .general) async throws {
        let payload = try await encodePasteboardPayload(image: image, scale: scale)
        try writeToPasteboard(payload: payload, pasteboard: pasteboard)
    }

    @MainActor
    public static func saveWithPanel(
        image: CGImage,
        scale: Double,
        format: ImageExportFormat = .png,
        quality: Double = 0.9,
        filenameTemplate: String = "截图 {date} {time}",
        initialDirectory: URL? = nil
    ) async throws -> URL {
        let route = ImageExportRoutingPolicy.resolve(
            pixelWidth: image.width,
            pixelHeight: image.height,
            scale: scale,
            requestedFormat: format
        )
        let outputDims = route.shouldDownscaleTo1x
            ? downscaledDimensions(width: image.width, height: image.height, scale: scale)
            : (width: image.width, height: image.height)
        let panel = NSSavePanel()
        panel.allowedContentTypes = [route.effectiveFormat.utType]
        panel.canCreateDirectories = true
        if let initialDirectory { panel.directoryURL = initialDirectory }
        panel.nameFieldStringValue = ImageFilenameFormatter.format(
            template: filenameTemplate,
            width: outputDims.width,
            height: outputDims.height,
            format: route.effectiveFormat
        )
        guard panel.runModal() == .OK, let url = panel.url else { throw ImageOutputError.saveCancelled }
        let encoded = try await encodeAsync(image: image, scale: scale, format: route.effectiveFormat, quality: quality)
        try encoded.data.write(to: url, options: .atomic)
        return url
    }

    @MainActor
    public static func saveDirectly(
        image: CGImage,
        scale: Double,
        format: ImageExportFormat = .png,
        quality: Double = 0.9,
        filenameTemplate: String = "截图 {date} {time}",
        directory: URL
    ) async throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let route = ImageExportRoutingPolicy.resolve(
            pixelWidth: image.width,
            pixelHeight: image.height,
            scale: scale,
            requestedFormat: format
        )
        let outputDims = route.shouldDownscaleTo1x
            ? downscaledDimensions(width: image.width, height: image.height, scale: scale)
            : (width: image.width, height: image.height)
        let encoded = try await encodeAsync(image: image, scale: scale, format: route.effectiveFormat, quality: quality)
        let filename = ImageFilenameFormatter.format(
            template: filenameTemplate,
            width: outputDims.width,
            height: outputDims.height,
            format: encoded.effectiveFormat
        )
        return try writeDataExclusively(encoded.data, directory: directory, baseFilename: filename)
    }

    private static func writeDataExclusively(
        _ data: Data,
        directory: URL,
        baseFilename: String
    ) throws -> URL {
        let tempURL = directory.appendingPathComponent(".\(UUID().uuidString).tmp")
        try data.write(to: tempURL)
        defer {
            try? FileManager.default.removeItem(at: tempURL)
        }

        let ns = baseFilename as NSString
        let ext = ns.pathExtension
        let stem = ns.deletingPathExtension
        let maxAttempts = 10_000

        for index in 1...maxAttempts {
            let candidateName: String
            if index == 1 {
                candidateName = baseFilename
            } else if ext.isEmpty {
                candidateName = "\(stem)-\(index)"
            } else {
                candidateName = "\(stem)-\(index).\(ext)"
            }
            let candidateURL = directory.appendingPathComponent(candidateName)

            if Darwin.link(tempURL.path, candidateURL.path) == 0 {
                return candidateURL
            }

            let err = errno
            if err == EEXIST {
                continue
            }
            if err == ENOTSUP || err == EPERM || err == EXDEV || err == EACCES {
                do {
                    try data.write(to: candidateURL, options: .withoutOverwriting)
                    return candidateURL
                } catch let cocoaError as CocoaError where cocoaError.code == .fileWriteFileExists {
                    continue
                } catch let nsError as NSError where nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(EEXIST) {
                    continue
                }
            }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }

        throw CocoaError(.fileWriteFileExists)
    }

    @concurrent
    public static func saveForVerification(image: CGImage, scale: Double, url: URL) async throws {
        try (await encodedPNG(image: image, scale: scale)).write(to: url, options: .atomic)
    }
}
