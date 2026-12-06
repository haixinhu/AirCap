import AppKit
import CoreGraphics
import CoreFoundationKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum ImageExportFormat: String, Sendable, Equatable, CaseIterable, Identifiable {
    case png, webp, heic, jpeg

    public var id: String { rawValue }

    public var fileExtension: String {
        switch self {
        case .png: "png"
        case .jpeg: "jpg"
        case .heic: "heic"
        case .webp: "webp"
        }
    }

    public var utType: UTType {
        switch self {
        case .png: .png
        case .jpeg: .jpeg
        case .heic: .heic
        case .webp: .webP
        }
    }

    public var displayName: String {
        switch self {
        case .png: "PNG（无损透明）"
        case .jpeg: "JPEG（高压缩小体积）"
        case .heic: "HEIC（高效苹果格式）"
        case .webp: "WebP"
        }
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
    public static let webpMaxDimension = 16_383
    public static let heicSafeMaxDimension = 16_384
    public static let pasteboardTIFFMaxPixels = 8_000_000
    public static let pngRecommendedDownscaleHeight = 24_576

    public static func resolve(
        pixelWidth: Int,
        pixelHeight: Int,
        scale: Double,
        requestedFormat: ImageExportFormat = .png
    ) -> ImageExportRoute {
        let maxSide = max(pixelWidth, pixelHeight)
        var effectiveFormat = requestedFormat
        var warning: String?

        if requestedFormat == .webp && maxSide > webpMaxDimension {
            effectiveFormat = .png
            warning = "长图尺寸超过 WebP 上限 (16,383 px)，已自动降级为 PNG 导出"
        } else if requestedFormat == .heic && maxSide > heicSafeMaxDimension {
            effectiveFormat = .png
            warning = "长图尺寸超过 HEIC 安全上限 (16,384 px)，已自动降级为 PNG 导出"
        }

        let shouldDownscale = scale > 1.0 && pixelHeight > pngRecommendedDownscaleHeight
        if shouldDownscale && warning == nil {
            warning = "超长截图建议按 1× 分辨率导出以提升兼容性"
        }

        let totalPixels = pixelWidth * pixelHeight
        let includeTIFF = totalPixels <= pasteboardTIFFMaxPixels && maxSide <= 8192

        return ImageExportRoute(
            effectiveFormat: effectiveFormat,
            shouldDownscaleTo1x: shouldDownscale,
            includeTIFFInPasteboard: includeTIFF,
            warningMessage: warning
        )
    }
}

public enum ImageOutputError: LocalizedError {
    case encodingFailed, saveCancelled, pasteboardWriteFailed
    public var errorDescription: String? {
        switch self {
        case .encodingFailed: "无法编码 PNG 图像"
        case .saveCancelled: "已取消保存"
        case .pasteboardWriteFailed: "系统剪贴板拒绝写入"
        }
    }
}

@MainActor
private final class LazyImagePasteboardProvider: NSObject, NSPasteboardItemDataProvider {
    private var producer: (@MainActor () -> (image: CGImage, scale: Double)?)?
    private var onEvicted: (@MainActor () -> Void)?
    private(set) var provideCallCount = 0

    init(
        producer: @escaping @MainActor () -> (image: CGImage, scale: Double)?,
        onEvicted: (@MainActor () -> Void)?
    ) {
        self.producer = producer
        self.onEvicted = onEvicted
        super.init()
    }

    private func handleProvide(_ item: NSPasteboardItem, type: NSPasteboard.PasteboardType) {
        provideCallCount += 1
        ImageOutputService.recordLazyProvideCall(count: provideCallCount)
        guard let (image, scale) = producer?() else { return }
        if type == .png {
            if let data = try? ImageOutputService.pngData(image: image, scale: scale) {
                item.setData(data, forType: .png)
            }
        } else if type == .tiff {
            let logical = ScreenCoordinateMapper.logicalSize(pixelWidth: image.width, pixelHeight: image.height, scale: scale)
            let nsImage = NSImage(cgImage: image, size: NSSize(width: logical.width, height: logical.height))
            if let tiff = nsImage.tiffRepresentation {
                item.setData(tiff, forType: .tiff)
            }
        }
    }

    private func handleFinished() {
        producer = nil
        let evictedCallback = onEvicted
        onEvicted = nil
        ImageOutputService.clearActiveLazyProviderIfMatching(self)
        evictedCallback?()
    }

    private struct UncheckedPasteboardItemBox: @unchecked Sendable {
        let item: NSPasteboardItem
    }

    nonisolated func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        let box = UncheckedPasteboardItemBox(item: item)
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                self.handleProvide(box.item, type: type)
            }
        } else {
            DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    self.handleProvide(box.item, type: type)
                }
            }
        }
    }

    nonisolated func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                self.handleFinished()
            }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.handleFinished()
                }
            }
        }
    }
}

public enum ImageOutputService {
    @MainActor private static var activeLazyProvider: LazyImagePasteboardProvider?
    @MainActor public private(set) static var lastLazyProvideCallCount: Int = 0
    @MainActor public static var hasActiveLazyPasteboardPromise: Bool { activeLazyProvider != nil }

    @MainActor
    fileprivate static func recordLazyProvideCall(count: Int) {
        lastLazyProvideCallCount = count
    }

    @MainActor
    fileprivate static func clearActiveLazyProviderIfMatching(_ provider: LazyImagePasteboardProvider) {
        if activeLazyProvider === provider {
            activeLazyProvider = nil
        }
    }
    public static func pngData(image: CGImage, scale: Double) throws -> Data {
        try encodedData(image: image, scale: scale, format: .png, quality: 1.0).data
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
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, route.effectiveFormat.utType.identifier as CFString, 1, nil) else {
            throw ImageOutputError.encodingFailed
        }
        let dpi = 72.0 * max(scale, 1)
        var props: [CFString: Any] = [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi
        ]
        if route.effectiveFormat != .png {
            props[kCGImageDestinationLossyCompressionQuality] = min(1.0, max(0.1, quality))
        }
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw ImageOutputError.encodingFailed }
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

    public static func downscaleTo1xIfNeeded(image: CGImage, scale: Double) -> (image: CGImage, scale: Double) {
        guard scale > 1.0 else { return (image, scale) }
        let targetW = max(1, Int((Double(image.width) / scale).rounded()))
        let targetH = max(1, Int((Double(image.height) / scale).rounded()))
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: targetW * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return (image, scale)
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        guard let scaled = ctx.makeImage() else { return (image, scale) }
        return (scaled, 1.0)
    }

    @MainActor
    public static func copyLazilyToPasteboard(
        pixelWidth: Int,
        pixelHeight: Int,
        scale: Double,
        onEvicted: (@MainActor () -> Void)? = nil,
        produceImage: @escaping @MainActor () -> (image: CGImage, scale: Double)?
    ) throws {
        let route = ImageExportRoutingPolicy.resolve(
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            scale: scale,
            requestedFormat: .png
        )
        let types: [NSPasteboard.PasteboardType] = route.includeTIFFInPasteboard ? [.png, .tiff] : [.png]
        let provider = LazyImagePasteboardProvider(producer: produceImage, onEvicted: onEvicted)
        let item = NSPasteboardItem()
        item.setDataProvider(provider, forTypes: types)

        lastLazyProvideCallCount = 0
        activeLazyProvider = provider
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.writeObjects([item]) else {
            activeLazyProvider = nil
            throw ImageOutputError.pasteboardWriteFailed
        }
    }

    @MainActor
    public static func copyToPasteboard(image: CGImage, scale: Double) async throws {
        try copyLazilyToPasteboard(pixelWidth: image.width, pixelHeight: image.height, scale: scale) {
            (image, scale)
        }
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
        let panel = NSSavePanel()
        panel.allowedContentTypes = [route.effectiveFormat.utType]
        panel.canCreateDirectories = true
        if let initialDirectory { panel.directoryURL = initialDirectory }
        panel.nameFieldStringValue = ImageFilenameFormatter.format(
            template: filenameTemplate,
            width: image.width,
            height: image.height,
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
        let filename = ImageFilenameFormatter.format(
            template: filenameTemplate,
            width: image.width,
            height: image.height,
            format: route.effectiveFormat
        )
        let targetURL = uniqueFileURL(in: directory, filename: filename)
        let encoded = try await encodeAsync(image: image, scale: scale, format: route.effectiveFormat, quality: quality)
        try encoded.data.write(to: targetURL, options: .atomic)
        return targetURL
    }

    private static func uniqueFileURL(in directory: URL, filename: String) -> URL {
        let candidate = directory.appendingPathComponent(filename)
        guard FileManager.default.fileExists(atPath: candidate.path) else { return candidate }
        let ns = filename as NSString
        let ext = ns.pathExtension
        let stem = ns.deletingPathExtension
        var index = 2
        while true {
            let nextName = ext.isEmpty ? "\(stem)-\(index)" : "\(stem)-\(index).\(ext)"
            let nextURL = directory.appendingPathComponent(nextName)
            if !FileManager.default.fileExists(atPath: nextURL.path) { return nextURL }
            index += 1
        }
    }

    @concurrent
    public static func saveForVerification(image: CGImage, scale: Double, url: URL) async throws {
        try (await encodedPNG(image: image, scale: scale)).write(to: url, options: .atomic)
    }
}
