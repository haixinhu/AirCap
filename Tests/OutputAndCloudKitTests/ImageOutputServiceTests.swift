import AppKit
import CoreGraphics
import Foundation
import ImageIO
@testable import OutputAndCloudKit
import Testing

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
func exportRoutingPolicyGuardsTallScrollingImagesAndPasteboardTIFF() throws {
    #expect(ImageExportFormat.allCases == [.png, .jpeg])

    let normal = ImageExportRoutingPolicy.resolve(pixelWidth: 1600, pixelHeight: 1200, scale: 2.0, requestedFormat: .jpeg)
    #expect(normal.effectiveFormat == .jpeg)
    #expect(!normal.shouldDownscaleTo1x)
    #expect(normal.includeTIFFInPasteboard)
    #expect(normal.warningMessage == nil)

    let tallJpeg = ImageExportRoutingPolicy.resolve(pixelWidth: 1200, pixelHeight: 18_000, scale: 2.0, requestedFormat: .jpeg)
    #expect(tallJpeg.effectiveFormat == .jpeg)
    #expect(!tallJpeg.includeTIFFInPasteboard)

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
func encodedDataSupportsPNGJPEGAndFilenameTemplatesAndDirectSave() async throws {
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

    let png = try ImageOutputService.encodedData(image: img, scale: 2.0, format: .png, quality: 1.0)
    #expect(png.effectiveFormat == .png && png.data.count > 100)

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
        format: .png,
        quality: 1.0,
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

private struct OutputSplitMix64 {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    mutating func nextInt(in range: ClosedRange<Int>) -> Int {
        let span = UInt64(range.upperBound - range.lowerBound + 1)
        return range.lowerBound + Int(nextUInt64() % span)
    }

    mutating func nextDouble(in range: ClosedRange<Double>) -> Double {
        let unit = Double(nextUInt64() >> 11) / Double(1 << 53)
        return range.lowerBound + unit * (range.upperBound - range.lowerBound)
    }

    mutating func pick<T>(_ items: [T]) -> T {
        items[nextInt(in: 0...(items.count - 1))]
    }
}

private func makeSolidImage(
    width: Int,
    height: Int,
    colorSpace: CGColorSpace,
    components: [CGFloat]
) throws -> CGImage {
    let ctx = try #require(CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    let color = try #require(CGColor(colorSpace: colorSpace, components: components))
    ctx.setFillColor(color)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return try #require(ctx.makeImage())
}

// W1-T2-1: Concurrent saveDirectly within the same 1-second timestamp must never overwrite
@Test
@MainActor
func saveDirectlyConcurrentSameSecondSavesNeverCollide() async throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("aircap-concurrent-save-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let cs = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let img = try makeSolidImage(width: 120, height: 80, colorSpace: cs, components: [0.2, 0.5, 0.9, 1.0])

    let count = 12
    let urls = try await withThrowingTaskGroup(of: URL.self) { group in
        for _ in 0..<count {
            group.addTask {
                try await ImageOutputService.saveDirectly(
                    image: img,
                    scale: 2.0,
                    format: .png,
                    quality: 1.0,
                    filenameTemplate: "{date} {time}",
                    directory: tempDir
                )
            }
        }
        var collected: [URL] = []
        for try await url in group {
            collected.append(url)
        }
        return collected
    }

    #expect(urls.count == count)
    #expect(Set(urls.map(\.path)).count == count)
    for url in urls {
        #expect(FileManager.default.fileExists(atPath: url.path))
        let data = try Data(contentsOf: url)
        #expect(data.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]))
    }
}

// W1-T2-1 Property: Randomized concurrent saveDirectly batches preserve 1:1 bijection & valid payloads
@Test
@MainActor
func property_saveDirectlyConcurrentCollisionBijection() async throws {
    var rng = OutputSplitMix64(seed: 0x1201_0001)
    let cs = try #require(CGColorSpace(name: CGColorSpace.sRGB))

    for trial in 0..<12 {
        let batchSize = rng.nextInt(in: 2...8)
        let format: ImageExportFormat = rng.pick([.png, .jpeg])
        let width = rng.nextInt(in: 24...96)
        let height = rng.nextInt(in: 24...96)
        let template = rng.pick(["{date} {time}", "Shot_{width}x{height}"])
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aircap-prop-save-\(trial)-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        var images: [CGImage] = []
        for i in 0..<batchSize {
            let r = CGFloat(i + 1) / CGFloat(batchSize + 1)
            images.append(try makeSolidImage(width: width, height: height, colorSpace: cs, components: [r, 0.4, 0.7, 1.0]))
        }

        let urls = try await withThrowingTaskGroup(of: URL.self) { group in
            for img in images {
                group.addTask {
                    try await ImageOutputService.saveDirectly(
                        image: img,
                        scale: 2.0,
                        format: format,
                        quality: 0.85,
                        filenameTemplate: template,
                        directory: dir
                    )
                }
            }
            var out: [URL] = []
            for try await url in group {
                out.append(url)
            }
            return out
        }

        #expect(urls.count == batchSize)
        #expect(Set(urls.map(\.path)).count == batchSize)
        for url in urls {
            let data = try Data(contentsOf: url)
            if format == .png {
                #expect(data.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]))
            } else {
                #expect(data.prefix(2) == Data([0xFF, 0xD8]))
            }
            let src = try #require(CGImageSourceCreateWithData(data as CFData, nil))
            let decoded = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
            #expect(decoded.width == width)
            #expect(decoded.height == height)
        }
    }
}

// W1-T2-2: downscaleTo1xIfNeeded and tall 2x PNG export preserve Display P3 color space
@Test
func downscaleTo1xIfNeededPreservesDisplayP3ColorSpace() throws {
    let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
    let p3Image = try makeSolidImage(width: 40, height: 60, colorSpace: p3, components: [1.0, 0.0, 0.0, 1.0])

    let downscaled = ImageOutputService.downscaleTo1xIfNeeded(image: p3Image, scale: 2.0)
    #expect(downscaled.scale == 1.0)
    #expect(downscaled.image.width == 20)
    #expect(downscaled.image.height == 30)
    #expect(downscaled.image.colorSpace?.name == CGColorSpace.displayP3)

    let tallP3 = try makeSolidImage(width: 8, height: 24_600, colorSpace: p3, components: [1.0, 0.0, 0.0, 1.0])
    let encoded = try ImageOutputService.encodedData(image: tallP3, scale: 2.0, format: .png, quality: 1.0)
    #expect(encoded.effectiveFormat == .png)
    let src = try #require(CGImageSourceCreateWithData(encoded.data as CFData, nil))
    let decoded = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
    #expect(decoded.width == 4)
    #expect(decoded.height == 12_300)
    #expect(decoded.colorSpace?.name == CGColorSpace.displayP3)
}

// W1-T2-2 Property: Color space preservation & dimension mapping across profiles, sizes, and scales
@Test
func property_downscalePreservesWideGamutColorSpaceAndDimensions() throws {
    var rng = OutputSplitMix64(seed: 0x1202_0002)
    let profileNames: [CFString] = [
        CGColorSpace.displayP3,
        CGColorSpace.adobeRGB1998,
        CGColorSpace.sRGB
    ]
    let scales = [1.0, 1.5, 2.0, 3.0]

    for trial in 0..<120 {
        let width = rng.nextInt(in: 16...320)
        let height = rng.nextInt(in: 16...320)
        let scale = rng.pick(scales)
        let r = CGFloat(rng.nextDouble(in: 0...1))
        let g = CGFloat(rng.nextDouble(in: 0...1))
        let b = CGFloat(rng.nextDouble(in: 0...1))

        if trial % 6 == 0 {
            let extSRGB = try #require(CGColorSpace(name: CGColorSpace.extendedSRGB))
            let ctx = try #require(CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 32,
                bytesPerRow: width * 16,
                space: extSRGB,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue
            ))
            let color = try #require(CGColor(colorSpace: extSRGB, components: [r, g, b, 1.0]))
            ctx.setFillColor(color)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            let input = try #require(ctx.makeImage())
            let expected = ImageOutputService.downscaledDimensions(width: width, height: height, scale: scale)
            let scaled = ImageOutputService.downscaleTo1xIfNeeded(image: input, scale: scale)
            #expect(scaled.image.width == expected.width)
            #expect(scaled.image.height == expected.height)
            #expect(scaled.image.colorSpace?.model == .rgb)
        } else {
            let profileName = rng.pick(profileNames)
            let cs = try #require(CGColorSpace(name: profileName))
            let input = try makeSolidImage(width: width, height: height, colorSpace: cs, components: [r, g, b, 1.0])
            let expected = ImageOutputService.downscaledDimensions(width: width, height: height, scale: scale)
            let scaled = ImageOutputService.downscaleTo1xIfNeeded(image: input, scale: scale)
            #expect(scaled.image.width == expected.width)
            #expect(scaled.image.height == expected.height)
            #expect(scaled.image.colorSpace?.name == input.colorSpace?.name)
        }
    }
}

private func decodeRGBAPixels(from image: CGImage) throws -> [UInt8] {
    let width = image.width
    let height = image.height
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    let cs = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let ctx = try #require(CGContext(
        data: &pixels,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    return pixels
}

// W1-T2-3: JPEG encoding flattens alpha over opaque white backdrop while preserving Display P3
@Test
func jpegEncodingFlattensAlphaOverWhiteBackdropAndPreservesP3() throws {
    let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
    let width = 32
    let height = 32
    let ctx = try #require(CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: p3,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
    let centerColor = try #require(CGColor(colorSpace: p3, components: [0.2, 0.6, 0.9, 0.5]))
    ctx.setFillColor(centerColor)
    ctx.fill(CGRect(x: 8, y: 8, width: 16, height: 16))
    let input = try #require(ctx.makeImage())

    let encoded = try ImageOutputService.encodedData(image: input, scale: 1.0, format: .jpeg, quality: 0.95)
    #expect(encoded.effectiveFormat == .jpeg)

    let src = try #require(CGImageSourceCreateWithData(encoded.data as CFData, nil))
    let decoded = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
    #expect(decoded.alphaInfo == .none || decoded.alphaInfo == .noneSkipLast || decoded.alphaInfo == .noneSkipFirst)
    #expect(decoded.colorSpace?.name == CGColorSpace.displayP3)

    let pixels = try decodeRGBAPixels(from: decoded)
    let cornerOffset = (1 * width + 1) * 4
    #expect(pixels[cornerOffset] >= 250)
    #expect(pixels[cornerOffset + 1] >= 250)
    #expect(pixels[cornerOffset + 2] >= 250)
}

// W1-T2-3 Property: Random RGBA alpha values composite over white with zero black-fringe artifact
@Test
func property_jpegFlattensRandomRGBAAlphaOverWhiteWithoutBlackFringe() throws {
    var rng = OutputSplitMix64(seed: 0x1203_0003)
    let cs = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let width = 16
    let height = 16

    for _ in 0..<80 {
        let alphaByte = rng.nextInt(in: 0...255)
        let rByte = rng.nextInt(in: 0...255)
        let gByte = rng.nextInt(in: 0...255)
        let bByte = rng.nextInt(in: 0...255)

        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
        let alpha = CGFloat(alphaByte) / 255.0
        let fg = try #require(CGColor(
            colorSpace: cs,
            components: [CGFloat(rByte) / 255.0, CGFloat(gByte) / 255.0, CGFloat(bByte) / 255.0, alpha]
        ))
        ctx.setFillColor(fg)
        ctx.fill(CGRect(x: 8, y: 0, width: 8, height: height))
        let img = try #require(ctx.makeImage())

        let encoded = try ImageOutputService.encodedData(image: img, scale: 1.0, format: .jpeg, quality: 0.95)
        let src = try #require(CGImageSourceCreateWithData(encoded.data as CFData, nil))
        let decoded = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
        #expect(decoded.alphaInfo == .none || decoded.alphaInfo == .noneSkipLast || decoded.alphaInfo == .noneSkipFirst)

        let pixels = try decodeRGBAPixels(from: decoded)
        let clearIdx = (4 * width + 2) * 4
        let clearLum = (0.2126 * Double(pixels[clearIdx]) + 0.7152 * Double(pixels[clearIdx + 1]) + 0.0722 * Double(pixels[clearIdx + 2])) / 255.0
        #expect(clearLum >= 0.95)

        let fgIdx = (8 * width + 12) * 4
        let expectedR = Double(rByte) * alpha + 255.0 * (1.0 - alpha)
        let expectedG = Double(gByte) * alpha + 255.0 * (1.0 - alpha)
        let expectedB = Double(bByte) * alpha + 255.0 * (1.0 - alpha)
        #expect(abs(Double(pixels[fgIdx]) - expectedR) <= 28.0)
        #expect(abs(Double(pixels[fgIdx + 1]) - expectedG) <= 28.0)
        #expect(abs(Double(pixels[fgIdx + 2]) - expectedB) <= 28.0)
    }
}

@Suite(.serialized)
struct ImageOutputAsyncTests {
    @MainActor
    @Test
    func clipboardContainsReadablePNGAndTIFF() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.clearContents() }

        let image = try makeImage(width: 8, height: 6)
        try await ImageOutputService.copyToPasteboard(image: image, scale: 2, pasteboard: pasteboard)

        let png = try #require(pasteboard.data(forType: .png))
        try requirePNGDimensionsAndDPI(png, expectedWidth: 8, expectedHeight: 6, expectedDPI: 144)

        let tiff = try #require(pasteboard.data(forType: .tiff))
        #expect(!tiff.isEmpty)
        let nsImg = try #require(NSImage(data: tiff))
        #expect(abs(nsImg.size.width - 4) < 0.01)
        #expect(abs(nsImg.size.height - 3) < 0.01)
    }

    @MainActor
    @Test
    func tallImagePasteboardOmitsTIFFWhilePreservingReadablePNG() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.clearContents() }

        let tallImage = try makeImage(width: 32, height: 8200)
        try await ImageOutputService.copyToPasteboard(image: tallImage, scale: 2, pasteboard: pasteboard)

        let png = try #require(pasteboard.data(forType: .png))
        try requirePNGDimensionsAndDPI(png, expectedWidth: 32, expectedHeight: 8200, expectedDPI: 144)
        let declaredTypes = pasteboard.pasteboardItems?.first?.types ?? []
        #expect(declaredTypes.contains(.png))
        #expect(!declaredTypes.contains(.tiff))
    }

    @Test
    func asynchronousSaveWritesReadablePNG() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aircap-output-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = try await ImageOutputService.saveDirectly(
            image: try makeImage(width: 8, height: 6),
            scale: 2,
            format: .png,
            filenameTemplate: "automated-output-test",
            directory: dir
        )
        let data = try Data(contentsOf: url)
        try requirePNGDimensionsAndDPI(data, expectedWidth: 8, expectedHeight: 6, expectedDPI: 144)
    }

    private func makeImage(width: Int, height: Int) throws -> CGImage {
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        context?.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        context?.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(context?.makeImage())
    }

    private func requirePNGDimensionsAndDPI(
        _ data: Data,
        expectedWidth: Int,
        expectedHeight: Int,
        expectedDPI: Double
    ) throws {
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let properties = try #require(
            CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]
        )
        #expect(properties[kCGImagePropertyPixelWidth as String] as? Int == expectedWidth)
        #expect(properties[kCGImagePropertyPixelHeight as String] as? Int == expectedHeight)
        let dpi = try #require(properties[kCGImagePropertyDPIWidth as String] as? NSNumber)
        #expect(abs(dpi.doubleValue - expectedDPI) < 0.01)
    }
}
