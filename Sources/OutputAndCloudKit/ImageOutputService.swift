import AppKit
import CoreGraphics
import CoreFoundationKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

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

public enum ImageOutputService {
    public static func pngData(image: CGImage, scale: Double) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { throw ImageOutputError.encodingFailed }
        let dpi = 72.0 * max(scale, 1)
        CGImageDestinationAddImage(dest, image, [kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw ImageOutputError.encodingFailed }
        return data as Data
    }

    @concurrent
    private static func encodedPNG(image: CGImage, scale: Double) async throws -> Data { try pngData(image: image, scale: scale) }

    @MainActor
    public static func copyToPasteboard(image: CGImage, scale: Double) async throws {
        let png = try await encodedPNG(image: image, scale: scale)
        let logical = ScreenCoordinateMapper.logicalSize(pixelWidth: image.width, pixelHeight: image.height, scale: scale)
        let nsImage = NSImage(cgImage: image, size: NSSize(width: logical.width, height: logical.height))
        let item = NSPasteboardItem()
        item.setData(png, forType: .png)
        if let tiff = nsImage.tiffRepresentation { item.setData(tiff, forType: .tiff) }
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.writeObjects([item]) else { throw ImageOutputError.pasteboardWriteFailed }
    }

    @MainActor
    public static func saveWithPanel(image: CGImage, scale: Double) async throws -> URL {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]; panel.canCreateDirectories = true
        let f = DateFormatter(); f.calendar = Calendar(identifier: .gregorian); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        panel.nameFieldStringValue = "AirCap \(f.string(from: Date())).png"
        guard panel.runModal() == .OK, let url = panel.url else { throw ImageOutputError.saveCancelled }
        try await saveForVerification(image: image, scale: scale, url: url)
        return url
    }

    @concurrent
    public static func saveForVerification(image: CGImage, scale: Double, url: URL) async throws {
        try (await encodedPNG(image: image, scale: scale)).write(to: url, options: .atomic)
    }
}
