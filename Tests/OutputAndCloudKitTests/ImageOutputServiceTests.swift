import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import OutputAndCloudKit

@Test
func retinaPNGContainsExpectedDPI() throws {
    let context = CGContext(
        data: nil,
        width: 4,
        height: 4,
        bitsPerComponent: 8,
        bytesPerRow: 16,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )
    let image = try #require(context?.makeImage())
    let data = try ImageOutputService.pngData(image: image, scale: 2)
    let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
    let properties = try #require(
        CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]
    )
    let dpiX = try #require(properties[kCGImagePropertyDPIWidth as String] as? NSNumber)
    let dpiY = try #require(properties[kCGImagePropertyDPIHeight as String] as? NSNumber)
    #expect(abs(dpiX.doubleValue - 144) < 0.01)
    #expect(abs(dpiY.doubleValue - 144) < 0.01)
}

@Test
func exportRoutingPolicyGuardsTallScrollingImagesAgainstWebPHEICAndPasteboardTIFF() throws {
    let normal = ImageExportRoutingPolicy.resolve(pixelWidth: 1600, pixelHeight: 1200, scale: 2.0, requestedFormat: .webp)
    #expect(normal.effectiveFormat == .webp)
    #expect(!normal.shouldDownscaleTo1x)
    #expect(normal.includeTIFFInPasteboard)
    #expect(normal.warningMessage == nil)

    let overWebp = ImageExportRoutingPolicy.resolve(pixelWidth: 1200, pixelHeight: 16_400, scale: 2.0, requestedFormat: .webp)
    #expect(overWebp.effectiveFormat == .png)
    #expect(!overWebp.includeTIFFInPasteboard)
    #expect(overWebp.warningMessage != nil)

    let overHeic = ImageExportRoutingPolicy.resolve(pixelWidth: 1200, pixelHeight: 18_000, scale: 2.0, requestedFormat: .heic)
    #expect(overHeic.effectiveFormat == .png)
    #expect(!overHeic.includeTIFFInPasteboard)

    let extremePng = ImageExportRoutingPolicy.resolve(pixelWidth: 1200, pixelHeight: 26_000, scale: 2.0, requestedFormat: .png)
    #expect(extremePng.effectiveFormat == .png)
    #expect(extremePng.shouldDownscaleTo1x)
    #expect(!extremePng.includeTIFFInPasteboard)

    let ctx = try #require(CGContext(
        data: nil, width: 200, height: 400, bitsPerComponent: 8, bytesPerRow: 800,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    let img = try #require(ctx.makeImage())
    let scaled = ImageOutputService.downscaleTo1xIfNeeded(image: img, scale: 2.0)
    #expect(scaled.image.width == 100 && scaled.image.height == 200 && scaled.scale == 1.0)
}

@Test
@MainActor
func encodedDataSupportsPNGJPEGHEICAndFilenameTemplatesAndDirectSave() async throws {
    let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let ctx = try #require(CGContext(
        data: nil, width: 320, height: 200, bitsPerComponent: 8, bytesPerRow: 320 * 4,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    for y in 0..<20 {
        ctx.setFillColor(CGColor(srgbRed: Double(y) / 20.0, green: 0.35, blue: 0.75, alpha: 1))
        ctx.fill(CGRect(x: 0, y: y * 10, width: 320, height: 10))
    }
    let img = try #require(ctx.makeImage())

    let jpegLow = try ImageOutputService.encodedData(image: img, scale: 2.0, format: .jpeg, quality: 0.5)
    let jpegHigh = try ImageOutputService.encodedData(image: img, scale: 2.0, format: .jpeg, quality: 0.95)
    #expect(jpegLow.effectiveFormat == .jpeg && jpegHigh.effectiveFormat == .jpeg)
    #expect(jpegLow.data.count > 100 && jpegHigh.data.count > jpegLow.data.count)
    #expect(jpegLow.data.prefix(2) == Data([0xFF, 0xD8]))

    let heic = try ImageOutputService.encodedData(image: img, scale: 2.0, format: .heic, quality: 0.85)
    #expect(heic.effectiveFormat == .heic && heic.data.count > 100)

    let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
    let formatted = ImageFilenameFormatter.format(
        template: "Shot/{width}x{height}:{date}.png",
        width: 320,
        height: 200,
        format: .jpeg,
        date: fixedDate
    )
    #expect(formatted.hasPrefix("Shot-320x200-"))
    #expect(formatted.hasSuffix(".jpg"))
    #expect(!formatted.contains(".png"))

    let fallback = ImageFilenameFormatter.format(template: "   /// ", width: 100, height: 100, format: .png, date: fixedDate)
    #expect(fallback.hasPrefix("截图 ") && fallback.hasSuffix(".png"))

    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("aircap-save-test-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let firstURL = try await ImageOutputService.saveDirectly(
        image: img, scale: 2.0, format: .jpeg, quality: 0.9,
        filenameTemplate: "Test_{width}x{height}", directory: tempDir
    )
    let secondURL = try await ImageOutputService.saveDirectly(
        image: img, scale: 2.0, format: .jpeg, quality: 0.9,
        filenameTemplate: "Test_{width}x{height}", directory: tempDir
    )
    #expect(firstURL.lastPathComponent == "Test_320x200.jpg")
    #expect(secondURL.lastPathComponent == "Test_320x200-2.jpg")
    #expect(FileManager.default.fileExists(atPath: firstURL.path))
    #expect(FileManager.default.fileExists(atPath: secondURL.path))
}

@Test
@MainActor
func autoDownscalesTall2xImagesTo1xDuringEncodeAndDirectSave() async throws {
    let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let width = 4
    let height = 24_600
    let ctx = try #require(CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.5, blue: 0.9, alpha: 1.0))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let img = try #require(ctx.makeImage())

    let encoded = try ImageOutputService.encodedData(image: img, scale: 2.0, format: .png, quality: 1.0)
    #expect(encoded.effectiveFormat == .png)
    let src = try #require(CGImageSourceCreateWithData(encoded.data as CFData, nil))
    let decoded = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
    #expect(decoded.width == 2 && decoded.height == 12_300)
    let props = try #require(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any])
    let dpiX = try #require(props[kCGImagePropertyDPIWidth as String] as? NSNumber)
    let dpiY = try #require(props[kCGImagePropertyDPIHeight as String] as? NSNumber)
    #expect(abs(dpiX.doubleValue - 72.0) < 0.01)
    #expect(abs(dpiY.doubleValue - 72.0) < 0.01)

    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("aircap-downscale-test-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let savedURL = try await ImageOutputService.saveDirectly(
        image: img,
        scale: 2.0,
        format: .webp,
        quality: 0.9,
        filenameTemplate: "Tall_{width}x{height}",
        directory: tempDir
    )
    #expect(savedURL.lastPathComponent == "Tall_2x12300.png")
    let savedData = try Data(contentsOf: savedURL)
    let savedSrc = try #require(CGImageSourceCreateWithData(savedData as CFData, nil))
    let savedImg = try #require(CGImageSourceCreateImageAtIndex(savedSrc, 0, nil))
    #expect(savedImg.width == 2 && savedImg.height == 12_300)
}


@Test
func exportRoutingRejectsNonPositiveDimensionsAndAvoidsPixelOverflow() {
    let invalidSizes = [
        (width: 0, height: 100),
        (width: 100, height: 0),
        (width: -1, height: 100),
        (width: 100, height: -1)
    ]
    for size in invalidSizes {
        let route = ImageExportRoutingPolicy.resolve(
            pixelWidth: size.width,
            pixelHeight: size.height,
            scale: 2.0,
            requestedFormat: .png
        )
        #expect(!route.includeTIFFInPasteboard)
        #expect(!route.shouldDownscaleTo1x)
        #expect(route.warningMessage == "图像尺寸无效")
    }

    let extreme = ImageExportRoutingPolicy.resolve(
        pixelWidth: Int.max,
        pixelHeight: Int.max,
        scale: 2.0,
        requestedFormat: .png
    )
    #expect(!extreme.includeTIFFInPasteboard)
}

@Test
func filenameFormatterFiltersAllControlCharacters() {
    let formatted = ImageFilenameFormatter.format(
        template: "A\u{0000}B\u{0007}C\u{001B}D",
        width: 10,
        height: 20,
        format: .png
    )
    #expect(!formatted.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) })
    #expect(formatted == "A-B-C-D.png")
}

@Test
func encodingFailureUsesActualFormatName() {
    #expect(ImageOutputError.encodingFailed(format: "WEBP").localizedDescription == "无法编码 WEBP 图像")
    #expect(ImageOutputError.encodingFailed(format: "TIFF").localizedDescription == "无法编码 TIFF 图像")
    #expect(ImageOutputError.compositionFailed.localizedDescription == "无法合成图像")
}
