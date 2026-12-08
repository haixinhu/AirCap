import AppKit
import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import OutputAndCloudKit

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
        let url = URL(fileURLWithPath: "/tmp/prismshot-automated-output-test.png")
        defer { try? FileManager.default.removeItem(at: url) }
        try await ImageOutputService.saveForVerification(
            image: try makeImage(width: 8, height: 6),
            scale: 2,
            url: url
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
