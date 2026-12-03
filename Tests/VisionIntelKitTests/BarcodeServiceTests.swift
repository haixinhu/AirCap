import CoreGraphics
import CoreImage
import Foundation
import Testing
@testable import VisionIntelKit

@MainActor
@Test
func visionDecodesRealGeneratedQRCode() async throws {
    let payload = "https://example.com/prismshot?id=12345"
    let filter = try #require(CIFilter(name: "CIQRCodeGenerator"))
    filter.setValue(Data(payload.utf8), forKey: "inputMessage")
    filter.setValue("M", forKey: "inputCorrectionLevel")
    let code = try #require(filter.outputImage)
    let scaled = code.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
    let quietZone = CIImage(color: .white).cropped(to: scaled.extent.insetBy(dx: -32, dy: -32))
    let centered = scaled.transformed(by: CGAffineTransform(translationX: 32, y: 32))
    let image = try #require(CIContext(options: nil).createCGImage(
        centered.composited(over: quietZone),
        from: quietZone.extent
    ))

    let results = try await BarcodeService.detect(image: image)
    #expect(results.count == 1)
    #expect(results.first?.payload == payload)
    #expect(results.first?.symbology.lowercased().contains("qr") == true)
}

@MainActor
@Test
func blankImageReturnsNoBarcodes() async throws {
    let context = CGContext(
        data: nil,
        width: 64,
        height: 64,
        bitsPerComponent: 8,
        bytesPerRow: 256,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )
    context?.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    context?.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
    let image = try #require(context?.makeImage())
    let results = try await BarcodeService.detect(image: image)
    #expect(results.isEmpty)
}
