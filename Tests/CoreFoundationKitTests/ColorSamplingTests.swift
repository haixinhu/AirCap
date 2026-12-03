import CoreGraphics
import Testing
@testable import CoreFoundationKit

@Test
func pixelColorSamplerReadsExactHexAndRGBAndClampsBounds() throws {
    let width = 4
    let height = 4
    let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )
    let g = try #require(context)
    // CGContext origin is bottom-left; CGImage.cropping origin is top-left
    g.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
    g.fill(CGRect(x: 0, y: 2, width: 2, height: 2)) // top-left in CGImage coords
    g.setFillColor(CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1))
    g.fill(CGRect(x: 2, y: 0, width: 2, height: 2)) // bottom-right in CGImage coords
    let image = try #require(g.makeImage())

    let topLeft = try #require(PixelColorSampler.sample(from: image, pixelX: 0, pixelY: 0))
    #expect(topLeft.hexString == "#FF0000")
    #expect(topLeft.rgbString == "rgb(255, 0, 0)")

    let bottomRight = try #require(PixelColorSampler.sample(from: image, pixelX: 99, pixelY: 99))
    #expect(bottomRight.hexString == "#00FF00")
    #expect(bottomRight.rgbString == "rgb(0, 255, 0)")
}
