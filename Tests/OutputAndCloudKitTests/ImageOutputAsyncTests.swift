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
        let image = try makeImage()
        try await ImageOutputService.copyToPasteboard(image: image, scale: 2)

        let png = try #require(NSPasteboard.general.data(forType: .png))
        try requirePNGDimensionsAndDPI(png)
        #expect(NSPasteboard.general.data(forType: .tiff)?.isEmpty == false)
    }

    @MainActor
    @Test
    func lazyPasteboardDefersEncodingUntilPasteAndReleasesOnOverwrite() throws {
        let image = try makeImage()
        var renderCalls = 0
        var evicted = false

        try ImageOutputService.copyLazilyToPasteboard(
            pixelWidth: image.width,
            pixelHeight: image.height,
            scale: 2,
            onEvicted: { evicted = true },
            produceImage: {
                renderCalls += 1
                return (image, 2)
            }
        )

        // Immediately after copy, zero rendering/encoding has occurred
        #expect(renderCalls == 0)
        #expect(ImageOutputService.hasActiveLazyPasteboardPromise)

        // Reading PNG simulates ⌘V in a receiving app -> triggers on-demand render & encode
        let png = try #require(NSPasteboard.general.data(forType: .png))
        #expect(renderCalls == 1)
        try requirePNGDimensionsAndDPI(png)

        // Overwriting pasteboard evicts and releases the promise
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("overwrite", forType: .string)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        #expect(evicted)
        #expect(!ImageOutputService.hasActiveLazyPasteboardPromise)
    }

    @Test
    func asynchronousSaveWritesReadablePNG() async throws {
        let url = URL(fileURLWithPath: "/tmp/prismshot-automated-output-test.png")
        try await ImageOutputService.saveForVerification(
            image: try makeImage(),
            scale: 2,
            url: url
        )
        let data = try Data(contentsOf: url)
        try requirePNGDimensionsAndDPI(data)
    }

    private func makeImage() throws -> CGImage {
        let context = CGContext(
            data: nil,
            width: 8,
            height: 6,
            bitsPerComponent: 8,
            bytesPerRow: 32,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        context?.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        context?.fill(CGRect(x: 0, y: 0, width: 8, height: 6))
        return try #require(context?.makeImage())
    }

    private func requirePNGDimensionsAndDPI(_ data: Data) throws {
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let properties = try #require(
            CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]
        )
        #expect(properties[kCGImagePropertyPixelWidth as String] as? Int == 8)
        #expect(properties[kCGImagePropertyPixelHeight as String] as? Int == 6)
        let dpi = try #require(properties[kCGImagePropertyDPIWidth as String] as? NSNumber)
        #expect(abs(dpi.doubleValue - 144) < 0.01)
    }
}
